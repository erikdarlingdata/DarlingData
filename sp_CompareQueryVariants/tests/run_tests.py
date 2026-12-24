"""
sp_CompareQueryVariants test harness
====================================
sp_CompareQueryVariants runs a query and its rewrites (the rows of #variants),
checks each rewrite's results against the original's, and times them. A wrong
"yes" in results_match sends someone off to ship a rewrite that returns
different data, so the cases here try to make the comparison say "yes" when it
should not, and check that a real match still says "yes".

For every case the harness builds a #variants table, runs the procedure from a
scratch database it creates (the procedure itself lives in master, as it does
in the CI install), and asserts on the rows the procedure returns. The scratch
database is dropped at the end, even when a case fails.

Usage:
    python run_tests.py [--server SQL2022] [--password PASSWORD] [--only SUBSTR] [--verbose]

Environment (same contract as the other harnesses): SQLCMD_BIN names the
sqlcmd binary (default: sqlcmd on PATH) and SQLCMD_CONN_ARGS holds extra
connection arguments, e.g. "-C -N disable".

Exits 1 if any assertion fails.
"""

import argparse
import atexit
import datetime
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import uuid

HERE = os.path.dirname(os.path.abspath(__file__))
PROC_FILE = os.path.join(HERE, "..", "sp_CompareQueryVariants.sql")
WORKDIR = tempfile.mkdtemp(prefix="cqv_tests_")
atexit.register(lambda: shutil.rmtree(WORKDIR, ignore_errors=True))

DB = "cqv_test_db"

COLUMNS = [
    "variant_id", "variant_name", "results_match", "types_match",
    "type_differences", "control_caught", "original_repeats",
    "result_rows", "missing_rows", "extra_rows", "counts_differ",
    "difference_summary", "difference_sample",
    "order_matches",
    "cpu_ms_avg", "cpu_ms_min", "cpu_ms_median", "cpu_ms_max",
    "duration_ms_avg", "duration_ms_min", "duration_ms_median",
    "duration_ms_max", "duration_vs_original",
    "memory_granted_mb", "memory_used_mb", "dop", "threads", "top_waits",
    "query_plan", "plan_type", "error_message",
]

# The second result set, one row for each timed run.
RUN_COLUMNS = [
    "variant_id", "variant_name", "run", "run_order", "cpu_ms", "duration_ms",
    "memory_granted_mb", "memory_used_mb", "dop", "threads", "top_waits",
]

# Three rows with a duplicate, one string column with a case and a trailing
# space to lose, and one numeric column.
def sel(rows):
    """A query over literal rows. The column types are fixed wide enough that
    a variant's longer string or bigger number is captured as it is, never
    truncated or rounded into the original's column."""
    return ("SELECT id = v.id, name = CONVERT(varchar(20), v.name), "
            "amount = CONVERT(decimal(9, 2), v.amount) "
            "FROM (VALUES {}) AS v (id, name, amount)".format(rows))


BASE = sel("(1, 'Alpha', 10.5), (2, 'beta', 20.25), (2, 'beta', 20.25)")

TEMP_ORIGINAL = ("CREATE TABLE #w (a integer NOT NULL, b varchar(10) NULL); "
                 "INSERT #w VALUES (1, 'x'), (2, NULL), (3, 'z'); "
                 "SELECT w.a, w.b FROM #w AS w;")

HEAVY = ("SELECT total = SUM(CONVERT(bigint, c1.n) * c2.n) "
         "FROM (SELECT TOP (2000) n = c.column_id FROM sys.all_columns AS c) AS c1 "
         "CROSS JOIN (SELECT TOP (2000) n = c.column_id FROM sys.all_columns AS c) AS c2 "
         "OPTION (MAXDOP 1)")

WAITED = ("WAITFOR DELAY '00:00:00.200'; "
          "SELECT total = COUNT_BIG(*) FROM sys.all_columns AS c;")


# ------------------------------------------------------------------ sqlcmd plumbing

def sqlcmd_prefix():
    return [os.environ.get("SQLCMD_BIN", "sqlcmd")] + shlex.split(
        os.environ.get("SQLCMD_CONN_ARGS", ""))


def run_file(server, password, path, database="master"):
    """Run a .sql file through sqlcmd. Returns stdout and stderr together."""
    cmd = [*sqlcmd_prefix(), "-S", server, "-U", "sa", "-P", password,
           "-d", database, "-i", path, "-s", "|", "-h", "-1"]
    r = subprocess.run(cmd, capture_output=True, timeout=600)
    out = (r.stdout or b"").decode("utf-8", errors="replace")
    err = (r.stderr or b"").decode("utf-8", errors="replace")
    return out + "\n" + err


def run_sql(server, password, sql, name="batch.sql", database="master"):
    path = os.path.join(WORKDIR, name)
    with open(path, "w", encoding="utf-8-sig") as f:
        f.write(sql)
    return run_file(server, password, path, database)


def q(text):
    """A T-SQL string literal."""
    return "N'" + text.replace("'", "''") + "'"


def parse_rows(out):
    """The procedure's final result set: lines with 31 | separated fields."""
    return parse_result(out, COLUMNS)


def parse_result(out, columns):
    rows = []
    for line in out.splitlines():
        parts = line.split("|")
        if len(parts) != len(columns):
            continue
        rows.append(dict(zip(columns, [p.strip() for p in parts])))
    return rows


def number(value):
    try:
        return float(value)
    except (TypeError, ValueError):
        return None


# ------------------------------------------------------------------ cases

class Case:
    def __init__(self, name, variants, setup="", params="", checks=None,
                 message=None, pre_exec="", no_result=False, absent=None):
        self.name = name
        self.variants = variants  # list of (id, name, sql)
        self.setup = setup
        self.params = params
        self.checks = checks or []
        self.message = message  # text expected in the raw output
        self.pre_exec = pre_exec  # T-SQL that runs just before the procedure
        self.no_result = no_result  # the procedure must return no result set
        self.absent = absent  # text that must not be in the raw output


# The scratch database is made again for every run, and can get another
# database_id. SQL Server then reuses the cached plan of a batch with the same
# text and fails with Msg 615, so the text is different in every run.
RUN_ID = uuid.uuid4()


def build_sql(case):
    # A name of None goes in as NULL.
    values = ",\n".join(
        "({}, {}, {})".format(i, "NULL" if n is None else q(n), q(s))
        for (i, n, s) in case.variants)
    return """/* {run_id} */
SET NOCOUNT ON;
USE [{db}];
{setup}
CREATE TABLE #variants
(
    variant_id integer NOT NULL,
    variant_name nvarchar(100) NULL,
    variant_sql nvarchar(max) NOT NULL
);
INSERT #variants (variant_id, variant_name, variant_sql)
VALUES
{values};
{pre_exec}
EXECUTE dbo.sp_CompareQueryVariants{params};
""".format(run_id=RUN_ID, db=DB, setup=case.setup, values=values,
           pre_exec=case.pre_exec,
           params=(" " + case.params) if case.params else "")


class Results:
    def __init__(self, verbose):
        self.passed = 0
        self.failed = 0
        self.verbose = verbose

    def check(self, label, ok, detail=""):
        if ok:
            self.passed += 1
            if self.verbose:
                print("  PASS  " + label)
        else:
            self.failed += 1
            print("  FAIL  {} {}".format(label, detail))


def by_id(rows):
    return {int(r["variant_id"]): r for r in rows}


def mismatch(variant_id):
    """The variant reports NO and the numbers say why: some difference."""
    def check(rows):
        r = by_id(rows).get(variant_id)
        if r is None:
            return False, "variant {} missing from results".format(variant_id)
        ok = r["results_match"] == "NO"
        return ok, "results_match={!r}".format(r["results_match"])
    return "variant {} reports a mismatch".format(variant_id), check


def matches(variant_id, types="yes"):
    """The values match, and so do the types (or the types were not checked,
    for a variant that can't be described)."""
    def check(rows):
        r = by_id(rows).get(variant_id)
        if r is None:
            return False, "variant {} missing from results".format(variant_id)
        ok = (r["results_match"] == "yes" and r["types_match"] == types
              and r["missing_rows"] == "0"
              and r["extra_rows"] == "0" and r["counts_differ"] == "0")
        return ok, "row={}".format(r)
    return "variant {} reports a match, types_match {}".format(
        variant_id, types), check


def types_differ(variant_id, *fragments):
    """The values match after conversion but the types do not: never yes."""
    def check(rows):
        r = by_id(rows).get(variant_id)
        if r is None:
            return False, "variant {} missing from results".format(variant_id)
        ok = (r["results_match"] == "types differ" and r["types_match"] == "NO"
              and all(f in r["type_differences"] for f in fragments))
        return ok, "row={}".format(r)
    return "variant {} reports types differ ({})".format(
        variant_id, ", ".join(fragments)), check


def order_is(variant_id, results_match, order_matches):
    """The @check_order answer: what results_match and order_matches say."""
    def check(rows):
        r = by_id(rows).get(variant_id)
        if r is None:
            return False, "variant {} missing from results".format(variant_id)
        ok = (r["results_match"] == results_match
              and r["order_matches"] == order_matches)
        return ok, "row={}".format(r)
    return "variant {} reports results_match {}, order_matches {}".format(
        variant_id, results_match, order_matches), check


def control_is(value):
    def check(rows):
        seen = sorted({r["control_caught"] for r in rows})
        return seen == [value], "control_caught values={}".format(seen)
    return "control_caught is {}".format(value), check


def values_match(variant_id):
    """The values match and no type difference is reported. types_match is
    'not checked' when the client is not told about json and vector."""
    def check(rows):
        r = by_id(rows).get(variant_id)
        if r is None:
            return False, "variant {} missing from results".format(variant_id)
        ok = (r["results_match"] == "yes"
              and r["types_match"] in ("yes", "not checked")
              and r["missing_rows"] == "0"
              and r["extra_rows"] == "0" and r["counts_differ"] == "0")
        return ok, "row={}".format(r)
    return "variant {} reports the same values".format(variant_id), check


def json_vector_cases():
    """json and vector exist from SQL Server 2025 (#1020)."""
    cases = []

    doc = "SELECT id = v.id, j = CONVERT(json, v.j) FROM (VALUES (1, N'{}'), (2, N'{}'), (3, NULL)) AS v (id, j)"
    original = doc.format('{"a":1}', '{"b":"x"}')
    rewrites = [(1, "original", original),
                (2, "other whitespace", doc.format('{ "a" : 1 }', '{"b":"x"}')),
                (3, "other case", doc.format('{"a":1}', '{"b":"X"}')),
                (4, "trailing space", doc.format('{"a":1}', '{"b":"x "}'))]
    cases.append(Case(
        "json with @result_columns: equal and different rewrites",
        rewrites,
        params="@result_columns = N'id integer NULL, j json NULL', @check_order = 1",
        checks=[control_is("yes"), values_match(2), mismatch(3), mismatch(4)]))

    # sqlcmd is not told about the json type, so the original's json column is
    # described as nvarchar(max) and can't be captured.
    cases.append(Case(
        "json without @result_columns: the message says to pass the column as json",
        rewrites,
        message="with that column as json",
        no_result=True))

    cases.append(Case(
        "json against nvarchar(max): not reported as a type difference by a client that can't see json",
        [(1, "original", "SELECT j = CONVERT(json, N'{\"a\":1}')"),
         (2, "text", "SELECT j = CONVERT(nvarchar(max), N'{\"a\":1}')")],
        params="@result_columns = N'j json NULL'",
        checks=[values_match(2)]))

    vec = ("SELECT v = CONVERT(vector(2), N'{}') "
           "UNION ALL SELECT CONVERT(vector(2), N'[3,4]')")
    vectors = [(1, "original", vec.format("[1000.00006103515625,1]")),
               (2, "same", vec.format("[1000.00006103515625,1]")),
               (3, "other", vec.format("[1000.00006103515625,2]")),
               # the next float up, which has the same 8-digit text
               (4, "next float", vec.format("[1000.0001220703125,1]"))]
    cases.append(Case(
        "vector with @result_columns: equal and different rewrites",
        vectors,
        params="@result_columns = N'v vector(2) NULL', @check_order = 1",
        checks=[control_is("yes"), values_match(2), mismatch(3), mismatch(4)]))

    both = "SELECT id = CONVERT(bigint, 1), j = CONVERT(json, N'{{\"a\":1}}'), v = CONVERT(vector(2), N'[{},1]')"
    cases.append(Case(
        "verdict: json and vector stay in a list whose other column is replaced",
        [(1, "original", both.format("1000.00006103515625")),
         (2, "same", both.format("1000.00006103515625")),
         (3, "next float", both.format("1000.0001220703125"))],
        params="@result_columns = N'id integer NULL, j json NULL, v vector(2) NULL'",
        checks=[control_is("yes"), values_match(2), mismatch(3)],
        message="used instead. id: int in the list, bigint in the original"))

    cases.append(Case(
        "vector without @result_columns: equal and different rewrites",
        vectors[:3],
        checks=[control_is("yes"), values_match(2), mismatch(3)]))

    return cases


def string_cases():
    """String columns are compared as nvarchar sized from the column (#1055),
    so these hold short, full-length and over-4000 values."""
    cases = []

    select = "SELECT vc = {}, ch = {}, nv = {}, nc = {}, sn = {} FROM dbo.cqv_str AS s"
    cols = ["s.vc", "s.ch", "s.nv", "s.nc", "s.sn"]

    def changed(column, value):
        out = list(cols)
        out[column] = "CASE WHEN s.id = 1 THEN {} ELSE s.{} END".format(
            value, cols[column][2:])
        return select.format(*out)

    original = select.format(*cols)
    variants = [(1, "original", original), (2, "same", original)]
    wrong = [("varchar case", 0, "'AbC'"),
             ("varchar accent", 0, "'\u00e1bc'"),
             ("varchar trailing space", 0, "'abc '"),
             ("char case", 1, "'AbC'"),
             ("nvarchar accent", 2, "N'\u00e1bc'"),
             ("nvarchar trailing space", 2, "N'abc '"),
             ("nchar case", 3, "N'AbC'"),
             ("sysname trailing space", 4, "N'abc '"),
             ("NULL for an empty varchar", 0, "NULL"),
             ]
    for name, column, value in wrong:
        variants.append((len(variants) + 1, name, changed(column, value)))
    empty = len(variants) + 1
    variants.append((empty, "empty string for NULL",
                     "SELECT vc = s.vc, ch = s.ch, nv = ISNULL(s.nv, N''), nc = s.nc, "
                     "sn = s.sn FROM dbo.cqv_str AS s"))
    cases.append(Case(
        "short string columns compare exactly",
        variants,
        setup=("CREATE TABLE dbo.cqv_str (id integer NOT NULL, vc varchar(10) NULL, "
               "ch char(5) NULL, nv nvarchar(10) NULL, nc nchar(5) NULL, sn sysname NULL);\n"
               "INSERT dbo.cqv_str VALUES (1, 'abc', 'abc', N'abc', N'abc', N'abc'), "
               "(2, '', '', NULL, N'', N'x');"),
        checks=[control_is("yes"), matches(2)]
        + [mismatch(i) for i in range(3, empty + 1)]))

    # Every column is full, and each rewrite changes only the last character,
    # so a size that cut the value short would report a match.
    wide = ["a", "b", "c", "d", "e"]
    wide_select = "SELECT {} FROM dbo.cqv_wide AS w"
    original = wide_select.format(", ".join("w." + c for c in wide))
    variants = [(1, "original", original), (2, "same", original)]
    for column in wide:
        out = ["w." + c for c in wide]
        out[wide.index(column)] = (
            "{0} = CASE WHEN w.id = 1 THEN STUFF(w.{0}, LEN(w.{0}), 1, '~') "
            "ELSE w.{0} END".format(column))
        variants.append((len(variants) + 1, "last character of " + column,
                         wide_select.format(", ".join(out))))
    cases.append(Case(
        "full-length and over-4000 string columns compare to the last character",
        variants,
        setup=("CREATE TABLE dbo.cqv_wide (id integer NOT NULL, a varchar(4000) NULL, "
               "b varchar(8000) NULL, c nvarchar(4000) NULL, d nvarchar(4000) NULL, "
               "e varchar(max) NULL);\n"
               "INSERT dbo.cqv_wide SELECT x.i, "
               "LEFT(REPLICATE(CONVERT(varchar(max), NEWID()), 112), 4000), "
               "LEFT(REPLICATE(CONVERT(varchar(max), NEWID()), 223), 8000), "
               "LEFT(REPLICATE(CONVERT(nvarchar(max), NEWID()), 112), 4000), "
               "LEFT(REPLICATE(CONVERT(nvarchar(max), NEWID()), 112), 4000), "
               "REPLICATE(CONVERT(varchar(max), NEWID()), 300) "
               "FROM (VALUES (1), (2), (3)) AS x (i);"),
        checks=[control_is("yes"), matches(2)]
        + [mismatch(i) for i in range(3, len(variants) + 1)]))

    return cases


def utf8_cases():
    """UTF-8 collations exist from SQL Server 2019. A 4-byte character takes
    two UTF-16 units, so these columns are full of them."""
    face = "NCHAR(55357) + NCHAR(56832)"
    other = "NCHAR(55357) + NCHAR(56833)"
    table = "SELECT s = u.s FROM dbo.cqv_utf8 AS u"
    last = ("SELECT s = CONVERT(varchar(8), CASE WHEN u.id = 1 THEN {} ELSE u.s END "
            "COLLATE Latin1_General_100_CI_AS_SC_UTF8) FROM dbo.cqv_utf8 AS u")
    return [Case(
        "UTF-8 varchar full of 4-byte characters compares to the last one",
        [(1, "original", table),
         (2, "same", table),
         (3, "other last character", last.format(face + " + " + other))],
        setup=("CREATE TABLE dbo.cqv_utf8 (id integer NOT NULL, "
               "s varchar(8) COLLATE Latin1_General_100_CI_AS_SC_UTF8 NULL);\n"
               "INSERT dbo.cqv_utf8 VALUES (1, {0} + {0}), (2, N'abcdefgh');".format(face)),
        checks=[control_is("yes"), matches(2), mismatch(3)])]


def says(variant_id, **expected):
    """The named columns have these values; a value that starts with ~ only
    has to be in the column."""
    def check(rows):
        r = by_id(rows).get(variant_id)
        if r is None:
            return False, "variant {} missing from results".format(variant_id)
        ok = all(v[1:] in r[k] if v.startswith("~") else r[k] == v
                 for k, v in expected.items())
        return ok, "row={}".format(r)
    return "variant {} says {}".format(variant_id, expected), check


def repeats_is(value):
    def check(rows):
        seen = sorted({r["original_repeats"] for r in rows})
        return seen == [value], "original_repeats values={}".format(seen)
    return "original_repeats is {}".format(value), check


def verdict_cases():
    """The verdict says what it knows, and why (#1181)."""
    cases = []
    used = "the original's own types are used instead"
    unchecked = "~the original could not be described"
    temp = "CREATE TABLE #o (x integer NULL); INSERT #o VALUES (1); "

    # ---- original_repeats
    cases.append(Case(
        "verdict: an original that repeats, and one with no rows",
        [(1, "original", BASE), (2, "same", BASE),
         (3, "another", sel("(1, 'Alpha', 10.5)"))],
        params="@check_order = 1",
        checks=[repeats_is("yes"), matches(2), mismatch(3)],
        absent="did not return the same rows"))
    cases.append(Case(
        "verdict: an original with no rows repeats",
        [(1, "original", "SELECT id = 1 WHERE 1 = 0")],
        checks=[repeats_is("yes")]))
    for label, query in (
            ("NEWID()", "SELECT g = NEWID()"),
            ("another number of the same row",
             "SELECT a = 1 FROM dbo.cqv_grow AS g; INSERT dbo.cqv_grow VALUES (1);"),
            ("rows that only the later run has",
             "SELECT g.i FROM dbo.cqv_grow AS g WHERE g.i > 1; "
             "INSERT dbo.cqv_grow VALUES (2);")):
        cases.append(Case(
            "verdict: an original that does not repeat, " + label,
            [(1, "original", query), (2, "its own copy", query)],
            setup=("DROP TABLE IF EXISTS dbo.cqv_grow; "
                   "CREATE TABLE dbo.cqv_grow (i integer NOT NULL); "
                   "INSERT dbo.cqv_grow VALUES (1);"),
            params="@runs = 1",
            checks=[repeats_is("NO"), mismatch(2)],
            message="may not be the rewrite's fault"))

    # The rows fit the capture table, but the comparison adds a length to
    # each string, and that row is too wide.
    many = "SELECT {} FROM (VALUES (1), (2)) AS v (i)".format(", ".join(
        "c{} = CONVERT(varchar(30), REPLICATE('x', 24 + v.i))".format(i)
        for i in range(1, 301)))
    cases.append(Case(
        "verdict: a comparison that fails leaves original_repeats not checked",
        [(1, "original", many)],
        checks=[control_is("NO"), repeats_is("not checked")],
        message="returns the same rows when it runs again"))

    # ---- @result_columns against the original's own types
    cases.append(Case(
        "verdict: a listed type narrower than the original's is replaced",
        [(1, "original", "SELECT id = 1, x = CONVERT(decimal(2, 1), 1.5)"),
         (2, "integer", "SELECT id = 1, x = CONVERT(integer, 1)"),
         (3, "same", "SELECT id = 1, x = CONVERT(decimal(2, 1), 1.5)")],
        params="@result_columns = N'id integer NULL, price integer NULL'",
        checks=[says(2, results_match="NO", types_match="NO"), matches(3)],
        message=used + ". price: int in the list, decimal(2,1) in the original"))
    cases.append(Case(
        "verdict: decimal without a length in the list is replaced",
        [(1, "original", "SELECT x = CONVERT(decimal(5, 2), 1.20)"),
         (2, "other value", "SELECT x = CONVERT(decimal(5, 2), 1.40)"),
         (3, "same", "SELECT x = CONVERT(decimal(5, 2), 1.20)")],
        params="@result_columns = N'x decimal NULL'",
        checks=[mismatch(2), matches(3)],
        message="decimal(18,0) in the list"))
    cases.append(Case(
        "verdict: a list that is right but for the names and the spelling stays",
        [(1, "original", BASE), (2, "same", BASE),
         (3, "case", BASE.replace("Alpha", "ALPHA"))],
        params="@result_columns = N'[a b] int, n varchar(20), z numeric(9, 2) NULL'",
        checks=[control_is("yes"), matches(2),
                says(2, type_differences="NULL"), mismatch(3)],
        absent=used))
    cases.append(Case(
        "verdict: a longer string in the list no longer makes a copy differ",
        [(1, "original", BASE), (2, "same", BASE),
         (3, "case", BASE.replace("Alpha", "ALPHA"))],
        params="@result_columns = N'id integer NULL, n varchar(100) NULL, z decimal(9, 2) NULL'",
        checks=[matches(2), mismatch(3)],
        message="n: varchar(100) in the list, varchar(20) in the original"))
    cases.append(Case(
        "verdict: a list with another number of columns is replaced",
        [(1, "original", "SELECT a = 1, b = 2"), (2, "same", "SELECT a = 1, b = 2")],
        params="@result_columns = N'a integer NULL'",
        checks=[matches(2)],
        message="c2: not in the list, int in the original"))
    cases.append(Case(
        "verdict: a code page that the list does not have is replaced",
        [(1, "original", "SELECT s = CONVERT(varchar(5), NCHAR(321) COLLATE Polish_CI_AS)"),
         (2, "folded", "SELECT s = CONVERT(varchar(5), N'L' COLLATE Polish_CI_AS)"),
         (3, "same", "SELECT s = CONVERT(varchar(5), NCHAR(321) COLLATE Polish_CI_AS)")],
        params="@result_columns = N's varchar(5) COLLATE Latin1_General_CI_AS NULL'",
        checks=[mismatch(2), matches(3)],
        message="code page 1252 in the list, 1250 in the original"))
    cases.append(Case(
        "verdict: an original that can't be described says that its types were not checked",
        [(1, "original", temp + "SELECT x = 1.5 FROM #o AS o;"),
         (2, "integer", "SELECT x = 1"),
         (3, "bigint", "SELECT x = CONVERT(bigint, 1)")],
        params="@result_columns = N'x integer NULL'",
        checks=[says(2, results_match="yes", types_match="yes",
                     type_differences=unchecked),
                says(3, results_match="types differ", types_match="NO",
                     type_differences="~bigint here")],
        absent=used))
    wide = ("SELECT a = CONVERT(char(5000), 'a'), b = CONVERT(char(5000), 'b')")
    cases.append(Case(
        "verdict: a list stays when the original's own types do not fit in a table",
        [(1, "original", wide), (2, "listed types",
          "SELECT a = CONVERT(varchar(5000), CONVERT(char(5000), 'a')), "
          "b = CONVERT(varchar(5000), CONVERT(char(5000), 'b'))")],
        params="@result_columns = N'a varchar(5000) NULL, b varchar(5000) NULL'",
        checks=[says(2, results_match="yes", types_match="yes",
                     type_differences="~do not fit in a table")],
        absent=used))

    # ---- rows that do not fit the original's columns
    cases.append(Case(
        "verdict: rows that do not fit keep the type differences",
        [(1, "original", "SELECT a = CONVERT(varchar(5), 'abc')"),
         (2, "longer", "SELECT a = CONVERT(varchar(20), 'abcdefghij')"),
         (3, "two columns", "SELECT a = CONVERT(varchar(5), 'abc'), b = 1"),
         (4, "fails itself", "SELECT a = CONVERT(varchar(5), 1 / 0)")],
        checks=[says(2, results_match="error", types_match="NO",
                     type_differences="c1: varchar(5) in the original, varchar(20) here"),
                says(3, results_match="error", types_match="NO",
                     type_differences="c2: not in the original, int here"),
                says(4, results_match="error", types_match="not checked",
                     type_differences="~the variant failed")]))

    # ---- types that can't be captured
    for listed, usable, value in (
            ("text", "varchar(max)", "CONVERT(varchar(max), 'a')"),
            ("ntext", "nvarchar(max)", "CONVERT(nvarchar(max), N'a')"),
            ("image", "varbinary(max)", "CONVERT(varbinary(max), 0x01)"),
            ("rowversion", "binary(8)", "CONVERT(binary(8), 1)")):
        cases.append(Case(
            "verdict: {} in the list stops when the original can't be described".format(listed),
            [(1, "original", temp + "SELECT x = {} FROM #o AS o;".format(value))],
            params="@result_columns = N'k {}'".format(listed),
            message="Column k in @result_columns is {}, which can't be captured and compared. Use {}".format(listed, usable),
            no_result=True))
        cases.append(Case(
            "verdict: {} in the list is replaced when the original can be described".format(listed),
            [(1, "original", "SELECT x = " + value), (2, "same", "SELECT x = " + value)],
            params="@result_columns = N'k {}'".format(listed),
            checks=[matches(2)],
            message=used))

    # ---- datetimeoffset in a sql_variant
    offset = "SELECT v = CONVERT(sql_variant, CONVERT(datetimeoffset(0), '{}')) UNION ALL SELECT CONVERT(sql_variant, 1) UNION ALL SELECT NULL"
    cases.append(Case(
        "verdict: sql_variant, the same moment with another offset",
        [(1, "original", offset.format("2026-01-01 10:00:00 +00:00")),
         (2, "other offset", offset.format("2026-01-01 11:00:00 +01:00")),
         (3, "same", offset.format("2026-01-01 10:00:00 +00:00"))],
        checks=[control_is("yes"), mismatch(2), matches(3)]))

    # ---- a row that does not fit in a table
    for label, query in (
            ("too wide", wide),
            ("too many columns", "SELECT " + ", ".join(["1"] * 1024))):
        cases.append(Case(
            "verdict: rows with " + label + " stop without naming @result_columns",
            [(1, "original", query)],
            message="too wide, or have too many columns, for a table",
            absent="Check @result_columns", no_result=True))

    return cases


def session_cases():
    """What the caller's session and the variant_id column can do to a run
    (#1180). The params of a Case can end in more statements: they run after
    the procedure, and show that the session has its own settings back."""
    cases = []
    top = "SELECT TOP ({}) c.object_id, c.column_id FROM sys.all_columns AS c ORDER BY c.object_id, c.column_id"

    cases.append(Case(
        "session: ROWCOUNT does not cut the results",
        [(1, "original", top.format(100)), (2, "half", top.format(50)),
         (3, "same", top.format(100))],
        pre_exec="SET ROWCOUNT 1;",
        params="@runs = 1;\n"
               "SELECT c.object_id INTO #kept FROM sys.all_columns AS c;\n"
               "PRINT 'kept rowcount ' + CONVERT(varchar(10), @@ROWCOUNT) + '.'",
        message="kept rowcount 1.",
        checks=[control_is("yes"), mismatch(2), matches(3),
                ("every row of the original is there",
                 lambda rows: (by_id(rows)[1]["result_rows"] == "100", str(rows[0])))]))

    lob = ("SELECT a = CONVERT(text, REPLICATE('a', 5000) + '{}'), "
           "b = CONVERT(ntext, REPLICATE(N'a', 3000) + N'{}'), "
           "c = CONVERT(image, CONVERT(varbinary(max), REPLICATE('a', 5000) + '{}'))")
    cases.append(Case(
        "session: TEXTSIZE does not cut text, ntext and image",
        [(1, "original", lob.format("x", "x", "x")),
         (2, "text", lob.format("y", "x", "x")),
         (3, "ntext", lob.format("x", "y", "x")),
         (4, "image", lob.format("x", "x", "y")),
         (5, "same, as max types",
          "SELECT a = CONVERT(varchar(max), REPLICATE('a', 5000) + 'x'), "
          "b = CONVERT(nvarchar(max), REPLICATE(N'a', 3000) + N'x'), "
          "c = CONVERT(varbinary(max), REPLICATE('a', 5000) + 'x')")],
        pre_exec="SET TEXTSIZE 1000;",
        params="@runs = 1;\nPRINT 'kept textsize ' + CONVERT(varchar(10), @@TEXTSIZE) + '.'",
        message="kept textsize 1000.",
        checks=[mismatch(2), mismatch(3), mismatch(4), matches(5)]))

    for option, value, kept in (("ANSI_WARNINGS", "OFF", 0),
                                ("CONCAT_NULL_YIELDS_NULL", "OFF", 0),
                                ("NUMERIC_ROUNDABORT", "ON", 1)):
        cases.append(Case(
            "session: {} {} in the caller's session".format(option, value),
            [(1, "original", BASE), (2, "same", BASE),
             (3, "other", sel("(1, 'Alpha', 10.5)"))],
            pre_exec="SET {} {};".format(option, value),
            params="@runs = 1;\nPRINT 'kept ' + CONVERT(varchar(10), "
                   "SESSIONPROPERTY('{}')) + '.'".format(option),
            message="kept {}.".format(kept),
            checks=[control_is("yes"), matches(2), mismatch(3)]))

    cases.append(Case(
        "session: STATISTICS PROFILE ON in the caller's session",
        [(1, "original", BASE), (2, "same", BASE)],
        pre_exec="SET STATISTICS PROFILE ON;",
        params="@runs = 1",
        absent="Pass the columns in @result_columns",
        checks=[control_is("yes"), matches(2)]))

    # A plan row has as many fields as a result row, so this one has no checks.
    cases.append(Case(
        "session: STATISTICS PROFILE is back on after the run",
        [(1, "original", BASE), (2, "same", BASE)],
        pre_exec="SET STATISTICS PROFILE ON;",
        params="@runs = 1;\nSELECT kept_profile = COUNT_BIG(*) FROM #variants AS kept_profile",
        message="OBJECT:([tempdb].[dbo].[#variants] AS [kept_profile])"))

    def ids(type_name, first, second):
        """Change the column type, and give the two rows these ids."""
        return ("ALTER TABLE #variants ALTER COLUMN variant_id {} NOT NULL;\n"
                "EXECUTE (N'UPDATE v SET v.variant_id = CASE v.variant_name "
                "WHEN N''first'' THEN {} ELSE {} END FROM #variants AS v;');"
                .format(type_name, first.replace("'", "''"), second.replace("'", "''")))

    two = [(1, "first", BASE), (2, "second", BASE)]
    for type_name, first, second in (("decimal(5, 1)", "1", "1.5"),
                                     ("float", "1", "1.5"),
                                     ("bigint", "1", "3000000000"),
                                     ("varchar(20)", "'1'", "'3000000000'"),
                                     ("varchar(20)", "'1'", "'1.5'"),
                                     ("varchar(20)", "'1'", "'two'"),
                                     ("varchar(20)", "'1'", "''"),
                                     ("varchar(20)", "'1'", "'-'")):
        cases.append(Case(
            "session: variant_id {} in a {} column is refused".format(second, type_name),
            two, pre_exec=ids(type_name, first, second), no_result=True,
            message="Every variant_id in #variants has to be an integer"))

    cases.append(Case(
        "session: variant_id '1' and '01' in a varchar column are the same id",
        two, pre_exec=ids("varchar(20)", "'1'", "'01'"), no_result=True,
        message="variant_id has to be different"))

    for type_name in ("bigint", "smallint", "decimal(5, 1)", "varchar(20)", "nvarchar(20)"):
        cases.append(Case(
            "session: 2 comes before 10 in a {} variant_id column".format(type_name),
            two,
            pre_exec=ids(type_name, "'10'", "'2'"),
            params="@runs = 1",
            checks=[matches(10),
                    ("2 is the original, and runs first",
                     lambda rows: ([(r["variant_id"], r["results_match"]) for r in rows]
                                   == [("2", "original"), ("10", "yes")], str(rows)))]))

    cases.append(Case(
        "session: a plain query has no SLEEP_TASK row",
        [(1, "original", BASE), (2, "same", BASE)],
        absent="SLEEP_TASK", checks=[matches(2)]))

    return cases





def level_cases():
    """A variant runs through USE of the calling database (#1179). These two
    did the same before that."""
    return [
        Case(
            "level: a variant with its own USE runs in that database",
            [(1, "original", "SELECT d = CONVERT(sysname, N'tempdb')"),
             (2, "own USE", "USE tempdb; SELECT d = CONVERT(sysname, DB_NAME())"),
             (3, "after it", "SELECT d = CONVERT(sysname, DB_NAME())")],
            checks=[matches(2), mismatch(3)]),
        Case(
            "level: a variant reads and is described from the caller's temp table",
            [(1, "original", "SELECT m.a FROM #cqv_mine AS m"),
             (2, "same", "SELECT m.a FROM #cqv_mine AS m WHERE m.a > 0")],
            pre_exec=("CREATE TABLE #cqv_mine (a integer NOT NULL);\n"
                      "INSERT #cqv_mine VALUES (1), (2);"),
            checks=[matches(2)])]


def runs_cases():
    """The timed runs that fit a Case (#1187). The rest is in runs_tests."""
    cases = []

    for name, sql in (("a string that is not closed", "SELECT a = 'x"),
                      ("a name that is not closed", "SELECT a = 1 AS [x"),
                      ("a comment that is not closed", "SELECT a = 1 /* x")):
        cases.append(Case(
            "runs: the tag is not in the error of " + name,
            [(1, "original", "SELECT a = 1"), (2, "broken", sql)],
            params="@runs = 1",
            absent="cqv ",
            checks=[says(2, results_match="error")]))

    cases.append(Case(
        "runs: a variant that ends in a comment",
        [(1, "original", "SELECT a = 1"), (2, "comment", "SELECT a = 1 -- one")],
        params="@runs = 1",
        checks=[matches(2)]))

    return cases


def difference_is(variant_id, summary, sample, verdict="NO"):
    """difference_summary is exactly this, and difference_sample is this JSON
    (a list of rows, compared with the names in order)."""
    def check(rows):
        r = by_id(rows).get(variant_id)
        if r is None:
            return False, "variant {} missing from results".format(variant_id)
        try:
            found = json.loads(r["difference_sample"],
                               object_pairs_hook=lambda pairs: pairs)
        except ValueError:
            found = r["difference_sample"]
        wanted = [list(row.items()) for row in sample]
        ok = (r["results_match"] == verdict
              and r["difference_summary"] == summary and found == wanted)
        return ok, "summary={!r} sample={!r}".format(
            r["difference_summary"], r["difference_sample"])
    return "variant {}: {}".format(variant_id, summary), check


def no_difference(*variant_ids):
    """Both columns are NULL."""
    def check(rows):
        seen = {i: (by_id(rows)[i]["difference_summary"],
                    by_id(rows)[i]["difference_sample"]) for i in variant_ids}
        return (all(v == ("NULL", "NULL") for v in seen.values()),
                "seen={}".format(seen))
    return "variants {} have no difference to describe".format(variant_ids), check


def diff_cases():
    """difference_summary and difference_sample (#1188)."""
    cases = []
    # sqlcmd cuts (max) columns at 256 characters by default
    wide = ":setvar SQLCMDMAXVARTYPEWIDTH 4000\n"

    def add(name, variants, checks, params="", setup=""):
        cases.append(Case("diff: " + name, variants, setup=wide + setup,
                          params=params, checks=checks))

    def three(values):
        return ("SELECT Id = v.a, Name = CONVERT(varchar(20), v.b), Score = v.c "
                "FROM (VALUES {}) AS v (a, b, c)".format(values))

    def row(side, *values):
        return dict([("side", side)] + list(zip(("Id", "Name", "Score"), values)))

    one, two, ten = (1, "a", 10), (2, "b", 20), (3, "c", 30)
    original = three("(1, 'a', 10), (2, 'b', 20), (3, 'c', 30)")

    add("values", [
        (1, "original", original),
        (2, "one value", three("(1, 'a', 10), (2, 'b', 21), (3, 'c', 30)")),
        (3, "one column in all rows", three("(3, 'c', 31), (2, 'b', 22), (1, 'a', 13)")),
        (4, "two columns", three("(1, 'x', 10), (2, 'b', 21), (3, 'c', 30)")),
        (5, "case", three("(1, 'a', 10), (2, 'B', 20), (3, 'c', 30)")),
        (6, "trailing space", three("(1, 'a', 10), (2, 'b ', 20), (3, 'c', 30)")),
        (7, "all columns", three("(4, 'x', 40), (5, 'y', 50), (6, 'z', 60)")),
        (8, "swap", three("(1, 'a', 20), (2, 'b', 10), (3, 'c', 30)")),
        (9, "moved in every column", three("(1, 'b', 30), (2, 'c', 10), (3, 'a', 20)")),
        (10, "one column, and a swap", three("(1, 'b', 10), (2, 'a', 21), (3, 'c', 30)")),
        (11, "same", original),
        (12, "types", "SELECT a = CONVERT(bigint, x.Id), x.Name, x.Score FROM ({}) AS x".format(original)),
        (13, "error", "SELECT 1 / 0, 'a', 1"),
        (14, "other values with the same sum", three("(1, 'a', 15), (2, 'b', 15), (3, 'c', 30)")),
    ], [
        no_difference(1, 11, 12, 13),
        difference_is(2, "1 row missing, 1 extra. All rows match if you ignore Score.",
                      [row("missing", *two), row("extra", 2, "b", 21)]),
        difference_is(3, "3 rows missing, 3 extra. All rows match if you ignore Score.",
                      [row("missing", *one), row("missing", *two), row("missing", *ten),
                       row("extra", 1, "a", 13), row("extra", 2, "b", 22),
                       row("extra", 3, "c", 31)]),
        difference_is(4, "2 rows missing, 2 extra. All rows match if you ignore Name, Score.",
                      [row("missing", *one), row("missing", *two),
                       row("extra", 1, "x", 10), row("extra", 2, "b", 21)]),
        difference_is(5, "1 row missing, 1 extra. All rows match if you ignore Name.",
                      [row("missing", *two), row("extra", 2, "B", 20)]),
        difference_is(6, "1 row missing, 1 extra. All rows match if you ignore Name.",
                      [row("missing", *two), row("extra", 2, "b ", 20)]),
        difference_is(7, "3 rows missing, 3 extra. Several columns differ.",
                      [row("missing", *one), row("missing", *two), row("missing", *ten),
                       row("extra", 4, "x", 40), row("extra", 5, "y", 50),
                       row("extra", 6, "z", 60)]),
        difference_is(8, "2 rows missing, 2 extra. All rows match if you ignore Score.",
                      [row("missing", *one), row("missing", *two),
                       row("extra", 1, "a", 20), row("extra", 2, "b", 10)]),
        difference_is(14, "2 rows missing, 2 extra. All rows match if you ignore Score.",
                      [row("missing", *one), row("missing", *two),
                       row("extra", 1, "a", 15), row("extra", 2, "b", 15)]),
        difference_is(9, "3 rows missing, 3 extra. Every column has the same values, but in other rows.",
                      [row("missing", *one), row("missing", *two), row("missing", *ten),
                       row("extra", 1, "b", 30), row("extra", 2, "c", 10),
                       row("extra", 3, "a", 20)]),
        difference_is(10, "2 rows missing, 2 extra. Several columns differ. Only Score has "
                      "other values, and values moved between rows too.",
                      [row("missing", *one), row("missing", *two),
                       row("extra", 1, "b", 10), row("extra", 2, "a", 21)]),
    ])

    def failed(rows):
        r = by_id(rows)[2]
        return (r["results_match"] == "NO" and r["difference_sample"] == "NULL"
                and r["duration_ms_avg"] != "NULL"
                and r["difference_summary"].startswith(
                    "1 row missing, 1 extra. The difference could not be described: "),
                "row={}".format(r))

    def negatives(rows):
        r = by_id(rows)[2]
        return (r["difference_summary"] == "1 row missing, 1 extra. All rows match if you ignore a."
                and r["difference_sample"].count("-1.5000000000000000e+000") == 4
                and r["difference_sample"].count("-2.5") == 2, "row={}".format(r))

    # CONVERT(nvarchar(max), <negative float>, 3) fails with Msg 8115
    negative = ("SELECT a = {}, f = CONVERT(float, -1.5), r = CONVERT(real, -2.5), "
                "v = CONVERT(sql_variant, CONVERT(float, -1.5))")
    add("negative floats", [(1, "original", negative.format(1)), (2, "changed", negative.format(2))],
        [("they are in the sample", negatives)])

    # FOR XML refuses the character in the name, which is as good as any error
    cases.append(Case("diff: an error in the description", [
        (1, "original", "SELECT 1"), (2, "changed", "SELECT 2")],
        setup=wide, pre_exec="UPDATE #variants SET variant_sql = N'SELECT a = 1, [b' "
        "+ NCHAR(1) + N'] = ' + CONVERT(nvarchar(10), variant_id);",
        checks=[("the verdict stays NO, and the summary has the reason", failed)]))

    add("rows and copies", [
        (1, "original", three("(1, 'a', 10), (2, 'b', 20), (2, 'b', 20), (3, 'c', 30)")),
        (2, "missing only", three("(2, 'b', 20), (2, 'b', 20)")),
        (3, "extra only", three("(1, 'a', 10), (2, 'b', 20), (2, 'b', 20), (3, 'c', 30), (4, 'd', 40)")),
        (4, "duplicates", three("(1, 'a', 10), (1, 'a', 10), (2, 'b', 20), (3, 'c', 30)")),
        (5, "one duplicate", three("(1, 'a', 10), (2, 'b', 20), (3, 'c', 30)")),
        (6, "another number of rows", three("(1, 'a', 11), (2, 'b', 20), (2, 'b', 20)")),
        (7, "becomes a row that is there", three("(1, 'a', 10), (2, 'b', 20), (2, 'b', 20), (2, 'b', 20)")),
    ], [
        difference_is(2, "2 rows missing.", [row("missing", *one), row("missing", *ten)]),
        difference_is(3, "1 row extra.", [row("extra", 4, "d", 40)]),
        difference_is(4, "The same distinct rows, but 2 of them come back a different number of times.",
                      [dict(original_copies=1, variant_copies=2, Id=1, Name="a", Score=10),
                       dict(original_copies=2, variant_copies=1, Id=2, Name="b", Score=20)]),
        difference_is(5, "The same distinct rows, but 1 of them comes back a different number of times.",
                      [dict(original_copies=2, variant_copies=1, Id=2, Name="b", Score=20)]),
        difference_is(6, "2 rows missing, 1 extra. The number of rows differs too, so I did "
                      "not look for the columns.",
                      [row("missing", *one), row("missing", *ten), row("extra", 1, "a", 11)]),
        difference_is(7, "1 row missing. 1 other row comes back a different number of times. "
                      "Several columns differ.", [row("missing", *ten)]),
    ])

    add("NULL, and either of two columns", [
        (1, "original", "SELECT a = v.a, b = CONVERT(varchar(5), v.b) FROM (VALUES (1, NULL), (2, 'x')) AS v (a, b)"),
        (2, "empty string", "SELECT a = v.a, b = CONVERT(varchar(5), v.b) FROM (VALUES (1, ''), (2, 'x')) AS v (a, b)"),
        (3, "swap", "SELECT a = v.a, b = CONVERT(varchar(5), v.b) FROM (VALUES (2, NULL), (1, 'x')) AS v (a, b)"),
    ], [
        difference_is(2, "1 row missing, 1 extra. All rows match if you ignore b.",
                      [dict(side="missing", a=1, b=None), dict(side="extra", a=1, b="")]),
        difference_is(3, "2 rows missing, 2 extra. All rows match if you ignore a or b.",
                      [dict(side="missing", a=1, b=None), dict(side="missing", a=2, b="x"),
                       dict(side="extra", a=2, b=None), dict(side="extra", a=1, b="x")]),
    ])

    ordered = "SELECT n = v.n FROM (VALUES (1), (2), (3), (4)) AS v (n) ORDER BY {}"
    add("order", [
        (1, "original", ordered.format("v.n")),
        (2, "last two", ordered.format("CASE v.n WHEN 4 THEN 2.5 ELSE v.n END")),
        (3, "same", ordered.format("v.n")),
    ], [
        no_difference(1, 3),
        difference_is(2, "The same rows. The order differs from row 3 on.",
                      [dict(side="original", row=3, n=3), dict(side="variant", row=3, n=4)],
                      "order differs"),
    ], params="@check_order = 1")

    names = "SELECT 1, a = {}, a = 3, [x.y]]'\"z] = {}, x = 5, side = {}"
    shown = [("column 1", 1), ("a (column 2)", 2), ("a (column 3)", 3),
             ("x.y]'\"z", 4), ("x", 5), ("side (column 6)", 6)]

    def named(side, **changed):
        return dict([("side", side)] + [
            (n, changed.get("c{}".format(v), v)) for n, v in shown])

    add("names", [
        (1, "original", names.format(2, 4, 6)),
        (2, "a name that is there twice", names.format(0, 4, 6)),
        (3, "a bracket and quotes", names.format(2, 0, 6)),
        (4, "a name that the sample uses", names.format(2, 4, 0)),
        (5, "no name", names.format(2, 4, 6).replace("SELECT 1", "SELECT 0")),
    ], [
        difference_is(2, "1 row missing, 1 extra. All rows match if you ignore a (column 2).",
                      [named("missing"), named("extra", c2=0)]),
        difference_is(3, "1 row missing, 1 extra. All rows match if you ignore x.y]'\"z.",
                      [named("missing"), named("extra", c4=0)]),
        difference_is(4, "1 row missing, 1 extra. All rows match if you ignore side (column 6).",
                      [named("missing"), named("extra", c6=0)]),
        difference_is(5, "1 row missing, 1 extra. All rows match if you ignore column 1.",
                      [named("missing"), named("extra", c1=0)]),
    ])

    add("names from @result_columns", [
        (1, "original", TEMP_ORIGINAL),
        (2, "changed", TEMP_ORIGINAL.replace("'z'", "'y'")),
    ], [
        difference_is(2, "1 row missing, 1 extra. All rows match if you ignore second.",
                      [dict(side="missing", first=3, second="z"),
                       dict(side="extra", first=3, second="y")]),
    ], params="@result_columns = N'first integer NULL, second varchar(10) NULL'")

    typed = ("SELECT long = REPLICATE(CONVERT(varchar(max), 'w'), 9000) + '{}', "
             "x = CONVERT(xml, N'<a>{}</a>'), v = CONVERT(sql_variant, {}), "
             "bin = CONVERT(varbinary(200), {}), f = CONVERT(float, {}), "
             "g = geometry::Point({}, 2, 0), d = CONVERT(datetime2(3), '20200102 03:04:05.678'), "
             "m = CONVERT(decimal(9, 2), 0.5), u = CONVERT(bit, 1)")
    first = ("a", "b", "1", "0x01FF", "0.1", "1")

    def typed_row(side, **changed):
        base = dict(side=side, long="w" * 97 + "...", x="<a>b</a>", v="1 (int)",
                    bin="0x01FF", f="1.0000000000000001e-001", g="POINT (1 2)",
                    d="2020-01-02 03:04:05.678", m=0.5, u=True)
        base.update(changed)
        return base

    def typed_case(i, column, values, **changed):
        return ((i, column, typed.format(*values)), difference_is(
            i, "1 row missing, 1 extra. All rows match if you ignore {}.".format(column),
            [typed_row("missing"), typed_row("extra", **changed)]))

    pairs = [
        typed_case(2, "long", ("z",) + first[1:]),
        typed_case(3, "x", ("a", "c") + first[2:], x="<a>c</a>"),
        typed_case(4, "v", ("a", "b", "CONVERT(smallmoney, 1)") + first[3:], v="1.00 (smallmoney)"),
        typed_case(5, "v", ("a", "b", "0x0A") + first[3:], v="0x0A (varbinary)"),
        typed_case(6, "v", ("a", "b", "CONVERT(date, '20200102')") + first[3:], v="2020-01-02 (date)"),
        typed_case(7, "bin", first[:3] + ("0x01FF00",) + first[4:], bin="0x01FF00"),
        typed_case(8, "bin", first[:3] + ("CONVERT(binary(100), 0)",) + first[4:],
                   bin="0x" + "0" * 95 + "..."),
        typed_case(9, "f", first[:4] + ("0.1e0 + 1e-17", "1"), f="1.0000000000000002e-001"),
        typed_case(10, "g", first[:5] + ("7",), g="POINT (7 2)"),
    ]
    add("types", [(1, "original", typed.format(*first))] + [p[0] for p in pairs],
        [p[1] for p in pairs])

    many = "SELECT TOP (1) " + ", ".join(
        "n{0} = {{{1}}}".format(i, 0 if i == 7 else 1) for i in range(1, 102))
    many += " FROM sys.all_columns AS c"

    def limit(columns, rows, note):
        def check(rows_):
            r = by_id(rows_)[2]
            return (r["difference_summary"] == "{0} missing, {1} extra. {2}".format(
                "1 row" if rows == 1 else "{} rows".format(rows), rows, note)
                and r["difference_sample"].startswith('[{"side":"missing",')
                and '"side":"extra"' in r["difference_sample"],
                "summary={!r} sample={!r}".format(
                    r["difference_summary"], r["difference_sample"][:200]))
        return "the limit of {} is named".format(columns), check

    add("more than 100 columns", [
        (1, "original", many.format(1, 1)), (2, "one value", many.format(2, 1)),
    ], [limit("columns", 1, "I did not look for the columns, because there are more than 100.")])

    numbers = ("SELECT TOP (100001) n = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)), v = {} "
               "FROM sys.all_columns AS a CROSS JOIN sys.all_columns AS b")
    add("more than 100,000 rows", [
        (1, "original", numbers.format(1)), (2, "one column", numbers.format(2)),
    ], [limit("rows", 100001, "I did not look for the columns, because more than 100,000 rows differ.")],
        params="@runs = 1")

    return cases


def make_cases():
    cases = []

    # ---- numeric and decimal are one type (#1020)
    cases.append(Case(
        "numeric against decimal: the same precision and scale is the same type",
        [(1, "original", "SELECT a = 1.5, b = CONVERT(numeric(5, 2), 1.5)"),
         (2, "decimal", "SELECT a = CONVERT(decimal(2, 1), 1.5), b = CONVERT(decimal(5, 2), 1.5)"),
         (3, "another scale", "SELECT a = 1.5, b = CONVERT(decimal(5, 3), 1.5)")],
        checks=[matches(2), types_differ(3, "c2: decimal(5,2) in the original, decimal(5,3) here")]))

    cases.append(Case(
        "numeric against decimal with @result_columns",
        [(1, "original", "SELECT a = CONVERT(decimal(5, 2), 1.5)"),
         (2, "numeric", "SELECT a = CONVERT(numeric(5, 2), 1.5)"),
         (3, "another scale", "SELECT a = CONVERT(numeric(5, 1), 1.5)")],
        params="@result_columns = N'a numeric(5, 2) NULL'",
        checks=[matches(2), types_differ(3, "decimal(5,2)", "decimal(5,1)")]))

    cases.append(Case(
        "sql_variant: numeric and decimal are the same base type",
        [(1, "original", "SELECT v = CONVERT(sql_variant, 1.5)"),
         (2, "decimal", "SELECT v = CONVERT(sql_variant, CONVERT(decimal(2, 1), 1.5))"),
         (3, "another scale", "SELECT v = CONVERT(sql_variant, CONVERT(decimal(3, 2), 1.5))")],
        checks=[matches(2), mismatch(3)]))

    cases.append(Case(
        "identical variant matches",
        [(1, "original", BASE), (2, "same", BASE)],
        checks=[matches(2), control_is("yes")]))

    cases.append(Case(
        "whitespace-only variant matches",
        [(1, "original", BASE),
         (2, "spaces",
          "SELECT   id = v.id,\n\tname = CONVERT(varchar(20), v.name),   "
          "amount = CONVERT(decimal(9, 2), v.amount)\n"
          "FROM (VALUES (1, 'Alpha', 10.5), (2, 'beta', 20.25), "
          "(2, 'beta', 20.25)) AS v (id, name, amount)  ;")],
        checks=[matches(2)]))

    cases.append(Case(
        "variant missing one row",
        [(1, "original", BASE),
         (2, "missing",
          sel("(1, 'Alpha', 10.5), (2, 'beta', 20.25)"))],
        checks=[mismatch(2)]))

    cases.append(Case(
        "variant with one extra duplicate row",
        [(1, "original", BASE),
         (2, "extra duplicate",
          sel("(1, 'Alpha', 10.5), (2, 'beta', 20.25), (2, 'beta', 20.25), (2, 'beta', 20.25)"))],
        checks=[mismatch(2),
                ("EXCEPT sees nothing, the counts see the duplicate",
                 lambda rows: (by_id(rows)[2]["missing_rows"] == "0"
                               and by_id(rows)[2]["extra_rows"] == "0"
                               and number(by_id(rows)[2]["counts_differ"]) >= 1,
                               str(by_id(rows)[2])))]))

    cases.append(Case(
        "variant differing only in case",
        [(1, "original", BASE),
         (2, "case",
          sel("(1, 'Alpha', 10.5), (2, 'BETA', 20.25), (2, 'BETA', 20.25)"))],
        checks=[mismatch(2)]))

    cases.append(Case(
        "variant differing only in a trailing space",
        [(1, "original", BASE),
         (2, "trailing space",
          sel("(1, 'Alpha ', 10.5), (2, 'beta', 20.25), (2, 'beta', 20.25)"))],
        checks=[mismatch(2)]))

    cases.append(Case(
        "variant differing only in a numeric value",
        [(1, "original", BASE),
         (2, "number",
          sel("(1, 'Alpha', 10.5), (2, 'beta', 20.26), (2, 'beta', 20.25)"))],
        checks=[mismatch(2)]))

    cases.append(Case(
        "a variant that errors does not stop the others",
        [(1, "original", BASE),
         (2, "boom",
          "SELECT id = CONVERT(integer, 1) / v.zero, name = 'x', amount = 1 "
          "FROM (VALUES (0)) AS v (zero)"),
         (3, "after the error", BASE)],
        checks=[
            ("variant 2 reports the error",
             lambda rows: (by_id(rows)[2]["results_match"] == "error"
                           and "zero" in by_id(rows)[2]["error_message"].lower(),
                           str(by_id(rows).get(2)))),
            matches(3)]))

    cases.append(Case(
        "original that builds a temp table, with @result_columns",
        [(1, "original", TEMP_ORIGINAL),
         (2, "reordered", TEMP_ORIGINAL.replace("FROM #w AS w;", "FROM #w AS w ORDER BY w.a DESC;")),
         (3, "filtered", TEMP_ORIGINAL.replace("FROM #w AS w;", "FROM #w AS w WHERE w.a > 1;"))],
        params="@result_columns = N'a integer NULL, b varchar(10) NULL'",
        checks=[matches(2, "not checked"), mismatch(3), control_is("yes")]))

    cases.append(Case(
        "temp table original without @result_columns is refused",
        [(1, "original", TEMP_ORIGINAL)],
        message="Pass the columns in @result_columns instead"))

    cases.append(Case(
        "original with zero rows: the check could not run",
        [(1, "original", "SELECT id = 1 WHERE 1 = 0"),
         (2, "also empty", "SELECT id = 1 WHERE 1 = 0"),
         (3, "returns a row", "SELECT id = 1")],
        checks=[control_is("could not run"), matches(2), mismatch(3)],
        message="could not run"))

    cases.append(Case(
        "medians are present and lie between min and max",
        [(1, "original", HEAVY), (2, "same", HEAVY)],
        params="@runs = 5",
        checks=[
            ("cpu and duration medians sit between min and max",
             lambda rows: (all(
                 number(r["cpu_ms_median"]) is not None
                 and number(r["duration_ms_median"]) is not None
                 and number(r["cpu_ms_min"]) <= number(r["cpu_ms_median"])
                 <= number(r["cpu_ms_max"])
                 and number(r["duration_ms_min"]) <= number(r["duration_ms_median"])
                 <= number(r["duration_ms_max"]) for r in rows),
                 str(rows)))]))

    cases.append(Case(
        "CPU is non-zero for a CPU-heavy variant",
        [(1, "original", "SELECT total = CONVERT(bigint, 1)"), (2, "heavy", HEAVY)],
        params="@runs = 3",
        checks=[
            ("variant 2 reports CPU time",
             lambda rows: (number(by_id(rows)[2]["cpu_ms_max"]) is not None
                           and number(by_id(rows)[2]["cpu_ms_max"]) > 0,
                           str(by_id(rows).get(2))))]))

    cases.append(Case(
        "variants run in the database the procedure is called from",
        [(1, "original", "SELECT db = DB_NAME(), n = COUNT_BIG(*) FROM dbo.cqv_marker"),
         (2, "literal",
          "SELECT db = CONVERT(nvarchar(128), N'{}'), n = CONVERT(bigint, 2)".format(DB))],
        setup=("CREATE TABLE dbo.cqv_marker (i integer NOT NULL);\n"
               "INSERT dbo.cqv_marker VALUES (1), (2);"),
        checks=[matches(2),
                ("the original did not fail (the table is in the scratch database)",
                 lambda rows: (by_id(rows)[1]["results_match"] == "original",
                               str(by_id(rows).get(1))))]))

    # ---- waits: in both result sets. The second one has 11 columns,
    # so parse_rows (29 columns) never mistakes it for the main one. WAITFOR
    # is a wait the variant causes itself and the procedure does not filter.
    cases.append(Case(
        "waits are in the results",
        [(1, "original", WAITED), (2, "same", WAITED)],
        params="@runs = 2",
        checks=[matches(2), control_is("yes"),
                ("top_waits has the WAITFOR",
                 lambda rows: (all("WAITFOR " in r["top_waits"] for r in rows), str(rows)))]))

    cases.append(Case(
        "@check_waits = 0 returns no waits",
        [(1, "original", WAITED), (2, "same", WAITED)],
        params="@runs = 2, @check_waits = 0",
        checks=[matches(2), control_is("yes"),
                ("top_waits is NULL",
                 lambda rows: (all(r["top_waits"] == "NULL" for r in rows), str(rows)))]))

    # ---- the type check (#970): the capture table converts a variant's
    # columns to the original's types, which hid these differences.
    cases.append(Case(
        "decimal 1.5 in an integer column is not a match",
        [(1, "original", "SELECT a = CONVERT(integer, 1), b = CONVERT(integer, 1)"),
         (2, "decimal", "SELECT a = CONVERT(integer, 1), b = CONVERT(decimal(10, 2), 1.5)")],
        checks=[types_differ(2, "c2", "int", "decimal(10,2)"),
                ("the unchanged column is not listed",
                 lambda rows: ("c1" not in by_id(rows)[2]["type_differences"],
                               str(by_id(rows)[2])))]))

    cases.append(Case(
        "same values in a wider type is not a match",
        [(1, "original", "SELECT a = CONVERT(integer, 1)"),
         (2, "bigint", "SELECT a = CONVERT(bigint, 1)")],
        checks=[types_differ(2, "c1", "int", "bigint")]))

    cases.append(Case(
        "a different decimal scale is not a match",
        [(1, "original", "SELECT a = CONVERT(decimal(10, 2), 1.5)"),
         (2, "scale 4", "SELECT a = CONVERT(decimal(10, 4), 1.5)")],
        checks=[types_differ(2, "c1", "decimal(10,2)", "decimal(10,4)")]))

    cases.append(Case(
        "different values and different types stays NO",
        [(1, "original", "SELECT a = CONVERT(integer, 1)"),
         (2, "both", "SELECT a = CONVERT(bigint, 2)")],
        checks=[("variant 2 reports NO with the types listed",
                 lambda rows: (by_id(rows)[2]["results_match"] == "NO"
                               and by_id(rows)[2]["types_match"] == "NO",
                               str(by_id(rows)[2])))]))

    cases.append(Case(
        "a variant that can't be described is not checked",
        [(1, "original", "SELECT a = CONVERT(integer, 1)"),
         (2, "own temp table",
          "CREATE TABLE #t (x integer NOT NULL); INSERT #t VALUES (1); "
          "SELECT x FROM #t;")],
        checks=[matches(2, "not checked"),
                ("the reason is in type_differences",
                 lambda rows: ("temp" in by_id(rows)[2]["type_differences"].lower(),
                               str(by_id(rows)[2])))]))

    cases.append(Case(
        "a variant with a different column count is not described as a match",
        [(1, "original", "SELECT a = CONVERT(integer, 1), b = CONVERT(integer, 2)"),
         (2, "one column", "SELECT a = CONVERT(integer, 1)")],
        checks=[("variant 2 reports an error, not a match",
                 lambda rows: (by_id(rows)[2]["results_match"] == "error",
                               str(by_id(rows)[2])))]))

    cases.append(Case(
        "duplicate lowest variant_id is refused",
        [(1, "original", BASE), (1, "also lowest", BASE), (2, "same", BASE)],
        message="variant_id has to be different"))

    cases.append(Case(
        "NULL variant_name does not stop the run",
        [(1, None, BASE), (2, None, BASE)],
        checks=[matches(2),
                ("the original is reported too",
                 lambda rows: (by_id(rows)[1]["results_match"] == "original",
                               str(by_id(rows)[1])))]))

    cases.append(Case(
        "calling inside a transaction is refused",
        [(1, "original", BASE), (2, "same", BASE)],
        pre_exec="BEGIN TRANSACTION;",
        message="Don't call me inside a transaction"))

    cases.append(Case(
        "a session with IMPLICIT_TRANSACTIONS ON still reports a failing variant and runs the rest",
        [(1, "original", BASE),
         (2, "boom",
          "SELECT id = CONVERT(integer, 1) / v.zero, name = 'x', amount = 1 "
          "FROM (VALUES (0)) AS v (zero)"),
         (3, "after the error", BASE)],
        setup="SET IMPLICIT_TRANSACTIONS ON;",
        pre_exec="COMMIT TRANSACTION;",
        checks=[
            ("variant 2 reports the error",
             lambda rows: (by_id(rows)[2]["results_match"] == "error",
                           str(by_id(rows).get(2)))),
            matches(3)]))

    # ---- @result_columns that can't build the capture tables
    for label, columns, text in (
            ("a typo in a type",
             "N'n intger NULL'", "Check @result_columns"),
            ("an empty list", "N''", "Check @result_columns"),
            ("a NOT NULL column", "N'n integer NOT NULL'", "is NOT NULL")):
        cases.append(Case(
            "@result_columns with " + label + " stops the run and reports no match",
            [(1, "original", "SELECT n = 5 UNION ALL SELECT 7"),
             (2, "different", "SELECT n = 900 UNION ALL SELECT -3")],
            params="@result_columns = " + columns,
            message=text, no_result=True))

    # ---- value comparison gaps
    cases.append(Case(
        "datetimeoffset: same moment, different offset",
        [(1, "original",
          "SELECT d = CONVERT(datetimeoffset(0), '2026-01-01 10:00:00 +00:00')"),
         (2, "other offset",
          "SELECT d = CONVERT(datetimeoffset(0), '2026-01-01 11:00:00 +01:00')")],
        checks=[mismatch(2)]))

    cases.append(Case(
        "varbinary: a trailing zero byte counts",
        [(1, "original", "SELECT b = CONVERT(varbinary(10), 0x01)"),
         (2, "trailing zero", "SELECT b = CONVERT(varbinary(10), 0x0100)")],
        checks=[mismatch(2)]))

    cases.append(Case(
        "rowversion column in the original",
        [(1, "original", "SELECT r.id, r.v FROM dbo.cqv_rv AS r"),
         (2, "same", "SELECT r.id, r.v FROM dbo.cqv_rv AS r")],
        setup=("CREATE TABLE dbo.cqv_rv (id integer NOT NULL, v rowversion);\n"
               "INSERT dbo.cqv_rv (id) VALUES (1), (2);"),
        checks=[matches(2)]))

    cases.append(Case(
        "characters outside tempdb's code page survive the capture",
        [(1, "original", "SELECT s = p.s FROM dbo.cqv_pol AS p"),
         (2, "folded",
          "SELECT s = CONVERT(varchar(20), NCHAR(321) + N'od' + NCHAR(378))")],
        setup=("CREATE TABLE dbo.cqv_pol (s varchar(20) COLLATE Polish_CI_AS NOT NULL);\n"
               "INSERT dbo.cqv_pol VALUES (CONVERT(varchar(20), NCHAR(321) + N'od' + NCHAR(378) "
               "COLLATE Polish_CI_AS));"),
        checks=[mismatch(2)]))

    # ---- xml columns: captured as xml, compared as text and byte length
    xml_original = ("SELECT x = CONVERT(xml, N'<a>1</a>') UNION ALL "
                    "SELECT CONVERT(xml, N'<b>x</b>')")
    cases.append(Case(
        "xml columns: equal values match, different values do not",
        [(1, "original", xml_original),
         (2, "same, other order",
          "SELECT x = CONVERT(xml, N'<b>x</b>') UNION ALL "
          "SELECT CONVERT(xml, N'<a>1</a>')"),
         (3, "different value",
          "SELECT x = CONVERT(xml, N'<b>y</b>') UNION ALL "
          "SELECT CONVERT(xml, N'<a>1</a>')"),
         (4, "trailing space in a text node",
          "SELECT x = CONVERT(xml, N'<b>x </b>') UNION ALL "
          "SELECT CONVERT(xml, N'<a>1</a>')")],
        checks=[control_is("yes"), matches(2), mismatch(3), mismatch(4)]))

    cases.append(Case(
        "xml columns with @result_columns",
        [(1, "original", xml_original),
         (2, "same", xml_original),
         (3, "different value", "SELECT x = CONVERT(xml, N'<a>2</a>')")],
        params="@result_columns = N'x xml NULL'",
        checks=[matches(2), mismatch(3)]))

    # ---- char and varchar in a different code page (a harmless collation
    # difference is not reported)
    cases.append(Case(
        "varchar in a different code page is reported, a different collation in the same code page is not",
        [(1, "original", "SELECT s = p.s COLLATE Latin1_General_CI_AS FROM dbo.cqv_pol_cp AS p"),
         (2, "polish", "SELECT s = p.s FROM dbo.cqv_pol_cp AS p"),
         (3, "same code page", "SELECT s = p.s COLLATE Latin1_General_CS_AS FROM dbo.cqv_pol_cp AS p")],
        setup=("CREATE TABLE dbo.cqv_pol_cp (s varchar(20) COLLATE Polish_CI_AS NOT NULL);\n"
               "INSERT dbo.cqv_pol_cp VALUES (CONVERT(varchar(20), NCHAR(321) + N'od' + NCHAR(378) "
               "COLLATE Polish_CI_AS));"),
        checks=[("variant 2 reports the code pages and is not a match",
                 lambda rows: (by_id(rows)[2]["types_match"] == "NO"
                               and by_id(rows)[2]["results_match"] != "yes"
                               and "code page 1252" in by_id(rows)[2]["type_differences"]
                               and "1250" in by_id(rows)[2]["type_differences"],
                               str(by_id(rows)[2]))),
                matches(3)]))

    # ---- sql_variant values with different base types
    cases.append(Case(
        "sql_variant: the same number in another base type is not a match",
        [(1, "original", "SELECT v = CONVERT(sql_variant, CONVERT(integer, 1))"),
         (2, "same", "SELECT v = CONVERT(sql_variant, CONVERT(integer, 1))"),
         (3, "smallmoney", "SELECT v = CONVERT(sql_variant, CONVERT(smallmoney, 1))"),
         (4, "decimal(10,2)", "SELECT v = CONVERT(sql_variant, CONVERT(decimal(10, 2), 1))")],
        checks=[matches(2), mismatch(3), mismatch(4)]))

    cases.append(Case(
        "ANSI_PADDING OFF in the caller's session still runs, and compares trailing spaces",
        [(1, "original", "SELECT s = CONVERT(varchar(10), 'ab  ')"),
         (2, "no trailing spaces", "SELECT s = CONVERT(varchar(10), 'ab')")],
        setup="SET ANSI_PADDING OFF;",
        checks=[mismatch(2)]))

    cases.append(Case(
        "an original with only NULLs: the value check could not run",
        [(1, "original", "SELECT a = CONVERT(integer, NULL)"),
         (2, "same", "SELECT a = CONVERT(integer, NULL)")],
        checks=[control_is("could not run"), matches(2)]))

    # ---- @check_order (#972): the same rows in a different order
    ordered = ("SELECT id = v.id, name = CONVERT(varchar(20), v.name) "
               "FROM (VALUES (1, 'a'), (2, 'b'), (3, 'c'), (3, 'c')) AS v (id, name) "
               "ORDER BY v.id{}")
    cases.append(Case(
        "@check_order: the same order matches, a different order is reported",
        [(1, "original", ordered.format("")),
         (2, "same order", ordered.format(", v.name")),
         (3, "reversed", ordered.format(" DESC")),
         (4, "missing a row",
          "SELECT id = v.id, name = CONVERT(varchar(20), v.name) "
          "FROM (VALUES (1, 'a'), (2, 'b')) AS v (id, name) ORDER BY v.id"),
         (5, "boom", "SELECT 1 / 0")],
        params="@check_order = 1",
        checks=[order_is(1, "original", "original"),
                order_is(2, "yes", "yes"),
                order_is(3, "order differs", "NO"),
                order_is(4, "NO", "not checked"),
                order_is(5, "error", "not checked"),
                control_is("yes")]))

    cases.append(Case(
        "@check_order off (and NULL): a different order still matches",
        [(1, "original", ordered.format("")),
         (2, "reversed", ordered.format(" DESC"))],
        checks=[order_is(2, "yes", "not checked"), control_is("yes")]))

    cases.append(Case(
        "@check_order NULL is treated as off",
        [(1, "original", ordered.format("")),
         (2, "reversed", ordered.format(" DESC"))],
        params="@check_order = NULL",
        checks=[order_is(2, "yes", "not checked"), control_is("yes")]))

    # Three rows A, B, A against A, A, B: the same rows, a different order,
    # and the original's order reads the same backwards.
    cases.append(Case(
        "@check_order: a difference that is not at the ends is caught",
        [(1, "original", "SELECT a = 1 UNION ALL SELECT 2 UNION ALL SELECT 1"),
         (2, "moved", "SELECT a = 1 UNION ALL SELECT 1 UNION ALL SELECT 2"),
         (3, "same as the original", "SELECT a = 1 UNION ALL SELECT 2 UNION ALL SELECT 1")],
        params="@check_order = 1",
        checks=[order_is(2, "order differs", "NO"),
                order_is(3, "yes", "yes"),
                control_is("yes")]))

    cases.append(Case(
        "@check_order: the types are still reported when the order is right",
        [(1, "original", "SELECT a = CONVERT(integer, 1) UNION ALL SELECT 2"),
         (2, "bigint", "SELECT a = CONVERT(bigint, 1) UNION ALL SELECT 2")],
        params="@check_order = 1",
        checks=[order_is(2, "types differ", "yes")]))

    cases.append(Case(
        "@check_order: the control could not run when every row is the same",
        [(1, "original", "SELECT a = 1 UNION ALL SELECT 1"),
         (2, "same", "SELECT a = 1 UNION ALL SELECT 1")],
        params="@check_order = 1",
        checks=[control_is("could not run"), order_is(2, "yes", "yes")]))

    cases.append(Case(
        "@check_order with @result_columns",
        [(1, "original", TEMP_ORIGINAL.replace("FROM #w AS w;", "FROM #w AS w ORDER BY w.a;")),
         (2, "same order", TEMP_ORIGINAL.replace("FROM #w AS w;", "FROM #w AS w ORDER BY w.a;")),
         (3, "reversed", TEMP_ORIGINAL.replace("FROM #w AS w;", "FROM #w AS w ORDER BY w.a DESC;"))],
        params="@result_columns = N'a integer NULL, b varchar(10) NULL', @check_order = 1",
        checks=[order_is(2, "yes", "yes"),
                order_is(3, "order differs", "NO"),
                control_is("yes")]))

    cases += verdict_cases()
    cases += level_cases()
    cases += session_cases()
    cases += runs_cases()
    cases += diff_cases()

    return cases


def run_case(case, server, password, res):
    print("case: " + case.name)
    out = run_sql(server, password, build_sql(case), "case.sql")
    rows = parse_rows(out)
    if case.message is not None:
        res.check("output contains " + repr(case.message),
                  case.message in out, out[-600:])
    if case.absent is not None:
        res.check("output does not contain " + repr(case.absent),
                  case.absent not in out, out[-600:])
    if case.no_result:
        res.check("the procedure returned no result set", len(rows) == 0,
                  out[-600:])
    if case.checks:
        res.check("the procedure returned a result set", len(rows) > 0,
                  out[-600:])
    for label, check in case.checks:
        if not rows:
            res.check(label, False, "no result set")
            continue
        try:
            ok, detail = check(rows)
        except Exception as e:  # a wrong shape is a failed assertion
            ok, detail = False, "{}: {}".format(type(e).__name__, e)
        res.check(label, ok, detail)


def run_help_and_source(server, password, res):
    print("case: @help = 1 works")
    out = run_sql(server, password,
                  "EXECUTE dbo.sp_CompareQueryVariants @help = 1;", "help.sql")
    res.check("help introduces the procedure",
              "sp_CompareQueryVariants" in out, out[-400:])
    res.check("help lists @runs", "@runs" in out, out[-400:])
    res.check("help describes control_caught", "control_caught" in out,
              out[-400:])
    res.check("help says to use a test copy", "test copy" in out, out[-400:])
    res.check("help lists @check_order", "@check_order" in out, out[-400:])
    res.check("help lists @check_waits", "@check_waits" in out, out[-400:])
    res.check("help describes top_waits", "top_waits" in out,
              out[-400:])
    res.check("help describes order_matches", "order_matches" in out,
              out[-400:])
    res.check("help says what a tie does to the order check",
              "ties" in out, out[-400:])

    print("case: version outputs")
    out = run_sql(server, password,
                  "DECLARE @v varchar(30), @d datetime;\n"
                  "EXECUTE dbo.sp_CompareQueryVariants @help = 1, "
                  "@version = @v OUTPUT, @version_date = @d OUTPUT;\n"
                  "SELECT version_line = 'VERSION=' + @v;", "version.sql")
    res.check("@version comes back", re.search(r"VERSION=\d+\.\d+", out) is not None,
              out[-300:])

    print("case: the procedure never clears the caches")
    with open(PROC_FILE, encoding="utf-8") as f:
        text = f.read().upper()
    for banned in ("DROPCLEANBUFFERS", "FREEPROCCACHE", "FREESYSTEMCACHE",
                   "FLUSHPROCINDB"):
        res.check("source has no " + banned, banned not in text)


def session_tests(server, password, res):
    """What does not fit a Case: the source, the printed statements, and the
    help in a database that has the procedure in two schemas (#1180)."""
    db = "cqv_test_session"
    with open(PROC_FILE, encoding="utf-8") as f:
        source = f.read()

    print("case: session: the list of idle waits keeps SLEEP_TASK")
    block = source[source.index("#cqv_ignored_waits\n    WITH"):]
    block = block[:block.index(";")]
    patterns = re.findall(r"N'([^']+)'", block)

    def ignored(wait):
        return any(re.fullmatch(p.replace("[_]", "_").replace("%", ".*"), wait)
                   for p in patterns)
    res.check("SLEEP_TASK is not left out", not ignored("SLEEP_TASK"))
    for wait in ("SLEEP_BPOOL_FLUSH", "SLEEP_SYSTEMTASK", "SLEEP_TEMPDBSTARTUP",
                 "LAZYWRITER_SLEEP"):
        res.check(wait + " is left out", ignored(wait))

    print("case: session: @debug = 1 prints whole statements")
    wide = "SELECT " + ", ".join(
        "c{0} = CONVERT(nvarchar(20), N'{0}')".format(i) for i in range(1, 151))
    out = run_sql(server, password,
                  "CREATE TABLE #variants (variant_id integer NOT NULL, "
                  "variant_name nvarchar(100) NULL, variant_sql nvarchar(max) NOT NULL);\n"
                  "INSERT #variants VALUES (1, N'original', {0}), (2, N'same', {0});\n"
                  "EXECUTE dbo.sp_CompareQueryVariants @runs = 1, @check_order = 1, "
                  "@debug = 1;".format(q(wide)), "debug.sql").replace("\r", "")
    # Without white space, so that a line break between two columns is no difference.
    flat = re.sub(r"\s+", "", out)
    columns = ["[c{}]nvarchar(20)COLLATE".format(i) for i in range(1, 151)]
    shown = flat[flat.find("Resultcolumns:"):flat.find("ALTERTABLE")]
    res.check("the result columns are whole", all(c in shown for c in columns), shown[-300:])
    altered = flat[flat.find("ALTERTABLE"):flat.find("SELECT@missing_rows")]
    res.check("the table definition is whole",
              all(altered.count(c) == 2 for c in columns), altered[-300:])
    # The number of an h column is a column_id, one higher than that of its c column.
    names = ",".join("h{0},h{0}_bytes".format(i + 1) for i in range(1, 151))
    select = ",".join(
        "h{1}=CONVERT(nvarchar(20),[c{0}])COLLATELatin1_General_100_BIN2,"
        "h{1}_bytes=DATALENGTH([c{0}])".format(i, i + 1) for i in range(1, 151))
    for variable in ("@missing_rows", "@extra_rows", "@counts_differ",
                     "@order_differs", "@order_distinct"):
        start = flat.find("SELECT" + variable + "=COUNT_BIG(*)")
        end = flat.find(")ASx;", start)
        statement = flat[start:end] if start >= 0 and end >= 0 else ""
        sides = 1 if variable == "@order_distinct" else 2
        res.check("the statement for {} is whole".format(variable),
                  names in statement and statement.count(select) == sides,
                  "length {}".format(len(statement)))
    broken = [line for line in out.splitlines()
              if len(line) > 1000 and "COLLATE" in line
              and not re.search(r"(,|\]\)|NULL|NULL;)$", line)]
    res.check("a long line is cut after a comma", not broken,
              str([line[-60:] for line in broken[:3]]))

    run_sql(server, password,
            "IF DB_ID(N'{0}') IS NOT NULL BEGIN ALTER DATABASE [{0}] SET "
            "SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [{0}]; END;\n"
            "CREATE DATABASE [{0}];".format(db), "create_session_db.sql")
    try:
        def help_parameters(call):
            out = run_sql(server, password, "EXECUTE {} @help = 1;".format(call),
                          "help_twice.sql", db)
            return sorted(line.split("|")[0].strip() for line in out.splitlines()
                          if line.startswith("@"))

        expected = sorted(["@runs", "@result_columns", "@check_order", "@check_waits",
                           "@help", "@debug", "@version", "@version_date"])
        print("case: session: @help = 1 lists each parameter once")
        seen = help_parameters("dbo.sp_CompareQueryVariants")
        res.check("called from another database", set(expected) <= set(seen)
                  and len(seen) == len(set(seen)), str(seen))

        run_file(server, password, PROC_FILE, db)
        run_sql(server, password, "CREATE SCHEMA other;", "schema.sql", db)
        run_sql(server, password,
                source.replace("dbo.sp_CompareQueryVariants", "other.sp_CompareQueryVariants"),
                "other_schema.sql", db)
        both = run_sql(server, password,
                       "SELECT 'PROCS=' + CONVERT(varchar(10), COUNT_BIG(*)) FROM sys.procedures AS p "
                       "WHERE p.name = N'sp_CompareQueryVariants';", "both.sql", db)
        res.check("the procedure is there in two schemas", "PROCS=2" in both, both[-300:])
        for call in ("dbo.sp_CompareQueryVariants", "other.sp_CompareQueryVariants"):
            seen = help_parameters(call)
            res.check("two schemas, " + call, set(expected) <= set(seen)
                      and len(seen) == len(set(seen)), str(seen))
    finally:
        run_sql(server, password,
                "IF DB_ID(N'{0}') IS NOT NULL BEGIN ALTER DATABASE [{0}] SET "
                "SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [{0}]; END;"
                .format(db), "drop_session_db.sql")


def level_tests(server, password, res):
    """The procedure is in master, and the calling database has another
    compatibility level (#1179). At 120 there is no STRING_SPLIT, and a
    datetime equals the datetime2 it is converted to; from 130 on it does not."""
    old, own = "cqv_test_level o'l]d", "cqv_test_level_own"
    split = "SELECT a = CONVERT(integer, s.value) FROM STRING_SPLIT('1', ',') AS s"
    # The describe skips the first branch at 120, where it can't be resolved.
    # From 130 on it finds two branches with different types, and gives up.
    branch = ("IF 1 = 0 BEGIN " + split.replace("integer", "bigint") +
              "; END; ELSE BEGIN SELECT a = 1; END;")
    rounded = ("DECLARE @d datetime = '20260101 00:00:00.003'; SELECT a = CASE "
               "WHEN @d = CONVERT(datetime2(7), '2026-01-01 00:00:00.0030000') "
               "THEN 1 ELSE 0 END;")

    def bracket(name):
        return "[" + name.replace("]", "]]") + "]"

    def drop(name):
        return ("IF DB_ID({0}) IS NOT NULL BEGIN ALTER DATABASE {1} SET "
                "SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE {1}; END;\n"
                .format(q(name), bracket(name)))

    def call(name, variants, before="", after=""):
        values = ", ".join("({}, {}, {})".format(i, q(n), q(s))
                           for (i, n, s) in variants)
        out = run_sql(server, password, """SET NOCOUNT ON;
USE {};
{}
CREATE TABLE #variants
(
    variant_id integer NOT NULL,
    variant_name nvarchar(100) NULL,
    variant_sql nvarchar(max) NOT NULL
);
INSERT #variants (variant_id, variant_name, variant_sql) VALUES {};
EXECUTE dbo.sp_CompareQueryVariants @runs = 1;
{}
""".format(bracket(name), before, values, after), "level.sql")
        return out, by_id(parse_rows(out))

    def result(rows, variant_id, column="results_match"):
        return rows.get(variant_id, {}).get(column)

    try:
        run_sql(server, password,
                drop(old) + drop(own) +
                "CREATE DATABASE {0};\nCREATE DATABASE {1};\nGO\n"
                "ALTER DATABASE {0} SET COMPATIBILITY_LEVEL = 120;\n"
                .format(bracket(old), bracket(own)), "level_setup.sql")
        variants = [(1, "original", "SELECT a = 1"), (2, "split", split),
                    (3, "branch", branch), (4, "rounded", rounded),
                    (5, "name", "SELECT a = CASE WHEN DB_NAME() = {} THEN 1 "
                                "ELSE 0 END".format(q(old)))]

        print("case: level: called from a database at 120")
        out, rows = call(old, variants)
        res.check("STRING_SPLIT is an error at 120",
                  result(rows, 2) == "error"
                  and "STRING_SPLIT" in result(rows, 2, "error_message"), out[-900:])
        res.check("a variant is described at 120",
                  result(rows, 3) == "yes"
                  and result(rows, 3, "types_match") == "yes", out[-900:])
        res.check("datetime against datetime2 follows the rule of 120",
                  result(rows, 4) == "yes", out[-900:])
        res.check("DB_NAME() is the calling database", result(rows, 5) == "yes",
                  out[-900:])
        res.check("USE adds no message", out.count("Changed database context") <= 1, out[-900:])

        out, rows = call(old, [(1, "original", split), (2, "same", "SELECT a = 1")])
        res.check("the original is described at 120",
                  not rows and "Couldn't work out the result shape" in out
                  and "STRING_SPLIT" in out, out[-900:])

        print("case: level: called from a database at the server's level")
        out, rows = call(own, variants)
        res.check("STRING_SPLIT runs, and is described",
                  result(rows, 2) == "yes"
                  and result(rows, 2, "types_match") == "yes", out[-900:])
        res.check("a variant is described at the server's level",
                  result(rows, 3, "types_match") == "not checked", out[-900:])
        res.check("datetime against datetime2 follows the rule from 130 on",
                  result(rows, 4) == "NO", out[-900:])

        for name in ("master", "tempdb"):
            print("case: level: called from " + name)
            out, rows = call(name, [
                (1, "original", "SELECT d = CONVERT(sysname, {})".format(q(name))),
                (2, "name", "SELECT d = CONVERT(sysname, DB_NAME())")])
            res.check("the variant runs in " + name, result(rows, 2) == "yes",
                      out[-900:])

        # Installed in the database too, so that these need no rights in master.
        run_file(server, password, PROC_FILE, own)
        secret = "Cqv!" + os.urandom(12).hex()
        run_sql(server, password, """CREATE TABLE dbo.t (a integer NOT NULL);
INSERT dbo.t VALUES (1), (2);
CREATE USER cqv_user WITHOUT LOGIN;
CREATE APPLICATION ROLE cqv_app WITH PASSWORD = '{}';
GRANT SELECT ON dbo.t TO cqv_user, cqv_app;
GRANT EXECUTE ON dbo.sp_CompareQueryVariants TO cqv_user, cqv_app;
""".format(secret), "level_users.sql", own)
        table = [(1, "original", "SELECT t.a FROM dbo.t AS t"),
                 (2, "same", "SELECT t.a FROM dbo.t AS t WHERE t.a > 0")]
        no_use = "this session can't run USE"

        print("case: level: the procedure in the database itself")
        out, rows = call(own, table)
        res.check("sa gets a match", result(rows, 2) == "yes"
                  and no_use not in out, out[-900:])
        out, rows = call(own, table, "EXECUTE AS USER = N'cqv_user';", "REVERT;")
        res.check("a user without login gets a match", result(rows, 2) == "yes"
                  and no_use not in out, out[-900:])
        out, rows = call(
            own, table,
            "DECLARE @c varbinary(8000);\nEXECUTE sys.sp_setapprole N'cqv_app', "
            "'{}', @fCreateCookie = 1, @cookie = @c OUTPUT;".format(secret),
            "EXECUTE sys.sp_unsetapprole @c;")
        res.check("an application role gets a match and the message about USE",
                  result(rows, 2) == "yes" and no_use in out, out[-900:])
    finally:
        run_sql(server, password, drop(old) + drop(own), "level_drop.sql")


def runs_tests(server, password, res):
    """What the timed runs report, from a database with a table of its own (#1187)."""
    db, login = "cqv_test_runs", "cqv_test_runs_login"
    cache = "CPU and duration come from the clock"
    small = "SELECT n = COUNT_BIG(*) FROM dbo.big AS b WHERE b.g < {} OPTION (MAXDOP 1)"
    drop = ("IF DB_ID(N'{0}') IS NOT NULL BEGIN ALTER DATABASE [{0}] SET "
            "SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [{0}]; END;\n"
            "IF SUSER_ID(N'{1}') IS NOT NULL DROP LOGIN [{1}];\n".format(db, login))

    def script(variants, params="", before="", after=""):
        values = ", ".join("({}, {}, {})".format(i, q(n), q(s))
                           for (i, n, s) in variants)
        return """SET NOCOUNT ON;
{}
CREATE TABLE #variants
(
    variant_id integer NOT NULL,
    variant_name nvarchar(100) NULL,
    variant_sql nvarchar(max) NOT NULL
);
INSERT #variants (variant_id, variant_name, variant_sql) VALUES {};
EXECUTE dbo.sp_CompareQueryVariants {};
{}
""".format(before, values, params, after)

    def call(*args, **kwargs):
        out = run_sql(server, password, script(*args, **kwargs), "runs.sql", db)
        return out, by_id(parse_rows(out)), parse_result(out, RUN_COLUMNS)

    try:
        run_sql(server, password, drop + "CREATE DATABASE [{}];".format(db), "runs_create.sql")
        run_sql(server, password, """CREATE TABLE dbo.big (id integer NOT NULL, g integer NOT NULL, v char(100) NOT NULL);
INSERT dbo.big WITH (TABLOCK) SELECT TOP (200000) x.n, x.n % 1000, CONVERT(char(36), NEWID())
FROM (SELECT n = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) FROM sys.all_columns AS a CROSS JOIN sys.all_columns AS b) AS x;
CREATE TABLE dbo.keyed (id integer NOT NULL PRIMARY KEY, x integer NOT NULL);
INSERT dbo.keyed SELECT TOP (1000) b.id, 1 FROM dbo.big AS b ORDER BY b.id;
CREATE TABLE dbo.locked (a integer NOT NULL);
INSERT dbo.locked VALUES (1);
CREATE SEQUENCE dbo.calls AS integer START WITH 1;
""", "runs_setup.sql", db)
        run_file(server, password, PROC_FILE, db)
        cpus = run_sql(server, password, "SELECT 'CPUS=' + CONVERT(varchar(10), COUNT_BIG(*)) "
                       "FROM sys.dm_os_schedulers AS s WHERE s.status = 'VISIBLE ONLINE';")
        many = "CPUS=1 " not in cpus.replace("\r", " ").replace("\n", " ")

        print("case: runs: a parallel variant and a serial one")
        big = ("SELECT TOP (5) b.id FROM dbo.big AS b JOIN dbo.big AS c ON c.id = b.id "
               "ORDER BY b.v, c.g, b.id OPTION ({})")
        out, rows, runs = call([(1, "serial", big.format("MAXDOP 1")),
                                (2, "parallel", big.format("QUERYTRACEON 8649"))])
        res.check("the times come from the plan cache", len(rows) == 2 and cache not in out, out[-900:])
        res.check("both have a memory grant",
                  all((number(r["memory_granted_mb"]) or 0) > 0
                      and (number(r["memory_used_mb"]) or 0) > 0 for r in rows.values()), str(rows))
        res.check("the serial one has dop 1", rows.get(1, {}).get("dop") == "1", str(rows.get(1)))
        dop = number(rows.get(2, {}).get("dop")) or 0
        res.check("the parallel one has a higher dop, and threads",
                  dop == 1 if not many else dop > 1 and number(rows[2]["threads"]) > 1,
                  str(rows.get(2)))
        res.check("both have a plan", all(r["query_plan"].startswith("<ShowPlanXML")
                  and r["plan_type"] in ("actual", "estimated") for r in rows.values()), str(rows))
        res.check("the second result has 3 runs of each",
                  [(r["variant_id"], r["run"]) for r in runs]
                  == [(v, n) for v in "12" for n in "123"], str(runs))
        for i in rows:
            mine = [number(r["duration_ms"]) for r in runs if r["variant_id"] == str(i)]
            res.check("variant {}: the highest run is duration_ms_max".format(i),
                      mine and max(mine) == number(rows[i]["duration_ms_max"]), str(mine))

        major = run_sql(server, password, "SELECT 'MAJOR=' + CONVERT(varchar(10), "
                        "SERVERPROPERTY('ProductMajorVersion'));")
        if int(re.search(r"MAJOR=(\d+)", major).group(1)) >= 15:
            print("case: runs: the actual plan")
            run_sql(server, password, "ALTER DATABASE SCOPED CONFIGURATION SET "
                    "LAST_QUERY_PLAN_STATS = ON;", "runs_plans.sql", db)
            out, rows, runs = call([(1, "one", small.format(10)), (2, "two", small.format(20))])
            res.check("plan_type is actual", len(rows) == 2 and all(
                r["plan_type"] == "actual" for r in rows.values()), out[-900:])

        print("case: runs: fast queries, a loop and a temp table")
        loop = ("DECLARE @i integer = 0, @c bigint; /* EXECUTE nothing */\n"
                "WHILE @i < 20 BEGIN SELECT @c = COUNT_BIG(*) FROM dbo.big AS b WHERE b.g < 10 "
                "OPTION (MAXDOP 1); SET @i += 1; END;\n" + small.format(10))
        out, rows, runs = call([(1, "one", "/* first */ " + small.format(10) + "; -- done"),
                                (2, "loop", loop)])
        res.check("comments do not send it to the clock", len(rows) == 2 and cache not in out, out[-900:])
        res.check("every pass of the loop counts",
                  len(rows) == 2 and number(rows[2]["duration_ms_avg"])
                  > 5 * number(rows[1]["duration_ms_avg"]), str(rows))

        print("case: runs: names with a keyword in them")
        named = "DECLARE @LastUpdated integer = 10, @index_id integer = 1; " + small.format("@LastUpdated")
        out, rows, runs = call([(1, "original", named), (2, "same", named)])
        res.check("they do not send it to the clock", len(rows) == 2 and cache not in out, out[-900:])

        print("case: runs: a RECOMPILE hint next to a normal query")
        out, rows, runs = call([(1, "normal", small.format(10)),
                                (2, "recompile", small.format(10).replace("MAXDOP 1", "MAXDOP 1, RECOMPILE")),
                                (3, "in a comment", "SELECT n = COUNT_BIG(*) FROM dbo.big AS b "
                                 "WHERE b.g < 10 -- OPTION (RECOMPILE)")])
        res.check("all times come from the clock, and a message says why",
                  cache in out and "variant 2 is not in the plan cache, because of OPTION(RECOMPILE)" in out, out[-900:])
        res.check("the plan_type says why there is no plan",
                  rows.get(2, {}).get("plan_type") == "none: OPTION(RECOMPILE)"
                  and rows[1]["plan_type"] in ("actual", "estimated")
                  and rows[3]["plan_type"] != "none: OPTION(RECOMPILE)", str(rows))

        print("case: runs: a variant that is only an EXECUTE")
        out, rows, runs = call([(1, "query", small.format(10)),
                                (2, "dynamic", "EXECUTE (N'" + small.format(10) + "');")])
        res.check("all times come from the clock, and the message names EXECUTE",
                  cache in out and re.search(r"variant 2 is not in the plan cache\.[^\r\n]*only an EXECUTE",
                                             out) is not None, out[-900:])

        # Two values, one parameterized plan: the variants run it in turns.
        lookup = "SELECT k.x FROM dbo.keyed AS k WHERE k.id = {};"
        lookups = [(1, "seven", lookup.format(7)), (2, "eight", lookup.format(8))]

        def parameterized(label, variants):
            out, rows, runs = call(variants)
            res.check(label + ": the times come from the plan cache",
                      len(rows) == 2 and len(runs) == 6 and cache not in out
                      and all(r["dop"] == "1" for r in runs), out[-900:])
            res.check(label + ": the plan is there", len(rows) == 2 and all(
                r["query_plan"].startswith("<ShowPlanXML") for r in rows.values()), str(rows))

        print("case: runs: a one-row lookup, which gets parameters")
        parameterized("lookup", lookups)
        out, rows, runs = call([(1, "one", lookup.format(7)),
                                (2, "delay", "WAITFOR DELAY '00:00:00.200'; " + lookup.format(7))])
        res.check("a delay before a lookup goes to the clock",
                  cache in out and (number(rows.get(2, {}).get("duration_ms_min")) or 0) > 150, out[-900:])

        print("case: runs: another session runs the same parameterized query")
        path = os.path.join(WORKDIR, "runs_busy.sql")
        with open(path, "w", encoding="utf-8-sig") as f:
            f.write("SET NOCOUNT ON; DECLARE @i integer = 0, @end datetime2(7) = DATEADD(SECOND, 8, SYSDATETIME()); "
                    "CREATE TABLE #r (x integer NULL); WHILE SYSDATETIME() < @end BEGIN "
                    "INSERT #r EXECUTE sys.sp_executesql N'SELECT k.x FROM dbo.keyed AS k WHERE k.id = 9;'; END;")
        busy = subprocess.Popen(
            [*sqlcmd_prefix(), "-S", server, "-U", "sa", "-P", password, "-d", db, "-i", path],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            run_sql(server, password, "WAITFOR DELAY '00:00:02';")
            out, rows, runs = call(lookups, "@runs = 20")
        finally:
            busy.wait(timeout=60)
        res.check("the mixed numbers are not used", many is False or (
            cache in out and "shares its plan with other queries" in out), out[-900:])

        print("case: runs: a database with PARAMETERIZATION FORCED")
        run_sql(server, password, "ALTER DATABASE [{}] SET PARAMETERIZATION FORCED;".format(db))
        join = "SELECT n = COUNT_BIG(*) FROM dbo.big AS b JOIN dbo.keyed AS k ON k.id = b.id WHERE b.g < {}"
        parameterized("forced", [(1, "ten", join.format(10)), (2, "twenty", join.format(20))])

        print("case: runs: the parameterized plan is compiled again during the runs")
        path = os.path.join(WORKDIR, "runs_kick.sql")
        with open(path, "w", encoding="utf-8-sig") as f:
            f.write("SET NOCOUNT ON; DECLARE @i integer = 0; WHILE @i < 12 BEGIN "
                    "EXECUTE sys.sp_recompile N'dbo.keyed'; WAITFOR DELAY '00:00:00.250'; SET @i += 1; END;")
        kick = subprocess.Popen(
            [*sqlcmd_prefix(), "-S", server, "-U", "sa", "-P", password, "-d", db, "-i", path],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            out, rows, runs = call([(1, "ten", join.format(10)), (2, "twenty", join.format(20))], "@runs = 20")
        finally:
            kick.wait(timeout=60)
        res.check("the times still come from the plan cache", len(rows) == 2 and cache not in out, out[-900:])
        run_sql(server, password, "ALTER DATABASE [{}] SET PARAMETERIZATION SIMPLE;".format(db))

        print("case: runs: a plan too deep for xml")
        deep = ("SELECT n = COUNT_BIG(*) FROM dbo.big AS b JOIN dbo.big AS c ON c.id = b.id WHERE b.g < "
                + "ABS(c.g + " * 100 + "1" + ")" * 100)
        out, rows, runs = call([(1, "original", deep), (2, "same", deep)], "@runs = 1")
        res.check("the plan_type says so", rows.get(2, {}).get("plan_type") == "none: too deep for xml"
                  and rows[2]["query_plan"] == "NULL", out[-900:])

        print("case: runs: a plan guide still applies")
        guided = "SELECT n = COUNT_BIG(*) FROM dbo.big AS b JOIN dbo.big AS c ON c.id = b.id"
        run_sql(server, password, "EXECUTE sys.sp_create_plan_guide @name = N'cqv_guide', @stmt = {}, "
                "@type = N'SQL', @module_or_batch = NULL, @params = NULL, "
                "@hints = N'OPTION (MERGE JOIN, MAXDOP 1)';".format(q(guided)), "runs_guide.sql", db)
        guide_used = (
            "SELECT 'GUIDED=' + CONVERT(varchar(10), COUNT_BIG(*)) FROM sys.dm_exec_cached_plans AS cp "
            "CROSS APPLY sys.dm_exec_sql_text(cp.plan_handle) AS st "
            "CROSS APPLY sys.dm_exec_query_plan(cp.plan_handle) AS qp WHERE st.dbid = DB_ID() "
            "AND st.text = {} AND CONVERT(nvarchar(max), qp.query_plan) LIKE N'%cqv_guide%';".format(q(guided)))
        out, rows, runs = call([(1, "guided", guided)], "@runs = 1", after=guide_used)
        res.check("the text is unchanged, the guide is used, and a message says so",
                  re.search(r"GUIDED=[1-9]", out) is not None and "has a plan guide" in out, out[-900:])

        print("case: runs: WAITFOR has no time in the plan cache")
        out, rows, runs = call([(1, "normal", small.format(10)),
                                (2, "waits", "WAITFOR DELAY '00:00:00.200'; " + small.format(10))])
        res.check("the clock is used, and has the wait",
                  cache in out and (number(rows.get(2, {}).get("duration_ms_min")) or 0) > 150, out[-900:])

        print("case: runs: another session holds a lock")
        path = os.path.join(WORKDIR, "runs_lock.sql")
        with open(path, "w", encoding="utf-8-sig") as f:
            f.write("SET NOCOUNT ON; WAITFOR DELAY '00:00:02'; BEGIN TRANSACTION; "
                    "UPDATE l SET l.a = 1 FROM dbo.locked AS l WITH (TABLOCKX); "
                    "WAITFOR DELAY '00:00:02'; ROLLBACK;")
        locker = subprocess.Popen(
            [*sqlcmd_prefix(), "-S", server, "-U", "sa", "-P", password, "-d", db, "-i", path],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            # Every run waits a while itself, so that the lock falls into the timed runs.
            slow = "WAITFOR DELAY '00:00:00.300'; SELECT l.a FROM dbo.locked AS l WITH (READCOMMITTEDLOCK)"
            out, rows, runs = call([(1, "original", slow), (2, "same", slow)], "@runs = 10")
        finally:
            locker.wait(timeout=60)
        hit = [r for r in runs if "LCK_M_" in r["top_waits"]]
        res.check("the lock wait is in the run that had it, and only there",
                  len(runs) == 20 and 1 <= len(hit) <= 2, str(runs))

        print("case: runs: a variant that fails in its second timed run")
        fails = ("SELECT a = 1 / (NEXT VALUE FOR dbo.calls - 3)")
        out, rows, runs = call([(1, "original", "SELECT a = 1"), (2, "fails", fails),
                                (3, "same", "SELECT a = 1")])
        res.check("it is an error with no times",
                  rows.get(2, {}).get("results_match") == "error"
                  and "zero" in rows[2]["error_message"]
                  and rows[2]["duration_ms_avg"] == "NULL"
                  and rows[2]["plan_type"] == "NULL", out[-900:])
        res.check("the others go on", rows.get(3, {}).get("results_match") == "yes"
                  and [(r["variant_id"], r["run"]) for r in runs]
                  == [(v, n) for v in "13" for n in "123"], str(runs))

        print("case: runs: the order of 3 variants in 4 rounds")
        out, rows, runs = call([(i, "v", small.format(10)) for i in (10, 20, 30)], "@runs = 4")
        order = [int(r["variant_id"]) for r in sorted(runs, key=lambda r: int(r["run_order"]))]
        res.check("each round starts with the next one",
                  order == [10, 20, 30, 20, 30, 10, 30, 10, 20, 10, 20, 30], str(order))

        print("case: runs: @check_waits = 0")
        out, rows, runs = call([(1, "original", WAITED), (2, "same", WAITED)],
                               "@runs = 2, @check_waits = 0")
        res.check("the second result is there, and top_waits is NULL",
                  len(runs) == 4 and len(rows) == 2
                  and all(r["top_waits"] == "NULL" for r in runs + list(rows.values())), out[-900:])

        print("case: runs: a login without VIEW SERVER STATE")
        secret = "Cqv!" + os.urandom(12).hex()
        run_sql(server, password, "CREATE LOGIN [{0}] WITH PASSWORD = '{1}', CHECK_POLICY = OFF;\n"
                "CREATE USER [{0}] FOR LOGIN [{0}];\nGRANT SELECT TO [{0}];\n"
                "GRANT EXECUTE ON dbo.sp_CompareQueryVariants TO [{0}];".format(login, secret),
                "runs_login.sql", db)
        out, rows, runs = call([(1, "original", small.format(10)), (2, "same", small.format(10))],
                               before="EXECUTE AS LOGIN = N'{}';".format(login), after="REVERT;")
        res.check("it gets the comparison, the times and the second result",
                  rows.get(2, {}).get("results_match") == "yes" and len(runs) == 6
                  and number(rows[2]["duration_ms_avg"]) is not None, out[-900:])
        res.check("one message says that the plan cache can't be read",
                  out.count("Couldn't read the plan cache") == 1 and out.count(cache) == 1
                  and rows.get(2, {}).get("plan_type") == "none: can't read the plan cache", out[-900:])
        out, rows, runs = call([(1, "guided", guided)], "@runs = 1",
                               before="ALTER DATABASE SCOPED CONFIGURATION CLEAR PROCEDURE_CACHE;\n"
                               "EXECUTE AS LOGIN = N'{}';".format(login), after="REVERT;\n" + guide_used)
        res.check("its plan guide is used too", re.search(r"GUIDED=[1-9]", out) is not None, out[-900:])
    finally:
        run_sql(server, password, drop, "runs_drop.sql")


def params_tests(server, password, res):
    """Sets of parameter values, from #parameters and #parameter_sets (#1194)."""
    db, login = "cqv_test_params", "cqv_test_params_login"
    drop = ("IF DB_ID(N'{0}') IS NOT NULL BEGIN ALTER DATABASE [{0}] SET "
            "SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [{0}]; END;\n".format(db))
    columns = list(COLUMNS)
    columns[2:2] = ["set_id", "parameter_set"]
    columns.insert(columns.index("result_rows") + 1, "estimated_rows")
    run_columns = RUN_COLUMNS[:2] + ["set_id"] + RUN_COLUMNS[2:]
    parameter_table = ("CREATE TABLE #parameters (parameter_name sysname NULL, "
                       "data_type nvarchar(256) NULL, find_values_in nvarchar(1000) NULL);\n")
    set_table = ("CREATE TABLE #parameter_sets (set_id integer NULL, "
                 "parameter_name sysname NULL, parameter_value nvarchar(max) NULL);\n")

    def value(v):
        return "NULL" if v is None else q(v) if isinstance(v, str) else str(v)

    def fill(table, rows):
        return "".join("INSERT {} VALUES ({});\n".format(
            table, ", ".join(value(v) for v in row)) for row in rows)

    def script(variants, parameters, sets, params="", before="", after=""):
        """parameters: (name, type[, find_values_in]); sets: (set_id, name, value)."""
        text = "SET NOCOUNT ON;\n" + before
        text += ("CREATE TABLE #variants (variant_id integer NOT NULL, "
                 "variant_name nvarchar(100) NULL, variant_sql nvarchar(max) NOT NULL);\n")
        text += fill("#variants", variants)
        if parameters is not None:
            text += parameter_table + fill(
                "#parameters", [(p + (None,))[:3] for p in parameters])
        if sets is not None:
            text += set_table + fill("#parameter_sets", sets)
        return text + "EXECUTE dbo.sp_CompareQueryVariants {};\n{}\n".format(params, after)

    def call(*args, **kwargs):
        out = run_sql(server, password, script(*args, **kwargs), "params.sql", db)
        rows = {(int(r["variant_id"]), int(r["set_id"])): r
                for r in parse_result(out, columns)}
        return out, rows, parse_result(out, run_columns)

    def answers(rows, variant_id):
        return [rows[k]["results_match"] for k in sorted(rows) if k[0] == variant_id]

    try:
        run_sql(server, password, drop + "CREATE DATABASE [{}];".format(db), "params_create.sql")
        run_sql(server, password, """CREATE TABLE dbo.skew (id integer NOT NULL PRIMARY KEY, k integer NULL, d date NOT NULL, filler char(100) NOT NULL);
INSERT dbo.skew WITH (TABLOCK) SELECT TOP (20005) x.n, CASE WHEN x.n <= 5 THEN 2 WHEN x.n <= 12 THEN NULL ELSE 1 END, DATEADD(DAY, x.n % 10, '20260101'), 'x'
FROM (SELECT n = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) FROM sys.all_columns AS a CROSS JOIN sys.all_columns AS b) AS x;
CREATE INDEX k ON dbo.skew (k) WITH (STATISTICS_NORECOMPUTE = OFF);
UPDATE STATISTICS dbo.skew k WITH FULLSCAN;
GO
CREATE TYPE dbo.short_name FROM nvarchar(5) NULL;
GO
CREATE TYPE dbo.id_list AS TABLE (id integer NOT NULL);
""", "params_setup.sql", db)

        print("case: params: two parameters, three sets, one of them without rows")
        two = "SELECT s.id, s.k FROM dbo.skew AS s WHERE s.k = @k AND s.d >= @since{}"
        out, rows, runs = call(
            [(1, "original", two.format("")),
             (2, "right", two.format(" AND 1 = 1")),
             (3, "wrong for k 2", two.format(" AND s.id <> 3"))],
            [("@k", "integer"), ("@since", "date")],
            [(9, "@since", "2026-01-05"), (9, "@k", "99"),
             (4, "@k", "2"), (4, "@since", "2026-01-02"),
             (7, "@k", "1"), (7, "@since", "20260105")])
        res.check("one row for each variant and set, in order",
                  [(r["variant_id"], r["set_id"]) for r in parse_result(out, columns)]
                  == [(v, s) for v in "123" for s in "123"], out[-900:])
        res.check("the right one is yes in every set", answers(rows, 2) == ["yes"] * 3, str(rows))
        res.check("the wrong one is NO in one set", answers(rows, 3) == ["NO", "yes", "yes"], str(rows))
        res.check("parameter_set has the caller's number and the values",
                  rows.get((1, 1), {}).get("parameter_set") == "supplied 4: @k = 2, @since = 2026-01-02",
                  str(rows.get((1, 1))))
        res.check("the control is per set",
                  [rows.get((1, s), {}).get("control_caught") for s in (1, 2, 3)]
                  == ["yes", "yes", "could not run"], str(rows))
        res.check("the original repeats", {r["original_repeats"] for r in rows.values()} == {"yes"}, str(rows))
        res.check("the difference is described", "missing" in rows.get((3, 1), {}).get("difference_summary", ""),
                  str(rows.get((3, 1))))
        res.check("a set without rows", rows.get((2, 3), {}).get("result_rows") == "0", str(rows.get((2, 3))))
        res.check("the message for the right one", "Variant 2 returned the same rows for all 3 sets." in out, out[-900:])
        res.check("the message for the wrong one",
                  "Variant 3 did not return the same rows for 1 of 3 sets: 1." in out, out[-900:])
        res.check("the second result has 3 runs of each",
                  [(r["variant_id"], r["set_id"], r["run"]) for r in runs]
                  == [(v, s, n) for v in "123" for s in "123" for n in "123"], str(runs)[:900])
        res.check("run_order goes on over the sets",
                  sorted(int(r["run_order"]) for r in runs) == list(range(1, 28)), str(runs)[:900])

        print("case: params: another difference in every set")
        out, rows, _ = call(
            [(1, "original", "SELECT a = @a, b = 1"), (2, "rewrite", "SELECT a = 5, b = CASE WHEN @a = 7 THEN 2 ELSE 1 END")],
            [("@a", "integer")], [(1, "@a", "5"), (2, "@a", "6"), (3, "@a", "7")], params="@check_order = 1")
        res.check("yes, NO, NO", answers(rows, 2) == ["yes", "NO", "NO"], out[-900:])
        res.check("each sample has the values of its own set",
                  '"6"' in rows.get((2, 2), {}).get("difference_sample", "").replace(":6", ':"6"')
                  and "7" in rows.get((2, 3), {}).get("difference_sample", ""), str(rows))
        res.check("the message lists both sets", "for 2 of 3 sets: 2, 3." in out, out[-600:])

        print("case: params: values of many types, and NULL")
        kinds = [
            ("@d", "date", "2026-12-31", "'20261231'"),
            ("@d2", "datetime2(7)", "2026-12-31 23:59:59.1234567", "CONVERT(datetime2(7), '2026-12-31T23:59:59.1234567')"),
            ("@dt", "datetime", "2026-02-01 10:00:00.003", "CONVERT(datetime, '2026-02-01T10:00:00.003')"),
            ("@o", "datetimeoffset(0)", "2026-02-01 10:00:00 +02:00", "CONVERT(datetimeoffset(0), '2026-02-01T10:00:00+02:00')"),
            ("@n", "decimal(18, 4)", "-12345.6789", "-12345.6789"),
            ("@f", "float", "1.5e10", "15000000000"),
            ("@s", "nvarchar(40)", "O'Brien ''\u017c", "N'O' + NCHAR(39) + N'Brien ' + NCHAR(39) + NCHAR(39) + NCHAR(380)"),
            ("@e", "varchar(10)", "", "''"),
            ("@m", "nvarchar(max)", "x" * 5000, "REPLICATE(CONVERT(nvarchar(max), N'x'), 5000)"),
            ("@b", "varbinary(8)", "0x01AB00", "0x01AB00"),
            ("@u", "uniqueidentifier", "6F9619FF-8B86-D011-B42D-00C04FC964FF", "'6F9619FF-8B86-D011-B42D-00C04FC964FF'"),
            ("@a", "dbo.short_name", "abcde", "N'abcde'"),
            ("@x", "xml", "<a>1</a>", None),
        ]
        tests = ["CASE WHEN {0} = {1} AND DATALENGTH({0}) = DATALENGTH(CONVERT({2}, {1})) THEN 1 ELSE 0 END".format(
                     name, literal, "nvarchar(5)" if name == "@a" else kind)
                 for (name, kind, _v, literal) in kinds if literal is not None]
        nulls = ["CASE WHEN {} IS NULL THEN 1 ELSE 0 END".format(k[0]) for k in kinds]
        out, rows, _ = call(
            [(1, "expected", "SELECT good = CASE WHEN @d IS NULL THEN 0 ELSE {} END, nulls = CASE WHEN @d IS NULL THEN {} ELSE 0 END"
              .format(len(tests), len(nulls))),
             (2, "real", "SELECT good = {}, nulls = {}".format(" + ".join(tests), " + ".join(nulls)))],
            [k[:2] for k in kinds],
            [(1, k[0], k[2]) for k in kinds] + [(2, k[0], None) for k in kinds])
        res.check("every value arrives as it is, and NULL as NULL", answers(rows, 2) == ["yes", "yes"],
                  str({k: r["difference_sample"] for k, r in rows.items()}) + out[-900:])
        label = rows.get((1, 1), {}).get("parameter_set", "")
        res.check("a long value is cut to 100 characters",
                  "@m = " + "x" * 100 + ", " in label or len(label) >= 250, label)
        res.check("NULL in parameter_set", "@d = NULL" in rows.get((1, 2), {}).get("parameter_set", ""), str(rows))

        print("case: params: a skewed column gets a plan for each value")
        skew = "SELECT s.id, s.filler FROM dbo.skew AS s WHERE s.k = @k{}"
        out, rows, _ = call(
            [(1, "original", skew.format("")), (2, "rewrite", skew.format(" AND 'skew_marker' = 'skew_marker'"))],
            [("@k", "integer")], [(1, "@k", "1"), (2, "@k", "2")],
            after="""SELECT 'PLAN=' + ISNULL(MAX(p.compiled), '') + CASE WHEN MAX(p.seek) = 1 THEN 'seek' ELSE 'scan' END
     + ' runs=' + CONVERT(varchar(10), MAX(p.runs)) + ' last=' + CONVERT(varchar(10), COUNT_BIG(*)) + ';'
FROM
(
    SELECT s.plan_handle, runs = s.execution_count,
           compiled = x.query_plan.value('(//*:ParameterList/*:ColumnReference/@ParameterCompiledValue)[1]', 'varchar(20)'),
           seek = CONVERT(integer, x.query_plan.exist('//*:RelOp[@PhysicalOp="Index Seek"]'))
    FROM sys.dm_exec_query_stats AS s
    CROSS APPLY sys.dm_exec_sql_text(s.sql_handle) AS t
    CROSS APPLY sys.dm_exec_query_plan(s.plan_handle) AS x
    WHERE t.dbid IS NULL AND t.text LIKE N'(@k integer)%skew[_]marker%/*cqv %' AND s.creation_time > DATEADD(MINUTE, -2, GETDATE())
) AS p GROUP BY p.plan_handle;""")
        plans = sorted(re.findall(r"PLAN=(.*?) runs=(\d+)", out))
        res.check("a scan for the common value, a seek for the rare one, 4 runs each",
                  plans == [("(1)scan", "4"), ("(2)seek", "4")], str(plans) + out[-900:])
        estimates = [number(rows.get((2, s), {}).get("estimated_rows")) or 0 for s in (1, 2)]
        res.check("estimated_rows is of each set's own plan",
                  19000 < estimates[0] < 21000 and 4 < estimates[1] < 6, str(estimates))
        res.check("the times come from the plan cache", "CPU and duration come from the clock" not in out, out[-900:])

        print("case: params: a name with a statement in it, and more than one statement")
        out, rows, _ = call(
            [(1, "original", "SELECT n = COUNT_BIG(*) FROM dbo.skew AS s WHERE s.k = @select_index"),
             (2, "two", "DECLARE @n integer; SELECT @n = MAX(s.k) FROM dbo.skew AS s WHERE s.k = @select_index; "
                        "SELECT n = COUNT_BIG(*) FROM dbo.skew AS s WHERE s.k = @n")],
            [("@select_index", "integer")], [(1, "@select_index", "2")])
        res.check("the name does not look like a statement without a time",
                  len(rows) == 2 and "CPU and duration come from the clock" not in out, out[-900:])
        res.check("estimated_rows is NULL for two statements",
                  number(rows.get((1, 1), {}).get("estimated_rows")) == 1
                  and rows.get((2, 1), {}).get("estimated_rows") == "NULL", str(rows))
        res.check("the message for one set", "Variant 2 returned the same rows for 1 set." in out, out[-600:])

        print("case: params: a variant that fails for one set")
        divide = [(1, "@p", "2"), (2, "@p", "0"), (3, "@p", "5")]
        whole = "SELECT a = CASE WHEN @p = 0 THEN 0 ELSE 10 / @p END"
        out, rows, runs = call([(1, "original", whole), (2, "fails", "SELECT a = 10 / @p"), (3, "same", whole + ";")],
                               [("@p", "integer")], divide)
        res.check("error in that set only", answers(rows, 2) == ["yes", "error", "yes"], out[-900:])
        res.check("the others go on", answers(rows, 3) == ["yes"] * 3, str(rows))
        res.check("the failed set has no runs",
                  {r["set_id"] for r in runs if r["variant_id"] == "2"} == {"1", "3"}, str(runs)[:600])
        res.check("the message counts it", "Variant 2 did not return the same rows for 1 of 3 sets: 2." in out, out[-600:])

        print("case: params: the original fails for one set")
        out, rows, runs = call([(1, "original", "SELECT a = 10 / @p"), (2, "rewrite", whole)],
                               [("@p", "integer")], divide)
        res.check("the other sets are compared", answers(rows, 2) == ["yes", "error", "yes"], out[-900:])
        res.check("and the row says why", "The original failed for this set" in rows.get((2, 2), {}).get("error_message", ""), str(rows))
        res.check("the message leaves the set out",
                  "Variant 2 returned the same rows for all 2 sets. Not compared: 2." in out, out[-600:])

        print("case: params: the original fails for one set, in a timed run")
        out, rows, runs = call(
            [(1, "original", "UPDATE c SET c.n += 1 FROM dbo.calls AS c WHERE @p = 0; "
                              "SELECT a = 10 / CASE WHEN @p = 0 THEN 2 - c.n ELSE @p END FROM dbo.calls AS c"),
             (2, "rewrite", "SELECT a = 10 / CASE WHEN @p = 0 THEN 1 ELSE @p END")],
            [("@p", "integer")], divide, before="CREATE TABLE dbo.calls (n integer NOT NULL); INSERT dbo.calls VALUES (0);\n")
        res.check("the other sets are compared", answers(rows, 2) == ["yes", "error", "yes"], out[-900:])
        res.check("the failed set has no runs", {r["set_id"] for r in runs} == {"1", "3"}, str(runs)[:600])

        print("case: params: a plan guide does not make the sets share a plan")
        guided = "SELECT s.id FROM dbo.skew AS s WHERE s.k = @k AND 3 = 3"
        out, rows, _ = call(
            [(1, "original", guided)], [("@k", "integer")], [(1, "@k", "1"), (2, "@k", "2")],
            before="EXECUTE sys.sp_create_plan_guide @name = N'cqv_guide', @stmt = {0}, @type = N'SQL', "
                   "@module_or_batch = NULL, @params = N'@k integer', @hints = N'OPTION (MAXDOP 1)';\n".format(q(guided)),
            after="EXECUTE sys.sp_control_plan_guide N'DROP', N'cqv_guide';")
        res.check("a message says that the guide is not used", "has a plan guide, and it is not used" in out, out[-900:])
        res.check("each set has its own estimate",
                  (number(rows.get((1, 1), {}).get("estimated_rows")) or 0) > 19000
                  and (number(rows.get((1, 2), {}).get("estimated_rows")) or 99) < 6, str(rows))

        print("case: params: rows that match with other types or in another order")
        out, rows, _ = call(
            [(1, "original", "SELECT TOP (5) s.id FROM dbo.skew AS s WHERE s.id > @i ORDER BY s.id"),
             (2, "type", "SELECT TOP (5) id = CONVERT(bigint, s.id) FROM dbo.skew AS s WHERE s.id > @i ORDER BY s.id"),
             (3, "order", "SELECT x.id FROM (SELECT TOP (5) s.id FROM dbo.skew AS s WHERE s.id > @i ORDER BY s.id) AS x ORDER BY x.id DESC")],
            [("@i", "integer")], [(1, "@i", "0"), (2, "@i", "50")], params="@check_order = 1")
        res.check("the messages say so",
                  "Variant 2 returned the same rows for all 2 sets. The types differ, see type_differences. Sets: 1, 2." in out
                  and "Variant 3 returned the same rows for all 2 sets. The order differs, see order_matches. Sets: 1, 2." in out, out[-900:])
        res.check("no warning about NULL in an aggregate", "eliminated by an aggregate" not in out, out[-900:])

        print("case: params: input errors")
        one = [(1, "original", "SELECT a = @a")]
        a = [("@a", "integer")]
        ok = [(1, "@a", "1")]
        for label, parameters, sets, message in [
                ("an empty #parameters", [], ok, "#parameters is empty"),
                ("no name", [(None, "integer")], ok, "needs a parameter_name and a data_type"),
                ("no type", [("@a", None)], ok, "needs a parameter_name and a data_type"),
                ("a name without @", [("a", "integer")], ok, "a in #parameters is not a parameter name"),
                ("a name with @@", [("@@a", "integer")], ok, "is not a parameter name"),
                ("a name with more in it", [("@a integer, @b", "integer")], ok, "is not a parameter name"),
                ("a name with ]", [("@a]", "integer")], ok, "is not a parameter name"),
                ("a name with -", [("@a-b", "integer")], ok, "is not a parameter name"),
                ("a name twice", a + a, ok, "@a is in #parameters more than once"),
                ("an unknown type", [("@a", "intger")], ok, "Can't use the data type intger of @a"),
                ("a type with a value", [("@a", "integer = 5")], ok, "Can't use the data type"),
                ("a table type", [("@a", "dbo.id_list READONLY")], ok, "Table types, OUTPUT and cursor"),
                ("a table type without READONLY", [("@a", "dbo.id_list")], ok, "Table types, OUTPUT and cursor"),
                ("OUTPUT", [("@a", "integer OUTPUT")], ok, "Table types, OUTPUT and cursor"),
                ("a cursor", [("@a", "cursor")], ok, "Table types, OUTPUT and cursor"),
                ("a set without an id", a, [(None, "@a", "1")], "needs a set_id that is an integer"),
                ("a set without a name", a, [(1, None, "1")], "needs a set_id that is an integer"),
                ("a value for another parameter", a, ok + [(1, "@b", "1")],
                 "Set 1 in #parameter_sets has a value for @b, which is not in #parameters"),
                ("a parameter twice in a set", a, [(3, "@a", "1"), (3, "@a", "2")],
                 "Set 3 in #parameter_sets has more than one value for @a"),
                ("a parameter left out", a + [("@b", "integer")], ok + [(1, "@b", "1"), (2, "@a", "1")],
                 "Set 2 in #parameter_sets has no value for @b"),
                ("a value that does not convert", a, [(2, "@a", "x1")],
                 "The value of @a in set 2 of #parameter_sets does not convert to integer"),
                ("an empty string for a number", a, [(1, "@a", "")], "It is an empty string"),
                ("text that is too long", [("@a", "nvarchar(3)")], [(1, "@a", "abcd")], "It does not fit"),
                ("binary that is too long", [("@a", "varbinary(2)")], [(1, "@a", "0x010203")], "It does not fit"),
                ("binary without 0x", [("@a", "varbinary(2)")], [(1, "@a", "0102")], "does not convert to varbinary(2)"),
                ("no sets", a, None, "There are no values to test"),
                ("an empty #parameter_sets", a, [], "There are no values to test")]:
            out, rows, _ = call(one, parameters, sets)
            res.check(label, message in out and not rows and "Running variant" not in out, out[-600:])
        for label, table, message in [
                ("#parameters without its columns", "CREATE TABLE #parameters (a integer NULL);", "#parameters needs the columns"),
                ("#parameter_sets without its columns", "CREATE TABLE #parameters (parameter_name sysname, data_type nvarchar(256)); "
                 "INSERT #parameters VALUES (N'@a', N'integer'); CREATE TABLE #parameter_sets (a integer NULL);",
                 "#parameter_sets needs the columns")]:
            out, rows, _ = call(one, None, None, before=table + "\n")
            res.check(label, message in out and not rows, out[-600:])
        out, rows, _ = call(one, None, ok, before="CREATE TABLE #parameters (parameter_name sysname, data_type nvarchar(256)); "
                            "INSERT #parameters VALUES (N'@a', N'integer');\n")
        res.check("find_values_in can be left out", len(rows) == 1, out[-600:])

        print("case: params: a login that can't read the plan cache gets a plan for every set")
        run_file(server, password, PROC_FILE, db)
        run_sql(server, password, "CREATE LOGIN [{0}] WITH PASSWORD = '{1}', CHECK_POLICY = OFF;\n"
                "CREATE USER [{0}] FOR LOGIN [{0}];\nGRANT SELECT ON dbo.skew TO [{0}];\n"
                "GRANT EXECUTE ON dbo.sp_CompareQueryVariants TO [{0}];".format(login, "Cqv!" + os.urandom(12).hex()),
                "params_login.sql", db)
        mark = "low" + uuid.uuid4().hex
        out, rows, _ = call([(1, "original", "SELECT s.id AS {} FROM dbo.skew AS s WHERE s.k = @k".format(mark))],
                            [("@k", "integer")], [(1, "@k", "1"), (2, "@k", "2")],
                            before="EXECUTE AS LOGIN = N'{}';\n".format(login), after="""REVERT;
SELECT N'lowplans=' + CONVERT(nvarchar(11), COUNT_BIG(*)) FROM sys.dm_exec_query_stats AS s
CROSS APPLY sys.dm_exec_sql_text(s.sql_handle) AS t
WHERE t.text LIKE N'(@k integer)%{0}%' AND t.dbid IS NULL;""".format(mark))
        res.check("two sets, two plans", len(rows) == 2 and "lowplans=2" in out.split(), out[-900:])

        version = int([l for l in run_sql(server, password, "SET NOCOUNT ON; SELECT v = N'v=' + CONVERT(nvarchar(10), "
                       "SERVERPROPERTY(N'ProductMajorVersion'));", "params_version.sql").splitlines()
                       if l.strip().startswith("v=")][0].strip()[2:])
        for level in ([160] if version == 16 else [160, 170] if version >= 17 else []):
            print("case: params: parameter sensitive plans at compatibility level {}".format(level))
            run_sql(server, password, "ALTER DATABASE [{}] SET COMPATIBILITY_LEVEL = {};".format(db, level), "params_level.sql")
            run_sql(server, password, """DROP TABLE IF EXISTS dbo.big;
CREATE TABLE dbo.big (g integer NOT NULL, x integer NOT NULL);
INSERT dbo.big WITH (TABLOCK) SELECT TOP (150000) 1, 1 FROM sys.all_columns AS a CROSS JOIN sys.all_columns AS b CROSS JOIN sys.all_columns AS c;
INSERT dbo.big VALUES (2, 1), (3, 1), (3, 1), (4, 1);
CREATE INDEX g ON dbo.big (g);
""", "params_big.sql", db)
            where = "b.g = @g" if level == 160 else "(b.g = @g OR @g IS NULL)"
            query = "SELECT n = COUNT_BIG(*), x = SUM(b.x){} FROM dbo.big AS b WHERE " + where
            out, rows, runs = call(
                [(1, "original", query.format("")), (2, "right", query.format(" + 0")),
                 (3, "wrong for 3", query.format("") + " AND (b.g <> 3 OR b.x > 1)")],
                [("@g", "integer", "dbo.big.g")], [(1, "@g", "1"), (2, "@g", "3")], params="@runs = 2",
                after="""SELECT N'variantplans=' + CONVERT(nvarchar(11), COUNT_BIG(*)) FROM sys.dm_exec_query_stats AS s
CROSS APPLY sys.dm_exec_sql_text(s.sql_handle) AS t WHERE t.text LIKE N'%dbo.big AS b%PLAN PER VALUE%' AND t.text NOT LIKE N'%N''%';""")
            res.check("the server does use them here", "variantplans=" in out and "variantplans=0" not in out, out[-900:])
            res.check("the plan and the estimate are there for every variant and set", len(rows) >= 6 and
                      all(r["plan_type"] in ("actual", "estimated") and number(r["estimated_rows"]) is not None
                          for r in rows.values()), repr(rows) + out[-900:])
            res.check("the times come from the plan cache", "CPU and duration come from the clock" not in out, out[-900:])
            res.check("the verdicts are right", set(answers(rows, 2)) == {"yes"}
                      and rows.get((3, 1), {}).get("results_match") == "yes"
                      and rows.get((3, 2), {}).get("results_match") == "NO", repr(rows))
            found = [r for r in parse_result(out, FOUND_COLUMNS) if r["picked"] == "most common"]
            res.check("the found value has an estimate", len(found) == 1 and found[0]["actual_rows"] == "150000"
                      and (number(found[0]["estimated_rows"]) or 0) > 100000, repr(found))

        print("case: params: without #parameters the columns are the old ones")
        path = os.path.join(WORKDIR, "params_columns.sql")
        for label, parameters, sets, sql, wanted in [
                ("without", None, None, "SELECT a = 1", COLUMNS + RUN_COLUMNS),
                ("with", a, ok, "SELECT a = @a", columns + run_columns)]:
            with open(path, "w", encoding="utf-8-sig") as f:
                f.write(script([(1, "original", sql)], parameters, sets))
            r = subprocess.run([*sqlcmd_prefix(), "-S", server, "-U", "sa", "-P", password,
                                "-d", db, "-i", path, "-s", "|"], capture_output=True, timeout=600)
            out = r.stdout.decode("utf-8", errors="replace")
            names = [n.strip() for line in out.splitlines() if line.startswith("variant_id")
                     for n in line.split("|")]
            res.check("the columns {} #parameters".format(label), names == wanted, str(names) + out[-300:])
            if parameters is None:
                res.check("and no message about sets", " set" not in out and "Set " not in out, out[-600:])
    finally:
        run_sql(server, password, "USE master;\n" + drop
                + "IF SUSER_ID(N'{0}') IS NOT NULL DROP LOGIN [{0}];".format(login), "params_drop.sql")


FOUND_COLUMNS = [
    "set_id", "parameter_name", "parameter_value", "picked", "column_name",
    "statistics_name", "statistics_updated", "rows_modified_since",
    "first_histogram_step", "last_histogram_step", "estimated_rows",
    "actual_rows",
]


def find_tests(server, password, res):
    """Values for #parameters from the statistics. Every table has statistics
    WITH FULLSCAN, NORECOMPUTE, so rows that come later are not in them."""
    db, other, login = "cqv_test_find", "cqv_test_find o]t.r", "cqv_test_find_login"
    above, below = "above the last histogram step", "below the first histogram step"
    made_up = above + ", not in the table"
    columns = list(COLUMNS)
    columns[2:2] = ["set_id", "parameter_set"]
    columns.insert(columns.index("result_rows") + 1, "estimated_rows")
    order = [above, made_up, below, "most common", "rare", "NULL"]
    # Column, type, and its value for the number n.
    types = [
        ("c_int", "integer", "{n}", lambda n: str(n)),
        ("c_bigint", "bigint", "{n} + 5000000000", lambda n: str(n + 5000000000)),
        ("c_decimal", "decimal(9, 2)", "{n} + 0.25", lambda n: str(n) + ".25"),
        ("c_date", "date", "DATEADD(DAY, {n}, CONVERT(date, '20000101'))", None),
        ("c_datetime2", "datetime2(3)", "DATEADD(DAY, {n}, CONVERT(datetime2(3), '2000-01-01T10:11:12.123'))", None),
        ("c_varchar", "varchar(20)", "'m' + RIGHT('0000' + CONVERT(varchar(10), {n}), 5)", lambda n: "m%05d" % n),
        ("c_nvarchar", "nvarchar(20)", "NCHAR(1078) + RIGHT(N'0000' + CONVERT(nvarchar(10), {n}), 5)", lambda n: "\u0436%05d" % n),
        ("c_guid", "uniqueidentifier",
         "CONVERT(uniqueidentifier, '00000000-0000-0000-0000-' + RIGHT('00000000000' + CONVERT(varchar(12), {n}), 12))",
         lambda n: "00000000-0000-0000-0000-%012d" % n),
    ]

    def day(n):
        return (datetime.date(2000, 1, 1) + datetime.timedelta(days=n)).isoformat()

    def text(column, n):
        make = [t[3] for t in types if t[0] == column][0]
        if make:
            return make(n)
        return day(n) + (" 10:11:12.123" if column == "c_datetime2" else "")

    def bracket(name):
        return "[" + name.replace("]", "]]") + "]"

    def drop(name):
        return ("IF DB_ID({0}) IS NOT NULL BEGIN ALTER DATABASE {1} SET "
                "SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE {1}; END;\n"
                .format(q(name), bracket(name)))

    def rows_of(table, numbers):
        return "INSERT {} SELECT {} FROM ({}) AS x;\n".format(
            table, ", ".join(t[2].format(n="x.n") for t in types), numbers)

    def repeat(n, times):
        return "SELECT TOP ({}) n = {} FROM sys.all_columns AS a CROSS JOIN sys.all_columns AS b".format(times, n)

    def typed_table(table):
        # 500 rows of 5000, and one row each of 5001 to 5500.
        return ("CREATE TABLE {} ({});\n".format(table, ", ".join(
                    "{} {} {}NULL".format(t[0], t[1], "NOT " if t[0] == "c_int" else "") for t in types))
                + rows_of(table, repeat(5000, 500))
                + rows_of(table, "SELECT TOP (500) n = 5000 + ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) "
                          "FROM sys.all_columns AS a CROSS JOIN sys.all_columns AS b")
                + "".join("CREATE STATISTICS s_{1} ON {0} ({1}) WITH FULLSCAN, NORECOMPUTE;\n".format(table, t[0])
                          for t in types))

    def ran(out):
        """The first result, which is only there when the variants ran."""
        return [r for r in parse_result(out, columns) if r["set_id"].isdigit()]

    def script(parameters, supplied="", before="", after="", find_column=True,
               variants=("SELECT a = 1",)):
        text = """/* {} */
SET NOCOUNT ON;
CREATE TABLE #variants (variant_id integer NOT NULL, variant_name nvarchar(100) NULL, variant_sql nvarchar(max) NOT NULL);
INSERT #variants VALUES {};
""".format(uuid.uuid4(), ", ".join("({}, N'v', {})".format(i + 1, q(v)) for i, v in enumerate(variants)))
        if find_column:
            text += ("CREATE TABLE #parameters (parameter_name sysname, data_type nvarchar(256), find_values_in nvarchar(1000) NULL);\n"
                     "INSERT #parameters VALUES {};\n".format(", ".join(
                         "({}, {}, {})".format(q(n), q(t), "NULL" if f is None else q(f)) for n, t, f in parameters)))
        else:
            text += ("CREATE TABLE #parameters (parameter_name sysname, data_type nvarchar(256));\n"
                     "INSERT #parameters VALUES (N'@a', N'integer');\n")
        if supplied:
            text += ("CREATE TABLE #parameter_sets (set_id integer, parameter_name sysname, parameter_value nvarchar(max) NULL);\n"
                     "INSERT #parameter_sets VALUES {};\n".format(supplied))
        return text + before + "\nEXECUTE dbo.sp_CompareQueryVariants @runs = 1, @debug = 1;\n" + after

    def call(*args, **kwargs):
        """The output, the last result by (parameter, picked), and the values
        and names of the sets by set_id."""
        out = run_sql(server, password, script(*args, **kwargs), "find.sql", db)
        found = {(r["parameter_name"], r["picked"]): r for r in parse_result(out, FOUND_COLUMNS)
                 if r["set_id"].isdigit() and r["parameter_name"].startswith("@")}
        names = {int(r["id"]): r["name"] for r in parse_result(out, ["id", "name"]) if r["id"].isdigit()}
        sets = {}
        for r in parse_result(out, ["id", "name", "value"]):
            if r["id"].isdigit() and r["name"].startswith("@"):
                sets.setdefault(int(r["id"]), {})[r["name"]] = r["value"]
        return out, found, names, sets

    def picks(found, parameter):
        return [p for p in order if (parameter, p) in found]

    try:
        run_sql(server, password, drop(db) + drop(other) + "CREATE DATABASE {};\nCREATE DATABASE {};".format(
            bracket(db), bracket(other)), "find_create.sql")
        run_sql(server, password, "SET NOCOUNT ON;\n" + typed_table("dbo.later") + typed_table("dbo.same") + """
{later}
CREATE TABLE dbo.pair (a integer NOT NULL, b varchar(10) NULL, c integer NOT NULL, x xml NULL, small tinyint NOT NULL);
INSERT dbo.pair (a, b, c, small) SELECT TOP (300) 10, 'ten', 1, 255 FROM sys.all_columns;
INSERT dbo.pair (a, b, c, small) SELECT TOP (100) 20, 'twenty', 2, 254 FROM sys.all_columns;
CREATE SYNONYM dbo.pair_synonym FOR dbo.pair;
CREATE STATISTICS a ON dbo.pair (a) WITH FULLSCAN, NORECOMPUTE;
CREATE STATISTICS b ON dbo.pair (b) WITH FULLSCAN, NORECOMPUTE;
CREATE STATISTICS small ON dbo.pair (small) WITH FULLSCAN, NORECOMPUTE;
CREATE STATISTICS c_filtered ON dbo.pair (c) WHERE c = 1 WITH FULLSCAN, NORECOMPUTE;
INSERT dbo.pair (a, b, c, small) SELECT TOP (50) 30, 'thirty', 3, 254 FROM sys.all_columns;
CREATE TABLE dbo.nothing (a integer NOT NULL, b integer NULL);
CREATE STATISTICS a ON dbo.nothing (a) WITH FULLSCAN, NORECOMPUTE;
CREATE TABLE dbo.stale (a integer NOT NULL);
INSERT dbo.stale SELECT TOP (1000) 1 FROM sys.all_columns AS a CROSS JOIN sys.all_columns AS b;
CREATE STATISTICS a ON dbo.stale (a) WITH FULLSCAN;
INSERT dbo.stale SELECT TOP (3000) 2 FROM sys.all_columns AS a CROSS JOIN sys.all_columns AS b;
""".format(later=rows_of("dbo.later", repeat(9000, 300)) + rows_of("dbo.later", repeat(9500, 10))
           + rows_of("dbo.later", repeat(100, 40))), "find_tables.sql", db)
        run_sql(server, password, """SET NOCOUNT ON;
CREATE TABLE dbo.[odd t.a]]b'c] ([c]]d. e] integer NOT NULL);
INSERT dbo.[odd t.a]]b'c] SELECT TOP (100) 1 FROM sys.all_columns;
CREATE STATISTICS s ON dbo.[odd t.a]]b'c] ([c]]d. e]) WITH FULLSCAN, NORECOMPUTE;
INSERT dbo.[odd t.a]]b'c] SELECT TOP (60) 2 FROM sys.all_columns;
""", "find_other.sql", other)

        for column, data_type, _, _ in types:
            print("case: find: " + column)
            nullable = [] if column == "c_int" else ["NULL"]
            out, found, names, _ = call([("@p", data_type, "dbo.later." + column)])
            top = found.get(("@p", above), {})
            res.check(column + ": the value above the last step with the most rows, with an estimate far off",
                      top.get("parameter_value") == text(column, 9000) and top.get("actual_rows") == "300"
                      and top.get("set_id") == "1" and (number(top.get("estimated_rows")) or 300) < 100,
                      repr(top) + out[-600:])
            low = found.get(("@p", below), {})
            res.check(column + ": the value below the first step", low.get("parameter_value") == text(column, 100)
                      and low.get("actual_rows") == "40", repr(low))
            common, rare = found.get(("@p", "most common"), {}), found.get(("@p", "rare"), {})
            res.check(column + ": the most common value, with a good estimate",
                      common.get("parameter_value") == text(column, 5000) and common.get("actual_rows") == "500"
                      and 400 < (number(common.get("estimated_rows")) or 0) < 800, repr(common))
            res.check(column + ": a rare value", rare.get("actual_rows") == "1", repr(rare))
            res.check(column + ": these values and no others",
                      picks(found, "@p") == [above, below, "most common", "rare"] + nullable
                      and names.get(1) == "@p: " + above, repr(sorted(found)) + repr(names))
            res.check(column + ": the statistics and the steps", common.get("statistics_name") == "s_" + column
                      and common.get("rows_modified_since") == "350"
                      and common.get("first_histogram_step") == text(column, 5000)
                      and common.get("last_histogram_step") == text(column, 5500), repr(common))

            out, found, _, _ = call([("@p", data_type, "dbo.same." + column)])
            top = found.get(("@p", made_up), {})
            if column == "c_guid":
                res.check(column + ": nothing is made up", picks(found, "@p") == ["most common", "rare", "NULL"],
                          repr(sorted(found)) + out[-600:])
            else:
                value = text(column, 5500) + "z" if "char" in column else text(column, 5501)
                res.check(column + ": a made-up value just above the last step",
                          top.get("parameter_value") == value and top.get("actual_rows") == "0"
                          and picks(found, "@p") == [made_up, "most common", "rare"] + nullable,
                          repr(sorted(found)) + repr(top) + out[-600:])

        print("case: find: a parameter of another type than the column")
        out, found, _, _ = call([("@p", "varchar(5)", "dbo.later.c_varchar"), ("@d", "date", "dbo.later.c_datetime2"),
                                 ("@s", "tinyint", "dbo.pair.small")])
        res.check("values that do not fit are left out, with a message", "I left out 4 of the values for @p" in out
                  and picks(found, "@p") == ["NULL"], out[-900:])
        res.check("a datetime2 column gives a date", found.get(("@d", above), {}).get("parameter_value") == day(9000),
                  repr(found.get(("@d", above))))
        res.check("nothing above the highest value of the type", picks(found, "@s") == ["most common", "rare"],
                  repr(sorted(found)))

        print("case: find: two parameters on one table")
        out, found, names, sets = call([("@a", "integer", "dbo.pair.a"), ("@b", "varchar(10)", "dbo.pair.b")])
        first = sets.get(int(found.get(("@a", above), {}).get("set_id", 0)), {})
        res.check("the second value comes from the row that has the first", first == {"@a": "30", "@b": "thirty"},
                  repr(sets) + out[-900:])
        same = found.get(("@a", "most common"), {}).get("set_id")
        res.check("two equal sets are one set", same is not None
                  and same == found.get(("@b", "most common"), {}).get("set_id")
                  and len(set(tuple(sorted(s.items())) for s in sets.values())) == len(sets) == len(names),
                  repr(sets) + repr(names))
        # 'thirty' is below 'twenty' and above 'ten', so it is inside the histogram.
        res.check("a value that no row has goes with the most common one",
                  sets.get(int(found.get(("@b", made_up), {}).get("set_id", 0))) == {"@a": "10", "@b": "twentyz"},
                  repr(sets))

        print("case: find: two parameters on two tables")
        out, found, _, sets = call([("@a", "integer", "dbo.pair.a"), ("@b", "integer", "dbo.later.c_int")])
        res.check("the other table gives its most common value",
                  sets.get(int(found.get(("@a", above), {}).get("set_id", 0))) == {"@a": "30", "@b": "5000"}
                  and sets.get(int(found.get(("@b", above), {}).get("set_id", 0))) == {"@a": "10", "@b": "9000"},
                  repr(sets) + out[-900:])

        print("case: find: no statistics without a filter")
        out, found, _, _ = call([("@p", "integer", "dbo.pair.c")])
        res.check("only filtered statistics: a message, and values from the table",
                  "the column has only filtered statistics" in out and picks(found, "@p") == ["most common", "rare"]
                  and found[("@p", "most common")]["parameter_value"] == "1"
                  and found[("@p", "rare")]["parameter_value"] == "3"
                  and found[("@p", "rare")]["statistics_name"] == "NULL", repr(found) + out[-900:])
        run_sql(server, password, "SELECT a = CONVERT(integer, CASE WHEN x.n < 4 THEN x.n ELSE 4 END) INTO dbo.bare FROM "
                "(SELECT TOP (20) n = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) FROM sys.all_columns AS a) AS x;",
                "find_bare.sql", db)
        out, found, _, _ = call([("@p", "integer", "bare.a")])
        res.check("no statistics: a message, and values from the table", "the column has no statistics" in out
                  and found.get(("@p", "most common"), {}).get("actual_rows") == "17"
                  and found.get(("@p", "rare"), {}).get("actual_rows") == "1", repr(found) + out[-900:])

        print("case: find: another database, and a name with a space, a dot, a quote and a bracket")
        out, found, _, _ = call([("@p", "integer", "{}.dbo.[odd t.a]]b'c].[c]]d. e]".format(bracket(other)))])
        res.check("the value above the last step", found.get(("@p", above), {}).get("parameter_value") == "2"
                  and found.get(("@p", above), {}).get("actual_rows") == "60", repr(found) + out[-900:])

        print("case: find: an empty table")
        out, found, _, _ = call([("@p", "integer", "dbo.nothing.a")])
        res.check("no values: the procedure stops and says so", "I found no values for @p" in out
                  and "There are no parameter values to test with" in out and not ran(out), out[-900:])
        out, found, _, sets = call([("@p", "integer", "dbo.nothing.b")])
        res.check("a column that allows NULL gives NULL", sets == {1: {"@p": "NULL"}}
                  and found.get(("@p", "NULL"), {}).get("actual_rows") == "0", repr(found) + out[-900:])
        out, found, _, sets = call([("@p", "integer", "dbo.nothing.a")], supplied="(7, N'@p', N'3')")
        res.check("the caller's sets still run", sets == {1: {"@p": "3"}} and len(ran(out)) == 1, out[-900:])

        print("case: find: with the caller's sets")
        out, found, names, sets = call(
            [("@a", "integer", "dbo.pair.a"), ("@z", "integer", None)],
            supplied="(5, N'@a', N'1'), (5, N'@z', N'42'), (9, N'@a', N'10'), (9, N'@z', N'42')")
        res.check("they come first, and a found set that equals one is that set",
                  names.get(1) == "supplied 5" and names.get(2) == "supplied 9"
                  and names.get(3) == "@a: " + above and found.get(("@a", "most common"), {}).get("set_id") == "2"
                  and len(sets) == len(names), repr(names) + repr(sets) + out[-900:])
        res.check("a parameter with nothing to look in has the value of the first set",
                  sets.get(3) == {"@a": "30", "@z": "42"}, repr(sets))
        out, _, _, _ = call([("@a", "integer", "dbo.pair.a"), ("@z", "integer", None)])
        res.check("without a first set, the procedure stops and names it", "I have no value for @z" in out
                  and not ran(out), out[-900:])

        print("case: find: nothing to find")
        for label, out in (("no find_values_in column", call([], find_column=False)[0]),
                           ("only NULL in it", call([("@a", "integer", None)])[0])):
            res.check(label + ": the procedure stops, and says where values come from",
                      "There are no values to test" in out and "Finding parameter values" not in out
                      and not ran(out), out[-900:])

        print("case: find: the variants run with the values")
        query = "SELECT n = l.c_int, x = 1 FROM dbo.later AS l WHERE l.c_int = @p"
        out, found, _, _ = call([("@p", "integer", "dbo.later.c_int")], supplied="(7, N'@p', N'5001')",
                                variants=(query, query + " AND l.c_int < 9000"))
        rows = {(int(r["variant_id"]), r["set_id"]): r for r in ran(out)}
        same = [p for p in found if rows.get((1, found[p]["set_id"]), {}).get("result_rows") == found[p]["actual_rows"]
                and number(rows[(1, found[p]["set_id"])]["estimated_rows"]) is not None
                and abs(number(rows[(1, found[p]["set_id"])]["estimated_rows"]) - number(found[p]["estimated_rows"])) < 1]
        res.check("each set returns the rows, and has the estimate, that the last result shows",
                  len(found) >= 4 and len(same) == len(found), repr(found) + repr(rows))
        res.check("the caller's set is the first one",
                  rows.get((1, "1"), {}).get("parameter_set") == "supplied 7: @p = 5001", repr(rows.get((1, "1"))))
        top = found.get(("@p", above), {}).get("set_id")
        res.check("the wrong rewrite is only wrong above the last step",
                  [s for v, s in rows if v == 2 and rows[(v, s)]["results_match"] != "yes"] == [top]
                  and "Variant 2 did not return the same rows for 1 of {} sets: {}.".format(len(rows) // 2, top) in out,
                  repr(rows) + out[-900:])

        print("case: find: negative floats")
        run_sql(server, password, """SET NOCOUNT ON;
CREATE TABLE dbo.negative (f float NOT NULL, r real NOT NULL);
INSERT dbo.negative SELECT TOP (50) -10.5, -10.5 FROM sys.all_columns;
INSERT dbo.negative VALUES (-11.5, -11.5), (-9.25, -9.25);
CREATE STATISTICS f ON dbo.negative (f) WITH FULLSCAN, NORECOMPUTE;
CREATE STATISTICS r ON dbo.negative (r) WITH FULLSCAN, NORECOMPUTE;
INSERT dbo.negative SELECT TOP (20) -1.5, -1.5 FROM sys.all_columns;
""", "find_negative.sql", db)
        for column, data_type in (("f", "float"), ("r", "real")):
            out, found, _, _ = call([("@p", data_type, "dbo.negative." + column)],
                                    variants=("SELECT n.r FROM dbo.negative AS n WHERE n.{} = @p".format(column),))
            top, common = found.get(("@p", above), {}), found.get(("@p", "most common"), {})
            res.check(data_type + ": the values are right", number(top.get("parameter_value")) == -1.5
                      and top.get("actual_rows") == "20" and number(common.get("parameter_value")) == -10.5
                      and common.get("actual_rows") == "50" and number(common.get("last_histogram_step")) == -9.25
                      and "50" in [r["result_rows"] for r in ran(out)], repr(found) + out[-900:])

        for column in ("f", "r"):
            out, found, _, _ = call([("@p", "nvarchar(max)", "dbo.negative." + column)])
            top = found.get(("@p", above), {})
            res.check(column + " as nvarchar(max): the values are right", number(top.get("parameter_value")) == -1.5
                      and top.get("actual_rows") == "20", repr(found) + out[-900:])

        print("case: find: a value that changes in the type of the parameter")
        run_sql(server, password, """SET NOCOUNT ON;
CREATE TABLE dbo.moments (d datetime NOT NULL, o datetimeoffset(3) NOT NULL);
INSERT dbo.moments SELECT TOP (50) '2020-01-01T10:00:00.003', '2020-01-01T10:00:00.003+00:00' FROM sys.all_columns;
INSERT dbo.moments VALUES ('2020-01-02', '2020-01-02');
CREATE STATISTICS d ON dbo.moments (d) WITH FULLSCAN, NORECOMPUTE;
CREATE STATISTICS o ON dbo.moments (o) WITH FULLSCAN, NORECOMPUTE;
""", "find_moments.sql", db)
        gone = 'The value for @p that is called "most common" has no rows in the table. A datetime can change when it is converted to '
        out, found, _, _ = call([("@p", "date", "dbo.moments.d")])
        res.check("datetime as date: a message", found.get(("@p", "most common"), {}).get("actual_rows") == "0"
                  and gone + "date." in out and out.count("has no rows in the table") == 1, repr(found) + out[-900:])
        out, found, _, _ = call([("@p", "datetime", "dbo.moments.d")])
        res.check("datetime as datetime: the rows, and no message",
                  found.get(("@p", "most common"), {}).get("actual_rows") == "50"
                  and "has no rows in the table" not in out, repr(found) + out[-900:])
        out, found, _, _ = call([("@p", "datetime2(7)", "dbo.moments.o")])
        res.check("datetimeoffset as datetime2: the values are there",
                  found.get(("@p", "most common"), {}).get("actual_rows") == "50"
                  and "I left out" not in out, repr(found) + out[-900:])

        print("case: find: names and types that do not work")
        for value, data_type, message in (
                ("dbo.pair.nope", "integer", "there is no such table or view with that column"),
                ("dbo.pair_synonym.a", "integer", "A synonym does not work here"),
                ("nope.dbo.pair.a", "integer", "I can't find values for @p in nope.dbo.pair.a"),
                ("a", "integer", "has to name a table and a column"),
                ("dbo.pair.x", "integer", "I can't look for values in a column of type xml"),
                ("dbo.pair.a", "nope", "Can't use the data type nope of @p")):
            out = call([("@p", data_type, value)])[0]
            res.check(value + " as " + data_type + ": the procedure stops with a message",
                      message in out and not ran(out), out[-900:])

        print("case: find: statistics that are updated during the test")
        out, found, _, _ = call([("@p", "integer", "dbo.stale.a")])
        res.check("the value is picked from the old ones, and a message says so",
                  found.get(("@p", above), {}).get("parameter_value") == "2"
                  and "The statistics a on [cqv_test_find].[dbo].[stale] changed during the test" in out,
                  repr(found) + out[-900:])
        out = call([("@p", "integer", "dbo.later.c_int")])[0]
        res.check("no message when they were not", "changed during the test" not in out, out[-900:])

        print("case: find: every step has a message")
        res.check("the parameter, and each value that is counted", "Looking for values for @p in dbo.later.c_int" in out
                  and "Counting the rows for @p: most common" in out, out[-900:])

        print("case: find: a login that may not read everything")
        run_file(server, password, PROC_FILE, db)
        run_sql(server, password, "CREATE LOGIN [{0}] WITH PASSWORD = '{1}', CHECK_POLICY = OFF;\n"
                "CREATE USER [{0}] FOR LOGIN [{0}];\nGRANT SELECT ON dbo.pair (a) TO [{0}];\n"
                "GRANT EXECUTE ON dbo.sp_CompareQueryVariants TO [{0}];".format(login, "Cqv!" + os.urandom(12).hex()),
                "find_login.sql", db)
        as_login = {"before": "EXECUTE AS LOGIN = N'{}';".format(login), "after": "REVERT;"}
        out = call([("@p", "integer", "dbo.later.c_int")], **as_login)[0]
        res.check("a table it can't see", "or you may not see it" in out and not ran(out), out[-900:])
        out = call([("@p", "varchar(10)", "dbo.pair.b")], **as_login)[0]
        res.check("a column it may not read", "you may not read that column" in out and not ran(out), out[-900:])
        out = call([("@p", "integer", "{}.dbo.[odd t.a]]b'c].[c]]d. e]".format(bracket(other)))], **as_login)[0]
        res.check("a database it can't use", "I can't find values for @p" in out and not ran(out), out[-900:])
        out, found, _, _ = call([("@p", "integer", "dbo.pair.a")], **as_login)
        res.check("a column it may read: the values, without an estimate, and one message",
                  found.get(("@p", "most common"), {}).get("actual_rows") == "300"
                  and found[("@p", "most common")]["estimated_rows"] == "NULL"
                  and out.count("estimated_rows is NULL for the found values") == 1, repr(found) + out[-900:])
    finally:
        run_sql(server, password, drop(db) + drop(other)
                + "IF SUSER_ID(N'{0}') IS NOT NULL DROP LOGIN [{0}];".format(login), "find_drop.sql")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--server", default="SQL2022")
    ap.add_argument("--password", default="")
    ap.add_argument("--only", default="")
    ap.add_argument("--verbose", action="store_true")
    args = ap.parse_args()

    res = Results(args.verbose)
    server, password = args.server, args.password

    # The procedure must be in master, as the CI install leaves it.
    probe = run_sql(server, password,
                    "SELECT found = 'PROC=' + CONVERT(varchar(10), "
                    "OBJECT_ID(N'master.dbo.sp_CompareQueryVariants'));")
    if re.search(r"PROC=\d+", probe) is None:
        print("sp_CompareQueryVariants is not installed in master")
        return 1

    version = run_sql(server, password,
                      "SELECT v = 'MAJOR=' + CONVERT(varchar(10), "
                      "SERVERPROPERTY('ProductMajorVersion'));")
    found = re.search(r"MAJOR=(\d+)", version)
    cases = make_cases() + string_cases()
    if found and int(found.group(1)) >= 15:
        cases += utf8_cases()
    else:
        print("UTF-8 cases skipped: they need SQL Server 2019")
    if found and int(found.group(1)) >= 17:
        cases += json_vector_cases()
    else:
        print("json and vector cases skipped: they need SQL Server 2025")

    run_sql(server, password,
            "IF DB_ID(N'{0}') IS NOT NULL BEGIN ALTER DATABASE [{0}] SET "
            "SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [{0}]; END;\n"
            "CREATE DATABASE [{0}];".format(DB), "create_db.sql")
    try:
        for case in cases:
            if args.only and args.only.lower() not in case.name.lower():
                continue
            run_case(case, server, password, res)
        if not args.only or args.only.lower() in "help version source":
            run_help_and_source(server, password, res)
        if not args.only or args.only.lower() in "params":
            params_tests(server, password, res)
        if not args.only or args.only.lower() in "runs":
            runs_tests(server, password, res)
        if not args.only or args.only.lower() in "find":
            find_tests(server, password, res)
        if not args.only or args.only.lower() in "session":
            session_tests(server, password, res)
        if not args.only or args.only.lower() in "level":
            level_tests(server, password, res)
    finally:
        run_sql(server, password,
                "IF DB_ID(N'{0}') IS NOT NULL BEGIN ALTER DATABASE [{0}] SET "
                "SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [{0}]; END;"
                .format(DB), "drop_db.sql")

    print("\n{} passed, {} failed".format(res.passed, res.failed))
    return 1 if res.failed else 0


if __name__ == "__main__":
    sys.exit(main())
