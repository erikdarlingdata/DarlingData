"""
sp_PerfCheck assertion test harness
====================================
sp_PerfCheck is a read-only server-health diagnostic. It inspects DMVs,
sys.configurations, and server state, and returns two result sets:

  1. #server_info : columns [Server Information], [Details]
  2. #results     : columns check_id, priority, priority_label, category,
                    finding, database_name, object_name, details, url

Almost every finding depends on VOLATILE server state (offline schedulers, I/O
latency, memory-starved queries, deadlock counts, memory dumps) that cannot be
controlled on a shared instance, so this harness does NOT assert on any of them.
A harness that flakes is worse than no harness. It asserts only on things that
are controllable or structurally invariant:

  * Structural / smoke: the proc runs without error; #server_info is populated;
    a default run emits a well-formed #results set (every row carries a
    check_id, priority, category, and finding); @help returns help text and no
    findings; @debug = 1 runs clean and prints diagnostics.

  * Forced-condition (the high-value core): conditions this harness can safely
    create and reset, proven BIDIRECTIONALLY (finding absent when the condition
    is not present, finding present when it is):
      - Server config: the "Cost Threshold for Parallelism Too Low" check
        (check_id 1004) reads sys.configurations. The harness forces CTFP to a
        sane value (absent), the default of 5 (present, High), and a low-but-
        not-default value (present, Low), proving both the finding and its
        severity escalation. The original value_in_use is captured first and
        restored precisely in a finally block that runs even on assertion
        failure. The instance is never left reconfigured.
      - Database config: Auto-Shrink Enabled (7001) and Auto Update Statistics
        Disabled (7004) are forced on and off on a throwaway scratch database
        that is created and dropped by the harness.

Each absence assertion is paired with a positive control (#server_info
populated) so an empty or failed result set cannot pass vacuously, and with the
matching presence assertion, which proves the check actually runs.

After all tests the full sys.configurations snapshot is compared before/after to
prove zero net configuration change. The suite is idempotent: run it twice, same
result, no leaked config.

Usage:
    python run_tests.py [--server SQL2022] [--password L!nt0044]

Exits 1 if any assertion fails.
"""

import argparse
import os
import re
import shlex
import subprocess
import sys
import tempfile
import time
import uuid


# The Cost Threshold for Parallelism check (check_id 1004) fires when CTFP is
# set below 50, escalating to High (priority 20) at or below the default of 5
# and staying Low (priority 40) between 6 and 49. CTFP is an advanced option
# that needs no restart, so it is safe to flip on a test instance; the harness
# sets 'show advanced options' while configuring it and restores both.
CTFP = "cost threshold for parallelism"
CTFP_SANE = 55     # >= 50: no finding
CTFP_DEFAULT = 5   # bad, and at the default: finding at High priority (20)
CTFP_LOW = 25      # bad, below 50 but above the default: finding at Low (40)

# Column names expected in the #results header (shape-regression guard).
RESULTS_COLUMNS = [
    "check_id", "priority", "priority_label", "category", "finding",
    "database_name", "object_name", "details", "url",
]

# A diagnostic line the procedure prints only under @debug = 1.
DEBUG_MARKER = "Collecting server information"

# The last row the procedure always adds to #server_info (line ~5150). Its
# presence proves the proc ran to completion and emitted #server_info, which is
# the deterministic positive control for every absence assertion.
SERVER_INFO_MARKER = "Run Date"


def find_sql_errors(text):
    """Return any SQL errors of severity 16 or higher found in text.

    go-sqlcmd reports errors on stdout, so both streams have to be checked.
    Matching the severity numerically catches Level 16 and higher rather than
    only the literal "Level 16".
    """
    if not text:
        return []
    return re.findall(r"Msg \d+, Level (?:1[6-9]|2\d)[^\n]*", text)


def _sqlcmd_prefix():
    """The sqlcmd binary plus any connection args, overridable via environment so
    one harness runs both locally and in CI. Locally SQLCMD_BIN defaults to the
    go-based 'sqlcmd' on PATH and SQLCMD_CONN_ARGS is empty; CI points SQLCMD_BIN
    at its own binary and sets SQLCMD_CONN_ARGS to '-C -N disable' -- trust the
    self-signed cert and disable encryption, since the modern Go TLS stack
    rejects the SQL Server 2017 container's certificate outright."""
    return [os.environ.get("SQLCMD_BIN", "sqlcmd")] + shlex.split(
        os.environ.get("SQLCMD_CONN_ARGS", ""))


def _sqlcmd(server, password, sql, headers=True):
    """Run a batch and return (stdout, stderr) decoded as UTF-8.

    Capturing bytes and decoding as UTF-8 keeps any non-ASCII server/db name
    from being mangled by the Windows console code page (text=True would do
    that). Output is tab-delimited and trimmed (-W -s TAB) and the line width is
    maxed (-w 65535) so wide rows are not wrapped mid-row.
    """
    cmd = _sqlcmd_prefix() + [
        "-S", server, "-U", "sa", "-P", password,
        "-d", "master",
        "-W",            # trim trailing spaces
        "-w", "65535",   # do not wrap wide rows
        "-s", "\t",      # tab delimiter
    ]
    if not headers:
        cmd += ["-h", "-1"]
    cmd += ["-Q", sql]
    r = subprocess.run(cmd, capture_output=True, timeout=300)
    out = (r.stdout or b"").decode("utf-8", errors="replace")
    err = (r.stderr or b"").decode("utf-8", errors="replace")
    return out, err


def _esc(s):
    """Escape a T-SQL single-quoted literal."""
    return s.replace("'", "''")


def run_perfcheck(server, password, args=""):
    """Run sp_PerfCheck and return combined (stdout, stderr)."""
    sql = "EXECUTE dbo.sp_PerfCheck %s;" % args if args else "EXECUTE dbo.sp_PerfCheck;"
    return _sqlcmd(server, password, sql)


def run_perfcheck_with_option(server, password, name, value):
    """Set one config option, RECONFIGURE, and run sp_PerfCheck in one batch so
    the run is guaranteed to see the new value_in_use."""
    sql = (
        "SET NOCOUNT ON; "
        "EXECUTE sys.sp_configure '%s', %d; "
        "RECONFIGURE; "
        "EXECUTE dbo.sp_PerfCheck;"
    ) % (_esc(name), value)
    return _sqlcmd(server, password, sql)


def set_option(server, password, name, value):
    """Set one config option and RECONFIGURE. Returns any severe errors."""
    sql = (
        "SET NOCOUNT ON; "
        "EXECUTE sys.sp_configure '%s', %d; "
        "RECONFIGURE;"
    ) % (_esc(name), value)
    out, err = _sqlcmd(server, password, sql)
    return find_sql_errors(out) + find_sql_errors(err)


def get_value_in_use(server, password, name):
    """Return the current value_in_use of a config option as an int."""
    sql = (
        "SET NOCOUNT ON; "
        "SELECT CONVERT(varchar(20), c.value_in_use) "
        "FROM sys.configurations AS c WHERE c.name = '%s';"
    ) % _esc(name)
    out, _ = _sqlcmd(server, password, sql, headers=False)
    for line in out.splitlines():
        line = line.strip()
        if line and (line.lstrip("-").isdigit()):
            return int(line)
    raise RuntimeError("could not read value_in_use for %r; output=%r" % (name, out[:200]))


def snapshot_config(server, password):
    """Return the full sys.configurations state as a sorted list of
    'name||value||value_in_use' lines, for a before/after zero-change diff."""
    sql = (
        "SET NOCOUNT ON; "
        "SELECT CONVERT(nvarchar(200), c.name) + N'||' + "
        "CONVERT(nvarchar(50), c.value) + N'||' + "
        "CONVERT(nvarchar(50), c.value_in_use) "
        "FROM sys.configurations AS c ORDER BY c.name;"
    )
    out, _ = _sqlcmd(server, password, sql, headers=False)
    return sorted(l.strip() for l in out.splitlines() if "||" in l)


def parse_result_rows(stdout):
    """Return the #results data rows as lists of tab-split fields.

    A real #results row starts with an integer check_id and has at least 8
    fields (check_id .. details). Continuation lines produced by embedded CR/LF
    inside a details value are only the tail of details plus url, so they carry
    few tabs and are filtered out. #server_info rows start with a text
    info_type, not a digit, so they are excluded too.
    """
    rows = []
    for line in stdout.splitlines():
        fields = line.split("\t")
        if len(fields) >= 8 and fields[0].strip().isdigit():
            rows.append([f.strip() for f in fields])
    return rows


def find_ctfp_finding(rows):
    """Return the #results row for the Cost Threshold for Parallelism Too Low
    finding (check_id 1004), or None."""
    for r in rows:
        if r[4] == "Cost Threshold for Parallelism Too Low":
            return r
    return None


def find_db_finding(rows, finding_text, database_name):
    """Return the #results row whose finding and database_name match, or None."""
    for r in rows:
        if r[4] == finding_text and len(r) > 5 and r[5] == database_name:
            return r
    return None


def results_header_present(stdout):
    """True if the #results result set header was emitted."""
    for line in stdout.splitlines():
        if "check_id" in line and "finding" in line and "url" in line:
            return True
    return False


def results_header_columns_ok(stdout):
    """True if the #results header carries every expected column name."""
    for line in stdout.splitlines():
        if "check_id" in line and "finding" in line and "url" in line:
            return all(col in line for col in RESULTS_COLUMNS)
    return False


class Results:
    def __init__(self):
        self.items = []
        self._t0 = None
        self._group = None

    def _mark(self, group):
        # Elapsed marker, printed when the group changes (flushed, so CI logs show it live).
        if self._t0 is None:
            self._t0 = time.monotonic()
        if group != self._group:
            self._group = group
            print("[timing] +%.1fs entering %s" % (time.monotonic() - self._t0, group), flush=True)

    def check(self, group, name, condition, detail=""):
        self._mark(group)
        self.items.append({
            "group": group,
            "name": name,
            "passed": bool(condition),
            "detail": detail,
        })

    @property
    def passed(self):
        return sum(1 for r in self.items if r["passed"])

    @property
    def failed(self):
        return sum(1 for r in self.items if not r["passed"])


def structural_tests(server, password, R):
    """Structural / smoke assertions: crashes and shape regressions."""
    # ---- Default-parameters run -----------------------------------------
    out, err = run_perfcheck(server, password)
    combined = out + "\n" + err
    errors = find_sql_errors(combined)
    R.check("Smoke", "default run: no severe SQL error",
            not errors, str(errors))
    R.check("Smoke", "default run: #server_info populated (Run Date present)",
            SERVER_INFO_MARKER in out, "Run Date not found")
    R.check("Smoke", "default run: #results result set emitted",
            results_header_present(out), "results header not found")
    R.check("Smoke", "default run: #results header has all expected columns",
            results_header_columns_ok(out), "one or more columns missing")

    rows = parse_result_rows(out)
    malformed = []
    for r in rows:
        ok = (r[0].isdigit() and r[1].isdigit() and r[3] != "" and r[4] != "")
        if not ok:
            malformed.append(r[:5])
    R.check("Smoke", "default run: every #results row well-formed "
            "(check_id, priority, category, finding)",
            len(malformed) == 0,
            "%d rows parsed, %d malformed: %s" % (len(rows), len(malformed), malformed[:3]))

    # ---- @help = 1 -------------------------------------------------------
    out, err = run_perfcheck(server, password, "@help = 1")
    combined = out + "\n" + err
    R.check("Smoke", "@help = 1: no severe SQL error",
            not find_sql_errors(combined), "errors present")
    R.check("Smoke", "@help = 1: returns help text",
            "i am sp_PerfCheck" in out, "help text not found")
    R.check("Smoke", "@help = 1: emits no findings (short-circuits)",
            (SERVER_INFO_MARKER not in out) and (not results_header_present(out)),
            "server_info or results were emitted under @help")

    # ---- @debug = 1 ------------------------------------------------------
    out, err = run_perfcheck(server, password, "@debug = 1")
    combined = out + "\n" + err
    R.check("Smoke", "@debug = 1: no severe SQL error",
            not find_sql_errors(combined), str(find_sql_errors(combined)))
    R.check("Smoke", "@debug = 1: prints diagnostic messages",
            DEBUG_MARKER in combined, "debug marker %r not found" % DEBUG_MARKER)
    R.check("Smoke", "@debug = 1: still completes (Run Date present)",
            SERVER_INFO_MARKER in out, "Run Date not found under @debug")


def forced_condition_tests(server, password, R):
    """Bidirectional forced-condition assertions on the check_id 1004 Cost
    Threshold for Parallelism check: ABSENT when CTFP is sane (>= 50), PRESENT
    and High at the default of 5, PRESENT but only Low between 6 and 49.
    Captures and restores the original value."""
    # Flush any pre-existing pending config change (value <> value_in_use) before
    # baselining. Some images ship one: the SQL Server 2017 CI container has
    # 'clr strict security' configured on but not yet in use. The harness's own
    # RECONFIGURE calls would apply that staged change mid-run, and it would then
    # surface as a spurious net change the harness never made. _sqlcmd does not
    # raise on a SQL error, so a rejected RECONFIGURE is tolerated here.
    _sqlcmd(server, password, "RECONFIGURE;", headers=False)

    # Snapshot the entire config before touching anything.
    before = snapshot_config(server, password)

    saw_advanced = get_value_in_use(server, password, "show advanced options")
    original_ctfp = get_value_in_use(server, password, CTFP)

    def restore_all():
        # Restore CTFP, then 'show advanced options'. RECONFIGURE promotes both.
        _sqlcmd(server, password,
                "SET NOCOUNT ON; EXECUTE sys.sp_configure '%s', %d; RECONFIGURE;"
                % (_esc(CTFP), original_ctfp))
        _sqlcmd(server, password,
                "SET NOCOUNT ON; EXECUTE sys.sp_configure 'show advanced options', %d; RECONFIGURE;"
                % saw_advanced)

    grp = "Config[cost threshold for parallelism]"
    try:
        err = set_option(server, password, "show advanced options", 1)
        R.check("Config", "setup: 'show advanced options' configurable",
                not err, str(err))

        # ---- ABSENT when CTFP is sane (>= 50) -------------------------------
        out, e = run_perfcheck_with_option(server, password, CTFP, CTFP_SANE)
        combined = out + "\n" + e
        R.check(grp, "no severe error on sane-value run",
                not find_sql_errors(combined), str(find_sql_errors(combined)))
        # positive control: the check machinery ran and produced output, so
        # "absent" is not a vacuous pass.
        R.check(grp, "positive control: #server_info populated at sane value",
                SERVER_INFO_MARKER in out, "Run Date not found")
        rows = parse_result_rows(out)
        R.check(grp, "finding ABSENT when CTFP >= 50 (%d)" % CTFP_SANE,
                find_ctfp_finding(rows) is None,
                "unexpected CTFP finding at a sane value")

        # ---- PRESENT and HIGH at the default of 5 --------------------------
        out, e = run_perfcheck_with_option(server, password, CTFP, CTFP_DEFAULT)
        combined = out + "\n" + e
        R.check(grp, "no severe error on default-value run",
                not find_sql_errors(combined), str(find_sql_errors(combined)))
        rows = parse_result_rows(out)
        row = find_ctfp_finding(rows)
        R.check(grp, "finding PRESENT when CTFP = default (%d)" % CTFP_DEFAULT,
                row is not None, "finding not emitted at the default")
        if row is not None:
            well_formed = (row[0] == "1004" and row[1] == "20"
                           and row[3] == "Server Configuration"
                           and row[4] == "Cost Threshold for Parallelism Too Low")
            R.check(grp, "default finding well-formed "
                    "(check_id 1004, High priority 20, Server Configuration)",
                    well_formed,
                    "check_id=%s priority=%s finding=%r"
                    % (row[0], row[1], row[4]))
            details = row[7] if len(row) > 7 else ""
            R.check(grp, "default finding details name the value",
                    ("set to %d" % CTFP_DEFAULT) in details,
                    "details=%r" % details[:160])
        else:
            R.check(grp, "default finding well-formed "
                    "(check_id 1004, High priority 20, Server Configuration)",
                    False, "no row to inspect")
            R.check(grp, "default finding details name the value",
                    False, "no row to inspect")

        # ---- PRESENT but only LOW between 6 and 49 -------------------------
        out, e = run_perfcheck_with_option(server, password, CTFP, CTFP_LOW)
        rows = parse_result_rows(out)
        row = find_ctfp_finding(rows)
        R.check(grp, "finding PRESENT when CTFP low-but-not-default (%d)" % CTFP_LOW,
                row is not None, "finding not emitted at a low value")
        R.check(grp, "priority is Low (40), not High, when CTFP is 6-49",
                row is not None and row[1] == "40",
                "priority=%s" % (row[1] if row else "no row"))

        # ---- Restore CTFP to its exact original ----------------------------
        set_option(server, password, CTFP, original_ctfp)
        now = get_value_in_use(server, password, CTFP)
        R.check(grp, "option restored to original value_in_use (%d)" % original_ctfp,
                now == original_ctfp, "value_in_use is now %d" % now)
    finally:
        # Safety net: restore everything even if an exception was raised.
        restore_all()

    # Zero net configuration change after the whole run.
    after = snapshot_config(server, password)
    diff = [x for x in after if x not in set(before)] + \
           [x for x in before if x not in set(after)]
    R.check("Config", "zero net configuration change (sys.configurations before == after)",
            before == after,
            "differences: %s" % diff[:6] if diff else "")


def database_scoped_tests(server, password, R):
    """Bidirectional forced-condition assertions on two database-level checks
    that read pure metadata: Auto-Shrink Enabled (check_id 7001) and Auto Update
    Statistics Disabled (check_id 7004). Both are instant, reversible ALTER
    DATABASE settings, so a scratch database can force each on and off
    deterministically, and both leave the database OPEN.

    (AUTO_CLOSE is deliberately NOT used for the ON/OFF finding toggles here,
    because closing the database changes which findings are even assessable. The
    crash it used to cause -- a closed or offline database made sys.databases
    return NULL for is_accelerated_database_recovery_on, which the #databases
    insert rejected with Msg 515 -- is now fixed, and inaccessible_database_tests
    below asserts it stays fixed.)

    The design keeps every absence assertion non-vacuous WITHOUT relying on any
    volatile finding: in each run one toggle is set to its finding-producing
    state and the other is not, so the finding that IS present (scoped to the
    scratch database by name) proves the database was actually analyzed -- the
    positive control -- while the other finding's absence is therefore real, not
    the result of the database being skipped. Across the two runs each toggle is
    proven both present and absent.
    """
    db = "perfcheck_test_scratch"
    grp = "DbConfig"
    SHRINK = "Auto-Shrink Enabled"
    STATS = "Auto Update Statistics Disabled"

    drop_sql = (
        "SET NOCOUNT ON; "
        "IF DB_ID('%s') IS NOT NULL "
        "BEGIN "
        "ALTER DATABASE [%s] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; "
        "DROP DATABASE [%s]; "
        "END;"
    ) % (db, db, db)

    def scoped_run():
        return run_perfcheck(server, password, "@database_name = N'%s'" % db)

    # Idempotent setup: drop any leaked copy, then create fresh.
    out, err = _sqlcmd(server, password, drop_sql + " CREATE DATABASE [%s];" % db)
    setup_err = find_sql_errors(out) + find_sql_errors(err)
    R.check(grp, "setup: scratch database created",
            not setup_err and DB_marker(server, password, db), str(setup_err))
    if setup_err:
        _sqlcmd(server, password, drop_sql)
        return

    try:
        # ---- Run A: AUTO_SHRINK ON, AUTO_UPDATE_STATISTICS ON -----------
        _sqlcmd(server, password,
                "ALTER DATABASE [%s] SET AUTO_SHRINK ON; "
                "ALTER DATABASE [%s] SET AUTO_UPDATE_STATISTICS ON;" % (db, db))
        out, err = scoped_run()
        R.check(grp, "run A: no severe SQL error",
                not (find_sql_errors(out) + find_sql_errors(err)),
                str(find_sql_errors(out) + find_sql_errors(err)))
        R.check(grp, "run A: #server_info populated",
                SERVER_INFO_MARKER in out, "Run Date not found")
        rows = parse_result_rows(out)
        shrink = find_db_finding(rows, SHRINK, db)
        stats = find_db_finding(rows, STATS, db)
        # Auto-Shrink PRESENT: this both proves the toggle fires AND proves the
        # scratch database was analyzed (positive control for the absence below).
        R.check(grp, "Auto-Shrink PRESENT when forced on (proves db analyzed)",
                shrink is not None, "Auto-Shrink finding missing when forced on")
        if shrink is not None:
            R.check(grp, "Auto-Shrink row well-formed (check_id 7001, db scoped)",
                    shrink[0] == "7001" and shrink[3] == "Database Configuration",
                    "check_id=%s category=%s" % (shrink[0], shrink[3]))
        R.check(grp, "Auto-Update-Stats-Disabled ABSENT when stats on "
                "(db was analyzed, so non-vacuous)",
                stats is None, "stats-disabled finding present when stats on")

        # ---- Run B: AUTO_SHRINK OFF, AUTO_UPDATE_STATISTICS OFF ---------
        _sqlcmd(server, password,
                "ALTER DATABASE [%s] SET AUTO_SHRINK OFF; "
                "ALTER DATABASE [%s] SET AUTO_UPDATE_STATISTICS OFF;" % (db, db))
        out, err = scoped_run()
        R.check(grp, "run B: no severe SQL error",
                not (find_sql_errors(out) + find_sql_errors(err)),
                str(find_sql_errors(out) + find_sql_errors(err)))
        rows = parse_result_rows(out)
        shrink = find_db_finding(rows, SHRINK, db)
        stats = find_db_finding(rows, STATS, db)
        # Stats-disabled PRESENT is now the positive control that db was analyzed.
        R.check(grp, "Auto-Update-Stats-Disabled PRESENT when stats off "
                "(proves db analyzed)",
                stats is not None, "stats-disabled finding missing when stats off")
        if stats is not None:
            R.check(grp, "Stats-disabled row well-formed (check_id 7004, db scoped)",
                    stats[0] == "7004" and stats[3] == "Database Configuration",
                    "check_id=%s category=%s" % (stats[0], stats[3]))
        R.check(grp, "Auto-Shrink ABSENT when off (db was analyzed, so non-vacuous)",
                shrink is None, "Auto-Shrink finding present when off")
    finally:
        # Always drop the scratch database, even on assertion failure.
        _sqlcmd(server, password, drop_sql)
        R.check(grp, "cleanup: scratch database dropped",
                not DB_marker(server, password, db), "scratch database still exists")


def inaccessible_database_tests(server, password, R):
    """Regression test for a Msg 515 crash on inaccessible databases.

    sp_PerfCheck's #databases collection has no state filter, so it inspects
    every user database regardless of accessibility. A database that is closed
    (AUTO_CLOSE) or OFFLINE returns NULL for is_accelerated_database_recovery_on
    in sys.databases -- ADR state lives with the database, not master metadata,
    so it cannot be read while the database is shut. That column used to be
    NOT NULL in #databases, so the collection INSERT rejected the NULL with
    Msg 515 and aborted the entire check. One inaccessible database could take
    down a whole-instance run. The column is now nullable; these assertions prove
    the procedure completes cleanly instead of crashing.
    """
    db = "perfcheck_test_inaccessible"
    grp = "Inaccessible"

    drop_sql = (
        "SET NOCOUNT ON; "
        "IF DB_ID('%s') IS NOT NULL "
        "BEGIN "
        "ALTER DATABASE [%s] SET ONLINE; "
        "ALTER DATABASE [%s] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; "
        "DROP DATABASE [%s]; "
        "END;"
    ) % (db, db, db, db)

    out, err = _sqlcmd(server, password, drop_sql + " CREATE DATABASE [%s];" % db)
    R.check(grp, "setup: scratch database created",
            not (find_sql_errors(out) + find_sql_errors(err))
            and DB_marker(server, password, db),
            "scratch database not created")

    try:
        # AUTO_CLOSE, then force it shut with an offline/online cycle so the next
        # metadata read sees a closed database.
        _sqlcmd(server, password, "ALTER DATABASE [%s] SET AUTO_CLOSE ON;" % db)
        _sqlcmd(server, password,
                "ALTER DATABASE [%s] SET OFFLINE WITH ROLLBACK IMMEDIATE; "
                "ALTER DATABASE [%s] SET ONLINE;" % (db, db))
        out, err = run_perfcheck(server, password, "@database_name = N'%s'" % db)
        errs = find_sql_errors(out) + find_sql_errors(err)
        R.check(grp, "AUTO_CLOSE-closed database scoped run does not crash (Msg 515)",
                not errs, str(errs))

        # OFFLINE is the more severe case, and the one a whole-instance run hits.
        _sqlcmd(server, password, "ALTER DATABASE [%s] SET OFFLINE WITH ROLLBACK IMMEDIATE;" % db)
        out, err = run_perfcheck(server, password, "@database_name = N'%s'" % db)
        errs = find_sql_errors(out) + find_sql_errors(err)
        R.check(grp, "OFFLINE database scoped run does not crash (Msg 515)",
                not errs, str(errs))

        # The load-bearing case: a whole-instance run must not be aborted by one
        # inaccessible database sitting on the server.
        out, err = run_perfcheck(server, password)
        errs = find_sql_errors(out) + find_sql_errors(err)
        R.check(grp, "whole-instance run with an OFFLINE database present does not crash",
                not errs, str(errs))

        # The skipped database must be reported, not dropped without a word: a
        # skipped check must never be mistaken for a clean result.
        rows = parse_result_rows(out)
        skipped = find_db_finding(rows, "Database Not Checked", db)
        R.check(grp, "OFFLINE database gets a 'Database Not Checked' row",
                skipped is not None,
                "no 9994 row for %s" % db)
        R.check(grp, "'Database Not Checked' row is check 9994 in the Errors category and names the state",
                skipped is not None
                and skipped[0] == "9994"
                and skipped[3] == "Errors"
                and "OFFLINE" in skipped[7],
                str(skipped))
    finally:
        _sqlcmd(server, password, drop_sql)
        R.check(grp, "cleanup: scratch database dropped",
                not DB_marker(server, password, db), "scratch database still exists")


def DB_marker(server, password, db):
    """True if the named database currently exists."""
    out, _ = _sqlcmd(
        server, password,
        "SET NOCOUNT ON; SELECT CASE WHEN DB_ID('%s') IS NOT NULL "
        "THEN 'YES' ELSE 'NO' END;" % _esc(db),
        headers=False,
    )
    return "YES" in out


def wait_floor_tests(server, password, R):
    """Wait finding 6001: a long average wait qualifies (and can rate High) only
    when the wait type also has at least 60,000 ms of total wait time.

    Real wait stats cannot be forced on a shared instance, so this builds a
    scratch copy of the proc from the source file with sys.dm_os_wait_stats
    (the #wait_stats feed) swapped for two fixed rows, both with an average
    wait over 1 second: LCK_M_IS at 4 waits / 6,900 ms total (under the floor,
    must not surface) and LCK_M_X at 40 waits / 80,000 ms (over it, but under
    1% of uptime, so Low).
    The uptime the proc divides by is pinned to 30 days in the scratch copy, so
    only the long-average path decides. Unpinned, a container with minutes of
    uptime lets the 6,900 ms row qualify through the share-of-uptime path (6.9 s
    is over 10 percent of a minute), which is that path working as intended."""
    grp = "WaitFloor[6001]"
    name = "sp_PerfCheck_zz_waitfloor"
    src = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "sp_PerfCheck.sql")
    with open(src, encoding="utf-8") as f:
        text = f.read()
    start = text.index("ALTER PROCEDURE")
    body = text[start:].rstrip()
    if body.endswith("GO"):
        body = body[:-2]
    feed = "FROM sys.dm_os_wait_stats AS dows"
    fake = (
        "FROM (VALUES (N'LCK_M_IS', 4, 6900, 6900, 0), (N'LCK_M_X', 40, 80000, 80000, 0))"
        " AS dows (wait_type, waiting_tasks_count, wait_time_ms, max_wait_time_ms, signal_wait_time_ms)"
    )
    R.check(grp, "setup: wait feed found in source", body.count(feed) == 1, "feed not found once")
    body = re.sub(r"ALTER PROCEDURE\s+dbo\.sp_PerfCheck(?![A-Za-z_])",
                  "CREATE OR ALTER PROCEDURE dbo.%s" % name, body, count=1)
    body = body.replace(feed, fake)
    uptime = re.compile(r"@uptime_ms\s*=.*?FROM\s+sys\.dm_os_sys_info\s+AS\s+osi;", re.S)
    R.check(grp, "setup: uptime source found in source", len(uptime.findall(body)) == 1,
            "uptime select not found once")
    body = uptime.sub(lambda _m: "@uptime_ms = CONVERT(bigint, 30) * 86400000;", body, count=1)
    tmp = os.path.join(tempfile.mkdtemp(prefix="pc_waitfloor_"), "scratch.sql")
    with open(tmp, "w", encoding="utf-8") as f:
        f.write("SET QUOTED_IDENTIFIER ON;\nGO\n" + body + "\nGO\n")
    try:
        cmd = _sqlcmd_prefix() + ["-S", server, "-U", "sa", "-P", password, "-d", "master", "-b", "-i", tmp]
        r = subprocess.run(cmd, capture_output=True, timeout=300)
        R.check(grp, "setup: scratch proc created", r.returncode == 0,
                (r.stdout or b"").decode("utf-8", errors="replace")[:200])
        out, err = _sqlcmd(server, password, "EXECUTE dbo.%s;" % name)
        rows = parse_result_rows(out)
        waits = [x for x in rows if x[0] == "6001"]
        names = " ".join(x[6] for x in waits if len(x) > 6)
        errors = find_sql_errors(out + chr(10) + err)
        R.check(grp, "run: no severe SQL error", not errors, str(errors))
        R.check(grp, "LCK_M_X (avg 2 s, 80 s total) surfaces as Low",
                any("LCK_M_X" in x[6] and x[1] == "40" for x in waits), names)
        R.check(grp, "LCK_M_IS (avg 1.7 s, 6.9 s total) does not surface",
                "LCK_M_IS" not in names, names)
    finally:
        _sqlcmd(server, password, "DROP PROCEDURE IF EXISTS dbo.%s;" % name, headers=False)
        out, _ = _sqlcmd(server, password,
                         "SELECT COUNT_BIG(*) FROM sys.objects AS o WHERE o.name = N'%s';" % name,
                         headers=False)
        R.check(grp, "cleanup: scratch proc dropped", out.strip().startswith("0"), out.strip()[:100])
        try:
            os.remove(tmp)
            os.rmdir(os.path.dirname(tmp))
        except OSError:
            pass


def any_sql_errors(text):
    """Every error sqlcmd reports, at any severity. Permission errors are 14."""
    return re.findall(r"Msg \d+, Level [1-9]\d*[^\n]*", text or "")


def low_permission_tests(server, password, R):
    """A login that can only run the procedure gets results, not an error."""
    grp = "LowPermission"
    login = "perfcheck_test_lowperm"
    drop = (
        "SET NOCOUNT ON; DROP USER IF EXISTS [%s]; "
        "IF SUSER_ID('%s') IS NOT NULL DROP LOGIN [%s];" % (login, login, login)
    )
    _sqlcmd(server, password, drop)
    # The login's random password is never printed or written to a file.
    out, err = _sqlcmd(
        server, password,
        "SET NOCOUNT ON; CREATE LOGIN [%s] WITH PASSWORD = N'%sAa!'; "
        "CREATE USER [%s] FOR LOGIN [%s]; "
        "GRANT EXECUTE ON dbo.sp_PerfCheck TO [%s];" % (login, uuid.uuid4(), login, login, login))
    R.check(grp, "setup: low permission login created",
            not any_sql_errors(out + err), str(any_sql_errors(out + err)))
    run = "EXECUTE AS LOGIN = N'%s'; EXECUTE dbo.sp_PerfCheck;" % login
    try:
        cases = [("public only", None)]
        out, _ = _sqlcmd(server, password,
                         "SET NOCOUNT ON; SELECT CONVERT(integer, SERVERPROPERTY('ProductMajorVersion'));",
                         headers=False)
        if int(out.split()[0]) >= 16:
            cases.append(("VIEW SERVER PERFORMANCE STATE",
                          "GRANT VIEW SERVER PERFORMANCE STATE TO [%s];" % login))
        for label, grant in cases:
            if grant:
                _sqlcmd(server, password, grant)
            out, err = _sqlcmd(server, password, run)
            errors = any_sql_errors(out + chr(10) + err)
            R.check(grp, "%s: no SQL error" % label, not errors, str(errors))
            R.check(grp, "%s: runs to the end" % label, SERVER_INFO_MARKER in out, out[:200])
            if not grant:
                R.check(grp, "public only: Memory is 'Information unavailable'",
                        re.search(r"^Memory\tInformation unavailable", out, re.M) is not None, out[:400])
    finally:
        out, err = _sqlcmd(server, password, drop)
        R.check(grp, "cleanup: low permission login dropped",
                not any_sql_errors(out + err), str(any_sql_errors(out + err)))


def scratch_wait_tests(server, password, R):
    """Run a scratch copy of the proc that reads made-up wait stats, with uptime
    pinned to 30 days. Covers an average wait too large for nvarchar(10), the
    page latch wording, and idle waits left out of the signal wait ratio."""
    grp = "WaitText"
    name = "sp_PerfCheck_zz_waittext"
    src = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "sp_PerfCheck.sql")
    with open(src, encoding="utf-8") as f:
        text = f.read()
    body = text[text.index("ALTER PROCEDURE"):].rstrip()
    if body.endswith("GO"):
        body = body[:-2]
    idle = [
        "DBMIRROR_DBM_EVENT", "DBMIRROR_EVENTS_QUEUE", "DBMIRROR_WORKER_QUEUE",
        "DBMIRRORING_CMD", "HADR_CLUSAPI_CALL", "HADR_NOTIFICATION_DEQUEUE",
        "KSOURCE_WAKEUP", "PREEMPTIVE_XE_DISPATCHER", "QDS_SHUTDOWN_QUEUE",
    ]
    rows = [
        ("LCK_M_SCH_M", 1, 10000000, 0),
        ("PAGELATCH_EX", 1000000, 300000000, 0),
        ("SOS_SCHEDULER_YIELD", 1000000, 100000000, 100000000),
    ] + [(w, 1, 100000000000, 0) for w in idle]
    values = ", ".join(
        "(N'%s', CONVERT(bigint, %d), CONVERT(bigint, %d), CONVERT(bigint, %d), CONVERT(bigint, %d))"
        % (w, c, t, t, sig) for w, c, t, sig in rows)
    for alias in ("dows", "osw"):
        body = body.replace(
            "FROM sys.dm_os_wait_stats AS %s" % alias,
            "FROM (VALUES %s) AS %s (wait_type, waiting_tasks_count, wait_time_ms,"
            " max_wait_time_ms, signal_wait_time_ms)" % (values, alias))
    body = re.sub(r"ALTER PROCEDURE\s+dbo\.sp_PerfCheck(?![A-Za-z_])",
                  "CREATE OR ALTER PROCEDURE dbo.%s" % name, body, count=1)
    uptime = re.compile(r"@uptime_ms\s*=.*?FROM\s+sys\.dm_os_sys_info\s+AS\s+osi;", re.S)
    body = uptime.sub(lambda _m: "@uptime_ms = CONVERT(bigint, 30) * 86400000;", body, count=1)
    tmp = os.path.join(tempfile.mkdtemp(prefix="pc_waittext_"), "scratch.sql")
    with open(tmp, "w", encoding="utf-8") as f:
        f.write("SET QUOTED_IDENTIFIER ON;\nGO\n" + body + "\nGO\n")
    try:
        cmd = _sqlcmd_prefix() + ["-S", server, "-U", "sa", "-P", password, "-d", "master", "-b", "-i", tmp]
        r = subprocess.run(cmd, capture_output=True, timeout=300)
        R.check(grp, "setup: scratch proc created", r.returncode == 0,
                (r.stdout or b"").decode("utf-8", errors="replace")[:200])
        out, err = _sqlcmd(server, password, "EXECUTE dbo.%s;" % name)
        errors = find_sql_errors(out + chr(10) + err)
        R.check(grp, "a 10,000,000 ms average wait does not overflow",
                not errors and "averaging 10000000.00 ms" in out, str(errors))
        latch = [x for x in parse_result_rows(out) if x[0] == "6001" and "PAGELATCH_EX" in x[6]]
        R.check(grp, "page latch waits are not called tempdb contention",
                len(latch) == 1 and latch[0][4] == "Page Latch Waits"
                and "do not say which database" in latch[0][7], str(latch))
        R.check(grp, "idle waits are left out of the signal wait ratio",
                re.search(r"^Signal Wait Ratio\t24\.39%", out, re.M) is not None,
                str(re.findall(r"^Signal Wait Ratio.*", out, re.M)))
        check_2010 = [x for x in parse_result_rows(out) if x[0] == "2010"]
        R.check(grp, "check 2010, where it can fire, says 'possible'",
                all("Possible" in x[4] and "Possible" in x[7] for x in check_2010), str(check_2010))
    finally:
        _sqlcmd(server, password, "DROP PROCEDURE IF EXISTS dbo.%s;" % name, headers=False)
        try:
            os.remove(tmp)
            os.rmdir(os.path.dirname(tmp))
        except OSError:
            pass


def long_name_and_query_store_tests(server, password, R):
    """A database name over 80 characters in the I/O stall label, and Query
    Store settings of 0, which mean off or no limit rather than too low."""
    grp = "NameAndQueryStore"
    db = "perfcheck_test_" + "x" * 100
    drop = (
        "SET NOCOUNT ON; IF DB_ID('%s') IS NOT NULL BEGIN "
        "ALTER DATABASE [%s] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; "
        "DROP DATABASE [%s]; END;" % (db, db, db)
    )
    out, err = _sqlcmd(server, password, drop + " CREATE DATABASE [%s];" % db)
    R.check(grp, "setup: scratch database created", not find_sql_errors(out + err),
            str(find_sql_errors(out + err)))
    scoped = "@database_name = N'%s'" % db
    query_store = (
        "ALTER DATABASE [%s] SET QUERY_STORE = ON; "
        "ALTER DATABASE [%s] SET QUERY_STORE (OPERATION_MODE = READ_WRITE, "
        "MAX_STORAGE_SIZE_MB = 1000, CLEANUP_POLICY = (STALE_QUERY_THRESHOLD_DAYS = %d), "
        "MAX_PLANS_PER_QUERY = %d);"
    )
    try:
        # The I/O stall row needs over 1,000 reads or writes: each insert is a log write.
        _sqlcmd(server, password,
                "SET NOCOUNT ON; USE [%s]; CREATE TABLE dbo.t (i integer); DECLARE @i integer = 0; "
                "WHILE @i < 1100 BEGIN INSERT dbo.t VALUES (@i); SET @i += 1; END;" % db)
        out, err = run_perfcheck(server, password, scoped + ", @slow_read_ms = 0, @slow_write_ms = 0")
        errors = find_sql_errors(out + chr(10) + err)
        R.check(grp, "long database name in the I/O stall label does not fail",
                not errors and "Database I/O Stall: " + db in out, str(errors))
        for days, plans, expected in ((0, 0, False), (1, 200, True), (30, 1, True)):
            _sqlcmd(server, password, query_store % (db, db, days, plans))
            out, err = run_perfcheck(server, password, scoped)
            found = find_db_finding(parse_result_rows(out), "Query Store Suboptimal Configuration", db)
            R.check(grp, "7012 with %d days and %d plans is %s" % (days, plans, "raised" if expected else "not raised"),
                    (found is not None) == expected, str(found))
    finally:
        _sqlcmd(server, password, drop)
        R.check(grp, "cleanup: scratch database dropped",
                not DB_marker(server, password, db), "scratch database still exists")


def linux_path_tests(server, password, R):
    """The storage location and file name expressions, taken from the source and
    run against sample paths, since the test servers cannot show every kind."""
    grp = "Paths"
    src = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "sp_PerfCheck.sql")
    with open(src, encoding="utf-8") as f:
        text = f.read()
    location = re.search(r"drive_location =\s+(CASE.*?END),\s+physical_name = ", text, re.S)
    split = re.search(r"(RIGHT\s+\(\s+i\.physical_name,\s+CHARINDEX.*?- 1\s+\))\s+END \+", text, re.S)
    R.check(grp, "setup: expressions found in source", bool(location and split), "not found")
    if not (location and split):
        return
    sql = (
        "SET NOCOUNT ON; SELECT v.p, l.drive_location, f.file_name "
        "FROM (VALUES (N'/var/opt/mssql/data/a.mdf'), (N'/vol2/b.ndf'), (N'/c.ldf'), (N'D:\\data\\d.mdf')) AS v (p) "
        "CROSS APPLY (SELECT drive_location = %s FROM (VALUES (v.p)) AS mf (physical_name)) AS l "
        "CROSS APPLY (SELECT file_name = %s FROM (VALUES (v.p)) AS i (physical_name)) AS f;"
    ) % (location.group(1).replace("''", "'"), split.group(1))
    out, err = _sqlcmd(server, password, sql, headers=False)
    got = [line.split("\t")[1:] for line in out.splitlines() if "\t" in line]
    want = [["/var/opt/mssql/data", "a.mdf"], ["/vol2", "b.ndf"], ["/", "c.ldf"], ["D:", "d.mdf"]]
    R.check(grp, "Linux locations are directories; Windows locations are unchanged", got == want,
            str(got) + err[:200])


def databases_tests(server, password, R):
    """The per-database checks: read-only databases, snapshots, system databases,
    a database made again under its old name, growth that is off, and settings
    that have more than one problem."""
    grp = "Databases"
    prefix = "perfcheck_test_databases_"
    a, b, ro, ro_off, snap, held = (prefix + x for x in ("a", "b", "ro", "ro_off", "snap", "held"))

    def sql(text, headers=False):
        out, err = _sqlcmd(server, password, "SET NOCOUNT ON; " + text, headers=headers)
        return out, find_sql_errors(out + "\n" + err)

    def setup(name, text):
        errors = sql(text)[1]
        R.check(grp, "setup: " + name, not errors, str(errors))

    def scalar(text):
        return sql(text)[0].strip()

    def drop(db):
        sql("DECLARE @k nvarchar(max) = N''; SELECT @k += N'KILL ' + CONVERT(nvarchar(11), s.session_id) + N';' "
            "FROM sys.dm_exec_sessions AS s WHERE s.database_id = DB_ID('%s') AND s.session_id <> @@SPID; "
            "EXECUTE (@k); "
            "IF DB_ID('%s') IS NOT NULL DROP DATABASE [%s];" % (db, db, db))
        if DB_marker(server, password, db):
            time.sleep(1)
            sql("ALTER DATABASE [%s] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [%s];" % (db, db))

    def run(db=None):
        out, err = run_perfcheck(server, password, "@database_name = N'%s'" % db if db else "")
        errors = find_sql_errors(out + "\n" + err)
        rows = parse_result_rows(out)
        errors += [x[7] for x in rows if x[0] == "9993" and x[5].startswith(prefix)]
        R.check(grp, "run on %s: no SQL error" % (db or "all databases"), not errors, str(errors))
        return rows

    def found(rows, check_id, db):
        return [x for x in rows if x[0] == str(check_id) and x[5] == db]

    def settings(db, size, dop):
        return (
            "ALTER DATABASE [%s] SET QUERY_STORE = ON; "
            "ALTER DATABASE [%s] SET QUERY_STORE (OPERATION_MODE = READ_WRITE, MAX_STORAGE_SIZE_MB = %d); "
            "EXECUTE [%s].sys.sp_executesql N'ALTER DATABASE SCOPED CONFIGURATION SET MAXDOP = %d;';"
            % (db, db, size, db, dop))

    major = int(scalar("SELECT CONVERT(integer, SERVERPROPERTY('ProductMajorVersion'));"))
    holder = None
    everything = (snap, a, b, ro, ro_off, held)
    for db in everything:
        drop(db)
    try:
        # ---- A database made again under its old name, whose id another one took
        setup("database A", "CREATE DATABASE [%s];" % a)
        setup("settings of A", settings(a, 101, 3))
        old_id = scalar("SELECT DB_ID('%s');" % a)
        run(a)
        drop(a)
        setup("database B", "CREATE DATABASE [%s];" % b)
        setup("settings of B", settings(b, 102, 5))
        setup("database A again", "CREATE DATABASE [%s];" % a)
        setup("new settings of A", settings(a, 103, 7))
        if scalar("SELECT DB_ID('%s');" % b) != old_id:
            print("  skipped: B did not take the old id of A")
        else:
            rows = run(a)
            store, dop = found(rows, 7012, a), [x for x in found(rows, 7020, a) if x[6] == "MAXDOP"]
            R.check(grp, "7012 reads the new database, not the one with the old id",
                    len(store) == 1 and "(103 MB)" in store[0][7], str(store))
            R.check(grp, "7020 reads the new database, not the one with the old id",
                    len(dop) == 1 and "MAXDOP: 7" in dop[0][7], str(dop))

        # ---- Two Query Store problems, a secondary value, growth of 0 percent
        setup("two Query Store problems",
              "ALTER DATABASE [%s] SET QUERY_STORE (SIZE_BASED_CLEANUP_MODE = OFF);" % a)
        setup("MAXDOP for the secondary only",
              "EXECUTE [%s].sys.sp_executesql N'ALTER DATABASE SCOPED CONFIGURATION SET MAXDOP = 0; "
              "ALTER DATABASE SCOPED CONFIGURATION FOR SECONDARY SET MAXDOP = 4; "
              "ALTER DATABASE SCOPED CONFIGURATION FOR SECONDARY SET LEGACY_CARDINALITY_ESTIMATION = OFF;';" % a)
        growth = "ALTER DATABASE [%s] MODIFY FILE (NAME = N'%s', FILEGROWTH = %s);"
        setup("growth of 10 percent",
              growth % (a, a, "10%") + growth % (a, a + "_log", "10%") + "ALTER DATABASE [%s] SET ALLOW_SNAPSHOT_ISOLATION ON;" % a)
        rows = run(a)
        store = found(rows, 7012, a)
        R.check(grp, "7012 is one row that names both problems",
                len(store) == 1 and store[0][7].startswith("Query Store max size")
                and "Size-based cleanup is disabled" in store[0][7], str(store))
        scoped = found(rows, 7020, a)
        R.check(grp, "7020 reports a value set only for the secondary",
                len([x for x in scoped if x[6] == "MAXDOP" and "MAXDOP: 0 (Secondary: 4)" in x[7]]) == 1, str(scoped))
        R.check(grp, "7020 leaves out a secondary value that is the default",
                not [x for x in scoped if x[6] == "LEGACY_CARDINALITY_ESTIMATION"], str(scoped))
        R.check(grp, "7101 and 7102 report growth of 10 percent",
                len(found(rows, 7101, a)) == 1 and len(found(rows, 7102, a)) == 1, str(rows)[:300])
        if major >= 15:
            R.check(grp, "7009 is reported for a user database with snapshot isolation",
                    len(found(rows, 7009, a)) == 1, "no 7009 row")
        else:
            print("  skipped: check 7009 needs SQL Server 2019")
        setup("growth of 0 percent", growth % (a, a, "0%") + growth % (a, a + "_log", "0%"))
        rows = run(a)
        R.check(grp, "7101 and 7102 do not report growth that is off",
                found(rows, 7012, a) and not found(rows, 7101, a) and not found(rows, 7102, a),
                str(found(rows, 7101, a) + found(rows, 7102, a)))
        if major >= 16:
            off = found(rows, 7103, a)
            R.check(grp, "7103 reports a log file with growth of 0 percent",
                    len(off) == 1 and "auto-growth turned off" in off[0][7], str(off))
        else:
            print("  skipped: check 7103 needs SQL Server 2022")

        # ---- Read-only databases, with Query Store on and off
        for db, state in ((ro, "ON"), (ro_off, "OFF")):
            setup("read-only database, Query Store " + state,
                  "CREATE DATABASE [%s]; ALTER DATABASE [%s] SET AUTO_SHRINK ON; "
                  "ALTER DATABASE [%s] SET QUERY_STORE = %s; "
                  "ALTER DATABASE [%s] SET READ_ONLY WITH ROLLBACK IMMEDIATE;" % (db, db, db, state, db))
            rows = run(db)
            R.check(grp, "read-only, Query Store %s: 7001 is there, and 7006, 7009 and 7011 are not" % state,
                    found(rows, 7001, db) and not any(found(rows, c, db) for c in (7006, 7009, 7011)),
                    str([x[:8] for x in rows if x[5] == db]))

        # ---- System databases
        for db in ("master", "msdb"):
            rows = run(db)
            R.check(grp, "7009 is not reported for " + db, not found(rows, 7009, db), str(found(rows, 7009, db)))

        # ---- A snapshot, and a SINGLE_USER database that another session holds
        setup("snapshot",
              "ALTER DATABASE [%s] SET AUTO_SHRINK ON; DECLARE @s nvarchar(max) = "
              "(SELECT N'CREATE DATABASE [%s] ON (NAME = N''' + mf.name + N''', FILENAME = N''' + mf.physical_name "
              "+ N'.ss'') AS SNAPSHOT OF [%s];' FROM sys.master_files AS mf "
              "WHERE mf.database_id = DB_ID('%s') AND mf.type = 0); EXECUTE (@s);" % (b, snap, b, b))
        setup("database to hold", "CREATE DATABASE [%s]; ALTER DATABASE [%s] SET AUTO_SHRINK ON;" % (held, held))
        holder = subprocess.Popen(
            _sqlcmd_prefix() + ["-S", server, "-U", "sa", "-P", password, "-d", held, "-Q",
                                "ALTER DATABASE [%s] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; "
                                "WAITFOR DELAY '00:02:00';" % held],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        waiting = ("SELECT COUNT(*) FROM sys.dm_exec_requests AS r "
                   "WHERE r.database_id = DB_ID('%s') AND r.wait_type = N'WAITFOR';" % held)
        for _ in range(40):
            if scalar(waiting) == "1":
                break
            time.sleep(0.5)
        R.check(grp, "setup: another session holds the database", scalar(waiting) == "1", "not held")
        rows = run()
        R.check(grp, "a default run reports the source and not its snapshot",
                found(rows, 7001, b) and not [x for x in rows if x[5] == snap and x[0].startswith("7")],
                str([x[:6] for x in rows if x[5] in (b, snap)]))
        R.check(grp, "a held SINGLE_USER database gets 7001 and 7003 beside its 9994 row, and no other check",
                sorted(x[0] for x in rows if x[5] == held and x[0][0] in "79") == ["7001", "7003", "9994"],
                str([x[:8] for x in rows if x[5] == held]))
        rows = run(snap)
        R.check(grp, "a snapshot that is named is checked", len(found(rows, 7001, snap)) == 1, "no 7001 row")
    finally:
        for db in everything:
            drop(db)
        if holder is not None:
            holder.kill()
            holder.wait()
        left = [db for db in everything if DB_marker(server, password, db)]
        R.check(grp, "cleanup: databases dropped", not left, str(left))

    # ---- readonly_reason is a set of bits: the statement of 7011 on made-up rows
    src = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "sp_PerfCheck.sql")
    with open(src, encoding="utf-8") as f:
        text = f.read()
    statement = re.search(r"SELECT\s+check_id = 7011,.*?;(?=';)", text, re.S)
    R.check(grp, "setup: the statement of 7011 is in the source", statement is not None, "not found")
    if statement is None:
        return
    made_up = ", ".join(
        "(2, N'READ_WRITE', %d, N'STATE', %d, 100, 100)" % (state, reason)
        for state, reason in ((1, 0), (1, 1), (3, 1), (1, 3), (1, 8), (1, 65544), (1, 65537), (1, 1048576)))
    statement = statement.group(0).replace("''", "'").replace("@current_database_name,", "qso.readonly_reason,")
    statement = statement.replace(
        "' + QUOTENAME(@current_database_name) + N'.sys.database_query_store_options AS qso",
        "(VALUES %s) AS qso (desired_state, desired_state_desc, actual_state, actual_state_desc, "
        "readonly_reason, current_storage_size_mb, max_storage_size_mb)" % made_up)
    out, errors = sql(statement)
    got = {}
    for line in out.splitlines():
        x = line.split("\t")
        if x[0] == "7011":
            got.setdefault(int(x[4]), []).append(x[5].split("(STATE).", 1)[-1].strip())
    read_only, single = "Database is in read-only mode.", "Database is in single user mode."
    want = {
        0: ["No specific reason identified."],
        1: [read_only],
        3: [read_only + " " + single],
        65537: [read_only + " Query Store has reached maximum size: 100 of 100 MB."],
        1048576: ["Unknown reason code: 1048576."],
    }
    R.check(grp, "7011 names each reason, and leaves out secondaries and read-only databases",
            not errors and got == want, "%s %s" % (got, errors))


def rights_tests(server, password, R):
    """Skipped checks leave a row, a run inside a transaction survives a
    database that does not open, and the caller's SET options change nothing."""
    grp = "Rights"
    db = "perfcheck_test_rights_db"
    login = "perfcheck_test_rights_login"
    drop = (
        "SET NOCOUNT ON; DROP USER IF EXISTS [%s]; "
        "IF SUSER_ID('%s') IS NOT NULL DROP LOGIN [%s]; "
        "IF DB_ID('%s') IS NOT NULL BEGIN "
        "ALTER DATABASE [%s] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; "
        "DROP DATABASE [%s]; END;" % (login, login, login, db, db, db)
    )
    as_login = "SET NOCOUNT ON; EXECUTE AS LOGIN = N'%s'; " % login
    proc = "EXECUTE dbo.sp_PerfCheck; "
    sessions = []

    def run(sql):
        out, err = _sqlcmd(server, password, sql)
        return out, any_sql_errors(out + chr(10) + err), parse_result_rows(out)

    def start(sql):
        # A session that stays open. Killing its sqlcmd ends it.
        sessions.append(subprocess.Popen(
            _sqlcmd_prefix() + ["-S", server, "-U", "sa", "-P", password, "-d", "master", "-Q", sql],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL))

    def wait_for(sql):
        for _ in range(60):
            if "YES" in _sqlcmd(server, password, "SET NOCOUNT ON; IF EXISTS (%s) SELECT 'YES';" % sql,
                                headers=False)[0]:
                return True
            time.sleep(0.25)
        return False

    def in_transactions(who):
        # The procedure turns IMPLICIT_TRANSACTIONS off for its run, so it leaves none open.
        for label, begin, state in (("open", "BEGIN TRANSACTION; ", 1),
                                    ("implicit", "SET IMPLICIT_TRANSACTIONS ON; ", 0),
                                    ("XACT_ABORT", "SET XACT_ABORT ON; BEGIN TRANSACTION; ", 1)):
            out, errors, rows = run(as_login + begin + proc +
                                    "SELECT 'state ' + CONVERT(varchar(5), XACT_STATE()); "
                                    "IF @@TRANCOUNT > 0 ROLLBACK;")
            R.check(grp, "%s: an %s transaction gets results and ends in state %d" % (who, label, state),
                    not errors and SERVER_INFO_MARKER in out and "state %d" % state in out
                    and find_db_finding(rows, "Database Not Checked", db) is not None, str(errors))

    _sqlcmd(server, password, drop)
    try:
        # The login's random password is never printed or written to a file.
        _, errors, _ = run(
            "SET NOCOUNT ON; CREATE DATABASE [%s]; CREATE LOGIN [%s] WITH PASSWORD = N'%sAa!'; "
            "CREATE USER [%s] FOR LOGIN [%s]; GRANT EXECUTE ON dbo.sp_PerfCheck TO [%s]; "
            % (db, login, uuid.uuid4(), login, login, login))
        R.check(grp, "setup: scratch database and login created", not errors, str(errors))

        # No VIEW SERVER STATE: one row names what did not run.
        _, errors, rows = run(as_login + proc)
        skipped = [r for r in rows if r[0] == "9992"]
        R.check(grp, "without VIEW SERVER STATE there is one row for the skipped server checks",
                not errors and len(skipped) == 1, str(errors) + str(skipped))
        text = skipped[0][7] if skipped else ""
        R.check(grp, "that row names the checks and the GRANT",
                all(w in text for w in ("waits", "stolen memory", "deadlocks", "memory dumps", "memory grants",
                                        "offline CPUs", "file latency", "security token cache",
                                        "GRANT VIEW SERVER STATE TO [%s];" % login)), text)

        out, _ = _sqlcmd(server, password,
                         "SET NOCOUNT ON; SELECT CONVERT(integer, SERVERPROPERTY('ProductMajorVersion'));", headers=False)
        version = out.split()[0]
        in_transactions("without VIEW SERVER STATE")
        if int(version) >= 16:
            run("GRANT VIEW SERVER PERFORMANCE STATE TO [%s];" % login)
            _, errors, rows = run(as_login + proc)
            skipped = [r for r in rows if r[0] == "9992"]
            R.check(grp, "VIEW SERVER PERFORMANCE STATE alone is not VIEW SERVER STATE, but reads file latency",
                    not errors and len(skipped) == 1 and "file latency" not in skipped[0][7]
                    and not [r for r in rows if r[0] == "9996" and "Unable to collect" in r[7]],
                    str(errors) + str(skipped))
            run("GRANT VIEW SERVER SECURITY STATE TO [%s];" % login)
            _, errors, rows = run(as_login + proc)
            R.check(grp, "with VIEW SERVER SECURITY STATE too, no server check is skipped",
                    not errors and rows and not [r for r in rows if r[0] == "9992"], str(errors))
            in_transactions("with both of those permissions")
            run("REVOKE VIEW SERVER SECURITY STATE TO [%s]; REVOKE VIEW SERVER PERFORMANCE STATE TO [%s];"
                % (login, login))
        else:
            print("  [SKIP] %s: VIEW SERVER PERFORMANCE STATE needs SQL Server 2022" % grp)

        # A database this login cannot open.
        run("GRANT VIEW SERVER STATE TO [%s];" % login)
        _, errors, rows = run(as_login + proc)
        row = find_db_finding(rows, "Database Not Checked", db)
        R.check(grp, "a database without access gets a 9994 row, from a test and not from an error",
                not errors and row is not None and row[0] == "9994" and "no access to it" in row[7],
                str(errors) + str(row))
        R.check(grp, "with VIEW SERVER STATE there is no row for skipped server checks",
                not [r for r in rows if r[0] == "9992"], "9992 present")
        unseen = "does not have VIEW ANY DATABASE"
        R.check(grp, "with VIEW ANY DATABASE there is no row about unseen databases",
                not [r for r in rows if unseen in r[7]], "row present")
        in_transactions("with VIEW SERVER STATE")

        run("DENY VIEW ANY DATABASE TO [%s];" % login)
        _, errors, rows = run(as_login + proc)
        rows = [r for r in rows if r[0] == "9994" and unseen in r[7]]
        R.check(grp, "without VIEW ANY DATABASE one 9994 row says that databases may be missing",
                not errors and len(rows) == 1, str(errors) + str(rows))

        # SET options of the caller.
        # A quiet server can have two findings, so count the lines of the whole output:
        # the server information has many more rows than the limit on every server.
        plain = len(run(proc)[0].splitlines())
        out, errors, rows = run("SET ROWCOUNT 2; " + proc +
                                "SELECT 'cut' FROM sys.all_objects AS o;")
        R.check(grp, "SET ROWCOUNT does not cut the results",
                not errors and SERVER_INFO_MARKER in out and len(out.splitlines()) >= plain - 3,
                "%s %d of %d lines" % (errors, len(out.splitlines()), plain))
        R.check(grp, "SET ROWCOUNT of the caller is back after the run",
                len(re.findall(r"^cut\s*$", out, re.M)) == 2, out[-200:])
        out, errors, _ = run("SET NUMERIC_ROUNDABORT ON; " + proc +
                             "SELECT 'roundabort ' + CONVERT(varchar(5), @@OPTIONS & 8192);")
        R.check(grp, "SET NUMERIC_ROUNDABORT ON does not end the run, and is back after it",
                not errors and SERVER_INFO_MARKER in out and "roundabort 8192" in out, str(errors))

        # An ALTER DATABASE that waits for exclusive use of a database.
        start("USE [%s]; BEGIN TRANSACTION; CREATE TABLE dbo.t (i integer); WAITFOR DELAY '00:01:00';" % db)
        ready = wait_for("SELECT 1/0 FROM sys.dm_tran_locks AS l WHERE l.resource_type = 'OBJECT' "
                         "AND l.resource_database_id = DB_ID('%s')" % db)
        start("ALTER DATABASE [%s] SET READ_ONLY;" % db)
        ready = ready and wait_for(
            "SELECT 1/0 FROM sys.dm_tran_locks AS l WHERE l.resource_type = 'DATABASE' AND l.request_mode = 'X' "
            "AND l.request_status IN ('WAIT', 'CONVERT') AND l.resource_database_id = DB_ID('%s')" % db)
        R.check(grp, "setup: an ALTER DATABASE waits", ready, "no waiting X lock")
        began = time.monotonic()
        _, errors, rows = run(proc)
        took = time.monotonic() - began
        row = find_db_finding(rows, "Database Not Checked", db)
        R.check(grp, "a database behind a waiting ALTER DATABASE is skipped, with a 9994 row",
                not errors and row is not None and "DROP DATABASE is waiting" in row[7] and took < 45,
                "%s %s %.0f s" % (errors, row, took))
    finally:
        # The waiting ALTER DATABASE goes first, so that it never gets its lock.
        for session in reversed(sessions):
            session.kill()
            session.wait()
            wait_for("SELECT 1 WHERE NOT EXISTS (SELECT 1/0 FROM sys.dm_tran_locks AS l "
                     "WHERE l.resource_type = 'DATABASE' AND l.request_mode = 'X' "
                     "AND l.resource_database_id = DB_ID('%s'))" % db)
        out, err = _sqlcmd(server, password, drop)
        R.check(grp, "cleanup: scratch database and login dropped",
                not any_sql_errors(out + err) and not DB_marker(server, password, db),
                str(any_sql_errors(out + err)))


def waits_tests(server, password, R):
    """Wait percentages, signal waits, page latches, stolen memory and deadlocks,
    from a scratch copy of the proc that reads made-up waits, counters and uptime
    from tables in a scratch database."""
    grp = "Waits"
    # A new name for each run: SQL Server 2016 can keep a plan for the CREATE TABLE batch that
    # has the id of the dropped database, and then fails with error 615.
    db = "perfcheck_test_waits_db_" + uuid.uuid4().hex[:8]
    name = "perfcheck_test_waits_proc"
    src = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "sp_PerfCheck.sql")
    with open(src, encoding="utf-8") as f:
        text = f.read()
    body = text[text.index("ALTER PROCEDURE"):].rstrip()
    if body.endswith("GO"):
        body = body[:-2]
    body = re.sub(r"ALTER PROCEDURE\s+dbo\.sp_PerfCheck(?![A-Za-z_])",
                  "CREATE OR ALTER PROCEDURE dbo.%s" % name, body, count=1)
    body = body.replace("sys.dm_os_wait_stats AS", db + ".dbo.waits AS")
    body = body.replace("sys.dm_os_performance_counters AS", db + ".dbo.counters AS")
    made_up = ("sqlserver_start_time", "ms_ticks", "sqlserver_start_time_ms_ticks")
    real = sorted(set(re.findall(r"\bosi\.(\w+)", body)) - set(made_up))
    body = body.replace(
        "sys.dm_os_sys_info AS osi",
        "(SELECT %s sqlserver_start_time = DATEADD(SECOND, -u.wall_s, SYSDATETIME()), "
        "ms_ticks = u.tick_s * CONVERT(bigint, 1000), sqlserver_start_time_ms_ticks = CONVERT(bigint, 0) "
        "FROM sys.dm_os_sys_info AS s CROSS JOIN %s.dbo.uptime AS u) AS osi"
        % ("".join("s.%s, " % c for c in real), db))
    # Check 2010 also depends on the CPUs and tempdb files of the test server.
    body, found = re.subn(r"(/\*\s+Check for possible TempDB allocation contention)",
                          r"SELECT @tempdb_data_file_count = 1, @processors = 8; \1", body)
    R.check(grp, "setup: check 2010 found in source", found == 1, str(found))
    # The advice for THREADPOOL depends on MAXDOP, which must not change on the test server.
    body, found = re.subn(r"CONVERT\(integer, c\.value_in_use\)", "CONVERT(integer, SESSION_CONTEXT(N'maxdop'))", body)
    R.check(grp, "setup: MAXDOP of the wait checks found in source", found == 1, str(found))
    drop = ("SET NOCOUNT ON; DROP PROCEDURE IF EXISTS dbo.%s; IF DB_ID('%s') IS NOT NULL BEGIN "
            "ALTER DATABASE [%s] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [%s]; END;"
            % (name, db, db, db))
    tmp = os.path.join(tempfile.mkdtemp(prefix="pc_waits_"), "scratch.sql")
    with open(tmp, "w", encoding="utf-8") as f:
        f.write("SET QUOTED_IDENTIFIER ON;\nGO\n" + body + "\nGO\n")

    hour = 3600
    clock = ("DIRTY_PAGE_POLL", "REQUEST_FOR_DEADLOCK_SEARCH", "SQLTRACE_INCREMENTAL_FLUSH_SLEEP")

    def background(seconds, names=clock):
        return [(w, 1000, seconds * 1000, 0) for w in names]

    def run(waits, wall_s, tick_s=None, memory=(1, 32, 32), deadlocks=0, maxdop=8, parameters=""):
        """Returns the server info text, and the details and priority by check id."""
        gb = 1024 * 1024
        counters = [("Memory Manager", "%s Server Memory (KB)" % c, "", v * gb)
                    for c, v in zip(("Stolen", "Target", "Total"), memory)]
        counters.append(("Locks", "Number of Deadlocks/sec", "_Total", deadlocks))
        out, err = _sqlcmd(server, password, (
            "SET NOCOUNT ON; TRUNCATE TABLE {0}.dbo.waits; TRUNCATE TABLE {0}.dbo.counters; "
            "TRUNCATE TABLE {0}.dbo.uptime; INSERT {0}.dbo.uptime VALUES ({1}, {2}); "
            "INSERT {0}.dbo.waits VALUES {3}; INSERT {0}.dbo.counters VALUES {4}; "
            "EXECUTE sys.sp_set_session_context N'maxdop', {6}; EXECUTE dbo.{5} {7};").format(
                db, wall_s, wall_s if tick_s is None else tick_s,
                ", ".join("(N'%s', %d, %d, 0, %d)" % w for w in waits),
                ", ".join("(N'SQLServer:%s', N'%s', N'%s', %d)" % c for c in counters), name, maxdop, parameters))
        errors = find_sql_errors(out + chr(10) + err)
        R.check(grp, "run: no severe SQL error, and it runs to the end",
                not errors and SERVER_INFO_MARKER in out, str(errors) + err[:200])
        rows = {}
        for x in parse_result_rows(out):
            rows.setdefault(x[0], []).append((x[1], x[7]))
        return out, rows

    def info(out, label):
        m = re.search(r"^%s\t(.*?)\s*$" % re.escape(label), out, re.M)
        return m.group(1) if m else None

    try:
        _sqlcmd(server, password, drop)
        out, err = _sqlcmd(server, password, "CREATE DATABASE [%s];" % db)
        out2, err2 = _sqlcmd(server, password, (
            "CREATE TABLE {0}.dbo.waits (wait_type nvarchar(60) COLLATE DATABASE_DEFAULT NOT NULL, "
            "waiting_tasks_count bigint NOT NULL, wait_time_ms bigint NOT NULL, "
            "max_wait_time_ms bigint NOT NULL, signal_wait_time_ms bigint NOT NULL); "
            "CREATE TABLE {0}.dbo.counters (object_name nvarchar(128) NOT NULL, counter_name nvarchar(128) NOT NULL, "
            "instance_name nvarchar(128) NULL, cntr_value bigint NOT NULL); "
            "CREATE TABLE {0}.dbo.uptime (wall_s integer NOT NULL, tick_s integer NOT NULL);").format(db))
        errors = find_sql_errors(out + err + out2 + err2)
        R.check(grp, "setup: scratch database created", not errors, str(errors))
        cmd = _sqlcmd_prefix() + ["-S", server, "-U", "sa", "-P", password, "-d", "master", "-b", "-i", tmp]
        r = subprocess.run(cmd, capture_output=True, timeout=300)
        R.check(grp, "setup: scratch proc created", r.returncode == 0,
                (r.stdout or b"").decode("utf-8", errors="replace")[:200])

        # Up 100 hours, cleared 5 hours ago: 1.5 hours of waits are 30%, not 1.5%.
        load = [("LCK_M_X", 1000000, 5400000, 0), ("SOS_SCHEDULER_YIELD", 1000000, 5400000, 5400000),
                ("PAGELATCH_EX", 1000000, 360000, 0)]
        since = "the time since the wait statistics were cleared"
        out, rows = run(background(5 * hour) + load, 100 * hour)
        R.check(grp, "cleared: the server info says about when",
                (info(out, "Wait Statistics Cleared") or "").startswith("About 5.0 hours ago"),
                str(info(out, "Wait Statistics Cleared")))
        R.check(grp, "cleared: 6001 uses the time since then",
                any("LCK_M_X accounts for 30.00%% of %s (" % since in d for _p, d in rows.get("6001", [])),
                str(rows.get("6001")))
        R.check(grp, "cleared: 6102 uses the time since then",
                "30.00%% of %s." % since in str(rows.get("6102")), str(rows.get("6102")))
        R.check(grp, "cleared: 2010 uses the time since then",
                "2.00%% of %s)" % since in str(rows.get("2010")), str(rows.get("2010")))

        # Cleared 3 seconds ago: 3 seconds of waits are 5% of a minute, not 100% of 3 seconds.
        out, rows = run(background(3) + [("LCK_M_X", 10, 3000, 0)], 100 * hour)
        R.check(grp, "just cleared: percentages use at least a minute",
                (info(out, "Wait Statistics Cleared") or "").startswith("Less than 1 minute ago")
                and not re.search(r"accounts for \d{3,}", str(rows.get("6001"))),
                str(info(out, "Wait Statistics Cleared")) + str(rows.get("6001")))

        # Everything that must not look like a clear. The same waits are 1.5% of the uptime.
        for label, waits, wall, tick in (
                ("waits as old as the server", background(100 * hour), 100 * hour, None),
                ("just over 90% of the uptime", background(91 * hour), 100 * hour, None),
                ("a slow start", background(200), 480, None),
                ("a clock moved forward", background(100 * hour), 200 * hour, 100 * hour),
                ("no background waits", [], 100 * hour, None),
                ("only one background wait", background(5 * hour, clock[:1]), 100 * hour, None)):
            out, rows = run(waits + load, wall, tick)
            R.check(grp, "not cleared: %s" % label,
                    "Wait Statistics Cleared" not in out and "were cleared" not in out, info(out, "Wait Statistics Cleared"))
        R.check(grp, "not cleared: 2010 stays quiet at 0.1% of uptime", "2010" not in rows, str(rows.get("2010")))

        # Signal waits: 5 seconds in a day, then 1.2% of a day.
        out, rows = run([("SOS_SCHEDULER_YIELD", 1000, 5000, 5000)], 24 * hour)
        ratio = info(out, "Signal Wait Ratio") or ""
        R.check(grp, "6101: an idle server has no finding", "6101" not in rows, str(rows.get("6101")))
        R.check(grp, "6101: an idle server has no CPU pressure in the row",
                ratio.startswith("100.00%") and "pressure" not in ratio, ratio)
        out, rows = run([("SOS_SCHEDULER_YIELD", 1000, 1036800, 1036800)], 24 * hour)
        R.check(grp, "6101: signal waits over 1% of uptime are still High",
                rows.get("6101", [("", "")])[0][0] == "20" and "CPU pressure detected" in out, str(rows.get("6101")))

        R.check(grp, "a run has no warning about NULLs in an aggregate", "Null value is eliminated" not in out, out[-300:])

        # Average waits keep their decimals.
        out, rows = run([("WRITELOG", 10000000, 9000000, 0)], 24 * hour)
        R.check(grp, "6001: an average wait of 0.9 ms", "averaging 0.90 ms" in str(rows.get("6001")), str(rows.get("6001")))

        # Average waits of 250 ms and more, up 100 hours: 1% is 3,600,000 ms.
        out, rows = run([("LCK_M_U", 13000, 3700000, 0), ("LCK_M_S", 14000, 3500000, 0),
                         ("LCK_M_IX", 15000, 3700000, 0), ("WRITELOG", 14800, 3700000, 0),
                         ("ASYNC_NETWORK_IO", 7400, 3700000, 0), ("CXPACKET", 7400, 3700000, 0),
                         ("LCK_M_SCH_M", 40, 80000, 0), ("LCK_M_IS", 1000, 3700000, 0),
                         ("LCK_M_BU", 1000, 3500000, 0)], 100 * hour)
        got = {d.split()[2]: p for p, d in rows.get("6001", [])}
        R.check(grp, "6001: from 1% of uptime, 250 ms on average is Medium and 1 second is High, for resource waits only",
                got == {"LCK_M_U": "30", "WRITELOG": "30", "LCK_M_IS": "20", "LCK_M_BU": "40", "LCK_M_SCH_M": "40"},
                str(got))
        out, rows = run(background(5 * hour) + [("LCK_M_U", 400, 200000, 0)], 100 * hour)
        R.check(grp, "6001: the 1% is of the time since the wait statistics were cleared",
                [p for p, _d in rows.get("6001", [])] == ["30"], str(rows.get("6001")))
        out, rows = run([("LCK_M_U", 100, 50000, 0)], hour)
        R.check(grp, "6001: 250 ms on average still needs 60 seconds in total", "6001" not in rows, str(rows.get("6001")))
        out, rows = run([("LCK_M_%s" % x, 1000000, 40000000 + i, 0) for i, x in enumerate(
                        ("S", "X", "IS", "IX", "IU", "SIX", "BU", "SCH_S", "SCH_M", "RS_S"))]
                        + [("LCK_M_U", 13000, 3700000, 0)], 100 * hour)
        R.check(grp, "6001: still the ten largest waits",
                len(rows.get("6001", [])) == 10 and "LCK_M_U " not in str(rows.get("6001")), str(rows.get("6001")))

        # SOS_SCHEDULER_YIELD: one row, from 6102 at 25% and more, and from 6001 below that.
        for share, want in ((25, [("6102", "30")]), (60, [("6102", "20")]), (24, [("6001", "30")])):
            out, rows = run([("SOS_SCHEDULER_YIELD", 1000000000, share * 3600000, share * 3600000)], 100 * hour)
            got = [(c, p) for c in ("6001", "6102") for p, d in rows.get(c, []) if "SOS_SCHEDULER_YIELD" in d]
            R.check(grp, "SOS_SCHEDULER_YIELD at %d%% is one row, and 6101 stays" % share,
                    got == want and "6101" in rows, str(rows))

        out, rows = run([("SOS_SCHEDULER_YIELD", 1000000000, 40 * 3600000, 0)], 100 * hour, parameters="@wait_high_pct = 30")
        R.check(grp, "6102: a lower @wait_high_pct applies", [p for p, _d in rows.get("6102", [])] == ["20"], str(rows))

        # Advice by wait type.
        load = [("RESOURCE_SEMAPHORE_QUERY_COMPILE", 1000000, 72000000, 0), ("THREADPOOL", 1000000, 72000000, 0),
                ("RESOURCE_SEMAPHORE", 1000000, 72000000, 0)]
        for dop in (8, 0, 1):
            out, rows = run(load, 100 * hour, maxdop=dop)
            text = {d.split()[2]: d for _p, d in rows.get("6001", [])}
            compiles, workers = text.get("RESOURCE_SEMAPHORE_QUERY_COMPILE", ""), text.get("THREADPOOL", "")
            R.check(grp, "6001: advice for compile memory and worker threads, MAXDOP %d" % dop,
                    "plan reuse" in compiles and "oversized grants" not in compiles
                    and "oversized grants" in text.get("RESOURCE_SEMAPHORE", "")
                    and "blocking chains" in workers and ("parallel" in workers) == (dop != 1), str(text))

        # Page latches in the first hours: 1.4% of 20 minutes is 17 seconds; 0.8% of 40 minutes is 19.2.
        out, rows = run([("PAGELATCH_UP", 1000, 17000, 0)], 1200)
        R.check(grp, "2010: 17 seconds in 20 minutes is found", "2010" in rows, str(rows.keys()))
        out, rows = run([("PAGELATCH_UP", 1000, 19200, 0)], 2400)
        R.check(grp, "2010: 19 seconds in 40 minutes is not", "2010" not in rows, str(rows.get("2010")))

        # Stolen, target and total memory in GB.
        for memory, priority, percent in (((2, 32, 6), None, "6.3"), ((2, 6, 32), None, "6.3"),
                                          ((8, 32, 32), "30", "25.0"), ((12, 32, 32), "20", "37.5")):
            out, rows = run([("WRITELOG", 1, 1, 0)], 24 * hour, memory=memory)
            found = rows.get("6002", [(None, "")])[0]
            row = info(out, "Stolen Memory") or ""
            share = "(%s%% of the memory that SQL Server can use)" % percent
            R.check(grp, "6002: stolen %d, target %d, total %d" % memory,
                    found[0] == priority and share in row and (priority is None or share in found[1]),
                    str(found) + row)

        # Deadlocks: scaled to a day, but only when there were more than 9.
        for total, seconds, priority in ((1, 600, None), (9, 600, None), (10, 600, "20"), (10, 24 * hour, "30")):
            out, rows = run([("WRITELOG", 1, 1, 0)], seconds, deadlocks=total)
            found = rows.get("5103", [(None, "")])[0]
            R.check(grp, "5103: %d deadlocks in %d seconds" % (total, seconds), found[0] == priority, str(found))
    finally:
        out, err = _sqlcmd(server, password, drop)
        R.check(grp, "cleanup: scratch database and proc dropped",
                not find_sql_errors(out + err) and not DB_marker(server, password, db), out + err)
        try:
            os.remove(tmp)
            os.rmdir(os.path.dirname(tmp))
        except OSError:
            pass


def storage_tests(server, password, R):
    """Slow files, sizes and tempdb. A scratch copy of the proc reads made-up
    file statistics, file lists and settings from tables in a scratch database.
    A login with only VIEW SERVER STATE and a real snapshot use the installed proc."""
    grp = "Storage"
    db = "perfcheck_test_storage_db"
    snap = "perfcheck_test_storage_snap"
    name = "perfcheck_test_storage_proc"
    login = "perfcheck_test_storage_login"
    drop = (
        "SET NOCOUNT ON; DROP PROCEDURE IF EXISTS dbo.%s; DROP USER IF EXISTS [%s]; "
        "IF SUSER_ID('%s') IS NOT NULL DROP LOGIN [%s]; "
        "IF DB_ID('%s') IS NOT NULL DROP DATABASE [%s]; "
        "IF DB_ID('%s') IS NOT NULL BEGIN ALTER DATABASE [%s] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; "
        "DROP DATABASE [%s]; END;" % (name, login, login, login, snap, snap, db, db, db)
    )
    src = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "sp_PerfCheck.sql")
    with open(src, encoding="utf-8") as f:
        text = f.read()
    body = text[text.index("ALTER PROCEDURE"):].rstrip()
    if body.endswith("GO"):
        body = body[:-2]
    body = re.sub(r"ALTER PROCEDURE\s+dbo\.sp_PerfCheck(?![A-Za-z_])",
                  "CREATE OR ALTER PROCEDURE dbo.%s" % name, body, count=1)
    body, io_reads = re.subn(r"sys\.dm_io_virtual_file_stats\s*\(.*?\) AS fs",
                             "%s.dbo.io AS fs" % db, body, flags=re.S)
    body = body.replace("tempdb.sys.database_files AS mf", "%s.dbo.temp_files AS mf" % db)
    body = body.replace("sys.master_files AS", "%s.dbo.files AS" % db)
    body = body.replace(
        "sys.dm_os_volume_stats(mf.database_id, mf.file_id)",
        "(SELECT vs.volume_mount_point FROM %s.dbo.volumes AS vs "
        "WHERE vs.database_id = mf.database_id AND vs.file_id = mf.file_id)" % db)
    marker = "/* Get file counts and size range */"
    settings = body.count(marker)
    body = body.replace(marker, "SELECT @processors = st.processors, @pagelatch_wait_hours = 5, "
                        "@pagelatch_ratio_to_uptime = 5 FROM %s.dbo.settings AS st; " % db + marker)
    tables = (
        "USE [%s]; "
        "CREATE TABLE dbo.io (database_id integer, file_id integer, num_of_reads bigint, io_stall_read_ms bigint, "
        "num_of_writes bigint, io_stall_write_ms bigint, io_stall AS io_stall_read_ms + io_stall_write_ms, "
        "num_of_bytes_read bigint DEFAULT 0, num_of_bytes_written bigint DEFAULT 0); "
        "CREATE TABLE dbo.files (database_id integer, file_id integer, name sysname, type_desc nvarchar(60), "
        "size integer, physical_name nvarchar(260)); "
        "CREATE TABLE dbo.volumes (database_id integer, file_id integer, volume_mount_point nvarchar(512)); "
        "CREATE TABLE dbo.temp_files (file_id integer IDENTITY, name AS CONVERT(sysname, N'f' + CONVERT(nvarchar(10), file_id)), "
        "type_desc nvarchar(60), size integer DEFAULT 1024, max_size integer DEFAULT -1, growth integer, is_percent_growth bit); "
        "CREATE TABLE dbo.settings (processors integer);" % db
    )

    def run_io(files, args="", who=""):
        """files: (file_id, path, mount point, reads, read stall, writes, write stall)"""
        sql = "SET NOCOUNT ON; USE [%s]; TRUNCATE TABLE dbo.io; TRUNCATE TABLE dbo.files; TRUNCATE TABLE dbo.volumes; " % db
        for fid, path, mount, reads, rstall, writes, wstall in files:
            sql += ("INSERT dbo.io (database_id, file_id, num_of_reads, io_stall_read_ms, num_of_writes, io_stall_write_ms) "
                    "VALUES (DB_ID(), %d, %d, %d, %d, %d); " % (fid, reads, rstall, writes, wstall))
            sql += "INSERT dbo.files VALUES (DB_ID(), %d, N'n%d', N'ROWS', 1024, N'%s'); " % (fid, fid, path)
            sql += "INSERT dbo.volumes VALUES (DB_ID(), %d, N'%s'); " % (fid, mount)
        out, err = _sqlcmd(server, password, sql + who + "EXECUTE master.dbo.%s %s;" % (name, args))
        errors = any_sql_errors(out + chr(10) + err)
        if errors:
            R.check(grp, "no SQL error", False, str(errors))
        return out, parse_result_rows(out)

    def run_tempdb(processors, data, log=("LOG", 8192, 0)):
        """data: (growth, is_percent_growth) for each data file"""
        sql = "SET NOCOUNT ON; USE [%s]; TRUNCATE TABLE dbo.temp_files; TRUNCATE TABLE dbo.settings; " % db
        sql += "INSERT dbo.settings VALUES (%d); " % processors
        for kind, growth, percent in [("ROWS", g, p) for g, p in data] + [log]:
            sql += ("INSERT dbo.temp_files (type_desc, growth, is_percent_growth) VALUES (N'%s', %d, %d); "
                    % (kind, growth, percent))
        out, err = _sqlcmd(server, password, sql + "EXECUTE master.dbo.%s;" % name)
        errors = any_sql_errors(out + chr(10) + err)
        R.check(grp, "tempdb run with %d processors and %d files: no SQL error" % (processors, len(data)),
                not errors and SERVER_INFO_MARKER in out, str(errors))
        return {x[0]: x[7] for x in parse_result_rows(out) if x[0] in ("2001", "2002", "2005", "2006", "2010")}

    tmp = os.path.join(tempfile.mkdtemp(prefix="pc_storage_"), "scratch.sql")
    with open(tmp, "w", encoding="utf-8") as f:
        f.write("SET QUOTED_IDENTIFIER ON;\nGO\n" + body + "\nGO\n")
    try:
        _sqlcmd(server, password, drop)
        out, err = _sqlcmd(server, password, "CREATE DATABASE [%s];" % db)
        out2, err2 = _sqlcmd(server, password, tables)
        errors = any_sql_errors(out + err + out2 + err2)
        cmd = _sqlcmd_prefix() + ["-S", server, "-U", "sa", "-P", password, "-d", "master", "-b", "-i", tmp]
        r = subprocess.run(cmd, capture_output=True, timeout=300)
        ready = r.returncode == 0 and not errors and io_reads == 2 and settings == 1
        R.check(grp, "setup: scratch proc and tables created", ready,
                str(errors) + (r.stdout or b"").decode("utf-8", errors="replace")[:200])
        if not ready:
            return

        # Two slow files and two fast, busy ones on one drive.
        slow = [(1, "E:\\a.mdf", "E:\\", 2000, 200000, 0, 0), (3, "E:\\b.ndf", "E:\\", 2000, 200000, 0, 0)]
        fast = [(4, "E:\\c.ndf", "E:\\", 98000, 98000, 0, 0), (5, "E:\\d.ndf", "E:\\", 98000, 98000, 0, 0)]
        _, rows = run_io(slow + fast)
        got = [x for x in rows if x[0] == "3003"]
        R.check(grp, "3003 averages all files of the location, and is Medium when that is fast",
                len(got) == 1 and got[0][1] == "30" and got[0][6] == "E:"
                and "2 of 4 database files have slow I/O. Average latency of all 4 files in this location, slow or not: 2.98 ms." in got[0][7], str(got))
        _, rows = run_io(slow)
        got = [x for x in rows if x[0] == "3003"]
        R.check(grp, "3003 is High when the average of the location is over the threshold",
                len(got) == 1 and got[0][1] == "20" and "2 of 2 " in got[0][7] and "100.00 ms" in got[0][7], str(got))
        _, rows = run_io(slow, "@slow_read_ms = 200, @slow_write_ms = 50")
        _, rows2 = run_io(slow, "@slow_read_ms = 50, @slow_write_ms = 200")
        R.check(grp, "3003 needs slow files, and High uses the lower threshold",
                not [x for x in rows if x[0] == "3003"]
                and [x[1] for x in rows2 if x[0] == "3003"] == ["20"], str(rows2))
        _, rows = run_io(slow[:1] + fast)
        R.check(grp, "one slow file gives no 3003", not [x for x in rows if x[0] == "3003"]
                and [x for x in rows if x[0] == "3001"], str([x for x in rows if x[0][0] == "3"]))

        # Two volumes mounted under one drive letter.
        mounts = [(1, "E:\\Data1\\a.mdf", "E:\\Data1\\", 2000, 200000, 0, 0),
                  (3, "E:\\Data2\\b.ndf", "E:\\Data2\\", 2000, 200000, 0, 0)]
        _, rows = run_io(mounts)
        names = sorted(x[6] for x in rows if x[0] == "3001")
        R.check(grp, "two mount points on one drive letter are two locations",
                not [x for x in rows if x[0] == "3003"]
                and names == ["E:\\Data1 a.mdf (ROWS)", "E:\\Data2 b.ndf (ROWS)"], str(rows)[:300])
        _, rows = run_io(mounts + [(4, "E:\\Data2\\c.ndf", "E:\\Data2\\", 2000, 200000, 0, 0)])
        R.check(grp, "two slow files on one mount point are still one location",
                [x[6] for x in rows if x[0] == "3003"] == ["E:\\Data2"], str([x for x in rows if x[0] == "3003"]))

        # Decimals of the threshold, for reads and for writes.
        _, rows = run_io([(1, "E:\\a.mdf", "E:\\", 2000, 20000, 2000, 20000)], "@slow_read_ms = 0.5, @slow_write_ms = 7.5")
        texts = {x[0]: x[7] for x in rows if x[0] in ("3001", "3002")}
        R.check(grp, "slow file findings print the threshold with its decimals",
                "above the 0.50 ms" in texts.get("3001", "") and "above the 7.50 ms" in texts.get("3002", ""), str(texts))

        # I/O stall rows: over 1,000 on the slow side.
        for label, reads, rstall, writes, wstall, expected in (
                ("three slow reads", 3, 3000, 0, 0, False),
                ("three slow reads and many fast writes", 3, 3000, 5000, 5000, False),
                ("1,001 slow reads", 1001, 100100, 0, 0, True),
                ("1,001 slow writes", 0, 0, 1001, 100100, True)):
            out, _ = run_io([(1, "E:\\a.mdf", "E:\\", reads, rstall, writes, wstall)])
            R.check(grp, "I/O stall row with %s: %s" % (label, "yes" if expected else "no"),
                    ("Database I/O Stall: " + db in out) == expected, str(re.findall(r"^Database I/O.*", out, re.M)))

        # tempdb: growth is in 8 KB pages, or in percent.
        mb64, mb1024 = (8192, 0), (131072, 0)
        got = run_tempdb(16, [mb64, mb64, mb64, mb1024])
        R.check(grp, "2005 with two fixed growth sizes",
                "3 files by 64.00 MB, 1 file by 1024.00 MB." in got.get("2005", "") and "2006" not in got, str(got))
        R.check(grp, "2010 with room for more files says how many", "adding files up to 8 total" in got.get("2010", ""), str(got))
        got = run_tempdb(4, [mb64, mb64, mb64, (0, 0)])
        R.check(grp, "2005 with a file that does not grow",
                "1 file with growth off, 3 files by 64.00 MB." in got.get("2005", ""), str(got))
        R.check(grp, "2010 with one file per processor does not say to add files",
                "2010" in got and "adding files" not in got["2010"] and "already one for each" in got["2010"], str(got))
        got = run_tempdb(16, [mb64, (10, 1)], ("LOG", 10, 1))
        R.check(grp, "2005 and 2006 with percent and fixed growth",
                "1 file by 64.00 MB, 1 file by 10%." in got.get("2005", "")
                and got.get("2006", "").startswith("TempDB data files and a log file are"), str(got))
        got = run_tempdb(16, [mb64, mb64], ("LOG", 10, 1))
        R.check(grp, "2006 for the log file alone, and no 2005 when all data files are the same",
                got.get("2006", "").startswith("A TempDB log file is") and "2005" not in got, str(got))
        got = run_tempdb(1, [mb64])
        R.check(grp, "one processor and one file: no 2001 and no 2002", not {"2001", "2002"} & set(got), str(got))
        got = run_tempdb(4, [mb64])
        R.check(grp, "four processors and one file: 2001 without 2002", "2001" in got and "2002" not in got, str(got))
        got = run_tempdb(16, [mb64] * 3)
        R.check(grp, "three files: 2002", "2002" in got, str(got))

        # The total size, with a snapshot.
        path, _ = _sqlcmd(server, password,
                          "SET NOCOUNT ON; SELECT f.name + N'|' + f.physical_name FROM sys.master_files AS f "
                          "WHERE f.database_id = DB_ID('%s') AND f.type = 0;" % db, headers=False)
        logical, physical = path.strip().split("|")
        out, err = _sqlcmd(server, password,
                           "ALTER DATABASE [%s] MODIFY FILE (NAME = [%s], SIZE = 128MB); CREATE DATABASE [%s] ON "
                           "(NAME = [%s], FILENAME = N'%s.ss') AS SNAPSHOT OF [%s];"
                           % (db, logical, snap, logical, physical, db))
        R.check(grp, "setup: snapshot created", not any_sql_errors(out + err), str(any_sql_errors(out + err)))
        want, _ = _sqlcmd(server, password,
                          "SET NOCOUNT ON; SELECT CONVERT(decimal(10, 2), SUM(f.size * 8.0 / 1024.0 / 1024.0)) "
                          "FROM sys.master_files AS f JOIN sys.databases AS d ON d.database_id = f.database_id "
                          "WHERE f.type = 0 AND d.source_database_id IS NULL;", headers=False)
        out, _ = run_perfcheck(server, password)
        size = re.findall(r"^Total Database Size\t(.*?)\s*$", out, re.M)
        R.check(grp, "the total size leaves out snapshots", size == ["Allocated: %s GB" % want.strip()],
                "%s, expected %s" % (size, want.strip()))
        R.check(grp, "a login that sees every file gets no 9996 row",
                not [x for x in parse_result_rows(out) if x[0] == "9996"])
        out, _ = run_perfcheck(server, password, "@database_name = N'%s'" % snap)
        size = re.findall(r"^Total Database Size\t(.*?)\s*$", out, re.M)
        R.check(grp, "@database_name of a snapshot gives its size", size == ["Allocated: 0.13 GB"], str(size))

        # A login with only VIEW SERVER STATE. Over 1,000 reads or writes: each insert is a log write.
        out, err = _sqlcmd(
            server, password,
            "SET NOCOUNT ON; CREATE LOGIN [%s] WITH PASSWORD = N'%sAa!'; CREATE USER [%s] FOR LOGIN [%s]; "
            "GRANT EXECUTE ON dbo.sp_PerfCheck TO [%s]; GRANT VIEW SERVER STATE TO [%s]; "
            "USE [%s]; DECLARE @i integer = 0; WHILE @i < 1100 BEGIN INSERT dbo.settings VALUES (1); SET @i += 1; END;"
            % (login, uuid.uuid4(), login, login, login, login, db))
        R.check(grp, "setup: login created", not any_sql_errors(out + err), str(any_sql_errors(out + err)))
        out, err = _sqlcmd(server, password,
                           "EXECUTE AS LOGIN = N'%s'; EXECUTE dbo.sp_PerfCheck @slow_read_ms = 0, @slow_write_ms = 0;" % login)
        errors = any_sql_errors(out + chr(10) + err)
        rows = parse_result_rows(out)
        R.check(grp, "VIEW SERVER STATE only: no SQL error", not errors and SERVER_INFO_MARKER in out, str(errors))
        got = [x for x in rows if x[0] == "3002" and x[5] == db]
        R.check(grp, "VIEW SERVER STATE only: a slow file is named by its id",
                "file id 2" in [x[6] for x in got], str(got))
        R.check(grp, "VIEW SERVER STATE only: the I/O stall row is there",
                "Database I/O Stall: " in out, str(re.findall(r"^Database I/O.*", out, re.M)))
        got = [x for x in rows if x[0] == "9996"]
        R.check(grp, "VIEW SERVER STATE only: one 9996 row names what is missing and the permission",
                len(got) == 1 and got[0][1] == "50" and "3003" in got[0][7] and "VIEW ANY DEFINITION" in got[0][7], str(got))
        R.check(grp, "VIEW SERVER STATE only: no 3003, and the size is not NULL",
                not [x for x in rows if x[0] == "3003"]
                and re.search(r"^Total Database Size\tUnable to determine", out, re.M) is not None,
                str(re.findall(r"^Total Database.*", out, re.M)))
        hidden = re.search(r"locations of (\d+) database files", got[0][7]) if got else None
        want, _ = _sqlcmd(server, password,
                          "SET NOCOUNT ON; SELECT COUNT_BIG(*) FROM sys.dm_io_virtual_file_stats(NULL, NULL) AS fs "
                          "WHERE fs.num_of_reads + fs.num_of_writes > 0 AND EXISTS (SELECT 1/0 FROM sys.master_files AS f "
                          "WHERE f.database_id = fs.database_id AND f.file_id = fs.file_id);", headers=False)
        R.check(grp, "VIEW SERVER STATE only: 9996 does not count files that nobody can see",
                hidden is not None and int(hidden.group(1)) <= int(want), "%s, listed %s" % (got, want.strip()))

        # The mount points are read with the documented permissions of SQL Server 2022 as well.
        _sqlcmd(server, password, "USE [%s]; CREATE USER [%s] FOR LOGIN [%s]; GRANT SELECT TO [%s]; "
                "USE master; GRANT EXECUTE ON dbo.%s TO [%s];" % (db, login, login, login, name, login))
        version, _ = _sqlcmd(server, password,
                             "SET NOCOUNT ON; SELECT CONVERT(integer, SERVERPROPERTY('ProductMajorVersion'));", headers=False)
        grants = [("VIEW SERVER STATE", "")]
        if int(version.split()[0]) >= 16:
            grants.append(("the two SQL Server 2022 permissions",
                           "REVOKE VIEW SERVER STATE TO [%s]; GRANT VIEW SERVER PERFORMANCE STATE TO [%s]; "
                           "GRANT VIEW SERVER SECURITY STATE TO [%s]; " % (login, login, login)))
        slow = (2000, 200000, 0, 0)
        for label, grant in grants:
            _sqlcmd(server, password, grant + "SELECT 1;")
            for mounts, want in ((("E:\\m1\\", "E:\\m2\\"), 0), (("E:\\m1\\", "E:\\m1\\"), 1)):
                out, rows = run_io([(1, "E:\\m1\\a.mdf", mounts[0]) + slow, (2, "E:\\m2\\b.ndf", mounts[1]) + slow],
                                   who="EXECUTE AS LOGIN = N'%s'; " % login)
                ids = [x[0] for x in rows]
                R.check(grp, "%s: two slow files on %d mounted volume(s)" % (label, len(set(mounts))),
                        ids.count("3001") == 2 and ids.count("3003") == want, str(ids))
        if len(grants) > 1:
            _sqlcmd(server, password, "REVOKE VIEW SERVER PERFORMANCE STATE TO [%s]; REVOKE VIEW SERVER SECURITY STATE TO [%s]; "
                    "GRANT VIEW SERVER STATE TO [%s];" % (login, login, login))

        # CREATE DATABASE in master shows every row of sys.master_files.
        _sqlcmd(server, password, "GRANT CREATE DATABASE TO [%s];" % login)
        out, err = _sqlcmd(server, password, "EXECUTE AS LOGIN = N'%s'; EXECUTE dbo.sp_PerfCheck;" % login)
        R.check(grp, "a login that sees every file by CREATE DATABASE gets the size and no 9996 row",
                not [x for x in parse_result_rows(out) if x[0] == "9996"]
                and re.search(r"^Total Database Size\tAllocated: ", out, re.M) is not None,
                str(re.findall(r"^Total Database.*", out, re.M)) + str(any_sql_errors(out + err)))
    finally:
        out, err = _sqlcmd(server, password, drop)
        R.check(grp, "cleanup: everything dropped", not any_sql_errors(out + err), str(any_sql_errors(out + err)))
        try:
            os.remove(tmp)
            os.rmdir(os.path.dirname(tmp))
        except OSError:
            pass


def server_tests(server, password, R):
    """Memory dumps, memory grants, LPIM, Instant File Initialization and the
    configuration checks, in scratch copies of the proc that read made-up rows
    and pinned settings. No server setting is changed."""
    grp = "Server"
    name = "perfcheck_test_server_" + uuid.uuid4().hex[:8]
    src = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "sp_PerfCheck.sql")
    with open(src, encoding="utf-8") as f:
        text = f.read()
    source = text[text.index("ALTER PROCEDURE"):].rstrip()
    if source.endswith("GO"):
        source = source[:-2]
    source = re.sub(r"ALTER PROCEDURE\s+dbo\.sp_PerfCheck(?![A-Za-z_])",
                    "CREATE OR ALTER PROCEDURE dbo.%s" % name, source, count=1)

    def dump(file_name, when):
        return "(N'%s', CONVERT(datetimeoffset(7), %s))" % (file_name, when)

    def option(option_name, value, in_use, dynamic):
        return ("(N'%s', CONVERT(sql_variant, %d), CONVERT(sql_variant, %d), CONVERT(bit, %d))"
                % (option_name, value, in_use, dynamic))

    no_date = "'1601-01-01T00:00:00+00:00'"
    days_ago = "DATEADD(DAY, -%d, SYSDATETIMEOFFSET())"
    agent = "(N'SQL Server Agent (MSSQLSERVER)', N'C:\\Binn\\sqlagent.exe', N'N')"
    engine = "(N'MSSQLSERVER', N'C:\\binn\\sqlservr.exe', N'%s')"

    def run(label, dumps, grants, services, options, platform, memory_gb, maxdop):
        body = source
        views = [
            ("FROM sys.dm_server_memory_dumps AS dsmd", dumps, "dsmd (filename, creation_time)"),
            ("FROM sys.dm_exec_query_resource_semaphores AS ders",
             ["(CONVERT(bigint, %d), CONVERT(bigint, %d))" % g for g in grants],
             "ders (forced_grant_count, timeout_error_count)"),
            ("FROM sys.dm_server_services AS dss", services,
             "dss (servicename, filename, instant_file_initialization_enabled)"),
            ("FROM sys.configurations AS c\n", options, "c (name, value, value_in_use, is_dynamic)\n"),
        ]
        swaps = [(old, "FROM (VALUES %s) AS %s" % (", ".join(rows), alias)) for old, rows, alias in views]
        swaps += [
            ("osi.sql_memory_model_desc = N'CONVENTIONAL'", "1 = 1"),
            ("/* Check if Lock Pages in Memory is enabled.",
             "SET @physical_memory_gb = %s;\n/* Check if Lock Pages in Memory is enabled." % memory_gb),
            ("IF OBJECT_ID(N'sys.dm_os_host_info') IS NOT NULL",
             "SET @host_platform = N'%s';\nIF 1 = 0" % platform),
            ("IF  @cost_threshold < 50", "SELECT @cost_threshold = 5, @max_dop = %d;\nIF  @cost_threshold < 50" % maxdop),
        ]
        missing = [old for old, _new in swaps if old not in body]
        for old, replacement in swaps:
            body = body.replace(old, replacement)
        R.check(grp, label + ": every made-up source is in place", not missing, str(missing))
        folder = tempfile.mkdtemp(prefix="pc_server_")
        tmp = os.path.join(folder, "scratch.sql")
        with open(tmp, "w", encoding="utf-8") as f:
            f.write("SET QUOTED_IDENTIFIER ON;\nGO\n" + body + "\nGO\n")
        try:
            cmd = _sqlcmd_prefix() + ["-S", server, "-U", "sa", "-P", password, "-d", "master", "-b", "-i", tmp]
            r = subprocess.run(cmd, capture_output=True, timeout=300)
            R.check(grp, label + ": scratch proc created", r.returncode == 0,
                    (r.stdout or b"").decode("utf-8", errors="replace")[:200])
            out, err = _sqlcmd(server, password, "EXECUTE dbo.%s;" % name)
        finally:
            os.remove(tmp)
            os.rmdir(folder)
        errors = find_sql_errors(out + "\n" + err)
        R.check(grp, label + ": runs without error", not errors and SERVER_INFO_MARKER in out, str(errors))
        found = {}
        for row in parse_result_rows(out):
            found.setdefault(row[0], []).append(row)
        ifi = re.findall(r"^Instant File Initialization\t([^\t\r\n]*)", out, re.M)
        return found, ifi

    def one(found, check_id, priority, *parts):
        rows = found.get(check_id, [])
        return len(rows) == 1 and rows[0][1] == priority and all(p in rows[0][7] for p in parts)

    try:
        found, ifi = run(
            "Windows, 31.9 GB",
            [dump("Z:\\old\\SQLDump0009.mdmp", days_ago % 5), dump("C:\\new\\SQLDump0001.mdmp", days_ago % 1),
             dump("Z:\\SQLDump0099.mdmp", no_date), dump("Z:\\SQLDump0098.mdmp", days_ago % 200)],
            [(60, 6), (60, 6)], [agent, engine % "Y"],
            [option("min server memory (MB)", 8192, 16, 1), option("priority boost", 1, 0, 0)],
            "Windows", "31.9", 1)
        R.check(grp, "4102: the newest dump's time and file come from one row, and dumps without a date are named",
                one(found, "4102", "10", "2 memory dump(s)", "C:\\new\\SQLDump0001.mdmp", "1 dump(s)", "no date"),
                str(found.get("4102")))
        R.check(grp, "4101 adds up the semaphores", one(found, "4101", "30", " 120 forced"), str(found.get("4101")))
        R.check(grp, "4103 adds up the semaphores", one(found, "4103", "30", " 12 memory grant"), str(found.get("4103")))
        R.check(grp, "4105 is raised at 31.9 GB", one(found, "4105", "40"), str(found.get("4105")))
        R.check(grp, "an engine service without 'SQL Server' in its name is read", ifi == ["Enabled"], str(ifi))
        R.check(grp, "1004 is not raised at MAXDOP 1", "1004" not in found, str(found.get("1004")))
        pending = {name_: [r[7] for r in found.get("1007", []) if name_ in r[7]]
                   for name_ in ("min server memory", "priority boost")}
        R.check(grp, "1007 reports a pending min server memory while 16 is in use",
                len(pending["min server memory"]) == 1 and "restart" not in pending["min server memory"][0], str(pending))
        R.check(grp, "1007 says restart for an option that is not dynamic",
                len(pending["priority boost"]) == 1 and "restart" in pending["priority boost"][0], str(pending))

        found, ifi = run(
            "Linux, 64 GB",
            [dump("/log/SQLDump0001.mdmp", no_date), dump("/log/SQLDump0002.mdmp", no_date)],
            [(6000000000, 6000000000), (6000000000, 6000000000)], [agent],
            [option("min server memory (MB)", 0, 16, 1)],
            "Linux", "64", 0)
        R.check(grp, "4102 is Medium when no dump has a date",
                one(found, "4102", "30", "2 memory dump(s)", "no date", "may be old"), str(found.get("4102")))
        R.check(grp, "4101 and 4103 hold a total of 11 digits",
                one(found, "4101", "20", "12000000000") and one(found, "4103", "20", "12000000000"),
                str(found.get("4101")))
        R.check(grp, "4105 is not raised on Linux", "4105" not in found, str(found.get("4105")))
        R.check(grp, "no engine row gives a row that says so", ifi == ["Not reported by this platform"], str(ifi))
        R.check(grp, "1004 is High at MAXDOP 0", one(found, "1004", "20"), str(found.get("1004")))
        R.check(grp, "1007 leaves out the default min server memory", "1007" not in found, str(found.get("1007")))

        found, ifi = run(
            "Windows, 31.4 GB",
            [dump("C:\\SQLDump0001.mdmp", days_ago % 200)], [(0, 0)], [engine % "N", agent],
            [option("min server memory (MB)", 0, 16, 1)],
            "Windows", "31.4", 8)
        R.check(grp, "a dump of 200 days ago, no forced grants and 31.4 GB raise nothing",
                not {"4101", "4102", "4103", "4105"} & set(found), str(sorted(found)))
        R.check(grp, "1004 is High at MAXDOP 8", one(found, "1004", "20"), str(found.get("1004")))
        R.check(grp, "IFI off gives Disabled and 4106", ifi == ["Disabled"] and one(found, "4106", "40"), str(ifi))
    finally:
        _sqlcmd(server, password, "DROP PROCEDURE IF EXISTS dbo.%s;" % name, headers=False)

    out, _err = run_perfcheck(server, password)
    ifi = re.findall(r"^Instant File Initialization\t([^\t\r\n]*)", out, re.M)
    R.check(grp, "the installed proc gives one Instant File Initialization row", len(ifi) == 1, str(ifi))


def trace_tests(server, password, R):
    """The default trace: real DBCC commands, a login without ALTER TRACE in a
    transaction, and a scratch copy of the proc that reads made-up trace rows."""
    grp = "Trace"
    tag = uuid.uuid4().hex[:8]
    db_a = "perfcheck_test_trace_a_" + tag
    db_b = "perfcheck_test_trace_b_" + tag
    gone = "perfcheck_test_trace_gone_" + tag
    login = "perfcheck_test_trace_]" + tag
    quoted = "[%s]" % login.replace("]", "]]")
    scratch = "perfcheck_test_trace_proc_" + tag
    unknown = "does not record the database they ran in"
    tmp = None

    def query(sql):
        out, err = _sqlcmd(server, password, "SET NOCOUNT ON; " + sql, headers=False)
        return out.strip(), any_sql_errors(out + chr(10) + err)

    def dbcc_rows(out, command):
        return [x for x in parse_result_rows(out) if x[0] == "5003" and '"DBCC %s"' % command in x[7]]

    if query("SELECT COUNT_BIG(*) FROM sys.traces AS t WHERE t.is_default = 1;")[0] != "1":
        print("  [SKIP] %s: the default trace is off on this server" % grp)
        return
    has_database = int(query("SELECT CONVERT(integer, SERVERPROPERTY('ProductMajorVersion'));")[0]) >= 16

    try:
        _, errors = query("CREATE DATABASE [%s]; CREATE DATABASE [%s];" % (db_a, db_b))
        R.check(grp, "setup: scratch databases created", not errors, str(errors))

        # Real commands. The trace writes its buffer after a few seconds.
        for db in (db_a, db_b):
            _, errors = query("USE [%s]; DBCC SHRINKFILE (1) WITH NO_INFOMSGS;" % db)
            R.check(grp, "setup: DBCC SHRINKFILE ran", not errors, str(errors))
        written = (
            "SELECT COUNT_BIG(*) FROM sys.traces AS st "
            "CROSS APPLY sys.fn_trace_gettable(st.path, DEFAULT) AS t "
            "WHERE st.is_default = 1 AND t.EventClass = 116 AND t.TextData LIKE N'%%SHRINKFILE%%' "
            "AND (t.DatabaseName IN (N'%s', N'%s') OR %d = 0) "
            "AND t.StartTime > DATEADD(MINUTE, -2, SYSDATETIME());" % (db_a, db_b, has_database))
        deadline = time.monotonic() + 60
        count = 0
        while count < 2 and time.monotonic() < deadline:
            got = query(written)[0]
            count = int(got) if got.isdigit() else 0
            if count < 2:
                time.sleep(1)
        R.check(grp, "setup: the trace has the commands", count >= 2, str(count))

        out, err = run_perfcheck(server, password)
        R.check(grp, "the reach of the real trace is in the server information",
                re.search(r"^Default Trace Covers\t(Last \d|Less than 1 minute)", out, re.M) is not None, "no such row")
        rows = dbcc_rows(out, "SHRINKFILE")
        R.check(grp, "the default trace is readable", not [x for x in parse_result_rows(out) if x[0] == "5004"],
                str([x for x in parse_result_rows(out) if x[0] == "5004"]))
        R.check(grp, "commands in two databases: 5003 names no database",
                len(rows) == 1 and rows[0][5] == "N/A", str(rows))
        R.check(grp, "5003 says how many databases, or that the version does not record it",
                len(rows) == 1 and (re.search(r'" in \d+ databases between', rows[0][7]) is not None) == has_database
                and (unknown in rows[0][7]) != has_database, str(rows))
        out, err = run_perfcheck(server, password, "@database_name = N'%s'" % db_a)
        rows = dbcc_rows(out, "SHRINKFILE")
        R.check(grp, "@database_name keeps the 5003 row",
                len(rows) == 1 and rows[0][5] == (db_a if has_database else "N/A")
                and (unknown in rows[0][7]) != has_database, str(rows))

        # A login without ALTER TRACE. It can open every database, so only the trace can fail.
        _, errors = query(
            "CREATE LOGIN %s WITH PASSWORD = N'%sAa!'; GRANT CONNECT ANY DATABASE TO %s; "
            "CREATE USER %s FOR LOGIN %s; GRANT EXECUTE ON dbo.sp_PerfCheck TO %s;"
            % (quoted, uuid.uuid4(), quoted, quoted, quoted, quoted))
        R.check(grp, "setup: login created", not errors, str(errors))
        run = (
            "EXECUTE AS LOGIN = N'%s'; BEGIN TRANSACTION; EXECUTE dbo.sp_PerfCheck; "
            "SELECT N'open transactions: ' + CONVERT(nvarchar(11), @@TRANCOUNT); "
            "IF @@TRANCOUNT > 0 ROLLBACK;" % login)
        out, err = _sqlcmd(server, password, run)
        errors = any_sql_errors(out + chr(10) + err)
        rows = [x for x in parse_result_rows(out) if x[0] == "5000"]
        R.check(grp, "no ALTER TRACE, in a transaction: results, no error, transaction still open",
                not errors and SERVER_INFO_MARKER in out and "open transactions: 1" in out, str(errors))
        R.check(grp, "no ALTER TRACE: one 5000 row", len(rows) == 1, str(rows))
        R.check(grp, "no ALTER TRACE: no reach of the trace", "Default Trace Covers" not in out, "row found")
        grant = rows[0][8] if rows else "SELECT 1/0;"
        _, errors = query(grant)
        R.check(grp, "the GRANT of 5000 runs as it is", not errors, grant + str(errors))
        out, err = _sqlcmd(server, password, run)
        R.check(grp, "after that GRANT there is no 5000 row",
                SERVER_INFO_MARKER in out and not [x for x in parse_result_rows(out) if x[0] == "5000"],
                str(any_sql_errors(out + chr(10) + err)))

        # Made-up trace rows: a reused database id, and DBCC commands with known counts.
        src = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "sp_PerfCheck.sql")
        with open(src, encoding="utf-8") as f:
            text = f.read()
        body = text[text.index("ALTER PROCEDURE"):].rstrip()
        if body.endswith("GO"):
            body = body[:-2]
        body = re.sub(r"ALTER PROCEDURE\s+dbo\.sp_PerfCheck(?![A-Za-z_])",
                      "CREATE OR ALTER PROCEDURE dbo.%s" % scratch, body, count=1)
        # event class, database whose id it has, recorded name, file, text
        made_up = [
            (92, db_a, "N'%s'" % gone, "gone.mdf", "NULL"),
            (92, db_a, "N'%s'" % db_a, "named.mdf", "NULL"),
            (92, db_a, "NULL", "unnamed.mdf", "NULL"),
            (116, db_a, "N'%s'" % db_a, "x", "N'DBCC SHRINKFILE (1)'"),
            (116, db_a, "N'%s'" % db_a, "x", "N'DBCC SHRINKFILE (1)'"),
            (116, db_b, "N'%s'" % db_b, "x", "N'DBCC SHRINKFILE (1)'"),
            (116, db_b, "N'%s'" % db_b, "x", "N'DBCC SHRINKDATABASE (0)'"),
        ]
        values = ", ".join(
            "(SYSDATETIME(), %d, 0, DB_ID(N'%s'), CONVERT(nvarchar(256), %s), N'%s', CONVERT(nvarchar(max), %s))"
            % row for row in made_up)
        reader = "FROM sys.fn_trace_gettable(@trace_path, DEFAULT) AS t"
        R.check(grp, "setup: two trace reads in the source", body.count(reader) == 2, str(body.count(reader)))
        real_body = body
        # An event that the checks do not keep, as old as the session asks for. It is not the first one.
        extra = (
            ", (DATEADD(MINUTE, -CONVERT(integer, SESSION_CONTEXT(N'age')), SYSDATETIME()), 46, 0, 1, N'master', N'x', NULL)")
        body = body.replace(
            reader,
            "FROM (SELECT v.*, ObjectName = CONVERT(sysname, NULL), ObjectType = 0, "
            "Duration = CONVERT(bigint, 60000000), Severity = 0, Success = 1, Error = 0, "
            "IntegerData = 128, IsSystem = 0, SPID = 50 FROM (VALUES %s) AS v "
            "(StartTime, EventClass, EventSubClass, DatabaseID, DatabaseName, FileName, TextData) "
            "WHERE SESSION_CONTEXT(N'empty') IS NULL) AS t" % (values + extra))
        tmp = os.path.join(tempfile.mkdtemp(prefix="pc_trace_"), "scratch.sql")
        with open(tmp, "w", encoding="utf-8") as f:
            f.write("SET QUOTED_IDENTIFIER ON;\nGO\n" + body + "\nGO\n")
        cmd = _sqlcmd_prefix() + ["-S", server, "-U", "sa", "-P", password, "-d", "master", "-b", "-i", tmp]
        r = subprocess.run(cmd, capture_output=True, timeout=300)
        R.check(grp, "setup: scratch proc created", r.returncode == 0,
                (r.stdout or b"").decode("utf-8", errors="replace")[:200])

        out, err = _sqlcmd(server, password, "EXECUTE dbo.%s;" % scratch)
        growths = {x[6]: x[5] for x in parse_result_rows(out) if x[0] == "5001"}
        R.check(grp, "5001 has the recorded name, then the name of the id",
                growths == {"gone.mdf": gone, "named.mdf": db_a, "unnamed.mdf": db_a}, str(growths))
        for command, count, name, databases in (("SHRINKFILE", 3, "N/A", 2), ("SHRINKDATABASE", 1, db_b, 1)):
            rows = dbcc_rows(out, command)
            want = 'Found %d instances of "DBCC %s"%s between' % (
                count, command, " in 2 databases" if databases == 2 and has_database else "")
            R.check(grp, "made-up %s in %d database(s): name and text" % (command, databases),
                    len(rows) == 1 and rows[0][5] == (name if has_database else "N/A") and want in rows[0][7],
                    str(rows))

        # How far back the trace goes, from an event that no check keeps.
        def covers(text, setup=""):
            out, err = _sqlcmd(server, password, "SET NOCOUNT ON; " + setup + " EXECUTE dbo.%s %s;" % (scratch, text))
            info = dict(re.findall(r"^(Default Trace Covers|Slow Data File Autogrows \([^)]*\))\t(.*?)\s*$", out, re.M))
            errors = any_sql_errors(out + chr(10) + err)
            if errors or SERVER_INFO_MARKER not in out:
                R.check(grp, "reach of the trace: no SQL error", False, str(errors))
            value = info.pop("Default Trace Covers", None)
            return value, [k[len("Slow Data File Autogrows ("):-1] for k in info], parse_result_rows(out)

        for age, value, label in ((0, "Less than 1 minute", "less than 1 minute"), (90, "Last 90 minutes", "90 minutes"),
                                  (993, "Last 16.5 hours", "16.5 hours"), (2880, "Last 48.0 hours", "48.0 hours"),
                                  (7199, "Last 4.9 days", "4.9 days"), (14400, "Last 10.0 days", "7 days")):
            got = covers("", "EXECUTE sys.sp_set_session_context N'age', %d;" % age)[:2]
            R.check(grp, "an oldest event of %d minutes ago" % age, got == (value, [label]), str(got))
        got = covers("@database_name = N'%s'" % db_b, "EXECUTE sys.sp_set_session_context N'age', 993;")[:2]
        R.check(grp, "@database_name does not change the reach", got == ("Last 16.5 hours", []), str(got))
        got = covers("", "EXECUTE sys.sp_set_session_context N'empty', 1;")[:2]
        R.check(grp, "a trace without events", got == ("Nothing (the trace has no events)", []), str(got))

        out, err = _sqlcmd(server, password, "EXECUTE dbo.%s @database_name = N'%s';" % (scratch, db_a))
        growths = {x[6]: x[5] for x in parse_result_rows(out) if x[0] == "5001"}
        R.check(grp, "@database_name leaves out a growth recorded for another name",
                growths == {"named.mdf": db_a, "unnamed.mdf": db_a}, str(growths))
        rows = dbcc_rows(out, "SHRINKFILE")
        R.check(grp, "@database_name counts its own commands, or all where the database is not recorded",
                len(rows) == 1 and "Found %d instances" % (2 if has_database else 3) in rows[0][7], str(rows))

        # Copies with a file that is not there, a second read that fails, and a trace that is off.
        missing = "FROM sys.fn_trace_gettable(N'/perfcheck_test_no_such_file.trc', DEFAULT) AS t"
        first, second = real_body.split(reader)[0], real_body.split(reader, 2)[-1]
        middle = real_body[len(first) + len(reader):len(real_body) - len(second) - len(reader)]
        for label, copy, value, ids in (
                ("cannot be read", real_body.replace(reader, missing), None, ["5004"]),
                ("fails on the second read", first + reader + middle + missing + second,
                 "Unknown (the oldest event could not be read)", []),
                ("is off", real_body.replace("WHERE t.is_default = 1;", "WHERE t.is_default = 2;"), None, ["5004"])):
            with open(tmp, "w", encoding="utf-8") as f:
                f.write("SET QUOTED_IDENTIFIER ON;\nGO\n" + copy + "\nGO\n")
            r = subprocess.run(cmd, capture_output=True, timeout=300)
            got = covers("")
            R.check(grp, "a trace that %s" % label,
                    r.returncode == 0 and got[0] == value and [x[0] for x in got[2] if x[0] == "5004"] == ids,
                    "%s %s" % (got[:2], [x for x in got[2] if x[0] == "5004"]))
    finally:
        _, errors = query(
            "DROP PROCEDURE IF EXISTS dbo.%s; DROP USER IF EXISTS %s; "
            "IF SUSER_ID(N'%s') IS NOT NULL DROP LOGIN %s; "
            "DROP DATABASE IF EXISTS [%s]; DROP DATABASE IF EXISTS [%s];"
            % (scratch, quoted, login, quoted, db_a, db_b))
        R.check(grp, "cleanup: scratch objects dropped", not errors, str(errors))
        if tmp:
            try:
                os.remove(tmp)
                os.rmdir(os.path.dirname(tmp))
            except OSError:
                pass


def rdsadmin_tests(server, password, R):
    """rdsadmin is left out like a system database. A database with that name makes
    other procedures believe that this is Amazon RDS, so a scratch copy of the proc
    looks for the name of a scratch database instead."""
    grp = "rdsadmin"
    tag = uuid.uuid4().hex[:8]
    managed = "perfcheck_test_rds_managed_" + tag
    other = "perfcheck_test_rds_other_" + tag
    name = "perfcheck_test_rds_proc_" + tag
    src = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "sp_PerfCheck.sql")
    with open(src, encoding="utf-8") as f:
        text = f.read()
    body = text[text.index("ALTER PROCEDURE"):].rstrip()
    if body.endswith("GO"):
        body = body[:-2]
    body = re.sub(r"ALTER PROCEDURE\s+dbo\.sp_PerfCheck(?![A-Za-z_])",
                  "CREATE OR ALTER PROCEDURE dbo.%s" % name, body, count=1)
    body = body.replace("rdsadmin", managed)
    tmp = os.path.join(tempfile.mkdtemp(prefix="pc_rds_"), "scratch.sql")
    with open(tmp, "w", encoding="utf-8") as f:
        f.write("SET QUOTED_IDENTIFIER ON;\nGO\n" + body + "\nGO\n")

    def checks(proc, args=""):
        out, err = _sqlcmd(server, password, "EXECUTE dbo.%s %s;" % (proc, args))
        errors = find_sql_errors(out + chr(10) + err)
        R.check(grp, "run: no severe SQL error, and it runs to the end",
                not errors and SERVER_INFO_MARKER in out, str(errors))
        return {db: sorted(x[0] for x in parse_result_rows(out) if x[5] == db and x[0][0] in "79")
                for db in (managed, other)}

    try:
        out, err = _sqlcmd(server, password, "".join(
            "CREATE DATABASE [%s]; ALTER DATABASE [%s] SET AUTO_SHRINK ON; "
            "ALTER DATABASE [%s] SET ALLOW_SNAPSHOT_ISOLATION ON; " % (db, db, db) for db in (managed, other)))
        errors = find_sql_errors(out + err)
        cmd = _sqlcmd_prefix() + ["-S", server, "-U", "sa", "-P", password, "-d", "master", "-b", "-i", tmp]
        r = subprocess.run(cmd, capture_output=True, timeout=300)
        R.check(grp, "setup: scratch databases and proc created", r.returncode == 0 and not errors,
                str(errors) + (r.stdout or b"").decode("utf-8", errors="replace")[:200])

        got = checks("sp_PerfCheck")
        R.check(grp, "without rdsadmin, every user database is checked",
                got[managed] == got[other] and "7001" in got[other], str(got))
        got = checks(name)
        R.check(grp, "rdsadmin gets no row, and other databases do", not got[managed] and "7001" in got[other], str(got))
        got = checks(name, "@database_name = N'%s'" % managed)
        R.check(grp, "rdsadmin that is named is checked, without 7009, like a system database",
                "7001" in got[managed] and "7009" not in got[managed], str(got))
        _sqlcmd(server, password, "".join(
            "ALTER DATABASE [%s] SET OFFLINE WITH ROLLBACK IMMEDIATE; " % db for db in (managed, other)))
        got = checks(name)
        R.check(grp, "rdsadmin that is not ONLINE gets no 9994", got == {managed: [], other: ["9994"]}, str(got))
    finally:
        # Online first: DROP DATABASE leaves the files of an offline database on disk.
        out, err = _sqlcmd(server, password, "DROP PROCEDURE IF EXISTS dbo.%s; " % name + "".join(
            "IF DB_ID('%s') IS NOT NULL BEGIN ALTER DATABASE [%s] SET ONLINE; "
            "ALTER DATABASE [%s] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [%s]; END; "
            % (db, db, db, db) for db in (managed, other)))
        R.check(grp, "cleanup: scratch databases and proc dropped",
                not find_sql_errors(out + err) and not DB_marker(server, password, managed)
                and not DB_marker(server, password, other), out + err)
        try:
            os.remove(tmp)
            os.rmdir(os.path.dirname(tmp))
        except OSError:
            pass


def create_scratch_proc(server, password, db, name, swaps):
    """Create a copy of the proc in a database, with each (old, new) text swapped.
    Returns the texts that were not found, and the output of a failed create."""
    src = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "sp_PerfCheck.sql")
    with open(src, encoding="utf-8") as f:
        text = f.read()
    body = text[text.index("ALTER PROCEDURE"):].rstrip()
    if body.endswith("GO"):
        body = body[:-2]
    body = re.sub(r"ALTER PROCEDURE\s+dbo\.sp_PerfCheck(?![A-Za-z_])",
                  "CREATE OR ALTER PROCEDURE dbo.%s" % name, body, count=1)
    missing = [old for old, _new in swaps if old not in body]
    for old, new in swaps:
        body = body.replace(old, new)
    folder = tempfile.mkdtemp(prefix="pc_copy_")
    tmp = os.path.join(folder, "scratch.sql")
    with open(tmp, "w", encoding="utf-8") as f:
        f.write("SET QUOTED_IDENTIFIER ON;\nGO\n" + body + "\nGO\n")
    try:
        cmd = _sqlcmd_prefix() + ["-S", server, "-U", "sa", "-P", password, "-d", db, "-b", "-i", tmp]
        r = subprocess.run(cmd, capture_output=True, timeout=300)
    finally:
        os.remove(tmp)
        os.rmdir(folder)
    return missing, "" if r.returncode == 0 else (r.stdout + r.stderr).decode("utf-8", errors="replace")[:300]


def token_cache_tests(server, password, R):
    """4104 looks at the total of all memory nodes. A scratch copy of the proc reads made-up clerks."""
    grp = "Token cache"
    name = "perfcheck_test_token_" + uuid.uuid4().hex[:8]
    clerks = "FROM sys.dm_os_memory_clerks AS domc\n    WHERE domc.type = N'USERSTORE_TOKENPERM'"
    try:
        for label, sizes_mb, priority in (
                ("two nodes of 700 MB are Low", (700, 700), "40"),
                ("two nodes of 1,500 MB are Medium", (1500, 1500), "30"),
                ("two nodes of 3,000 MB are High", (3000, 3000), "20"),
                ("one node of 1,100 MB is Low", (1100,), "40"),
                ("two nodes of 400 MB raise nothing", (400, 400), None)):
            made_up = clerks.replace("sys.dm_os_memory_clerks AS domc", "(VALUES %s) AS domc (type, name, pages_kb)" % ", ".join(
                "(N'USERSTORE_TOKENPERM', N'TokenAndPermUserStore', CONVERT(bigint, %d))" % (mb * 1024) for mb in sizes_mb))
            missing, failure = create_scratch_proc(server, password, "master", name, [(clerks, made_up)])
            out, err = _sqlcmd(server, password, "EXECUTE dbo.%s;" % name)
            rows = [r for r in parse_result_rows(out) if r[0] == "4104"]
            R.check(grp, "%s: the copy runs" % label,
                    not missing and not failure and not any_sql_errors(out + err) and SERVER_INFO_MARKER in out,
                    str(missing) + failure + str(any_sql_errors(out + err)))
            R.check(grp, label, [r[1] for r in rows] == ([priority] if priority else []), str(rows))
            if priority:
                R.check(grp, "%s: the size is the total" % label,
                        len(rows) == 1 and "%.2f GB" % (sum(sizes_mb) / 1024.0) in rows[0][7], str(rows))
    finally:
        _sqlcmd(server, password, "DROP PROCEDURE IF EXISTS dbo.%s;" % name)


def azure_tests(server, password, R):
    """The Azure SQL Database branch, in a scratch copy of the proc that believes it runs there."""
    grp = "Azure branch"
    tag = uuid.uuid4().hex[:8]
    db = "perfcheck_test_Azure_" + tag
    login = "perfcheck_test_azure_login_" + tag
    name = "perfcheck_test_azure_proc"
    drop = ("IF SUSER_ID('%s') IS NOT NULL DROP LOGIN [%s]; IF DB_ID('%s') IS NOT NULL BEGIN "
            "ALTER DATABASE [%s] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [%s]; END;"
            % (login, login, db, db, db))

    def run(args="", who=""):
        out, err = _sqlcmd(server, password, "SET NOCOUNT ON; USE [%s]; %s EXECUTE dbo.%s %s;" % (db, who, name, args))
        return out, any_sql_errors(out + chr(10) + err), parse_result_rows(out)

    try:
        # The login's random password is never printed or written to a file.
        out, err = _sqlcmd(
            server, password,
            "CREATE DATABASE [%s] COLLATE Latin1_General_100_CI_AS; ALTER DATABASE [%s] SET AUTO_SHRINK ON; "
            "ALTER DATABASE [%s] SET QUERY_STORE = OFF; CREATE LOGIN [%s] WITH PASSWORD = N'%sAa!';"
            % (db, db, db, login, uuid.uuid4()))
        missing, failure = create_scratch_proc(server, password, db, name, [
            ("SERVERPROPERTY(N'EngineEdition')", "5"),
            # SQL Server lets every user read this view, so the copy reads one that the login may not.
            (".sys.database_query_store_options AS qso", ".dbo.qs_options AS qso")])
        out2, err2 = _sqlcmd(server, password, "USE [%s]; EXECUTE (N'CREATE VIEW dbo.qs_options AS SELECT * "
                             "FROM sys.database_query_store_options;'); CREATE USER [%s] FOR LOGIN [%s]; GRANT EXECUTE ON dbo.%s TO [%s];"
                             % (db, login, login, name, login))
        errors = any_sql_errors(out + err + out2 + err2)
        R.check(grp, "setup: scratch database, login and proc created", not missing and not failure and not errors,
                str(missing) + failure + str(errors))

        for label, args in (("no name", ""), ("NULL", "@database_name = NULL"),
                            ("the current name", "@database_name = N'%s'" % db),
                            ("the current name in capitals", "@database_name = N'%s'" % db.upper())):
            out, errors, rows = run(args)
            R.check(grp, "%s: the current database is checked" % label,
                    not errors and SERVER_INFO_MARKER in out and {r[5] for r in rows if r[0] == "7001"} == {db}, str(errors))
        R.check(grp, "a login that can read the Query Store options gets 7006 and no 9993",
                "7006" in [r[0] for r in rows] and "9993" not in [r[0] for r in rows], str(rows))
        for label, other in (("another database", "master"), ("a typo", db + "x")):
            out, errors, rows = run("@database_name = N'%s'" % other)
            R.check(grp, "%s: an error and no report" % label,
                    bool(errors) and SERVER_INFO_MARKER not in out and not rows, out[:200])

        out, errors, rows = run(who="EXECUTE AS LOGIN = N'%s';" % login)
        ids = [r[0] for r in rows]
        R.check(grp, "a denied Query Store read keeps both result sets, with 9993 rows and the checks that worked",
                not errors and SERVER_INFO_MARKER in out and "9993" in ids and "9992" in ids and "7001" in ids
                and "7006" not in ids, str(errors) + str(ids))
    finally:
        out, err = _sqlcmd(server, password, drop)
        R.check(grp, "cleanup: scratch database and login dropped",
                not any_sql_errors(out + err) and not DB_marker(server, password, db), out + err)


def pending_lock_tests(server, password, R):
    """An ALTER DATABASE that starts to wait for exclusive use while the proc runs, or
    that a login with the narrow SQL Server 2022 permissions meets, does not hold up the run.
    Scratch copies of the proc stop at a marker until the ALTER DATABASE waits."""
    grp = "Pending lock"
    tag = uuid.uuid4().hex[:8]
    db = "perfcheck_test_pending_" + tag
    login = "perfcheck_test_pending_login_" + tag
    name = "perfcheck_test_pending_proc_" + tag
    waiting = ("SELECT 1/0 FROM sys.dm_tran_locks AS l WHERE l.resource_type = 'DATABASE' AND l.request_mode = 'X' "
               "AND l.request_status IN ('WAIT', 'CONVERT') AND l.resource_database_id = DB_ID('%s')" % db)
    marker_set = ("SELECT 1/0 FROM sys.dm_tran_locks AS l WHERE l.resource_type = 'APPLICATION' "
                  "AND l.resource_description LIKE '%%%s%%'" % tag)
    pause = ("EXECUTE sys.sp_getapplock @Resource = N'%s', @LockMode = 'Exclusive', @LockOwner = 'Session'; DECLARE @tries integer = 0; WHILE @tries < 200 AND NOT EXISTS (%s) "
             "BEGIN SET @tries += 1; WAITFOR DELAY '00:00:00.100'; END; " % (tag, waiting))
    sessions = []

    def start(sql):
        # A session that stays open. Killing its sqlcmd ends it.
        sessions.append(subprocess.Popen(
            _sqlcmd_prefix() + ["-S", server, "-U", "sa", "-P", password, "-d", "master", "-Q", sql],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL))

    def wait_for(sql):
        for _ in range(60):
            if "YES" in _sqlcmd(server, password, "SET NOCOUNT ON; IF EXISTS (%s) SELECT 'YES';" % sql, headers=False)[0]:
                return True
            time.sleep(0.25)
        return False

    def stop():
        # The waiting ALTER DATABASE goes first, so that it never gets its lock.
        while sessions:
            session = sessions.pop()
            session.kill()
            session.wait()
            wait_for("SELECT 1 WHERE NOT EXISTS (%s)" % waiting)

    def hold():
        start("USE [%s]; WAITFOR DELAY '00:01:30';" % db)
        return wait_for("SELECT 1/0 FROM sys.dm_tran_locks AS l WHERE l.resource_type = 'DATABASE' "
                        "AND l.resource_database_id = DB_ID('%s')" % db)

    alter = "ALTER DATABASE [%s] SET READ_COMMITTED_SNAPSHOT ON;" % db

    def check(label, sql, ready):
        began = time.monotonic()
        out, err = _sqlcmd(server, password, sql)
        took = time.monotonic() - began
        errors = any_sql_errors(out + chr(10) + err)
        rows = [r[0] for r in parse_result_rows(out) if r[5] == db]
        R.check(grp, "%s: one 9994 row, 7001 is still there, and the run does not wait" % label,
                ready and not errors and SERVER_INFO_MARKER in out and rows.count("9994") == 1
                and rows.count("7001") == 1 and "7006" not in rows and took < 60,
                "ready %s %s %s %.0f s" % (ready, errors, rows, took))

    try:
        # The login's random password is never printed or written to a file.
        out, err = _sqlcmd(
            server, password,
            "CREATE DATABASE [%s]; ALTER DATABASE [%s] SET AUTO_SHRINK ON; ALTER DATABASE [%s] SET QUERY_STORE = OFF; "
            "ALTER DATABASE [%s] SET READ_COMMITTED_SNAPSHOT OFF; "
            "CREATE LOGIN [%s] WITH PASSWORD = N'%sAa!'; GRANT CONNECT ANY DATABASE TO [%s]; "
            % (db, db, db, db, login, uuid.uuid4(), login))
        R.check(grp, "setup: scratch database and login created", not any_sql_errors(out + err), out + err)

        for label, marker in (("before the databases are opened", "        OPEN @db_cursor;"),
                              ("between the two passes over the databases", "    OPEN @database_cursor;")):
            missing, failure = create_scratch_proc(server, password, "master", name, [(marker, pause + marker)])
            R.check(grp, "%s: the copy is created" % label, not missing and not failure, str(missing) + failure)
            ready = hold()
            start("SET NOCOUNT ON; WHILE NOT EXISTS (%s) WAITFOR DELAY '00:00:00.100'; %s" % (marker_set, alter))
            check("an ALTER DATABASE that comes " + label, "EXECUTE dbo.%s @database_name = N'%s';" % (name, db), ready)
            stop()

        version, _ = _sqlcmd(server, password,
                             "SET NOCOUNT ON; SELECT CONVERT(integer, SERVERPROPERTY('ProductMajorVersion'));", headers=False)
        if int(version.split()[0]) >= 16:
            missing, failure = create_scratch_proc(server, password, "master", name, [])
            _sqlcmd(server, password, "GRANT VIEW SERVER PERFORMANCE STATE TO [%s]; CREATE USER [%s] FOR LOGIN [%s]; "
                    "GRANT EXECUTE ON dbo.%s TO [%s];" % (login, login, login, name, login))
            ready = hold()
            start(alter)
            ready = wait_for(waiting) and ready and not missing and not failure
            check("a login with only VIEW SERVER PERFORMANCE STATE",
                  "EXECUTE AS LOGIN = N'%s'; EXECUTE dbo.%s @database_name = N'%s';" % (login, name, db), ready)
        else:
            print("  [SKIP] %s: VIEW SERVER PERFORMANCE STATE needs SQL Server 2022" % grp)
    finally:
        stop()
        out, err = _sqlcmd(
            server, password,
            "DROP PROCEDURE IF EXISTS dbo.%s; DROP USER IF EXISTS [%s]; "
            "IF SUSER_ID('%s') IS NOT NULL DROP LOGIN [%s]; IF DB_ID('%s') IS NOT NULL BEGIN "
            "ALTER DATABASE [%s] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [%s]; END;"
            % (name, login, login, login, db, db, db))
        R.check(grp, "cleanup: everything dropped",
                not any_sql_errors(out + err) and not DB_marker(server, password, db), out + err)


def preflight(server, password):
    """Confirm sp_PerfCheck is installed before running anything."""
    out, err = _sqlcmd(
        server, password,
        "SET NOCOUNT ON; SELECT CASE WHEN OBJECT_ID(N'dbo.sp_PerfCheck', N'P') "
        "IS NOT NULL THEN 'OK' ELSE 'MISSING' END;",
        headers=False,
    )
    return "OK" in out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--server", default="SQL2022")
    ap.add_argument("--password", default="L!nt0044")
    args = ap.parse_args()

    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except Exception:
        pass

    print("Running sp_PerfCheck assertion tests against %s..." % args.server)
    print()

    if not preflight(args.server, args.password):
        print("ERROR: dbo.sp_PerfCheck is not installed in master on %s." % args.server)
        print("Install sp_PerfCheck.sql before running this harness.")
        sys.exit(1)

    R = Results()
    structural_tests(args.server, args.password, R)
    forced_condition_tests(args.server, args.password, R)
    database_scoped_tests(args.server, args.password, R)
    inaccessible_database_tests(args.server, args.password, R)
    wait_floor_tests(args.server, args.password, R)
    low_permission_tests(args.server, args.password, R)
    scratch_wait_tests(args.server, args.password, R)
    long_name_and_query_store_tests(args.server, args.password, R)
    linux_path_tests(args.server, args.password, R)
    databases_tests(args.server, args.password, R)
    rights_tests(args.server, args.password, R)
    waits_tests(args.server, args.password, R)
    storage_tests(args.server, args.password, R)
    server_tests(args.server, args.password, R)
    trace_tests(args.server, args.password, R)
    rdsadmin_tests(args.server, args.password, R)
    token_cache_tests(args.server, args.password, R)
    azure_tests(args.server, args.password, R)
    pending_lock_tests(args.server, args.password, R)

    for r in R.items:
        status = "PASS" if r["passed"] else "FAIL"
        detail = ("  (%s)" % r["detail"]) if (not r["passed"] and r["detail"]) else ""
        print("  [%s] %s: %s%s" % (status, r["group"], r["name"], detail))

    print()
    print("Results: %d passed, %d failed, %d total" % (R.passed, R.failed, len(R.items)))

    if R.failed > 0:
        print()
        print("FAILED TESTS:")
        for r in R.items:
            if not r["passed"]:
                print("  %s: %s  (%s)" % (r["group"], r["name"], r["detail"]))
        sys.exit(1)
    else:
        print("All tests passed!")


if __name__ == "__main__":
    main()
