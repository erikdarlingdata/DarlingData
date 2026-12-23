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
    must not surface) and LCK_M_X at 40 waits / 80,000 ms (over it, High).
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
        R.check(grp, "LCK_M_X (avg 2 s, 80 s total) surfaces as High",
                any("LCK_M_X" in x[6] and x[1] == "20" for x in waits), names)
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
    location = re.search(r"drive_location =\s+(CASE.*?END),\s+physical_name = mf\.physical_name", text, re.S)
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
