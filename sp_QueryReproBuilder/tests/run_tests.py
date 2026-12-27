"""
sp_QueryReproBuilder generate-and-execute test harness
======================================================
sp_QueryReproBuilder reads a query plan and emits a RUNNABLE reproduction script
(the T-SQL in #repro_queries.executable_query, surfaced in the primary result set
keyed table_name = 'results'). @query_plan_xml = <ShowPlanXML> bypasses Query
Store and is the deterministic entry point this harness drives.

For every case the harness:
  1. GENERATES - feeds an embedded ShowPlanXML through @query_plan_xml and pulls
     the emitted repro out of the executable_query processing instruction
     (template_generate.sql; extracted from stdout, never INSERT ... EXECUTE).
  2. EXECUTES - hands the repro back and runs it for real with sys.sp_executesql
     inside BEGIN TRANSACTION ... ROLLBACK / TRY-CATCH (template_execute.sql).
     Compiling is not enough: many bugs in a generated repro are semantic and
     only surface when the script actually runs.
  3. ASSERTS - the repro built, is correct (param count/types/values and
     statement text preserved), and RAN.

Every plan is embedded as a string constant, so the suite is fully portable and
deterministic - it depends on no captured plan cache and no specific user
database. Plans reference sys objects (always present); the one case that needs
a real user table uses a small fixture the harness creates in tempdb and drops.

The exceptions are the procname: family, which covers @procedure_name
resolution (including three-part MyDb.dbo.MyProc pastes), the waitwindow:
case, which checks that wait stats cover the whole search window, and the psp:
cases, which check that @procedure_name finds Parameter Sensitive Plan variants
(SQL Server 2022 and later). All read Query Store in a real database, which no
synthetic plan can exercise, so they build and drop scratch databases of their
own. See run_procname_cases, run_wait_window_cases and run_psp_cases.

The authentic ParameterCompiledValue serializations used below (e.g. numeric as
(12.50), money as ($99.9500), datetimeoffset as '... +05:30', guid as
{guid'...'}) were captured from real sniffed plans on SQL Server, so the
embedded ParameterList entries match what the procedure sees in the wild.

Usage:
    python run_tests.py [--server SQL2022] [--password L!nt0044] [--only SUBSTR] [--verbose]

Exits 1 if any assertion fails.
"""

import argparse
import atexit
import base64
import html
import os
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.abspath(__file__))
GEN_TEMPLATE = os.path.join(HERE, "template_generate.sql")


def _sqlcmd_prefix():
    """The sqlcmd binary plus any connection args, overridable via environment
    so the harness runs both locally and in CI. Locally SQLCMD_BIN defaults to
    'sqlcmd' on PATH and SQLCMD_CONN_ARGS is empty; CI sets SQLCMD_BIN to the
    go-based sqlcmd and SQLCMD_CONN_ARGS to '-C -N disable' -- trust the
    container's self-signed cert and disable encryption, which the modern Go
    TLS stack needs to connect to the SQL Server 2017 container."""
    return [os.environ.get("SQLCMD_BIN", "sqlcmd")] + shlex.split(
        os.environ.get("SQLCMD_CONN_ARGS", ""))
EXEC_TEMPLATE = os.path.join(HERE, "template_execute.sql")

# Per-case .sql files are ephemeral; keep them out of the committed tests dir.
WORKDIR = tempfile.mkdtemp(prefix="qrb_tests_")
atexit.register(lambda: shutil.rmtree(WORKDIR, ignore_errors=True))
NS = "http://schemas.microsoft.com/sqlserver/2004/07/showplan"
FIXTURE = "tempdb.dbo.qrb_repro_fixture"

# Authentic ParameterCompiledValue serializations captured from real sniffed
# plans on SQL Server. Kept as constants so the embedded plans stay honest.
CV = {
    "int_5": "(5)",
    "bigint": "(123456789)",
    "numeric_38_2": "(12.50)",
    "decimal_38_10": "(3.1415926535)",
    "money": "($99.9500)",
    "float": "(2.2500000000000000e+000)",
    "real": "(1.5000000000000000e+000)",
    "bit": "(1)",
    "datetime": "'2020-01-15 10:20:30.123'",
    "datetime2_7": "'2020-01-15 10:20:30.1234567'",
    "datetimeoffset": "'2020-01-15 10:20:30.1234567 +05:30'",
    "date": "'2020-01-15'",
    "time_7": "'10:20:30.1234567'",
    "guid": "{guid'6F9619FF-8B86-D011-B42D-00C04FC964FF'}",
    "varchar_8000": "'Autobiographer'",
    "nvarchar_40": "N'Community'",
    "varbinary_8": "0x0102030405060708",
}

# Warning text the procedure emits when a parameter is declared in the query
# text but absent from the plan ParameterList (the documented '?' fill-in path).
QMARK_WARNING = "were not found in the plan ParameterList"

# Warning text for CLR spatial values (the plan does not record the SRID) and
# sql_variant values (the plan does not record the base type).
SRID_WARNING = "does not record its SRID"
VARIANT_WARNING = "does not record the base type"


# ------------------------------------------------------------------ plan builder

def xesc(s):
    """Escape a string for an XML double-quoted attribute value.

    CR/LF/TAB become numeric character references: a literal CR/TAB in an
    attribute is normalized by the XML parser, so to make the procedure actually
    see a carriage return in a compiled value (as real plans store it, via
    &#x0D;) we emit &#13; etc.
    """
    return (s.replace("&", "&amp;").replace("<", "&lt;")
             .replace(">", "&gt;").replace('"', "&quot;")
             .replace("\r", "&#13;").replace("\n", "&#10;").replace("\t", "&#9;"))


def make_plan(stmt_text, params=None, body_extra="", statements_extra="", body_pre="",
              stmt_pre="", set_options=""):
    """Build a minimal well-formed ShowPlanXML the procedure can parse.

    stmt_text: StatementText. For a parameterized repro it must begin with the
        '(@name type, ...)' prefix exactly as SQL Server stores it; the procedure
        strips that prefix and rebuilds the declaration list from the
        ParameterList (not from the text).
    params: list of (column, datatype, compiled_value) -> a ParameterList. Pass
        None to omit the ParameterList entirely (drives the '?' fill-in path when
        the text still declares parameters).
    body_pre: raw XML injected BEFORE the query's ParameterList (e.g. a decoy
        ParameterList, to probe the first-ParameterList-wins extraction).
    stmt_pre: raw XML for statements placed BEFORE the query's statement, such as
        the CREATE PROCEDURE header statement of a cached procedure plan, which
        has no QueryPlan.
    set_options: raw StatementSetOptions element placed before the QueryPlan.
    """
    plist = ""
    if params is not None:
        rows = "".join(
            '<ColumnReference Column="{}" ParameterDataType="{}" '
            'ParameterCompiledValue="{}"/>'.format(xesc(c), xesc(dt), xesc(cv))
            for (c, dt, cv) in params
        )
        plist = "<ParameterList>{}</ParameterList>".format(rows)
    return (
        '<ShowPlanXML xmlns="{ns}">'
        '<BatchSequence><Batch><Statements>'
        '{sp}'
        '<StmtSimple StatementText="{st}">'
        '{so}'
        '<QueryPlan>'
        '<RelOp NodeId="0" PhysicalOp="Clustered Index Scan" LogicalOp="Clustered Index Scan">'
        '{bp}{pl}{be}'
        '</RelOp>'
        '</QueryPlan>'
        '</StmtSimple>{se}'
        '</Statements></Batch></BatchSequence>'
        '</ShowPlanXML>'
    ).format(ns=NS, st=xesc(stmt_text), pl=plist, be=body_extra, se=statements_extra, bp=body_pre,
               sp=stmt_pre, so=set_options)


# An internal-operator ParameterList (nested ColumnReference, no
# ParameterDataType), like the ones XML-reader / UDF operators emit. It
# serializes as <ParameterList> too, which is what makes it a decoy for the
# procedure's substring-based first-ParameterList extraction.
DECOY_PLIST = ('<ParameterList><ScalarOperator ScalarString="[Union1008]">'
               '<Identifier><ColumnReference Column="Union1008"/></Identifier>'
               '</ScalarOperator></ParameterList>')


# ------------------------------------------------------------------ sqlcmd plumbing

def _write_sql(path, sql):
    """Write a case file as UTF-8 with BOM so go-sqlcmd reads any N'...' unicode
    correctly."""
    with open(path, "w", encoding="utf-8-sig") as f:
        f.write(sql)


def _run_sql_file(server, password, path):
    cmd = [
        *_sqlcmd_prefix(),
        "-S", server, "-U", "sa", "-P", password,
        "-d", "master", "-i", path, "-y", "0", "-h", "-1",
    ]
    # Capture bytes and decode as UTF-8: go-sqlcmd emits UTF-8 on stdout, so a
    # unicode repro survives the round trip (text=True would use the console
    # code page on Windows and mangle it).
    r = subprocess.run(cmd, capture_output=True, timeout=180)
    out = (r.stdout or b"").decode("utf-8", errors="replace")
    err = (r.stderr or b"").decode("utf-8", errors="replace")
    return out + "\n" + err


def find_sql_errors(text):
    """Return SQL errors of severity 15 (syntax) or higher. go-sqlcmd reports
    errors on stdout, so callers pass the combined stream."""
    if not text:
        return []
    return re.findall(r"Msg \d+, Level (?:1[5-9]|2\d)[^\n]*", text)


def generate(server, password, plan_text):
    """Run one plan through the procedure and pull the emitted repro out of the
    executable_query processing instruction on stdout."""
    with open(GEN_TEMPLATE, "r", encoding="utf-8") as f:
        tmpl = f.read()
    sql = tmpl.replace("@@PLAN@@", plan_text.replace("'", "''"))
    path = os.path.join(WORKDIR, "_gen_case.sql")
    _write_sql(path, sql)
    out = _run_sql_file(server, password, path)

    res = {"raw": out, "repro": None, "proc_error": None, "no_repro": False,
           "sql_errors": find_sql_errors(out)}

    m = re.search(r"PROC_ERROR:\s*(.+)", out)
    if m:
        res["proc_error"] = m.group(1).strip()

    # The repro renders as a processing instruction: <?_ ...repro... ?>. Its
    # content is emitted raw (entities decoded), so it is extracted verbatim.
    m = re.search(r"<\?_(.*?)\?>", out, re.DOTALL)
    if m:
        res["repro"] = m.group(1).strip("\r\n").lstrip()

    if res["repro"] is None:
        res["no_repro"] = True
    return res


def _b64_assignments(repro):
    b = base64.b64encode(repro.encode("utf-16-le")).decode("ascii")
    chunks = [b[i:i + 7000] for i in range(0, len(b), 7000)]
    return "\n".join("SET @b64 = @b64 + '%s';" % c for c in chunks)


RUNNER_PLAIN = """\
BEGIN TRANSACTION;
BEGIN TRY
    EXECUTE sys.sp_executesql @repro;
    PRINT 'EXEC_RESULT: PASS';
END TRY
BEGIN CATCH
    PRINT 'EXEC_RESULT: FAIL Msg ' + CONVERT(varchar(20), ERROR_NUMBER()) +
          ' Lvl ' + CONVERT(varchar(20), ERROR_SEVERITY()) +
          ' : ' + LEFT(ERROR_MESSAGE(), 300);
END CATCH;
IF XACT_STATE() <> 0
    ROLLBACK TRANSACTION;
"""

RUNNER_ECHO = """\
CREATE TABLE #echo (col_a int NULL, col_s nvarchar(100) NULL, col_b int NULL);
BEGIN TRANSACTION;
BEGIN TRY
    INSERT #echo
    EXECUTE sys.sp_executesql @repro;
    PRINT 'EXEC_RESULT: PASS';
    SELECT echo_line =
        'ECHO: a=[' + ISNULL(CONVERT(varchar(20), e.col_a), '<null>') +
        '] s=[' + ISNULL(e.col_s, '<null>') +
        '] b=[' + ISNULL(CONVERT(varchar(20), e.col_b), '<null>') + ']'
    FROM #echo AS e;
END TRY
BEGIN CATCH
    PRINT 'EXEC_RESULT: FAIL Msg ' + CONVERT(varchar(20), ERROR_NUMBER()) +
          ' Lvl ' + CONVERT(varchar(20), ERROR_SEVERITY()) +
          ' : ' + LEFT(ERROR_MESSAGE(), 300);
END CATCH;
IF XACT_STATE() <> 0
    ROLLBACK TRANSACTION;
"""


def execute(server, password, repro, echo=False):
    """Execute a repro for real, inside a rolled-back transaction. Returns the
    EXEC_RESULT verdict and (for echo cases) the actually-bound values."""
    with open(EXEC_TEMPLATE, "r", encoding="utf-8") as f:
        tmpl = f.read()
    sql = (tmpl.replace("@@B64_ASSIGNMENTS@@", _b64_assignments(repro))
                .replace("@@RUNNER@@", RUNNER_ECHO if echo else RUNNER_PLAIN))
    path = os.path.join(WORKDIR, "_exec_case.sql")
    _write_sql(path, sql)
    out = _run_sql_file(server, password, path)

    res = {"raw": out, "exec_result": None, "echo": None,
           "sql_errors": find_sql_errors(out)}
    m = re.search(r"EXEC_RESULT:\s*(PASS|FAIL[^\n]*)", out)
    if m:
        res["exec_result"] = "PASS" if m.group(1) == "PASS" else m.group(1).strip()
    m = re.search(r"ECHO: a=\[(.*?)\] s=\[(.*?)\] b=\[(.*?)\]", out)
    if m:
        res["echo"] = {"a": m.group(1), "s": m.group(2), "b": m.group(3)}
    return res


# ------------------------------------------------------------------ repro parsing

def sql_literal_segments(text):
    """Yield (start, end, content) for each N'...'-quoted literal in order, with
    '' collapsed back to a single quote in content."""
    segs = []
    i = 0
    n = len(text)
    while i < n:
        q = text.find("'", i)
        if q < 0:
            break
        j = q + 1
        buf = []
        while j < n:
            if text[j] == "'":
                if j + 1 < n and text[j + 1] == "'":
                    buf.append("'")
                    j += 2
                    continue
                break
            buf.append(text[j])
            j += 1
        segs.append((q, j, "".join(buf)))
        i = j + 1
    return segs


def split_top_values(s):
    """Split an sp_executesql trailing value list on top-level commas (commas
    that are not inside a string literal)."""
    vals = []
    cur = []
    i = 0
    n = len(s)
    in_str = False
    while i < n:
        ch = s[i]
        if ch == "'":
            in_str = not in_str
            cur.append(ch)
            i += 1
            continue
        if not in_str and ch == ",":
            vals.append("".join(cur).strip())
            cur = []
            i += 1
            while i < n and s[i] == " ":
                i += 1
            continue
        cur.append(ch)
        i += 1
    last = "".join(cur).strip()
    if last:
        vals.append(last)
    return vals


# ------------------------------------------------------------------ test battery

XT_NO_PLAN = "No statement in this plan document has a query plan"
XT_VARIABLES = "The statement text has variables that the plan has no values for"


XT_DISPATCHER = "parameter sensitive plan dispatcher"


def build_cases():
    cases = []

    def add(name, plan, checks, echo=False, note=""):
        cases.append({"name": name, "plan": plan, "checks": checks,
                      "echo": echo, "note": note})

    # ---------- The statement of a plan given as XML (xmltext) ---------------
    for label, stmt in (
        ("end", "END; SELECT c = 1;"),
        ("end_no_semicolon", "END SELECT c = 1;"),
        ("else", "ELSE SELECT c = 1;"),
        ("end_try", "END TRY\r\nBEGIN CATCH\r\n    SELECT c = 1;"),
        ("end_catch", "END CATCH;\r\nSELECT c = 1;"),
        ("mixed", "end /* a */ ; -- b\r\nElSe\r\nbegin SELECT c = 1;"),
        ("end_else", "END\r\nELSE\r\nSELECT c = 1;"),
    ):
        add("xmltext:%s_removed" % label, make_plan(stmt),
            {"must_exec": True, "repro_contains": "SELECT c = 1;",
             "values_absent": ["END;", "END SELECT", "ELSE", "END TRY", "END CATCH", "ElSe"]})

    for label, stmt in (
        ("end_word", "EndTime: SELECT c = 1;"),
        ("else_word", "ElseWhere: SELECT c = 1;"),
        ("end_conversation", "END CONVERSATION 'x';"),
    ):
        add("xmltext:%s_kept" % label, make_plan(stmt), {"repro_contains": stmt})

    hint = ("option (PLAN PER VALUE(ObjectID = 1, QueryVariantID = 1, "
            "predicate_range([d].[dbo].[t].[v] = @v, 100.0, 1000.0)))")
    add("xmltext:hint_at_end_is_removed",
        make_plan("SELECT c = 1 " + hint, params=[("@v", "int", "(5)")]),
        {"must_exec": True, "values_absent": ["PLAN PER VALUE("],
         "repro_contains": "parameter sensitive plan variant"})
    add("xmltext:variant_plan_hint_is_removed",
        make_plan("SELECT c = 1 OPTION (PLAN PER VALUE(ObjectID = 1, QueryVariantID = 1, "
                  "predicate_range([d].[dbo].[t].[v] = @v, 100.0, 1000.0)), MAXDOP 1)",
                  params=[("@v", "int", "(5)")]).replace("<QueryPlan>", '<QueryPlan QueryVariantID="1">'),
        {"must_exec": True, "values_absent": ["PLAN PER VALUE("],
         "repro_contains": "parameter sensitive plan variant"})
    add("xmltext:hint_in_a_string_stays",
        make_plan("SELECT c = 'option (PLAN PER VALUE(x))'"),
        {"must_exec": True, "repro_contains": "'option (PLAN PER VALUE(x))'",
         "values_absent": ["parameter sensitive plan variant"]})

    no_plan = make_plan("SELECT 1;").split("<StmtSimple")[0]
    end = "</Statements></Batch></BatchSequence></ShowPlanXML>"
    add("xmltext:no_usable_plan_warns",
        no_plan + '<StmtSimple StatementText="SET NOCOUNT ON;"/>' + end,
        {"repro_contains": XT_NO_PLAN, "values_absent": ["has a cursor"]})
    add("xmltext:no_usable_plan_names_the_cursor",
        no_plan + '<StmtSimple StatementText="SET NOCOUNT ON;"/>'
        '<StmtCursor StatementText="DECLARE xt_cur CURSOR FOR SELECT 1;">'
        '<CursorPlan CursorName="xt_cur"/></StmtCursor>' + end,
        {"repro_contains": "The document has a cursor, xt_cur,"})

    for label, stmt in (
        ("variable", "SELECT c = 1 WHERE 1 = @x;"),
        ("variable_after_string", "SELECT c = 'a@b' WHERE 'it''s' = @x;"),
        ("declare_uses_another", "DECLARE @i int = @x;"),
        ("name_of_a_digit", "SELECT c = 1 WHERE 1 = @0;"),
        ("name_after_a_digit", "SELECT c = 1 WHERE 1 = @1x;"),
        ("comma_in_parentheses", "DECLARE @i int = COALESCE(1, @x);"),
        ("comma_after_the_declare", "DECLARE @i int; SELECT @i = 1, @x = 2;"),
    ):
        add("xmltext:%s_warns" % label, make_plan(stmt), {"repro_contains": XT_VARIABLES})

    for label, stmt in (
        ("global", "SELECT c = @@SPID;"),
        ("email_and_strings", "SELECT c = 1 WHERE 'a@b.com' LIKE '%@b.com' AND N'@x' <> N'';"),
        ("comments_and_names", "SELECT [@a] = 1, \"@b\" = 2 /* @c */ -- @d"),
        ("declare_own", "DECLARE @i int = 1;"),
        ("declare_then_select", "DECLARE @x int; SELECT @x = COUNT(*) FROM sys.objects;"),
        ("declare_then_set", "DECLARE @x int; SET @x = (SELECT COUNT(*) FROM sys.objects);"),
        ("declare_table", "DECLARE @tv table (id int); INSERT @tv SELECT 1;"),
        ("declare_two", "DECLARE @x int = (SELECT 1), @y int = (SELECT 2); SELECT @y, @x;"),
        ("declare_later", "DECLARE @x int = 1;\r\nDECLARE /* a */ @y decimal(10, 2), -- b\r\n@0 int;\r\nSELECT @y, @0;"),
    ):
        add("xmltext:%s_no_warning" % label, make_plan(stmt),
            {"must_exec": True, "values_absent": [XT_VARIABLES]})

    add("xmltext:nested_comment_removed",
        make_plan("END /* a /* b */ c */ SELECT c = 1;"),
        {"must_exec": True, "repro_contains": "SELECT c = 1;", "values_absent": ["c */ SELECT"]})
    add("xmltext:header_with_more_spaces",
        make_plan("CREATE   PROCEDURE dbo.p @a integer AS SELECT c = @a;"),
        {"repro_contains": "header of a procedure", "values_absent": [XT_VARIABLES]})

    dispatcher = ('<StmtSimple StatementText="SELECT c = 0;" StatementType="MULTIPLE PLAN">'
                  '<Dispatcher/></StmtSimple>')
    add("xmltext:dispatcher_before_warns",
        make_plan("SELECT c = 1;", stmt_pre=dispatcher),
        {"must_exec": True, "repro_contains": XT_DISPATCHER})
    add("xmltext:dispatcher_after_no_warning",
        make_plan("SELECT c = 1;", statements_extra=dispatcher),
        {"must_exec": True, "values_absent": [XT_DISPATCHER]})
    add("xmltext:dispatcher_alone_warns",
        make_plan("SELECT 1;").split("<StmtSimple")[0] + dispatcher +
        "</Statements></Batch></BatchSequence></ShowPlanXML>",
        {"repro_contains": XT_DISPATCHER})


    # ---------- Parameterized, scaled/precision and edge types --------------
    # Each embeds the authentic ParameterCompiledValue for its type and asserts
    # the declared type round-trips into the sp_executesql declaration list and
    # the repro RUNS. This is the core of the required coverage: numeric(38,2),
    # decimal, varchar(8000), nvarchar(max), datetime2, datetimeoffset, plus a
    # broad type sweep.
    typed = [
        ("p_int", "@p", "int", CV["int_5"],
         "SELECT c = COUNT_BIG(*) FROM sys.all_columns AS ac WHERE ac.column_id = @p", ["5"]),
        ("p_bigint", "@p", "bigint", CV["bigint"],
         "SELECT c = COUNT_BIG(*) FROM sys.all_columns AS ac WHERE ac.object_id = @p", ["123456789"]),
        ("p_numeric_38_2", "@amt", "numeric(38,2)", CV["numeric_38_2"],
         "SELECT c = COUNT_BIG(*) FROM sys.all_columns AS ac WHERE ac.column_id > @amt", ["12.50"]),
        ("p_decimal_38_10", "@d", "decimal(38,10)", CV["decimal_38_10"],
         "SELECT c = COUNT_BIG(*) FROM sys.all_columns AS ac WHERE ac.column_id > @d", ["3.1415926535"]),
        ("p_money", "@m", "money", CV["money"],
         "SELECT c = COUNT_BIG(*) FROM sys.all_columns AS ac WHERE ac.column_id > @m", ["$99.9500"]),
        ("p_float", "@f", "float", CV["float"],
         "SELECT c = COUNT_BIG(*) FROM sys.all_columns AS ac WHERE ac.column_id > @f", None),
        ("p_real", "@r", "real", CV["real"],
         "SELECT c = COUNT_BIG(*) FROM sys.all_columns AS ac WHERE ac.column_id > @r", None),
        ("p_bit", "@b", "bit", CV["bit"],
         "SELECT c = COUNT_BIG(*) FROM sys.all_columns AS ac WHERE ac.is_nullable = @b", None),
        ("p_datetime", "@d", "datetime", CV["datetime"],
         "SELECT c = COUNT_BIG(*) FROM sys.objects AS o WHERE o.modify_date > @d", None),
        ("p_datetime2_7", "@d", "datetime2(7)", CV["datetime2_7"],
         "SELECT c = COUNT_BIG(*) FROM sys.objects AS o WHERE o.modify_date > @d", None),
        ("p_datetimeoffset", "@d", "datetimeoffset(7)", CV["datetimeoffset"],
         "SELECT c = COUNT_BIG(*) FROM sys.objects AS o WHERE o.modify_date > @d", None),
        ("p_date", "@d", "date", CV["date"],
         "SELECT c = COUNT_BIG(*) FROM sys.objects AS o WHERE CONVERT(date, o.modify_date) > @d", None),
        ("p_time_7", "@t", "time(7)", CV["time_7"],
         "SELECT c = COUNT_BIG(*) FROM sys.objects AS o WHERE CONVERT(time(7), o.modify_date) > @t", None),
        ("p_uniqueidentifier", "@g", "uniqueidentifier", CV["guid"],
         "SELECT c = COUNT_BIG(*) FROM sys.objects AS o WHERE o.object_id > 0 AND @g IS NOT NULL", None),
        ("p_varchar_8000", "@nm", "varchar(8000)", CV["varchar_8000"],
         "SELECT c = COUNT_BIG(*) FROM sys.all_columns AS ac WHERE ac.name = @nm", ["'Autobiographer'"]),
        ("p_nvarchar_40", "@nm", "nvarchar(40)", CV["nvarchar_40"],
         "SELECT c = COUNT_BIG(*) FROM sys.all_columns AS ac WHERE ac.name = @nm", ["N'Community'"]),
        ("p_nvarchar_max", "@b", "nvarchar(max)", "N'hello'",
         "SELECT c = COUNT_BIG(*) FROM sys.all_columns AS ac WHERE CONVERT(nvarchar(max), ac.name) = @b", ["N'hello'"]),
        ("p_varbinary_8", "@vb", "varbinary(8)", CV["varbinary_8"],
         "SELECT c = COUNT_BIG(*) FROM sys.all_columns AS ac WHERE @vb IS NOT NULL AND ac.column_id > 0", None),
    ]
    for (name, pn, dt, cv, body, present) in typed:
        stmt = "(%s %s)%s" % (pn, dt, body)
        add("type:%s" % name,
            make_plan(stmt, params=[(pn, dt, cv)]),
            {"must_exec": True, "expect_params": [(pn, dt)],
             "values_present": present})

    # ---------- No-parameter plans ----------------------------------------
    add("noparam:sys",
        make_plan("SELECT c = COUNT_BIG(*) FROM sys.all_objects AS o WHERE o.object_id > 0"),
        {"must_exec": True})

    # ---------- Long statement text: > 4000 and > 8000 --------------------
    pred_5k = " OR ".join("o.object_id = %d" % k for k in range(0, 300))   # ~ 5k chars
    add("long:stmt_gt4000",
        make_plan("SELECT c = COUNT_BIG(*) FROM sys.all_objects AS o WHERE " + pred_5k),
        {"must_exec": True, "min_repro_len": 4000})

    pred_9k = " OR ".join("o.object_id = %d" % k for k in range(0, 900))   # ~ 16k chars
    add("long:stmt_gt8000",
        make_plan("SELECT c = COUNT_BIG(*) FROM sys.all_objects AS o WHERE " + pred_9k),
        {"must_exec": True, "min_repro_len": 8000})

    long_in = ",".join("@p%d" % k for k in range(1, 400))
    long_decls = ",".join("@p%d int" % k for k in range(1, 400))
    add("long:param_stmt_gt8000",
        make_plan("(%s)SELECT c = COUNT_BIG(*) FROM sys.all_columns AS ac WHERE ac.column_id IN (%s)"
                  % (long_decls, long_in),
                  params=[("@p%d" % k, "int", "(%d)" % k) for k in range(1, 400)]),
        {"must_exec": True, "min_repro_len": 8000})

    # ---------- Entity characters (& < > ') in statement text -------------
    add("entity:literal_lt_gt_amp",
        make_plan("SELECT c = COUNT_BIG(*) FROM sys.all_columns AS ac WHERE ac.name = N'a<b>&c'"),
        {"must_exec": True, "stmt_contains": "a<b>&c"})

    add("entity:gt_lt_in_query",
        make_plan("SELECT x = (SELECT 1 WHERE 3 < 5 AND 5 > 3)"),
        {"must_exec": True})

    # Entity characters in a parameter's compiled value (authentic plans double
    # the quote inside the attribute: ParameterCompiledValue="N'O''Brien & <x>'").
    add("entity:param_value_quote_entity",
        make_plan("(@n nvarchar(40))SELECT c = COUNT_BIG(*) FROM sys.all_columns AS ac WHERE ac.name = @n",
                  params=[("@n", "nvarchar(40)", "N'O''Brien & <x>'")]),
        {"must_exec": True, "values_present": ["O''Brien"]})

    # ---------- Apostrophes -------------------------------------------------
    # Apostrophe inside a parameterized statement: must be re-doubled when the
    # statement is wrapped in the outer N'...' for sp_executesql.
    add("apostrophe:in_param_stmt",
        make_plan("(@x int)SELECT c = COUNT_BIG(*) FROM sys.all_columns AS ac "
                  "WHERE ac.name = N'O''Brien' AND ac.column_id = @x",
                  params=[("@x", "int", "(1)")]),
        {"must_exec": True, "stmt_contains": "O'"})

    # Apostrophe inside a non-parameterized statement (emitted as raw text).
    add("apostrophe:in_raw_stmt",
        make_plan("SELECT c = COUNT_BIG(*) FROM sys.all_columns AS ac WHERE ac.name = N'D''Angelo'"),
        {"must_exec": True, "stmt_contains": "D'"})

    # ---------- Unicode / N-literal ---------------------------------------
    # Literal kept as \u escapes so this file stays ASCII; at runtime the string
    # carries real U+00E9 (e-acute) and U+4E2D U+6587 (Chinese).
    add("unicode:n_literal",
        make_plan("SELECT c = COUNT_BIG(*) FROM sys.all_columns AS ac "
                  "WHERE ac.name = N'" + chr(0x00e9) + chr(0x4e2d) + chr(0x6587) + "'"),
        {"must_exec": True, "stmt_contains": chr(0x4e2d) + chr(0x6587)})

    # ---------- Alignment / multi-parameter --------------------------------
    add("align:autoparam_12",
        make_plan("(@1 int,@2 int,@3 int,@4 int,@5 int,@6 int,@7 int,@8 int,@9 int,@10 int,@11 int,@12 int)"
                  "SELECT c = COUNT_BIG(*) FROM sys.all_columns AS ac WHERE ac.column_id IN "
                  "(@1,@2,@3,@4,@5,@6,@7,@8,@9,@10,@11,@12)",
                  params=[("@%d" % k, "int", "(%d)" % k) for k in range(1, 13)]),
        {"must_exec": True, "align_check": True,
         "expect_params": [("@%d" % k, "int") for k in range(1, 13)]})

    # Declared order (@z, @a) differs from ParameterList order (@a, @z) and the
    # types differ; both declaration and value lists must sort by name so value i
    # binds to declaration i.
    add("align:name_order_mismatch",
        make_plan("(@z int, @a nvarchar(20))SELECT c = COUNT_BIG(*) FROM sys.all_columns AS ac "
                  "WHERE ac.column_id = @z AND ac.name = @a",
                  params=[("@a", "nvarchar(20)", "N'hi'"), ("@z", "int", "(5)")]),
        {"must_exec": True, "align_check": True,
         "expect_params": [("@a", "nvarchar(20)"), ("@z", "int")]})

    # ---------- Control characters in a parameter value --------------------
    # A sniffed string value with an embedded CR/LF is realistic (addresses,
    # JSON, SQL). The value list is built with FOR XML ... value('./text()[1]');
    # the marker after the control char must survive (not be truncated).
    add("control:cr_in_value",
        make_plan("(@s nvarchar(50))SELECT col_a = 1, col_s = @s, col_b = 2",
                  params=[("@s", "nvarchar(50)", "N'AAA" + chr(13) + "ZZZ'")]),
        {"must_exec": True, "repro_contains": "ZZZ"})

    add("control:lf_in_value",
        make_plan("(@s nvarchar(50))SELECT col_a = 1, col_s = @s, col_b = 2",
                  params=[("@s", "nvarchar(50)", "N'AAA" + chr(10) + "ZZZ'")]),
        {"must_exec": True, "repro_contains": "ZZZ"})

    # ---------- Embedded constant -----------------------------------------
    add("const:embedded_42",
        make_plan("SELECT c = COUNT_BIG(*) FROM sys.all_columns AS ac WHERE ac.column_id = 42",
                  body_extra='<IndexScan><Predicate><ScalarOperator>'
                             '<Const ConstValue="(42)"/></ScalarOperator></Predicate></IndexScan>'),
        {"must_exec": True})

    # ---------- Issue 1029 -------------------------------------------------
    for tag, op, body in (
        ("table_scan", "Table Scan",
         '<TableScan><Predicate><ScalarOperator><Const ConstValue="(4271)"/></ScalarOperator></Predicate></TableScan>'),
        ("filter", "Filter",
         '<Filter><Predicate><ScalarOperator><Const ConstValue="(4271)"/></ScalarOperator></Predicate></Filter>'),
    ):
        plan = make_plan("SELECT c = COUNT_BIG(*) FROM sys.all_columns AS ac option (recompile)",
                         body_extra=body).replace('PhysicalOp="Clustered Index Scan"', 'PhysicalOp="%s"' % op)
        add("const:" + tag, plan, {"must_exec": True, "raw_contains": "4271"})

    cond = ('<StmtCond StatementText="IF EXISTS (SELECT 1)"><Condition><QueryPlan>'
            '<ParameterList><ColumnReference Column="@x" ParameterDataType="int" ParameterCompiledValue="(1)"/>'
            '</ParameterList></QueryPlan></Condition></StmtCond>')
    add("cond:params_of_the_statement",
        make_plan("SELECT c = COUNT_BIG(*) FROM sys.all_columns AS ac WHERE ac.column_id = @p",
                  params=[("@p", "int", "(1)")], stmt_pre=cond),
        {"must_exec": True, "decls_contain": ["@p int"], 
         "stmt_contains": "statements that have a query plan"})

    for tag, decl in (
        ("decimal_output", "@p decimal(18,2) output,@id int"),
        ("leading_space", " @p int,@id int"),
        ("leading_line_break", "\r\n@p int,@id int"),
        ("tabs", "@p\tint,\t@id\tint"),
        ("line_break", "@p int,\r\n    @id int"),
        ("default_and_comment", "@p AS int = 2 /* ), x */,@id varchar (10) = 'a,b)' -- ,)\n"),
    ):
        add("decl:" + tag,
            make_plan("(" + decl + ")SELECT c = COUNT_BIG(*) FROM sys.all_columns AS ac",
                      params=None),
            {"expect_qmark": True, "values_present": ["?, ?"], "values_absent": ["could not be read"]})

    # Plain lists are read together, without the walk. An item that is not a
    # name and a type, here after two spaces, leaves its list to the walk.
    for tag, decl in (
        ("plain_sizes", "@p decimal(18,2),@s nvarchar(max),@id int"),
        ("plain_spaces_and_as", "@p AS decimal(18,2), @s nvarchar(max) , @id int"),
        ("plain_falls_back", "@p decimal(18,2),  @s nvarchar(max),@id int"),
    ):
        add("decl:" + tag,
            make_plan("(" + decl + ")SELECT c = COUNT_BIG(*) FROM sys.all_columns AS ac",
                      params=None),
            {"expect_qmark": True, "values_present": ["?, ?, ?"],
             "decls_contain": ["@p decimal(18,2)", "@s nvarchar(max)", "@id int"],
             "values_absent": ["could not be read"]})

    # A list with no end gets the warning, not an error.
    for tag, decl in (
        ("no_end", "@p int,@id int "),
        ("no_end_after_size", "@p decimal(18,2),@id int "),
    ):
        add("decl:" + tag,
            make_plan("(" + decl + "SELECT c = 1 FROM sys.all_columns AS ac", params=None),
            {"stmt_contains": "could not be read"})

    runtime = make_plan("SELECT c = COUNT_BIG(*) FROM sys.all_columns AS ac WHERE ac.column_id = @p",
                        params=[("@p", "int", "(7)")]).replace("ParameterCompiledValue", "ParameterRuntimeValue")
    add("runtime:value_when_not_sniffed", runtime,
        {"must_exec": True, "decls_contain": ["@p int"], "stmt_contains": "uses its runtime value"})

    add("cut:long_statement",
        make_plan("SELECT c = COUNT_BIG(*) FROM sys.all_columns AS ac /*%s*/" % ("x" * 4000)),
        {"must_exec": True, "stmt_contains": "3,999 characters or more"})

    for tag, lead in (
        ("block", "BEGIN\r\n    BEGIN\r\n    "),
        ("try", "BEGIN TRY\n    "),
        ("catch", "-- c\nBEGIN /* c */ CATCH\n    "),
    ):
        add("begin:" + tag,
            make_plan(lead + "SELECT c = COUNT_BIG(*) FROM sys.all_columns AS ac"),
            {"must_exec": True, "values_absent": ["BEGIN"]})

    add("begin:transaction_stays",
        make_plan("BEGIN TRANSACTION SELECT c = COUNT_BIG(*) FROM sys.all_columns AS ac COMMIT"),
        {"stmt_contains": "BEGIN TRANSACTION"})

    # ---------- Non-SELECT (UPDATE) against a real user table -------------
    # Needs a real table (cannot UPDATE a sys view). The harness creates
    # tempdb.dbo.qrb_repro_fixture at startup and drops it at the end; the repro
    # runs inside the rolled-back transaction so the write is undone.
    add("update:param",
        make_plan("(@r int)UPDATE f SET f.val = f.val FROM " + FIXTURE + " AS f WHERE f.id = @r",
                  params=[("@r", "int", "(1)")]),
        {"must_exec": True})

    # ---------- The documented '?' fill-in path (warned) ------------------
    # A parameter is declared in the query text but absent from the plan's
    # ParameterList. The procedure sets its value to ? and WARNS. This is
    # deliberate: the repro fails LOUD (Msg 102 near '?') rather than silently
    # running with a wrong value. Assert the warning fires, the placeholder is
    # present, and execution does not silently pass.
    add("qmark:no_paramlist_declared",
        make_plan("(@p1 int)SELECT c = COUNT_BIG(*) FROM sys.all_columns AS ac WHERE ac.column_id = @p1",
                  params=None),
        {"expect_qmark": True})

    # Same, with a scaled type in the text: the declared numeric(10,2) must not
    # be split on its internal comma while being carried into the declaration.
    # The "?, ?" check is the one that can actually fail: with the comma-space
    # form unsplit, @b vanishes from the value list and only one ? is emitted.
    # The declaration side rebuilds as "numeric(10,2), @b int" either way, so a
    # substring check on it alone cannot distinguish merged from split.
    add("qmark:scaled_fillin",
        make_plan("(@a numeric(10,2), @b int)SELECT c = COUNT_BIG(*) FROM sys.all_columns AS ac "
                  "WHERE ac.column_id = @b", params=None),
        {"expect_qmark": True, "decls_contain": ["numeric(10,2)", "@b int", "?, ?"]})

    # ---------- Decoy ParameterList ----------------------------------------
    # An operator's own ParameterList (as XML-reader / UDF operators emit) holds
    # no parameters. The procedure reads the LAST <ParameterList>, which in a
    # real plan is the statement's own, and falls back to the first one only
    # when the last holds no parameters, so the real @id binds either way.
    # E6-style control: real ParameterList first, decoy second -> binds 555
    # through the fallback.
    add("decoy:real_first_control",
        make_plan("(@id int)SELECT col_a = @id, col_s = N'q', col_b = @id",
                  params=[("@id", "int", "(555)")],
                  body_extra=DECOY_PLIST),
        {"echo_expect": {"a": "555", "s": "q", "b": "555"}}, echo=True)

    # E5-style probe: the decoy precedes the query's own ParameterList, the
    # order a real plan has. Reading the first one used to lose the real @id
    # and fall back to ?; reading the last one binds 555.
    add("decoy:decoy_first_binds_last",
        make_plan("(@id int)SELECT col_a = @id, col_s = N'q', col_b = @id",
                  params=[("@id", "int", "(555)")],
                  body_pre=DECOY_PLIST),
        {"echo_expect": {"a": "555", "s": "q", "b": "555"}}, echo=True,
        note="decoy ParameterList precedes query's -> last ParameterList read, 555 binds")

    # A multi-statement document: the repro uses the first statement's text,
    # so it has to bind the first statement's ParameterList, not the last
    # one in the document (the second statement's, here @other).
    second_stmt = (
        '<StmtSimple StatementText="(@other int)SELECT c = @other">'
        '<QueryPlan><RelOp NodeId="0" PhysicalOp="Constant Scan" LogicalOp="Constant Scan">'
        '<ParameterList><ColumnReference Column="@other" ParameterDataType="int" '
        'ParameterCompiledValue="(888)"/></ParameterList>'
        '</RelOp></QueryPlan></StmtSimple>')
    add("multistmt:first_statement_binds_its_own_list",
        make_plan("(@id int)SELECT col_a = @id, col_s = N'q', col_b = @id",
                  params=[("@id", "int", "(555)")],
                  statements_extra=second_stmt),
        {"echo_expect": {"a": "555", "s": "q", "b": "555"}}, echo=True,
        note="the last ParameterList of the document belongs to the second statement")

    # ---------- Echo cases: assert the ACTUAL bound values -----------------
    # These execute the repro and read back what was really bound, catching
    # silent value/parameter reordering that would still run.
    add("echo:two_int",
        make_plan("(@a int, @b int)SELECT col_a = @a, col_s = N'x', col_b = @b",
                  params=[("@a", "int", "(999)"), ("@b", "int", "(111)")]),
        {"echo_expect": {"a": "999", "s": "x", "b": "111"}}, echo=True)

    add("echo:mixed_types",
        make_plan("(@a int, @z int, @m nvarchar(20))SELECT col_a = @a, col_s = @m, col_b = @z",
                  params=[("@a", "int", "(777)"), ("@z", "int", "(222)"),
                          ("@m", "nvarchar(20)", "N'mid'")]),
        {"echo_expect": {"a": "777", "s": "mid", "b": "222"}}, echo=True)

    add("echo:quote_entity_value",
        make_plan("(@a int, @s nvarchar(50), @b int)SELECT col_a = @a, col_s = @s, col_b = @b",
                  params=[("@a", "int", "(1)"),
                          ("@s", "nvarchar(50)", "N'O''Brien & <b>'"),
                          ("@b", "int", "(2)")]),
        {"echo_expect": {"a": "1", "s": "O'Brien & <b>", "b": "2"}}, echo=True)

    add("echo:numeric_value_paren_strip",
        make_plan("(@a int, @b int)SELECT col_a = @a, col_s = N'n', col_b = @b",
                  params=[("@a", "int", "(-5)"), ("@b", "int", "(2147483647)")]),
        {"echo_expect": {"a": "-5", "s": "n", "b": "2147483647"}}, echo=True)

    # ---------- CLR types and sql_variant -----------------------------------
    # A plan writes a geography, geometry or hierarchyid value as bare text
    # (POINT (1 1), /1/2/) and a sql_variant value as bare text with no base
    # type. Pasted bare into the sp_executesql value list they are a syntax
    # error (Msg 102). The repro quotes them as N'...' and the engine parses
    # the text back into the type. Captured from real plans on SQL Server.
    add("udt:spatial_hierarchyid_run",
        make_plan("(@g sys.geography, @geo sys.geometry, @h sys.hierarchyid)"
                  "SELECT c = COUNT_BIG(*) FROM sys.all_columns AS ac "
                  "WHERE @g IS NOT NULL AND @geo IS NOT NULL AND @h IS NOT NULL AND ac.column_id > 0",
                  params=[("@g", "sys.geography", "POINT (1 1)"),
                          ("@geo", "sys.geometry", "LINESTRING (0 0, 1 1)"),
                          ("@h", "sys.hierarchyid", "/1/2/")]),
        {"must_exec": True,
         "expect_params": [("@g", "sys.geography"), ("@geo", "sys.geometry"),
                           ("@h", "sys.hierarchyid")],
         "values_present": ["N'POINT (1 1)'", "N'LINESTRING (0 0, 1 1)'", "N'/1/2/'",
                            SRID_WARNING]},
        note="bare CLR values were Msg 102; spatial values also warn that the SRID is not carried")

    add("udt:echo_values",
        make_plan("(@g sys.geography, @h sys.hierarchyid, @geo sys.geometry)"
                  "SELECT col_a = CONVERT(integer, @h.GetLevel()), "
                  "col_s = @g.STAsText() + N'|' + @geo.STAsText(), "
                  "col_b = CONVERT(integer, @g.STSrid)",
                  params=[("@g", "sys.geography", "POINT (1 1)"),
                          ("@h", "sys.hierarchyid", "/1/2/"),
                          ("@geo", "sys.geometry", "LINESTRING (0 0, 1 1)")]),
        {"echo_expect": {"a": "2", "s": "POINT (1 1)|LINESTRING (0 0, 1 1)", "b": "4326"}},
        echo=True,
        note="the value binds as the type: level, WKT and the default geography SRID")

    add("udt:echo_null_values",
        make_plan("(@g sys.geography, @h sys.hierarchyid)"
                  "SELECT col_a = ISNULL(CONVERT(integer, @h.GetLevel()), -1), "
                  "col_s = ISNULL(@g.STAsText(), N'null'), col_b = 3",
                  params=[("@g", "sys.geography", "NULL"),
                          ("@h", "sys.hierarchyid", "NULL")]),
        {"echo_expect": {"a": "-1", "s": "null", "b": "3"}}, echo=True,
        note="a NULL CLR value stays NULL; quoting it would bind the text NULL and fail to parse")

    add("udt:other_clr_type_quoted",
        make_plan("(@u dbo.SomeClrType)SELECT c = COUNT_BIG(*) FROM sys.all_columns AS ac "
                  "WHERE ac.column_id > 0",
                  params=[("@u", "dbo.SomeClrType", "it's 7")]),
        {"values_present": ["N'it''s 7'"]},
        note="any schema-qualified type is a CLR type: quoted, with embedded quotes doubled "
             "(not executed: the type does not exist)")

    add("variant:values_run",
        make_plan("(@v1 sql_variant, @v2 sql_variant, @v3 sql_variant)"
                  "SELECT c = COUNT_BIG(*) FROM sys.all_columns AS ac "
                  "WHERE @v1 IS NOT NULL AND @v2 IS NOT NULL AND @v3 IS NOT NULL AND ac.column_id > 0",
                  params=[("@v1", "sql_variant", "str"),
                          ("@v2", "sql_variant", "20260101"),
                          ("@v3", "sql_variant", "Jan  5 2026 10:00AM")]),
        {"must_exec": True,
         "values_present": ["N'str'", "N'20260101'", "N'Jan  5 2026 10:00AM'", VARIANT_WARNING]},
        note="bare str was Msg 207 and bare 20260101 bound as an int; the base type is not in the "
             "plan, so the value is quoted and the repro warns")

    add("variant:echo_values",
        make_plan("(@v1 sql_variant, @v2 sql_variant, @v3 sql_variant, @v4 sql_variant)"
                  "SELECT col_a = CONVERT(integer, CONVERT(nvarchar(20), @v2)), "
                  "col_s = CONVERT(nvarchar(50), @v1) + N'|' + CONVERT(nvarchar(50), @v3), "
                  "col_b = ISNULL(CONVERT(integer, CONVERT(nvarchar(20), @v4)), -1)",
                  params=[("@v1", "sql_variant", "str"),
                          ("@v2", "sql_variant", "20260101"),
                          ("@v3", "sql_variant", "Jan  5 2026 10:00AM"),
                          ("@v4", "sql_variant", "NULL")]),
        {"echo_expect": {"a": "20260101", "s": "str|Jan  5 2026 10:00AM", "b": "-1"},
         "values_present": [VARIANT_WARNING]}, echo=True,
        note="the values bind and read back; a NULL sql_variant stays NULL")

    # A sql_variant string is written in the plan with its quotes already
    # doubled (it''s), with no outer quotes, so the repro only wraps it. Doubling
    # it again bound the text it''s, not it's. A CLR value is written bare, so
    # its quotes are doubled once.
    add("variant:echo_apostrophe",
        make_plan("(@v1 sql_variant, @v2 sql_variant, @v3 sql_variant)"
                  "SELECT col_a = 0, col_s = CONVERT(nvarchar(50), @v1) + N'|' + CONVERT(nvarchar(50), @v2), "
                  "col_b = 0",
                  params=[("@v1", "sql_variant", "it''s"),
                          ("@v2", "sql_variant", "''quoted''"),
                          ("@v3", "sql_variant", "NULL")]),
        {"echo_expect": {"a": "0", "s": "it's|'quoted'", "b": "0"},
         "values_present": ["N'it''s'", "N'''quoted'''"]}, echo=True,
        note="a sql_variant value with apostrophes binds with one level of quotes, as the plan wrote it")

    # ---------- Cached procedure plans and plan SET options ------------------
    # A cached plan of a procedure starts with statements that have no
    # QueryPlan (the CREATE PROCEDURE header, SET NOCOUNT ON). The repro is
    # the first statement that has a plan.
    PROC_HEADER_STMT = (
        '<StmtSimple StatementText="%s" StatementId="1" StatementType="SET ON/OFF"/>'
        % xesc("CREATE PROCEDURE dbo.qrb_hdr_proc (@p int)\r\nAS\r\nBEGIN\r\n    SET NOCOUNT ON;\r\n    "))
    add("header:skips_statements_without_plan",
        make_plan("SELECT c = COUNT_BIG(*) FROM sys.all_columns AS ac WHERE ac.column_id = @p",
                  params=[("@p", "int", "(5)")], stmt_pre=PROC_HEADER_STMT),
        {"must_exec": True,
         "stmt_contains": "SELECT c = COUNT_BIG(*) FROM sys.all_columns AS ac",
         "values_absent": ["CREATE PROCEDURE", "would define the object"],
         "expect_params": [("@p", "int")]},
        note="the repro was the CREATE PROCEDURE header (the first statement), not the query")

    add("header:attached_header_warns",
        make_plan("CREATE PROCEDURE dbo.qrb_hdr_proc @p int\r\nAS\r\n"
                  "SELECT c = COUNT_BIG(*) FROM sys.all_columns AS ac WHERE ac.column_id = @p",
                  params=[("@p", "int", "(5)")]),
        {"values_present": ["would define the object, not run the query"]},
        note="a header still attached to the statement that has the plan is warned about, "
             "as running the repro would create the procedure")

    add("header:multiple_statements_warn",
        make_plan("SELECT c = COUNT_BIG(*) FROM sys.all_columns AS ac WHERE ac.column_id = @p",
                  params=[("@p", "int", "(5)")], stmt_pre=PROC_HEADER_STMT,
                  statements_extra=('<StmtSimple StatementText="SELECT 2"><QueryPlan>'
                                    '<RelOp NodeId="0" PhysicalOp="Constant Scan" LogicalOp="Constant Scan"/>'
                                    '</QueryPlan></StmtSimple>')),
        {"must_exec": True,
         "values_present": ["The plan holds 2 statements that have a query plan"]},
        note="the repro is the first statement with a plan; the other is counted in a warning")

    SET_OPTS = ('<StatementSetOptions QUOTED_IDENTIFIER="true" ARITHABORT="false" '
                'CONCAT_NULL_YIELDS_NULL="true" ANSI_NULLS="false" ANSI_PADDING="true" '
                'ANSI_WARNINGS="true" NUMERIC_ROUNDABORT="false"/>')
    add("setopts:written_from_plan",
        make_plan("SELECT c = COUNT_BIG(*) FROM sys.all_columns AS ac WHERE ac.column_id > 0",
                  set_options=SET_OPTS),
        {"must_exec": True,
         "values_present": ["SET ARITHABORT OFF;", "SET ANSI_NULLS OFF;", "SET QUOTED_IDENTIFIER ON;",
                            "SET ANSI_PADDING ON;", "SET NUMERIC_ROUNDABORT OFF;"],
         "values_absent": ["SET LANGUAGE", "SET DATEFORMAT", "SET DATEFIRST"]},
        note="the SET options come from the plan; language, DATEFORMAT and DATEFIRST are not in a "
             "plan, so none are invented")

    add("setopts:none_in_plan_none_invented",
        make_plan("SELECT c = COUNT_BIG(*) FROM sys.all_columns AS ac WHERE ac.column_id > 0"),
        {"must_exec": True,
         "values_absent": ["SET LANGUAGE", "SET DATEFORMAT", "SET DATEFIRST", "SET ARITHABORT",
                           "SET ANSI_NULLS"]},
        note="a plan with no StatementSetOptions gets no SET lines at all")

    # ---------- Negative: no repro should be built -------------------------
    add("negative:no_stmtsimple",
        '<ShowPlanXML xmlns="%s"><BatchSequence><Batch><Statements>'
        '</Statements></Batch></BatchSequence></ShowPlanXML>' % NS,
        {"expect_no_repro": True})

    add("negative:not_showplan",
        '<root><child a="1">hello</child></root>',
        {"expect_no_repro": True})

    return cases


# ------------------------------------------------------------------ assertions

def check_case(case, gen, ex):
    """Return list of (ok, label, detail)."""
    out = []
    checks = case["checks"]

    def ck(ok, label, detail=""):
        out.append((bool(ok), label, detail))

    repro = gen["repro"] or ""

    # ----- negative cases: the procedure must refuse, and say why ----------
    if checks.get("expect_no_repro"):
        ck(gen["repro"] is None, "no repro emitted", "repro present")
        ck("has no StmtSimple" in gen["raw"],
           "StmtSimple diagnostic emitted", "diagnostic message absent")
        ck(not gen["sql_errors"], "no severe error on no-repro", str(gen["sql_errors"]))
        return out

    # ----- '?' fill-in path: warned, builds, fails loud, never silent ------
    if checks.get("expect_qmark"):
        ck(gen["repro"] is not None and gen["proc_error"] is None,
           "repro built", "proc_error=%s" % gen["proc_error"])
        ck("?" in repro, "contains ? placeholder", "no ? in repro")
        ck(QMARK_WARNING in repro, "missing-parameter warning fires",
           "warning text absent from repro")
        for v in checks.get("decls_contain", []):
            ck(v in repro, "decls contain: %s" % v, "not found in repro")
        for v in checks.get("values_present", []):
            ck(v in repro, "value present: %s" % v, "not found in repro")
        for v in checks.get("values_absent", []):
            ck(v not in repro, "value absent: %s" % v, "found in repro")
        # documented behavior: it must NOT silently pass with a wrong value.
        ck(ex is not None and ex["exec_result"] != "PASS",
           "repro fails loud (not a silent wrong result)",
           "exec_result=%s" % (ex["exec_result"] if ex else None))
        return out

    # ----- echo cases: assert the actually-bound values --------------------
    if "echo_expect" in checks:
        exp = checks["echo_expect"]
        ck(gen["repro"] is not None and gen["proc_error"] is None,
           "echo repro built", "proc_error=%s" % gen["proc_error"])
        ck(ex["exec_result"] == "PASS", "echo repro executes",
           "exec_result=%s" % ex["exec_result"])
        got = ex["echo"]
        ck(got is not None, "echo captured",
           "no ECHO line (exec_result=%s)" % ex["exec_result"])
        if got:
            for k in ("a", "s", "b"):
                ck(got[k] == exp[k], "echo %s == %r" % (k, exp[k]), "got %r" % got[k])
        for v in (checks.get("values_present") or []):
            ck(v in repro, "value present: %s" % v, "not found in repro")
        for v in (checks.get("values_absent") or []):
            ck(v not in repro, "value absent: %s" % v, "found in repro")
        return out

    # ----- normal cases ----------------------------------------------------
    ck(gen["repro"] is not None and gen["proc_error"] is None,
       "repro built without proc error",
       "proc_error=%s no_repro=%s" % (gen["proc_error"], gen["no_repro"]))

    if checks.get("min_repro_len"):
        ck(len(repro) >= checks["min_repro_len"],
           "repro length >= %d" % checks["min_repro_len"], "len=%d" % len(repro))

    if checks.get("raw_contains"):
        ck(checks["raw_contains"] in gen["raw"].replace(repro, ""), "output outside the repro has the value",
           "missing %r" % checks["raw_contains"])

    if checks.get("stmt_contains"):
        ck(checks["stmt_contains"] in repro, "statement text preserved",
           "missing %r" % checks["stmt_contains"])

    if checks.get("repro_contains"):
        ck(checks["repro_contains"] in repro, "value not truncated (marker present)",
           "marker %r absent" % checks["repro_contains"])

    for v in (checks.get("values_present") or []):
        ck(v in repro, "value present: %s" % v, "not found in repro")

    for v in (checks.get("values_absent") or []):
        ck(v not in repro, "value absent: %s" % v, "found in repro")

    # parameter declaration count + types
    if checks.get("expect_params") is not None:
        expect = checks["expect_params"]
        body = repro[repro.find("EXECUTE sys.sp_executesql"):] \
            if "EXECUTE sys.sp_executesql" in repro else ""
        segs = sql_literal_segments(body)
        if len(segs) >= 2:
            decls = segs[1][2]
            got_names = re.findall(r"@\w+", decls)
            ck(len(got_names) == len(expect), "param count == %d" % len(expect),
               "got %d (%s)" % (len(got_names), decls[:160]))
            for (nm, dt) in expect:
                pat = re.escape(nm) + r"\s+" + re.escape(dt) + r"(?:\s*,|\s*$)"
                ck(re.search(pat, decls) is not None,
                   "decl %s %s present" % (nm, dt), "decls=%s" % decls[:200])
        else:
            ck(False, "sp_executesql decls found", "segments=%d" % len(segs))

    # declaration list and value list must be positionally consistent
    if checks.get("align_check"):
        body = repro[repro.find("EXECUTE sys.sp_executesql"):] \
            if "EXECUTE sys.sp_executesql" in repro else ""
        segs = sql_literal_segments(body)
        if len(segs) >= 2:
            decls = segs[1][2]
            parts = [p.strip() for p in re.split(r",\s*(?=@)", decls) if p.strip()]
            names = []
            for p in parts:
                mm = re.match(r"(@\w+)\s+(.+)", p)
                if mm:
                    names.append((mm.group(1), mm.group(2).strip()))
            after = body[segs[1][1] + 1:].split(";", 1)[0]
            after = after.lstrip().lstrip(",").lstrip()
            vals = split_top_values(after)
            ck(len(names) == len(vals), "decl count == value count",
               "decls=%d vals=%d :: %s || %s" % (len(names), len(vals), decls[:120], after[:120]))
            for ((nm, dt), val) in zip(names, vals):
                dtl = dt.strip().lower()
                v = val.strip()
                if dtl.startswith(("numeric", "decimal", "int", "bigint", "smallint",
                                   "tinyint", "float", "real", "money")):
                    ck(not v.startswith("N'") and not v.startswith("'"),
                       "numeric param %s not bound to a string value" % nm, "val=%r" % v)
                if dtl.startswith(("nvarchar", "varchar", "nchar", "char", "sysname")):
                    ck(v.startswith("N'") or v.startswith("'") or v in ("NULL", "?"),
                       "string param %s bound to a string value" % nm, "val=%r" % v)
        else:
            ck(False, "align: sp_executesql decls found", "segments=%d" % len(segs))

    # the point of the whole thing: it must RUN, not just parse
    if checks.get("must_exec"):
        ck(ex is not None and ex["exec_result"] == "PASS",
           "repro EXECUTES (runs, not just parses)",
           "exec_result=%s" % (ex["exec_result"] if ex else None))
        ck(not (ex or {}).get("sql_errors"),
           "no severe SQL error during execution", str((ex or {}).get("sql_errors")))

    return out


# ------------------------------------------------------------------ fixture

FIXTURE_SETUP = """\
SET NOCOUNT ON;
IF OBJECT_ID('tempdb.dbo.qrb_repro_fixture') IS NOT NULL
    DROP TABLE tempdb.dbo.qrb_repro_fixture;
CREATE TABLE tempdb.dbo.qrb_repro_fixture
(
    id integer NOT NULL,
    val integer NOT NULL,
    name nvarchar(50) NULL
);
INSERT tempdb.dbo.qrb_repro_fixture (id, val, name)
VALUES (1, 10, N'a'), (2, 20, N'b'), (3, 30, N'c');
"""

FIXTURE_TEARDOWN = """\
IF OBJECT_ID('tempdb.dbo.qrb_repro_fixture') IS NOT NULL
    DROP TABLE tempdb.dbo.qrb_repro_fixture;
"""


def _run_inline(server, password, sql, tag):
    path = os.path.join(WORKDIR, "_%s.sql" % tag)
    _write_sql(path, sql)
    return _run_sql_file(server, password, path)


# ------------------------------------------------------- procedure name paths

# The @procedure_name cases can't ride the @query_plan_xml entry point the rest
# of the suite uses: resolving a name means hitting Query Store in a real
# database. So they get their own fixture, two scratch databases with Query
# Store on. qrb_pn_db owns the procedure; qrb_pn_other exists only to be the
# WRONG current database, so a pasted three-part name has to override it to
# resolve. Query Store is on in both because the precedence case has to reach
# the procedure lookup in qrb_pn_other rather than stopping at the earlier
# "Query Store isn't enabled for database" guard. qrb_pn_db is also case
# sensitive, which the textsearch: cases need: query_sql_text ignores case in
# every database, so a text search has to match in any case even there.
PN_DB = "qrb_pn_db"
PN_OTHER = "qrb_pn_other"
# A database name of 127 characters: QUOTENAME of it is 129, which a sysname
# variable cut to 128 (the closing bracket). The file names are explicit
# because the default ones, built from the database name, are too long.
PN_LONG = "qrb_pn_long_" + "x" * (127 - len("qrb_pn_long_"))

PROCNAME_LONG_SETUP = """\
DECLARE
    @data_path nvarchar(400) =
        CONVERT(nvarchar(400), SERVERPROPERTY('InstanceDefaultDataPath')),
    @long_sql nvarchar(max);

IF DB_ID(N'{long}') IS NOT NULL
BEGIN
    SET @long_sql = N'ALTER DATABASE [{long}] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [{long}];';
    EXECUTE (@long_sql);
END;

SET @long_sql =
    N'CREATE DATABASE [{long}] ON (NAME = qrb_pn_long_d, FILENAME = ''' + @data_path + N'qrb_pn_long.mdf'') ' +
    N'LOG ON (NAME = qrb_pn_long_l, FILENAME = ''' + @data_path + N'qrb_pn_long.ldf'');';
EXECUTE (@long_sql);
GO
ALTER DATABASE [{long}] SET QUERY_STORE = ON;
ALTER DATABASE [{long}] SET QUERY_STORE (OPERATION_MODE = READ_WRITE);
GO
DECLARE
    @qs_long_tries integer = 0;

WHILE @qs_long_tries < 30
BEGIN
    IF EXISTS (SELECT 1/0 FROM [{long}].sys.database_query_store_options AS dqso WHERE dqso.actual_state_desc = N'READ_WRITE')
    BEGIN
        BREAK;
    END;

    WAITFOR DELAY '00:00:01';
    SET @qs_long_tries += 1;
END;
GO
""".format(long=PN_LONG)

PROCNAME_LONG_TEARDOWN = """\
IF DB_ID(N'{long}') IS NOT NULL
BEGIN
    ALTER DATABASE [{long}] SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE [{long}];
END;
""".format(long=PN_LONG)

PROCNAME_SETUP = """\
SET NOCOUNT ON;
IF DB_ID('qrb_pn_db') IS NOT NULL
BEGIN
    ALTER DATABASE qrb_pn_db SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE qrb_pn_db;
END;
IF DB_ID('qrb_pn_other') IS NOT NULL
BEGIN
    ALTER DATABASE qrb_pn_other SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE qrb_pn_other;
END;
CREATE DATABASE qrb_pn_db COLLATE Latin1_General_100_CS_AS;
CREATE DATABASE qrb_pn_other;
GO
ALTER DATABASE qrb_pn_db SET QUERY_STORE = ON;
ALTER DATABASE qrb_pn_db SET QUERY_STORE
    (OPERATION_MODE = READ_WRITE, QUERY_CAPTURE_MODE = ALL, INTERVAL_LENGTH_MINUTES = 1);
ALTER DATABASE qrb_pn_other SET QUERY_STORE = ON;
ALTER DATABASE qrb_pn_other SET QUERY_STORE
    (OPERATION_MODE = READ_WRITE, QUERY_CAPTURE_MODE = ALL, INTERVAL_LENGTH_MINUTES = 1);
GO
/*
Query Store initialization is asynchronous: on a cold instance the
desired READ_WRITE state can lead the actual state, and compiles that
happen during initialization are silently lost. Wait for the real
state in both scratch databases before running the workload, or the
resolution cases fail with zero captured rows on slow CI containers.
*/
DECLARE
    @qs_state_tries integer = 0;

WHILE @qs_state_tries < 30
BEGIN
    IF  EXISTS (SELECT 1/0 FROM qrb_pn_db.sys.database_query_store_options AS dqso WHERE dqso.actual_state_desc = N'READ_WRITE')
    AND EXISTS (SELECT 1/0 FROM qrb_pn_other.sys.database_query_store_options AS dqso WHERE dqso.actual_state_desc = N'READ_WRITE')
    BEGIN
        BREAK;
    END;

    WAITFOR DELAY '00:00:01';
    SET @qs_state_tries += 1;
END;
GO
USE qrb_pn_db;
GO
CREATE TABLE dbo.qrb_pn_table
(
    id integer NOT NULL,
    val integer NOT NULL,
    name nvarchar(50) NULL
);
INSERT dbo.qrb_pn_table (id, val, name) VALUES (1, 10, N'a'), (2, 20, N'b'), (3, 30, N'c');
GO
CREATE PROCEDURE dbo.qrb_pn_proc
(
    @val integer,
    @name nvarchar(50)
)
AS
BEGIN
    SET NOCOUNT ON;
    SELECT c = COUNT_BIG(*) FROM dbo.qrb_pn_table AS q WHERE q.val > @val AND q.name = @name;
END;
GO
/*
A trigger, so a wildcard @procedure_name has a module that is not a procedure
to find. Its statement reads the same table as the procedure's.
*/
CREATE TABLE dbo.qrb_pn_trg_table
(
    id integer NOT NULL
);
GO
CREATE TRIGGER dbo.qrb_pn_trg
ON dbo.qrb_pn_trg_table
AFTER INSERT
AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @trg_count bigint;
    SELECT @trg_count = COUNT_BIG(*) FROM dbo.qrb_pn_table AS q WHERE q.val > 5;
END;
GO
/*
Execute, flush, and verify capture in a retry loop rather than once:
even after the state wait above, a cold Query Store can miss the first
compiles, and a single-shot check turns that latency into a hard
fixture failure. Ten more executions and a re-flush cost nothing.
*/
DECLARE
    @qs_capture_tries integer = 0,
    @qs_rows bigint = 0;

WHILE @qs_capture_tries < 10 AND @qs_rows = 0
BEGIN
    EXECUTE dbo.qrb_pn_proc @val = 5, @name = N'a';
    EXECUTE dbo.qrb_pn_proc @val = 5, @name = N'a';
    EXECUTE dbo.qrb_pn_proc @val = 5, @name = N'a';
    INSERT dbo.qrb_pn_trg_table (id) VALUES (1);
    EXECUTE sys.sp_query_store_flush_db;

    SELECT @qs_rows = COUNT_BIG(*)
    FROM qrb_pn_db.sys.query_store_query AS qsq
    WHERE qsq.object_id = OBJECT_ID('qrb_pn_db.dbo.qrb_pn_proc');

    IF @qs_rows = 0
    BEGIN
        WAITFOR DELAY '00:00:01';
    END;

    SET @qs_capture_tries += 1;
END;

SELECT marker = 'QS_ROWS:' + CONVERT(varchar(20), @qs_rows);
GO
"""

PROCNAME_TEARDOWN = """\
SET NOCOUNT ON;
IF DB_ID('qrb_pn_db') IS NOT NULL
BEGIN
    ALTER DATABASE qrb_pn_db SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE qrb_pn_db;
END;
IF DB_ID('qrb_pn_other') IS NOT NULL
BEGIN
    ALTER DATABASE qrb_pn_other SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE qrb_pn_other;
END;
"""

# USE runs in its own batch, then the procedure is called unqualified so the
# sp_ prefix rule finds it in master while DB_NAME() stays the scratch database
# -- which is the whole point: the current database has to be the wrong one.
PROCNAME_TEMPLATE = """\
SET NOCOUNT ON;
SET XACT_ABORT OFF;
USE {db};
GO
BEGIN TRY
    EXECUTE dbo.sp_QueryReproBuilder
        {args};
END TRY
BEGIN CATCH
    PRINT 'PROC_ERROR: Msg ' + CONVERT(varchar(20), ERROR_NUMBER()) +
          ' Lvl ' + CONVERT(varchar(20), ERROR_SEVERITY()) +
          ' : ' + ERROR_MESSAGE();
END CATCH;
"""

# The message the procedure emits when a name resolves to no Query Store
# entries. It reports the name and database AFTER parsing, so its exact text is
# what proves which database was adopted and that the name was split.
PN_MISS = "does not appear to have any entries in Query Store for database"

PROCNAME_CASES = [
    {
        "name": "procname:three_part_adopts_database",
        "db": PN_OTHER,
        "args": "@procedure_name = 'qrb_pn_db.dbo.qrb_pn_proc'",
        "expect_repro": True,
        "note": "the pasted database wins over the current one when none was passed",
    },
    {
        "name": "procname:three_part_bracketed",
        "db": PN_OTHER,
        "args": "@procedure_name = '[qrb_pn_db].[dbo].[qrb_pn_proc]'",
        "expect_repro": True,
        "note": "bracketed three-part paste splits the same way",
    },
    {
        "name": "procname:three_part_wildcard",
        "db": PN_OTHER,
        "args": "@procedure_name = 'qrb_pn_db.dbo.qrb_pn_pro%'",
        "expect_repro": True,
        "note": "three-part name on the wildcard lookup path",
    },
    {
        "name": "procname:explicit_database_wins",
        "db": PN_OTHER,
        "args": ("@database_name = 'qrb_pn_other',\n"
                 "        @procedure_name = 'qrb_pn_db.dbo.qrb_pn_proc'"),
        "expect_repro": False,
        # Matches sp_QuickieStore: a three-part name only supplies the database
        # when the caller passed none, so this looks in qrb_pn_other and misses.
        "expect_text": ["The stored procedure qrb_pn_proc in schema dbo " + PN_MISS + " qrb_pn_other"],
        "note": "explicitly passed @database_name beats the pasted one",
    },
    {
        "name": "procname:three_part_missing_proc",
        "db": PN_OTHER,
        "args": "@procedure_name = 'qrb_pn_db.dbo.qrb_pn_nope'",
        "expect_repro": False,
        # Proves the split and the adoption without depending on any captured
        # Query Store data: the message names the bare procedure and qrb_pn_db.
        "expect_text": ["The stored procedure qrb_pn_nope in schema dbo " + PN_MISS + " qrb_pn_db"],
        "note": "a three-part miss reports the parsed name and parsed database",
    },
    {
        "name": "procname:miss_without_schema_says_dbo",
        "db": PN_DB,
        "args": "@database_name = 'qrb_pn_db',\n        @procedure_name = 'qrb_pn_nope'",
        "expect_repro": False,
        "expect_text": ["The stored procedure qrb_pn_nope in schema dbo " + PN_MISS + " qrb_pn_db",
                        "only dbo was searched"],
        "note": "no schema was given, so the miss says that it looked in dbo only",
    },
    {
        "name": "procname:miss_with_schema_names_it",
        "db": PN_DB,
        "args": "@database_name = 'qrb_pn_db',\n        @procedure_name = 'sys.qrb_pn_nope'",
        "expect_repro": False,
        "expect_text": ["The stored procedure qrb_pn_nope in schema sys " + PN_MISS + " qrb_pn_db"],
        "expect_no_text": ["only dbo was searched"],
        "note": "with a schema the miss names it",
    },
    {
        "name": "procname:two_part_unchanged",
        "db": PN_DB,
        "args": "@procedure_name = 'dbo.qrb_pn_proc'",
        "expect_repro": True,
        "note": "two-part behavior must be untouched by the three-part support",
    },
    {
        "name": "procname:one_part_unchanged",
        "db": PN_DB,
        "args": "@procedure_name = 'qrb_pn_proc'",
        "expect_repro": True,
        "note": "one-part behavior must be untouched",
    },
    {
        "name": "procname:wildcard_no_match_informational",
        "db": PN_DB,
        "args": "@procedure_name = 'qrb_pn_nomatch%'",
        "expect_repro": False,
        "expect_text": ["No procedures matching qrb_pn_nomatch% were found in schema dbo"],
        "expect_no_text": ["PROC_ERROR", "current dynamic sql"],
        "note": "a wildcard with no match is a message, as the exact name path is, not an error that "
                "prints the dynamic SQL",
    },
    {
        "name": "procname:wildcard_finds_trigger",
        "db": PN_DB,
        "args": "@procedure_name = 'qrb_pn_trg%'",
        "expect_repro": True,
        "note": "the wildcard search covers triggers (and functions), not only procedures",
    },
    {
        "name": "procname:long_database_name",
        "db": PN_DB,
        "args": "@database_name = '%s',\n        @procedure_name = 'dbo.qrb_pn_nope'" % PN_LONG,
        "expect_repro": False,
        "expect_text": ["The stored procedure qrb_pn_nope in schema dbo " + PN_MISS + " " + PN_LONG],
        "expect_no_text": ["PROC_ERROR", "current dynamic sql"],
        "note": "a 127 character database name is bracketed in full: it lost its closing bracket "
                "(Msg 103) in a sysname variable",
    },
    {
        "name": "textsearch:brackets_are_wildcards",
        "db": PN_DB,
        "args": ("@database_name = 'qrb_pn_db',\n"
                 "        @query_text_search = 'FROM dbo.qrb[_]pn[_]table AS q',\n"
                 "        @escape_brackets = 0"),
        "expect_repro": True,
        "note": "without @escape_brackets, [_] is a character class that matches _",
    },
    {
        "name": "textsearch:escaped_brackets_are_literal",
        "db": PN_DB,
        "args": ("@database_name = 'qrb_pn_db',\n"
                 "        @query_text_search = 'FROM dbo.qrb[_]pn[_]table AS q',\n"
                 "        @escape_brackets = 1"),
        "expect_repro": False,
        "note": "with @escape_brackets, [_] is those three characters",
    },
    {
        "name": "textsearch:other_case_matches",
        "db": PN_DB,
        "args": ("@database_name = 'qrb_pn_db',\n"
                 "        @query_text_search = 'FROM DBO.QRB_PN_TABLE AS Q'"),
        "expect_repro": True,
        "note": "a search in another case matches in a case-sensitive database",
    },
    {
        "name": "textsearch:other_case_excludes",
        "db": PN_DB,
        "args": ("@database_name = 'qrb_pn_db',\n"
                 "        @query_text_search = 'FROM dbo.qrb_pn_table AS q',\n"
                 "        @query_text_search_not = 'FROM DBO.QRB_PN_TABLE AS Q'"),
        "expect_repro": False,
        # The search is in exact case, so it matches even where a search is
        # case sensitive; only the exclusion's case differs.
        "note": "an exclusion in another case removes the query in a case-sensitive database",
    },
]


def run_procname_cases(server, password, only=None, verbose=False):
    """Run the @procedure_name resolution and text search cases against their
    own fixture.

    Returns (results, setup_error) where results matches the plan-case shape:
    (case_name, ok, label, detail).
    """
    cases = PROCNAME_CASES
    if only:
        cases = [c for c in cases if only in c["name"]]
    if not cases:
        return [], None

    def bail(message):
        """Setup can fail after creating one of the two databases, so tear down
        on the way out rather than leaving a scratch database behind."""
        _run_inline(server, password, PROCNAME_TEARDOWN + PROCNAME_LONG_TEARDOWN, "procname_teardown")
        return [], message

    setup_out = _run_inline(server, password, PROCNAME_SETUP + PROCNAME_LONG_SETUP, "procname_setup")
    setup_err = find_sql_errors(setup_out)
    if setup_err:
        return bail("could not build the procedure-name fixture: " + "; ".join(setup_err))
    # If Query Store captured nothing the resolution cases would fail for a
    # reason that has nothing to do with name parsing, so say so plainly.
    m = re.search(r"QS_ROWS:(\d+)", setup_out)
    if not m or int(m.group(1)) < 1:
        return bail("Query Store captured no rows for qrb_pn_db.dbo.qrb_pn_proc "
                    "(marker=%s); the resolution cases cannot run" %
                    (m.group(1) if m else "absent"))

    results = []
    try:
        for case in cases:
            sql = PROCNAME_TEMPLATE.format(db=case["db"], args=case["args"])
            out = _run_inline(server, password, sql, "procname_case")
            mm = re.search(r"<\?_(.*?)\?>", out, re.DOTALL)
            repro = mm.group(1).strip("\r\n").lstrip() if mm else None

            checks = []

            def ck(ok, label, detail=""):
                checks.append((bool(ok), label, detail))

            ck(not find_sql_errors(out), "no severe SQL error",
               str(find_sql_errors(out)))

            if case["expect_repro"]:
                ck(repro is not None, "repro built for %s" % case["name"],
                   "no repro; output tail=%r" % out[-300:])
                ck(repro is not None and "qrb_pn_table" in repro,
                   "repro is the fixture procedure's query",
                   "repro[:200]=%r" % (repro[:200] if repro else None))
                ck(PN_MISS not in out, "no 'not in Query Store' miss reported",
                   "output claimed a miss")
            else:
                ck(repro is None, "no repro built (expected miss)",
                   "unexpected repro[:200]=%r" % (repro[:200] if repro else None))

            for t in (case.get("expect_text") or []):
                ck(t in out, "message present: %s" % t,
                   "not found; output tail=%r" % out[-400:])

            for t in (case.get("expect_no_text") or []):
                ck(t not in out, "message absent: %s" % t,
                   "found; output tail=%r" % out[-400:])

            case_failed = any(not ok for (ok, _l, _d) in checks)
            for (ok, label, detail) in checks:
                results.append((case["name"], ok, label, detail))
            if case_failed and not verbose:
                print("FAIL  %s" % case["name"])
                for (ok, label, detail) in checks:
                    if not ok:
                        print("        - %s :: %s" % (label, detail))
            elif not case_failed:
                print("PASS  %s" % case["name"])
                if verbose:
                    for (ok, label, _d) in checks:
                        print("        - %s" % label)
    finally:
        _run_inline(server, password, PROCNAME_TEARDOWN + PROCNAME_LONG_TEARDOWN, "procname_teardown")

    return results, None


# ------------------------------------------- parameter sensitive plan variants

# On SQL Server 2022+, a procedure statement with Parameter Sensitive Plan
# optimization has a parent query that carries the procedure's object_id and a
# dispatcher plan with no runtime stats. Each variant is a query of its own,
# with object_id 0, and the runtime stats are on the variant plans. A
# @procedure_name filter that matches by object_id alone finds only the
# dispatcher and reports "#repro_queries is empty". The skewed table gives
# half the rows to one value, so the procedure gets two variants.
PSP_DB = "qrb_psp_db"

PSP_SETUP = """\
SET NOCOUNT ON;
IF DB_ID('qrb_psp_db') IS NOT NULL
BEGIN
    ALTER DATABASE qrb_psp_db SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE qrb_psp_db;
END;
CREATE DATABASE qrb_psp_db;
GO
ALTER DATABASE qrb_psp_db SET COMPATIBILITY_LEVEL = 160;
ALTER DATABASE qrb_psp_db SET QUERY_STORE = ON;
ALTER DATABASE qrb_psp_db SET QUERY_STORE
    (OPERATION_MODE = READ_WRITE, QUERY_CAPTURE_MODE = ALL, INTERVAL_LENGTH_MINUTES = 1);
GO
DECLARE
    @qs_state_tries integer = 0;

WHILE @qs_state_tries < 30
BEGIN
    IF EXISTS (SELECT 1/0 FROM qrb_psp_db.sys.database_query_store_options AS dqso WHERE dqso.actual_state_desc = N'READ_WRITE')
    BEGIN
        BREAK;
    END;

    WAITFOR DELAY '00:00:01';
    SET @qs_state_tries += 1;
END;
GO
USE qrb_psp_db;
GO
CREATE TABLE dbo.qrb_psp_rows (id integer NOT NULL PRIMARY KEY CLUSTERED, val integer NOT NULL, pad char(200) NOT NULL);
INSERT dbo.qrb_psp_rows WITH (TABLOCK) (id, val, pad)
SELECT x.n, CASE WHEN x.n <= 1000000 THEN 1 ELSE x.n END, 'x'
FROM
(
    SELECT TOP (2000000)
        n = CONVERT(integer, ROW_NUMBER() OVER (ORDER BY 1/0))
    FROM sys.all_columns AS ac1
    CROSS JOIN sys.all_columns AS ac2
) AS x;
CREATE INDEX ix_val ON dbo.qrb_psp_rows (val);
UPDATE STATISTICS dbo.qrb_psp_rows WITH FULLSCAN;
GO
CREATE PROCEDURE dbo.qrb_psp_proc
(
    @v integer
)
AS
BEGIN
    SET NOCOUNT ON;
    SELECT m = MAX(r.pad) FROM dbo.qrb_psp_rows AS r WHERE r.val = @v;
END;
GO
/*
Retry like the procedure-name fixture: a cold Query Store can miss the
first compiles, and the variants only show after the plan cache is cleared
and both parameter shapes have run.
*/
DECLARE
    @psp_tries integer = 0,
    @psp_variants bigint = 0;

WHILE @psp_tries < 5 AND @psp_variants < 2
BEGIN
    ALTER DATABASE SCOPED CONFIGURATION CLEAR PROCEDURE_CACHE;
    EXECUTE dbo.qrb_psp_proc @v = 1;
    EXECUTE dbo.qrb_psp_proc @v = 1500000;
    EXECUTE dbo.qrb_psp_proc @v = 1;
    EXECUTE dbo.qrb_psp_proc @v = 1500000;
    EXECUTE sys.sp_query_store_flush_db;

    SELECT @psp_variants = COUNT_BIG(DISTINCT qsqv.query_variant_query_id)
    FROM qrb_psp_db.sys.query_store_query_variant AS qsqv;

    SET @psp_tries += 1;
END;

SELECT marker = 'PSP_VARIANTS:' + CONVERT(varchar(20), @psp_variants);
GO
"""

PSP_TEARDOWN = """\
SET NOCOUNT ON;
IF DB_ID('qrb_psp_db') IS NOT NULL
BEGIN
    ALTER DATABASE qrb_psp_db SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE qrb_psp_db;
END;
"""

PSP_CASES = [
    {
        "name": "psp:procedure_name_finds_variants",
        "args": "@database_name = 'qrb_psp_db',\n        @procedure_name = 'qrb_psp_proc'",
        "note": "the variants have object_id 0, so they are found through their parent",
    },
    {
        "name": "psp:procedure_name_wildcard_finds_variants",
        "args": "@database_name = 'qrb_psp_db',\n        @procedure_name = 'qrb_psp_%'",
        "note": "the wildcard filter finds the variants through their parent too",
    },
]


# ---------------------------------------------------- the text of the script

# Statements that Query Store keeps in a form that does not run, or that runs
# as something else. Each has a marker comment that finds its repro again.
# @@CRLF@@ and @@LF@@ are the line break after a backslash.
TEXT_SETUP = """\
SET NOCOUNT ON;
IF DB_ID('qrb_text_db') IS NOT NULL
BEGIN
    ALTER DATABASE qrb_text_db SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE qrb_text_db;
END;
CREATE DATABASE qrb_text_db;
GO
ALTER DATABASE qrb_text_db SET QUERY_STORE = ON;
ALTER DATABASE qrb_text_db SET QUERY_STORE
    (OPERATION_MODE = READ_WRITE, QUERY_CAPTURE_MODE = ALL, INTERVAL_LENGTH_MINUTES = 1);
GO
USE qrb_text_db;
GO
CREATE TABLE dbo.one (id integer NOT NULL PRIMARY KEY, x integer NOT NULL);
INSERT dbo.one (id, x) VALUES (1, 10), (2, 20), (3, 30);
CREATE TABLE dbo.seen (x integer NOT NULL);
CREATE TABLE dbo.io (id integer NOT NULL PRIMARY KEY);
CREATE TABLE dbo.inserted (x integer NOT NULL);
GO
CREATE TRIGGER dbo.tr_io ON dbo.io INSTEAD OF INSERT AS
BEGIN
    SET NOCOUNT ON;
    INSERT dbo.seen (x) SELECT /*t_instead*/ i.id FROM inserted AS i;
    INSERT dbo.seen (x) SELECT /*t_instead_top*/ TOP (0) i.id FROM inserted AS i;
END;
GO
SELECT COUNT_BIG(*) FROM dbo.one AS o1;
SELECT COUNT_BIG(*) FROM dbo.one AS o2;
SELECT COUNT_BIG(*) FROM dbo.one AS o3;
GO
CREATE TRIGGER dbo.tr ON dbo.one AFTER UPDATE AS
BEGIN
    SET NOCOUNT ON;
    INSERT dbo.seen (x) SELECT /*t_deleted*/ d.x FROM dbo.one AS o, deleted AS d WHERE o.id = d.id;
END;
GO
CREATE PROCEDURE dbo.p (@a integer) AS
BEGIN
    SET NOCOUNT ON;
    DECLARE @i integer = 0;
    DECLARE @o TABLE (x integer);
    DECLARE @k TABLE (id integer NOT NULL PRIMARY KEY);
    CREATE TABLE #k (id integer NOT NULL PRIMARY KEY);
    IF EXISTS (SELECT /*t_if*/ 1/0 FROM dbo.one AS o WHERE o.x > @a) SET @i = 1;
    IF @a > (SELECT /*t_noparen*/ COUNT_BIG(*) FROM dbo.one AS o) SET @i = 2;
    /*lead comment*/
    WHILE EXISTS (SELECT /*t_while*/ 1/0 FROM dbo.one AS o WHERE o.x < @a - 100) SET @i += 1;
    SELECT /*t_control*/ n = COUNT_BIG(*), s = N'FROM #no, deleted' FROM dbo.one AS o WHERE o.x > @a;
    CREATE TABLE #x (x integer NOT NULL);
    INSERT #x (x) VALUES (1);
    DECLARE @v TABLE (x integer NOT NULL);
    INSERT @v (x) VALUES (1);
    SELECT /*t_temp_comma*/ n = COUNT_BIG(*) FROM dbo.one AS o, [#x] AS x;
    SELECT /*t_temp_db*/ n = COUNT_BIG(*) FROM tempdb..#x AS x;
    SELECT /*t_var*/ n = COUNT_BIG(*) FROM dbo.one AS o, /*z*/ @v AS v;
    UPDATE /*t_output*/ dbo.seen SET x = x OUTPUT inserted.x INTO @o;
    SELECT /*t_bs_crlf*/ n = COUNT_BIG(*) + 700000 FROM dbo.one AS o
    WHERE 1 = 1 -- see C:\\temp\\@@CRLF@@
    AND o.x < @a;
    SELECT /*t_bs_lf*/ n = COUNT_BIG(*) + 800000 FROM dbo.one AS o
    WHERE 1 = 1 -- see C:\\temp\\@@LF@@
    AND o.x < @a;
    DECLARE c CURSOR LOCAL FOR SELECT /*t_cursor*/ o.x FROM dbo.one AS o;
    OPEN c; FETCH NEXT FROM c INTO @i; CLOSE c; DEALLOCATE c;
    SELECT /*t_gone_temp*/ n = COUNT_BIG(*) FROM dbo.one AS o LEFT JOIN #k AS k ON k.id = o.id;
    SELECT /*t_gone_var*/ n = COUNT_BIG(*) FROM dbo.one AS o LEFT JOIN @k AS k ON k.id = o.id;
    SELECT /*t_gone_top*/ TOP (0) x.x FROM #x AS x;
    SELECT /*t_quiet*/ n = COUNT_BIG(*), s = N'FROM #x JOIN @v FROM deleted' /* FROM #x, deleted */ FROM dbo.one AS o -- FROM @v JOIN inserted
    ;
    WITH deleted AS (SELECT o.x FROM dbo.one AS o) SELECT /*t_cte*/ n = COUNT_BIG(*) FROM deleted;
    SELECT /*t_real*/ n = COUNT_BIG(*) FROM dbo.inserted AS i;
    DECLARE
        @y integer = (SELECT /*t_not_cursor*/ /*CURSOR x*/ COUNT_BIG(*) FROM dbo.one AS o);
    DECLARE @cv CURSOR;
    SET @cv = CURSOR LOCAL FOR SELECT /*t_cursor_set*/ o.x FROM dbo.one AS o;
    OPEN @cv; FETCH NEXT FROM @cv INTO @i; CLOSE @cv;
    DECLARE u CURSOR LOCAL FOR SELECT o.x FROM dbo.one AS o FOR UPDATE;
    OPEN u; FETCH NEXT FROM u INTO @i;
    UPDATE /*t_current_of*/ dbo.one SET x = x WHERE CURRENT OF u;
    CLOSE u; DEALLOCATE u;
    RETURN (SELECT /*t_return*/ COUNT_BIG(*) FROM dbo.one AS o);
END;
GO
EXECUTE dbo.p @a = 15;
UPDATE dbo.one SET x = x;
INSERT dbo.io (id) VALUES (1);
EXECUTE sys.sp_query_store_flush_db;
GO
"""

TEXT_TEARDOWN = """\
SET NOCOUNT ON;
IF DB_ID('qrb_text_db') IS NOT NULL
BEGIN
    ALTER DATABASE qrb_text_db SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE qrb_text_db;
END;
"""

TEXT_RUN = """\
SET NOCOUNT ON;
EXECUTE dbo.sp_QueryReproBuilder
    @database_name = 'qrb_text_db',
    @top = 100;
GO
"""

TEXT_WARNINGS = {
    "condition": "so the repro adds SELECT 1; after it",
    "return": "so the repro uses SELECT in its place",
    "cursor": "The repro only declares the cursor",
    "trigger": "which exist only inside a trigger",
    "cursor_set": "This sets a cursor variable",
    "current_of": "WHERE CURRENT OF needs an open cursor",
    "temp": "Query contains temp table(s)",
    "variable": "Query may contain table variable(s)",
}

# marker: the warnings its repro has (and no other of the above), and a value
# that its run has to return
TEXT_EXPECT = {
    "t_if": (["condition"], None),
    "t_noparen": (["condition"], None),
    "t_while": (["condition"], None),
    "t_return": (["return"], None),
    "t_cursor": (["cursor"], None),
    "t_deleted": (["trigger"], None),
    "t_output": (["variable"], None),
    "t_control": ([], None),
    "t_temp_comma": (["temp"], None),
    "t_temp_db": (["temp"], None),
    "t_gone_temp": (["temp"], None),
    "t_gone_var": (["variable"], None),
    "t_gone_top": (["temp"], None),
    "t_quiet": ([], None),
    "t_cte": ([], None),
    "t_real": ([], None),
    "t_instead": (["trigger"], None),
    "t_instead_top": (["trigger"], None),
    "t_not_cursor": ([], None),
    "t_cursor_set": (["cursor_set"], None),
    "t_current_of": (["current_of"], None),
    "t_var": (["variable"], None),
    "t_bs_crlf": ([], "700001"),
    "t_bs_lf": ([], "800001"),
}

# repros that run as they are
TEXT_RUNS = ("t_if", "t_noparen", "t_while", "t_return", "t_cursor",
             "t_control", "t_bs_crlf", "t_bs_lf")


# Long texts with many bracketed names, the same but for one column name. Only
# the text that has the letters DELETED must cost no more for it.
TEXT_LONG = """\
SET NOCOUNT ON;
USE qrb_text_db;
GO
CREATE TABLE dbo.long_text (id integer NOT NULL PRIMARY KEY, IsDeleted bit NOT NULL, IsRemoved bit NOT NULL);
GO
DECLARE @w integer = 1, @n integer, @i integer, @s nvarchar(max);
WHILE @w <= 2
BEGIN
    SELECT @n = 1;
    WHILE @n <= 10
    BEGIN
        SELECT @i = 1, @s = N'SELECT [l].[id] AS [long_text_' + CHOOSE(@w, N'a', N'b') + N']';
        WHILE @i <= 500
        BEGIN
            SELECT @s += N', [l].[id] AS [c' + CONVERT(nvarchar(10), @i) + N'_' + CONVERT(nvarchar(10), @n) + N']', @i += 1;
        END;
        SELECT @s += N' FROM [dbo].[long_text] AS [l] WHERE [l].[' + CHOOSE(@w, N'IsDeleted', N'IsRemoved') + N'] = 0;';
        EXECUTE sys.sp_executesql @s;
        SELECT @n += 1;
    END;
    SELECT @w += 1;
END;
EXECUTE sys.sp_query_store_flush_db;
GO
"""

TEXT_LONG_RUN = """\
SET NOCOUNT ON;
DECLARE @t datetime2 = SYSDATETIME();
EXECUTE dbo.sp_QueryReproBuilder
    @database_name = 'qrb_text_db',
    @query_text_search = 'long_text_%s';
SELECT 'ELAPSED_MS=' + CONVERT(varchar(20), DATEDIFF(MILLISECOND, @t, SYSDATETIME()));
GO
"""


def run_text_cases(server, password, only=None, verbose=False):
    """Returns (results, setup error or None)."""
    names = ["text:" + m for m in sorted(TEXT_EXPECT) + ["xml_if", "xml_return", "long_text_cost"]]
    if only and not any(only in n for n in names):
        return [], None
    results = []
    try:
        # written as bytes: the line break after each backslash is the test
        path = os.path.join(WORKDIR, "_text_setup.sql")
        with open(path, "wb") as f:
            f.write(TEXT_SETUP.replace("@@CRLF@@\n", "\r\n")
                    .replace("@@LF@@\n", "\n").encode("utf-8-sig"))
        errs = find_sql_errors(_run_sql_file(server, password, path))
        if errs:
            return [], "could not build the text fixture: %s" % errs[:2]
        out = _run_pipe(server, password, TEXT_RUN, "text_run")
        repros = [r.strip("\r\n").lstrip() for r in
                  re.findall(r"<\?_(.*?)\?>", out, re.DOTALL)]
        for marker in sorted(TEXT_EXPECT):
            name = "text:" + marker
            if only and only not in name:
                continue
            expected, value = TEXT_EXPECT[marker]
            found = sorted(set(r for r in repros if "/*%s*/" % marker in r and "USE [qrb_text_db]" in r))
            # one statement can have two plans
            found = list(dict((r[r.index("USE ["):], r) for r in found).values())
            checks = [(len(found) == 1, "one repro", "found %d" % len(found))]
            if len(found) == 1:
                repro = found[0]
                got = sorted(k for k, t in TEXT_WARNINGS.items() if t in repro)
                checks.append((got == sorted(expected), "warnings",
                               "got %s expected %s" % (got, expected)))
                if marker in TEXT_RUNS:
                    ex = execute(server, password, repro)
                    checks.append((ex["exec_result"] == "PASS", "the repro runs",
                                   "%s" % ex["exec_result"]))
                    if value:
                        checks.append((value in ex["raw"], "the same rows",
                                       "no %s in the output" % value))
            for ok, label, detail in checks:
                results.append((name, ok, label, detail))
            if all(ok for ok, _l, _d in checks):
                print("PASS  %s" % name)
            else:
                print("FAIL  %s" % name)
                for ok, label, detail in checks:
                    if not ok:
                        print("        - %s :: %s" % (label, detail))

        name = "text:long_text_cost"
        if not only or only in name:
            _run_pipe(server, password, TEXT_LONG, "text_long")
            took, warned = {}, False
            # "b" runs first and once more, so neither pays for a cold cache
            for which in ("b", "a", "b"):
                out = _run_pipe(server, password, TEXT_LONG_RUN % which, "text_long_run")
                found = re.search(r"ELAPSED_MS=(\d+)", out)
                took[which] = int(found.group(1)) if found else None
                warned = warned or TEXT_WARNINGS["trigger"] in out
            ok = (None not in took.values() and not warned
                  and took["a"] <= took["b"] * 3 + 1500)
            detail = "IsDeleted %s ms, IsRemoved %s ms, trigger warning %s" % (took["a"], took["b"], warned)
            results.append((name, ok, "IsDeleted costs no more", detail))
            print("%s  %s" % ("PASS" if ok else "FAIL", name))
            if not ok:
                print("        - " + detail)

        # A plan passed as XML: an IF and a RETURN can be its statement
        for marker, key, statement, kind in (
                ("xml_if", "condition", "IF EXISTS (SELECT 1/0 FROM sys.objects)",
                 "COND WITH QUERY"),
                ("xml_return", "return", "RETURN (SELECT COUNT_BIG(*) FROM sys.objects)",
                 "RETURN WITH QUERY")):
            name = "text:" + marker
            if only and only not in name:
                continue
            plan = make_plan(statement).replace(
                "<StmtSimple ", '<StmtSimple StatementType="%s" ' % kind)
            repro = generate(server, password, plan)["repro"] or ""
            ex = execute(server, password, repro)
            ok = TEXT_WARNINGS[key] in repro and ex["exec_result"] == "PASS"
            results.append((name, ok, "the repro warns and runs", "%s" % ex["exec_result"]))
            print("%s  %s" % ("PASS" if ok else "FAIL", name))
    finally:
        _run_inline(server, password, TEXT_TEARDOWN, "text_teardown")
    return results, None


# --------------------------------------------------- notes on the script

NOTES_TEARDOWN = """\
SET NOCOUNT ON;
IF DB_ID(N'qrb_notes_db') IS NOT NULL
BEGIN
    ALTER DATABASE qrb_notes_db SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE qrb_notes_db;
END;
"""

NOTES_SETUP = NOTES_TEARDOWN + """\
CREATE DATABASE qrb_notes_db;
GO
ALTER DATABASE qrb_notes_db SET QUERY_STORE = ON (OPERATION_MODE = READ_WRITE, QUERY_CAPTURE_MODE = ALL);
GO
USE qrb_notes_db;
GO
CREATE SCHEMA sales;
GO
CREATE TABLE dbo.t (id integer NOT NULL PRIMARY KEY, c nvarchar(50) NOT NULL);
CREATE TABLE sales.t (id integer NOT NULL PRIMARY KEY, c nvarchar(50) NOT NULL);
INSERT dbo.t VALUES (1, N'a'), (2, N'b'), (3, N'c');
INSERT sales.t VALUES (1, N'a');
CREATE USER notes_user WITHOUT LOGIN WITH DEFAULT_SCHEMA = sales;
GRANT SELECT ON SCHEMA::sales TO notes_user;
GRANT SELECT ON SCHEMA::dbo TO notes_user;
GO
CREATE PROCEDURE sales.p_bare AS SELECT /*schema_bare*/ COUNT_BIG(*) FROM t;
GO
CREATE PROCEDURE sales.p_full AS SELECT /*schema_full*/ COUNT_BIG(*) FROM sales.t AS x;
GO
CREATE TABLE sales.[order details] (id integer NOT NULL PRIMARY KEY, t integer NULL);
GO
CREATE PROCEDURE sales.p_names @a integer, @b integer AS
SELECT /*schema_join*/ COUNT_BIG(*) FROM sales.t AS x JOIN [order details] AS y ON y.id = x.id WHERE x.id > @a AND x.id < @b;
SELECT /*schema_alias*/ COUNT_BIG(*) FROM sales.t AS t WHERE t.id > @a AND t.id < @b;
SELECT /*schema_column*/ COUNT_BIG(t) AS t FROM sales.t AS x JOIN sales.[order details] AS y ON y.t = x.id WHERE x.id > @a AND x.id < @b;
WITH t AS (SELECT /*schema_cte*/ x.id FROM sales.t AS x WHERE x.id > @a AND x.id < @b) SELECT COUNT_BIG(*) FROM t;
WITH z (id) AS (SELECT /*schema_ctelist*/ x.id FROM sales.t AS x WHERE x.id > @a), t (id) AS (SELECT z.id FROM z WHERE z.id < @b) SELECT COUNT_BIG(*) FROM t;
SELECT /*schema_comment read from t */ COUNT_BIG(*) FROM sales.t AS x WHERE x.id > @a AND x.id < @b;
SELECT /*schema_string*/ N'read from t ' AS s, COUNT_BIG(*) FROM sales.t AS x WHERE x.id > @a AND x.id < @b;
SELECT /*schema_dot*/ COUNT_BIG(*) FROM sales./*x*/t AS x WHERE x.id > @a AND x.id < @b;
UPDATE t SET t.c = N'/*schema_updalias*/' FROM sales.t AS t WHERE t.id > @a AND t.id < @b;
UPDATE t SET c = N'/*schema_update*/' WHERE id > @a AND id < @b;
DELETE t WHERE c = N'/*schema_delete*/' AND id > @a AND id < @b;
INSERT INTO t (id, c) SELECT x.id + 100, N'/*schema_insert*/' FROM sales.t AS x WHERE x.id > @a AND x.id < @b;
GO
CREATE SCHEMA archive;
GO
CREATE TABLE archive.t (id integer NOT NULL PRIMARY KEY, c nvarchar(50) NOT NULL);
CREATE SYNONYM dbo.s FOR dbo.t;
CREATE SYNONYM sales.s FOR sales.t;
GO
CREATE VIEW dbo.v AS SELECT x.id FROM dbo.t AS x;
GO
CREATE VIEW sales.v AS SELECT x.id FROM sales.t AS x;
GO
CREATE VIEW dbo.v_dbo AS SELECT x.id FROM dbo.t AS x;
GO
CREATE SYNONYM dbo.s_dbo FOR dbo.t;
GO
CREATE FUNCTION dbo.f (@i integer) RETURNS TABLE AS RETURN SELECT x.id FROM dbo.t AS x WHERE x.id > @i;
GO
CREATE FUNCTION sales.f (@i integer) RETURNS TABLE AS RETURN SELECT x.id FROM sales.t AS x WHERE x.id > @i;
GO
CREATE PROCEDURE sales.p_kinds @a integer, @b integer AS
SELECT /*schema_view*/ COUNT_BIG(*) FROM v WHERE id > @a AND id < @b;
SELECT /*schema_synonym*/ COUNT_BIG(*) FROM s WHERE id > @a AND id < @b;
SELECT /*schema_function*/ COUNT_BIG(*) FROM f(@a) AS x WHERE x.id < @b;
SELECT /*schema_apply*/ COUNT_BIG(*) FROM sales.t AS x CROSS APPLY f(x.id) AS y WHERE x.id > @a AND x.id < @b;
SELECT /*schema_dboview*/ COUNT_BIG(*) FROM v_dbo WHERE id > @a AND id < @b;
SELECT /*schema_dbosynonym*/ COUNT_BIG(*) FROM s_dbo WHERE id > @a AND id < @b;
SELECT /*schema_fullview*/ COUNT_BIG(*) FROM sales.v AS v WHERE v.id > @a AND v.id < @b;
UPDATE t SET c = N'/*schema_targetsub*/' WHERE id > @a AND id < @b AND EXISTS (SELECT 1/0 FROM archive.t);
UPDATE t SET c = ISNULL((SELECT MAX(t.c) FROM archive.t AS t), N'') + N'/*schema_targetset*/' WHERE id > @a AND id < @b;
DELETE t WHERE c = N'/*schema_targetdel*/' AND id > @a AND id < @b AND id NOT IN (SELECT archive.t.id FROM archive.t);
UPDATE t SET c = N'/*schema_targetalias*/' FROM archive.t AS t WHERE t.id > @a AND t.id < @b;
UPDATE t SET c = N'/*schema_targetname*/' FROM archive.t WHERE t.id > @a AND t.id < @b;
DELETE t FROM (SELECT x.id FROM archive.t AS x WHERE x.c = N'/*schema_targetderived*/') AS t WHERE t.id > @a AND t.id < @b;
UPDATE t SET c = N'/*schema_targetjoin*/' FROM (dbo.t AS x JOIN archive.t AS t ON t.id = x.id) WHERE t.id > @a AND t.id < @b;
GO
CREATE PROCEDURE dbo.p_guide AS SELECT /*guide_proc*/ COUNT_BIG(*) FROM dbo.t AS a JOIN dbo.t AS b ON a.id = b.id;
GO
CREATE PROCEDURE dbo.p_forced AS SELECT /*forced_proc*/ COUNT_BIG(*) FROM dbo.t AS a;
GO
EXECUTE sys.sp_create_plan_guide @name = N'notes_guide_proc', @type = N'OBJECT', @module_or_batch = N'dbo.p_guide',
    @stmt = N'SELECT /*guide_proc*/ COUNT_BIG(*) FROM dbo.t AS a JOIN dbo.t AS b ON a.id = b.id', @hints = N'OPTION (MERGE JOIN)';
EXECUTE sys.sp_create_plan_guide @name = N'notes_guide_adhoc', @type = N'SQL',
    @stmt = N'SELECT /*guide_adhoc*/ COUNT_BIG(*) FROM dbo.t AS a WHERE a.id > @p', @params = N'@p integer',
    @hints = N'OPTION (MAXDOP 1)';
EXECUTE sys.sp_create_plan_guide @name = N'notes_guide_batch', @type = N'SQL',
    @stmt = N'SELECT /*guide_batch*/ COUNT_BIG(*) FROM dbo.t AS a WHERE a.id > @p AND a.id < @z;',
    @module_or_batch = N'SELECT 1 AS y; SELECT /*guide_batch*/ COUNT_BIG(*) FROM dbo.t AS a WHERE a.id > @p AND a.id < @z;',
    @params = N'@p integer,@z integer', @hints = N'OPTION (MAXDOP 1)';
GO
/*Query Store can miss the first runs after it is turned on: wait until it keeps one*/
DECLARE @i integer = 0;
WHILE @i < 40
AND   NOT EXISTS
      (
          SELECT 1/0
          FROM sys.query_store_query_text AS t
          JOIN sys.query_store_query AS q ON q.query_text_id = t.query_text_id
          JOIN sys.query_store_plan AS p ON p.query_id = q.query_id
          JOIN sys.query_store_runtime_stats AS r ON r.plan_id = p.plan_id
          WHERE t.query_sql_text LIKE N'%AS notes[_]first%'
      )
BEGIN
    EXECUTE(N'SELECT c = COUNT_BIG(*) FROM dbo.t AS notes_first;');
    EXECUTE sys.sp_query_store_flush_db;
    WAITFOR DELAY '00:00:00.200';
    SET @i += 1;
END;
IF @i = 40 RAISERROR('Query Store of qrb_notes_db did not keep the query', 16, 1);
GO
EXECUTE sales.p_bare;
EXECUTE sales.p_full;
EXECUTE sales.p_names 0, 9;
EXECUTE sales.p_kinds 0, 9;
EXECUTE dbo.p_guide;
EXECUTE dbo.p_forced;
GO
EXECUTE AS USER = N'notes_user';
GO
SELECT /*schema_user*/ COUNT_BIG(*) FROM t;
GO
REVERT;
GO
SET FORCEPLAN ON;
GO
SELECT /*fp_on*/ COUNT_BIG(*) FROM dbo.t AS a JOIN dbo.t AS b ON a.id = b.id;
GO
SET FORCEPLAN OFF;
GO
SELECT /*fp_off*/ COUNT_BIG(*) FROM dbo.t AS a JOIN dbo.t AS b ON a.id = b.id;
GO
SET ROWCOUNT 2;
GO
SELECT /*rc_on*/ a.id FROM dbo.t AS a;
GO
SET ROWCOUNT 0;
GO
SELECT /*rc_off*/ a.id FROM dbo.t AS a;
GO
EXECUTE sys.sp_executesql N'SELECT /*guide_adhoc*/ COUNT_BIG(*) FROM dbo.t AS a WHERE a.id > @p', N'@p integer', @p = 0;
EXECUTE sys.sp_executesql N'SELECT /*forced_adhoc*/ COUNT_BIG(*) FROM dbo.t AS a WHERE a.id > @p AND a.id < @z', N'@p integer,@z integer', @p = 0, @z = 9;
EXECUTE sys.sp_executesql N'SELECT 1 AS y; SELECT /*guide_batch*/ COUNT_BIG(*) FROM dbo.t AS a WHERE a.id > @p AND a.id < @z;', N'@p integer,@z integer', @p = 0, @z = 9;
EXECUTE sys.sp_executesql N'SELECT /*forced_noparam*/ COUNT_BIG(*) FROM dbo.t AS a';
EXECUTE sys.sp_executesql N'SELECT /*plain_two*/ COUNT_BIG(*) FROM dbo.t AS a WHERE a.id > @p AND a.id < @z', N'@p integer,@z integer', @p = 0, @z = 9;
GO
DECLARE @s nvarchar(max) =
    N'SELECT /*odd_ffff x' + NCHAR(65535) + NCHAR(65534) + N'y*/ COUNT_BIG(*) FROM dbo.t;';
EXECUTE (@s);
/* an emoji cut in the middle, then a whole one */
SET @s = N'SELECT /*odd_half ' + NCHAR(55357) + N' ' + NCHAR(55357) + NCHAR(56832) + N' ' + NCHAR(56832) + N'*/ COUNT_BIG(*) FROM dbo.t;';
EXECUTE (@s);
SET @s = N'SELECT /*odd_whole ' + NCHAR(55357) + NCHAR(56832) + N'*/ COUNT_BIG(*) FROM dbo.t;';
EXECUTE (@s);
GO
SELECT /*end_mark*/ COUNT_BIG(*) FROM dbo.t WHERE c <> N'?>';
GO
SELECT /*end_none*/ COUNT_BIG(*) FROM dbo.t WHERE c <> N'? >';
GO
EXECUTE sys.sp_query_store_flush_db;
GO
DECLARE @q bigint, @p bigint;
SELECT @q = q.query_id, @p = p.plan_id
FROM sys.query_store_plan AS p
JOIN sys.query_store_query AS q ON q.query_id = p.query_id
WHERE q.object_id = OBJECT_ID(N'dbo.p_forced');
EXECUTE sys.sp_query_store_force_plan @q, @p;
SELECT @q = q.query_id, @p = p.plan_id
FROM sys.query_store_query_text AS t
JOIN sys.query_store_query AS q ON q.query_text_id = t.query_text_id
JOIN sys.query_store_plan AS p ON p.query_id = q.query_id
WHERE t.query_sql_text LIKE N'%forced[_]adhoc%';
EXECUTE sys.sp_query_store_force_plan @q, @p;
SELECT @q = q.query_id, @p = p.plan_id
FROM sys.query_store_query_text AS t
JOIN sys.query_store_query AS q ON q.query_text_id = t.query_text_id
JOIN sys.query_store_plan AS p ON p.query_id = q.query_id
WHERE t.query_sql_text LIKE N'%forced[_]noparam%';
EXECUTE sys.sp_query_store_force_plan @q, @p;
IF SERVERPROPERTY('ProductMajorVersion') >= 16
BEGIN
    SELECT @q = q.query_id
    FROM sys.query_store_query_text AS t
    JOIN sys.query_store_query AS q ON q.query_text_id = t.query_text_id
    WHERE t.query_sql_text LIKE N'SELECT /*fp[_]off*/%';
    EXECUTE(N'EXECUTE sys.sp_query_store_set_hints @query_id = ' + @q + N', @query_hints = N''OPTION(MAXDOP 1)'';');
END;
GO
"""

NOTES_RUN = """\
SET NOCOUNT ON;
EXECUTE dbo.sp_QueryReproBuilder @database_name = N'qrb_notes_db', @top = 100;
"""

NOTES_TEXTS = {
    "schema": "Names without a schema were read in schema sales",
    "rowcount": "SET ROWCOUNT",
    "hints": "The repro gets it only when SQL Server sees it as the same query with the same settings.",
    "odd": "characters that XML cannot show",
    "end": "which would end the clickable XML",
}

# marker: the notes its script must have; every other note must be absent
NOTES_EXPECT = {
    "schema_bare": ["schema"], "schema_full": [], "schema_user": ["schema"],
    "schema_join": ["schema"], "schema_alias": [], "schema_column": [], "schema_cte": [],
    "schema_ctelist": [], "schema_comment": [], "schema_string": [], "schema_dot": [],
    "schema_updalias": [], "schema_update": ["schema"], "schema_delete": ["schema"],
    "schema_insert": ["schema"],
    "schema_view": ["schema"], "schema_synonym": ["schema"], "schema_function": ["schema"],
    "schema_apply": ["schema"], "schema_dboview": [], "schema_dbosynonym": [], "schema_fullview": [],
    "schema_targetsub": ["schema"], "schema_targetset": ["schema"], "schema_targetdel": ["schema"],
    "schema_targetalias": [], "schema_targetname": [], "schema_targetderived": [], "schema_targetjoin": [],
    "fp_on": [], "fp_off": [],
    "rc_on": ["rowcount"], "rc_off": [],
    "guide_proc": ["hints"], "guide_adhoc": ["hints"], "guide_batch": ["hints"],
    "forced_proc": ["hints"], "forced_adhoc": ["hints"], "forced_noparam": ["hints"], "plain_two": [],
    "odd_ffff": ["odd"], "odd_half": ["odd"], "odd_whole": [],
    "end_mark": ["end"], "end_none": [],
}


def run_notes_cases(server, password, only=None, verbose=False):
    """What the script says about what it does not carry over, and texts
    that XML cannot hold. Returns (results, setup error or None)."""
    names = ["notes:" + m for m in sorted(NOTES_EXPECT) + ["xml_attributes", "xml_end_mark"]]
    if only and not any(only in n for n in names):
        return [], None
    results = []

    def record(name, checks):
        results.extend((name, ok, label, detail) for ok, label, detail in checks)
        bad = [c for c in checks if not c[0]]
        print("%s  %s" % ("FAIL" if bad else "PASS", name))
        for _ok, label, detail in bad:
            print("        - %s :: %s" % (label, detail))

    try:
        errs = find_sql_errors(_run_inline(server, password, NOTES_SETUP, "notes_setup"))
        if errs:
            return [], "could not build the notes fixture: %s" % errs[:2]
        has_hints = "HINTS:1" in _run_inline(
            server, password, "SELECT 'HINTS:' + CASE WHEN SERVERPROPERTY('ProductMajorVersion') >= 16 "
            "THEN '1' ELSE '0' END;", "notes_version")
        out = _run_pipe(server, password, NOTES_RUN, "notes_run")
        errors = find_sql_errors(out)
        repros = [r.strip("\r\n").lstrip() for r in
                  re.findall(r"<\?_(.*?)\?>", out, re.DOTALL)]
        for marker in sorted(NOTES_EXPECT):
            name = "notes:" + marker
            if only and only not in name:
                continue
            found = [r for r in repros if "/*%s" % marker in r and "USE [qrb_notes_db]" in r]
            checks = [(bool(found) and not errors, "a repro", "found %d, %s" % (len(found), errors[:2]))]
            if found:
                repro = found[0]
                got = sorted(k for k, t in NOTES_TEXTS.items() if t in repro)
                expected = NOTES_EXPECT[marker]
                if marker == "fp_off" and "the Query Store hint OPTION(MAXDOP 1)" in repro:
                    # the fixture gives it a Query Store hint on 2022 and later
                    expected = ["hints"]
                elif marker == "fp_off" and has_hints:
                    checks.append((False, "the Query Store hint is named", repro[:600]))
                checks.append((got == expected, "notes", "got %s expected %s" % (got, expected)))
                lines = ("SET FORCEPLAN ON;" in repro, "SET FORCEPLAN OFF;" in repro)
                want = marker == "fp_on"
                checks.append((lines == (want, want), "FORCEPLAN lines", str(lines)))
                if marker == "guide_proc":
                    checks.append(("the plan guide notes_guide_proc" in repro, "guide named", repro[:600]))
                if marker == "forced_proc":
                    checks.append(("a plan forced in Query Store" in repro, "forced named", repro[:600]))
                if marker == "odd_ffff":
                    checks.append(("/*odd_ffff x??y*/" in repro, "replaced with ?", repro[-300:]))
                if marker == "odd_half":
                    checks.append(("? \U0001F600 ?*/" in repro, "halves are ?, the emoji stays", repro[-300:]))
                if marker == "end_mark":
                    checks.append(("N''? >''" in repro or "N'? >'" in repro, "written as ? >", repro[-300:]))
                if marker in ("fp_on", "odd_half", "end_mark", "guide_adhoc"):
                    ex = execute(server, password, repro)
                    checks.append((ex["exec_result"] == "PASS", "the repro runs", "%s" % ex["exec_result"]))
            record(name, checks)

        if not only or only in "notes:fp_on":
            # the script, run as it is, is the same query with the same SET options
            fp = [r for r in repros if "/*fp_on*/" in r and "USE [qrb_notes_db]" in r]
            if fp:
                _run_pipe(server, password, fp[0], "notes_fp_run")
            out = _run_inline(server, password, "SET NOCOUNT ON; USE qrb_notes_db; EXECUTE sys.sp_query_store_flush_db; "
                              "SELECT 'FP:' + CONVERT(varchar(10), COUNT_BIG(DISTINCT q.context_settings_id)) + ':' + "
                              "CONVERT(varchar(20), SUM(rs.count_executions)) FROM sys.query_store_query_text AS t "
                              "JOIN sys.query_store_query AS q ON q.query_text_id = t.query_text_id "
                              "JOIN sys.query_store_plan AS p ON p.query_id = q.query_id "
                              "JOIN sys.query_store_runtime_stats AS rs ON rs.plan_id = p.plan_id "
                              "WHERE t.query_sql_text LIKE N'SELECT /*fp[_]on*/%';", "notes_fp_check")
            m = re.search(r"FP:(\d+):(\d+)", out)
            record("notes:fp_on", [(bool(m) and m.group(1) == "1" and int(m.group(2)) > 1,
                                    "the script runs under the original SET options",
                                    m.group(0) if m else out[-300:])])

        name = "notes:xml_attributes"
        if not only or only in name:
            plan = make_plan("SELECT COUNT_BIG(*) FROM sys.objects").replace(
                "<StmtSimple ", '<StmtSimple PlanGuideName="g&amp;1" QueryStoreStatementHintText="OPTION(MAXDOP 1)" ')
            repro = generate(server, password, plan)["repro"] or ""
            record(name, [("the Query Store hint OPTION(MAXDOP 1); the plan guide g&1" in repro,
                           "hint and guide named", repro[:600])])

        name = "notes:xml_end_mark"
        if not only or only in name:
            checks = []
            for literal, marked in (("?>", True), ("? >", False)):
                plan = make_plan("(@p int,@z int)SELECT COUNT_BIG(*) FROM sys.objects AS o "
                                 "WHERE o.name <> N'%s' AND o.object_id > @p AND o.object_id < @z" % literal,
                                 params=[("@p", "int", "(1)"), ("@z", "int", "(9)")])
                gen = generate(server, password, plan)
                repro = gen["repro"] or ""
                checks.append((("which would end the clickable XML" in repro) == marked,
                               "the note for %s" % literal, repro[:600]))
                checks.append(("? >" in repro and "@z" in repro, "the whole script for %s" % literal, repro[-300:]))
                ex = execute(server, password, repro)
                checks.append((ex["exec_result"] == "PASS", "the script for %s runs" % literal, ex["exec_result"]))
            record(name, checks)
    finally:
        _run_inline(server, password, NOTES_TEARDOWN, "notes_teardown")
    return results, None


def run_psp_cases(server, password, only=None, verbose=False):
    """Run the Parameter Sensitive Plan variant cases against their own
    fixture. SQL Server 2022 and later only; older versions have no variants.

    Returns (results, setup_error) in the same shape as run_procname_cases.
    """
    cases = PSP_CASES
    if only:
        cases = [c for c in cases if only in c["name"]]
    if not cases:
        return [], None

    ver = _run_inline(server, password,
                      "SET NOCOUNT ON; SELECT marker = 'MAJOR:' + "
                      "CONVERT(varchar(10), SERVERPROPERTY('ProductMajorVersion'));",
                      "psp_version")
    m = re.search(r"MAJOR:(\d+)", ver)
    if not m or int(m.group(1)) < 16:
        print("SKIP  psp:* (needs SQL Server 2022 or later)")
        return [], None

    def bail(message):
        _run_inline(server, password, PSP_TEARDOWN, "psp_teardown")
        return [], message

    setup_out = _run_inline(server, password, PSP_SETUP, "psp_setup")
    setup_err = find_sql_errors(setup_out)
    if setup_err:
        return bail("could not build the PSP fixture: " + "; ".join(setup_err))
    m = re.search(r"PSP_VARIANTS:(\d+)", setup_out)
    if not m or int(m.group(1)) < 2:
        return bail("the PSP fixture did not produce two variants "
                    "(marker=%s); the variant cases cannot run" %
                    (m.group(1) if m else "absent"))

    results = []
    try:
        for case in cases:
            sql = PROCNAME_TEMPLATE.format(db="master", args=case["args"])
            out = _run_inline(server, password, sql, "psp_case")

            checks = []

            def ck(ok, label, detail=""):
                checks.append((bool(ok), label, detail))

            ck(not find_sql_errors(out), "no severe SQL error",
               str(find_sql_errors(out)))
            # One repro per variant plan: the dispatcher plan has no runtime
            # stats, so the two variants are the two results.
            n_repros = len(re.findall(r"results\s+qrb_psp_db\s+<\?_", out))
            ck(n_repros == 2, "a repro for each of the two variants",
               "repro count=%d; output tail=%r" % (n_repros, out[-300:]))
            ck("qrb_psp_rows" in out, "repro is the fixture procedure's query",
               "output tail=%r" % out[-300:])
            # object_name: a variant has object_id 0, so it takes its parent
            # query's object instead of showing Adhoc.
            n_named = len(re.findall(r"\[dbo\]\.\[qrb_psp_proc\]", out))
            ck(n_named >= 2 and "Adhoc" not in out,
               "each variant's object name is the procedure, not Adhoc",
               "procedure-name count=%d; Adhoc present=%s" %
               (n_named, "Adhoc" in out))

            case_failed = any(not ok for (ok, _l, _d) in checks)
            for (ok, label, detail) in checks:
                results.append((case["name"], ok, label, detail))
            if case_failed and not verbose:
                print("FAIL  %s" % case["name"])
                for (ok, label, detail) in checks:
                    if not ok:
                        print("        - %s :: %s" % (label, detail))
            elif not case_failed:
                print("PASS  %s" % case["name"])
                if verbose:
                    for (ok, label, _d) in checks:
                        print("        - %s" % label)
    finally:
        _run_inline(server, password, PSP_TEARDOWN, "psp_teardown")

    return results, None


# --------------------------------------------------- wait stats time window

# Wait stats have to cover the whole search window, like every other metric.
# That only shows when a plan has waits in more than one Query Store
# interval, and no other fixture here has that. This one uses one-minute
# intervals and runs its workload in two slots: slot A before the plan
# cases, and slot B after them, in a later interval. In each slot, one ww_q1
# execution waits on a lock that a second session holds, and the other
# executions don't wait. ww_q2 never waits, and gets a new index between the
# slots, so it has one plan in each slot.
WW_DB = "qrb_ww_db"
WW_MARKER = "qrb_ww_marker"

# Wait for READ_WRITE, then run a throwaway query in a retry loop until Query
# Store captures it, so capture is known to be live before slot A compiles
# anything. Clearing the plan cache after that makes ww_q1 and ww_q2 compile
# fresh in slot A, with capture on.
WW_SETUP = """\
SET NOCOUNT ON;
IF DB_ID('qrb_ww_db') IS NOT NULL
BEGIN
    ALTER DATABASE qrb_ww_db SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE qrb_ww_db;
END;
CREATE DATABASE qrb_ww_db;
GO
ALTER DATABASE qrb_ww_db SET QUERY_STORE = ON
    (OPERATION_MODE = READ_WRITE, INTERVAL_LENGTH_MINUTES = 1,
     QUERY_CAPTURE_MODE = ALL);
GO
USE qrb_ww_db;
GO
DECLARE @tries integer = 0, @rows bigint = 0;
WHILE @tries < 30
AND   NOT EXISTS (SELECT 1/0 FROM sys.database_query_store_options AS dqso
                  WHERE dqso.actual_state_desc = N'READ_WRITE')
BEGIN
    WAITFOR DELAY '00:00:01';
    SET @tries += 1;
END;
CREATE TABLE dbo.ww_lock (id integer NOT NULL PRIMARY KEY, v integer NOT NULL);
INSERT dbo.ww_lock (id, v) VALUES (1, 0);
CREATE TABLE dbo.ww_scan (id integer NOT NULL PRIMARY KEY, v integer NOT NULL, pad char(200) NOT NULL);
INSERT dbo.ww_scan WITH (TABLOCK) (id, v, pad)
SELECT x.n, x.n % 100, 'x'
FROM
(
    SELECT TOP (5000)
        n = ROW_NUMBER() OVER (ORDER BY (SELECT NULL))
    FROM sys.all_columns AS ac1
    CROSS JOIN sys.all_columns AS ac2
) AS x;
EXECUTE (N'CREATE PROCEDURE dbo.ww_q1 AS BEGIN SELECT /* qrb_ww_marker */ l.v FROM dbo.ww_lock AS l WHERE l.id = 1; END;');
EXECUTE (N'CREATE PROCEDURE dbo.ww_q2 AS BEGIN SELECT /* qrb_ww_marker */ c = COUNT_BIG(*) FROM dbo.ww_scan AS s WHERE s.v = 5; END;');
SET @tries = 0;
WHILE @tries < 10 AND @rows = 0
BEGIN
    EXECUTE (N'SELECT /* ww_warmup */ c = COUNT_BIG(*) FROM dbo.ww_lock AS l;');
    EXECUTE sys.sp_query_store_flush_db;
    SELECT @rows = COUNT_BIG(*) FROM sys.query_store_query_text AS qsqt
    WHERE qsqt.query_sql_text LIKE N'%ww[_]warmup%';
    IF @rows = 0 WAITFOR DELAY '00:00:01';
    SET @tries += 1;
END;
ALTER DATABASE SCOPED CONFIGURATION CLEAR PROCEDURE_CACHE;
SELECT marker = 'WW_WARM:' + CONVERT(varchar(20), @rows);
GO
"""

WW_TEARDOWN = """\
SET NOCOUNT ON;
IF DB_ID('qrb_ww_db') IS NOT NULL
BEGIN
    ALTER DATABASE qrb_ww_db SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE qrb_ww_db;
END;
"""

# The lock holder: takes an X lock on ww_q1's row, waits until it sees a
# request blocked behind it, then holds the lock 2 more seconds.
WW_HOLDER = """\
SET NOCOUNT ON;
BEGIN TRANSACTION;
UPDATE l SET l.v += 1 FROM dbo.ww_lock AS l WHERE l.id = 1;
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

# The waiter: runs ww_q1 once the holder's X lock on ww_lock is granted, so
# it blocks. The check names the table because other sessions, such as Query
# Store's own writes, can hold X key locks in the same database.
WW_BLOCKED = """\
SET NOCOUNT ON;
USE qrb_ww_db;
DECLARE @tries integer = 0;
WHILE @tries < 300
AND   NOT EXISTS (SELECT 1/0 FROM sys.dm_tran_locks AS dtl
                  JOIN sys.partitions AS p
                    ON p.hobt_id = dtl.resource_associated_entity_id
                  WHERE dtl.resource_database_id = DB_ID()
                  AND   dtl.resource_type = N'KEY'
                  AND   dtl.request_mode = N'X'
                  AND   dtl.request_status = N'GRANT'
                  AND   p.object_id = OBJECT_ID(N'dbo.ww_lock'))
BEGIN
    WAITFOR DELAY '00:00:00.100';
    SET @tries += 1;
END;
EXECUTE dbo.ww_q1;
"""

# ww_q1's Lock wait so far, in ms, after a flush.
WW_LOCK_TOTAL = """\
SET NOCOUNT ON;
USE qrb_ww_db;
EXECUTE sys.sp_query_store_flush_db;
SELECT marker = 'WW_LOCK:' + CONVERT(varchar(20), ISNULL(SUM(qsws.total_query_wait_time_ms), 0))
FROM sys.query_store_wait_stats AS qsws
JOIN sys.query_store_plan AS qsp ON qsp.plan_id = qsws.plan_id
JOIN sys.query_store_query AS qsq ON qsq.query_id = qsp.query_id
WHERE qsq.object_id = OBJECT_ID(N'dbo.ww_q1')
AND   qsws.wait_category_desc = N'Lock';
"""

# Server time: local for the procedure's date parameters, which it reads as
# server local time, and the UTC minute number, to tell when a new
# one-minute interval has started.
WW_NOW = """\
SET NOCOUNT ON;
SELECT marker = 'WW_NOW|' +
    CONVERT(varchar(23), CONVERT(datetime2(3), SYSDATETIME()), 126) + '|' +
    CONVERT(varchar(20), DATEDIFF(MINUTE, '20000101', SYSUTCDATETIME()));
"""

# Query Store's own numbers: runs per plan, and wait time per plan and
# category, over every interval.
WW_TRUTH = """\
SET NOCOUNT ON;
USE qrb_ww_db;
SELECT
    gt = 'GT|runs|' + CONVERT(varchar(20), qsrs.plan_id) + '|' +
         OBJECT_NAME(qsq.object_id) + '|' +
         CONVERT(varchar(20), SUM(qsrs.count_executions))
FROM sys.query_store_runtime_stats AS qsrs
JOIN sys.query_store_plan AS qsp ON qsp.plan_id = qsrs.plan_id
JOIN sys.query_store_query AS qsq ON qsq.query_id = qsp.query_id
WHERE qsq.object_id IN (OBJECT_ID(N'dbo.ww_q1'), OBJECT_ID(N'dbo.ww_q2'))
GROUP BY qsrs.plan_id, qsq.object_id;
SELECT
    gt = 'GT|waits|' + CONVERT(varchar(20), qsws.plan_id) + '|' +
         OBJECT_NAME(qsq.object_id) + '|' + qsws.wait_category_desc + '|' +
         CONVERT(varchar(20), SUM(qsws.total_query_wait_time_ms))
FROM sys.query_store_wait_stats AS qsws
JOIN sys.query_store_plan AS qsp ON qsp.plan_id = qsws.plan_id
JOIN sys.query_store_query AS qsq ON qsq.query_id = qsp.query_id
WHERE qsq.object_id IN (OBJECT_ID(N'dbo.ww_q1'), OBJECT_ID(N'dbo.ww_q2'))
GROUP BY qsws.plan_id, qsq.object_id, qsws.wait_category_desc;
"""

WW_RUN = """\
SET NOCOUNT ON;
EXECUTE dbo.sp_QueryReproBuilder
    @database_name = N'qrb_ww_db',
    @start_date = '{start}',
    @end_date = '{end}',
    @query_text_search = N'qrb_ww_marker';
"""

WW_WAITS = re.compile(r"<waits><plan_id>(\d+)</plan_id><wait_category_desc>([^<]+)"
                      r"</wait_category_desc><TotalWaitTime>(\d+)</TotalWaitTime>")


def ww_now(server, password):
    """(local time, UTC minute number) from the server clock."""
    m = re.search(r"WW_NOW\|([^|]+)\|(\d+)", _run_inline(server, password, WW_NOW, "ww_now"))
    return (m.group(1), int(m.group(2))) if m else None


def ww_lock_total(server, password):
    m = re.search(r"WW_LOCK:(\d+)",
                  _run_inline(server, password, WW_LOCK_TOTAL, "ww_lock_total"))
    return int(m.group(1)) if m else 0


def ww_plain(server, password, count):
    """ww_q1 and ww_q2, `count` times each, with nothing blocking them."""
    sql = "SET NOCOUNT ON;\nUSE qrb_ww_db;\n" + "\n".join(
        ["EXECUTE dbo.ww_q1;"] * count + ["EXECUTE dbo.ww_q2;"] * count) + "\n"
    return find_sql_errors(_run_inline(server, password, sql, "ww_plain"))


def ww_blocked(server, password):
    """One ww_q1 execution that waits on a lock for at least 2 seconds.
    Tries up to 3 times, so one run that Query Store does not record as a
    wait can't fail the fixture. Returns (errors, ww_q1's Lock wait increase
    in ms)."""
    before = ww_lock_total(server, password)
    errs, added = [], 0
    for _ in range(3):
        holder = subprocess.Popen(
            [*_sqlcmd_prefix(), "-S", server, "-U", "sa", "-P", password,
             "-d", WW_DB, "-Q", WW_HOLDER],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            out = _run_inline(server, password, WW_BLOCKED, "ww_blocked")
            h_out, h_err = holder.communicate(timeout=120)
        finally:
            if holder.poll() is None:
                holder.kill()
        text = (out + "\n" + h_out.decode("utf-8", errors="replace") + "\n" +
                h_err.decode("utf-8", errors="replace"))
        errs = find_sql_errors(text)
        if holder.returncode:
            errs.append("lock holder exited %d: %s"
                        % (holder.returncode, text.strip()[-200:]))
        added = ww_lock_total(server, password) - before
        if errs or added >= 1000:
            break
    return errs, added


def wait_window_setup(server, password):
    """Build the wait window database and run slot A. Returns
    (state for slot B or None, setup error or None)."""
    major = re.search(r"V\|(\d+)", _run_pipe(
        server, password, "SET NOCOUNT ON;\nSELECT 'V', SERVERPROPERTY('ProductMajorVersion');\n", "ww_version"))
    if major and int(major.group(1)) < 14:
        print("SKIP  waitwindow:* (needs SQL Server 2017 or later)")
        return None, None
    out = _run_inline(server, password, WW_SETUP, "ww_setup")
    errs = find_sql_errors(out)
    m = re.search(r"WW_WARM:(\d+)", out)
    if errs or not m or int(m.group(1)) == 0:
        _run_inline(server, password, WW_TEARDOWN, "ww_teardown")
        return None, ("could not build the wait window fixture: errors=%s warmup=%s"
                      % (errs[:2], m.group(1) if m else "absent"))
    start = ww_now(server, password)
    errs = ww_plain(server, password, 3)
    block_errs, waited = ww_blocked(server, password)
    end = ww_now(server, password)
    if errs or block_errs or waited < 1000 or not start or not end:
        _run_inline(server, password, WW_TEARDOWN, "ww_teardown")
        return None, ("slot A: ww_q1 did not wait on a lock: errors=%s lock wait "
                      "added=%d ms" % ((errs + block_errs)[:2], waited))
    return {"start": start, "slot_a_end": end}, None


# Real cached plans: whole procedure plans whose first statement with a plan
# follows END or ELSE, and a parameter sensitive plan variant (2022 and later).
XT_SETUP = """\
SET NOCOUNT ON;
IF DB_ID(N'qrb_xmltext_db') IS NOT NULL
BEGIN
    ALTER DATABASE qrb_xmltext_db SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE qrb_xmltext_db;
END;
CREATE DATABASE qrb_xmltext_db;
GO
USE qrb_xmltext_db;
GO
CREATE TABLE dbo.t (id integer IDENTITY PRIMARY KEY, v integer NOT NULL, f char(100) NOT NULL DEFAULT 'x');
INSERT dbo.t (v)
SELECT TOP (400000)
    CASE WHEN x.n <= 1000 THEN x.n ELSE 5000 END
FROM
(
    SELECT n = ROW_NUMBER() OVER (ORDER BY (SELECT 1/0))
    FROM sys.all_columns AS a CROSS JOIN sys.all_columns AS b
) AS x
ORDER BY x.n;
CREATE INDEX v ON dbo.t (v);
UPDATE STATISTICS dbo.t WITH FULLSCAN;
/*Evenly spread, so SQL Server 2022 does not make variants of its queries*/
CREATE TABLE dbo.s (v integer NOT NULL);
INSERT dbo.s (v) VALUES (1), (2), (3), (4), (5);
GO
CREATE PROCEDURE dbo.p_if @a integer AS
IF @a IS NULL BEGIN SET @a = 5; END; SELECT CONCAT('XT|', COUNT_BIG(*)) FROM dbo.s WHERE v = @a;
GO
CREATE PROCEDURE dbo.p_else @a integer AS
IF @a IS NULL SET @a = 1; ELSE SELECT CONCAT('XT|', COUNT_BIG(*)) FROM dbo.s WHERE v = @a;
GO
CREATE PROCEDURE dbo.p_while @a integer AS
DECLARE @i integer = 0; WHILE @i < 3 BEGIN SET @i += 1; END; SELECT CONCAT('XT|', COUNT_BIG(*)) FROM dbo.s WHERE v = @a;
GO
CREATE PROCEDURE dbo.p_try @a integer AS
BEGIN TRY SET @a += 0; END TRY BEGIN CATCH SELECT CONCAT('XT|', COUNT_BIG(*)) FROM dbo.s WHERE v = @a; END CATCH;
GO
CREATE PROCEDURE dbo.p_psp @a integer AS
SELECT CONCAT('XT|', COUNT_BIG(*), '|', MAX(f)) FROM dbo.t WHERE v = @a;
GO
EXECUTE dbo.p_if 5;
EXECUTE dbo.p_else 5;
EXECUTE dbo.p_while 5;
EXECUTE dbo.p_try 5;
GO
"""

XT_GENERATE = """\
USE qrb_xmltext_db;
GO
DECLARE @x xml = ({source});
EXECUTE master.dbo.sp_QueryReproBuilder @query_plan_xml = @x;
"""

XT_PROC_PLAN = """SELECT TOP (1) p.query_plan FROM sys.dm_exec_procedure_stats AS s
CROSS APPLY sys.dm_exec_query_plan(s.plan_handle) AS p
WHERE s.database_id = DB_ID() AND s.object_id = OBJECT_ID(N'dbo.{proc}')"""

XT_VARIANT_PLAN = """SELECT TOP (1) CONVERT(xml, p.query_plan) FROM sys.dm_exec_query_stats AS s
CROSS APPLY sys.dm_exec_sql_text(s.sql_handle) AS t
CROSS APPLY sys.dm_exec_text_query_plan(s.plan_handle, 0, -1) AS p
WHERE p.dbid = DB_ID() AND t.text LIKE N'%PLAN PER VALUE%' AND t.text LIKE N'%XT|%'
AND t.text NOT LIKE N'%dm[_]exec%'"""


def run_xmltext_cases(server, password, only=None, verbose=False):
    """Returns (results, setup error or None)."""
    names = ["xmltext:cached_plan_%s" % n for n in ("if", "else", "while", "try", "psp")]
    names = [n for n in names if not only or only in n]
    if not names:
        return [], None
    results = []

    try:
        errs = find_sql_errors(_run_inline(server, password, XT_SETUP, "xt_setup"))
        if errs:
            return [], "could not build the xmltext fixture: %s" % errs[:2]

        for name in names:
            proc = "p_" + name.rsplit("_", 1)[1]
            expect = "XT|1"
            if proc == "p_psp":
                out = _run_inline(server, password, "SET NOCOUNT ON;\n"
                                  "SELECT 'MAJOR|' + CONVERT(varchar(10), SERVERPROPERTY('ProductMajorVersion'));",
                                  "xt_version")
                if int(re.search(r"MAJOR\|(\d+)", out).group(1)) < 16:
                    print("SKIP  %s (SQL Server 2022 and later)" % name)
                    continue
                _run_inline(server, password, "USE qrb_xmltext_db;\nGO\n"
                            "EXECUTE dbo.p_psp 5000;\nEXECUTE dbo.p_psp 5;\nEXECUTE dbo.p_psp 5000;\n",
                            "xt_psp")
                source = XT_VARIANT_PLAN
                expect = None
            else:
                source = XT_PROC_PLAN.format(proc=proc)

            out = _run_inline(server, password, XT_GENERATE.format(source=source), "xt_gen")
            m = re.search(r"<\?_(.*?)\?>", out, re.DOTALL)
            repro = m.group(1).strip() if m else ""
            ran = _run_inline(server, password, "USE qrb_xmltext_db;\nGO\n" + repro + "\n", "xt_run") if repro else ""
            rows = re.findall(r"^XT\|[^\r\n]*", ran, re.MULTILINE)

            checks = [(bool(repro), "repro built", out[:300]),
                      (not find_sql_errors(ran), "repro runs", str(find_sql_errors(ran)[:2]))]
            if expect:
                checks.append((rows == [expect], "same row as the procedure", str(rows)))
            else:
                checks.append((len(rows) == 1 and "parameter sensitive plan variant" in repro,
                               "one row, with the variant warning", str(rows)))
            for ok, label, detail in checks:
                results.append((name, ok, label, detail))
            failed = [c for c in checks if not c[0]]
            print("%s  %s" % ("FAIL" if failed else "PASS", name))
            for _ok, label, detail in failed:
                print("        - %s :: %s" % (label, detail))
    finally:
        _run_inline(server, password,
                    "IF DB_ID(N'qrb_xmltext_db') IS NOT NULL BEGIN "
                    "ALTER DATABASE qrb_xmltext_db SET SINGLE_USER WITH ROLLBACK IMMEDIATE; "
                    "DROP DATABASE qrb_xmltext_db; END;", "xt_teardown")

    return results, None


def run_wait_window_cases(server, password, state):
    """Slot B, then a whole-window run checked against Query Store's own
    numbers. Returns (results, setup error or None)."""
    try:
        # Slot B has to be in a later interval than slot A. The plan cases
        # usually take longer than a minute, so this rarely waits.
        _run_inline(server, password,
                    "SET NOCOUNT ON;\nWHILE DATEDIFF(MINUTE, '20000101', SYSUTCDATETIME()) "
                    "<= %d WAITFOR DELAY '00:00:00.500';\n" % state["slot_a_end"][1],
                    "ww_wait_minute")
        errs = find_sql_errors(_run_inline(
            server, password,
            "SET NOCOUNT ON;\nUSE qrb_ww_db;\nCREATE INDEX v ON dbo.ww_scan (v);\n",
            "ww_index"))
        block_errs, waited = ww_blocked(server, password)
        errs += block_errs + ww_plain(server, password, 5)
        _run_inline(server, password,
                    "SET NOCOUNT ON;\nUSE qrb_ww_db;\nEXECUTE sys.sp_query_store_flush_db;\n"
                    "WAITFOR DELAY '00:00:01';\n", "ww_flush")
        end = ww_now(server, password)
        if errs or waited < 1000 or not end:
            return [], ("slot B: ww_q1 did not wait on a lock: errors=%s lock wait "
                        "added=%d ms" % (errs[:2], waited))

        truth = _run_inline(server, password, WW_TRUTH, "ww_truth")
        runs = {p: (o, int(n)) for p, o, n in
                re.findall(r"GT\|runs\|(\d+)\|(\w+)\|(\d+)", truth)}
        waits = {(p, c): int(ms) for p, _o, c, ms in
                 re.findall(r"GT\|waits\|(\d+)\|(\w+)\|([^|\r\n]+)\|(\d+)", truth)}
        q1_plans = sorted(p for p, (o, _) in runs.items() if o == "ww_q1")
        q2_plans = sorted((p for p, (o, _) in runs.items() if o == "ww_q2"), key=int)
        if len(q1_plans) != 1 or len(q2_plans) != 2:
            return [], ("Query Store does not have one ww_q1 plan and an ww_q2 plan "
                        "in each slot: runs=%s" % runs)
        q1 = q1_plans[0]

        out = _run_inline(server, password,
                          WW_RUN.format(start=state["start"][0], end=end[0]), "ww_run")
        checks = []

        def ck(ok, label, detail=""):
            checks.append((bool(ok), label, detail))

        ck(not find_sql_errors(out), "no severe SQL error", str(find_sql_errors(out)[:2]))
        plans = sorted(re.findall(r"Plan ID: (\d+)", out), key=int)
        expected = sorted(q1_plans + q2_plans, key=int)
        ck(plans == expected, "one repro per plan",
           "Plan ID values=%s expected=%s" % (plans, expected))
        found = WW_WAITS.findall(out)
        lock = [ms for p, c, ms in found if p == q1 and c == "Lock"]
        ck(lock == [str(waits.get((q1, "Lock"), 0))],
           "ww_q1 Lock wait covers both slots, matching Query Store",
           "TotalWaitTime values=%s expected=%d" % (lock, waits.get((q1, "Lock"), 0)))
        ck(not [p for p, c, _ms in found if p in q2_plans and c == "Lock"],
           "no Lock wait for ww_q2 (control)",
           "waits=%s" % [f for f in found if f[0] in q2_plans])

        results = []
        name = "waitwindow:whole_window"
        for (ok, label, detail) in checks:
            results.append((name, ok, label, detail))
        if any(not ok for (ok, _l, _d) in checks):
            print("FAIL  %s" % name)
            for (ok, label, detail) in checks:
                if not ok:
                    print("        - %s :: %s" % (label, detail))
        else:
            print("PASS  %s" % name)
        return results, None
    finally:
        _run_inline(server, password, WW_TEARDOWN, "ww_teardown")


# ---------------------------------------------------- last values and @end_date

# Two checks that need real Query Store data in a database of their own.
#   lastvalues: a plan's last_duration_ms comes from its latest run, whatever
#     the execution type. An aborted run that took longer, then a newer regular
#     run of the same plan: it has to be the regular run's, not the largest
#     across the types.
#   enddate: with only @end_date given, the search covers the seven days before
#     it. It used to start at the default start date, so an @end_date older
#     than that moved the window to the default start plus seven days.
#     Dates at either end of the datetimeoffset range are checked too: adding
#     or taking away days or the UTC difference there overflowed.
LV_DB = "qrb_lv_db"
LV_MARKER = "qrb_lv_marker"

LV_SETUP = """\
SET NOCOUNT ON;
IF DB_ID('qrb_lv_db') IS NOT NULL
BEGIN
    ALTER DATABASE qrb_lv_db SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE qrb_lv_db;
END;
CREATE DATABASE qrb_lv_db;
GO
ALTER DATABASE qrb_lv_db SET QUERY_STORE = ON
    (OPERATION_MODE = READ_WRITE, INTERVAL_LENGTH_MINUTES = 1,
     QUERY_CAPTURE_MODE = ALL);
GO
USE qrb_lv_db;
GO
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
EXECUTE (N'CREATE PROCEDURE dbo.lv_q AS BEGIN SELECT /* qrb_lv_marker */ l.v FROM dbo.lv_lock AS l WHERE l.id = 1; END;');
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
SELECT marker = 'LV_WARM:' + CONVERT(varchar(20), @rows);
GO
"""

LV_TEARDOWN = """\
SET NOCOUNT ON;
IF DB_ID('qrb_lv_db') IS NOT NULL
BEGIN
    ALTER DATABASE qrb_lv_db SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE qrb_lv_db;
END;
"""

# The lock holder: takes an X lock on the row lv_q reads, waits until it sees
# a request blocked behind it, then holds the lock {hold} more seconds.
LV_HOLDER = """\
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
LV_BLOCKED = """\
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
LV_RUNS = """\
SET NOCOUNT ON;
USE qrb_lv_db;
EXECUTE sys.sp_query_store_flush_db;
SELECT t = 'LV|run|' + qsrs.execution_type_desc + '|' +
    CONVERT(varchar(30), CONVERT(datetime2(7), SWITCHOFFSET(qsrs.last_execution_time, '+00:00')), 121) + '|' +
    CONVERT(varchar(30), qsrs.last_duration)
FROM sys.query_store_runtime_stats AS qsrs
JOIN sys.query_store_plan AS qsp ON qsp.plan_id = qsrs.plan_id
JOIN sys.query_store_query AS qsq ON qsq.query_id = qsp.query_id
WHERE qsq.object_id = OBJECT_ID(N'dbo.lv_q');
"""

# The procedure with only an end date, {end} being a SQL expression that
# gives a datetimeoffset. The date has no offset, so the procedure reads it
# as server local time.
LV_RUN = """\
SET NOCOUNT ON;
DECLARE @e datetimeoffset(7) = {end};
EXECUTE dbo.sp_QueryReproBuilder
    @database_name = N'qrb_lv_db',
    @end_date = @e,
    @query_text_search = N'qrb_lv_marker';
"""

# The result row's tail: execution types, first and last execution time,
# waits, count, executions per second, then average, minimum, maximum, total
# and last duration.
# Each date list, and whether the plan that just ran is inside the window.
LV_LIMITS = [
    ("@start_date = '99991231'", False),
    ("@start_date = '99991231 23:00'", False),
    ("@end_date = '99991231'", False),
    ("@end_date = '99991231 23:59:59.9999999'", False),
    ("@end_date = '00010101'", False),
    ("@start_date = '20000101', @end_date = '99991231'", True),
    ("@start_date = '00010101', @end_date = '99991231 23:59:59.9999999'", True),
]
LV_LIMIT_RUN = """\
SET NOCOUNT ON;
EXECUTE dbo.sp_QueryReproBuilder
    @database_name = N'qrb_lv_db',
    @query_text_search = N'qrb_lv_marker',
    {dates};
"""

LV_ROW = re.compile(
    r"\|((?:Regular|Aborted|Exception)(?:, (?:Regular|Aborted|Exception))*)"
    r"\|([^|]*)\|([^|]*)\|([^|]*)\|(\d+)\|([^|]*)\|([^|]*)\|([^|]*)\|([^|]*)"
    r"\|([^|]*)\|([^|]*)\|")


def _float(value):
    try:
        return float(value)
    except (TypeError, ValueError):
        return None


def _run_pipe(server, password, sql, tag):
    """Like _run_inline, with one line per row and | between the columns."""
    path = os.path.join(WORKDIR, "_%s.sql" % tag)
    _write_sql(path, sql)
    cmd = [*_sqlcmd_prefix(), "-S", server, "-U", "sa", "-P", password,
           "-d", "master", "-i", path, "-y", "0", "-h", "-1", "-W", "-s", "|"]
    r = subprocess.run(cmd, capture_output=True, timeout=180)
    return ((r.stdout or b"").decode("utf-8", errors="replace") + "\n" +
            (r.stderr or b"").decode("utf-8", errors="replace"))


def lv_blocked(server, password, hold, timeout):
    """One lv_q execution that waits on a lock held for `hold` seconds after
    it is seen blocked. With a client timeout shorter than the hold, the
    client cancels it and Query Store records an Aborted run; with a longer
    one it finishes as a Regular run. Returns the errors found."""
    holder = subprocess.Popen(
        [*_sqlcmd_prefix(), "-S", server, "-U", "sa", "-P", password,
         "-d", LV_DB, "-Q", LV_HOLDER.format(hold=hold)],
        stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        r = subprocess.run(
            [*_sqlcmd_prefix(), "-S", server, "-U", "sa", "-P", password,
             "-d", LV_DB, "-t", str(timeout), "-Q", LV_BLOCKED],
            capture_output=True, timeout=120)
        out = (r.stdout or b"").decode("utf-8", errors="replace")
        h_out, h_err = holder.communicate(timeout=120)
    finally:
        if holder.poll() is None:
            holder.kill()
    text = (out + "\n" + h_out.decode("utf-8", errors="replace") + "\n" +
            h_err.decode("utf-8", errors="replace"))
    errs = find_sql_errors(text)
    if holder.returncode:
        errs.append("lock holder exited %d: %s" % (holder.returncode, text.strip()[-200:]))
    return errs


# Parameter values (issue 1153): values the plan cannot hold or cuts, a
# backslash before a line break, OPTIMIZE FOR, and a module that assigns to its
# parameter. Each needs the value SQL Server itself puts in a Query Store plan.
# Modules that do or do not assign to @a before the statement that reads it.
# (name, body before the statement, whether the script must warn)
VAL_MODULES = [
    ("local", "DECLARE @x integer; SET @x = 0;", False),
    ("top", "SELECT TOP (1) @a = t.a FROM dbo.vt AS t ORDER BY t.a;", True),
    ("compound", "DECLARE @x integer; SELECT @x = 1, @a += 5;", True),
    ("output", "EXECUTE sys.sp_executesql N'SET @o = 5;', N'@o integer OUTPUT', @a OUTPUT;", True),
    ("fetch", "DECLARE c CURSOR LOCAL FOR SELECT t.a FROM dbo.vt AS t; OPEN c; "
     "FETCH NEXT FROM c INTO @a; CLOSE c;", True),
    ("named", "DECLARE @x integer = 0; EXECUTE dbo.qrb_val_after @a = 1;", False),
    ("comment", "/* SET @a = 1 */\n-- SET @a = 2\nDECLARE @s nvarchar(20) = N'SET @a = 3';", False),
    ("casing", "DECLARE @A integer; SET @A = 1;", False),
    ("loop", "DECLARE @i integer = 0; WHILE @i < 1 BEGIN SET @i += 1; END;", False),
    ("in_string", "EXECUTE sys.sp_executesql N'SELECT @a AS z', N'@a integer', @a = @a;", False),
    ("out_insert", "EXECUTE dbo.Customer_Insert @x = 1, @a = @a OUTPUT;", True),
    ("out_update", "EXEC dbo.usp_OrderUpdate @a OUTPUT;", True),
    ("out_select", "EXECUTE sys.sp_executesql N'SELECT @a = MAX(t.a) FROM dbo.vt AS t', "
     "N'@a integer OUTPUT', @a = @a OUTPUT;", True),
    ("line_note", "DECLARE @x integer; SELECT @x = 1, -- note\n        @a = ISNULL(@a, 5);", True),
    ("long_note", "DECLARE @x integer; SELECT @x = 1, -- a note that is longer than the "
     "forty characters before the name\n        @a = ISNULL(@a, 5);", True),
    ("block_note", "DECLARE @x integer; SELECT @x = 1, /* note */\n        @a = 5;", True),
    ("select_note", "SELECT /* fix */ @a = 2;", True),
    ("quote_note", "-- don't\n    /* can't */\n    SET @a = 2;", True),
    ("words", "DECLARE @executed integer, @updated integer, @from integer, @where integer; "
     "SELECT @executed = 0, @updated = 0, @from = 0, @where = 0, @a = 1;", True),
    ("if_test", "DECLARE @x integer; IF @a = 1 SET @x = 1;", False),
    ("where_test", "DECLARE @x integer, @b integer = 5; "
     "SELECT @x = 1 FROM dbo.vt AS t WHERE t.a = 1 AND @a = @b;", False),
    ("passed_same", "EXECUTE dbo.qrb_val_after @a = @a;", False),
    ("other_name", "DECLARE @a2 integer; SET @a2 = 1;", False),
]
# Procedures that the modules above call
VAL_MODULE_HELPERS = """\
CREATE PROCEDURE dbo.Customer_Insert (@x integer, @a integer OUTPUT) AS RETURN 0;
GO
CREATE PROCEDURE dbo.usp_OrderUpdate (@a integer OUTPUT) AS RETURN 0;
GO
"""
# A case-insensitive database with supplementary characters, on the same server
VAL_SC_SETUP = """\
IF DB_ID(N'qrb_values_sc_db') IS NOT NULL
BEGIN
    ALTER DATABASE qrb_values_sc_db SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE qrb_values_sc_db;
END;
CREATE DATABASE qrb_values_sc_db COLLATE Latin1_General_100_CI_AS_SC;
ALTER DATABASE qrb_values_sc_db SET QUERY_STORE = ON
    (OPERATION_MODE = READ_WRITE, QUERY_CAPTURE_MODE = ALL);
GO
USE qrb_values_sc_db;
CREATE TABLE dbo.vt (a integer NOT NULL);
INSERT dbo.vt (a) VALUES (1), (5), (5), (9);
GO
DECLARE @p nvarchar(max) =
    N'CREATE PROCEDURE dbo.qrb_val_sc_emoji (@a integer) AS
BEGIN
    /* ' + REPLICATE(NCHAR(128512), 20) + N' */
    SET @a = ISNULL(@a, 5);
    SELECT /* qrb_val_sc_emoji_q */ c = COUNT_BIG(*) FROM dbo.vt AS t WHERE t.a = @a;
END;';
EXECUTE sys.sp_executesql @p;
GO
/* Variable names follow the server, which is case-sensitive: @A is not @a */
IF CONVERT(sysname, SERVERPROPERTY('Collation')) NOT LIKE N'%[_]CI%'
EXECUTE (N'CREATE PROCEDURE dbo.qrb_val_sc_casing (@a integer) AS
BEGIN
    DECLARE @A integer; SET @A = 1;
    SELECT /* qrb_val_sc_casing_q */ c = COUNT_BIG(*) FROM dbo.vt AS t WHERE t.a = @a;
END;');
GO
"""
VAL_SC_WORKLOAD = """\
DECLARE @n integer = 0;
WHILE @n < 20
BEGIN
    EXECUTE sys.sp_executesql N'SELECT c = COUNT_BIG(*) FROM dbo.vt AS t;';
    SET @n += 1;
END;
EXECUTE sys.sp_query_store_flush_db;
WAITFOR DELAY '00:00:02';
GO
EXECUTE dbo.qrb_val_sc_emoji @a = 5;
IF OBJECT_ID(N'dbo.qrb_val_sc_casing') IS NOT NULL
    EXECUTE dbo.qrb_val_sc_casing @a = 5;
EXECUTE sys.sp_query_store_flush_db;
GO
"""
VAL_MODULE_SQL = "".join(
    """CREATE PROCEDURE dbo.qrb_val_m_%s (@a integer) AS
BEGIN
    %s
    SELECT /* qrb_val_m_%s_q */ c = COUNT_BIG(*) FROM dbo.vt AS t WHERE t.a = @a%s;
END;
GO
""" % (name, body, name, " AND t.a > @x" if name in ("local", "named") else "")
    for name, body, _w in VAL_MODULES if name != "casing")
VAL_MODULE_SQL += (
    "IF CONVERT(sysname, SERVERPROPERTY('Collation')) NOT LIKE N'%[_]CI%'\n"
    "EXECUTE (N'CREATE PROCEDURE dbo.qrb_val_m_casing (@a integer) AS\n"
    "BEGIN\n"
    "    DECLARE @A integer; SET @A = 1;\n"
    "    SELECT /* qrb_val_m_casing_q */ c = COUNT_BIG(*) FROM dbo.vt AS t WHERE t.a = @a;\n"
    "END;');\n"
    "GO\n")
VAL_MODULE_CALLS = "".join(
    "IF OBJECT_ID(N'dbo.qrb_val_m_%s') IS NOT NULL EXECUTE dbo.qrb_val_m_%s @a = 5;\n" % (name, name) for name, _b, _w in VAL_MODULES)
VAL_SETUP = """\
SET NOCOUNT ON;
IF DB_ID(N'qrb_values_db') IS NOT NULL
BEGIN
    ALTER DATABASE qrb_values_db SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE qrb_values_db;
END;
CREATE DATABASE qrb_values_db COLLATE Latin1_General_100_CS_AS;
ALTER DATABASE qrb_values_db SET QUERY_STORE = ON
    (OPERATION_MODE = READ_WRITE, QUERY_CAPTURE_MODE = ALL);
GO
USE qrb_values_db;
CREATE TABLE dbo.vt (a integer NOT NULL);
INSERT dbo.vt (a) VALUES (1), (5), (5), (9);
GO
CREATE PROCEDURE dbo.qrb_val_changed (@a integer) AS
BEGIN
    SET @a = ISNULL(@a, 5);
    SELECT /* qrb_val_changed_q */ c = COUNT_BIG(*) FROM dbo.vt AS t WHERE t.a = @a;
END;
GO
CREATE PROCEDURE dbo.qrb_val_listed (@a integer) AS
BEGIN
    DECLARE @x integer;
    SELECT @x = 1,
        @a = 5;
    SELECT /* qrb_val_listed_q */ c = COUNT_BIG(*) FROM dbo.vt AS t WHERE t.a = @a;
END;
GO
CREATE PROCEDURE dbo.qrb_val_after (@a integer) AS
BEGIN
    SELECT /* qrb_val_after_q */ c = COUNT_BIG(*) FROM dbo.vt AS t WHERE t.a = @a;
    SET @a = 9;
END;
GO
CREATE PROCEDURE dbo.qrb_val_passed (@a integer) AS
BEGIN
    EXECUTE dbo.qrb_val_after @a = 1;
    SELECT /* qrb_val_passed_q */ c = COUNT_BIG(*) FROM dbo.vt AS t WHERE t.a = @a;
END;
GO
""" + VAL_MODULE_HELPERS + VAL_MODULE_SQL
# The first statements after Query Store starts are often lost
VAL_WORKLOAD = ("""\
SET NOCOUNT ON;
DECLARE @n integer = 0;
WHILE @n < 20
BEGIN
    EXECUTE sys.sp_executesql N'SELECT c = COUNT_BIG(*) FROM dbo.vt AS t;';
    SET @n += 1;
END;
EXECUTE sys.sp_query_store_flush_db;
WAITFOR DELAY '00:00:02';
GO
DECLARE @v nvarchar(100) = N'ab\\' + NCHAR(13) + NCHAR(10) + N'cd\\' + NCHAR(10) + N'e';
EXECUTE sys.sp_executesql
    N'SELECT /* qrb_val_bs */ r = N''QV='' + CONVERT(nvarchar(20), DATALENGTH(@v)) + N'':'' + CONVERT(nvarchar(20), CHECKSUM(@v)) FROM dbo.vt AS t WHERE t.a = 1;',
    N'@v nvarchar(100)', @v;
DECLARE @i varbinary(8) = 0x0102;
EXECUTE sys.sp_executesql
    N'SELECT /* qrb_val_image */ c = COUNT_BIG(*) FROM dbo.vt AS t WHERE @p IS NOT NULL;',
    N'@p image', 0x0102;
DECLARE @h hierarchyid = CONVERT(hierarchyid, REPLICATE('/1', 200) + '/');
EXECUTE sys.sp_executesql
    N'SELECT /* qrb_val_long */ c = COUNT_BIG(*) FROM dbo.vt AS t WHERE @p IS NOT NULL;',
    N'@p hierarchyid', @h;
DECLARE @long nvarchar(400) = REPLICATE(N'a', 400);
DECLARE @xml xml = N'<r>' + @long + N'</r>', @sv sql_variant = @long;
EXECUTE sys.sp_executesql
    N'SELECT /* qrb_val_cut_text */ c = COUNT_BIG(*) FROM dbo.vt AS t WHERE @p IS NOT NULL;',
    N'@p text', 'TEXT400';
EXECUTE sys.sp_executesql
    N'SELECT /* qrb_val_cut_ntext */ c = COUNT_BIG(*) FROM dbo.vt AS t WHERE @p IS NOT NULL;',
    N'@p ntext', N'TEXT400';
EXECUTE sys.sp_executesql
    N'SELECT /* qrb_val_cut_xml */ c = COUNT_BIG(*) FROM dbo.vt AS t WHERE @p IS NOT NULL;',
    N'@p xml', @xml;
EXECUTE sys.sp_executesql
    N'SELECT /* qrb_val_cut_variant */ c = COUNT_BIG(*) FROM dbo.vt AS t WHERE @p IS NOT NULL;',
    N'@p sql_variant', @sv;
EXECUTE sys.sp_executesql
    N'SELECT /* qrb_val_short */ c = COUNT_BIG(*) FROM dbo.vt AS t WHERE @p IS NOT NULL;',
    N'@p ntext', N'short';
EXECUTE sys.sp_executesql
    N'SELECT /* qrb_val_hint */ c = COUNT_BIG(*) FROM dbo.vt AS t WHERE t.a = @g OPTION(OPTIMIZE FOR (@g = 1));',
    N'@g integer', 5;
EXECUTE sys.sp_executesql
    N'SELECT /* qrb_val_unknown */ c = COUNT_BIG(*) FROM dbo.vt AS t WHERE t.a = @g OPTION(OPTIMIZE FOR (@g UNKNOWN));',
    N'@g integer', 5;
EXECUTE dbo.qrb_val_changed @a = NULL;
EXECUTE dbo.qrb_val_listed @a = 1;
EXECUTE dbo.qrb_val_after @a = 5;
EXECUTE dbo.qrb_val_passed @a = 5;
DECLARE @cr nvarchar(100) = N'ab\\' + NCHAR(13) + N'cd';
EXECUTE sys.sp_executesql
    N'SELECT /* qrb_val_cr */ r = N''QV='' + CONVERT(nvarchar(20), DATALENGTH(@v)) + N'':'' + CONVERT(nvarchar(20), CHECKSUM(@v)) FROM dbo.vt AS t WHERE t.a = 1;',
    N'@v nvarchar(100)', @cr;
DECLARE @vs sql_variant = N'Showplan: failed to convert';
EXECUTE sys.sp_executesql
    N'SELECT /* qrb_val_variant_text */ r = N''QV='' + CONVERT(nvarchar(100), @p) FROM dbo.vt AS t WHERE t.a = 1;',
    N'@p sql_variant', @vs;
EXECUTE sys.sp_executesql
    N'SELECT /* qrb_val_hint_other */ c = COUNT_BIG(*) FROM dbo.vt AS t WHERE t.a = @g AND t.a <> @h OPTION(OPTIMIZE FOR (@h = 1), MAXDOP 1);',
    N'@g integer, @h integer', 5, 9;
EXECUTE sys.sp_executesql
    N'SELECT /* qrb_val_hint_after */ c = COUNT_BIG(*) FROM dbo.vt AS t WHERE t.a = @g OPTION(OPTIMIZE FOR (@g UNKNOWN)) /* @g = 1 */;',
    N'@g integer', 5;
EXECUTE sys.sp_executesql
    N'SELECT /* qrb_val_hint_paren */ c = COUNT_BIG(*) FROM dbo.vt AS t WHERE t.a = @g AND @s IS NOT NULL OPTION(OPTIMIZE FOR (@s = N''ACME (East), 1'', @g = 1));',
    N'@g integer, @s nvarchar(50)', 5, N'x';
EXECUTE sys.sp_executesql
    N'SELECT /* qrb_val_hint_string */ c = COUNT_BIG(*) FROM dbo.vt AS t WHERE t.a = @g AND @s IS NOT NULL OPTION(OPTIMIZE FOR (@s = N''@g = 1''));',
    N'@g integer, @s nvarchar(50)', 5, N'x';
""" + VAL_MODULE_CALLS + """GO
""").replace("TEXT400", "a" * 400)
# json and vector: SQL Server 2025 and later
VAL_WORKLOAD_2025 = """\
DECLARE @j json = N'{"a":"' + REPLICATE(CONVERT(nvarchar(max), N'a'), 400) + N'"}';
EXECUTE sys.sp_executesql
    N'SELECT /* qrb_val_cut_json */ c = COUNT_BIG(*) FROM dbo.vt AS t WHERE @p IS NOT NULL;',
    N'@p json', @j;
DECLARE @s vector(3) = '[1,2,3]';
EXECUTE sys.sp_executesql
    N'SELECT /* qrb_val_vector */ r = N''QV='' + CONVERT(nvarchar(100), @p) FROM dbo.vt AS t WHERE t.a = 1;',
    N'@p vector(3)', @s;
DECLARE @b vector(100) = CONVERT(vector(100), N'[' + REPLICATE(CONVERT(nvarchar(max), N'1,'), 99) + N'1]');
EXECUTE sys.sp_executesql
    N'SELECT /* qrb_val_long_vector */ c = COUNT_BIG(*) FROM dbo.vt AS t WHERE @p IS NOT NULL;',
    N'@p vector(100)', @b;
GO
"""
VAL_TEARDOWN = """\
IF DB_ID(N'qrb_values_db') IS NOT NULL
BEGIN
    ALTER DATABASE qrb_values_db SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE qrb_values_db;
END;
IF DB_ID(N'qrb_values_sc_db') IS NOT NULL
BEGIN
    ALTER DATABASE qrb_values_sc_db SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE qrb_values_sc_db;
END;
"""

VAL_CUT = "so it was probably cut off"
VAL_ABSENT = "The plan does not hold the value of @p"
VAL_HINT = "is the one in the OPTIMIZE FOR hint"
VAL_CHANGED = "The procedure assigns a value to @a"
# (marker, needs 2025, warnings it must have, script runs, label)
VAL_CASES = [
    ("qrb_val_bs", False, [], True, "a backslash before a line break is kept"),
    ("qrb_val_image", False, [VAL_ABSENT], False, "an image value is ?"),
    ("qrb_val_long", False, [VAL_ABSENT, "too long for the plan"], False,
     "a value too long to convert is ?"),
    ("qrb_val_cut_text", False, [VAL_CUT], True, "a cut text value warns"),
    ("qrb_val_cut_ntext", False, [VAL_CUT], True, "a cut ntext value warns"),
    ("qrb_val_cut_xml", False, [VAL_CUT], None, "a cut xml value warns"),
    ("qrb_val_cut_variant", False, [VAL_CUT], True, "a cut sql_variant value warns"),
    ("qrb_val_short", False, [], True, "a short value has no warning"),
    ("qrb_val_hint", False, [VAL_HINT, "value of @g in the repro"], True, "OPTIMIZE FOR with a value warns"),
    ("qrb_val_unknown", False, [], False, "OPTIMIZE FOR UNKNOWN has no hint warning"),
    ("qrb_val_changed_q", False, [VAL_CHANGED], True, "SET @a before the statement warns"),
    ("qrb_val_listed_q", False, [VAL_CHANGED], True, "a later name of a SELECT list warns"),
    ("qrb_val_after_q", False, [], True, "an assignment after the statement has no warning"),
    ("qrb_val_passed_q", False, [], True, "@a = in EXECUTE is not an assignment"),
    ("qrb_val_cr", False, [], True, "a backslash before a lone CR is kept"),
    ("qrb_val_variant_text", False, [], True, "a sql_variant with that text is kept"),
    ("qrb_val_hint_other", False, [VAL_HINT], True, "a hint for @h does not warn for @g"),
    ("qrb_val_hint_paren", False, [VAL_HINT, "value of @g in the repro"], True,
     "a parenthesis in a value of the hint does not end it"),
    ("qrb_val_hint_string", False, [VAL_HINT], True, "a name inside a value of the hint does not warn"),
    ("qrb_val_hint_after", False, [], False, "@g = after the hint does not warn"),
] + [
    ("qrb_val_m_%s_q" % name, False,
     [VAL_CHANGED] if warns else [], None, "module %s: warning %s" % (name, warns))
    for name, _body, warns in VAL_MODULES
] + [
    ("qrb_val_sc_emoji_q", False, [VAL_CHANGED], True, "an emoji before SET @a still warns"),
    ("qrb_val_sc_casing_q", False, [], True, "@A is not @a on a case-sensitive server"),
    ("qrb_val_cut_json", True, [VAL_CUT], None, "a cut json value warns"),
    ("qrb_val_vector", True, [], True, "a vector value is quoted"),
    ("qrb_val_long_vector", True, [VAL_ABSENT, "vector value was cut off"], False,
     "a cut vector value is ?"),
]


def run_value_cases(server, password, only=None, verbose=False):
    """Returns (results, setup error or None)."""
    cases = [c for c in VAL_CASES if not only or only in "values:" + c[0]]
    if not cases:
        return [], None
    results = []
    try:
        errs = find_sql_errors(_run_inline(server, password, VAL_SETUP, "val_setup"))
        errs += find_sql_errors(_run_inline(server, password, VAL_SC_SETUP, "val_sc_setup"))
        # The collation of the current database counts, so a copy goes in there too
        with open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..",
                               "sp_QueryReproBuilder.sql"), encoding="utf-8-sig") as f:
            errs += find_sql_errors(_run_inline(
                server, password, "USE qrb_values_sc_db;\nGO\n" + f.read(), "val_sc_install"))
        ver = _run_pipe(server, password, "SELECT 'VER=' + CONVERT(varchar(10), "
                        "SERVERPROPERTY('ProductMajorVersion'));", "val_ver")
        m = re.search(r"VER=(\d+)", ver)
        new = bool(m) and int(m.group(1)) >= 17
        sensitive = "CI=0" in _run_pipe(
            server, password, "SELECT 'CI=' + CONVERT(varchar(10), PATINDEX(N'%[_]CI%', "
            "CONVERT(sysname, SERVERPROPERTY('Collation'))));", "val_coll")
        work = "USE qrb_values_db;\nGO\n" + VAL_WORKLOAD
        if new:
            work += VAL_WORKLOAD_2025
        work += "EXECUTE sys.sp_query_store_flush_db;\nGO\n"
        work += "USE qrb_values_sc_db;\nGO\n" + VAL_SC_WORKLOAD
        truth = _run_pipe(server, password, work, "val_work")
        errs += find_sql_errors(truth)
        want = re.findall(r"QV=[^\r\n]*", truth)
        if errs or not want:
            return [], "could not build the values fixture: errors=%s" % errs[:2]

        for marker, needs_2025, warnings, runs, label in cases:
            name = "values:" + marker
            if needs_2025 and not new:
                print("SKIP  %s (SQL Server 2025 or later)" % name)
                continue
            if "casing" in marker and not sensitive:
                print("SKIP  %s (case-sensitive server only)" % name)
                continue
            db = "qrb_values_sc_db" if marker.startswith("qrb_val_sc_") else "qrb_values_db"
            out = _run_pipe(server, password,
                            "SET NOCOUNT ON;\nUSE %s;\nEXECUTE dbo.sp_QueryReproBuilder "
                            "@database_name = N'%s', "
                            "@query_text_search = N'%s */';" % (db if db == "qrb_values_sc_db" else "master", db, marker),
                            "val_run")
            repros = [r for r in re.findall(r"<\?_(.*?)\?>", out, re.DOTALL) if marker in r]
            ok = bool(repros) and not find_sql_errors(out)
            detail = "errors=%s repros=%d" % (find_sql_errors(out)[:2], len(repros))
            for text in (VAL_CUT, VAL_ABSENT, VAL_HINT, VAL_CHANGED,
                         "assigns a value to @x", "value of @g in the repro"):
                if (text in out) != (text in warnings):
                    ok = False
                    detail += " warning '%s': %s" % (text, text in out)
            for text in warnings:
                if text not in out:
                    ok = False
                    detail += " missing '%s'" % text
            if ok and runs is not None:
                ex = execute(server, password, repros[0].strip("\r\n").lstrip())
                if (ex["exec_result"] == "PASS") != runs:
                    ok = False
                    detail += " exec=%s" % ex["exec_result"]
                if runs and "QV=" in ex["raw"]:
                    got = re.findall(r"QV=[^\r\n]*", ex["raw"])
                    if not set(got) <= set(want):
                        ok = False
                        detail += " got %s wanted %s" % (got, want)
                elif runs and marker in ("qrb_val_bs", "qrb_val_cr", "qrb_val_variant_text",
                                             "qrb_val_vector"):
                    ok = False
                    detail += " no value back"
            results.append((name, ok, label, detail))
            if ok:
                print("PASS  %s" % name)
            else:
                print("FAIL  %s\n        - %s :: %s" % (name, label, detail))
    finally:
        _run_inline(server, password, VAL_TEARDOWN, "val_teardown")
    return results, None


def run_lastvalue_cases(server, password, only=None, verbose=False):
    """Returns (results, setup error or None)."""
    names = ["lastvalues:aborted_then_regular", "enddate:window_from_end",
             "enddate:range_limits"]
    if only and not any(only in n for n in names):
        return [], None
    out = _run_inline(server, password, LV_SETUP, "lv_setup")
    errs = find_sql_errors(out)
    m = re.search(r"LV_WARM:(\d+)", out)
    if errs or not m or int(m.group(1)) == 0:
        _run_inline(server, password, LV_TEARDOWN, "lv_teardown")
        return [], ("could not build the last values fixture: errors=%s warmup=%s"
                    % (errs[:2], m.group(1) if m else "absent"))
    try:
        # The aborted run waits about 3 seconds before the client gives up.
        # The regular run, after it, waits about 1 second for a second holder.
        run_errs = lv_blocked(server, password, hold=5, timeout=3)
        run_errs += lv_blocked(server, password, hold=1, timeout=30)
        truth = _run_pipe(server, password, LV_RUNS, "lv_runs")
        runs = re.findall(r"LV\|run\|(\w+)\|([\d\- :.]+)\|(\d+)", truth)
        by_type = {t: int(d) for t, _w, d in runs}
        if (run_errs or "Aborted" not in by_type or "Regular" not in by_type
                or by_type["Aborted"] - by_type["Regular"] < 500000):
            return [], ("lv_q did not give an aborted run longer than a regular run: "
                        "errors=%s runs=%s" % (run_errs[:2], runs))
        latest = max(runs, key=lambda r: r[1])
        expected_ms = int(latest[2]) / 1000.0

        results = []

        def finish(name, checks):
            for (ok, label, detail) in checks:
                results.append((name, ok, label, detail))
            if any(not ok for (ok, _l, _d) in checks):
                print("FAIL  %s" % name)
                for (ok, label, detail) in checks:
                    if not ok:
                        print("        - %s :: %s" % (label, detail))
            else:
                print("PASS  %s" % name)

        if not only or only in names[0]:
            out = _run_pipe(server, password, LV_RUN.format(
                end="DATEADD(DAY, 1, CONVERT(datetimeoffset(7), SYSDATETIME()))"), "lv_run")
            row = LV_ROW.search(out)
            got = _float(row.group(11)) if row else None
            finish(names[0], [
                (not find_sql_errors(out), "no severe SQL error",
                 str(find_sql_errors(out)[:2])),
                (latest[0] == "Regular", "the regular run is the latest run",
                 "runs=%s" % runs),
                (got is not None and abs(got - expected_ms) < 0.01,
                 "last_duration_ms is the latest run's, not the aborted run's",
                 "got %s expected %s (runs %s)" % (got, expected_ms, runs)),
            ])

        if not only or only in names[1]:
            # Tomorrow as the end date: the seven days before it include now.
            inside = LV_ROW.search(_run_pipe(server, password, LV_RUN.format(
                end="DATEADD(DAY, 1, CONVERT(datetimeoffset(7), SYSDATETIME()))"),
                "lv_end_inside"))
            # 30 days ahead: the seven days before it end well after now, so
            # the plan is outside. With the old default start the window ran
            # from a week ago to that date and the plan was in it.
            far_out = _run_pipe(server, password, LV_RUN.format(
                end="DATEADD(DAY, 30, CONVERT(datetimeoffset(7), SYSDATETIME()))"),
                "lv_end_far")
            finish(names[1], [
                (inside is not None,
                 "an @end_date of tomorrow covers the plan that ran just now",
                 "no result row"),
                (not find_sql_errors(far_out) and LV_ROW.search(far_out) is None,
                 "an @end_date 30 days ahead covers only the seven days before it",
                 "plan found: %s" % (far_out[-200:].replace("\n", " "),)),
            ])

        if not only or only in names[2]:
            checks = []
            for dates, inside_window in LV_LIMITS:
                out = _run_pipe(server, password, LV_LIMIT_RUN.format(dates=dates),
                                "lv_limit")
                errs = find_sql_errors(out)
                checks.append((
                    not errs and (LV_ROW.search(out) is not None) == inside_window,
                    "%s runs and %s the plan" % (
                        dates, "finds" if inside_window else "does not find"),
                    str(errs[:2] or out[-200:].replace("\n", " "))))
            finish(names[2], checks)
        return results, None
    finally:
        _run_inline(server, password, LV_TEARDOWN, "lv_teardown")


# ------------------------------------------------------------------ main

# Index maintenance (issue 1048): online index plans, and the statistics part
# of an index build, whose text starts with a parameter list. SQL Server only
# issues that statement itself, so a query with the same start and a
# ")CREATE INDEX" further on stands in for it.
MX_DB = "qrb_mx_db"
MX_SETUP = """\
SET NOCOUNT ON;
IF DB_ID(N'qrb_mx_db') IS NOT NULL
BEGIN
    ALTER DATABASE qrb_mx_db SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE qrb_mx_db;
END;
CREATE DATABASE qrb_mx_db;
ALTER DATABASE qrb_mx_db SET QUERY_STORE = ON
    (OPERATION_MODE = READ_WRITE, QUERY_CAPTURE_MODE = ALL);
GO
USE qrb_mx_db;
DECLARE @tries integer = 0;
WHILE @tries < 30
AND   NOT EXISTS (SELECT 1/0 FROM sys.database_query_store_options AS o WHERE o.actual_state_desc = N'READ_WRITE')
BEGIN
    WAITFOR DELAY '00:00:01';
    SET @tries += 1;
END;
CREATE TABLE dbo.qrb_mx_t (a integer NOT NULL, b integer NOT NULL);
INSERT dbo.qrb_mx_t (a, b)
SELECT TOP (20000) ROW_NUMBER() OVER (ORDER BY (SELECT NULL)), 1
FROM sys.all_columns AS ac1 CROSS JOIN sys.all_columns AS ac2;
GO
"""
# Repeated until Query Store has all three plans: the first compiles can be lost
MX_WORKLOAD = """\
SET NOCOUNT ON;
DECLARE @tries integer = 0, @c bigint;
WHILE @tries < 20
BEGIN
    ALTER DATABASE SCOPED CONFIGURATION CLEAR PROCEDURE_CACHE;
    DROP INDEX IF EXISTS qrb_mx_online ON dbo.qrb_mx_t;
    DROP INDEX IF EXISTS qrb_mx_sample ON dbo.qrb_mx_t;
    CREATE INDEX qrb_mx_online ON dbo.qrb_mx_t (a) WITH (ONLINE = ON);
    EXECUTE sys.sp_executesql N'SELECT /* )CREATE INDEX qrb_mx_sample */ @n = COUNT_BIG(*) FROM dbo.qrb_mx_t AS t WHERE @samplePercent > 0;',
        N'@samplePercent float, @n bigint OUTPUT', 1, @c OUTPUT;
    SELECT /* qrb_mx_query */ @c = COUNT_BIG(*) FROM dbo.qrb_mx_t AS t WHERE t.b = 1;
    EXECUTE sys.sp_query_store_flush_db;

    IF
    (
        SELECT COUNT_BIG(DISTINCT qsq.query_text_id)
        FROM sys.query_store_query_text AS qsqt
        JOIN sys.query_store_query AS qsq ON qsq.query_text_id = qsqt.query_text_id
        JOIN sys.query_store_plan AS qsp ON qsp.query_id = qsq.query_id
        JOIN sys.query_store_runtime_stats AS qsrs ON qsrs.plan_id = qsp.plan_id
        WHERE qsqt.query_sql_text LIKE N'%qrb[_]mx[_]%'
        AND   qsqt.query_sql_text NOT LIKE N'%query_store%'
        AND   qsqt.query_sql_text NOT LIKE N'DROP%'
    ) >= 3
    BEGIN
        BREAK;
    END;

    WAITFOR DELAY '00:00:01';
    SET @tries += 1;
END;
SELECT
    'MX|' + CONVERT(varchar(20), qsp.plan_id) +
    '|' + CONVERT(varchar(1), qsp.is_online_index_plan) +
    '|' + CONVERT(varchar(20), qsq.query_hash, 1) +
    '|' + CASE WHEN qsqt.query_sql_text LIKE N'%qrb[_]mx[_]online%' THEN 'online'
               WHEN qsqt.query_sql_text LIKE N'(@samplePercent %' THEN 'sample' END
FROM sys.query_store_query_text AS qsqt
JOIN sys.query_store_query AS qsq ON qsq.query_text_id = qsqt.query_text_id
JOIN sys.query_store_plan AS qsp ON qsp.query_id = qsq.query_id
WHERE qsqt.query_sql_text LIKE N'%CREATE INDEX qrb[_]mx[_]%'
AND   qsqt.query_sql_text NOT LIKE N'%query_store%';
"""
MX_RUN = """\
SET NOCOUNT ON;
EXECUTE dbo.sp_QueryReproBuilder
    @database_name = N'qrb_mx_db',
    @top = 100{extra};
"""
MX_TEARDOWN = """\
IF DB_ID(N'qrb_mx_db') IS NOT NULL
BEGIN
    ALTER DATABASE qrb_mx_db SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE qrb_mx_db;
END;
"""


# ------------------------------------------------------- the row of an XML plan

XR_DB = "qrb_xmlrow_db"

XR_SETUP = """\
SET NOCOUNT ON;
IF DB_ID(N'qrb_xmlrow_db') IS NULL CREATE DATABASE qrb_xmlrow_db;
IF DB_ID(N'qrb_xmlrow_other') IS NULL CREATE DATABASE qrb_xmlrow_other;
IF DB_ID(N'qrb_xmlrow_offline') IS NULL CREATE DATABASE qrb_xmlrow_offline;
ALTER DATABASE qrb_xmlrow_offline SET OFFLINE WITH ROLLBACK IMMEDIATE;
GO
USE qrb_xmlrow_other;
DROP TABLE IF EXISTS dbo.t;
CREATE TABLE dbo.t (v integer NOT NULL, s varchar(10) NOT NULL);
INSERT dbo.t (v, s) VALUES (5, 'other5');
GO
USE qrb_xmlrow_db;
DROP SYNONYM IF EXISTS dbo.qrb_xmlrow_syn;
CREATE SYNONYM dbo.qrb_xmlrow_syn FOR qrb_xmlrow_other.dbo.t;
DROP TABLE IF EXISTS dbo.qrb_xmlrow_t;
CREATE TABLE dbo.qrb_xmlrow_t (v integer NOT NULL, s varchar(10) NOT NULL);
INSERT dbo.qrb_xmlrow_t (v, s) VALUES (5, 'row5');
"""

XR_TEARDOWN = """\
SET NOCOUNT ON;
DECLARE @d sysname, @s nvarchar(max);
/*A database dropped while offline leaves its files*/
IF DATABASEPROPERTYEX(N'qrb_xmlrow_offline', 'Status') = 'OFFLINE' ALTER DATABASE qrb_xmlrow_offline SET ONLINE;
DECLARE d CURSOR LOCAL STATIC FOR
    SELECT name FROM sys.databases WHERE name IN (N'qrb_xmlrow_db', N'qrb_xmlrow_other', N'qrb_xmlrow_offline');
OPEN d;
FETCH NEXT FROM d INTO @d;
WHILE @@FETCH_STATUS = 0
BEGIN
    SET @s = N'ALTER DATABASE ' + QUOTENAME(@d) + N' SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE ' + QUOTENAME(@d) + N';';
    EXECUTE (@s);
    FETCH NEXT FROM d INTO @d;
END;
"""

XR_RUN = """\
SET NOCOUNT ON;
USE {use};
GO
DECLARE @plan xml = CONVERT(xml, N'{plan}');
EXECUTE dbo.sp_QueryReproBuilder @query_plan_xml = @plan{extra};
"""

XR_TEXT = "SELECT s FROM dbo.qrb_xmlrow_t WHERE v = 5"


def xr_plan(databases=(), text=XR_TEXT, actual=False, constant=None, more=""):
    """One statement (plus `more`), with the objects and runtime numbers asked for."""
    objects = "".join('<Object Database="[%s]" Table="[t]"/>' % d for d in databases)
    const = ""
    if constant:
        const = '<ScalarOperator><Const ConstValue="%s"/></ScalarOperator>' % constant
    plan_attr = plan_info = rows = ""
    if actual:
        plan_attr = ' DegreeOfParallelism="8"'
        plan_info = ('<MemoryGrantInfo MaxUsedMemory="3584"/>'
                     '<QueryTimeStats CpuTime="227" ElapsedTime="44"/>')
        rows = ('<RunTimeInformation><RunTimeCountersPerThread Thread="1" ActualRows="3"/>'
                '<RunTimeCountersPerThread Thread="2" ActualRows="4"/></RunTimeInformation>')
    return ('<ShowPlanXML xmlns="%s"><BatchSequence><Batch><Statements>'
            '<StmtSimple StatementText="%s"><QueryPlan%s>%s'
            '<RelOp NodeId="0" PhysicalOp="Table Scan">%s<TableScan>%s%s</TableScan></RelOp>'
            '</QueryPlan></StmtSimple>%s</Statements></Batch></BatchSequence></ShowPlanXML>'
            % (NS, xesc(text), plan_attr, plan_info, rows, objects, const, more))


def run_xmlrow_cases(server, password, only=None, verbose=False):
    """Returns (results, setup error or None)."""
    name = "xmlrow:row_of_a_plan_given_as_xml"
    if only and only not in name:
        return [], None
    results = []

    def check(ok, label, detail=""):
        results.append((name, ok, label, detail))

    def run(plan, extra="", use="master"):
        out = _run_pipe(server, password,
                        XR_RUN.format(plan=plan.replace("'", "''"), extra=extra, use=use), "xr_run")
        start = out.find("results|")
        f = out[start:].split("|") if start >= 0 else []
        row = {}
        if len(f) > 40:
            row = {"database_name": f[1], "script": f[2], "constants": f[4], "clickable": f[10],
                   "numbers": [f[i].strip() for i in (12, 13, 14, 16, 18, 23, 28, 31, 40)]}
        return row, out

    try:
        errs = find_sql_errors(_run_inline(server, password, XR_SETUP, "xr_setup"))
        if errs:
            return [], "could not build the xmlrow fixture: %s" % errs[:2]

        warned = "@database_name was not given"
        missing = "does not exist on this server"

        row, out = run(xr_plan((XR_DB, "tempdb", "mssqlsystemresource")))
        script = row.get("script", "")
        check("USE [%s];" % XR_DB in script and row.get("database_name") == XR_DB
              and warned not in script,
              "the database comes from the plan",
              "database_name=%s out=%s" % (row.get("database_name"), out[:300]))
        repro = script[script.find("<?_") + 3:script.rfind("?>")]
        ran = execute(server, password, repro)
        check(ran["exec_result"] == "PASS" and "row5" in ran["raw"],
              "the script finds its table from another database", ran["raw"][:300])
        check(XR_TEXT in row.get("clickable", ""), "query_sql_text_clickable shows the statement",
              "clickable=%s" % row.get("clickable"))

        for label, dbs, reason in (
            ("no database", ("tempdb",), "names no user database"),
            ("two databases", (XR_DB, "qrb_xmlrow_other"), "names more than one database"),
            ("a database that is not here", ("qrb_xmlrow_nope",), "is not on this server"),
            ("a database that is offline", ("qrb_xmlrow_offline",), "used here"),
        ):
            row, out = run(xr_plan(dbs))
            script = row.get("script", "")
            check(warned in script and reason in script and "USE [" not in script,
                  "%s in the plan is warned about" % label, out[:600])

        row, out = run(xr_plan((XR_DB,)), ", @database_name = N'qrb_xmlrow_nope'")
        script = row.get("script", "")
        check(missing in script and "USE [qrb_xmlrow_nope];" in script
              and row.get("database_name") == "qrb_xmlrow_nope",
              "a given database that does not exist is warned about", out[:600])

        row, out = run(xr_plan(("qrb_xmlrow_other",)), ", @database_name = N'%s'" % XR_DB)
        script = row.get("script", "")
        check("USE [%s];" % XR_DB in script and warned not in script and missing not in script,
              "a given database wins, without a warning", out[:600])

        other = "qrb_xmlrow_other"
        note = "The plan is from database %s and the current database is %s. The script uses %s"
        for label, text, use, chosen, expect_row in (
            ("a synonym keeps the current database",
             "SELECT s FROM dbo.qrb_xmlrow_syn WHERE v = 5", XR_DB, XR_DB, "other5"),
            ("a named table takes the database of the plan",
             "SELECT s FROM dbo.T WHERE v = 5", XR_DB, other, None),
            ("a bracketed table takes the database of the plan",
             "SELECT s FROM dbo.[t] WHERE v = 5", XR_DB, other, "other5"),
            ("a system database takes the database of the plan",
             "SELECT s FROM dbo.qrb_xmlrow_syn WHERE v = 5", "master", other, None),
        ):
            row, out = run(xr_plan((other,), text=text), use=use)
            script = row.get("script", "")
            check("USE [%s];" % chosen in script and note % (other, use, chosen) in script,
                  label, out[:600])
            if expect_row:
                repro = script[script.find("<?_") + 3:script.rfind("?>")]
                ran = execute(server, password, repro)
                check(ran["exec_result"] == "PASS" and expect_row in ran["raw"],
                      "%s: the script runs" % label, ran["raw"][:300])

        row, out = run(xr_plan((other,)), use=other)
        check("USE [%s];" % other in row.get("script", "") and "The plan is from database" not in out,
              "no warning in the database of the plan", out[:600])

        second = ('<StmtSimple StatementText="SELECT 2"><QueryPlan><RelOp NodeId="0" '
                  'PhysicalOp="Table Scan"><TableScan><ScalarOperator><Const ConstValue="(4321)"/>'
                  '</ScalarOperator></TableScan></RelOp></QueryPlan></StmtSimple>')
        row, out = run(xr_plan((XR_DB,), text=XR_TEXT + " OPTION (RECOMPILE)",
                               constant="(5)", more=second))
        check(row.get("constants") == "5", "embedded_constants are of the scripted statement",
              "constants=%s" % row.get("constants"))

        row, out = run(xr_plan((XR_DB,)))
        check(row.get("numbers") == ["NULL"] * 9, "an estimated plan has no numbers",
              "numbers=%s" % row.get("numbers"))

        row, out = run(xr_plan((XR_DB,), actual=True))
        got = row.get("numbers") or [""] * 9
        check(got[:4] == ["Regular", "NULL", "NULL", "1"]
              and [_float(x) for x in got[4:]] == [44.0, 227.0, 8.0, 3.5, 7.0],
              "an actual plan shows its own numbers", "numbers=%s" % got)

        for extra in (", @procedure_name = N'qrb_nope'",
                      ", @procedure_name = N'qrb_xmlrow_nope.dbo.p'",
                      ", @top = 0"):
            row, out = run(xr_plan((XR_DB,)), extra)
            check(XR_TEXT in row.get("script", "") and "USE [%s];" % XR_DB in row.get("script", ""),
                  "%s is ignored" % extra.strip(", "), out[:400])
    finally:
        _run_inline(server, password, XR_TEARDOWN, "xr_teardown")

    failed = [r for r in results if not r[1]]
    if failed:
        print("FAIL  %s" % name)
        for _n, _ok, label, detail in failed:
            print("        - %s :: %s" % (label, detail))
    else:
        print("PASS  %s" % name)
        if verbose:
            for _n, _ok, label, _d in results:
                print("        - %s" % label)
    return results, None


def run_maintenance_cases(server, password, only=None, verbose=False):
    """Returns (results, setup error or None)."""
    name = "maintenance:online_and_sampled_index_plans"
    if only and only not in name:
        return [], None
    results = []

    def check(ok, label, detail=""):
        results.append((name, ok, label, detail))

    try:
        errs = find_sql_errors(_run_inline(server, password, MX_SETUP, "mx_setup"))
        truth = _run_pipe(server, password, "USE qrb_mx_db;\nGO\n" + MX_WORKLOAD, "mx_workload")
        errs += find_sql_errors(truth)
        plans = {m[3]: m for m in re.findall(r"MX\|(\d+)\|([01])\|(0x[0-9A-F]+)\|(online|sample)", truth)}
        if errs or set(plans) != {"online", "sample"} or plans["online"][1] != "1":
            return [], ("could not build the maintenance fixture: errors=%s plans=%s"
                        % (errs[:2], plans))

        def run(extra, tag):
            out = _run_pipe(server, password, MX_RUN.format(extra=extra), tag)
            return out, find_sql_errors(out)

        def has(out, index):
            return "CREATE INDEX " + index in out

        out, errs = run("", "mx_default")
        check(not errs and "qrb_mx_query" in out and not has(out, "qrb_mx_online")
              and not has(out, "qrb_mx_sample"),
              "a default run leaves out online index plans and index build statistics",
              "errors=%s query=%s online=%s sample=%s" % (
                  errs[:2], "qrb_mx_query" in out, has(out, "qrb_mx_online"),
                  has(out, "qrb_mx_sample")))

        out, errs = run(", @include_maintenance = 1", "mx_maintenance")
        check(not errs and has(out, "qrb_mx_online") and has(out, "qrb_mx_sample"),
              "@include_maintenance = 1 shows both",
              "errors=%s online=%s sample=%s" % (
                  errs[:2], has(out, "qrb_mx_online"), has(out, "qrb_mx_sample")))

        for label, extra, tag in (
            ("@include_plan_ids", ", @include_plan_ids = '%s'" % plans["online"][0], "mx_plan"),
            ("@include_query_hashes", ", @include_query_hashes = '%s'" % plans["online"][2], "mx_hash"),
        ):
            out, errs = run(extra, tag)
            check(not errs and has(out, "qrb_mx_online"),
                  "%s returns an online index plan" % label, "errors=%s" % errs[:2])
    finally:
        _run_inline(server, password, MX_TEARDOWN, "mx_teardown")

    failed = [r for r in results if not r[1]]
    if failed:
        print("FAIL  %s" % name)
        for _n, _ok, label, detail in failed:
            print("        - %s :: %s" % (label, detail))
    else:
        print("PASS  %s" % name)
        if verbose:
            for _n, _ok, label, _d in results:
                print("        - %s" % label)
    return results, None


WIN_SETUP = """\
IF DB_ID(N'qrb_window_db') IS NOT NULL
BEGIN
    ALTER DATABASE qrb_window_db SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE qrb_window_db;
END;
CREATE DATABASE qrb_window_db;
ALTER DATABASE qrb_window_db SET RECOVERY SIMPLE;
ALTER DATABASE qrb_window_db SET READ_COMMITTED_SNAPSHOT OFF;
/* A one day interval, so both runs of the workload land in the same one */
ALTER DATABASE qrb_window_db SET QUERY_STORE = ON
    (OPERATION_MODE = READ_WRITE, QUERY_CAPTURE_MODE = ALL, INTERVAL_LENGTH_MINUTES = 1440);
GO
USE qrb_window_db;
GO
CREATE TABLE dbo.w_t (id integer NOT NULL PRIMARY KEY, c integer NOT NULL);
INSERT dbo.w_t (id, c)
SELECT TOP (2000) ROW_NUMBER() OVER (ORDER BY 1/0), 1
FROM sys.all_columns AS a CROSS JOIN sys.all_columns AS b;
GO
SELECT c = COUNT_BIG(*) FROM sys.objects AS o;
SELECT c = COUNT_BIG(*) FROM sys.columns AS c;
SELECT c = COUNT_BIG(*) FROM sys.schemas AS s;
GO
"""

# The first run waits on the holder's lock; SPLIT is a time between the runs.
WIN_WORKLOAD = """\
SET NOCOUNT ON;
USE qrb_window_db;
GO
DECLARE @i integer = 0;
WHILE @i < 200 AND NOT EXISTS
(
    SELECT 1/0 FROM sys.dm_tran_locks AS l
    WHERE l.resource_database_id = DB_ID() AND l.request_mode = N'X' AND l.resource_type = N'KEY'
)
BEGIN
    WAITFOR DELAY '00:00:00.100';
    SELECT @i += 1;
END;
GO
SELECT COUNT_BIG(*) FROM dbo.w_t AS qrb_win_busy WHERE qrb_win_busy.c > 0;
GO
WAITFOR DELAY '00:00:01';
SELECT 'SPLIT|' + CONVERT(varchar(27), SYSDATETIME(), 121);
WAITFOR DELAY '00:00:01';
GO
SELECT COUNT_BIG(*) FROM dbo.w_t AS qrb_win_busy WHERE qrb_win_busy.c > 0;
GO
EXECUTE sys.sp_query_store_flush_db;
"""

WIN_HOLDER = ("SET NOCOUNT ON; BEGIN TRANSACTION; UPDATE dbo.w_t SET c = c + 1 WHERE id = 1; "
              "WAITFOR DELAY '00:00:04'; ROLLBACK;")

# Logical reads and writes (MB) and physical reads (MB) of the busy plan
WIN_TRUTH = """\
SET NOCOUNT ON;
SELECT
    'IO',
    SUM(r.avg_logical_io_reads * r.count_executions) / SUM(r.count_executions) * 8. / 1024.,
    MIN(r.min_logical_io_reads) * 8. / 1024.,
    MAX(r.max_logical_io_reads) * 8. / 1024.,
    SUM(r.avg_logical_io_reads * r.count_executions) * 8. / 1024.,
    SUM(r.avg_logical_io_writes * r.count_executions) / SUM(r.count_executions) * 8. / 1024.,
    MIN(r.min_logical_io_writes) * 8. / 1024.,
    MAX(r.max_logical_io_writes) * 8. / 1024.,
    SUM(r.avg_logical_io_writes * r.count_executions) * 8. / 1024.,
    SUM(r.avg_physical_io_reads * r.count_executions) / SUM(r.count_executions) * 8. / 1024.,
    MIN(r.min_physical_io_reads) * 8. / 1024.,
    MAX(r.max_physical_io_reads) * 8. / 1024.,
    SUM(r.avg_physical_io_reads * r.count_executions) * 8. / 1024.
FROM qrb_window_db.sys.query_store_runtime_stats AS r
JOIN qrb_window_db.sys.query_store_plan AS p ON p.plan_id = r.plan_id
JOIN qrb_window_db.sys.query_store_query AS q ON q.query_id = p.query_id
JOIN qrb_window_db.sys.query_store_query_text AS t ON t.query_text_id = q.query_text_id
WHERE t.query_sql_text LIKE N'%qrb[_]win[_]busy%';
"""

# Texts of the procedure without its mark. A monitoring tool on the server can
# put its own Query Store queries in any database; those name it as an alias.
# SQL Server's telemetry reads the Query Store options of each database too.
WIN_UNMARKED = """\
SET NOCOUNT ON;
SELECT 'UNMARKED', COUNT_BIG(*), MIN(LEFT(t.query_sql_text, 200))
FROM qrb_window_db.sys.query_store_query_text AS t
WHERE t.query_sql_text LIKE N'%query[_]store[_]%'
AND   t.query_sql_text NOT LIKE N'%sp[_]QueryReproBuilder own statement%'
AND   t.query_sql_text NOT LIKE N'%PerformanceMonitor%'
AND   t.query_sql_text NOT LIKE N'%AS QueryStoreDesiredState%';
"""

# Query Store can miss what runs right after it is cleared: wait for one statement
WIN_WARM = """\
GO
DECLARE @i integer = 0;
WHILE @i < 60
AND   NOT EXISTS
(
    SELECT 1/0 FROM sys.query_store_query_text AS t
    JOIN sys.query_store_query AS q ON q.query_text_id = t.query_text_id
    JOIN sys.query_store_plan AS p ON p.query_id = q.query_id
    JOIN sys.query_store_runtime_stats AS r ON r.plan_id = p.plan_id
    WHERE t.query_sql_text LIKE N'%AS qrb[_]win[_]warm%'
)
BEGIN
    EXECUTE sys.sp_executesql N'SELECT c = COUNT_BIG(*) FROM dbo.w_t AS qrb_win_warm OPTION(RECOMPILE);';
    EXECUTE sys.sp_query_store_flush_db;
    WAITFOR DELAY '00:00:00.500';
    SELECT @i += 1;
END;
GO
"""

WIN_BUSY_AGAIN = """\
SELECT COUNT_BIG(*) FROM dbo.w_t AS qrb_win_busy WHERE qrb_win_busy.c > 0;
GO
EXECUTE sys.sp_query_store_flush_db;
"""

WIN_IDS = """\
SET NOCOUNT ON;
SELECT TOP (1) 'IDS', p.plan_id, p.query_id
FROM qrb_window_db.sys.query_store_plan AS p
JOIN qrb_window_db.sys.query_store_query AS q ON q.query_id = p.query_id
JOIN qrb_window_db.sys.query_store_query_text AS t ON t.query_text_id = q.query_text_id
WHERE t.query_sql_text LIKE N'%qrb[_]win[_]busy%'
AND   t.query_sql_text NOT LIKE N'%query[_]store%';
"""

WIN_STUB = """\
USE qrb_window_db;
GO
CREATE PROCEDURE dbo.sp_QueryReproBuilder AS SELECT c = COUNT_BIG(*) FROM dbo.w_t AS qrb_win_stub;
GO
EXECUTE dbo.sp_QueryReproBuilder;
EXECUTE sys.sp_query_store_flush_db;
"""

WIN_TEARDOWN = """\
IF DB_ID(N'qrb_window_db') IS NOT NULL
BEGIN
    ALTER DATABASE qrb_window_db SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE qrb_window_db;
END;
"""


NM_TEARDOWN = """\
IF DB_ID(N'qrb_names_db') IS NOT NULL
BEGIN
    ALTER DATABASE qrb_names_db SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE qrb_names_db;
END;
IF DB_ID(N'qrb_names_ac_db') IS NOT NULL
BEGIN
    IF DATABASEPROPERTYEX(N'qrb_names_ac_db', 'Status') = N'OFFLINE'
        ALTER DATABASE qrb_names_ac_db SET ONLINE;
    ALTER DATABASE qrb_names_ac_db SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE qrb_names_ac_db;
END;
GO
IF USER_ID(N'qrb_names_blind') IS NOT NULL DROP USER qrb_names_blind;
IF USER_ID(N'qrb_names_none') IS NOT NULL DROP USER qrb_names_none;
IF SUSER_ID(N'qrb_names_blind') IS NOT NULL DROP LOGIN qrb_names_blind;
IF SUSER_ID(N'qrb_names_none') IS NOT NULL DROP LOGIN qrb_names_none;
"""

NM_SETUP = NM_TEARDOWN + """\
GO
CREATE DATABASE qrb_names_db;
CREATE DATABASE qrb_names_ac_db;
GO
ALTER DATABASE qrb_names_db SET QUERY_STORE = ON (OPERATION_MODE = READ_WRITE, QUERY_CAPTURE_MODE = ALL);
ALTER DATABASE qrb_names_ac_db SET QUERY_STORE = ON (OPERATION_MODE = READ_WRITE, QUERY_CAPTURE_MODE = ALL);
GO
DECLARE @sql nvarchar(max) =
    N'CREATE LOGIN qrb_names_blind WITH PASSWORD = N''aA1!' + CONVERT(nvarchar(36), NEWID()) + N''', CHECK_POLICY = OFF;
      CREATE LOGIN qrb_names_none WITH PASSWORD = N''aA1!' + CONVERT(nvarchar(36), NEWID()) + N''', CHECK_POLICY = OFF;';
EXECUTE (@sql);
CREATE USER qrb_names_blind FOR LOGIN qrb_names_blind;
CREATE USER qrb_names_none FOR LOGIN qrb_names_none;
GRANT EXECUTE ON dbo.sp_QueryReproBuilder TO qrb_names_blind;
GRANT EXECUTE ON dbo.sp_QueryReproBuilder TO qrb_names_none;
GO
USE qrb_names_db;
GO
CREATE TABLE dbo.n_t (id integer NOT NULL);
GO
CREATE PROCEDURE dbo.usp_One @p integer AS SELECT c = COUNT_BIG(*) FROM dbo.n_t AS qrb_names_one WHERE qrb_names_one.id = @p;
GO
CREATE PROCEDURE dbo.[[qrb]]] AS SELECT c = COUNT_BIG(*) FROM dbo.n_t AS qrb_names_bracketed;
GO
CREATE PROCEDURE dbo.usp_Gone AS SELECT c = COUNT_BIG(*) FROM dbo.n_t AS qrb_names_gone;
GO
CREATE USER qrb_names_blind FOR LOGIN qrb_names_blind;
GRANT VIEW DATABASE STATE TO qrb_names_blind;
GRANT SELECT ON dbo.n_t TO qrb_names_blind;
GO
SELECT c = COUNT_BIG(*) FROM sys.objects AS o;
SELECT c = COUNT_BIG(*) FROM sys.columns AS c;
SELECT c = COUNT_BIG(*) FROM sys.schemas AS s;
GO
/*Query Store can miss the first runs after it is turned on: wait until it keeps one*/
DECLARE @i integer = 0;
WHILE @i < 40
AND   NOT EXISTS
      (
          SELECT 1/0
          FROM sys.query_store_query_text AS t
          JOIN sys.query_store_query AS q ON q.query_text_id = t.query_text_id
          JOIN sys.query_store_plan AS p ON p.query_id = q.query_id
          JOIN sys.query_store_runtime_stats AS r ON r.plan_id = p.plan_id
          WHERE t.query_sql_text LIKE N'%AS names[_]first%'
      )
BEGIN
    EXECUTE(N'SELECT c = COUNT_BIG(*) FROM dbo.n_t AS names_first;');
    EXECUTE sys.sp_query_store_flush_db;
    WAITFOR DELAY '00:00:00.200';
    SET @i += 1;
END;
IF @i = 40 RAISERROR('Query Store of qrb_names_db did not keep the query', 16, 1);
GO
EXECUTE dbo.usp_One @p = 1;
EXECUTE dbo.[[qrb]]];
EXECUTE dbo.usp_Gone;
GO
SELECT c = COUNT_BIG(*) FROM dbo.n_t AS qrb_names_first; SELECT c = MAX(id) FROM dbo.n_t AS qrb_names_second;
GO
CREATE TABLE dbo.n_handles (kind varchar(20) NOT NULL, handle nvarchar(131) NOT NULL);
INSERT dbo.n_handles (kind, handle)
SELECT DISTINCT v.kind, CONVERT(nvarchar(131), v.handle, 1)
FROM sys.dm_exec_query_stats AS s
CROSS APPLY sys.dm_exec_sql_text(s.sql_handle) AS t
CROSS APPLY
(
    VALUES
        (CASE WHEN t.objectid IS NULL THEN 'batch' ELSE 'module' END, s.sql_handle),
        (CASE WHEN t.objectid IS NULL AND s.statement_start_offset = 0 THEN 'statement' END, s.statement_sql_handle)
) AS v (kind, handle)
WHERE v.kind IS NOT NULL
AND
(
     t.text LIKE N'SELECT c = COUNT_BIG(*) FROM dbo.n_t AS qrb[_]names[_]first;%'
  OR (t.dbid = DB_ID() AND t.objectid = OBJECT_ID(N'dbo.usp_One'))
);
GO
EXECUTE sys.sp_query_store_flush_db;
GO
SELECT 'ID|' + o.name + '|' + CONVERT(varchar(20), p.plan_id)
FROM sys.objects AS o
JOIN sys.query_store_query AS q ON q.object_id = o.object_id
JOIN sys.query_store_plan AS p ON p.query_id = q.query_id;
GO
DROP PROCEDURE dbo.usp_Gone;
GO
USE qrb_names_ac_db;
GO
CREATE TABLE dbo.n_t (id integer NOT NULL);
GO
SELECT c = COUNT_BIG(*) FROM sys.objects AS o;
SELECT c = COUNT_BIG(*) FROM sys.columns AS c;
SELECT c = COUNT_BIG(*) FROM sys.schemas AS s;
GO
/*Query Store can miss the first runs after it is turned on: run it until it is there*/
DECLARE @i integer = 0;
WHILE @i < 40
AND   NOT EXISTS
      (
          SELECT 1/0
          FROM sys.query_store_query_text AS t
          JOIN sys.query_store_query AS q ON q.query_text_id = t.query_text_id
          JOIN sys.query_store_plan AS p ON p.query_id = q.query_id
          JOIN sys.query_store_runtime_stats AS r ON r.plan_id = p.plan_id
          WHERE t.query_sql_text LIKE N'%AS qrb[_]names[_]closed%'
      )
BEGIN
    EXECUTE(N'SELECT c = COUNT_BIG(*) FROM dbo.n_t AS qrb_names_closed;');
    EXECUTE sys.sp_query_store_flush_db;
    WAITFOR DELAY '00:00:00.200';
    SET @i += 1;
END;
IF @i = 40 RAISERROR('Query Store of qrb_names_ac_db did not keep the query', 16, 1);
GO
USE master;
GO
ALTER DATABASE qrb_names_ac_db SET AUTO_CLOSE ON;
"""


NM_HIDDEN = "not checked for parameters that it changes"
NM_HANDLE_MARKERS = ["qrb_names_one", "qrb_names_first", "qrb_names_second"]
NM_HANDLE_FOUND = {"batch": NM_HANDLE_MARKERS[1:], "module": NM_HANDLE_MARKERS[:1],
                   "statement": NM_HANDLE_MARKERS[1:2]}
# The handles that sys.dm_exec_query_stats had right after the runs of the fixture
NM_HANDLE = """\
DECLARE @handle nvarchar(4000) =
    (SELECT h.handle FROM qrb_names_db.dbo.n_handles AS h WHERE h.kind = '%(kind)s');
SELECT 'HANDLE|' + @handle;
"""


def run_names_cases(server, password, only=None, verbose=False):
    """Database checks, procedure names and their messages.
    Returns (results, setup error or None)."""
    name = "names:databases_and_messages"
    if only and only not in name:
        return [], None
    results = []

    def check(ok, label, detail=""):
        results.append((name, ok, label, detail))

    def run(args, tag, before="", after=""):
        out = _run_pipe(server, password, "SET NOCOUNT ON;\nUSE master;\nGO\n%s\nEXECUTE dbo.sp_QueryReproBuilder %s;\n%s\n"
                        % (before, args, after), tag)
        return out, find_sql_errors(out)

    db = "@database_name = N'qrb_names_db'"
    try:
        setup = _run_pipe(server, password, NM_SETUP, "nm_setup")
        errs = find_sql_errors(setup)
        plans = dict(re.findall(r"ID\|([^|\r\n]+)\|(\d+)", setup))
        if errs or set(plans) != {"usp_One", "[qrb]", "usp_Gone"}:
            return [], "could not build the names fixture: errors=%s plans=%s" % (errs[:2], plans)

        for i, (label, args) in enumerate((
            ("a bracketed name", db + ", @procedure_name = N'[usp_One]'"),
            ("a bracketed wildcard", db + ", @procedure_name = N'[usp%]'"),
            ("db..name", db + ", @procedure_name = N'qrb_names_db..usp_One'"),
            ("db..name without @database_name", "@procedure_name = N'qrb_names_db..usp_One'"),
            ("a bracketed @procedure_schema", db + ", @procedure_schema = N'[dbo]', @procedure_name = N'usp_One'"),
            ("@procedure_schema and schema.name", db + ", @procedure_schema = N'dbo', @procedure_name = N'dbo.usp_One'"),
            ("@procedure_schema and db.schema.name", "@procedure_schema = N'[dbo]', @procedure_name = N'qrb_names_db.dbo.usp_One'"),
        )):
            out, errs = run(args, "nm_name%d" % i)
            check(not errs and "qrb_names_one" in out, "%s finds the procedure" % label,
                  "errors=%s out=%s" % (errs[:2], out.strip()[:200]))

        out, errs = run(db + ", @procedure_name = N'[qrb]'", "nm_literal")
        check(not errs and "qrb_names_bracketed" in out,
              "a name that has brackets in it is found as given", "errors=%s" % errs[:2])

        out, errs = run(db + ", @procedure_schema = N'dbo', @procedure_name = N'other.usp_One'", "nm_two")
        check("pass one of them" in out and "qrb_names_one" not in out,
              "two different schemas are refused", out.strip()[:200])

        out, errs = run("", "nm_master")
        check(not errs and "Pass @database_name" in out and "does not exist" not in out,
              "from master without @database_name, the message asks for it", out.strip()[:200])

        out, errs = run(db + ", @procedure_name = N'usp_One'", "nm_rowcount",
                        before="SET ROWCOUNT 1;",
                        after="DECLARE @t table (i integer);\nSELECT o.object_id INTO #r FROM sys.all_objects AS o;\n"
                              "SELECT 'RC|' + CONVERT(varchar(20), @@ROWCOUNT);")
        check(not errs and "qrb_names_one" in out and "RC|1" in out,
              "SET ROWCOUNT 1 in the caller cuts nothing and is still set afterwards",
              "errors=%s found=%s rc=%s" % (errs[:2], "qrb_names_one" in out, re.findall(r"RC\|\d+", out)))

        out, errs = run(db + ", @procedure_name = N'usp_One'", "nm_implicit",
                        before="SET IMPLICIT_TRANSACTIONS ON;",
                        after="SELECT CONCAT('TRAN|', @@TRANCOUNT, '|', @@OPTIONS & 2);\n"
                              "IF @@TRANCOUNT > 0 ROLLBACK;")
        check(not errs and "qrb_names_one" in out and "TRAN|0|2" in out,
              "IMPLICIT_TRANSACTIONS ON leaves no transaction open, and it comes back",
              "errors=%s tran=%s" % (errs[:2], re.findall(r"TRAN\|\S+", out)))

        blind = "EXECUTE AS LOGIN = N'qrb_names_blind';"
        for label, args, tag in (
            ("by name", db + ", @procedure_name = N'usp_One'", "nm_blind_name"),
            ("by wildcard", db + ", @procedure_name = N'usp_On%'", "nm_blind_wild"),
        ):
            out, errs = run(args, tag, before=blind)
            check(not errs and "VIEW DEFINITION" in out,
                  "without VIEW DEFINITION, a search %s says so" % label, out.strip()[:300])

        out, errs = run(db + ", @include_plan_ids = N'%s'" % plans["usp_One"], "nm_blind_plan", before=blind)
        check(not errs and "see its name" in out and "Unknown object_id" not in out,
              "without VIEW DEFINITION, object_name says the login can't see it",
              "errors=%s out=%s" % (errs[:2], out.strip()[:300]))

        # the module of a statement in the result, named once, and only for a login that can't read it
        both = db + ", @include_plan_ids = N'%s,%s'" % (plans["usp_One"], plans["[qrb]"])
        out, errs = run(both, "nm_hidden", before=blind)
        check(not errs and out.count(NM_HIDDEN) == 1,
              "a module that the login can't read is named as not checked, once",
              "errors=%s count=%d" % (errs[:2], out.count(NM_HIDDEN)))
        out, errs = run(both, "nm_hidden_run", before="USE qrb_names_db;\nGRANT EXECUTE ON dbo.usp_One TO qrb_names_blind;\nUSE master;\n" + blind)
        check(not errs and re.search(r"usp_One\]?: " + NM_HIDDEN, out) is not None,
              "a module that the login can run but not read is named", "errors=%s" % errs[:2])
        out, errs = run(both, "nm_shown")
        check(not errs and "qrb_names_one" in out and NM_HIDDEN not in out,
              "a login that can read the module gets no such message", "errors=%s" % errs[:2])
        out, errs = run(db + ", @include_plan_ids = N'%s'" % plans["[qrb]"], "nm_hidden_none", before=blind)
        check(not errs and NM_HIDDEN not in out,
              "a module with no parameters in the result is not named", "errors=%s" % errs[:2])

        # sql handles, of a statement and of its batch or module
        for kind in ("batch", "module", "statement"):
            before = NM_HANDLE % {"kind": kind}
            out, errs = run(db + ", @include_sql_handles = @handle", "nm_handle_in", before=before)
            found = [m for m in NM_HANDLE_MARKERS if m in out]
            check(not errs and "HANDLE|0x" in out and found == NM_HANDLE_FOUND[kind],
                  "@include_sql_handles takes the handle of a %s" % kind, "errors=%s found=%s" % (errs[:2], found))
            out, errs = run(db + ", @query_text_search = N'%qrb_names_%', @ignore_sql_handles = @handle", "nm_handle_out",
                            before=before)
            left = [m for m in NM_HANDLE_MARKERS if m in out]
            check(not errs and left == [m for m in NM_HANDLE_MARKERS if m not in NM_HANDLE_FOUND[kind]],
                  "@ignore_sql_handles takes the handle of a %s" % kind, "errors=%s left=%s" % (errs[:2], left))

        out, errs = run(db + ", @include_plan_ids = N'%s'" % plans["usp_Gone"], "nm_gone")
        check(not errs and "Unknown object_id: " in out,
              "with VIEW DEFINITION, a dropped procedure is still Unknown object_id", "errors=%s" % errs[:2])

        out, errs = run(db + ", @procedure_name = N'usp_Nothing'", "nm_nothing")
        check(not errs and "does not appear to have" in out and "VIEW DEFINITION" not in out,
              "with VIEW DEFINITION, the message does not mention it", out.strip()[:300])

        out, errs = run(db, "nm_noaccess", before="EXECUTE AS LOGIN = N'qrb_names_none';")
        check(not errs and "can't open database qrb_names_db" in out,
              "a login without access is told so", out.strip()[:300])

        ac = "@database_name = N'qrb_names_ac_db'"
        state = ""
        for i in range(10):
            state = _run_pipe(server, password,
                              "SET NOCOUNT ON;\nSELECT 'C|' + ISNULL(d.collation_name, 'closed') FROM sys.databases AS d "
                              "WHERE d.name = N'qrb_names_ac_db';\n", "nm_state")
            if "C|closed" in state:
                break
            time.sleep(1)
        if "C|closed" in state:
            # The search keeps the queries of a monitoring tool out of the top 10
            out, errs = run(ac + ", @query_text_search = N'%qrb_names_closed%'", "nm_closed")
            check(not errs and "qrb_names_closed" in out,
                  "a database closed by AUTO_CLOSE is read", "errors=%s out=%s" % (errs[:2], out.strip()[:200]))
        else:
            print("SKIP  %s: the AUTO_CLOSE database did not close" % name)

        _run_inline(server, password, "ALTER DATABASE qrb_names_ac_db SET OFFLINE WITH ROLLBACK IMMEDIATE;", "nm_off")
        out, errs = run(ac, "nm_offline")
        check(not errs and "its state is OFFLINE" in out and "does not exist" not in out,
              "an offline database gets its state in the message", out.strip()[:300])

        out, errs = run("@database_name = N'qrb_names_no_such_db'", "nm_missing")
        check(not errs and "does not exist" in out, "a missing database is still missing", out.strip()[:200])
    finally:
        _run_inline(server, password, NM_TEARDOWN, "nm_teardown")

    failed = [r for r in results if not r[1]]
    if failed:
        print("FAIL  %s" % name)
        for _n, _ok, label, detail in failed:
            print("        - %s :: %s" % (label, detail))
    else:
        print("PASS  %s" % name)
        if verbose:
            for _n, _ok, label, _d in results:
                print("        - %s" % label)
    return results, None


SMALL_TEARDOWN = """\
IF DB_ID(N'qrb_small_db') IS NOT NULL
BEGIN
    ALTER DATABASE qrb_small_db SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE qrb_small_db;
END;
"""

# The database gets a copy of the installed procedure without its SET
# STATISTICS XML OFF, so the actual plans of its statements can be read.
SMALL_SETUP = SMALL_TEARDOWN + """\
CREATE DATABASE qrb_small_db;
ALTER DATABASE qrb_small_db SET RECOVERY SIMPLE;
ALTER DATABASE qrb_small_db SET QUERY_STORE = ON
    (OPERATION_MODE = READ_WRITE, QUERY_CAPTURE_MODE = ALL, INTERVAL_LENGTH_MINUTES = 1440);
GO
DECLARE @definition nvarchar(max) =
    REPLACE(OBJECT_DEFINITION(OBJECT_ID(N'dbo.sp_QueryReproBuilder')), N'SET STATISTICS XML OFF;', N'');
EXECUTE qrb_small_db.sys.sp_executesql @definition;
GO
USE qrb_small_db;
GO
CREATE TABLE dbo.s_t (id integer NOT NULL PRIMARY KEY, c integer NOT NULL);
INSERT dbo.s_t (id, c) VALUES (1, 1), (2, 2);
GO
SELECT c = COUNT_BIG(*) FROM sys.objects AS o;
SELECT c = COUNT_BIG(*) FROM sys.columns AS c;
SELECT c = COUNT_BIG(*) FROM sys.schemas AS s;
GO
"""

# Enough queries for a big memory grant in the old maintenance statement
SMALL_LOAD = """\
SET NOCOUNT ON;
USE qrb_small_db;
GO
DECLARE @i integer = 1, @sql nvarchar(400), @c bigint;
WHILE @i <= 9000
BEGIN
    SELECT @sql =
        N'SELECT @c = ' +
        CASE WHEN @i % 20 = 0 THEN N'/*SELECT STATMAN qrb_small_maint*/ ' ELSE N'/*qrb_small_query*/ ' END +
        N'COUNT_BIG(*) FROM dbo.s_t AS s_' + CONVERT(nvarchar(10), @i) +
        N' WHERE s_' + CONVERT(nvarchar(10), @i) + N'.c = 1' +
        CASE WHEN @i % 20 = 1 THEN N' OPTION(RECOMPILE)' ELSE N'' END;
    EXECUTE sys.sp_executesql @sql, N'@c bigint OUTPUT', @c OUTPUT;
    SELECT @i += 1;
END;
EXECUTE sys.sp_query_store_flush_db;
"""

SMALL_RUN = """\
SET NOCOUNT ON;
USE qrb_small_db;
GO
SET STATISTICS XML ON;
EXECUTE dbo.sp_QueryReproBuilder @database_name = N'qrb_small_db', @top = 500;
"""

# Fourteen parameter sensitive plan parents, whose lines are over 2,047 characters
SMALL_PSP = """\
SET NOCOUNT ON;
ALTER DATABASE qrb_small_db SET COMPATIBILITY_LEVEL = 160;
GO
USE qrb_small_db;
GO
CREATE TABLE dbo.s_p (id integer NOT NULL PRIMARY KEY CLUSTERED, val integer NOT NULL, pad char(200) NOT NULL);
INSERT dbo.s_p WITH (TABLOCK) (id, val, pad)
SELECT x.n, CASE WHEN x.n <= 1000000 THEN 1 ELSE x.n END, 'x'
FROM
(
    SELECT TOP (2000000) n = CONVERT(integer, ROW_NUMBER() OVER (ORDER BY 1/0))
    FROM sys.all_columns AS a CROSS JOIN sys.all_columns AS b
) AS x;
CREATE INDEX v ON dbo.s_p (val);
UPDATE STATISTICS dbo.s_p WITH FULLSCAN;
GO
DECLARE @i integer = 1, @sql nvarchar(400);
WHILE @i <= 14
BEGIN
    SELECT @sql = N'SELECT m = MAX(p_' + CONVERT(nvarchar(10), @i) + N'.pad) FROM dbo.s_p AS p_' +
        CONVERT(nvarchar(10), @i) + N' WHERE p_' + CONVERT(nvarchar(10), @i) + N'.val = @v';
    EXECUTE sys.sp_executesql @sql, N'@v integer', 1500000;
    EXECUTE sys.sp_executesql @sql, N'@v integer', 1;
    SELECT @i += 1;
END;
EXECUTE sys.sp_query_store_flush_db;
GO
DECLARE @ids nvarchar(max) =
    STUFF((SELECT DISTINCT N',' + RTRIM(v.parent_query_id) FROM sys.query_store_query_variant AS v FOR XML PATH(N'')), 1, 1, N'');
SELECT 'PARENTS|' + ISNULL(@ids, '');
SELECT 'VARIANT|' + RTRIM(v.query_variant_query_id) FROM sys.query_store_query_variant AS v;
EXECUTE master.dbo.sp_QueryReproBuilder @database_name = N'qrb_small_db', @include_query_ids = @ids;
"""


SMALL_MAINT_KB = 5120


def run_small_cases(server, password, only=None, verbose=False):
    """Memory grants of two statements, the @debug prints, and two small fixes.
    Returns (results, setup error or None)."""
    name = "small:grants_prints_and_types"
    if only and only not in name:
        return [], None
    results = []

    def check(ok, label, detail=""):
        results.append((name, ok, label, detail))

    try:
        # A plan with no parameter types, as early builds of 2016 write it
        plan = make_plan("(@a int,@d datetime)SELECT a = @a, d = @d",
                         [("@a", "int", "(5)"), ("@d", "datetime", "'2020-01-15 10:20:30.123'")])
        gen = generate(server, password, re.sub(r' ParameterDataType="[^"]*"', "", plan))
        repro = gen["repro"] or ""
        ran = execute(server, password, repro) if repro else None
        check("N'@a int, @d datetime'" in repro and "5, '2020-01-15T10:20:30.123'" in repro
              and "Msg" not in str(ran and ran["exec_result"]),
              "a plan without parameter types takes them from the query text",
              "repro=%s ran=%s" % (repro[-300:], ran and ran["exec_result"]))

        errs = find_sql_errors(_run_inline(server, password, SMALL_SETUP, "small_setup"))
        if errs:
            return [], "could not build the small fixture: %s" % errs[:2]

        version = int(re.search(r"V\|(\d+)", _run_pipe(
            server, password, "SET NOCOUNT ON;\nSELECT 'V', SERVERPROPERTY('ProductMajorVersion');\n",
            "small_version")).group(1))
        # Before the load: Query Store can stop taking queries after it
        if version >= 16:
            out = _run_pipe(server, password, SMALL_PSP, "small_psp")
            parents = re.search(r"PARENTS\|([\d,]*)", out).group(1).split(",")
            variants = re.findall(r"VARIANT\|(\d+)", out)
            lines = "\n".join(l for l in out.splitlines() if "is a parameter sensitive plan parent" in l)
            missing = [v for v in variants if not re.search(r"[',]%s[',]" % v, lines)]
            check(len(parents) >= 12 and variants and not missing,
                  "every parameter sensitive plan parent is in the message with its variants",
                  "parents=%s missing variants=%s" % (parents, missing))
        else:
            print("      (%s: no parameter sensitive plans before SQL Server 2022, that check skipped)" % name)

        errs = find_sql_errors(_run_inline(server, password, SMALL_LOAD, "small_load"))
        if errs:
            return [], "could not load the small fixture: %s" % errs[:2]

        out = _run_inline(server, password, SMALL_RUN, "small_grants")
        plans = re.findall(r"<ShowPlanXML.*?</ShowPlanXML>", out, re.DOTALL)

        def grant(needle):
            """The largest request of the statements with this in their text,
            spaces and line breaks left out."""
            found = []
            for p in plans:
                text = re.search(r'StatementText="([^"]*)"', p)
                memory = re.search(r'RequestedMemory="(\d+)"', p)
                if text and memory and needle in re.sub(r"\s+", "", html.unescape(text.group(1))):
                    found.append(int(memory.group(1)))
            return max(found or [0])

        constants = grant("INSERT#embedded_constants")
        maintenance = grant("ASmaintenance_texts")
        check(0 < constants <= 2048, "reading embedded constants asks for 2 MB or less",
              "requested %d KB" % constants)
        check(0 < maintenance <= SMALL_MAINT_KB, "listing maintenance plans asks for %d KB or less" % SMALL_MAINT_KB,
              "requested %d KB" % maintenance)
        check(not find_sql_errors(out) and "qrb_small_query" in out, "and the run shows the workload",
              "errors=%s" % find_sql_errors(out)[:2])

        out = _run_inline(server, password,
                          "EXECUTE dbo.sp_QueryReproBuilder @database_name = N'qrb_small_db', "
                          "@query_text_search = N'qrb[_]small[_]', @top = 500, @debug = 1;", "small_debug")
        # A piece can end anywhere, so the line breaks do not count
        flat = re.sub(r"\s+", "", out)
        check("MAX(qsrs_with_lasts.partitioned_last_execution_time)DESC,qsrs_with_lasts.plan_idOPTION(RECOMPILE,HASHJOIN" in flat,
              "@debug prints the runtime stats statement to its end")
        if version >= 14:
            check("qsws_with_lasts.wait_category_descOPTION(RECOMPILE" in flat,
                  "@debug prints the wait statistics statement to its end")
        rows = re.findall(r"<\?_.*?\?>", out, re.DOTALL)
        check("qrb_small_query" in "".join(rows) and "qrb_small_maint" not in "".join(rows),
              "maintenance queries are left out", "scripts=%d" % len(rows))
    finally:
        _run_inline(server, password, SMALL_TEARDOWN, "small_teardown")

    failed = [r for r in results if not r[1]]
    if failed:
        print("FAIL  %s" % name)
        for _n, _ok, label, detail in failed:
            print("        - %s :: %s" % (label, detail))
    else:
        print("PASS  %s" % name)
        if verbose:
            for _n, _ok, label, _d in results:
                print("        - %s" % label)
    return results, None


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


def time_zone_checks(server, password, check):
    """Local dates before SQL Server 2022 (#1275), in a database of its own."""
    path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "sp_QueryReproBuilder.sql")
    with open(path, encoding="utf-8-sig") as f:
        source = f.read()
    out = _run_pipe(server, password, TZ_PICK_SQL, "tz_pick")
    pick = re.search(r"TZ!(.+?)!(.+?)!(.+?)!(.+?)!(.+?)!", out)
    if not pick:
        check(False, "a time zone for the date checks", out[:300])
        return
    zone, local, exact, today, wrong = pick.groups()
    drop = ("IF DB_ID(N'qrb_tz_db') IS NOT NULL\nBEGIN\n    ALTER DATABASE qrb_tz_db SET SINGLE_USER WITH ROLLBACK IMMEDIATE;\n"
            "    DROP DATABASE qrb_tz_db;\nEND;\n")
    out = _run_inline(server, password, drop + "CREATE DATABASE qrb_tz_db;\nALTER DATABASE qrb_tz_db SET QUERY_STORE = ON;\n",
                      "tz_create")
    check(not find_sql_errors(out), "the time zone database is built", out[:300])

    def run(name, extra, tag):
        return _run_pipe(server, password, "SET NOCOUNT ON;\nUSE qrb_tz_db;\nSET XACT_ABORT ON;\nBEGIN TRANSACTION;\n"
                         "EXECUTE dbo.%s @database_name = N'qrb_tz_db'%s;\n"
                         "SELECT 'XS!' + CONVERT(varchar(2), XACT_STATE()) + '!';\nROLLBACK;\n" % (name, extra), tag)

    same = ", @start_date = '%s', @end_date = '%s'" % (local, local)
    try:
        for name, registry, utc, said in (("tz_known", zone, exact, 0), ("tz_wrong", wrong, today, 1),
                                          ("tz_none", None, today, 1), ("tz_off", zone, today, 0)):
            body = tz_patch(source, registry, name == "tz_off").replace("dbo.sp_QueryReproBuilder", "dbo." + name)
            out = _run_pipe(server, password, "USE qrb_tz_db;\nGO\n" + body, name)
            check(not find_sql_errors(out), "%s: the copy is installed" % name, out[:300])
            out = run(name, same, name + "_run")
            check("@start_date (%s UTC)" % utc in out, "%s: a local date gets the right offset" % name,
                  "wanted %s: %s" % (utc, out[:400]))
            check(out.count(TZ_MESSAGE) == said, "%s: %d messages about the time zone" % (name, said), out[:400])
            check("XS!1!" in out, "%s: the caller's transaction is not doomed" % name, out[-300:])
        for label, extra in (("the default dates", ""),
                             ("dates with an offset", ", @start_date = '2025-01-15 09:00 +05:00', @end_date = '2025-07-15 09:00 +05:00'")):
            out = run("tz_none", extra, "tz_quiet")
            check(TZ_MESSAGE not in out and "XS!" in out, "no time zone message with %s" % label, out[:400])
    finally:
        _run_inline(server, password, drop, "tz_drop")


def run_window_cases(server, password, only=None, verbose=False):
    """Which plans a run returns, and what it shows for them.
    Returns (results, setup error or None)."""
    name = "which_plans:window"
    if only and only not in name:
        return [], None
    results = []

    def check(ok, label, detail=""):
        results.append((name, ok, label, detail))

    def run(args, tag, use="master"):
        out = _run_pipe(server, password, "SET NOCOUNT ON;\nUSE %s;\nGO\nEXECUTE dbo.sp_QueryReproBuilder %s;\n"
                        % (use, args), tag)
        return out, find_sql_errors(out)

    db = "@database_name = N'qrb_window_db'"
    try:
        errs = find_sql_errors(_run_inline(server, password, WIN_SETUP, "win_setup"))
        holder = subprocess.Popen(
            [*_sqlcmd_prefix(), "-S", server, "-U", "sa", "-P", password,
             "-d", "qrb_window_db", "-Q", WIN_HOLDER],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            workload = _run_pipe(server, password, WIN_WORKLOAD, "win_workload")
            holder.communicate(timeout=120)
        finally:
            if holder.poll() is None:
                holder.kill()
        errs += find_sql_errors(workload)
        split = re.search(r"SPLIT\|([0-9 :.-]+)", workload)
        truth = _run_pipe(server, password, WIN_TRUTH, "win_truth")
        io = re.search(r"(?m)^IO\|(.+?)\s*$", truth)
        if errs or not split or not io:
            return [], "could not build the window fixture: errors=%s truth=%s" % (errs[:2], truth[:200])
        split = split.group(1).strip()
        busy = "qrb_win_busy"

        # The window ends between two runs in one interval
        out, errs = run("%s, @end_date = '%s'" % (db, split), "win_end")
        check(not errs and busy in out,
              "a plan that ran in the window and again later in the interval is found",
              "errors=%s" % errs[:2])
        major = re.search(r"V\|(\d+)", _run_pipe(
            server, password, "SET NOCOUNT ON;\nSELECT 'V', SERVERPROPERTY('ProductMajorVersion');\n", "win_version"))
        if major and int(major.group(1)) >= 14:
            check("<wait_category_desc>Lock</wait_category_desc>" in out,
                  "and its wait statistics come with it", "no Lock wait in the output")
        else:
            print("      (%s: no Query Store wait statistics before SQL Server 2017, wait check skipped)" % name)

        out, errs = run("%s, @start_date = '2000-01-01', @end_date = '2000-01-02'" % db, "win_old")
        check(not errs and busy not in out, "a window before the first run does not find it",
              "errors=%s" % errs[:2])

        # The values, at the end of the row, in the order of the columns
        out, errs = run(db + ", @query_text_search = N'qrb_win_busy'", "win_io")
        expected = [float(v) for v in io.group(1).split("|")]
        rows = [line.split("|")[-15:] for line in out.splitlines() if line.count("|") >= 15]
        got = None
        if rows:
            try:
                v = [float(x) for x in rows[-1]]
                # shown as avg, min, max, total, last; truth is avg, min, max, total
                got = [v[i] for i in range(15) if i % 5 != 4]
            except ValueError:
                pass
        check(not errs and got is not None and expected[0] > 0
              and all(abs(a - b) < 0.001 for a, b in zip(got, expected)),
              "logical reads, logical writes and physical reads are in the results",
              "errors=%s expected=%s got=%s" % (errs[:2], expected, got))

        headers = os.path.join(WORKDIR, "_win_headers.sql")
        _write_sql(headers, "SET NOCOUNT ON;\nEXECUTE dbo.sp_QueryReproBuilder %s;\n" % db)
        r = subprocess.run(
            [*_sqlcmd_prefix(), "-S", server, "-U", "sa", "-P", password,
             "-d", "master", "-i", headers, "-W", "-s", "|"],
            capture_output=True, timeout=180)
        head = r.stdout.decode("utf-8", errors="replace")
        wanted = "|".join(
            "%s_%s_mb" % (stat, what)
            for what in ("logical_io_reads", "logical_io_writes", "physical_io_reads")
            for stat in ("avg", "min", "max", "total", "last"))
        check("last_num_physical_io_reads|" + wanted in head,
              "the read and write columns have the names of the debug set", head[:300])

        message = "@end_date is at or before @start_date"
        out, errs = run("%s, @start_date = '2025-01-20', @end_date = '2025-01-10'" % db, "win_swapped")
        check(not errs and message in out and "2025-01-27" in out,
              "an end before the start says which window is used", out[:300])
        out, errs = run("@query_plan_xml = N'<x/>', @start_date = '2025-01-20', @end_date = '2025-01-10'",
                        "win_swapped_xml")
        check(message not in out, "no date message with @query_plan_xml, which uses no date", out[:300])
        out, errs = run("%s, @start_date = '2025-01-10', @end_date = '2025-01-20'" % db, "win_ordered")
        check(not errs and message not in out, "a correct window says nothing", out[:300])
        time_zone_checks(server, password, check)

        # The procedure's own statements, run from inside the database. A
        # monitoring tool can fill the default top 10 with its own queries.
        flush = "@top = 500;\nEXECUTE sys.sp_query_store_flush_db"
        mark = "sp_QueryReproBuilder own statement"
        for i in (1, 2, 3):
            out, errs = run(flush, "win_own%d" % i, use="qrb_window_db")
            own = ""
            if mark in out:
                at = out.rfind("<?_", 0, out.index(mark))
                script = out[max(at, 0):out.index(mark)]
                plan_id = re.search(r"Plan ID: (\d+)", script)
                text = re.sub(r"(?m)^(?:SET|USE) .*$|^\s+", "", script.split("*/", 1)[-1])
                own = " plan_id=%s statement=%r" % (
                    plan_id and plan_id.group(1), text[:200])
            check(not errs and busy in out and mark not in out,
                  "default run %d from the database returns the workload, not its own statements" % i,
                  "errors=%s busy=%s own=%s%s" % (errs[:2], busy in out, mark in out, own))
        unmarked = _run_pipe(server, password, WIN_UNMARKED, "win_unmarked")
        check("UNMARKED|0|" in unmarked, "every statement of the procedure has the mark", unmarked[:400])
        out, errs = run("%s, @include_maintenance = 1, @top = 500" % db, "win_own_all")
        check(not errs and mark in out, "@include_maintenance = 1 keeps them",
              "errors=%s" % errs[:2])

        errs = find_sql_errors(_run_inline(server, password, WIN_STUB, "win_stub"))
        out, run_errs = run(db + ", @top = 500", "win_stub_default")
        check(not errs and not run_errs and busy in out and "qrb_win_stub" not in out,
              "a default run leaves out the procedure installed in the database",
              "errors=%s" % (errs + run_errs)[:2])
        out, run_errs = run(db + ", @top = 500, @include_maintenance = 1", "win_stub_all")
        check(not run_errs and "qrb_win_stub" in out, "@include_maintenance = 1 shows it",
              "errors=%s" % run_errs[:2])

        # A first run: the store has no statement of the procedure yet. This run
        # has the procedure in the database, so its static statements are there too.
        with open(os.path.join(HERE, "..", "sp_QueryReproBuilder.sql"), encoding="utf-8-sig") as f:
            errs = find_sql_errors(_run_inline(
                server, password, "ALTER DATABASE qrb_window_db SET QUERY_STORE CLEAR;\nGO\nUSE qrb_window_db;\nGO\n"
                + f.read() + WIN_WARM, "win_first_setup"))
        out, run_errs = run(flush, "win_first", use="qrb_window_db")
        check(not errs and not run_errs and "qrb_win_warm" in out and mark not in out
              and "#maintenance_plans" not in out,
              "a first run with the procedure in the database does not return its own statements",
              "errors=%s workload=%s" % ((errs + run_errs)[:2], "qrb_win_warm" in out))
        # Not DROP after USE: when the USE fails, that drops the one in master
        _run_inline(server, password, "EXECUTE qrb_window_db.sys.sp_executesql N'DROP PROCEDURE dbo.sp_QueryReproBuilder;';\nGO\nUSE qrb_window_db;\nGO\n"
                    "ALTER DATABASE qrb_window_db SET QUERY_STORE CLEAR;\n" + WIN_WARM + WIN_BUSY_AGAIN, "win_first_drop")

        # Ids that are in Query Store with no runtime stats in the window
        found = re.search(r"IDS\|(\d+)\|(\d+)", _run_pipe(server, password, WIN_IDS, "win_ids"))
        plan_id, query_id = found.groups() if found else ("0", "0")
        no_stats = "have no runtime stats from 2000-01-01 "
        old = ", @start_date = '2000-01-01', @end_date = '2000-01-02'"
        for args, ending, label in (
                ("@include_plan_ids = '%s, 999999999'" % plan_id, ": plan %s" % plan_id,
                 "a plan id with no stats in the window is named, and one that is not there is not"),
                ("@include_query_ids = '%s, 999999999'" % query_id, ": query %s" % query_id, "a query id is named too"),
                ("@include_plan_ids = '%s', @include_query_ids = '%s'" % (plan_id, query_id),
                 ": plan %s, query %s" % (plan_id, query_id), "both lists give one message")):
            out, errs = run("%s, %s%s" % (db, args, old), "win_no_stats")
            lines = [x.strip() for x in out.splitlines() if no_stats in x]
            check(found and not errs and len(lines) == 1 and lines[0].endswith(ending), label,
                  "errors=%s lines=%s" % (errs[:2], lines))
            out, errs = run("%s, %s" % (db, args), "win_has_stats")
            check(found and not errs and "have no runtime stats" not in out and busy in out,
                  "no message when they have stats: %s" % args.split()[0], "errors=%s" % errs[:2])
        out, errs = run("%s, @include_plan_ids = '%s', @query_text_search = N'qrb_no_such_text'" % (db, plan_id),
                        "win_other_filter")
        check(not errs and "have no runtime stats" not in out,
              "no message for a plan with stats that another filter left out", "errors=%s" % errs[:2])
    finally:
        _run_inline(server, password, WIN_TEARDOWN, "win_teardown")

    failed = [r for r in results if not r[1]]
    if failed:
        print("FAIL  %s" % name)
        for _n, _ok, label, detail in failed:
            print("        - %s :: %s" % (label, detail))
    else:
        print("PASS  %s" % name)
        if verbose:
            for _n, _ok, label, _d in results:
                print("        - %s" % label)
    return results, None


# Issue 1232: the whole cached plan of a procedure, with a statement that
# assigns to a parameter. (name, body, whether the script must warn for @a).
# The script is for the first statement with a plan, marked q.
PA_Q = "SELECT /* q */ c = COUNT_BIG(*) FROM dbo.pt AS t WHERE t.a = @a;"
PA_MODULES = [
    ("set", "SET @a = @a + 100; " + PA_Q, True),
    ("select", "DECLARE @x integer; SELECT @x = 1, @a = @a + 1; " + PA_Q, True),
    ("compound", "SET @a += 1; " + PA_Q, True),
    ("lower", "set @a=5; " + PA_Q, True),
    ("in_if", "IF @a = 5 BEGIN SET @a = 6; END; " + PA_Q, True),
    ("in_else", "IF @a = 6 SELECT @a = 5 ELSE BEGIN IF @a = 5 SET @a = 7; END; " + PA_Q, True),
    ("in_while", "DECLARE @i integer = 0; WHILE @i < 2 BEGIN SET @i += 1; SET @a = @i; END; " + PA_Q, True),
    ("both_in_if", "IF @a = 5 BEGIN SET @a = 6; " + PA_Q + " END;", True),
    ("next_pass", "DECLARE @i integer = 0; WHILE @i < 2 BEGIN SET @i += 1; " + PA_Q + " SET @a = 6; END;", True),
    ("fetch", "DECLARE @c cursor; SET @c = CURSOR LOCAL FOR SELECT t.a FROM dbo.pt AS t; OPEN @c; "
     "FETCH NEXT FROM @c INTO @a; " + PA_Q, True),
    ("output", "EXECUTE dbo.pa_adds @a = @a OUTPUT; " + PA_Q, True),
    ("after", PA_Q + " SET @a = 6;", False),
    ("after_in_if", "IF @a = 5 BEGIN " + PA_Q + " SET @a = 6; END;", False),
    ("after_loop", "DECLARE @i integer = 0; WHILE @i < 2 BEGIN SET @i += 1; " + PA_Q + " END; SET @a = 6;", False),
    ("compare", "DECLARE @x integer; IF @a = 5 SET @x = 1; SET @x = CASE WHEN @a = 5 THEN 1 ELSE 2 END; " + PA_Q, False),
    ("other_name", "DECLARE @a2 integer, @ab integer; SET @a2 = @a; SELECT @ab = @a; " + PA_Q, False),
    ("text", "DECLARE @x nvarchar(50); SET @x = N'SET @a = 1'; SET @x /* SET @a = 2 */ = N''; " + PA_Q, False),
    ("callee", "EXECUTE dbo.pa_adds @a = 1; " + PA_Q, False),
    ("long_before", "DECLARE @x nvarchar(max); SET @x = N'" + "y" * 5000 + "'; SET @a = 6; " + PA_Q, True),
    ("long_other", "DECLARE @x nvarchar(max); SET @x = N'" + "y" * 5000 + "'; " + PA_Q, False),
    ("none", PA_Q, False),
]
PA_TEARDOWN = """\
IF DB_ID(N'qrb_assign_db') IS NOT NULL
BEGIN
    ALTER DATABASE qrb_assign_db SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE qrb_assign_db;
END;
"""
PA_SETUP = PA_TEARDOWN + """\
CREATE DATABASE qrb_assign_db;
GO
USE qrb_assign_db;
GO
CREATE TABLE dbo.pt (a integer NOT NULL);
INSERT dbo.pt (a) VALUES (1), (5), (9);
GO
CREATE PROCEDURE dbo.pa_adds (@a integer OUTPUT) AS SET @a = @a + 1;
GO
""" + "".join("CREATE PROCEDURE dbo.pa_%s (@a integer) AS\nBEGIN\n    SET NOCOUNT ON;\n    %s\nEND;\nGO\n"
              % (name, body) for name, body, _w in PA_MODULES)
PA_WARNING = "A statement in the plan assigns a value to "
PA_RUN = """\
SET NOCOUNT ON;
USE qrb_assign_db;
GO
EXECUTE dbo.pa_%s @a = 5;
GO
DECLARE @x xml =
(
    SELECT TOP (1) p.query_plan
    FROM sys.dm_exec_procedure_stats AS s
    CROSS APPLY sys.dm_exec_query_plan(s.plan_handle) AS p
    WHERE s.database_id = DB_ID() AND s.object_id = OBJECT_ID(N'dbo.pa_%s')
);
EXECUTE dbo.sp_QueryReproBuilder @query_plan_xml = @x;
"""


def pa_stmt(text, inside=""):
    return '<StmtSimple StatementText="%s">%s</StmtSimple>' % (xesc(text), inside)


def pa_plans():
    """Plans that a cached procedure plan does not give: (name, plan, warns)"""
    q, params = "SELECT x = 1 WHERE 1 = @ab", [("@ab", "int", "(5)")]
    called = "<StoredProc ProcName=\"p\"><Statements>%s</Statements></StoredProc>"
    fetch = "FETCH NEXT FROM c /*%s*/ INTO @ab" % ("x" * (4000 - len("FETCH NEXT FROM c /**/ INTO @ab")))
    plan = make_plan(q, params)
    whole = plan[plan.index("<StmtSimple"):plan.index("</Statements>")]
    return [
        ("batch", make_plan(q, params, stmt_pre=pa_stmt("SET @ab = 6")), True),
        ("other_batch", make_plan(q, params).replace(
            "<Batch>", "<Batch><Statements>" + pa_stmt("SET @ab = 6") + "</Statements></Batch><Batch>", 1), False),
        ("called_before", make_plan(q, params, stmt_pre=pa_stmt(
            "EXECUTE p", called % pa_stmt("SET @ab = 6"))), False),
        ("in_called", plan.replace(whole, pa_stmt("SET @ab = 6") + pa_stmt("EXECUTE p", called % whole)), False),
        ("in_called_own", plan.replace(whole, pa_stmt(
            "EXECUTE p", called % (pa_stmt("SET @ab = 6") + whole))), True),
        # The text is cut inside @abc
        ("cut_name", make_plan(q, params, stmt_pre=pa_stmt(fetch)), False),
        ("runtime_value", make_plan(q, params, stmt_pre=pa_stmt("SET @ab = 6")).replace(
            "ParameterCompiledValue", "ParameterRuntimeValue"), False),
    ]


def run_plan_assignment_cases(server, password, only=None, verbose=False):
    """Returns (results, setup error or None)."""
    prefix = "planassign:"
    modules = [m for m in PA_MODULES if not only or only in prefix + m[0]]
    plans = [p for p in pa_plans() if not only or only in prefix + "xml_" + p[0]]
    if not modules and not plans:
        return [], None
    results = []

    def check(name, out, script, warns):
        errs = find_sql_errors(out)
        count = out.count(PA_WARNING)
        ok = script and not errs and (count > 0) == warns
        results.append((prefix + name, ok, "warning: %s" % warns, ""))
        print("%s  %s%s" % ("PASS" if ok else "FAIL", prefix, name))
        if not ok:
            print("        - warnings=%d wanted=%s script=%s errors=%s" % (count, warns, script, errs[:2]))

    try:
        errs = find_sql_errors(_run_inline(server, password, PA_SETUP, "pa_setup"))
        if errs:
            return [], "could not build the assignment fixture: %s" % errs[:2]
        for name, _body, warns in modules:
            out = _run_pipe(server, password, PA_RUN % (name, name), "pa_run")
            check(name, out, any("/* q */" in r for r in re.findall(r"<\?_(.*?)\?>", out, re.DOTALL)), warns)
        for name, plan, warns in plans:
            gen = generate(server, password, plan)
            check("xml_" + name, gen["raw"], gen["repro"] is not None, warns)
    finally:
        _run_inline(server, password, PA_TEARDOWN, "pa_teardown")
    return results, None


VARS_TEARDOWN = """\
IF DB_ID(N'qrb_vars_db') IS NOT NULL
BEGIN
    ALTER DATABASE qrb_vars_db SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE qrb_vars_db;
END;
"""

VARS_SETUP = VARS_TEARDOWN + """\
CREATE DATABASE qrb_vars_db;
ALTER DATABASE qrb_vars_db SET RECOVERY SIMPLE;
ALTER DATABASE qrb_vars_db SET QUERY_STORE = ON
    (OPERATION_MODE = READ_WRITE, QUERY_CAPTURE_MODE = ALL);
GO
USE qrb_vars_db;
GO
CREATE TABLE dbo.r (id integer NULL);
CREATE TABLE dbo.x (i integer NOT NULL, StatManager integer NOT NULL, [@q] integer NOT NULL);
INSERT dbo.x (i, StatManager, [@q]) VALUES (1, 1, 1), (2, 2, 2);
CREATE TABLE dbo.StatisticsDaily (id integer NULL);
CREATE TABLE dbo.y (i integer NOT NULL CONSTRAINT y_i CHECK (i > 0));
CREATE TYPE dbo.short_name FROM nvarchar(30);
GO
CREATE PROCEDURE dbo.p_inner @a integer = 0, @b decimal(9,2) = 0, @c nvarchar(max) = N'', @d dbo.short_name = N'', @e varchar(20) = '', @f datetime2(3) = NULL AS
SELECT id = 1;
GO
CREATE PROCEDURE dbo.p_outer @a integer, @b decimal(9,2), @c nvarchar(max), @d dbo.short_name, @e varchar(20), @f datetime2(3) AS
BEGIN
    DECLARE @i integer = 1, @l integer = 3;
    DECLARE @t table (id integer);
    INSERT INTO dbo.r /*m_one*/ EXECUTE dbo.p_inner @a;
    INSERT INTO dbo.r /*m_types*/ EXECUTE dbo.p_inner @a, @b, @c, @d, @e, @f;
    INSERT INTO dbo.r /*m_named*/ EXECUTE dbo.p_inner @a = 1, @c = N'@none';
    INSERT INTO dbo.r /*m_mixed*/ EXECUTE dbo.p_inner @a = @l, @b = @b;
    WHILE @i < 3
    BEGIN
        IF EXISTS (SELECT 1 FROM dbo.x AS x /*m_loop*/ WHERE x.i = @i AND x.i <> @l)
            SELECT @i += 1;
        ELSE
            SELECT @i += 1;
    END;
    INSERT INTO @t (id) /*m_table*/ EXECUTE dbo.p_inner;
    SELECT /*m_not @w */ c = N'@s', q = x.[@q], r = @@ROWCOUNT, "@z" = 1 FROM dbo.x AS x;
    DECLARE @own integer = (SELECT /*m_own*/ COUNT_BIG(*) FROM dbo.x AS x);
END;
GO
EXECUTE dbo.p_outer 1, 2, N'c', N'd', 'e', NULL;
GO
SELECT /*m_manager*/ StatManager FROM dbo.x AS x;
GO
/* 2,000 parameters in one text, and 2,000 e-mail addresses in each of three */
DECLARE @names nvarchar(max) = N'', @types nvarchar(max) = N'', @mails nvarchar(max) = N'', @sql nvarchar(max), @i integer = 1;
WHILE @i <= 2000
BEGIN
    SELECT
        @names += N', @p' + CONVERT(nvarchar(10), @i),
        @types += N', @p' + CONVERT(nvarchar(10), @i) + N' integer = 1',
        @mails += N', N''a' + CONVERT(nvarchar(10), @i) + N'@b' + CONVERT(nvarchar(10), @i) + N'.c''',
        @i += 1;
END;
SET @names = STUFF(@names, 1, 2, N'');
SET @types = STUFF(@types, 1, 2, N'');
SET @mails = STUFF(@mails, 1, 2, N'');
SET @sql = N'SELECT /*m_many*/ c = COUNT_BIG(*) FROM dbo.x AS x WHERE x.i IN (' + @names + N');';
EXECUTE sys.sp_executesql @sql, @types;
SET @i = 1;
WHILE @i <= 3
BEGIN
    SET @sql = N'SELECT /*m_mail' + CONVERT(nvarchar(10), @i) + N'*/ c = COUNT_BIG(*) FROM dbo.r AS r WHERE CONVERT(nvarchar(20), r.id) IN (' + @mails + N');';
    EXECUTE sys.sp_executesql @sql;
    SET @i += 1;
END;
GO
UPDATE StatisticsDaily SET /*m_daily*/ id = id;
GO
DBCC CHECKCONSTRAINTS (N'dbo.y') WITH NO_INFOMSGS;
GO
CREATE TABLE #gone (id integer);
SELECT /*m_gone*/ c = COUNT_BIG(*) FROM #gone AS g WHERE 1 = 0;
GO
ALTER TABLE dbo.x ADD plus_one AS (i + 1) PERSISTED;
GO
EXECUTE sys.sp_query_store_flush_db;
GO
SELECT 'TEXTS|' + CONVERT(varchar(20), COUNT_BIG(*))
FROM (VALUES ('%/*m[_]one%'), ('%/*m[_]types%'), ('%/*m[_]named%'), ('%/*m[_]mixed%'), ('%/*m[_]loop%'), ('%/*m[_]table%'),
    ('%/*m[_]not%'), ('%/*m[_]own%'), ('%/*m[_]manager%'), ('(Dummy' + ' int)ALTER%'), ('%dbo.x AS x%'), ('%/*m[_]gone%'),
    ('%/*m[_]many%'), ('%/*m[_]mail3%'), ('%/*m[_]daily%'), ('(@priv[_]cc[_]%')) AS m (marker)
WHERE EXISTS (SELECT 1/0 FROM sys.query_store_query_text AS t WHERE t.query_sql_text LIKE m.marker);
GO
"""


def run_variable_cases(server, password, only=None, verbose=False):
    """Variables that a repro does not declare, texts that SQL Server runs
    itself, and warnings about NULLs. Returns (results, setup error or None)."""
    name = "vars:undeclared"
    if only and only not in name:
        return [], None
    results = []

    def check(ok, label, detail=""):
        results.append((name, ok, label, detail))

    undeclared = "uses variables that the script does not declare: "
    module = "uses parameters of its module that the plan does not list: "
    try:
        # Query Store can start after the first statements: build it again then
        for _attempt in range(3):
            setup = _run_pipe(server, password, VARS_SETUP, "vars_setup")
            errs = find_sql_errors(setup)
            if errs or "TEXTS|16" in setup:
                break
        if errs or "TEXTS|16" not in setup:
            return [], "could not build the variables fixture: errors=%s texts=%s" % (errs[:2], re.findall(r"TEXTS\|\d+", setup))
        path = os.path.join(WORKDIR, "_vars.sql")

        def scripts(args):
            _write_sql(path, "SET NOCOUNT ON;\nEXECUTE dbo.sp_QueryReproBuilder @database_name = N'qrb_vars_db', "
                             "@top = 500%s;\n" % args)
            out = _run_sql_file(server, password, path)
            return out, [m.strip("\r\n").lstrip() for m in re.findall(r"<\?_(.*?)\?>", out, re.DOTALL)]

        started = time.time()
        out, repros = scripts(", @include_maintenance = 1")
        took = time.time() - started
        check(took < 40, "texts with thousands of @ signs take seconds, not minutes", "%.1f seconds" % took)
        check(not find_sql_errors(out) and repros, "the run works", str(find_sql_errors(out)[:2]))
        check("Null value is eliminated" not in out, "no warning about NULLs in an aggregate")

        def repro(marker):
            found = [r for r in repros if marker in r]
            return found[0] if found else ""

        def runs(marker):
            """The verdict of the script, with a value in place of each ?"""
            text = repro(marker)
            head, sep, values = text.rpartition("',\n")
            return execute(server, password, head + sep + values.replace("?", "NULL"))["exec_result"] if text else None

        one = repro("m_one")
        check("N'@a int'" in one and "\n?;" in one.replace("\r", "") and module + "@a." in one,
              "a module parameter is declared, with ? as its value", one[-300:])
        check(runs("m_one") == "PASS", "that script runs with a value", str(runs("m_one")))
        types = repro("m_types")
        check("N'@a int, @b decimal(9,2), @c nvarchar(max), @d [dbo].[short_name], @e varchar(20), @f datetime2(3)'" in types,
              "the types come from the module", types[-400:])
        check(runs("m_types") == "PASS", "and that script runs", str(runs("m_types")))
        named = repro("m_named")
        check(named and undeclared not in named and module not in named and runs("m_named") == "PASS",
              "EXECUTE p @name = is not a variable", named[-300:])
        mixed = repro("m_mixed")
        check(undeclared + "@l." in mixed and module + "@b." in mixed and "N'@b decimal(9,2)'" in mixed,
              "a local variable is named and only the parameter is declared", mixed[:700])
        loop = repro("m_loop")
        # A plan that lists the variables has them declared from there
        check(undeclared + "@i, @l." in loop or ("@i int" in loop and "@l int" in loop),
              "the loop variable of an IF is named or declared", loop[:600])
        table = repro("m_table")
        check("table variable" in table and undeclared not in table, "a table variable has one warning", table[:500])
        clean = repro("m_not")
        check(clean and undeclared not in clean and module not in clean and runs("m_not") == "PASS",
              "strings, comments, quoted names and @@ROWCOUNT are not variables", clean[:500])
        own = repro("m_own")
        check(own and undeclared not in own, "a name that the statement declares is not reported", own[:500])

        dummy = repro("(Dummy int)ALTER")
        check("internal statement that SQL Server runs itself" in dummy,
              "(Dummy int) has the internal query warning", dummy[:400])
        verdict = str(runs("(Dummy int)ALTER"))
        check("Msg 102" in verdict, "and fails as the warning says", verdict)
        out, repros = scripts("")
        check(repros and not repro("(Dummy int)ALTER"), "a default run leaves (Dummy int) out")
        check(not repro("DBCC CHECKCONSTRAINTS"), "a default run leaves the query of DBCC CHECKCONSTRAINTS out")
        check(repro("m_daily"), "a default run keeps an UPDATE of a table StatisticsDaily")
        check(all(repro(m) and undeclared not in repro(m) for m in ("m_many", "m_mail1", "m_mail3")),
              "2,000 parameters or e-mail addresses give no warning")
        check(repro("m_manager"), "a default run keeps a query on a column StatManager")
    finally:
        _run_inline(server, password, VARS_TEARDOWN, "vars_teardown")

    failed = [r for r in results if not r[1]]
    if failed:
        print("FAIL  %s" % name)
        for _n, _ok, label, detail in failed:
            print("        - %s :: %s" % (label, detail))
    else:
        print("PASS  %s" % name)
        if verbose:
            for _n, _ok, label, _d in results:
                print("        - %s" % label)
    return results, None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--server", default="SQL2022")
    ap.add_argument("--password", default="L!nt0044")
    ap.add_argument("--only", default=None, help="substring filter on case name")
    ap.add_argument("--verbose", action="store_true")
    args = ap.parse_args()

    # A failure detail can contain non-ASCII (e.g. the unicode case); make sure
    # printing it never crashes on a Windows console code page.
    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except Exception:
        pass

    print("Running sp_QueryReproBuilder generate-and-execute tests against %s..." % args.server)
    print()

    # Slot A of the wait window fixture runs first, so the plan cases put
    # time between it and slot B.
    ww_state = ww_setup_error = None
    if not args.only or args.only in "waitwindow:whole_window":
        ww_state, ww_setup_error = wait_window_setup(args.server, args.password)
        if ww_setup_error:
            print("ERROR: " + ww_setup_error)
            sys.exit(1)
        # Drop the database even if something between the slots fails. This
        # runs before the WORKDIR cleanup registered at import.
        atexit.register(_run_inline, args.server, args.password, WW_TEARDOWN,
                        "ww_teardown_atexit")

    setup_out = _run_inline(args.server, args.password, FIXTURE_SETUP, "fixture_setup")
    setup_err = find_sql_errors(setup_out)
    if setup_err:
        print("ERROR: could not create the tempdb fixture:")
        for e in setup_err:
            print("  " + e)
        sys.exit(1)

    cases = build_cases()
    if args.only:
        cases = [c for c in cases if args.only in c["name"]]

    results = []
    try:
        for case in cases:
            gen = generate(args.server, args.password, case["plan"])
            ex = None
            need_exec = ("echo_expect" in case["checks"]
                         or case["checks"].get("must_exec")
                         or case["checks"].get("expect_qmark"))
            if gen["repro"] is not None and need_exec:
                ex = execute(args.server, args.password, gen["repro"], echo=case["echo"])
            checks = check_case(case, gen, ex)
            case_failed = any(not ok for (ok, _l, _d) in checks)
            for (ok, label, detail) in checks:
                results.append((case["name"], ok, label, detail))
            if case_failed and not args.verbose:
                exr = ex["exec_result"] if ex else None
                print("FAIL  %s" % case["name"])
                for (ok, label, detail) in checks:
                    if not ok:
                        print("        - %s :: %s" % (label, detail))
                print("        exec_result=%s proc_error=%s" % (exr, gen["proc_error"]))
                if gen["repro"]:
                    print("        repro[:300]=%s" % gen["repro"][:300].replace("\n", "\\n"))
            elif not case_failed:
                print("PASS  %s" % case["name"])
                if args.verbose:
                    for (ok, label, detail) in checks:
                        print("        - %s" % label)
    finally:
        _run_inline(args.server, args.password, FIXTURE_TEARDOWN, "fixture_teardown")

    xt_results, xt_setup_error = run_xmltext_cases(
        args.server, args.password, only=args.only, verbose=args.verbose)
    if xt_setup_error:
        print("ERROR: " + xt_setup_error)
        sys.exit(1)
    results.extend(xt_results)

    if ww_state:
        ww_results, ww_error = run_wait_window_cases(args.server, args.password, ww_state)
        if ww_error:
            print("ERROR: " + ww_error)
            sys.exit(1)
        results.extend(ww_results)

    procname_results, procname_setup_error = run_procname_cases(
        args.server, args.password, only=args.only, verbose=args.verbose)
    if procname_setup_error:
        print("ERROR: " + procname_setup_error)
        sys.exit(1)
    results.extend(procname_results)

    text_results, text_setup_error = run_text_cases(
        args.server, args.password, only=args.only, verbose=args.verbose)
    if text_setup_error:
        print("ERROR: " + text_setup_error)
        sys.exit(1)
    results.extend(text_results)

    notes_results, notes_setup_error = run_notes_cases(
        args.server, args.password, only=args.only, verbose=args.verbose)
    if notes_setup_error:
        print("ERROR: " + notes_setup_error)
        sys.exit(1)
    results.extend(notes_results)

    vars_results, vars_setup_error = run_variable_cases(
        args.server, args.password, only=args.only, verbose=args.verbose)
    if vars_setup_error:
        print("ERROR: " + vars_setup_error)
        sys.exit(1)
    results.extend(vars_results)

    pa_results, pa_setup_error = run_plan_assignment_cases(
        args.server, args.password, only=args.only, verbose=args.verbose)
    if pa_setup_error:
        print("ERROR: " + pa_setup_error)
        sys.exit(1)
    results.extend(pa_results)

    psp_results, psp_setup_error = run_psp_cases(
        args.server, args.password, only=args.only, verbose=args.verbose)
    if psp_setup_error:
        print("ERROR: " + psp_setup_error)
        sys.exit(1)
    results.extend(psp_results)

    val_results, val_setup_error = run_value_cases(
        args.server, args.password, only=args.only, verbose=args.verbose)
    if val_setup_error:
        print("ERROR: " + val_setup_error)
        sys.exit(1)
    results.extend(val_results)

    lv_results, lv_setup_error = run_lastvalue_cases(
        args.server, args.password, only=args.only, verbose=args.verbose)
    if lv_setup_error:
        print("ERROR: " + lv_setup_error)
        sys.exit(1)
    results.extend(lv_results)

    xr_results, xr_setup_error = run_xmlrow_cases(
        args.server, args.password, only=args.only, verbose=args.verbose)
    if xr_setup_error:
        print("ERROR: " + xr_setup_error)
        sys.exit(1)
    results.extend(xr_results)

    mx_results, mx_setup_error = run_maintenance_cases(
        args.server, args.password, only=args.only, verbose=args.verbose)
    if mx_setup_error:
        print("ERROR: " + mx_setup_error)
        sys.exit(1)
    results.extend(mx_results)

    nm_results, nm_setup_error = run_names_cases(
        args.server, args.password, only=args.only, verbose=args.verbose)
    if nm_setup_error:
        print("ERROR: " + nm_setup_error)
        sys.exit(1)
    results.extend(nm_results)

    small_results, small_setup_error = run_small_cases(
        args.server, args.password, only=args.only, verbose=args.verbose)
    if small_setup_error:
        print("ERROR: " + small_setup_error)
        sys.exit(1)
    results.extend(small_results)

    win_results, win_setup_error = run_window_cases(
        args.server, args.password, only=args.only, verbose=args.verbose)
    if win_setup_error:
        print("ERROR: " + win_setup_error)
        sys.exit(1)
    results.extend(win_results)

    passed = sum(1 for (_n, ok, _l, _d) in results if ok)
    failed = sum(1 for (_n, ok, _l, _d) in results if not ok)

    print()
    print("Results: %d passed, %d failed, %d total" % (passed, failed, len(results)))

    if failed:
        sys.exit(1)


if __name__ == "__main__":
    main()
