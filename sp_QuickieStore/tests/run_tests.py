"""
sp_QuickieStore assertion test harness
======================================
sp_QuickieStore is ~20,000 lines that assemble a large dynamic SQL statement
whose SHAPE changes with almost every one of its 60 parameters: @sort_order
alone accepts 35+ values, each producing a different ORDER BY and column set,
and @wait_filter / @execution_type_desc / @query_type / @expert_mode /
@format_output each rewrite the statement again.

That is where this procedure's bugs live. A parameter combination nobody has
run assembles SQL that is malformed or references a column that is not in that
shape, and it fails only at EXECUTION -- compiling the procedure proves nothing,
because the statement that breaks is built at runtime from string fragments.

So the core of this harness is a parameter matrix: run the procedure across
every @sort_order, every @wait_filter, every @execution_type_desc and
@query_type, in both @expert_mode and @format_output states, and assert each
run executes cleanly and reaches completion. Every run executes the dynamic SQL
it just built, which is the only way to catch this class of defect.

On top of that, a few BIDIRECTIONAL filter assertions (finding present when the
filter should match, absent when it should not) prove the filters actually
filter rather than being silently ignored.

Fixture: the harness builds its own scratch database with Query Store enabled,
runs a small varied workload (ad hoc queries at different costs plus a stored
procedure, so @query_type has both kinds to separate), flushes Query Store, and
drops the database at the end. Nothing outside that database is touched.

Usage:
    python run_tests.py [--server SQL2022] [--password L!nt0044] [--part 1/2]

Exits 1 if any assertion fails.
"""

import argparse
import calendar
import datetime
import math
import os
import re
import shlex
import subprocess
import sys
import tempfile
import time

TEST_DB = "quickiestore_test"

# The footer result set the procedure always emits last. Its presence proves the
# run reached completion rather than dying midway, and is the positive control
# for every "no rows" / absence assertion.
DONE_MARKER = "brought to you by darling data!"

# Every @sort_order the procedure documents. Each one builds a different
# ORDER BY (and for the wait sorts, joins query_store_wait_stats), so this is
# the highest-value axis in the matrix.
SORT_ORDERS = [
    "cpu", "logical reads", "physical reads", "writes", "duration", "memory",
    "tempdb", "executions", "recent", "plan count by hashes",
    "cpu waits", "lock waits", "locks waits", "latch waits", "latches waits",
    "buffer latch waits", "buffer latches waits", "buffer io waits",
    "log waits", "log io waits", "network waits", "network io waits",
    "parallel waits", "parallelism waits", "memory waits", "total waits",
    "rows",
    "total cpu", "total logical reads", "total physical reads", "total writes",
    "total duration", "total memory", "total tempdb", "total rows",
    # the avg/average prefixes the help text says are also accepted
    "avg cpu", "average duration", "avg tempdb",
]

WAIT_FILTERS = [
    "cpu", "lock", "latch", "buffer latch", "buffer io", "log io",
    "network io", "parallelism", "memory",
]

EXECUTION_TYPES = ["regular", "aborted", "exception", "failed"]

QUERY_TYPES = ["ad hoc", "adhoc", "proc", "procedure"]


def _sqlcmd_prefix():
    """The sqlcmd binary plus any connection args, overridable via environment
    so one harness runs both locally and in CI. Locally SQLCMD_BIN defaults to
    'sqlcmd' on PATH and SQLCMD_CONN_ARGS is empty; CI sets SQLCMD_BIN to the
    go-based sqlcmd and SQLCMD_CONN_ARGS to '-C -N disable' -- trust the
    container's self-signed cert and disable encryption, which the modern Go
    TLS stack needs to connect to the SQL Server 2017 container."""
    return [os.environ.get("SQLCMD_BIN", "sqlcmd")] + shlex.split(
        os.environ.get("SQLCMD_CONN_ARGS", ""))


def _sqlcmd(server, password, sql, database="master", timeout=300, width=200,
            sep="\t"):
    """Run a batch and return (stdout, stderr) decoded as UTF-8.

    -y 200 truncates variable-length columns in the OUTPUT, which keeps the
    captured text small: the main result set carries query_plan as full
    ShowPlanXML and we only ever need enough of a column to detect errors and
    count rows, never the whole plan.
    """
    cmd = _sqlcmd_prefix() + [
        "-S", server, "-U", "sa", "-P", password,
        "-d", database,
        "-W",            # trim trailing spaces
        "-w", "65535",   # do not wrap wide rows
        "-y", str(width),  # truncate wide columns (plan XML) so rendering is fast
        "-s", sep,       # column separator
        "-Q", sql,
    ]
    r = subprocess.run(cmd, capture_output=True, timeout=timeout)
    return ((r.stdout or b"").decode("utf-8", errors="replace"),
            (r.stderr or b"").decode("utf-8", errors="replace"))


def _esc(s):
    """Escape a T-SQL single-quoted literal."""
    return s.replace("'", "''")


def find_sql_errors(text):
    """Severity 16+ errors from either stream. go-sqlcmd reports SQL errors on
    stdout, so both have to be checked. Msg 4060/911 ("Cannot open database")
    are only Level 11 but mean the batch never ran, so catch those too."""
    if not text:
        return []
    pattern = r"Msg (?:\d+, Level (?:1[6-9]|2\d)|4060|911)[^\n]*"
    return re.findall(pattern, text)


def run_qs(server, password, extra="", timeout=300, database_name=TEST_DB,
           width=200, home="master", sep="\t"):
    """Run sp_QuickieStore against the scratch database, always naming it
    explicitly, and return (stdout, combined-for-error-scanning). home is
    the database the procedure runs from; its collation decides how the
    procedure compares its own parameters."""
    sql = ("SET NOCOUNT ON; EXECUTE dbo.sp_QuickieStore "
           "@database_name = '%s'%s;" % (_esc(database_name), extra))
    out, err = _sqlcmd(server, password, sql, database=home, timeout=timeout,
                       width=width, sep=sep)
    return out, out + "\n" + err


def completed(stdout):
    """True if the procedure reached its final footer result set."""
    return DONE_MARKER in stdout


def result_rows(stdout):
    """Count of main result-set rows (each begins with the source column)."""
    return sum(1 for line in stdout.splitlines()
               if line.startswith("runtime_stats") or line.startswith("plan_forcing"))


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
        self.items.append({"group": group, "name": name,
                           "passed": bool(condition), "detail": detail})

    @property
    def passed(self):
        return sum(1 for r in self.items if r["passed"])

    @property
    def failed(self):
        return sum(1 for r in self.items if not r["passed"])


FIXTURE_SQL = """
SET NOCOUNT ON;
IF DB_ID(N'{db}') IS NOT NULL
BEGIN
    ALTER DATABASE {db} SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE {db};
END;
CREATE DATABASE {db};
ALTER DATABASE {db} SET QUERY_STORE = ON
    (OPERATION_MODE = READ_WRITE, DATA_FLUSH_INTERVAL_SECONDS = 60,
     INTERVAL_LENGTH_MINUTES = 1, QUERY_CAPTURE_MODE = ALL);
""".format(db=TEST_DB)

# Second batch: runs inside the scratch database. Kept separate because it needs
# the database to exist and to be the connection context.
WORKLOAD_SQL = """
SET NOCOUNT ON;
CREATE TABLE dbo.t
(
    id integer NOT NULL IDENTITY PRIMARY KEY,
    a integer NOT NULL,
    b varchar(100) NOT NULL
);

INSERT dbo.t WITH (TABLOCK) (a, b)
SELECT TOP (50000) ac1.column_id, REPLICATE('x', 50)
FROM sys.all_columns AS ac1 CROSS JOIN sys.all_columns AS ac2;

EXECUTE (N'CREATE PROCEDURE dbo.qs_test_proc AS BEGIN SELECT c = COUNT_BIG(*) FROM dbo.t WHERE a % 7 = 0; END;');

DECLARE @i integer = 0, @c bigint;
WHILE @i < 12
BEGIN
    SELECT @c = COUNT_BIG(*) FROM dbo.t WHERE a > 5;
    SELECT @c = SUM(CONVERT(bigint, a)) FROM dbo.t WHERE b LIKE 'x%';
    SELECT @c = COUNT_BIG(*) FROM dbo.t AS t1 JOIN dbo.t AS t2 ON t2.a = t1.a WHERE t1.id < 400;
    EXECUTE dbo.qs_test_proc;
    SET @i += 1;
END;

-- Parameter sensitivity fixture for @find_parameter_sensitive: a skewed table
-- (group 1 has 100k rows, groups 2-501 have one each) and a procedure compiled
-- on a tiny group so the seek + lookup plan gets reused for the giant group.
-- One plan shape, four orders of magnitude of cpu swing, flat-ish row counts.
CREATE TABLE dbo.skew
(
    id integer NOT NULL IDENTITY PRIMARY KEY,
    grp integer NOT NULL,
    pad char(200) NOT NULL
);

INSERT dbo.skew WITH (TABLOCK) (grp, pad)
SELECT TOP (100000) 1, REPLICATE('x', 200)
FROM sys.all_columns AS ac1 CROSS JOIN sys.all_columns AS ac2;

INSERT dbo.skew (grp, pad)
SELECT TOP (500) 1 + ROW_NUMBER() OVER (ORDER BY ac1.object_id), REPLICATE('y', 200)
FROM sys.all_columns AS ac1;

CREATE INDEX ix_grp ON dbo.skew (grp);

EXECUTE (N'CREATE PROCEDURE dbo.qs_sniff_proc (@grp integer) AS BEGIN SET NOCOUNT ON; DECLARE @c bigint, @p char(200); SELECT @c = COUNT_BIG(*) FROM dbo.skew AS s WHERE s.grp = @grp; SELECT TOP (10) @p = s2.pad FROM dbo.skew AS s2 WHERE s2.grp = @grp ORDER BY s2.pad; END;');

DECLARE @g integer = 0;
WHILE @g < 6
BEGIN
    EXECUTE dbo.qs_sniff_proc @grp = 5;
    SET @g += 1;
END;
EXECUTE dbo.qs_sniff_proc @grp = 1;
EXECUTE dbo.qs_sniff_proc @grp = 1;
EXECUTE dbo.qs_sniff_proc @grp = 1;
EXECUTE dbo.qs_sniff_proc @grp = 301;
EXECUTE dbo.qs_sniff_proc @grp = 302;
EXECUTE dbo.qs_sniff_proc @grp = 303;

EXECUTE sys.sp_query_store_flush_db;
"""

CLEANUP_SQL = """
SET NOCOUNT ON;
IF DB_ID(N'{db}') IS NOT NULL
BEGIN
    ALTER DATABASE {db} SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE {db};
END;
""".format(db=TEST_DB)

# Text searches run under a binary collation. query_sql_text is
# SQL_Latin1_General_CP1_CI_AS in every database, so a search has to ignore
# case even when the database collation does not. The main scratch database
# takes the server collation, which is case insensitive on every test server,
# so it can't show that. This second database is case sensitive and holds one
# mixed-case marker query.
CS_DB = TEST_DB + "_cs"

CS_FIXTURE_SQL = """
SET NOCOUNT ON;
IF DB_ID(N'{db}') IS NOT NULL
BEGIN
    ALTER DATABASE {db} SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE {db};
END;
CREATE DATABASE {db} COLLATE Latin1_General_100_CS_AS;
ALTER DATABASE {db} SET QUERY_STORE = ON
    (OPERATION_MODE = READ_WRITE, QUERY_CAPTURE_MODE = ALL);
""".format(db=CS_DB)

# Query Store starts asynchronously, and compiles that happen before it is
# READ_WRITE are lost, so wait for the state, then execute and flush in a
# retry loop until the marker query shows up (same as the ReproBuilder suite).
CS_WORKLOAD_SQL = """
SET NOCOUNT ON;
DECLARE @tries integer = 0, @rows bigint = 0;
WHILE @tries < 30
AND   NOT EXISTS (SELECT 1/0 FROM sys.database_query_store_options AS dqso
                  WHERE dqso.actual_state_desc = N'READ_WRITE')
BEGIN
    WAITFOR DELAY '00:00:01';
    SET @tries += 1;
END;
CREATE TABLE dbo.t (id integer NOT NULL);
EXECUTE (N'CREATE PROCEDURE dbo.qs_case_proc AS BEGIN SELECT /*qs_Case_Marker*/ c = COUNT_BIG(*) FROM dbo.t AS t; END;');
SET @tries = 0;
WHILE @tries < 10 AND @rows = 0
BEGIN
    EXECUTE dbo.qs_case_proc;
    EXECUTE dbo.qs_case_proc;
    EXECUTE sys.sp_query_store_flush_db;
    SELECT @rows = COUNT_BIG(*) FROM sys.query_store_query_text AS qsqt
    WHERE qsqt.query_sql_text LIKE N'%qs[_]Case[_]Marker%';
    IF @rows = 0 WAITFOR DELAY '00:00:01';
    SET @tries += 1;
END;
SELECT marker = 'CS_ROWS:' + CONVERT(varchar(20), @rows);
"""

CS_CLEANUP_SQL = """
SET NOCOUNT ON;
IF DB_ID(N'{db}') IS NOT NULL
BEGIN
    ALTER DATABASE {db} SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE {db};
END;
""".format(db=CS_DB)


# A copy of the installed procedure in the case-sensitive database, so its own
# parameter checks run under a case-sensitive collation whatever master uses.
CS_HOME_SQL = """
SET NOCOUNT ON;
DECLARE @d nvarchar(max);
SELECT @d = m.definition
FROM master.sys.sql_modules AS m
WHERE m.object_id = OBJECT_ID(N'master.dbo.sp_QuickieStore');
IF LEFT(LTRIM(@d), 5) = N'ALTER'
BEGIN
    EXECUTE (N'CREATE PROCEDURE dbo.sp_QuickieStore AS RETURN 138;');
END;
EXECUTE (@d);
"""


def build_fixture(server, password, R):
    out, err = _sqlcmd(server, password, FIXTURE_SQL)
    errs = find_sql_errors(out + "\n" + err)
    R.check("Fixture", "scratch database created with Query Store on",
            not errs, str(errs))
    if errs:
        return False

    out, err = _sqlcmd(server, password, WORKLOAD_SQL, database=TEST_DB,
                       timeout=600)
    errs = find_sql_errors(out + "\n" + err)
    R.check("Fixture", "workload ran and Query Store flushed", not errs, str(errs))
    if errs:
        return False

    out, _ = _sqlcmd(server, password,
                     "SET NOCOUNT ON; SELECT COUNT_BIG(*) FROM sys.query_store_query;",
                     database=TEST_DB)
    captured = any(line.strip().isdigit() and int(line.strip()) > 0
                   for line in out.splitlines())
    R.check("Fixture", "Query Store captured queries to analyze",
            captured, "no queries captured; the matrix would pass vacuously")
    return captured


def smoke_tests(server, password, R):
    out, combined = run_qs(server, password)
    R.check("Smoke", "default run: no severe SQL error",
            not find_sql_errors(combined), str(find_sql_errors(combined)))
    R.check("Smoke", "default run: reached completion",
            completed(out), "footer result set missing")
    R.check("Smoke", "default run: returned query rows",
            result_rows(out) > 0, "no result rows from a populated Query Store")

    out, combined = run_qs(server, password, ", @help = 1")
    R.check("Smoke", "@help = 1: no severe SQL error",
            not find_sql_errors(combined), str(find_sql_errors(combined)))

    # @debug is exercised against a database with no Query Store data on
    # purpose. With data, debug mode returns the generated SQL as an XML column
    # (so it is clickable in SSMS), and go-sqlcmd renders XML columns so slowly
    # that capturing the output takes minutes and looks like a hang -- the
    # server parks in ASYNC_NETWORK_IO waiting for the client to drain it. SSMS
    # handles it fine; this is a client limitation, not a procedure defect, so
    # we exercise the debug code path where it is capturable rather than skip it.
    sql = "SET NOCOUNT ON; EXECUTE dbo.sp_QuickieStore @database_name = 'master', @debug = 1;"
    out, err = _sqlcmd(server, password, sql)
    R.check("Smoke", "@debug = 1: no severe SQL error",
            not find_sql_errors(out + "\n" + err),
            str(find_sql_errors(out + "\n" + err)))


def sort_order_matrix(server, password, R):
    """Every @sort_order, each of which builds a different ORDER BY. This is the
    highest-value axis: a bad sort order yields SQL that only fails at run time."""
    for so in SORT_ORDERS:
        out, combined = run_qs(server, password,
                               ", @sort_order = '%s'" % _esc(so))
        errs = find_sql_errors(combined)
        R.check("SortOrder", "@sort_order = '%s' executes cleanly" % so,
                not errs, str(errs[:2]))
        R.check("SortOrder", "@sort_order = '%s' reaches completion" % so,
                completed(out), "footer missing")


def wait_fallback_matrix(server, password, R):
    """With wait capture off, a wait filter falls back to sorting by cpu. The
    columns and joins of every other sort order have to go with it."""
    G = "WaitFallback"
    out, err = _sqlcmd(server, password,
                       "SET NOCOUNT ON; SELECT v = CONVERT(integer, SERVERPROPERTY('ProductMajorVersion'));")
    if int(re.search(r"^\d+", out, re.M).group()) < 14:
        return
    switch = "ALTER DATABASE " + TEST_DB + " SET QUERY_STORE (WAIT_STATS_CAPTURE_MODE = %s);"
    try:
        out, err = _sqlcmd(server, password, switch % "OFF")
        R.check(G, "wait capture is off", not find_sql_errors(out + "\n" + err), (out + err)[:200])
        plain, _ = run_qs(server, password, "")
        plain = source_rows(plain, "runtime_stats")
        R.check(G, "sorting by cpu returns rows", bool(plain), "no rows")
        # A row with a line break in its text has only its first columns here
        columns = max(map(sorted, plain), key=len, default=[])
        for so in SORT_ORDERS:
            if so == "recent":
                continue
            out, combined = run_qs(server, password,
                                   ", @sort_order = '%s', @wait_filter = 'lock'" % _esc(so))
            errs = re.findall(r"Msg \d+, Level 1[1-9][^\n]*", combined)
            rows = source_rows(out, "runtime_stats")
            R.check(G, "@sort_order = '%s' returns rows with the cpu columns" % so,
                    not errs and completed(out) and rows
                    and max(map(sorted, rows), key=len, default=[]) == columns,
                    "errors=%s rows=%d" % (errs[:2], len(rows)))
    finally:
        _sqlcmd(server, password, switch % "ON")


def mode_matrix(server, password, R):
    """@expert_mode and @format_output each rewrite the column list."""
    for expert in (0, 1):
        for fmt in (0, 1):
            extra = ", @expert_mode = %d, @format_output = %d" % (expert, fmt)
            out, combined = run_qs(server, password, extra)
            errs = find_sql_errors(combined)
            label = "expert_mode=%d format_output=%d" % (expert, fmt)
            R.check("Modes", "%s executes cleanly" % label, not errs, str(errs[:2]))
            R.check("Modes", "%s reaches completion" % label,
                    completed(out), "footer missing")

    # A sort order combined with expert mode changes both ORDER BY and columns.
    for so in ("cpu", "duration", "total waits", "plan count by hashes"):
        out, combined = run_qs(server, password,
                               ", @sort_order = '%s', @expert_mode = 1" % _esc(so))
        errs = find_sql_errors(combined)
        R.check("Modes", "@sort_order = '%s' + expert_mode executes cleanly" % so,
                not errs, str(errs[:2]))


def filter_matrix(server, password, R):
    """@wait_filter, @execution_type_desc and @query_type each add joins and
    predicates that reshape the statement."""
    for wf in WAIT_FILTERS:
        out, combined = run_qs(server, password,
                               ", @wait_filter = '%s'" % _esc(wf))
        errs = find_sql_errors(combined)
        R.check("WaitFilter", "@wait_filter = '%s' executes cleanly" % wf,
                not errs, str(errs[:2]))
        R.check("WaitFilter", "@wait_filter = '%s' reaches completion" % wf,
                completed(out), "footer missing")

    for et in EXECUTION_TYPES:
        out, combined = run_qs(server, password,
                               ", @execution_type_desc = '%s'" % _esc(et))
        errs = find_sql_errors(combined)
        R.check("ExecType", "@execution_type_desc = '%s' executes cleanly" % et,
                not errs, str(errs[:2]))

    for qt in QUERY_TYPES:
        out, combined = run_qs(server, password,
                               ", @query_type = '%s'" % _esc(qt))
        errs = find_sql_errors(combined)
        R.check("QueryType", "@query_type = '%s' executes cleanly" % qt,
                not errs, str(errs[:2]))


PF_DB = "fix_dd_1091_a"

PF_DROP_SQL = """
IF DB_ID(N'{db}') IS NOT NULL
BEGIN
    ALTER DATABASE {db} SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE {db};
END;""".format(db=PF_DB)

PF_TABLES_SQL = """
CREATE TABLE dbo.x (id integer NOT NULL IDENTITY PRIMARY KEY, a integer NOT NULL, b integer NOT NULL, c varchar(20) NOT NULL);
INSERT dbo.x WITH (TABLOCK) (a, b, c)
SELECT TOP (20000) n.n % 2000, n.n % 2000, 'v' + CONVERT(varchar(10), n.n % 10)
FROM (SELECT n = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) FROM sys.all_columns AS a CROSS JOIN sys.all_columns AS b) AS n;
CREATE INDEX ix_a ON dbo.x (a);
CREATE TABLE dbo.l (id integer NOT NULL PRIMARY KEY, v integer NOT NULL);
INSERT dbo.l (id, v) VALUES (1, 0);"""

PF_FORCED_RUN = ("EXECUTE sys.sp_executesql N'SELECT /*pf_forced*/ c = MAX(x.c) FROM dbo.x AS x "
                 "WHERE x.a = @a;', N'@a integer', @a = 1;")

PF_WAIT_RUN = ("EXECUTE sys.sp_executesql N'SELECT /*pf_wait*/ v = l.v FROM dbo.l AS l "
               "WHERE l.id = @i;', N'@i integer', @i = 1;")

PF_TOP = "SELECT TOP (10) x.id FROM dbo.x AS x WHERE "


def plan_filter_tests(server, password, R):
    """Filters that choose plans (#1091): forced plans, @execution_count,
    'plan count by hashes', parent queries and dispatcher plans, and
    @wait_filter with @execution_type_desc."""
    G = "PlanFilters"

    def sql(text, database=PF_DB):
        out, err = _sqlcmd(server, password, "SET NOCOUNT ON; " + text, database=database)
        return out, re.findall(r"Msg \d+, Level 1[1-9][^\n]*", out + "\n" + err)

    def values(text):
        out, _ = sql(text)
        return [m.strip() for m in re.findall(r"PF\|([^\r\n]*)", out)]

    def plans_of(marker):
        return [int(v) for v in values(
            "SELECT 'PF|' + CONVERT(varchar(20), qsp.plan_id) "
            "FROM sys.query_store_plan AS qsp "
            "JOIN sys.query_store_query AS qsq ON qsq.query_id = qsp.query_id "
            "JOIN sys.query_store_query_text AS qsqt ON qsqt.query_text_id = qsq.query_text_id "
            "WHERE qsqt.query_sql_text LIKE N'%%%s%%' ORDER BY qsp.plan_id;"
            % marker.replace("_", "[_]"))]

    def qs(extra, marker):
        out, combined = run_qs(server, password, ", @format_output = 0, @top = 100" + extra,
                               database_name=PF_DB)
        errs = find_sql_errors(combined)
        if not completed(out):
            errs.append("no footer")
        rows = [r for r in source_rows(out, "runtime_stats")
                if marker in r.get("query_sql_text", "")]
        return rows, errs

    def check(name, extra, marker, expected):
        rows, errs = qs(extra, marker)
        got = sorted(int(r["plan_id"]) for r in rows)
        R.check(G, name, not errs and got == sorted(expected),
                "expected %s got %s %s" % (sorted(expected), got, errs[:2]))

    def check_hash(name, extra, marker, count, text):
        rows, errs = qs(", @sort_order = 'plan count by hashes'" + extra, marker)
        row = rows[0] if len(rows) == 1 else {}
        counts = [row.get(c) for c in ("plan_id_count_for_query_hash",
                                       "query_id_count_for_query_hash",
                                       "query_text_id_count_for_query_hash")]
        R.check(G, "%s: one row, counts of every plan" % name,
                not errs and counts == [str(count)] * 3,
                "rows=%d counts=%s %s" % (len(rows), counts, errs[:2]))
        R.check(G, "%s: reason" % name, text in row.get("plan_count_reasons", ""),
                row.get("plan_count_reasons", "no row"))
        return row

    try:
        out, errs = sql(PF_DROP_SQL + " CREATE DATABASE %s; ALTER DATABASE %s SET QUERY_STORE = ON "
                        "(OPERATION_MODE = READ_WRITE, INTERVAL_LENGTH_MINUTES = 1, "
                        "QUERY_CAPTURE_MODE = ALL);" % (PF_DB, PF_DB), database="master")
        _, more = sql(PF_TABLES_SQL)
        errs += more

        # A forced plan that fails: 5 runs, then 2 on another plan
        _, more = sql(PF_FORCED_RUN * 5 + "EXECUTE sys.sp_query_store_flush_db;")
        errs += more
        first = plans_of("pf_forced")
        _, more = sql("DECLARE @q bigint, @p bigint; SELECT @q = qsp.query_id, @p = qsp.plan_id "
                      "FROM sys.query_store_plan AS qsp WHERE qsp.plan_id = %d; "
                      "EXECUTE sys.sp_query_store_force_plan @q, @p;" % (first[0] if first else 0))
        errs += more
        split = (values("WAITFOR DELAY '00:00:01'; SELECT 'PF|' + "
                        "CONVERT(varchar(40), SYSDATETIMEOFFSET(), 121); WAITFOR DELAY '00:00:01';")
                 + [""])[0]
        _, more = sql("DROP INDEX ix_a ON dbo.x;")
        errs += more
        _, more = sql(PF_FORCED_RUN * 2)
        errs += more

        # Literal texts, parameterized texts, one hash with both kinds, and
        # texts that differ only in a comment
        literal = [PF_TOP + "x.c = 'pf_%s' ORDER BY x.id;" % n for n in ("alpha", "beta", "gamma")]
        param = ["EXECUTE sys.sp_executesql N'" + PF_TOP + "x.b = 1 AND x.c = @p ORDER BY x.id;', "
                 "N'@p varchar(%d)', @p = 'v1';" % n for n in (11, 12, 13)]
        mixed = ["EXECUTE sys.sp_executesql N'" + PF_TOP + "x.a = 1 AND x.c = @p AND x.b = @q "
                 "ORDER BY x.id;', N'@p varchar(9), @q integer', @p = 'v1', @q = 1;",
                 PF_TOP + "x.a = 1 AND x.c = 'v1' AND x.b = 1 ORDER BY x.id;"]
        comments = [PF_TOP + "x.a = 2 AND x.b = 3 /* pf_note_%s */ ORDER BY x.id;" % n
                    for n in ("one", "two", "three")]
        for statement in literal + param + mixed + comments:
            _, more = sql(statement)
            errs += more

        began = (values("SELECT 'PF|' + CONVERT(varchar(40), DATEADD(MINUTE, -1, SYSDATETIMEOFFSET()), 121);")
                 + [""])[0]
        # A lock wait that only an execution that failed had
        _, more = sql(PF_WAIT_RUN * 3)
        errs += more
        holder = subprocess.Popen(
            _sqlcmd_prefix() + ["-S", server, "-U", "sa", "-P", password, "-d", PF_DB, "-Q",
                                "BEGIN TRANSACTION; UPDATE dbo.l SET v = 1 WHERE id = 1; "
                                "WAITFOR DELAY '00:00:05'; ROLLBACK;"],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            sql("DECLARE @i integer = 0; WHILE @i < 40 AND NOT EXISTS (SELECT 1/0 FROM sys.dm_tran_locks "
                "AS t WHERE t.resource_database_id = DB_ID() AND t.request_mode = N'X' AND t.resource_type = N'KEY') "
                "BEGIN WAITFOR DELAY '00:00:00.100'; SELECT @i += 1; END;")
            sql("SET LOCK_TIMEOUT 2000; " + PF_WAIT_RUN)
        finally:
            holder.communicate(timeout=60)
        _, more = sql("EXECUTE sys.sp_query_store_flush_db;")
        errs += more

        forced = plans_of("pf_forced")
        failed = values("SELECT 'PF|' + CONVERT(varchar(20), COUNT_BIG(*)) FROM sys.query_store_plan AS qsp "
                        "WHERE qsp.is_forced_plan = 1 AND qsp.last_force_failure_reason > 0;")
        R.check(G, "fixture: a forced plan that failed, and a second plan",
                len(forced) == 2 and failed == ["1"] and not errs,
                "plans=%s failed=%s %s" % (forced, failed, errs[:2]))
        if len(forced) != 2:
            return
        new_plan = [p for p in forced if p != first[0]]

        check("@only_queries_with_forced_plans returns every plan of the query",
              ", @only_queries_with_forced_plans = 1", "pf_forced", forced)
        check("@only_queries_with_forced_plan_failures returns every plan of the query",
              ", @only_queries_with_forced_plan_failures = 1", "pf_forced", forced)
        check("forced plan failures after the failure show the plan that ran",
              ", @only_queries_with_forced_plan_failures = 1, @start_date = '%s'" % split,
              "pf_forced", new_plan)
        only_new = ", @include_plan_ids = '%d'" % new_plan[0]
        check("@execution_count counts the plans that the other filters leave out",
              only_new + ", @execution_count = 7", "pf_forced", new_plan)
        check("@execution_count still leaves out a query with too few executions",
              only_new + ", @execution_count = 8", "pf_forced", [])

        row = check_hash("plan count by hashes with a text search",
                         ", @query_text_search = 'pf_gamma'", "pf_", 3,
                         "3 query texts are not parameterized.")
        R.check(G, "the representative plan passes the filters",
                "pf_gamma" in row.get("query_sql_text", ""), row.get("query_sql_text", "no row"))
        check_hash("texts that differ in a declared length",
                   ", @query_text_search = 'x.b = 1 AND x.c = @p'", "x.b = 1", 3,
                   "3 query texts are parameterized already. They differ in the declared parameters")
        mixed_hashes = values("SELECT 'PF|' + CONVERT(varchar(20), COUNT_BIG(DISTINCT qsq.query_hash)) "
                              "FROM sys.query_store_query AS qsq JOIN sys.query_store_query_text AS qsqt "
                              "ON qsqt.query_text_id = qsq.query_text_id "
                              "WHERE qsqt.query_sql_text LIKE N'%x.a = 1 AND x.c = %' AND qsqt.query_sql_text LIKE N'%x.id%' "
                              "AND qsqt.query_sql_text NOT LIKE N'%query[_]store%';")
        R.check(G, "fixture: a text with and without a parameter list has one query hash",
                mixed_hashes == ["1"], str(mixed_hashes))
        check_hash("one hash with both kinds of text", ", @query_text_search = 'x.a = 1 AND x.c = @p'",
                   "x.a = 1", 2, "2 query texts are a mix")
        row = check_hash("texts that differ only in a comment", ", @query_text_search = 'pf_note'",
                         "pf_note", 3, "comments")
        R.check(G, "texts that differ only in a comment: not called literal values only",
                "only in literal" not in row.get("plan_count_reasons", "only in literal"),
                row.get("plan_count_reasons", "no row"))

        major = values("SELECT 'PF|' + CONVERT(varchar(10), SERVERPROPERTY('ProductMajorVersion'));")
        major = int((major + ["0"])[0])
        if major < 14:
            return  # Query Store has no wait stats before SQL Server 2017

        check("@wait_filter without an execution type has the failed run",
              ", @wait_filter = 'lock'", "pf_wait", plans_of("pf_wait"))
        check("@wait_filter with failed executions has the plan",
              ", @wait_filter = 'lock', @execution_type_desc = 'failed'", "pf_wait", plans_of("pf_wait"))
        check("@wait_filter leaves out waits of another execution type",
              ", @wait_filter = 'lock', @execution_type_desc = 'regular'", "pf_wait", [])

        # Work hours: the only lock wait is on the failed run, a later run has none.
        # The hours are built from the times that Query Store has for the two runs.
        _, more = sql("WAITFOR DELAY '00:00:03'; " + PF_WAIT_RUN + "EXECUTE sys.sp_query_store_flush_db;")
        errs = more
        local = ("SWITCHOFFSET(MAX(rs.last_execution_time), DATENAME(TZOFFSET, SYSDATETIMEOFFSET()))")
        times = values(
            "SELECT 'PF|' + CONCAT("
            "CONVERT(char(8), CONVERT(time(0), DATEADD(SECOND, -1, " + local + ")), 108), ',', "
            "CONVERT(char(8), CONVERT(time(0), DATEADD(SECOND, 1, " + local + ")), 108), ',', "
            "CONVERT(varchar(40), DATEADD(SECOND, -1, " + local + "), 121), ',', "
            "DATEDIFF(DAY, 0, CONVERT(datetime2(0), " + local + ")) %% 7) "
            "FROM sys.query_store_runtime_stats AS rs WHERE rs.plan_id = %d "
            "GROUP BY rs.execution_type ORDER BY MAX(rs.last_execution_time);" % plans_of("pf_wait")[0])
        R.check(G, "fixture: a failed run, then a later regular run",
                len(times) == 2 and not errs, "%s %s" % (times, errs[:2]))
        if len(times) == 2:
            (wait_start, _, _, _), (run_start, run_end, between, weekday) = [t.split(",") for t in times]
            # @workdays leaves out everything that ran on a weekend
            found = plans_of("pf_wait") if int(weekday) <= 4 else []
            outside = ", @wait_filter = 'lock', @workdays = 1, @work_start = '%s', @work_end = '%s'" % (run_start, run_end)
            inside = ", @wait_filter = 'lock', @workdays = 1, @work_start = '%s', @work_end = '%s'" % (wait_start, run_end)
            baseline = (", @start_date = '%s', @regression_baseline_start_date = '%s'"
                        ", @regression_baseline_end_date = '%s'" % (between, began, between))
            check("@wait_filter leaves out waits outside the work hours", outside, "pf_wait", [])
            check("@wait_filter finds waits inside the work hours", inside, "pf_wait", found)
            for name, extra, expected in (("leaves out baseline waits outside", outside, []),
                                          ("finds baseline waits inside", inside, found)):
                rows, errs = qs(extra + baseline, "pf_wait")
                got = sorted(set(int(r["plan_id"]) for r in rows))
                R.check(G, "@wait_filter in regression mode %s the work hours" % name,
                        not errs and got == expected, "expected %s got %s %s" % (expected, got, errs[:2]))

        if major < 16:
            return

        # Parameter Sensitive Plan: a parent query, its dispatcher plan, and two variants
        _, errs = sql("""
            CREATE TABLE dbo.skew (k integer NOT NULL, filler char(50) NOT NULL);
            INSERT dbo.skew WITH (TABLOCK) (k, filler)
            SELECT TOP (300000) 1, 'x' FROM sys.all_columns AS a CROSS JOIN sys.all_columns AS b;
            INSERT dbo.skew (k, filler)
            SELECT TOP (99) 1 + ROW_NUMBER() OVER (ORDER BY (SELECT NULL)), 'x' FROM sys.all_columns;
            CREATE INDEX k ON dbo.skew (k);
            UPDATE STATISTICS dbo.skew WITH FULLSCAN;""")
        _, more = sql("EXECUTE(N'CREATE PROCEDURE dbo.pf_psp @k integer AS SELECT m = MAX(s.filler) "
                      "FROM dbo.skew AS s WHERE s.k = @k;');")
        errs += more
        _, more = sql("EXECUTE dbo.pf_psp @k = 1; EXECUTE dbo.pf_psp @k = 5; "
                      "EXECUTE sys.sp_query_store_flush_db;")
        errs += more
        variants = [tuple(int(n) for n in v.split(",")) for v in values(
            "SELECT 'PF|' + CONCAT(v.parent_query_id, ',', v.dispatcher_plan_id, ',', "
            "v.query_variant_query_id, ',', p.plan_id) FROM sys.query_store_query_variant AS v "
            "JOIN sys.query_store_plan AS p ON p.query_id = v.query_variant_query_id "
            "ORDER BY p.plan_id;")]
        R.check(G, "fixture: a parent query with two plan variants",
                len(variants) == 2 and not errs, "%s %s" % (variants, errs[:2]))
        if len(variants) != 2:
            return
        parent, dispatcher = variants[0][0], variants[0][1]
        both = [v[3] for v in variants]
        psp = ", @procedure_name = 'pf_psp'"

        check("a parent query id covers its variants",
              ", @include_query_ids = '%d'" % parent, "MAX(s.filler)", both)
        check("a parent query id in @ignore_query_ids covers its variants",
              psp + ", @ignore_query_ids = '%d'" % parent, "MAX(s.filler)", [])
        check("a variant query id is that variant only",
              ", @include_query_ids = '%d'" % variants[0][2], "MAX(s.filler)", both[:1])
        check("a dispatcher plan id covers the plans of its variants",
              ", @include_plan_ids = '%d'" % dispatcher, "MAX(s.filler)", both)
        check("a dispatcher plan id in @ignore_plan_ids covers the plans of its variants",
              psp + ", @ignore_plan_ids = '%d'" % dispatcher, "MAX(s.filler)", [])
        _, errs = sql("EXECUTE sys.sp_query_store_force_plan %d, %d;" % (parent, dispatcher))
        check("a forced dispatcher plan brings in its variants",
              ", @only_queries_with_forced_plans = 1" + psp, "MAX(s.filler)", both)
    finally:
        sql(PF_DROP_SQL, database="master")


def bidirectional_tests(server, password, R):
    """Prove the filters actually filter, rather than being silently ignored.
    Each presence assertion is paired with an absence assertion on the same
    filter, and every absence run is checked for completion so an errored or
    empty run cannot pass vacuously."""
    # ---- @query_text_search --------------------------------------------
    out, combined = run_qs(server, password,
                           ", @query_text_search = 'qs_test_proc'")
    R.check("Search", "@query_text_search on a known string: no severe error",
            not find_sql_errors(combined), str(find_sql_errors(combined)))
    R.check("Search", "@query_text_search on a known string: reaches completion",
            completed(out), "footer missing")

    out2, combined2 = run_qs(server, password,
                             ", @query_text_search = 'zzz_no_such_text_zzz'")
    R.check("Search", "@query_text_search on nonsense: reaches completion "
            "(positive control for the absence below)",
            completed(out2), "footer missing")
    R.check("Search", "@query_text_search on nonsense returns no query rows",
            result_rows(out2) == 0,
            "expected zero rows, got %d" % result_rows(out2))

    # ---- @query_type separates the proc from the ad hoc queries --------
    out, combined = run_qs(server, password, ", @query_type = 'proc'")
    proc_rows = result_rows(out)
    R.check("Search", "@query_type = 'proc': reaches completion",
            completed(out), "footer missing")

    out, combined = run_qs(server, password, ", @query_type = 'ad hoc'")
    adhoc_rows = result_rows(out)
    R.check("Search", "@query_type = 'ad hoc': reaches completion",
            completed(out), "footer missing")
    R.check("Search", "@query_type actually partitions proc vs ad hoc",
            proc_rows > 0 and adhoc_rows > 0 and proc_rows != adhoc_rows,
            "proc=%d adhoc=%d (expected both non-zero and different)"
            % (proc_rows, adhoc_rows))

    # ---- @top bounds the result set ------------------------------------
    out, combined = run_qs(server, password, ", @top = 1")
    R.check("Top", "@top = 1: no severe error",
            not find_sql_errors(combined), str(find_sql_errors(combined)))
    R.check("Top", "@top = 1 returns at most one query row",
            result_rows(out) <= 1, "got %d rows" % result_rows(out))

    # ---- @execution_count filters out everything when set impossibly high
    out, combined = run_qs(server, password, ", @execution_count = 1000000")
    R.check("ExecCount", "@execution_count impossibly high: reaches completion",
            completed(out), "footer missing")
    R.check("ExecCount", "@execution_count impossibly high returns no rows",
            result_rows(out) == 0, "got %d rows" % result_rows(out))


def case_sensitive_search_tests(server, password, R):
    """Text searches ignore case in a case-sensitive database. The marker is
    qs_Case_Marker; a search in any other case has to find it, and an
    exclusion in any other case has to remove it."""
    try:
        out, err = _sqlcmd(server, password, CS_FIXTURE_SQL)
        errs = find_sql_errors(out + "\n" + err)
        R.check("CaseSearch", "case-sensitive scratch database created",
                not errs, str(errs))
        if errs:
            return

        out, err = _sqlcmd(server, password, CS_WORKLOAD_SQL, database=CS_DB,
                           timeout=600)
        m = re.search(r"CS_ROWS:(\d+)", out)
        captured = bool(m) and int(m.group(1)) > 0
        R.check("CaseSearch", "Query Store captured the mixed-case marker query",
                captured and not find_sql_errors(out + "\n" + err),
                "marker=%s errors=%s" % (m.group(1) if m else "absent",
                                         find_sql_errors(out + "\n" + err)))
        if not captured:
            return

        for search in ("qs_case_marker", "QS_CASE_MARKER"):
            out, combined = run_qs(server, password,
                                   ", @query_text_search = '%s'" % search,
                                   database_name=CS_DB)
            R.check("CaseSearch",
                    "@query_text_search = '%s' finds qs_Case_Marker" % search,
                    completed(out) and result_rows(out) > 0,
                    "completed=%s rows=%d errors=%s"
                    % (completed(out), result_rows(out),
                       find_sql_errors(combined)))

        # The search matches in exact case, so it finds the marker even where
        # a search is case sensitive; only the exclusion's case differs.
        out, combined = run_qs(server, password,
                               ", @query_text_search = 'qs_Case_Marker'"
                               ", @query_text_search_not = 'QS_CASE_MARKER'",
                               database_name=CS_DB)
        R.check("CaseSearch",
                "@query_text_search_not = 'QS_CASE_MARKER' removes qs_Case_Marker",
                completed(out) and result_rows(out) == 0,
                "completed=%s rows=%d errors=%s"
                % (completed(out), result_rows(out), find_sql_errors(combined)))

        # With @escape_brackets = 1 the underscore in the marker is escaped, so
        # it is a literal underscore and not a one-character wildcard. That
        # has to hold for every escape character, including the three that
        # are themselves special in a LIKE pattern: _ [ ].
        for esc in ("\\", "_", "[", "]"):
            extra = ", @escape_brackets = 1, @escape_character = '%s'" % esc
            out, combined = run_qs(server, password,
                                   ", @query_text_search = 'qs_case_marker'" + extra,
                                   database_name=CS_DB)
            R.check("Escape",
                    "@escape_character = '%s': a_b finds qs_Case_Marker" % esc,
                    completed(out) and result_rows(out) > 0,
                    "completed=%s rows=%d errors=%s"
                    % (completed(out), result_rows(out), find_sql_errors(combined)))

            out, combined = run_qs(server, password,
                                   ", @query_text_search = 'qsXcase_marker'" + extra,
                                   database_name=CS_DB)
            R.check("Escape",
                    "@escape_character = '%s': the underscore is not a wildcard" % esc,
                    completed(out) and result_rows(out) == 0,
                    "completed=%s rows=%d errors=%s"
                    % (completed(out), result_rows(out), find_sql_errors(combined)))

        # The checks on @sort_order, the regression parameters,
        # @execution_type_desc and @wait_filter compare against lowercase
        # lists. Run the procedure from the case-sensitive database, so that
        # a value in any other case has to be accepted, not replaced by a
        # default or rejected.
        out, err = _sqlcmd(server, password, CS_HOME_SQL, database=CS_DB,
                           timeout=600)
        errs = find_sql_errors(out + "\n" + err)
        R.check("CaseParameters", "procedure copied into the case-sensitive database",
                not errs, str(errs[:2]))
        if not errs:
            regression = (", @regression_baseline_start_date = '20200101'"
                          ", @regression_baseline_end_date = '20200102'")
            cases = [
                ("@sort_order = 'Duration'", ", @sort_order = 'Duration'",
                 "so out of this world"),
                ("@regression_comparator = 'Relative'",
                 regression + ", @regression_comparator = 'Relative'",
                 "regression_comparator"),
                ("@regression_direction = 'Improved'",
                 regression + ", @regression_direction = 'Improved'",
                 "regression_direction"),
                ("@execution_type_desc = 'Regular'",
                 ", @execution_type_desc = 'Regular'",
                 "can only take one of these four"),
                ("@wait_filter = 'Lock'", ", @wait_filter = 'Lock'",
                 "is invalid"),
            ]
            for label, extra, complaint in cases:
                out, combined = run_qs(server, password, extra,
                                       database_name=CS_DB, home=CS_DB)
                R.check("CaseParameters",
                        "%s is accepted in a case-sensitive database" % label,
                        completed(out) and complaint not in out
                        and not find_sql_errors(combined),
                        "completed=%s complaint=%s errors=%s"
                        % (completed(out), complaint in out,
                           find_sql_errors(combined)))
    finally:
        _sqlcmd(server, password, CS_CLEANUP_SQL)


MD_DBS = ("quickiestore_test_md1", "quickiestore_test_md2")

MD_SETUP_SQL = """
SET NOCOUNT ON;
IF DB_ID(N'{db}') IS NOT NULL
BEGIN
    ALTER DATABASE {db} SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE {db};
END;
CREATE DATABASE {db};
ALTER DATABASE {db} SET QUERY_STORE = ON
    (OPERATION_MODE = READ_WRITE, QUERY_CAPTURE_MODE = ALL);
"""

# Both databases run the same statements in the same order, so their
# query_id, query_text_id and plan_id values collide.
MD_TABLE_SQL = """
SET NOCOUNT ON;
DECLARE @tries integer = 0;
WHILE @tries < 30
AND   NOT EXISTS (SELECT 1/0 FROM sys.database_query_store_options AS dqso
                  WHERE dqso.actual_state_desc = N'READ_WRITE')
BEGIN
    WAITFOR DELAY '00:00:01';
    SET @tries += 1;
END;
CREATE TABLE dbo.t (id integer NOT NULL);
INSERT dbo.t (id) VALUES (1), (2), (3);
"""

# The self joins keep simple parameterization from folding the four markers
# into one parameterized query, which drops the comments and merges the
# literals. Each marker sits before the select list because Query Store keeps
# only the statement text, so a trailing comment is lost. Query Store can
# report READ_WRITE a moment before it captures anything, and a plan compiled
# in that gap is never captured and is then reused from cache, so every
# attempt clears this database's plan cache first.
MD_QUERIES_SQL = """
SET NOCOUNT ON;
ALTER DATABASE SCOPED CONFIGURATION CLEAR PROCEDURE_CACHE;
SELECT /*md_q1*/ c = COUNT_BIG(*) FROM dbo.t AS t JOIN dbo.t AS u ON u.id = t.id WHERE t.id > 0;
SELECT /*md_q2*/ c = COUNT_BIG(*) FROM dbo.t AS t JOIN dbo.t AS u ON u.id = t.id WHERE t.id > 1;
SELECT /*md_q3*/ c = COUNT_BIG(*) FROM dbo.t AS t JOIN dbo.t AS u ON u.id = t.id WHERE t.id > 2;
SELECT /*md_q4*/ c = COUNT_BIG(*) FROM dbo.t AS t JOIN dbo.t AS u ON u.id = t.id WHERE t.id = 1;
EXECUTE sys.sp_query_store_flush_db;
"""

# One row per marker that has a query and runtime stats. The [_] keeps this
# probe's own text from matching its own patterns.
MD_PROBE_SQL = """
SET NOCOUNT ON;
SELECT DISTINCT
    marker = m.marker
FROM (VALUES (N'md_q1'), (N'md_q2'), (N'md_q3'), (N'md_q4')) AS m (marker)
JOIN sys.query_store_query_text AS qsqt
  ON qsqt.query_sql_text LIKE N'%/*' + REPLACE(m.marker, N'_', N'[_]') + N'*/%'
JOIN sys.query_store_query AS qsq
  ON qsq.query_text_id = qsqt.query_text_id
JOIN sys.query_store_plan AS qsp
  ON qsp.query_id = qsq.query_id
JOIN sys.query_store_runtime_stats AS qsrs
  ON qsrs.plan_id = qsp.plan_id;
"""

MD_MARKERS = ("md_q1", "md_q2", "md_q3", "md_q4")

# A listed database the caller cannot enter. A second session holds it in
# single-user mode, so the first session that tries to use it gets Msg 924
# although sys.databases still says ONLINE. A login with no user in the
# database fails the same way (Msg 916); HAS_DBACCESS returns 0 for both.
MD_LOCKED_DB = "quickiestore_test_md_locked"

MD_LOCKED_SETUP_SQL = """
SET NOCOUNT ON;
IF DB_ID(N'{db}') IS NOT NULL
BEGIN
    ALTER DATABASE {db} SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE {db};
END;
CREATE DATABASE {db};
ALTER DATABASE {db} SET QUERY_STORE = ON
    (OPERATION_MODE = READ_WRITE, QUERY_CAPTURE_MODE = ALL);
"""

MD_LOCKED_HOLD_SQL = ("ALTER DATABASE CURRENT SET SINGLE_USER WITH ROLLBACK IMMEDIATE; "
                      "WAITFOR DELAY '00:10:00';")


def md_missing_markers(server, password, db):
    """Markers with no captured query and runtime stats in the database."""
    out, _ = _sqlcmd(server, password, MD_PROBE_SQL, database=db)
    found = {line.strip() for line in out.splitlines()}
    return [m for m in MD_MARKERS if m not in found]


def md_build_database(server, password, db):
    """Create one database, load it, and run the marker queries until every
    marker is captured. Returns (errors, missing markers)."""
    out, err = _sqlcmd(server, password, MD_SETUP_SQL.format(db=db))
    out2, err2 = _sqlcmd(server, password, MD_TABLE_SQL, database=db, timeout=600)
    errs = find_sql_errors(out + "\n" + err + "\n" + out2 + "\n" + err2)
    if errs:
        return errs, list(MD_MARKERS)
    missing = list(MD_MARKERS)
    for _ in range(5):
        out, err = _sqlcmd(server, password, MD_QUERIES_SQL, database=db,
                           timeout=600)
        errs = find_sql_errors(out + "\n" + err)
        if errs:
            return errs, missing
        missing = md_missing_markers(server, password, db)
        if not missing:
            break
        time.sleep(2)
    return [], missing


def md_hold_single_user(server, password, db):
    """Start a second session that puts the database in single-user mode and
    keeps the only connection. Returns (process, held), where held is True once
    sys.databases reports SINGLE_USER."""
    cmd = _sqlcmd_prefix() + [
        "-S", server, "-U", "sa", "-P", password, "-d", db,
        "-Q", MD_LOCKED_HOLD_SQL,
    ]
    proc = subprocess.Popen(cmd, stdout=subprocess.DEVNULL,
                            stderr=subprocess.DEVNULL)
    for _ in range(30):
        out, _err = _sqlcmd(
            server, password,
            "SET NOCOUNT ON; SELECT d.user_access_desc FROM sys.databases AS d "
            "WHERE d.name = N'%s';" % _esc(db))
        if "SINGLE_USER" in out:
            return proc, True
        time.sleep(1)
    return proc, False


# A listed database the caller can enter but cannot read Query Store in. The
# first login has VIEW SERVER STATE, so everything else in the run works, but
# it is denied VIEW DATABASE STATE in one database. HAS_DBACCESS returns 1 for
# that database, and its Query Store views fail with Msg 297 (Msg 262 for a
# user with no grant at all), which ended the whole run before the permission
# check. The second login has only VIEW SERVER PERFORMANCE STATE (SQL Server
# 2022 and later), which covers Query Store without VIEW DATABASE STATE.
MD_DENIED_DB = "quickiestore_test_md_denied"
MD_PERM_LOGIN = "quickiestore_test_md_perm"
MD_PERF_LOGIN = "quickiestore_test_md_perf"

MD_PERM_LOGIN_SQL = """
SET NOCOUNT ON;
IF EXISTS (SELECT 1/0 FROM sys.database_principals AS dp WHERE dp.name = N'{login}')
BEGIN
    DROP USER {login};
END;
IF EXISTS (SELECT 1/0 FROM sys.server_principals AS sp WHERE sp.name = N'{login}')
BEGIN
    DROP LOGIN {login};
END;
CREATE LOGIN {login} WITH PASSWORD = N'Qs!perm_0123_Test', CHECK_POLICY = OFF;
CREATE USER {login} FOR LOGIN {login};
GRANT EXECUTE ON dbo.sp_QuickieStore TO {login};
GRANT {server_permission} TO {login};
"""

MD_PERM_USER_SQL = """
SET NOCOUNT ON;
CREATE USER {login} FOR LOGIN {login};
{extra}
"""

MD_PERM_CLEANUP_SQL = """
SET NOCOUNT ON;
IF EXISTS (SELECT 1/0 FROM sys.database_principals AS dp WHERE dp.name = N'{login}')
BEGIN
    DROP USER {login};
END;
IF EXISTS (SELECT 1/0 FROM sys.server_principals AS sp WHERE sp.name = N'{login}')
BEGIN
    DROP LOGIN {login};
END;
"""


def md_run_as(server, password, login, include):
    """Run @get_all_databases as a login that is not sysadmin. sa impersonates
    it for one call, so permission checks see the login, not sa."""
    return _sqlcmd(
        server, password,
        "SET NOCOUNT ON; EXECUTE AS LOGIN = N'%s'; EXECUTE dbo.sp_QuickieStore "
        "@get_all_databases = 1, @include_databases = N'%s', @expert_mode = 1, "
        "@top = 50; REVERT;" % (login, include))


def md_permission_cleanup(server, password):
    for login in (MD_PERM_LOGIN, MD_PERF_LOGIN):
        _sqlcmd(server, password, MD_PERM_CLEANUP_SQL.format(login=login))


def md_permission_tests(server, password, R):
    """A database the caller can enter but cannot read Query Store in is
    skipped and named in the footer, not an error. A login that can read it,
    including one with only VIEW SERVER PERFORMANCE STATE on SQL Server 2022
    and later, is not skipped."""
    out, err = _sqlcmd(server, password,
                       MD_LOCKED_SETUP_SQL.format(db=MD_DENIED_DB))
    errs = find_sql_errors(out + "\n" + err)
    R.check("MultiDb", "%s created" % MD_DENIED_DB, not errs, str(errs))
    if errs:
        return
    out, err = _sqlcmd(server, password,
                       MD_PERM_LOGIN_SQL.format(login=MD_PERM_LOGIN,
                                                server_permission="VIEW SERVER STATE"))
    errs = find_sql_errors(out + "\n" + err)
    for db in MD_DBS:
        out2, err2 = _sqlcmd(server, password,
                             MD_PERM_USER_SQL.format(login=MD_PERM_LOGIN, extra=""),
                             database=db)
        errs += find_sql_errors(out2 + "\n" + err2)
    out2, err2 = _sqlcmd(
        server, password,
        MD_PERM_USER_SQL.format(
            login=MD_PERM_LOGIN,
            extra="DENY VIEW DATABASE STATE TO %s;" % MD_PERM_LOGIN),
        database=MD_DENIED_DB)
    errs += find_sql_errors(out2 + "\n" + err2)
    R.check("MultiDb", "%s created, denied VIEW DATABASE STATE in %s"
            % (MD_PERM_LOGIN, MD_DENIED_DB), not errs, str(errs))
    if errs:
        return

    out, err = md_run_as(server, password, MD_PERM_LOGIN,
                         ",".join(MD_DBS + (MD_DENIED_DB,)))
    combined = out + "\n" + err
    runtime = sum(1 for line in out.splitlines()
                  if line.startswith("runtime_stats"))
    R.check("MultiDb",
            "a database the caller cannot read Query Store in does not fail the run",
            completed(out) and not find_sql_errors(combined),
            "completed=%s %s" % (completed(out),
                                 re.findall(r"Msg \d+, Level \d+[^\n]*", combined)[:2]))
    R.check("MultiDb",
            "the databases the caller can read still return their queries",
            runtime >= 8, "runtime_stats rows=%d" % runtime)
    R.check("MultiDb",
            "the footer lists the database as skipped for no Query Store permission",
            "%s (No permission to read Query Store)" % MD_DENIED_DB in out,
            "skipped list missing from the footer")
    R.check("MultiDb",
            "the databases the caller can read are not listed as skipped",
            completed(out) and not any("%s (No" % db in out for db in MD_DBS),
            "a readable database is in the skipped list")

    out, err = _sqlcmd(server, password, "ALTER ROLE db_owner ADD MEMBER %s;" % MD_PERM_LOGIN,
                       database=MD_DBS[0])
    errs, lines = md_log_messages(server, password, "EXECUTE AS LOGIN = N'%s';" % MD_PERM_LOGIN,
                                  "%s,%s" % (MD_DBS[0], MD_DENIED_DB))
    R.check("MultiDb", "logging: a database without the permission is named, with no error",
            not errs and len([l for l in lines if MD_DENIED_DB in l]) == 1, str((errs + lines)[:3]))

    out, _ = _sqlcmd(server, password,
                     "SET NOCOUNT ON; SELECT 'MAJOR:' + "
                     "CONVERT(varchar(10), SERVERPROPERTY('ProductMajorVersion'));")
    vm = re.search(r"MAJOR:(\d+)", out)
    if not vm or int(vm.group(1)) < 16:
        return
    out, err = _sqlcmd(server, password,
                       MD_PERM_LOGIN_SQL.format(login=MD_PERF_LOGIN,
                                                server_permission="VIEW SERVER PERFORMANCE STATE"))
    errs = find_sql_errors(out + "\n" + err)
    out2, err2 = _sqlcmd(server, password,
                         MD_PERM_USER_SQL.format(login=MD_PERF_LOGIN, extra=""),
                         database=MD_DBS[0])
    errs += find_sql_errors(out2 + "\n" + err2)
    R.check("MultiDb", "%s created with only VIEW SERVER PERFORMANCE STATE"
            % MD_PERF_LOGIN, not errs, str(errs))
    if errs:
        return
    out, err = md_run_as(server, password, MD_PERF_LOGIN, MD_DBS[0])
    combined = out + "\n" + err
    runtime = sum(1 for line in out.splitlines()
                  if line.startswith("runtime_stats"))
    R.check("MultiDb",
            "a login with only VIEW SERVER PERFORMANCE STATE is not skipped",
            completed(out) and not find_sql_errors(combined) and runtime >= 4
            and "(No permission to read Query Store)" not in out,
            "completed=%s runtime_stats rows=%d %s"
            % (completed(out), runtime,
               re.findall(r"Msg \d+, Level \d+[^\n]*", combined)[:2]))


# A database whose name has a dot and an apostrophe. HAS_PERMS_BY_NAME reads a
# bare name as a multi-part identifier, so the dot made every caller look like
# it had no permission and the database was skipped. The apostrophe ended a
# string literal in the plan collection query and stopped the whole run.
MD_ODD_DB = "quickiestore_test.md_o'q"


def md_log_messages(server, password, before, include):
    """(errors, lines of output) of a logging run over databases."""
    out, err = _sqlcmd(
        server, password,
        "SET NOCOUNT ON; %s EXECUTE dbo.sp_QuickieStore @get_all_databases = 1, @include_databases = N'%s', "
        "@log_to_table = 1, @log_database_name = N'%s', @log_table_name_prefix = 'md_1277';"
        % (before, include, MD_DBS[0]))
    text = out + "\n" + err
    return find_sql_errors(text), [line for line in text.splitlines() if line.strip()]


def md_logging_skip_tests(server, password, R):
    """A logging run has no footer, so a message names each database that it
    could not read. One that is left out in a normal way has no warning."""
    errs, lines = md_log_messages(server, password, "", MD_DBS[0])
    R.check("MultiDb", "logging: a run that reads everything names no database",
            not errs and not any(MD_DBS[0] in line for line in lines), str((errs + lines)[:3]))
    errs, lines = md_log_messages(server, password, "", MD_DBS[0] + ",md_1277_none,msdb,tempdb")
    R.check("MultiDb", "logging: a database that does not exist is named",
            not errs and len([l for l in lines if "md_1277_none" in l]) == 1, str((errs + lines)[:3]))
    R.check("MultiDb", "logging: databases left out in a normal way share one message",
            len([l for l in lines if "msdb" in l and "tempdb" in l]) == 1
            and len([l for l in lines if "msdb" in l or "tempdb" in l]) == 1, str(lines[:4]))
    out, _ = _sqlcmd(server, password, "SET NOCOUNT ON; SELECT DISTINCT 'LOGGED|' + l.database_name "
                     "FROM dbo.md_1277_RuntimeStats AS l;", database=MD_DBS[0])
    R.check("MultiDb", "logging: the readable database is logged",
            "LOGGED|" + MD_DBS[0] in out, out[:200])


def md_azure_tests(server, password, R):
    """On Azure SQL Database only the current database can be read. A copy of
    the procedure takes that branch from the first of the two databases."""
    errs = mu_install(server, password, "md_azure", True, azure_copy, MD_DBS[0], False)
    R.check("MultiDb", "Azure copy installed", not errs, str(errs[:2]))
    for include in ("", ", @include_databases = N'%s'" % ",".join(MD_DBS)):
        out, err = _sqlcmd(server, password, "SET NOCOUNT ON; EXECUTE dbo.md_azure "
                           "@get_all_databases = 1, @top = 50%s;" % include, database=MD_DBS[0])
        found = set(r.get("database_name") for r in source_rows(out, "runtime_stats"))
        R.check("MultiDb", "Azure copy%s: only the current database is read" % (include and " with a list"),
                not find_sql_errors(out + "\n" + err) and completed(out) and found == {MD_DBS[0]},
                "%s %s" % (find_sql_errors(out + "\n" + err)[:2], found))
        # Without a list, the footer can be too long to be shown in full
        if include:
            R.check("MultiDb", "Azure copy: the other listed database is skipped",
                    (MD_DBS[1] + " (Azure") in out, "not in the footer")


def md_odd_quoted():
    return "[" + MD_ODD_DB.replace("]", "]]") + "]"


def md_odd_cleanup(server, password):
    _sqlcmd(server, password,
            "SET NOCOUNT ON; IF DB_ID(N'%s') IS NOT NULL BEGIN "
            "ALTER DATABASE %s SET SINGLE_USER WITH ROLLBACK IMMEDIATE; "
            "DROP DATABASE %s; END;"
            % (_esc(MD_ODD_DB), md_odd_quoted(), md_odd_quoted()))


# Outside every Western code page, to check that generated commands keep it (1278)
UN_DB = "quickiestore_\u8ca9\u58f2"


def unicode_name_tests(server, password, R):
    """The plan force command names a database outside the code page of the
    database that the procedure runs from, and it runs."""
    G = "UnicodeName"
    drop = ("SET NOCOUNT ON; IF DB_ID(N'%s') IS NOT NULL BEGIN ALTER DATABASE [%s] SET SINGLE_USER "
            "WITH ROLLBACK IMMEDIATE; DROP DATABASE [%s]; END;" % ((UN_DB,) * 3))
    try:
        out, err = _sqlcmd(server, password, drop + " CREATE DATABASE [%s]; ALTER DATABASE [%s] SET QUERY_STORE = ON "
                           "(OPERATION_MODE = READ_WRITE, QUERY_CAPTURE_MODE = ALL);" % (UN_DB, UN_DB))
        errs = find_sql_errors(out + "\n" + err)
        qs_warm_up(server, password, UN_DB)
        for _ in range(3):
            out, err = _sqlcmd(server, password, "SELECT /* un_marker */ c = COUNT_BIG(*) FROM sys.columns AS c;",
                               database=UN_DB)
            errs += find_sql_errors(out + "\n" + err)
        _sqlcmd(server, password, "EXECUTE sys.sp_query_store_flush_db;", database=UN_DB)
        for forced, verb in ((1, "force"), (0, "unforce")):
            # @database_name with an N prefix: run_qs sends a varchar literal
            out, err = _sqlcmd(server, password, "SET NOCOUNT ON; EXECUTE dbo.sp_QuickieStore @database_name = N'%s', "
                               "@expert_mode = 1, @query_text_search = 'un_marker';" % UN_DB, width=8000)
            script = re.search(r"EXECUTE [^\t\r\n]*?sp_query_store_%s_plan [^\t\r\n]*?;" % verb, out)
            errs += find_sql_errors(out + "\n" + err)
            more = ["no script"]
            if script:
                out, err = _sqlcmd(server, password, script.group(0))
                more = re.findall(r"Msg \d+, Level 1[1-9][^\n]*", out + "\n" + err)
            out, _ = _sqlcmd(server, password, "SET NOCOUNT ON; SELECT 'UN|' + CONVERT(varchar(20), COUNT_BIG(*)) "
                             "FROM sys.query_store_plan AS qsp WHERE qsp.is_forced_plan = 1;", database=UN_DB)
            R.check(G, "the %s command runs and changes the plan" % verb,
                    not errs and not more and "UN|%d" % forced in out,
                    "%s %s %s %s" % (script and script.group(0), more[:1], errs[:1], out[-20:]))
    finally:
        _sqlcmd(server, password, drop)


def md_odd_name_tests(server, password, R):
    """A database named with a dot and an apostrophe is read, not skipped and
    not a syntax error."""
    quoted = md_odd_quoted()
    out, err = _sqlcmd(server, password, MD_SETUP_SQL.format(db=quoted).replace(
        "DB_ID(N'%s')" % quoted, "DB_ID(N'%s')" % _esc(MD_ODD_DB)))
    errs = find_sql_errors(out + "\n" + err)
    R.check("MultiDb", "%s created" % MD_ODD_DB, not errs, str(errs))
    if errs:
        return
    use = "USE %s;\n" % quoted
    out, err = _sqlcmd(server, password, use + MD_TABLE_SQL, timeout=600)
    errs = find_sql_errors(out + "\n" + err)
    missing = list(MD_MARKERS)
    for _ in range(5):
        if errs:
            break
        out, err = _sqlcmd(server, password, use + MD_QUERIES_SQL, timeout=600)
        errs = find_sql_errors(out + "\n" + err)
        out, _err = _sqlcmd(server, password, use + MD_PROBE_SQL)
        found = {line.strip() for line in out.splitlines()}
        missing = [m for m in MD_MARKERS if m not in found]
        if not missing:
            break
        time.sleep(2)
    R.check("MultiDb", "%s loaded and captured every marker query" % MD_ODD_DB,
            not errs and not missing, "%s missing=%s" % (errs, missing))
    if errs or missing:
        return
    out, err = _sqlcmd(
        server, password,
        "SET NOCOUNT ON; EXECUTE dbo.sp_QuickieStore @get_all_databases = 1, "
        "@include_databases = N'%s', @expert_mode = 1, @top = 50;"
        % _esc(MD_ODD_DB))
    combined = out + "\n" + err
    runtime = sum(1 for line in out.splitlines()
                  if line.startswith("runtime_stats"))
    R.check("MultiDb",
            "a database named with a dot and an apostrophe is not skipped",
            "(No permission to read Query Store)" not in out and runtime >= 4,
            "runtime_stats rows=%d %s"
            % (runtime, re.findall(r"Msg \d+, Level \d+[^\n]*", combined)[:2]))
    R.check("MultiDb",
            "a database named with an apostrophe does not stop the run",
            completed(out) and not find_sql_errors(combined),
            "completed=%s %s" % (completed(out),
                                 re.findall(r"Msg \d+, Level \d+[^\n]*", combined)[:2]))


def md_skipped_last_tests(server, password, R):
    """Only the first database has the procedure, so @procedure_name skips the
    last one. The final output must still be built for the server it runs on,
    and resource stats must come from the database that was read."""
    first, last = MD_DBS
    out, err = _sqlcmd(
        server, password,
        "CREATE PROCEDURE dbo.md_only_first AS SELECT t.id FROM dbo.t AS t "
        "JOIN dbo.t AS u ON u.id = t.id ORDER BY t.id;", database=first)
    errs = find_sql_errors(out + "\n" + err)
    R.check("MultiDb", "md_only_first created", not errs, str(errs))
    if errs:
        return
    out, _ = _sqlcmd(
        server, password,
        "SET NOCOUNT ON; SELECT major = CONVERT(integer, "
        "PARSENAME(CONVERT(sysname, SERVERPROPERTY('ProductVersion')), 4));")
    has_tempdb = any(line.strip().isdigit() and int(line) > 13
                     for line in out.splitlines())

    out, err = _sqlcmd(
        server, password,
        "SET NOCOUNT ON; EXECUTE %s.dbo.md_only_first; "
        "EXECUTE %s.sys.sp_query_store_flush_db; "
        "EXECUTE dbo.sp_QuickieStore @get_all_databases = 1, "
        "@include_databases = N'%s,%s', @procedure_name = N'md_only_first', "
        "@sort_order = 'tempdb', @expert_mode = 1;" % (first, first, first, last))
    combined = out + "\n" + err
    R.check("MultiDb", "a skipped last database does not fail the run",
            completed(out) and not find_sql_errors(combined),
            "completed=%s %s" % (completed(out), find_sql_errors(combined)))
    if has_tempdb:
        R.check("MultiDb",
                "a skipped last database keeps the newer version columns",
                any(line.startswith("source\t")
                    and "avg_tempdb_space_used_mb" in line
                    for line in out.splitlines()),
                "no result header has avg_tempdb_space_used_mb")
    R.check("MultiDb", "a skipped last database keeps the resource stats",
            any(line.startswith("resource_stats\t%s\t" % first)
                for line in out.splitlines()),
            "no resource_stats row for %s" % first)


def multi_database_tests(server, password, R):
    """Two databases whose Query Store ids collide, read in one
    @get_all_databases run: expert mode has to return the compilation stats
    row of every query, not one per colliding id. A third listed database that
    the caller cannot enter is skipped and named in the footer, not an error."""
    holders = []
    try:
        for db in MD_DBS:
            errs, missing = md_build_database(server, password, db)
            R.check("MultiDb", "%s created and loaded" % db, not errs, str(errs))
            if errs:
                return
            R.check("MultiDb", "%s captured every marker query" % db,
                    not missing, "missing from Query Store: %s" % ", ".join(missing))
            if missing:
                return

        out, err = _sqlcmd(
            server, password,
            "SET NOCOUNT ON; EXECUTE dbo.sp_QuickieStore @get_all_databases = 1, "
            "@include_databases = N'%s', @expert_mode = 1, @top = 50;"
            % ",".join(MD_DBS))
        combined = out + "\n" + err
        runtime_rows = source_rows(out, "runtime_stats")
        runtime = len(runtime_rows)
        # runtime_stats has a row for each plan, compilation_stats for each query
        queries = len(set((r.get("database_name"), r.get("query_id"))
                          for r in runtime_rows))
        compile_rows = len(source_rows(out, "compilation_stats"))
        R.check("MultiDb", "@get_all_databases runs cleanly",
                completed(out) and not find_sql_errors(combined),
                str(find_sql_errors(combined)))
        R.check("MultiDb", "both databases return their queries",
                runtime >= 8, "runtime_stats rows=%d" % runtime)
        R.check("MultiDb",
                "expert mode returns one compilation_stats row per query "
                "when ids collide across databases",
                queries >= 8 and compile_rows == queries,
                "queries=%d compilation_stats=%d" % (queries, compile_rows))

        # The query hash totals table is filled once per database. It must
        # keep every database's rows, not only the last database's.
        out, err = _sqlcmd(
            server, password,
            "SET NOCOUNT ON; EXECUTE dbo.sp_QuickieStore @get_all_databases = 1, "
            "@include_databases = N'%s', @include_query_hash_totals = 1, "
            "@top = 50;" % ",".join(MD_DBS))
        combined = out + "\n" + err
        runtime = sum(1 for line in out.splitlines()
                      if line.startswith("runtime_stats"))
        R.check("MultiDb",
                "@include_query_hash_totals keeps the rows of every database",
                completed(out) and not find_sql_errors(combined) and runtime >= 8,
                "completed=%s runtime_stats rows=%d" % (completed(out), runtime))

        # A list with only separators and spaces is no filter at all.
        out, err = _sqlcmd(
            server, password,
            "SET NOCOUNT ON; EXECUTE dbo.sp_QuickieStore @get_all_databases = 1, "
            "@include_databases = N' , ,', @expert_mode = 1, @top = 50;")
        combined = out + "\n" + err
        runtime = sum(1 for line in out.splitlines()
                      if line.startswith("runtime_stats"))
        R.check("MultiDb",
                "a blank @include_databases reads every database",
                completed(out) and not find_sql_errors(combined) and runtime >= 8,
                "completed=%s runtime_stats rows=%d" % (completed(out), runtime))

        md_logging_skip_tests(server, password, R)
        md_azure_tests(server, password, R)
        md_skipped_last_tests(server, password, R)
        md_odd_name_tests(server, password, R)

        # A listed database the caller cannot enter must be skipped and named,
        # not fail the whole run.
        out, err = _sqlcmd(server, password,
                           MD_LOCKED_SETUP_SQL.format(db=MD_LOCKED_DB))
        errs = find_sql_errors(out + "\n" + err)
        R.check("MultiDb", "%s created" % MD_LOCKED_DB, not errs, str(errs))
        if errs:
            return
        holder, held = md_hold_single_user(server, password, MD_LOCKED_DB)
        holders.append(holder)
        R.check("MultiDb", "%s is held in single-user mode by another session"
                % MD_LOCKED_DB, held, "user_access_desc never became SINGLE_USER")
        if not held:
            return
        out, err = _sqlcmd(
            server, password,
            "SET NOCOUNT ON; EXECUTE dbo.sp_QuickieStore @get_all_databases = 1, "
            "@include_databases = N'%s,%s', @expert_mode = 1, @top = 50;"
            % (",".join(MD_DBS), MD_LOCKED_DB))
        combined = out + "\n" + err
        runtime = sum(1 for line in out.splitlines()
                      if line.startswith("runtime_stats"))
        R.check("MultiDb",
                "a database the caller cannot enter does not fail the run",
                completed(out) and not find_sql_errors(combined),
                "completed=%s %s" % (completed(out),
                                     re.findall(r"Msg \d+, Level \d+[^\n]*", combined)[:2]))
        R.check("MultiDb",
                "the other databases still return their queries",
                runtime >= 8, "runtime_stats rows=%d" % runtime)
        R.check("MultiDb",
                "the footer lists the database as skipped for no access",
                "%s (No database access)" % MD_LOCKED_DB in out,
                "skipped list missing from the footer")

        md_permission_tests(server, password, R)
    finally:
        for proc in holders:
            proc.kill()
            proc.wait()
        md_permission_cleanup(server, password)
        for db in MD_DBS + (MD_LOCKED_DB, MD_DENIED_DB):
            _sqlcmd(server, password, CLEANUP_SQL.replace(TEST_DB, db))
        md_odd_cleanup(server, password)


AS_PREFIX = "fix_dd_1096_"
AS_DATA = AS_PREFIX + "data"            # healthy, with queries in Query Store
AS_AUTO = AS_PREFIX + "auto"            # AUTO_CLOSE ON
AS_RO = AS_PREFIX + "ro"                # read-only, so Query Store is in trouble
AS_EMERGENCY = AS_PREFIX + "emergency"
AS_OFFLINE = AS_PREFIX + "offline"      # Query Store on
AS_QSOFF = AS_PREFIX + "qsoff"          # offline, Query Store off
AS_RESTORING = AS_PREFIX + "restoring"
AS_STANDBY = AS_PREFIX + "standby"
AS_DENIED = AS_PREFIX + "denied"        # the login is denied Query Store
AS_HOME = AS_PREFIX + "home"            # holds the procedure: Turkish, level 100
AS_LOGIN = AS_PREFIX + "login"

AS_LOADED = (AS_DATA, AS_AUTO, AS_RO, AS_EMERGENCY)
AS_ALL = AS_LOADED + (AS_OFFLINE, AS_RESTORING, AS_STANDBY, AS_DENIED,
                      AS_QSOFF, AS_HOME)
AS_NAMES = ", ".join("(N'%s')" % d for d in AS_ALL)

AS_CLEANUP_SQL = """
SET NOCOUNT ON;
DECLARE @d sysname, @s nvarchar(max), @p nvarchar(500);
DECLARE c CURSOR LOCAL STATIC FOR
    SELECT d.name FROM sys.databases AS d
    JOIN (VALUES {names}) AS v (name) ON v.name = d.name;
OPEN c;
FETCH NEXT FROM c INTO @d;
WHILE @@FETCH_STATUS = 0
BEGIN
    /* an offline or emergency database keeps files when it is dropped, and a
    standby database its undo file */
    IF DATABASEPROPERTYEX(@d, 'Status') IN (N'OFFLINE', N'EMERGENCY')
    BEGIN
        SET @s = N'ALTER DATABASE ' + QUOTENAME(@d) + N' SET ONLINE;';
        EXECUTE (@s);
    END;
    IF EXISTS (SELECT 1/0 FROM sys.databases AS d WHERE d.name = @d AND d.is_in_standby = 1)
    BEGIN
        SET @s = N'RESTORE DATABASE ' + QUOTENAME(@d) + N' WITH RECOVERY;';
        EXECUTE (@s);
    END;
    IF EXISTS (SELECT 1/0 FROM sys.databases AS d WHERE d.name = @d AND d.state = 0 AND d.is_in_standby = 0)
    BEGIN
        SET @s = N'ALTER DATABASE ' + QUOTENAME(@d) + N' SET SINGLE_USER WITH ROLLBACK IMMEDIATE;';
        EXECUTE (@s);
    END;
    SET @s = N'DROP DATABASE ' + QUOTENAME(@d) + N';';
    EXECUTE (@s);
    FETCH NEXT FROM c INTO @d;
END;
IF EXISTS (SELECT 1/0 FROM sys.database_principals AS dp WHERE dp.name = N'{login}')
BEGIN
    DROP USER {login};
END;
IF EXISTS (SELECT 1/0 FROM sys.server_principals AS sp WHERE sp.name = N'{login}')
BEGIN
    DROP LOGIN {login};
END;
/* the backup that made the restoring and standby databases */
SET @p = CONVERT(nvarchar(500), SERVERPROPERTY('InstanceDefaultDataPath')) + N'fix_dd_1096.bak';
BEGIN TRY
    EXECUTE master.sys.xp_delete_file 0, @p;
END TRY
BEGIN CATCH
END CATCH;
""".format(names=AS_NAMES, login=AS_LOGIN)

AS_CREATE_SQL = """
SET NOCOUNT ON;
DECLARE @d sysname, @s nvarchar(max);
DECLARE c CURSOR LOCAL STATIC FOR
    SELECT v.name FROM (VALUES {names}) AS v (name);
OPEN c;
FETCH NEXT FROM c INTO @d;
WHILE @@FETCH_STATUS = 0
BEGIN
    SET @s = N'CREATE DATABASE ' + QUOTENAME(@d) +
        CASE WHEN @d = N'{home}' THEN N' COLLATE Turkish_CI_AS;' ELSE N';' END;
    EXECUTE (@s);
    SET @s = N'ALTER DATABASE ' + QUOTENAME(@d) + N' SET RECOVERY SIMPLE; ALTER DATABASE ' + QUOTENAME(@d) +
        CASE
            WHEN @d IN (N'{qsoff}', N'{home}')
            THEN N' SET QUERY_STORE = OFF;'
            ELSE N' SET QUERY_STORE = ON (OPERATION_MODE = READ_WRITE, QUERY_CAPTURE_MODE = ALL);'
        END;
    EXECUTE (@s);
    FETCH NEXT FROM c INTO @d;
END;
""".format(names=AS_NAMES, home=AS_HOME, qsoff=AS_QSOFF)

AS_WORKLOAD_SQL = """
SET NOCOUNT ON;
CREATE TABLE dbo.as_t (id integer NOT NULL PRIMARY KEY, v integer NOT NULL);
INSERT dbo.as_t (id, v)
SELECT TOP (1000) ROW_NUMBER() OVER (ORDER BY (SELECT 1)), 1 FROM sys.all_columns;
/* Query Store can miss the first executions after it starts, so go on until it has all three */
DECLARE @i integer = 0, @n bigint, @have integer = 0, @stop datetime2 = DATEADD(SECOND, 20, SYSUTCDATETIME());
WHILE @i < 5 OR (@have < 3 AND SYSUTCDATETIME() < @stop)
BEGIN
    EXECUTE sys.sp_executesql N'SELECT /*as_q1*/ @n = COUNT_BIG(*) FROM dbo.as_t AS t WHERE t.v > 0;', N'@n bigint OUTPUT', @n OUTPUT;
    EXECUTE sys.sp_executesql N'SELECT /*as_q2*/ @n = SUM(t.v) FROM dbo.as_t AS t;', N'@n bigint OUTPUT', @n OUTPUT;
    EXECUTE sys.sp_executesql N'SELECT /*as_q3*/ @n = MAX(t.id) FROM dbo.as_t AS t WHERE t.id % 3 = 0;', N'@n bigint OUTPUT', @n OUTPUT;
    SET @i += 1;
    IF @i >= 5
    BEGIN
        EXECUTE sys.sp_query_store_flush_db;
        SELECT @have = COUNT(DISTINCT q.query_id)
        FROM sys.query_store_query AS q
        JOIN sys.query_store_query_text AS t ON t.query_text_id = q.query_text_id
        JOIN sys.query_store_plan AS p ON p.query_id = q.query_id
        JOIN sys.query_store_runtime_stats AS r ON r.plan_id = p.plan_id
        WHERE t.query_sql_text LIKE N'%/*as[_]q[123]*/%';
        IF @have < 3
        BEGIN
            ALTER DATABASE SCOPED CONFIGURATION CLEAR PROCEDURE_CACHE;
            WAITFOR DELAY '00:00:00.250';
        END;
    END;
END;
IF @have < 3 RAISERROR(N'Query Store has %d of the 3 workload queries', 16, 1, @have);
/* Nothing new from here on, or a monitoring tool changes the store between two calls that are compared */
ALTER DATABASE CURRENT SET QUERY_STORE (QUERY_CAPTURE_MODE = NONE);
EXECUTE sys.sp_query_store_flush_db;
"""

AS_STATES_SQL = """
SET NOCOUNT ON;
DECLARE @p nvarchar(500) = CONVERT(nvarchar(500), SERVERPROPERTY('InstanceDefaultDataPath')),
    @b nvarchar(600), @u nvarchar(600);
SET @b = @p + N'fix_dd_1096.bak';
SET @u = @p + N'fix_dd_1096_standby.tuf';
BACKUP DATABASE {restoring} TO DISK = @b WITH INIT, FORMAT;
RESTORE DATABASE {restoring} FROM DISK = @b WITH REPLACE, NORECOVERY;
BACKUP DATABASE {standby} TO DISK = @b WITH INIT, FORMAT;
RESTORE DATABASE {standby} FROM DISK = @b WITH REPLACE, STANDBY = @u;
ALTER DATABASE {ro} SET READ_ONLY WITH ROLLBACK IMMEDIATE;
ALTER DATABASE {emergency} SET EMERGENCY WITH ROLLBACK IMMEDIATE;
ALTER DATABASE {offline} SET OFFLINE WITH ROLLBACK IMMEDIATE;
ALTER DATABASE {qsoff} SET OFFLINE WITH ROLLBACK IMMEDIATE;
ALTER DATABASE {auto} SET AUTO_CLOSE ON;
ALTER DATABASE {home} SET COMPATIBILITY_LEVEL = 100;
CREATE LOGIN {login} WITH PASSWORD = N'Qs!perm_0123_Test', CHECK_POLICY = OFF;
CREATE USER {login} FOR LOGIN {login};
GRANT EXECUTE ON dbo.sp_QuickieStore TO {login};
GRANT VIEW SERVER STATE TO {login};
EXECUTE {data}.sys.sp_executesql N'CREATE USER {login} FOR LOGIN {login};';
EXECUTE {denied}.sys.sp_executesql N'CREATE USER {login} FOR LOGIN {login}; DENY VIEW DATABASE STATE TO {login};';
""".format(restoring=AS_RESTORING, standby=AS_STANDBY, ro=AS_RO,
           emergency=AS_EMERGENCY, offline=AS_OFFLINE, qsoff=AS_QSOFF, auto=AS_AUTO,
           home=AS_HOME, login=AS_LOGIN, data=AS_DATA, denied=AS_DENIED)

# @get_all_databases without an include list reads every database with Query
# Store on, so everything that is not this group's own goes in the excludes.
AS_ALL_DATABASES_SQL = """
SET NOCOUNT ON;
DECLARE @x nvarchar(max) = N'{excluded}';
SELECT @x += N',' + d.name
FROM sys.databases AS d
WHERE d.is_query_store_on = 1
AND   d.name NOT LIKE N'fix[_]dd[_]1096[_]%';
{before}
EXECUTE dbo.sp_QuickieStore @get_all_databases = 1, @exclude_databases = @x, @top = 50;
{after}
"""


def as_wait_closed(server, password):
    """True once AUTO_CLOSE has closed the database, which is when it has no
    collation to report. The question does not open it."""
    for _ in range(40):
        out, _ = _sqlcmd(server, password,
                         "SET NOCOUNT ON; SELECT CASE WHEN DATABASEPROPERTYEX(N'%s', "
                         "'Collation') IS NULL THEN 'AS_CLOSED' ELSE 'AS_OPEN' END;" % AS_AUTO)
        if "AS_CLOSED" in out:
            return True
        time.sleep(0.5)
    return False


# A monitoring tool on the server leaves its own queries in these databases, and
# they can fill the default top 10, so the checks that look for one ask for more.
AS_TOP = ", @top = 100"


def as_messages(text):
    return re.findall(r"Msg \d+, Level \d+[^\n]*", text)[:2]


def as_trouble_is_last(stdout, mode_marker):
    """(mode results present, trouble result sets, trouble result is last)."""
    headers = [h[0] for h, _ in result_sets(stdout)]
    trouble = headers.count("query_store_trouble")
    return (mode_marker in stdout, trouble,
            bool(headers) and headers[-1] == "query_store_trouble")


def access_state_tests(server, password, R):
    """Issue #1096: database states, the calling session and option values.
    A closed or offline database is not "does not exist", the two takeover
    modes report Query Store trouble and run at compatibility level 100, the
    footer names what @get_all_databases left out, SET ROWCOUNT does not reach
    the queries, capitals work under a Turkish collation and a log table prefix
    that is too long is refused."""
    group = "AccessState"
    try:
        _sqlcmd(server, password, AS_CLEANUP_SQL)
        out, err = _sqlcmd(server, password, AS_CREATE_SQL)
        errs = find_sql_errors(out + "\n" + err)
        out, err = _sqlcmd(server, password, "".join(
            "EXECUTE %s.sys.sp_executesql N'%s';" % (db, _esc(AS_WORKLOAD_SQL))
            for db in AS_LOADED))
        errs += find_sql_errors(out + "\n" + err)
        out, err = _sqlcmd(server, password, CS_HOME_SQL, database=AS_HOME)
        errs += find_sql_errors(out + "\n" + err)
        out, err = _sqlcmd(server, password, AS_STATES_SQL)
        errs += find_sql_errors(out + "\n" + err)
        R.check(group, "scratch databases and login created", not errs, str(errs[:2]))
        if errs:
            return

        # A database that is there but not open or not online.
        out, combined = run_qs(server, password, database_name=AS_PREFIX + "nothere")
        R.check(group, "a database that is not there does not exist",
                "does not exist" in combined, combined[:200])
        for db, state in ((AS_OFFLINE, "OFFLINE"), (AS_RESTORING, "RESTORING")):
            out, combined = run_qs(server, password, database_name=db)
            R.check(group, "%s database: the message names the state" % state.lower(),
                    "is not online" in combined and state in combined
                    and "does not exist" not in combined and not as_messages(combined),
                    combined.strip()[:200])
        closed = as_wait_closed(server, password)
        out, combined = run_qs(server, password, AS_TOP, database_name=AS_AUTO)
        R.check(group, "a closed AUTO_CLOSE database is read",
                closed and completed(out) and "as_q1" in out
                and "does not exist" not in combined,
                "closed=%s completed=%s %s" % (closed, completed(out),
                                               combined.strip()[:200]))
        closed = as_wait_closed(server, password)
        out, err = _sqlcmd(
            server, password,
            "SET NOCOUNT ON; EXECUTE dbo.sp_QuickieStore @get_all_databases = 1, "
            "@include_databases = N'%s'%s;" % (AS_AUTO, AS_TOP))
        R.check(group, "a closed AUTO_CLOSE database is in @get_all_databases",
                closed and completed(out) and "as_q1" in out
                and "skipped: None" in out and "does not exist" not in out + err,
                "closed=%s completed=%s %s" % (closed, completed(out),
                                               (out + err).strip()[:200]))
        out, combined = run_qs(server, password, AS_TOP, database_name=AS_EMERGENCY)
        R.check(group, "an emergency database is still read",
                completed(out) and "as_q1" in out and "is not online" not in combined,
                combined.strip()[:200])

        # The footer of @get_all_databases without an include list.
        out, _ = _sqlcmd(server, password,
                         "SET NOCOUNT ON; SELECT 'QSON:' + d.name FROM sys.databases AS d "
                         "WHERE d.is_query_store_on = 1;")
        qs_on = set(re.findall(r"QSON:(\S+)", out))
        # The AUTO_CLOSE database can close while its options are read, and then
        # has none, so a run that meets that is done again.
        for _ in range(3):
            out, err = _sqlcmd(server, password,
                               AS_ALL_DATABASES_SQL.format(excluded=AS_PREFIX, before="", after=""),
                               width=4000)
            footer = out[out.find("skipped: "):].split("\t")[0]
            if "%s (Query Store not enabled)" % AS_AUTO not in footer:
                break
        R.check(group, "@get_all_databases with databases to skip completes",
                completed(out) and not find_sql_errors(out + err), str(as_messages(out + err)))
        wanted = [(AS_RO, "Database is read-only")]
        wanted += [(db, reason) for db, reason in (
            (AS_OFFLINE, "Database not online"),
            (AS_RESTORING, "Database not online"),
            (AS_EMERGENCY, "Database not online"),
            (AS_STANDBY, "Database is in standby")) if db in qs_on]
        for db, reason in wanted:
            R.check(group, "skipped without an include list: %s" % db,
                    "%s (%s)" % (db, reason) in footer, footer[:300])
        unlisted = (AS_DATA, AS_AUTO, AS_QSOFF, AS_HOME,
                    "master", "tempdb", "model", "msdb")
        R.check(group, "read, system and Query Store off databases are not skipped",
                footer and not any("%s (" % db in footer for db in unlisted), footer[:300])
        out, err = _sqlcmd(server, password,
                           AS_ALL_DATABASES_SQL.format(
                               excluded=AS_RO,
                               before="EXECUTE AS LOGIN = N'%s';" % AS_LOGIN,
                               after="REVERT;"),
                           width=4000)
        footer = out[out.find("skipped: "):].split("\t")[0]
        for db, reason in ((AS_DENIED, "No permission to read Query Store"),
                           (AS_AUTO, "No database access")):
            R.check(group, "skipped without an include list: %s" % db,
                    "%s (%s)" % (db, reason) in footer,
                    footer[:300] or str(as_messages(out + err)))
        R.check(group, "an excluded database is not listed as skipped",
                footer and "%s (" % AS_RO not in footer, footer[:300])

        # The two takeover modes show Query Store trouble after their results.
        for extra, marker in ((", @find_high_impact = 1", HI_SUMMARY_MARKER),
                              (", @find_parameter_sensitive = 1", PS_SUMMARY_MARKER)):
            mode = extra.split("@")[1].split()[0]
            out, combined = run_qs(server, password, extra, database_name=AS_RO)
            found, sets, last = as_trouble_is_last(out, marker)
            R.check(group, "@%s shows Query Store trouble after its results" % mode,
                    found and sets == 1 and last and not find_sql_errors(combined),
                    "results=%s trouble_sets=%d last=%s" % (found, sets, last))
            out, combined = run_qs(server, password, extra, database_name=AS_DATA,
                                   home=AS_HOME)
            _, sets, _ = as_trouble_is_last(out, marker)
            R.check(group, "@%s runs from a database at compatibility level 100" % mode,
                    marker in out and "query_plan" in out
                    and not as_messages(combined), str(as_messages(combined)))
            R.check(group, "@%s has no trouble result when there is none" % mode,
                    marker in out and sets == 0, "trouble_sets=%d" % sets)

        # SET ROWCOUNT in the calling session.
        def rows(stdout):
            return sum(1 for line in stdout.splitlines()
                       if line.startswith(AS_DATA + "\t"))

        def summary(stdout):
            return [r for header, r in result_sets(stdout) if "total_query_hashes" in header]

        plain, _ = run_qs(server, password, ", @find_high_impact = 1", database_name=AS_DATA)
        call = ("SET NOCOUNT ON; SET ROWCOUNT 1; EXECUTE dbo.sp_QuickieStore "
                "@database_name = N'%s'%s; SELECT c.column_id FROM sys.all_columns AS c; "
                "SELECT 'AS_AFTER:' + CONVERT(varchar(10), @@ROWCOUNT);")
        out, err = _sqlcmd(server, password, call % (AS_DATA, ", @find_high_impact = 1"))
        R.check(group, "SET ROWCOUNT 1 does not cut @find_high_impact",
                rows(plain) > 0 and rows(out) == rows(plain)
                and summary(out) == summary(plain),
                "without=%d with=%d" % (rows(plain), rows(out)))
        out, err = _sqlcmd(server, password, call % (AS_DATA, AS_TOP))
        R.check(group, "SET ROWCOUNT 1 does not break the normal mode",
                completed(out) and "as_q1" in out and "as_q3" in out
                and not as_messages(out + err), str(as_messages(out + err)))
        R.check(group, "the session gets its SET ROWCOUNT back",
                re.search(r"AS_AFTER:1\s*$", out, re.M), "rowcount after the call was not 1")

        out, err = _sqlcmd(
            server, password,
            "SET NOCOUNT ON; SET IMPLICIT_TRANSACTIONS ON; EXECUTE dbo.sp_QuickieStore "
            "@database_name = N'%s'%s; SELECT 'AS_TRAN:' + CONVERT(varchar(10), @@TRANCOUNT) "
            "+ ':' + CONVERT(varchar(10), @@OPTIONS & 2); IF @@TRANCOUNT > 0 ROLLBACK;"
            % (AS_DATA, AS_TOP))
        R.check(group, "IMPLICIT_TRANSACTIONS ON leaves no transaction open, and it comes back",
                completed(out) and re.search(r"AS_TRAN:0:2\s*$", out, re.M),
                re.findall(r"AS_TRAN:\S+", out))

        # Option values in capitals with the procedure in a Turkish database.
        bad = ("so out of this world", "is invalid", "can only take one of")
        out, combined = run_qs(
            server, password,
            ", @sort_order = 'AVG DURATION', @regression_baseline_start_date = '20000101', "
            "@regression_baseline_end_date = '20000102', "
            "@regression_comparator = 'RELATIVE', @regression_direction = 'IMPROVED', "
            "@execution_type_desc = 'FAILED', @wait_filter = 'PARALLELISM'",
            database_name=AS_DATA, home=AS_HOME)
        said = [b for b in bad if b in combined]
        R.check(group, "capitals are understood under a Turkish collation",
                not said and not find_sql_errors(combined),
                "%s %s" % (said, as_messages(combined)))

        # A log table prefix that leaves no room for the longest suffix.
        log_call = ("SET NOCOUNT ON; EXECUTE dbo.sp_QuickieStore @database_name = N'%s', "
                    "@log_to_table = 1, @log_database_name = N'%s', "
                    "@log_table_name_prefix = N'%s';")
        count_sql = ("SET NOCOUNT ON; SELECT 'AS_TABLES:' + CONVERT(varchar(10), COUNT(*)) "
                     "FROM sys.tables AS t;")
        out, err = _sqlcmd(server, password, log_call % (AS_DATA, AS_HOME, "p" * 111))
        said = out + err
        out, _ = _sqlcmd(server, password, count_sql, database=AS_HOME)
        R.check(group, "a prefix of 111 characters is refused with the longest that fits",
                "@log_table_name_prefix" in said and "110" in said and "AS_TABLES:0" in out,
                "%s %s" % (said.strip()[:200], out.strip()))
        out, err = _sqlcmd(server, password, log_call % (AS_DATA, AS_HOME, "p" * 110))
        said = out + err
        out, _ = _sqlcmd(server, password, count_sql, database=AS_HOME)
        R.check(group, "a prefix of 110 characters logs to all nine tables",
                not find_sql_errors(said) and "AS_TABLES:9" in out,
                "%s %s" % (as_messages(said), out.strip()))
    finally:
        _sqlcmd(server, password, AS_CLEANUP_SQL)


def id_list_tests(server, password, R):
    """Id lists split on commas, spaces and line breaks, and may run past 4000
    characters once the splitter has expanded them."""
    out, err = _sqlcmd(server, password,
                       "SET NOCOUNT ON; SELECT TOP (2) 'PID:' + CONVERT(varchar(20), "
                       "qsrs.plan_id) FROM sys.query_store_runtime_stats AS qsrs "
                       "GROUP BY qsrs.plan_id ORDER BY qsrs.plan_id;",
                       database=TEST_DB)
    ids = re.findall(r"PID:(\d+)", out)
    R.check("IdList", "two real plan ids found", len(ids) == 2, out[:200])
    if len(ids) != 2:
        return

    def rows_for(list_expr):
        sql = ("SET NOCOUNT ON; DECLARE @ids nvarchar(4000) = %s; "
               "EXECUTE dbo.sp_QuickieStore @database_name = '%s', "
               "@include_plan_ids = @ids;" % (list_expr, TEST_DB))
        o, e = _sqlcmd(server, password, sql)
        return o, o + "\n" + e

    out, combined = rows_for("N'%s,%s'" % tuple(ids))
    baseline = result_rows(out)
    R.check("IdList", "comma separated plan ids return rows",
            completed(out) and baseline > 0,
            "rows=%d errors=%s" % (baseline, find_sql_errors(combined)))

    # CR and LF in a pasted list separate ids. Deleting them used to glue
    # the two ids into one number that matched nothing.
    for name, sep in (("CRLF", "CHAR(13) + CHAR(10)"), ("LF", "CHAR(10)"),
                      ("CR", "CHAR(13)")):
        out, combined = rows_for("N'%s' + %s + N'%s'" % (ids[0], sep, ids[1]))
        R.check("IdList", "plan ids separated by %s return the same rows" % name,
                completed(out) and result_rows(out) == baseline,
                "rows=%d expected=%d errors=%s"
                % (result_rows(out), baseline, find_sql_errors(combined)))

    # A blank list means no list. A blank include list next to an ignore list
    # used to leave nothing, because the blank list still filtered.
    out, combined = run_qs(server, password,
                           ", @ignore_plan_ids = N'%s'" % ids[0])
    ignore_only = result_rows(out)
    out, combined = run_qs(server, password,
                           ", @include_plan_ids = N'', @ignore_plan_ids = N'%s'"
                           % ids[0])
    R.check("IdList", "a blank @include_plan_ids is ignored next to an ignore list",
            completed(out) and ignore_only > 0 and result_rows(out) == ignore_only,
            "rows=%d expected=%d errors=%s"
            % (result_rows(out), ignore_only, find_sql_errors(combined)))

    # About 380 ids is 3,400 characters; the splitter adds six per comma, so
    # the expanded list passes 4,000 and used to fail with Msg 9400.
    filler = ",".join(str(900000 + i) for i in range(380))
    out, combined = rows_for("N'%s,%s,%s'" % (filler, ids[0], ids[1]))
    R.check("IdList", "a list of 380 plan ids is split without Msg 9400",
            completed(out) and not find_sql_errors(combined)
            and result_rows(out) == baseline,
            "rows=%d expected=%d errors=%s"
            % (result_rows(out), baseline, find_sql_errors(combined)))


SF_DB = "fix_dd_1090_filters"
SF_DB2 = "fix_dd_1090_other"
SF_LOGIN = "fix_dd_1090_login"

SF_CREATE_SQL = """
SET NOCOUNT ON;
IF DB_ID(N'{db}') IS NOT NULL
BEGIN
    ALTER DATABASE {db} SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE {db};
END;
CREATE DATABASE {db} COLLATE {collation};
ALTER DATABASE {db} SET QUERY_STORE = ON
    (OPERATION_MODE = READ_WRITE, QUERY_CAPTURE_MODE = ALL);
"""

SF_DROP_SQL = """
SET NOCOUNT ON;
IF DB_ID(N'{db}') IS NOT NULL
BEGIN
    ALTER DATABASE {db} SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE {db};
END;
"""

# Each procedure holds one statement with its own marker.
SF_PROCS = (
    ("dbo.usp_get_x", "get_x"), ("dbo.usp1get_x", "get1"),
    ("dbo.p_same", "same"), ("dbo.p_sam1", "sam1"), ("dbo.[my.proc]", "dotted"),
    ("dbo.[v.1.x]", "two_dots"), ("s2.p_same", "s2_same"), ("s2.other", "s2_other"),
)

# Query Store starts asynchronously, and compiles that happen before it is
# READ_WRITE are lost.
SF_WAIT_SQL = """
SET NOCOUNT ON;
DECLARE @tries integer = 0;
WHILE @tries < 30
AND   NOT EXISTS (SELECT 1/0 FROM sys.database_query_store_options AS dqso
                  WHERE dqso.actual_state_desc = N'READ_WRITE')
BEGIN
    WAITFOR DELAY '00:00:01';
    SET @tries += 1;
END;
"""


# Query Store can miss the first executions after it starts, so run again what
# it does not have yet.
SF_CAPTURE_SQL = """
DECLARE @again nvarchar(max), @missing nvarchar(2000),
    @stop datetime2 = DATEADD(SECOND, 20, SYSUTCDATETIME());
WHILE 1 = 1
BEGIN
    SELECT @again = NULL, @missing = NULL;
    SELECT
        @again = CONCAT(@again, N'EXECUTE ', n.name, N' WITH RECOMPILE;'),
        @missing = CONCAT(@missing, n.name, N' (', n.marker, N') ')
    FROM @need AS n
    WHERE NOT EXISTS
    (
        SELECT 1/0
        FROM sys.query_store_query AS q
        JOIN sys.query_store_query_text AS t
          ON t.query_text_id = q.query_text_id
        JOIN sys.query_store_plan AS p
          ON p.query_id = q.query_id
        JOIN sys.query_store_runtime_stats AS r
          ON r.plan_id = p.plan_id
        WHERE q.object_id = OBJECT_ID(n.name)
        AND   CHARINDEX(N'm1090_' + n.marker + N'*' COLLATE DATABASE_DEFAULT,
                      t.query_sql_text COLLATE DATABASE_DEFAULT) > 0
    );
    IF @missing IS NULL BREAK;
    IF SYSUTCDATETIME() > @stop
    BEGIN
        RAISERROR(N'Query Store did not capture: %s', 16, 1, @missing);
        BREAK;
    END;
    EXECUTE sys.sp_executesql @again;
    EXECUTE sys.sp_query_store_flush_db;
    WAITFOR DELAY '00:00:00.500';
END;
"""


def sf_workload(procs, maintenance):
    sql = SF_WAIT_SQL + """
CREATE TABLE dbo.t (id integer NOT NULL);
INSERT dbo.t (id) VALUES (1), (2), (3);
"""
    if any(name.startswith("s2.") for name, _ in procs):
        sql += "EXECUTE (N'CREATE SCHEMA s2;');\n"
    for name, marker in procs:
        sql += ("EXECUTE (N'CREATE PROCEDURE %s AS BEGIN SELECT /*m1090_%s*/ "
                "c = COUNT_BIG(*) FROM dbo.t AS t; END;');\n" % (name, marker))
        sql += "EXECUTE %s;\n" % name
    if maintenance:
        # Two statements that only look like maintenance, then real ones.
        sql += """
CREATE TABLE dbo.StatisticsDaily (n integer NOT NULL);
CREATE TABLE dbo.StatManager (n integer NOT NULL);
CREATE TABLE dbo.parent (id integer NOT NULL PRIMARY KEY);
CREATE TABLE dbo.child (parent_id integer NOT NULL
    CONSTRAINT fk_child REFERENCES dbo.parent (id));
EXECUTE (N'CREATE PROCEDURE dbo.sf_maintenance AS BEGIN
UPDATE StatisticsDaily SET /*m1090_update*/ n = n;
SELECT StatManager.n /*m1090_statman*/ FROM dbo.StatManager;
END;');
EXECUTE dbo.sf_maintenance;
CREATE STATISTICS st_t ON dbo.t (id);
UPDATE STATISTICS dbo.t WITH FULLSCAN;
DBCC CHECKCONSTRAINTS (N'dbo.child') WITH ALL_CONSTRAINTS, NO_INFOMSGS;
ALTER TABLE dbo.t ADD plus_one AS (id + 1) PERSISTED;
"""
    need = list(procs)
    if maintenance:
        need += [("dbo.sf_maintenance", "update"), ("dbo.sf_maintenance", "statman")]
    return (sql + "EXECUTE sys.sp_query_store_flush_db;\n"
            + "DECLARE @need table (name nvarchar(300), marker varchar(50));\n"
            + "".join("INSERT @need VALUES (N'%s', '%s');\n" % pair for pair in need)
            + SF_CAPTURE_SQL)


def sf_run(server, password, extra, database=SF_DB, home="master", before=""):
    """Run the procedure and return (markers of the result rows, stdout,
    both streams, result rows)."""
    named = "" if database is None else "@database_name = '%s', " % database
    sql = ("SET NOCOUNT ON; %sEXECUTE dbo.sp_QuickieStore %s@top = 100%s;"
           % (before, named, extra))
    out, err = _sqlcmd(server, password, sql, database=home, timeout=120)
    rows = [l for l in out.splitlines() if l.startswith("runtime_stats")]
    return (set(re.findall(r"m1090_([a-z0-9_]+)", "\n".join(rows))),
            out, out + "\n" + err, rows)


def search_filter_tests(server, password, R):
    """The procedure name, schema, text and list filters, and which texts
    count as maintenance (issue #1090)."""
    try:
        for db, collation, procs, maintenance in (
                (SF_DB, "Latin1_General_100_CI_AS", SF_PROCS, True),
                (SF_DB2, "Latin1_General_100_CS_AS",
                 (("dbo.usp1get_x", "other_get1"),), False)):
            out, err = _sqlcmd(server, password,
                               SF_CREATE_SQL.format(db=db, collation=collation))
            errs = find_sql_errors(out + "\n" + err)
            if not errs:
                out, err = _sqlcmd(server, password,
                                   sf_workload(procs, maintenance), database=db)
                errs = find_sql_errors(out + "\n" + err)
            R.check("SearchFilter", "%s is built" % db, not errs, str(errs))
            if errs:
                return
        search_filter_checks(server, password, R)
        search_filter_permission_checks(server, password, R)
    finally:
        _sqlcmd(server, password, MD_PERM_CLEANUP_SQL.format(login=SF_LOGIN))
        for db in (SF_DB, SF_DB2):
            _sqlcmd(server, password, SF_DROP_SQL.format(db=db))


def search_filter_permission_checks(server, password, R):
    """A login without VIEW DEFINITION can't see a procedure, and the message
    about a name that matched nothing says so (issue #1096, item 3)."""
    out, err = _sqlcmd(server, password,
                       MD_PERM_LOGIN_SQL.format(login=SF_LOGIN,
                                                server_permission="VIEW SERVER STATE"))
    errs = find_sql_errors(out + "\n" + err)
    out, err = _sqlcmd(
        server, password,
        MD_PERM_USER_SQL.format(
            login=SF_LOGIN,
            extra="EXECUTE (N'CREATE PROCEDURE dbo.neverrun AS RETURN;');\n"
                  "GRANT VIEW DEFINITION ON dbo.neverrun TO %s;" % SF_LOGIN),
        database=SF_DB)
    errs += find_sql_errors(out + "\n" + err)
    R.check("SearchFilter", "%s created" % SF_LOGIN, not errs, str(errs))
    if errs:
        return

    as_login = "EXECUTE AS LOGIN = N'%s'; " % SF_LOGIN
    hidden = "VIEW DEFINITION in database %s is needed" % SF_DB
    no_entries = "does not appear to have any entries"
    no_match = "No object_ids were found"
    for label, extra, message, noted, before, database in (
            ("a hidden procedure", "@procedure_schema = 's2', @procedure_name = 'other'",
             no_entries, True, as_login, SF_DB),
            ("a hidden schema", "@procedure_schema = 's2'",
             no_match, True, as_login, SF_DB),
            ("a hidden procedure with @get_all_databases",
             "@procedure_schema = 's2', @procedure_name = 'other', "
             "@get_all_databases = 1, @include_databases = '%s'" % SF_DB,
             no_entries, True, as_login, None),
            ("a visible procedure without entries", "@procedure_name = 'neverrun'",
             no_entries, False, as_login, SF_DB),
            ("a visible match without entries", "@procedure_name = 'neverr%'",
             no_entries, False, as_login, SF_DB),
            ("a name that does not exist, with the permission",
             "@procedure_name = 'nothere'", no_entries, False, "", SF_DB),
            ("a pattern without a match, with the permission",
             "@procedure_name = 'nothere%'", no_match, False, "", SF_DB)):
        _, out, combined, rows = sf_run(server, password, ", " + extra,
                                        before=before, database=database)
        R.check("SearchFilter",
                "%s %s VIEW DEFINITION" % (label, "names" if noted else "does not name"),
                message in combined and (hidden in combined) == noted
                and not rows and not find_sql_errors(combined),
                combined[-400:])

    for label, extra, message in (
            ("the schema error", "@procedure_name = 's2.p_same', @procedure_schema = 'dbo'",
             "names the schema s2"),
            ("the pattern message", "@procedure_name = 'p_sam_'",
             "has exactly the name")):
        _, _, combined, _ = sf_run(server, password, ", " + extra, before=as_login)
        line = combined[combined.find(message):]
        R.check("SearchFilter", "%s names VIEW DEFINITION" % label,
                message in combined and hidden in line[:400], combined[-400:])


def search_filter_checks(server, password, R):
    everything = set(m for _, m in SF_PROCS) | {"update", "statman"}

    def expect(name, extra, markers, **kwargs):
        got, out, combined, _ = sf_run(server, password, extra, **kwargs)
        R.check("SearchFilter", name, completed(out) and got == set(markers),
                "got=%s expected=%s errors=%s"
                % (sorted(got), sorted(markers), find_sql_errors(combined)))

    # Maintenance filter
    baseline, out, combined, rows = sf_run(server, password, "")
    R.check("SearchFilter",
            "UPDATE StatisticsDaily and StatManager are not maintenance",
            completed(out) and baseline == everything,
            "got=%s errors=%s" % (sorted(baseline), find_sql_errors(combined)))
    hidden = [w for w in ("priv_cc_selstr", "statman(", "(dummy int)")
              if any(w in l.lower() for l in rows)]
    _, _, _, rows = sf_run(server, password, ", @include_maintenance = 1")
    shown = [w for w in ("priv_cc_selstr", "statman(", "(dummy int)")
             if any(w in l.lower() for l in rows)]
    R.check("SearchFilter",
            "StatMan, the DBCC CHECKCONSTRAINTS query and (Dummy int) are maintenance",
            not hidden and shown == ["priv_cc_selstr", "statman(", "(dummy int)"],
            "hidden but seen=%s seen with @include_maintenance=%s" % (hidden, shown))

    # Procedure names
    for label, value, markers in (
            ("an existing name with _ brings only itself", "usp_get_x", ["get_x"]),
            ("a pattern with only _ is a LIKE pattern", "p_sam_", ["same", "sam1"]),
            ("a pattern with [_] is a LIKE pattern", "p[_]same", ["same"]),
            ("a bracketed name is found", "[p_same]", ["same"]),
            ("a name with a dot is found", "my.proc", ["dotted"]),
            ("schema.name is split", "s2.p_same", ["s2_same"])):
        expect(label, ", @procedure_name = '%s'" % value, markers)
    expect("the same schema twice is fine, by the database's collation",
           ", @procedure_name = '[s2].[p_same]', @procedure_schema = 'S2'", ["s2_same"])
    got, out, combined, _ = sf_run(
        server, password, ", @procedure_name = 's2.p_same', @procedure_schema = 'dbo'")
    R.check("SearchFilter", "two different schemas are an error that names both",
            "@procedure_schema is dbo" in combined
            and "names the schema s2" in combined and not got,
            combined[-300:])
    expect("a three-part name brings its database",
           ", @procedure_name = '%s.s2.p_same', @procedure_schema = 's2'" % SF_DB,
           ["s2_same"], database=None)
    expect("a name with two dots is found in the current database",
           ", @procedure_name = 'v.1.x'", ["two_dots"], database=None, home=SF_DB)
    both = ", @get_all_databases = 1, @include_databases = '%s,%s'" % (SF_DB, SF_DB2)
    expect("with @get_all_databases a name with only _ is a plain name",
           both + ", @procedure_name = 'usp_get_x'", ["get_x"], database=None)
    expect("with @get_all_databases a name with % is a pattern",
           both + ", @procedure_name = 'usp%get_x'",
           ["get_x", "get1", "other_get1"], database=None)

    # A name with a dot, and a schema
    for label, value in (("a dotted name", "my.proc"),
                         ("a dotted name with %", "%my.proc%")):
        got, _, combined, _ = sf_run(
            server, password,
            both + ", @procedure_schema = 'dbo', @procedure_name = '%s'" % value,
            database=None)
        R.check("SearchFilter",
                "with @get_all_databases %s in one database is not an error" % label,
                got == {"dotted"} and not find_sql_errors(combined),
                "got=%s errors=%s" % (sorted(got), find_sql_errors(combined)))
    for value in ("%my.proc%", "my.pr%"):
        expect("%s is found in the given schema" % value,
               ", @procedure_schema = 'dbo', @procedure_name = '%s'" % value,
               ["dotted"])

    # Saying that a name is searched for as a pattern
    for label, extra, said in (
            ("a name with _ that no object has", "@procedure_name = 'p_sam_'", True),
            ("an existing name with _", "@procedure_name = 'usp_get_x'", False),
            ("a name with %", "@procedure_name = 'p_sam%'", False),
            ("@get_all_databases", "@procedure_name = 'p[_]same', @get_all_databases = 1, "
             "@include_databases = '%s'" % SF_DB, False)):
        _, _, combined, _ = sf_run(server, password, ", " + extra,
                                   database=None if said is False and "get_all" in extra
                                   else SF_DB)
        R.check("SearchFilter",
                "%s: the pattern message is %s" % (label, "shown" if said else "not shown"),
                combined.count("has exactly the name") == int(said)
                and not find_sql_errors(combined), combined[-300:])

    # A schema alone
    expect("@procedure_schema alone means all procedures of the schema",
           ", @procedure_schema = 's2'", ["s2_same", "s2_other"])
    got, out, combined, _ = sf_run(server, password,
                                   ", @procedure_schema = 'no_such'")
    R.check("SearchFilter", "a schema without procedures gives the no match message",
            "No object_ids were found for % in schema no_such" in combined and not got,
            "got=%s" % sorted(got))

    # Blank filters
    expect("a blank @query_text_search_not is not set",
           ", @query_text_search_not = N''", everything)
    blank_list = ("DECLARE @l nvarchar(4000) = N' ,' + NCHAR(9) + NCHAR(13) "
                  "+ NCHAR(10) + N', '; ")
    lists = "".join(
        ", @%s_%s = @l" % (kind, what)
        for kind in ("include", "ignore")
        for what in ("plan_ids", "query_ids", "query_hashes", "plan_hashes",
                     "sql_handles"))
    expect("lists of only commas and white space are not set",
           lists, everything, before=blank_list)
    _, out, _, _ = sf_run(server, password, ", @find_high_impact = 1")
    wanted = set(re.findall(r"m1090_([a-z0-9_]+)", out))
    _, out, combined, _ = sf_run(
        server, password, ", @find_high_impact = 1, @include_query_hashes = @l",
        before=blank_list)
    got = set(re.findall(r"m1090_([a-z0-9_]+)", out))
    R.check("SearchFilter", "@find_high_impact ignores a list of only commas",
            wanted and got == wanted,
            "got=%s expected=%s errors=%s"
            % (sorted(got), sorted(wanted), find_sql_errors(combined)))

    # LIKE takes 4,000 characters
    for label, text, length, extra in (
            ("2,000 brackets are too long once escaped",
             "REPLICATE(N'[', 2000)", 4002, "@query_text_search = @s, @escape_brackets = 1"),
            ("2,000 brackets to exclude are too long once escaped",
             "REPLICATE(N'[', 2000)", 4002, "@query_text_search_not = @s, @escape_brackets = 1"),
            ("3,999 characters are too long with their wildcards",
             "REPLICATE(N'a', 3999)", 4001, "@query_text_search = @s"),
            ("4,000 characters to exclude are too long with their wildcards",
             "REPLICATE(N'a', 4000)", 4002, "@query_text_search_not = @s")):
        _, out, combined, _ = sf_run(server, password, ", " + extra,
                                     before="DECLARE @s nvarchar(4000) = %s; " % text)
        R.check("SearchFilter", label,
                "Level 11" in combined and "%d characters" % length in combined
                and "4000" in combined and "shorter piece" in combined,
                combined[-300:])
    expect("3,998 characters are searched for", ", @query_text_search_not = @s",
           everything, before="DECLARE @s nvarchar(4000) = REPLICATE(N'a', 3998); ")


PS_SUMMARY_MARKER = "multi_shape_query_hashes"

HI_SUMMARY_MARKER = "workload_profile"


def hash_totals_tests(server, password, R):
    """@include_query_hash_totals adds *_by_query_hash columns whose totals
    are scoped to the requested date window (they used to sum all of Query
    Store history, which sat next to window-scoped columns in the same row)."""
    out, combined = run_qs(server, password, ", @include_query_hash_totals = 1")
    errs = find_sql_errors(combined)
    R.check("HashTotals", "@include_query_hash_totals executes cleanly",
            not errs and completed(out), str(errs[:2]))
    R.check("HashTotals", "by_query_hash columns are in the output",
            "count_executions_by_query_hash" in out
            and "total_cpu_time_ms_by_query_hash" in out,
            "by_query_hash columns missing")

    # Window scoping: a window that predates the fixture workload returns no
    # rows at all, so the totals cannot be sourcing outside the window.
    out, combined = run_qs(server, password,
                           ", @include_query_hash_totals = 1, "
                           "@start_date = '2001-01-01', @end_date = '2001-01-02'")
    errs = find_sql_errors(combined)
    R.check("HashTotals",
            "empty window with hash totals completes cleanly",
            not errs, str(errs[:2]))
    R.check("HashTotals", "empty window returns no detail rows",
            ps_detail_rows(out) == 0, "got %d rows" % ps_detail_rows(out))


def hi_detail_rows(stdout):
    """Detail rows from @find_high_impact output: one per query_hash, each
    beginning with the analyzed database name."""
    return sum(1 for line in stdout.splitlines()
               if line.startswith(TEST_DB + "\t"))


def high_impact_tests(server, password, R):
    """@find_high_impact is the other takeover mode: a workload concentration
    summary plus one row per query_hash, top-N per resource dimension. These
    are its first assertions: clean execution, output shape (including the
    absolute total_* columns), the query-hash include/ignore lists filtering
    before the top-N picks, and the zero-value spills diagnostic staying
    quiet."""
    out, combined = run_qs(server, password, ", @find_high_impact = 1")
    errs = find_sql_errors(combined)
    R.check("HighImpact", "default run executes cleanly", not errs, str(errs[:2]))
    R.check("HighImpact", "default run returns the summary result set",
            HI_SUMMARY_MARKER in out, "summary header missing")
    R.check("HighImpact", "default run returns detail rows",
            hi_detail_rows(out) > 0, "no hashes surfaced from the workload")
    R.check("HighImpact", "absolute total columns are in the output",
            "total_cpu_ms" in out and "total_duration_ms" in out,
            "total_* columns missing")
    R.check("HighImpact", "spills diagnostic does not fire at 0.0 MB/exec",
            "(0.0 MB/exec)" not in out, "zero-value spills diagnostic fired")

    # Query-hash include/ignore: extract a surfaced hash (first 0x token in a
    # detail row is query_hash) and prove both directions on the hash VALUE.
    line = next((l for l in out.splitlines()
                 if l.startswith(TEST_DB + "\t") and "0x" in l), "")
    hashes = re.findall(r"0x[0-9A-Fa-f]{16}", line)
    R.check("HighImpact", "a surfaced hash is extractable",
            len(hashes) >= 1, "no hash token found in detail rows")
    if hashes:
        query_hash = hashes[0]
        out, combined = run_qs(server, password,
                               ", @find_high_impact = 1, "
                               "@ignore_query_hashes = '%s'" % query_hash)
        errs = find_sql_errors(combined)
        R.check("HighImpact", "@ignore_query_hashes executes cleanly",
                not errs and HI_SUMMARY_MARKER in out, str(errs[:2]))
        R.check("HighImpact", "@ignore_query_hashes removes the ignored hash",
                not any(query_hash in l for l in out.splitlines()
                        if l.startswith(TEST_DB + "\t")),
                "ignored query_hash still present in detail rows")
        out, combined = run_qs(server, password,
                               ", @find_high_impact = 1, "
                               "@include_query_hashes = '%s'" % query_hash)
        detail = [l for l in out.splitlines() if l.startswith(TEST_DB + "\t")]
        R.check("HighImpact", "@include_query_hashes keeps only the included hash",
                len(detail) >= 1 and all(query_hash in l for l in detail),
                "got %d detail rows, not all matching the included hash"
                % len(detail))
    out, combined = run_qs(server, password,
                           ", @find_high_impact = 1, "
                           "@include_query_hashes = '0xDEADBEEFDEADBEEF'")
    R.check("HighImpact",
            "@include_query_hashes nobody has: summary still returned "
            "(positive control for the absence below)",
            HI_SUMMARY_MARKER in out, "summary header missing")
    R.check("HighImpact", "@include_query_hashes nobody has returns no hashes",
            hi_detail_rows(out) == 0, "got %d rows" % hi_detail_rows(out))


HF_DB = "fix_dd_1093_score"
HF_WORK_DB = "fix_dd_1093_work"
HF_FLAT_DB = "fix_dd_1093_flat"

HF_CREATE_SQL = """
SET NOCOUNT ON;
IF DB_ID(N'{db}') IS NOT NULL
BEGIN
    ALTER DATABASE {db} SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE {db};
END;
CREATE DATABASE {db};
ALTER DATABASE {db} SET RECOVERY SIMPLE;
"""

HF_QS_SQL = """
ALTER DATABASE CURRENT SET QUERY_STORE = ON
    (OPERATION_MODE = READ_WRITE, INTERVAL_LENGTH_MINUTES = 60,
     QUERY_CAPTURE_MODE = ALL);
"""

HF_SCORE_TABLES_SQL = """
SET NOCOUNT ON;
CREATE TABLE dbo.n (i integer NOT NULL PRIMARY KEY CLUSTERED);
INSERT dbo.n (i)
SELECT TOP (3000) ROW_NUMBER() OVER (ORDER BY (SELECT NULL))
FROM sys.all_columns AS a CROSS JOIN sys.all_columns AS b;
CREATE TABLE dbo.p (id integer IDENTITY PRIMARY KEY, a integer NOT NULL, b integer NOT NULL, recompile_count integer NOT NULL);
INSERT dbo.p (a, b, recompile_count) SELECT n.i % 100, n.i % 100, 0 FROM dbo.n AS n;
CREATE TABLE dbo.lock_t (id integer NOT NULL PRIMARY KEY, v integer NOT NULL);
INSERT dbo.lock_t (id, v) VALUES (1, 0);
"""

HF_WORK_TABLES_SQL = """
SET NOCOUNT ON;
CREATE TABLE dbo.n (i integer NOT NULL PRIMARY KEY CLUSTERED);
INSERT dbo.n (i)
SELECT TOP (2000) ROW_NUMBER() OVER (ORDER BY (SELECT NULL))
FROM sys.all_columns AS a CROSS JOIN sys.all_columns AS b;
CREATE TABLE dbo.src (id integer NOT NULL PRIMARY KEY, filler char(8000) NOT NULL, IsDeleted bit NOT NULL, [update] bit NOT NULL);
INSERT dbo.src (id, filler, IsDeleted, [update]) SELECT n.i, 'x', 0, 0 FROM dbo.n AS n WHERE n.i <= 1200;
CREATE TABLE dbo.sink (c bigint NOT NULL);
CREATE TABLE dbo.big (id integer NOT NULL PRIMARY KEY, filler char(8000) NOT NULL);
INSERT dbo.big (id, filler) SELECT n.i * 16 + v.k, 'x' FROM dbo.n AS n CROSS JOIN (VALUES (0), (1), (2), (3), (4), (5), (6), (7), (8), (9), (10), (11), (12), (13), (14), (15)) AS v (k);
CREATE TABLE dbo.lock_t (id integer NOT NULL PRIMARY KEY, v integer NOT NULL);
INSERT dbo.lock_t (id, v) VALUES (1, 0);
CREATE TABLE dbo.skew (id integer IDENTITY PRIMARY KEY, grp integer NOT NULL, filler char(100) NOT NULL);
INSERT dbo.skew (grp, filler) SELECT TOP (100000) 1, 'x' FROM sys.all_columns AS a CROSS JOIN sys.all_columns AS b;
INSERT dbo.skew (grp, filler) SELECT n.i, 'x' FROM dbo.n AS n WHERE n.i BETWEEN 2 AND 1000;
CREATE INDEX grp ON dbo.skew (grp);
CHECKPOINT;
"""

# It has to use more than 1,000 ms of CPU on a fast machine too.
HF_HEAVY_SQL = ("select heavy_1093 = sum(convert(bigint, (a.i + b.i) % r.k)) from dbo.n as a join dbo.n as b on b.i <= a.i "
                "cross join (values (1), (2), (3), (5), (7), (11), (13)) as r (k) option (maxdop 1, loop join, force order);")

# 45 equal queries and one single-row INSERT, which has all of the writes
HF_FLAT_TABLES_SQL = """
SET NOCOUNT ON;
DECLARE @i integer = 1, @sql nvarchar(max) = N'';
WHILE @i <= 45
BEGIN
    SET @sql += N'SELECT TOP (2000) i = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) INTO dbo.f' +
        CONVERT(nvarchar(10), @i) + N' FROM sys.all_columns AS a CROSS JOIN sys.all_columns AS b;';
    SET @i += 1;
END;
EXECUTE (@sql);
CREATE TABLE dbo.one_1093 (i integer NOT NULL);
"""

HF_FLAT_SQL = ["select flat_1093 = count_big(*) from dbo.f%d;" % k for k in range(1, 46)] + [
    "insert dbo.one_1093 (i) values (1);"]


def hf_score_workload():
    """One query with most of the CPU that runs once and returns one row, small
    queries that run more often and return more rows, 31 texts with one plan
    shape and one query with two plan shapes.
    The index is created while Query Store is read only, so it is not captured."""
    small = "".join(
        "select top (2) small_1093_%d = n.i from dbo.n as n where n.i > %d order by n.i desc "
        "option (min_grant_percent = 0.2);\n" % (k, k) for k in range(6))
    texts = "".join(
        "select inst_1093 = count_big(*) from dbo.p as p join dbo.n as n on n.i = p.id where p.b = %d;\n" % k
        for k in range(1, 32))
    shapes = ("select recomp_1093 = count_big(*) from dbo.p as p join dbo.n as n on n.i = p.id "
              "where p.a = 7 and p.recompile_count = 0;")
    return [
        HF_HEAVY_SQL,
        small * 42 + small.split("\n")[0] * 4,
        texts,
        shapes * 4,
        "alter database current set query_store (operation_mode = read_only);",
        "create index pa on dbo.p (a) include (recompile_count);",
        "alter database current set query_store (operation_mode = read_write);",
        shapes * 3,
    ]


HF_SPILL_SQL = (
    "select spill_1093 = max(x.rn), d = max(x.d) from (select rn = row_number() over "
    "(order by s.filler, v.k, s.id), d = convert(integer, s.IsDeleted) + convert(integer, s.[update]) "
    "from dbo.src as s cross join (values (1), (2), (3), (4), (5), (6), (7), (8), (9), (10), (11), (12), "
    "(13), (14), (15), (16)) as v (k)) as x option (maxdop 1, max_grant_percent = 3);")

HF_DML_SPILL_SQL = (
    "insert dbo.sink (c) select dml_1093 = max(x.rn) from (select rn = row_number() over (order by s.filler, v.k, s.id) "
    "from dbo.src as s cross join (values (1), (2), (3), (4)) as v (k)) as x "
    "option (maxdop 1, max_grant_percent = 0.5);")

HF_ONE_ROW = ("execute sys.sp_executesql N'select rows_1093 = n.i from dbo.n as n where n.i = @x;', "
              "N'@x integer', @x = ")

# 49 executions that return one row in all
HF_ONE_ROW_SQL = [
    "declare @i integer = 0; while @i < 48 begin %s-1; set @i += 1; end;" % HF_ONE_ROW,
    HF_ONE_ROW + "1;",
]

HF_ROWS_SQL = [
    # CPU does not change: the count is the same work for any @x
    "create or alter procedure dbo.hf_flat_cpu @x integer as select flat_1093 = t.i from "
    "(select c = count_big(*) from dbo.n as a cross join dbo.n as b) as c cross apply "
    "(select top (@x) n.i from dbo.n as n where c.c > 0 order by n.i) as t option (maxdop 1);",
    # CPU follows the rows
    "create or alter procedure dbo.hf_row_cpu @x integer as select driven_1093 = a.i from dbo.n as a "
    "cross join (select top (200) n.i from dbo.n as n order by n.i) as b where a.i <= @x option (maxdop 1);",
    # CPU follows the rows, and is under 10 ms
    "create or alter procedure dbo.hf_tiny_cpu @x integer as select tiny_1093 = n.i from dbo.n as n "
    "cross join (values (1), (2), (3), (4)) as r (k) where n.i <= @x option (maxdop 1);",
    "create or alter procedure dbo.hf_psp @g integer as select psp_1093 = count_big(*), "
    "f = max(s.filler) from dbo.skew as s where s.grp = @g;",
]


def hf_batches(server, password, db, batches):
    errs = []
    for sql in batches:
        out, err = _sqlcmd(server, password, sql, database=db)
        errs += find_sql_errors(out + "\n" + err)
    return errs


# Keeps only this group's queries, then stops Query Store. A monitoring tool
# can query every database on a server, and its text has line breaks, which
# the tab delimited parser cannot read. Its text can hold the database name,
# which has 1093 in it. The text of a plan variant (PLAN PER VALUE) also has
# the database name, and has to stay.
HF_FREEZE_SQL = [
    "execute sys.sp_query_store_flush_db;",
    "alter database current set query_store (query_capture_mode = none);",
    "declare @s nvarchar(max) = N''; select @s += N'execute sys.sp_query_store_remove_query ' + "
    "convert(nvarchar(20), q.query_id) + N';' from sys.query_store_query as q join sys.query_store_query_text as qt "
    "on qt.query_text_id = q.query_text_id where qt.query_sql_text not like N'%1093%' "
    "or (qt.query_sql_text like N'%' + db_name() + N'%' and qt.query_sql_text not like N'%PLAN PER VALUE%'); "
    "execute (@s);",
    "alter database current set query_store (operation_mode = read_only);",
]


def hf_blocked_workload(server, password, database, select, fast_runs, seconds=4):
    """A cheap query that runs, and then runs once more while blocked."""
    errs = hf_batches(server, password, database,
                      ["set nocount on; declare @i integer = 0; while @i < %d begin %s set @i += 1; end;"
                       % (fast_runs, select)])
    blocker = subprocess.Popen(
        _sqlcmd_prefix() + [
            "-S", server, "-U", "sa", "-P", password, "-d", database, "-Q",
            "set nocount on; begin transaction; update l_1093 set v = v + 1 from dbo.lock_t as l_1093; "
            "waitfor delay '00:00:%02d'; commit;" % seconds],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    time.sleep(1)
    errs += hf_batches(server, password, database, [select])
    blocker.wait(timeout=60)
    return errs


def high_impact_fix_tests(server, password, R):
    """Issue 1093: who @find_high_impact shows and what its diagnostics say,
    and the signals of @find_parameter_sensitive."""
    G = "HighImpactFixes"

    def diagnostics(rows, marker, column="diagnostics"):
        return [r[column] for r in rows if marker in r["query_sql_text"]]

    try:
        version = sm_query(server, password, "master",
                           "SELECT CONVERT(integer, SERVERPROPERTY('ProductMajorVersion'));")
        version = int(version[0][0])
        errs = []
        for db, tables in ((HF_DB, HF_SCORE_TABLES_SQL), (HF_WORK_DB, HF_WORK_TABLES_SQL)):
            errs += hf_batches(server, password, "master", [HF_CREATE_SQL.format(db=db)])
            errs += hf_batches(server, password, db, [tables, HF_QS_SQL])
            errs += qs_warm_up(server, password, db)
        errs += hf_batches(server, password, HF_DB, hf_score_workload())
        # A query that waits longer than the heavy query runs, so the heavy
        # query is not first for duration.
        errs += hf_blocked_workload(
            server, password, HF_DB,
            "select waits_1093 = l.v from dbo.lock_t as l where l.id = 1;", 3, seconds=15)
        errs += hf_batches(server, password, HF_DB, HF_FREEZE_SQL)
        R.check(G, "score workload runs", not errs, str(errs[:2]))

        out, combined = sm_run(server, password, HF_DB, ", @find_high_impact = 1")
        errs = find_sql_errors(combined)
        rows = sm_table(out, "impact_score")
        summary = sm_table(out, "workload_profile")
        R.check(G, "high impact runs cleanly",
                not errs and bool(rows) and len(summary) == 1, str(errs[:2]))
        if not (rows and summary):
            return
        summary = summary[0]

        heavy = [r for r in rows if "heavy_1093" in r["query_sql_text"]]
        R.check(G, "a query with 10% or more of all CPU is shown with a score under 0.50",
                len(heavy) == 1 and float(heavy[0]["cpu_share"]) >= 10
                and float(heavy[0]["total_cpu_ms"]) >= 1000
                and float(heavy[0]["impact_score"]) < 0.50,
                str([(r["cpu_share"], r["total_cpu_ms"], r["impact_score"]) for r in heavy]
                    or "not shown; Query Store has (executions, cpu ms): %s" % sm_query(
                        server, password, HF_DB,
                        "SELECT qsrs.count_executions, qsrs.avg_cpu_time / 1000.0 FROM sys.query_store_runtime_stats AS qsrs "
                        "JOIN sys.query_store_plan AS qsp ON qsp.plan_id = qsrs.plan_id "
                        "JOIN sys.query_store_query AS qsq ON qsq.query_id = qsp.query_id "
                        "JOIN sys.query_store_query_text AS qsqt ON qsqt.query_text_id = qsq.query_text_id "
                        "WHERE qsqt.query_sql_text LIKE N'select heavy[_]1093%';")))

        found = diagnostics(rows, "inst_1093")
        R.check(G, "31 texts with one plan shape are not plan instability",
                len(found) == 1 and "plan instability" not in found[0], str(found))
        found = diagnostics(rows, "recomp_1093")
        R.check(G, "two plan shapes are plan instability, and a column named recompile_count "
                   "is not the word RECOMPILE",
                len(found) == 1 and "plan instability (2 plans)" in found[0], str(found))

        # The summary: the unrounded numbers added up, rounded once.
        totals = sm_query(
            server, password, HF_DB,
            "SELECT SUM(qsrs.count_executions), "
            "SUM(qsrs.avg_cpu_time / 1000.0 * qsrs.count_executions) "
            "FROM sys.query_store_runtime_stats AS qsrs;")
        executions, cpu = float(totals[0][0]), float(totals[0][1])
        for name, column, total in (("executions", "total_executions", executions),
                                    ("cpu", "total_cpu_ms", cpu)):
            want = 100.0 * sum(float(r[column]) for r in rows) / total
            got = float(summary["top_n_%s_pct" % name])
            R.check(G, "top_n_%s_pct is the share of the rows shown, rounded once" % name,
                    abs(got - want) <= 0.0501 and got <= 100.0,
                    "summary=%s want=%.4f" % (got, want))

        # The heavy query passes the minimum of 1,000 ms, so the verdict still counts it.
        R.check(G, "a store with one heavy query is Concentrated",
                heavy and float(heavy[0]["total_cpu_ms"]) >= 1000
                and summary["workload_profile"] == "Concentrated",
                str((heavy[0]["total_cpu_ms"] if heavy else None, summary["workload_profile"])))

        if heavy:
            out, combined = sm_run(server, password, HF_DB,
                                   ", @find_high_impact = 1, @ignore_query_hashes = '%s'"
                                   % heavy[0]["query_hash"])
            s = sm_table(out, "workload_profile")
            text = s[0]["recommendation"] if s else ""
            R.check(G, "with an ignore list the summary says what it is based on",
                    "based only on the rows shown" in text
                    and "No dominant queries." not in text, text)

        # Work hours, around the hour in which the heavy query ran.
        hour = sm_query(
            server, password, HF_DB,
            "SELECT TOP (1) DATEPART(HOUR, SWITCHOFFSET(qsrsi.start_time, "
            "DATENAME(TZOFFSET, SYSDATETIMEOFFSET()))), DATEDIFF(DAY, 0, CONVERT(datetime, "
            "SWITCHOFFSET(qsrsi.start_time, DATENAME(TZOFFSET, SYSDATETIMEOFFSET())))) % 7 "
            "FROM sys.query_store_runtime_stats_interval AS qsrsi "
            "ORDER BY qsrsi.start_time;")
        hour, weekday = int(hour[0][0]), int(hour[0][1])
        in_hours = "Weekend" if weekday >= 5 else "Business"

        def window(parameters):
            out, combined = sm_run(server, password, HF_DB,
                                   ", @find_high_impact = 1" + parameters)
            found = diagnostics(sm_table(out, "impact_score"), "heavy_1093", "primary_window")
            return found[0] if found else ""

        for label, parameters in (
                ("equal work hours mean all day",
                 ", @work_start = '%02d:00', @work_end = '%02d:00'" % ((hour + 3) % 24, (hour + 3) % 24)),
                ("a NULL @work_end is 8 hours after @work_start",
                 ", @work_start = '%02d:00', @work_end = NULL" % ((hour - 1) % 24)),
                ("a NULL @work_start is 8 hours before @work_end",
                 ", @work_start = NULL, @work_end = '%02d:00'" % ((hour + 2) % 24))):
            got = window(parameters)
            R.check(G, label, got.startswith(in_hours), "got %r" % got)
        got, want = window(", @work_start = NULL, @work_end = NULL"), window("")
        R.check(G, "two NULL work hours are 09:00 to 17:00", got == want and got != "",
                "got %r want %r" % (got, want))

        out, combined = sm_run(server, password, HF_DB,
                               ", @find_high_impact = 1, @work_start = '00:00', @work_end = '00:00', "
                               "@primary_window = '%s'" % in_hours.lower())
        s = sm_table(out, "workload_profile")
        text = s[0]["recommendation"] if s else ""
        R.check(G, "a @primary_window that removes no row is not named in the summary",
                text != "" and "based only on the rows shown" not in text, text)

        # A flat store: the INSERT has 100% of the writes, but only a few KB.
        errs = hf_batches(server, password, "master", [HF_CREATE_SQL.format(db=HF_FLAT_DB)])
        errs += hf_batches(server, password, HF_FLAT_DB, [HF_FLAT_TABLES_SQL, HF_QS_SQL])
        errs += qs_warm_up(server, password, HF_FLAT_DB)
        errs += hf_batches(server, password, HF_FLAT_DB, HF_FLAT_SQL + HF_FREEZE_SQL)
        out, combined = sm_run(server, password, HF_FLAT_DB, ", @find_high_impact = 1")
        errs += find_sql_errors(combined)
        s = sm_table(out, "workload_profile")
        found = diagnostics(sm_table(out, "impact_score"), "one_1093", "impact_score")
        R.check(G, "a small INSERT with all of the writes is only shown for its score, and the store is Flat",
                not errs and len(s) == 1 and s[0]["workload_profile"] in ("Flat", "No results")
                and all(float(score) >= 0.5 for score in found),
                str((errs[:2], s[0]["workload_profile"] if s else "", found)))

        # Spills, scans, waits, row counts and variants.
        errs = hf_batches(server, password, HF_WORK_DB, HF_ROWS_SQL)
        errs += hf_batches(server, password, HF_WORK_DB, [
            HF_SPILL_SQL, HF_DML_SPILL_SQL] + HF_ONE_ROW_SQL + [
            "execute dbo.hf_flat_cpu @x = 1; execute dbo.hf_flat_cpu @x = 2000;",
            "execute dbo.hf_row_cpu @x = 1; execute dbo.hf_row_cpu @x = 1000;",
            "execute dbo.hf_tiny_cpu @x = 1; execute dbo.hf_tiny_cpu @x = 2000;",
            "execute dbo.hf_psp @g = 1; execute dbo.hf_psp @g = 5; execute dbo.hf_psp @g = 1; execute dbo.hf_psp @g = 5;",
        ])
        errs += hf_blocked_workload(
            server, password, HF_WORK_DB,
            "select blocked_1093 = l.v from dbo.lock_t as l where l.id = 1;", 30)
        # Offline and online empties the cache of this database only. Query
        # Store can lose what runs right after it, so wait until it records.
        errs += hf_batches(server, password, "master", [
            "ALTER DATABASE {db} SET OFFLINE WITH ROLLBACK IMMEDIATE; ALTER DATABASE {db} SET ONLINE;".format(
                db=HF_WORK_DB)])
        errs += qs_warm_up(server, password, HF_WORK_DB)
        errs += hf_batches(server, password, HF_WORK_DB, [
            "select scan_1093 = count_big(*) from dbo.big as b where b.filler like '%q%' option (maxdop 1);"]
            )
        errs += hf_batches(server, password, "master", [
            "ALTER DATABASE {db} SET OFFLINE WITH ROLLBACK IMMEDIATE; ALTER DATABASE {db} SET ONLINE;".format(
                db=HF_WORK_DB)])
        errs += qs_warm_up(server, password, HF_WORK_DB)
        errs += hf_batches(server, password, HF_WORK_DB, [
            "select id_1093 = b.id, b.filler into #into_1093 from dbo.big as b option (maxdop 1);"]
            + HF_FREEZE_SQL)
        R.check(G, "work workload runs", not errs, str(errs[:2]))

        out, combined = sm_run(server, password, HF_WORK_DB,
                               ", @find_high_impact = 1, @top = 100")
        errs = find_sql_errors(combined)
        rows = sm_table(out, "impact_score")
        R.check(G, "high impact runs cleanly on the work database",
                not errs and bool(rows), str(errs[:2]))

        if version >= 14:
            found = diagnostics(rows, "spill_1093")
            R.check(G, "a sort that spills to tempdb is spills/spools, and IsDeleted and "
                       "[update] are not DML words",
                    len(found) == 1 and "spills/spools" in found[0], str(found))
            R.check(G, "the reads of spilled data are not scan heavy",
                    len(found) == 1 and "scan heavy" not in found[0], str(found))
        found = diagnostics(rows, "rows_1093", "total_rows")
        R.check(G, "49 executions that return 1 row in all show total_rows 1",
                found == ["1"], str(found))
        found = diagnostics(rows, "insert dbo.sink")
        R.check(G, "an INSERT that spills is not spills/spools",
                len(found) == 1 and "spills/spools" not in found[0], str(found))
        found = diagnostics(rows, "scan_1093")
        R.check(G, "a cold scan of more than 50 MB is scan heavy (positive control)",
                len(found) == 1 and "scan heavy" in found[0], str(found))
        found = diagnostics(rows, "#into_1093")
        R.check(G, "a cold scan that fills a #temp table is scan heavy",
                len(found) == 1 and "scan heavy" in found[0], str(found))
        found = diagnostics(rows, "blocked_1093")
        R.check(G, "high impact: a cheap query that was blocked has intermittent waits, cpu flat",
                len(found) == 1 and "intermittent waits" in found[0] and "cpu flat" in found[0],
                str(found))

        out, combined = sm_run(server, password, HF_WORK_DB,
                               ", @find_parameter_sensitive = 1, @execution_count = 1, "
                               "@duration_ms = 0, @top = 100")
        errs = find_sql_errors(combined)
        rows = sm_table(out, "volatility_score")
        R.check(G, "parameter sensitive runs cleanly", not errs and bool(rows), str(errs[:2]))
        found = diagnostics(rows, "blocked_1093", "signals")
        R.check(G, "parameter sensitive: a cheap query that was blocked has intermittent waits, cpu flat",
                any("intermittent waits" in f and "cpu flat" in f for f in found), str(found))
        found = diagnostics(rows, "flat_1093", "signals")
        R.check(G, "rows that swing with flat CPU are not row driven",
                len(found) == 1 and "row driven" not in found[0], str(found))
        found = diagnostics(rows, "driven_1093", "signals")
        R.check(G, "rows and CPU that swing together are row driven (positive control)",
                len(found) == 1 and "row driven" in found[0], str(found))
        found = diagnostics(rows, "tiny_1093", "signals")
        R.check(G, "rows and CPU that swing under 10 ms of CPU are not row driven",
                len(found) == 1 and "row driven" not in found[0], str(found))
        if version >= 16:
            found = [r["object_name"] for r in rows
                     if "psp_1093" in r["query_sql_text"] and "PLAN PER VALUE" in r["query_sql_text"]]
            R.check(G, "a parameter sensitive plan variant shows the procedure of its parent",
                    bool(found) and all("hf_psp" in f for f in found), str(found))
    finally:
        for db in (HF_DB, HF_WORK_DB, HF_FLAT_DB):
            _sqlcmd(server, password, CLEANUP_SQL.replace(TEST_DB, db))


def ps_detail_rows(stdout):
    """Detail rows from @find_parameter_sensitive output: one per plan shape,
    each beginning with the analyzed database name."""
    return sum(1 for line in stdout.splitlines()
               if line.startswith(TEST_DB + "\t"))


def parameter_sensitive_tests(server, password, R):
    """@find_parameter_sensitive is a takeover mode like @find_high_impact: it
    returns its own result sets (a summary plus one row per plan shape) and
    never reaches the footer, so completion is proven by the summary result
    set's header instead of DONE_MARKER. The fixture's qs_sniff_proc gives it
    a real conviction to make: one plan shape whose cpu swings four orders of
    magnitude while rows stay flat."""
    out, combined = run_qs(server, password, ", @find_parameter_sensitive = 1")
    errs = find_sql_errors(combined)
    R.check("ParamSensitive", "default run executes cleanly", not errs, str(errs[:2]))
    R.check("ParamSensitive", "default run returns the summary result set",
            PS_SUMMARY_MARKER in out, "summary header missing")
    R.check("ParamSensitive", "default run returns detail rows",
            ps_detail_rows(out) > 0, "no shapes surfaced from the skewed workload")
    R.check("ParamSensitive", "the sniffed procedure is surfaced",
            "qs_sniff_proc" in out, "qs_sniff_proc missing from output")
    R.check("ParamSensitive", "the parameter sensitive signal fires",
            "parameter sensitive (cpu" in out, "signals column missing the verdict")

    # Each of these picks a different volatility column to rank by; the wait
    # sort falls back to cpu. 'tempdb' additionally exercises the 2017+ branch.
    for so in ("duration", "memory", "rows", "tempdb", "physical reads",
               "cpu waits"):
        out, combined = run_qs(server, password,
                               ", @find_parameter_sensitive = 1, "
                               "@sort_order = '%s'" % _esc(so))
        errs = find_sql_errors(combined)
        R.check("ParamSensitive", "@sort_order = '%s' executes cleanly" % so,
                not errs and PS_SUMMARY_MARKER in out, str(errs[:2]))

    for expert in (0, 1):
        for fmt in (0, 1):
            extra = (", @find_parameter_sensitive = 1, @expert_mode = %d, "
                     "@format_output = %d" % (expert, fmt))
            out, combined = run_qs(server, password, extra)
            errs = find_sql_errors(combined)
            R.check("ParamSensitive",
                    "expert_mode=%d format_output=%d executes cleanly"
                    % (expert, fmt),
                    not errs and PS_SUMMARY_MARKER in out, str(errs[:2]))

    out, combined = run_qs(server, password,
                           ", @find_parameter_sensitive = 1, @top = 1")
    R.check("ParamSensitive", "@top = 1 returns exactly one shape",
            ps_detail_rows(out) == 1, "got %d rows" % ps_detail_rows(out))

    out, combined = run_qs(server, password,
                           ", @find_parameter_sensitive = 1, "
                           "@execution_count = 1000000")
    R.check("ParamSensitive",
            "@execution_count impossibly high: summary still returned "
            "(positive control for the absence below)",
            PS_SUMMARY_MARKER in out, "summary header missing")
    R.check("ParamSensitive", "@execution_count impossibly high returns no shapes",
            ps_detail_rows(out) == 0, "got %d rows" % ps_detail_rows(out))

    # The hash-based include/ignore lists are honored in this mode: shapes are
    # keyed by (query_hash, query_plan_hash), so the lists filter shapes
    # directly, before the top-N cut. Extract the sniffed shape's query_hash
    # from a default run's detail row (the first two 0x tokens in a detail row
    # are query_hash and query_plan_hash), then prove both directions on the
    # hash VALUE in detail rows -- object names can also appear in other
    # shapes' query text, hash values cannot.
    out, combined = run_qs(server, password, ", @find_parameter_sensitive = 1")
    sniff_line = next((line for line in out.splitlines()
                       if line.startswith(TEST_DB + "\t")
                       and "qs_sniff_proc" in line), "")
    hashes = re.findall(r"0x[0-9A-Fa-f]{16}", sniff_line)
    R.check("ParamSensitive", "sniffed shape's hashes are extractable",
            len(hashes) >= 2, "found %d hash tokens" % len(hashes))
    if len(hashes) >= 2:
        query_hash = hashes[0]
        out, combined = run_qs(server, password,
                               ", @find_parameter_sensitive = 1, "
                               "@ignore_query_hashes = '%s'" % query_hash)
        errs = find_sql_errors(combined)
        R.check("ParamSensitive", "@ignore_query_hashes executes cleanly",
                not errs and PS_SUMMARY_MARKER in out, str(errs[:2]))
        R.check("ParamSensitive",
                "@ignore_query_hashes removes the ignored shape",
                not any(query_hash in line for line in out.splitlines()
                        if line.startswith(TEST_DB + "\t")),
                "ignored query_hash still present in detail rows")
        out, combined = run_qs(server, password,
                               ", @find_parameter_sensitive = 1, "
                               "@include_query_hashes = '%s'" % query_hash)
        detail = [line for line in out.splitlines()
                  if line.startswith(TEST_DB + "\t")]
        R.check("ParamSensitive",
                "@include_query_hashes keeps only the included shape",
                len(detail) >= 1
                and all(query_hash in line for line in detail),
                "got %d detail rows, not all matching the included hash"
                % len(detail))
    out, combined = run_qs(server, password,
                           ", @find_parameter_sensitive = 1, "
                           "@include_query_hashes = '0xDEADBEEFDEADBEEF'")
    R.check("ParamSensitive",
            "@include_query_hashes nobody has: summary still returned "
            "(positive control for the absence below)",
            PS_SUMMARY_MARKER in out, "summary header missing")
    R.check("ParamSensitive",
            "@include_query_hashes nobody has returns no shapes",
            ps_detail_rows(out) == 0, "got %d rows" % ps_detail_rows(out))

    # Ranking is work-weighted volatility; the summary explains top_waits
    # availability; the internal sort_value column must not leak into output.
    out, combined = run_qs(server, password, ", @find_parameter_sensitive = 1")
    R.check("ParamSensitive", "ranked_on says the ranking is work-weighted",
            "volatility, work-weighted" in out, "work-weighted marker missing")
    R.check("ParamSensitive", "summary explains top_waits availability",
            "wait_stats" in out, "wait_stats summary column missing")
    R.check("ParamSensitive", "internal sort_value column does not leak",
            "sort_value" not in out, "sort_value column leaked into output")

    for extra, what in (
            (", @find_parameter_sensitive = 1, @find_high_impact = 1",
             "@find_high_impact"),
            (", @find_parameter_sensitive = 1, @get_all_databases = 1",
             "@get_all_databases"),
            (", @find_parameter_sensitive = 1, @log_to_table = 1",
             "@log_to_table")):
        out, combined = run_qs(server, password, extra)
        R.check("ParamSensitive", "conflict with %s raises the guard error" % what,
                "cannot be used with" in combined, "guard error missing")

    # DEBUG dumps: run against a scratch database with Query Store ON but no
    # captured queries. master's Query Store is off, which bails out long
    # before the mode block, so it cannot reach the new dump section. This
    # reaches the mode with an empty Query Store (covering that path too),
    # dumps every #ps_* table as its "is empty" row, and exercises the
    # extended guards that skip the normal-path tables the mode never
    # creates. With no XML rows, the go-sqlcmd rendering problem the other
    # @debug test dodges does not apply here.
    empty_db = TEST_DB + "_empty"
    drop_empty = ("IF DB_ID(N'%s') IS NOT NULL BEGIN "
                  "ALTER DATABASE %s SET SINGLE_USER WITH ROLLBACK IMMEDIATE; "
                  "DROP DATABASE %s; END;" % (empty_db, empty_db, empty_db))
    _sqlcmd(server, password,
            drop_empty +
            " CREATE DATABASE %s; ALTER DATABASE %s SET QUERY_STORE = ON "
            "(OPERATION_MODE = READ_WRITE);" % (empty_db, empty_db))
    try:
        sql = ("SET NOCOUNT ON; EXECUTE dbo.sp_QuickieStore "
               "@database_name = '%s', @find_parameter_sensitive = 1, "
               "@debug = 1;" % empty_db)
        out, err = _sqlcmd(server, password, sql)
        R.check("ParamSensitive",
                "@debug = 1 on an empty Query Store: no severe SQL error",
                not find_sql_errors(out + "\n" + err),
                str(find_sql_errors(out + "\n" + err)))
        R.check("ParamSensitive", "@debug = 1 reaches the mode's DEBUG dumps",
                "#ps_shape_stats is empty" in out,
                "new dump section not reached")
    finally:
        _sqlcmd(server, password, drop_empty)


# Regression mode, and wait stats across more than one Query Store interval.
# The main fixture runs its whole workload in one burst, so each plan has one
# interval and neither of these shows there. This database uses one-minute
# intervals, and its workload runs in two slots: slot A when the harness
# starts, and slot B after the other tests, in a later interval. In each slot,
# one rm_q1 execution waits on a lock that a second session holds, and the
# other executions don't wait. Slot A runs that execution last, and slot B
# runs it first, so the last duration differs between the two periods. rm_q3
# reads the same row and waits once in each slot: after rm_q1 in slot A, and
# before it in slot B. So the latest Lock wait comes from rm_q3 in the
# baseline period, and from rm_q1 in the current period and the whole window.
# rm_q2 never waits, and gets a new index between the slots, so it has one
# plan in each slot.
RM_DB = TEST_DB + "_rm"
RM_MARKER = "qs_rm_marker"

RM_FIXTURE_SQL = """
SET NOCOUNT ON;
IF DB_ID(N'{db}') IS NOT NULL
BEGIN
    ALTER DATABASE {db} SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE {db};
END;
CREATE DATABASE {db};
ALTER DATABASE {db} SET QUERY_STORE = ON
    (OPERATION_MODE = READ_WRITE, INTERVAL_LENGTH_MINUTES = 1,
     QUERY_CAPTURE_MODE = ALL);
""".format(db=RM_DB)

# Wait for READ_WRITE, then run a throwaway query in a retry loop until Query
# Store captures it, so capture is known to be live before slot A compiles
# anything. Clearing the plan cache after that makes rm_q1, rm_q2, and rm_q3
# compile fresh in slot A, with capture on.
RM_SCHEMA_SQL = """
SET NOCOUNT ON;
DECLARE @tries integer = 0, @rows bigint = 0;
WHILE @tries < 30
AND   NOT EXISTS (SELECT 1/0 FROM sys.database_query_store_options AS dqso
                  WHERE dqso.actual_state_desc = N'READ_WRITE')
BEGIN
    WAITFOR DELAY '00:00:01';
    SET @tries += 1;
END;
CREATE TABLE dbo.rm_lock (id integer NOT NULL PRIMARY KEY, v integer NOT NULL);
INSERT dbo.rm_lock (id, v) VALUES (1, 0);
CREATE TABLE dbo.rm_scan (id integer NOT NULL PRIMARY KEY, v integer NOT NULL, pad char(200) NOT NULL);
INSERT dbo.rm_scan WITH (TABLOCK) (id, v, pad)
SELECT x.n, x.n % 100, 'x'
FROM
(
    SELECT TOP (5000)
        n = ROW_NUMBER() OVER (ORDER BY (SELECT NULL))
    FROM sys.all_columns AS ac1
    CROSS JOIN sys.all_columns AS ac2
) AS x;
EXECUTE (N'CREATE PROCEDURE dbo.rm_q1 AS BEGIN SELECT /* qs_rm_marker */ l.v FROM dbo.rm_lock AS l WHERE l.id = 1; END;');
EXECUTE (N'CREATE PROCEDURE dbo.rm_q2 AS BEGIN SELECT /* qs_rm_marker */ c = COUNT_BIG(*) FROM dbo.rm_scan AS s WHERE s.v = 5; END;');
EXECUTE (N'CREATE PROCEDURE dbo.rm_q3 AS BEGIN SELECT /* qs_rm_marker */ l.id, l.v FROM dbo.rm_lock AS l WHERE l.id = 1; END;');
EXECUTE (N'CREATE PROCEDURE dbo.rw_q5 AS BEGIN SELECT /* qs_rw_marker */ x = l.v + l.id FROM dbo.rm_lock AS l WHERE l.id = 1; END;');
SET @tries = 0;
WHILE @tries < 10 AND @rows = 0
BEGIN
    EXECUTE (N'SELECT /* rm_warmup */ c = COUNT_BIG(*) FROM dbo.rm_lock AS l;');
    EXECUTE sys.sp_query_store_flush_db;
    SELECT @rows = COUNT_BIG(*) FROM sys.query_store_query_text AS qsqt
    WHERE qsqt.query_sql_text LIKE N'%rm[_]warmup%';
    IF @rows = 0 WAITFOR DELAY '00:00:01';
    SET @tries += 1;
END;
ALTER DATABASE SCOPED CONFIGURATION CLEAR PROCEDURE_CACHE;
SELECT marker = 'RM_WARM:' + CONVERT(varchar(20), @rows);
"""

# The lock holder: takes an X lock on the row rm_q1 and rm_q3 read, waits
# until it sees a request blocked behind it, then holds the lock 2 more
# seconds.
RM_HOLDER_SQL = """
SET NOCOUNT ON;
BEGIN TRANSACTION;
UPDATE l SET l.v += 1 FROM dbo.rm_lock AS l WHERE l.id = 1;
DECLARE @tries integer = 0;
WHILE @tries < 300
AND   NOT EXISTS (SELECT 1/0 FROM sys.dm_exec_requests AS der
                  WHERE der.blocking_session_id = @@SPID)
BEGIN
    WAITFOR DELAY '00:00:00.100';
    SET @tries += 1;
END;
WAITFOR DELAY '00:00:02';
COMMIT TRANSACTION;
"""

# The waiter: runs {proc} (rm_q1 or rm_q3) once the holder's X lock on
# rm_lock is granted, so it blocks. The check names the table because other
# sessions, such as Query Store's own writes, can hold X key locks in the
# same database.
RM_BLOCKED_SQL = """
SET NOCOUNT ON;
DECLARE @tries integer = 0;
WHILE @tries < 300
AND   NOT EXISTS (SELECT 1/0 FROM sys.dm_tran_locks AS dtl
                  JOIN sys.partitions AS p
                    ON p.hobt_id = dtl.resource_associated_entity_id
                  WHERE dtl.resource_database_id = DB_ID()
                  AND   dtl.resource_type = N'KEY'
                  AND   dtl.request_mode = N'X'
                  AND   dtl.request_status = N'GRANT'
                  AND   p.object_id = OBJECT_ID(N'dbo.rm_lock'))
BEGIN
    WAITFOR DELAY '00:00:00.100';
    SET @tries += 1;
END;
EXECUTE dbo.{proc};
"""

# {proc}'s Lock wait so far, in ms, after a flush.
RM_LOCK_TOTAL_SQL = """
SET NOCOUNT ON;
EXECUTE sys.sp_query_store_flush_db;
SELECT marker = 'RM_LOCK:' + CONVERT(varchar(20), ISNULL(SUM(qsws.total_query_wait_time_ms), 0))
FROM sys.query_store_wait_stats AS qsws
JOIN sys.query_store_plan AS qsp ON qsp.plan_id = qsws.plan_id
JOIN sys.query_store_query AS qsq ON qsq.query_id = qsp.query_id
WHERE qsq.object_id = OBJECT_ID(N'dbo.{proc}')
AND   qsws.wait_category_desc = N'Lock';
"""

# Server time: local for the procedure's date parameters, which it reads as
# server local time; with offset for comparing to last_execution_time; and the
# UTC minute number, to tell when a new one-minute interval has started.
RM_NOW_SQL = """
SET NOCOUNT ON;
SELECT marker = 'RM_NOW|' +
    CONVERT(varchar(23), CONVERT(datetime2(3), SYSDATETIME()), 126) + '|' +
    CONVERT(varchar(40), SYSDATETIMEOFFSET(), 127) + '|' +
    CONVERT(varchar(20), DATEDIFF(MINUTE, '20000101', SYSUTCDATETIME()));
"""

# Query Store's own numbers, per plan and period. A runtime row belongs to
# the current period when its last execution is at or after the split, as in
# the procedure. A wait row belongs to the period of the runtime row for the
# same plan, interval, and execution type.
RM_TRUTH_SQL = """
SET NOCOUNT ON;
DECLARE @split datetimeoffset(7) = CONVERT(datetimeoffset(7), '{split}', 127);
SELECT
    gt = 'GT|runs|' + CONVERT(varchar(20), qsrs.plan_id) + '|' +
         OBJECT_NAME(qsq.object_id) + '|' + p.period + '|' +
         CONVERT(varchar(20), SUM(qsrs.count_executions))
FROM sys.query_store_runtime_stats AS qsrs
JOIN sys.query_store_plan AS qsp ON qsp.plan_id = qsrs.plan_id
JOIN sys.query_store_query AS qsq ON qsq.query_id = qsp.query_id
CROSS APPLY
(
    SELECT period = CASE WHEN qsrs.last_execution_time >= @split THEN 'No' ELSE 'Yes' END
) AS p
WHERE qsq.object_id IN (OBJECT_ID(N'dbo.rm_q1'), OBJECT_ID(N'dbo.rm_q2'),
                        OBJECT_ID(N'dbo.rm_q3'))
GROUP BY qsrs.plan_id, qsq.object_id, p.period;
SELECT
    gt = 'GT|waits|' + CONVERT(varchar(20), qsws.plan_id) + '|' +
         OBJECT_NAME(qsq.object_id) + '|' + p.period + '|' +
         qsws.wait_category_desc + '|' +
         CONVERT(varchar(20), SUM(qsws.total_query_wait_time_ms))
FROM sys.query_store_wait_stats AS qsws
JOIN sys.query_store_plan AS qsp ON qsp.plan_id = qsws.plan_id
JOIN sys.query_store_query AS qsq ON qsq.query_id = qsp.query_id
CROSS APPLY
(
    SELECT period = CASE WHEN MAX(qsrs.last_execution_time) >= @split THEN 'No' ELSE 'Yes' END
    FROM sys.query_store_runtime_stats AS qsrs
    WHERE qsrs.plan_id = qsws.plan_id
    AND   qsrs.runtime_stats_interval_id = qsws.runtime_stats_interval_id
    AND   qsrs.execution_type = qsws.execution_type
) AS p
WHERE qsq.object_id IN (OBJECT_ID(N'dbo.rm_q1'), OBJECT_ID(N'dbo.rm_q2'),
                        OBJECT_ID(N'dbo.rm_q3'))
GROUP BY qsws.plan_id, qsq.object_id, p.period, qsws.wait_category_desc;
SELECT
    gt = 'GT|wexec|' + CONVERT(varchar(20), qsws.plan_id) + '|' +
         OBJECT_NAME(qsq.object_id) + '|' + p.period + '|' +
         qsws.wait_category_desc + '|' +
         CONVERT(varchar(40), SUM(qsws.total_query_wait_time_ms / NULLIF(qsws.avg_query_wait_time_ms, 0)))
FROM sys.query_store_wait_stats AS qsws
JOIN sys.query_store_plan AS qsp ON qsp.plan_id = qsws.plan_id
JOIN sys.query_store_query AS qsq ON qsq.query_id = qsp.query_id
CROSS APPLY
(
    SELECT period = CASE WHEN MAX(qsrs.last_execution_time) >= @split THEN 'No' ELSE 'Yes' END
    FROM sys.query_store_runtime_stats AS qsrs
    WHERE qsrs.plan_id = qsws.plan_id
    AND   qsrs.runtime_stats_interval_id = qsws.runtime_stats_interval_id
    AND   qsrs.execution_type = qsws.execution_type
) AS p
WHERE qsq.object_id IN (OBJECT_ID(N'dbo.rm_q1'), OBJECT_ID(N'dbo.rm_q2'),
                        OBJECT_ID(N'dbo.rm_q3'))
AND   qsws.total_query_wait_time_ms > 0
GROUP BY qsws.plan_id, qsq.object_id, p.period, qsws.wait_category_desc;
"""

# WaitStatsByQuery and WaitStatsTotal log tables in the shape the procedure
# created before they had a period column. Logging to them has to add the
# column first.
RM_OLD_LOG_SQL = """
SET NOCOUNT ON;
CREATE TABLE dbo.qs_rm_old_WaitStatsByQuery
(
    id bigint IDENTITY,
    collection_time datetime2(7) NOT NULL DEFAULT SYSDATETIME(),
    source nvarchar(40) NULL,
    database_name sysname NULL,
    plan_id bigint NULL,
    object_name nvarchar(257) NULL,
    wait_category_desc nvarchar(60) NULL,
    total_query_wait_time_ms bigint NULL,
    total_query_duration_ms bigint NULL,
    avg_query_wait_time_ms bigint NULL,
    avg_query_duration_ms bigint NULL,
    last_query_wait_time_ms bigint NULL,
    last_query_duration_ms bigint NULL,
    min_query_wait_time_ms bigint NULL,
    min_query_duration_ms bigint NULL,
    max_query_wait_time_ms bigint NULL,
    max_query_duration_ms bigint NULL,
    PRIMARY KEY CLUSTERED (collection_time, id)
);
CREATE TABLE dbo.qs_rm_old_WaitStatsTotal
(
    id bigint IDENTITY,
    collection_time datetime2(7) NOT NULL DEFAULT SYSDATETIME(),
    source nvarchar(40) NULL,
    database_name sysname NULL,
    wait_category_desc nvarchar(60) NULL,
    total_query_wait_time_ms bigint NULL,
    total_query_duration_ms bigint NULL,
    avg_query_wait_time_ms bigint NULL,
    avg_query_duration_ms bigint NULL,
    last_query_wait_time_ms bigint NULL,
    last_query_duration_ms bigint NULL,
    min_query_wait_time_ms bigint NULL,
    min_query_duration_ms bigint NULL,
    max_query_wait_time_ms bigint NULL,
    max_query_duration_ms bigint NULL,
    PRIMARY KEY CLUSTERED (collection_time, id)
);
"""

# Whether the WaitStatsByQuery and WaitStatsTotal log tables have the period
# column, then their rows.
RM_LOG_COLUMN_SQL = """
SET NOCOUNT ON;
SELECT marker = 'RM_COL|' +
    CASE
        WHEN COL_LENGTH(N'dbo.{prefix}_WaitStatsByQuery',
                        N'from_regression_baseline_time_period') IS NULL
        THEN 'missing'
        ELSE 'present'
    END + '|' +
    CASE
        WHEN COL_LENGTH(N'dbo.{prefix}_WaitStatsTotal',
                        N'from_regression_baseline_time_period') IS NULL
        THEN 'missing'
        ELSE 'present'
    END;
"""

RM_LOG_ROWS_SQL = """
SET NOCOUNT ON;
SELECT
    rm_log = 'RM_LOG|' + CONVERT(varchar(20), w.plan_id) + '|' +
             COALESCE(w.from_regression_baseline_time_period, 'NULL') + '|' +
             w.wait_category_desc + '|' +
             CONVERT(varchar(20), w.total_query_wait_time_ms)
FROM dbo.{prefix}_WaitStatsByQuery AS w;
"""

RM_LOG_TOTAL_ROWS_SQL = """
SET NOCOUNT ON;
SELECT
    rm_tot = 'RM_TOT|' +
             COALESCE(t.from_regression_baseline_time_period, 'NULL') + '|' +
             t.wait_category_desc + '|' +
             CONVERT(varchar(20), t.total_query_wait_time_ms)
FROM dbo.{prefix}_WaitStatsTotal AS t;
"""

RM_CLEANUP_SQL = """
SET NOCOUNT ON;
IF DB_ID(N'{db}') IS NOT NULL
BEGIN
    ALTER DATABASE {db} SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE {db};
END;
""".format(db=RM_DB)

SEPARATOR = re.compile(r"^-+(\t-+)*$")


def number(value):
    """A result set value as a float, or None."""
    try:
        return float(value)
    except (TypeError, ValueError):
        return None


def result_sets(stdout):
    """Every result set as (header, rows): a header line, a dashed separator
    line, then rows up to the next blank line."""
    lines = stdout.splitlines()
    sets = []
    i = 0
    while i < len(lines) - 1:
        if lines[i].strip() and SEPARATOR.match(lines[i + 1]):
            header = lines[i].split("\t")
            rows = []
            j = i + 2
            while j < len(lines) and lines[j].strip():
                rows.append(lines[j].split("\t"))
                j += 1
            sets.append((header, rows))
            i = j
        else:
            i += 1
    return sets


def source_rows(stdout, source):
    """Rows, as dicts, from every result set whose source column is `source`."""
    found = []
    for header, rows in result_sets(stdout):
        if header and header[0] == "source":
            found.extend(dict(zip(header, r)) for r in rows
                         if r and r[0] == source)
    return found


def rm_now(server, password):
    """(local, with offset, UTC minute number) from the server clock."""
    out, _ = _sqlcmd(server, password, RM_NOW_SQL)
    m = re.search(r"RM_NOW\|([^|]+)\|([^|]+)\|(\d+)", out)
    return (m.group(1), m.group(2).strip(), int(m.group(3))) if m else None


def rm_lock_total(server, password, proc="rm_q1"):
    out, _ = _sqlcmd(server, password, RM_LOCK_TOTAL_SQL.format(proc=proc),
                     database=RM_DB)
    m = re.search(r"RM_LOCK:(\d+)", out)
    return int(m.group(1)) if m else None


def rm_plain(server, password, count):
    """rm_q1 and rm_q2, `count` times each, with nothing blocking them."""
    sql = "SET NOCOUNT ON; " + " ".join(
        ["EXECUTE dbo.rm_q1;"] * count + ["EXECUTE dbo.rm_q2;"] * count)
    out, err = _sqlcmd(server, password, sql, database=RM_DB)
    return find_sql_errors(out + "\n" + err)


def rw_plain(server, password, count):
    """rw_q5, `count` times, with nothing blocking it."""
    sql = "SET NOCOUNT ON; " + " ".join(["EXECUTE dbo.rw_q5;"] * count)
    out, err = _sqlcmd(server, password, sql, database=RM_DB)
    return find_sql_errors(out + "\n" + err)


def rm_blocked(server, password, proc="rm_q1"):
    """One execution of proc (rm_q1 or rm_q3) that waits on a lock for at
    least 2 seconds. Tries up to 3 times, so one run that Query Store does
    not record as a wait can't fail the fixture. Returns (errors, proc's
    Lock wait increase in ms)."""
    before = rm_lock_total(server, password, proc) or 0
    errs, added = [], 0
    for _ in range(3):
        holder = subprocess.Popen(
            _sqlcmd_prefix() + ["-S", server, "-U", "sa", "-P", password,
                                "-d", RM_DB, "-Q", RM_HOLDER_SQL],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            out, err = _sqlcmd(server, password, RM_BLOCKED_SQL.format(proc=proc),
                               database=RM_DB, timeout=120)
            h_out, h_err = holder.communicate(timeout=120)
        finally:
            if holder.poll() is None:
                holder.kill()
        text = (out + "\n" + err + "\n" +
                h_out.decode("utf-8", errors="replace") + "\n" +
                h_err.decode("utf-8", errors="replace"))
        errs = find_sql_errors(text)
        if holder.returncode:
            errs.append("lock holder exited %d: %s"
                        % (holder.returncode, text.strip()[-200:]))
        added = (rm_lock_total(server, password, proc) or 0) - before
        if errs or added >= 1000:
            break
    return errs, added


# rw_q5's runtime stats rows: plan, interval, executions, average duration in
# microseconds, and the period, split the same way as RM_TRUTH_SQL does.
RW_TRUTH_SQL = """
SET NOCOUNT ON;
SELECT marker = 'RW|' + CONVERT(varchar(20), qsp.plan_id) + '|' +
    CONVERT(varchar(20), qsrs.runtime_stats_interval_id) + '|' +
    CONVERT(varchar(20), qsrs.count_executions) + '|' +
    CONVERT(varchar(30), CONVERT(bigint, qsrs.avg_duration)) + '|' +
    CASE WHEN qsrs.last_execution_time >= CONVERT(datetimeoffset(7), '{split}', 127)
         THEN 'No' ELSE 'Yes' END
FROM sys.query_store_runtime_stats AS qsrs
JOIN sys.query_store_plan AS qsp ON qsp.plan_id = qsrs.plan_id
JOIN sys.query_store_query AS qsq ON qsq.query_id = qsp.query_id
WHERE qsq.object_id = OBJECT_ID(N'dbo.rw_q5');
"""


def regression_filter_tests(server, password, R, state, split, end, runs, q2_plans):
    """@duration_ms, @wait_filter and @execution_count keep every plan of the
    queries they pick, in both time periods. rw_q5 has one slow baseline
    interval with a Lock wait, and only fast runs without waits in the current
    period. rm_q2 changes plan between the periods: the first plan only ran in
    the baseline, the second only in the current period."""
    out, err = _sqlcmd(server, password, RW_TRUTH_SQL.format(split=split[1]),
                       database=RM_DB)
    rows = [(plan, int(n), int(avg), period) for plan, _, n, avg, period in
            re.findall(r"RW\|(\d+)\|(\d+)\|(\d+)\|(\d+)\|(Yes|No)", out)]
    plans = sorted({r[0] for r in rows})
    total = {period: sum(n for _, n, _, per in rows if per == period)
             for period in ("Yes", "No")}
    slow = any(avg >= 1000000 for _, _, avg, per in rows if per == "Yes")
    fast = all(avg < 1000000 for _, _, avg, per in rows if per == "No")
    R.check("RegressionFilter",
            "rw_q5 has one plan, a slow baseline interval and only fast current "
            "intervals", len(plans) == 1 and slow and fast and rows
            and all(total.values()), "rows=%s" % rows)
    if not (len(plans) == 1 and slow and fast and rows and all(total.values())):
        return
    plan = plans[0]
    window = ", @query_text_search = 'qs_rw_marker', @expert_mode = 1, @format_output = 0"
    regression = (", @regression_baseline_start_date = '%s'"
                  ", @regression_baseline_end_date = '%s'"
                  ", @start_date = '%s', @end_date = '%s'"
                  % (state["start"][0], split[0], split[0], end[0]))

    def counts(stdout):
        return {(r.get("plan_id"), r.get("from_regression_baseline_time_period")):
                r.get("count_executions") for r in source_rows(stdout, "runtime_stats")}

    # Outside regression mode: one slow interval qualifies the plan, and then
    # every run in the time period counts.
    for label, extra in (("@duration_ms", ", @duration_ms = 1000"),
                         ("@duration_ms with @execution_count = all runs",
                          ", @duration_ms = 1000, @execution_count = %d"
                          % (total["Yes"] + total["No"]))):
        out, combined = run_qs(server, password,
                               ", @start_date = '%s', @end_date = '%s'%s%s"
                               % (state["start"][0], end[0], extra, window),
                               database_name=RM_DB)
        got = counts(out)
        R.check("DurationFilter",
                "%s counts every run of a plan with one slow interval" % label,
                completed(out) and not find_sql_errors(combined)
                and got == {(plan, None): str(total["Yes"] + total["No"])},
                "got=%s expected=%d errors=%s"
                % (got, total["Yes"] + total["No"], find_sql_errors(combined)))

    # Regression mode: the slow baseline interval qualifies the plan, so its
    # fast current runs are measured too.
    out, combined = run_qs(server, password,
                           regression + ", @duration_ms = 1000" + window,
                           database_name=RM_DB)
    got = counts(out)
    R.check("RegressionFilter", "@duration_ms keeps both periods of a plan",
            completed(out) and not find_sql_errors(combined)
            and got == {(plan, "Yes"): str(total["Yes"]), (plan, "No"): str(total["No"])},
            "got=%s expected=%s errors=%s" % (got, total, find_sql_errors(combined)))

    # The Lock wait is only in the baseline period; the current-period runs
    # still belong to the plan.
    out, combined = run_qs(server, password,
                           regression + ", @wait_filter = 'lock'" + window,
                           database_name=RM_DB)
    got = counts(out)
    R.check("RegressionFilter", "@wait_filter keeps both periods of a plan",
            completed(out) and not find_sql_errors(combined)
            and got == {(plan, "Yes"): str(total["Yes"]), (plan, "No"): str(total["No"])},
            "got=%s expected=%s errors=%s" % (got, total, find_sql_errors(combined)))

    # rm_q2 has enough executions in the current period only. Its baseline
    # plan has to stay, or there is nothing to compare with.
    if len(q2_plans) == 2 and (q2_plans[1], "No") in runs:
        enough = runs[(q2_plans[1], "No")][1]
        out, combined = run_qs(server, password,
                               regression + ", @execution_count = %d" % enough
                               + ", @query_text_search = '%s'" % RM_MARKER
                               + ", @expert_mode = 1, @format_output = 0",
                               database_name=RM_DB)
        got = counts(out)
        R.check("RegressionFilter",
                "@execution_count keeps the baseline plan of a query with enough "
                "current executions",
                completed(out) and not find_sql_errors(combined)
                and (q2_plans[0], "Yes") in got and (q2_plans[1], "No") in got,
                "got=%s errors=%s" % (got, find_sql_errors(combined)))


def regression_window_setup(server, password, R):
    """Build the regression database and run slot A. Returns what slot B
    needs, or None if the fixture failed."""
    out, err = _sqlcmd(server, password, RM_FIXTURE_SQL)
    errs = find_sql_errors(out + "\n" + err)
    if not errs:
        out, err = _sqlcmd(server, password, RM_SCHEMA_SQL, database=RM_DB,
                           timeout=600)
        errs = find_sql_errors(out + "\n" + err)
    m = re.search(r"RM_WARM:(\d+)", out)
    R.check("RegressionFixture", "database built and Query Store capturing",
            not errs and bool(m) and int(m.group(1)) > 0,
            "errors=%s warmup=%s" % (errs[:2], m.group(1) if m else "absent"))
    if errs or not m or int(m.group(1)) == 0:
        return None

    # Slot A: plain runs, then rm_q1 waits, then rm_q3 waits, so rm_q3 has
    # the latest Lock wait in the baseline period.
    start = rm_now(server, password)
    errs = rm_plain(server, password, 3)
    block_errs, waited = rm_blocked(server, password, "rm_q1")
    block_errs3, waited3 = rm_blocked(server, password, "rm_q3")
    errs += block_errs + block_errs3
    # rw_q5 waits on a lock once here and runs without waiting in slot B, so
    # its only baseline interval is slow and its current ones are fast.
    block_errs5, waited5 = rm_blocked(server, password, "rw_q5")
    errs += block_errs5
    end = rm_now(server, password)
    ok = bool(not errs and waited >= 1000 and waited3 >= 1000
              and waited5 >= 1000 and start and end)
    R.check("RegressionFixture", "slot A: rm_q1, rm_q3 and rw_q5 waited on a lock", ok,
            "errors=%s lock wait added: rm_q1 %d ms, rm_q3 %d ms, rw_q5 %d ms"
            % (errs[:2], waited, waited3, waited5))
    if not ok:
        return None
    return {"start": start, "slot_a_end": end}


def regression_window_tests(server, password, R, state):
    """Slot B, then regression mode and a whole-window run, checked against
    Query Store's own numbers."""
    # Slot B has to be in a later interval than slot A. The other tests
    # usually take longer than a minute, so this rarely waits.
    _sqlcmd(server, password,
            "SET NOCOUNT ON; WHILE DATEDIFF(MINUTE, '20000101', SYSUTCDATETIME()) "
            "<= %d WAITFOR DELAY '00:00:00.500';" % state["slot_a_end"][2],
            timeout=120)
    out, err = _sqlcmd(server, password,
                       "SET NOCOUNT ON; CREATE INDEX v ON dbo.rm_scan (v);",
                       database=RM_DB)
    errs = find_sql_errors(out + "\n" + err)
    # Slot B: rm_q3 waits, then rm_q1 waits, then the plain runs, so rm_q1
    # has the latest Lock wait in the current period and the whole window.
    split = rm_now(server, password)
    block_errs3, waited3 = rm_blocked(server, password, "rm_q3")
    block_errs, waited = rm_blocked(server, password, "rm_q1")
    errs += block_errs3 + block_errs + rm_plain(server, password, 5)
    errs += rw_plain(server, password, 5)
    _sqlcmd(server, password,
            "SET NOCOUNT ON; EXECUTE sys.sp_query_store_flush_db; WAITFOR DELAY '00:00:01';",
            database=RM_DB)
    end = rm_now(server, password)
    ok = bool(not errs and waited >= 1000 and waited3 >= 1000 and split and end)
    R.check("RegressionFixture", "slot B: rm_q3 and rm_q1 waited on a lock", ok,
            "errors=%s lock wait added: rm_q3 %d ms, rm_q1 %d ms"
            % (errs[:2], waited3, waited))
    if not ok:
        return

    out, err = _sqlcmd(server, password, RM_TRUTH_SQL.format(split=split[1]),
                       database=RM_DB)
    runs = {}
    for plan, obj, period, n in re.findall(
            r"GT\|runs\|(\d+)\|(\w+)\|(Yes|No)\|(\d+)", out):
        runs[(plan, period)] = (obj, int(n))
    waits = {}
    for plan, obj, period, cat, ms in re.findall(
            r"GT\|waits\|(\d+)\|(\w+)\|(Yes|No)\|([^|\r\n]+)\|(\d+)", out):
        waits[(plan, period, cat)] = int(ms)
    # The executions behind each wait average, from Query Store's own total
    # and average: its avg_query_wait_time_ms is the total over an execution
    # count. On SQL Server 2025 the count is the executions that had the wait,
    # not the interval's count_executions.
    wait_execs = {}
    for plan, obj, period, cat, n in re.findall(
            r"GT\|wexec\|(\d+)\|(\w+)\|(Yes|No)\|([^|\r\n]+)\|([\d.]+)", out):
        wait_execs[(plan, period, cat)] = float(n)
    q1_plans = sorted({p for (p, _), (o, _) in runs.items() if o == "rm_q1"})
    q2_plans = sorted({p for (p, _), (o, _) in runs.items() if o == "rm_q2"},
                      key=int)
    q3_plans = sorted({p for (p, _), (o, _) in runs.items() if o == "rm_q3"})
    R.check("RegressionFixture",
            "Query Store has one rm_q1 plan, one rm_q3 plan, and an rm_q2 plan "
            "in each slot",
            len(q1_plans) == 1 and len(q3_plans) == 1 and len(q2_plans) == 2
            and (q2_plans[0], "Yes") in runs and (q2_plans[1], "No") in runs,
            "rm_q1 plans=%s rm_q2 plans=%s rm_q3 plans=%s runs=%s"
            % (q1_plans, q2_plans, q3_plans, runs))
    if len(q1_plans) != 1 or len(q3_plans) != 1 or len(q2_plans) != 2:
        return
    q1 = q1_plans[0]
    q3 = q3_plans[0]

    def lock_ms(period=None, plan=None):
        return sum(ms for (p, per, cat), ms in waits.items()
                   if p == (plan or q1) and cat == "Lock" and period in (None, per))

    def lock_execs(period=None, plan=None):
        return sum(n for (p, per, cat), n in wait_execs.items()
                   if p == (plan or q1) and cat == "Lock" and period in (None, per))

    def one_per_query(stdout, group):
        for source in ("compilation_stats", "resource_stats"):
            ids = [r.get("query_id") for r in source_rows(stdout, source)]
            R.check(group, "%s has one row per query" % source,
                    len(ids) == 3 and len(set(ids)) == 3,
                    "query_id values: %s" % ids)

    def totals_checks(stdout, group, latest):
        """The wait stats total rows, checked against the by-query rows they
        add up, from the same run, and against Query Store. latest maps each
        period (None outside regression mode) to the plan with the latest
        Lock wait, whose last values the totals take."""
        period_col = "from_regression_baseline_time_period"
        by_query = source_rows(stdout, "query_store_wait_stats_by_query")
        totals = source_rows(stdout, "query_store_wait_stats_total")
        lock = {}
        for r in totals:
            if r.get("wait_category_desc") == "Lock":
                lock.setdefault(r.get(period_col), []).append(r)
        R.check(group, "wait stats total has one Lock row"
                + ("" if None in latest else " per period"),
                sorted(lock, key=str) == sorted(latest, key=str)
                and all(len(v) == 1 for v in lock.values()),
                "Lock rows by period: %s" % {k: len(v) for k, v in lock.items()})
        expected = {p: lock_ms(p, q1) + lock_ms(p, q3) for p in latest}
        got = {p: [r.get("total_query_wait_time_ms") for r in v]
               for p, v in lock.items()}
        R.check(group, "wait stats total Lock covers rm_q1 and rm_q3, matching "
                "Query Store", all(got.get(p) == [str(n)] for p, n in expected.items()),
                "got=%s expected=%s" % (got, expected))
        # Lock's average is the wait over the executions that had it, from
        # Query Store, not a mean of per-interval or per-plan averages.
        bad = []
        for p in latest:
            execs = lock_execs(p, q1) + lock_execs(p, q3)
            got_avg = [number(r.get("avg_query_wait_time_ms")) for r in lock.get(p, [])]
            want_avg = expected[p] / execs if execs else None
            if (want_avg is None or len(got_avg) != 1 or got_avg[0] is None
                    or not math.isclose(got_avg[0], want_avg, rel_tol=1e-6, abs_tol=0.001)):
                bad.append("%s: got %s, %s ms over %s executions = %s; by-query "
                           "(plan, total, avg) %s; execs %s"
                           % (p, got_avg, expected[p], execs, want_avg,
                              [(r.get("plan_id"), r.get("total_query_wait_time_ms"),
                                r.get("avg_query_wait_time_ms")) for r in by_query
                               if r.get("wait_category_desc") == "Lock"
                               and r.get(period_col) == p],
                              {k: v for k, v in wait_execs.items() if k[1:] == (p, "Lock")}))
        R.check(group, "wait stats total Lock average is the wait per execution "
                "from Query Store", not bad, "; ".join(bad[:3]))
        rules = {"sum": sum, "min": min, "max": max}
        bad = []
        for t in totals:
            key = (t.get("wait_category_desc"), t.get(period_col))
            rows = [r for r in by_query
                    if (r.get("wait_category_desc"), r.get(period_col)) == key]
            if not rows:
                bad.append("%s: no by-query rows" % (key,))
                continue
            # The averages are weighted by executions: a by-query row's total
            # divided by its average is its executions, so the total row's
            # average is the sum of the totals over the sum of the executions.
            # A plain mean of the by-query averages is what it used to be.
            for column, total in (("avg_query_wait_time_ms", "total_query_wait_time_ms"),
                                  ("avg_query_duration_ms", "total_query_duration_ms")):
                totals_v = [number(r.get(total)) for r in rows]
                avgs = [number(r.get(column)) for r in rows]
                value = number(t.get(column))
                if None in totals_v or None in avgs or 0 in avgs:
                    expected_avg = None
                else:
                    expected_avg = sum(totals_v) / sum(a_t / a for a_t, a in zip(totals_v, avgs))
                if (value is None or expected_avg is None or not math.isclose(
                        value, expected_avg, rel_tol=1e-6, abs_tol=0.001)):
                    bad.append("%s %s: got %s, executions-weighted %s of %s"
                               % (key, column, t.get(column), expected_avg,
                                  [(r.get(total), r.get(column)) for r in rows]))
            for column, rule in (
                    ("total_query_wait_time_ms", "sum"),
                    ("total_query_duration_ms", "sum"),
                    ("min_query_wait_time_ms", "min"),
                    ("min_query_duration_ms", "min"),
                    ("max_query_wait_time_ms", "max"),
                    ("max_query_duration_ms", "max")):
                values = [number(r.get(column)) for r in rows]
                value = number(t.get(column))
                if (value is None or None in values or not math.isclose(
                        value, rules[rule](values), rel_tol=1e-9, abs_tol=0.001)):
                    bad.append("%s %s: got %s, %s of %s"
                               % (key, column, t.get(column), rule,
                                  [r.get(column) for r in rows]))
        R.check(group, "wait stats total adds up, weights the averages by "
                "executions, and takes the min and max of the by-query rows", bool(totals) and not bad,
                "; ".join(bad[:3]) or "no wait stats total rows")
        bad = []
        for period, plan in latest.items():
            t = lock.get(period, [])
            q = [r for r in by_query if r.get("wait_category_desc") == "Lock"
                 and r.get(period_col) == period and r.get("plan_id") == plan]
            if len(t) != 1 or len(q) != 1:
                bad.append("%s: %d total rows, %d by-query rows for plan %s"
                           % (period, len(t), len(q), plan))
                continue
            for column in ("last_query_wait_time_ms", "last_query_duration_ms"):
                a, b = number(t[0].get(column)), number(q[0].get(column))
                if a is None or b is None or not math.isclose(
                        a, b, rel_tol=1e-9, abs_tol=0.001):
                    bad.append("%s %s: got %s, plan %s has %s"
                               % (period, column, t[0].get(column), plan,
                                  q[0].get(column)))
        R.check(group, "wait stats total takes Lock's last values from the plan "
                "with the latest Lock wait", not bad, "; ".join(bad[:3]))

    # Regression mode: slot A is the baseline, slot B is the current period.
    out, combined = run_qs(server, password,
                           ", @regression_baseline_start_date = '%s'"
                           ", @regression_baseline_end_date = '%s'"
                           ", @start_date = '%s', @end_date = '%s'"
                           ", @query_text_search = '%s'"
                           ", @expert_mode = 1, @format_output = 0"
                           % (state["start"][0], split[0], split[0], end[0],
                              RM_MARKER),
                           database_name=RM_DB)
    errs = find_sql_errors(combined)
    R.check("Regression", "executes cleanly and completes",
            not errs and completed(out), str(errs[:2]))
    main_rows = source_rows(out, "runtime_stats")
    keys = [(r.get("plan_id"), r.get("from_regression_baseline_time_period"))
            for r in main_rows]
    R.check("Regression", "one row per plan and period, matching Query Store",
            sorted(keys) == sorted(runs), "rows=%s expected=%s"
            % (sorted(keys), sorted(runs)))
    got = {(r.get("plan_id"), r.get("from_regression_baseline_time_period")):
           r.get("count_executions") for r in main_rows}
    R.check("Regression", "count_executions per plan and period match Query Store",
            all(got.get(k) == str(n) for k, (_, n) in runs.items()),
            "got=%s expected=%s" % (got, {k: n for k, (_, n) in runs.items()}))
    by_key = {(r.get("plan_id"), r.get("from_regression_baseline_time_period")): r
              for r in main_rows}
    base = by_key.get((q1, "Yes"), {})
    current = by_key.get((q1, "No"), {})
    try:
        base_last = float(base.get("last_duration_ms", "nan"))
        current_last = float(current.get("last_duration_ms", "nan"))
    except ValueError:
        base_last = current_last = float("nan")
    R.check("Regression",
            "rm_q1 baseline last_duration_ms is its own period's last run (waited)",
            base_last >= 1000, "baseline last_duration_ms=%s" % base_last)
    R.check("Regression",
            "rm_q1 current last_duration_ms is its own period's last run (no wait)",
            current_last < 1000, "current last_duration_ms=%s" % current_last)
    R.check("Regression", "top_waits shows Lock for rm_q1 in both periods",
            "Lock" in base.get("top_waits", "")
            and "Lock" in current.get("top_waits", ""),
            "baseline=%r current=%r" % (base.get("top_waits"),
                                        current.get("top_waits")))
    wait_rows = source_rows(out, "query_store_wait_stats_by_query")
    wkeys = [(r.get("plan_id"), r.get("from_regression_baseline_time_period"),
              r.get("wait_category_desc")) for r in wait_rows]
    R.check("Regression", "one wait row per plan, period, and category",
            len(wkeys) == len(set(wkeys)), "rows=%s" % wkeys)
    got_lock = {r.get("from_regression_baseline_time_period"):
                r.get("total_query_wait_time_ms") for r in wait_rows
                if r.get("plan_id") == q1 and r.get("wait_category_desc") == "Lock"}
    R.check("Regression", "rm_q1 Lock wait per period matches Query Store",
            got_lock.get("Yes") == str(lock_ms("Yes"))
            and got_lock.get("No") == str(lock_ms("No")),
            "got=%s expected Yes=%d No=%d" % (got_lock, lock_ms("Yes"),
                                              lock_ms("No")))
    one_per_query(out, "Regression")
    totals_checks(out, "Regression", {"Yes": q3, "No": q1})

    # The whole window, both slots, without regression mode.
    out, combined = run_qs(server, password,
                           ", @start_date = '%s', @end_date = '%s'"
                           ", @query_text_search = '%s'"
                           ", @expert_mode = 1, @format_output = 0"
                           % (state["start"][0], end[0], RM_MARKER),
                           database_name=RM_DB)
    errs = find_sql_errors(combined)
    R.check("WaitWindow", "executes cleanly and completes",
            not errs and completed(out), str(errs[:2]))
    main_rows = source_rows(out, "runtime_stats")
    plans = sorted(r.get("plan_id") for r in main_rows)
    all_plans = sorted(q1_plans + q2_plans + q3_plans)
    R.check("WaitWindow", "one row per plan", plans == all_plans,
            "rows=%s expected=%s" % (plans, all_plans))
    totals = {}
    for (p, _), (_, n) in runs.items():
        totals[p] = totals.get(p, 0) + n
    got = {r.get("plan_id"): r.get("count_executions") for r in main_rows}
    R.check("WaitWindow", "count_executions per plan match Query Store",
            all(got.get(p) == str(n) for p, n in totals.items()),
            "got=%s expected=%s" % (got, totals))
    # executions_per_second is a fraction below one execution per second: it
    # is count_executions over the whole seconds between the first and last
    # execution, and it is NULL when they fall in the same second.
    def whole_seconds(first, last):
        def secs(v):
            m = re.match(r"(\d{4})-(\d\d)-(\d\d) (\d\d):(\d\d):(\d\d)", v)
            return calendar.timegm(tuple(int(g) for g in m.groups()) + (0, 0, 0))
        return secs(last) - secs(first)
    eps_bad = []
    eps_slow = 0
    for r in main_rows:
        gap = whole_seconds(r["first_execution_time"], r["last_execution_time"])
        # less than a second apart counts as one second
        want = int(r["count_executions"]) / max(gap, 1)
        have = r.get("executions_per_second")
        have = float(have) if have not in (None, "", "NULL") else None
        ok = have is not None and abs(have - want) < 1e-6
        eps_slow += 1 if want < 1 else 0
        if not ok:
            eps_bad.append((r.get("plan_id"), r["count_executions"], gap, have))
    R.check("WaitWindow", "executions_per_second is a fraction below one per second",
            not eps_bad and eps_slow > 0,
            "bad=%s slow rows=%d" % (eps_bad, eps_slow))
    by_plan = {r.get("plan_id"): r for r in main_rows}
    R.check("WaitWindow", "top_waits shows Lock for rm_q1",
            "Lock" in by_plan.get(q1, {}).get("top_waits", ""),
            "top_waits=%r" % by_plan.get(q1, {}).get("top_waits"))
    R.check("WaitWindow", "top_waits shows no Lock for rm_q2 (control)",
            all("Lock" not in by_plan.get(p, {}).get("top_waits", "")
                for p in q2_plans) and all(p in by_plan for p in q2_plans),
            "top_waits=%s" % [by_plan.get(p, {}).get("top_waits") for p in q2_plans])
    wait_rows = source_rows(out, "query_store_wait_stats_by_query")
    wkeys = [(r.get("plan_id"), r.get("wait_category_desc")) for r in wait_rows]
    R.check("WaitWindow", "one wait row per plan and category",
            len(wkeys) == len(set(wkeys)), "rows=%s" % wkeys)
    got_lock = [r.get("total_query_wait_time_ms") for r in wait_rows
                if r.get("plan_id") == q1 and r.get("wait_category_desc") == "Lock"]
    R.check("WaitWindow", "rm_q1 Lock wait covers both slots, matching Query Store",
            got_lock == [str(lock_ms())],
            "got=%s expected=%d" % (got_lock, lock_ms()))
    one_per_query(out, "WaitWindow")
    totals_checks(out, "WaitWindow", {None: q1})

    # After the whole-window checks: they read plan cache data for the
    # fixture's queries, and these runs come after them.
    regression_filter_tests(server, password, R, state, split, end, runs, q2_plans)

    # Regression mode logged to tables: once into tables the procedure
    # creates, once into older WaitStatsByQuery and WaitStatsTotal tables it
    # has to upgrade.
    # This runs last, so the log tables in the fixture database can't
    # affect the checks above.
    out, err = _sqlcmd(server, password, RM_OLD_LOG_SQL, database=RM_DB)
    old_errs = find_sql_errors(out + "\n" + err)
    for prefix, label, errs in (("qs_rm_new", "new log table", []),
                                ("qs_rm_old", "upgraded log table", old_errs)):
        _, combined = run_qs(server, password,
                             ", @regression_baseline_start_date = '%s'"
                             ", @regression_baseline_end_date = '%s'"
                             ", @start_date = '%s', @end_date = '%s'"
                             ", @query_text_search = '%s'"
                             ", @log_to_table = 1, @log_database_name = '%s'"
                             ", @log_table_name_prefix = '%s'"
                             % (state["start"][0], split[0], split[0], end[0],
                                RM_MARKER, RM_DB, prefix),
                             database_name=RM_DB)
        run_errs = errs + find_sql_errors(combined)
        col_out, _ = _sqlcmd(server, password,
                             RM_LOG_COLUMN_SQL.format(prefix=prefix), database=RM_DB)
        present = "RM_COL|present" in col_out
        total_present = bool(re.search(r"RM_COL\|\w+\|present", col_out))
        R.check("RegressionLog", "%s: executes cleanly and has the period column"
                % label, not run_errs and present,
                "errors=%s column=%s" % (run_errs[:2],
                                         "present" if present else "missing"))
        if present:
            out, _ = _sqlcmd(server, password, RM_LOG_ROWS_SQL.format(prefix=prefix),
                             database=RM_DB)
            rows = [(plan, period, cat.strip(), ms) for plan, period, cat, ms in
                    re.findall(r"RM_LOG\|(\d+)\|(Yes|No|NULL)\|([^|\r\n]+)\|(\d+)",
                               out)]
            keys = [(plan, period, cat) for plan, period, cat, _ in rows]
            R.check("RegressionLog",
                    "%s: one wait row per plan, period, and category, each with its "
                    "period" % label, bool(rows) and len(keys) == len(set(keys))
                    and all(period != "NULL" for _, period, _ in keys),
                    "rows=%s" % keys)
            got_lock = {period: ms for plan, period, cat, ms in rows
                        if plan == q1 and cat == "Lock"}
            R.check("RegressionLog",
                    "%s: rm_q1 Lock wait per period matches Query Store" % label,
                    got_lock.get("Yes") == str(lock_ms("Yes"))
                    and got_lock.get("No") == str(lock_ms("No")),
                    "got=%s expected Yes=%d No=%d" % (got_lock, lock_ms("Yes"),
                                                      lock_ms("No")))
        R.check("RegressionLog", "%s: WaitStatsTotal has the period column" % label,
                total_present,
                "column=%s" % ("present" if total_present else "missing"))
        if total_present:
            out, _ = _sqlcmd(server, password,
                             RM_LOG_TOTAL_ROWS_SQL.format(prefix=prefix), database=RM_DB)
            got = {}
            for period, cat, ms in re.findall(
                    r"RM_TOT\|(Yes|No|NULL)\|([^|\r\n]+)\|(\d+)", out):
                if cat.strip() == "Lock":
                    got.setdefault(period, []).append(ms)
            expected = {p: lock_ms(p, q1) + lock_ms(p, q3) for p in ("Yes", "No")}
            R.check("RegressionLog",
                    "%s: WaitStatsTotal has one Lock row per period, matching Query "
                    "Store" % label,
                    sorted(got) == ["No", "Yes"]
                    and all(got[p] == [str(n)] for p, n in expected.items()),
                    "got=%s expected=%s" % (got, expected))


# ---------------------------------------------------------------------------
# @plan_parsing
#
# One extra result set of plan findings, opt-in. The fixture is its own scratch
# database so the 1,000,000 row table does not slow the groups above. Every
# fixture query carries a /*pp_...*/ marker comment right after its first
# keyword (Query Store drops comments in front of the statement for
# sp_executesql and simple-parameterized queries), and the group finds each
# query_id by that marker, then asks sp_QuickieStore about exactly those ids.
#
# Rules not covered here, and why:
#   15 remote query        needs a linked server; no reliable loopback on a
#                          Linux container (no OLE DB provider)
#   17 Standard Edition    needs Standard Edition; CI and the lab run Developer
#   19 long compile        needs a compile of 1 second or more, which is not
#                          reproducible across machines
# ---------------------------------------------------------------------------
PP_DB = TEST_DB + "_pp"

PP_COLUMNS = ["database_name", "query_id", "plan_id", "rule_id", "rule_name",
              "finding", "object_name", "node_ids"]

PP_FIXTURE_SQL = """
SET NOCOUNT ON;
IF DB_ID(N'{db}') IS NOT NULL
BEGIN
    ALTER DATABASE {db} SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE {db};
END;
CREATE DATABASE {db};
ALTER DATABASE {db} SET QUERY_STORE = ON
    (OPERATION_MODE = READ_WRITE, DATA_FLUSH_INTERVAL_SECONDS = 60,
     INTERVAL_LENGTH_MINUTES = 1, QUERY_CAPTURE_MODE = ALL);
""".format(db=PP_DB)

# Objects. Row counts matter: the scan rules (9, 18) read the 1,000,000 row
# TableCardinality of pp_big; the rest only need enough rows for a real plan.
PP_OBJECTS_SQL = """
SET NOCOUNT ON;
DECLARE @tries integer = 0;
WHILE @tries < 30
AND   NOT EXISTS (SELECT 1/0 FROM sys.database_query_store_options AS dqso
                  WHERE dqso.actual_state_desc = N'READ_WRITE')
BEGIN
    WAITFOR DELAY '00:00:01';
    SET @tries += 1;
END;

/* one shared narrow 1,000,000 row table, built set-based */
CREATE TABLE dbo.pp_big
(
    id integer NOT NULL PRIMARY KEY CLUSTERED,
    k integer NOT NULL,
    pad char(20) NOT NULL
);

INSERT dbo.pp_big WITH (TABLOCK) (id, k, pad)
SELECT x.n, x.n % 1000, 'x'
FROM
(
    SELECT TOP (1000000) n = ROW_NUMBER() OVER (ORDER BY (SELECT NULL))
    FROM sys.all_columns AS ac1 CROSS JOIN sys.all_columns AS ac2
) AS x;

/* 100,000 rows: nonclustered index on a only, nullable n, b has few values */
CREATE TABLE dbo.pp_small
(
    id integer NOT NULL PRIMARY KEY CLUSTERED,
    a integer NOT NULL,
    b integer NOT NULL,
    c varchar(100) NOT NULL,
    n integer NULL
);

INSERT dbo.pp_small WITH (TABLOCK) (id, a, b, c, n)
SELECT x.n, x.n % 1000, x.n % 7, REPLICATE('c', 50),
       CASE WHEN x.n % 10 = 0 THEN NULL ELSE x.n % 500 END
FROM
(
    SELECT TOP (100000) n = ROW_NUMBER() OVER (ORDER BY (SELECT NULL))
    FROM sys.all_columns AS ac1 CROSS JOIN sys.all_columns AS ac2
) AS x;

CREATE INDEX ix_a ON dbo.pp_small (a);

/* a heap with no index at all: the inner side of the eager spool query */
CREATE TABLE dbo.pp_heap
(
    a integer NOT NULL,
    b integer NOT NULL,
    c varchar(100) NOT NULL
);

INSERT dbo.pp_heap WITH (TABLOCK) (a, b, c)
SELECT x.n % 5000, 1, REPLICATE('h', 50)
FROM
(
    SELECT TOP (50000) n = ROW_NUMBER() OVER (ORDER BY (SELECT NULL))
    FROM sys.all_columns AS ac1 CROSS JOIN sys.all_columns AS ac2
) AS x;

/* a two row outer table: forced nested loops runs the big scan once per row */
CREATE TABLE dbo.pp_outer (a integer NOT NULL);
INSERT dbo.pp_outer (a) VALUES (1), (2);

/* varchar column on a SQL collation, indexed: nvarchar parameters convert it */
CREATE TABLE dbo.pp_str
(
    id integer NOT NULL PRIMARY KEY CLUSTERED,
    code varchar(20) COLLATE SQL_Latin1_General_CP1_CI_AS NOT NULL,
    pad char(100) NOT NULL
);

INSERT dbo.pp_str WITH (TABLOCK) (id, code, pad)
SELECT x.n, CONVERT(varchar(20), x.n), 'p'
FROM
(
    SELECT TOP (50000) n = ROW_NUMBER() OVER (ORDER BY (SELECT NULL))
    FROM sys.all_columns AS ac1 CROSS JOIN sys.all_columns AS ac2
) AS x;

CREATE INDEX ix_code ON dbo.pp_str (code);

/* five nonclustered indexes plus the clustered key: one insert maintains six */
CREATE TABLE dbo.pp_wide
(
    id integer NOT NULL PRIMARY KEY CLUSTERED,
    c1 integer NOT NULL,
    c2 integer NOT NULL,
    c3 integer NOT NULL,
    c4 integer NOT NULL,
    c5 integer NOT NULL
);

CREATE INDEX ix1 ON dbo.pp_wide (c1);
CREATE INDEX ix2 ON dbo.pp_wide (c2);
CREATE INDEX ix3 ON dbo.pp_wide (c3);
CREATE INDEX ix4 ON dbo.pp_wide (c4);
CREATE INDEX ix5 ON dbo.pp_wide (c5);

/* the missing index query's table: unindexed, selective lookups */
CREATE TABLE dbo.pp_mi
(
    id integer NOT NULL PRIMARY KEY CLUSTERED,
    v integer NOT NULL,
    w integer NOT NULL,
    pad char(200) NOT NULL
);

INSERT dbo.pp_mi WITH (TABLOCK) (id, v, w, pad)
SELECT x.n, x.n, 1, 'm'
FROM
(
    SELECT TOP (20000) n = ROW_NUMBER() OVER (ORDER BY (SELECT NULL))
    FROM sys.all_columns AS ac1 CROSS JOIN sys.all_columns AS ac2
) AS x;

/* a scalar UDF that cannot be inlined (GETDATE), and a multi-statement TVF */
EXECUTE (N'CREATE FUNCTION dbo.pp_udf (@a integer) RETURNS integer AS BEGIN RETURN @a + DATEPART(SECOND, GETDATE()); END;');
EXECUTE (N'CREATE FUNCTION dbo.pp_mstvf () RETURNS @t TABLE (a integer NOT NULL) AS BEGIN INSERT @t (a) VALUES (1), (2), (3); RETURN; END;');
"""

# The workload. Results go into variables so the output stays small. Each
# statement is its own Query Store query.
PP_WORKLOAD_SQL = """
SET NOCOUNT ON;
DECLARE @i integer, @j integer, @c bigint, @s varchar(100);

/* 4: key lookup that applies its own predicate (b) */
EXECUTE sys.sp_executesql N'SELECT /*pp_r4*/ s.id, s.c FROM dbo.pp_small AS s WHERE s.a = @p AND s.b = @q;', N'@p integer, @q integer', 5, 3;

/* 5: NOT IN against a nullable column */
SELECT /*pp_r5*/ @i = s.id FROM dbo.pp_small AS s WHERE s.a NOT IN (SELECT s2.n FROM dbo.pp_small AS s2 WHERE s2.b = 3);

/* 6: nvarchar parameter against an indexed varchar column */
EXECUTE sys.sp_executesql N'SELECT /*pp_r6*/ s.id, s.pad FROM dbo.pp_str AS s WHERE s.code = @p;', N'@p nvarchar(20)', N'123';

/* 8: a filter that has to wait for the outer join. The OR with a column from
   the other side keeps it a Filter. A bare IS NULL on the inner side becomes an
   anti semi join on SQL Server 2025 and the Filter is gone. */
SELECT /*pp_r8*/ @i = s.id FROM dbo.pp_small AS s LEFT JOIN dbo.pp_heap AS h ON h.a = s.a WHERE h.b IS NULL OR s.b = 3;

/* 3: UDF that blocks inlining on every version */
SELECT /*pp_r3*/ @i = s.id, @j = dbo.pp_udf(s.a) FROM dbo.pp_small AS s WHERE s.id < 100;

/* 9: residual predicate on a scan of the 1,000,000 row table */
SELECT /*pp_r9*/ @c = COUNT_BIG(*) FROM dbo.pp_big AS b WHERE b.k = 77 OPTION (RECOMPILE);

/* 10: functions and a leading wildcard around columns */
SELECT /*pp_r10*/ @i = s.id FROM dbo.pp_small AS s WHERE ABS(s.b) = 5;
SELECT /*pp_r10b*/ @i = s.id FROM dbo.pp_small AS s WHERE s.c LIKE '%cc';

/* 11: multi-statement table-valued function */
SELECT /*pp_r11*/ @i = s.id FROM dbo.pp_small AS s JOIN dbo.pp_mstvf() AS f ON f.a = s.b;

/* 12: TopN Sort over a scan */
SELECT /*pp_r12*/ TOP (10) @s = s.c FROM dbo.pp_small AS s ORDER BY s.c;

/* 13: many-to-many merge join (duplicate a values on both sides) */
SELECT /*pp_r13*/ @c = SUM(CONVERT(bigint, x.id) * y.id) FROM dbo.pp_small AS x JOIN dbo.pp_small AS y ON y.a = x.a WHERE x.id < 3000 AND y.id < 3000 OPTION (MERGE JOIN);

/* 1: correlated subquery against a heap under forced nested loops */
SELECT /*pp_r1*/ @i = s.id, @j = (SELECT MAX(h.b) FROM dbo.pp_heap AS h WHERE h.a = s.a) FROM dbo.pp_small AS s WHERE s.id < 2000 OPTION (LOOP JOIN);

/* 18: the 1,000,000 row scan on the inner side of nested loops. On a small
   machine (4 cores, 1 GB: the CI containers) the optimizer puts a lazy Table
   Spool over the scan; trace flag 8690 turns the performance spool off, and
   FORCE ORDER and MAXDOP 1 keep the join order and the serial shape. */
SELECT /*pp_r18*/ @c = SUM(CONVERT(bigint, b.id) * o.a) FROM dbo.pp_outer AS o JOIN dbo.pp_big AS b ON b.k = o.a OPTION (LOOP JOIN, FORCE ORDER, MAXDOP 1, QUERYTRACEON 8690);

/* 18, unpinned: the same query with nothing but LOOP JOIN. Whatever shape the
   hardware gives (the scan directly under the join, or under a chain of spools
   and compute scalars), rule 18 has to find it. */
SELECT /*pp_r18u*/ @c = SUM(CONVERT(bigint, b.id) * o.a) FROM dbo.pp_outer AS o JOIN dbo.pp_big AS b ON b.k = o.a OPTION (LOOP JOIN);

/* 16: one insert into a table with six indexes */
INSERT /*pp_r16*/ dbo.pp_wide (id, c1, c2, c3, c4, c5) SELECT TOP (1) 2, 1, 1, 1, 1, 1 FROM sys.objects AS o OPTION (RECOMPILE);

/* 2: serial because the text says MAXDOP 1, with well over a second of CPU:
   about 150 million rows go through a hash join */
SELECT /*pp_r2*/ @c = SUM(CONVERT(bigint, b1.id) * b2.id) FROM dbo.pp_big AS b1 JOIN dbo.pp_big AS b2 ON b2.k = b1.k WHERE b2.id < 150000 OPTION (MAXDOP 1);

/* 2, negative: serial for the same reason but cheap */
SELECT /*pp_r2cheap*/ @c = COUNT_BIG(*) FROM dbo.pp_small AS s WHERE s.b = 3 OPTION (MAXDOP 1);

/* clean: a primary key seek, nothing to find */
EXECUTE sys.sp_executesql N'SELECT /*pp_clean*/ s.c FROM dbo.pp_small AS s WHERE s.id = @i;', N'@i integer', 7;

/* 7: a small query that asks for an index, run 1,100 times. Cheap per run, so
   only the executions per day gate can let it through. The join keeps the plan
   from being trivial (trivial plans carry no missing index request). */
SET @i = 0;
WHILE @i < 1100
BEGIN
    SELECT /*pp_r7*/ @j = m.id FROM dbo.pp_mi AS m JOIN dbo.pp_outer AS o ON o.a = m.w WHERE m.v = @i;
    SET @i += 1;
END;
"""

# Fixtures for the review findings. Each marker is the query the finding was
# reproduced with; the assertions are in plan_parsing_tests.
PP_REVIEW_OBJECTS_SQL = """
SET NOCOUNT ON;
/* a two row table with a key: a keyset cursor needs a unique key on every table */
CREATE TABLE dbo.pp_nl (a integer NOT NULL PRIMARY KEY CLUSTERED);
INSERT dbo.pp_nl (a) VALUES (1), (2);

/* NOT IN: a primary key against a nullable, indexed foreign key. The IS NULL test
   of the null handling is the seek itself (or its residual predicate). */
CREATE TABLE dbo.pp_pk (id integer NOT NULL PRIMARY KEY CLUSTERED);
CREATE TABLE dbo.pp_fk (id integer NOT NULL PRIMARY KEY CLUSTERED, pk_id integer NULL);
INSERT dbo.pp_pk WITH (TABLOCK) (id)
SELECT TOP (5000) ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) FROM sys.all_columns AS ac1;
INSERT dbo.pp_fk WITH (TABLOCK) (id, pk_id)
SELECT p.id, CASE WHEN p.id % 11 = 0 THEN NULL ELSE p.id % 400 + 1 END FROM dbo.pp_pk AS p;
CREATE INDEX ix_fk_pk ON dbo.pp_fk (pk_id);

/* a table with three nonclustered indexes: UPDATE ... OPTION (QUERYTRACEON 8790) gets a wide (per index) plan */
CREATE TABLE dbo.pp_upd (id integer NOT NULL PRIMARY KEY CLUSTERED, a integer NOT NULL, b integer NOT NULL, n integer NULL);
INSERT dbo.pp_upd WITH (TABLOCK) (id, a, b, n)
SELECT TOP (50000) ROW_NUMBER() OVER (ORDER BY (SELECT NULL)), ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) % 1000, ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) % 7,
       CASE WHEN ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) % 10 = 0 THEN NULL ELSE ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) % 500 END
FROM sys.all_columns AS ac1 CROSS JOIN sys.all_columns AS ac2;
CREATE INDEX ix_a ON dbo.pp_upd (a);
CREATE INDEX ix_b ON dbo.pp_upd (b);
CREATE INDEX ix_n ON dbo.pp_upd (n);

/* missing index columns with XML characters, a space, a comma and brackets in their names */
CREATE TABLE dbo.pp_mix
(
    id integer NOT NULL PRIMARY KEY CLUSTERED,
    [R&D] integer NOT NULL,
    [a<b>, c] integer NOT NULL,
    [x]] [y] integer NOT NULL,
    w integer NOT NULL,
    pad char(200) NOT NULL
);
INSERT dbo.pp_mix WITH (TABLOCK) (id, [R&D], [a<b>, c], [x]] [y], w, pad)
SELECT TOP (20000) ROW_NUMBER() OVER (ORDER BY (SELECT NULL)), ROW_NUMBER() OVER (ORDER BY (SELECT NULL)),
       ROW_NUMBER() OVER (ORDER BY (SELECT NULL)), 1, 1, 'm'
FROM sys.all_columns AS ac1 CROSS JOIN sys.all_columns AS ac2;

/* a procedure whose only plan statement is an IF condition */
EXECUTE (N'CREATE PROCEDURE dbo.pp_ifproc AS BEGIN IF /*pp_cond*/ EXISTS (SELECT 1/0 FROM dbo.pp_small AS s WHERE s.a = 5) SELECT 1; END;');
"""

PP_REVIEW_SQL = """
SET NOCOUNT ON;
DECLARE @i integer, @j integer, @c bigint, @s varchar(100), @a integer;

/* 1: an eager spool that seeks a range on one column and an equality on another,
   and returns a computed column. The key list is range columns twice, no
   commas, and Expr columns in the include list, before the fix. */
SELECT /*pp_r1b*/ @c = SUM(x.c) FROM dbo.pp_small AS o CROSS APPLY (SELECT c = SUM(h.w2) FROM (SELECT h.a, h.b, w2 = LEN(h.c) FROM dbo.pp_heap AS h) AS h WHERE h.a >= o.a AND h.a < o.a + 3 AND h.b = o.b) AS x WHERE o.id < 2000 OPTION (LOOP JOIN);

/* 4: a key lookup that fetches two columns (c and n) and applies a predicate */
EXECUTE sys.sp_executesql N'SELECT /*pp_r4b*/ s.id, s.c, s.n FROM dbo.pp_small AS s WHERE s.a = @p AND s.b = @q;', N'@p integer, @q integer', 5, 3;

/* 4: a self-join lookup. Its predicate compares the looked-up column n with a column of the outer
   alias (o.b), which is an outer row value: the finding must list n and not b */
SELECT /*pp_r4self*/ @c = SUM(LEN(s.c)) FROM dbo.pp_small AS o JOIN dbo.pp_small AS s WITH (INDEX (ix_a)) ON s.a = o.a AND s.n <> o.b WHERE o.id < 30 OPTION (LOOP JOIN, FORCE ORDER);

/* 5, negative: NOT IN over NOT NULL keys, with an unrelated IS NULL filter */
SELECT /*pp_r5nn*/ @i = s.id FROM dbo.pp_small AS s WHERE s.n IS NULL AND s.id NOT IN (SELECT s2.id FROM dbo.pp_small AS s2 WHERE s2.b = 3) OPTION (LOOP JOIN);

/* 5, negative: NOT EXISTS whose subquery has an unrelated IS NULL */
SELECT /*pp_r5ne*/ @i = s.id FROM dbo.pp_small AS s WHERE NOT EXISTS (SELECT 1/0 FROM dbo.pp_small AS s2 WHERE s2.a = s.a AND s2.b = 3 AND s2.n IS NULL) OPTION (LOOP JOIN);

/* 5, positive: <> ALL over a nullable column has the same meaning as NOT IN
   and the same plan with the null handling. Rule 5 reads the plan, not the
   query text, so it fires. */
SELECT /*pp_r5c*/ @i = s.id FROM dbo.pp_small AS s WHERE s.a <> ALL (SELECT s2.n FROM dbo.pp_small AS s2 WHERE s2.b = 3);

/* 5, positive: a NOT NULL primary key NOT IN a nullable foreign key. The IS NULL
   test is the index seek on pk_id (r5pk) or the seek's residual predicate (r5pk2). */
SELECT /*pp_r5pk*/ @i = p.id FROM dbo.pp_pk AS p WHERE p.id NOT IN (SELECT f.pk_id FROM dbo.pp_fk AS f);
SELECT /*pp_r5pk2*/ @i = p.id FROM dbo.pp_pk AS p WHERE p.id NOT IN (SELECT f.pk_id FROM dbo.pp_fk AS f WHERE f.id > 100);

/* 5, negative: NOT EXISTS with a time range on a nullable column. The anti join
   reads n IS NULL and compares n with >, never with =. */
SELECT /*pp_r5tr*/ @i = s.id FROM dbo.pp_small AS s WHERE s.id < 3000 AND NOT EXISTS (SELECT 1/0 FROM dbo.pp_small AS s2 WHERE s2.a = s.a AND s2.b <= s.b AND (s2.n IS NULL OR s2.n > s.b)) OPTION (HASH JOIN);

/* 5, negative: a hand-written wildcard (n = b OR n IS NULL) is the same shape in
   the plan as a correlated NOT IN. Only the query text tells them apart. */
SELECT /*pp_r5wild*/ @i = s.id FROM dbo.pp_small AS s WHERE s.id < 3000 AND NOT EXISTS (SELECT 1/0 FROM dbo.pp_small AS s2 WHERE s2.a = s.a AND (s2.n = s.b OR s2.n IS NULL)) OPTION (HASH JOIN);

/* 10: a table variable column under a function. The column has no database in the plan. */
DECLARE @tv TABLE (a integer NOT NULL PRIMARY KEY, k integer NOT NULL);
INSERT @tv (a, k) SELECT p.id, p.id % 7 FROM dbo.pp_pk AS p;
SELECT /*pp_r10tv*/ @i = t.a FROM @tv AS t WHERE ABS(t.k) = 3 OPTION (RECOMPILE);

/* 10: the inner scan's predicate wraps the outer row's column only, first from
   another table, then from another alias of the same table. An index on b can seek. */
SELECT /*pp_r10out*/ @c = COUNT_BIG(*) FROM dbo.pp_outer AS o CROSS APPLY (SELECT TOP (1) s.id FROM dbo.pp_small AS s WHERE s.b = ABS(o.a) ORDER BY s.c) AS x OPTION (LOOP JOIN, FORCE ORDER, MAXDOP 1, QUERYTRACEON 8690);
SELECT /*pp_r10self*/ @c = COUNT_BIG(*) FROM dbo.pp_small AS o CROSS APPLY (SELECT TOP (1) s.id FROM dbo.pp_small AS s WHERE s.b = ABS(o.b) ORDER BY s.c) AS x WHERE o.id < 3 OPTION (LOOP JOIN, FORCE ORDER, MAXDOP 1, QUERYTRACEON 8690);

/* 10, positive: the inner scan of a self join wraps its own column */
SELECT /*pp_r10own*/ @c = COUNT_BIG(*) FROM dbo.pp_small AS o CROSS APPLY (SELECT TOP (1) s.id FROM dbo.pp_small AS s WHERE ABS(s.b) = o.b ORDER BY s.c) AS x WHERE o.id < 3 OPTION (LOOP JOIN, FORCE ORDER, MAXDOP 1, QUERYTRACEON 8690);

/* 10, positive: a permanent table with no alias */
SELECT /*pp_r10na*/ TOP (1) @i = pp_small.id FROM dbo.pp_small WHERE ABS(pp_small.b) = 5 ORDER BY pp_small.c;

/* 15, negative: a local bulk load reads a Remote Scan on STREAM. The file only
   has to exist and be readable. */
DECLARE @file nvarchar(260) = CASE WHEN @@VERSION LIKE N'%Linux%' THEN N'/etc/hostname' ELSE N'C:\\Windows\\win.ini' END;
DECLARE @bulk nvarchar(1000) = N'SELECT /*pp_r15bulk*/ @c = DATALENGTH(f.BulkColumn) FROM OPENROWSET(BULK N''' + @file + N''', SINGLE_CLOB) AS f;';
EXECUTE sys.sp_executesql @bulk, N'@c bigint OUTPUT', @c OUTPUT;

/* 7: the missing index script for columns whose names need care */
DECLARE @k integer = 0;
WHILE @k < 1100
BEGIN
    SELECT /*pp_r7x*/ @j = m.[x]] [y] FROM dbo.pp_mix AS m JOIN dbo.pp_outer AS o ON o.a = m.w WHERE m.[R&D] = @k AND m.[a<b>, c] = @k AND m.[x]] [y] = 1;
    SET @k += 1;
END;

/* 8, negative: a catalog view has a has_access filter on its base table */
SELECT /*pp_r8cat*/ @i = o.object_id FROM sys.objects AS o WHERE o.name LIKE N'pp_x%';

/* 3: the same UDF under MAXDOP 1. The plan gives MaxDOPSetToOne as the reason, so rule 3
   must not say the function forced the serial plan */
SELECT /*pp_r3m*/ @i = s.id, @j = dbo.pp_udf(s.a) FROM dbo.pp_small AS s WHERE s.id < 100 OPTION (MAXDOP 1);

/* 1: an eager index spool over a table variable. The finding cannot be CREATE INDEX on it */
DECLARE @tv1 TABLE (a integer NOT NULL, b integer NOT NULL);
INSERT @tv1 (a, b) SELECT h.a, h.b FROM dbo.pp_heap AS h;
SELECT /*pp_r1tv*/ @j = MAX(x.m) FROM dbo.pp_small AS s CROSS APPLY (SELECT m = MAX(t.b) FROM @tv1 AS t WHERE t.a = s.a) AS x WHERE s.id < 2000 OPTION (LOOP JOIN, RECOMPILE);

/* 1: the same, but the spool also outputs an nvarchar(max) and an nvarchar(1000) column. Before SQL Server 2019 those
   cannot go in the inline key (Msg 1919 for max, Msg 1945 and then Msg 1946 on insert for the long one) */
DECLARE @tv2 TABLE (a integer NOT NULL, b integer NOT NULL, c nvarchar(max) NULL, w nvarchar(1000) NULL);
INSERT @tv2 (a, b, c, w) SELECT h.a, h.b, REPLICATE(N'c', 10), N'w' FROM dbo.pp_heap AS h;
SELECT /*pp_r1tvmax*/ @j = SUM(LEN(x.c) + LEN(x.w)) FROM dbo.pp_small AS s CROSS APPLY (SELECT t.c, t.w FROM @tv2 AS t WHERE t.a = s.a AND t.b > s.id) AS x WHERE s.id < 2000 OPTION (LOOP JOIN, FORCE ORDER, RECOMPILE);

/* 8, negative: the Filter compares a column with an aggregate (an Expr another operator
   computed), so it cannot move down to the scan */
SELECT /*pp_r8expr*/ @i = s.id FROM dbo.pp_small AS s WHERE s.b <> ISNULL((SELECT MAX(h.b) FROM dbo.pp_heap AS h WHERE h.a = s.a), 0);

/* 8, negative: HAVING, a Filter on the values a Hash Match aggregate computes */
SELECT /*pp_r8hav*/ @i = s.a FROM dbo.pp_small AS s GROUP BY s.a HAVING COUNT_BIG(*) > 50 AND MAX(s.b) > 3;

/* 8, negative: a Filter on ROW_NUMBER(), which a Sequence Project computes */
SELECT /*pp_r8rn*/ @i = d.id FROM (SELECT s.id, rn = ROW_NUMBER() OVER (PARTITION BY s.a ORDER BY s.id) FROM dbo.pp_small AS s) AS d WHERE d.rn = 2;

/* 8, negative: the Filter reads an Expr a Compute Scalar builds from table columns, above a TOP.
   Below the TOP it would change which rows the TOP picks. r8tn has a TopN Sort, r8tc a plain column */
SELECT /*pp_r8cs*/ @s = d.u FROM (SELECT TOP (1000) s.id, u = UPPER(s.c) + CONVERT(varchar(10), s.b * 2) FROM dbo.pp_small AS s ORDER BY s.id) AS d WHERE d.u LIKE 'X%';
SELECT /*pp_r8tn*/ @s = d.u FROM (SELECT TOP (1000) s.id, u = UPPER(s.c) + CONVERT(varchar(10), s.b * 2) FROM dbo.pp_small AS s ORDER BY s.b, s.c) AS d WHERE d.u LIKE 'X%';
SELECT /*pp_r8tc*/ @i = d.id FROM (SELECT TOP (1000) s.id, s.b FROM dbo.pp_small AS s ORDER BY s.id) AS d WHERE d.b = 3;

/* 8, positive: the same Expr with no TOP. The outer join keeps the Filter above it */
SELECT /*pp_r8cn*/ @i = s.id FROM dbo.pp_small AS s LEFT JOIN (SELECT h.id, u = UPPER(h.c) + CONVERT(varchar(10), h.b * 2) FROM dbo.pp_small AS h) AS d ON d.id = s.a WHERE d.u IS NULL OR d.u LIKE 'X%';

/* 8, positive: a TOP on one side of a join does not keep a Filter on the other side's column above the join */
SELECT /*pp_r8tj*/ @i = s.id FROM (SELECT TOP (1000) t.id, t.a FROM dbo.pp_small AS t ORDER BY t.id) AS s LEFT JOIN dbo.pp_small AS d ON d.id = s.a WHERE d.b IS NULL OR d.b = 3;

/* 8, negative: a mixed predicate, a window aggregate and a column that is not in its PARTITION BY.
   The column part cannot filter earlier, as the window counts the rows it would drop */
SELECT /*pp_r8mix*/ @i = d.id FROM (SELECT s.id, s.b, cnt = COUNT_BIG(*) OVER (PARTITION BY s.a) FROM dbo.pp_small AS s) AS d WHERE d.b = 3 AND d.cnt > 2;

/* 8, negative: a wide (per index) UPDATE. The optimizer adds a Filter over the Split (and over a Table Spool that
   reads the Split's spool) to test whether the index key changed; there is no earlier place for it */
UPDATE /*pp_r8upd*/ dbo.pp_upd SET b = 1 WHERE a < 800 AND n IS NULL OPTION (QUERYTRACEON 8790);

/* 8, negative: the Filter reads the probe result of a semi join (EXISTS inside a CASE), which only the join makes.
   The default plan is a Merge Join (the probe Expr is only in its OutputList); LOOP JOIN gives a Nested Loops
   (ProbeColumn) */
SELECT /*pp_r8semi*/ @i = s.id FROM dbo.pp_small AS s WHERE CASE WHEN EXISTS (SELECT 1/0 FROM dbo.pp_heap AS h WHERE h.a = s.a AND h.b = 1) THEN s.b ELSE 0 END = 3;
SELECT /*pp_r8semiL*/ @i = s.id FROM dbo.pp_small AS s WHERE CASE WHEN EXISTS (SELECT 1/0 FROM dbo.pp_heap AS h WHERE h.a = s.a AND h.b = 1) THEN s.b ELSE 0 END = 3 OPTION (LOOP JOIN);

/* 8, positive: the Filter compares a table column with a value from a VALUES list (UnionNNNN, which a Constant Scan
   outputs and the joins above only pass up). It is a late Filter over the eager index spool, so rule 8 still fires. */
SELECT /*pp_r8val*/ @c = MAX(y.c) FROM (SELECT c = (SELECT COUNT_BIG(*) FROM dbo.pp_heap AS h WHERE h.a >= d.d AND h.b >= r.r) FROM (VALUES (1),(2),(3),(4),(5),(6),(7),(8),(9),(10),(11),(12),(13),(14),(15),(16),(17),(18),(19),(20),(21),(22),(23),(24)) AS d (d) CROSS JOIN (VALUES (1),(2),(3),(4),(5),(6),(7),(8),(9),(10),(11),(12),(13),(14),(15),(16),(17),(18),(19),(20),(21),(22),(23),(24)) AS r (r)) AS y OPTION (LOOP JOIN);

/* 0, negative: a plan that is only an IF condition */
EXECUTE dbo.pp_ifproc;
"""

# Rule 8 on a batch mode Window Aggregate: COUNT_BIG(*) OVER (...) has no DefinedValue, so its
# Expr is defined nowhere. Batch mode on rowstore needs compatibility level 150 and up (SQL Server 2019+).
# The partition is the constant pad column, so the filter on k cannot move below the window.
PP_BATCH_SQL = """
SET NOCOUNT ON;
DECLARE @i integer;
SELECT /*pp_r8bat*/ @i = d.id FROM (SELECT b.id, b.k, cnt = COUNT_BIG(*) OVER (PARTITION BY b.pad) FROM dbo.pp_big AS b) AS d WHERE d.k = 3 OR d.cnt > 50;
SELECT /*pp_r8bat2*/ @i = d.id FROM (SELECT b.id, b.k, cnt = COUNT_BIG(*) OVER (PARTITION BY b.pad) FROM dbo.pp_big AS b) AS d WHERE d.k = 3 AND d.cnt > 50;
"""

# Cursors, each its own batch: a STATIC and a KEYSET cursor over a join. The
# population and the fetch phases each number their operators from 0.
PP_CURSOR_SQL = """
SET NOCOUNT ON;
DECLARE @c integer;
DECLARE cs CURSOR LOCAL STATIC FOR SELECT /*pp_curs*/ s.id FROM dbo.pp_small AS s JOIN dbo.pp_heap AS h ON h.a = s.a WHERE s.a = 5 AND h.b = 1;
OPEN cs; FETCH NEXT FROM cs INTO @c; CLOSE cs; DEALLOCATE cs;
DECLARE ck CURSOR LOCAL KEYSET FOR SELECT /*pp_curk*/ s.id FROM dbo.pp_small AS s JOIN dbo.pp_str AS t ON t.id = s.id WHERE s.a = 5 AND s.b = 3 AND t.pad = 'p';
OPEN ck; FETCH NEXT FROM ck INTO @c; CLOSE ck; DEALLOCATE ck;
/* A DYNAMIC cursor has no populate step; its fetch step scans the table for the next row. The
   hashes make that scan cost well over a second of CPU, and the fetch step of every KEYSET and
   DYNAMIC cursor says NonParallelizableIntrinsicFunction, so rule 2 has to ignore it. */
DECLARE cd CURSOR LOCAL DYNAMIC FOR SELECT /*pp_curd*/ b.id FROM dbo.pp_big AS b WHERE HASHBYTES('SHA2_512', b.pad + CONVERT(varchar(20), b.id)) = 0x01 OR HASHBYTES('SHA2_512', CONVERT(varchar(20), b.k) + b.pad) = 0x02 OR HASHBYTES('SHA2_512', b.pad + CONVERT(varchar(20), b.k + b.id)) = 0x03 OR HASHBYTES('SHA2_512', CONVERT(varchar(20), b.id - b.k) + b.pad) = 0x04;
OPEN cd; FETCH NEXT FROM cd INTO @c; CLOSE cd; DEALLOCATE cd;
DECLARE cn CURSOR LOCAL KEYSET FOR SELECT /*pp_curn*/ b.id FROM dbo.pp_nl AS o JOIN dbo.pp_big AS b ON b.k = o.a OPTION (LOOP JOIN, FORCE ORDER, MAXDOP 1, QUERYTRACEON 8690);
OPEN cn; FETCH NEXT FROM cn INTO @c; CLOSE cn; DEALLOCATE cn;
"""

# Rule 2, MaxDOPSetToOne from the database scoped MAXDOP: the setting is 1 for
# this query's compile and put back afterward. About 150 million rows go
# through a hash join, as in r2.
PP_MAXDOP_COMMENT_SQL = """
SET NOCOUNT ON;
DECLARE @c bigint;
SELECT /*pp_r2c*/ @c = SUM(CONVERT(bigint, b1.id) * b2.id) FROM dbo.pp_big AS b1 JOIN dbo.pp_big AS b2 ON b2.k = b1.k WHERE b2.id < 150000;
"""

# Rule 14: a table variable compiled for one row only counts below compat 150,
# so the "old" query compiles at 140 and the "new" one at the server default.
PP_TABLEVAR_SQL = """
SET NOCOUNT ON;
DECLARE @t TABLE (a integer NOT NULL);
DECLARE @c bigint;
INSERT @t (a) VALUES (1);
SELECT /*pp_{tag}*/ @c = COUNT_BIG(*) FROM dbo.pp_small AS s JOIN @t AS t ON t.a = s.a;
"""

# Rule 0: 130 joins forced into one left-deep chain nest the plan XML past the
# 128 level limit, so it will not convert to xml. No row ever matches, so the
# first join comes back empty and the rest of the chain never runs.
PP_DEEP_SQL = ("SET NOCOUNT ON; DECLARE @i integer; SELECT /*pp_r0*/ @i = s0.a "
               "FROM dbo.pp_outer AS s0 %s OPTION (FORCE ORDER, LOOP JOIN);")

# (rule_id, rule_name, marker): each is asserted for its fixture query
PP_RULE_CASES = [
    (1, "eager index spool", "r1"),
    (2, "serial plan", "r2"),
    (3, "scalar UDF", "r3"),
    (4, "lookup with predicate", "r4"),
    (5, "NOT IN on nullable column", "r5"),
    (6, "implicit conversion prevents seek", "r6"),
    (7, "missing index request", "r7"),
    (8, "late filter", "r8"),
    (9, "scan with residual predicate", "r9"),
    (10, "non-SARGable predicate", "r10"),
    (10, "non-SARGable predicate", "r10b"),
    (11, "table-valued function", "r11"),
    (12, "TOP over scan", "r12"),
    (13, "many-to-many merge join", "r13"),
    (16, "wide DML", "r16"),
    (18, "scan on inner side of nested loops", "r18"),
    (18, "scan on inner side of nested loops", "r18u"),
]


def pp_markers(server, password):
    """Fixture marker -> query_id, from the scratch database's Query Store."""
    out, _ = _sqlcmd(
        server, password,
        "SET NOCOUNT ON; SELECT q.query_id, "
        "SUBSTRING(t.query_sql_text, CHARINDEX(N'/*pp_', t.query_sql_text) + 5, "
        "CHARINDEX(N'*/', t.query_sql_text) - CHARINDEX(N'/*pp_', t.query_sql_text) - 5) "
        "FROM sys.query_store_query AS q "
        "JOIN sys.query_store_query_text AS t ON t.query_text_id = q.query_text_id "
        "WHERE t.query_sql_text LIKE N'%/*pp[_]%*/%' "
        "AND t.query_sql_text NOT LIKE N'%sys.query_store%' "
        "AND t.query_sql_text NOT LIKE N'%CREATE %' "
        "ORDER BY q.query_id;",
        database=PP_DB)
    found = {}
    for line in out.splitlines():
        parts = line.split("\t")
        if len(parts) == 2 and parts[0].strip().isdigit():
            found[parts[1].strip()] = int(parts[0])
    return found


def pp_run(server, password, query_ids, extra="", width=200):
    """Run sp_QuickieStore with @plan_parsing = 1 for exactly these query ids.
    Returns (stdout, findings), findings being one dict per finding row."""
    out, combined = run_qs(
        server, password,
        ", @plan_parsing = 1, @top = 1000, @include_query_ids = '%s'%s"
        % (",".join(str(q) for q in sorted(set(query_ids))), extra),
        timeout=600, database_name=PP_DB, width=width)
    return out, combined, pp_findings(out)


def pp_findings(stdout):
    """Rows of the plan findings result set: everything after its header line
    that begins with the database name and three integers. A finding can run
    over several lines, so continuation lines are skipped, not parsed."""
    header = "\t".join(PP_COLUMNS)
    lines = stdout.splitlines()
    start = next((i for i, l in enumerate(lines) if l.strip() == header), None)
    if start is None:
        return None
    rows = []
    for line in lines[start + 2:]:
        parts = line.split("\t")
        if (len(parts) >= 5 and parts[0] == PP_DB and parts[1].isdigit()
                and parts[2].isdigit() and parts[3].isdigit()):
            rows.append(dict(zip(PP_COLUMNS, parts)))
    return rows


def pp_has(findings, query_id, rule_id):
    return any(f["query_id"] == str(query_id) and f["rule_id"] == str(rule_id)
               for f in findings or [])


def pp_operators(server, password, query_id):
    """The operator list (NodeId PhysicalOp/LogicalOp) of a query's newest
    Query Store plan, on one line. A failed rule check prints it, so the next
    CI failure shows the plan shape the runner actually got."""
    try:
        out, _ = _sqlcmd(
            server, password,
            "SET NOCOUNT ON; SELECT TOP (1) 'OPS:' + ISNULL(STUFF((SELECT '; ' + "
            "CONVERT(varchar(10), r.n.value('@NodeId', 'integer')) + ' ' + "
            "r.n.value('@PhysicalOp', 'varchar(60)') + '/' + "
            "r.n.value('@LogicalOp', 'varchar(60)') "
            "FROM x.x.nodes('//*:RelOp') AS r(n) "
            "ORDER BY r.n.value('@NodeId', 'integer') "
            "FOR XML PATH('')), 1, 2, ''), '(no operators)') "
            "FROM (SELECT TRY_CAST(p.query_plan AS xml) AS x "
            "      FROM sys.query_store_plan AS p WHERE p.query_id = %d "
            "      ORDER BY p.plan_id DESC "
            "      OFFSET 0 ROWS FETCH NEXT 1 ROWS ONLY) AS x;" % int(query_id),
            database=PP_DB)
        m = re.search(r"OPS:(.*)", out)
        return " | plan operators: " + (m.group(1).strip() if m else "(none read)")
    except Exception as ex:  # diagnostics must never fail the run
        return " | plan operators unavailable: %s" % ex


def pp_scan_predicates(server, password, query_id):
    """The predicates of the scans in a query's newest Query Store plan."""
    out, _ = _sqlcmd(
        server, password,
        "SET NOCOUNT ON; WITH XMLNAMESPACES (DEFAULT N'http://schemas.microsoft.com/sqlserver/2004/07/showplan') "
        "SELECT 'PRED:' + r.n.value('(*/Predicate/ScalarOperator/@ScalarString)[1]', 'nvarchar(600)') "
        "FROM (SELECT TOP (1) x = TRY_CAST(p.query_plan AS xml) FROM sys.query_store_plan AS p "
        "WHERE p.query_id = %d ORDER BY p.plan_id DESC) AS x "
        "CROSS APPLY x.x.nodes('//RelOp[@PhysicalOp = (\"Table Scan\", \"Index Scan\", \"Clustered Index Scan\")]') AS r (n);"
        % int(query_id),
        database=PP_DB, width=700)
    return " ".join(re.findall(r"PRED:([^\r\n]*)", out))


def pp_phase_ops(server, password, query_id):
    """The operators of a cursor's newest Query Store plan, by phase:
    {(phase, node_id): physical_op}, phase being populate, fetch or refresh."""
    out, _ = _sqlcmd(
        server, password,
        "SET NOCOUNT ON; WITH XMLNAMESPACES (DEFAULT N'http://schemas.microsoft.com/sqlserver/2004/07/showplan') "
        "SELECT 'PH:' + CASE o.o.value('@OperationType', 'varchar(30)') WHEN 'PopulateQuery' THEN 'populate' "
        "WHEN 'FetchQuery' THEN 'fetch' WHEN 'RefreshQuery' THEN 'refresh' ELSE 'other' END + ':' + "
        "CONVERT(varchar(10), r.n.value('@NodeId', 'integer')) + ':' + r.n.value('@PhysicalOp', 'varchar(60)') "
        "FROM (SELECT TOP (1) x = TRY_CAST(p.query_plan AS xml) FROM sys.query_store_plan AS p "
        "WHERE p.query_id = %d ORDER BY p.plan_id DESC) AS x "
        "CROSS APPLY x.x.nodes('//CursorPlan/Operation') AS o (o) "
        "CROSS APPLY o.o.nodes('QueryPlan//RelOp') AS r (n);" % int(query_id),
        database=PP_DB)
    ops = {}
    for m in re.finditer(r"PH:(\w+):(\d+):([^\r\n]*)", out):
        ops[(m.group(1), int(m.group(2)))] = m.group(3).strip()
    return ops


def pp_node_refs(node_ids):
    """"3 (fetch), 5 (populate) and 2 more" -> [(3, "fetch"), (5, "populate")]"""
    return [(int(n), ph) for n, ph in re.findall(r"(\d+)(?: \((\w+)\))?(?:,|$| and)", node_ids or "")]


PP_BRACKETED = re.compile(r"\[[^\]]+\]")
PP_CREATE_INDEX = re.compile(
    r"CREATE (?:NONCLUSTERED )?INDEX \[[^\]]+\] ON (?:\[[^\]]+\]\.){0,2}\[[^\]]+\] "
    r"\(([^)]*)\)(?: INCLUDE \(([^)]*)\))?;")


def pp_index_problem(finding):
    """What is wrong with the CREATE INDEX in a rule 1 finding, or "" if it is
    fine: key and include columns bracketed and separated by ", ", no column
    twice, no Expr column. Returns (problem, statement)."""
    m = PP_CREATE_INDEX.search(finding)
    if not m:
        return "no well formed CREATE INDEX in: " + finding[:300], ""
    keys = [c.strip() for c in m.group(1).split(",")]
    incl = [c.strip() for c in m.group(2).split(",")] if m.group(2) else []
    for part in keys + incl:
        if not PP_BRACKETED.fullmatch(part):
            return "column %r is not one bracketed name" % part, m.group(0)
        if "expr" in part.lower():
            return "computed column %s in the index" % part, m.group(0)
    if ", ".join(keys) != m.group(1).strip():
        return "key list is not comma separated", m.group(0)
    if incl and ", ".join(incl) != m.group(2).strip():
        return "include list is not comma separated", m.group(0)
    if len(set(keys)) != len(keys):
        return "duplicate key column in " + m.group(1), m.group(0)
    if len(set(incl)) != len(incl) or set(keys) & set(incl):
        return "duplicate include column in " + m.group(2), m.group(0)
    return "", m.group(0)


def pp_sql_errors(text):
    """Errors from the fixture and the runs: severity 11 and up, which takes in
    the syntax errors (level 15) find_sql_errors lets through."""
    if not text:
        return []
    return re.findall(r"Msg (?:\d+, Level 1[1-9]|4060|911)[^\n]*", text)


# The installed procedure with one more statement: the flag, per query
PP_HINT_COPY_SQL = """
SET NOCOUNT ON;
DECLARE @d nvarchar(max), @at bigint;
SELECT @d = m.definition
FROM master.sys.sql_modules AS m
WHERE m.object_id = OBJECT_ID(N'master.dbo.sp_QuickieStore');
/* In front of rule 17's edition test, after the plan facts are filled */
SELECT @at = CHARINDEX(N'IF @pp_engine_edition = 2', @d, CHARINDEX(N'Rule 17: Standard Edition batch mode DOP 2', @d));
SELECT @d = STUFF(@d, @at, 0, N'SELECT N''HINTFLAG|'' + CONVERT(nvarchar(20), pf.query_id) + N''|'' + CONVERT(nchar(1), pf.qs_hint_maxdop_2) FROM #plan_facts AS pf;
');
IF LEFT(LTRIM(@d), 5) = N'ALTER'
BEGIN
    EXECUTE (N'CREATE PROCEDURE dbo.sp_QuickieStore AS RETURN 138;');
END;
EXECUTE (@d);
SELECT 'COPY:' + CONVERT(varchar(10), COUNT_BIG(*))
FROM sys.sql_modules AS m
WHERE m.object_id = OBJECT_ID(N'dbo.sp_QuickieStore')
AND   m.definition LIKE N'%HINTFLAG%';
"""


def pp_variant_hint_tests(server, password, R, G):
    """A MAXDOP 2 hint on a Parameter Sensitive Plan parent counts for its
    variants. The flag only feeds rule 17, which needs Standard Edition, so a
    copy of the installed procedure that also selects the flag is run."""
    out, _ = _sqlcmd(server, password,
                     "SET NOCOUNT ON; SELECT 'MAJOR:' + CONVERT(varchar(10), "
                     "SERVERPROPERTY('ProductMajorVersion'));")
    m = re.search(r"MAJOR:(\d+)", out)
    if not m or int(m.group(1)) < 16:
        return
    out, err = _sqlcmd(
        server, password,
        "SET NOCOUNT ON; ALTER DATABASE CURRENT SET COMPATIBILITY_LEVEL = 160; "
        "CREATE TABLE dbo.pp_skew (k integer NOT NULL, filler char(50) NOT NULL); "
        "INSERT dbo.pp_skew WITH (TABLOCK) (k, filler) "
        "SELECT TOP (300000) 1, 'x' FROM sys.all_columns AS a CROSS JOIN sys.all_columns AS b; "
        "INSERT dbo.pp_skew (k, filler) "
        "SELECT TOP (99) 1 + ROW_NUMBER() OVER (ORDER BY (SELECT NULL)), 'x' FROM sys.all_columns; "
        "CREATE INDEX k ON dbo.pp_skew (k); UPDATE STATISTICS dbo.pp_skew WITH FULLSCAN; "
        "EXECUTE(N'CREATE PROCEDURE dbo.pp_psp @k integer AS "
        "SELECT /* pp_psp */ m = MAX(s.filler) FROM dbo.pp_skew AS s WHERE s.k = @k;');",
        database=PP_DB, timeout=900)
    errs = pp_sql_errors(out + "\n" + err)
    out, err = _sqlcmd(server, password,
                       "SET NOCOUNT ON; EXECUTE dbo.pp_psp @k = 1; EXECUTE dbo.pp_psp @k = 5; "
                       "EXECUTE sys.sp_query_store_flush_db;", database=PP_DB)
    errs += pp_sql_errors(out + "\n" + err)
    out, _ = _sqlcmd(server, password,
                     "SET NOCOUNT ON; SELECT 'VAR:' + CONVERT(varchar(20), v.parent_query_id) + ':' "
                     "+ CONVERT(varchar(20), v.query_variant_query_id) "
                     "FROM sys.query_store_query_variant AS v;", database=PP_DB)
    variants = [(int(p), int(v)) for p, v in re.findall(r"VAR:(\d+):(\d+)", out)]
    R.check(G, "fixture: the query has plan variants", bool(variants) and not errs, str(errs[:2]))
    if not variants:
        return

    out, err = _sqlcmd(server, password, PP_HINT_COPY_SQL, database=PP_DB, timeout=600)
    errs = pp_sql_errors(out + "\n" + err)
    R.check(G, "a copy of the procedure that selects the hint flag is created",
            "COPY:1" in out and not errs, str(errs[:2]) + out[-200:])

    def hint_flags():
        out, _ = _sqlcmd(
            server, password,
            "SET NOCOUNT ON; EXECUTE dbo.sp_QuickieStore @database_name = N'%s', "
            "@plan_parsing = 1, @top = 1000, @include_query_ids = '%s';"
            % (PP_DB, ",".join(str(v) for _, v in variants)),
            database=PP_DB, timeout=600)
        return re.findall(r"HINTFLAG\|\d+\|(\d)", out)

    flags = hint_flags()
    R.check(G, "the variants have no MAXDOP 2 hint before one is set",
            bool(flags) and set(flags) == {"0"}, str(flags))
    out, err = _sqlcmd(server, password,
                       "EXECUTE sys.sp_query_store_set_hints @query_id = %d, "
                       "@query_hints = N'OPTION(MAXDOP 2)';" % variants[0][0], database=PP_DB)
    errs = pp_sql_errors(out + "\n" + err)
    flags = hint_flags()
    R.check(G, "a MAXDOP 2 hint on the parent counts for its variants",
            not errs and bool(flags) and set(flags) == {"1"}, "%s %s" % (flags, errs[:1]))


def plan_parsing_tests(server, password, R):
    """@plan_parsing: one extra result set with plan findings, opt-in, normal
    mode only. One fixture query per rule; each rule is asserted for its query,
    clean and below-threshold queries are asserted quiet, the column list is
    pinned, the off state is asserted silent, and each rejected combination is
    asserted to raise."""
    G = "PlanParsing"
    try:
        out, err = _sqlcmd(server, password, PP_FIXTURE_SQL)
        errs = pp_sql_errors(out + "\n" + err)
        R.check(G, "scratch database created with Query Store on",
                not errs, str(errs))
        if errs:
            return
        out, err = _sqlcmd(server, password, PP_OBJECTS_SQL, database=PP_DB,
                           timeout=900)
        errs = pp_sql_errors(out + "\n" + err)
        R.check(G, "objects built", not errs, str(errs[:2]))
        if errs:
            return

        # Default compat for new databases on this server (model's level)
        out, _ = _sqlcmd(server, password,
                         "SET NOCOUNT ON; SELECT 'COMPAT:' + CONVERT(varchar(10), "
                         "d.compatibility_level) FROM sys.databases AS d "
                         "WHERE d.name = N'model';")
        m = re.search(r"COMPAT:(\d+)", out)
        default_compat = int(m.group(1)) if m else 140

        out, err = _sqlcmd(server, password, PP_WORKLOAD_SQL, database=PP_DB,
                           timeout=900)
        errs = pp_sql_errors(out + "\n" + err)
        R.check(G, "workload ran", not errs, str(errs[:2]))
        if errs:
            return

        # Rule 14 needs a plan compiled below compat 150. Compile the "old"
        # query at 140; compile a "new" one at the server default too, when the
        # default is 150 or higher, for the negative case.
        _sqlcmd(server, password,
                "ALTER DATABASE %s SET COMPATIBILITY_LEVEL = 140;" % PP_DB)
        out, err = _sqlcmd(server, password,
                           PP_TABLEVAR_SQL.format(tag="r14old"), database=PP_DB)
        errs = pp_sql_errors(out + "\n" + err)
        _sqlcmd(server, password,
                "ALTER DATABASE %s SET COMPATIBILITY_LEVEL = %d;"
                % (PP_DB, default_compat))
        if default_compat >= 150:
            out, err = _sqlcmd(server, password,
                               PP_TABLEVAR_SQL.format(tag="r14new"), database=PP_DB)
            errs += pp_sql_errors(out + "\n" + err)
        R.check(G, "table variable queries ran", not errs, str(errs[:2]))

        # Fixtures for the review findings. Rule 2's MaxDOPSetToOne case needs a
        # serial plan from a database scoped MAXDOP of 1 at compile time.
        errs = []
        for sql in (PP_REVIEW_OBJECTS_SQL, PP_REVIEW_SQL, PP_CURSOR_SQL):
            out, err = _sqlcmd(server, password, sql, database=PP_DB, timeout=900)
            errs += pp_sql_errors(out + "\n" + err)
        if default_compat >= 150:
            out, err = _sqlcmd(server, password, PP_BATCH_SQL, database=PP_DB, timeout=900)
            errs += pp_sql_errors(out + "\n" + err)
        _sqlcmd(server, password,
                "ALTER DATABASE SCOPED CONFIGURATION SET MAXDOP = 1;", database=PP_DB)
        out, err = _sqlcmd(server, password, PP_MAXDOP_COMMENT_SQL,
                           database=PP_DB, timeout=900)
        errs += pp_sql_errors(out + "\n" + err)
        _sqlcmd(server, password,
                "ALTER DATABASE SCOPED CONFIGURATION SET MAXDOP = 0;", database=PP_DB)
        R.check(G, "review fixture queries ran", not errs, str(errs[:2]))

        # Rule 0, first form: a plan too deeply nested to convert to xml.
        joins = " ".join("JOIN dbo.pp_outer AS s%d ON s%d.a = s%d.a + 100"
                         % (n, n, n - 1) for n in range(1, 131))
        out, err = _sqlcmd(server, password, PP_DEEP_SQL % joins,
                           database=PP_DB, timeout=600)
        R.check(G, "too-deep plan query ran",
                not pp_sql_errors(out + "\n" + err),
                str(pp_sql_errors(out + "\n" + err)[:2]))

        _sqlcmd(server, password, "EXECUTE sys.sp_query_store_flush_db;",
                database=PP_DB)
        ids = pp_markers(server, password)
        want = {c[2] for c in PP_RULE_CASES} | {
            "r2cheap", "clean", "r14old", "r0", "r1b", "r4b", "r4self", "r5nn", "r5ne",
            "r5c", "r8cat", "r8expr", "r8hav", "r8rn", "r8cs", "r8tn", "r8tc", "r8cn", "r8tj", "r8mix", "r8upd", "r8semi", "r8semiL", "r8val", "r1tv", "r1tvmax", "r3m", "cond", "curs", "curk", "curn", "curd", "r2c", "r5pk",
            "r5pk2", "r5tr", "r5wild", "r10tv",
            "r10out", "r10self", "r10own", "r10na", "r15bulk", "r7x"}
        missing = sorted(want - set(ids))
        R.check(G, "every fixture query is in Query Store", not missing,
                "missing markers: %s" % missing)
        if missing:
            return

        # A short window so executions per day clears the rule 7 gate.
        # A date without an offset is read as server local time, so ask the
        # server for its own local time two hours ago.
        out, _ = _sqlcmd(server, password,
                         "SET NOCOUNT ON; SELECT 'WIN:' + CONVERT(varchar(19), "
                         "DATEADD(HOUR, -2, SYSDATETIME()), 120);")
        window = re.search(r"WIN:(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d)", out).group(1)
        all_ids = [ids[k] for k in want] + [ids[k] for k in ("r14new", "r8bat", "r8bat2") if k in ids]

        out, combined, found = pp_run(server, password, all_ids,
                                      ", @start_date = '%s'" % window)
        errs = pp_sql_errors(combined)
        R.check(G, "@plan_parsing = 1 executes cleanly", not errs, str(errs[:2]))
        R.check(G, "@plan_parsing = 1 reaches completion", completed(out),
                "footer result set missing")
        R.check(G, "findings result set has the contracted columns, in order",
                found is not None,
                "no result set headed %s" % ", ".join(PP_COLUMNS))
        found = found or []
        R.check(G, "findings result set has rows", len(found) > 0,
                "no finding rows")

        for rule_id, rule_name, marker in PP_RULE_CASES:
            hits = [f for f in found if f["query_id"] == str(ids[marker])
                    and f["rule_id"] == str(rule_id)]
            R.check(G, "rule %d (%s) fires for %s" % (rule_id, rule_name, marker),
                    len(hits) > 0 and all(h["rule_name"] == rule_name for h in hits),
                    ("no row" + pp_operators(server, password, ids[marker]))
                    if not hits else "rule_name was %r" % hits[0]["rule_name"])

        # The output is one row per (plan, rule) by construction (the fold
        # groups on it), so the check that can fail is the fold's content: the
        # same finding text must not be listed twice inside one row.
        def repeated_texts(rows):
            bad = []
            for f in rows:
                parts = re.sub(r" \| and \d+ more$", "", f["finding"]).split(" | ")
                if len(parts) != len(set(parts)):
                    bad.append((f["query_id"], f["rule_id"]))
            return bad
        R.check(G, "no finding text is listed twice in one row",
                len(found) > 0 and not repeated_texts(found),
                "repeated: %s" % repeated_texts(found)[:3])

        # Quiet cases
        R.check(G, "clean primary key seek has no findings",
                len(found) > 0
                and not any(f["query_id"] == str(ids["clean"]) for f in found),
                "findings for the clean query")
        R.check(G, "rule 2 stays quiet below 1,000 ms of CPU (MAXDOP 1, cheap)",
                len(found) > 0 and not pp_has(found, ids["r2cheap"], 2),
                "rule 2 fired")
        R.check(G, "rule 2 leaves the scalar UDF reason to rule 3",
                len(found) > 0 and not pp_has(found, ids["r3"], 2),
                "rule 2 fired for the UDF query")

        # The text of a few findings
        def finding_text(marker, rule_id):
            return next((f["finding"] for f in found
                         if f["query_id"] == str(ids[marker])
                         and f["rule_id"] == str(rule_id)), "")
        R.check(G, "rule 1 finding scripts a CREATE INDEX on the heap",
                "CREATE" in finding_text("r1", 1).upper()
                and "pp_heap" in finding_text("r1", 1),
                finding_text("r1", 1)[:120])
        R.check(G, "rule 3 finding names the function",
                "pp_udf" in finding_text("r3", 3), finding_text("r3", 3)[:120])
        R.check(G, "rule 3 says the UDF forces a serial plan when the plan gives the UDF reason",
                "force a serial plan" in finding_text("r3", 3), finding_text("r3", 3)[:160])
        R.check(G, "rule 3 does not blame the UDF when the plan is serial for MAXDOP 1",
                pp_has(found, ids["r3m"], 3) and "force a serial plan" not in finding_text("r3m", 3),
                finding_text("r3m", 3)[:160])
        R.check(G, "rule 4 finding names the table",
                "pp_small" in finding_text("r4", 4), finding_text("r4", 4)[:120])
        R.check(G, "rule 18 finding does not claim a count of executions",
                "can run again for each row" in finding_text("r18", 18),
                finding_text("r18", 18)[:160])
        R.check(G, "rule 9 finding shows the 1,000,000 row table cardinality "
                   "with thousands separators",
                "(1,000,000 rows)" in finding_text("r9", 9),
                finding_text("r9", 9)[:160])

        # --- Regression tests for the round 1 review findings ---------------
        def quiet(marker, rule_id, label):
            hit = pp_has(found, ids[marker], rule_id)
            R.check(G, label, len(found) > 0 and not hit,
                    ("rule %d fired" % rule_id) + pp_operators(server, password, ids[marker])
                    if hit else "no findings at all")

        pp_variant_hint_tests(server, password, R, G)

        # Rule 1 scripts a valid CREATE INDEX: the equality spool (r1), and a
        # range seek that also outputs a computed column (r1b). The harness
        # cuts wide columns at 200 characters, so read these at full width.
        out, combined, found_full = pp_run(server, password,
                                           [ids["r1"], ids["r1b"], ids["r4b"], ids["r4self"], ids["r1tv"], ids["r1tvmax"], ids["r2c"], ids["r11"]],
                                           width=8000)
        found_full = found_full or []

        def full_text(marker, rule_id):
            return next((f["finding"] for f in found_full
                         if f["query_id"] == str(ids[marker])
                         and f["rule_id"] == str(rule_id)), "")
        for marker in ("r1", "r1b"):
            problem, stmt = pp_index_problem(full_text(marker, 1))
            R.check(G, "rule 1 (%s) scripts a valid CREATE INDEX" % marker,
                    not problem, problem)
            if stmt:
                perr, perr2 = _sqlcmd(server, password,
                                      "SET PARSEONLY ON; " + stmt, database=PP_DB)
                errs = pp_sql_errors(perr + "\n" + perr2)
                R.check(G, "rule 1 (%s) CREATE INDEX compiles under PARSEONLY" % marker,
                        not errs, str(errs[:1]) + " " + stmt)

        # Rule 1 on a table variable: the index goes in the DECLARE, not CREATE INDEX ... ON @t.
        # Before SQL Server 2019 an inline INDEX cannot take INCLUDE (Msg 102), and the include columns cannot go
        # in the key (an nvarchar(max) column is Msg 1919, a long one fails on insert), so there the inline index
        # lists the seek columns only and the temp table alternative is a separate CREATE INDEX ... INCLUDE.
        # Every statement the text suggests is run for real (not parse only), so binding errors show.
        vout, _ = _sqlcmd(server, password,
                          "SET NOCOUNT ON; SELECT 'VER:' + CONVERT(varchar(10), "
                          "SERVERPROPERTY('ProductMajorVersion'));")
        vm = re.search(r"VER:(\d+)", vout)
        server_major = int(vm.group(1)) if vm else 99

        def check_tv_advice(marker, cols, seek, other, long_cols):
            """Run the advice of a rule 1 table variable finding: the DECLARE with the inline index, and (before
            SQL Server 2019) the temp table CREATE TABLE + CREATE INDEX ... INCLUDE. long_cols are columns that
            must stay out of the inline key. Returns the finding text."""
            text = full_text(marker, 1)
            tvn = "tv2" if marker.endswith("max") else "tv1"
            R.check(G, "rule 1 (%s) suggests an inline INDEX for the table variable, not CREATE INDEX" % marker,
                    "INDEX [ix_%s_spool] (%s" % (tvn, seek) in text
                    and "in its DECLARE" in text
                    and "CREATE INDEX [" not in text.replace(" and CREATE INDEX [", "")
                    and " ON @" not in text,
                    text[:400])
            inline = re.search(r"INDEX \[ix_%s_spool\] \([^)]*\)(?: INCLUDE \([^)]*\))?" % tvn, text)
            if server_major < 15:
                R.check(G, "rule 1 (%s) before SQL Server 2019 lists the seek columns only in the inline index" % marker,
                        inline is not None and inline.group(0) == "INDEX [ix_%s_spool] (%s)" % (tvn, seek)
                        and "INCLUDE" not in text.split("in its DECLARE")[0]
                        and not any(c in inline.group(0) for c in long_cols),
                        text[:500])
                temp_ix = re.search(r"CREATE INDEX \[ix_%s_spool\] ON \[#%s\] \(%s\) INCLUDE \(%s\);"
                                    % (tvn, tvn, re.escape(seek), re.escape(other)), text)
                R.check(G, "rule 1 (%s) before SQL Server 2019 gives the temp table a separate "
                           "CREATE INDEX ... INCLUDE" % marker,
                        temp_ix is not None, text[:500])
            else:
                R.check(G, "rule 1 (%s) on SQL Server 2019 and up keeps INCLUDE in the inline index" % marker,
                        inline is not None
                        and inline.group(0) == "INDEX [ix_%s_spool] (%s) INCLUDE (%s)" % (tvn, seek, other),
                        text[:500])
            if inline:
                perr, perr2 = _sqlcmd(server, password,
                                      "DECLARE @%s TABLE (%s, %s);" % (tvn, cols, inline.group(0)),
                                      database=PP_DB)
                errs = pp_sql_errors(perr + "\n" + perr2)
                R.check(G, "rule 1 (%s) inline table variable INDEX runs on this version" % marker,
                        not errs, str(errs[:1]) + " " + inline.group(0))
            if server_major < 15:
                temp_stmt = re.search(r"CREATE INDEX [^;]*;", text)
                R.check(G, "rule 1 (%s) has a temp table CREATE INDEX to run" % marker,
                        temp_stmt is not None, text[:400])
                if temp_stmt:
                    perr, perr2 = _sqlcmd(server, password,
                                          "CREATE TABLE [#%s] (%s); %s DROP TABLE [#%s];"
                                          % (tvn, cols, temp_stmt.group(0), tvn),
                                          database=PP_DB)
                    errs = pp_sql_errors(perr + "\n" + perr2)
                    R.check(G, "rule 1 (%s) temp table CREATE INDEX ... INCLUDE runs on this version" % marker,
                            not errs, str(errs[:1]) + " " + temp_stmt.group(0))
            return text

        tv_text = check_tv_advice("r1tv", "a integer NOT NULL, b integer NOT NULL", "[a]", "[b]", ())
        R.check(G, "rule 1 (r1tv) says a table-valued parameter takes the index in its table type",
                "table-valued parameter" in tv_text and "table type" in tv_text, tv_text[:400])
        # The spool also outputs an nvarchar(max) and an nvarchar(1000) column: they are INCLUDE columns, never key
        check_tv_advice("r1tvmax", "a integer NOT NULL, b integer NOT NULL, c nvarchar(max) NULL, w nvarchar(1000) NULL",
                        "[a], [b]", "[c], [w]", ("[c]", "[w]"))

        # Rule 4 lists the columns it fetches with commas, and the column its
        # own predicate reads (b) after "filters on"
        fetched = re.search(r"It fetches (.*?)(?: and filters on (.*?))?: add", full_text("r4b", 4))
        items = [c.strip() for c in fetched.group(1).split(",")] if fetched else []
        R.check(G, "rule 4 lists two fetched columns, comma separated",
                len(items) >= 2 and all(re.fullmatch(r"\[?\w+\]?", c) for c in items),
                full_text("r4b", 4)[:300])
        R.check(G, "rule 4 lists the predicate column of the looked-up table",
                fetched is not None and fetched.group(2) is not None and "[b]" in fetched.group(2)
                and "[b]" not in items,
                full_text("r4b", 4)[:300])
        # In a self-join the predicate also reads the outer alias of the same table (o.b):
        # that is an outer row value, so only the looked-up alias column (n) is listed
        self_text = full_text("r4self", 4)
        self_fetched = re.search(r"It fetches (.*?)(?: and filters on (.*?))?: add", self_text)
        R.check(G, "rule 4 in a self-join lists the looked-up alias column and not the outer alias column",
                self_fetched is not None and self_fetched.group(2) is not None
                and "[n]" in self_fetched.group(2) and "[b]" not in self_fetched.group(2)
                and "[b]" not in self_fetched.group(1),
                self_text[:400])
        quiet("r8cat", 4, "rule 4 stays quiet for a lookup into a system table")

        # Rule 5 only for a real nullable NOT IN
        quiet("r5nn", 5, "rule 5 stays quiet for NOT IN over NOT NULL keys with an unrelated IS NULL")
        quiet("r5ne", 5, "rule 5 stays quiet for NOT EXISTS with an unrelated IS NULL")
        R.check(G, "rule 5 fires for <> ALL over a nullable column (same plan as NOT IN)",
                pp_has(found, ids["r5c"], 5),
                "no row" + pp_operators(server, password, ids["r5c"]))

        # Rule 2: MaxDOPSetToOne is judged from the server and database MAXDOP
        # as they are now. r2c compiled while the database MAXDOP was 1. With it
        # back at 0 the procedure cannot tell where the MAXDOP 1 came from, so it
        # is flagged, and the finding has to say that MAXDOP may have been 1 when
        # the plan compiled. With the database MAXDOP at 1 it is not flagged.
        R.check(G, "rule 2 flags MaxDOPSetToOne when server and database MAXDOP are not 1 now",
                pp_has(found, ids["r2c"], 2),
                "no row" + pp_operators(server, password, ids["r2c"]))
        R.check(G, "rule 2 MaxDOPSetToOne finding allows for a MAXDOP of 1 at compile time",
                "unless MAXDOP was 1 when the plan compiled" in full_text("r2c", 2),
                full_text("r2c", 2)[:300])
        _sqlcmd(server, password,
                "ALTER DATABASE SCOPED CONFIGURATION SET MAXDOP = 1;", database=PP_DB)
        try:
            out_m, combined_m, found_m = pp_run(server, password, [ids["r2c"]],
                                                ", @start_date = '%s'" % window)
        finally:
            _sqlcmd(server, password,
                    "ALTER DATABASE SCOPED CONFIGURATION SET MAXDOP = 0;", database=PP_DB)
        R.check(G, "rule 2 does not flag MaxDOPSetToOne when database MAXDOP 1 explains it",
                completed(out_m) and found_m is not None
                and not pp_has(found_m, ids["r2c"], 2),
                "rule 2 fired or the run did not finish")

        # Rule 12 and 8: the optimizer's own Top and has_access filter
        quiet("r5", 12, "rule 12 stays quiet for the Top inside the NOT IN null check")
        quiet("r5c", 12, "rule 12 stays quiet for the Top inside a <> ALL null check")
        quiet("r8cat", 8, "rule 8 stays quiet for the has_access filter on a catalog view")
        quiet("r8expr", 8, "rule 8 stays quiet for a filter on an aggregate result (an Expr from another operator)")
        quiet("r8hav", 8, "rule 8 stays quiet for HAVING (a filter on Hash Match aggregate values)")
        quiet("r8rn", 8, "rule 8 stays quiet for a filter on ROW_NUMBER()")
        # Each plan has to have the shape, or the check proves nothing
        for marker, shape in (("r8cs", "Top"), ("r8tn", "TopN Sort"), ("r8tc", "Top"), ("r8tj", "Top")):
            out, _ = _sqlcmd(server, password,
                             "SET NOCOUNT ON; SELECT 'TOPFILTER:' + CONVERT(varchar(10), COUNT(*)) FROM "
                             "sys.query_store_plan AS p CROSS APPLY (SELECT x = TRY_CONVERT(xml, p.query_plan)) AS c "
                             "WHERE p.query_id = %d AND c.x.exist('declare default element namespace "
                             "\"http://schemas.microsoft.com/sqlserver/2004/07/showplan\"; "
                             "//RelOp[@PhysicalOp = \"Filter\"]//RelOp[@LogicalOp = \"%s\"]') = 1;"
                             % (ids[marker], shape), database=PP_DB)
            R.check(G, "%s fixture has a Filter over a %s" % (marker, shape), "TOPFILTER:1" in out,
                    out[:200] + pp_operators(server, password, ids[marker]))
        quiet("r8cs", 8, "rule 8 stays quiet for a filter on a Compute Scalar above a TOP")
        quiet("r8tn", 8, "rule 8 stays quiet for a filter above a TopN Sort")
        quiet("r8tc", 8, "rule 8 stays quiet for a filter on a plain column above a TOP")
        for marker, what in (("r8cn", "a filter on a Compute Scalar over table columns"),
                             ("r8tj", "a filter above a join with a TOP on one side")):
            R.check(G, "rule 8 fires for " + what, pp_has(found, ids[marker], 8),
                    "no row" + pp_operators(server, password, ids[marker]))
        # The wide UPDATE has to have the shape the rule skips, or the check proves nothing
        out, _ = _sqlcmd(server, password,
                         "SET NOCOUNT ON; SELECT 'SPLITFILTER:' + CONVERT(varchar(10), COUNT(*)) FROM "
                         "sys.query_store_plan AS p CROSS APPLY (SELECT x = TRY_CONVERT(xml, p.query_plan)) AS c "
                         "WHERE p.query_id = %d AND c.x.exist('declare default element namespace "
                         "\"http://schemas.microsoft.com/sqlserver/2004/07/showplan\"; "
                         "//RelOp[@PhysicalOp = \"Filter\"]/Filter/RelOp[@PhysicalOp = \"Split\" or @PhysicalOp = \"Table Spool\"]') = 1;"
                         % ids["r8upd"], database=PP_DB)
        R.check(G, "wide UPDATE fixture has a Filter over a Split or Table Spool",
                "SPLITFILTER:1" in out, out[:200])
        quiet("r8upd", 8, "rule 8 stays quiet for the index key change Filter over a Split in a wide UPDATE")
        quiet("r8semi", 8, "rule 8 stays quiet for a filter on a Merge Join semi join probe result")
        quiet("r8semiL", 8, "rule 8 stays quiet for a filter on a Nested Loops semi join probe result")
        # The VALUES outer side passes UnionNNNN columns up through the joins; only a column no input outputs is a join's own
        out, _ = _sqlcmd(server, password,
                         "SET NOCOUNT ON; SELECT 'VALFILTER:' + CONVERT(varchar(10), COUNT(*)) FROM "
                         "sys.query_store_plan AS p CROSS APPLY (SELECT x = TRY_CONVERT(xml, p.query_plan)) AS c "
                         "WHERE p.query_id = %d AND c.x.exist('declare default element namespace "
                         "\"http://schemas.microsoft.com/sqlserver/2004/07/showplan\"; "
                         "//RelOp[@PhysicalOp = \"Filter\"][Filter/Predicate/ScalarOperator[contains(@ScalarString, \"[Union\")]]"
                         "[Filter/RelOp/@PhysicalOp = \"Index Spool\"]') = 1;"
                         % ids["r8val"], database=PP_DB)
        R.check(G, "VALUES fixture has a Filter on a Union column over an Index Spool",
                "VALFILTER:1" in out, out[:200] + pp_operators(server, password, ids["r8val"]))
        R.check(G, "rule 8 fires for a late filter that compares a column with a VALUES list value",
                pp_has(found, ids["r8val"], 8),
                "no row" + pp_operators(server, password, ids["r8val"]))
        quiet("r8mix", 8, "rule 8 stays quiet for a column that is not in the PARTITION BY of a window below")

        # A batch mode Window Aggregate has empty DefinedValues. Batch mode on rowstore is SQL Server 2019+
        # (compatibility level 150), so this is skipped on SQL Server 2017 and earlier.
        if default_compat >= 150:
            R.check(G, "batch mode window fixtures ran", "r8bat" in ids and "r8bat2" in ids,
                    "missing markers: %s" % [k for k in ("r8bat", "r8bat2") if k not in ids])
            if "r8bat" in ids and "r8bat2" in ids:
                out, _ = _sqlcmd(server, password,
                                 "SET NOCOUNT ON; SELECT 'BATCHWIN:' + CONVERT(varchar(10), COUNT(*)) FROM "
                                 "sys.query_store_plan AS p CROSS APPLY (SELECT x = TRY_CONVERT(xml, p.query_plan)) AS c "
                                 "WHERE p.query_id = %d AND c.x.exist('declare default element namespace "
                                 "\"http://schemas.microsoft.com/sqlserver/2004/07/showplan\"; "
                                 "//RelOp[@PhysicalOp = \"Window Aggregate\"][@EstimatedExecutionMode = \"Batch\"]"
                                 "[WindowAggregate/DefinedValues[not(DefinedValue)]]') = 1;"
                                 % ids["r8bat"], database=PP_DB)
                R.check(G, "batch mode window fixture has a Window Aggregate with no DefinedValue",
                        "BATCHWIN:1" in out, out[:200])
                quiet("r8bat", 8, "rule 8 stays quiet when the other part of an OR reads a batch mode COUNT(*) OVER result")
                quiet("r8bat2", 8, "rule 8 stays quiet for a column that is not in the PARTITION BY of a batch mode window")

        # Rule 0: a plan that is only an IF condition is checked or skipped
        quiet("cond", 0, "rule 0 does not fire for a plan that is only an IF condition")

        # Rule 5 across the shapes real NOT IN bugs produce, and the ones that
        # only look like them
        for marker, label in (("r5pk", "a NOT NULL key NOT IN a nullable indexed column (the seek tests IS NULL)"),
                              ("r5pk2", "a NOT NULL key NOT IN a nullable column, IS NULL in the seek's residual predicate")):
            R.check(G, "rule 5 fires for %s" % label,
                    pp_has(found, ids[marker], 5),
                    "no row" + pp_operators(server, password, ids[marker]))
        quiet("r5tr", 5, "rule 5 stays quiet for NOT EXISTS with a time range (IS NULL OR column > x)")
        quiet("r5wild", 5, "rule 5 stays quiet for a hand-written wildcard (n = x OR n IS NULL) with no NOT IN")
        R.check(G, "rule 10 fires for a function over a table variable column",
                pp_has(found, ids["r10tv"], 10),
                "no row" + pp_operators(server, password, ids["r10tv"]))

        # Rule 10 reads the columns of the scanned object only. The negative
        # cases are only worth something if the scan's predicate really wraps
        # the outer column, so the plan is checked first.
        for marker, outer, label in (
                ("r10out", "[o].[a]", "another table's column"),
                ("r10self", "[o].[b]", "a column of another alias of the same table")):
            preds = pp_scan_predicates(server, password, ids[marker])
            R.check(G, "%s: the inner scan's predicate wraps %s" % (marker, label),
                    "abs(" in preds and outer in preds, preds[:300])
            quiet(marker, 10, "rule 10 stays quiet when the scan's predicate wraps only %s" % label)
        for marker, label in (("r10own", "its own column in a self join"),
                              ("r10na", "a column of a table with no alias")):
            R.check(G, "rule 10 fires when a scan wraps %s" % label,
                    pp_has(found, ids[marker], 10),
                    "no row" + pp_scan_predicates(server, password, ids[marker]))

        # Rule 11 cannot tell which kind of function it is, so its advice names the kind it fits
        tvf = full_text("r11", 11)
        R.check(G, "rule 11 finding says table-valued function, with advice for a T-SQL one only as an if",
                "table-valued function" in tvf and "multi-statement" not in tvf
                and "interleaved" not in tvf and "If it is a T-SQL function, an inline one" in tvf, tvf[:300])

        # Rule 15: a bulk load is local
        bulk_ops = pp_operators(server, password, ids["r15bulk"])
        R.check(G, "r15bulk: the plan has a Remote Scan", "Remote Scan" in bulk_ops, bulk_ops)
        quiet("r15bulk", 15, "rule 15 stays quiet for OPENROWSET(BULK ...)")

        # Rule 7: the script names the columns as they are, and runs
        # Run on its own, with the window that clears the executions per day gate
        _, _, found_mix = pp_run(server, password, [ids["r7x"]],
                                 ", @start_date = '%s'" % window, width=8000)
        mix = next((f["finding"] for f in found_mix or [] if f["rule_id"] == "7"), "")
        m7 = re.search(r"CREATE INDEX \[ix_missing\] ON .*?\);", mix)
        R.check(G, "rule 7 finding has a CREATE INDEX for the odd column names",
                m7 is not None, mix[:400] or "no rule 7 row")
        if m7:
            stmt = m7.group(0)
            R.check(G, "rule 7 column names have no XML entities and keep their brackets",
                    all(n in stmt for n in ("[R&D]", "[a<b>, c]", "[x]] [y]"))
                    and "&amp;" not in stmt and "&lt;" not in stmt, stmt)
            out7, err7 = _sqlcmd(server, password, stmt, database=PP_DB)
            errs = pp_sql_errors(out7 + "\n" + err7)
            R.check(G, "rule 7 CREATE INDEX runs", not errs, str(errs[:1]) + " " + stmt)

        # Rule 1's index covers the columns behind a computed spool output:
        # r1b outputs LEN(c), so c has to be in the INCLUDE list
        m1b = PP_CREATE_INDEX.search(full_text("r1b", 1))
        R.check(G, "rule 1 (r1b) INCLUDE has the column behind the computed output",
                m1b is not None and m1b.group(2) is not None and "[c]" in m1b.group(2),
                full_text("r1b", 1)[:300])

        # Cursors: the populate, fetch and refresh phases each number their
        # operators from 0. A node id in a cursor finding must name its phase,
        # and that phase must have an operator with that id.
        cursor_ops = {m: pp_phase_ops(server, password, ids[m])
                      for m in ("curs", "curk", "curn", "curd")}
        for marker, ops in cursor_ops.items():
            rows = [f for f in found if f["query_id"] == str(ids[marker]) and f["node_ids"] not in ("", "NULL")]
            bad = []
            for f in rows:
                for node, phase in pp_node_refs(f["node_ids"]):
                    if phase is None or (phase, node) not in ops:
                        bad.append((f["rule_id"], node, phase))
            R.check(G, "cursor query %s: every node id names a phase that has that operator" % marker,
                    len(ops) > 0 and not bad,
                    "node ids with no matching operator in their phase: %s (phase operators: %d)" % (bad, len(ops)))

        # curk: the KEYSET cursor's only node level finding is the key lookup
        # that applies a predicate (rule 4). It names pp_small, and its node id
        # is a lookup in the populate phase, not a node of the same number in
        # the fetch phase.
        k4 = [f for f in found if f["query_id"] == str(ids["curk"]) and f["rule_id"] == "4"]
        k_ops = cursor_ops["curk"]

        def k_ok(f):
            nodes = pp_node_refs(f["node_ids"])
            return ("pp_small" in f["finding"] and len(nodes) > 0
                    and all(ph == "populate"
                            and ("Seek" in k_ops.get((ph, n), "") or "Lookup" in k_ops.get((ph, n), ""))
                            for n, ph in nodes))
        R.check(G, "cursor query curk: rule 4 names pp_small and points at a lookup in the populate phase",
                len(k4) >= 1 and all(k_ok(f) for f in k4),
                "rule 4 rows: %s; phase operators: %s" % (k4[:2], k_ops))
        stray = sorted({(m, f["rule_id"]) for m in ("curs", "curk") for f in found
                        if f["query_id"] == str(ids[m])
                        and f["rule_id"] in ("4", "5", "8", "12", "14", "18")
                        and (m, f["rule_id"]) != ("curk", "4")})
        R.check(G, "cursor queries curs and curk have no stray node level findings",
                len(found) > 0 and not stray, "rules fired: %s" % stray)
        R.check(G, "cursor query curn: rule 18 fires and no other node level rule does",
                pp_has(found, ids["curn"], 18)
                and not ({f["rule_id"] for f in found if f["query_id"] == str(ids["curn"])}
                         & {"4", "5", "8", "12", "14"}),
                "rules: %s" % sorted({f["rule_id"] for f in found
                                      if f["query_id"] == str(ids["curn"])}))

        # Rule 2 reads NonParallelPlanReason from a cursor's populate step only.
        # curd is a DYNAMIC cursor, so it has no populate step, and its fetch
        # step always says NonParallelizableIntrinsicFunction. The check is only
        # worth anything if the fixture really has the CPU, so that is asserted.
        out_cpu, _ = _sqlcmd(
            server, password,
            "SET NOCOUNT ON; SELECT 'CPU:' + CONVERT(varchar(30), CONVERT(bigint, "
            "MAX(rs.avg_cpu_time) / 1000.0)) FROM sys.query_store_runtime_stats AS rs "
            "JOIN sys.query_store_plan AS p ON p.plan_id = rs.plan_id WHERE p.query_id = %d;"
            % ids["curd"], database=PP_DB)
        m_cpu = re.search(r"CPU:(\d+)", out_cpu)
        cpu_ms = int(m_cpu.group(1)) if m_cpu else 0
        reasons_fetch = any(ph == "fetch" for ph, _ in cursor_ops["curd"])
        R.check(G, "cursor query curd has a fetch step and at least 1,000 ms of CPU (fixture is hot enough)",
                reasons_fetch and cpu_ms >= 1000,
                "fetch step: %s, CPU %d ms" % (reasons_fetch, cpu_ms))
        R.check(G, "rule 2 stays quiet for a cursor's fetch step reason",
                len(found) > 0 and not pp_has(found, ids["curd"], 2),
                "rule 2 fired for the DYNAMIC cursor")

        # Rule 7 gate: the same query with the default 7 day window runs about
        # 157 times a day, and costs almost nothing, so it should not fire.
        out, combined, found7 = pp_run(server, password, [ids["r7"]])
        R.check(G, "rule 7 stays quiet under 1,000 executions a day",
                found7 is not None and not pp_has(found7, ids["r7"], 7),
                "rule 7 fired on the default window")

        # Rule 14: compat gate. Fires for the plan compiled at 140 while the
        # database is at 140; silent for the plan compiled at the default
        # level when that is 150 or higher.
        _sqlcmd(server, password,
                "ALTER DATABASE %s SET COMPATIBILITY_LEVEL = 140;" % PP_DB)
        out, combined, found14 = pp_run(server, password, [ids["r14old"]])
        R.check(G, "rule 14 (table variable) fires for a plan compiled below compat 150",
                pp_has(found14, ids["r14old"], 14)
                and all(f["rule_name"] == "table variable" for f in found14
                        if f["rule_id"] == "14"),
                "no rule 14 row")
        _sqlcmd(server, password,
                "ALTER DATABASE %s SET COMPATIBILITY_LEVEL = %d;"
                % (PP_DB, default_compat))
        if default_compat >= 150 and "r14new" in ids:
            out, combined, found14 = pp_run(server, password, [ids["r14new"]])
            R.check(G, "rule 14 stays quiet at compat 150 and up",
                    found14 is not None and not pp_has(found14, ids["r14new"], 14),
                    "rule 14 fired for a plan compiled at compat %d" % default_compat)

        # Rule 0: a plan too deeply nested to convert
        if True:
            out, combined, found0 = pp_run(server, password, [ids["r0"]])
            R.check(G, "rule 0 (plan not checked) fires for a plan too deep to convert",
                    pp_has(found0, ids["r0"], 0)
                    and all(f["rule_name"] == "plan not checked" for f in found0
                            if f["rule_id"] == "0"),
                    "no rule 0 row")

        # Off by default: no findings result set, and nothing else changes
        out, combined = run_qs(server, password,
                               ", @plan_parsing = 0, @top = 1000, "
                               "@include_query_ids = '%s'" % ids["r4"],
                               database_name=PP_DB)
        R.check(G, "@plan_parsing = 0 returns no findings result set",
                not pp_sql_errors(combined) and completed(out)
                and "rule_id" not in out and "node_ids" not in out,
                "findings columns present or run failed")
        out, combined = run_qs(server, password,
                               ", @top = 1000, @include_query_ids = '%s'" % ids["r4"],
                               database_name=PP_DB)
        R.check(G, "default run (no @plan_parsing) returns no findings result set",
                not pp_sql_errors(combined) and completed(out)
                and "rule_id" not in out and "node_ids" not in out,
                "findings columns present or run failed")

        # @debug = 1 with @plan_parsing = 1 on the early exits (a database that
        # does not exist, a time zone that does not exist) goes to the debug dump
        # before the plan tables are filled; the dump must not fail on them.
        # (The empty table shows as its header: table_name, database_id, ..., obj_index.)
        # A database with Query Store off exits the same way, but the debug dump
        # for it stalls go-sqlcmd on an xml column, so it was run with pyodbc.
        for label, extra, dbname in (
                ("a database that does not exist", "", PP_DB + "_nope"),
                ("a time zone that does not exist", ", @timezone = N'No Such Zone'", PP_DB)):
            out, combined = run_qs(server, password,
                                   ", @plan_parsing = 1, @debug = 1" + extra,
                                   database_name=dbname)
            R.check(G, "@debug = 1 with @plan_parsing = 1 for %s dumps without Msg 208" % label,
                    "Msg 208" not in combined and "Invalid object name" not in combined
                    and re.search(r"table_name\s+database_id\s+plan_id\s+stmt_id\s+obj_schema\s+obj_table\s+obj_index", out),
                    combined.replace("\n", " ")[:160])

        # @workdays = 1: rule 7 counts executions per work day; the run has to finish cleanly
        out, combined = run_qs(server, password,
                               ", @plan_parsing = 1, @workdays = 1, @top = 5",
                               database_name=PP_DB, timeout=600)
        R.check(G, "@plan_parsing = 1 with @workdays = 1 runs cleanly",
                completed(out) and not pp_sql_errors(combined),
                combined.replace("\n", " ")[:160])

        # @troubleshoot_performance = 1 times the plan parsing steps like the
        # rest of the procedure: one current_query row per step
        out, combined = run_qs(server, password,
                               ", @plan_parsing = 1, @troubleshoot_performance = 1, @top = 5",
                               database_name=PP_DB, timeout=600)
        R.check(G, "@troubleshoot_performance = 1 covers the plan parsing steps",
                completed(out) and not pp_sql_errors(combined)
                and "plan parsing: shredding operators" in out
                and "plan parsing: running the rules" in out,
                combined.replace("\n", " ")[:160])

        # Rejected combinations: severity 11 error that names @plan_parsing,
        # and the run does not reach the footer.
        rejected = [
            ("@find_high_impact = 1", ", @find_high_impact = 1"),
            ("@find_parameter_sensitive = 1", ", @find_parameter_sensitive = 1"),
            ("regression mode", ", @regression_baseline_start_date = '2020-01-01'"),
            ("@log_to_table = 1", ", @log_to_table = 1, @log_database_name = '%s'" % PP_DB),
        ]
        for label, extra in rejected:
            out, combined = run_qs(server, password,
                                   ", @plan_parsing = 1" + extra,
                                   database_name=PP_DB)
            R.check(G, "@plan_parsing = 1 with %s is rejected" % label,
                    re.search(r"Level 11", combined) is not None
                    and "plan_parsing" in combined and not completed(out),
                    combined.replace("\n", " ")[:160])
    finally:
        _sqlcmd(server, password, CLEANUP_SQL.replace(TEST_DB, PP_DB))


# ---------------------------------------------------------------------------
# Last values and the @end_date default window

LV_DB = TEST_DB + "_lv"
LV_MARKER = "qs_lv_marker"

LV_FIXTURE_SQL = """
SET NOCOUNT ON;
IF DB_ID(N'{db}') IS NOT NULL
BEGIN
    ALTER DATABASE {db} SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE {db};
END;
CREATE DATABASE {db};
ALTER DATABASE {db} SET QUERY_STORE = ON
    (OPERATION_MODE = READ_WRITE, INTERVAL_LENGTH_MINUTES = 1,
     QUERY_CAPTURE_MODE = ALL);
""".format(db=LV_DB)

# Wait for READ_WRITE and for capture to be live, then clear the plan cache so
# lv_q compiles with capture on, as the regression window fixture does.
LV_SCHEMA_SQL = """
SET NOCOUNT ON;
DECLARE @tries integer = 0, @rows bigint = 0;
WHILE @tries < 30
AND   NOT EXISTS (SELECT 1/0 FROM sys.database_query_store_options AS dqso
                  WHERE dqso.actual_state_desc = N'READ_WRITE')
BEGIN
    WAITFOR DELAY '00:00:01';
    SET @tries += 1;
END;
CREATE TABLE dbo.lv_lock (id integer NOT NULL PRIMARY KEY, v integer NOT NULL);
INSERT dbo.lv_lock (id, v) VALUES (1, 0);
EXECUTE (N'CREATE PROCEDURE dbo.lv_q AS BEGIN SELECT /* qs_lv_marker */ l.v FROM dbo.lv_lock AS l WHERE l.id = 1; END;');
SET @tries = 0;
WHILE @tries < 10 AND @rows = 0
BEGIN
    EXECUTE (N'SELECT /* lv_warmup */ c = COUNT_BIG(*) FROM dbo.lv_lock AS l;');
    EXECUTE sys.sp_query_store_flush_db;
    SELECT @rows = COUNT_BIG(*) FROM sys.query_store_query_text AS qsqt
    WHERE qsqt.query_sql_text LIKE N'%lv[_]warmup%';
    IF @rows = 0 WAITFOR DELAY '00:00:01';
    SET @tries += 1;
END;
ALTER DATABASE SCOPED CONFIGURATION CLEAR PROCEDURE_CACHE;
SELECT marker = 'LV_WARM:' + CONVERT(varchar(20), @rows) + ':' +
    CONVERT(varchar(10), SERVERPROPERTY('ProductMajorVersion'));
"""

# The lock holder: takes an X lock on the row lv_q reads, waits until it sees
# a request blocked behind it, then holds the lock {hold} more seconds.
LV_HOLDER_SQL = """
SET NOCOUNT ON;
BEGIN TRANSACTION;
UPDATE l SET l.v += 1 FROM dbo.lv_lock AS l WHERE l.id = 1;
DECLARE @tries integer = 0;
WHILE @tries < 300
AND   NOT EXISTS (SELECT 1/0 FROM sys.dm_exec_requests AS der
                  WHERE der.blocking_session_id = @@SPID)
BEGIN
    WAITFOR DELAY '00:00:00.100';
    SET @tries += 1;
END;
WAITFOR DELAY '00:00:0{hold}';
COMMIT TRANSACTION;
"""

# The waiter: runs lv_q once the holder's X lock on lv_lock is granted, so it
# blocks. The check names the table because other sessions, such as Query
# Store's own writes, can hold X key locks in the same database.
LV_BLOCKED_SQL = """
SET NOCOUNT ON;
DECLARE @tries integer = 0;
WHILE @tries < 300
AND   NOT EXISTS (SELECT 1/0 FROM sys.dm_tran_locks AS dtl
                  JOIN sys.partitions AS p
                    ON p.hobt_id = dtl.resource_associated_entity_id
                  WHERE dtl.resource_database_id = DB_ID()
                  AND   dtl.resource_type = N'KEY'
                  AND   dtl.request_mode = N'X'
                  AND   dtl.request_status = N'GRANT'
                  AND   p.object_id = OBJECT_ID(N'dbo.lv_lock'))
BEGIN
    WAITFOR DELAY '00:00:00.100';
    SET @tries += 1;
END;
EXECUTE dbo.lv_q;
"""

# Query Store's own numbers for lv_q: each runtime stats row with its last
# execution time (UTC, sortable) and last duration in microseconds.
LV_RUNS_SQL = """
SET NOCOUNT ON;
EXECUTE sys.sp_query_store_flush_db;
SELECT t = 'LV|run|' + qsrs.execution_type_desc + '|' +
    CONVERT(varchar(30), CONVERT(datetime2(7), SWITCHOFFSET(qsrs.last_execution_time, '+00:00')), 121) + '|' +
    CONVERT(varchar(30), qsrs.last_duration)
FROM sys.query_store_runtime_stats AS qsrs
JOIN sys.query_store_plan AS qsp ON qsp.plan_id = qsrs.plan_id
JOIN sys.query_store_query AS qsq ON qsq.query_id = qsp.query_id
WHERE qsq.object_id = OBJECT_ID(N'dbo.lv_q');
"""

# The same for the Lock wait rows, each with the last execution time of the
# runtime stats row of the same plan, interval and execution type.
LV_WAITS_SQL = """
SET NOCOUNT ON;
SELECT t = 'LV|wait|' + qsws.execution_type_desc + '|' +
    CONVERT(varchar(30), CONVERT(datetime2(7), SWITCHOFFSET(qsrs.last_execution_time, '+00:00')), 121) + '|' +
    CONVERT(varchar(30), qsws.last_query_wait_time_ms)
FROM sys.query_store_wait_stats AS qsws
JOIN sys.query_store_runtime_stats AS qsrs
  ON  qsrs.plan_id = qsws.plan_id
  AND qsrs.runtime_stats_interval_id = qsws.runtime_stats_interval_id
  AND qsrs.execution_type = qsws.execution_type
JOIN sys.query_store_plan AS qsp ON qsp.plan_id = qsws.plan_id
JOIN sys.query_store_query AS qsq ON qsq.query_id = qsp.query_id
WHERE qsq.object_id = OBJECT_ID(N'dbo.lv_q')
AND   qsws.wait_category_desc = N'Lock';
"""

LV_CLEANUP_SQL = """
SET NOCOUNT ON;
IF DB_ID(N'{db}') IS NOT NULL
BEGIN
    ALTER DATABASE {db} SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE {db};
END;
""".format(db=LV_DB)


def lv_blocked(server, password, hold, timeout):
    """One lv_q execution that waits on a lock held for `hold` seconds after
    it is seen blocked. With a client timeout shorter than the hold, the
    client cancels it and Query Store records an Aborted run; with a longer
    one it finishes as a Regular run. Returns the errors found."""
    holder = subprocess.Popen(
        _sqlcmd_prefix() + ["-S", server, "-U", "sa", "-P", password,
                            "-d", LV_DB, "-Q", LV_HOLDER_SQL.format(hold=hold)],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        cmd = _sqlcmd_prefix() + ["-S", server, "-U", "sa", "-P", password,
                                  "-d", LV_DB, "-t", str(timeout),
                                  "-Q", LV_BLOCKED_SQL]
        r = subprocess.run(cmd, capture_output=True, timeout=120)
        out = (r.stdout or b"").decode("utf-8", errors="replace")
        h_out, h_err = holder.communicate(timeout=120)
    finally:
        if holder.poll() is None:
            holder.kill()
    text = out + "\n" + h_out.decode("utf-8", errors="replace") + "\n" + \
        h_err.decode("utf-8", errors="replace")
    errs = find_sql_errors(text)
    if holder.returncode:
        errs.append("lock holder exited %d: %s" % (holder.returncode, text.strip()[-200:]))
    return errs


def last_values_tests(server, password, R):
    """The last_ columns come from the latest run of a plan, whatever its
    execution type. An aborted run that took longer, then a newer regular run
    of the same plan: last_duration_ms and the last wait have to be the
    regular run's, not the largest across the types."""
    G = "LastValues"
    try:
        _sqlcmd(server, password, LV_FIXTURE_SQL)
        out, err = _sqlcmd(server, password, LV_SCHEMA_SQL, database=LV_DB, timeout=300)
        m = re.search(r"LV_WARM:(\d+):(\d+)", out)
        if find_sql_errors(out + "\n" + err) or not m or int(m.group(1)) == 0:
            R.check(G, "last values fixture built", False,
                    (out + "\n" + err).replace("\n", " ")[:200])
            return
        major = int(m.group(2))

        # The aborted run waits about 3 seconds before the client gives up.
        # The regular run, after it, waits about 1 second for a second holder.
        errs = lv_blocked(server, password, hold=5, timeout=3)
        errs += lv_blocked(server, password, hold=1, timeout=30)
        R.check(G, "aborted run then regular run executed", not errs, str(errs[:2]))

        out, err = _sqlcmd(server, password, LV_RUNS_SQL, database=LV_DB)
        runs = re.findall(r"LV\|run\|(\w+)\|([\d\- :.]+)\|(\d+)", out)
        by_type = {t: int(d) for t, _w, d in runs}
        R.check(G, "Query Store has an aborted run longer than the regular run",
                "Aborted" in by_type and "Regular" in by_type
                and by_type["Aborted"] - by_type["Regular"] >= 500000,
                "runs=%s" % runs)
        if "Aborted" not in by_type or "Regular" not in by_type:
            return
        latest = max(runs, key=lambda r: r[1])
        R.check(G, "the regular run is the latest run", latest[0] == "Regular",
                "runs=%s" % runs)
        expected_ms = int(latest[2]) / 1000.0

        out, combined = run_qs(server, password,
                               ", @query_text_search = '%s', @expert_mode = 1, "
                               "@format_output = 0, @hide_help_table = 1" % LV_MARKER,
                               database_name=LV_DB)
        rows = source_rows(out, "runtime_stats")
        R.check(G, "runs cleanly and returns the plan",
                not find_sql_errors(combined) and len(rows) == 1,
                "rows=%d errors=%s" % (len(rows), find_sql_errors(combined)[:2]))
        if len(rows) == 1:
            got = number(rows[0].get("last_duration_ms"))
            R.check(G, "last_duration_ms is the latest run's, not the aborted run's",
                    got is not None and abs(got - expected_ms) < 0.01,
                    "got %s expected %s (runs %s)" % (got, expected_ms, runs))

        if major >= 14:
            wout, werr = _sqlcmd(server, password, LV_WAITS_SQL, database=LV_DB)
            waits = re.findall(r"LV\|wait\|(\w+)\|([\d\- :.]+)\|(\d+)", wout)
            types = sorted(set(t for t, _w, _l in waits))
            R.check(G, "Query Store has Lock waits for both execution types",
                    types == ["Aborted", "Regular"], "waits=%s" % waits)
            if types == ["Aborted", "Regular"]:
                latest_wait = max(waits, key=lambda w: w[1])
                wrows = [r for r in source_rows(out, "query_store_wait_stats_by_query")
                         if r.get("wait_category_desc") == "Lock"]
                got = number(wrows[0].get("last_query_wait_time_ms")) if len(wrows) == 1 else None
                R.check(G, "last_query_wait_time_ms is the latest run's, not the aborted run's",
                        got is not None and got == float(latest_wait[2]),
                        "got %s expected %s (waits %s)" % (got, latest_wait[2], waits))
    finally:
        _sqlcmd(server, password, LV_CLEANUP_SQL)


TS_DB = "fix_dd_1094_a"
TS_OTHER_DB = "fix_dd_1094_b"

TS_DROP_SQL = """
SET NOCOUNT ON;
DECLARE @db sysname = N'fix_dd_1094_a';
WHILE @db IS NOT NULL
BEGIN
    IF DB_ID(@db) IS NOT NULL
    BEGIN
        EXECUTE (N'ALTER DATABASE ' + @db + N' SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE ' + @db + N';');
    END;
    SELECT @db = CASE @db WHEN N'fix_dd_1094_a' THEN N'fix_dd_1094_b' END;
END;
"""

TS_CREATE_SQL = TS_DROP_SQL + """
CREATE DATABASE fix_dd_1094_a;
CREATE DATABASE fix_dd_1094_b;
ALTER DATABASE fix_dd_1094_a SET QUERY_STORE = ON
    (OPERATION_MODE = READ_WRITE, QUERY_CAPTURE_MODE = ALL);
"""

# The same statement runs in both databases, so it has one statement_sql_handle.
TS_GRANT_QUERY = ("SELECT /* fix_dd_1094_g */ m = MAX(q.r) FROM (SELECT r = ROW_NUMBER() "
                  "OVER (ORDER BY g.f, g.id) FROM dbo.g AS g) AS q;")

TS_OTHER_SQL = """
SET NOCOUNT ON;
CREATE TABLE dbo.g (id integer NOT NULL PRIMARY KEY, f char(200) NOT NULL);
INSERT dbo.g (id, f)
SELECT TOP (50000) ROW_NUMBER() OVER (ORDER BY 1/0), 'a'
FROM sys.all_columns AS a CROSS JOIN sys.all_columns AS b;
GO
""" + TS_GRANT_QUERY + "\n"

# The updates read, write and log 1 to 60 pages: all of those MB values print
# as 0 with no decimals. They run from the smallest to the largest, so ordering
# by plan_id alone is the wrong way around.
TS_WORK_SQL = """
SET NOCOUNT ON;
SET QUOTED_IDENTIFIER ON;
CREATE TABLE dbo.p (id integer NOT NULL PRIMARY KEY, f char(8000) NOT NULL);
INSERT dbo.p (id, f)
SELECT TOP (60) ROW_NUMBER() OVER (ORDER BY 1/0), 'a' FROM sys.all_columns;
CREATE TABLE dbo.g (id integer NOT NULL PRIMARY KEY, f char(200) NOT NULL);
INSERT dbo.g (id, f)
SELECT TOP (5000) ROW_NUMBER() OVER (ORDER BY 1/0), 'a'
FROM sys.all_columns AS a CROSS JOIN sys.all_columns AS b;
GO
UPDATE /* fix_dd_1094_w */ dbo.p SET f = 'b' WHERE id <= 1 AND 1 = (SELECT 1);
GO
UPDATE /* fix_dd_1094_w */ dbo.p SET f = 'c' WHERE id <= 15 AND 1 = (SELECT 1);
GO
UPDATE /* fix_dd_1094_w */ dbo.p SET f = 'd' WHERE id <= 30 AND 1 = (SELECT 1);
GO
UPDATE /* fix_dd_1094_w */ dbo.p SET f = 'e' WHERE id <= 60 AND 1 = (SELECT 1);
GO
/* two cached plans of one text: two SET options, two sizes */
SET ARITHABORT ON;
GO
""" + TS_GRANT_QUERY + """
GO
""" + TS_GRANT_QUERY + """
GO
DELETE dbo.g WHERE id > 500;
UPDATE STATISTICS dbo.g;
GO
SET ARITHABORT OFF;
GO
""" + TS_GRANT_QUERY + """
GO
/* one text, two tables behind the name x, so two query_hash values */
CREATE SCHEMA s1;
GO
CREATE SCHEMA s2;
GO
CREATE TABLE s1.x (id integer NOT NULL PRIMARY KEY, f char(200) NOT NULL);
CREATE TABLE s2.y (id integer NOT NULL PRIMARY KEY, f char(2000) NOT NULL);
GO
CREATE VIEW s2.x AS SELECT y.id, y.f FROM s2.y AS y WHERE y.id > 0;
GO
INSERT s1.x (id, f) SELECT TOP (500) ROW_NUMBER() OVER (ORDER BY 1/0), 'a' FROM sys.all_columns;
INSERT s2.y (id, f) SELECT TOP (5000) ROW_NUMBER() OVER (ORDER BY 1/0), 'a'
FROM sys.all_columns AS a CROSS JOIN sys.all_columns AS b;
CREATE USER u1 WITHOUT LOGIN WITH DEFAULT_SCHEMA = s1;
CREATE USER u2 WITHOUT LOGIN WITH DEFAULT_SCHEMA = s2;
GRANT SELECT ON SCHEMA::s1 TO u1;
GRANT SELECT ON SCHEMA::s2 TO u2;
GO
EXECUTE AS USER = 'u1';
GO
SELECT /* fix_dd_1094_h */ m = MAX(q.r) FROM (SELECT r = ROW_NUMBER() OVER (ORDER BY f, id) FROM x) AS q;
GO
REVERT;
GO
EXECUTE AS USER = 'u2';
GO
SELECT /* fix_dd_1094_h */ m = MAX(q.r) FROM (SELECT r = ROW_NUMBER() OVER (ORDER BY f, id) FROM x) AS q;
GO
REVERT;
GO
/*
Texts that FOR XML cannot take (D800 and DC00 are halves of a surrogate pair),
and a whole emoji (3DD8 00DE) that has to stay
*/
DECLARE
    @hi nchar(1) = CONVERT(nchar(1), 0x00D8),
    @lo nchar(1) = CONVERT(nchar(1), 0x00DC),
    @emoji nvarchar(2) = CONVERT(nvarchar(2), 0x3DD800DE),
    @s nvarchar(max),
    @i integer = 0;

SELECT @s = N'SELECT /* fix_dd_1094_t1 [' + @hi + N'] */ c = COUNT_BIG(*) FROM dbo.p;';
EXECUTE sys.sp_executesql @s;
SELECT @s = N'SELECT /* fix_dd_1094_t2 */ c = COUNT_BIG(*), v = N''[' + @lo + N']'' FROM dbo.p;';
EXECUTE sys.sp_executesql @s;
SELECT @s = N'SELECT /* fix_dd_1094_t3 [' + NCHAR(65534) + NCHAR(65535) + N'] */ c = COUNT_BIG(*) FROM dbo.p;';
EXECUTE sys.sp_executesql @s;
SELECT @s = N'SELECT /* fix_dd_1094_t4 [' + @emoji + N'] */ c = COUNT_BIG(*) FROM dbo.p;';
EXECUTE sys.sp_executesql @s;
SELECT @s = N'SELECT /* fix_dd_1094_t5 [' + @hi + @emoji + @lo + @hi + @hi + N'] */ c = COUNT_BIG(*) FROM dbo.p;';

WHILE @i < 5
BEGIN
    EXECUTE sys.sp_executesql @s;
    SELECT @i += 1;
END;
GO
/* heavy and uneven, so high impact and parameter sensitive both show it */
DECLARE
    @s nvarchar(max) =
        N'SELECT /* fix_dd_1094_t9 [' + CONVERT(nchar(1), 0x00D8) + N'] */ m = MAX(q.r) FROM
(SELECT TOP (@n) r = CHECKSUM(a.name, b.name) FROM sys.all_columns AS a CROSS JOIN sys.all_columns AS b) AS q;',
    @i integer = 0;

EXECUTE sys.sp_executesql @s, N'@n bigint', 1;

WHILE @i < 3
BEGIN
    EXECUTE sys.sp_executesql @s, N'@n bigint', 2000000;
    SELECT @i += 1;
END;
GO
EXECUTE sys.sp_query_store_flush_db;
"""

# What the plan cache holds for this database, one row per query_hash
TS_TRUTH_SQL = """
SET NOCOUNT ON;
SELECT
    'TS|id|' + CONVERT(varchar(20), q.query_id) + '|' + CONVERT(varchar(20), q.query_hash, 1) +
    '|' + CASE WHEN t.query_sql_text LIKE N'%fix[_]dd[_]1094[_]g%' THEN 'g' ELSE 'h' END
FROM sys.query_store_query AS q
JOIN sys.query_store_query_text AS t
  ON t.query_text_id = q.query_text_id
WHERE t.query_sql_text LIKE N'%fix[_]dd[_]1094[_][gh]%';

WITH
    s AS
(
    SELECT
        s.*,
        n = ROW_NUMBER() OVER (PARTITION BY s.query_hash ORDER BY s.last_execution_time DESC)
    FROM sys.dm_exec_query_stats AS s
    CROSS APPLY sys.dm_exec_plan_attributes(s.plan_handle) AS a
    CROSS APPLY sys.dm_exec_sql_text(s.sql_handle) AS t
    WHERE a.attribute = N'dbid'
    AND   CONVERT(integer, a.value) = DB_ID()
    AND   t.text LIKE N'%fix[_]dd[_]1094[_][gh]%'
    AND   t.text NOT LIKE N'%TS|%'
)
SELECT
    'TS|grant|' + CONVERT(varchar(20), s.query_hash, 1) + '|' +
    CONVERT(varchar(20), COUNT_BIG(*)) + '|' +
    CONVERT(varchar(20), SUM(s.total_grant_kb)) + '|' +
    CONVERT(varchar(20), MAX(CASE WHEN s.n = 1 THEN s.last_grant_kb END)) + '|' +
    CONVERT(varchar(20), MIN(s.min_grant_kb)) + '|' +
    CONVERT(varchar(20), MAX(s.max_grant_kb)) + '|' +
    CONVERT(varchar(20), SUM(s.total_used_grant_kb)) + '|' +
    CONVERT(varchar(20), MIN(s.min_used_grant_kb)) + '|' +
    CONVERT(varchar(20), SUM(s.total_ideal_grant_kb))
FROM s
GROUP BY
    s.query_hash;
"""

# The repaired texts, read back as bytes from the logging table
TS_LOGGED_SQL = """
SET NOCOUNT ON;
SELECT DISTINCT
    'TS|text|' + SUBSTRING(x.q, PATINDEX(N'%fix[_]dd[_]1094[_]t%', x.q), 14) + '|' +
    CONVERT(varchar(100), CONVERT(varbinary(40), SUBSTRING(x.q, CHARINDEX(N'[', x.q) + 1,
        CHARINDEX(N']', x.q) - CHARINDEX(N'[', x.q) - 1) COLLATE Latin1_General_BIN2), 2)
FROM dbo.ts_RuntimeStats AS r
CROSS APPLY (SELECT q = CONVERT(nvarchar(max), r.query_sql_text) COLLATE Latin1_General_BIN2) AS x
WHERE x.q LIKE N'%fix[_]dd[_]1094[_]t%';
"""


TS_LOGIN = "fix_dd_1094_login"

TS_LOGIN_DROP_SQL = """
SET NOCOUNT ON;
IF EXISTS (SELECT 1/0 FROM sys.database_principals AS dp WHERE dp.name = N'fix_dd_1094_login')
BEGIN
    DROP USER fix_dd_1094_login;
END;
IF EXISTS (SELECT 1/0 FROM sys.server_principals AS sp WHERE sp.name = N'fix_dd_1094_login')
BEGIN
    DROP LOGIN fix_dd_1094_login;
END;
"""

TS_LOGIN_SQL = TS_LOGIN_DROP_SQL + """
CREATE LOGIN fix_dd_1094_login WITH PASSWORD = N'Qs!perm_0123_Test', CHECK_POLICY = OFF;
CREATE USER fix_dd_1094_login FOR LOGIN fix_dd_1094_login;
GRANT EXECUTE ON dbo.sp_QuickieStore TO fix_dd_1094_login;
"""

TS_USER_SQL = """
SET NOCOUNT ON;
CREATE USER fix_dd_1094_login FOR LOGIN fix_dd_1094_login;
GRANT VIEW DATABASE STATE TO fix_dd_1094_login;
"""

# The repair of half surrogate pairs, run alone: Query Store cannot be given a
# text with a half at its very start. {declarations} is the procedure's own code.
TS_HALVES_SQL = """
SET NOCOUNT ON;
DECLARE
{declarations}
DECLARE
    @high nchar(1) = CONVERT(nchar(1), 0x3DD8),
    @low nchar(1) = CONVERT(nchar(1), 0x00DE),
    @other nchar(1) = CONVERT(nchar(1), 0x00D8),
    @emoji nvarchar(2) = CONVERT(nvarchar(2), 0x3DD800DE),
    @started datetime2(7);

CREATE TABLE
    #texts
(
    id integer NOT NULL,
    query_sql_text nvarchar(max) NOT NULL,
    expected nvarchar(max) NOT NULL
);

/* 3,000 halves of three values beside whole emojis, one at each end too */
INSERT
    #texts
VALUES
(
    1,
    @low + REPLICATE(CONVERT(nvarchar(max), @high + N'a' + @emoji + @low + N'b' + @other + N'c'), 1000) + @high,
    N'?' + REPLICATE(CONVERT(nvarchar(max), N'?a' + @emoji + N'?b?c'), 1000) + N'?'
),
(2, @emoji + N' x ' + @emoji, @emoji + N' x ' + @emoji),
(3, @low + @high, N'??'),
(4, @high + @high + @low + @low, N'?' + @emoji + N'?');

SELECT
    @surrogate_repair_sql = REPLACE(@surrogate_repair_sql, N'{{table}}', N'#texts'),
    @started = SYSDATETIME();

EXECUTE sys.sp_executesql
    @surrogate_repair_sql,
  N'@surrogate_any nvarchar(10),
    @surrogate_high_unpaired nvarchar(20),
    @surrogate_low_unpaired nvarchar(20),
    @surrogate_high_at_end nvarchar(10),
    @surrogate_low_at_start nvarchar(10)',
    @surrogate_any,
    @surrogate_high_unpaired,
    @surrogate_low_unpaired,
    @surrogate_high_at_end,
    @surrogate_low_at_start;

SELECT 'TS|halves_ms|' + CONVERT(varchar(20), DATEDIFF(MILLISECOND, @started, SYSDATETIME()));

SELECT
    'TS|halves|' + CONVERT(varchar(10), t.id) + '|' +
    CASE
        WHEN CONVERT(varbinary(max), t.query_sql_text) = CONVERT(varbinary(max), t.expected)
        THEN 'right'
        ELSE 'wrong'
    END
FROM #texts AS t;
"""


def ts_halves_sql():
    """TS_HALVES_SQL with the declarations and the repair text of the procedure."""
    path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..",
                        "sp_QuickieStore.sql")
    with open(path, encoding="utf-8-sig") as f:
        source = f.read()
    start = source.index("    @surrogate_any nvarchar(10) =")
    # The repair text is one string: it ends at the first quote and semicolon
    # that close a line after it starts.
    end = source.index("';\n", source.index("@surrogate_repair_sql = N'", start)) + 3
    declarations = source[start:end].replace(
        "@surrogate_repair_sql nvarchar(max);\n\nSELECT\n    @surrogate_repair_sql = N'",
        "@surrogate_repair_sql nvarchar(max) = N'")
    return TS_HALVES_SQL.format(declarations=declarations)


def ts_close(got, expected):
    """sqlcmd prints a float with about six decimals."""
    got = number(got)
    return got is not None and abs(got - expected) <= 2e-6


def text_sort_expert_tests(server, password, R):
    """Query texts that FOR XML cannot take, the sort order of values that print
    alike, the plan cache numbers of expert mode, hash totals and
    executions_per_second."""
    G = "TextSortExpert"
    try:
        out, err = _sqlcmd(server, password, TS_CREATE_SQL)
        errs = find_sql_errors(out + "\n" + err)
        errs += qs_warm_up(server, password, TS_DB)
        for db, sql in ((TS_OTHER_DB, TS_OTHER_SQL), (TS_DB, TS_WORK_SQL)):
            path = None
            try:
                # GO needs a script file
                with tempfile.NamedTemporaryFile("w", suffix=".sql", delete=False,
                                                 encoding="ascii") as f:
                    f.write(sql)
                    path = f.name
                r = subprocess.run(
                    _sqlcmd_prefix() + ["-S", server, "-U", "sa", "-P", password,
                                        "-d", db, "-i", path],
                    capture_output=True, timeout=120)
                errs += find_sql_errors(r.stdout.decode("utf-8", errors="replace") +
                                        r.stderr.decode("utf-8", errors="replace"))
            finally:
                if path:
                    os.remove(path)
        R.check(G, "fixture built", not errs, str(errs[:3]))
        if errs:
            return

        def qs(extra):
            return run_qs(server, password, ", @hide_help_table = 1" + extra,
                          database_name=TS_DB)

        # ---- plan cache numbers ----
        # First, because a server that is short of memory soon drops these plans.
        out, err = _sqlcmd(server, password, TS_TRUTH_SQL, database=TS_DB)
        queries = re.findall(r"TS\|id\|(\d+)\|(0x[0-9A-F]+)\|([gh])", out)
        truth = dict((f[0], [float(v) for v in f[1:]]) for f in
                     (m.split("|") for m in re.findall(r"TS\|grant\|(\S+)", out)))
        g_hashes = set(h for _i, h, k in queries if k == "g")
        h_hashes = set(h for _i, h, k in queries if k == "h")
        R.check(G, "one text has two cached plans, another has two query_hash values",
                len(g_hashes) == 1 and truth.get(min(g_hashes or [""]), [0])[0] == 2
                and len(h_hashes) == 2, "queries=%s truth=%s" % (queries, truth))

        out, combined = qs(", @expert_mode = 1, @format_output = 0, "
                           "@query_text_search = 'fix_dd_1094_'")
        got = dict((r["query_id"], r) for r in source_rows(out, "resource_stats"))
        for query_id, query_hash, kind in queries:
            row = got.get(query_id, {})
            expected = truth.get(query_hash)
            columns = ("total_grant_mb", "last_grant_mb", "min_grant_mb", "max_grant_mb",
                       "total_used_grant_mb", "min_used_grant_mb", "total_ideal_grant_mb")
            R.check(G, "query %s (%s) has the plan cache numbers of this database and hash"
                    % (query_id, kind),
                    expected is not None and all(
                        ts_close(row.get(c), v / 1024.0)
                        for c, v in zip(columns, expected[1:])),
                    "got %s expected kb %s" % ([row.get(c) for c in columns],
                                               expected and expected[1:]))

        # ---- query texts ----
        for name, extra in (("main result", ", @query_text_search = 'fix_dd_1094_t'"),
                            ("@find_high_impact", ", @find_high_impact = 1"),
                            ("@find_parameter_sensitive", ", @find_parameter_sensitive = 1")):
            out, combined = qs(extra)
            errs = find_sql_errors(combined)
            R.check(G, "%s runs with half a surrogate pair in a text" % name,
                    not errs, str(errs[:2]))
            R.check(G, "%s shows the repaired text" % name, "fix_dd_1094_t9 [?]" in out, "")
            R.check(G, "%s prints no join order warning" % name,
                    "join order" not in combined, "")

        out, combined = qs(", @query_text_search = 'fix_dd_1094_t', @log_to_table = 1, "
                           "@log_database_name = '%s', @log_schema_name = 'dbo', "
                           "@log_table_name_prefix = 'ts'" % TS_DB)
        errs = find_sql_errors(combined)
        out, err = _sqlcmd(server, password, TS_LOGGED_SQL, database=TS_DB)
        texts = dict((m[0].split("_")[-1].strip(), m[1]) for m in
                     re.findall(r"TS\|text\|(fix_dd_1094_t\d)\|([0-9A-F]+)", out))
        # ? is 3F00, the whole emoji is 3DD800DE
        for marker, expected in (("t1", "3F00"), ("t2", "3F00"), ("t3", "3F003F00"),
                                 ("t4", "3DD800DE"),
                                 ("t5", "3F003DD800DE3F003F003F00")):
            R.check(G, "text %s has ? for what XML cannot take, and nothing else changed" % marker,
                    texts.get(marker) == expected,
                    "got %s expected %s %s" % (texts.get(marker), expected, errs[:1]))

        out, err = _sqlcmd(server, password, ts_halves_sql(), database=TS_DB)
        errs = find_sql_errors(out + "\n" + err)
        results = dict(re.findall(r"TS\|halves\|(\d)\|(\w+)", out))
        R.check(G, "every half is replaced, at both ends too, and whole emojis stay",
                results == dict((n, "right") for n in "1234"),
                "%s %s" % (results, errs[:2]))
        took = re.search(r"TS\|halves_ms\|(\d+)", out)
        R.check(G, "3,000 halves in one text are repaired in under 2 seconds",
                took is not None and int(took.group(1)) < 2000,
                "ms=%s" % (took.group(1) if took else None))

        # ---- sort order ----
        sorts = (("cpu", "avg_cpu_time_ms"), ("duration", "avg_duration_ms"),
                 ("logical reads", "avg_logical_io_reads_mb"),
                 ("total logical reads", "total_logical_io_reads_mb"),
                 ("writes", "avg_logical_io_writes_mb"),
                 ("log", "avg_log_bytes_used_mb"),
                 ("total cpu", "total_cpu_time_ms"), ("rows", "avg_rowcount"))
        out, _ = _sqlcmd(server, password, "SET NOCOUNT ON; SELECT 'TS|major|' + "
                         "CONVERT(varchar(10), SERVERPROPERTY('ProductMajorVersion'));")
        major = re.search(r"TS\|major\|(\d+)", out)
        if major and int(major.group(1)) < 14:
            # Query Store has no log bytes before SQL Server 2017
            sorts = tuple(x for x in sorts if x[0] != "log")
        batch = "SET NOCOUNT ON;\n"
        for sort_order, _column in sorts:
            for fo in (0, 1):
                batch += ("SELECT marker = 'TS_RUN|%s|%d';\n"
                          "EXECUTE dbo.sp_QuickieStore @database_name = '%s', "
                          "@hide_help_table = 1, @expert_mode = 1, @format_output = %d, "
                          "@sort_order = '%s', @query_text_search = 'fix_dd_1094_w';\n"
                          % (sort_order, fo, TS_DB, fo, sort_order))
        out, err = _sqlcmd(server, password, batch, timeout=200)
        runs = {}
        current = None
        for header, rows in result_sets(out):
            if header == ["marker"] and rows:
                current = tuple(rows[0][0].split("|")[1:])
                runs[current] = []
            elif header[0] == "source" and current:
                runs[current] += [dict(zip(header, r)) for r in rows
                                  if r[0] == "runtime_stats"]
        errs = find_sql_errors(out + "\n" + err)
        R.check(G, "sort order runs are clean", not errs, str(errs[:2]))
        for sort_order, column in sorts:
            raw = runs.get((sort_order, "0"), [])
            formatted = runs.get((sort_order, "1"), [])
            values = [number(r.get(column)) for r in raw]
            R.check(G, "@sort_order = '%s' is ordered by the value" % sort_order,
                    len(values) == 4 and None not in values
                    and values == sorted(values, reverse=True),
                    "values=%s" % values)
            ids = [r.get("query_id") for r in formatted]
            R.check(G, "@sort_order = '%s' has one order for both formats" % sort_order,
                    len(ids) == 4 and ids == [r.get("query_id") for r in raw],
                    "formatted=%s raw=%s" % (ids, [r.get("query_id") for r in raw]))

        # ---- executions_per_second and hash totals ----
        out, combined = qs(", @format_output = 0, @include_query_hash_totals = 1, "
                           "@query_text_search = 'fix_dd_1094_w'")
        rows = source_rows(out, "runtime_stats")
        R.check(G, "one execution is one execution per second",
                len(rows) == 4 and all(ts_close(r.get("executions_per_second"), 1) for r in rows),
                "got %s" % [r.get("executions_per_second") for r in rows])
        totals = {}
        for r in rows:
            totals[r["query_hash"]] = totals.get(r["query_hash"], 0) + \
                (number(r.get("total_logical_io_reads_mb")) or 0)
        R.check(G, "hash totals are not rounded with @format_output = 0",
                len(rows) == 4 and all(
                    ts_close(r.get("total_logical_io_reads_mb_by_query_hash"),
                             totals[r["query_hash"]]) for r in rows),
                "got %s expected %s" % (
                    [r.get("total_logical_io_reads_mb_by_query_hash") for r in rows], totals))

        # ---- a login with rights in the database only ----
        out, err = _sqlcmd(server, password, TS_LOGIN_SQL)
        errs = find_sql_errors(out + "\n" + err)
        out, err = _sqlcmd(server, password, TS_USER_SQL, database=TS_DB)
        errs += find_sql_errors(out + "\n" + err)
        R.check(G, "a login with VIEW DATABASE STATE only created", not errs, str(errs))
        for name, extra in (("defaults", "@database_name = '%s'" % TS_DB),
                            ("@expert_mode = 1",
                             "@database_name = '%s', @expert_mode = 1" % TS_DB),
                            ("@get_all_databases = 1",
                             "@get_all_databases = 1, @include_databases = N'%s', "
                             "@expert_mode = 1" % TS_DB)):
            out, err = _sqlcmd(
                server, password,
                "SET NOCOUNT ON; EXECUTE AS LOGIN = N'%s'; EXECUTE dbo.sp_QuickieStore "
                "%s; REVERT;" % (TS_LOGIN, extra))
            combined = out + "\n" + err
            errs = find_sql_errors(combined)
            rows = result_rows(out)
            R.check(G, "a database-only login gets its rows with %s" % name,
                    completed(out) and not errs and rows > 0,
                    "completed=%s rows=%d %s" % (completed(out), rows, errs[:2]))
            R.check(G, "a database-only login is told once what is missing with %s" % name,
                    combined.count("memory grant and thread numbers from the plan cache") == 1
                    and not source_rows(out, "resource_stats"), "")
    except Exception as e:
        R.check(G, "text, sort and expert tests ran", False, repr(e))
    finally:
        _sqlcmd(server, password, TS_LOGIN_DROP_SQL)
        _sqlcmd(server, password, TS_DROP_SQL)



# Review fixes, one small database. Two statements in a procedure (the sort
# gets a memory grant, the count after it does not), a function and a trigger
# for the wildcard @procedure_name search, and a second database made READ_ONLY.
QM_DB = TEST_DB + "_qm"
QM_RO_DB = TEST_DB + "_qmro"
QM_LONG_DB = (TEST_DB + "_qmlong_" + "q" * 127)[:127]

QM_FIXTURE_SQL = """
SET NOCOUNT ON;
IF DB_ID(N'{db}') IS NOT NULL
BEGIN
    ALTER DATABASE {db} SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE {db};
END;
CREATE DATABASE {db};
ALTER DATABASE {db} SET QUERY_STORE = ON
    (OPERATION_MODE = READ_WRITE, INTERVAL_LENGTH_MINUTES = 1,
     QUERY_CAPTURE_MODE = ALL);
""".format(db=QM_DB)

QM_WAIT_SQL = """
SET NOCOUNT ON;
DECLARE @tries integer = 0;
WHILE @tries < 30
AND   NOT EXISTS (SELECT 1/0 FROM sys.database_query_store_options AS dqso
                  WHERE dqso.actual_state_desc = N'READ_WRITE')
BEGIN
    WAITFOR DELAY '00:00:01';
    SET @tries += 1;
END;
"""

QM_SCHEMA_SQL = QM_WAIT_SQL + """
CREATE TABLE dbo.qm_t (id integer NOT NULL, v varchar(100) NOT NULL);
INSERT dbo.qm_t (id, v)
SELECT TOP (40000) ROW_NUMBER() OVER (ORDER BY (SELECT 1)), REPLICATE('x', 50)
FROM sys.all_columns AS a CROSS JOIN sys.all_columns AS b;
EXECUTE (N'CREATE PROCEDURE dbo.qm_two_stmt AS BEGIN
SELECT t.id, t.v FROM dbo.qm_t AS t ORDER BY t.v DESC, t.id;
SELECT COUNT_BIG(*) AS qm_trivial FROM dbo.qm_t AS t;
END;');
EXECUTE (N'CREATE FUNCTION dbo.qm_tvf_fn (@n integer) RETURNS @r TABLE (id integer, v varchar(100)) AS BEGIN
INSERT @r SELECT TOP (100) t.id, t.v FROM dbo.qm_t AS t WHERE t.id > @n ORDER BY t.v;
RETURN;
END;');
EXECUTE (N'CREATE TRIGGER dbo.qm_trg_ins ON dbo.qm_t AFTER INSERT AS BEGIN
SELECT COUNT_BIG(*) AS qm_trg_cnt FROM inserted AS i;
END;');
"""

QM_RUNS_SQL = """
SET NOCOUNT ON;
EXECUTE dbo.qm_two_stmt;
EXECUTE dbo.qm_two_stmt;
EXECUTE dbo.qm_two_stmt;
SELECT c = COUNT_BIG(*) FROM dbo.qm_tvf_fn(5);
SELECT c = COUNT_BIG(*) FROM dbo.qm_tvf_fn(5);
INSERT dbo.qm_t (id, v) VALUES (-1, 'trg');
INSERT dbo.qm_t (id, v) VALUES (-2, 'trg');
EXECUTE sys.sp_query_store_flush_db;
"""

QM_RO_SQL = """
SET NOCOUNT ON;
IF DB_ID(N'{db}') IS NOT NULL
BEGIN
    ALTER DATABASE {db} SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE {db};
END;
CREATE DATABASE {db};
ALTER DATABASE {db} SET QUERY_STORE = ON
    (OPERATION_MODE = READ_WRITE, INTERVAL_LENGTH_MINUTES = 1,
     QUERY_CAPTURE_MODE = ALL);
""".format(db=QM_RO_DB)

QM_RO_LOAD_SQL = QM_WAIT_SQL + """
CREATE TABLE dbo.qm_ro (id integer NOT NULL);
INSERT dbo.qm_ro (id) VALUES (1);
EXECUTE (N'SELECT c = COUNT_BIG(*) FROM dbo.qm_ro AS r;');
EXECUTE sys.sp_query_store_flush_db;
"""

# A 127 character name quotes to 129 characters, which the 128 character
# variable the quoted name was kept in cut off. The files are named, because
# the default file name would be too long for the path.
QM_LONG_SQL = """
SET NOCOUNT ON;
DECLARE @path nvarchar(260) = CONVERT(nvarchar(260), SERVERPROPERTY('InstanceDefaultDataPath')),
        @sql nvarchar(max);
IF DB_ID(N'{db}') IS NOT NULL
BEGIN
    SELECT @sql = N'ALTER DATABASE [{db}] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [{db}];';
    EXECUTE (@sql);
END;
SELECT @sql = N'CREATE DATABASE [{db}] ON (NAME = qm_long_d, FILENAME = N''' + @path + N'qm_long.mdf'')'
            + N' LOG ON (NAME = qm_long_l, FILENAME = N''' + @path + N'qm_long.ldf'');'
            + N' ALTER DATABASE [{db}] SET QUERY_STORE = ON (OPERATION_MODE = READ_WRITE, QUERY_CAPTURE_MODE = ALL);';
EXECUTE (@sql);
""".format(db=QM_LONG_DB)

QM_LONG_LOAD_SQL = QM_WAIT_SQL + """
CREATE TABLE dbo.qm_long (id integer NOT NULL);
INSERT dbo.qm_long (id) VALUES (1);
EXECUTE (N'SELECT c = COUNT_BIG(*) FROM dbo.qm_long AS l;');
EXECUTE sys.sp_query_store_flush_db;
"""

QM_CLEANUP_SQL = """
SET NOCOUNT ON;
IF DB_ID(N'{a}') IS NOT NULL
BEGIN
    ALTER DATABASE {a} SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE {a};
END;
IF DB_ID(N'{b}') IS NOT NULL
BEGIN
    ALTER DATABASE {b} SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE {b};
END;
IF DB_ID(N'{c}') IS NOT NULL
BEGIN
    ALTER DATABASE [{c}] SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE [{c}];
END;
""".format(a=QM_DB, b=QM_RO_DB, c=QM_LONG_DB)


def misc_fix_tests(server, password, R):
    """Smaller fixes found in review: the last grant and thread columns come
    from their own statement, the read only reason is spelled out, the
    @find_high_impact tie-break and Business label, no stray result sets, the
    wildcard @procedure_name search, and a 127 character database name."""
    G = "MiscFixes"
    try:
        _sqlcmd(server, password, QM_FIXTURE_SQL)
        out, err = _sqlcmd(server, password, QM_SCHEMA_SQL, database=QM_DB, timeout=300)
        errs = find_sql_errors(out + "\n" + err)
        R.check(G, "fixture built", not errs, str(errs[:2]))
        if errs:
            return
        out, err = _sqlcmd(server, password, QM_RUNS_SQL, database=QM_DB, timeout=300)
        errs = find_sql_errors(out + "\n" + err)
        R.check(G, "fixture queries ran", not errs, str(errs[:2]))
        if errs:
            return

        # The sort statement's grant, with the cheaper count after it in the
        # same procedure: the last grant was the count's, 0.
        out, combined = run_qs(server, password,
                               ", @expert_mode = 1, @procedure_name = 'qm_two_stmt'",
                               database_name=QM_DB)
        rows = []
        for line in out.splitlines():
            cols = line.split("\t")
            if cols[0] == "resource_stats" and len(cols) > 5:
                rows.append((cols[4].replace(",", ""), cols[5].replace(",", "")))
        granted = [r for r in rows if r[0].isdigit() and int(r[0]) > 0]
        R.check(G, "a statement with a grant is found (control for the check below)",
                len(granted) >= 1, "resource_stats rows: %s" % rows)
        R.check(G, "last_grant_mb is the statement's own, not the next statement's",
                all(r[1].isdigit() and int(r[1]) > 0 for r in granted),
                "total/last grant: %s" % granted)

        # @find_high_impact: the tie-break maps the share columns that exist,
        # a 'total ' sort order too. MadeUpRows has the work hours that cross midnight.
        out, combined = run_qs(server, password,
                               ", @find_high_impact = 1, @sort_order = 'total tempdb', "
                               "@debug = 1",
                               database_name=QM_DB)
        R.check(G, "@find_high_impact breaks ties on the tempdb share for 'total tempdb'",
                "o.tempdb_share DESC" in combined, "tie-break column not tempdb_share")

        # Only the hints switch, without expert mode: no resource stats set.
        # The switch exists on SQL Server 2022 and later only.
        vout, _ = _sqlcmd(server, password,
                          "SET NOCOUNT ON; SELECT 'MAJOR:' + "
                          "CONVERT(varchar(10), SERVERPROPERTY('ProductMajorVersion'));")
        vm = re.search(r"MAJOR:(\d+)", vout)
        if vm and int(vm.group(1)) >= 16:
            out, combined = run_qs(server, password,
                                   ", @only_queries_with_hints = 1, "
                                   "@procedure_name = 'qm_two_stmt'",
                                   database_name=QM_DB)
            R.check(G, "@only_queries_with_hints alone returns no resource stats set",
                    completed(out) and "resource_stats" not in out
                    and "#dm_exec_query_stats is empty" not in out,
                    "resource stats output without expert mode")

        # Wildcard @procedure_name: functions and triggers are found, and no
        # match is a message, not an error that prints the dynamic SQL.
        for pattern, label in (("qm[_]tvf%", "a function"), ("qm[_]trg%", "a trigger")):
            out, combined = run_qs(server, password,
                                   ", @procedure_name = '%s'" % pattern,
                                   database_name=QM_DB)
            R.check(G, "wildcard @procedure_name finds %s" % label,
                    "No object_ids were found" not in combined and "runtime_stats" in out,
                    "no rows for %s" % pattern)
        out, combined = run_qs(server, password,
                               ", @procedure_name = 'qm_nomatch%'",
                               database_name=QM_DB)
        R.check(G, "wildcard @procedure_name with no match says so",
                "No object_ids were found" in combined, "message missing")
        R.check(G, "wildcard @procedure_name with no match is not an error",
                "Msg 50000" not in combined and "current dynamic sql" not in combined,
                "raised an error and printed the dynamic SQL")

        # A read only database shows why Query Store is read only.
        _sqlcmd(server, password, QM_RO_SQL)
        _sqlcmd(server, password, QM_RO_LOAD_SQL, database=QM_RO_DB)
        out, err = _sqlcmd(server, password,
                           "ALTER DATABASE %s SET READ_ONLY WITH ROLLBACK IMMEDIATE;" % QM_RO_DB)
        R.check(G, "database set read only", not find_sql_errors(out + "\n" + err),
                str(find_sql_errors(out + "\n" + err)[:2]))
        out, combined = run_qs(server, password, ", @expert_mode = 1",
                               database_name=QM_RO_DB)
        R.check(G, "read only database: reason is spelled out",
                "Database is read-only" in out and "WOAH" not in out,
                "reason: %s" % [l for l in out.splitlines()
                                if l.startswith("query_store_options")][:1])

        # A 127 character database name.
        out, err = _sqlcmd(server, password, QM_LONG_SQL)
        errs = find_sql_errors(out + "\n" + err)
        R.check(G, "127 character database created", not errs, str(errs[:2]))
        if not errs:
            _sqlcmd(server, password, QM_LONG_LOAD_SQL, database=QM_LONG_DB)
            out, combined = run_qs(server, password, ", @expert_mode = 1",
                                   database_name=QM_LONG_DB)
            R.check(G, "a 127 character database name runs without a syntax error",
                    completed(out) and not find_sql_errors(combined),
                    str(find_sql_errors(combined)[:2]))
    finally:
        _sqlcmd(server, password, QM_CLEANUP_SQL)


def end_date_tests(server, password, R):
    """Only @end_date given: the window is the seven days before it, with the
    offset it was given in. It used to start at the default start date, which
    an older @end_date is before, so the window moved to seven days after
    that start date and the date asked for was ignored."""
    G = "EndDateOnly"
    # The two dates are read from the @debug parameters row. @debug = 1 runs
    # against master, which has no Query Store data, for the reason given in
    # smoke_tests: against the fixture, debug mode returns the generated SQL
    # as XML columns, go-sqlcmd renders those so slowly that the capture times
    # out (it hung the 2022 and 2025 CI jobs for the full 300 seconds), and
    # the parameters row is not worth that. The date logic runs before the
    # database is checked, so master reaches the same row.
    out, combined = run_qs(server, password,
                           ", @debug = 1, @end_date = '2020-10-01 12:00:00 -05:00'",
                           database_name="master")
    params = [dict(zip(h, r)) for h, rows in result_sets(out)
              if h and h[0] == "parameter_type"
              for r in rows if r and r[0] == "procedure_parameters"]
    R.check(G, "@debug = 1 with only an old @end_date reaches the parameters row",
            not find_sql_errors(combined) and len(params) == 1,
            str(find_sql_errors(combined)[:2]))
    if len(params) == 1:
        start, end = params[0].get("start_date", ""), params[0].get("end_date", "")
        R.check(G, "@end_date is used as given", end.startswith("2020-10-01 17:00:00"),
                "end_date=%s" % end)
        R.check(G, "@start_date is seven days before @end_date",
                start.startswith("2020-09-24 17:00:00"), "start_date=%s" % start)

    # The same call without @debug, against the fixture: a database with
    # Query Store data runs to the end, and the period line shows the window.
    out, combined = run_qs(server, password,
                           ", @end_date = '2020-10-01 12:00:00 -05:00'")
    R.check(G, "a database with Query Store data runs to the end with only an old @end_date",
            completed(out) and not find_sql_errors(combined),
            str(find_sql_errors(combined)[:2]))
    # The line is in server local time with its offset, so compare the instants
    line = re.search(r"query store data for period (.{19}) (.{6}) through (.{19}) (.{6})", out)
    shown = [datetime.datetime.fromisoformat(line.group(i) + line.group(i + 1))
             for i in (1, 3)] if line else []
    wanted = [datetime.datetime(2020, m, d, 17, tzinfo=datetime.timezone.utc)
              for m, d in ((9, 24), (10, 1))]
    R.check(G, "the period line shows the same window", shown == wanted,
            str(line and line.groups()))


# Regression comparison and date handling
RD_DB = "fix_dd_1092_reg"
RD_DAY_DB = "fix_dd_1092_day"

RD_DROP_SQL = """
IF DB_ID(N'{db}') IS NOT NULL
BEGIN
    ALTER DATABASE {db} SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE {db};
END;
"""

# The flush interval is long, so the baseline runs stay in their own runtime
# stats rows: they are flushed, and the current runs after them are not.
RD_CREATE_SQL = RD_DROP_SQL + """
CREATE DATABASE {db};
ALTER DATABASE {db} SET RECOVERY SIMPLE;
ALTER DATABASE {db} SET QUERY_STORE = ON
    (OPERATION_MODE = READ_WRITE, QUERY_CAPTURE_MODE = ALL,
     DATA_FLUSH_INTERVAL_SECONDS = 3600, INTERVAL_LENGTH_MINUTES = {minutes});
"""

RD_SCHEMA_SQL = """
SET NOCOUNT ON;
CREATE TABLE dbo.w (n integer NOT NULL PRIMARY KEY);
/* One table for each proc, so that each has its own query hash */
DECLARE @p nvarchar(10), @s nvarchar(max);
DECLARE p CURSOR LOCAL FAST_FORWARD FOR SELECT v.p FROM (VALUES (N'new'), (N'new2'), (N'grow'), (N'fall')) AS v (p);
OPEN p;
FETCH NEXT FROM p INTO @p;
WHILE @@FETCH_STATUS = 0
BEGIN
    SET @s = N'CREATE TABLE dbo.w_' + @p + N' (n integer NOT NULL PRIMARY KEY, pad char(200) NOT NULL);
INSERT dbo.w_' + @p + N' (n, pad)
SELECT TOP (2000) ROW_NUMBER() OVER (ORDER BY (SELECT NULL)), ''x''
FROM sys.all_columns AS a CROSS JOIN sys.all_columns AS b;';
    EXECUTE (@s);
    SET @s = N'CREATE PROCEDURE dbo.rd_' + @p + N' @m integer AS UPDATE /*rd_' + @p + N'*/ w SET w.pad = CONVERT(char(200), NEWID()) FROM dbo.w_' + @p + N' AS w WHERE w.n <= @m;';
    EXECUTE (@s);
    FETCH NEXT FROM p INTO @p;
END;
"""

# One run of each proc, and {count} ad hoc queries with one query hash. Each
# update starts from clean pages, so its writes are counted.
RD_RUN_SQL = """
SET NOCOUNT ON;
CHECKPOINT; EXECUTE dbo.rd_new {new};
CHECKPOINT; EXECUTE dbo.rd_new2 {new2};
CHECKPOINT; EXECUTE dbo.rd_grow {grow};
CHECKPOINT; EXECUTE dbo.rd_fall {fall};
DECLARE @i integer = 0, @s nvarchar(500);
WHILE @i < {count}
BEGIN
    SET @s = N'SELECT /*rd_exec*/ c = COUNT_BIG(*) FROM dbo.w AS w WHERE w.n = ' + CONVERT(nvarchar(10), {count} * 100 + @i) + N' AND w.n > (SELECT -1);';
    EXECUTE (@s);
    SET @i += 1;
END;
"""


# Query Store adds up executions in the background, so wait until it has them all.
RD_WAIT_SQL = """
SET NOCOUNT ON;
DECLARE @stop datetime2 = DATEADD(SECOND, 30, SYSUTCDATETIME()), @n bigint = 0;
WHILE @n < {total} AND SYSUTCDATETIME() < @stop
BEGIN
    SELECT @n = SUM(r.count_executions)
    FROM sys.query_store_runtime_stats AS r
    JOIN sys.query_store_plan AS p ON p.plan_id = r.plan_id
    JOIN sys.query_store_query AS q ON q.query_id = p.query_id
    JOIN sys.query_store_query_text AS t ON t.query_text_id = q.query_text_id
    WHERE t.query_sql_text LIKE N'SELECT /*rd[_]exec*/%';
    SET @n = ISNULL(@n, 0);
    IF @n < {total} WAITFOR DELAY '00:00:00.250';
END;
IF @n < {total} RAISERROR(N'Query Store has %I64d of {total} rd_exec executions', 16, 1, @n);
"""


def regression_date_tests(server, password, R):
    """Regression comparisons (executions, relative change from 0, overlapping
    periods, hash totals per period) and the dates (long intervals, a replaced
    @end_date, offsets, dates at the end of 9999)."""
    G = "RegressionDates"
    change = "change_in_average_for_query_hash_since_regression_time_period"
    period = "from_regression_baseline_time_period"

    def run(extra, database=RD_DB):
        out, combined = run_qs(server, password, extra, database_name=database)
        return out, combined, source_rows(out, "runtime_stats")

    def mark(row):
        found = re.search(r"/\*(rd_\w+)\*/", row.get("query_sql_text", ""))
        return found.group(1) if found else ""

    def value(sql, database="master"):
        out, _ = _sqlcmd(server, password, "SET NOCOUNT ON; " + sql, database=database)
        found = re.search(r"RD\|([^\r\n\t]+)", out)
        return found.group(1).strip() if found else ""

    try:
        errs = []
        for db, minutes in ((RD_DB, 60), (RD_DAY_DB, 1440)):
            out, err = _sqlcmd(server, password, RD_CREATE_SQL.format(db=db, minutes=minutes))
            errs += find_sql_errors(out + "\n" + err)
            errs += qs_warm_up(server, password, db)
        out, err = _sqlcmd(server, password, RD_SCHEMA_SQL, database=RD_DB)
        errs += find_sql_errors(out + "\n" + err)
        now = "SELECT 'RD|' + CONVERT(varchar(40), SYSDATETIMEOFFSET(), 121);"
        begin = value(now)
        out, err = _sqlcmd(server, password,
                           RD_RUN_SQL.format(new=0, new2=0, grow=200, fall=1600, count=3)
                           + RD_WAIT_SQL.format(total=3)
                           + "EXECUTE sys.sp_query_store_flush_db;", database=RD_DB)
        errs += find_sql_errors(out + "\n" + err)
        # Of the two changes from 0, the larger goes to the larger query_hash
        big = value("SELECT TOP (1) 'RD|' + OBJECT_NAME(q.object_id) FROM sys.query_store_query AS q "
                    "WHERE q.object_id IN (OBJECT_ID(N'dbo.rd_new'), OBJECT_ID(N'dbo.rd_new2')) "
                    "ORDER BY q.query_hash DESC;", database=RD_DB)
        small = "rd_new" if big == "rd_new2" else "rd_new2"
        sizes = {"new": 200, "new2": 200}
        sizes[big[3:] or "new"] = 1600
        split = value("WAITFOR DELAY '00:00:00.100'; " + now)
        out, err = _sqlcmd(server, password,
                           "WAITFOR DELAY '00:00:00.100';"
                           + RD_RUN_SQL.format(grow=400, fall=200, count=60, **sizes)
                           + RD_WAIT_SQL.format(total=63),
                           database=RD_DB)
        errs += find_sql_errors(out + "\n" + err)
        end = value("SELECT 'RD|' + CONVERT(varchar(40), DATEADD(MINUTE, 5, SYSDATETIMEOFFSET()), 121);")
        R.check(G, "fixture built", not errs and bool(begin and split and end and big), str(errs[:2]))
        if errs:
            return

        current = (", @start_date = '%s', @end_date = '%s', @format_output = 0"
                   ", @query_text_search = 'rd_'" % (split, end))
        baseline = ", @regression_baseline_start_date = '%s'" % begin
        both = baseline + ", @regression_baseline_end_date = '%s'" % split + current

        out, combined, rows = run(both + ", @sort_order = 'executions', @top = 10"
                                  ", @include_query_hash_totals = 1")
        execs = [r for r in rows if mark(r) == "rd_exec"]
        changes = sorted(set(number(r.get(change)) for r in execs), key=str)
        R.check(G, "'executions' compares the total executions of the query hash",
                changes == [57.0], "%s %s" % (changes, find_sql_errors(combined)[:2]))
        totals = sorted(set((r.get(period), r.get("count_executions_by_query_hash"))
                            for r in execs))
        R.check(G, "each period has its own query hash totals",
                totals == [("No", "60"), ("Yes", "3")], str(totals))

        relative = both + ", @sort_order = 'writes', @regression_comparator = 'relative'"
        out, combined, rows = run(relative + ", @top = 1")
        picked = sorted(set(mark(r) for r in rows))
        R.check(G, "relative: the largest change from 0 is first in the TOP",
                picked == [big], "%s %s" % (picked, find_sql_errors(combined)[:2]))
        for direction, fmt in (("regressed", 0), ("regressed", 1),
                               ("improved", 0), ("improved", 1)):
            out, combined, rows = run(
                relative.replace("@format_output = 0", "@format_output = %d" % fmt)
                + ", @top = 10, @regression_direction = '%s'" % direction)
            order = [mark(r) for r in rows]
            new = [r.get(change) for r in rows if mark(r) in (big, small)]
            expected = (order[:4] if direction == "regressed" else order[-4:])
            R.check(G, "relative %s, @format_output = %d: changes from 0 sort %s, largest first"
                    % (direction, fmt, "first" if direction == "regressed" else "last"),
                    expected == [big, big, small, small] and new == ["NULL"] * 4,
                    "%s %s %s" % (order[:3] + order[-3:], new, find_sql_errors(combined)[:2]))
            if direction == "regressed" and fmt == 0:
                zero = sorted(set(r.get(change) for r in rows if mark(r) == "rd_exec"))
                R.check(G, "relative: 0 before and 0 now is a change of 0",
                        [number(z) for z in zero] == [0.0], str(zero))

        out, combined, rows = run(baseline + current + ", @top = 10, @sort_order = 'executions'")
        changes = sorted(set(number(r.get(change)) for r in rows
                             if mark(r) == "rd_exec"), key=str)
        R.check(G, "a filled-in baseline end stops at @start_date",
                changes == [57.0], "%s %s" % (changes, find_sql_errors(combined)[:2]))
        out, combined, rows = run(baseline + ", @regression_baseline_end_date = '%s'" % end
                                  + current)
        R.check(G, "overlapping periods are an error",
                "overlaps the current period" in combined and not completed(out),
                combined[-300:])

        for mode in ("@find_high_impact", "@find_parameter_sensitive"):
            out, combined, rows = run(baseline + ", @regression_baseline_end_date = '%s'" % end
                                      + current + ", %s = 1" % mode)
            R.check(G, "%s ignores an overlapping baseline" % mode,
                    "are ignored with" in combined and "overlaps the current" not in combined
                    and not find_sql_errors(combined), combined[-300:])

        def day(ago):
            return value("SELECT 'RD|' + CONVERT(char(10), "
                         "DATEADD(DAY, -%d, SYSUTCDATETIME()), 23);" % ago)

        moved = "starts where the baseline ends"
        west = value("SELECT 'RD|' + CONVERT(varchar(11), "
                     "DATEDIFF(MINUTE, SYSDATETIME(), SYSUTCDATETIME()));")
        week = (", @regression_baseline_start_date = '%s'"
                ", @regression_baseline_end_date = '%s'")
        out, combined, rows = run(week % (day(14), day(7)))
        # West of UTC the local end of the baseline is after the default start
        R.check(G, "the week before, without @start_date, runs",
                completed(out) and not find_sql_errors(combined)
                and (moved in combined) == (int(west or 0) > 0), combined[-300:])
        ago = day(3)
        out, combined, rows = run(week % (day(10), ago))
        line = re.search(r"query store data for period (.{19})", out)
        R.check(G, "without @start_date the current period starts at the baseline end",
                completed(out) and moved in combined
                and bool(line) and line.group(1) == ago + " 00:00:00",
                "%s %s" % (line and line.group(1), combined[-300:]))
        out, combined, rows = run(baseline + ", @regression_baseline_end_date = '%s'" % split
                                  + ", @format_output = 0, @query_text_search = 'rd_'"
                                  ", @top = 10, @sort_order = 'executions'")
        changes = sorted(set(number(r.get(change)) for r in rows
                             if mark(r) == "rd_exec"), key=str)
        R.check(G, "the moved start filters the current period",
                moved in combined and changes == [57.0],
                "%s %s" % (changes, combined[-300:]))
        out, combined, rows = run(week % (day(10), ago) + ", @start_date = '%s'" % day(7))
        R.check(G, "with @start_date given, an overlap is still an error",
                "overlaps the current period" in combined and moved not in combined
                and not completed(out), combined[-300:])

        long_interval = "uses intervals of 1440 minutes"
        for label, extra, database, said in (
            ("@workdays with a 1440 minute interval", ", @workdays = 1", RD_DAY_DB, True),
            ("a time of day with a 1440 minute interval",
             ", @start_date = '20200101 12:00'", RD_DAY_DB, True),
            ("the default dates", "", RD_DAY_DB, False),
            ("@workdays with a 60 minute interval", ", @workdays = 1", RD_DB, False),
        ):
            out, combined, rows = run(extra, database)
            R.check(G, "%s: %s message" % (label, "a" if said else "no"),
                    (long_interval in combined or "uses intervals of" in combined) == said
                    and not find_sql_errors(combined), combined[-300:])

        out, combined, rows = run(", @start_date = '20200110', @end_date = '20200101'")
        R.check(G, "a replaced @end_date is reported with the date used",
                "is at or before @start_date" in combined
                and "The end date used is 2020-01-17" in combined, combined[:400])

        # Each date has its own offset, or today's when the time zone cannot be read
        offset = value(
            "DECLARE @o varchar(6) = DATENAME(TZOFFSET, SYSDATETIMEOFFSET()), @z nvarchar(256); "
            "BEGIN TRY EXECUTE master.dbo.xp_regread N'HKEY_LOCAL_MACHINE', "
            "N'SYSTEM\\CurrentControlSet\\Control\\TimeZoneInformation', N'TimeZoneKeyName', "
            "@z OUTPUT, N'no_output'; END TRY BEGIN CATCH SET @z = NULL; END CATCH; "
            "SELECT @o = DATENAME(TZOFFSET, CONVERT(datetime2(0), '20260701') AT TIME ZONE t.name) "
            "FROM sys.time_zone_info AS t WHERE t.name = @z; "
            "IF CONVERT(integer, SERVERPROPERTY('ProductMajorVersion')) >= 16 "
            "EXECUTE sys.sp_executesql N'SELECT @o = DATENAME(TZOFFSET, "
            "CONVERT(datetime2(0), ''20260701'') AT TIME ZONE CURRENT_TIMEZONE_ID());', "
            "N'@o varchar(6) OUTPUT', @o OUTPUT; SELECT 'RD|' + @o;")
        out, combined, rows = run(", @start_date = '20260701'")
        line = re.search(r"query store data for period (.{26}) through (.{26})", out)
        R.check(G, "the last result set shows the dates with their offset",
                bool(line) and line.group(1) == "2026-07-01 00:00:00 " + offset
                and bool(re.match(r"\d{4}-\d\d-\d\d \d\d:00:00 [+-]\d\d:\d\d", line.group(2))),
                str(line and line.groups()))
        out, combined, rows = run(", @start_date = '20260701', @find_high_impact = 1")
        # start_date of the high impact rows has seven decimals, the last result set none
        shown = re.findall(r"2026-(?:06-30|07-01) \d\d:\d\d:\d\d\.\d{7} [+-]\d\d:\d\d", out)
        R.check(G, "a date across a clock change is shown with its own offset",
                set(shown) == {"2026-07-01 00:00:00.0000000 " + offset},
                "%s expected offset %s %s" % (shown[:2], offset, find_sql_errors(combined)[:2]))

        last = "'99991231 23:59:59'"
        for label, extra in (
            ("@end_date", ", @end_date = " + last),
            ("@start_date", ", @start_date = " + last),
            ("baseline dates", ", @regression_baseline_start_date = " + last),
            ("@regression_baseline_end_date",
             ", @regression_baseline_start_date = '20200101', @regression_baseline_end_date = "
             + last + ", @start_date = '20190101', @end_date = '20190102'"),
        ):
            out, combined, rows = run(extra)
            R.check(G, "%s at the end of 9999 runs to the end" % label,
                    completed(out) and not find_sql_errors(combined),
                    str(find_sql_errors(combined)[:2]))
    finally:
        for db in (RD_DB, RD_DAY_DB):
            _sqlcmd(server, password, RD_DROP_SQL.format(db=db))


# Plan rule fixes and error handling in debug mode
PR_DB = TEST_DB + "_pr"

PR_FIXTURE_SQL = """
SET NOCOUNT ON;
IF DB_ID(N'{db}') IS NOT NULL
BEGIN
    ALTER DATABASE {db} SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE {db};
END;
CREATE DATABASE {db};
ALTER DATABASE {db} SET QUERY_STORE = ON
    (OPERATION_MODE = READ_WRITE, DATA_FLUSH_INTERVAL_SECONDS = 60,
     INTERVAL_LENGTH_MINUTES = 1, QUERY_CAPTURE_MODE = ALL);
""".format(db=PR_DB)

# pr_t is a heap. pr_u has one row, so the join keeps pr_r7's plan from being
# trivial (a trivial plan has no missing index request).
PR_OBJECTS_SQL = """
SET NOCOUNT ON;
DECLARE @tries integer = 0;
WHILE @tries < 30
AND   NOT EXISTS (SELECT 1/0 FROM sys.database_query_store_options AS dqso
                  WHERE dqso.actual_state_desc = N'READ_WRITE')
BEGIN
    WAITFOR DELAY '00:00:01';
    SET @tries += 1;
END;
CREATE TABLE dbo.pr_t (id integer NOT NULL, b integer NOT NULL);
INSERT dbo.pr_t WITH (TABLOCK) (id, b)
SELECT TOP (300000) ROW_NUMBER() OVER (ORDER BY (SELECT NULL)),
    ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) % 100
FROM sys.all_columns AS a CROSS JOIN sys.all_columns AS c;
CREATE TABLE dbo.pr_u (id integer NOT NULL);
INSERT dbo.pr_u (id) VALUES (12345);
EXECUTE(N'CREATE PROCEDURE dbo.pr_r7 AS BEGIN SET NOCOUNT ON; DECLARE @c bigint; SELECT @c = COUNT_BIG(*) FROM dbo.pr_t AS t JOIN dbo.pr_u AS u ON u.id = t.id WHERE t.b = 7; END;');
EXECUTE(N'CREATE PROCEDURE dbo.pr_r2 AS BEGIN SET NOCOUNT ON; DECLARE @c bigint; SELECT @c = COUNT_BIG(*) FROM dbo.pr_t AS a JOIN dbo.pr_t AS b ON ABS(a.id - b.id) = 3000 WHERE a.id <= 4500 AND b.id <= 4500 OPTION (MAXDOP 1, LOOP JOIN); END;');
"""

# pr_r7 runs 1,500 times: 1,500 a day over a one day window, 750 a day when the
# window is counted as two days. pr_r2 burns a few seconds of CPU at MAXDOP 1.
PR_WORKLOAD_SQL = """
SET NOCOUNT ON;
DECLARE @i integer = 0;
WHILE @i < 1500
BEGIN
    EXECUTE dbo.pr_r7;
    SET @i += 1;
END;
EXECUTE dbo.pr_r2;
EXECUTE sys.sp_query_store_flush_db;
"""

PR_IDS_SQL = """
SET NOCOUNT ON;
SELECT 'QID|' + OBJECT_NAME(q.object_id) + '|' + CONVERT(varchar(20), q.query_id)
FROM sys.query_store_query AS q
WHERE q.object_id IN (OBJECT_ID(N'dbo.pr_r7'), OBJECT_ID(N'dbo.pr_r2'));
"""

PR_CLEANUP_SQL = """
SET NOCOUNT ON;
IF DB_ID(N'{db}') IS NOT NULL
BEGIN
    ALTER DATABASE {db} SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE {db};
END;
""".format(db=PR_DB)


def pr_rules(stdout):
    """(query_id, rule_id) pairs from the plan findings result set. A finding
    row starts with the database name, the query id, the plan id and the rule id."""
    found = set()
    for line in stdout.splitlines():
        parts = line.split("\t")
        if (len(parts) >= 5 and parts[0] == PR_DB and parts[1].isdigit()
                and parts[2].isdigit() and parts[3].isdigit()):
            found.add((int(parts[1]), int(parts[3])))
    return found


def plan_rules_tests(server, password, R):
    """Error handling with @debug = 1, and the plan parsing rules that read the
    window (rule 7) and the MAXDOP settings (rule 2)."""
    G = "PlanRules"

    # An error with @debug = 1 used to end the run as a success: the CATCH block
    # jumped to the debug section, which never raised it. An error before the
    # temp tables exist also made the dumps fail with their own invalid object
    # name error. @debug = 1 runs against master for the reason given in
    # smoke_tests, and the error is raised before any Query Store work.
    for debug in (0, 1):
        out, combined = run_qs(server, password, ", @top = -1, @debug = %d" % debug,
                               database_name="master")
        R.check(G, "@top = -1 with @debug = %d raises its own error" % debug,
                "@top must be 0 or greater" in combined,
                combined[-300:])
        R.check(G, "@top = -1 with @debug = %d has no invalid object name error" % debug,
                "Invalid object name" not in combined,
                combined[-300:])

    original = None
    try:
        out, err = _sqlcmd(server, password, PR_FIXTURE_SQL)
        errs = pp_sql_errors(out + "\n" + err)
        R.check(G, "scratch database created with Query Store on", not errs, str(errs))
        if errs:
            return
        out, err = _sqlcmd(server, password, PR_OBJECTS_SQL, database=PR_DB, timeout=900)
        errs = pp_sql_errors(out + "\n" + err)
        R.check(G, "objects built", not errs, str(errs[:2]))
        if errs:
            return
        out, err = _sqlcmd(server, password, PR_WORKLOAD_SQL, database=PR_DB, timeout=900)
        errs = pp_sql_errors(out + "\n" + err)
        R.check(G, "workload ran", not errs, str(errs[:2]))
        if errs:
            return
        out, _ = _sqlcmd(server, password, PR_IDS_SQL, database=PR_DB)
        ids = {m.group(1): int(m.group(2))
               for m in re.finditer(r"QID\|(\w+)\|(\d+)", out)}
        R.check(G, "both fixture queries are in Query Store",
                "pr_r7" in ids and "pr_r2" in ids, str(ids))
        if "pr_r7" not in ids or "pr_r2" not in ids:
            return

        # A window from a day ago to a day ahead. No runtime stats exist past
        # now, so the window is one day: 1,500 runs are 1,500 a day and rule 7
        # fires (the gate is 1,000). Counted to the date given it was two days,
        # 750 a day, and the rule stayed quiet.
        out, _ = _sqlcmd(server, password,
                         "SET NOCOUNT ON; SELECT 'WIN:' + CONVERT(varchar(19), "
                         "DATEADD(HOUR, -24, SYSDATETIME()), 120) + '|' + CONVERT(varchar(19), "
                         "DATEADD(HOUR, 24, SYSDATETIME()), 120);")
        w = re.search(r"WIN:(\S+ \S+)\|(\S+ \S+)", out)
        window = ", @start_date = '%s', @end_date = '%s'" % (w.group(1), w.group(2))

        def run_rules(extra=""):
            out, combined = run_qs(
                server, password,
                ", @plan_parsing = 1, @top = 1000, @include_query_ids = '%d,%d'%s"
                % (ids["pr_r7"], ids["pr_r2"], extra),
                timeout=600, database_name=PR_DB)
            return out, combined, pr_rules(out)

        out, combined, found = run_rules(window)
        R.check(G, "@plan_parsing = 1 runs to the end",
                completed(out) and not pp_sql_errors(combined),
                str(pp_sql_errors(combined)[:2]))
        R.check(G, "rule 7 counts executions per day over a window that ends at now",
                (ids["pr_r7"], 7) in found,
                "rule 7 did not fire for the query that ran 1,500 times in the last day")

        # Today up to a week ahead with @workdays = 1 is one work day so far, not
        # five. On a weekend the workday filter leaves no runtime stats to check.
        out, _ = _sqlcmd(server, password,
                         "SET NOCOUNT ON; SELECT 'DAY:' + CONVERT(varchar(1), DATEDIFF(DAY, 0, SYSDATETIME()) % 7) "
                         "+ '|' + CONVERT(varchar(10), SYSDATETIME(), 120) "
                         "+ '|' + CONVERT(varchar(10), DATEADD(DAY, 7, SYSDATETIME()), 120);")
        w = re.search(r"DAY:(\d)\|(\S+)\|(\S+)", out)
        if int(w.group(1)) < 5:
            out, combined, found = run_rules(
                ", @workdays = 1, @work_start = '00:00', @work_end = '00:00', @start_date = '%s', @end_date = '%s'"
                % (w.group(2), w.group(3)))
            R.check(G, "rule 7 does not count work days that have not happened yet",
                    (ids["pr_r7"], 7) in found, str(pp_sql_errors(combined)[:2]))

        # Rule 2, MaxDOPSetToOne from a query level MAXDOP 1. With a server MAXDOP
        # of 1 and a database MAXDOP of 4 the effective MAXDOP is 4, so the 1
        # came from the query. It used to be skipped, because the server setting
        # was 1. With the database MAXDOP at 0 the server setting wins and the
        # procedure cannot tell, so the rule stays quiet.
        out, _ = _sqlcmd(server, password,
                         "SET NOCOUNT ON; SELECT 'MAXDOP:' + CONVERT(varchar(10), c.value_in_use) "
                         "FROM sys.configurations AS c WHERE c.name = N'max degree of parallelism';")
        m = re.search(r"MAXDOP:(\d+)", out)
        original = int(m.group(1)) if m else None
        if original is None:
            R.check(G, "server MAXDOP could be read", False, out[:200])
            return
        _sqlcmd(server, password,
                "EXECUTE sys.sp_configure N'show advanced options', 1; RECONFIGURE; "
                "EXECUTE sys.sp_configure N'max degree of parallelism', 1; RECONFIGURE;")
        _sqlcmd(server, password,
                "ALTER DATABASE SCOPED CONFIGURATION SET MAXDOP = 4;", database=PR_DB)
        out, combined, found = run_rules(window)
        R.check(G, "rule 2 flags MaxDOPSetToOne when the database MAXDOP overrides a server MAXDOP of 1",
                (ids["pr_r2"], 2) in found,
                "no rule 2 row for the query with MAXDOP 1")
        _sqlcmd(server, password,
                "ALTER DATABASE SCOPED CONFIGURATION SET MAXDOP = 0;", database=PR_DB)
        out, combined, found = run_rules(window)
        R.check(G, "rule 2 stays quiet when the server MAXDOP of 1 is the effective setting",
                completed(out) and (ids["pr_r2"], 2) not in found,
                "rule 2 fired or the run did not finish")
    finally:
        if original is not None:
            _sqlcmd(server, password,
                    "EXECUTE sys.sp_configure N'max degree of parallelism', %d; RECONFIGURE; "
                    "EXECUTE sys.sp_configure N'show advanced options', 0; RECONFIGURE;" % original)
        out, err = _sqlcmd(server, password, PR_CLEANUP_SQL)
        R.check(G, "scratch database dropped",
                not find_sql_errors(out + "\n" + err), "cleanup failed")


# Plan finding shapes (#1095). Each query names itself with a zq_ column alias, which,
# unlike a comment, is kept when SQL Server parameterizes the statement.
# 65 characters: a short database name hides dynamic SQL that is cut at 4,000
PS_DB = "fix_dd_1095_qs_" + "x" * 50
# set offline before the procedure runs: a plan names a table in it
PS_OFF_DB = "fix_dd_1095_off"
# online: its column types can be read
PS_ON_DB = "fix_dd_1279_on"
PS_LONG = "L" * 124

# one row that says it is 1,000,000, for the size gate of rule 9
PS_OTHER_SQL = """
CREATE TABLE dbo.o (i integer NOT NULL, code varchar(20) NOT NULL);
INSERT dbo.o (i, code) VALUES (5, '5');
UPDATE STATISTICS dbo.o WITH ROWCOUNT = 1000000, PAGECOUNT = 5000;
"""

PS_FIXTURE_SQL = """
SET NOCOUNT ON;
IF DB_ID(N'{db}') IS NOT NULL
BEGIN
    ALTER DATABASE {db} SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE {db};
END;
CREATE DATABASE {db};
ALTER DATABASE {db} SET RECOVERY SIMPLE;
ALTER DATABASE {db} SET QUERY_STORE = ON (OPERATION_MODE = READ_WRITE, QUERY_CAPTURE_MODE = ALL);
""".format(db=PS_DB)

PS_OBJECTS_SQL = """
SET NOCOUNT ON;
/* the 1,000,000 row table for rules 9 and 18; its name has "and " in it */
CREATE TABLE dbo.[Brand Sales] (id integer NOT NULL PRIMARY KEY CLUSTERED, k integer NOT NULL, b integer NULL, dt datetime NOT NULL);
INSERT dbo.[Brand Sales] WITH (TABLOCK) (id, k, b, dt)
SELECT x.n, x.n % 50000, x.n % 1000, DATEADD(MINUTE, x.n % 100000, '20250101')
FROM (SELECT TOP (1000000) n = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) FROM sys.all_columns AS a CROSS JOIN sys.all_columns AS b) AS x;
CREATE TABLE dbo.few (id integer NOT NULL PRIMARY KEY CLUSTERED, a integer NOT NULL, b integer NOT NULL);
INSERT dbo.few (id, a, b) VALUES (1, 1, 1), (2, 2, 2), (3, 3, 3);
CREATE TABLE dbo.t
(
    id integer NOT NULL PRIMARY KEY CLUSTERED, i integer NOT NULL, n integer NULL, vs varchar(20) COLLATE SQL_Latin1_General_CP1_CI_AS NOT NULL,
    vw varchar(20) COLLATE Latin1_General_CI_AS NOT NULL, sd varchar(20) NOT NULL, dt datetime NOT NULL, dto datetimeoffset(0) NOT NULL
);
INSERT dbo.t WITH (TABLOCK) (id, i, n, vs, vw, sd, dt, dto)
SELECT b.id, b.k, CASE WHEN b.id % 10 = 0 THEN NULL ELSE b.id END, CONVERT(varchar(20), b.id), CONVERT(varchar(20), b.id), CONVERT(varchar(20), b.id), b.dt, b.dt
FROM dbo.[Brand Sales] AS b WHERE b.id <= 5000;
CREATE INDEX x_vs ON dbo.t (vs);
CREATE TABLE dbo.h (a integer NOT NULL, st integer NOT NULL);
INSERT dbo.h WITH (TABLOCK) (a, st) SELECT t.id, t.id % 5 FROM dbo.t AS t;
CREATE TABLE dbo.{long} (a integer NOT NULL, st integer NOT NULL);
INSERT dbo.{long} WITH (TABLOCK) (a, st) SELECT h.a, h.st FROM dbo.h AS h;
/* a nullable indexed key and enough outer rows, for a NOT IN that seeks for both of its tests */
CREATE TABLE dbo.fk (id integer NOT NULL PRIMARY KEY CLUSTERED, k integer NULL, z integer NOT NULL);
INSERT dbo.fk WITH (TABLOCK) (id, k, z) SELECT b.id, b.id % 5000 + 100, b.id FROM dbo.[Brand Sales] AS b WHERE b.id <= 100000;
CREATE INDEX x_k ON dbo.fk (k);
CREATE TABLE dbo.nt (nv nvarchar(20) NOT NULL);
INSERT dbo.nt WITH (TABLOCK) (nv) SELECT t.sd FROM dbo.t AS t;
""".replace("{long}", PS_LONG)

_PS_APPLY = "OPTION (LOOP JOIN, FORCE ORDER, MAXDOP 1, QUERYTRACEON 8690);"
_PS_HASH = "OPTION (HASH JOIN, FORCE ORDER, QUERYTRACEON 8649);"

# name: (statement, rules that must fire, rules that must not)
PS_QUERIES = {
    "isnull": ("SELECT zq_isnull = COUNT_BIG(*) FROM dbo.[Brand Sales] AS s WHERE ISNULL(s.b, 0) = 5;", (9, 10), ()),
    "plain": ("SELECT zq_plain = COUNT_BIG(*) FROM dbo.[Brand Sales] AS s WHERE s.b = 5;", (9,), (10,)),
    "bitmap": ("SELECT zq_bitmap = COUNT_BIG(*) FROM dbo.h AS h JOIN dbo.[Brand Sales] AS b ON b.k = h.a WHERE h.st = 3 " + _PS_HASH, (), (8, 9)),
    "implicit": ("EXECUTE sys.sp_executesql N'SELECT zq_implicit = COUNT_BIG(*) FROM dbo.t AS s WHERE s.vs = @p;', N'@p nvarchar(20)', N'5';", (6, 10), ()),
    "written": ("SELECT zq_written = COUNT_BIG(*) FROM dbo.t AS s WHERE CAST(s.vs AS integer) = 500;", (6, 10), ()),
    "cast": ("SELECT zq_cast = COUNT_BIG(*) FROM dbo.t AS s WHERE CAST(s.i AS varchar(10)) = '5';", (10,), ()),
    "convert": ("SELECT zq_convert = COUNT_BIG(*) FROM dbo.t AS s WHERE CONVERT(varchar(8), s.dt, 112) = '20250105';", (10,), ()),
    "trycast": ("SELECT zq_trycast = COUNT_BIG(*) FROM dbo.t AS s WHERE TRY_CAST(s.sd AS integer) = 5;", (10,), ()),
    "tryconv": ("SELECT zq_tryconv = COUNT_BIG(*) FROM dbo.t AS s WHERE TRY_CONVERT(datetime, s.sd, 112) = '20250105';", (10,), ()),
    "dtodate": ("SELECT zq_dtodate = COUNT_BIG(*) FROM dbo.t AS s WHERE CAST(s.dto AS date) = '20250105';", (10,), ()),
    "dtdate": ("SELECT zq_dtdate = COUNT_BIG(*) FROM dbo.t AS s WHERE CAST(s.dt AS date) = '20250101';", (), (10,)),
    "intbig": ("SELECT zq_intbig = COUNT_BIG(*) FROM dbo.t AS s WHERE CAST(s.i AS bigint) = 5;", (), (10,)),
    "winnv": ("SELECT zq_winnv = COUNT_BIG(*) FROM dbo.t AS s WHERE CAST(s.vw AS nvarchar(20)) = N'5';", (), (10,)),
    "tempdate": ("CREATE TABLE #tt (dt datetime NOT NULL, i integer NOT NULL); INSERT #tt (dt, i) SELECT t.dt, t.i FROM dbo.t AS t; "
                 "SELECT zq_tempdate = COUNT_BIG(*) FROM #tt AS s WHERE CAST(s.dt AS date) = '20250101';", (), (10,)),
    "tempchar": ("CREATE TABLE #tc (i integer NOT NULL); INSERT #tc (i) SELECT t.i FROM dbo.t AS t; "
                 "SELECT zq_tempchar = COUNT_BIG(*) FROM #tc AS s WHERE CAST(s.i AS varchar(10)) = '5';", (10,), ()),
    "likevar": ("DECLARE @x varchar(10) = '7'; SELECT zq_likevar = COUNT_BIG(*) FROM dbo.t AS s WHERE s.sd LIKE '%' + @x + '%';", (10,), ()),
    "likeconcat": ("DECLARE @x varchar(10) = '7'; SELECT zq_likeconcat = COUNT_BIG(*) FROM dbo.t AS s WHERE s.sd LIKE CONCAT('%', @x);", (10,), ()),
    "likeexpr": ("SELECT zq_likeexpr = SUM(x.c) FROM (SELECT TOP (3) v = '%' + q.sd + '%' FROM dbo.t AS q ORDER BY q.id) AS q "
                 "CROSS APPLY (SELECT c = COUNT_BIG(*) FROM dbo.t AS s WHERE s.sd LIKE q.v) AS x OPTION (LOOP JOIN, FORCE ORDER);", (10,), ()),
    "liketrail": ("DECLARE @x varchar(10) = '7'; SELECT zq_liketrail = COUNT_BIG(*) FROM dbo.t AS s WHERE s.sd LIKE @x + '%';", (), (10,)),
    "top1": ("SELECT zq_top1 = SUM(x.id) FROM dbo.few AS f CROSS APPLY (SELECT TOP (1) b.id FROM dbo.[Brand Sales] AS b WHERE b.b = f.a ORDER BY b.dt DESC) AS x " + _PS_APPLY, (18,), ()),
    "notexists": ("SELECT zq_notexists = COUNT_BIG(*) FROM dbo.few AS f WHERE NOT EXISTS (SELECT 1/0 FROM dbo.[Brand Sales] AS b WHERE b.b = f.a OR b.k = f.b + 100) " + _PS_APPLY, (18,), ()),
    "max": ("SELECT zq_max = SUM(x.m) FROM dbo.few AS f CROSS APPLY (SELECT m = MAX(b.k) FROM dbo.[Brand Sales] AS b WHERE b.b = f.a) AS x " + _PS_APPLY, (18,), ()),
    "notin": ("SELECT zq_notin = COUNT_BIG(*) FROM dbo.h AS f WHERE f.a NOT\r\n\t    IN (SELECT t.n FROM dbo.t AS t WHERE t.i > 7);", (5,), ()),
    "neall": ("SELECT zq_neall = COUNT_BIG(*) FROM dbo.h AS f WHERE f.a <>ALL (SELECT t.n FROM dbo.t AS t WHERE t.i > 8);", (5,), ()),
    "longname": ("SELECT zq_longname = SUM(x.m) FROM dbo.h AS o CROSS APPLY (SELECT m = MAX(l.st) FROM dbo." + PS_LONG
                 + " AS l WHERE l.a = o.a) AS x OPTION (LOOP JOIN, MAXDOP 1);", (1,), ()),
    "otherdb": ("SELECT zq_otherdb = COUNT_BIG(*) FROM " + PS_OFF_DB + ".dbo.o AS s WHERE CAST(s.i AS varchar(10)) = '5';", (9,), (10,)),
    "ondb": ("SELECT zq_ondb = COUNT_BIG(*) FROM " + PS_ON_DB + ".dbo.o AS s WHERE CAST(s.code AS integer) = 500;", (9, 10), ()),
    "ondbseeks": ("SELECT zq_ondbseeks = COUNT_BIG(*) FROM " + PS_ON_DB + ".dbo.o AS s WHERE CAST(s.i AS bigint) = 500;", (9,), (10,)),
    "samerow": ("SELECT zq_samerow = COUNT_BIG(*) FROM dbo.[Brand Sales] AS s WHERE s.k < s.b;", (), (9,)),
    "samerowor": ("SELECT zq_samerowor = COUNT_BIG(*) FROM dbo.[Brand Sales] AS s WHERE s.k < s.b OR s.k = 5;", (), (9,)),
    "samerowand": ("SELECT zq_samerowand = COUNT_BIG(*) FROM dbo.[Brand Sales] AS s WHERE s.id < s.b AND s.k = 5;", (9,), ()),
    "inlist": ("SELECT zq_inlist = COUNT_BIG(*) FROM dbo.[Brand Sales] AS s WHERE s.k IN (5, 6, 7);", (9,), ()),
    "notinseek": ("SELECT zq_notinseek = COUNT_BIG(*) FROM dbo.t AS p WHERE p.id NOT IN (SELECT f.k FROM dbo.fk AS f WHERE f.z > 5) OPTION (LOOP JOIN, MAXDOP 1);", (5,), ()),
    "notinother": ("SELECT zq_notinother = COUNT_BIG(*) FROM dbo.t AS p WHERE p.i NOT IN (SELECT f.z FROM dbo.fk AS f WHERE f.k IS NULL) "
                   "AND EXISTS (SELECT 1/0 FROM dbo.fk AS g WITH (FORCESEEK) WHERE g.k = p.id AND g.z > 5) OPTION (LOOP JOIN, MAXDOP 1);", (), (5,)),
    "winbase": ("SELECT zq_winbase = SUM(d.c) FROM (SELECT s.i, s.n, c = COUNT_BIG(*) OVER (PARTITION BY s.i) FROM dbo.t AS s) AS d WHERE d.n = 3;", (), (8,)),
    "winall": ("SELECT zq_winall = SUM(d.c) FROM (SELECT s.i, c = COUNT_BIG(*) OVER () FROM dbo.t AS s) AS d WHERE d.i = 3;", (), (8,)),
    # SQL Server 2019 and earlier keep this part above the window, later versions push it below
    "winpart": ("DECLARE @a integer = 3; SELECT zq_winpart = COUNT_BIG(*) FROM (SELECT s.i, rn = ROW_NUMBER() OVER (PARTITION BY s.i ORDER BY s.id) "
                "FROM dbo.t AS s) AS d WHERE (d.i = @a OR d.i = CHECKSUM(NEWID()) % 5) AND d.rn = 1;", (8,), ()),
    "wintwo": ("SELECT zq_wintwo = COUNT_BIG(*) FROM (SELECT s.i, rn = ROW_NUMBER() OVER (PARTITION BY s.i ORDER BY s.id), "
               "q = ROW_NUMBER() OVER (PARTITION BY s.n ORDER BY s.id) FROM dbo.t AS s) AS d WHERE d.i = CHECKSUM(NEWID()) % 5 AND d.rn = 1 AND d.q > 0;", (), (8,)),
    "topfirst": ("SELECT zq_topfirst = SUM(x.id) FROM dbo.few AS f OUTER APPLY (SELECT TOP (1) b.id FROM dbo.[Brand Sales] AS b) AS x " + _PS_APPLY, (), (18,)),
    "topwhere": ("SELECT zq_topwhere = SUM(x.id) FROM dbo.few AS f CROSS APPLY (SELECT TOP (1) b.id FROM dbo.[Brand Sales] AS b WHERE b.b = f.a) AS x " + _PS_APPLY, (18,), ()),
    "valueside": ("SELECT zq_valueside = COUNT_BIG(*) FROM dbo.t AS s WHERE CONVERT(nvarchar(8), GETDATE(), 112) = s.vs;", (6,), ()),
    "likenv": ("DECLARE @x varchar(10) = '7'; SELECT zq_likenv = COUNT_BIG(*) FROM dbo.nt AS s WHERE s.nv LIKE '%' + @x + '%';", (10,), ()),
    "likenvexpr": ("SELECT zq_likenvexpr = SUM(x.c) FROM (SELECT TOP (3) v = '%' + q.sd + '%' FROM dbo.t AS q ORDER BY q.id) AS q "
                   "CROSS APPLY (SELECT c = COUNT_BIG(*) FROM dbo.nt AS s WHERE s.nv LIKE q.v) AS x OPTION (LOOP JOIN, FORCE ORDER);", (10,), ()),
    "samecast": ("SELECT zq_samecast = COUNT_BIG(*) FROM dbo.nt AS s WHERE CAST(s.nv AS nvarchar(20)) = N'5';", (), (10,)),
    "floatside": ("SELECT zq_floatside = COUNT_BIG(*) FROM dbo.[Brand Sales] AS s WHERE s.k = 5e0;", (9, 10), ()),
    "inhouse": ("SELECT zq_inhouse = COUNT_BIG(*) /* not in-house */ FROM dbo.h AS f WHERE NOT EXISTS "
                "(SELECT 1/0 FROM dbo.t AS t WHERE t.n = f.a OR t.n IS NULL);", (), (5,)),
    "notincomment": ("SELECT zq_notincomment = COUNT_BIG(*) FROM dbo.h AS f WHERE f.a NOT IN /* list */ (SELECT t.n FROM dbo.t AS t WHERE t.i > 9);", (5,), ()),
}
# a predicate with emoji across the cut: one of the two offsets splits a pair. NCHAR keeps the
# emoji off the command line, and the subquery keeps the literal in the plan. SQL Server 2017
# writes them as ? in the plan, so there these two only prove that rule 10 reads the predicate.
for _n in (0, 1):
    PS_QUERIES["emoji%d" % _n] = (
        "DECLARE @s nvarchar(max) = N'SELECT zq_emoji%d = COUNT_BIG(*) FROM dbo.t AS s WHERE ABS(s.i) = 5 "
        "AND s.vw + N'''' <> N''%s' + REPLICATE(NCHAR(55357) + NCHAR(56832), 190) + N''' AND 1 = (SELECT 1);'; "
        "EXECUTE (@s);" % (_n, "x" * _n), (10,), ())

# finding text: (query, rule, must have, must not have)
PS_TEXT = (
    ("isnull", 9, "has to be rewritten", "would let it seek"),
    ("plain", 9, "would let it seek", "rewritten"),
    ("implicit", 6, "An implicit conversion", "written in the query"),
    ("written", 6, "written in the query", "implicit conversion"),
    ("written", 10, "an explicit conversion", "an implicit conversion"),
    ("longname", 1, "CREATE INDEX [ix_" + "L" * 119 + "_spool]", "NULL"),
    ("valueside", 6, "An implicit conversion", "written in the query"),
    ("likenv", 10, "LIKE starts with a wildcard", "NULL"),
    ("likenvexpr", 10, "LIKE starts with a wildcard", "NULL"),
    ("implicit", 10, "a Windows collation can still seek", "NULL"),
    ("floatside", 9, "a Windows collation can still seek", "would let it seek"),
    ("isnull", 9, "has to be rewritten", "Windows collation"),
    ("ondb", 9, "has to be rewritten", "would let it seek"),
    ("ondbseeks", 9, "would let it seek", "could not be read"),
    ("otherdb", 9, "could not be read", "would let it seek"),
    ("samerowand", 9, "An index on [k] would", "[id],"),
    ("notinseek", 5, "NOT EXISTS", "[z] IS NULL"),
)


def plan_shapes_all_databases(server, password, R, G):
    """With @get_all_databases = 1, the column types that rules 9 and 10 read are those of each
    plan's own database, not only of the last database."""
    databases = ("fix_dd_1095_all_a", "fix_dd_1095_all_b")
    queries = {
        "seeks": "SELECT zq_allseeks = COUNT_BIG(*) FROM dbo.o AS s WHERE CAST(s.i AS bigint) = 5;",
        "noseek": "SELECT zq_allnoseek = COUNT_BIG(*) FROM dbo.o AS s WHERE CAST(s.i AS varchar(10)) = '5';",
    }
    try:
        ids = {}
        for database in databases:
            out, err = _sqlcmd(
                server, password,
                "CREATE DATABASE {0}; ALTER DATABASE {0} SET QUERY_STORE = ON "
                "(OPERATION_MODE = READ_WRITE, QUERY_CAPTURE_MODE = ALL);".format(database))
            errs = pp_sql_errors(out + "\n" + err)
            out, err = _sqlcmd(
                server, password,
                "CREATE TABLE dbo.o (i integer NOT NULL); INSERT dbo.o (i) VALUES (5);", database=database)
            errs += pp_sql_errors(out + "\n" + err)
            if errs:
                R.check(G, "%s built" % database, False, str(errs[:2]))
                return
            # Query Store can miss the first compiles after it is turned on
            for _ in range(5):
                for statement in queries.values():
                    _sqlcmd(server, password, "SET NOCOUNT ON; " + statement, database=database)
                out, _ = _sqlcmd(
                    server, password,
                    "SET NOCOUNT ON; EXECUTE sys.sp_query_store_flush_db; "
                    "SELECT 'ZQ|' + CONVERT(varchar(20), q.query_id) + '|' + "
                    "SUBSTRING(t.query_sql_text, CHARINDEX(N'zq_', t.query_sql_text), 40) "
                    "FROM sys.query_store_query AS q JOIN sys.query_store_query_text AS t "
                    "ON t.query_text_id = q.query_text_id "
                    "WHERE t.query_sql_text LIKE N'%zq[_]all%' AND t.query_sql_text NOT LIKE N'%query_store%';",
                    database=database, width=100)
                for m in re.finditer(r"ZQ\|(\d+)\|zq_all([a-z]+)", out):
                    ids[(database, m.group(2))] = m.group(1)
                if all((database, name) in ids for name in queries):
                    break
                time.sleep(2)
        missing = [(d, n) for d in databases for n in queries if (d, n) not in ids]
        R.check(G, "both databases have both queries in Query Store", not missing, "missing: %s" % missing)

        out, err = _sqlcmd(
            server, password,
            "SET NOCOUNT ON; EXECUTE dbo.sp_QuickieStore @get_all_databases = 1, "
            "@include_databases = '%s', @plan_parsing = 1, @top = 1000;" % ", ".join(databases),
            timeout=600, width=1500)
        errs = pp_sql_errors(out + "\n" + err)
        R.check(G, "@get_all_databases = 1 with @plan_parsing = 1 runs to the end",
                completed(out) and not errs, str(errs[:2]))
        fired = set()
        for parts in (line.split("\t") for line in out.splitlines()):
            if len(parts) >= 6 and parts[0] in databases and parts[1].isdigit() and parts[3] == "10":
                fired.add((parts[0], parts[1]))
        for database in databases:
            R.check(G, "rule 10 stays quiet for int to bigint in %s" % database,
                    (database, ids.get((database, "seeks"))) not in fired, sorted(fired))
            R.check(G, "rule 10 fires for int to varchar in %s" % database,
                    (database, ids.get((database, "noseek"))) in fired, sorted(fired))
    finally:
        for database in databases:
            out, err = _sqlcmd(
                server, password,
                "IF DB_ID(N'{0}') IS NOT NULL BEGIN ALTER DATABASE {0} SET SINGLE_USER WITH ROLLBACK IMMEDIATE; "
                "DROP DATABASE {0}; END;".format(database))
            errs = pp_sql_errors(out + "\n" + err)
            R.check(G, "%s dropped" % database, not errs, str(errs))


def plan_shapes_tests(server, password, R):
    """Plan finding rules over shapes they got wrong or missed (#1095)."""
    G = "PlanShapes"

    def sql(text, database=PS_DB, **kwargs):
        out, err = _sqlcmd(server, password, text, database=database, **kwargs)
        return out, pp_sql_errors(out + "\n" + err)

    try:
        for text, database in (
                (PS_FIXTURE_SQL, "master"), (PS_OBJECTS_SQL, PS_DB),
                ("IF DB_ID(N'{0}') IS NULL CREATE DATABASE {0};".format(PS_OFF_DB), "master"),
                (PS_OTHER_SQL, PS_OFF_DB),
                ("IF DB_ID(N'{0}') IS NULL CREATE DATABASE {0};".format(PS_ON_DB), "master"),
                (PS_OTHER_SQL, PS_ON_DB)):
            _, errs = sql(text, database=database)
            if errs:
                R.check(G, "scratch database built", False, str(errs[:2]))
                return
        for name, (statement, _, _) in PS_QUERIES.items():
            _, errs = sql("SET NOCOUNT ON; " + statement)
            if errs:
                R.check(G, "%s ran" % name, False, str(errs[:2]))
        out, errs = sql(
            "SET NOCOUNT ON; EXECUTE sys.sp_query_store_flush_db; "
            "SELECT 'ZQ|' + CONVERT(varchar(20), q.query_id) + '|' + SUBSTRING(t.query_sql_text, CHARINDEX(N'zq_', t.query_sql_text), 40) "
            "FROM sys.query_store_query AS q JOIN sys.query_store_query_text AS t ON t.query_text_id = q.query_text_id "
            "WHERE t.query_sql_text LIKE N'%zq[_]%' AND t.query_sql_text NOT LIKE N'%query_store%';", width=100)
        ids = {}
        for m in re.finditer(r"ZQ\|(\d+)\|zq_([a-z0-9]+)", out):
            ids.setdefault(m.group(2), set()).add(int(m.group(1)))
        missing = sorted(set(PS_QUERIES) - set(ids))
        R.check(G, "every query is in Query Store", not missing, "missing: %s" % missing)

        _, errs = sql("ALTER DATABASE %s SET OFFLINE WITH ROLLBACK IMMEDIATE;" % PS_OFF_DB, database="master")
        R.check(G, "the other database is offline", not errs, str(errs))
        out, combined = run_qs(
            server, password,
            ", @plan_parsing = 1, @top = 1000, @include_query_ids = '%s'"
            % ",".join(str(i) for i in sorted(set().union(*ids.values()))),
            timeout=600, database_name=PS_DB, width=1500)
        errs = pp_sql_errors(combined)
        R.check(G, "@plan_parsing = 1 runs to the end with emoji on the cut",
                completed(out) and not errs, str(errs[:2]))
        rows = [dict(zip(PP_COLUMNS, parts)) for parts in (line.split("\t") for line in out.splitlines())
                if len(parts) >= 6 and parts[0] == PS_DB and parts[1].isdigit()
                and parts[2].isdigit() and parts[3].isdigit()]

        def finding(name, rule):
            return " ".join(r["finding"] for r in rows
                            if int(r["query_id"]) in ids.get(name, ()) and int(r["rule_id"]) == rule)

        for name, (_, fires, quiet) in PS_QUERIES.items():
            if name not in ids:
                continue
            for rule in fires:
                R.check(G, "rule %d fires for %s" % (rule, name), bool(finding(name, rule)),
                        "rules found: %s" % sorted({int(r["rule_id"]) for r in rows if int(r["query_id"]) in ids[name]}))
            for rule in quiet:
                R.check(G, "rule %d stays quiet for %s" % (rule, name), not finding(name, rule),
                        finding(name, rule)[:400])
        for name, rule, has, has_not in PS_TEXT:
            text = finding(name, rule)
            R.check(G, "rule %d text for %s says %s" % (rule, name, has[:40]),
                    has in text and has_not not in text, text[:600] or "no finding")
        plan_shapes_all_databases(server, password, R, G)
    finally:
        _, errs = sql("IF DB_ID(N'%s') IS NOT NULL BEGIN ALTER DATABASE %s SET SINGLE_USER WITH ROLLBACK IMMEDIATE; "
                      "DROP DATABASE %s; END;" % (PS_DB, PS_DB, PS_DB), database="master")
        R.check(G, "scratch database dropped", not errs, str(errs))
        # back online first, so that the drop removes the files
        _, errs = sql("IF DB_ID(N'{0}') IS NOT NULL BEGIN ALTER DATABASE {0} SET ONLINE; "
                      "DROP DATABASE {0}; END;".format(PS_OFF_DB), database="master")
        R.check(G, "other database dropped", not errs, str(errs))
        _, errs = sql("DROP DATABASE IF EXISTS %s;" % PS_ON_DB, database="master")
        R.check(G, "online other database dropped", not errs, str(errs))


# Parameter, date and Query Store state checks (#1026)
SU_DB = TEST_DB + "_su"
SU_DB2 = TEST_DB + "_su2"
SU_LOG_DB = TEST_DB + "_sulog"
SU_DBS = (SU_DB, SU_DB2, SU_LOG_DB)


def setup_cleanup(server, password):
    for db in SU_DBS:
        _sqlcmd(server, password, CLEANUP_SQL.replace(TEST_DB, db))


def setup_tests(server, password, R):
    """A Query Store that is meant to be READ_WRITE and is READ_ONLY gets a
    warning, far-off dates do not overflow, database lists can have one name
    per line, a blank @execution_type_desc is no filter, and a log table with
    the narrow readonly_reason column is widened."""
    G = "Setup"
    setup_cleanup(server, password)
    _sqlcmd(server, password, "CREATE DATABASE %s;" % SU_LOG_DB)
    for db in (SU_DB, SU_DB2):
        _sqlcmd(server, password,
                "CREATE DATABASE %s; ALTER DATABASE %s SET QUERY_STORE = ON "
                "(OPERATION_MODE = READ_WRITE, QUERY_CAPTURE_MODE = ALL);" % (db, db))
        out, err = _sqlcmd(
            server, password,
            # Query Store misses a query that runs right after it is turned on
            "SET NOCOUNT ON; DECLARE @i integer = 0; "
            "WHILE @i < 30 AND NOT EXISTS (SELECT 1/0 FROM sys.query_store_runtime_stats AS rs) "
            "BEGIN IF @i > 0 WAITFOR DELAY '00:00:01'; SET @i += 1; "
            "EXECUTE sys.sp_executesql N'DECLARE @c bigint; SELECT @c = COUNT_BIG(*) FROM sys.all_columns;'; "
            "EXECUTE sys.sp_query_store_flush_db; END; "
            "IF NOT EXISTS (SELECT 1/0 FROM sys.query_store_runtime_stats AS rs) "
            "RAISERROR('Query Store caught no query', 16, 1);", database=db)
        R.check(G, "%s created and loaded" % db,
                not find_sql_errors(out + "\n" + err), str(find_sql_errors(out + err)[:2]))

    # A database set to READ_ONLY leaves Query Store wanting READ_WRITE while
    # being READ_ONLY, the same pair of states as one that reached its size limit
    warning = "Query Store may be in a disagreeable state"
    out, combined = run_qs(server, password, "", database_name=SU_DB)
    R.check(G, "a healthy Query Store has no state warning",
            completed(out) and warning not in out, str(find_sql_errors(combined)[:2]))
    _sqlcmd(server, password,
            "ALTER DATABASE %s SET READ_ONLY WITH ROLLBACK IMMEDIATE;" % SU_DB)
    out, combined = run_qs(server, password, "", database_name=SU_DB)
    R.check(G, "a Query Store that is READ_ONLY instead of READ_WRITE has a state warning",
            completed(out) and warning in out and "Database is read-only" in out,
            str(find_sql_errors(combined)[:2]))
    _sqlcmd(server, password, "ALTER DATABASE %s SET READ_WRITE;" % SU_DB)

    for label, extra in (
        ("@end_date of 9999-12-31", ", @end_date = '99991231'"),
        ("@start_date of 9999-12-31", ", @start_date = '99991231'"),
        ("@start_date after today", ", @start_date = '29990101'"),
        ("regression dates of 9999-12-31",
         ", @regression_baseline_start_date = '99991231'"),
        ("@regression_baseline_end_date of 9999-12-31",
         ", @regression_baseline_start_date = '20200101', "
         "@regression_baseline_end_date = '99991231', "
         "@start_date = '20190101', @end_date = '20190102'"),
        ("a blank @execution_type_desc", ", @execution_type_desc = ''"),
    ):
        out, combined = run_qs(server, password, extra, database_name=SU_DB)
        R.check(G, "%s runs to the end" % label,
                completed(out) and not find_sql_errors(combined),
                str(find_sql_errors(combined)[:2]))

    # One name per line: CR LF, LF and a tab
    for label, separator in (("CR LF", "NCHAR(13) + NCHAR(10)"),
                             ("LF", "NCHAR(10)"), ("tab", "NCHAR(9)")):
        names = "N'%s' + %s + N'%s'" % (SU_DB, separator, SU_DB2)
        out, err = _sqlcmd(
            server, password,
            "SET NOCOUNT ON; DECLARE @l nvarchar(max) = %s; EXECUTE dbo.sp_QuickieStore "
            "@get_all_databases = 1, @include_databases = @l;" % names)
        R.check(G, "@include_databases split by %s reads both databases" % label,
                completed(out) and SU_DB in out and SU_DB2 in out
                and "does not exist" not in out + err,
                str(find_sql_errors(out + "\n" + err)[:2]))
        # A name in both lists is an error that names it, so this shows the
        # exclude list was split without reading the server's other databases
        out, err = _sqlcmd(
            server, password,
            "SET NOCOUNT ON; DECLARE @l nvarchar(max) = %s; EXECUTE dbo.sp_QuickieStore "
            "@get_all_databases = 1, @include_databases = N'%s,%s', "
            "@exclude_databases = @l;" % (names, SU_DB, SU_DB2))
        R.check(G, "@exclude_databases split by %s has both names" % label,
                re.search(r"appear in both.*\b%s\b" % SU_DB, out + err) is not None
                and re.search(r"appear in both.*\b%s\b" % SU_DB2, out + err) is not None,
                str(find_sql_errors(out + "\n" + err)[:2]))

    # A log table from before the column was widened
    log = (", @log_to_table = 1, @log_database_name = '%s'" % SU_LOG_DB)
    length_sql = ("SET NOCOUNT ON; SELECT 'LEN=' + CONVERT(varchar(10), "
                  "COL_LENGTH(N'dbo.QuickieStore_QueryStoreOptions', N'readonly_reason'));")
    out, combined = run_qs(server, password, log, database_name=SU_DB)
    out, _ = _sqlcmd(server, password, length_sql, database=SU_LOG_DB)
    R.check(G, "a new log table has readonly_reason nvarchar(1000)",
            "LEN=2000" in out, "%s %s" % (out.strip(), find_sql_errors(combined)[:2]))
    _sqlcmd(server, password,
            "ALTER TABLE dbo.QuickieStore_QueryStoreOptions "
            "ALTER COLUMN readonly_reason nvarchar(100) NULL;", database=SU_LOG_DB)
    out, combined = run_qs(server, password, log, database_name=SU_DB)
    out, _ = _sqlcmd(server, password, length_sql, database=SU_LOG_DB)
    R.check(G, "a narrower log table column is widened to nvarchar(1000)",
            "LEN=2000" in out and not find_sql_errors(combined),
            "%s %s" % (out.strip(), find_sql_errors(combined)[:2]))

    setup_parameter_tests(server, password, R, G)


def log_table_owner_tests(server, password, R):
    """Logging stops at a table that it did not make, still upgrades an older
    log table, and retention with long names deletes only old rows."""
    G = "LogTableOwner"
    # These lengths put the 4,000 character mark right after the last table name
    long_db, schema, prefix = "fix_dd_1276_" + "d" * 98, "s" * 124, "p" * 101
    drop = "IF DB_ID(N'%s') IS NOT NULL DROP DATABASE %s;" % (long_db, long_db)

    def log(prefix, schema="dbo"):
        # A database that is not there ends the run after the log tables are ready
        return run_qs(server, password,
                      ", @log_to_table = 1, @log_database_name = '%s', @log_schema_name = '%s', "
                      "@log_table_name_prefix = '%s'" % (long_db, schema, prefix),
                      database_name="tempdb")[1]

    def sql(text):
        out, err = _sqlcmd(server, password, "SET NOCOUNT ON; " + text, database=long_db)
        return out + err

    _sqlcmd(server, password, drop + " CREATE DATABASE %s COLLATE Latin1_General_100_BIN2;" % long_db)
    try:
        out = log(prefix, schema)
        table = "%s.%s_QueryStoreOptions" % (schema, prefix)
        made = sql("INSERT %s (desired_state_desc, collection_time) VALUES (N'1', '20200101'), (N'2', SYSDATETIME()); "
                   "SELECT 'ROWS=' + CONVERT(varchar(10), COUNT_BIG(*)) FROM %s;" % (table, table))
        out = log(prefix, schema)
        left = sql("SELECT 'LEFT=' + STUFF((SELECT ',' + o.desired_state_desc "
                   "FROM %s AS o ORDER BY o.desired_state_desc FOR XML PATH('')), 1, 1, '');" % table)
        R.check(G, "retention with long names deletes the old row and keeps the new one",
                "ROWS=2" in made and re.search(r"LEFT=2\s", left) is not None, (made, left, out[-300:]))

        sql("CREATE TABLE dbo.Orders_QueryHints (id integer, note varchar(10), collection_time datetime2); "
            "INSERT dbo.Orders_QueryHints VALUES (1, 'old', '20200101'), (2, 'new', SYSDATETIME());")
        out = log("Orders")
        state = sql("SELECT 'STATE=' + CONVERT(varchar(10), COUNT_BIG(*)) + '/' + CONVERT(varchar(10), "
                    "(SELECT COUNT_BIG(*) FROM sys.tables AS t WHERE t.name LIKE N'Orders[_]%')) "
                    "FROM dbo.Orders_QueryHints;")
        R.check(G, "a table that is not a log table stops the run with nothing changed",
                "STATE=2/1" in state and "Level 11" in out, (state, out[-300:]))

        log("Old")
        sql("ALTER TABLE dbo.Old_RuntimeStats DROP COLUMN avg_num_physical_io_reads, "
            "last_num_physical_io_reads, min_num_physical_io_reads, max_num_physical_io_reads, "
            "total_num_physical_io_reads, total_num_physical_io_reads_by_query_hash; "
            "ALTER TABLE dbo.Old_WaitStatsTotal DROP COLUMN from_regression_baseline_time_period;")
        out = log("Old")
        state = sql("SELECT 'ADDED=' + CONVERT(varchar(10), COUNT_BIG(*)) FROM sys.columns AS c "
                    "WHERE (c.object_id = OBJECT_ID(N'dbo.Old_RuntimeStats') AND c.name = N'avg_num_physical_io_reads') "
                    "OR (c.object_id = OBJECT_ID(N'dbo.Old_WaitStatsTotal') "
                    "AND c.name = N'from_regression_baseline_time_period');")
        R.check(G, "an older log table gets its new columns", "ADDED=2" in state, (state, out[-300:]))
    finally:
        _sqlcmd(server, password, drop)


def setup_parameter_tests(server, password, R, G):
    """Baseline dates are compared in UTC, ignored regression parameters are
    reported, a hash in two letter cases is one hash, a NULL bit is its default,
    and the help text says which time zone and window it means."""
    out, _ = _sqlcmd(server, password,
                     "SET NOCOUNT ON; DECLARE @o integer = DATEDIFF(MINUTE, SYSUTCDATETIME(), SYSDATETIME()); "
                     "DECLARE @s datetime2(0) = DATEADD(HOUR, 12, CONVERT(datetime2(0), CONVERT(date, DATEADD(DAY, -3, SYSDATETIME())))); "
                     "DECLARE @d integer = CASE WHEN ABS(@o) / 2 > 30 THEN ABS(@o) / 2 ELSE 30 END; "
                     "DECLARE @u datetime2(0) = DATEADD(MINUTE, -@o, @s); "
                     "SELECT 'BASE|' + CONVERT(varchar(19), @s, 126) "
                     "+ '|' + CONVERT(varchar(19), DATEADD(MINUTE, 60 + @d, @u), 126) + '+01:00' "
                     "+ '|' + CONVERT(varchar(19), DATEADD(MINUTE, 60 - @d, @u), 126) + '+01:00';")
    base = re.search(r"BASE\|([^|]+)\|([^|]+)\|(\S+)", out)
    refused = "greater than or equal to @regression_baseline_end_date"
    if base:
        # The start has no offset (server local time) and the end has one
        start, later, earlier = base.groups()
        # The current period is put before the baseline: the two cannot overlap
        dates = (", @regression_baseline_start_date = '%s', @regression_baseline_end_date = '%s'"
                 ", @start_date = '20190101', @end_date = '20190102'")
        out, combined = run_qs(server, password, dates % (start, later), database_name=SU_DB)
        R.check(G, "a baseline end after the start in UTC is accepted",
                completed(out) and refused not in combined,
                "%s %s %s" % (start, later, combined[-300:]))
        out, combined = run_qs(server, password, dates % (start, earlier), database_name=SU_DB)
        R.check(G, "a baseline end before the start in UTC is refused",
                refused in combined, "%s %s %s" % (start, earlier, combined[-300:]))
    else:
        R.check(G, "baseline dates could be built", False, out[:200])

    ignored = "@regression_ parameters are ignored"
    for mode in ("@find_high_impact", "@find_parameter_sensitive"):
        out, combined = run_qs(server, password,
                               ", %s = 1, @regression_baseline_start_date = '20200101'" % mode,
                               database_name=SU_DB)
        R.check(G, "%s says it ignores the @regression_ parameters" % mode,
                ignored in combined and not find_sql_errors(combined),
                str(find_sql_errors(combined)[:2]))
        out, combined = run_qs(server, password, ", %s = 1" % mode, database_name=SU_DB)
        R.check(G, "%s alone has no ignored parameter message" % mode,
                ignored not in combined, combined[-300:])

    for name, value in (
        ("@include_query_hashes", "0x1234567890ABCDEF"),
        ("@include_plan_hashes", "0x1234567890ABCDEF"),
        ("@include_sql_handles", "0x0900ABCDEF"),
        ("@ignore_query_hashes", "0x1234567890ABCDEF"),
        ("@ignore_plan_hashes", "0x1234567890ABCDEF"),
        ("@ignore_sql_handles", "0x0900ABCDEF"),
    ):
        both = "%s,0x%s" % (value, value[2:].lower())
        out, combined = run_qs(server, password, ", %s = '%s'" % (name, both),
                               database_name=SU_DB)
        R.check(G, "%s takes one value in two letter cases" % name,
                completed(out) and not find_sql_errors(combined),
                str(find_sql_errors(combined)[:2]))

    # The main result set, told apart by a column only it has
    main_column = "count_executions"
    switches = ("@log_to_table", "@get_all_databases", "@find_high_impact",
                "@find_parameter_sensitive", "@plan_parsing", "@expert_mode",
                "@format_output", "@hide_help_table", "@include_maintenance")
    for label, extra in (
        ("@log_to_table = NULL", ", @log_to_table = NULL"),
        ("every mode switch NULL", "".join(", %s = NULL" % s for s in switches)),
    ):
        out, combined = run_qs(server, password, extra, database_name=SU_DB)
        R.check(G, "%s returns the main result" % label,
                completed(out) and main_column in out and not find_sql_errors(combined),
                str(find_sql_errors(combined)[:2]))

    out, _ = _sqlcmd(server, password,
                     "SET NOCOUNT ON; EXECUTE dbo.sp_QuickieStore @help = 1;",
                     width=8000)
    R.check(G, "@help says the @find_high_impact window is local time or @timezone",
            "start_date, end_date: the time window analyzed, in server local time" in out
            and "the time window analyzed (UTC)" not in out, "")
    R.check(G, "@help says shapes_for_query_hash counts the time window",
            "this query_hash has in the time window" in out, "")


# ---------------------------------------------------------------------------
# SpecialModes: @find_high_impact and @find_parameter_sensitive (#1027).
# --only special_modes runs this group by itself.
SM_DB = "quickiestore_sm"            # 60 minute intervals
SM_DAY_DB = "quickiestore_sm_day"    # 1440 minute intervals
SM_TEXT_DB = "quickiestore_sm_text"  # lowercase statements

SM_CREATE_SQL = """
SET NOCOUNT ON;
IF DB_ID(N'{db}') IS NOT NULL
BEGIN
    ALTER DATABASE {db} SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE {db};
END;
CREATE DATABASE {db};
"""

# Tables are loaded before Query Store is turned on, so the loads are not in it
# and the writes, memory and tempdb totals of the SELECT workload stay 0.
SM_TABLES_SQL = """
SET NOCOUNT ON;
CREATE TABLE dbo.n (i integer NOT NULL PRIMARY KEY CLUSTERED);
INSERT dbo.n (i)
SELECT TOP (2000) ROW_NUMBER() OVER (ORDER BY (SELECT NULL))
FROM sys.all_columns AS a CROSS JOIN sys.all_columns AS b;
CREATE TABLE dbo.p (id integer IDENTITY PRIMARY KEY, a integer NOT NULL, b integer NOT NULL);
INSERT dbo.p (a, b) SELECT n.i % 100, n.i % 100 FROM dbo.n AS n;
CREATE TABLE dbo.src (id integer NOT NULL PRIMARY KEY, filler char(8000) NOT NULL);
INSERT dbo.src (id, filler) SELECT n.i, 'x' FROM dbo.n AS n WHERE n.i <= 1200;
CREATE TABLE dbo.w (id integer NOT NULL PRIMARY KEY, filler char(8000) NOT NULL);
ALTER DATABASE CURRENT SET QUERY_STORE = ON
    (OPERATION_MODE = READ_WRITE, INTERVAL_LENGTH_MINUTES = {minutes},
     QUERY_CAPTURE_MODE = ALL);
"""

# One heavy query, and several small ones.
SM_SELECTS_SQL = """
SET NOCOUNT ON;
DECLARE @i integer = 0;
WHILE @i < 10
BEGIN
    SELECT c = COUNT_BIG(*) FROM dbo.n AS a JOIN dbo.n AS b ON b.i <= a.i OPTION(MAXDOP 1, LOOP JOIN);
    SET @i += 1;
END;
SELECT m = MIN(n.i) FROM dbo.n AS n;
SELECT m = MAX(n.i) FROM dbo.n AS n;
SELECT s = SUM(n.i) FROM dbo.n AS n WHERE n.i < 5;
SELECT s = AVG(n.i) FROM dbo.n AS n WHERE n.i < 7;
SELECT c = COUNT_BIG(*) FROM dbo.n AS n WHERE n.i = 9;
EXECUTE sys.sp_query_store_flush_db;
"""

SM_LOWER_SQL = [
    "insert into dbo.w (id, filler) select s.id, s.filler from dbo.src as s;",
    "checkpoint;",  # the update only counts writes on clean pages
    "update w set w.filler = 'y' from dbo.w as w;",
    "select c = count_big(*) from dbo.p as p cross join dbo.n as n where p.a = 7 option (recompile);",
    "select c = count_big(*) from dbo.p as p cross join dbo.n as n where p.b = 7;",
    # new indexes give both selects a second plan
    "create index pa on dbo.p (a); create index pb on dbo.p (b);",
    "select c = count_big(*) from dbo.p as p cross join dbo.n as n where p.a = 7 option (recompile);",
    "select c = count_big(*) from dbo.p as p cross join dbo.n as n where p.b = 7;",
    "select m = min(n.i) from dbo.n as n;",
    "select m = max(n.i) from dbo.n as n;",
    "select s = sum(n.i) from dbo.n as n where n.i < 5;",
    "select s = avg(n.i) from dbo.n as n where n.i < 7;",
    "execute sys.sp_query_store_flush_db;",
]


# A query text can hold tabs, but the procedure replaces this character in it.
SM_SEP = "\x1f"


def sm_run(server, password, db, extra):
    return run_qs(server, password, extra, database_name=db, width=400,
                  sep=SM_SEP)


def sm_table(stdout, marker):
    """Rows, as dicts, of the result set whose header line has the marker."""
    lines = stdout.splitlines()
    for i, line in enumerate(lines):
        header = line.split(SM_SEP)
        if marker in header:
            # A query text can hold line breaks, so a row can take many lines
            rows, row = [], None
            for data in lines[i + 2:]:
                if row is None and not data.strip():
                    break
                row = data if row is None else row + "\n" + data
                fields = row.split(SM_SEP)
                if len(fields) > len(header):
                    break
                if len(fields) == len(header):
                    rows.append(dict(zip(header, fields)))
                    row = None
            return rows
    return []


def sm_query(server, password, db, sql):
    out, err = _sqlcmd(server, password, "SET NOCOUNT ON; " + sql, database=db,
                       width=400)
    return [l.split("\t") for l in out.splitlines()[2:] if l.strip()]


def sm_cleanup(server, password):
    for db in (SM_DB, SM_DAY_DB, SM_TEXT_DB):
        _sqlcmd(server, password, CLEANUP_SQL.replace(TEST_DB, db))


QS_WARM_UP_SQL = """
SET NOCOUNT ON;
DECLARE @i integer = 0, @s nvarchar(max), @stop datetime2 = DATEADD(SECOND, 30, SYSUTCDATETIME());
WHILE @i >= 0 AND SYSUTCDATETIME() < @stop
BEGIN
    SET @s = N'SELECT warm_up_' + CONVERT(nvarchar(10), @i) + N' = COUNT_BIG(*) FROM sys.schemas AS s;';
    EXECUTE {db}.sys.sp_executesql @s;
    EXECUTE {db}.sys.sp_query_store_flush_db;
    SET @i += 1;
    IF EXISTS
    (
        SELECT 1/0
        FROM {db}.sys.query_store_query_text AS qsqt
        JOIN {db}.sys.query_store_query AS qsq ON qsq.query_text_id = qsqt.query_text_id
        JOIN {db}.sys.query_store_plan AS qsp ON qsp.query_id = qsq.query_id
        JOIN {db}.sys.query_store_runtime_stats AS qsrs ON qsrs.plan_id = qsp.plan_id
        WHERE qsqt.query_sql_text LIKE N'SELECT warm[_]up[_]%'
    )
    BEGIN
        SET @i = -1;
    END;
    ELSE
    BEGIN
        WAITFOR DELAY '00:00:00.200';
    END;
END;
IF @i >= 0 RAISERROR(N'Query Store in {db} records nothing', 16, 1);
SET @s = N'';
SELECT @s += N'EXECUTE {db}.sys.sp_query_store_remove_query ' + CONVERT(nvarchar(20), qsq.query_id) + N';'
FROM {db}.sys.query_store_query AS qsq
JOIN {db}.sys.query_store_query_text AS qsqt ON qsqt.query_text_id = qsq.query_text_id
WHERE qsqt.query_sql_text LIKE N'SELECT warm[_]up[_]%';
EXECUTE (@s);
"""


def qs_warm_up(server, password, db):
    """Errors, after waiting until Query Store records. It can lose what runs
    right after it is turned on. This runs from master and removes its own
    queries, so it leaves nothing in the store."""
    out, err = _sqlcmd(server, password, QS_WARM_UP_SQL.format(db=db))
    return find_sql_errors(out + "\n" + err)


def sm_build(server, password, R, db, minutes):
    out, err = _sqlcmd(server, password, SM_CREATE_SQL.format(db=db))
    errs = find_sql_errors(out + "\n" + err)
    out, err = _sqlcmd(server, password, SM_TABLES_SQL.format(minutes=minutes),
                       database=db)
    errs += find_sql_errors(out + "\n" + err)
    errs += qs_warm_up(server, password, db)
    R.check("SpecialModes", "%s is built" % db, not errs, str(errs[:2]))
    return not errs


def primary_window_of(start, minutes, work_start, work_end):
    """The window of an interval, by counting its minutes one at a time. The
    work hours are in minutes from midnight."""
    def window(when):
        if when.weekday() >= 5:
            return "Weekend"
        minute = when.hour * 60 + when.minute
        if work_start < work_end:
            inside = work_start <= minute < work_end
        else:
            inside = minute >= work_start or minute < work_end
        return "Business" if inside else "Off-hours"

    each = [window(start + datetime.timedelta(minutes=k)) for k in range(minutes)]
    most = max(each.count(w) for w in set(each))
    if minutes > 60 and most < 0.75 * minutes:
        return "Unknown"
    return each[0] if each.count(each[0]) == most else max(set(each), key=each.count)


def special_modes_tests(server, password, R):
    G = "SpecialModes"
    version = sm_query(server, password, "master",
                       "SELECT CONVERT(integer, SERVERPROPERTY('ProductMajorVersion'));")
    has_tempdb = bool(version) and int(version[0][0]) >= 14

    if not sm_build(server, password, R, SM_DB, 60):
        return
    out, err = _sqlcmd(server, password, SM_SELECTS_SQL, database=SM_DB)
    errs = find_sql_errors(out + "\n" + err)
    R.check(G, "select workload runs", not errs, str(errs[:2]))

    out, combined = sm_run(server, password, SM_DB, ", @find_high_impact = 1")
    errs = find_sql_errors(combined)
    R.check(G, "high impact runs cleanly", not errs, str(errs[:2]))
    detail = sm_table(out, "impact_score")
    summary = sm_table(out, "workload_profile")
    R.check(G, "high impact returns a summary and detail rows",
            len(summary) == 1 and len(detail) > 0,
            "summary=%d detail=%d" % (len(summary), len(detail)))
    if not (summary and detail):
        return
    summary = summary[0]

    # A metric with a total of 0 does not count in the score. It used to count
    # as a percentile of 0, which kept this query at 0.75 or less. It is not
    # always 1.00: Query Store can hold one more query that leads one metric.
    heavy = [r for r in detail if "b.i <= a.i" in r["query_sql_text"]]
    R.check(G, "metrics with a total of 0 do not lower the score of the heavy query",
            len(heavy) == 1 and float(heavy[0]["impact_score"]) >= 0.90,
            str([(r["impact_score"], r["high_signals"], r["writes_share"],
                  r["memory_share"]) for r in heavy]))
    want = "0.000000" if has_tempdb else "NULL"
    R.check(G, "total_tempdb_mb is %s" % ("0" if has_tempdb else "NULL before 2017"),
            all(r["total_tempdb_mb"] == want for r in detail),
            str(sorted(set(r["total_tempdb_mb"] for r in detail))))
    if not has_tempdb:
        R.check(G, "top_n_tempdb_pct is NULL before 2017",
                summary["top_n_tempdb_pct"] == "NULL", summary["top_n_tempdb_pct"])

    # The summary counts the rows that the detail result shows.
    cpu = sum(float(r["cpu_share"]) for r in detail if r["cpu_share"] != "NULL")
    R.check(G, "surfaced_query_hashes is the number of detail rows",
            int(summary["surfaced_query_hashes"]) == len(detail),
            "summary=%s detail=%d" % (summary["surfaced_query_hashes"], len(detail)))
    R.check(G, "top_n_cpu_pct is the sum of the detail cpu_share",
            abs(float(summary["top_n_cpu_pct"]) - cpu) <= 0.05 * (len(detail) + 1),
            "summary=%s detail=%.1f" % (summary["top_n_cpu_pct"], cpu))

    shown = [r["primary_window"].split(" ")[0] for r in detail]
    absent = next(w for w in ("Weekend", "Business", "Off-hours") if w not in shown)
    out, combined = sm_run(server, password, SM_DB,
                           ", @find_high_impact = 1, @primary_window = '%s'"
                           % absent[0].lower())
    rows = sm_table(out, "impact_score")
    s = sm_table(out, "workload_profile")
    R.check(G, "@primary_window with no match: the summary says there are no rows",
            bool(s) and len(rows) == 0
            and s[0]["surfaced_query_hashes"] == "0"
            and s[0]["workload_profile"] == "No results"
            and "@primary_window" in s[0]["recommendation"],
            "rows=%d summary=%s" % (len(rows), s))

    # A window inside one interval, and one that starts inside an interval.
    local = ("CONVERT(varchar(19), SWITCHOFFSET(DATEADD(MINUTE, %d, qsrsi.%s), "
             "DATENAME(TZOFFSET, SYSDATETIMEOFFSET())), 126)")
    bounds = sm_query(
        server, password, SM_DB,
        "SELECT TOP (1) %s, %s, %s FROM sys.query_store_runtime_stats_interval AS qsrsi "
        "JOIN sys.query_store_runtime_stats AS qsrs "
        "ON qsrs.runtime_stats_interval_id = qsrsi.runtime_stats_interval_id "
        "GROUP BY qsrsi.start_time, qsrsi.end_time "
        "ORDER BY SUM(qsrs.count_executions) DESC;"
        % (local % (1, "start_time"), local % (-1, "end_time"),
           local % (60, "end_time")))
    R.check(G, "an interval with runtime stats is found", bool(bounds), str(bounds))
    if bounds:
        inside_start, inside_end, later = bounds[0]
        for label, start, end in (
                ("inside one interval", inside_start, inside_end),
                ("starting inside an interval", inside_start, later)):
            window = ", @start_date = '%s', @end_date = '%s'" % (start, end)
            out, combined = sm_run(server, password, SM_DB,
                                   ", @find_high_impact = 1" + window)
            s = sm_table(out, "workload_profile")
            rows = sm_table(out, "impact_score")
            R.check(G, "high impact reads a window %s" % label,
                    len(rows) > 0 and any("b.i <= a.i" in r["query_sql_text"]
                                          for r in rows),
                    "summary=%s rows=%d" % (s, len(rows)))
            out, combined = sm_run(server, password, SM_DB,
                                   ", @find_parameter_sensitive = 1, "
                                   "@execution_count = 1, @duration_ms = 0" + window)
            s = sm_table(out, "multi_shape_query_hashes")
            R.check(G, "parameter sensitive reads a window %s" % label,
                    bool(s) and int(s[0]["total_shapes"]) > 0
                    and int(s[0]["surfaced_shapes"]) > 0,
                    str(s))

    # A 1440 minute interval is Unknown unless 75% of it is in one window
    if sm_build(server, password, R, SM_DAY_DB, 1440):
        _sqlcmd(server, password, SM_SELECTS_SQL, database=SM_DAY_DB)
        local = "CONVERT(varchar(19), SWITCHOFFSET(%s, DATENAME(TZOFFSET, SYSDATETIMEOFFSET())), 126)"
        found = sm_query(
            server, password, SM_DAY_DB,
            "SELECT DISTINCT %s, DATEDIFF(MINUTE, qsrsi.start_time, qsrsi.end_time) "
            "FROM sys.query_store_runtime_stats_interval AS qsrsi;" % (local % "qsrsi.start_time"))
        expected = set(primary_window_of(datetime.datetime.fromisoformat(start), int(minutes), 540, 1020)
                       for start, minutes in found)
        expected = set(w if w == "Unknown" else w + " (100.0%)" for w in expected)
        known = len(expected) != 1
        out, combined = sm_run(server, password, SM_DAY_DB, ", @find_high_impact = 1")
        rows = sm_table(out, "impact_score")
        got = set(r["primary_window"] for r in rows)
        R.check(G, "1440 minute interval: primary_window is %s" % sorted(expected),
                bool(rows) and (known or got <= expected)
                and ("Unknown" in expected or "Unknown" not in got),
                "got %s" % sorted(got))
        out, combined = sm_run(server, password, SM_DAY_DB,
                               ", @find_high_impact = 1, @primary_window = 'business'")
        s = sm_table(out, "workload_profile")
        R.check(G, "1440 minute interval: @primary_window warns when the window is unknown",
                ("primary_window is Unknown" in combined) == ("Unknown" in expected)
                and bool(s) and (known or s[0]["surfaced_query_hashes"] == "0"),
                "summary=%s" % s)

    # Lowercase statements, which matters where tempdb is case sensitive.
    if sm_build(server, password, R, SM_TEXT_DB, 60):
        errs = []
        for sql in SM_LOWER_SQL:
            out, err = _sqlcmd(server, password, sql, database=SM_TEXT_DB)
            errs += find_sql_errors(out + "\n" + err)
        R.check(G, "lowercase workload runs", not errs, str(errs[:2]))
        out, combined = sm_run(server, password, SM_TEXT_DB, ", @find_high_impact = 1")
        rows = sm_table(out, "impact_score")

        def diagnostics(part):
            return [r["diagnostics"] for r in rows if part in r["query_sql_text"]]

        for part in ("insert into dbo.w", "update w set"):
            found = diagnostics(part)
            R.check(G, "lowercase %s is not reported as spills/spools" % part,
                    len(found) == 1 and "spills/spools" not in found[0], str(found))
        found = diagnostics("p.b = 7")
        R.check(G, "two plans without recompile are reported as plan instability "
                   "(positive control)",
                len(found) == 1 and "plan instability" in found[0], str(found))
        found = diagnostics("option (recompile)")
        R.check(G, "lowercase option (recompile) is not reported as plan instability",
                len(found) == 1 and "plan instability" not in found[0], str(found))


# Wait totals, wait regression mode, plan forcing, hints on variants, and online
# index builds. Its own database. Every query is found by a marker in its text.
WF_DB = "QuickieStoreTestWaits"

WF_CLEANUP_SQL = """
IF DB_ID(N'{db}') IS NOT NULL
BEGIN
    ALTER DATABASE {db} SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE {db};
END;
""".format(db=WF_DB)

WF_CREATE_SQL = WF_CLEANUP_SQL + """
CREATE DATABASE {db};
ALTER DATABASE {db} SET RECOVERY SIMPLE;
ALTER DATABASE {db} SET QUERY_STORE = ON
    (OPERATION_MODE = READ_WRITE, QUERY_CAPTURE_MODE = ALL,
     INTERVAL_LENGTH_MINUTES = 1);
""".format(db=WF_DB)

# wf_g1 to wf_g5 hold one statement, so they share a query hash.
WF_PROC_SQL = ["""
CREATE TABLE dbo.wf_t (id integer NOT NULL PRIMARY KEY, v integer NOT NULL);
INSERT dbo.wf_t (id, v) VALUES (1, 1);
CREATE TABLE dbo.wf_big (id integer NOT NULL, a integer NOT NULL, b integer NOT NULL, filler char(200) NOT NULL);
INSERT dbo.wf_big WITH (TABLOCK) (id, a, b, filler)
SELECT TOP (300000)
    ROW_NUMBER() OVER (ORDER BY (SELECT NULL)), ac.object_id % 1000, ac.column_id % 777, 'x'
FROM sys.all_columns AS ac
CROSS JOIN sys.all_columns AS ac2;
""",
    "CREATE PROCEDURE dbo.wf_lock AS SELECT /* wf_marker_lock */ v = SUM(t.v) FROM dbo.wf_t AS t WITH (READCOMMITTEDLOCK) WHERE t.id = 1;",
    "CREATE PROCEDURE dbo.wf_new AS SELECT /* wf_marker_new */ c = COUNT_BIG(*) FROM dbo.wf_t AS t WITH (READCOMMITTEDLOCK) WHERE t.id = 1;",
    "CREATE PROCEDURE dbo.wf_never AS SELECT /* wf_marker_never */ v = MIN(t.v) FROM dbo.wf_t AS t WITH (READCOMMITTEDLOCK) WHERE t.id = 2;",
] + [
    "CREATE PROCEDURE dbo.wf_g%d AS SELECT /* wf_marker_grow */ v = MAX(t.v) FROM dbo.wf_t AS t WITH (READCOMMITTEDLOCK) WHERE t.id = 1;" % i
    for i in range(1, 6)
]

# The holder keeps the row locked until every waiter is blocked, then a while longer.
WF_HOLD_SQL = """
SET NOCOUNT ON;
BEGIN TRANSACTION;
UPDATE dbo.wf_t SET v = v + 1 WHERE id = 1;
DECLARE @i integer = 0;
WHILE @i < 600 AND (SELECT COUNT_BIG(*) FROM sys.dm_exec_requests AS r WHERE r.blocking_session_id = @@SPID) < {waiters}
BEGIN
    WAITFOR DELAY '00:00:00.050';
    SET @i += 1;
END;
WAITFOR DELAY '{delay}';
ROLLBACK TRANSACTION;
"""

WF_WAIT_SQL = """
SET NOCOUNT ON;
DECLARE @i integer = 0;
WHILE @i < 600 AND NOT EXISTS
(
    SELECT 1/0 FROM sys.dm_tran_locks AS l
    JOIN sys.partitions AS p ON p.hobt_id = l.resource_associated_entity_id
    WHERE l.resource_database_id = DB_ID() AND l.resource_type = N'KEY' AND l.request_mode = N'X'
    AND   p.object_id = OBJECT_ID(N'dbo.wf_t')
)
BEGIN
    WAITFOR DELAY '00:00:00.050';
    SET @i += 1;
END;
EXECUTE dbo.{proc};
"""

WF_NEXT_MINUTE_SQL = """
SET NOCOUNT ON;
DECLARE @start datetime2(7) = SYSUTCDATETIME();
WHILE DATEDIFF(MINUTE, @start, SYSUTCDATETIME()) = 0
BEGIN
    WAITFOR DELAY '00:00:00.500';
END;
"""


def wf_sql(server, password, sql, timeout=300):
    out, err = _sqlcmd(server, password, "SET NOCOUNT ON; " + sql,
                       database=WF_DB, timeout=timeout)
    # A syntax or name error is below level 16, and the batch still never ran
    return out, re.findall(r"Msg \d+, Level 1[1-9][^\n]*", out + "\n" + err)


def wf_value(server, password, sql):
    """The text after 'WF|' in a one value query, or None."""
    out, _ = wf_sql(server, password, sql)
    m = re.search(r"WF\|([^\r\n]*)", out)
    return m.group(1).strip() if m else None


def wf_blocked(server, password, procs, delay):
    """Run procs side by side, all of them waiting on one locked row."""
    args = _sqlcmd_prefix() + ["-S", server, "-U", "sa", "-P", password,
                               "-d", WF_DB, "-b", "-Q"]
    started = []
    errs = []
    try:
        started.append(subprocess.Popen(
            args + [WF_HOLD_SQL.format(waiters=len(procs), delay=delay)],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE))
        for proc in procs:
            started.append(subprocess.Popen(
                args + [WF_WAIT_SQL.format(proc=proc)],
                stdout=subprocess.PIPE, stderr=subprocess.PIPE))
        for process in started:
            out, err = process.communicate(timeout=120)
            if process.returncode:
                errs.append((out + err).decode("utf-8", errors="replace")[-200:])
    finally:
        for process in started:
            if process.poll() is None:
                process.kill()
    return errs


def wf_qs(server, password, extra):
    out, combined = run_qs(server, password, ", @format_output = 0" + extra,
                           database_name=WF_DB)
    errs = find_sql_errors(combined)
    if not completed(out):
        errs.append("no footer")
    return out, errs, source_rows(out, "runtime_stats")


def wf_marked(rows, marker):
    return [r for r in rows if marker in r.get("query_sql_text", "")]


def wf_wait_truth(server, password, category):
    """The wait total of wf_lock's plan, from the view."""
    return number(wf_value(server, password, """
        SELECT 'WF|' + CONVERT(varchar(20), SUM(qsws.total_query_wait_time_ms))
        FROM sys.query_store_wait_stats AS qsws
        JOIN sys.query_store_plan AS qsp ON qsp.plan_id = qsws.plan_id
        JOIN sys.query_store_query AS qsq ON qsq.query_id = qsp.query_id
        WHERE qsq.object_id = OBJECT_ID(N'dbo.wf_lock') %s;""" % category))


def wf_double_count_and_force(server, password, R, G):
    # One plan and interval with a row on disk and a row in memory
    two_rows = None
    errs = []
    for _ in range(3):
        wf_sql(server, password, WF_NEXT_MINUTE_SQL)
        errs += wf_blocked(server, password, ["wf_lock"], "00:00:01")
        wf_sql(server, password, "EXECUTE sys.sp_query_store_flush_db;")
        errs += wf_blocked(server, password, ["wf_lock"], "00:00:01")
        two_rows = wf_value(server, password, """
            SELECT TOP (1) 'WF|' + CONVERT(varchar(20), COUNT_BIG(*))
            FROM sys.query_store_runtime_stats AS qsrs
            JOIN sys.query_store_plan AS qsp ON qsp.plan_id = qsrs.plan_id
            JOIN sys.query_store_query AS qsq ON qsq.query_id = qsp.query_id
            WHERE qsq.object_id = OBJECT_ID(N'dbo.wf_lock')
            GROUP BY qsrs.runtime_stats_interval_id, qsrs.execution_type
            HAVING COUNT_BIG(*) > 1;""")
        if two_rows:
            break
    R.check(G, "fixture: two runtime stats rows for one plan and interval",
            bool(two_rows) and not errs, str(errs[:2]))

    for sort_order, category in (("lock waits", "AND qsws.wait_category = 3"),
                                 ("total waits", "")):
        truth = wf_wait_truth(server, password, category)
        out, errs, rows = wf_qs(server, password,
                                ", @sort_order = '%s', @procedure_name = 'wf_lock'" % sort_order)
        shown = [number(r.get("total_wait_time_from_sort_order_ms")) for r in rows]
        R.check(G, "%s: the total matches the wait stats view" % sort_order,
                not errs and truth is not None and truth > 0 and shown == [truth],
                "truth=%s shown=%s %s" % (truth, shown, errs[:2]))

    out, combined = run_qs(server, password, ", @expert_mode = 1, @procedure_name = 'wf_lock'",
                           database_name=WF_DB, width=8000)
    script = re.search(r"EXECUTE [^\t\r\n]*?sp_query_store_force_plan [^\t\r\n]*?;", out)
    errs = ["no script"]
    if script:
        out, errs = wf_sql(server, password, script.group(0))
    R.check(G, "toggle_forcing script runs", not errs,
            "%s %s" % (script.group(0) if script else "", errs[:2]))
    forced = wf_value(server, password, """
        SELECT 'WF|' + CONVERT(varchar(20), COUNT_BIG(*))
        FROM sys.query_store_plan AS qsp
        WHERE qsp.is_forced_plan = 1;""")
    R.check(G, "toggle_forcing script forces the plan", forced == "1", "forced=%s" % forced)


def wf_regression(server, password, R, G):
    now = "SELECT 'WF|' + CONVERT(varchar(40), SYSDATETIMEOFFSET(), 121);"
    wf_sql(server, password, WF_NEXT_MINUTE_SQL)
    begin = wf_value(server, password, now)
    errs = wf_blocked(server, password, ["wf_g1"], "00:00:02")
    _, more = wf_sql(server, password, "EXECUTE dbo.wf_new; EXECUTE dbo.wf_never;")
    errs += more
    wf_sql(server, password, WF_NEXT_MINUTE_SQL)
    split = wf_value(server, password, now)
    # One at a time, so that no run also waits for another to start
    for i in range(1, 6):
        errs += wf_blocked(server, password, ["wf_g%d" % i], "00:00:00.700")
    errs += wf_blocked(server, password, ["wf_new"], "00:00:10")
    _, more = wf_sql(server, password,
                     "EXECUTE dbo.wf_never; EXECUTE sys.sp_query_store_flush_db;")
    errs += more
    end = wf_value(server, password,
                   "SELECT 'WF|' + CONVERT(varchar(40), DATEADD(MINUTE, 1, SYSDATETIMEOFFSET()), 121);")
    R.check(G, "regression fixture ran", not errs and bool(begin and split and end), str(errs[:2]))

    window = (", @regression_baseline_start_date = '%s', @regression_baseline_end_date = '%s'"
              ", @start_date = '%s', @end_date = '%s', @sort_order = 'lock waits'"
              ", @query_text_search = 'wf_marker_'" % (begin, split, split, end))
    change = "change_in_average_for_query_hash_since_regression_time_period"
    period = "from_regression_baseline_time_period"
    wait = "total_wait_time_from_sort_order_ms"

    out, errs, rows = wf_qs(server, password, window + ", @top = 10")
    new = {r.get(period): r for r in wf_marked(rows, "wf_marker_new")}
    R.check(G, "a period without the wait shows as 0",
            not errs and sorted(new) == ["No", "Yes"] and number(new["Yes"].get(wait)) == 0
            and (number(new["No"].get(wait)) or 0) > 0
            and (number(new["No"].get(change)) or 0) > 0,
            "%s %s" % ([(k, v.get(wait), v.get(change)) for k, v in new.items()], errs[:2]))
    grow = [number(r.get(change)) for r in wf_marked(rows, "wf_marker_grow")]
    R.check(G, "more plans with a growing wait total count as a regression",
            bool(grow) and all(c is not None and c > 0 for c in grow), str(grow))
    R.check(G, "a query with the wait in neither period is not picked",
            not wf_marked(rows, "wf_marker_never"), "")

    out, errs, rows = wf_qs(server, password, window + ", @top = 1")
    picked = sorted(set(r.get(period) for r in wf_marked(rows, "wf_marker_new")))
    R.check(G, "a wait that is new in the current period is picked first",
            not errs and picked == ["No", "Yes"],
            "%s %s" % ([r.get("query_sql_text", "")[:60] for r in rows], errs[:2]))

    out, errs, rows = wf_qs(server, password,
                            window + ", @top = 10, @regression_comparator = 'relative'")
    new = [r.get(change) for r in wf_marked(rows, "wf_marker_new")]
    R.check(G, "relative change from no wait runs and is NULL",
            not errs and new == ["NULL", "NULL"], "%s %s" % (new, errs[:2]))


def wf_variant_hints(server, password, R, G):
    wf_sql(server, password, """
        CREATE TABLE dbo.wf_skew (k integer NOT NULL, filler char(50) NOT NULL);
        INSERT dbo.wf_skew WITH (TABLOCK) (k, filler)
        SELECT TOP (300000) 1, 'x' FROM sys.all_columns AS a CROSS JOIN sys.all_columns AS b;
        INSERT dbo.wf_skew (k, filler)
        SELECT TOP (99) 1 + ROW_NUMBER() OVER (ORDER BY (SELECT NULL)), 'x' FROM sys.all_columns;
        CREATE INDEX k ON dbo.wf_skew (k);
        UPDATE STATISTICS dbo.wf_skew WITH FULLSCAN;""")
    wf_sql(server, password, "EXECUTE(N'CREATE PROCEDURE dbo.wf_psp @k integer AS "
           "SELECT /* wf_psp_marker */ m = MAX(s.filler) FROM dbo.wf_skew AS s WHERE s.k = @k;');")
    runs = "EXECUTE dbo.wf_psp @k = 1; EXECUTE dbo.wf_psp @k = 5; "
    _, errs = wf_sql(server, password, runs + "EXECUTE sys.sp_query_store_flush_db;")
    parent = wf_value(server, password, """
        SELECT TOP (1) 'WF|' + CONVERT(varchar(20), qsqv.parent_query_id)
        FROM sys.query_store_query_variant AS qsqv;""")
    R.check(G, "fixture: the query has plan variants", bool(parent) and not errs, str(errs[:2]))
    if not parent:
        return
    _, errs = wf_sql(server, password,
                     "EXECUTE sys.sp_query_store_set_hints @query_id = %s, "
                     "@query_hints = N'OPTION(MAXDOP 1)'; " % parent + runs +
                     "EXECUTE sys.sp_query_store_flush_db;")
    out, more, rows = wf_qs(server, password,
                            ", @only_queries_with_hints = 1, @procedure_name = 'wf_psp'")
    R.check(G, "@only_queries_with_hints includes the variants of a hinted query",
            bool(rows) and not errs and not more, "rows=%d %s" % (len(rows), (errs + more)[:2]))
    R.check(G, "has_query_store_hints says Yes for a variant",
            bool(rows) and all(r.get("has_query_store_hints") == "Yes" for r in rows),
            str([r.get("has_query_store_hints") for r in rows]))
    R.check(G, "the parent's hint is listed", "OPTION(MAXDOP 1)" in out, "")


def wf_online_index(server, password, R, G):
    errs = []
    for sql in (
        "CREATE CLUSTERED INDEX wf_ix_c ON dbo.wf_big (a);",
        "DROP INDEX wf_ix_c ON dbo.wf_big WITH (ONLINE = ON);",
        "CREATE INDEX wf_ix_on ON dbo.wf_big (b) INCLUDE (filler) WITH (ONLINE = ON);",
        "SELECT /* wf_ix q1 */ c = COUNT_BIG(*) FROM dbo.wf_t AS t;",
        "SELECT /* wf_ix q2 */ v = MAX(t.v) FROM dbo.wf_t AS t;",
        "SELECT /* wf_ix q3 */ v = MIN(t.v) FROM dbo.wf_t AS t;",
        "EXECUTE sys.sp_query_store_flush_db;",
    ):
        _, more = wf_sql(server, password, sql)
        errs += more
    captured = wf_value(server, password, """
        SELECT 'WF|' + CONVERT(varchar(20), COUNT_BIG(*))
        FROM sys.query_store_plan AS qsp
        WHERE qsp.is_online_index_plan = 1;""")
    R.check(G, "fixture: online index plans captured",
            not errs and (number(captured) or 0) >= 2, "%s %s" % (captured, errs[:2]))

    search = ", @query_text_search = 'wf_ix', @sort_order = 'cpu'"
    out, errs, rows = wf_qs(server, password, search + ", @top = 3")
    texts = [r.get("query_sql_text", "") for r in rows]
    R.check(G, "online index plans use no places in @top",
            not errs and len(rows) == 3, "rows=%d %s" % (len(rows), errs[:2]))
    R.check(G, "no index builds or their statistics by default",
            not [t for t in texts if "DROP INDEX" in t or "CREATE INDEX" in t], str(texts)[:200])

    out, errs, rows = wf_qs(server, password, search + ", @top = 20, @include_maintenance = 1")
    texts = [r.get("query_sql_text", "") for r in rows]
    R.check(G, "@include_maintenance = 1 shows online index plans",
            not errs and any("DROP INDEX wf_ix_c" in t for t in texts)
            and any("CREATE INDEX wf_ix_on" in t for t in texts),
            "%s %s" % (str(texts)[:300], errs[:2]))


def waits_forcing_tests(server, password, R):
    G = "WaitsForcing"
    major = 0
    out, _ = _sqlcmd(server, password, "SET NOCOUNT ON; SELECT 'WF|' + "
                     "CONVERT(varchar(20), SERVERPROPERTY('ProductMajorVersion'));")
    m = re.search(r"WF\|(\d+)", out)
    if m:
        major = int(m.group(1))
    try:
        out, err = _sqlcmd(server, password, WF_CREATE_SQL)
        errs = find_sql_errors(out + "\n" + err)
        for sql in WF_PROC_SQL:
            if not errs:
                # CREATE PROCEDURE has to start its batch
                out, err = _sqlcmd(server, password, sql, database=WF_DB)
                errs = re.findall(r"Msg \d+, Level 1[1-9][^\n]*", out + "\n" + err)
        R.check(G, "fixture built", not errs, str(errs[:2]))
        if errs:
            return
        # Query Store has wait stats from SQL Server 2017 on
        if major >= 14:
            wf_double_count_and_force(server, password, R, G)
            wf_regression(server, password, R, G)
        if major >= 16:
            wf_variant_hints(server, password, R, G)
        wf_online_index(server, password, R, G)
    finally:
        out, err = _sqlcmd(server, password, WF_CLEANUP_SQL)
        R.check(G, "scratch database dropped", not find_sql_errors(out + "\n" + err), "cleanup failed")


WN_DB = "fix_dd_1161_window"

# Daily intervals, so all the runs of a plan share one runtime stats row. The
# three procedures hold the same text, so they share a query hash.
WN_PROC = (
    "EXECUTE (N'CREATE PROCEDURE dbo.{name} AS BEGIN SELECT c = COUNT_BIG(*) "
    "FROM sys.all_columns AS a CROSS JOIN (SELECT TOP (300) x.column_id "
    "FROM sys.all_columns AS x) AS b; END;');\n")

WN_TRUTH_SQL = """
SET NOCOUNT ON;
SELECT marker = 'WN|' + OBJECT_NAME(q.object_id) + '|' +
    CONVERT(varchar(20), SUM(rs.count_executions)) + '|' +
    CASE WHEN SUM(CASE WHEN rs.last_execution_time >= CONVERT(datetimeoffset(7), '{cs}', 127)
                        AND rs.first_execution_time < CONVERT(datetimeoffset(7), '{ce}', 127)
                       THEN 1 ELSE 0 END) > 0 THEN 'No'
         WHEN SUM(CASE WHEN rs.last_execution_time >= CONVERT(datetimeoffset(7), '{bs}', 127)
                        AND rs.first_execution_time < CONVERT(datetimeoffset(7), '{be}', 127)
                       THEN 1 ELSE 0 END) > 0 THEN 'Yes'
         ELSE 'out' END
FROM sys.query_store_runtime_stats AS rs
JOIN sys.query_store_plan AS p ON p.plan_id = rs.plan_id
JOIN sys.query_store_query AS q ON q.query_id = p.query_id
WHERE q.object_id <> 0
GROUP BY q.object_id;
"""

WN_OWN_SQL = """
SET NOCOUNT ON;
SELECT marker = 'WNOWN|' + CONVERT(varchar(20), q.query_id)
FROM sys.query_store_query AS q
JOIN sys.query_store_query_text AS t ON t.query_text_id = q.query_text_id
WHERE CHARINDEX(N'sp_QuickieStore own ' + N'statement', t.query_sql_text) > 0;
"""


# Texts only the procedure runs, by the names it uses in them
WN_UNMARKED_SQL = """
SET NOCOUNT ON;
SELECT marker = 'WNBARE|' + LEFT(REPLACE(REPLACE(t.query_sql_text, CHAR(13), ' '), CHAR(10), ' '), 150)
FROM sys.query_store_query_text AS t
JOIN sys.query_store_query AS q ON q.query_text_id = t.query_text_id
WHERE q.object_id = 0
AND   t.query_sql_text NOT LIKE N'%WNBARE%'
AND   CHARINDEX(N'sp_QuickieStore own ' + N'statement', t.query_sql_text) = 0
AND
(
     t.query_sql_text LIKE N'%#include[_]%'
  OR t.query_sql_text LIKE N'%#ignore[_]%'
  OR t.query_sql_text LIKE N'%#maintenance[_]plans%'
  OR t.query_sql_text LIKE N'%@split[_]sql%'
  OR t.query_sql_text LIKE N'%@ids%'
  OR t.query_sql_text LIKE N'%@server[_]time[_]zone%'
);
SELECT marker = 'WNDONE';
"""


def window_tests(server, password, R):
    """A runtime stats row counts when it overlaps the dates, a row never
    counts in both regression periods, and the procedure leaves out its own
    statements (issue #1161)."""
    G = "Window"
    try:
        out, err = _sqlcmd(server, password, SF_CREATE_SQL.format(
            db=WN_DB, collation="Latin1_General_100_CI_AS"))
        errs = find_sql_errors(out + "\n" + err)
        if not errs:
            out, err = _sqlcmd(server, password, SF_WAIT_SQL
                               + "ALTER DATABASE CURRENT SET QUERY_STORE (INTERVAL_LENGTH_MINUTES = 1440);\n"
                               + "".join(WN_PROC.format(name=n) for n in ("wn_a", "wn_b", "wn_c", "wn_warm"))
                               + "EXECUTE dbo.wn_warm; EXECUTE dbo.wn_warm; EXECUTE dbo.wn_warm;\n"
                               + "EXECUTE sys.sp_query_store_flush_db;\n", database=WN_DB)
            errs = find_sql_errors(out + "\n" + err)
        R.check(G, "%s is built" % WN_DB, not errs, str(errs))
        if errs:
            return

        def run(name):
            _sqlcmd(server, password, "SET NOCOUNT ON; EXECUTE dbo.%s;" % name,
                    database=WN_DB)

        def mark():
            time.sleep(2)
            now = rm_now(server, password)
            time.sleep(2)
            return now

        # wn_c, then wn_a on both sides of m1, then wn_b after m2
        start = rm_now(server, password)
        run("wn_c")
        run("wn_a")
        m1 = mark()
        run("wn_a")
        m2 = mark()
        for _ in range(3):
            run("wn_b")
        end = mark()
        _sqlcmd(server, password, "EXECUTE sys.sp_query_store_flush_db;",
                database=WN_DB)

        def shown(stdout):
            """{(procedure, baseline flag): executions} of the result rows."""
            found = {}
            for row in source_rows(stdout, "runtime_stats"):
                name = row.get("object_name", "").split(".")[-1].strip("[]")
                if name in ("wn_a", "wn_b", "wn_c"):
                    key = (name, row.get("from_regression_baseline_time_period", "No"))
                    found[key] = found.get(key, 0) + int(row["count_executions"])
            return found

        def call(extra):
            out, combined = run_qs(server, password, extra, database_name=WN_DB)
            errs = find_sql_errors(combined)
            return out, errs

        for label, extra in (("default", ""), ("@duration_ms", ", @duration_ms = 1")):
            out, errs = call(", @start_date = '%s', @end_date = '%s'%s"
                             % (start[0], m1[0], extra))
            got = shown(out)
            R.check(G, "%s: a plan that ran on both sides of @end_date is listed" % label,
                    not errs and got == {("wn_a", "No"): 2, ("wn_c", "No"): 1},
                    "errors=%s rows=%s" % (errs[:2], got))

        for label, base, current in (
                ("the baseline ends inside a row", (start, m1), (m2, end)),
                ("the baseline starts inside a row", (m1, m2), (m2, end)),
                ("a row overlaps both periods", (start, m1), (m1, end))):
            out, _ = _sqlcmd(server, password, WN_TRUTH_SQL.format(
                bs=base[0][1], be=base[1][1], cs=current[0][1], ce=current[1][1]),
                database=WN_DB)
            truth = {(n, f): int(c) for n, c, f in
                     re.findall(r"WN\|(wn_[abc])\|(\d+)\|(Yes|No)", out)}
            out, errs = call(
                ", @regression_baseline_start_date = '%s', @regression_baseline_end_date = '%s'"
                ", @start_date = '%s', @end_date = '%s', @include_query_hash_totals = 1"
                % (base[0][0], base[1][0], current[0][0], current[1][0]))
            got = shown(out)
            # The start of the baseline has no row of its own to compare
            # with when only one period has rows, so both must have some.
            both = {f for _, f in truth} == {"Yes", "No"}
            R.check(G, "regression, %s: each period counts what Query Store holds" % label,
                    not errs and both and got == truth,
                    "errors=%s rows=%s Query Store=%s" % (errs[:2], got, truth))
            totals = {r.get("from_regression_baseline_time_period"): r.get("count_executions_by_query_hash")
                      for r in source_rows(out, "runtime_stats")}
            want = {f: str(sum(c for (_, g), c in truth.items() if g == f))
                    for f in ("Yes", "No")}
            R.check(G, "regression, %s: the query hash totals split the same way" % label,
                    totals == want, "totals=%s want=%s" % (totals, want))

        # Its own statements, run from inside the database
        for sort in ("cpu", "duration", "recent"):
            sql = "SET NOCOUNT ON; EXECUTE dbo.sp_QuickieStore @sort_order = '%s';" % sort
            for _ in range(3):
                _sqlcmd(server, password, sql, database=WN_DB)
            _sqlcmd(server, password, "EXECUTE sys.sp_query_store_flush_db;",
                    database=WN_DB)
            out, err = _sqlcmd(server, password, sql, database=WN_DB)
            listed = {r.get("query_id") for r in source_rows(out, "runtime_stats")}
            truth_out, _ = _sqlcmd(server, password, WN_OWN_SQL, database=WN_DB)
            own = set(re.findall(r"WNOWN\|(\d+)", truth_out))
            R.check(G, "own statements are left out, sorted by %s" % sort,
                    not find_sql_errors(out + "\n" + err) and own and listed
                    and not (listed & own),
                    "own=%d listed=%d both=%d" % (len(own), len(listed), len(listed & own)))
        out, err = _sqlcmd(server, password,
                           "SET NOCOUNT ON; EXECUTE dbo.sp_QuickieStore @sort_order = 'recent', "
                           "@include_maintenance = 1;", database=WN_DB)
        listed = {r.get("query_id") for r in source_rows(out, "runtime_stats")}
        R.check(G, "@include_maintenance = 1 lists own statements",
                bool(listed & own), "listed=%d own=%d" % (len(listed), len(own)))

        # The two takeover modes leave their own statements out too
        for mode, extra in (("find_high_impact", ""),
                            ("find_parameter_sensitive", ", @execution_count = 1, @duration_ms = 0")):
            sql = "SET NOCOUNT ON; EXECUTE dbo.sp_QuickieStore @%s = 1, @top = 1000%s;" % (mode, extra)
            for _ in range(3):
                _sqlcmd(server, password, sql, database=WN_DB)
            _sqlcmd(server, password, "EXECUTE sys.sp_query_store_flush_db;",
                    database=WN_DB)
            out, err = _sqlcmd(server, password, sql, database=WN_DB, width=8000)
            truth_out, _ = _sqlcmd(server, password, WN_OWN_SQL, database=WN_DB)
            own = set(re.findall(r"WNOWN\|(\d+)", truth_out))
            # Query text spans lines, so a row is read from the line that
            # holds its query_hash, by the distance to query_id_list
            listed, gap = set(), None
            for line in out.splitlines():
                fields = line.split("\t")
                if "query_id_list" in fields and "query_hash" in fields:
                    gap = fields.index("query_id_list") - fields.index("query_hash")
                    continue
                at = [k for k, v in enumerate(fields)
                      if re.fullmatch(r"0x[0-9A-F]{16}", v)]
                if gap and at and at[0] + gap < len(fields):
                    listed |= set(re.findall(r"\d+", fields[at[0] + gap]))
            R.check(G, "@%s lists none of its own statements" % mode,
                    not find_sql_errors(out + "\n" + err) and own and listed
                    and not (listed & own),
                    "own=%d listed=%d both=%d" % (len(own), len(listed), len(listed & own)))
            R.check(G, "@%s still lists the workload" % mode,
                    bool(listed - own), "listed=%d output=%s" % (len(listed), out[:300]))

        # Every dynamic text of the procedure carries the mark
        _sqlcmd(server, password,
                "SET NOCOUNT ON; EXECUTE dbo.sp_QuickieStore @include_query_ids = '1', "
                "@include_plan_ids = '1';", database=WN_DB)
        _sqlcmd(server, password, "EXECUTE sys.sp_query_store_flush_db;",
                database=WN_DB)
        out, _ = _sqlcmd(server, password, WN_UNMARKED_SQL, database=WN_DB)
        unmarked = re.findall(r"WNBARE\|(.*)", out)
        R.check(G, "no dynamic text of the procedure is without the mark",
                "WNDONE" in out and not unmarked, "unmarked=%s" % unmarked[:5])
    finally:
        _sqlcmd(server, password, SF_DROP_SQL.format(db=WN_DB))


# System tables in plan parsing, the DOP diagnostic, maintenance queries in the
# two takeover modes, and the message for a procedure outside dbo
FT_DB = TEST_DB + "_ft"

FT_FIXTURE_SQL = """
SET NOCOUNT ON;
IF DB_ID(N'{db}') IS NOT NULL
BEGIN
    ALTER DATABASE {db} SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE {db};
END;
CREATE DATABASE {db};
ALTER DATABASE {db} SET QUERY_STORE = ON
    (OPERATION_MODE = READ_WRITE, DATA_FLUSH_INTERVAL_SECONDS = 60,
     INTERVAL_LENGTH_MINUTES = 60, QUERY_CAPTURE_MODE = ALL);
""".format(db=FT_DB)

FT_OBJECTS_SQL = """
SET NOCOUNT ON;
DECLARE @tries integer = 0;
WHILE @tries < 30
AND   NOT EXISTS (SELECT 1/0 FROM sys.database_query_store_options AS dqso
                  WHERE dqso.actual_state_desc = N'READ_WRITE')
BEGIN
    WAITFOR DELAY '00:00:01';
    SET @tries += 1;
END;
CREATE TABLE dbo.ft_t (id integer NOT NULL, b integer NOT NULL, v nvarchar(20) NOT NULL);
INSERT dbo.ft_t WITH (TABLOCK) (id, b, v)
SELECT TOP (300000) ROW_NUMBER() OVER (ORDER BY (SELECT NULL)),
    ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) % 100, N'v'
FROM sys.all_columns AS a CROSS JOIN sys.all_columns AS c;
CREATE TABLE dbo.ft_n (id integer NOT NULL, v nvarchar(20) NOT NULL INDEX v);
INSERT dbo.ft_n (id, v) SELECT TOP (5000) t.id, CONVERT(nvarchar(20), t.id) FROM dbo.ft_t AS t;
EXECUTE(N'CREATE SCHEMA ft_other;');
EXECUTE(N'CREATE PROCEDURE ft_other.ftaway AS BEGIN SET NOCOUNT ON; DECLARE @c bigint; SELECT @c = COUNT_BIG(*) FROM dbo.ft_n AS n; END;');
EXECUTE(N'CREATE PROCEDURE dbo.ft_mostly_serial AS BEGIN SET NOCOUNT ON; DECLARE @c bigint; SELECT @c = SUM(CONVERT(bigint, t.b)) FROM dbo.ft_t AS t JOIN dbo.ft_t AS u ON u.id = t.id WHERE t.b > 3 OPTION (QUERYTRACEON 8649); END;');
EXECUTE(N'CREATE PROCEDURE dbo.ft_parallel AS BEGIN SET NOCOUNT ON; DECLARE @c bigint; SELECT @c = SUM(CONVERT(bigint, CHECKSUM(t.v, t.id))) FROM dbo.ft_t AS t JOIN dbo.ft_t AS u ON u.id = t.id OPTION (QUERYTRACEON 8649); END;');
EXECUTE(N'CREATE PROCEDURE dbo.ft_sys_spool AS BEGIN SET NOCOUNT ON; DECLARE @c bigint; SELECT @c = COUNT_BIG(*) FROM sys.all_columns AS a LEFT JOIN sys.columns AS p ON p.max_length = a.column_id OPTION (MAXDOP 1, LOOP JOIN, FORCE ORDER); END;');
EXECUTE(N'CREATE PROCEDURE dbo.ft_user_spool AS BEGIN SET NOCOUNT ON; DECLARE @c bigint; SELECT @c = SUM(x.m) FROM (SELECT m = (SELECT MAX(t.b) FROM dbo.ft_t AS t WHERE t.id = n.id) FROM dbo.ft_n AS n WHERE n.id < 2000) AS x OPTION (MAXDOP 1, LOOP JOIN); END;');
EXECUTE(N'CREATE PROCEDURE dbo.ft_sys_convert AS BEGIN SET NOCOUNT ON; DECLARE @c bigint, @x sql_variant = N''x''; SELECT @c = COUNT_BIG(*) FROM sys.objects AS o WHERE o.name = @x; END;');
EXECUTE(N'CREATE PROCEDURE dbo.ft_user_convert AS BEGIN SET NOCOUNT ON; DECLARE @c bigint, @x sql_variant = N''5''; SELECT @c = COUNT_BIG(*) FROM dbo.ft_n AS o WHERE o.v = @x; END;');
EXECUTE(N'CREATE PROCEDURE dbo.ft_both_convert AS BEGIN SET NOCOUNT ON; DECLARE @c bigint, @x sql_variant = N''5''; SELECT @c = COUNT_BIG(*) FROM dbo.ft_n AS n CROSS JOIN sys.schemas AS s WHERE n.v = @x; END;');
EXECUTE(N'CREATE PROCEDURE dbo.ft_sys_merge AS BEGIN SET NOCOUNT ON; DECLARE @c bigint; SELECT @c = COUNT_BIG(*) FROM sys.all_objects AS o INNER MERGE JOIN sys.all_columns AS c ON c.max_length = o.schema_id OPTION (MAXDOP 1); END;');
SET QUOTED_IDENTIFIER ON;
CREATE TABLE dbo.ft_xml (id integer NOT NULL CONSTRAINT ft_xml_pk PRIMARY KEY, b integer NOT NULL INDEX ft_xml_b, x xml NULL, g geometry NULL);
CREATE PRIMARY XML INDEX ft_xml_1 ON dbo.ft_xml (x);
CREATE XML INDEX ft_xml_2 ON dbo.ft_xml (x) USING XML INDEX ft_xml_1 FOR PATH;
CREATE XML INDEX ft_xml_3 ON dbo.ft_xml (x) USING XML INDEX ft_xml_1 FOR VALUE;
CREATE SPATIAL INDEX ft_xml_4 ON dbo.ft_xml (g) WITH (BOUNDING_BOX = (0, 0, 10, 10));
EXECUTE(N'CREATE PROCEDURE dbo.ft_user_wide AS BEGIN SET NOCOUNT ON; INSERT dbo.ft_xml (id, b, x, g) SELECT n.id, 1, CONVERT(xml, N''<a b="1"/>''), geometry::Point(1, 1, 0) FROM dbo.ft_n AS n WHERE n.id < 5; END;');
EXECUTE(N'CREATE PROCEDURE dbo.ft_user_merge AS BEGIN SET NOCOUNT ON; DECLARE @c bigint; SELECT @c = COUNT_BIG(*) FROM dbo.ft_n AS o INNER MERGE JOIN sys.all_columns AS c ON c.max_length = o.id OPTION (MAXDOP 1); END;');
"""

# A trivial plan is never parallel, so both procedures join.
# ft_mostly_serial runs 100 times at DOP 1 and once in parallel, so its average
# is a little over 1. ft_parallel only runs in parallel. A batch keeps the MAXDOP
# setting it started with, so each change is a batch of its own.
FT_SERIAL_SQL = """
SET NOCOUNT ON;
DECLARE @i integer = 0;
WHILE @i < 100
BEGIN
    EXECUTE dbo.ft_mostly_serial;
    SET @i += 1;
END;
EXECUTE sys.sp_recompile N'dbo.ft_mostly_serial';
"""

# The statistics updates run StatMan queries on tables of two sizes, so their
# cost varies.
FT_WORKLOAD_SQL = """
SET NOCOUNT ON;
DECLARE @i integer = 0;
EXECUTE dbo.ft_mostly_serial;
WHILE @i < 10
BEGIN
    EXECUTE dbo.ft_parallel;
    SET @i += 1;
END;
CREATE STATISTICS ft_s ON dbo.ft_t (v, b, id) WITH FULLSCAN;
UPDATE STATISTICS dbo.ft_t ft_s WITH FULLSCAN;
EXECUTE dbo.ft_user_spool;
DELETE t FROM dbo.ft_t AS t WHERE t.id > 1000;
UPDATE STATISTICS dbo.ft_t ft_s WITH FULLSCAN;
UPDATE STATISTICS dbo.ft_t ft_s WITH FULLSCAN;
EXECUTE dbo.ft_sys_spool;
EXECUTE dbo.ft_sys_convert;
EXECUTE dbo.ft_user_convert;
EXECUTE dbo.ft_both_convert;
EXECUTE dbo.ft_sys_merge;
EXECUTE dbo.ft_user_merge;
EXECUTE dbo.ft_user_wide;
EXECUTE sys.sp_query_store_flush_db;
SELECT 'DOP|' + OBJECT_NAME(q.object_id) + '|' + CONVERT(varchar(20), MAX(r.max_dop))
FROM sys.query_store_query AS q
JOIN sys.query_store_plan AS p ON p.query_id = q.query_id
JOIN sys.query_store_runtime_stats AS r ON r.plan_id = p.plan_id
WHERE q.object_id IN (OBJECT_ID(N'dbo.ft_mostly_serial'), OBJECT_ID(N'dbo.ft_parallel'))
GROUP BY q.object_id;
"""

FT_PLAN_SQL = """
SET NOCOUNT ON;
SELECT TOP (1) 'PLAN|' + CONVERT(varchar(20), q.query_id) + '|' +
    CONVERT(varchar(1), CASE WHEN p.query_plan LIKE N'%PhysicalOp="Index Spool" LogicalOp="Eager Spool"%' THEN 1 ELSE 0 END) +
    CONVERT(varchar(1), CASE WHEN p.query_plan LIKE N'%ConvertIssue="Seek Plan"%' THEN 1 ELSE 0 END) +
    CONVERT(varchar(1), CASE WHEN p.query_plan LIKE N'%ManyToMany="1"%' THEN 1 ELSE 0 END) +
    CONVERT(varchar(1), CASE WHEN p.query_plan LIKE N'%xml_index_nodes_%' AND p.query_plan LIKE N'%extended_index_%' THEN 1 ELSE 0 END)
FROM sys.query_store_query AS q
JOIN sys.query_store_plan AS p ON p.query_id = q.query_id
WHERE q.object_id = OBJECT_ID(N'dbo.{proc}')
AND   p.query_plan LIKE N'%<RelOp%'
ORDER BY LEN(p.query_plan) DESC;
"""


def field_fix_tests(server, password, R):
    """Issue 1208."""
    G = "FieldFix"

    def qs(extra):
        out, combined = run_qs(server, password, extra, timeout=600, database_name=FT_DB)
        # The two takeover modes have no footer
        R.check(G, "runs: %s" % extra.strip(", "), (completed(out) or "@find_" in extra) and not find_sql_errors(combined),
                str(find_sql_errors(combined)[:2]))
        return combined

    try:
        for sql, db in ((FT_FIXTURE_SQL, "master"), (FT_OBJECTS_SQL, FT_DB),
                        ("ALTER DATABASE SCOPED CONFIGURATION SET MAXDOP = 1;", FT_DB),
                        (FT_SERIAL_SQL, FT_DB),
                        ("ALTER DATABASE SCOPED CONFIGURATION SET MAXDOP = 0;", FT_DB),
                        (FT_WORKLOAD_SQL, FT_DB)):
            out, err = _sqlcmd(server, password, sql, database=db, timeout=900)
            errs = find_sql_errors(out + "\n" + err)
            R.check(G, "fixture built", not errs, str(errs[:2]))
            if errs:
                return
        dops = dict(re.findall(r"DOP\|(\w+)\|(\d+)", out))

        # 1. Plan parsing. The first digit of the shape is an eager index spool,
        # the second a seek plan conversion, the third a many-to-many merge join,
        # the fourth writes to an XML and a spatial index of a user table.
        for proc, rule, position, expected in (
                ("ft_sys_spool", 1, 0, False),
                ("ft_user_spool", 1, 0, True),
                ("ft_sys_convert", 6, 1, False),
                ("ft_user_convert", 6, 1, True),
                ("ft_both_convert", 6, 1, True),
                ("ft_sys_merge", 13, 2, False),
                ("ft_user_merge", 13, 2, True),
                ("ft_user_wide", 16, 3, True)):
            out, _ = _sqlcmd(server, password, FT_PLAN_SQL.format(proc=proc), database=FT_DB)
            m = re.search(r"PLAN\|(\d+)\|(\d)(\d)(\d)(\d)", out)
            shape = m is not None and m.group(2 + position) == "1"
            if not shape and not expected:
                print("  [note] %s: no such shape in the plan of %s here, rule %d not checked"
                      % (G, proc, rule))
                continue
            R.check(G, "%s has the plan shape" % proc, shape, out.strip()[-200:])
            if not shape:
                continue
            out = qs(", @plan_parsing = 1, @include_query_ids = '%s'" % m.group(1))
            found = re.search(r"^%s\t%s\t\d+\t%d\t.*" % (FT_DB, m.group(1), rule), out, re.M)
            R.check(G, "rule %d %s for %s" % (rule, "fires" if expected else "does not fire", proc),
                    bool(found) == expected, found.group(0)[:300] if found else "no finding")

        # 2. The DOP diagnostic, and 3. maintenance queries in both modes
        on = qs(", @find_high_impact = 1, @include_maintenance = 1")
        off = qs(", @find_high_impact = 1")
        lines = off.splitlines()
        serial = [x for x in lines if "[ft_mostly_serial]" in x]
        parallel = [x for x in lines if "[ft_parallel]" in x]
        if int(dops.get("ft_mostly_serial", 0)) > 1 and int(dops.get("ft_parallel", 0)) > 1:
            R.check(G, "no parallel efficiency for 1 parallel run in 101",
                    len(serial) > 0 and "parallel efficiency" not in "".join(serial), str(serial)[:600])
            R.check(G, "parallel efficiency shows the average DOP",
                    re.search(r"parallel efficiency \(\d+\.\d%% @ avg DOP %s\.0\)" % dops["ft_parallel"],
                              "".join(parallel)) is not None,
                    str(parallel)[:600])
        else:
            print("  [note] %s: no parallel plans on this server (%s), DOP not checked" % (G, dops))
        R.check(G, "high impact keeps StatMan at @include_maintenance = 1", "SELECT StatMan(" in on, "")
        R.check(G, "high impact leaves out StatMan at 0", "SELECT StatMan(" not in off, "")
        on = qs(", @find_parameter_sensitive = 1, @top = 100, @include_maintenance = 1")
        off = qs(", @find_parameter_sensitive = 1, @top = 100")
        R.check(G, "parameter sensitive keeps StatMan at @include_maintenance = 1", "SELECT StatMan(" in on, "")
        R.check(G, "parameter sensitive leaves out StatMan at 0", "SELECT StatMan(" not in off, "")

        # 4. The message names the schema
        note = "only dbo was searched"
        for extra, schema, noted in ((", @procedure_name = 'ftaway'", "dbo", True),
                                     (", @procedure_name = 'ft_other.ftnope'", "ft_other", False),
                                     (", @procedure_name = 'dbo.ftaway'", "dbo", False),
                                     (", @procedure_name = 'ftnope', @procedure_schema = 'ft_other'",
                                      "ft_other", False)):
            _, combined = run_qs(server, password, extra, database_name=FT_DB)
            R.check(G, "the message names schema %s:%s" % (schema, extra[1:]),
                    "in schema %s does not appear to have any entries" % schema in combined
                    and (note in combined) == noted, combined.strip()[-400:])
    finally:
        _sqlcmd(server, password, """
IF DB_ID(N'{db}') IS NOT NULL
BEGIN
    ALTER DATABASE {db} SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE {db};
END;""".format(db=FT_DB))


# MadeUpRows: the procedure over tables that stand in for the Query Store views,
# so a test can set exact times, waits and executions (#1213, #1214).
MU_DB = "fix_dd_1213_rows"
MU_VIEWS = ("query_store_query_text", "query_store_query", "query_store_plan",
            "query_store_runtime_stats", "query_store_runtime_stats_interval",
            "query_store_wait_stats", "query_store_query_variant")

MU_CREATE_SQL = """
IF DB_ID(N'{db}') IS NOT NULL
BEGIN
    ALTER DATABASE {db} SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE {db};
END;
CREATE DATABASE {db};
ALTER DATABASE {db} SET QUERY_STORE = ON (OPERATION_MODE = READ_WRITE);
"""

# Each table has the columns of its view, all nullable. Numbers default to 0.
MU_TABLES_SQL = """
SET NOCOUNT ON;
DECLARE @s nvarchar(max) = N'';
SELECT @s += N'SELECT v.* INTO dbo.' + ao.name + N' FROM (SELECT x = 1) AS d LEFT JOIN sys.' + ao.name + N' AS v ON 1 = 0 WHERE 1 = 0;'
FROM sys.all_objects AS ao
WHERE ao.name IN ({views}) AND ao.schema_id = 4;
EXECUTE sys.sp_executesql @s;
SET @s = N'';
SELECT @s += N'ALTER TABLE dbo.' + t.name + N' ADD DEFAULT ' +
    CASE WHEN ty.name LIKE N'%char' THEN N'N''''' WHEN ty.name = N'datetimeoffset' THEN N'SYSDATETIMEOFFSET()' ELSE N'0' END +
    N' FOR ' + QUOTENAME(c.name) + N';'
FROM sys.tables AS t
JOIN sys.columns AS c ON c.object_id = t.object_id
JOIN sys.types AS ty ON ty.user_type_id = c.system_type_id
WHERE ty.name IN (N'bigint', N'int', N'smallint', N'tinyint', N'bit', N'float', N'decimal', N'nvarchar', N'datetimeoffset');
EXECUTE sys.sp_executesql @s;
CREATE TABLE dbo.local_times (plan_id bigint NOT NULL PRIMARY KEY, local_time datetime2(7) NOT NULL);
"""

# Work day rows: (query id, local time on a Wednesday)
MU_TIMES = (
    (1, "00:00:00.000"), (2, "05:59:59.997"), (3, "06:00:00.000"),
    (4, "08:59:59.997"), (5, "09:00:00.000"), (6, "16:59:59.997"),
    (7, "17:00:00.000"), (8, "17:00:00.400"), (9, "21:59:59.997"),
    (10, "22:00:00.000"), (11, "23:59:59.997"),
)
MU_WAITS_ID = 20

# Intervals that cross a window: (query id, day of the week from Monday = 0,
# local start, minutes)
MU_INTERVALS = (
    (31, 2, "08:00", 60), (32, 2, "16:00", 60), (33, 2, "16:30", 60),
    (34, 2, "00:00", 1440), (35, 5, "00:00", 1440), (36, 4, "19:00", 1440),
    (37, 4, "12:00", 1440), (38, 4, "23:30", 60), (39, 4, "23:45", 60),
    (40, 6, "23:45", 60),
)

# Shapes: query id -> (CPU ms, duration ms, page reads), each a list of runtime
# stats rows, each row a list of (executions, value). None: as the CPU.
MU_ONE_SLOW = 101
MU_BAD_HOUR = 102
MU_RARE = 103
MU_FOUR_SLOW = 104
MU_FLAT = 105
MU_NO_CPU = 106
MU_ONE_WAIT = 107
MU_SMALLER = 108
MU_CHEAP = 109
MU_EXPENSIVE = 110
MU_SHAPES = {
    MU_ONE_SLOW: ([[(39999, 0.05), (1, 1000)]], None, None),
    MU_BAD_HOUR: ([[(20000, 0.05)], [(600, 50)], [(20000, 0.05)]], None, None),
    MU_RARE: ([[(19, 1), (1, 500)]], None, None),
    MU_FOUR_SLOW: ([[(1196, 5), (1, 900), (1, 620), (1, 420), (1, 370)]], None, None),
    MU_SMALLER: ([[(9975, 5), (24, 1000), (1, 10000)]], None, None),
    # The average has a fraction of a microsecond that the maximum cannot have
    MU_FLAT: ([[(7000, 1234.5671)], [(7000, 1234.5671)], [(7000, 1234.5671)]], None, None),
    MU_NO_CPU: ([[(5000, 0)]], [[(5000, 200)]], None),
    MU_ONE_WAIT: ([[(40000, 0.05)]], [[(39999, 0.05), (1, 2000)]],
                  [[(39999, 1), (1, 10000)]]),
    # Averages of 0.1 ms and 91 ms, volatility of 22 and 1.4
    MU_CHEAP: ([[(19990, 0.05), (10, 100)]], None, None),
    MU_EXPENSIVE: ([[(500, 50), (50, 500)]], None, None),
}


def mu_stats(row, scale):
    """count, average, population stdev, minimum, maximum of (executions, value) pairs."""
    n = sum(c for c, _ in row)
    avg = sum(c * v * scale for c, v in row) / n
    var = sum(c * (v * scale - avg) ** 2 for c, v in row) / n
    values = [v * scale for _, v in row]
    return n, avg, math.sqrt(var), math.floor(min(values)), math.ceil(max(values))


def mu_hash(query_id):
    return "0x%016X" % (0x1213000000000000 + query_id)


def mu_rows_sql(has_waits):
    """Inserts for every made-up query."""
    sql = ["SET NOCOUNT ON;",
           "DECLARE @now datetimeoffset(7) = SYSDATETIMEOFFSET();",
           "DECLARE @t datetimeoffset(7) = SWITCHOFFSET(DATEADD(DAY, -2, @now), '+00:00');",
           # The last Wednesday that is at least 3 days ago
           "DECLARE @day datetime2(7) = CONVERT(date, DATEADD(DAY, -3 - (DATEDIFF(DAY, 2, GETDATE()) - 3) % 7, GETDATE()));"]
    interval = [0]

    def query(q):
        sql.append(
            "INSERT dbo.query_store_query_text (query_text_id, query_sql_text) VALUES (%d, N'SELECT made_up_%d = 1');"
            "INSERT dbo.query_store_query (query_id, query_text_id, query_hash, last_execution_time) VALUES (%d, %d, %s, @t);"
            "INSERT dbo.query_store_plan (plan_id, query_id, query_plan_hash, compatibility_level, query_plan, last_execution_time, count_compiles) "
            "VALUES (%d, %d, %s, 130, N'<ShowPlanXML xmlns=\"http://schemas.microsoft.com/sqlserver/2004/07/showplan\" />', @t, 1);"
            % (q, q, q, q, mu_hash(q), q, q, mu_hash(q)))

    def stats(q, cpu, duration, reads, when="@t"):
        interval[0] += 1
        i = interval[0]
        c, d = mu_stats(cpu, 1000.0), mu_stats(duration, 1000.0)
        r = mu_stats(reads, 1)
        sql.append(
            "INSERT dbo.query_store_runtime_stats_interval (runtime_stats_interval_id, start_time, end_time) "
            "VALUES (%d, DATEADD(MINUTE, -30, %s), DATEADD(MINUTE, 30, %s));" % (i, when, when))
        sql.append(
            "INSERT dbo.query_store_runtime_stats (runtime_stats_id, plan_id, runtime_stats_interval_id, execution_type, execution_type_desc, "
            "first_execution_time, last_execution_time, count_executions, "
            "avg_cpu_time, stdev_cpu_time, min_cpu_time, max_cpu_time, last_cpu_time, "
            "avg_duration, stdev_duration, min_duration, max_duration, last_duration, "
            "avg_physical_io_reads, stdev_physical_io_reads, min_physical_io_reads, max_physical_io_reads, "
            "avg_rowcount, min_rowcount, max_rowcount) "
            "VALUES (%d, %d, %d, 0, N'Regular', DATEADD(MINUTE, -20, %s), %s, %d, "
            "%r, %r, %d, %d, %d, %r, %r, %d, %d, %d, %r, %r, %d, %d, 1, 1, 1);"
            % ((i, q, i, when, when, c[0]) + c[1:] + (c[4],) + d[1:] + (d[4],) + r[1:]))
        return i

    for q, clock in MU_TIMES:
        query(q)
        stats(q, [(10, 1)], [(10, 1)], [(10, 0)])
        sql.append("INSERT dbo.local_times (plan_id, local_time) VALUES (%d, DATEADD(MILLISECOND, "
                   "DATEDIFF(MILLISECOND, 0, CONVERT(time(3), '%s')), @day));" % (q, clock))

    query(MU_WAITS_ID)
    wait = ("INSERT dbo.query_store_wait_stats (wait_stats_id, plan_id, runtime_stats_interval_id, wait_category, wait_category_desc, "
            "execution_type, execution_type_desc, total_query_wait_time_ms, avg_query_wait_time_ms, last_query_wait_time_ms, "
            "min_query_wait_time_ms, max_query_wait_time_ms) VALUES (%d, %d, %d, %d, N'%s', 0, N'Regular', %d, %r, 0, 0, %d);")
    for total, when in ((700, "@t"), (763, "DATEADD(HOUR, -1, @t)"),
                        # Outside the time period
                        (50000, "DATEADD(DAY, -60, @t)")):
        i = stats(MU_WAITS_ID, [(1000, 2)], [(1000, 3)], [(1000, 0)], when)
        if has_waits:
            sql.append(wait % (i, MU_WAITS_ID, i, 1, "CPU", total, total / 1000.0, 3))
            if total == 700:
                sql.append(wait % (100 + i, MU_WAITS_ID, i, 5, "Buffer Latch", 5, 5.0, 5))

    for q, (cpu, duration, reads) in MU_SHAPES.items():
        query(q)
        for k, row in enumerate(cpu):
            n = sum(c for c, _ in row)
            stats(q, row, (duration or cpu)[k], reads[k] if reads else [(n, 0)],
                  "DATEADD(HOUR, -%d, @t)" % k)
    return "\n".join(sql)


def azure_copy(source):
    """The procedure, picking its databases as on Azure SQL Database."""
    start = source.index("Azure SQL Database cannot read another database by")
    end = source.index("Get the server's time zone name")
    part = source[start:end]
    assert part.count("SERVERPROPERTY('EngineEdition')") == 2
    return source[:start] + part.replace("SERVERPROPERTY('EngineEdition')", "N'5'") + source[end:]


def mu_install(server, password, name, known_time_zone, change=None, database=None, stand_ins=True):
    """Install the procedure from its file as dbo.<name>, reading the stand-in
    tables. Without a known time zone it takes the branch for older versions."""
    path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..",
                        "sp_QuickieStore.sql")
    with open(path, encoding="utf-8-sig") as f:
        source = f.read()
    if stand_ins:
        source = re.sub(r"\.sys\.(%s)\b" % "|".join(MU_VIEWS), r".dbo.\1", source)
    source = source.replace("dbo.sp_QuickieStore", "dbo." + name)
    if change:
        source = change(source)
    if not known_time_zone:
        assert source.count("CURRENT_TIMEZONE_ID() /*") == 1
        source = source.replace("CURRENT_TIMEZONE_ID() /*", "CONVERT(sysname, NULL) /*")
        assert source.count("N''TimeZoneKeyName''") == 1
        source = source.replace("N''TimeZoneKeyName''", "N''NoSuchValue''")
    handle, copy = tempfile.mkstemp(suffix=".sql")
    try:
        with os.fdopen(handle, "w", encoding="utf-16") as f:
            f.write(source)
        r = subprocess.run(_sqlcmd_prefix() + ["-S", server, "-U", "sa", "-P", password,
                                               "-d", database or MU_DB, "-i", copy],
                           capture_output=True, timeout=300)
    finally:
        os.remove(copy)
    text = (r.stdout + r.stderr).decode("utf-8", errors="replace")
    return re.findall(r"Msg \d+, Level 1[1-9][^\n]*", text)


def mu_run(server, password, extra, name="mu_unknown", fmt=0):
    """(rows of each result set as dicts, errors)."""
    out, err = _sqlcmd(server, password,
                       "SET NOCOUNT ON; EXECUTE dbo.%s @database_name = '%s', @format_output = %d%s;"
                       % (name, MU_DB, fmt, extra), database=MU_DB)
    text = out + "\n" + err
    errs = find_sql_errors(text)
    if "@find_parameter_sensitive" not in extra and not completed(out):
        errs.append("no footer: " + text[:200])
    return [dict(zip(h, r)) for h, rows in result_sets(out) for r in rows], errs


# A time zone with the server's UTC offset now and another offset on a date, that
# date read with the zone and with today's offset, and a zone with another offset
# now. A server in UTC has one all year: UK time in winter, the Azores in summer.
TZ_PICK_SQL = """
SET NOCOUNT ON;
DECLARE @now integer = DATEPART(TZOFFSET, SYSDATETIMEOFFSET());
SELECT TOP (1)
    'TZ!' + tzi.name + '!' + CONVERT(varchar(19), d.d, 120) + '!' +
    CONVERT(varchar(19), CONVERT(datetime2(0), d.d AT TIME ZONE tzi.name AT TIME ZONE 'UTC'), 120) + '!' +
    CONVERT(varchar(19), DATEADD(MINUTE, -@now, d.d), 120) + '!' +
    (SELECT MIN(o.name) FROM sys.time_zone_info AS o WHERE o.current_utc_offset <> tzi.current_utc_offset) + '!'
FROM sys.time_zone_info AS tzi
CROSS JOIN (VALUES (CONVERT(datetime2(0), '20250115 09:00')), (CONVERT(datetime2(0), '20250715 09:00'))) AS d (d)
WHERE tzi.current_utc_offset = DATENAME(TZOFFSET, SYSDATETIMEOFFSET())
AND   DATEPART(TZOFFSET, d.d AT TIME ZONE tzi.name) <> @now
ORDER BY tzi.name;
"""
TZ_MESSAGE = "The time zone of the server is not known"


def tz_patch(source, zone, off=False):
    """The procedure as it runs before SQL Server 2022, on any version, with zone
    as the time zone name in the registry (None: the registry has none). off is
    for daylight saving turned off in Windows."""
    at = source.index("CURRENT_TIMEZONE_ID() exists only")
    gate = source.index(">= 16", at)
    assert gate - at < 1500
    source = source[:gate] + ">= 99" + source[gate + 5:]
    assert source.count("N''TimeZoneKeyName''") == 1
    source = source.replace("N''TimeZoneKeyName''", "N''NoSuchValue''")
    source = source.replace("N''DynamicDaylightTimeDisabled''", "N''NoSuchValue''")
    marker = "    /*\n    The value can end with NCHAR(0)"
    assert source.count(marker) == 1
    if zone:
        source = source.replace(marker, "    SELECT @registry_time_zone = N'%s' + NCHAR(0) + N'x', @no_daylight_saving = %d;\n\n%s"
                                % (zone, off, marker))
    return source


def time_zone_tests(server, password, R):
    """Local dates before SQL Server 2022 (#1275)."""
    G = "TimeZone"
    db = "quickiestore_test_tz"
    path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "sp_QuickieStore.sql")
    with open(path, encoding="utf-8-sig") as f:
        source = f.read()
    try:
        out, err = _sqlcmd(server, password, MU_CREATE_SQL.format(db=db))
        errs = find_sql_errors(out + "\n" + err)
        out, err = _sqlcmd(server, password, TZ_PICK_SQL)
        pick = re.search(r"TZ!(.+?)!(.+?)!(.+?)!(.+?)!(.+?)!", out)
        R.check(G, "setup: a database and a time zone", not errs and bool(pick), str(errs[:2]) + out[:200])
        if errs or not pick:
            return
        zone, local, exact, today, wrong = pick.groups()
        for name, registry in (("tz_known", zone), ("tz_wrong", wrong), ("tz_none", None), ("tz_off", zone)):
            handle, copy = tempfile.mkstemp(suffix=".sql")
            try:
                with os.fdopen(handle, "w", encoding="utf-16") as f:
                    f.write(tz_patch(source, registry, name == "tz_off").replace("dbo.sp_QuickieStore", "dbo." + name))
                r = subprocess.run(_sqlcmd_prefix() + ["-S", server, "-U", "sa", "-P", password, "-d", db, "-i", copy],
                                   capture_output=True, timeout=300)
            finally:
                os.remove(copy)
            errs += re.findall(r"Msg \d+, Level 1[1-9][^\n]*", (r.stdout + r.stderr).decode("utf-8", errors="replace"))
        R.check(G, "setup: the copies are installed", not errs, str(errs[:2]))

        def run(name, extra):
            out, err = _sqlcmd(server, password, "SET XACT_ABORT ON; BEGIN TRANSACTION; EXECUTE dbo.%s @database_name = N'%s'%s; "
                               "SELECT 'XS!' + CONVERT(varchar(2), XACT_STATE()) + '!'; ROLLBACK;" % (name, db, extra), database=db)
            return out + "\n" + err

        same = ", @start_date = '%s', @end_date = '%s'" % (local, local)
        day = local[:10].replace("-", "")
        month = day[:6]
        baseline = (", @regression_baseline_start_date = '%s', @regression_baseline_end_date = '%s18'"
                    ", @start_date = '%s17', @end_date = '%s20'" % (local, month, month, month))
        for name, utc, said in (("tz_known", exact, 0), ("tz_wrong", today, 1), ("tz_none", today, 1), ("tz_off", today, 0)):
            text = run(name, same)
            R.check(G, "%s: a local date gets the right offset" % name,
                    "@start_date (%s UTC)" % utc in text, "wanted %s: %s" % (utc, text[:400]))
            R.check(G, "%s: %d messages about the time zone" % (name, said),
                    text.count(TZ_MESSAGE) == said, text[:400])
            R.check(G, "%s: the caller's transaction is not doomed" % name, "XS!1!" in text, text[-300:])
            text = run(name, baseline)
            R.check(G, "%s: a baseline date gets the same offset" % name,
                    "The baseline period (%s to" % utc in text and text.count(TZ_MESSAGE) == said,
                    "wanted %s: %s" % (utc, text[:400]))
        for label, extra in (("the default dates", ""),
                             ("dates with an offset", ", @start_date = '2025-01-15 09:00 +05:00', @end_date = '2025-07-15 09:00 +05:00'"),
                             ("dates after now", ", @start_date = '20900115', @end_date = '20900715'")):
            text = run("tz_none", extra)
            R.check(G, "no message with %s" % label, TZ_MESSAGE not in text and "XS!" in text, text[:400])
    finally:
        _sqlcmd(server, password, CLEANUP_SQL.replace(TEST_DB, db))


# 1278: queries that share a hash or a shape. Each row: query id, hash id,
# owner, days ago, execution type, executions, wait.
MU_OWNERS = 201    # the first module ran only before the time period
MU_SHARED = 211    # two modules ran it, the second one more often
MU_ABORTED = 221   # one plan has regular executions, the other one timed out
MU_NAME_ROWS = (
    (201, MU_OWNERS, "names_a", 60, 0, 900000, None),
    (202, MU_OWNERS, "names_b", 2, 0, 20000, None),
    (211, MU_SHARED, "names_a", 2, 0, 20000, None),
    (212, MU_SHARED, "names_c", 2, 0, 90000, None),
    (221, MU_ABORTED, None, 2, 0, 20000, (1, "CPU", 10)),
    (222, MU_ABORTED, None, 1, 3, 30000, (3, "Lock", 5000)),
)


def mu_name_rows_sql(has_waits):
    sql = ["SET NOCOUNT ON;"]
    for name in ("names_a", "names_b", "names_c"):
        sql.append("EXECUTE (N'CREATE PROCEDURE dbo.%s AS RETURN 0;');" % name)
    for q, h, owner, days, kind, n, wait in MU_NAME_ROWS:
        when = "DATEADD(DAY, -%d, SYSDATETIMEOFFSET())" % days
        sql.append(
            "INSERT dbo.query_store_query_text (query_text_id, query_sql_text, statement_sql_handle) VALUES (%(q)d, N'SELECT made_up_%(q)d = 1', 0x01%(q)04d); "
            "INSERT dbo.query_store_query (query_id, query_text_id, query_hash, object_id, last_execution_time, last_compile_batch_sql_handle) "
            "VALUES (%(q)d, %(q)d, %(hash)s, %(owner)s, %(when)s, 0x02%(h)04d); "
            "INSERT dbo.query_store_plan (plan_id, query_id, query_plan_hash, compatibility_level, query_plan, last_execution_time, count_compiles) "
            "VALUES (%(q)d, %(q)d, %(hash)s, 130, N'<plan_%(q)d />', %(when)s, 1); "
            "INSERT dbo.query_store_runtime_stats_interval (runtime_stats_interval_id, start_time, end_time) "
            "VALUES (%(i)d, DATEADD(MINUTE, -30, %(when)s), DATEADD(MINUTE, 30, %(when)s)); "
            "INSERT dbo.query_store_runtime_stats (runtime_stats_id, plan_id, runtime_stats_interval_id, execution_type, execution_type_desc, "
            "first_execution_time, last_execution_time, count_executions, avg_cpu_time, stdev_cpu_time, min_cpu_time, max_cpu_time, "
            "avg_duration, stdev_duration, min_duration, max_duration, avg_rowcount, min_rowcount, max_rowcount) "
            "VALUES (%(i)d, %(q)d, %(i)d, %(kind)d, N'%(desc)s', %(when)s, %(when)s, %(n)d, 90000, 400000, 50, 9000000, 90000, 400000, 50, 9000000, 1, 1, 1);"
            % {"q": q, "h": h, "i": q + 5000, "hash": mu_hash(h), "when": when, "kind": kind, "n": n,
               "desc": "Aborted" if kind else "Regular",
               "owner": "OBJECT_ID(N'dbo.%s')" % owner if owner else "0"})
        if wait and has_waits:
            sql.append(
                "INSERT dbo.query_store_wait_stats (wait_stats_id, plan_id, runtime_stats_interval_id, wait_category, wait_category_desc, "
                "execution_type, execution_type_desc, total_query_wait_time_ms) VALUES (%d, %d, %d, %d, N'%s', %d, N'x', %d);"
                % (q + 5000, q, q + 5000, wait[0], wait[1], kind, wait[2]))
    return "\n".join(sql)


def mu_name_checks(server, password, R, G, has_waits):
    """1278: the name and the text are of one query, waits of timed out plans, batch handles."""
    out, err = _sqlcmd(server, password, mu_name_rows_sql(has_waits), database=MU_DB)
    errs = re.findall(r"Msg \d+, Level 1[1-9][^\n]*\n?[^\n]*", out + "\n" + err)
    R.check(G, "rows with shared hashes are built", not errs, str(errs[:2]))
    for mode, notes in (("@find_high_impact", "diagnostics"), ("@find_parameter_sensitive", "signals")):
        rows, errs = mu_run(server, password, ", @top = 50, %s = 1" % mode)
        errs = [e for e in errs if not e.startswith("no footer")]
        found = {int(r["query_hash"], 16) & 0xFFFF: r for r in rows if "query_id_list" in r}
        for h, owner, text, others in ((MU_OWNERS, "[dbo].[names_b]", 202, False),
                                       (MU_SHARED, "[dbo].[names_c]", 212, True)):
            row = found.get(h, {})
            R.check(G, "%s: hash %d has the name and the text of the query that ran most" % (mode, h),
                    not errs and row.get("object_name") == owner and "made_up_%d " % text in row.get("query_sql_text", ""),
                    "errors=%s row=%s" % (errs[:1], str(row)[:500]))
            R.check(G, "%s: hash %d %s other modules" % (mode, h, "counts the" if others else "has no"),
                    re.findall(r"modules \((\d+)\)", row.get(notes, "")) == (["1"] if others else []), row.get(notes))
    row = found.get(MU_ABORTED, {})
    if has_waits:
        R.check(G, "the waits of a plan that only timed out are in top_waits",
                row.get("top_waits") == "Lock (5000 ms), CPU (10 ms)", row.get("top_waits"))
    R.check(G, "text, plan and ids are of the plan with a regular execution",
            "made_up_221 " in row.get("query_sql_text", "") and "plan_221" in row.get("query_plan", "")
            and row.get("plan_id_list") == "221" and row.get("query_id_list") == "221"
            and number(row.get("aborted_executions")) == 30000, str(row)[:600])
    ids = {q for q, _, _, days, _, _, _ in MU_NAME_ROWS if days < 7}
    for what, handle, expected in (("statement", "0x010211", {211}), ("batch", "0x020211", {211, 212})):
        for extra, want in ((", @include_sql_handles = '%s'" % handle, expected),
                            (", @query_text_search = 'made_up_2__ =', @ignore_sql_handles = '%s'" % handle, ids - expected)):
            rows, errs = mu_run(server, password, ", @top = 50" + extra)
            got = {int(r["query_id"]) for r in rows if r.get("source") == "runtime_stats"}
            R.check(G, "%s takes a %s handle" % (extra.split("@")[-1].split(" ")[0], what),
                    not errs and got == want, "errors=%s got=%s want=%s" % (errs[:1], got, want))


def made_up_rows_tests(server, password, R):
    G = "MadeUpRows"
    try:
        made_up_rows_checks(server, password, R, G)
    finally:
        _sqlcmd(server, password, CLEANUP_SQL.replace(TEST_DB, MU_DB))


def made_up_rows_checks(server, password, R, G):
    out, err = _sqlcmd(server, password, MU_CREATE_SQL.format(db=MU_DB))
    errs = find_sql_errors(out + "\n" + err)
    out, err = _sqlcmd(server, password, MU_TABLES_SQL.format(
        views=", ".join("N'%s'" % v for v in MU_VIEWS)), database=MU_DB)
    errs += find_sql_errors(out + "\n" + err)
    out, _ = _sqlcmd(server, password, "SET NOCOUNT ON; SELECT v = CONVERT(integer, "
                     "PARSENAME(CONVERT(sysname, SERVERPROPERTY('ProductVersion')), 4));")
    version = int(re.search(r"^\d+", out, re.M).group())
    # One batch per 20 statements: a command line has a length limit
    lines = mu_rows_sql(version >= 14).split("\n")
    head, body = "\n".join(lines[:4]), lines[4:]
    for k in range(0, len(body), 20):
        out, err = _sqlcmd(server, password, head + "\n" + "\n".join(body[k:k + 20]),
                           database=MU_DB)
        errs += re.findall(r"Msg \d+, Level 1[1-9][^\n]*\n?[^\n]*", out + "\n" + err)
    errs += mu_install(server, password, "mu_unknown", False)
    if version >= 16:
        errs += mu_install(server, password, "mu_known", True)
    R.check(G, "the tables and the procedure are built", not errs, str(errs[:2]))
    if errs:
        return

    # 1213: work hours are from the start up to, not including, the end
    ids = ", @top = 50, @include_query_ids = '%s'" % ",".join(str(q) for q, _ in MU_TIMES)
    every = {q for q, _ in MU_TIMES}
    clocks = dict(MU_TIMES)
    first_day = (datetime.date.today() - datetime.timedelta(days=14)).strftime("%Y%m%d")
    branches = [("mu_unknown", "DATEADD(MINUTE, DATEDIFF(MINUTE, SYSDATETIME(), SYSUTCDATETIME()), lt.local_time)")]
    if version >= 16:
        branches.append(("mu_known", "CONVERT(datetime2(7), lt.local_time AT TIME ZONE CURRENT_TIMEZONE_ID() AT TIME ZONE 'UTC')"))
    for name, utc in branches:
        out, err = _sqlcmd(server, password,
                           "UPDATE rs SET last_execution_time = TODATETIMEOFFSET(u.utc, 0), "
                           "first_execution_time = TODATETIMEOFFSET(DATEADD(SECOND, -1, u.utc), 0) "
                           "FROM dbo.query_store_runtime_stats AS rs JOIN dbo.local_times AS lt ON lt.plan_id = rs.plan_id "
                           "CROSS APPLY (SELECT utc = %s) AS u;" % utc, database=MU_DB)
        R.check(G, "%s: times are set" % name, not find_sql_errors(out + "\n" + err), (out + err)[:200])
        for label, start, end, expected in (
                ("09:00 to 17:00", "09:00", "17:00", {5, 6}),
                ("22:00 to 06:00", "22:00", "06:00", {10, 11, 1, 2}),
                ("17:00 to 00:00", "17:00", "00:00", {7, 8, 9, 10, 11}),
                ("equal hours", "09:00", "09:00", every)):
            rows, errs = mu_run(server, password, ids + ", @start_date = '%s', @workdays = 1, @work_start = '%s', @work_end = '%s'"
                                % (first_day, start, end), name)
            got = {int(r["query_id"]) for r in rows if r.get("source") == "runtime_stats"}
            R.check(G, "%s: @workdays with %s" % (name, label), not errs and got == expected,
                    "errors=%s extra=%s missing=%s" % (errs[:1], [clocks[q] for q in sorted(got - expected)],
                                                       [clocks[q] for q in sorted(expected - got)]))

    # 1277: an interval belongs to the window that holds most of its minutes
    monday = datetime.date.today() - datetime.timedelta(days=28 + datetime.date.today().weekday())
    starts = {q: datetime.datetime.combine(monday + datetime.timedelta(days=day),
                                           datetime.time.fromisoformat(clock))
              for q, day, clock, _ in MU_INTERVALS}
    for name, utc in branches:
        sql = ["SET NOCOUNT ON;"]
        for q, _, _, minutes in MU_INTERVALS:
            sql.append(
                "DELETE dbo.query_store_runtime_stats WHERE plan_id = %d; "
                "DELETE dbo.query_store_runtime_stats_interval WHERE runtime_stats_interval_id = %d; "
                "DELETE dbo.query_store_plan WHERE plan_id = %d; DELETE dbo.query_store_query WHERE query_id = %d; "
                "DELETE dbo.query_store_query_text WHERE query_text_id = %d;" % (q, 9000 + q, q, q, q))
            sql.append(
                "INSERT dbo.query_store_runtime_stats_interval (runtime_stats_interval_id, start_time, end_time) "
                "SELECT %d, TODATETIMEOFFSET(u.utc, 0), TODATETIMEOFFSET(DATEADD(MINUTE, %d, u.utc), 0) "
                "FROM (SELECT local_time = CONVERT(datetime2(7), '%s')) AS lt CROSS APPLY (SELECT utc = %s) AS u;"
                % (9000 + q, minutes, starts[q].isoformat(), utc))
            sql.append(
                "INSERT dbo.query_store_query_text (query_text_id, query_sql_text) VALUES (%d, N'SELECT made_up_%d = 1');"
                "INSERT dbo.query_store_query (query_id, query_text_id, query_hash, last_execution_time) VALUES (%d, %d, %s, SYSDATETIMEOFFSET());"
                "INSERT dbo.query_store_plan (plan_id, query_id, query_plan_hash, compatibility_level, query_plan, last_execution_time, count_compiles) "
                "VALUES (%d, %d, %s, 130, N'<ShowPlanXML xmlns=\"http://schemas.microsoft.com/sqlserver/2004/07/showplan\" />', SYSDATETIMEOFFSET(), 1);"
                % (q, q, q, q, mu_hash(q), q, q, mu_hash(q)))
            sql.append(
                "INSERT dbo.query_store_runtime_stats (runtime_stats_id, plan_id, runtime_stats_interval_id, execution_type, execution_type_desc, "
                "first_execution_time, last_execution_time, count_executions, avg_cpu_time, avg_duration) "
                "SELECT %d, %d, i.runtime_stats_interval_id, 0, N'Regular', i.start_time, i.start_time, 5000, 10000, 10000 "
                "FROM dbo.query_store_runtime_stats_interval AS i WHERE i.runtime_stats_interval_id = %d;"
                % (9000 + q, q, 9000 + q))
        errs = []
        for k in range(1, len(sql), 8):
            out, err = _sqlcmd(server, password, "\n".join(sql[:1] + sql[k:k + 8]), database=MU_DB)
            errs += re.findall(r"Msg \d+, Level 1[1-9][^\n]*\n?[^\n]*", out + "\n" + err)
        R.check(G, "%s: intervals are built" % name, not errs, str(errs[:2]))
        dates = ", @start_date = '%s', @end_date = '%s'" % (
            (monday - datetime.timedelta(days=1)).strftime("%Y%m%d"),
            (monday + datetime.timedelta(days=9)).strftime("%Y%m%d"))
        for start, end in (("08:15", "16:45"), ("08:30", "17:00"), ("09:00", "09:00"),
                           ("22:00", "08:40"), ("06:00", "00:00")):
            rows, errs = mu_run(server, password, ", @find_high_impact = 1, @top = 50, @work_start = '%s', @work_end = '%s'%s"
                                % (start, end, dates), name)
            got = {int(r["query_hash"], 16) & 0xFFFF: r["primary_window"].split(" ")[0]
                   for r in rows if "primary_window" in r}
            hours = [int(t[:2]) * 60 + int(t[3:]) for t in (start, end)]
            expected = {q: primary_window_of(starts[q], minutes, *hours)
                        for q, _, _, minutes in MU_INTERVALS}
            errs = [e for e in errs if "no footer" not in e]
            R.check(G, "%s: primary_window with work from %s to %s" % (name, start, end),
                    not errs and got == expected,
                    "errors=%s wrong=%s" % (errs[:1], {q: (got.get(q), w) for q, w in expected.items() if got.get(q) != w}))

    # 1214, part 1: top_waits ranks and shows totals
    if version >= 14:
        for fmt, expected in ((0, "CPU (1463 ms), Buffer Latch (5 ms)"),
                              (1, "CPU (1,463 ms), Buffer Latch (5 ms)")):
            rows, errs = mu_run(server, password, ", @include_query_ids = '%d'" % MU_WAITS_ID, fmt=fmt)
            got = [r.get("top_waits") for r in rows if r.get("source") == "runtime_stats"]
            R.check(G, "top_waits is the total, @format_output = %d" % fmt,
                    not errs and got == [expected], "errors=%s got=%s" % (errs[:1], got))

    # 1214, part 2: one slow execution among thousands
    def shapes(extra):
        rows, errs = mu_run(server, password, ", @find_parameter_sensitive = 1" + extra)
        found = [(int(r["query_hash"], 16) & 0xFFFF, r) for r in rows if "volatility_score" in r]
        return [q for q, _ in found], dict(found), errs

    order, by_id, errs = shapes(", @top = 50")
    R.check(G, "every shape is listed", not errs and set(order) == set(MU_SHAPES),
            "errors=%s order=%s" % (errs[:1], order))
    R.check(G, "one slow execution sorts after every other shape",
            order[-1:] == [MU_ONE_SLOW], "order=%s" % order)
    signals = {q: by_id.get(q, {}).get("signals", "") for q in MU_SHAPES}
    R.check(G, "one slow execution has its own signal",
            signals[MU_ONE_SLOW] == "one slow execution (cpu 9999+x)", signals[MU_ONE_SLOW])
    R.check(G, "its volatility does not change",
            abs((number(by_id.get(MU_ONE_SLOW, {}).get("cpu_volatility")) or 0) - 66.6644) < 0.01,
            by_id.get(MU_ONE_SLOW, {}).get("cpu_volatility"))
    for q, what in ((MU_BAD_HOUR, "a bad plan for one hour"),
                    (MU_RARE, "a rare value in 20 executions"),
                    (MU_FOUR_SLOW, "four slow runs in 1,200"),
                    (MU_SMALLER, "one very slow run and 24 at a tenth of it")):
        R.check(G, "%s stays parameter sensitive" % what,
                signals[q].startswith("parameter sensitive (cpu "), signals[q])
    R.check(G, "no variance and no CPU give no such label",
            all("one slow" not in signals[q] for q in (MU_FLAT, MU_NO_CPU, MU_ONE_WAIT)), str(signals))
    order, _, errs = shapes(", @top = %d" % (len(MU_SHAPES) - 1))
    R.check(G, "one slow execution makes room in @top",
            not errs and set(order) == set(MU_SHAPES) - {MU_ONE_SLOW}, "errors=%s order=%s" % (errs[:1], order))
    order, _, errs = shapes(", @top = 50, @sort_order = 'duration'")
    R.check(G, "@sort_order = 'duration' uses the duration",
            not errs and set(order[-2:]) == {MU_ONE_SLOW, MU_ONE_WAIT}, "errors=%s order=%s" % (errs[:1], order))
    order, _, errs = shapes(", @top = 50, @sort_order = 'physical reads'")
    R.check(G, "@sort_order = 'physical reads' uses the reads",
            not errs and order[-1:] == [MU_ONE_WAIT], "errors=%s order=%s" % (errs[:1], order))
    for metric in ("writes", "memory", "rows", "tempdb"):
        order, _, errs = shapes(", @top = 50, @sort_order = '%s'" % metric)
        R.check(G, "@sort_order = '%s' runs cleanly" % metric,
                not errs and len(order) == len(MU_SHAPES), "errors=%s order=%s" % (errs[:1], order))

    # 1253: the size of one execution counts. @top = 1 checks the pick, @top = 50 the order.
    pair = ", @include_query_hashes = '%s,%s'" % (mu_hash(MU_CHEAP), mu_hash(MU_EXPENSIVE))
    order, by_id, errs = shapes(pair + ", @top = 50")
    scores = [number(by_id.get(q, {}).get("volatility_score")) or 0 for q in (MU_CHEAP, MU_EXPENSIVE)]
    R.check(G, "an expensive shape comes before a cheap one that is more volatile",
            not errs and order == [MU_EXPENSIVE, MU_CHEAP] and scores[0] > 10 * scores[1] > 0,
            "errors=%s order=%s scores=%s" % (errs[:1], order, scores))
    order, _, errs = shapes(pair + ", @top = 1")
    R.check(G, "@top = 1 picks the expensive shape", not errs and order == [MU_EXPENSIVE],
            "errors=%s order=%s" % (errs[:1], order))

    # 1251: no NULL reaches an aggregate. One row of a shape becomes an aborted one.
    out, err = _sqlcmd(server, password,
                       "UPDATE TOP (1) dbo.query_store_runtime_stats SET execution_type = 3, execution_type_desc = N'Aborted' "
                       "WHERE plan_id = %d AND count_executions = 20000;" % MU_BAD_HOUR, database=MU_DB)
    errs = find_sql_errors(out + "\n" + err)
    warned = []
    for extra in ("@find_high_impact = 1", "@find_parameter_sensitive = 1",
                  "@include_query_ids = '1,2', @ignore_plan_ids = '3'"):
        out, err = _sqlcmd(server, password, "EXECUTE dbo.mu_unknown @database_name = '%s', %s;" % (MU_DB, extra),
                           database=MU_DB)
        errs += find_sql_errors(out + "\n" + err)
        if "Null value is eliminated" in out + err:
            warned.append(extra)
    R.check(G, "no warning about NULLs in an aggregate", not errs and not warned,
            "errors=%s warned=%s" % (errs[:1], warned))
    _, by_id, errs = shapes(", @top = 50")
    row = by_id.get(MU_BAD_HOUR, {})
    R.check(G, "aborted executions are counted, and not in the metrics",
            not errs and number(row.get("aborted_executions")) == 20000 and number(row.get("total_executions")) == 20600,
            "errors=%s row=%s" % (errs[:1], row))

    mu_name_checks(server, password, R, G, version >= 14)
    if version >= 14:
        mu_cutoff_checks(server, password, R, G)


# Regression mode with an interval that spans the cutoff: query id ->
# (executions before the cutoff, executions after it, the period of its waits).
# None: on that side, the query only ran in another interval, without waits.
MU_CUTOFF = {
    301: (90, 10, "Yes"),
    302: (10, 90, "No"),
    303: (50, 50, "No"),
    304: (50, None, "Yes"),
    305: (None, 50, "No"),
}
MU_CUTOFF_WAIT = 1000


def mu_cutoff_checks(server, password, R, G):
    """1278: the waits of an interval count in one period only."""
    # The row before the cutoff stands for the one on disk, the row after it
    # for the one in memory. They share the interval and one wait stats row.
    sql = ["SET NOCOUNT ON;",
           "INSERT dbo.query_store_runtime_stats_interval (runtime_stats_interval_id, start_time, end_time) "
           "VALUES (9000, '20200115 12:00:00 +00:00', '20200115 13:00:00 +00:00'), "
           "(9001, '20200115 11:00:00 +00:00', '20200115 12:00:00 +00:00'), "
           "(9002, '20200115 13:00:00 +00:00', '20200115 14:00:00 +00:00');"]
    for q, (before, after, _) in MU_CUTOFF.items():
        sql.append(
            "INSERT dbo.query_store_query_text (query_text_id, query_sql_text) VALUES (%d, N'SELECT made_up_%d = 1');"
            "INSERT dbo.query_store_query (query_id, query_text_id, query_hash) VALUES (%d, %d, %s);"
            "INSERT dbo.query_store_plan (plan_id, query_id, query_plan_hash, compatibility_level, count_compiles) "
            "VALUES (%d, %d, %s, 130, 1);" % (q, q, q, q, mu_hash(q), q, q, mu_hash(q)))
        for k, count, hour, other in ((0, before, "12:05", "11:05"), (1, after, "12:55", "13:05")):
            sql.append(
                "INSERT dbo.query_store_runtime_stats (runtime_stats_id, plan_id, runtime_stats_interval_id, "
                "execution_type_desc, first_execution_time, last_execution_time, count_executions, avg_duration) "
                "VALUES (%d, %d, %d, N'Regular', '20200115 %s +00:00', '20200115 %s +00:00', %d, 1000);"
                % (9000 + q * 2 + k, q, 9000 if count else 9001 + k, *((hour if count else other,) * 2), count or 5))
        sql.append(
            "INSERT dbo.query_store_wait_stats (wait_stats_id, plan_id, runtime_stats_interval_id, wait_category, "
            "wait_category_desc, execution_type_desc, total_query_wait_time_ms, avg_query_wait_time_ms, max_query_wait_time_ms) "
            "VALUES (%d, %d, 9000, 3, N'Lock', N'Regular', %d, 10, 20);" % (9000 + q, q, MU_CUTOFF_WAIT))
    out, err = _sqlcmd(server, password, "\n".join(sql), database=MU_DB)
    errs = re.findall(r"Msg \d+, Level 1[1-9][^\n]*\n?[^\n]*", out + "\n" + err)
    R.check(G, "cutoff rows are built", not errs, str(errs[:2]))

    period = "from_regression_baseline_time_period"
    dates = (", @regression_baseline_start_date = '20200115 11:00 +00:01', @regression_baseline_end_date = '%s'"
             ", @start_date = '%s', @end_date = '20200115 14:01 +00:01'" % (("20200115 12:31 +00:01",) * 2))
    ids = ", @top = 50, @expert_mode = 1, @include_query_ids = '%s'" % ",".join(str(q) for q in MU_CUTOFF)
    expected = {(q, p): MU_CUTOFF_WAIT for q, (_, _, p) in MU_CUTOFF.items()}
    for sort_order in ("total waits", "lock waits"):
        rows, errs = mu_run(server, password, dates + ids + ", @sort_order = '%s'" % sort_order)
        got = {}
        for r in rows:
            if r.get("source") == "runtime_stats":
                total = number(r.get("total_wait_time_from_sort_order_ms"))
                if total:
                    got[(int(r["query_id"]), r.get(period))] = total
        R.check(G, "%s: an interval that spans the cutoff counts in one period" % sort_order,
                not errs and got == expected, "errors=%s got=%s" % (errs[:1], got))
        # The wait result has the plan id, and the plan id is the query id here
        got = {(int(r["plan_id"]), r.get(period)): number(r.get("total_query_wait_time_ms"))
               for r in rows if r.get("source") == "query_store_wait_stats_by_query"}
        R.check(G, "%s: the wait results use the same period" % sort_order,
                not errs and got == expected, "errors=%s got=%s" % (errs[:1], got))


# FilterGrain: what one filter counts (#1277, items 5 to 8), over the made-up rows.
FG_HASHES = (401, 402, 403)          # @primary_window and the hash lists
FG_SPLIT, FG_FAILED, FG_EXACT = 411, 412, 413
FG_PARENT, FG_VARIANTS, FG_ALONE = 420, [421, 422], 423


def fg_query(q):
    return (
        "INSERT dbo.query_store_query_text (query_text_id, query_sql_text) VALUES (%d, N'SELECT made_up_%d = 1');"
        "INSERT dbo.query_store_query (query_id, query_text_id, query_hash, last_execution_time) VALUES (%d, %d, %s, @t);"
        "INSERT dbo.query_store_plan (plan_id, query_id, query_plan_hash, compatibility_level, query_plan, last_execution_time, count_compiles) "
        "VALUES (%d, %d, %s, 130, N'<ShowPlanXML xmlns=\"http://schemas.microsoft.com/sqlserver/2004/07/showplan\" />', @t, 1);"
        % (q, q, q, q, mu_hash(q), q, q, mu_hash(q)))


def fg_interval(i, start):
    return ("INSERT dbo.query_store_runtime_stats_interval (runtime_stats_interval_id, start_time, end_time) "
            "VALUES (%d, %s, DATEADD(MINUTE, 60, %s));" % (i, start, start))


def fg_stats(q, i, executions, ms, execution_type=0):
    """One runtime stats row, with the same average for CPU and duration."""
    us = ms * 1000
    return ("INSERT dbo.query_store_runtime_stats (plan_id, runtime_stats_interval_id, execution_type, execution_type_desc, "
            "first_execution_time, last_execution_time, count_executions, avg_cpu_time, min_cpu_time, max_cpu_time, "
            "avg_duration, min_duration, max_duration, avg_rowcount) "
            "SELECT %d, i.runtime_stats_interval_id, %d, N'%s', i.start_time, DATEADD(MINUTE, 5, i.start_time), %d, "
            "%d, %d, %d, %d, %d, %d, 1 FROM dbo.query_store_runtime_stats_interval AS i WHERE i.runtime_stats_interval_id = %d;"
            % ((q, execution_type, "Exception" if execution_type else "Regular", executions) + (us,) * 6 + (i,)))


def filter_grain_tests(server, password, R):
    G = "FilterGrain"
    try:
        filter_grain_checks(server, password, R, G)
    finally:
        _sqlcmd(server, password, CLEANUP_SQL.replace(TEST_DB, MU_DB))


def filter_grain_checks(server, password, R, G):
    def sql(text, database=MU_DB):
        out, err = _sqlcmd(server, password, text, database=database)
        return find_sql_errors(out + "\n" + err)

    def ids(rows, column, wanted):
        return {int(r[column], 16) & 0xFFFF for r in rows if wanted in r}

    out, _ = _sqlcmd(server, password, "SET NOCOUNT ON; SELECT v = CONVERT(integer, "
                     "PARSENAME(CONVERT(sysname, SERVERPROPERTY('ProductVersion')), 4));")
    version = int(re.search(r"^\d+", out, re.M).group())
    # @day: the last Wednesday that is at least 3 days ago, @utc: its 00:00 in UTC
    head = ("SET NOCOUNT ON; DECLARE @t datetimeoffset(7) = SWITCHOFFSET(DATEADD(DAY, -2, SYSDATETIMEOFFSET()), '+00:00');"
            "DECLARE @day datetime2(7) = CONVERT(date, DATEADD(DAY, -3 - (DATEDIFF(DAY, 2, GETDATE()) - 3) % 7, GETDATE()));"
            "DECLARE @utc datetimeoffset(7) = TODATETIMEOFFSET(DATEADD(MINUTE, DATEDIFF(MINUTE, SYSDATETIME(), SYSUTCDATETIME()), @day), 0);")
    night, morning, other = FG_HASHES
    errs = sql(MU_CREATE_SQL.format(db=MU_DB), "master")
    errs += sql(MU_TABLES_SQL.format(views=", ".join("N'%s'" % v for v in MU_VIEWS)))
    errs += mu_install(server, password, "mu_unknown", False)
    # 60% of the CPU runs at 02:00, 30% at 11:00 and 10% at 12:00
    errs += sql(head + "".join(fg_query(q) for q in FG_HASHES)
                + "".join(fg_interval(i, "DATEADD(HOUR, %d, @utc)" % hour) for i, hour in ((1, 2), (2, 11), (3, 12)))
                + fg_stats(night, 1, 6000, 100) + fg_stats(morning, 2, 3000, 100) + fg_stats(other, 3, 1000, 100))
    R.check(G, "the tables and the procedure are built", not errs, str(errs[:2]))
    if errs:
        return

    # @primary_window filters before the @top picks
    first_day = (datetime.date.today() - datetime.timedelta(days=14)).strftime("%Y%m%d")
    period = ", @start_date = '%s'" % first_day
    for label, extra, expected in (
            ("none", "", {night}),
            ("business", ", @primary_window = 'business'", {morning}),
            ("off-hours", ", @primary_window = 'off-hours'", {night}),
            ("weekend", ", @primary_window = 'weekend'", set()),
            ("business, first one ignored", ", @primary_window = 'business', @ignore_query_hashes = '%s'" % mu_hash(morning), {other})):
        rows, errs = mu_run(server, password, period + ", @find_high_impact = 1, @top = 1" + extra)
        errs = [e for e in errs if not e.startswith("no footer")]
        got = ids(rows, "query_hash", "impact_score")
        summary = [r for r in rows if "workload_profile" in r]
        R.check(G, "@top = 1 with window %s" % label,
                not errs and got == expected and len(summary) == 1
                and int(summary[0]["surfaced_query_hashes"]) == len(expected),
                "errors=%s got=%s summary=%s" % (errs[:1], got, summary))
        if label == "business":
            shares = [r["cpu_share"] for r in rows if "impact_score" in r]
            R.check(G, "a share is still of the whole workload", shares == ["30.0"], str(shares))

    # The include lists of parameter sensitive mode add up, and the ignore lists win
    either = ", @include_query_hashes = '%s', @include_plan_hashes = '%s'" % (mu_hash(night), mu_hash(morning))
    for label, extra, expected in (
            ("no list", "", set(FG_HASHES)),
            ("a query hash", ", @include_query_hashes = '%s'" % mu_hash(night), {night}),
            ("a plan hash", ", @include_plan_hashes = '%s'" % mu_hash(morning), {morning}),
            ("a query hash and another plan hash", either, {night, morning}),
            ("both, and an ignored query hash", either + ", @ignore_query_hashes = '%s'" % mu_hash(night), {morning}),
            ("both, and an ignored plan hash", either + ", @ignore_plan_hashes = '%s'" % mu_hash(morning), {night})):
        rows, errs = mu_run(server, password, period + ", @find_parameter_sensitive = 1, @top = 50" + extra)
        got = ids(rows, "query_hash", "volatility_score")
        R.check(G, "parameter sensitive with %s" % label, not errs and got == expected,
                "errors=%s got=%s" % (errs[:1], got))

    # @duration_ms: one interval can have two rows for one plan and execution type
    errs = sql(head + "".join(fg_query(q) for q in [FG_SPLIT, FG_FAILED, FG_EXACT, FG_PARENT, FG_ALONE] + FG_VARIANTS)
               + fg_interval(4, "@t")
               + fg_stats(FG_SPLIT, 4, 99, 10) + fg_stats(FG_SPLIT, 4, 1, 1000)
               + fg_stats(FG_FAILED, 4, 99, 10) + fg_stats(FG_FAILED, 4, 1, 1000, 4)
               + fg_stats(FG_EXACT, 4, 7, 500)
               + "".join(fg_stats(q, 4, 6, 1) for q in FG_VARIANTS + [FG_ALONE]))
    if version >= 16:
        errs += sql("".join("INSERT dbo.query_store_query_variant (query_variant_query_id, parent_query_id, dispatcher_plan_id) "
                            "VALUES (%d, %d, %d);" % (q, FG_PARENT, FG_PARENT) for q in FG_VARIANTS))
    R.check(G, "the rows for @duration_ms and @execution_count are added", not errs, str(errs[:2]))

    def plans(extra):
        rows, errs = mu_run(server, password, ", @top = 50" + extra)
        return {int(r["plan_id"]) for r in rows if r.get("source") == "runtime_stats"}, errs

    three = ", @include_query_ids = '%d,%d,%d'" % (FG_SPLIT, FG_FAILED, FG_EXACT)
    for ms, expected in ((19, {FG_SPLIT, FG_FAILED, FG_EXACT}), (20, {FG_FAILED, FG_EXACT}),
                         (500, {FG_FAILED, FG_EXACT}), (501, {FG_FAILED}), (1001, set())):
        got, errs = plans(three + ", @duration_ms = %d" % ms)
        R.check(G, "@duration_ms = %d tests the average of the interval" % ms,
                not errs and got == expected, "errors=%s got=%s" % (errs[:1], got))

    # @execution_count: the variants of one parent count together
    if version >= 16:
        family = ", @include_query_ids = '%d,%d'" % (FG_PARENT, FG_ALONE)
        for extra, count, expected in (
                (family, 6, set(FG_VARIANTS) | {FG_ALONE}), (family, 12, set(FG_VARIANTS)), (family, 13, set()),
                (", @include_query_ids = '%d'" % FG_VARIANTS[0], 12, {FG_VARIANTS[0]}),
                ("", 12, set(FG_VARIANTS))):
            got, errs = plans(extra + ", @execution_count = %d" % count)
            got &= set(FG_VARIANTS) | {FG_ALONE, FG_PARENT}
            R.check(G, "@execution_count = %d%s adds up the variants of a parent" % (count, extra),
                    not errs and got == expected, "errors=%s got=%s" % (errs[:1], got))


# Every group, in run order: (function, CI part, needs build_fixture to pass).
# CI runs each part (--part k/PART_COUNT) on its own server, so balance the
# parts by the seconds in the [timing] lines, not by the number of groups.
# regression_window_setup runs first in the part that has
# regression_window_tests, so keep other groups ahead of it in that part.
PART_COUNT = 2
GROUPS = (
    (smoke_tests, 2, True),
    (sort_order_matrix, 2, True),
    (wait_fallback_matrix, 2, True),
    (mode_matrix, 2, True),
    (filter_matrix, 2, True),
    (plan_filter_tests, 2, True),
    (bidirectional_tests, 2, True),
    (case_sensitive_search_tests, 2, True),
    (hash_totals_tests, 2, True),
    (parameter_sensitive_tests, 2, True),
    (high_impact_tests, 2, True),
    (high_impact_fix_tests, 2, True),
    (regression_window_tests, 2, False),
    (log_table_owner_tests, 2, False),
    # The next groups create databases and run many procedure calls, so they
    # go after the regression window tests, which read plan cache data.
    (multi_database_tests, 2, True),
    (access_state_tests, 2, True),
    (id_list_tests, 2, True),
    (search_filter_tests, 2, True),
    (end_date_tests, 2, True),
    (regression_date_tests, 2, False),
    (last_values_tests, 2, False),
    (text_sort_expert_tests, 2, False),
    (misc_fix_tests, 2, False),
    (plan_parsing_tests, 1, False),
    (plan_rules_tests, 2, False),
    (field_fix_tests, 1, False),
    (plan_shapes_tests, 2, False),
    (setup_tests, 1, False),
    (special_modes_tests, 2, False),
    (waits_forcing_tests, 1, False),
    (made_up_rows_tests, 1, False),
    (time_zone_tests, 1, False),
    (unicode_name_tests, 1, False),
    (filter_grain_tests, 1, False),
    (window_tests, 2, False),
)
# Test functions that a group above calls.
SUBTESTS = ("md_logging_skip_tests", "md_azure_tests", "md_permission_tests", "md_odd_name_tests", "md_skipped_last_tests",
            "regression_filter_tests", "pp_variant_hint_tests", "setup_parameter_tests")


def select_groups(part):
    """The groups to run: all of them, or those of one part ("k/n"). Exits if a
    *_tests or *_matrix function outside SUBTESTS is not in GROUPS exactly once,
    with a part that exists."""
    listed = [g[0].__name__ for g in GROUPS]
    wrong = [n for n in globals() if n.endswith(("_tests", "_matrix"))
             and n not in SUBTESTS and listed.count(n) != 1]
    wrong += [g[0].__name__ for g in GROUPS if g[1] not in range(1, PART_COUNT + 1)]
    if wrong:
        sys.exit("ERROR: each group must be in GROUPS once, in one part: %s"
                 % ", ".join(wrong))
    if part is None:
        return list(GROUPS)
    wanted = ["%d/%d" % (k, PART_COUNT) for k in range(1, PART_COUNT + 1)]
    if part not in wanted:
        sys.exit("ERROR: --part must be one of %s" % ", ".join(wanted))
    return [g for g in GROUPS if g[1] == wanted.index(part) + 1]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--server", default="SQL2022")
    ap.add_argument("--password", default="L!nt0044")
    ap.add_argument("--part", help="run one part of the groups, such as 1/2")
    ap.add_argument("--only", choices=["multidb", "plan_parsing", "setup",
                                      "special_modes",
                                      "waits_forcing", "made_up_rows"],
                    help="run one group by itself (multidb: the MultiDb group, "
                         "plan_parsing: the PlanParsing group, setup: the Setup group, "
                         "special_modes: the SpecialModes group, "
                         "waits_forcing: the WaitsForcing group, "
                         "made_up_rows: the MadeUpRows group)")
    args = ap.parse_args()
    if args.only and args.part:
        ap.error("--only and --part cannot be used together")
    groups = select_groups(args.part)

    print("Running sp_QuickieStore assertion tests against %s..." % args.server)
    print()

    out, _ = _sqlcmd(args.server, args.password,
                     "SET NOCOUNT ON; SELECT CASE WHEN OBJECT_ID(N'dbo.sp_QuickieStore', N'P') "
                     "IS NULL THEN 'MISSING' ELSE 'PRESENT' END;")
    if "PRESENT" not in out:
        print("ERROR: dbo.sp_QuickieStore is not installed in master on %s."
              % args.server)
        print("Install sp_QuickieStore.sql before running this harness.")
        sys.exit(1)

    R = Results()
    if args.only == "plan_parsing":
        plan_parsing_tests(args.server, args.password, R)
        for item in R.items:
            print("  [%s] %s: %s  (%s)" % ("PASS" if item["passed"] else "FAIL",
                                           item["group"], item["name"], item["detail"]))
        print("Total: %d passed, %d failed" % (R.passed, R.failed))
        sys.exit(1 if R.failed else 0)
    if args.only == "setup":
        try:
            setup_tests(args.server, args.password, R)
        finally:
            setup_cleanup(args.server, args.password)
        for item in R.items:
            print("  [%s] %s: %s  (%s)" % ("PASS" if item["passed"] else "FAIL",
                                           item["group"], item["name"], item["detail"]))
        print("Total: %d passed, %d failed" % (R.passed, R.failed))
        sys.exit(1 if R.failed else 0)
    if args.only == "special_modes":
        try:
            special_modes_tests(args.server, args.password, R)
        finally:
            sm_cleanup(args.server, args.password)
        for item in R.items:
            print("  [%s] %s: %s  (%s)" % ("PASS" if item["passed"] else "FAIL",
                                           item["group"], item["name"], item["detail"]))
        print("Total: %d passed, %d failed" % (R.passed, R.failed))
        sys.exit(1 if R.failed else 0)
    if args.only in ("waits_forcing", "made_up_rows"):
        group = waits_forcing_tests if args.only == "waits_forcing" else made_up_rows_tests
        group(args.server, args.password, R)
        for item in R.items:
            print("  [%s] %s: %s  (%s)" % ("PASS" if item["passed"] else "FAIL",
                                           item["group"], item["name"], item["detail"]))
        print("Total: %d passed, %d failed" % (R.passed, R.failed))
        sys.exit(1 if R.failed else 0)
    if args.only == "multidb":
        try:
            multi_database_tests(args.server, args.password, R)
        finally:
            md_permission_cleanup(args.server, args.password)
            for db in MD_DBS + (MD_LOCKED_DB, MD_DENIED_DB):
                _sqlcmd(args.server, args.password, CLEANUP_SQL.replace(TEST_DB, db))
            md_odd_cleanup(args.server, args.password)
        for item in R.items:
            print("  [%s] %s: %s  (%s)" % ("PASS" if item["passed"] else "FAIL",
                                           item["group"], item["name"], item["detail"]))
        print("Total: %d passed, %d failed" % (R.passed, R.failed))
        sys.exit(1 if R.failed else 0)
    try:
        # Slot A of the regression fixture runs first, so the other tests
        # put time between it and slot B.
        rm_state = None
        if any(g[0] is regression_window_tests for g in groups):
            rm_state = regression_window_setup(args.server, args.password, R)
        build_ok = build_fixture(args.server, args.password, R)
        for group, _, needs_fixture in groups:
            if group is regression_window_tests:
                if rm_state:
                    group(args.server, args.password, R, rm_state)
            elif build_ok or not needs_fixture:
                group(args.server, args.password, R)
    finally:
        setup_cleanup(args.server, args.password)
        sm_cleanup(args.server, args.password)
        out, err = _sqlcmd(args.server, args.password, CLEANUP_SQL + RM_CLEANUP_SQL + LV_CLEANUP_SQL + QM_CLEANUP_SQL)
        R.check("Fixture", "scratch databases dropped",
                not find_sql_errors(out + "\n" + err), "cleanup failed")

    for item in R.items:
        status = "PASS" if item["passed"] else "FAIL"
        detail = ("  (%s)" % item["detail"]) if item["detail"] and not item["passed"] else ""
        print("  [%s] %s: %s%s" % (status, item["group"], item["name"], detail))

    print()
    print("Results: %d passed, %d failed, %d total"
          % (R.passed, R.failed, R.passed + R.failed))

    if R.failed:
        print()
        print("FAILED TESTS:")
        for item in R.items:
            if not item["passed"]:
                print("  %s: %s  (%s)" % (item["group"], item["name"], item["detail"]))
        sys.exit(1)

    print("All tests passed!")


if __name__ == "__main__":
    main()
