"""
sp_QueryStoreCleanup assertion test harness
===========================================
sp_QueryStoreCleanup removes queries from Query Store. A bug here does not
return a wrong number on a screen: it removes the wrong queries, or refuses to
remove the right ones. So this harness builds Query Store scratch databases
with a known set of queries and asserts on what the procedure reports and
what it actually removes.

What it covers:
  - @help, and every parameter check (each bad value raises an error, and
    trimmed values are accepted).
  - Report mode counts on a duplicate fixture, for the default call, each
    @cleanup_targets value and each @dedupe_by value, plus the result set count.
  - Text search ignores case in a case-sensitive database (#882).
  - The procedure installed at every compat level the server supports runs
    the default call without Msg 8622, and Step 4 uses HASH JOIN (#867).
  - A forced plan is never removed, also when it is forced (or a hint is set,
    2022+) after the removal list was built, using a generated copy of the
    procedure that does that just before the first removal.
  - A report runs on a READ_ONLY Query Store and removes nothing. A readable
    secondary (actual_state 4) refuses a removal and allows a report, shown
    with a generated copy that reads the state as 4.
  - @cleanup_targets: an unknown item, or all / none with other items, errors.
  - @min_age_days keeps a query that ran recently and has no plan row.
  - A real removal removes exactly the listed query_ids and nothing else, in
    both @sort_direction orders.
  - A READ_ONLY Query Store: the error without @compact_tables, parameter
    checks with it (#886), and compaction. A NULL @compact_tables counts as 0.
  - @min_age_days keeps a query whose plans never finished a run (no
    last_execution_time) while it is newer than the cutoff.
  - A caller with no ALTER on the database gets one error, not one "not
    removed" line per query, when @report_only = 0.
  - Msg 12402 counts as skipped, not failed (#875), using a generated copy of
    the procedure that removes each query twice.
  - SQL Server 2022 and up: a parameter sensitive plan (PSP) parent and its
    variants. The variants of one parent are not duplicates of each other,
    but are when another query shares their hash. Report mode prints no
    NULL-aggregate warning (#883), and removal takes the variants before the
    parent with no Msg 12465. SQL Server 2025 optional parameter variants are
    checked the same way.
  - #1086: a full Query Store removes; read-only databases, secondaries and
    OPERATION_MODE = READ_ONLY are refused with the reason; compaction rights
    and transactions; the caller's SET options; the database line; the
    modules columns; variants and sp_recompile.

The procedure is installed from the repo file (or --proc-file) into master and
into the qsc_tools_* databases, since CI installs from the Install-All bundle,
which leaves sp_QueryStoreCleanup out. Every database the harness creates is
named qsc_* and is dropped at the end.

Usage:
    python run_tests.py [--server SQL2025] [--password L!nt0044]
                        [--proc-file path/to/sp_QueryStoreCleanup.sql]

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

HERE = os.path.dirname(os.path.abspath(__file__))
DEFAULT_PROC_FILE = os.path.normpath(
    os.path.join(HERE, "..", "sp_QueryStoreCleanup.sql"))

DUPES_DB = "qsc_dupes"          # duplicate fixture, Latin1_General_100_CS_AS
PSP_DB = "qsc_psp"              # PSP parent and variants, 2022+ only
READONLY_DB = "qsc_readonly"    # Query Store in READ_ONLY
AGE_DB = "qsc_age"              # a query that compiled and is still running
VIEWER_LOGIN = "qsc_viewer"     # VIEW DATABASE STATE only, no ALTER
NOQS_DB = "qsc_noqs"            # Query Store off
TOOLS_DB = "qsc_tools_%d"       # procedure installed at one compat level
TOOLS_140 = TOOLS_DB % 140      # also home to the remove-twice copy
MISSING_DB = "qsc_missing_db"   # never created
ALL_COMPAT_LEVELS = range(100, 180, 10)
S_DB = "qsc_1086"               # states, rights, settings and report
S_FULL_DB = "qsc_1086_full"     # Query Store that filled up on its own
S_RO_DB = "qsc_1086_ro"         # read-only database
S_PSP_DB = "qsc_1086_psp"       # PSP variants of a procedure, 2022+ only
S_TR_DB = "qsc_1086_tr"         # procedure in a Turkish database
ALL_DBS = ([DUPES_DB, PSP_DB, READONLY_DB, NOQS_DB, AGE_DB,
            S_DB, S_FULL_DB, S_RO_DB, S_PSP_DB, S_TR_DB] +
           [TOOLS_DB % level for level in ALL_COMPAT_LEVELS])

PROC = "dbo.sp_QueryStoreCleanup"
TWICE_PROC = "dbo.sp_QueryStoreCleanup_twice"
PROTECT_PROC = "dbo.sp_QueryStoreCleanup_protect"
SECONDARY_PROC = "dbo.sp_QueryStoreCleanup_secondary"

# The duplicate fixture. Each group has one substring that identifies it in
# query_sql_text, and every statement carries a /* qsc_... */ comment so
# queries from anything else (a monitoring tool that runs in every database,
# for one) can be purged before the tests run.
#
#   S1, S2  system text (FROM sys.), 8 queries each, one query_hash and one
#           plan hash per group: duplicates by both.
#   X       system text, a single query: never a duplicate.
#   M       maintenance text ((@_msparam...), 4 queries: duplicates by both.
#   C1      custom marker, 4 queries: duplicates by both.
#   C1T     C1's statement with its own marker instead of the custom one,
#           1 query: same query_hash and plan hash as C1, never a text
#           target. With a text filter it must never be removed.
#   C2      custom marker, 2 queries with one query_hash but two plans
#           (a skewed literal): duplicates by query_hash only.
#   C3      custom marker, a single query.
#   U       no target text, 4 queries: duplicates, but never a text target.
#   T       its own marker, 2 queries, for the Msg 12402 test.
GROUP_KEYS = [
    ("S1", "sys.objects AS o"),
    ("S2", "sys.indexes AS i"),
    ("X", "sys.types AS t"),
    ("M", "@_msparam_0"),
    ("C1T", "qsc_hash_twin"),  # before C1: its text has C1's key too
    ("C1", "r.val, c = COUNT_BIG"),
    ("C2", "r.id, r.pad"),
    ("C3", "s = COUNT_BIG"),
    ("U", "o.val, c = COUNT_BIG"),
    ("T", "qsc_twice_marker"),
]
GROUP_SIZES = {"S1": 8, "S2": 8, "X": 1, "M": 4, "C1": 4, "C1T": 1,
               "C2": 2, "C3": 1, "U": 4, "T": 2}

CUSTOM_FILTER = "%qsc_custom_marker%"
AGE_FILTER = "%qsc_age_running%"
TWICE_FILTER = "%qsc_twice_marker%"
PSP_FILTER = "%qsc_psp_rows%"
C3_FILTER = "%s = COUNT[_]BIG%"
U_FILTER = "%o.val, c = COUNT[_]BIG%"

SEPARATOR = re.compile(r"^-+(\t-+)*$")
FOUND_REMOVE = re.compile(r"Found (\d+) queries to remove")
REMOVED_LINE = re.compile(r"Query \d+ of \d+: query_id (\d+) removed")
FINISHED = re.compile(r"Finished: (\d+) of (\d+) removed \((\d+) skipped, "
                      r"(\d+) PSP parents waiting on variants, (\d+) failed\)")
NULL_WARNING = "Null value is eliminated by an aggregate"


def _sqlcmd_prefix():
    """The sqlcmd binary plus any connection args, overridable via environment
    so one harness runs both locally and in CI. Locally SQLCMD_BIN defaults to
    'sqlcmd' on PATH and SQLCMD_CONN_ARGS is empty; CI sets SQLCMD_BIN to the
    go-based sqlcmd and SQLCMD_CONN_ARGS to '-C -N disable' -- trust the
    container's self-signed cert and disable encryption, which the modern Go
    TLS stack needs to connect to the SQL Server 2017 container."""
    return [os.environ.get("SQLCMD_BIN", "sqlcmd")] + shlex.split(
        os.environ.get("SQLCMD_CONN_ARGS", ""))


def _run(cmd, timeout):
    r = subprocess.run(cmd, capture_output=True, timeout=timeout)
    return ((r.stdout or b"").decode("utf-8", errors="replace"),
            (r.stderr or b"").decode("utf-8", errors="replace"))


def _sqlcmd(server, password, sql, database="master", timeout=300):
    """Run a batch and return (stdout, stderr) decoded as UTF-8.
    Tab-delimited, trimmed, unwrapped, so result sets parse by line."""
    return _run(_sqlcmd_prefix() + [
        "-S", server, "-U", "sa", "-P", password,
        "-d", database,
        "-W",            # trim trailing spaces
        "-w", "65535",   # do not wrap wide rows
        "-y", "400",     # cap wide columns; fixture texts are shorter
        "-s", "\t",      # tab delimiter
        "-Q", sql,
    ], timeout)


def _sqlcmd_file(server, password, path, database):
    """Run a script file (it has GO separators) in a database."""
    return _run(_sqlcmd_prefix() + [
        "-S", server, "-U", "sa", "-P", password,
        "-d", database, "-i", path,
    ], 300)


def _esc(s):
    """Escape a T-SQL single-quoted literal."""
    return s.replace("'", "''")


def find_sql_errors(text):
    """Severity 16+ errors from either stream. go-sqlcmd reports SQL errors on
    stdout, so both have to be checked. Msg 4060/911 ("Cannot open database")
    are only Level 11 but mean the batch never ran, so catch those too."""
    if not text:
        return []
    return re.findall(r"Msg (?:\d+, Level (?:1[6-9]|2\d)|4060|911)[^\n]*", text)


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


def query(server, password, sql, database="master"):
    """Rows of the first result set of a batch, plus any errors."""
    out, err = _sqlcmd(server, password, "SET NOCOUNT ON; " + sql, database)
    sets = result_sets(out)
    return (sets[0][1] if sets else []), find_sql_errors(out + "\n" + err)


def run_qsc(server, password, database_name, extra="", proc=PROC,
            home="master"):
    """Run the procedure against one database, always naming it, and return
    (stdout, stdout + stderr for error scanning)."""
    sql = ("SET NOCOUNT ON; EXECUTE %s @database_name = N'%s'%s;"
           % (proc, _esc(database_name), extra))
    out, err = _sqlcmd(server, password, sql, database=home)
    return out, out + "\n" + err


def summary(stdout):
    """The report-mode summary row as a dict, or {} if there is none."""
    for header, rows in result_sets(stdout):
        if header and header[0] == "queries_to_remove" and rows:
            return dict(zip(header, rows[0]))
    return {}


def found_to_remove(stdout):
    m = FOUND_REMOVE.search(stdout)
    return int(m.group(1)) if m else None


def raised(text, needle):
    """True if the run raised a severity 16 error carrying this message."""
    return bool(find_sql_errors(text)) and needle in text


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
        self.items.append({"group": group, "name": name, "status":
                           "PASS" if condition else "FAIL", "detail": detail})

    def skip(self, group, name, detail):
        self._mark(group)
        self.items.append({"group": group, "name": name, "status": "SKIP",
                           "detail": detail})

    def count(self, status):
        return sum(1 for r in self.items if r["status"] == status)


# ---------------------------------------------------------------------------
# Fixture helpers
# ---------------------------------------------------------------------------

def drop_db_sql(db):
    return ("IF DB_ID(N'{db}') IS NOT NULL BEGIN "
            "ALTER DATABASE [{db}] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; "
            "DROP DATABASE [{db}]; END;").format(db=db)


def create_db(server, password, db, collate=None, compat=None):
    """Create a scratch database with Query Store off, so that setup never
    lands in it (SQL Server 2022 and up turn Query Store on for new
    databases). A compat level change is its own batch: the same batch would
    not see it."""
    sql = ("SET NOCOUNT ON; " + drop_db_sql(db) +
           " CREATE DATABASE [%s]%s;" % (db, " COLLATE " + collate if collate else "") +
           " ALTER DATABASE [%s] SET RECOVERY SIMPLE;" % db +
           " ALTER DATABASE [%s] SET QUERY_STORE = OFF;" % db +
           " ALTER DATABASE [%s] SET AUTO_CREATE_STATISTICS OFF;" % db +
           " ALTER DATABASE [%s] SET AUTO_UPDATE_STATISTICS OFF;" % db)
    out, err = _sqlcmd(server, password, sql)
    errors = find_sql_errors(out + "\n" + err)
    if compat and not errors:
        out, err = _sqlcmd(server, password,
                           "ALTER DATABASE [%s] SET COMPATIBILITY_LEVEL = %d;"
                           % (db, compat))
        errors = find_sql_errors(out + "\n" + err)
    return errors


def query_store_on(server, password, db, state="READ_WRITE", options=
                   "OPERATION_MODE = READ_WRITE, QUERY_CAPTURE_MODE = ALL, "
                   "INTERVAL_LENGTH_MINUTES = 1"):
    """Set Query Store options and wait (up to ~30 seconds) for
    actual_state_desc to reach the state asked for: it starts asynchronously."""
    sql = """
SET NOCOUNT ON;
ALTER DATABASE [{db}] SET QUERY_STORE = ON ({options});
DECLARE @i integer = 0;
WHILE @i < 60
AND NOT EXISTS
(
    SELECT 1/0
    FROM [{db}].sys.database_query_store_options AS dqso
    WHERE dqso.actual_state_desc = N'{state}'
)
BEGIN
    WAITFOR DELAY '00:00:00.500';
    SET @i += 1;
END;
SELECT actual_state_desc = dqso.actual_state_desc
FROM [{db}].sys.database_query_store_options AS dqso;
""".format(db=db, options=options, state=state)
    out, err = _sqlcmd(server, password, sql)
    sets = result_sets(out)
    actual = sets[0][1][0][0] if sets and sets[0][1] else "?"
    return actual == state, actual, find_sql_errors(out + "\n" + err)


def freeze_and_purge(server, password, db, keep_like):
    """Stop capturing new queries, then remove every captured query whose
    text does not match keep_like. Anything else that ran in the database
    while capture was on (another tool's collector, for one) would change
    the counts."""
    sql = """
SET NOCOUNT ON;
ALTER DATABASE [{db}] SET QUERY_STORE (QUERY_CAPTURE_MODE = NONE);
DECLARE
    @query_id bigint,
    @c CURSOR;
SET @c =
    CURSOR LOCAL FAST_FORWARD
    FOR
    SELECT
        qsq.query_id
    FROM [{db}].sys.query_store_query AS qsq
    JOIN [{db}].sys.query_store_query_text AS qsqt
      ON qsqt.query_text_id = qsq.query_text_id
    WHERE qsqt.query_sql_text NOT LIKE N'{keep}';
OPEN @c;
FETCH NEXT FROM @c INTO @query_id;
WHILE @@FETCH_STATUS = 0
BEGIN
    EXECUTE [{db}].sys.sp_query_store_remove_query
        @query_id = @query_id;
    FETCH NEXT FROM @c INTO @query_id;
END;
""".format(db=db, keep=_esc(keep_like))
    out, err = _sqlcmd(server, password, sql)
    return find_sql_errors(out + "\n" + err)


def fixture_queries(server, password, db=DUPES_DB):
    """{query_id: group} for every fixture query in the duplicate database."""
    rows, _ = query(server, password, """
SELECT
    qsq.query_id,
    query_sql_text = REPLACE(REPLACE(qsqt.query_sql_text, CHAR(9), N' '), CHAR(10), N' ')
FROM [{db}].sys.query_store_query AS qsq
JOIN [{db}].sys.query_store_query_text AS qsqt
  ON qsqt.query_text_id = qsq.query_text_id;""".format(db=db))
    groups = {}
    for row in rows:
        if len(row) < 2 or not row[0].isdigit():
            continue
        text = "\t".join(row[1:])
        for name, key in GROUP_KEYS:
            if key in text:
                groups[int(row[0])] = name
                break
        else:
            groups[int(row[0])] = "?"
    return groups


def query_ids(server, password, db):
    rows, _ = query(server, password,
                    "SELECT qsq.query_id FROM [%s].sys.query_store_query AS qsq;" % db)
    return {int(r[0]) for r in rows if r and r[0].isdigit()}


def dupes_workload():
    """One batch with every duplicate-fixture statement, literals spelled out
    so each is its own query. The joins and GROUP BYs keep simple
    parameterization from folding the literals away. Query Store only sees a
    query when it compiles, and it can report READ_WRITE a moment before it
    captures anything, so each attempt clears this database's plan cache
    first: a plan cached in that gap would otherwise never be captured."""
    s = ["SET NOCOUNT ON;", "ALTER DATABASE SCOPED CONFIGURATION CLEAR PROCEDURE_CACHE;"]
    for i in range(1, 9):
        s.append("SELECT /* qsc_fixture */ c = COUNT_BIG(*) FROM sys.objects AS o "
                 "JOIN sys.columns AS c ON c.object_id = o.object_id "
                 "WHERE o.object_id = %d;" % i)
        s.append("SELECT /* qsc_fixture */ n = COUNT_BIG(*) FROM sys.indexes AS i "
                 "JOIN sys.partitions AS p ON p.object_id = i.object_id "
                 "AND p.index_id = i.index_id WHERE i.index_id = %d;" % i)
    s.append("SELECT /* qsc_fixture */ t = COUNT_BIG(*) FROM sys.types AS t "
             "JOIN sys.schemas AS s ON s.schema_id = t.schema_id;")
    for i in range(1, 5):
        s.append("EXECUTE sys.sp_executesql N'SELECT /* qsc_fixture */ c = COUNT_BIG(*) "
                 "FROM dbo.qsc_rows AS r JOIN dbo.qsc_other AS o ON o.id = r.id "
                 "WHERE r.id = @_msparam_0 AND o.val > %d;', "
                 "N'@_msparam_0 integer', @_msparam_0 = 1;" % i)
    for i in range(9001, 9005):
        s.append("SELECT /* qsc_custom_marker */ r.val, c = COUNT_BIG(*) "
                 "FROM dbo.qsc_rows AS r JOIN dbo.qsc_other AS o ON o.val = r.val "
                 "WHERE r.id = %d GROUP BY r.val;" % i)
    s.append("SELECT /* qsc_hash_twin */ r.val, c = COUNT_BIG(*) "
             "FROM dbo.qsc_rows AS r JOIN dbo.qsc_other AS o ON o.val = r.val "
             "WHERE r.id = 9005 GROUP BY r.val;")
    for v in (1, 9999):
        s.append("SELECT /* qsc_custom_marker */ r.id, r.pad FROM dbo.qsc_rows AS r "
                 "JOIN dbo.qsc_other AS o ON o.id = r.id WHERE r.val = %d;" % v)
    s.append("SELECT /* qsc_custom_marker */ s = COUNT_BIG(*) FROM dbo.qsc_rows AS r "
             "JOIN dbo.qsc_other AS o ON o.id = r.id;")
    for i in (10, 20, 30, 40):
        s.append("SELECT /* qsc_fixture */ o.val, c = COUNT_BIG(*) FROM dbo.qsc_other AS o "
                 "WHERE o.id < %d GROUP BY o.val;" % i)
    for v in (9990, 9991):
        s.append("SELECT /* qsc_twice_marker */ c = COUNT_BIG(*) FROM dbo.qsc_other AS o "
                 "JOIN dbo.qsc_rows AS r ON r.id = o.id WHERE o.val = %d;" % v)
    s.append("EXECUTE sys.sp_query_store_flush_db;")
    return "\n".join(s)


DUPES_TABLES_SQL = """
SET NOCOUNT ON;
CREATE TABLE dbo.qsc_rows (id integer NOT NULL PRIMARY KEY CLUSTERED, val integer NOT NULL, pad char(100) NOT NULL);
INSERT dbo.qsc_rows WITH (TABLOCK) (id, val, pad)
SELECT x.n, CASE WHEN x.n <= 9000 THEN 1 ELSE x.n END, 'x'
FROM
(
    SELECT TOP (10000)
        n = CONVERT(integer, ROW_NUMBER() OVER (ORDER BY 1/0))
    FROM sys.all_columns AS ac1
    CROSS JOIN sys.all_columns AS ac2
) AS x;
CREATE INDEX ix_val ON dbo.qsc_rows (val);
CREATE TABLE dbo.qsc_other (id integer NOT NULL PRIMARY KEY CLUSTERED, val integer NOT NULL);
INSERT dbo.qsc_other WITH (TABLOCK) (id, val) SELECT r.id, r.val FROM dbo.qsc_rows AS r;
"""


def build_dupes(server, password, R):
    errors = create_db(server, password, DUPES_DB, collate="Latin1_General_100_CS_AS")
    if not errors:
        out, err = _sqlcmd(server, password, DUPES_TABLES_SQL, DUPES_DB)
        errors = find_sql_errors(out + "\n" + err)
    if errors:
        R.check("Fixture", "duplicate database built", False, errors[0])
        return False
    ok, state, errors = query_store_on(server, password, DUPES_DB)
    if not ok:
        R.check("Fixture", "duplicate database Query Store READ_WRITE", False,
                "actual_state_desc = %s %s" % (state, errors[:1]))
        return False
    # Capture can lag: run the workload, flush, look, and go again if short.
    # Re-running is harmless, since the same text is the same query.
    groups = {}
    for _ in range(5):
        out, err = _sqlcmd(server, password, dupes_workload(), DUPES_DB)
        errors = find_sql_errors(out + "\n" + err)
        if errors:
            R.check("Fixture", "duplicate workload ran", False, errors[0])
            return False
        groups = fixture_queries(server, password)
        if sum(1 for g in groups.values() if g != "?") >= sum(GROUP_SIZES.values()):
            break
        time.sleep(2)
    errors = freeze_and_purge(server, password, DUPES_DB, "%/* qsc[_]%")
    groups = fixture_queries(server, password)
    sizes = {g: sum(1 for v in groups.values() if v == g) for g in GROUP_SIZES}
    ok = sizes == GROUP_SIZES and "?" not in groups.values() and not errors
    R.check("Fixture", "duplicate fixture captured: %d queries in %d groups"
            % (sum(GROUP_SIZES.values()), len(GROUP_SIZES)), ok,
            "got %s, unknown %d, %s" % (sizes, sum(1 for v in groups.values() if v == "?"),
                                        errors[:1]))
    return ok


def build_readonly(server, password, R):
    errors = create_db(server, password, READONLY_DB)
    if not errors:
        ok, state, errors = query_store_on(server, password, READONLY_DB)
        if ok:
            out, err = _sqlcmd(server, password,
                               "SET NOCOUNT ON; SELECT /* qsc_ro */ c = COUNT_BIG(*) "
                               "FROM sys.objects AS o JOIN sys.columns AS c "
                               "ON c.object_id = o.object_id; "
                               "EXECUTE sys.sp_query_store_flush_db;", READONLY_DB)
            errors = find_sql_errors(out + "\n" + err)
            ok, state, errors2 = query_store_on(
                server, password, READONLY_DB, state="READ_ONLY",
                options="OPERATION_MODE = READ_ONLY")
            errors = errors or errors2 or ([] if ok else ["state " + state])
        else:
            errors = errors or ["state " + state]
    R.check("Fixture", "READ_ONLY Query Store database built", not errors,
            errors[0] if errors else "")
    return not errors


def build_noqs(server, password, R):
    errors = create_db(server, password, NOQS_DB)
    R.check("Fixture", "Query Store off database built", not errors,
            errors[0] if errors else "")
    return not errors


def install(server, password, database, text, R, label):
    """Write the procedure text to a temp file and run it in a database."""
    fd, path = tempfile.mkstemp(suffix=".sql", prefix="qsc_install_")
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as f:
            f.write(text)
        out, err = _sqlcmd_file(server, password, path, database)
    finally:
        os.remove(path)
    errors = find_sql_errors(out + "\n" + err)
    R.check("Install", label, not errors, errors[0] if errors else "")
    return not errors


def twice_copy(proc_text):
    """A copy of the procedure under another name whose removal calls
    sp_query_store_remove_query twice: the second call raises Msg 12402,
    the same thing that happens when another session removes the query
    between the existence check and the removal."""
    call = ("    EXECUTE ' + @database_name_quoted + N'.sys.sp_query_store_remove_query\n"
            "        @query_id = @query_id;\n")
    text = proc_text.replace("\r\n", "\n")
    if text.count(call) != 1:
        return None
    return text.replace(call, call + "\n" + call).replace(
        "sp_QueryStoreCleanup", "sp_QueryStoreCleanup_twice")


# ---------------------------------------------------------------------------
# Tests
# ---------------------------------------------------------------------------

def generated_copy(proc_text, name, old, new):
    """The procedure under another name with one piece of text replaced, or
    None if that text is not there exactly once."""
    text = proc_text.replace("\r\n", "\n")
    if text.count(old) != 1:
        return None
    text = text.replace(old, new)
    return text.replace(PROC, name)


def help_tests(server, password, R):
    out, _ = _sqlcmd(server, password,
                     "SET NOCOUNT ON; EXECUTE dbo.sp_QueryStoreCleanup @help = 1;")
    R.check("Help", "@help = 1 runs cleanly", not find_sql_errors(out))
    R.check("Help", "@help = 1 returns the introduction",
            "sp_QueryStoreCleanup!" in out and len(result_sets(out)) >= 2)


def parameter_tests(server, password, R):
    G = "Parameters"
    cases = [
        ("bad @cleanup_targets", ", @cleanup_targets = 'bogus'",
         "Unknown item in @cleanup_targets: 'bogus'"),
        ("unknown item beside a good one", ", @cleanup_targets = 'system, systems'",
         "Unknown item in @cleanup_targets: 'systems'"),
        ("'all' with another item",
         ", @cleanup_targets = 'all,custom', @custom_query_filter = N'x'",
         "item 'all' cannot be combined"),
        ("'none' with another item", ", @cleanup_targets = 'system,none'",
         "item 'none' cannot be combined"),
        ("empty @cleanup_targets", ", @cleanup_targets = ' , '",
         "No valid cleanup targets specified"),
        ("bad @dedupe_by", ", @dedupe_by = 'bogus'", "@dedupe_by must be"),
        ("@min_age_days = 0", ", @min_age_days = 0",
         "@min_age_days must be a positive integer"),
        ("@min_age_days = -1", ", @min_age_days = -1",
         "@min_age_days must be a positive integer"),
        ("bad @sort_direction", ", @sort_direction = 'sideways'",
         "@sort_direction must be ASC or DESC"),
        ("custom target with no filter", ", @cleanup_targets = 'custom'",
         "@custom_query_filter is required"),
        ("none + none would remove everything",
         ", @cleanup_targets = 'none', @dedupe_by = 'none'",
         "would remove every query in query store"),
    ]
    for name, extra, needle in cases:
        _, all_text = run_qsc(server, password, DUPES_DB, extra + ", @report_only = 1")
        R.check(G, name + " raises an error", raised(all_text, needle),
                "no '%s' error" % needle)

    _, all_text = run_qsc(server, password, MISSING_DB, ", @report_only = 1")
    R.check(G, "missing database raises an error",
            raised(all_text, "does not exist"), "no 'does not exist' error")

    _, all_text = run_qsc(server, password, NOQS_DB, ", @report_only = 1")
    R.check(G, "Query Store off raises an error",
            raised(all_text, "Query Store is not enabled"),
            "no 'not enabled' error")

    out, all_text = run_qsc(server, password, DUPES_DB,
                            ", @cleanup_targets = ' all ', @dedupe_by = ' all ', "
                            "@sort_direction = ' desc ', @report_only = 1")
    R.check(G, "trimmed ' all ' / ' desc ' are accepted",
            not find_sql_errors(all_text) and found_to_remove(out) == 20,
            "errors %s, found %s" % (find_sql_errors(all_text)[:1], found_to_remove(out)))

    for targets in (" system , maint ,", "all,"):
        out, all_text = run_qsc(server, password, DUPES_DB,
                                ", @cleanup_targets = '%s', @report_only = 1" % targets)
        R.check(G, "spaces and blank items are accepted: '%s'" % targets,
                not find_sql_errors(all_text) and found_to_remove(out) == 20,
                "errors %s, found %s" % (find_sql_errors(all_text)[:1], found_to_remove(out)))


def report_tests(server, password, R):
    G = "Report counts"
    # (name, extra parameters, expected queries_to_remove, found-message checks)
    cases = [
        ("default call", "", 20),
        ("@cleanup_targets = 'system'", ", @cleanup_targets = 'system'", 16),
        ("@cleanup_targets = 'maintenance'", ", @cleanup_targets = 'maintenance'", 4),
        ("@cleanup_targets = 'maint,system'", ", @cleanup_targets = 'maint,system'", 20),
        ("@cleanup_targets = 'custom'",
         ", @cleanup_targets = 'custom', @custom_query_filter = N'%s'" % CUSTOM_FILTER, 6),
        ("'all' with a custom filter adds it",
         ", @custom_query_filter = N'%s'" % CUSTOM_FILTER, 26),
        ("custom, @dedupe_by = 'all'",
         ", @cleanup_targets = 'custom', @custom_query_filter = N'%s', @dedupe_by = 'all'"
         % CUSTOM_FILTER, 6),
        ("custom, @dedupe_by = 'query_hash'",
         ", @cleanup_targets = 'custom', @custom_query_filter = N'%s', "
         "@dedupe_by = 'query_hash'" % CUSTOM_FILTER, 6),
        ("custom, @dedupe_by = 'plan_hash' (C2 has two plans)",
         ", @cleanup_targets = 'custom', @custom_query_filter = N'%s', "
         "@dedupe_by = 'plan_hash'" % CUSTOM_FILTER, 4),
        ("custom, @dedupe_by = 'none' (singletons too)",
         ", @cleanup_targets = 'custom', @custom_query_filter = N'%s', "
         "@dedupe_by = 'none'" % CUSTOM_FILTER, 7),
        ("system, @dedupe_by = 'none' (singletons too)",
         ", @cleanup_targets = 'system', @dedupe_by = 'none'", 17),
        ("@cleanup_targets = 'none', @dedupe_by = 'query_hash' (every duplicate)",
         ", @cleanup_targets = 'none', @dedupe_by = 'query_hash'", 33),
    ]
    for name, extra, expected in cases:
        out, all_text = run_qsc(server, password, DUPES_DB, extra + ", @report_only = 1")
        errors = find_sql_errors(all_text)
        s = summary(out)
        got = s.get("queries_to_remove")
        R.check(G, "%s -> %d queries" % (name, expected),
                not errors and got == str(expected) and found_to_remove(out) == expected,
                "errors %s, summary %s, found %s" % (errors[:1], got, found_to_remove(out)))

    # Which dedupe steps run, by their messages
    base = (", @cleanup_targets = 'custom', @custom_query_filter = N'%s', "
            "@report_only = 1" % CUSTOM_FILTER)
    out, _ = run_qsc(server, password, DUPES_DB, base + ", @dedupe_by = 'all'")
    R.check(G, "@dedupe_by = 'all' runs both dedupe steps",
            "Found 2 duplicate query hashes" in out and "Found 1 duplicate plan hashes" in out)
    out, _ = run_qsc(server, password, DUPES_DB, base + ", @dedupe_by = 'query_hash'")
    R.check(G, "@dedupe_by = 'query_hash' runs only the query_hash step",
            "Found 2 duplicate query hashes" in out and "duplicate plan hashes" not in out)
    out, _ = run_qsc(server, password, DUPES_DB, base + ", @dedupe_by = 'plan_hash'")
    R.check(G, "@dedupe_by = 'plan_hash' runs only the plan_hash step",
            "Found 1 duplicate plan hashes" in out and "duplicate query hashes" not in out)

    # With a text filter, removal stays inside it: C1T shares C1's hashes but
    # not the custom marker, so it is never listed. With no text filter,
    # every copy of a duplicated hash is listed, C1T included.
    groups = fixture_queries(server, password)
    for name, extra, expected_groups in (
            ("custom, @dedupe_by = 'all'",
             ", @cleanup_targets = 'custom', @custom_query_filter = N'%s', "
             "@dedupe_by = 'all'" % CUSTOM_FILTER, ("C1", "C2")),
            ("custom, @dedupe_by = 'plan_hash'",
             ", @cleanup_targets = 'custom', @custom_query_filter = N'%s', "
             "@dedupe_by = 'plan_hash'" % CUSTOM_FILTER, ("C1",)),
            ("@cleanup_targets = 'none', @dedupe_by = 'query_hash'",
             ", @cleanup_targets = 'none', @dedupe_by = 'query_hash'",
             ("S1", "S2", "M", "C1", "C1T", "C2", "U", "T"))):
        out, all_text = run_qsc(server, password, DUPES_DB,
                                extra + ", @report_only = 1, @debug = 1")
        listed = debug_list(out)
        expected = {q for q, g in groups.items() if g in expected_groups}
        R.check(G, "%s lists exactly %s" % (name, " + ".join(expected_groups)),
                not find_sql_errors(all_text) and listed == expected,
                "listed %d, expected %d, extra groups %s, missing groups %s"
                % (len(listed), len(expected),
                   sorted({groups.get(q, "?") for q in listed - expected}),
                   sorted({groups.get(q, "?") for q in expected - listed})))

    out, all_text = run_qsc(server, password, DUPES_DB, ", @report_only = 1")
    sets = result_sets(out)
    groups = [s for s in sets if s[0] and s[0][0] == "query_hash"]
    R.check(G, "report returns 2 result sets", len(sets) == 2, "got %d" % len(sets))
    R.check(G, "groups result set has one row per query_hash (8, 8, 4)",
            groups and sorted(int(r[1]) for r in groups[0][1]) == [4, 8, 8],
            "got %s" % ([r[1] for r in groups[0][1]] if groups else None))
    s = summary(out)
    R.check(G, "summary counts hashes, texts and plans",
            s.get("query_hashes") == "3" and s.get("query_texts") == "20"
            and s.get("plans") == "20" and s.get("plan_hashes") == "3",
            "got %s" % s)

    out, all_text = run_qsc(server, password, DUPES_DB,
                            ", @report_only = 1, @compact_tables = 1")
    sets = result_sets(out)
    R.check(G, "report with @compact_tables = 1 returns 3 result sets",
            len(sets) == 3 and not find_sql_errors(all_text), "got %d" % len(sets))
    R.check(G, "report with @compact_tables = 1 only lists what it would compact",
            "Would compact" in out and "Compacting finished" not in out)

    out, all_text = run_qsc(server, password, DUPES_DB, ", @min_age_days = 1, @report_only = 1")
    R.check(G, "@min_age_days = 1 keeps queries that ran today",
            not find_sql_errors(all_text) and "No queries to remove." in out
            and found_to_remove(out) == 0, "found %s" % found_to_remove(out))

    # A NULL @report_only must report, never remove. @compact_tables = 1
    # also covers the compaction branch, which must only list what it would
    # compact, not compact.
    before = query_ids(server, password, DUPES_DB)
    out, all_text = run_qsc(server, password, DUPES_DB,
                            ", @report_only = NULL, @compact_tables = 1")
    after = query_ids(server, password, DUPES_DB)
    R.check(G, "@report_only = NULL reports and removes nothing",
            not find_sql_errors(all_text) and after == before and bool(before)
            and not REMOVED_LINE.search(out) and summary(out).get("queries_to_remove") == "20",
            "errors %s, before %d, after %d, summary %s"
            % (find_sql_errors(all_text)[:1], len(before), len(after),
               summary(out).get("queries_to_remove")))
    R.check(G, "@report_only = NULL only lists what it would compact",
            "Would compact" in out and "Compacting finished" not in out)
    if after != before:
        # The procedure removed queries it should have kept, so the later
        # groups would run on a broken fixture. Build a fresh one.
        build_dupes(server, password, R)

    # A NULL @compact_tables counts as 0, not as a pass on the "would remove
    # every query" check.
    out, all_text = run_qsc(server, password, DUPES_DB,
                            ", @cleanup_targets = 'none', @dedupe_by = 'none', "
                            "@compact_tables = NULL, @report_only = 1")
    R.check(G, "@compact_tables = NULL still refuses none + none",
            raised(all_text, "would remove every query in query store"),
            "no 'would remove every query' error")


def case_tests(server, password, R):
    G = "Text case (#882)"
    for label, pattern in (("same case", CUSTOM_FILTER),
                           ("upper case", CUSTOM_FILTER.upper()),
                           ("mixed case", "%QSC_Custom_Marker%")):
        out, all_text = run_qsc(
            server, password, DUPES_DB,
            ", @cleanup_targets = 'custom', @custom_query_filter = N'%s', "
            "@report_only = 1" % pattern)
        R.check(G, "custom filter in %s matches in a CS_AS database" % label,
                not find_sql_errors(all_text) and found_to_remove(out) == 6,
                "found %s" % found_to_remove(out))


def debug_list(stdout):
    """The query_ids in the removal list that @debug = 1 returns."""
    for header, rows in result_sets(stdout):
        if header[:2] == ["query_id", "is_parent"]:
            return {int(r[0]) for r in rows}
    return set()


def step4_sql(stdout):
    """The Step 4 dynamic SQL printed by @debug = 1."""
    start = stdout.find("/* Step 4: Build removal list */")
    if start < 0:
        return ""
    ends = [e for e in (stdout.find("/* Step 4b", start), stdout.find("Found ", start))
            if e > 0]
    return stdout[start:min(ends) if ends else len(stdout)]


def compat_tests(server, password, R, major, proc_text):
    """Install the procedure at every compat level the server supports and
    run the default call from each. The dynamic SQL compiles in the
    procedure's own database, so that database's level is the one that
    counts. Step 4 used to put both dupe lists in one EXISTS, which fails
    with Msg 8622 under HASH JOIN below compat 150 (#867)."""
    G = "HASH JOIN at every compat level (#867)"
    for level in compat_levels(major):
        db = TOOLS_DB % level
        if level != 140:
            if create_db(server, password, db, compat=level):
                R.check(G, "compat %d: tools database created" % level, False,
                        "create failed")
                continue
            if not install(server, password, db, proc_text, R,
                           "into %s (compat %d)" % (db, level)):
                continue
        out, all_text = run_qsc(server, password, DUPES_DB,
                                ", @report_only = 1, @debug = 1", home=db)
        errors = find_sql_errors(all_text)
        R.check(G, "compat %d: default call raises no Msg 8622 or other error" % level,
                "Msg 8622" not in all_text and not errors, (errors or [""])[0])
        R.check(G, "compat %d: default call finds 20 queries" % level,
                found_to_remove(out) == 20, "found %s" % found_to_remove(out))
        sql = step4_sql(out)
        R.check(G, "compat %d: Step 4 uses HASH JOIN with both dupe lists" % level,
                "OPTION(RECOMPILE, HASH JOIN);" in sql
                and "#query_hash_dupes" in sql and "#plan_hash_dupes" in sql)


def compat_levels(major):
    """Compat levels the server supports: 100 up to its own (170 at most)."""
    return [level for level in ALL_COMPAT_LEVELS if level <= min(major, 17) * 10]


def forced_plan_and_removal_tests(server, password, R):
    G = "Removal"
    groups = fixture_queries(server, password)
    s1 = sorted(q for q, g in groups.items() if g == "S1")
    forced = s1[0]
    rows, errors = query(server, password, """
DECLARE @plan_id bigint =
(
    SELECT TOP (1) qsp.plan_id
    FROM [{db}].sys.query_store_plan AS qsp
    WHERE qsp.query_id = {q}
    ORDER BY qsp.plan_id
);
EXECUTE [{db}].sys.sp_query_store_force_plan
    @query_id = {q},
    @plan_id = @plan_id;
SELECT forced = COUNT_BIG(*)
FROM [{db}].sys.query_store_plan AS qsp
WHERE qsp.query_id = {q}
AND   qsp.is_forced_plan = 1;""".format(db=DUPES_DB, q=forced))
    R.check("Forced plan", "fixture: one S1 query has a forced plan",
            not errors and rows and rows[0][0] == "1", "%s %s" % (rows, errors[:1]))

    out, all_text = run_qsc(server, password, DUPES_DB, ", @report_only = 1, @debug = 1")
    listed = debug_list(out)
    expected = {q for q, g in groups.items() if g in ("S1", "S2", "M")} - {forced}
    R.check("Forced plan", "report leaves the forced query off the list (19 queries)",
            forced not in listed and found_to_remove(out) == 19,
            "found %s, forced listed: %s" % (found_to_remove(out), forced in listed))
    R.check(G, "debug list is the S1 + S2 + M queries, less the forced one",
            listed == expected, "listed %d, expected %d" % (len(listed), len(expected)))

    before = query_ids(server, password, DUPES_DB)
    out, all_text = run_qsc(server, password, DUPES_DB, "")
    after = query_ids(server, password, DUPES_DB)
    m = FINISHED.search(out)
    R.check(G, "default removal finishes 19 of 19, nothing skipped or failed",
            m is not None and m.groups() == ("19", "19", "0", "0", "0")
            and not find_sql_errors(all_text),
            m.group(0) if m else "no Finished line")
    R.check(G, "removed exactly the listed query_ids",
            before - after == listed, "removed %d, listed %d"
            % (len(before - after), len(listed)))
    R.check(G, "everything not listed is still there", after == before - listed)
    R.check("Forced plan", "the forced query survives a real removal", forced in after)
    ids = [int(x) for x in REMOVED_LINE.findall(out)]
    R.check(G, "@sort_direction = 'ASC' (default) removes in ascending order",
            ids == sorted(ids) and len(ids) == 19, "order %s" % ids[:5])

    before = after
    out, all_text = run_qsc(server, password, DUPES_DB,
                            ", @cleanup_targets = 'custom', @custom_query_filter = N'%s', "
                            "@sort_direction = 'DESC'" % CUSTOM_FILTER)
    after = query_ids(server, password, DUPES_DB)
    ids = [int(x) for x in REMOVED_LINE.findall(out)]
    custom = {q for q, g in groups.items() if g in ("C1", "C2")}
    R.check(G, "@sort_direction = 'DESC' removes in descending order",
            ids == sorted(ids, reverse=True) and len(ids) == 6
            and not find_sql_errors(all_text), "order %s" % ids)
    R.check(G, "DESC removed exactly the 6 custom duplicates",
            before - after == custom and after == before - custom,
            "removed %d" % len(before - after))


def state_tests(server, password, R, proc_text, tools_ok):
    """A report writes nothing, so a READ_ONLY Query Store allows it. A
    readable secondary needs an availability group, so a generated copy of
    the procedure reads actual_state as 4 instead."""
    G = "Query Store state"
    ok, state, errors = query_store_on(server, password, DUPES_DB, state="READ_ONLY",
                                       options="OPERATION_MODE = READ_ONLY")
    R.check(G, "fixture: duplicate database Query Store READ_ONLY", ok,
            "actual_state_desc = %s %s" % (state, errors[:1]))
    if ok:
        out, all_text = run_qsc(server, password, DUPES_DB, ", @report_only = 1")
        R.check(G, "a report runs on a READ_ONLY Query Store",
                not find_sql_errors(all_text) and found_to_remove(out) == 20
                and bool(summary(out)),
                "errors %s, found %s" % (find_sql_errors(all_text)[:1], found_to_remove(out)))
        R.check(G, "the READ_ONLY report says a removal would be refused",
                "a removal would be refused" in all_text)
        _, all_text = run_qsc(server, password, DUPES_DB, "")
        R.check(G, "a removal is still refused",
                raised(all_text, "READ_ONLY state"), "no READ_ONLY error")
    ok, state, errors = query_store_on(server, password, DUPES_DB,
                                       options="OPERATION_MODE = READ_WRITE")
    R.check(G, "fixture: duplicate database Query Store back to READ_WRITE", ok,
            "actual_state_desc = %s %s" % (state, errors[:1]))

    if not tools_ok:
        return
    text = generated_copy(proc_text, SECONDARY_PROC,
                          "    IF @actual_state IS NULL\n",
                          "    SELECT @actual_state = 4;\n\n    IF @actual_state IS NULL\n")
    if text is None or not install(server, password, TOOLS_140, text, R,
                                   "readable-secondary copy into %s" % TOOLS_140):
        R.check(G, "generate the readable-secondary copy", False, "not installed")
        return
    extra = (", @cleanup_targets = 'custom', @custom_query_filter = N'%s', "
             "@dedupe_by = 'none'" % C3_FILTER)
    before = query_ids(server, password, DUPES_DB)
    for name, more in (("a removal", ""), ("a removal with @compact_tables = 1",
                                           ", @compact_tables = 1")):
        out, all_text = run_qsc(server, password, DUPES_DB, extra + more,
                                proc=SECONDARY_PROC, home=TOOLS_140)
        R.check(G, "state 4: %s raises one error and removes nothing" % name,
                raised(all_text, "READ_CAPTURE_SECONDARY")
                and len(find_sql_errors(all_text)) == 1
                and query_ids(server, password, DUPES_DB) == before,
                "errors %s" % find_sql_errors(all_text)[:2])
    out, all_text = run_qsc(server, password, DUPES_DB, extra + ", @report_only = 1",
                            proc=SECONDARY_PROC, home=TOOLS_140)
    R.check(G, "state 4: a report runs and says a removal would be refused",
            not find_sql_errors(all_text) and found_to_remove(out) == 1
            and "a removal would be refused" in all_text,
            "errors %s, found %s" % (find_sql_errors(all_text)[:1], found_to_remove(out)))


def no_plan_age_tests(server, password, R):
    """A query whose only plan was removed still has its own last execution,
    so @min_age_days must keep it."""
    G = "Query with no plan"
    c3 = [q for q, g in fixture_queries(server, password).items() if g == "C3"]
    rows, errors = query(server, password, """
DECLARE @plan_id bigint =
(
    SELECT TOP (1) qsp.plan_id
    FROM [{db}].sys.query_store_plan AS qsp
    WHERE qsp.query_id = {q}
);
EXECUTE [{db}].sys.sp_query_store_remove_plan
    @plan_id = @plan_id;
SELECT
    plans =
    (
        SELECT COUNT_BIG(*)
        FROM [{db}].sys.query_store_plan AS qsp
        WHERE qsp.query_id = {q}
    ),
    ran_today = COUNT_BIG(*)
FROM [{db}].sys.query_store_query AS qsq
WHERE qsq.query_id = {q}
AND   qsq.last_execution_time > DATEADD(DAY, -1, SYSUTCDATETIME());""".format(
        db=DUPES_DB, q=c3[0] if c3 else -1))
    ok = not errors and rows == [["0", "1"]]
    R.check(G, "fixture: one query with no plan row that ran today", ok,
            "%s %s" % (rows, errors[:1]))
    if not ok:
        return
    extra = (", @cleanup_targets = 'custom', @custom_query_filter = N'%s', "
             "@dedupe_by = 'none', @report_only = 1" % C3_FILTER)
    out, all_text = run_qsc(server, password, DUPES_DB, extra)
    R.check(G, "without @min_age_days it is listed",
            not find_sql_errors(all_text) and found_to_remove(out) == 1,
            "found %s" % found_to_remove(out))
    out, all_text = run_qsc(server, password, DUPES_DB, extra + ", @min_age_days = 30")
    R.check(G, "@min_age_days keeps it",
            not find_sql_errors(all_text) and found_to_remove(out) == 0,
            "found %s" % found_to_remove(out))


def late_protection_tests(server, password, R, proc_text, major):
    """A plan forced or a hint set after the removal list is built, as happens
    during a long removal. The generated copy does both just before the first
    removal. The 4 U queries are the list."""
    G = "Protected during a removal"
    u = sorted(q for q, g in fixture_queries(server, password).items() if g == "U")
    if len(u) != 4:
        R.check(G, "fixture: the 4 U queries are there", False, "%d" % len(u))
        return
    protected = {u[1]}
    inject = ("""    DECLARE @late_plan_id bigint =
    (
        SELECT TOP (1) qsp.plan_id
        FROM [{db}].sys.query_store_plan AS qsp
        WHERE qsp.query_id = {q}
    );
    EXECUTE [{db}].sys.sp_query_store_force_plan
        @query_id = {q},
        @plan_id = @late_plan_id;
""").format(db=DUPES_DB, q=u[1])
    if major >= 16:
        protected.add(u[2])
        inject += ("""    EXECUTE [{db}].sys.sp_query_store_set_hints
        @query_id = {q},
        @query_hints = N'OPTION(MAXDOP 1)';
""").format(db=DUPES_DB, q=u[2])
    text = generated_copy(proc_text, PROTECT_PROC, "    OPEN @c;\n",
                          inject + "\n    OPEN @c;\n")
    if text is None or not install(server, password, TOOLS_140, text, R,
                                   "late-protection copy into %s" % TOOLS_140):
        R.check(G, "generate the late-protection copy", False, "not installed")
        return
    out, all_text = run_qsc(server, password, DUPES_DB,
                            ", @cleanup_targets = 'custom', @custom_query_filter = N'%s', "
                            "@dedupe_by = 'none'" % U_FILTER,
                            proc=PROTECT_PROC, home=TOOLS_140)
    after = query_ids(server, password, DUPES_DB)
    m = FINISHED.search(out)
    expected = (str(4 - len(protected)), "4", str(len(protected)), "0", "0")
    R.check(G, "%d of 4 removed, %d reported as skipped" % (4 - len(protected), len(protected)),
            m is not None and m.groups() == expected and not find_sql_errors(all_text),
            m.group(0) if m else "no Finished line %s" % find_sql_errors(all_text)[:1])
    R.check(G, "the queries protected after the list was built survive",
            after & set(u) == protected, "left %s, protected %s" % (after & set(u), protected))


def msg12402_tests(server, password, R, proc_text):
    G = "Msg 12402 (#875)"
    text = twice_copy(proc_text)
    if text is None:
        R.check(G, "generate the remove-twice copy", False,
                "the sp_query_store_remove_query call is not where expected")
        return
    if not install(server, password, TOOLS_140, text, R,
                   "remove-twice copy into %s" % TOOLS_140):
        return
    groups = fixture_queries(server, password)
    twice = {q for q, g in groups.items() if g == "T"}
    out, all_text = run_qsc(server, password, DUPES_DB,
                            ", @cleanup_targets = 'custom', @custom_query_filter = N'%s', "
                            "@dedupe_by = 'none'" % TWICE_FILTER,
                            proc=TWICE_PROC, home=TOOLS_140)
    m = FINISHED.search(out)
    R.check(G, "a query gone before its removal counts as skipped, not failed",
            m is not None and m.groups() == ("0", "2", "2", "0", "0"),
            m.group(0) if m else "no Finished line %s" % find_sql_errors(all_text)[:1])
    R.check(G, "both queries are gone", not (twice & query_ids(server, password, DUPES_DB)))


def readonly_tests(server, password, R):
    G = "READ_ONLY (#886)"
    _, all_text = run_qsc(server, password, READONLY_DB, "")
    R.check(G, "without @compact_tables raises an error",
            raised(all_text, "READ_ONLY state"), "no READ_ONLY error")
    for name, extra, needle in (
            ("bad @sort_direction", ", @sort_direction = 'sideways'",
             "@sort_direction must be ASC or DESC"),
            ("bad @dedupe_by", ", @dedupe_by = 'bogus'", "@dedupe_by must be"),
            ("bad @cleanup_targets", ", @cleanup_targets = 'bogus'",
             "Unknown item in @cleanup_targets"),
            ("@min_age_days = 0", ", @min_age_days = 0",
             "@min_age_days must be a positive integer")):
        _, all_text = run_qsc(server, password, READONLY_DB,
                              ", @compact_tables = 1" + extra)
        R.check(G, "@compact_tables = 1 with %s still raises an error" % name,
                raised(all_text, needle), "no '%s' error" % needle)

    _, all_text = run_qsc(server, password, READONLY_DB, ", @compact_tables = NULL")
    R.check(G, "@compact_tables = NULL raises the same error as 0",
            raised(all_text, "READ_ONLY state"), "no READ_ONLY error")

    out, all_text = run_qsc(server, password, READONLY_DB,
                            ", @compact_tables = 1, @report_only = 1")
    R.check(G, "@compact_tables = 1, report mode lists what it would compact",
            not find_sql_errors(all_text) and "Compacting its internal tables only" in out
            and "Would compact" in out and len(result_sets(out)) == 1,
            (find_sql_errors(all_text) or [""])[0])
    out, all_text = run_qsc(server, password, READONLY_DB, ", @compact_tables = 1")
    R.check(G, "@compact_tables = 1 compacts",
            not find_sql_errors(all_text) and "Compacting finished" in out
            and "failed" not in out,
            (find_sql_errors(all_text) or [""])[0])


def permission_tests(server, password, R):
    """A login with VIEW DATABASE STATE and no ALTER on the database: removal
    mode raises one error up front instead of one "not removed" line per
    query. The login exists only for this test and is dropped with the
    scratch databases."""
    G = "ALTER permission"
    sql = """
SET NOCOUNT ON;
IF USER_ID(N'{login}') IS NOT NULL DROP USER [{login}];
IF SUSER_ID(N'{login}') IS NOT NULL DROP LOGIN [{login}];
CREATE LOGIN [{login}] WITH PASSWORD = N'Qsc!viewer-7f3a9c21d4', CHECK_POLICY = OFF;
CREATE USER [{login}] FOR LOGIN [{login}];
GRANT EXECUTE ON {proc} TO [{login}];
USE [{db}];
CREATE USER [{login}] FOR LOGIN [{login}];
GRANT VIEW DATABASE STATE TO [{login}];
""".format(login=VIEWER_LOGIN, proc=PROC, db=DUPES_DB)
    out, err = _sqlcmd(server, password, sql)
    errors = find_sql_errors(out + "\n" + err)
    if errors:
        R.check(G, "viewer login created", False, errors[0])
        return

    def as_viewer(extra):
        call = ("SET NOCOUNT ON; EXECUTE AS LOGIN = N'%s'; EXECUTE %s "
                "@database_name = N'%s'%s; REVERT;"
                % (VIEWER_LOGIN, PROC, _esc(DUPES_DB), extra))
        o, e = _sqlcmd(server, password, call)
        return o, o + "\n" + e

    before = query_ids(server, password, DUPES_DB)
    out, all_text = as_viewer(", @report_only = 0")
    R.check(G, "removal mode without ALTER raises one error up front",
            raised(all_text, "needs ALTER permission on database")
            and len(find_sql_errors(all_text)) == 1,
            "got %s" % (find_sql_errors(all_text)[:2] or [all_text[:200]]))
    R.check(G, "removal mode without ALTER lists no per-query lines",
            "not removed" not in out and not FOUND_REMOVE.search(out)
            and query_ids(server, password, DUPES_DB) == before)

    out, all_text = as_viewer(", @report_only = 1")
    R.check(G, "report mode without ALTER still works",
            not find_sql_errors(all_text) and found_to_remove(out) == 20,
            "errors %s, found %s" % (find_sql_errors(all_text)[:1], found_to_remove(out)))


def age_tests(server, password, R):
    """S4-1: a query that compiled but has not finished a run has plans with
    no last_execution_time. It is new, so @min_age_days must keep it."""
    G = "Never-finished query"
    errors = create_db(server, password, AGE_DB)
    ok, state = False, "?"
    if not errors:
        ok, state, errors = query_store_on(server, password, AGE_DB)
    if errors or not ok:
        R.check(G, "age database Query Store READ_WRITE", False,
                "actual_state_desc = %s %s" % (state, errors[:1]))
        return

    # One session holds an exclusive lock on a table and a second runs a
    # query against it: the query compiles, then waits on the lock, so its
    # plans have no last_execution_time for as long as the lock is held. The
    # marker is only in the second query's text. Both processes are killed at
    # the end; dropping the database would also disconnect them.
    made = _sqlcmd(server, password,
                 "SET NOCOUNT ON; CREATE TABLE dbo.qsc_age_lock (id integer NOT NULL); "
                 "INSERT dbo.qsc_age_lock (id) VALUES (1);", AGE_DB)
    errors = find_sql_errors(made[0] + "\n" + made[1])
    if errors:
        R.check(G, "lock table created", False, errors[0])
        return
    base = _sqlcmd_prefix() + ["-S", server, "-U", "sa", "-P", password, "-d", AGE_DB, "-Q"]
    holder = subprocess.Popen(
        base + ["BEGIN TRANSACTION; UPDATE dbo.qsc_age_lock WITH (TABLOCKX) SET id = id + 1; "
                "WAITFOR DELAY '00:10:00';"],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    time.sleep(3)
    proc = subprocess.Popen(
        base + ["SELECT /* qsc_age_running */ c = COUNT_BIG(*) FROM dbo.qsc_age_lock AS l;"],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        # The marker is split in the check query so it does not match itself.
        check = ("SELECT null_plans = COUNT_BIG(*) FROM sys.query_store_plan AS qsp "
                 "JOIN sys.query_store_query AS qsq ON qsq.query_id = qsp.query_id "
                 "JOIN sys.query_store_query_text AS qsqt "
                 "ON qsqt.query_text_id = qsq.query_text_id "
                 "WHERE qsqt.query_sql_text LIKE N'%qsc_age_' + N'running%' "
                 "AND qsp.last_execution_time IS NULL;")
        null_plans = 0
        for _ in range(30):
            rows, _ = query(server, password, check, AGE_DB)
            null_plans = int(rows[0][0]) if rows and rows[0][0].isdigit() else 0
            if null_plans:
                break
            time.sleep(1)
        R.check(G, "the running query has a plan with no last_execution_time",
                null_plans > 0, "no such plan after 30 seconds")
        if not null_plans:
            return

        extra = (", @cleanup_targets = 'custom', @custom_query_filter = N'%s', "
                 "@dedupe_by = 'none', @report_only = 1" % AGE_FILTER)
        out, all_text = run_qsc(server, password, AGE_DB, extra)
        baseline = found_to_remove(out)
        R.check(G, "without @min_age_days the running query is listed",
                not find_sql_errors(all_text) and (baseline or 0) >= 1,
                "errors %s, found %s" % (find_sql_errors(all_text)[:1], baseline))

        out, all_text = run_qsc(server, password, AGE_DB, extra + ", @min_age_days = 30")
        R.check(G, "@min_age_days keeps a query that never finished a run",
                not find_sql_errors(all_text) and found_to_remove(out) == 0,
                "errors %s, found %s" % (find_sql_errors(all_text)[:1], found_to_remove(out)))
    finally:
        for p in (proc, holder):
            p.kill()
            p.wait()


PSP_TABLE_SQL = """
SET NOCOUNT ON;
CREATE TABLE dbo.qsc_psp_rows (id integer NOT NULL PRIMARY KEY CLUSTERED, val integer NOT NULL, pad char(200) NOT NULL);
INSERT dbo.qsc_psp_rows WITH (TABLOCK) (id, val, pad)
SELECT x.n, CASE WHEN x.n <= 1000000 THEN 1 ELSE x.n END, 'x'
FROM
(
    SELECT TOP (2000000)
        n = CONVERT(integer, ROW_NUMBER() OVER (ORDER BY 1/0))
    FROM sys.all_columns AS ac1
    CROSS JOIN sys.all_columns AS ac2
) AS x;
CREATE INDEX ix_val ON dbo.qsc_psp_rows (val);
UPDATE STATISTICS dbo.qsc_psp_rows WITH FULLSCAN;
"""

PSP_WORKLOAD_SQL = """
SET NOCOUNT ON;
ALTER DATABASE SCOPED CONFIGURATION CLEAR PROCEDURE_CACHE;
DECLARE @sql nvarchar(200) = N'SELECT /* qsc_psp */ m = MAX(r.pad) FROM dbo.qsc_psp_rows AS r WHERE r.val = @v;';
EXECUTE sys.sp_executesql @sql, N'@v integer', @v = 1;
EXECUTE sys.sp_executesql @sql, N'@v integer', @v = 1500000;
EXECUTE sys.sp_executesql @sql, N'@v integer', @v = 1;
EXECUTE sys.sp_executesql @sql, N'@v integer', @v = 1500000;
EXECUTE sys.sp_query_store_flush_db;
"""


# Its own batch: the workload batch would not see the change.
PSP_SWITCH_SQL = "ALTER DATABASE SCOPED CONFIGURATION SET PARAMETER_SENSITIVE_PLAN_OPTIMIZATION = %s;"

PSP_TWIN_SQL = """
SET NOCOUNT ON;
ALTER DATABASE SCOPED CONFIGURATION CLEAR PROCEDURE_CACHE;
DECLARE @sql nvarchar(300) = N'SELECT /* qsc_psp_twin */ m = MAX(r.pad) FROM dbo.qsc_psp_rows AS r WHERE r.val = @v;';
EXECUTE sys.sp_executesql @sql, N'@v integer', @v = 1500000;
EXECUTE sys.sp_executesql @sql, N'@v integer', @v = 1500000;
EXECUTE sys.sp_query_store_flush_db;
"""

OPPO_WORKLOAD_SQL = """
SET NOCOUNT ON;
ALTER DATABASE SCOPED CONFIGURATION CLEAR PROCEDURE_CACHE;
DECLARE @sql nvarchar(200) = N'SELECT /* qsc_psp */ n = COUNT_BIG(r.pad) FROM dbo.qsc_psp_rows AS r WHERE (r.val = @v OR @v IS NULL);';
EXECUTE sys.sp_executesql @sql, N'@v integer', @v = NULL;
EXECUTE sys.sp_executesql @sql, N'@v integer', @v = 1500000;
EXECUTE sys.sp_executesql @sql, N'@v integer', @v = NULL;
EXECUTE sys.sp_executesql @sql, N'@v integer', @v = 1500000;
EXECUTE sys.sp_query_store_flush_db;
"""


def psp_state(server, password):
    """(parents, variants) of the PSP fixture query."""
    rows, _ = query(server, password, """
SELECT
    parents = COUNT_BIG(DISTINCT qsqv.parent_query_id),
    variants = COUNT_BIG(DISTINCT qsqv.query_variant_query_id)
FROM [{db}].sys.query_store_query_variant AS qsqv;""".format(db=PSP_DB))
    if rows and len(rows[0]) == 2:
        return int(rows[0][0]), int(rows[0][1])
    return 0, 0


def psp_tests(server, password, R, major):
    G = "PSP (#883)"
    if major < 16:
        R.skip(G, "PSP parent and variants", "PSP optimization needs SQL Server 2022 or later")
        return
    errors = create_db(server, password, PSP_DB, compat=160)
    if not errors:
        out, err = _sqlcmd(server, password, PSP_TABLE_SQL, PSP_DB, timeout=600)
        errors = find_sql_errors(out + "\n" + err)
    if not errors:
        ok, state, errors = query_store_on(server, password, PSP_DB)
        errors = errors or ([] if ok else ["state " + state])
    parents = variants = 0
    if not errors:
        for _ in range(3):
            out, err = _sqlcmd(server, password, PSP_WORKLOAD_SQL, PSP_DB)
            errors = find_sql_errors(out + "\n" + err)
            parents, variants = psp_state(server, password)
            if errors or (parents == 1 and variants >= 1):
                break
            time.sleep(2)
        errors = errors or freeze_and_purge(server, password, PSP_DB, "%qsc[_]psp[_]rows%")
    R.check(G, "fixture: one PSP parent with variants",
            not errors and parents == 1 and variants >= 1,
            "parents %d, variants %d %s" % (parents, variants, errors[:1]))
    if errors or parents != 1 or variants < 1:
        return
    expected = 1 + variants

    custom = ", @cleanup_targets = 'custom', @custom_query_filter = N'%s'" % PSP_FILTER
    before = query_ids(server, password, PSP_DB)
    for name, extra in (
            ("custom filter, default dedupe", custom),
            ("no filter, query_hash", ", @cleanup_targets = 'none', @dedupe_by = 'query_hash'"),
            ("no filter, plan_hash", ", @cleanup_targets = 'none', @dedupe_by = 'plan_hash'")):
        out, all_text = run_qsc(server, password, PSP_DB, extra)
        R.check(G, "%s: the variants of one parent are not duplicates" % name,
                not find_sql_errors(all_text) and "No duplicates found." in all_text
                and query_ids(server, password, PSP_DB) == before,
                "errors %s, left %d of %d" % (find_sql_errors(all_text)[:1],
                len(query_ids(server, password, PSP_DB)), len(before)))
    if query_ids(server, password, PSP_DB) != before:
        return

    # A second, different query with the same query_hash and no variants.
    ok, state, errors = query_store_on(server, password, PSP_DB,
                                       options="QUERY_CAPTURE_MODE = ALL")
    if not errors:
        out, err = _sqlcmd(server, password, PSP_SWITCH_SQL % "OFF", PSP_DB)
        errors = find_sql_errors(out + "\n" + err)
    if not errors:
        # Capture can lag behind the setting, as in build_dupes.
        for _ in range(5):
            out, err = _sqlcmd(server, password, PSP_TWIN_SQL, PSP_DB)
            errors = find_sql_errors(out + "\n" + err)
            if errors or len(query_ids(server, password, PSP_DB)) > expected:
                break
            time.sleep(2)
        _sqlcmd(server, password, PSP_SWITCH_SQL % "ON", PSP_DB)
    errors = errors or freeze_and_purge(server, password, PSP_DB, "%qsc[_]psp[_]rows%")
    rows, _ = query(server, password, """
SELECT
    queries = COUNT_BIG(*),
    hashes = COUNT_BIG(DISTINCT qsq.query_hash)
FROM [{db}].sys.query_store_query AS qsq;""".format(db=PSP_DB))
    R.check(G, "fixture: a twin with the same query_hash and no variants",
            not errors and rows == [[str(expected + 1), "1"]] and psp_state(server, password)
            == (1, variants), "%s %s" % (rows, errors[:1]))
    expected += 1

    extra = custom
    out, all_text = run_qsc(server, password, PSP_DB, extra + ", @report_only = 1")
    s = summary(out)
    R.check(G, "a real duplicate: report lists the twin, the parent and its %d variants" % variants,
            not find_sql_errors(all_text) and s.get("queries_to_remove") == str(expected)
            and s.get("psp_parents_to_remove") == "1",
            "summary %s" % s)
    R.check(G, "report prints no NULL-aggregate warning", NULL_WARNING not in all_text,
            "warning printed")

    minmax, _ = query(server, password, """
SELECT
    oldest = MIN(qsq.last_execution_time),
    newest = MAX(qsq.last_execution_time)
FROM [{db}].sys.query_store_query AS qsq
WHERE qsq.last_execution_time IS NOT NULL;""".format(db=PSP_DB))
    oldest_actual, newest_actual = (minmax[0][0], minmax[0][1]) if minmax else (None, None)
    R.check(G, "summary oldest/newest last_execution match the catalog exactly",
            s.get("oldest_last_execution") == oldest_actual
            and s.get("newest_last_execution") == newest_actual,
            "summary oldest %s, newest %s; catalog oldest %s, newest %s"
            % (s.get("oldest_last_execution"), s.get("newest_last_execution"),
               oldest_actual, newest_actual))

    rows, _ = query(server, password, """
SELECT qsqv.parent_query_id
FROM [{db}].sys.query_store_query_variant AS qsqv;""".format(db=PSP_DB))
    parent = int(rows[0][0]) if rows else -1
    out, all_text = run_qsc(server, password, PSP_DB, extra)
    m = FINISHED.search(out)
    ids = [int(x) for x in REMOVED_LINE.findall(out)]
    R.check(G, "removal finishes %d of %d with nothing skipped or failed"
            % (expected, expected),
            m is not None and m.groups() == (str(expected), str(expected), "0", "0", "0")
            and "12465" not in all_text and not find_sql_errors(all_text),
            m.group(0) if m else "no Finished line %s" % find_sql_errors(all_text)[:1])
    R.check(G, "variants go before the parent",
            len(ids) == expected and ids[-1] == parent, "order %s, parent %d" % (ids, parent))
    R.check(G, "Query Store has no PSP queries left",
            psp_state(server, password) == (0, 0)
            and not query_ids(server, password, PSP_DB))


def oppo_tests(server, password, R, major):
    """SQL Server 2025 optional parameter plans use the same variant view."""
    G = "Optional parameter plans"
    if major < 17:
        R.skip(G, "variants are not duplicates", "needs SQL Server 2025 or later")
        return
    out, err = _sqlcmd(server, password,
                       "ALTER DATABASE [%s] SET COMPATIBILITY_LEVEL = 170; "
                       "ALTER DATABASE [%s] SET QUERY_STORE CLEAR;" % (PSP_DB, PSP_DB))
    errors = find_sql_errors(out + "\n" + err)
    ok, state, more = query_store_on(server, password, PSP_DB,
                                     options="QUERY_CAPTURE_MODE = ALL")
    errors = errors or more
    if not errors:
        out, err = _sqlcmd(server, password, OPPO_WORKLOAD_SQL, PSP_DB)
        errors = find_sql_errors(out + "\n" + err)
    errors = errors or freeze_and_purge(server, password, PSP_DB, "%qsc[_]psp[_]rows%")
    rows, _ = query(server, password, """
SELECT
    parents = COUNT_BIG(DISTINCT qsqv.parent_query_id),
    variants = COUNT_BIG(*)
FROM [{db}].sys.query_store_query_variant AS qsqv
JOIN [{db}].sys.query_store_plan AS qsp
  ON qsp.plan_id = qsqv.dispatcher_plan_id
WHERE qsp.query_plan LIKE N'%OptionalParameter%';""".format(db=PSP_DB))
    ok = not errors and bool(rows) and rows[0][0] == "1" and int(rows[0][1]) >= 2
    R.check(G, "fixture: one optional parameter parent with variants", ok,
            "%s %s" % (rows, errors[:1]))
    if not ok:
        return
    before = query_ids(server, password, PSP_DB)
    out, all_text = run_qsc(server, password, PSP_DB,
                            ", @cleanup_targets = 'custom', @custom_query_filter = N'%s'"
                            % PSP_FILTER)
    R.check(G, "variants are not duplicates",
            not find_sql_errors(all_text) and "No duplicates found." in all_text
            and query_ids(server, password, PSP_DB) == before,
            "errors %s, left %d of %d" % (find_sql_errors(all_text)[:1],
            len(query_ids(server, password, PSP_DB)), len(before)))


# ---------------------------------------------------------------------------
# States, rights, caller settings, database line, report (#1086)
# ---------------------------------------------------------------------------

S_MARK = ("@cleanup_targets = 'custom', @custom_query_filter = N'%qsc[_]1086%', "
          "@dedupe_by = 'none'")
S_LOGIN = "qsc_1086_login"


def seed(server, password, db, count, mark="qsc_1086", pad=""):
    """Capture `count` distinct queries carrying `mark`, then stop capture
    and purge everything else. Returns the errors."""
    ok, state, errors = query_store_on(server, password, db)
    if not ok:
        return errors or ["state " + state]
    batch = ["SET NOCOUNT ON;",
             "ALTER DATABASE SCOPED CONFIGURATION CLEAR PROCEDURE_CACHE;"]
    for i in range(1, count + 1):
        batch.append("SELECT /* %s %s */ c = COUNT_BIG(*) FROM sys.objects AS o "
                     "JOIN sys.columns AS c ON c.object_id = o.object_id "
                     "WHERE o.object_id = %d;" % (mark, pad, i))
    batch.append("EXECUTE sys.sp_query_store_flush_db;")
    for _ in range(5):
        out, err = _sqlcmd(server, password, "\n".join(batch), db)
        errors = find_sql_errors(out + "\n" + err)
        if errors or marked_count(server, password, db, mark) >= count:
            break
        time.sleep(2)
    return errors or freeze_and_purge(server, password, db, "%/* qsc[_]1086%")


def marked_count(server, password, db, mark="qsc_1086"):
    rows, _ = query(server, password, """
SELECT
    c = COUNT_BIG(*)
FROM [{db}].sys.query_store_query AS qsq
JOIN [{db}].sys.query_store_query_text AS qsqt
  ON qsqt.query_text_id = qsq.query_text_id
WHERE qsqt.query_sql_text LIKE N'%{mark}%';""".format(db=db, mark=mark.replace("_", "[_]")))
    return int(rows[0][0]) if rows else -1


def call(server, password, db, extra="", before="", after="", proc=PROC,
         home="master"):
    """The procedure inside a batch that sets something up around it."""
    out, err = _sqlcmd(server, password,
                       "SET NOCOUNT ON; %s EXECUTE %s @database_name = N'%s', %s; %s"
                       % (before, proc, db, extra, after), home)
    return out, out + "\n" + err


def one_error(text, needle):
    return raised(text, needle) and len(find_sql_errors(text)) == 1


def finished_all(out, count):
    m = FINISHED.search(out)
    return bool(m) and m.groups() == (str(count), str(count), "0", "0", "0")


def settings_tests(server, password, R):
    G = "Caller settings (#1086)"
    errors = create_db(server, password, S_DB) or seed(server, password, S_DB, 8)
    R.check(G, "fixture: 8 queries", not errors and marked_count(server, password, S_DB) == 8,
            str(errors[:1]))

    out, text = call(server, password, S_DB, S_MARK, before="SET ROWCOUNT 3;",
                     after="SELECT kept = ao.name FROM sys.all_objects AS ao;")
    R.check(G, "SET ROWCOUNT 3 does not cut the removal list",
            finished_all(out, 8) and marked_count(server, password, S_DB) == 0,
            "left %d" % marked_count(server, password, S_DB))
    sets = result_sets(out)
    R.check(G, "the caller's ROWCOUNT is still 3 afterwards",
            bool(sets) and len(sets[-1][1]) == 3, str(sets[-1:])[:200])

    seed(server, password, S_DB, 4)
    out, text = call(server, password, S_DB,
                     "@cleanup_targets = 'none', @dedupe_by = 'none', @compact_tables = 1",
                     before="SET NUMERIC_ROUNDABORT ON;")
    R.check(G, "NUMERIC_ROUNDABORT ON does not stop compaction",
            not find_sql_errors(text) and "Compacting finished" in out
            and "failed" not in out, str(find_sql_errors(text)[:1]))

    out, text = call(server, password, S_DB, S_MARK,
                     before="SET IMPLICIT_TRANSACTIONS ON;",
                     after="SELECT open_transactions = @@TRANCOUNT, "
                           "implicit = @@OPTIONS & 2;")
    sets = result_sets(out)
    R.check(G, "IMPLICIT_TRANSACTIONS ON: no transaction left open, setting restored",
            bool(sets) and sets[-1][1] == [["0", "2"]] and finished_all(out, 4),
            str(sets[-1:])[:200])

    seed(server, password, S_DB, 4)
    out, text = call(server, password, S_DB, S_MARK + ", @compact_tables = 1",
                     before="BEGIN TRANSACTION;", after="ROLLBACK;")
    R.check(G, "compaction in a transaction is one error and removes nothing",
            one_error(text, "cannot run in a transaction") and "Finished:" not in out,
            str(find_sql_errors(text)[:2]))
    out, text = call(server, password, S_DB, S_MARK,
                     before="BEGIN TRANSACTION;", after="ROLLBACK;")
    R.check(G, "a removal in a transaction warns that a rollback undoes it",
            not find_sql_errors(text) and finished_all(out, 4)
            and out.count("A rollback brings the removed queries back") == 1
            and marked_count(server, password, S_DB) == 4,
            "left %d" % marked_count(server, password, S_DB))

    off = ("SET ANSI_WARNINGS OFF; SET ARITHABORT OFF; SET CONCAT_NULL_YIELDS_NULL OFF; "
           "SET ANSI_NULLS OFF; SET ANSI_PADDING OFF; SET QUOTED_IDENTIFIER OFF;")
    _, report = call(server, password, S_DB, S_MARK + ", @report_only = 1", before=off)
    out, text = call(server, password, S_DB, S_MARK + ", @compact_tables = 1", before=off)
    R.check(G, "ANSI options and ARITHABORT off: report, removal and compaction work",
            not find_sql_errors(report + text) and finished_all(out, 4)
            and "Compacting finished" in out and "failed)" in out,
            str(find_sql_errors(report + text)[:1]))


def on_purpose_tests(server, password, R, proc_text, tools_ok):
    G = "Not writable (#1086)"
    errors = seed(server, password, S_DB, 3)
    query_store_on(server, password, S_DB, state="READ_ONLY",
                   options="OPERATION_MODE = READ_ONLY")
    out, text = call(server, password, S_DB, S_MARK)
    R.check(G, "OPERATION_MODE = READ_ONLY: refused as set on purpose",
            not errors and one_error(text, "set to READ_ONLY on purpose")
            and "READ_WRITE first" in text and marked_count(server, password, S_DB) == 3,
            str(find_sql_errors(text)[:2]))

    errors = create_db(server, password, S_RO_DB) or seed(server, password, S_RO_DB, 3)
    out, err = _sqlcmd(server, password,
                       "ALTER DATABASE [%s] SET READ_ONLY WITH ROLLBACK IMMEDIATE;" % S_RO_DB)
    errors = errors or find_sql_errors(out + "\n" + err)
    R.check(G, "fixture: read-only database with 3 queries", not errors, str(errors[:1]))
    for name, extra in (("a removal", S_MARK),
                        ("a compaction", "@cleanup_targets = 'none', "
                         "@dedupe_by = 'none', @compact_tables = 1")):
        out, text = call(server, password, S_RO_DB, extra)
        R.check(G, "read-only database: %s is one error that says why" % name,
                one_error(text, "is read-only") and "Compacting" not in out
                and marked_count(server, password, S_RO_DB) == 3,
                str(find_sql_errors(text)[:2] or out[:200]))
    out, text = call(server, password, S_RO_DB, S_MARK + ", @report_only = 1")
    R.check(G, "read-only database: a report runs and says a removal would be refused",
            not find_sql_errors(text) and found_to_remove(out) == 3
            and "a removal would be refused" in out, str(find_sql_errors(text)[:1]))

    if not tools_ok:
        return
    copy = generated_copy(proc_text, SECONDARY_PROC, "    IF @actual_state IS NULL\n",
                          "    SELECT @actual_state = 1, @readonly_reason = 8;\n\n"
                          "    IF @actual_state IS NULL\n")
    if copy is None or not install(server, password, TOOLS_140, copy, R,
                                   "secondary (reason 8) copy into %s" % TOOLS_140):
        R.check(G, "generate the secondary copy", False, "not installed")
        return
    out, text = call(server, password, S_DB, S_MARK + ", @compact_tables = 1",
                     proc=SECONDARY_PROC, home=TOOLS_140)
    R.check(G, "readonly_reason 8: one error that says to use the primary",
            one_error(text, "on the primary") and "Compacting" not in out,
            str(find_sql_errors(text)[:2]))


def full_store_tests(server, password, R):
    """Query Store that reached MAX_STORAGE_SIZE_MB: READ_ONLY on its own."""
    G = "Full Query Store (#1086)"
    errors = create_db(server, password, S_FULL_DB)
    ok, state, more = query_store_on(
        server, password, S_FULL_DB,
        options="OPERATION_MODE = READ_WRITE, QUERY_CAPTURE_MODE = ALL, "
                "MAX_STORAGE_SIZE_MB = 1, SIZE_BASED_CLEANUP_MODE = OFF")
    errors = errors or more
    state_sql = ("SELECT dqso.actual_state, dqso.desired_state, dqso.readonly_reason "
                 "FROM [%s].sys.database_query_store_options AS dqso OPTION(RECOMPILE);" % S_FULL_DB)
    rows = []
    for round_number in range(4):
        batch = ["SET NOCOUNT ON;"]
        for i in range(round_number * 300 + 1, round_number * 300 + 301):
            pad = " ".join(str((i * 7919 + j * 104729) % 1000003) for j in range(500))
            batch.append("SELECT /* qsc_1086 %s %s */ c = COUNT_BIG(*) FROM sys.objects AS o "
                         "JOIN sys.columns AS c ON c.object_id = o.object_id "
                         "WHERE o.object_id = %d;" % ("part_a" if i % 2 else "part_b", pad, i))
        batch.append("EXECUTE sys.sp_query_store_flush_db;")
        _run_batch = "\n".join(batch)
        fd, path = tempfile.mkstemp(suffix=".sql", prefix="qsc_full_")
        with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as f:
            f.write(_run_batch)
        try:
            _sqlcmd_file(server, password, path, S_FULL_DB)
        finally:
            os.remove(path)
        for _ in range(20):
            rows, _ = query(server, password, state_sql)
            if rows and rows[0][0] == "1":
                break
            time.sleep(1)
        if rows and rows[0][0] == "1":
            break
    ok = not errors and rows == [["1", "2", "65536"]]
    R.check(G, "fixture: full Query Store is READ_ONLY with reason 65536", ok,
            "%s %s" % (rows, errors[:1]))
    if not ok:
        return
    part = ("@cleanup_targets = 'custom', @custom_query_filter = N'%%part[_]%s%%', "
            "@dedupe_by = 'none'")
    before_a = marked_count(server, password, S_FULL_DB, "part_a")
    out, text = call(server, password, S_FULL_DB, part % "a" + ", @report_only = 1")
    R.check(G, "a report does not say a removal would be refused",
            not find_sql_errors(text) and found_to_remove(out) == before_a
            and "would be refused" not in out, str(find_sql_errors(text)[:1]))
    out, text = call(server, password, S_FULL_DB, part % "a" + ", @compact_tables = 1")
    R.check(G, "removal runs, then compacts",
            before_a > 0 and not find_sql_errors(text) and finished_all(out, before_a)
            and marked_count(server, password, S_FULL_DB, "part_a") == 0
            and "Compacting finished" in out,
            str(find_sql_errors(text)[:1] or out[:200]))
    R.check(G, "one message says Query Store is READ_ONLY and why",
            out.count("Query Store is READ_ONLY for database") == 1
            and "MAX_STORAGE_SIZE_MB" in out, out[:200])


def rights_tests(server, password, R, proc_text, tools_ok):
    G = "Compaction rights (#1086)"
    drop = ("IF SUSER_ID(N'{0}') IS NOT NULL DROP LOGIN [{0}];").format(S_LOGIN)
    drop_user = "IF USER_ID(N'{0}') IS NOT NULL DROP USER [{0}];".format(S_LOGIN)
    try:
        seed(server, password, S_DB, 3)
        out, err = _sqlcmd(server, password, """
SET NOCOUNT ON; {drop_user} {drop}
CREATE LOGIN [{login}] WITH PASSWORD = N'Qsc!viewer-7f3a9c21d4', CHECK_POLICY = OFF;
CREATE USER [{login}] FOR LOGIN [{login}];
GRANT EXECUTE ON {proc} TO [{login}];
USE [{db}];
CREATE USER [{login}] FOR LOGIN [{login}];
GRANT VIEW DATABASE STATE TO [{login}];
""".format(drop=drop, drop_user=drop_user, login=S_LOGIN, proc=PROC, db=S_DB))
        errors = find_sql_errors(out + "\n" + err)
        R.check(G, "login created", not errors, str(errors[:1]))
        as_login = "EXECUTE AS LOGIN = N'%s';" % S_LOGIN

        out, text = call(server, password, S_DB,
                         S_MARK + ", @report_only = 1, @compact_tables = 1",
                         before=as_login, after="REVERT;")
        R.check(G, "a login that cannot see the internal tables is told so",
                not find_sql_errors(text) and "cannot see the internal tables" in out,
                str(find_sql_errors(text)[:1] or out[-300:]))

        _sqlcmd(server, password, "GRANT ALTER TO [%s];" % S_LOGIN, S_DB)
        out, text = call(server, password, S_DB, S_MARK + ", @compact_tables = 1",
                         before=as_login, after="REVERT;")
        R.check(G, "ALTER alone: one error before any removal",
                one_error(text, "db_owner or db_ddladmin")
                and marked_count(server, password, S_DB) == 3,
                str(find_sql_errors(text)[:2]))

        _sqlcmd(server, password,
                "ALTER ROLE db_ddladmin ADD MEMBER [%s];" % S_LOGIN, S_DB)
        out, text = call(server, password, S_DB, S_MARK + ", @compact_tables = 1",
                         before=as_login, after="REVERT;")
        R.check(G, "ALTER and db_ddladmin: removes and compacts every index",
                not find_sql_errors(text) and finished_all(out, 3)
                and "Compacting finished" in out and "failed to compact" not in out
                and "DBCC permission" not in out,
                str(find_sql_errors(text)[:1] or out[-300:]))
    finally:
        _sqlcmd(server, password, "USE [%s]; %s" % (S_DB, drop_user))
        _sqlcmd(server, password, drop_user + " " + drop)

    if not tools_ok:
        return
    name = "dbo.sp_QueryStoreCleanup_nodefrag"
    copy = generated_copy(proc_text, name, "N'DBCC INDEXDEFRAG (' +",
                          "N'RAISERROR(''qsc forced failure'', 16, 1); DBCC INDEXDEFRAG (' +")
    if copy is None or not install(server, password, TOOLS_140, copy, R,
                                   "failing-compaction copy into %s" % TOOLS_140):
        R.check(G, "generate the failing-compaction copy", False, "not installed")
        return
    out, text = call(server, password, S_DB,
                     "@cleanup_targets = 'none', @dedupe_by = 'none', @compact_tables = 1",
                     proc=name, home=TOOLS_140)
    m = re.search(r"Compacting finished: .* (\d+) of (\d+) indexes failed to compact", out)
    R.check(G, "the last line says how many indexes failed",
            bool(m) and m.group(1) == m.group(2) and int(m.group(1)) > 0, out[-200:])


def line_tests(server, password, R, proc_text):
    """The database that is named, the unused filter, and capitals."""
    G = "Messages (#1086)"
    seed(server, password, S_DB, 2)
    out, _ = call(server, password, S_DB, S_MARK + ", @report_only = 1")
    R.check(G, "a report names its database", "Reporting on database %s." % S_DB in out)
    R.check(G, "a filter that is used is not called unused", "is not used" not in out)
    out, _ = call(server, password, S_DB, S_MARK)
    R.check(G, "a removal names its database", "Cleaning database %s." % S_DB in out)
    R.check(G, "no variants removed: no sp_recompile line", "sp_recompile" not in out)
    for target in ("none", "system", "maintenance"):
        out, text = call(server, password, S_DB,
                         "@cleanup_targets = '%s', @custom_query_filter = N'%%x%%', "
                         "@report_only = 1" % target)
        R.check(G, "@cleanup_targets = %s says the custom filter is not used" % target,
                not find_sql_errors(text) and "@custom_query_filter is not used" in out,
                str(find_sql_errors(text)[:1]))

    errors = create_db(server, password, S_TR_DB, collate="Turkish_CI_AS")
    ok = not errors and install(server, password, S_TR_DB, proc_text, R,
                                "into %s" % S_TR_DB)
    if not ok:
        R.check(G, "fixture: procedure in a Turkish database", False, str(errors[:1]))
        return
    out, text = call(server, password, S_DB,
                     "@cleanup_targets = 'MAINT', @dedupe_by = 'NONE', "
                     "@sort_direction = 'DESC', @report_only = 1", home=S_TR_DB)
    R.check(G, "capitals work when the procedure is in a Turkish database",
            not find_sql_errors(text), str(find_sql_errors(text)[:1]))


def module_report_tests(server, password, R):
    G = "Report modules (#1086)"
    two = ("SELECT /* qsc_1086_two */ m.val, c = COUNT_BIG(*) FROM dbo.qsc_m AS m "
           "JOIN sys.objects AS o ON o.object_id = m.val GROUP BY m.val")
    one = ("SELECT /* qsc_1086_one */ s = SUM(m.val) FROM dbo.qsc_m AS m "
           "JOIN sys.columns AS c ON c.object_id = m.val")
    errors = create_db(server, password, S_DB)
    for sql in ("CREATE TABLE dbo.qsc_m (val integer NOT NULL);",
                "CREATE PROCEDURE dbo.qsc_p1 AS " + two + ";",
                "CREATE PROCEDURE dbo.qsc_p2 AS " + two + ";",
                "CREATE PROCEDURE dbo.qsc_p3 AS " + one + ";"):
        out, err = _sqlcmd(server, password, sql, S_DB)
        errors = errors or find_sql_errors(out + "\n" + err)
    ok, state, more = query_store_on(server, password, S_DB)
    errors = errors or more
    for _ in range(5):
        out, err = _sqlcmd(server, password,
                           "ALTER DATABASE SCOPED CONFIGURATION CLEAR PROCEDURE_CACHE; "
                           "EXECUTE dbo.qsc_p1; EXECUTE dbo.qsc_p2; EXECUTE dbo.qsc_p3; "
                           "EXECUTE sys.sp_executesql N'%s'; EXECUTE sys.sp_executesql N'%s'; "
                           "EXECUTE sys.sp_query_store_flush_db;" % (two, one), S_DB)
        errors = errors or find_sql_errors(out + "\n" + err)
        if errors or marked_count(server, password, S_DB) >= 5:
            break
        time.sleep(2)
    errors = errors or freeze_and_purge(server, password, S_DB, "%/* qsc[_]1086%")
    out, text = call(server, password, S_DB, S_MARK + ", @report_only = 1")
    groups = {}
    for header, rows in result_sets(out):
        if header[0] == "query_hash":
            for row in rows:
                r = dict(zip(header, row))
                key = "two" if "qsc_1086_two" in r["sample_query_sql_text"] else "one"
                groups[key] = (r.get("queries"), r.get("object_name"), r.get("modules"),
                               r.get("queries_in_modules"))
    R.check(G, "two modules and ad hoc: no object_name, modules 2, 2 of 3 in modules",
            not errors and groups.get("two") == ("3", "NULL", "2", "2"),
            "%s %s" % (groups, errors[:1]))
    R.check(G, "one module and ad hoc: its name, modules 1, 1 of 2 in modules",
            groups.get("one") == ("2", "dbo.qsc_p3", "1", "1"), str(groups))


def variant_report_tests(server, password, R, major):
    G = "PSP in a procedure (#1086)"
    if major < 16:
        R.skip(G, "variant object_id and recapture line", "needs SQL Server 2022 or later")
        return
    errors = create_db(server, password, S_PSP_DB, compat=160)
    for sql in (PSP_TABLE_SQL,
                "CREATE PROCEDURE dbo.qsc_1086_psp @v integer AS "
                "SELECT /* qsc_1086 */ m = MAX(r.pad) FROM dbo.qsc_psp_rows AS r "
                "WHERE r.val = @v;"):
        if not errors:
            out, err = _sqlcmd(server, password, sql, S_PSP_DB, timeout=600)
            errors = find_sql_errors(out + "\n" + err)
    ok, state, more = query_store_on(server, password, S_PSP_DB)
    errors = errors or more
    variants = []
    for _ in range(3):
        out, err = _sqlcmd(server, password,
                           "ALTER DATABASE SCOPED CONFIGURATION CLEAR PROCEDURE_CACHE; "
                           + "EXECUTE dbo.qsc_1086_psp 1; EXECUTE dbo.qsc_1086_psp 1500000; " * 2
                           + "EXECUTE sys.sp_query_store_flush_db;", S_PSP_DB)
        errors = errors or find_sql_errors(out + "\n" + err)
        variants, _ = query(server, password, "SELECT qsqv.query_variant_query_id "
                            "FROM [%s].sys.query_store_query_variant AS qsqv;" % S_PSP_DB)
        if errors or variants:
            break
        time.sleep(2)
    errors = errors or freeze_and_purge(server, password, S_PSP_DB, "%/* qsc[_]1086 */%")
    R.check(G, "fixture: a PSP parent with variants", not errors and bool(variants),
            str(errors[:1]))
    if errors or not variants:
        return
    out, text = call(server, password, S_PSP_DB, S_MARK + ", @report_only = 1")
    s = summary(out)
    R.check(G, "variants count as queries in modules",
            bool(s) and s.get("queries_in_modules") == s.get("queries_to_remove"), str(s))
    names = [dict(zip(h, r)).get("object_name")
             for h, rows in result_sets(out) if h[0] == "query_hash" for r in rows]
    R.check(G, "the report names the procedure of the variants",
            names == ["dbo.qsc_1086_psp"], str(names))
    out, text = call(server, password, S_PSP_DB, S_MARK)
    R.check(G, "after Finished, one line says that variants need sp_recompile",
            not find_sql_errors(text) and out.count("sp_recompile") == 1
            and out.find("sp_recompile") > out.find("Finished:") >= 0,
            str(find_sql_errors(text)[:1] or out[-300:]))


def state_rights_tests(server, password, R, proc_text, tools_ok, major):
    settings_tests(server, password, R)
    on_purpose_tests(server, password, R, proc_text, tools_ok)
    full_store_tests(server, password, R)
    rights_tests(server, password, R, proc_text, tools_ok)
    line_tests(server, password, R, proc_text)
    module_report_tests(server, password, R)
    variant_report_tests(server, password, R, major)


# ---------------------------------------------------------------------------
# Wrong removals (#1085), in databases of their own
# ---------------------------------------------------------------------------

WRONG_DB = "qsc_wrong"            # what goes on the list
CHECK_DB = "qsc_wrong_check"      # the checks just before each removal
FAMILY_DB = "qsc_wrong_family"    # PSP families, 2022+
ALL_DBS += [WRONG_DB, CHECK_DB, FAMILY_DB]

REMOVE_CALL = ("    EXECUTE ' + @database_name_quoted + N'.sys.sp_query_store_remove_query\n"
               "        @query_id = @query_id;\n")
CUTOFF_DAYS = "DATEADD(DAY, -@min_age_days, GETUTCDATE())"
CUTOFF_SECONDS = "DATEADD(SECOND, -@min_age_days, GETUTCDATE())"
LOOP_START = "    OPEN @c;\n"
START_TIMES = "    /*\n    What the checks before each removal need:"

WRONG_TABLES_SQL = """
SET NOCOUNT ON;
CREATE TABLE dbo.StatisticsDaily (id integer NOT NULL PRIMARY KEY, val integer NOT NULL);
INSERT dbo.StatisticsDaily (id, val) VALUES (1, 1), (2, 2);
CREATE TABLE dbo.qsc_two (id integer NOT NULL PRIMARY KEY CLUSTERED, val integer NOT NULL, pad char(100) NOT NULL);
INSERT dbo.qsc_two WITH (TABLOCK) (id, val, pad)
SELECT x.n, x.n, 'x'
FROM
(
    SELECT TOP (10000)
        n = CONVERT(integer, ROW_NUMBER() OVER (ORDER BY 1/0))
    FROM sys.all_columns AS ac1
    CROSS JOIN sys.all_columns AS ac2
) AS x;
CREATE TABLE dbo.qsc_reset (id integer NOT NULL PRIMARY KEY, val integer NOT NULL);
CREATE TABLE dbo.qsc_sec (id integer NOT NULL PRIMARY KEY, val integer NOT NULL);
"""

# (marker, statement). UPDATE StatisticsDaily is a data change, not maintenance.
# The other maintenance statements put two spaces, a line break or a tab
# between the words, or a bracket right after STATISTICS.
MAINTENANCE = [
    ("data", "UPDATE StatisticsDaily /* qsc1085_data */ SET val = val + id;"),
    ("us_plain", "UPDATE STATISTICS dbo.StatisticsDaily /* qsc1085_us_plain */ WITH FULLSCAN;"),
    ("us_two", "UPDATE  STATISTICS dbo.StatisticsDaily /* qsc1085_us_two */ WITH FULLSCAN;"),
    ("us_break", "UPDATE\nSTATISTICS dbo.StatisticsDaily /* qsc1085_us_break */ WITH FULLSCAN;"),
    ("us_bracket", "UPDATE\tSTATISTICS[dbo].[StatisticsDaily] /* qsc1085_us_bracket */ WITH FULLSCAN;"),
    ("us_comment", "UPDATE STATISTICS/* qsc1085_us_comment */ dbo.StatisticsDaily WITH FULLSCAN;"),
    ("ci", "CREATE  INDEX qsc_ix ON /* qsc1085_ci */ dbo.StatisticsDaily (val);"),
    ("ai", "ALTER\n    INDEX qsc_ix ON /* qsc1085_ai */ dbo.StatisticsDaily REBUILD;"),
    ("at", "ALTER   TABLE /* qsc1085_at */ dbo.StatisticsDaily REBUILD;"),
    ("cs", "CREATE \t STATISTICS qsc_st ON /* qsc1085_cs */ dbo.StatisticsDaily (val);"),
]

TWO_SQL = ("SELECT /* qsc1085_two_%s */ c = COUNT_BIG(*) FROM dbo.qsc_two AS t "
           "JOIN dbo.qsc_two AS u ON u.id = t.id WHERE t.val = %d;")


def as_batch(statement):
    """The statement as its own sp_executesql text, so Query Store keeps it
    as written."""
    return "EXECUTE sys.sp_executesql N'%s';" % _esc(statement)


def build_marked(server, password, R, db, setup, statements, expected,
                 after=(), compat=None):
    """A database whose Query Store holds only queries with a qsc1085_ marker.
    It waits for a probe to be captured first, since Query Store can report
    READ_WRITE a moment before it captures, and then runs the statements once
    (some are DDL that would not run twice)."""
    errors = create_db(server, password, db, compat=compat)
    for batch in setup:
        if not errors:
            out, err = _sqlcmd(server, password, batch, db, timeout=600)
            errors = find_sql_errors(out + "\n" + err)
    if not errors:
        ok, state, errors = query_store_on(server, password, db)
        errors = errors or ([] if ok else ["state " + state])
    if not errors:
        for _ in range(10):
            run_sql(server, password, db,
                    "ALTER DATABASE SCOPED CONFIGURATION CLEAR PROCEDURE_CACHE; "
                    "EXECUTE sys.sp_executesql N'SELECT /* qsc_probe */ c = COUNT_BIG(*) "
                    "FROM sys.types AS t;';")
            rows, _ = query(server, password,
                            "SELECT n = COUNT_BIG(*) FROM sys.query_store_query_text AS t "
                            "WHERE t.query_sql_text LIKE N'%qsc[_]probe */%' "
                            "AND t.query_sql_text NOT LIKE N'%query[_]store%';", db)
            if rows and rows[0][0] != "0":
                break
            time.sleep(1)
        errors = []
        for batch in ["\n".join(["SET NOCOUNT ON;"] + list(statements))] + list(after):
            if not errors:
                out, err = _sqlcmd(server, password, batch, db)
                errors = find_sql_errors(out + "\n" + err)
    if not errors:
        out, err = _sqlcmd(server, password, "EXECUTE sys.sp_query_store_flush_db;", db)
        errors = (find_sql_errors(out + "\n" + err)
                  or freeze_and_purge(server, password, db, "%qsc1085[_]%"))
    found = marked(server, password, db) if not errors else {}
    ok = not errors and len(found) == expected
    R.check("Fixture", "%s built with %d marked queries" % (db, expected), ok,
            "got %s %s" % (sorted(found), errors[:1]))
    return ok


def marked(server, password, db):
    """{marker: query_id} for the queries with a qsc1085_ marker."""
    rows, _ = query(server, password, """
SELECT
    qsq.query_id,
    query_sql_text = REPLACE(REPLACE(REPLACE(qsqt.query_sql_text, CHAR(9), N' '), CHAR(10), N' '), CHAR(13), N' ')
FROM [{db}].sys.query_store_query AS qsq
JOIN [{db}].sys.query_store_query_text AS qsqt
  ON qsqt.query_text_id = qsq.query_text_id;""".format(db=db))
    found = {}
    for row in rows:
        m = re.search(r"qsc1085_([a-z_]+)", "\t".join(row[1:]))
        if m and row[0].isdigit():
            found[m.group(1)] = int(row[0])
    return found


def listed(server, password, db, extra, proc=PROC, home="master"):
    """(query_ids on the removal list, errors) from a report."""
    out, all_text = run_qsc(server, password, db,
                            extra + ", @report_only = 1, @debug = 1",
                            proc=proc, home=home)
    return debug_list(out), find_sql_errors(all_text)


def custom(pattern, dedupe=None):
    text = ", @cleanup_targets = 'custom', @custom_query_filter = N'%s'" % _esc(pattern)
    return text + (", @dedupe_by = '%s'" % dedupe if dedupe else "")


def run_sql(server, password, db, sql):
    out, err = _sqlcmd(server, password, "SET NOCOUNT ON; " + sql, db)
    return find_sql_errors(out + "\n" + err)


def force_first_plan(server, password, db, query_id, more=""):
    return run_sql(server, password, db,
                   "DECLARE @plan_id bigint = (SELECT MIN(qsp.plan_id) FROM sys.query_store_plan AS qsp "
                   "WHERE qsp.query_id = %d); EXECUTE sys.sp_query_store_force_plan "
                   "@query_id = %d, @plan_id = @plan_id%s;" % (query_id, query_id, more))


def wrong_list_tests(server, password, R, major):
    """What goes on the removal list. All reports, so nothing is removed."""
    statements = [as_batch(s) for _, s in MAINTENANCE]
    # An accented letter, a plain one and a digit after the same words.
    for marker, char in (("rng_accent", "NCHAR(233)"), ("rng_letter", "N'b'"),
                         ("rng_digit", "N'1'")):
        statements.append(
            "DECLARE @%s nvarchar(300) = N'SELECT /* qsc1085_%s qsc_r ' + %s + "
            "N' */ c = COUNT_BIG(*) FROM sys.objects AS o;'; "
            "EXECUTE sys.sp_executesql @%s;" % (marker, marker, char, marker))
    statements += [as_batch(TWO_SQL % ("a", 5)), as_batch(TWO_SQL % ("b", 6))]
    for table in ("reset", "sec"):
        for name, value in (("a", 5), ("b", 6)):
            statements.append(as_batch(
                "SELECT /* qsc1085_%s_%s */ m = MAX(t.val) FROM dbo.qsc_%s AS t "
                "JOIN dbo.qsc_%s AS u ON u.id = t.id WHERE t.id < %d;"
                % (table, name, table, table, value)))
    # A new index gives two_a a second plan.
    after = ["CREATE INDEX ix_val ON dbo.qsc_two (val);", as_batch(TWO_SQL % ("a", 5))]
    if not build_marked(server, password, R, WRONG_DB, [WRONG_TABLES_SQL], statements,
                        len(MAINTENANCE) + 9, after=after):
        return
    ids = marked(server, password, WRONG_DB)

    G = "Age limit overflow (#1085)"
    both = {ids["reset_a"], ids["reset_b"]}
    extra = custom("%qsc1085[_]reset%", "none")
    found, errors = listed(server, password, WRONG_DB, extra)
    R.check(G, "without @min_age_days both queries are listed",
            found == both and not errors, "listed %s %s" % (found, errors[:1]))
    for days in (100000, 110000, 2147483647):
        found, errors = listed(server, password, WRONG_DB,
                               extra + ", @min_age_days = %d" % days)
        R.check(G, "@min_age_days = %d lists no new query and raises no error" % days,
                not found and not errors, "listed %s %s" % (found, errors[:1]))

    G = "Maintenance text (#1085)"
    found, errors = listed(server, password, WRONG_DB,
                           ", @cleanup_targets = 'maintenance', @dedupe_by = 'none'")
    R.check(G, "UPDATE StatisticsDaily is not maintenance",
            ids["data"] not in found and not errors, "listed %s %s" % (found, errors[:1]))
    missed = [m for m, _ in MAINTENANCE if m != "data" and ids[m] not in found]
    R.check(G, "two spaces, tabs, line breaks and a bracket still match",
            not missed and len(found - {ids["data"]}) == len(MAINTENANCE) - 1,
            "missed %s, listed %s" % (missed, found))

    G = "Custom filter is LIKE (#1085)"
    for pattern in ("%qsc[_]r [a-z] %", "%qsc[_]r [^a-z] %"):
        rows, errors = query(server, password, """
SELECT qsq.query_id
FROM [{db}].sys.query_store_query AS qsq
JOIN [{db}].sys.query_store_query_text AS qsqt
  ON qsqt.query_text_id = qsq.query_text_id
WHERE qsqt.query_sql_text LIKE N'{like}';""".format(db=WRONG_DB, like=pattern))
        like = {int(r[0]) for r in rows if r and r[0].isdigit()}
        found, more = listed(server, password, WRONG_DB, custom(pattern, "none"))
        R.check(G, "'%s' lists what LIKE shows" % pattern,
                bool(like) and found == like and not errors and not more,
                "LIKE %s, listed %s %s" % (sorted(like), sorted(found), (errors + more)[:1]))

    G = "Protected queries and dedupe counts (#1085)"
    errors = force_first_plan(server, password, WRONG_DB, ids["two_a"])
    rows, _ = query(server, password, """
SELECT
    plans = COUNT_BIG(*),
    forced = SUM(CONVERT(integer, qsp.is_forced_plan))
FROM [{db}].sys.query_store_plan AS qsp
WHERE qsp.query_id = {q};""".format(db=WRONG_DB, q=ids["two_a"]))
    ready = not errors and rows == [["2", "1"]]
    R.check(G, "fixture: a query with two plans, one forced", ready,
            "%s %s" % (rows, errors[:1]))
    if ready:
        found, errors = listed(server, password, WRONG_DB, custom("%qsc1085[_]two[_]%"))
        R.check(G, "a forced query is not a copy, whatever other plans it has",
                not found and not errors, "listed %s %s" % (found, errors[:1]))

    errors = run_sql(server, password, WRONG_DB,
                     "DECLARE @p bigint, @c CURSOR; SET @c = CURSOR LOCAL FAST_FORWARD FOR "
                     "SELECT qsp.plan_id FROM sys.query_store_plan AS qsp WHERE qsp.query_id IN (%d, %d); "
                     "OPEN @c; FETCH NEXT FROM @c INTO @p; WHILE @@FETCH_STATUS = 0 BEGIN "
                     "EXECUTE sys.sp_query_store_reset_exec_stats @plan_id = @p; "
                     "FETCH NEXT FROM @c INTO @p; END;" % (ids["reset_a"], ids["reset_b"]))
    found, more = listed(server, password, WRONG_DB, custom("%qsc1085[_]reset[_]%"))
    R.check(G, "a query with no runtime stats still counts as a copy",
            found == both and not errors and not more,
            "listed %s %s" % (found, (errors + more)[:1]))

    if major < 17:
        R.skip(G, "plan forced for a secondary replica group", "needs SQL Server 2025")
        return
    errors = force_first_plan(server, password, WRONG_DB, ids["sec_a"],
                              ", @replica_group_id = 2")
    R.check(G, "fixture: a plan forced for a secondary replica group", not errors,
            errors[:1])
    found, more = listed(server, password, WRONG_DB, custom("%qsc1085[_]sec[_]%", "none"))
    R.check(G, "a plan forced for a secondary replica group is not listed",
            found == {ids["sec_b"]} and not more, "listed %s %s" % (found, more[:1]))
    found, more = listed(server, password, WRONG_DB, custom("%qsc1085[_]sec[_]%"))
    R.check(G, "nor counted as a copy", not found and not more,
            "listed %s %s" % (found, more[:1]))


def run_copy(server, password, R, proc_text, name, replacements, db, extra):
    """Install a copy of the procedure with pieces of text replaced, each of
    which must be there exactly once, and run it. Returns stdout, both
    streams and the Finished counts."""
    text = proc_text.replace("\r\n", "\n")
    for old, new in replacements:
        if text.count(old) != 1:
            R.check("Install", "generate %s" % name, False, "not found: %r" % old[:60])
            return "", "", None
        text = text.replace(old, new)
    if not install(server, password, TOOLS_140, text.replace(PROC, name), R,
                   "%s into %s" % (name, TOOLS_140)):
        return "", "", None
    out, all_text = run_qsc(server, password, db, extra, proc=name, home=TOOLS_140)
    m = FINISHED.search(out)
    return out, all_text, m.groups() if m else None


def removal_check_tests(server, password, R, proc_text, major):
    """What happens to a query between the list and its removal."""
    G = "Checks before each removal (#1085)"
    setup = [
        "CREATE TABLE dbo.qsc_c (id integer NOT NULL PRIMARY KEY);",
        "CREATE PROCEDURE dbo.qsc_again AS SELECT /* qsc1085_age_again */ c = COUNT_BIG(*) "
        "FROM dbo.qsc_c AS t JOIN dbo.qsc_c AS u ON u.id = t.id;",
        "CREATE TABLE dbo.qsc_p (id integer NOT NULL, val integer NOT NULL);",
        "CREATE PROCEDURE dbo.qsc_replan AS SELECT /* qsc1085_age_replan */ c = COUNT_BIG(*) "
        "FROM dbo.qsc_p AS p WHERE p.val = 5;",
        "CREATE PROCEDURE dbo.qsc_new AS BEGIN SET NOCOUNT ON; DECLARE @n bigint; " +
        " ".join("SELECT @n = COUNT_BIG(*) + %d FROM dbo.qsc_c AS t;" % i for i in range(40)) +
        " END;",
    ]
    statements = ["EXECUTE dbo.qsc_again; EXECUTE dbo.qsc_replan;"]
    for group in ("age_quiet", "force", "hint", "clear"):
        for name in ("a", "b"):
            statements.append(as_batch(
                "SELECT /* qsc1085_%s_%s */ c = COUNT_BIG(*) FROM dbo.qsc_c AS t "
                "JOIN dbo.qsc_c AS u ON u.id = t.id WHERE t.id > 0;" % (group, name)))
    if not build_marked(server, password, R, CHECK_DB, setup, statements, 10):
        return
    db = "[%s]" % CHECK_DB

    # A forced plan or a hint that arrives after every check: SQL Server
    # refuses the removal, and that is a skip, not a failure.
    cases = [("force",
              "    DECLARE @late_plan_id bigint = (SELECT MIN(qsp.plan_id) FROM %s.sys.query_store_plan AS qsp "
              "WHERE qsp.query_id = @query_id);\n"
              "    EXECUTE %s.sys.sp_query_store_force_plan @query_id = @query_id, @plan_id = @late_plan_id;\n"
              % (db, db), "forced plan (Msg 12425)")]
    if major >= 16:
        cases.append(("hint",
                      "    EXECUTE %s.sys.sp_query_store_set_hints @query_id = @query_id, "
                      "@query_hints = N''OPTION(MAXDOP 1)'';\n" % db, "hint (Msg 12456)"))
    for group, inject, label in cases:
        out, all_text, counts = run_copy(
            server, password, R, proc_text, "dbo.sp_QueryStoreCleanup_%s" % group,
            [(REMOVE_CALL, inject + REMOVE_CALL)], CHECK_DB,
            custom("%%qsc1085[_]%s[_]%%" % group, "none"))
        R.check(G, "a %s set as the removal starts counts as skipped" % label,
                counts == ("0", "2", "2", "0", "0")
                and "plan forced or hint set" in all_text,
                "counts %s %s" % (counts, find_sql_errors(all_text)[:1]))

    # The cutoff in seconds, so that a query can be old enough to be listed
    # and then run again before its turn.
    ids = marked(server, password, CHECK_DB)
    time.sleep(8)
    out, all_text, counts = run_copy(
        server, password, R, proc_text, "dbo.sp_QueryStoreCleanup_again",
        [(CUTOFF_DAYS, CUTOFF_SECONDS),
         (LOOP_START, "    EXECUTE %s.dbo.qsc_again;\n"
                      "    CREATE INDEX qsc_ix_p ON %s.dbo.qsc_p (val);\n"
                      "    EXECUTE %s.dbo.qsc_replan;\n\n" % (db, db, db) + LOOP_START)],
        CHECK_DB, custom("%qsc1085[_]age[_]%", "none") + ", @min_age_days = 5")
    left = set(marked(server, password, CHECK_DB))
    R.check(G, "a query that ran again after the list was built, with the same plan or a new one, is skipped",
            counts == ("2", "4", "2", "0", "0") and {"age_again", "age_replan"} <= left
            and not left & {"age_quiet_a", "age_quiet_b"}
            and "ran again after the list was built" in all_text,
            "counts %s, left %s %s" % (counts, sorted(left), find_sql_errors(all_text)[:1]))

    # Query Store cleared under the list: the ids start again at 1.
    on_list = {ids["clear_a"], ids["clear_b"]}
    out, all_text, counts = run_copy(
        server, password, R, proc_text, "dbo.sp_QueryStoreCleanup_clear",
        [(LOOP_START,
          "    ALTER DATABASE %s SET QUERY_STORE CLEAR;\n"
          "    ALTER DATABASE %s SET QUERY_STORE (QUERY_CAPTURE_MODE = ALL);\n"
          "    EXECUTE %s.dbo.qsc_new;\n"
          "    EXECUTE %s.sys.sp_query_store_flush_db;\n\n" % (db, db, db, db) + LOOP_START)],
        CHECK_DB, custom("%qsc1085[_]clear[_]%", "none"))
    now = query_ids(server, password, CHECK_DB)
    R.check(G, "fixture: new queries got the listed query_ids", on_list <= now,
            "listed %s, now %d ids from %s" % (on_list, len(now), min(now or [0])))
    R.check(G, "a new query with a listed query_id is not removed",
            counts == ("0", "2", "2", "0", "0") and len(now) >= 40,
            "counts %s, %d left %s" % (counts, len(now), find_sql_errors(all_text)[:1]))

    # The same, but cleared before the start times of the list are read.
    out, all_text, counts = run_copy(
        server, password, R, proc_text, "dbo.sp_QueryStoreCleanup_early",
        [(START_TIMES,
          "    ALTER DATABASE %s SET QUERY_STORE CLEAR;\n"
          "    ALTER DATABASE %s SET QUERY_STORE (QUERY_CAPTURE_MODE = ALL);\n"
          "    EXECUTE %s.sys.sp_recompile N'dbo.qsc_new';\n"
          "    EXECUTE %s.dbo.qsc_new;\n"
          "    EXECUTE %s.sys.sp_query_store_flush_db;\n\n" % (db, db, db, db, db) + START_TIMES)],
        CHECK_DB, custom("%COUNT_BIG(*) + % FROM dbo.qsc_c AS t%", "none"))
    after = query_ids(server, password, CHECK_DB)
    R.check(G, "nor when Query Store is cleared just after the list is built",
            counts is not None and counts[0] == "0" and int(counts[1]) >= 40
            and len(after & now) >= 40,
            "counts %s, %d of the ids in use %s"
            % (counts, len(after & now), find_sql_errors(all_text)[:1]))


PSP_ONE_SQL = """
SET NOCOUNT ON;
DECLARE @sql nvarchar(200) = N'SELECT /* qsc_psp */ m = MAX(r.pad) FROM dbo.qsc_psp_rows AS r WHERE r.val = @v;';
EXECUTE sys.sp_executesql @sql, N'@v integer', @v = 1500000;
EXECUTE sys.sp_query_store_flush_db;
"""

PSP_TWINS_SQL = """
SET NOCOUNT ON;
ALTER DATABASE SCOPED CONFIGURATION CLEAR PROCEDURE_CACHE;
EXECUTE sys.sp_executesql N'SELECT /* qsc_twin_a */ m = MAX(r.pad) FROM dbo.qsc_psp_rows AS r WHERE r.val = @v;', N'@v integer', @v = 1;
EXECUTE sys.sp_executesql N'SELECT /* qsc_twin_b */ m = MAX(r.pad) FROM dbo.qsc_psp_rows AS r WHERE r.val = @v;', N'@v integer', @v = 1500000;
EXECUTE sys.sp_query_store_flush_db;
"""


def family_tests(server, password, R, proc_text, major):
    """A PSP parent and its variants are one query: protected, too new and
    removed as a whole."""
    G = "PSP families (#1085)"
    if major < 16:
        R.skip(G, "PSP parent and variants", "PSP optimization needs SQL Server 2022 or later")
        return
    errors = create_db(server, password, FAMILY_DB, compat=160)
    if not errors:
        out, err = _sqlcmd(server, password, PSP_TABLE_SQL, FAMILY_DB, timeout=600)
        errors = find_sql_errors(out + "\n" + err)
    if not errors:
        ok, state, errors = query_store_on(server, password, FAMILY_DB)
        errors = errors or ([] if ok else ["state " + state])
    family_sql = """
SELECT
    qsqv.parent_query_id,
    qsqv.query_variant_query_id,
    qsqv.dispatcher_plan_id
FROM [{db}].sys.query_store_query_variant AS qsqv;""".format(db=FAMILY_DB)
    rows = []
    if not errors:
        for _ in range(3):
            errors = run_sql(server, password, FAMILY_DB, PSP_WORKLOAD_SQL)
            rows, _ = query(server, password, family_sql)
            if errors or len(rows) >= 2:
                break
            time.sleep(2)
        errors = errors or freeze_and_purge(server, password, FAMILY_DB, "%qsc[_]psp[_]rows%")
    ok = not errors and len(rows) == 2 and len({r[0] for r in rows}) == 1
    R.check(G, "fixture: one PSP parent with two variants", ok,
            "%s %s" % (rows, errors[:1]))
    if not ok:
        return
    parent, variant, dispatcher = int(rows[0][0]), int(rows[0][1]), int(rows[0][2])
    family = {parent, int(rows[0][1]), int(rows[1][1])}
    extra = custom("%qsc[_]psp[_]rows%", "none")
    db = "[%s]" % FAMILY_DB

    def listed_is(expected, name, proc=PROC, home="master", more=""):
        found, errors = listed(server, password, FAMILY_DB, extra + more, proc=proc, home=home)
        R.check(G, name, found == expected and not errors,
                "listed %s, expected %s %s" % (sorted(found), sorted(expected), errors[:1]))

    listed_is(family, "the whole family is listed")

    hint = ("EXECUTE %s.sys.sp_query_store_set_hints @query_id = %d, "
            "@query_hints = N'OPTION(MAXDOP 1)';" % (db, parent))
    clear_hint = "EXECUTE sys.sp_query_store_clear_hints @query_id = %d;" % parent
    force = ("EXECUTE %s.sys.sp_query_store_force_plan @query_id = %d, @plan_id = %d;"
             % (db, parent, dispatcher))
    unforce = ("EXECUTE sys.sp_query_store_unforce_plan @query_id = %d, @plan_id = %d;"
               % (parent, dispatcher))

    errors = run_sql(server, password, FAMILY_DB, hint)
    listed_is(set(), "a hint on the parent protects its variants")
    errors += run_sql(server, password, FAMILY_DB, clear_hint)
    errors += run_sql(server, password, FAMILY_DB, force)
    listed_is(set(), "a forced dispatcher plan protects the variants")
    errors += run_sql(server, password, FAMILY_DB, unforce)
    errors += force_first_plan(server, password, FAMILY_DB, variant)
    listed_is(set(), "a forced variant protects the parent and the other variant")
    errors += run_sql(server, password, FAMILY_DB,
                      "DECLARE @p bigint = (SELECT MIN(qsp.plan_id) FROM sys.query_store_plan AS qsp "
                      "WHERE qsp.query_id = %d); EXECUTE sys.sp_query_store_unforce_plan "
                      "@query_id = %d, @plan_id = @p;" % (variant, variant))

    for name, inject, undo, counts_expected in (
            ("a hint set on the parent", hint, clear_hint, ("0", "3", "3", "0", "0")),
            ("the dispatcher plan forced", force, unforce, ("0", "3", "2", "1", "0"))):
        out, all_text, counts = run_copy(
            server, password, R, proc_text, "dbo.sp_QueryStoreCleanup_family",
            [(LOOP_START, "    %s\n\n" % inject + LOOP_START)], FAMILY_DB, extra)
        R.check(G, "%s after the list was built keeps the variants" % name,
                counts == counts_expected
                and family <= query_ids(server, password, FAMILY_DB),
                "counts %s %s" % (counts, find_sql_errors(all_text)[:1]))
        errors += run_sql(server, password, FAMILY_DB, undo)
    R.check(G, "fixture: hints and forced plans set and cleared", not errors, errors[:1])
    if not family <= query_ids(server, password, FAMILY_DB):
        return

    # One variant runs again. The cutoff is in seconds.
    time.sleep(12)
    out, all_text, counts = run_copy(
        server, password, R, proc_text, "dbo.sp_QueryStoreCleanup_seconds",
        [(CUTOFF_DAYS, CUTOFF_SECONDS)], FAMILY_DB,
        extra + ", @min_age_days = 10, @report_only = 1")
    listed_is(family, "an idle family is past the age limit",
              "dbo.sp_QueryStoreCleanup_seconds", TOOLS_140, ", @min_age_days = 10")
    errors = run_sql(server, password, FAMILY_DB, PSP_ONE_SQL)
    listed_is(set(), "one variant that is too new keeps the whole family",
              "dbo.sp_QueryStoreCleanup_seconds", TOOLS_140, ", @min_age_days = 10")

    # Two plain queries with the variants' plan shapes, so that plan_hash
    # dedupe lists every variant and nothing lists the parent by itself.
    ok, state, errors = query_store_on(server, password, FAMILY_DB,
                                       options="QUERY_CAPTURE_MODE = ALL")
    errors = errors or run_sql(server, password, FAMILY_DB, PSP_SWITCH_SQL % "OFF")
    if not errors:
        for _ in range(5):
            errors = run_sql(server, password, FAMILY_DB, PSP_TWINS_SQL)
            if errors or len(query_ids(server, password, FAMILY_DB)) >= 5:
                break
            time.sleep(2)
        run_sql(server, password, FAMILY_DB, PSP_SWITCH_SQL % "ON")
    errors = errors or freeze_and_purge(server, password, FAMILY_DB, "%qsc[_]psp[_]rows%")
    everything = query_ids(server, password, FAMILY_DB)
    rows, _ = query(server, password, """
SELECT unmatched = COUNT_BIG(*)
FROM [{db}].sys.query_store_query_variant AS qsqv
JOIN [{db}].sys.query_store_plan AS qsp
  ON qsp.query_id = qsqv.query_variant_query_id
WHERE NOT EXISTS
(
    SELECT 1/0
    FROM [{db}].sys.query_store_plan AS qsp2
    WHERE qsp2.query_plan_hash = qsp.query_plan_hash
    AND   qsp2.query_id NOT IN (SELECT v.query_variant_query_id FROM [{db}].sys.query_store_query_variant AS v)
);""".format(db=FAMILY_DB))
    ok = not errors and len(everything) == 5 and rows == [["0"]]
    R.check(G, "fixture: two twins that share the variants' plan hashes", ok,
            "%d queries, unmatched %s %s" % (len(everything), rows, errors[:1]))
    if not ok:
        return
    extra = custom("%qsc[_]psp[_]rows%", "plan_hash")
    listed_is(everything, "plan_hash dedupe lists the parent with its variants")
    out, all_text = run_qsc(server, password, FAMILY_DB, extra)
    m = FINISHED.search(out)
    R.check(G, "and leaves no empty parent behind",
            m is not None and m.groups() == ("5", "5", "0", "0", "0")
            and not query_ids(server, password, FAMILY_DB),
            "%s %s" % (m.group(0) if m else "no Finished line", find_sql_errors(all_text)[:1]))


EMPTY_DB = "qsc_empty"            # PSP parents with no variants left, 2022+
ALL_DBS += [EMPTY_DB]

# {name: (parameter, aggregate)}. The parameter's name is not part of the
# query_hash, so a and b are copies of each other, d and e are too, and c has
# no copy.
EMPTY_FAMILIES = {
    "a": ("@a", "MAX"),
    "b": ("@b", "MAX"),
    "c": ("@c", "MIN"),
    "d": ("@d", "COUNT_BIG"),
    "e": ("@e", "COUNT_BIG"),
}


def empty_parent_sql(name, values=(1, 1500000, 1, 1500000)):
    parameter, aggregate = EMPTY_FAMILIES[name]
    return "\n".join(
        "EXECUTE sys.sp_executesql N'SELECT /* qsc_empty_%s */ m = %s(r.pad) "
        "FROM dbo.qsc_psp_rows AS r WHERE r.val = %s;', N'%s integer', %s = %d;"
        % (name, aggregate, parameter, parameter, parameter, value)
        for value in values)


def empty_parent_tests(server, password, R, proc_text, major, tools_ok):
    """A PSP parent with no variants left is listed when another query shares
    its query_hash, and never puts that other query on the list."""
    G = "Empty PSP parents (#1207)"
    if major < 16:
        R.skip(G, "PSP parents with no variants left",
               "PSP optimization needs SQL Server 2022 or later")
        return
    clear = "ALTER DATABASE SCOPED CONFIGURATION CLEAR PROCEDURE_CACHE;\n"
    flush = "\nEXECUTE sys.sp_query_store_flush_db;"
    errors = create_db(server, password, EMPTY_DB, compat=160)
    if not errors:
        out, err = _sqlcmd(server, password, PSP_TABLE_SQL, EMPTY_DB, timeout=600)
        errors = find_sql_errors(out + "\n" + err)
    if not errors:
        ok, state, errors = query_store_on(server, password, EMPTY_DB,
                                           options="QUERY_CAPTURE_MODE = ALL")
        errors = errors or ([] if ok else ["state " + state])

    def families():
        """{name: (parent, [variants])} from the catalog."""
        rows, _ = query(server, password, """
SELECT
    family = SUBSTRING(qsqt.query_sql_text, CHARINDEX(N'qsc_empty_', qsqt.query_sql_text) + 10, 1),
    qsqv.parent_query_id,
    qsqv.query_variant_query_id
FROM sys.query_store_query_variant AS qsqv
JOIN sys.query_store_query AS qsq
  ON qsq.query_id = qsqv.parent_query_id
JOIN sys.query_store_query_text AS qsqt
  ON qsqt.query_text_id = qsq.query_text_id;""", EMPTY_DB)
        found = {}
        for name, parent, variant in rows:
            found.setdefault(name, (int(parent), []))[1].append(int(variant))
        return found

    found = {}
    if not errors:
        workload = clear + "\n".join(empty_parent_sql(n) for n in sorted(EMPTY_FAMILIES))
        for _ in range(3):
            errors = run_sql(server, password, EMPTY_DB, workload + flush)
            found = families()
            if errors or (len(found) == 5 and all(len(v) == 2 for _, v in found.values())):
                break
            time.sleep(2)
        errors = errors or freeze_and_purge(server, password, EMPTY_DB, "%qsc[_]psp[_]rows%")
    ok = (not errors and len(found) == 5 and all(len(v) == 2 for _, v in found.values())
          and len(query_ids(server, password, EMPTY_DB)) == 15)
    R.check(G, "fixture: five PSP families of a parent and two variants", ok,
            "%s %s" % (found, errors[:1]))
    if not ok:
        return
    parent = {n: found[n][0] for n in found}
    family = {n: {found[n][0]} | set(found[n][1]) for n in found}
    by_hash = ", @cleanup_targets = 'none', @dedupe_by = 'query_hash'"

    def listed_is(expected, name, extra=by_hash):
        ids, errors = listed(server, password, EMPTY_DB, extra)
        R.check(G, name, ids == expected and not errors,
                "listed %s, expected %s %s" % (sorted(ids), sorted(expected), errors[:1]))

    def change(sql):
        errors = run_sql(server, password, EMPTY_DB, sql)
        if errors:
            R.check(G, "fixture: %s" % sql[:60], False, errors[:1])

    def empty(*names):
        change(" ".join("EXECUTE sys.sp_query_store_remove_query @query_id = %d;" % v
                        for n in names for v in found[n][1]))

    listed_is(family["a"] | family["b"] | family["d"] | family["e"],
              "families with their variants are copies of each other")
    if tools_ok:
        # A copy that never sees a variant, as when they were not flushed.
        # The text filter matches the two parents and not their variants.
        before = query_ids(server, password, EMPTY_DB)
        out, all_text, counts = run_copy(
            server, password, R, proc_text, "dbo.sp_QueryStoreCleanup_blind",
            [(".sys.query_store_query_variant AS qsqv\nOPTION(RECOMPILE);",
              ".sys.query_store_query_variant AS qsqv\nWHERE 1 = 0\nOPTION(RECOMPILE);"),
             ("            WHERE qsqv.parent_query_id = @query_id\n",
              "            WHERE 1 = 0\n")],
            EMPTY_DB, custom("%r.val = @[de]", "query_hash"))
        R.check(G, "parents whose variants are not shown yet count as waiting, and stay",
                counts == ("0", "2", "0", "2", "0")
                and query_ids(server, password, EMPTY_DB) == before,
                "counts %s %s" % (counts, find_sql_errors(all_text)[:1]))
    empty("a")
    listed_is({parent["a"]} | family["d"] | family["e"],
              "an empty parent is listed, and the live family with its hash is not")
    empty("c", "d", "e")
    expected = {parent["a"], parent["d"], parent["e"]}
    listed_is(expected, "two empty parents alone are both listed, one with no twin is not")
    listed_is(expected, "the same with @dedupe_by = 'all'",
              ", @cleanup_targets = 'none', @dedupe_by = 'all'")
    listed_is(set(), "plan_hash dedupe does not list them",
              ", @cleanup_targets = 'none', @dedupe_by = 'plan_hash'")
    listed_is(set(), "a twin that does not match the text filter is no member",
              custom("%qsc[_]empty[_]a%", "query_hash"))
    listed_is({parent["d"], parent["e"]}, "twins that match the text filter are",
              custom("%qsc[_]empty[_][de]%", "query_hash"))
    listed_is(set(), "@min_age_days keeps new ones", by_hash + ", @min_age_days = 1")

    hint = "EXECUTE sys.sp_query_store_set_hints @query_id = %d, @query_hints = N'OPTION(MAXDOP 1)';"
    clear_hint = "EXECUTE sys.sp_query_store_clear_hints @query_id = %d;"
    change(hint % parent["d"])
    listed_is({parent["a"]}, "a protected empty parent is not listed, and is no member")
    change(clear_hint % parent["d"])
    change(hint % parent["b"])
    listed_is({parent["d"], parent["e"]}, "a protected family is no member")
    change(clear_hint % parent["b"])

    before = query_ids(server, password, EMPTY_DB)
    out, all_text = run_qsc(server, password, EMPTY_DB, by_hash + ", @report_only = 1")
    s = summary(out)
    R.check(G, "report: 3 queries to remove, all of them parents",
            s.get("queries_to_remove") == "3" and s.get("psp_parents_to_remove") == "3"
            and not find_sql_errors(all_text) and NULL_WARNING not in all_text,
            "summary %s %s" % (s, find_sql_errors(all_text)[:1]))
    out, all_text = run_qsc(server, password, EMPTY_DB, by_hash)
    m = FINISHED.search(out)
    after = query_ids(server, password, EMPTY_DB)
    R.check(G, "removal takes the empty parents and leaves the live family whole",
            m is not None and m.groups() == ("3", "3", "0", "0", "0")
            and after == before - expected and family["b"] <= after,
            "%s, left %s %s" % (m.group(0) if m else "no Finished line", sorted(after),
                                find_sql_errors(all_text)[:1]))
    R.check(G, "after a removal of only parents, one line says that they need sp_recompile",
            out.count("sp_recompile") == 1
            and out.find("sp_recompile") > out.find("Finished:") >= 0, out[-300:])

    # A query with no variants that shares c's query_hash.
    ok, state, errors = query_store_on(server, password, EMPTY_DB,
                                       options="QUERY_CAPTURE_MODE = ALL")
    errors = errors or run_sql(server, password, EMPTY_DB, PSP_SWITCH_SQL % "OFF")
    twin = empty_parent_sql("c", (1500000, 1500000)).replace("qsc_empty_c", "qsc_empty_twin")
    if not errors:
        for _ in range(5):
            errors = run_sql(server, password, EMPTY_DB, clear + twin + flush)
            if errors or custom_count(server, password, "qsc[_]empty[_]twin"):
                break
            time.sleep(2)
    errors = errors or freeze_and_purge(server, password, EMPTY_DB, "%qsc[_]psp[_]rows%")
    left = query_ids(server, password, EMPTY_DB)
    R.check(G, "fixture: a normal query with an empty parent's hash",
            not errors and len(left) == len(after) + 1 and after <= left,
            "%s %s" % (sorted(left), errors[:1]))
    listed_is({parent["c"]}, "an empty parent is listed for a normal twin, and the twin is not")


def custom_count(server, password, pattern):
    """Queries in the empty-parent database whose text has the pattern."""
    rows, _ = query(server, password,
                    "SELECT n = COUNT_BIG(*) FROM sys.query_store_query_text AS t "
                    "WHERE t.query_sql_text LIKE N'%%%s */%%' "
                    "AND t.query_sql_text NOT LIKE N'%%query[_]store%%';" % pattern, EMPTY_DB)
    return int(rows[0][0]) if rows else 0


# ---------------------------------------------------------------------------
# What the built-in targets match (#1200), in a database of its own
# ---------------------------------------------------------------------------

TEXT_DB = "qsc_text"
ALL_DBS += [TEXT_DB]

TEXT_SETUP = [
    "SET NOCOUNT ON; CREATE TABLE dbo.qsc_t (id integer NOT NULL PRIMARY KEY, val integer NOT NULL); "
    "INSERT dbo.qsc_t (id, val) VALUES (1, 1), (2, 2); "
    "CREATE TABLE dbo.sysqsc (id integer NOT NULL); "
    "CREATE TYPE dbo.[qsc)DBCC x] FROM integer;",
    "CREATE PARTITION FUNCTION qsc_pf (integer) AS RANGE RIGHT FOR VALUES (10); "
    "CREATE PARTITION SCHEME qsc_ps AS PARTITION qsc_pf ALL TO ([PRIMARY]); "
    "CREATE TABLE dbo.qsc_p (id integer NOT NULL CONSTRAINT qsc_pk PRIMARY KEY) ON qsc_ps (id); "
    "INSERT dbo.qsc_p (id) VALUES (1), (11);",
    "CREATE SCHEMA [system];",
    "CREATE SCHEMA sysx;",
    "CREATE SCHEMA [my sys];",
    "CREATE SCHEMA [x sys];",
    "CREATE TABLE [system].t (id integer NOT NULL); CREATE TABLE sysx.t (id integer NOT NULL); "
    "CREATE TABLE [my sys].t (id integer NOT NULL); CREATE TABLE [x sys].t (id integer NOT NULL);",
]

# (marker, is a system query, what follows the marker)
SYSTEM_TEXTS = [
    ("s_plain", True, "FROM sys.objects AS o"),
    ("s_lower", True, "from sys.objects AS o"),
    ("s_bracket", True, "FROM [sys].[objects] AS o"),
    ("s_spaces", True, "FROM   sys.objects AS o"),
    ("s_tab", True, "FROM\tsys.objects AS o"),
    ("s_lf", True, "FROM\nsys.objects AS o"),
    ("s_crlf", True, "FROM\r\n    sys.objects AS o"),
    ("s_mix_bracket", True, "FROM \t\r\n \t [sys].[objects] AS o"),
    ("s_second", True, "FROM  dbo.qsc_t AS t WHERE EXISTS (SELECT 1/0 FROM\n\t[sys].objects AS o)"),
    ("n_dbo", False, "FROM dbo.sysqsc AS o"),
    ("n_dbo_spaces", False, "FROM   dbo.sysqsc AS o"),
    ("n_system", False, "FROM [system].t AS o"),
    ("n_system_spaces", False, "FROM  [system].t AS o"),
    ("n_sysx", False, "FROM sysx.t AS o"),
    ("n_sysx_spaces", False, "FROM \n sysx.t AS o"),
    ("n_my_sys", False, "FROM [my sys].t AS o"),
    ("n_my_sys_spaces", False, "FROM  [my sys].t AS o"),
    ("n_x_sys", False, 'FROM "x sys".t AS o'),
    ("n_x_sys_spaces", False, 'FROM  "x sys".t AS o'),
    ("n_join", False, "FROM  dbo.qsc_t AS t JOIN sys.objects AS o ON o.object_id = t.id"),
]

# (marker, parameter list, statement). None is maintenance: the words only come
# later in the text, or in a string, a comment or a name.
APPLICATION_TEXTS = [
    ("q_select", "@p int", "SELECT /* %s */ c = ABS(t.id) FROM dbo.qsc_t AS t WHERE t.id = @p;"),
    ("q_insert", "@p int",
     "INSERT dbo.sysqsc (id) SELECT ABS(t.id)/* %s )ALTER TABLE x */ FROM dbo.qsc_t AS t WHERE t.id = @p;"),
    ("q_nested", "@p decimal(10,2),@b nvarchar(max)",
     "SELECT /* %s (x)UPDATE STATISTICS x */ c = COUNT_BIG(*) FROM dbo.qsc_t AS t WHERE t.id = @p;"),
    ("q_string", "@p int",
     "SELECT /* %s */ c = N')ALTER TABLE x', t.id FROM dbo.qsc_t AS t WHERE t.id = @p;"),
    ("q_list_string", "@p varchar(30) = ')ALTER TABLE x'",
     "SELECT /* %s */ m = MAX(t.id) FROM dbo.qsc_t AS t WHERE t.id = @p;"),
    ("q_list_comment", "@p int /*)DBCC x*/",
     "SELECT /* %s */ m = MIN(t.id) FROM dbo.qsc_t AS t WHERE t.id = @p;"),
    ("q_list_name", "@p dbo.[qsc)DBCC x]",
     "SELECT /* %s */ m = SUM(t.id) FROM dbo.qsc_t AS t WHERE t.id = @p;"),
]

# (marker, is maintenance, parameter list, statement). Query Store keeps these
# without their parameter list. It stores its own (Dummy int) in front of an
# ALTER TABLE that adds a persisted computed column.
MAINTENANCE_TEXTS = [
    ("p_alter", True, "@p int", "ALTER TABLE /* %s */ dbo.qsc_t REBUILD;"),
    ("p_nested", True, "@p decimal(10,2),@b nvarchar(max)",
     "UPDATE STATISTICS /* %s */ dbo.qsc_t WITH FULLSCAN;"),
    ("p_partition", True, "@p int",
     "ALTER INDEX qsc_pk ON /* %s */ dbo.qsc_p REBUILD PARTITION = @p;"),
    ("p_persisted", True, "@p int",
     "ALTER TABLE dbo.qsc_t ADD c1 AS /* %s */ (val + 1) PERSISTED;"),
    ("p_persisted_spaces", True, "@p decimal(10,2),@b nvarchar(max)",
     "ALTER  \n TABLE dbo.qsc_t ADD c2 AS /* %s */ (val + 2) PERSISTED;"),
    ("p_comment_front", True, "@p int",
     "/* front */ ALTER TABLE /* %s */ dbo.qsc_t REBUILD WITH (MAXDOP = 1);"),
    ("r_comment_between", False, "@p int", "ALTER /* %s */ TABLE dbo.qsc_t REBUILD;"),
]


def text_match_tests(server, password, R):
    """The system patterns, and texts sent with parameters. Reports
    only, so nothing is removed."""
    statements = ["SET QUOTED_IDENTIFIER ON;"]
    statements += [as_batch("SELECT /* qsc1085_%s */ c = COUNT_BIG(*) %s;" % (m, tail))
                   for m, _, tail in SYSTEM_TEXTS]
    sent = ([(m, False, params, text) for m, params, text in APPLICATION_TEXTS] +
            MAINTENANCE_TEXTS)
    for marker, _, params, statement in sent:
        statements.append("EXECUTE sys.sp_executesql N'%s', N'%s', @p = 1%s;"
                          % (_esc(statement % ("qsc1085_" + marker)), _esc(params),
                             ", @b = N'b'" if "@b" in params else ""))
    if not build_marked(server, password, R, TEXT_DB, TEXT_SETUP, statements,
                        len(SYSTEM_TEXTS) + len(sent)):
        return
    ids = marked(server, password, TEXT_DB)

    G = "Built-in targets (#1200)"
    rows, _ = query(server, password,
                    "SELECT n = COUNT_BIG(*) FROM [%s].sys.query_store_query_text AS t "
                    "WHERE t.query_sql_text LIKE N'(%%@%%';" % TEXT_DB)
    R.check(G, "only the application texts keep their parameter list",
            rows == [[str(len(APPLICATION_TEXTS))]], str(rows))
    rows, _ = query(server, password,
                    "SELECT n = COUNT_BIG(*) FROM [%s].sys.query_store_query_text AS t "
                    "WHERE t.query_sql_text LIKE N'(Dummy int)ALTER%%';" % TEXT_DB)
    R.check(G, "fixture: two texts start with (Dummy int)ALTER", rows == [["2"]], str(rows))
    for target, texts in (("system", [t[:2] for t in SYSTEM_TEXTS]),
                          ("maintenance", [t[:2] for t in sent])):
        found, errors = listed(server, password, TEXT_DB,
                               ", @cleanup_targets = '%s', @dedupe_by = 'none'" % target)
        for marker, wanted in texts:
            R.check(G, "%s %s %s" % (target, "matches" if wanted else "does not match", marker),
                    (ids[marker] in found) == wanted and not errors, str(errors[:1]))
        R.check(G, "%s lists nothing else" % target,
                found <= {ids[m] for m, _ in texts} and not errors, "listed %s" % found)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--server", default="SQL2025")
    ap.add_argument("--password", default="L!nt0044")
    ap.add_argument("--proc-file", default=DEFAULT_PROC_FILE,
                    help="procedure script to test (default: the repo copy)")
    args = ap.parse_args()
    server, password = args.server, args.password
    started = time.time()

    with open(args.proc_file, encoding="utf-8-sig") as f:
        proc_text = f.read()

    print("Running sp_QueryStoreCleanup assertion tests against %s..." % server)
    print("Procedure: %s" % args.proc_file)
    print()

    rows, _ = query(server, password,
                    "SELECT major = CONVERT(integer, SERVERPROPERTY('ProductMajorVersion'));")
    major = int(rows[0][0]) if rows and rows[0][0].isdigit() else 0

    R = Results()
    try:
        if not install(server, password, "master", proc_text, R, "into master"):
            raise SystemExit(1)
        help_tests(server, password, R)

        # SQL Server 2016 stops at compat 130, and its tools database with it.
        tools_ok = not create_db(server, password, TOOLS_140,
                                 compat=min(140, major * 10))
        tools_ok = tools_ok and install(server, password, TOOLS_140, proc_text, R,
                                        "into %s" % TOOLS_140)

        if build_dupes(server, password, R) and build_noqs(server, password, R):
            parameter_tests(server, password, R)
            report_tests(server, password, R)
            permission_tests(server, password, R)
            case_tests(server, password, R)
            state_tests(server, password, R, proc_text, tools_ok)
            if tools_ok:
                compat_tests(server, password, R, major, proc_text)
            forced_plan_and_removal_tests(server, password, R)
            if tools_ok:
                msg12402_tests(server, password, R, proc_text)
                late_protection_tests(server, password, R, proc_text, major)
            no_plan_age_tests(server, password, R)
        if build_readonly(server, password, R):
            readonly_tests(server, password, R)
        age_tests(server, password, R)
        state_rights_tests(server, password, R, proc_text, tools_ok, major)
        psp_tests(server, password, R, major)
        oppo_tests(server, password, R, major)
        wrong_list_tests(server, password, R, major)
        text_match_tests(server, password, R)
        if tools_ok:
            removal_check_tests(server, password, R, proc_text, major)
            family_tests(server, password, R, proc_text, major)
        empty_parent_tests(server, password, R, proc_text, major, tools_ok)
    finally:
        out, err = _sqlcmd(server, password,
                           "SET NOCOUNT ON; " + " ".join(drop_db_sql(db) for db in ALL_DBS) +
                           " IF USER_ID(N'%s') IS NOT NULL DROP USER [%s];"
                           " IF SUSER_ID(N'%s') IS NOT NULL DROP LOGIN [%s];"
                           % ((VIEWER_LOGIN,) * 4))
        R.check("Fixture", "scratch databases dropped",
                not find_sql_errors(out + "\n" + err), "cleanup failed")

    for item in R.items:
        detail = ("  (%s)" % item["detail"]) if item["detail"] and item["status"] != "PASS" else ""
        print("  [%s] %s: %s%s" % (item["status"], item["group"], item["name"], detail))

    print()
    print("Total: %d passed, %d failed, %d skipped (%.0f s)"
          % (R.count("PASS"), R.count("FAIL"), R.count("SKIP"), time.time() - started))

    if R.count("FAIL"):
        print()
        print("FAILED TESTS:")
        for item in R.items:
            if item["status"] == "FAIL":
                print("  %s: %s  (%s)" % (item["group"], item["name"], item["detail"]))
        sys.exit(1)

    print("All tests passed!")


if __name__ == "__main__":
    main()
