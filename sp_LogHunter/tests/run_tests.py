"""
sp_LogHunter assertion test harness
===================================
sp_LogHunter reads each error log file once with xp_readerrorlog, puts the lines
in a temp table, and searches them there. Two kinds of read filter by a text
instead: the canary searches for the time before the window, and a run with
@custom_message_only = 1.

A read that fails is caught and goes into #errors, not onto the user's screen.
So the core assertion here is simple and blunt: **#errors must be empty**,
across every parameter combination that changes a read. Bugs of that kind that
were fixed before: a NULL date argument in date-range mode, quotes in
@custom_message, and an absurd @days_back that overflowed DATEADD.

On top of that, the harness proves the search actually searches, using a real
positive control:

  RAISERROR('<marker>', 10, 1) WITH LOG writes a known string to the error log.

Severity 10 is deliberate: it reaches the log while emitting no client-side
"Msg ..., Level 16" that the error detector would flag. The marker is chosen so
that NONE of the canned search strings match it and none of the noise
filters delete it, which makes the bidirectional pair meaningful:

  * @custom_message = marker            -> the row IS returned
  * @custom_message = never-written     -> it is NOT returned, run still clean
  * default run, no @custom_message     -> it is NOT returned

and likewise for date ranges: a window containing the write returns it, a
window 30 days in the past does not. Every absence assertion is paired with a
presence assertion on the same machinery, so nothing can pass vacuously by
returning an empty set.

A second group, NoiseFilter, covers the opposite risk: the "dumb message" DELETE
removing rows the caller asked for. Its markers are written to look like the
lines that DELETE exists to remove (a login failure, a database start-up line,
an SPN registration message) plus one real error whose database name merely
contains "spn" (ESPN_...). They are the only markers here that a canned search
finds on purpose, because they prove two things at once:

  * a canned-search hit that matches a noise pattern is still removed
    (default run must NOT return it)
  * the same text found by @custom_message is NEVER removed
    (custom run MUST return it)
  * a real error is not removed just because a name inside it contains "spn"

A third group, Read, covers the read and the two-line errors. SQL Server writes
an error as "Error: n, Severity: s, State: t." and its text on the next line.
Part of it uses real lines. The rest runs a temporary copy of the installed
procedure that reads a made-up log (see run_fake_log), for lines that a test
can't make a server write.

A fourth group, Lines, writes the text of real SQL Server messages: lines that a
default run must return (they report trouble) and lines that it must remove. It
also checks the messages about permissions and dates.

A fifth group, Healthy, uses made-up logs for the lines of snapshot backups, new
log files and clean DBCC checks, which must go only when nothing is wrong.

A sixth group, Archives, uses made-up archives whose reported dates are an hour
off, as they are after a clock change.

SIDE EFFECT: this harness writes lines to the SQL Server error log (the
markers). That cannot be undone without cycling the log, which would be far more
disruptive than the lines, so the harness does not try. The marker text is
fixed, except in the Read and Lines groups: there it is new for each run, so that
a line of an earlier run cannot make a check pass. The Lines group also creates
one login with a user in master, and drops both. Nothing else on the instance is
touched: no databases, no configuration, no sessions.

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
import time
import uuid


# Written to the error log via RAISERROR ... WITH LOG, then searched for.
# Chosen so that none of sp_LogHunter's canned search strings match it
# (so a default run must NOT return it) and none of the "dumb messages"
# DELETE filters remove it (so a targeted run MUST return it).
MARKER = "DarlingDataLogHunterCanary"

# Never written to the log by anything. The negative half of the pair.
ABSENT_MARKER = "DarlingDataLogHunterNeverWrittenAnywhere"

# A marker containing a literal double quote. Search strings are wrapped in
# single quotes when the command is built, so a double quote must survive
# untouched; it was previously the delimiter and had to be doubled.
QUOTE_MARKER = 'DarlingDataLogHunter"Quoted"Canary'

# A marker longer than 128 characters. Search strings used to be wrapped in
# DOUBLE quotes, which under QUOTED_IDENTIFIER ON makes them identifiers --
# capped at 128 characters. Anything longer failed with Msg 103, was swallowed
# into #errors, and returned an empty result set that read as "nothing wrong".
# 150 characters puts this comfortably past the old ceiling.
LONG_MARKER = "DarlingDataLogHunterLongCanary" + ("X" * 120)

# Lines written for the NoiseFilter group. Each unique token is what the custom
# search looks for. The text is built to hit BOTH a canned search string (so a
# default run reaches it) AND a noise pattern (so a default run then deletes it).
#   - Login line: canned 'fail', noise 'Login failed%' (the README's own example)
#   - Start-up line: canned 'error', noise 'Starting up database%'
#   - SPN line: canned 'service', noise '%Service Principal Name (SPN)%'
NOISE_LINES = [
    ("DarlingDataLogHunterNoiseLogin",
     "Login failed for user 'DarlingDataLogHunterNoiseLogin'. "
     "Reason: harness marker."),
    ("DarlingDataLogHunterNoiseStart",
     "Starting up database 'DarlingDataLogHunterNoiseStart' (harness error marker)."),
    ("DarlingDataLogHunterNoiseSpn",
     "The SQL Server Network Interface library could not register the "
     "Service Principal Name (SPN) [ MSSQLSvc/DarlingDataLogHunterNoiseSpn ] "
     "for the SQL Server service. Windows return code: 0x2098, state: 15."),
]

# A real error (canned 'corrupt') for a database whose name contains "spn". The
# old '%SPN%' noise pattern matched it anywhere in the line and hid it.
ESPN_TOKEN = "DarlingDataLogHunterEspn"
ESPN_LINE = "Detected corrupt page in database ESPN_%s, run DBCC CHECKDB." % ESPN_TOKEN

# Columns expected in the #error_log result set (shape-regression guard).
LOG_COLUMNS = ["table_name", "log_date", "process_info", "text"]

# Diagnostic lines the procedure prints only under @debug = 1.
DEBUG_MARKERS = ["@c: EXECUTE", "Searching the log lines"]


def find_sql_errors(text):
    """Return any SQL errors of severity 12 or higher found in text.

    go-sqlcmd reports errors on stdout, so both streams have to be checked.

    The bar is 12 here, not the 16 the other harnesses use, because the
    failure this procedure actually suffers from is quieter than that:
    xp_readerrorlog rejects a non-Unicode argument with "Msg 22004 ... Invalid
    Parameter Type" at Level 12, which reads on screen as simply finding
    nothing. A Level-16 filter walks straight past it -- the same blind spot
    that once let a Level-11 Msg 4060 masquerade as a procedure bug.

    Level 11 is deliberately still excluded: sp_LogHunter's own parameter
    guards (non-sysadmin, invalid @language_id, @custom_message_only with no
    message) raise at severity 11 by design, and those are expected output in
    the validation tests rather than failures.
    """
    if not text:
        return []
    # Only at the start of a line: a log line can have this text in it too.
    return re.findall(r"^Msg \d+, Level (?:1[2-9]|2\d)[^\n]*", text, re.MULTILINE)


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

    Capturing bytes and decoding as UTF-8 keeps any non-ASCII log text from
    being mangled by the Windows console code page (text=True would do that).
    Output is tab-delimited and trimmed (-W -s TAB) and the line width is maxed
    (-w 65535) so wide log rows are not wrapped mid-row.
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


def run_loghunter(server, password, args="", preamble=""):
    """Run sp_LogHunter and return (stdout, stderr).

    `preamble` allows a DECLARE block so date arguments can be computed
    SERVER-side (SYSDATETIME), which avoids any clock or timezone skew between
    this machine and the instance under test.
    """
    call = "EXECUTE dbo.sp_LogHunter %s;" % args if args else "EXECUTE dbo.sp_LogHunter;"
    return _sqlcmd(server, password, "SET NOCOUNT ON; " + preamble + call)


def write_marker(server, password, marker):
    """Write a marker line into the SQL Server error log.

    Severity 10 with WITH LOG reaches the error log without raising a
    client-side Msg/Level 16 that find_sql_errors would flag as a failure.
    Requires sysadmin, which the harness already needs to read the log at all.
    """
    out, err = _sqlcmd(server, password,
                       "SET NOCOUNT ON; RAISERROR('%s', 10, 1) WITH LOG;" % _esc(marker))
    return out + "\n" + err


def log_rows(stdout):
    """Return the #error_log data rows as lists of tab-split fields.

    A real row's first field is exactly '#error_log'. Error log text can
    contain embedded newlines, which produce continuation lines carrying only
    the tail of `text`; those do not start with the table marker and are
    skipped. The '#errors' result set is likewise excluded (different marker).
    """
    rows = []
    for line in stdout.splitlines():
        fields = line.split("\t")
        if fields and fields[0].strip() == "#error_log":
            rows.append([f.strip() for f in fields])
    return rows


def failed_commands(stdout):
    """Return the generated commands that THREW, from the #errors result set.

    sp_LogHunter swallows a failing xp_readerrorlog command into #errors rather
    than raising it, so this -- not the exit code, and not find_sql_errors -- is
    how a broken generated command is detected. Anything here is a real defect.
    """
    cmds = []
    for line in stdout.splitlines():
        fields = line.split("\t")
        if fields and fields[0].strip() == "#errors":
            cmds.append(line.strip())
    return cmds


def log_header_ok(stdout):
    """True if the #error_log result set header carries every expected column."""
    for line in stdout.splitlines():
        if "log_date" in line and "process_info" in line and "text" in line:
            return all(col in line for col in LOG_COLUMNS)
    return False


def marker_found(stdout, marker):
    """True if any #error_log row's text contains the marker."""
    return any(marker in row[-1] for row in log_rows(stdout))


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


def clean_run(R, group, name, out, err, expect_rows=True):
    """Assert one run was clean: no severe SQL error AND no generated command
    landed in #errors. Returns the parsed rows so callers can assert further.

    This is the workhorse. #errors being empty is the assertion that actually
    matters, because that is where a malformed generated command goes to die
    quietly.
    """
    combined = out + "\n" + err
    errors = find_sql_errors(combined)
    R.check(group, "%s: no severe SQL error" % name, not errors, str(errors[:3]))

    failures = failed_commands(out)
    R.check(group, "%s: no generated command failed (#errors empty)" % name,
            not failures,
            "%d command(s) threw, first: %s" % (len(failures), failures[:1]))

    rows = log_rows(out)
    if expect_rows:
        R.check(group, "%s: returned the #error_log result set" % name,
                log_header_ok(out), "#error_log header missing or incomplete")
    return rows


def smoke_tests(server, password, R):
    """Structural assertions: the proc runs, emits a well-formed result set,
    and honors @help / @debug."""
    grp = "Smoke"

    out, err = run_loghunter(server, password)
    rows = clean_run(R, grp, "default run", out, err)
    R.check(grp, "default run: returned at least one log row "
            "(positive control -- the log is readable)",
            len(rows) > 0, "no rows returned; is the error log empty?")

    malformed = [r for r in rows if len(r) < 4]
    R.check(grp, "default run: every row well-formed (4 fields)",
            not malformed,
            "%d rows, %d malformed: %s" % (len(rows), len(malformed), malformed[:2]))

    # ---- @help = 1 -------------------------------------------------------
    out, err = run_loghunter(server, password, "@help = 1")
    combined = out + "\n" + err
    R.check(grp, "@help = 1: no severe SQL error",
            not find_sql_errors(combined), str(find_sql_errors(combined)[:3]))
    R.check(grp, "@help = 1: returns help text",
            "i'm sp_LogHunter" in out or "sp_LogHunter" in out, "help text not found")
    R.check(grp, "@help = 1: emits no log rows (short-circuits)",
            not log_rows(out), "log rows emitted under @help")

    # ---- @debug = 1 ------------------------------------------------------
    # Scoped to a single custom search so the debug dump of #search is one row
    # rather than ~90, keeping the output small without changing the path.
    out, err = run_loghunter(
        server, password,
        "@custom_message = N'%s', @custom_message_only = 1, @debug = 1" % MARKER)
    combined = out + "\n" + err
    clean_run(R, grp, "@debug = 1", out, err, expect_rows=False)
    missing = [m for m in DEBUG_MARKERS if m not in combined]
    R.check(grp, "@debug = 1: prints diagnostics",
            not missing, "missing debug markers: %s" % missing)


def canary_tests(server, password, R):
    """Bidirectional proof that the search actually searches, using a real
    marker written to the error log."""
    grp = "Canary"

    write_marker(server, password, MARKER)

    # PRESENT: the marker is found when searched for. This is the positive
    # control that makes every absence assertion below non-vacuous.
    out, err = run_loghunter(
        server, password,
        "@custom_message = N'%s', @custom_message_only = 1" % MARKER)
    clean_run(R, grp, "marker search", out, err, expect_rows=False)
    R.check(grp, "marker PRESENT when searched for (proves search works)",
            marker_found(out, MARKER),
            "marker %r not returned; the custom search found nothing" % MARKER)

    # ABSENT: a string never written is not found -- but the run is still
    # clean, so this is a real negative rather than a crash.
    out, err = run_loghunter(
        server, password,
        "@custom_message = N'%s', @custom_message_only = 1" % ABSENT_MARKER)
    clean_run(R, grp, "never-written search", out, err, expect_rows=False)
    R.check(grp, "never-written string ABSENT (search filters, not passes all)",
            not marker_found(out, ABSENT_MARKER),
            "a string that was never logged came back")

    # ABSENT from a default run: none of the ~88 canned strings match the
    # marker, so a default run must not surface it. This proves @custom_message
    # is what found it above, not the canned sweep.
    out, err = run_loghunter(server, password)
    rows_default = clean_run(R, grp, "default run (no custom message)", out, err)
    R.check(grp, "marker ABSENT from a default run (canned searches do not match it)",
            not marker_found(out, MARKER),
            "marker surfaced without @custom_message; it collides with a canned string")

    # @custom_message_only = 0 runs BOTH the canned sweep and the custom
    # search: the marker is found AND the canned results are still there.
    out, err = run_loghunter(
        server, password,
        "@custom_message = N'%s', @custom_message_only = 0" % MARKER)
    rows_both = clean_run(R, grp, "custom + canned", out, err)
    R.check(grp, "@custom_message_only = 0: marker PRESENT (custom search ran)",
            marker_found(out, MARKER), "marker missing when combined with canned sweep")
    R.check(grp, "@custom_message_only = 0: canned sweep still ran "
            "(more rows than the marker alone)",
            len(rows_both) > 1,
            "only %d row(s); the canned searches appear to have been skipped"
            % len(rows_both))

    # And the inverse: only = 1 must NOT run the canned sweep, so it returns
    # strictly fewer rows than the combined run above.
    out, err = run_loghunter(
        server, password,
        "@custom_message = N'%s', @custom_message_only = 1" % MARKER)
    rows_only = log_rows(out)
    R.check(grp, "@custom_message_only = 1: skips the canned sweep "
            "(fewer rows than only = 0)",
            len(rows_only) < len(rows_both),
            "only=1 returned %d rows, only=0 returned %d -- the flag did nothing"
            % (len(rows_only), len(rows_both)))


def noise_filter_tests(server, password, R):
    """The noise filter must delete canned-search hits that match a noise
    pattern, must never delete what @custom_message found, and must not delete
    a real error just because a name inside it contains "spn"."""
    grp = "NoiseFilter"

    for _token, line in NOISE_LINES:
        write_marker(server, password, line)
    write_marker(server, password, ESPN_LINE)

    # One default run covers every "must be filtered" assertion. The ESPN line
    # is the positive control: it is found by the same canned sweep, so a run
    # that returned nothing at all would fail here rather than pass vacuously.
    out, err = run_loghunter(server, password)
    clean_run(R, grp, "default run", out, err)
    R.check(grp, "default run: real error for an ESPN_ database PRESENT "
            "(the unanchored '%SPN%' pattern used to hide it)",
            marker_found(out, ESPN_TOKEN),
            "ESPN_ error line missing from the default run")
    for token, _line in NOISE_LINES:
        R.check(grp, "default run: noise line %s ABSENT "
                "(canned hits that match a noise pattern are still removed)" % token,
                not marker_found(out, token),
                "noise line returned by a canned search")

    # The same lines found by a custom search must all come back.
    for token, _line in NOISE_LINES + [(ESPN_TOKEN, ESPN_LINE)]:
        out, err = run_loghunter(
            server, password,
            "@custom_message = N'%s', @custom_message_only = 1" % token)
        clean_run(R, grp, "custom search %s" % token, out, err, expect_rows=False)
        R.check(grp, "custom search %s: row PRESENT "
                "(the noise filter must not hide what was asked for)" % token,
                marker_found(out, token),
                "custom search returned nothing for text the noise filter matches")

    # Custom + canned together: the custom copy is kept and the canned copy of
    # the same line is removed, so each line shows up once. The harness writes
    # fresh marker lines on every run, so the count is compared with what the
    # custom-only search returns for the same token rather than fixed at one.
    token = NOISE_LINES[-1][0]
    out, err = run_loghunter(
        server, password,
        "@custom_message = N'%s', @custom_message_only = 1" % token)
    only_hits = [r for r in log_rows(out) if token in r[-1]]
    out, err = run_loghunter(
        server, password,
        "@custom_message = N'%s', @custom_message_only = 0" % token)
    rows = clean_run(R, grp, "custom + canned", out, err)
    hits = [r for r in rows if token in r[-1]]
    R.check(grp, "custom + canned: noise line returned once per log line "
            "(no canned duplicate)",
            len(hits) > 0 and len(hits) == len(only_hits),
            "custom + canned returned %d row(s), custom only returned %d"
            % (len(hits), len(only_hits)))


def date_range_tests(server, password, R):
    """Bidirectional proof that the date arguments actually bound the search.

    Dates are computed server-side so no clock skew between this machine and
    the instance can affect the result.
    """
    grp = "DateRange"

    write_marker(server, password, MARKER)

    # A window that contains the write: the marker comes back.
    out, err = run_loghunter(
        server, password,
        "@start_date = @s, @end_date = @e, @custom_message = N'%s', "
        "@custom_message_only = 1" % MARKER,
        preamble="DECLARE @s datetime = DATEADD(HOUR, -1, SYSDATETIME()), "
                 "@e datetime = DATEADD(HOUR, 1, SYSDATETIME()); ")
    clean_run(R, grp, "window containing the write", out, err, expect_rows=False)
    R.check(grp, "marker PRESENT inside its window (proves date args work)",
            marker_found(out, MARKER),
            "marker not returned for a window that contains it")

    # A window 30 days in the past: the same marker must NOT come back. The
    # assertion above proves this run is capable of finding it, so this is a
    # real filter test rather than an empty result set.
    out, err = run_loghunter(
        server, password,
        "@start_date = @s, @end_date = @e, @custom_message = N'%s', "
        "@custom_message_only = 1" % MARKER,
        preamble="DECLARE @s datetime = DATEADD(DAY, -30, SYSDATETIME()), "
                 "@e datetime = DATEADD(DAY, -29, SYSDATETIME()); ")
    clean_run(R, grp, "window before the write", out, err, expect_rows=False)
    R.check(grp, "marker ABSENT outside its window (date range actually filters)",
            not marker_found(out, MARKER),
            "marker returned for a window 30 days before it was written")

    # @first_log_only = 1 still finds a marker written moments ago, since the
    # current log is log 0. Proves the flag narrows scope without breaking it.
    out, err = run_loghunter(
        server, password,
        "@first_log_only = 1, @custom_message = N'%s', "
        "@custom_message_only = 1" % MARKER)
    clean_run(R, grp, "@first_log_only = 1", out, err, expect_rows=False)
    R.check(grp, "@first_log_only = 1: still finds a marker in the current log",
            marker_found(out, MARKER),
            "marker missing when restricted to the first log")


def generated_command_tests(server, password, R):
    """The core matrix. Every case below changes the arguments of the
    xp_readerrorlog reads; each asserts that every read ran cleanly (#errors
    empty). Several are direct regression tests for bugs fixed before."""
    grp = "Generated"

    cases = [
        # (label, args, note)
        ("@days_back = 0 (normalized to -1)", "@days_back = 0", ""),
        ("@days_back positive (normalized to -7)", "@days_back = 7", ""),
        # Regression: an absurd value once overflowed DATEADD and killed the run.
        ("@days_back absurd (clamped to -36500)", "@days_back = -99999", ""),
        ("@days_back = -1", "@days_back = -1", ""),
        ("@first_log_only = 1", "@first_log_only = 1", ""),
        ("@language_id = 1033 explicit", "@language_id = 1033", ""),
    ]
    for label, args, _note in cases:
        out, err = run_loghunter(server, password, args)
        clean_run(R, grp, label, out, err)

    # Regression: in date-range mode @days_back is retired to NULL, and the
    # canary rows then had to fall back to @start_date for their floor. When
    # that fallback was missing the generated command received a NULL date and
    # threw -- straight into #errors, invisible to the caller. All three
    # date-range shapes are covered because the proc fills in whichever date
    # the caller omitted.
    date_cases = [
        ("@start_date only",
         "@start_date = @s",
         "DECLARE @s datetime = DATEADD(DAY, -3, SYSDATETIME()); "),
        ("@end_date only",
         "@end_date = @e",
         "DECLARE @e datetime = SYSDATETIME(); "),
        ("@start_date and @end_date",
         "@start_date = @s, @end_date = @e",
         "DECLARE @s datetime = DATEADD(DAY, -3, SYSDATETIME()), "
         "@e datetime = SYSDATETIME(); "),
    ]
    for label, args, preamble in date_cases:
        out, err = run_loghunter(server, password, args, preamble=preamble)
        clean_run(R, grp, "date-range mode: %s" % label, out, err)

    # Regression: a literal " inside @custom_message closed the quoted
    # xp_readerrorlog argument early and produced "Incorrect syntax near '+'".
    # The command is built by concatenation, so this is a parse-time failure of
    # the GENERATED batch -- exactly what #errors captures.
    write_marker(server, password, QUOTE_MARKER)
    out, err = run_loghunter(
        server, password,
        "@custom_message = N'%s', @custom_message_only = 1" % _esc(QUOTE_MARKER))
    clean_run(R, grp, "@custom_message containing a double quote", out, err,
              expect_rows=False)
    R.check(grp, "@custom_message with a double quote still MATCHES "
            "(quotes doubled, not dropped)",
            marker_found(out, QUOTE_MARKER),
            "quoted marker not returned; the quote handling changed its meaning")

    # A single quote is escaped on the T-SQL side rather than the
    # xp_readerrorlog side, so it exercises a different path.
    out, err = run_loghunter(
        server, password,
        "@custom_message = N'%s', @custom_message_only = 1"
        % _esc("DarlingData's LogHunter"))
    clean_run(R, grp, "@custom_message containing a single quote", out, err,
              expect_rows=False)

    # Regression: a @custom_message longer than 128 characters. While search
    # strings were wrapped in double quotes they parsed as identifiers, which
    # SQL Server caps at 128 characters, so anything longer died with Msg 103
    # ("The identifier that starts with ... is too long") -- into #errors,
    # never onto the caller's screen. Asserting only that it does not throw
    # would be too weak, so the marker is written to the log first and must
    # come back: proof that a long search actually searches.
    write_marker(server, password, LONG_MARKER)
    out, err = run_loghunter(
        server, password,
        "@custom_message = N'%s', @custom_message_only = 1" % _esc(LONG_MARKER))
    clean_run(R, grp, "@custom_message longer than 128 chars", out, err,
              expect_rows=False)
    R.check(grp, "@custom_message of %d chars MATCHES "
            "(no 128-char identifier limit)" % len(LONG_MARKER),
            marker_found(out, LONG_MARKER),
            "long marker not returned; the search string hit a length limit")


def validation_tests(server, password, R):
    """The guard paths that RAISERROR and RETURN before doing any work."""
    grp = "Validation"

    # Invalid @language_id: rejected up front.
    out, err = run_loghunter(server, password, "@language_id = 999999")
    combined = out + "\n" + err
    R.check(grp, "@language_id invalid: rejected with a message",
            "not a valid language_id" in combined,
            "expected language_id rejection, got: %r" % combined[:200])
    R.check(grp, "@language_id invalid: returns no log rows",
            not log_rows(out), "log rows emitted despite invalid language_id")

    # @custom_message_only = 1 with nothing to search for: rejected, because
    # it would otherwise leave #search empty and make the whole run a no-op
    # that reports a clean bill of health.
    for label, args in [
        ("NULL @custom_message", "@custom_message_only = 1"),
        ("empty @custom_message",
         "@custom_message_only = 1, @custom_message = N''"),
    ]:
        out, err = run_loghunter(server, password, args)
        combined = out + "\n" + err
        R.check(grp, "@custom_message_only = 1 with %s: rejected" % label,
                "requires a non-empty @custom_message" in combined,
                "expected rejection, got: %r" % combined[:200])
        R.check(grp, "@custom_message_only = 1 with %s: returns no log rows" % label,
                not log_rows(out), "log rows emitted despite rejection")

    # A valid non-English language_id warns rather than silently returning
    # nothing, because the search strings are English literals. Only asserted
    # when the instance actually has a non-English message set installed --
    # most containers ship 1033 only, and asserting unconditionally would fail
    # for a reason that has nothing to do with the procedure.
    out, _ = _sqlcmd(
        server, password,
        "SET NOCOUNT ON; SELECT TOP (1) CONVERT(varchar(10), m.language_id) "
        "FROM sys.messages AS m WHERE m.language_id <> 1033 "
        "GROUP BY m.language_id;",
        headers=False)
    other = next((l.strip() for l in out.splitlines() if l.strip().isdigit()), None)
    if other:
        out, err = run_loghunter(server, password, "@language_id = %s" % other)
        combined = out + "\n" + err
        R.check(grp, "non-English @language_id warns instead of returning silence",
                "will not translate" in combined,
                "no warning for language_id %s" % other)


def run_fake_log(server, password, lines, args="", before="", after="", archives=None):
    """Run a temporary copy of the installed procedure on a made-up log.

    Each line is (process_info, text) or (process_info, text, seconds), and the
    seconds can have a fraction. Lines
    with the same seconds have the same log_date. The text FAIL makes the read
    fail, and DOOM makes it fail in a way that dooms an open transaction. A read
    in either direction ends at the text STOP, as on Linux at some lines.

    `archives` lists when archives 1, 2, ... ended, as sp_enumerrorlogs reports
    it. A line can then name its archive as a fourth value, and all seconds count
    from @t, midnight yesterday, which is where a run with @days_back = 1 starts.
    """
    values = ", ".join(
        "(DATEADD(MILLISECOND, %d, DATEADD(SECOND, %d, @t)), N'%s', N'%s', %d)"
        % (round((l[2] if len(l) > 2 else 0) * 1000) % 1000,
           round((l[2] if len(l) > 2 else 0) * 1000) // 1000, _esc(l[0]), _esc(l[1]),
           l[3] if len(l) > 3 else 0) for l in lines)
    start = "DATEADD(MINUTE, -10, GETDATE())"
    fake_enum = ""
    call = "@first_log_only = 1"
    if archives is not None:
        start = "CONVERT(date, DATEADD(DAY, -1, GETDATE()))"
        fake_enum = (
            "CREATE TABLE #fake_archives (archive integer, log_date datetime, log_size bigint); "
            "INSERT #fake_archives (archive, log_date, log_size) VALUES (0, GETDATE(), 0)%s; "
            "EXECUTE (N'CREATE PROCEDURE #fake_enum AS SELECT a.archive, a.log_date, a.log_size FROM #fake_archives AS a;'); "
            % "".join(", (%d, DATEADD(SECOND, %d, @t), 0)" % (i, at) for i, at in enumerate(archives, 1)))
        call = "@first_log_only = 0"
    sql = """
SET NOCOUNT ON; SET QUOTED_IDENTIFIER ON; SET ANSI_NULLS ON;
CREATE TABLE #fake (id integer IDENTITY, log_date datetime, process_info nvarchar(100), text nvarchar(4000), archive integer);
/*A whole second, so that a test can say where the seconds start*/
DECLARE @t datetime = CONVERT(varchar(19), %s, 126);
INSERT #fake (log_date, process_info, text, archive) VALUES %s;
%s
EXECUTE (N'CREATE PROCEDURE #fake_read @log integer, @type integer, @text nvarchar(4000), @text2 nvarchar(4000),
    @from nvarchar(30), @to nvarchar(30), @order nvarchar(10) AS
IF EXISTS (SELECT 1/0 FROM #fake AS f WHERE f.text = N''FAIL'') RAISERROR(N''the fake read failed'', 16, 1);
IF EXISTS (SELECT 1/0 FROM #fake AS f WHERE f.text = N''DOOM'') SELECT f.log_date, f.process_info, CONVERT(nvarchar(10), CONVERT(integer, f.text)) FROM #fake AS f;
/*On Linux only a read from the start ends the last line with a line feed*/
SELECT f.log_date, f.process_info, f.text + CASE WHEN @order = N''ASC'' AND f.text = N''corrupt last'' THEN NCHAR(10) ELSE N'''' END FROM #fake AS f
WHERE f.archive = @log AND (@text IS NULL OR CHARINDEX(@text, f.text) > 0) AND f.log_date >= @from AND f.log_date <= @to
AND NOT EXISTS (SELECT 1/0 FROM #fake AS s WHERE s.text = N''STOP'' AND ((@order = N''ASC'' AND s.id <= f.id) OR (@order = N''DESC'' AND s.id >= f.id)))
ORDER BY CASE WHEN @order = N''DESC'' THEN -f.id ELSE f.id END;');
DECLARE @d nvarchar(max) = OBJECT_DEFINITION(OBJECT_ID(N'dbo.sp_LogHunter'));
/*The permission test keeps the real name*/
SET @d = REPLACE(@d, N'N''master.dbo.xp_readerrorlog'',', N'N''@real'',');
SET @d = REPLACE(@d, N'master.dbo.xp_readerrorlog', N'#fake_read');
SET @d = REPLACE(@d, N'N''@real'',', N'N''master.dbo.xp_readerrorlog'',');
IF OBJECT_ID(N'tempdb..#fake_archives') IS NOT NULL SET @d = REPLACE(@d, N'EXECUTE sys.sp_enumerrorlogs', N'EXECUTE #fake_enum');
/*The second read, from the end of the file, is only for Linux*/
SET @d = REPLACE(@d, N'SERVERPROPERTY(N''PathSeparator'')', N'N''/''');
SET @d = STUFF(@d, CHARINDEX(N'dbo.sp_LogHunter', @d), 16, N'#lh_copy');
SET @d = STUFF(@d, 1, CHARINDEX(N'PROCEDURE', @d) - 1, N'CREATE ');
EXECUTE (@d);
%s EXECUTE #lh_copy %s%s; %s
""" % (start, values, fake_enum, before, call, ", " + args if args else "", after)
    return _sqlcmd(server, password, sql)


def read_tests(server, password, R):
    """The read of the log files, and errors that take two lines."""
    grp = "Read"
    tag = "DarlingDataLogHunterRead" + uuid.uuid4().hex

    # ---- real lines ------------------------------------------------------
    # None of the words of the severity 19 text is a search text. Not severity
    # 20: that ends the connection, and sqlcmd can then wait for ever.
    _sqlcmd(server, password, "RAISERROR(N'%s nineteen', 19, 1) WITH LOG;" % tag)
    _sqlcmd(server, password, "RAISERROR(N'%s sixteen corrupt', 16, 1) WITH LOG;" % tag)
    write_marker(server, password, tag + " [@@@] Stra\u00dfe")

    out, err = run_loghunter(server, password)
    rows = clean_run(R, grp, "default run", out, err)
    for word, severity in (("nineteen", 19), ("sixteen corrupt", 16)):
        at = [i for i, r in enumerate(rows) if r[-1] == "%s %s" % (tag, word)]
        below = rows[at[0] + 1] if at and at[0] + 1 < len(rows) else None
        R.check(grp, "real error of severity %d: text, and its Error line under it" % severity,
                len(at) == 1 and below is not None
                and below[-1] == "Error: 50000, Severity: %d, State: 1." % severity
                and below[1:3] == rows[at[0]][1:3],
                "text at %s, below it %s" % (at, below))

    direct, _ = _sqlcmd(
        server, password,
        "SET NOCOUNT ON; DECLARE @f nvarchar(30) = CONVERT(nvarchar(30), DATEADD(DAY, -89, GETDATE()), 121); "
        "EXECUTE master.dbo.xp_readerrorlog 0, 1, N'Microsoft SQL Server 20', NULL, @f, NULL, N'ASC';")
    if "Microsoft SQL Server 20" in direct:
        R.check(grp, "default run: the version line of the log is PRESENT",
                any(r[-1].startswith("Microsoft SQL Server 20") for r in rows),
                "no version line")

    out, err = run_loghunter(server, password, preamble="SET ROWCOUNT 5; ")
    limited = clean_run(R, grp, "SET ROWCOUNT 5 in the session", out, err)
    R.check(grp, "SET ROWCOUNT 5 in the session: no rows lost",
            len(limited) >= len(rows), "%d rows, %d without it" % (len(limited), len(rows)))

    out, err = run_loghunter(
        server, password,
        "@custom_message = N'%s', @custom_message_only = 1; "
        "SELECT state = CONCAT('tran ', @@TRANCOUNT, ' implicit ', @@OPTIONS & 2); "
        "IF @@TRANCOUNT > 0 ROLLBACK" % tag,
        preamble="SET IMPLICIT_TRANSACTIONS ON; ")
    clean_run(R, grp, "IMPLICIT_TRANSACTIONS ON in the session", out, err)
    R.check(grp, "IMPLICIT_TRANSACTIONS ON leaves no transaction open, and it comes back",
            "tran 0 implicit 2" in out, out[-300:] + err[-300:])

    for only in (0, 1):
        for label, text in (("[@@@]", tag + " [@@@]"),
                            ("other case, and SS for sharp s", tag.upper() + " [@@@] STRASSE")):
            out, err = run_loghunter(
                server, password,
                "@custom_message = N'%s', @custom_message_only = %d" % (text, only))
            clean_run(R, grp, "@custom_message with %s, only = %d" % (label, only), out, err)
            R.check(grp, "@custom_message with %s, only = %d: line PRESENT" % (label, only),
                    marker_found(out, tag + " [@@@]"), "not found")

    # A 4000 character text used to be cut off in the command, and the read failed.
    out, err = run_loghunter(
        server, password,
        "@custom_message = @m, @custom_message_only = 1; "
        "SELECT state = CONCAT('tran ', @@TRANCOUNT, ' state ', XACT_STATE()); ROLLBACK",
        preamble="DECLARE @m nvarchar(4000) = REPLICATE(N'''', 4000); BEGIN TRANSACTION; ")
    clean_run(R, grp, "4000 quotes, in a transaction", out, err)
    R.check(grp, "a run in a transaction leaves it open and usable",
            "tran 1 state 1" in out, out[-300:] + err[-300:])

    # ---- a made-up log ---------------------------------------------------
    terse = ("Error: %d, Severity: %d, State: 1. (Params:). The error is printed in terse mode "
             "because there was error during formatting. Tracing, ETW, notifications etc are skipped.")
    long_text = "corrupt " + "x" * 3992

    def e(number, severity, state=1):
        return "Error: %d, Severity: %d, State: %d." % (number, severity, state)

    cases = [
        # (name, lines, arguments, expected (process_info, text), newest first)
        ("terse mode stays, except 18456 and severity 10 or lower",
         [("s1", terse % (17300, 16)), ("s2", terse % (18456, 14)),
          ("s3", terse % (5701, 10)), ("s4", terse % (5703, 9))], "",
         [("s1", terse % (17300, 16))]),
        ("noise takes its Error line along",
         [("s1", e(17806, 20)), ("s1", "SSPI handshake failed with error code 0x8009030c"),
          ("s2", e(18056, 20)), ("s2", "The client was unable to reuse a session with SPID 51"),
          ("s3", e(18456, 14)), ("s3", "Login failed for user 'x'.")], "", []),
        ("Error line of severity 18 with an unwanted text goes, and without a text too",
         [("s1", e(50000, 18)), ("s1", "nothing to see"), ("s2", e(50000, 18))], "", []),
        ("Error line of severity 19 without a text stays",
         [("s1", e(50000, 19))], "", [("s1", e(50000, 19))]),
        ("two errors in one moment keep their own lines",
         [("s1", e(9002, 17, 2)), ("s1", "corrupt a"), ("s1", e(9002, 17, 2)), ("s1", "corrupt b")], "",
         [("s1", "corrupt b"), ("s1", e(9002, 17, 2)), ("s1", "corrupt a"), ("s1", e(9002, 17, 2))]),
        ("two sessions mixed in one moment",
         [("s1", e(824, 24)), ("s2", e(3041, 16)), ("s1", "text one"), ("s2", "corrupt two")], "",
         [("s2", "corrupt two"), ("s2", e(3041, 16)), ("s1", "text one"), ("s1", e(824, 24))]),
        ("an equal error in one moment comes back once",
         [("s1", e(3041, 16)), ("s1", long_text), ("s1", e(3041, 16)), ("s1", long_text),
          ("s2", "corrupt"), ("s2", "corrupt")], "",
         [("s2", "corrupt"), ("s1", long_text), ("s1", e(3041, 16))]),
        ("newest first",
         [("s1", "corrupt 1", 1), ("s1", "corrupt 2", 2), ("s1", "corrupt 3", 2)], "",
         [("s1", "corrupt 3"), ("s1", "corrupt 2"), ("s1", "corrupt 1")]),
        ("@custom_message finds noise, and it brings its Error line",
         [("s1", e(18456, 14)), ("s1", "Login failed for user 'x'.")], "@custom_message = N'login FAILED'",
         [("s1", "Login failed for user 'x'."), ("s1", e(18456, 14))]),
        ("@custom_message finds a text that no other search does, and it brings its Error line",
         [("s1", e(50000, 16)), ("s1", "zebra"), ("s2", e(50000, 16)), ("s2", "horse")], "@custom_message = N'zebra'",
         [("s1", "zebra"), ("s1", e(50000, 16))]),
        ("@custom_message finds a severe error that is noise",
         [("s1", e(18056, 20)), ("s1", "The client was unable to reuse a session with SPID 51")], "@custom_message = N'SPID 51'",
         [("s1", "The client was unable to reuse a session with SPID 51"), ("s1", e(18056, 20))]),
        ("@custom_message finds an Error line, and it brings a text that no other search finds",
         [("s1", e(50000, 16)), ("s1", "zebra")], "@custom_message = N'Error: 50000'",
         [("s1", "zebra"), ("s1", e(50000, 16))]),
        ("@custom_message finds an Error line, and it brings its text",
         [("s1", e(18456, 14)), ("s1", "Login failed for user 'x'.")], "@custom_message = N'Error: 18456'",
         [("s1", "Login failed for user 'x'."), ("s1", e(18456, 14))]),
        ("@custom_message on a wanted text keeps the Error line",
         [("s1", e(3041, 16)), ("s1", "corrupt x")], "@custom_message = N'corrupt x'",
         [("s1", "corrupt x"), ("s1", e(3041, 16))]),
        ("the last line of a log can end with a line feed in the first read",
         [("s1", "corrupt 1", 1), ("s1", "corrupt last", 2)], "", [("s1", "corrupt last"), ("s1", "corrupt 1")]),
        ("canary line from before the window",
         [("s1", "deadlock detected", -30 * 86400), ("s1", "corrupt", -30 * 86400)], "",
         [("s1", "deadlock detected")]),
    ]
    for name, lines, args, expected in cases:
        out, err = run_fake_log(server, password, lines, args)
        rows = clean_run(R, grp, name, out, err)
        got = [(r[2], r[3]) for r in rows]
        R.check(grp, name, got == expected, "got %s" % str(got)[:300])

    for name, lines, expected in (
            ("one line ends both reads",
             [("s1", "corrupt 1", 1), ("s1", "STOP", 2), ("s1", e(824, 24), 3), ("s1", "text", 3), ("s1", "corrupt 2", 4)],
             ["corrupt 2", "text", e(824, 24), "corrupt 1"]),
            ("two lines end a read each",
             [("s1", "corrupt 1", 1), ("s1", "STOP", 2), ("s1", "corrupt lost", 3), ("s1", "STOP", 4), ("s1", "corrupt 2", 5)],
             ["corrupt 2", "corrupt 1"]),
            ("the first read finds nothing",
             [("s1", "STOP", 1), ("s1", "corrupt lost", 2), ("s1", "STOP", 3), ("s1", "corrupt 2", 4)],
             ["corrupt 2"]),
            ("both reads end in one moment",
             [("s1", "corrupt 1", 1), ("s1", "STOP", 1), ("s1", "corrupt lost", 1), ("s1", "STOP", 1), ("s1", "corrupt 2", 1)],
             ["corrupt 2", "corrupt 1"])):
        out, err = run_fake_log(server, password, lines)
        got = [l.split("\t")[-1].strip() for l in out.splitlines() if l.startswith("#error_log\t")]
        R.check(grp, name + ": the lines before and after it are there", got == expected, "got %s" % str(got)[:300])
        R.check(grp, name + ": #errors says where lines can be missing",
                len(failed_commands(out)) == 1 and "Lines can be missing from" in out, (out + err)[-400:])

    for name, lines in (
            ("several lines in one moment", [("s1", "corrupt 1", 1), ("s1", "corrupt 2", 1), ("s2", "corrupt 3", 1)]),
            ("an equal line twice in one moment", [("s1", "corrupt 1", 1), ("s1", "corrupt 1", 1)]),
            ("the last line ends with a line feed", [("s1", "corrupt 1", 2), ("s1", "corrupt last", 2)]),
            ("no line in the window", [("s1", "corrupt old", -86400 * 200)])):
        out, err = run_fake_log(server, password, lines)
        R.check(grp, "both reads have every line, %s: #errors has no gap" % name,
                "Lines can be missing from" not in out and not failed_commands(out), (out + err)[-400:])

    # ---- reads that fail -------------------------------------------------
    state = "SELECT state = CONCAT('tran ', @@TRANCOUNT, ' state ', XACT_STATE()); IF @@TRANCOUNT > 0 ROLLBACK;"
    for name, text, before, wanted in (
            ("failed read", "FAIL", "", "tran 0 "),
            ("failed read in a transaction", "FAIL", "BEGIN TRANSACTION;", "tran 1 state 1")):
        out, err = run_fake_log(server, password, [("s1", text)], "", before, state)
        failed = failed_commands(out)
        R.check(grp, "%s: goes into #errors with its reason" % name,
                len(failed) > 0 and all("the fake read failed" in f for f in failed)
                and "EXECUTE #fake_read 0, 1, NULL, NULL, N'" in out,
                (out + err)[-300:])
        R.check(grp, "%s: transaction state is as before" % name, wanted in out, (out + err)[-300:])

    out, err = run_fake_log(server, password, [("s1", "DOOM")], "", "BEGIN TRANSACTION;", state)
    R.check(grp, "read that dooms the transaction: the real error, not 3930",
            "Msg 245" in out + err and "Msg 3930" not in out + err, (out + err)[-300:])


INFO = " This is an informational message only. No user action is required."

# Texts of real messages that a default run must return. {m} is the marker.
# The first list also carries the informational sentence, which the noise filter removes.
TROUBLE_INFO_LINES = [
    (1480, 'The availability group database "{m}" is changing roles from "PRIMARY" to "RESOLVING" because the '
           'mirroring session or availability group failed over due to role synchronization.'),
    (5276, "Exhaustive search of '{m}' (database ID 5) for inconsistencies failed due to exception 1, state 1. "),
    (8562, "The connection has been lost with Microsoft Distributed Transaction Coordinator (MS DTC). {m}"),
    (17147, "SQL Server is terminating because of a system shutdown. {m}"),
    (17148, "SQL Server is terminating in response to a 'stop' request from Service Control Manager. {m}"),
    (17676, "SQL Server shutdown due to Ctrl-C or Ctrl-Break signal. {m}"),
    (18400, "The background checkpoint thread has encountered an unrecoverable error. The checkpoint process is "
            "terminating so that the thread can clean up its resources. {m}"),
    (19432, 'Always On Availability Groups transport has detected a missing log block for availability database "{m}".'),
    (19491, "Always On: The Windows Server Failover Clustering (WSFC) service was started using /forcequorum. {m}"),
    (35267, "Always On Availability Groups connection with secondary database terminated for primary database '{m}' "
            "on the availability replica 'r' with Replica ID: {{0}}."),
    (41048, "Always On Availability Groups: Local Windows Server Failover Clustering service has become unavailable. {m}"),
    (41049, "Always On Availability Groups: Local Windows Server Failover Clustering node is no longer online. {m}"),
    (41091, "Always On: The local replica of availability group '{m}' is going offline because either the lease "
            "expired or lease renewal failed."),
    (41095, "Always On: Explicitly transitioning the state of the Windows Server Failover Clustering (WSFC) resource "
            "that corresponds to availability group '{m}' to Failed. The resource state is not consistent with the "
            "availability group state in the instance of SQL Server."),
    (41096, "Always On: The local replica of availability group '{m}' is being removed. The instance of SQL Server "
            "failed to validate the integrity of the availability group configuration in the Windows Server Failover "
            "Clustering (WSFC) store."),
    (41098, "Always On: The local replica of availability group '{m}' is restarting, because it failed to read the "
            "persisted configuration."),
    (41354, "The XTP background checkpoint thread encountered an unrecoverable error ('1') for database '{m}'. The "
            "checkpoint process is terminating so that the thread can clean up its resources."),
]

TROUBLE_LINES = [
    (908, "Filegroup f in database {m} is unavailable because it is Offline. Restore or alter the filegroup to be available."),
    (3410, "Data in filegroup {m} is offline, and deferred transactions exist. Use RESTORE to recover the filegroup."),
    (3412, "Warning: The server instance was started using minimal configuration startup option (-f). {m}"),
    (3908, "Could not run BEGIN TRANSACTION in database '{m}' because the database is in emergency mode or is damaged."),
    (6532, ".NET Framework execution was aborted by escalation policy because of out of memory. {m}"),
    (14420, "The log shipping primary database {m} has backup threshold of 60 minutes and has not performed a backup."),
    (17305, "SQL server is started in a safe boot mode. No new connections can be created. {m}"),
    (17750, "Could not load the DLL {m}, or one of the DLLs it references. Reason: 126."),
    (26015, "Unable to load user-specified certificate. {m}"),
    (28025, "The security certificate bound to database principal (Id: 5) has expired. {m}"),
    (35201, "A connection timeout has occurred while attempting to establish a connection to availability replica '{m}'."),
    (35264, "Always On Availability Groups data movement for database '{m}' has been suspended for the following reason: \"user\"."),
    ("Long Sync IO", "Long Sync IO: Scheduler 1 had 1 Sync IOs in nonpreemptive mode longer than 1000 ms {m}"),
    ("shutdown", "SQL Server shutdown has been initiated {m}"),
    ("1204", "Deadlock encountered .... Printing deadlock information {m}"),
    ("1222 list", "deadlock-list {m}"),
    ("1222 victim", " deadlock victim=process{m}"),
]

# A canned search finds each of these, and the noise filter must remove it.
HARMLESS_LINES = [
    ("41058", "Always On: The local replica of availability group '{m}' is starting. (error)" + INFO),
    ("35266", "Always On Availability Groups connection with secondary database established for primary database "
              "'{m}'. (error)" + INFO),
    ("41092", "Always On: The availability replica manager is going offline because SQL Server is shutting down. {m}" + INFO),
    ("lock allocation", "Using dynamic lock allocation.  Initial allocation of 2500 Lock blocks and 5000 Lock Owner "
                        "blocks per node.  This is an informational message only.  No user action is required. {m}"),
    ("xpstar.dll", "Using 'xpstar.dll' version '{m}' to execute extended stored procedure 'xp_readerrorlog'. This is "
                   "an informational message only; no user action is required."),
]


def lines_tests(server, password, R):
    """Which lines a default run returns and removes, and the messages about
    permissions and dates."""
    grp = "Lines"
    run = uuid.uuid4().hex[:12]

    wanted = [("w%02dq%s" % (i, run), label, text + (INFO if i < len(TROUBLE_INFO_LINES) else ""))
              for i, (label, text) in enumerate(TROUBLE_INFO_LINES + TROUBLE_LINES)]
    harmless = [("h%02dq%s" % (i, run), label, text)
                for i, (label, text) in enumerate(HARMLESS_LINES)]
    sql = "SET NOCOUNT ON; "
    for m, _label, text in wanted + harmless:
        sql += "RAISERROR(N'%s', 10, 1) WITH LOG; " % _esc(text.format(m=m))
    bare = ["executionStack", "stackFrames"]
    for text in bare:
        sql += "RAISERROR(N'  %s', 10, 1) WITH LOG; " % text
    _sqlcmd(server, password, sql)

    out, err = run_loghunter(server, password)
    rows = clean_run(R, grp, "default run", out, err)
    for m, label, _text in wanted:
        R.check(grp, "default run: %s PRESENT" % label, marker_found(out, m), "line missing")
    for m, label, _text in harmless:
        R.check(grp, "default run: %s ABSENT" % label, not marker_found(out, m), "harmless line returned")
    for text in bare:
        R.check(grp, "default run: bare %s line ABSENT" % text,
                not any(row[-1] == text for row in rows), "bare line returned")

    # The removed lines are in the log: a custom search returns them.
    out, err = run_loghunter(server, password, "@custom_message = N'q%s', @custom_message_only = 1" % run)
    for m, label, _text in harmless:
        R.check(grp, "custom search: %s PRESENT" % label, marker_found(out, m), "line was not written")
    for text in bare:
        out, err = run_loghunter(server, password, "@custom_message = N'%s', @custom_message_only = 1" % text)
        R.check(grp, "custom search: bare %s line PRESENT" % text,
                any(row[-1] == text for row in log_rows(out)), "line was not written")

    # A future @start_date alone names @start_date, not an @end_date nobody gave.
    out, err = run_loghunter(server, password, "@start_date = '29990101'")
    R.check(grp, "future @start_date alone: message says so",
            "@start_date is in the future" in out + err and "@end_date" not in out + err, repr((out + err)[:200]))
    out, err = run_loghunter(server, password, "@start_date = '29990102', @end_date = '29990101'")
    R.check(grp, "reversed dates: message unchanged",
            "@start_date must be earlier than @end_date" in out + err, repr((out + err)[:200]))

    # Azure SQL Database cannot run here, so check the order of the two tests in the code.
    out, _ = _sqlcmd(server, password,
                     "SET NOCOUNT ON; SELECT CASE WHEN CHARINDEX(N'This will not run on Azure', d.t) BETWEEN 1 AND "
                     "CHARINDEX(N'does not have EXECUTE permission', d.t) THEN 'OK' ELSE 'BAD' END "
                     "FROM (SELECT t = OBJECT_DEFINITION(OBJECT_ID(N'dbo.sp_LogHunter'))) AS d;", headers=False)
    R.check(grp, "platform test comes before the permission test", "OK" in out, out.strip())

    # Archived logs: a login with only EXECUTE gets a message that names a
    # permission, and that permission alone makes the message go away.
    login = "lh_lines_" + run
    note = "Archived error logs need the "
    try:
        out, err = _sqlcmd(
            server, password,
            "CREATE LOGIN {0} WITH PASSWORD = N'Aa1!{1}', CHECK_POLICY = OFF; CREATE USER {0} FOR LOGIN {0}; "
            "GRANT EXECUTE ON sys.xp_readerrorlog TO {0}; GRANT EXECUTE ON dbo.sp_LogHunter TO {0};"
            .format(login, uuid.uuid4().hex))
        R.check(grp, "test login created", not find_sql_errors(out + "\n" + err), (out + err)[:200])
        out, _ = _sqlcmd(server, password,
                         "SET NOCOUNT ON; SELECT CASE WHEN CONVERT(integer, SERVERPROPERTY('ProductMajorVersion')) >= 16 "
                         "THEN 'VIEW ANY ERROR LOG' ELSE 'VIEW SERVER STATE' END;", headers=False)
        permission = out.strip()
        args = "@custom_message = N'q%s', @custom_message_only = 1" % run
        as_login = "EXECUTE AS LOGIN = N'%s'; " % login
        out, err = run_loghunter(server, password, args, as_login)
        clean_run(R, grp, "login without the permission", out, err)
        R.check(grp, "login without the permission: message names %s" % permission,
                note + permission + " permission" in out + err, repr((out + err)[:200]))
        R.check(grp, "login without the permission: current log is read",
                marker_found(out, "q" + run), "no rows from the current log")
        _sqlcmd(server, password, "GRANT %s TO %s;" % (permission, login))
        out, err = run_loghunter(server, password, args, as_login)
        clean_run(R, grp, "login with %s" % permission, out, err)
        R.check(grp, "login with %s: no message, log is read" % permission,
                note not in out + err and marker_found(out, "q" + run), repr((out + err)[:200]))
    finally:
        _sqlcmd(server, password, "DROP USER IF EXISTS {0}; DROP LOGIN {0};".format(login))


def healthy_lines_tests(server, password, R):
    """Lines of snapshot backups, new log files and clean DBCC checks, and two
    errors that a default run must find."""
    grp = "Healthy"

    def frozen(name, at):
        return ("spid9", "I/O is frozen on database %s. No user action is required. However, if I/O is not "
                         "resumed promptly, you could cancel the backup." % name, at)

    def resumed(name, at):
        return ("spid9", "I/O was resumed on database %s. No user action is required." % name, at)

    def session(name, at):
        return ("spid9", "Database '%s' originally suspended for snapshot backup in session 80 successfully "
                         "resumed in session 80." % name, at)

    def snapshot(name, start, end):
        return [frozen(name, start), resumed(name, end), session(name, end)]

    def dbcc(what, found, repaired, before=""):
        return ("spid9", "%sDBCC %s executed by sa found %d errors and repaired %d errors. Elapsed time: 0 hours 0 "
                         "minutes 1 seconds.  Internal database snapshot has split point LSN = 0000002f:000019f8:0001 "
                         "and first LSN = 0000002f:000019e8:0001." % (before, what, found, repaired))

    # Every case has this line too, so an empty result cannot pass.
    control = ("spid1", "corrupt control", -86400)
    odd = ["a'b", "a b", "a[b]c", "a%", "a_", "a]", "a. No user", "[a-z]", "\u00e4\u6f22"]
    odd_quick = [line for i, name in enumerate(odd) for line in snapshot(name, i, i + 1)]
    odd_slow = [line for i, name in enumerate(odd) for line in snapshot(name, i, i + 100)]
    odd_slow.sort(key=lambda line: line[2])
    found_ten = [dbcc("CHECKDB (a)", 10, 0), dbcc("CHECKDB (a)", 0, 10), dbcc("CHECKDB (a)", 10, 10),
                 dbcc("CHECKTABLE (a.dbo.t) WITH no_infomsgs", 1, 0),
                 dbcc("CHECKDB (a, repair_allow_data_loss)", 0, 0, "EMERGENCY MODE ")]
    version = ("s1", "Microsoft SQL Server 2022 (RTM) - 16.0.1000.6 (X64)")
    maker = ("s1", "System Manufacturer: 'x', System Model: 'y'.")
    sidelist = ("s1", "[VersionCleaner][DbId:5]: Cleanup of sidelist aborted due to timeout 5 minutes.")
    aborted = ("s1", "Background task: DbId 5, Msg 3602, Level 25, State 124, Execution aborted.")
    # "This an" is how SQL Server spells it.
    single_user = ("s1", "SQL Server started in single-user mode. This an informational message only. "
                         "No user action is required.")
    lock_timeout = [("s1", "Error: 1222, Severity: 16, State: 18."), ("s1", "Lock request time out period exceeded.")]

    def flag(what, number):
        return ("s1", "DBCC TRACE%s %d, server process ID (SPID) 51. This is an informational message only; no user "
                      "action is required." % (what, number))

    reused = snapshot("a", 0, 1) + snapshot("a", 100, 200) + snapshot("a", 300, 301) + [frozen("a", 400)] \
        + snapshot("a", 500, 501)

    cases = [
        # (name, lines, arguments, expected lines, oldest first)
        ("quick snapshot goes", snapshot("a", 0, 1), "", []),
        ("snapshot of exactly 2 seconds goes", snapshot("a", 0, 2), "", []),
        ("snapshot of 2.01 seconds stays", snapshot("a", 0, 2.01), "", snapshot("a", 0, 2.01)),
        ("snapshot from 0.9 to 2.1 (1.2 seconds) goes", snapshot("a", 0.9, 2.1), "", []),
        ("snapshot from 0.9 to 3.1 (2.2 seconds) stays", snapshot("a", 0.9, 3.1), "", snapshot("a", 0.9, 3.1)),
        ("snapshot from 0.1 to 2.9 (2.8 seconds) stays", snapshot("a", 0.1, 2.9), "", snapshot("a", 0.1, 2.9)),
        ("freeze without a resume stays", [frozen("a", 0)], "", [frozen("a", 0)]),
        ("new freeze without a resume stays", [frozen("a", 590)], "", [frozen("a", 590)]),
        ("resume without a freeze stays", [resumed("a", 0), session("a", 0)], "", [resumed("a", 0), session("a", 0)]),
        ("freeze with the clock set back before the resume stays",
         [frozen("a", 100), resumed("a", 5)], "", [resumed("a", 5), frozen("a", 100)]),
        ("resume of an earlier freeze and the next freeze stay",
         [resumed("a", 0), session("a", 0), frozen("a", 10)], "",
         [resumed("a", 0), session("a", 0), frozen("a", 10)]),
        ("each snapshot of a database is judged alone", reused, "", snapshot("a", 100, 200) + [frozen("a", 400)]),
        ("two databases in one snapshot, one is slow",
         [frozen("a", 0), frozen("b", 0), resumed("a", 1), session("a", 1), resumed("b", 100), session("b", 100)], "",
         [frozen("b", 0), resumed("b", 100), session("b", 100)]),
        ("a name that is the start of another name",
         [frozen("ab", 0), frozen("a", 0), resumed("ab", 1), session("ab", 1)], "", [frozen("a", 0)]),
        ("names that a LIKE pattern would mix up",
         [frozen("a_c", 0), frozen("a%", 0), resumed("abc", 1), resumed("a%", 2)], "",
         [frozen("a_c", 0), resumed("abc", 1)]),
        ("odd names, quick snapshots go", odd_quick, "", []),
        ("odd names, slow snapshots stay", odd_slow, "", odd_slow),
        ("@custom_message keeps a quick snapshot", snapshot("a", 0, 1) + snapshot("b", 2, 3),
         "@custom_message = N'on database a.'", [frozen("a", 0), resumed("a", 1)]),
        ("lines of a new log file go, version and manufacturer stay",
         [("s1", "Attempting to cycle error log. This is an informational message only; no user action is required."),
          version, maker,
          ("s1", "Logging SQL Server messages in file 'D:\\Log\\ERROR'."),
          ("s1", "The service account is 'NT Service\\MSSQLSERVER'. This is an informational message; no user action "
                 "is required."),
          ("s1", "The error log has been reinitialized. See the previous log for older entries.")], "",
         [version, maker]),
        ("lines that only look like those of a new log file stay",
         [("s1", "Unable to cycle error log file from 'a' to 'b' due to OS error '5'."),
          ("s1", "The error is real. This is an informational message; no user action is required.")], "",
         [("s1", "Unable to cycle error log file from 'a' to 'b' due to OS error '5'."),
          ("s1", "The error is real. This is an informational message; no user action is required.")]),
        ("DBCC checks without errors go",
         [dbcc("CHECKDB (a)", 0, 0), dbcc("CHECKDB (a) WITH no_infomsgs", 0, 0), dbcc("CHECKTABLE (a.dbo.t)", 0, 0),
          dbcc("CHECKFILEGROUP (a, 1)", 0, 0), dbcc("CHECKALLOC (a, noindex)", 0, 0), dbcc("CHECKCATALOG (a)", 0, 0)],
         "", []),
        ("DBCC checks with errors or repairs stay", found_ten, "", found_ten),
        ("@custom_message keeps a clean DBCC check", [dbcc("CHECKDB (a)", 0, 0)], "@custom_message = N'CHECKDB (a)'",
         [dbcc("CHECKDB (a)", 0, 0)]),
        ("cleanup of the version store that gave up is found", [sidelist], "", [sidelist]),
        ("error of a background task in one line is found", [aborted], "", [aborted]),
        ("trace flags are found, except 3604",
         [flag("ON", 1222), flag("OFF", 1222), flag("ON", 3604), flag("OFF", 3604)], "",
         [flag("ON", 1222), flag("OFF", 1222)]),
        ("a start in single-user mode is found", [single_user], "", [single_user]),
        ("error 1222 is found, with its Error line", lock_timeout, "", lock_timeout),
    ]
    for name, lines, args, expected in cases:
        out, err = run_fake_log(server, password, [control] + lines, args)
        rows = clean_run(R, grp, name, out, err)
        got = [r[3] for r in rows][::-1]
        R.check(grp, name, got == [control[1]] + [line[1] for line in expected], "got %s" % str(got)[:400])


def null_warning_tests(server, password, R):
    """A snapshot that ends, and one that has no resume line: no NULL reaches an aggregate."""
    lines = [("spid1", "corrupt control", -86400)]
    for name, words, at in (("a", "is frozen", 0), ("a", "was resumed", 1), ("b", "is frozen", 5)):
        lines.append(("spid9", "I/O %s on database %s. No user action is required.%s"
                      % (words, name, " However, if I/O is not resumed promptly, you could cancel the backup."
                         if words == "is frozen" else ""), at))
    out, err = run_fake_log(server, password, lines)
    text = out + "\n" + err
    R.check("NullWarning", "a run sends no warning about NULLs in an aggregate",
            "corrupt control" in out and not find_sql_errors(text)
            and "Null value is eliminated" not in text, text[-300:])


def archive_tests(server, password, R):
    """Which archives are read, when a clock change puts their dates an hour off."""
    grp = "Archives"
    minute, hour = 60, 3600
    dates = "@start_date = @s, @end_date = @e"

    def window(start, end):
        return "DECLARE @s datetime = DATEADD(SECOND, %d, @t), @e datetime = DATEADD(SECOND, %d, @t);" % (start, end)

    cases = [
        # (name, arguments, before, reported ends of the archives, lines, expected files, expected lines)
        ("@days_back: an archive reported an hour early is read",
         "@days_back = 1", "", [-30 * minute, -48 * hour],
         [("s1", "corrupt a", 30 * minute, 1)], [1, 0], ["corrupt a"]),
        ("@days_back: an archive that ended 62 minutes before the window is not read",
         "@days_back = 1", "", [-62 * minute], [("s1", "corrupt a", 0, 0)], [0], ["corrupt a"]),
        ("@start_date: an archive reported an hour early is read",
         dates, window(3 * hour, 3 * hour + 34 * minute), [2 * hour + 32 * minute, -48 * hour],
         [("s1", "corrupt a", 3 * hour + 32 * minute, 1)], [1, 0], ["corrupt a"]),
        ("@start_date: an archive reported an hour and 59 seconds early is read",
         dates, window(3 * hour + 30, 4 * hour), [2 * hour, -48 * hour],
         [("s1", "corrupt a", 3 * hour + 59, 1)], [1, 0], ["corrupt a"]),
        ("@start_date: an archive that ended 62 minutes before the window is not read",
         dates, window(3 * hour, 4 * hour), [3 * hour - 62 * minute],
         [("s1", "corrupt a", 3 * hour, 0)], [0], ["corrupt a"]),
        ("@end_date: an archive whose start is reported an hour late is read",
         dates, window(3 * hour, 3 * hour + 30 * minute), [9 * hour, 4 * hour + 10 * minute],
         [("s1", "corrupt b", 3 * hour + 5 * minute, 2), ("s1", "corrupt a", 3 * hour + 15 * minute, 1)],
         [2, 1], ["corrupt a", "corrupt b"]),
        ("@end_date: an archive that began 61 minutes after the window is not read",
         dates, window(3 * hour, 3 * hour + 30 * minute), [9 * hour, 4 * hour + 31 * minute],
         [("s1", "corrupt b", 3 * hour + 5 * minute, 2)], [2], ["corrupt b"]),
    ]
    for name, args, before, archives, lines, files, expected in cases:
        out, err = run_fake_log(server, password, lines, args + ", @debug = 1", before, "", archives)
        rows = clean_run(R, grp, name, out, err)
        # The read of every line has NULL as its text; the canary searches have a text.
        read = [int(n) for n in re.findall(r"@c: EXECUTE #fake_read (\d+), 1, NULL", out + err)]
        # The current log starts after the window of the @end_date cases, so only the archives count.
        if "@end_date" in name:
            read = [n for n in read if n > 0]
        got = [r[3] for r in rows]
        R.check(grp, name, read == files and got == expected, "read files %s, got %s" % (read, got))


def preflight(server, password):
    out, _ = _sqlcmd(
        server, password,
        "SET NOCOUNT ON; SELECT CASE WHEN OBJECT_ID(N'dbo.sp_LogHunter', N'P') "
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

    print("Running sp_LogHunter assertion tests against %s..." % args.server)
    print()

    if not preflight(args.server, args.password):
        print("ERROR: dbo.sp_LogHunter is not installed in master on %s." % args.server)
        print("Install sp_LogHunter.sql before running this harness.")
        sys.exit(1)

    R = Results()
    smoke_tests(args.server, args.password, R)
    canary_tests(args.server, args.password, R)
    noise_filter_tests(args.server, args.password, R)
    read_tests(args.server, args.password, R)
    lines_tests(args.server, args.password, R)
    healthy_lines_tests(args.server, args.password, R)
    null_warning_tests(args.server, args.password, R)
    archive_tests(args.server, args.password, R)
    date_range_tests(args.server, args.password, R)
    generated_command_tests(args.server, args.password, R)
    validation_tests(args.server, args.password, R)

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
