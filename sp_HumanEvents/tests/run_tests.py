"""
sp_HumanEvents DDL-validity and session-hygiene test harness
============================================================
sp_HumanEvents builds an Extended Events session out of dynamic SQL, samples
events for @seconds_sample seconds, then shreds and returns what it captured.
Its characteristic failure is generating a malformed CREATE EVENT SESSION for
some @event_type / filter-parameter combination -- a "generated script that will
not run" on the target server version. Live event CONTENT is timing-dependent
and thin, so this harness does NOT assert on captured rows; it asserts on the
thing that actually breaks: whether the generated DDL is accepted by SQL Server.

Two levers make that deterministic and fast, with no slow live captures:

  * @keep_alive = 1 creates a PERMANENT session and RETURNs immediately -- no
    WAITFOR sample, no drop (see the @keep_alive = 1 branch of
    sp_HumanEvents.sql that RETURNs after "Session ... created, exiting"). A session that CREATEs successfully is proof the
    generated DDL is valid on this server version. This is the high-value core:
    for every accepted @event_type, and for representative filter parameters,
    the harness runs @keep_alive = 1, asserts the call raised no error, asserts
    the named session now exists, asserts the session carries exactly the events
    that @event_type is supposed to add (read from the authoritative catalog
    sys.server_event_session_events, which cannot be truncated and proves SQL
    Server actually accepted each event), then DROPs the session and asserts it
    is gone.

  * @debug = 1 prints the generated @session_sql with PRINT, in tiles of at
    most 4,000 characters. The harness captures that per event category and
    asserts it contains CREATE EVENT SESSION plus the events expected for the
    category. (The untruncated catalog check above is the authoritative one;
    the debug-text check is a secondary guard.)

Session hygiene is non-negotiable. Every session this proc or this harness
creates is dropped, even on assertion failure:

  * sp_HumanEvents names its sessions predictably:
      HumanEvents_<event_type>_<guid>_<spid>   (one-shot, @keep_alive = 0)
      keeper_HumanEvents_<event_type>[_<custom_name>]   (@keep_alive = 1)
    The harness sweeps BOTH name patterns at start (idempotency: reap anything a
    prior aborted run left) and in a finally block at the end.
  * Each @keep_alive matrix case drops its own session immediately after the
    assertions, so at most one 100MB-ring-buffer session exists at a time.
    (Creating all of them at once demanded ~1.8 GB and drew Msg 701 -- a test
    artifact, not a proc bug; dropping-each-first avoids it.)
  * The short live-sample cases confirm the proc dropped its OWN session: the
    global session count is snapshotted before and after and must be equal.
  * Around the whole run, sys.server_event_sessions is diffed to prove zero net
    new sessions, and the diff is printed.

Usage:
    python run_tests.py [--server SQL2022] [--password L!nt0044] [--part 1/3]

Exits 1 if any assertion fails.
"""

import argparse
from concurrent.futures import ThreadPoolExecutor
import datetime
import os
import re
import shlex
import subprocess
import sys
import tempfile
import time
import uuid


# ---------------------------------------------------------------- error scanning

def find_sql_errors(text):
    """Return any SQL errors of severity 16 or higher found in text.

    go-sqlcmd reports errors on stdout, so callers pass BOTH streams. Matching
    the severity numerically catches Level 16 and higher rather than only the
    literal "Level 16". Note: sp_HumanEvents reports user-input problems with
    RAISERROR severity 11 (invalid @event_type, missing blocked process report,
    etc.); those are intentionally NOT matched here -- they are asserted on by
    text where relevant. A malformed CREATE EVENT SESSION shows up as a failed
    create (session absent) rather than only as a severe Msg, so the presence
    checks below are the real gate.
    """
    if not text:
        return []
    return re.findall(r"Msg \d+, Level (?:1[6-9]|2\d)[^\n]*", text)


# ---------------------------------------------------------------- sqlcmd plumbing

def _sqlcmd_prefix():
    """The sqlcmd binary plus any connection args, overridable via environment so
    one harness runs both locally and in CI. Locally SQLCMD_BIN defaults to the
    go-based 'sqlcmd' on PATH and SQLCMD_CONN_ARGS is empty; CI points SQLCMD_BIN
    at its own binary and sets SQLCMD_CONN_ARGS to '-C -N disable' -- trust the
    self-signed cert and disable encryption, since the modern Go TLS stack
    rejects the SQL Server 2017 container's certificate outright."""
    return [os.environ.get("SQLCMD_BIN", "sqlcmd")] + shlex.split(
        os.environ.get("SQLCMD_CONN_ARGS", ""))


def _sqlcmd(server, password, sql, database="master",
            query_timeout=None, subprocess_timeout=120):
    """Run a batch and return (stdout, stderr) decoded as UTF-8.

    Capturing bytes and decoding UTF-8 keeps any non-ASCII output from being
    mangled by the Windows console code page. -h -1 drops result-set headers so
    the RESULT| marker lines the batches emit are the only structured output.
    query_timeout maps to sqlcmd -t (a query timeout that sends an attention and
    cancels the batch server-side -- used to stop the never-ending collector
    loop); subprocess_timeout is a hard backstop on the whole process.
    """
    cmd = _sqlcmd_prefix() + [
        "-S", server, "-U", "sa", "-P", password,
        "-d", database,
        "-W",            # trim trailing spaces
        "-h", "-1",      # no result-set headers
        "-y", "0",       # unlimited variable column width (no truncation)
        "-w", "65535",   # do not wrap wide rows
    ]
    if query_timeout is not None:
        cmd += ["-t", str(query_timeout)]
    cmd += ["-Q", sql]
    try:
        r = subprocess.run(cmd, capture_output=True, timeout=subprocess_timeout)
    except subprocess.TimeoutExpired as e:
        out = (e.stdout or b"").decode("utf-8", errors="replace")
        err = (e.stderr or b"").decode("utf-8", errors="replace")
        return out, err + "\n[subprocess timeout]"
    out = (r.stdout or b"").decode("utf-8", errors="replace")
    err = (r.stderr or b"").decode("utf-8", errors="replace")
    return out, err


def _esc(s):
    """Escape a T-SQL single-quoted literal."""
    return str(s).replace("'", "''")


# ---------------------------------------------------------------- RESULT parsing

def parse_results(out):
    """Collect the RESULT| marker lines a batch emits into a dict."""
    d = {
        "events": set(), "proc_ok": False, "proc_error": None,
        "exists": None, "dropped": None, "gone": None,
        "before": None, "after": None, "tables": set(), "views": set(),
        "caps": {},
    }
    for line in out.splitlines():
        line = line.strip()
        if not line.startswith("RESULT|"):
            continue
        parts = line.split("|", 2)
        key = parts[1] if len(parts) > 1 else ""
        val = parts[2] if len(parts) > 2 else ""
        if key == "event":
            d["events"].add(val)
        elif key == "table":
            d["tables"].add(val)
        elif key == "view":
            d["views"].add(val)
        elif key == "proc_ok":
            d["proc_ok"] = (val == "1")
        elif key == "proc_error":
            d["proc_error"] = val
        elif key == "exists":
            d["exists"] = (val == "1")
        elif key == "dropped":
            d["dropped"] = (val == "1")
        elif key == "gone":
            d["gone"] = (val == "1")
        elif key in ("before", "after"):
            try:
                d[key] = int(val)
            except ValueError:
                d[key] = None
        elif key == "cap":
            sub = val.split("|", 1)
            if len(sub) == 2:
                d["caps"][sub[0]] = sub[1]
    return d


# ---------------------------------------------------------------- event mapping

def category_of(event_type):
    """Replicate the proc's event-type routing (the CASE around line 1650):
    %lock% then %quer% then %wait% then %recomp% then (%comp% and not %re%).
    Order matters; this mirrors it exactly."""
    et = event_type.lower()
    if "lock" in et:
        return "blocking"
    if "quer" in et:
        return "query"
    if "wait" in et:
        return "waits"
    if "recomp" in et:
        return "recompiles"
    if "comp" in et and "re" not in et:
        return "compiles"
    return None


def expected_events(event_type, caps, skip_plans=False):
    """Return the SET of event names sp_HumanEvents should attach for this
    event_type on this server, version-aware. Verified live against
    sys.server_event_session_events on SQL Server 2022."""
    cat = category_of(event_type)
    v = caps["v"]
    ce = caps["compile_events"]
    pe = caps["param_events"]
    if cat == "query":
        evs = ["module_end", "rpc_completed",
               "sp_statement_completed", "sql_statement_completed"]
        if not skip_plans:
            evs.append("query_post_execution_showplan")
        return set(evs)
    if cat == "waits":
        # proc keys purely on @v: wait_completed on 2014+, wait_info on 2012.
        return set(["wait_completed"]) if v > 11 else set(["wait_info"])
    if cat == "blocking":
        return set(["blocked_process_report"])
    if cat == "compiles":
        if ce:
            evs = ["sql_statement_post_compile"]
        else:
            evs = ["uncached_sql_batch_statistics", "sql_statement_recompile"]
        if pe:
            evs.append("query_parameterization_data")
        return set(evs)
    if cat == "recompiles":
        return set(["sql_statement_post_compile"]) if ce else set(["sql_statement_recompile"])
    return set()


def session_name(event_type, custom_name=None):
    n = "keeper_HumanEvents_" + event_type.lower()
    if custom_name:
        n += "_" + custom_name
    return n


def build_params(params):
    """Turn [(name, value, kind)] into a T-SQL argument tail."""
    s = ""
    for (name, value, kind) in params:
        if kind == "str":
            s += ", %s = N'%s'" % (name, _esc(value))
        else:  # int / bit
            s += ", %s = %s" % (name, value)
    return s


# ---------------------------------------------------------------- session sweeps

SWEEP_PREDICATE = (
    "s.name LIKE N'HumanEvents[_]%' OR s.name LIKE N'keeper[_]HumanEvents[_]%'"
)


def list_he_sessions(server, password):
    """Return the sorted list of sp_HumanEvents-owned session names present."""
    sql = (
        "SET NOCOUNT ON; SELECT line = 'RESULT|event|' + s.name "
        "FROM sys.server_event_sessions AS s WHERE " + SWEEP_PREDICATE + ";"
    )
    out, _ = _sqlcmd(server, password, sql)
    return sorted(parse_results(out)["events"])


def sweep_he_sessions(server, password):
    """Drop every sp_HumanEvents-owned session. These names are created only by
    sp_HumanEvents (naming contract documented in the proc's own cleanup), so
    sweeping them is safe and makes the suite idempotent."""
    sql = (
        "SET NOCOUNT ON; DECLARE @drop nvarchar(max) = N''; "
        "SELECT @drop += N'DROP EVENT SESSION ' + QUOTENAME(s.name) + N' ON SERVER;' + NCHAR(10) "
        "FROM sys.server_event_sessions AS s WHERE " + SWEEP_PREDICATE + "; "
        "IF LEN(@drop) > 0 EXECUTE sys.sp_executesql @drop;"
    )
    return _sqlcmd(server, password, sql)


# ---------------------------------------------------------------- batch builders

def keepalive_batch(event_type, sname, params_sql):
    """Create a keep_alive session, report existence + its events, drop it,
    report gone -- all as RESULT| marker lines."""
    exists_expr = (
        "CASE WHEN EXISTS (SELECT 1 FROM sys.server_event_sessions AS s "
        "WHERE s.name = N'" + sname + "') THEN 1 ELSE 0 END"
    )
    return (
        "SET NOCOUNT ON;\n"
        "BEGIN TRY\n"
        "    EXECUTE dbo.sp_HumanEvents @event_type = N'" + event_type + "', "
        "@keep_alive = 1" + params_sql + ";\n"
        "    SELECT line = 'RESULT|proc_ok|1';\n"
        "END TRY\n"
        "BEGIN CATCH\n"
        "    SELECT line = 'RESULT|proc_error|' + "
        "LEFT(REPLACE(REPLACE(ERROR_MESSAGE(), CHAR(13), N' '), CHAR(10), N' '), 240);\n"
        "END CATCH;\n"
        "SELECT line = 'RESULT|exists|' + CONVERT(varchar(2), " + exists_expr + ");\n"
        "SELECT line = 'RESULT|event|' + sese.name "
        "FROM sys.server_event_sessions AS ses "
        "JOIN sys.server_event_session_events AS sese "
        "ON sese.event_session_id = ses.event_session_id "
        "WHERE ses.name = N'" + sname + "';\n"
        "IF EXISTS (SELECT 1 FROM sys.server_event_sessions AS s WHERE s.name = N'" + sname + "')\n"
        "BEGIN\n"
        "    BEGIN TRY EXECUTE (N'DROP EVENT SESSION " + sname + " ON SERVER;'); "
        "SELECT line = 'RESULT|dropped|1'; END TRY\n"
        "    BEGIN CATCH SELECT line = 'RESULT|dropped|0'; END CATCH;\n"
        "END;\n"
        "SELECT line = 'RESULT|gone|' + CONVERT(varchar(2), "
        "CASE WHEN EXISTS (SELECT 1 FROM sys.server_event_sessions AS s "
        "WHERE s.name = N'" + sname + "') THEN 0 ELSE 1 END);\n"
    )


# ---------------------------------------------------------------- results object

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


# ---------------------------------------------------------------- capability probe

def detect_caps(server, password):
    """Read version and XE capabilities so the expected-event sets are correct
    for whatever version we are pointed at."""
    sql = (
        "SET NOCOUNT ON;\n"
        "SELECT line = 'RESULT|cap|installed|' + CASE WHEN OBJECT_ID(N'dbo.sp_HumanEvents', N'P') IS NOT NULL THEN '1' ELSE '0' END;\n"
        "SELECT line = 'RESULT|cap|v|' + CONVERT(varchar(11), CONVERT(integer, PARSENAME(CONVERT(nvarchar(128), SERVERPROPERTY('ProductVersion')), 4)));\n"
        "SELECT line = 'RESULT|cap|mv|' + CONVERT(varchar(11), CONVERT(integer, PARSENAME(CONVERT(nvarchar(128), SERVERPROPERTY('ProductVersion')), 2)));\n"
        "SELECT line = 'RESULT|cap|azure|' + CASE WHEN CONVERT(integer, SERVERPROPERTY('EngineEdition')) = 5 THEN '1' ELSE '0' END;\n"
        "SELECT line = 'RESULT|cap|compile_events|' + CASE WHEN EXISTS (SELECT 1 FROM sys.dm_xe_objects AS o WHERE o.name = N'sql_statement_post_compile') THEN '1' ELSE '0' END;\n"
        "SELECT line = 'RESULT|cap|param_events|' + CASE WHEN EXISTS (SELECT 1 FROM sys.dm_xe_objects AS o WHERE o.name = N'query_parameterization_data') THEN '1' ELSE '0' END;\n"
        "SELECT line = 'RESULT|cap|bpr|' + CONVERT(varchar(11), ISNULL((SELECT CONVERT(integer, c.value_in_use) FROM sys.configurations AS c WHERE c.name = N'blocked process threshold (s)'), -1));\n"
    )
    out, err = _sqlcmd(server, password, sql)
    raw = parse_results(out)["caps"]
    return {
        "installed": raw.get("installed") == "1",
        "v": int(raw.get("v", "0") or "0"),
        "mv": int(raw.get("mv", "0") or "0"),
        "azure": raw.get("azure") == "1",
        "compile_events": raw.get("compile_events") == "1",
        "param_events": raw.get("param_events") == "1",
        "bpr": int(raw.get("bpr", "-1") or "-1"),
    }, (out, err)


# ---------------------------------------------------------------- config helpers

def get_config(server, password, name):
    sql = (
        "SET NOCOUNT ON; SELECT line = 'RESULT|before|' + "
        "CONVERT(varchar(11), CONVERT(integer, c.value_in_use)) "
        "FROM sys.configurations AS c WHERE c.name = N'" + _esc(name) + "';"
    )
    out, _ = _sqlcmd(server, password, sql)
    return parse_results(out)["before"]


def set_config(server, password, name, value):
    sql = (
        "SET NOCOUNT ON; EXECUTE sys.sp_configure '" + _esc(name) + "', "
        + str(value) + "; RECONFIGURE;"
    )
    return _sqlcmd(server, password, sql)


# ---------------------------------------------------------------- test groups

def matrix_case(server, password, R, group, label, event_type,
                params, caps, skip_plans=False, custom_name=None):
    sname = session_name(event_type, custom_name)
    params_sql = build_params(params)
    if skip_plans:
        params_sql += ", @skip_plans = 1"
    if custom_name:
        params_sql += ", @custom_name = N'" + _esc(custom_name) + "'"
    out, err = _sqlcmd(server, password, keepalive_batch(event_type, sname, params_sql))
    combined = out + "\n" + err
    d = parse_results(out)
    exp = expected_events(event_type, caps, skip_plans)
    # sql_statement_completed can't filter on an object, so it is left out
    if any(p[0] == "@object_name" for p in params):
        exp.discard("sql_statement_completed")

    R.check(group, "%s: no severe SQL error" % label,
            not find_sql_errors(combined), str(find_sql_errors(combined)))
    R.check(group, "%s: proc raised no error" % label,
            d["proc_ok"] and not d["proc_error"],
            "proc_error=%s" % d["proc_error"])
    R.check(group, "%s: session '%s' created" % (label, sname),
            d["exists"] is True, "exists=%s" % d["exists"])
    R.check(group, "%s: events == %s" % (label, sorted(exp)),
            d["events"] == exp,
            "got %s" % sorted(d["events"]))
    R.check(group, "%s: session dropped and gone" % label,
            d["gone"] is True, "gone=%s dropped=%s" % (d["gone"], d["dropped"]))
    # Belt-and-suspenders: nothing left behind by THIS case.
    return sname


def group_matrix_base(server, password, R, caps):
    all_types = [
        "waits", "blocking", "locking", "queries", "compiles", "recompiles",
        "wait", "block", "blocks", "lock", "locks", "query",
        "compile", "recompile", "compilation", "recompilation",
        "compilations", "recompilations",
    ]
    for et in all_types:
        matrix_case(server, password, R, "Matrix-Base", et, et, [], caps)


def group_matrix_filters(server, password, R, caps):
    cases = [
        ("query+duration+db", "query",
         [("@query_duration_ms", 1000, "int"), ("@database_name", "master", "str")], {}),
        ("query+memory+app+host+user", "query",
         [("@requested_memory_mb", 512, "int"),
          ("@client_app_name", "HE_TestApp", "str"),
          ("@client_hostname", "HE_TestHost", "str"),
          ("@username", "HE_TestUser", "str")], {}),
        ("query+session_sample", "query",
         [("@session_id", "sample", "str"), ("@sample_divisor", 3, "int")], {}),
        ("query+object", "query",
         [("@object_name", "spt_values", "str")], {}),
        ("query+skip_plans", "query", [], {"skip_plans": True}),
        ("query+custom_name", "query", [], {"custom_name": "unittest"}),
        ("waits+types+duration", "waits",
         [("@wait_type", "SOS_SCHEDULER_YIELD,CXPACKET", "str"),
          ("@wait_duration_ms", 5, "int")], {}),
        ("waits+all+danger", "waits",
         [("@wait_type", "ALL", "str"), ("@gimme_danger", 1, "bit")], {}),
        ("blocking+duration", "blocking",
         [("@blocking_duration_ms", 5000, "int")], {}),
        ("blocking+object", "blocking",
         [("@database_name", "master", "str"),
          ("@object_name", "spt_values", "str"),
          ("@object_schema", "dbo", "str"),
          ("@blocking_duration_ms", 1000, "int")], {}),
        ("compiles+app", "compiles",
         [("@client_app_name", "HE_TestApp", "str")], {}),
        ("recompiles+db", "recompiles",
         [("@database_name", "master", "str")], {}),
    ]
    for (label, et, params, opts) in cases:
        matrix_case(server, password, R, "Matrix-Filter", label, et, params, caps,
                    skip_plans=opts.get("skip_plans", False),
                    custom_name=opts.get("custom_name"))


def group_debug_ddl(server, password, R, caps):
    """Capture the @debug = 1 generated @session_sql per event category and
    assert it contains CREATE EVENT SESSION and each expected event."""
    reps = ["query", "waits", "blocking", "compiles", "recompiles"]
    first = True
    for et in reps:
        sname = session_name(et)
        batch = (
            "SET NOCOUNT ON;\n"
            "EXECUTE dbo.sp_HumanEvents @event_type = N'" + et + "', "
            "@keep_alive = 1, @debug = 1;\n"
            "IF EXISTS (SELECT 1 FROM sys.server_event_sessions AS s WHERE s.name = N'" + sname + "') "
            "EXECUTE (N'DROP EVENT SESSION " + sname + " ON SERVER;');\n"
        )
        out, err = _sqlcmd(server, password, batch)
        combined = out + "\n" + err
        exp = expected_events(et, caps)
        R.check("DebugDDL", "%s: no severe SQL error" % et,
                not find_sql_errors(combined), str(find_sql_errors(combined)))
        R.check("DebugDDL", "%s: debug prints CREATE EVENT SESSION for %s" % (et, sname),
                ("CREATE EVENT SESSION" in combined) and (sname in combined),
                "CREATE EVENT SESSION or session name not found in debug output")
        for ev in sorted(exp):
            R.check("DebugDDL", "%s: debug DDL names event %s" % (et, ev),
                    ev in combined, "event %s not present in debug text" % ev)
        if first:
            R.check("DebugDDL", "%s: @debug emits diagnostic markers" % et,
                    "Setting up the event session" in combined,
                    "expected diagnostic marker not found")
            first = False


def group_smoke(server, password, R, caps):
    # ---- @help = 1 -------------------------------------------------------
    help_batch = (
        "SET NOCOUNT ON;\n"
        "EXECUTE dbo.sp_HumanEvents @help = 1;\n"
        "SELECT line = 'RESULT|after|' + CONVERT(varchar(11), COUNT_BIG(*)) "
        "FROM sys.server_event_sessions AS s WHERE " + SWEEP_PREDICATE + ";\n"
    )
    out, err = _sqlcmd(server, password, help_batch)
    combined = out + "\n" + err
    d = parse_results(out)
    R.check("Smoke", "@help = 1: no severe SQL error",
            not find_sql_errors(combined), str(find_sql_errors(combined)))
    R.check("Smoke", "@help = 1: returns help text",
            "allow me to reintroduce myself" in combined,
            "help introduction text not found")
    R.check("Smoke", "@help = 1: creates no session",
            d["after"] == 0, "session count after @help = %s" % d["after"])

    # ---- invalid @event_type --------------------------------------------
    bad_batch = (
        "SET NOCOUNT ON;\n"
        "BEGIN TRY\n"
        "    EXECUTE dbo.sp_HumanEvents @event_type = N'garbage', @keep_alive = 1;\n"
        "    SELECT line = 'RESULT|proc_ok|1';\n"
        "END TRY\n"
        "BEGIN CATCH\n"
        "    SELECT line = 'RESULT|proc_error|' + "
        "LEFT(REPLACE(REPLACE(ERROR_MESSAGE(), CHAR(13), N' '), CHAR(10), N' '), 240);\n"
        "END CATCH;\n"
        "SELECT line = 'RESULT|after|' + CONVERT(varchar(11), COUNT_BIG(*)) "
        "FROM sys.server_event_sessions AS s WHERE s.name = N'keeper_HumanEvents_garbage';\n"
    )
    out, err = _sqlcmd(server, password, bad_batch)
    combined = out + "\n" + err
    d = parse_results(out)
    R.check("Smoke", "invalid @event_type: no severe SQL error (rejected at sev 11)",
            not find_sql_errors(combined), str(find_sql_errors(combined)))
    R.check("Smoke", "invalid @event_type: rejected with the validation message",
            "What on earth" in combined,
            "expected @event_type validation message not found")
    R.check("Smoke", "invalid @event_type: no session created",
            d["after"] == 0, "a keeper_HumanEvents_garbage session exists")


def group_live_sample(server, password, R, caps):
    """The full create/sample/query/drop path with a small @seconds_sample.
    Empty capture is expected and must NOT error, and the proc must drop its
    own throwaway session (global session count before == after)."""
    cases = [
        ("waits", [("@wait_duration_ms", 1, "int")]),
        ("query", [("@query_duration_ms", 0, "int")]),
    ]
    for (et, params) in cases:
        batch = (
            "SET NOCOUNT ON;\n"
            "SELECT line = 'RESULT|before|' + CONVERT(varchar(11), COUNT_BIG(*)) "
            "FROM sys.server_event_sessions AS s WHERE " + SWEEP_PREDICATE + ";\n"
            "BEGIN TRY\n"
            "    EXECUTE dbo.sp_HumanEvents @event_type = N'" + et + "', "
            "@seconds_sample = 3" + build_params(params) + ";\n"
            "    SELECT line = 'RESULT|proc_ok|1';\n"
            "END TRY\n"
            "BEGIN CATCH\n"
            "    SELECT line = 'RESULT|proc_error|' + "
            "LEFT(REPLACE(REPLACE(ERROR_MESSAGE(), CHAR(13), N' '), CHAR(10), N' '), 240);\n"
            "END CATCH;\n"
            "SELECT line = 'RESULT|after|' + CONVERT(varchar(11), COUNT_BIG(*)) "
            "FROM sys.server_event_sessions AS s WHERE " + SWEEP_PREDICATE + ";\n"
        )
        out, err = _sqlcmd(server, password, batch, subprocess_timeout=60)
        combined = out + "\n" + err
        d = parse_results(out)
        R.check("LiveSample", "%s 3s sample: no severe SQL error" % et,
                not find_sql_errors(combined), str(find_sql_errors(combined)))
        R.check("LiveSample", "%s 3s sample: proc completed (empty capture OK)" % et,
                d["proc_ok"] and not d["proc_error"],
                "proc_error=%s" % d["proc_error"])
        R.check("LiveSample", "%s 3s sample: proc dropped its own session (net 0)" % et,
                d["before"] is not None and d["after"] == d["before"],
                "before=%s after=%s" % (d["before"], d["after"]))


def group_orphan_cleanup(server, password, R, caps):
    """Startup cleanup of one-shot sessions. A running session named
    HumanEvents_<event_type>_<guid>_<spid> is dropped when that spid is not
    executing sp_HumanEvents (here: spid 9999, no such connection). A running
    session with no spid in its name (an older version's) is left alone for 10
    minutes. The harness sweep reaps the second one afterwards."""
    fake = ("CREATE EVENT SESSION %s ON SERVER ADD EVENT sqlos.wait_info(ACTION(sqlserver.session_id)) "
            "ADD TARGET package0.ring_buffer WITH (STARTUP_STATE = OFF); "
            "ALTER EVENT SESSION %s ON SERVER STATE = START;")
    dead = "HumanEvents_waits_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa_9999"
    legacy = "HumanEvents_waits_bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
    batch = (
        "SET NOCOUNT ON;\n"
        "EXECUTE (N'" + fake % (dead, dead) + "');\n"
        "EXECUTE (N'" + fake % (legacy, legacy) + "');\n"
        "BEGIN TRY\n"
        "    EXECUTE dbo.sp_HumanEvents @event_type = N'waits', @seconds_sample = 1, "
        "@wait_duration_ms = 100000;\n"
        "    SELECT line = 'RESULT|proc_ok|1';\n"
        "END TRY\n"
        "BEGIN CATCH\n"
        "    SELECT line = 'RESULT|proc_error|' + "
        "LEFT(REPLACE(REPLACE(ERROR_MESSAGE(), CHAR(13), N' '), CHAR(10), N' '), 240);\n"
        "END CATCH;\n"
        "SELECT line = 'RESULT|gone|' + CONVERT(varchar(1), "
        "CASE WHEN EXISTS (SELECT 1/0 FROM sys.server_event_sessions AS s WHERE s.name = N'" + dead + "') "
        "THEN 0 ELSE 1 END);\n"
        "SELECT line = 'RESULT|exists|' + CONVERT(varchar(1), "
        "CASE WHEN EXISTS (SELECT 1/0 FROM sys.server_event_sessions AS s WHERE s.name = N'" + legacy + "') "
        "THEN 1 ELSE 0 END);\n"
    )
    out, err = _sqlcmd(server, password, batch, subprocess_timeout=60)
    combined = out + "\n" + err
    d = parse_results(out)
    R.check("OrphanCleanup", "run with fake one-shot sessions: no severe SQL error",
            not find_sql_errors(combined), str(find_sql_errors(combined)))
    R.check("OrphanCleanup", "running one-shot session whose spid is not executing sp_HumanEvents is dropped",
            d["gone"] is True, "gone=%s" % d["gone"])
    R.check("OrphanCleanup", "running session with no spid in its name is kept while under 10 minutes",
            d["exists"] is True, "exists=%s" % d["exists"])
    sweep_he_sessions(server, password)


def group_foreign_names(server, password, R, caps):
    """Sessions, tables and views that only look like the procedure's own are
    kept by a normal run, by @cleanup = 1 and by the logging run."""
    G = "ForeignNames"
    db = "fix_dd_1256_test"
    guid = "cccccccccccccccccccccccccccccccc"
    foreign = ("HumanEvents_Audit", "HumanEvents_waits_audit", "HumanEvents_audit_" + guid,
               "HumanEvents_waits_" + guid + "_12x")
    foreign_keeper = "keeper_HumanEvents_Audit"
    ours = ("HumanEvents_waits_" + guid, "HumanEvents_WAITS_" + guid.upper() + "_9999")
    drop_db = (
        "IF DB_ID('" + db + "') IS NOT NULL BEGIN "
        "ALTER DATABASE [" + db + "] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; "
        "DROP DATABASE [" + db + "]; END;")

    def run(sql, database="master", timeout=60):
        out, err = _sqlcmd(server, password, "SET NOCOUNT ON; " + sql,
                           database=database, subprocess_timeout=timeout)
        return out + "\n" + err

    def make(*names):
        return run(" ".join("CREATE EVENT SESSION [" + n + "] ON SERVER "
                            "ADD EVENT sqlserver.error_reported;" for n in names))

    def sessions():
        return parse_results(run("SELECT line = 'RESULT|event|' + s.name "
                                 "FROM sys.server_event_sessions AS s;"))["events"]

    def objects():
        d = parse_results(run("SELECT line = 'RESULT|table|' + t.name FROM sys.tables AS t; "
                              "SELECT line = 'RESULT|view|' + v.name FROM sys.views AS v;", db))
        return d["tables"] | d["views"]

    def drop_sessions():
        run(" ".join("IF EXISTS (SELECT 1 FROM sys.server_event_sessions WHERE name = N'" + n + "') "
                     "DROP EVENT SESSION [" + n + "] ON SERVER;"
                     for n in foreign + (foreign_keeper,) + ours))

    drop_sessions()
    try:
        o = run(drop_db + " CREATE DATABASE [" + db + "];")
        o += make(*(foreign + (foreign_keeper,) + ours))
        R.check(G, "setup", not find_sql_errors(o), str(find_sql_errors(o)))

        o = run("EXECUTE dbo.sp_HumanEvents @event_type = N'waits', @seconds_sample = 1, "
                "@wait_duration_ms = 100000;")
        left = sessions()
        R.check(G, "a normal run keeps sessions that are not in the full form",
                set(foreign + (foreign_keeper,)) <= left and not find_sql_errors(o),
                "%s %s" % (sorted(left), find_sql_errors(o)))
        R.check(G, "a normal run drops its own stopped sessions, with and without a spid",
                not set(ours) & left, sorted(left))

        make(*(ours + ("keeper_HumanEvents_waits_custom",)))
        for sql in ("CREATE TABLE dbo.keeper_HumanEvents_audit (id integer);",
                    "CREATE TABLE dbo.keeper_HumanEvents_waits_custom (id integer);",
                    "CREATE TABLE dbo.keeper_HumanEvents_compiles_parameterization (id integer);",
                    "EXECUTE (N'CREATE VIEW dbo.HumanEvents_Mine AS SELECT x = 1;');",
                    "EXECUTE (N'CREATE VIEW dbo.HumanEvents_WaitsTotal AS SELECT x = 1;');"):
            run(sql, db)
        o = run("EXECUTE dbo.sp_HumanEvents @cleanup = 1, @output_database_name = N'" + db + "', "
                "@output_schema_name = N'dbo';")
        left = sessions()
        R.check(G, "@cleanup = 1 keeps sessions that are not its own",
                set(foreign + (foreign_keeper,)) <= left and not find_sql_errors(o),
                "%s %s" % (sorted(left), find_sql_errors(o)))
        R.check(G, "@cleanup = 1 drops its own sessions",
                not (set(ours) | {"keeper_HumanEvents_waits_custom"}) & left, sorted(left))
        left = objects()
        R.check(G, "@cleanup = 1 drops its own tables and views and keeps the others",
                left == {"keeper_HumanEvents_audit", "HumanEvents_Mine"}, sorted(left))

        # A log table of the right name that somebody else made
        drop_sessions()
        run("CREATE TABLE dbo.keeper_HumanEvents_waits (id integer, note varchar(10), event_time datetime2); "
            "INSERT dbo.keeper_HumanEvents_waits VALUES (1, 'old', '20200101'), (2, 'new', SYSDATETIME());", db)
        out, err = _sqlcmd(server, password,
                           "SET NOCOUNT ON; EXECUTE dbo.sp_HumanEvents @event_type = N'waits', "
                           "@keep_alive = 1, @output_database_name = N'" + db + "', "
                           "@output_schema_name = N'dbo';", query_timeout=15, subprocess_timeout=60)
        state = run("SELECT line = 'RESULT|table|' + CONVERT(varchar(10), COUNT_BIG(*)) + '/' + "
                    "ISNULL(CONVERT(varchar(10), COL_LENGTH(N'dbo.keeper_HumanEvents_waits', N'event_time_utc')), 'none') "
                    "FROM dbo.keeper_HumanEvents_waits;", db)
        R.check(G, "logging stops at a table that is not a log table, and changes nothing in it",
                parse_results(state)["tables"] == {"2/none"} and "Level 11" in out + err,
                state.strip() + (out + err)[-300:])
    finally:
        drop_sessions()
        sweep_he_sessions(server, password)
        run(drop_db)


def group_collector(server, password, R, caps):
    """Logging-to-table mode: @keep_alive = 1 with @output_database_name enters
    an unbounded collector loop that creates permanent tables/views for keeper
    sessions and harvests into them forever. The tables are created in the first
    pass (well under a second), so the harness runs it with a query timeout
    (-t) that sends an attention and cleanly cancels the loop server-side, then
    asserts the logging objects were created. It then exercises the proc's own
    @cleanup = 1 teardown path and asserts the proc removed the session, tables,
    and views itself. Everything is created in and dropped with a throwaway
    scratch database.

    (This group runs last, after every matrix case has dropped its own session,
    so no other keeper_HumanEvents_ session exists when @cleanup = 1 -- which
    sweeps keeper sessions server-wide -- is invoked.)"""
    db = "sp_HumanEvents_test_scratch"
    sname = "keeper_HumanEvents_waits"
    sname_q = "keeper_HumanEvents_query"
    drop_db = (
        "IF DB_ID('" + db + "') IS NOT NULL BEGIN "
        "ALTER DATABASE [" + db + "] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; "
        "DROP DATABASE [" + db + "]; END;"
    )
    # Idempotent setup.
    out, err = _sqlcmd(server, password,
                       "SET NOCOUNT ON; " + drop_db + " CREATE DATABASE [" + db + "];")
    setup_err = find_sql_errors(out) + find_sql_errors(err)
    R.check("Collector", "setup: scratch database created", not setup_err, str(setup_err))
    if setup_err:
        _sqlcmd(server, password, "SET NOCOUNT ON; " + drop_db)
        return

    want_views = {"HumanEvents_WaitsByDatabase",
                  "HumanEvents_WaitsByQueryAndDatabase",
                  "HumanEvents_WaitsTotal"}
    obj_chk = (
        "SET NOCOUNT ON;\n"
        "SELECT line = 'RESULT|table|' + t.name FROM sys.tables AS t;\n"
        "SELECT line = 'RESULT|view|' + v.name FROM sys.views AS v;\n"
    )

    try:
        collector = (
            "SET NOCOUNT ON; EXECUTE dbo.sp_HumanEvents "
            "@event_type = N'waits', @keep_alive = 1, @wait_duration_ms = 1, "
            "@output_database_name = N'" + db + "', @output_schema_name = N'dbo';"
        )
        # -t 15: the loop never returns on its own; time it out. Table creation
        # happens in the first pass, long before this fires.
        out, err = _sqlcmd(server, password, collector,
                           query_timeout=15, subprocess_timeout=60)
        combined = out + "\n" + err
        # The timeout itself is not a severe Msg; only real errors count.
        R.check("Collector", "collector run: no severe SQL error",
                not find_sql_errors(combined), str(find_sql_errors(combined)))

        out2, err2 = _sqlcmd(server, password, obj_chk, database=db)
        d = parse_results(out2)
        R.check("Collector", "collector created base table keeper_HumanEvents_waits",
                "keeper_HumanEvents_waits" in d["tables"],
                "tables=%s" % sorted(d["tables"]))
        R.check("Collector", "collector created waits views (%s)" % sorted(want_views),
                want_views <= d["views"], "views=%s" % sorted(d["views"]))

        # ----- exercise the proc's own @cleanup = 1 teardown ------------
        cleanup = (
            "SET NOCOUNT ON;\n"
            "BEGIN TRY\n"
            "    EXECUTE dbo.sp_HumanEvents @event_type = N'waits', @cleanup = 1, "
            "@output_database_name = N'" + db + "', @output_schema_name = N'dbo';\n"
            "    SELECT line = 'RESULT|proc_ok|1';\n"
            "END TRY\n"
            "BEGIN CATCH\n"
            "    SELECT line = 'RESULT|proc_error|' + "
            "LEFT(REPLACE(REPLACE(ERROR_MESSAGE(), CHAR(13), N' '), CHAR(10), N' '), 240);\n"
            "END CATCH;\n"
        )
        outc, errc = _sqlcmd(server, password, cleanup)
        dc = parse_results(outc)
        R.check("Collector", "@cleanup = 1: no severe SQL error",
                not find_sql_errors(outc + "\n" + errc),
                str(find_sql_errors(outc + "\n" + errc)))
        R.check("Collector", "@cleanup = 1: proc raised no error",
                dc["proc_ok"] and not dc["proc_error"],
                "proc_error=%s" % dc["proc_error"])

        out3, _ = _sqlcmd(server, password, obj_chk, database=db)
        d3 = parse_results(out3)
        R.check("Collector", "@cleanup = 1 removed the logging tables",
                "keeper_HumanEvents_waits" not in d3["tables"],
                "tables still present: %s" % sorted(d3["tables"]))
        R.check("Collector", "@cleanup = 1 removed the logging views",
                not (want_views & d3["views"]),
                "views still present: %s" % sorted(d3["views"] & want_views))
        out4, _ = _sqlcmd(server, password,
                          "SET NOCOUNT ON; SELECT line = 'RESULT|gone|' + CONVERT(varchar(2), "
                          "CASE WHEN EXISTS (SELECT 1 FROM sys.server_event_sessions AS s "
                          "WHERE s.name = N'" + sname + "') THEN 0 ELSE 1 END);")
        R.check("Collector", "@cleanup = 1 dropped the keeper session",
                parse_results(out4)["gone"] is True,
                "keeper session still present after @cleanup")

        # ----- second case: query + @skip_plans = 1 ----------------------
        # Regression test for the HumanEvents_Queries_np view-name bug: the
        # #view_check row for the no-plans view was inserted under the
        # literal 'HumanEvents_Queries' instead of 'HumanEvents_Queries_np',
        # so the schema-qualify REPLACE in the view loop matched the
        # 'HumanEvents_Queries' prefix and left a stray '_np' outside the
        # brackets, failing view creation with Msg 102 near '_np'.
        collector_q = (
            "SET NOCOUNT ON; EXECUTE dbo.sp_HumanEvents "
            "@event_type = N'query', @skip_plans = 1, @keep_alive = 1, "
            "@output_database_name = N'" + db + "', @output_schema_name = N'dbo';"
        )
        out_q, err_q = _sqlcmd(server, password, collector_q,
                               query_timeout=15, subprocess_timeout=60)
        combined_q = out_q + "\n" + err_q
        R.check("Collector", "collector run (query, @skip_plans = 1): no severe SQL error",
                not find_sql_errors(combined_q), str(find_sql_errors(combined_q)))

        out2_q, _ = _sqlcmd(server, password, obj_chk, database=db)
        d_q = parse_results(out2_q)
        R.check("Collector", "collector created base table keeper_HumanEvents_query",
                "keeper_HumanEvents_query" in d_q["tables"],
                "tables=%s" % sorted(d_q["tables"]))
        R.check("Collector", "collector created the HumanEvents_Queries_np view",
                "HumanEvents_Queries_np" in d_q["views"],
                "views=%s" % sorted(d_q["views"]))

        cleanup_q = (
            "SET NOCOUNT ON;\n"
            "BEGIN TRY\n"
            "    EXECUTE dbo.sp_HumanEvents @event_type = N'query', @cleanup = 1, "
            "@output_database_name = N'" + db + "', @output_schema_name = N'dbo';\n"
            "    SELECT line = 'RESULT|proc_ok|1';\n"
            "END TRY\n"
            "BEGIN CATCH\n"
            "    SELECT line = 'RESULT|proc_error|' + "
            "LEFT(REPLACE(REPLACE(ERROR_MESSAGE(), CHAR(13), N' '), CHAR(10), N' '), 240);\n"
            "END CATCH;\n"
        )
        outc_q, errc_q = _sqlcmd(server, password, cleanup_q)
        dc_q = parse_results(outc_q)
        R.check("Collector", "@cleanup = 1 (query): no severe SQL error",
                not find_sql_errors(outc_q + "\n" + errc_q),
                str(find_sql_errors(outc_q + "\n" + errc_q)))
        R.check("Collector", "@cleanup = 1 (query): proc raised no error",
                dc_q["proc_ok"] and not dc_q["proc_error"],
                "proc_error=%s" % dc_q["proc_error"])

        out3_q, _ = _sqlcmd(server, password, obj_chk, database=db)
        d3_q = parse_results(out3_q)
        R.check("Collector", "@cleanup = 1 removed keeper_HumanEvents_query table",
                "keeper_HumanEvents_query" not in d3_q["tables"],
                "tables still present: %s" % sorted(d3_q["tables"]))
        R.check("Collector", "@cleanup = 1 removed the HumanEvents_Queries_np view",
                "HumanEvents_Queries_np" not in d3_q["views"],
                "views still present: %s" % sorted(d3_q["views"]))
        out4_q, _ = _sqlcmd(server, password,
                          "SET NOCOUNT ON; SELECT line = 'RESULT|gone|' + CONVERT(varchar(2), "
                          "CASE WHEN EXISTS (SELECT 1 FROM sys.server_event_sessions AS s "
                          "WHERE s.name = N'" + sname_q + "') THEN 0 ELSE 1 END);")
        R.check("Collector", "@cleanup = 1 dropped the keeper_HumanEvents_query session",
                parse_results(out4_q)["gone"] is True,
                "keeper session still present after @cleanup")
    finally:
        # Safety net: drop any residual session and the scratch database even if
        # the collector or the @cleanup path failed partway through.
        _sqlcmd(server, password,
                "SET NOCOUNT ON; "
                "IF EXISTS (SELECT 1 FROM sys.server_event_sessions WHERE name = N'" + sname + "') "
                "DROP EVENT SESSION " + sname + " ON SERVER; "
                "IF EXISTS (SELECT 1 FROM sys.server_event_sessions WHERE name = N'" + sname_q + "') "
                "DROP EVENT SESSION " + sname_q + " ON SERVER; " + drop_db)
        out, _ = _sqlcmd(server, password,
                         "SET NOCOUNT ON; SELECT line = 'RESULT|after|' + CONVERT(varchar(11), "
                         "(SELECT COUNT_BIG(*) FROM sys.databases WHERE name = N'" + db + "') + "
                         "(SELECT COUNT_BIG(*) FROM sys.server_event_sessions WHERE name = N'" + sname + "') + "
                         "(SELECT COUNT_BIG(*) FROM sys.server_event_sessions WHERE name = N'" + sname_q + "'));")
        left = parse_results(out)["after"]
        R.check("Collector", "cleanup: scratch database and keeper session dropped",
                left == 0, "residual objects = %s" % left)


def group_collector_views(server, password, R, caps):
    """The logged views a collector run creates. Checks on each of the
    two Queries views (the last three are for issue #1264):

      * which Queries view exists follows the keeper session (does it carry
        query_post_execution_showplan?), not the collector call's @skip_plans.
        Case A makes the session with @skip_plans = 1 and collects with the
        default; case B makes it with plans and collects with @skip_plans = 1.
      * statement text with < or & comes back (the view used TRY_CAST to xml,
        which turned any such text into NULL).
      * the output table name is bracketed inside the stored view definition.
      * text with the end mark of a processing instruction in it can be read.
      * a statement without a plan has a row, unless the session was made with
        @requested_memory_mb: nothing tells its grant.
      * a view that is already there gets the new definition (case B).

    The log table is filled by hand after the collector is cancelled, so
    nothing depends on what the server happened to run."""
    db = "sp_HumanEvents_test_views"
    sname = "keeper_HumanEvents_query"
    drop_db = (
        "IF DB_ID('" + db + "') IS NOT NULL BEGIN "
        "ALTER DATABASE [" + db + "] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; "
        "DROP DATABASE [" + db + "]; END;"
    )

    def kv(out, key):
        for line in out.splitlines():
            line = line.strip()
            if line.startswith("RESULT|" + key + "|"):
                try:
                    return int(line.split("|", 2)[2])
                except ValueError:
                    return None
        return None

    out, err = _sqlcmd(server, password,
                       "SET NOCOUNT ON; " + drop_db + " CREATE DATABASE [" + db + "];")
    setup_err = find_sql_errors(out) + find_sql_errors(err)
    R.check("CollectorViews", "setup: scratch database created", not setup_err, str(setup_err))
    if setup_err:
        _sqlcmd(server, password, "SET NOCOUNT ON; " + drop_db)
        return

    cases = [
        # label, session made with, collector passes, view that must exist, view that must not
        ("A (session @skip_plans = 1, collector default)", ", @skip_plans = 1", "",
         "HumanEvents_Queries_np", "HumanEvents_Queries"),
        ("B (session with plans, collector @skip_plans = 1)", "", ", @skip_plans = 1",
         "HumanEvents_Queries", "HumanEvents_Queries_np"),
        ("C (session @requested_memory_mb = 10)", ", @requested_memory_mb = 10", "",
         "HumanEvents_Queries", "HumanEvents_Queries_np"),
    ]
    try:
        for label, session_args, collector_args, want_view, other_view in cases:
            out, err = _sqlcmd(server, password,
                               "SET NOCOUNT ON; EXECUTE dbo.sp_HumanEvents "
                               "@event_type = N'query', @keep_alive = 1" + session_args + ";")
            R.check("CollectorViews", "%s: keeper session created" % label,
                    not find_sql_errors(out + "\n" + err), str(find_sql_errors(out + "\n" + err)))

            if label.startswith("B"):
                _sqlcmd(server, password, "CREATE VIEW dbo.HumanEvents_Queries AS SELECT x = 1;", database=db)

            # -t 15: the collector loop never returns on its own; the views and
            # the table are created in the first pass.
            out, err = _sqlcmd(server, password,
                               "SET NOCOUNT ON; EXECUTE dbo.sp_HumanEvents "
                               "@event_type = N'query'" + collector_args + ", "
                               "@output_database_name = N'" + db + "', @output_schema_name = N'dbo';",
                               query_timeout=15, subprocess_timeout=60)
            R.check("CollectorViews", "%s: collector run: no severe SQL error" % label,
                    not find_sql_errors(out + "\n" + err), str(find_sql_errors(out + "\n" + err)))

            out, _ = _sqlcmd(server, password,
                             "SET NOCOUNT ON;\n"
                             "SELECT line = 'RESULT|view|' + v.name FROM sys.views AS v;\n",
                             database=db)
            views = parse_results(out)["views"]
            R.check("CollectorViews", "%s: %s was created" % (label, want_view),
                    want_view in views, "views=%s" % sorted(views))
            R.check("CollectorViews", "%s: %s was not created" % (label, other_view),
                    other_view not in views, "views=%s" % sorted(views))

            if want_view not in views:
                continue

            # rows are counted by database name: the collector can log a slow
            # statement of its own
            fill = (
                "SET NOCOUNT ON;\n"
                "INSERT dbo." + sname + "\n"
                "(event_time, event_type, database_name, object_name, sql_text, statement,\n"
                " showplan_xml, cpu_ms, query_plan_hash_signed, query_hash_signed, plan_handle)\n"
                "VALUES\n"
                "(SYSDATETIME(), N'sql_statement_completed', N'test', N'test',\n"
                " N'SELECT a FROM t WHERE x < 5 AND y = ''a&b''',\n"
                " N'SELECT a FROM t WHERE x < 5 AND y = ''a&b''',\n"
                " CONVERT(xml, N'<p />'), 1, 0x01, 0x01, 0x01),\n"
                "(SYSDATETIME(), N'sql_statement_completed', N'noplan', N'test',\n"
                " N'SELECT /*mark ?> end*/ 1', N'SELECT /*mark ?> end*/ 1',\n"
                " NULL, 7, 0x02, 0x02, 0x02);\n"
                "SELECT line = 'RESULT|noplan|' + CONVERT(varchar(11), COUNT_BIG(*))\n"
                "FROM dbo." + want_view + " AS v WHERE v.database_name = N'noplan'\n"
                "AND v.executions = 1 AND v.total_cpu_ms = 7\n"
                + ("" if want_view.endswith("_np") else "AND v.showplan_xml IS NULL\n") +
                "AND CONVERT(nvarchar(max), v.statement_text) LIKE N'%mark ? > end%'\n"
                "AND CONVERT(nvarchar(max), v.sql_text) LIKE N'%mark ? > end%';\n"
                "SELECT line = 'RESULT|rows|' + CONVERT(varchar(11), COUNT_BIG(*))\n"
                "FROM dbo." + want_view + " AS v WHERE v.database_name = N'test';\n"
                "SELECT line = 'RESULT|nulltext|' + CONVERT(varchar(11), COUNT_BIG(*))\n"
                "FROM dbo." + want_view + " AS v\n"
                "WHERE v.statement_text IS NULL OR v.sql_text IS NULL;\n"
                "SELECT line = 'RESULT|bracketed|' + CONVERT(varchar(11), "
                "CHARINDEX(N'[dbo].[" + sname + "]', OBJECT_DEFINITION(OBJECT_ID(N'dbo." + want_view + "'))));\n"
                "SELECT line = 'RESULT|bare|' + CONVERT(varchar(11), "
                "CHARINDEX(N'[dbo]." + sname + "', OBJECT_DEFINITION(OBJECT_ID(N'dbo." + want_view + "'))));\n"
            )
            out, err = _sqlcmd(server, password, fill, database=db)
            wanted = 0 if label.startswith("C") else 1
            R.check("CollectorViews", "%s: %s, a statement without a plan and with ?> in its text: %d row(s)"
                    % (label, want_view, wanted),
                    kv(out, "noplan") == wanted, "rows=%s %s" % (kv(out, "noplan"), out[-300:]))
            R.check("CollectorViews", "%s: %s returns the logged row" % (label, want_view),
                    kv(out, "rows") == 1, "rows=%s %s" % (kv(out, "rows"), find_sql_errors(out + "\n" + err)))
            R.check("CollectorViews", "%s: %s keeps statement and sql text that contain < and &" % (label, want_view),
                    kv(out, "nulltext") == 0, "rows with NULL text=%s" % kv(out, "nulltext"))
            R.check("CollectorViews", "%s: %s reads the output table by its bracketed name" % (label, want_view),
                    (kv(out, "bracketed") or 0) > 0 and kv(out, "bare") == 0,
                    "bracketed at=%s, unbracketed at=%s" % (kv(out, "bracketed"), kv(out, "bare")))

            out, err = _sqlcmd(server, password,
                               "SET NOCOUNT ON;\n"
                               "BEGIN TRY\n"
                               "    EXECUTE dbo.sp_HumanEvents @event_type = N'query', @cleanup = 1, "
                               "@output_database_name = N'" + db + "', @output_schema_name = N'dbo';\n"
                               "    SELECT line = 'RESULT|proc_ok|1';\n"
                               "END TRY\n"
                               "BEGIN CATCH\n"
                               "    SELECT line = 'RESULT|proc_error|' + "
                               "LEFT(REPLACE(REPLACE(ERROR_MESSAGE(), CHAR(13), N' '), CHAR(10), N' '), 240);\n"
                               "END CATCH;\n")
            dc = parse_results(out)
            R.check("CollectorViews", "%s: @cleanup = 1 raised no error" % label,
                    dc["proc_ok"] and not dc["proc_error"], "proc_error=%s" % dc["proc_error"])
    finally:
        _sqlcmd(server, password,
                "SET NOCOUNT ON; "
                "IF EXISTS (SELECT 1 FROM sys.server_event_sessions WHERE name = N'" + sname + "') "
                "DROP EVENT SESSION " + sname + " ON SERVER; " + drop_db)
        out, _ = _sqlcmd(server, password,
                         "SET NOCOUNT ON; SELECT line = 'RESULT|after|' + CONVERT(varchar(11), "
                         "(SELECT COUNT_BIG(*) FROM sys.databases WHERE name = N'" + db + "') + "
                         "(SELECT COUNT_BIG(*) FROM sys.server_event_sessions WHERE name = N'" + sname + "'));")
        left = parse_results(out)["after"]
        R.check("CollectorViews", "cleanup: scratch database and keeper session dropped",
                left == 0, "residual objects = %s" % left)


def _sqlcmd_popen(server, password, sql, database="master", query_timeout=None):
    """Start a batch without waiting for it (blocking-chain fixtures).
    query_timeout maps to sqlcmd -t, the backstop that cancels a collector
    loop the case never stops itself."""
    cmd = _sqlcmd_prefix() + [
        "-S", server, "-U", "sa", "-P", password, "-d", database,
        "-W", "-h", "-1", "-b",
    ]
    if query_timeout is not None:
        cmd += ["-t", str(query_timeout)]
    cmd += ["-Q", sql]
    return subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE)


def group_collector_blocking(server, password, R, caps):
    """Blocking logging to a table whose database collation differs from
    master's. The collector stages the blocked process reports in a temp
    table (SELECT INTO, so its text columns carry the collation of the
    database that holds the proc) and compares them with the output table's
    client_app, host_name and login_name. With two collations that was Msg 468
    and the whole collector run stopped. The case also checks the episode
    key: one transaction blocked on two different objects within one
    collection pass logs both, and a second pass over the same reports adds
    no duplicate rows.

    Run 1 (cancelled by the query timeout) creates the keeper session and the
    output table. Real blocking then runs while no collector is polling, so
    run 2 (a pure collector run, @keep_alive = 0) reads every report in its
    first pass; it lasts several passes."""
    db = "sp_HumanEvents_test_blk"
    sname = "keeper_HumanEvents_blocking"
    tbl = "keeper_HumanEvents_blocking"
    drop_db = (
        "IF DB_ID('" + db + "') IS NOT NULL BEGIN "
        "ALTER DATABASE [" + db + "] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; "
        "DROP DATABASE [" + db + "]; END;"
    )
    drop_session = (
        "IF EXISTS (SELECT 1 FROM sys.server_event_sessions WHERE name = N'" + sname + "') "
        "DROP EVENT SESSION " + sname + " ON SERVER; "
    )
    # Pick a collation that differs from master's, CS or CI at run time.
    out, _ = _sqlcmd(server, password,
                     "SET NOCOUNT ON; SELECT line = 'RESULT|mcoll|' + "
                     "CONVERT(nvarchar(128), DATABASEPROPERTYEX(N'master', 'Collation'));")
    m = re.search(r"RESULT\|mcoll\|(\S+)", out)
    master_coll = m.group(1) if m else "SQL_Latin1_General_CP1_CS_AS"
    db_coll = ("SQL_Latin1_General_CP1_CI_AS"
               if master_coll != "SQL_Latin1_General_CP1_CI_AS"
               else "SQL_Latin1_General_CP1_CS_AS")

    out, err = _sqlcmd(server, password,
                       "SET NOCOUNT ON; " + drop_session + drop_db +
                       " CREATE DATABASE [" + db + "] COLLATE " + db_coll + ";")
    setup_err = find_sql_errors(out) + find_sql_errors(err)
    R.check("CollectorBlocking", "setup: scratch database created (collation %s, master %s)"
            % (db_coll, master_coll), not setup_err, str(setup_err))
    if setup_err:
        _sqlcmd(server, password, "SET NOCOUNT ON; " + drop_db)
        return

    thr = caps["bpr"] if caps["bpr"] and caps["bpr"] > 0 else 5

    def delay(seconds):
        return "00:%02d:%02d" % (int(seconds) // 60, int(seconds) % 60)

    procs = []
    try:
        _sqlcmd(server, password,
                "SET NOCOUNT ON; "
                "CREATE TABLE dbo.blk_a (id integer NOT NULL PRIMARY KEY CLUSTERED, v integer NOT NULL); "
                "CREATE TABLE dbo.blk_b (id integer NOT NULL PRIMARY KEY CLUSTERED, v integer NOT NULL); "
                "INSERT dbo.blk_a (id, v) VALUES (1, 0); INSERT dbo.blk_b (id, v) VALUES (1, 0);",
                database=db)
        collector = (
            "SET NOCOUNT ON; EXECUTE dbo.sp_HumanEvents "
            "@event_type = N'blocking', @keep_alive = 1, "
            "@output_database_name = N'" + db + "', @output_schema_name = N'dbo';"
        )
        out1, err1 = _sqlcmd(server, password, collector,
                             query_timeout=15, subprocess_timeout=60)
        R.check("CollectorBlocking", "run 1 (create session and table): no severe SQL error",
                not find_sql_errors(out1 + "\n" + err1), str(find_sql_errors(out1 + "\n" + err1)))

        # Blocking chain. A holds blk_a, C holds blk_b for longer. B takes blk_a
        # (blocked until A commits), then blk_b (blocked until C commits): one
        # transaction, two objects. Each of B's two waits must stay past the
        # threshold for longer than one sweep of the blocked process monitor
        # (about 5 seconds), or that sweep can miss it. B starts about 2.5
        # seconds after A, so A's hold of thr * 3.4 keeps B's blk_a wait past
        # the threshold for about 9.5 seconds, and C's hold of thr * 7 does the
        # same for blk_b. With thr * 2.4 the blk_a window was only about 4.5
        # seconds, and one SQL Server 2022 run logged only blk_b.
        procs.append(_sqlcmd_popen(
            server, password,
            "BEGIN TRANSACTION; UPDATE dbo.blk_a SET v = v + 1; "
            "WAITFOR DELAY '" + delay(thr * 3.4) + "'; COMMIT TRANSACTION;", db))
        procs.append(_sqlcmd_popen(
            server, password,
            "BEGIN TRANSACTION; UPDATE dbo.blk_b SET v = v + 1; "
            "WAITFOR DELAY '" + delay(thr * 7) + "'; COMMIT TRANSACTION;", db))
        time.sleep(2)
        procs.append(_sqlcmd_popen(
            server, password,
            "BEGIN TRANSACTION; UPDATE dbo.blk_a SET v = v + 10; "
            "UPDATE dbo.blk_b SET v = v + 10; COMMIT TRANSACTION;", db))
        for p in procs:
            try:
                p.communicate(timeout=thr * 12 + 30)
            except subprocess.TimeoutExpired:
                p.kill()
        procs = []

        # @keep_alive = 0 with an output database is a pure collector run: it
        # reads the existing keeper session (a second @keep_alive = 1 call
        # would drop and recreate it, losing the reports) and loops.
        collector_read = collector.replace("@keep_alive = 1", "@keep_alive = 0")
        out2, err2 = _sqlcmd(server, password, collector_read,
                             query_timeout=18, subprocess_timeout=60)
        c2 = out2 + "\n" + err2
        R.check("CollectorBlocking", "run 2 (log blocking, collations differ): no severe SQL error",
                not find_sql_errors(c2), str(find_sql_errors(c2)))
        R.check("CollectorBlocking", "run 2: no collation conflict (Msg 468)",
                "Msg 468" not in c2, "Msg 468 in output")

        chk, _ = _sqlcmd(server, password,
                         "SET NOCOUNT ON;\n"
                         "SELECT line = 'RESULT|rows|' + CONVERT(varchar(11), COUNT_BIG(*)) "
                         "FROM dbo." + tbl + ";\n"
                         "SELECT line = 'RESULT|objects|' + CONVERT(varchar(11), "
                         "COUNT_BIG(DISTINCT t.object_id)) FROM dbo." + tbl + " AS t "
                         "WHERE t.activity = N'blocked' AND t.database_id = DB_ID();\n"
                         "SELECT line = 'RESULT|dupes|' + CONVERT(varchar(11), COUNT_BIG(*)) FROM "
                         "(SELECT 1 AS one FROM dbo." + tbl + " AS t GROUP BY t.database_id, t.object_id, "
                         "t.transaction_id, t.spid, t.ecid, t.activity, t.client_app, t.host_name, "
                         "t.login_name HAVING COUNT_BIG(*) > 1) AS d;\n"
                         "SELECT line = 'RESULT|maxwait|' + CONVERT(varchar(20), "
                         "ISNULL(MAX(t.wait_time), 0)) FROM dbo." + tbl + " AS t "
                         "WHERE t.activity = N'blocked';\n",
                         database=db)
        v = dict((a, b) for a, b in re.findall(r"RESULT\|(\w+)\|(\d+)", chk))
        R.check("CollectorBlocking", "blocking rows were logged",
                int(v.get("rows", 0)) > 0, "rows=%s" % v.get("rows"))
        R.check("CollectorBlocking",
                "one transaction blocked on two objects: both logged (blocked rows, distinct object_id = 2)",
                v.get("objects") == "2", "distinct objects=%s" % v.get("objects"))
        R.check("CollectorBlocking", "a second pass over the same reports adds no duplicate episode rows",
                v.get("dupes") == "0", "duplicate groups=%s" % v.get("dupes"))
        R.check("CollectorBlocking", "blocked wait_time reached the blocked process threshold",
                int(v.get("maxwait", 0)) >= thr * 1000, "max wait_time=%s ms" % v.get("maxwait"))

        outc, errc = _sqlcmd(server, password,
                             "SET NOCOUNT ON; EXECUTE dbo.sp_HumanEvents @event_type = N'blocking', "
                             "@cleanup = 1, @output_database_name = N'" + db + "', "
                             "@output_schema_name = N'dbo';")
        R.check("CollectorBlocking", "@cleanup = 1 (blocking): no severe SQL error",
                not find_sql_errors(outc + "\n" + errc), str(find_sql_errors(outc + "\n" + errc)))
    finally:
        for p in procs:
            p.kill()
        _sqlcmd(server, password, "SET NOCOUNT ON; " + drop_session + drop_db)
        out, _ = _sqlcmd(server, password,
                         "SET NOCOUNT ON; SELECT line = 'RESULT|left|' + CONVERT(varchar(11), "
                         "(SELECT COUNT_BIG(*) FROM sys.databases WHERE name = N'" + db + "') + "
                         "(SELECT COUNT_BIG(*) FROM sys.server_event_sessions WHERE name = N'" + sname + "'));")
        mm = re.search(r"RESULT\|left\|(\d+)", out)
        R.check("CollectorBlocking", "cleanup: scratch database and keeper session dropped",
                mm is not None and mm.group(1) == "0",
                "residual objects = %s" % (mm.group(1) if mm else "?"))


# ---------------------------------------------------------------- BlockViewer analysis

def group_blocking_sample(server, password, R, caps):
    """The one-off blocking sample (#1060), from real blocking: one row for
    each wait, key locks named by their table, the SET options of the session,
    batch times apart from transaction times, and a long chain in order."""
    db = "sp_HumanEvents_test_bs"
    group = "BlockingSample"
    chain = 25
    drop_db = (
        "IF DB_ID('" + db + "') IS NOT NULL BEGIN "
        "ALTER DATABASE [" + db + "] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; "
        "DROP DATABASE [" + db + "]; END; ")

    def sample(extra, actors):
        """Start the sample, then the actors (delay, batch). Returns the
        output, the detail rows as dicts, and the spid of each actor."""
        cmd = _sqlcmd_prefix() + [
            "-S", server, "-U", "sa", "-P", password, "-d", "master", "-W", "-s", "~", "-Q",
            "SET NOCOUNT ON; EXECUTE dbo.sp_HumanEvents @event_type = N'blocking', "
            "@database_name = N'" + db + "'" + extra + ";"]
        p = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        # the waits have to start after the sample's session does
        deadline = time.time() + 60
        while time.time() < deadline:
            up, _ = _sqlcmd(server, password,
                            "SET NOCOUNT ON; SELECT line = 'RESULT|up' FROM sys.dm_xe_sessions "
                            "WHERE name LIKE N'HumanEvents[_]blocking%';")
            if "RESULT|up" in up:
                break
            time.sleep(1)
        start = time.time()
        procs = []
        for name, at, batch in actors:
            time.sleep(max(0, start + at - time.time()))
            procs.append((name, _sqlcmd_popen(
                server, password,
                "SET NOCOUNT ON; SELECT line = 'RESULT|spid|' + CONVERT(varchar(11), @@SPID); " + batch,
                database=db)))
        out = p.communicate(timeout=120)[0].decode("utf-8", errors="replace").replace("\r\n", "\n")
        if os.environ.get("BS_DUMP"):
            open(os.environ["BS_DUMP"], "a", encoding="utf-8").write(out)
        spids = {}
        for name, a in procs:
            o = a.communicate(timeout=60)[0].decode("utf-8", errors="replace")
            mm = re.search(r"RESULT\|spid\|(\d+)", o)
            spids[name] = mm.group(1) if mm else "?"
        rows, names = [], None
        for chunk in re.split(r"(?m)^(?=blocked_process_report[~ ]|available_plans~)", out):
            if chunk.startswith("blocked_process_report~event_time~"):
                names = chunk.split("\n", 1)[0].split("~")
                continue
            if names and chunk.startswith("blocked_process_report~"):
                rows.append(dict(zip(names, chunk.split("~"))))
        return out, rows, spids

    out, err = _sqlcmd(server, password, "SET NOCOUNT ON; " + drop_db + "CREATE DATABASE [" + db + "];")
    setup_err = find_sql_errors(out) + find_sql_errors(err)
    R.check(group, "setup: scratch database created", not setup_err, str(setup_err))
    if setup_err:
        return

    def holds(table, seconds):
        return ("BEGIN TRANSACTION; UPDATE dbo." + table + " SET v += 1 WHERE id = 1; "
                "WAITFOR DELAY '00:00:%02d'; ROLLBACK;" % seconds)

    def once_held(table):
        # the holder can start after its victim on a slow server, and then
        # nothing blocks: wait up to 10 seconds for its uncommitted change
        return ("DECLARE @i integer = 0; WHILE @i < 200 AND NOT EXISTS (SELECT 1/0 FROM dbo." + table +
                " AS h WITH (NOLOCK) WHERE h.id = 1 AND h.v > 0) "
                "BEGIN WAITFOR DELAY '00:00:00.050'; SET @i += 1; END; ")

    app_held = ("DECLARE @i integer = 0; WHILE @i < 200 AND APPLOCK_TEST(N'public', N'bs_r', N'Shared', N'Session') = 1 "
                "BEGIN WAITFOR DELAY '00:00:00.050'; SET @i += 1; END; ")

    def applock(mode):
        return ("EXECUTE sys.sp_getapplock @Resource = N'bs_r', @LockMode = '" + mode +
                "', @LockOwner = 'Session';")

    try:
        _sqlcmd(server, password,
                "SET NOCOUNT ON; "
                "CREATE TABLE dbo.bs_a (id integer NOT NULL PRIMARY KEY, v integer NOT NULL); "
                "CREATE TABLE dbo.bs_b (id integer NOT NULL PRIMARY KEY, v integer NOT NULL); "
                "CREATE TABLE dbo.bs_c (id integer NOT NULL PRIMARY KEY, v integer NOT NULL); "
                "CREATE TABLE dbo.bs_go (id integer NOT NULL); "
                "INSERT dbo.bs_a (id, v) VALUES (1, 0); INSERT dbo.bs_b (id, v) VALUES (1, 0); "
                "INSERT dbo.bs_c (id, v) SELECT TOP (" + str(chain + 1) + ") "
                "ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) - 1, 0 FROM sys.all_objects;",
                database=db)

        # a wait is reported when a monitor pass, one every 5 seconds, finds it
        # 5 seconds old. A slow server can start a session seconds late, so each
        # wait here lasts about twice the 10 seconds that needs
        actors = [
            ("hold_a", 0, holds("bs_a", 20)),
            ("hold_b", 0, holds("bs_b", 40)),
            ("hold_app", 0, applock("Exclusive") + " WAITFOR DELAY '00:00:20';"),
            ("app1", 1, app_held + applock("Shared")),
            ("app2", 1, app_held + applock("Shared")),
            ("two_waits", 1, once_held("bs_a") + "SET ANSI_NULLS OFF; SET XACT_ABORT ON; BEGIN TRANSACTION; "
                             "UPDATE dbo.bs_a SET v += 1 WHERE id = 1; "
                             "UPDATE dbo.bs_b SET v += 1 WHERE id = 1; ROLLBACK;"),
            ("c0", 0, "BEGIN TRANSACTION; UPDATE dbo.bs_c SET v += 1 WHERE id = 0; "
                      "WAITFOR DELAY '00:00:34'; ROLLBACK;"),
            ("go", 4, "DECLARE @i integer = 0; WHILE @i < 300 AND "
                      "(SELECT COUNT_BIG(*) FROM dbo.bs_c AS c WITH (NOLOCK) WHERE c.v > 0) < %d "
                      "BEGIN WAITFOR DELAY '00:00:00.050'; SET @i += 1; END; "
                      "INSERT dbo.bs_go (id) VALUES (1);" % (chain + 1)),
        ]
        # the chain is built from the reports of one monitor pass, so its waits
        # all start together, when the go row is there. That is when every
        # session of the chain has its first lock, or after about 19 seconds
        for i in range(1, chain + 1):
            actors.append((
                "c%d" % i, 1,
                "BEGIN TRANSACTION; UPDATE dbo.bs_c SET v += 1 WHERE id = %d; "
                "WHILE NOT EXISTS (SELECT 1/0 FROM dbo.bs_go AS g WITH (NOLOCK)) WAITFOR DELAY '00:00:00.050'; "
                "UPDATE dbo.bs_c SET v += 1 WHERE id = %d; ROLLBACK;" % (i, i - 1)))
        actors.sort(key=lambda a: a[1])

        def of(name, activity):
            return [r for r in rows if r["spid"] == spids.get(name) and r["activity"] == activity]

        def chain_levels():
            chain_spids = set(spids["c%d" % i] for i in range(0, chain + 1))
            return [r["blocking_tree"].count(" > ") - (1 if r["activity"] == "blocked" else 0)
                    for r in rows if r["spid"] in chain_spids]

        def chain_whole(levels):
            return levels == sorted(levels) and set(levels) == set(range(chain))

        # now and then SQL Server raises no report for a wait, or reports the
        # chain in two monitor passes, which gives two chains: try again
        for _ in range(3):
            _sqlcmd(server, password, "SET NOCOUNT ON; DELETE g FROM dbo.bs_go AS g;", database=db)
            out, rows, spids = sample(", @seconds_sample = 50, @client_app_name = N'nosuchapp'", actors)
            if (len(of("two_waits", "blocked")) >= 2 and of("app1", "blocked") and of("app2", "blocked")
                    and chain_whole(chain_levels())):
                break
        sql_err = find_sql_errors(out)
        R.check(group, "sample: no SQL error", not sql_err, str(sql_err))
        R.check(group, "@client_app_name: the message says it does not apply",
                "@client_app_name and @client_hostname do not apply to blocking" in out,
                out[:600])

        got = sorted(r["contentious_object"] for r in of("two_waits", "blocked"))
        R.check(group, "one transaction, two waits: a row for each, named by its table",
                got == ["bs_a", "bs_b"], "objects=%s" % got)
        got = [r["contentious_object"] for r in of("hold_a", "blocking") + of("hold_b", "blocking")]
        R.check(group, "key lock: the blocking row shows the same table",
                sorted(got) == ["bs_a", "bs_b"], "objects=%s" % got)
        # an application lock wait has transaction_id 0; whichever session each
        # victim is reported behind, both waits give a blocked and a blocking row
        app = [r for r in rows if r["wait_resource"].startswith("APPLICATION")
               or r["spid"] in (spids.get("hold_app"), spids.get("app1"), spids.get("app2"))]
        got = sorted((r["activity"], r["spid"]) for r in app)
        want = sorted([("blocked", spids.get("app1")), ("blocked", spids.get("app2"))])
        R.check(group, "session application locks: a blocked and a blocking row for each victim",
                [g for g in got if g[0] == "blocked"] == want
                and len([g for g in got if g[0] == "blocking"]) == 2,
                "rows=%s spids=%s" % (got, [(k, spids.get(k)) for k in ("hold_app", "app1", "app2")]))

        t = of("two_waits", "blocked")
        o1 = t[0]["client_option_1"] if t else "?"
        o2 = t[0]["client_option_2"] if t else "?"
        R.check(group, "SET options: XACT_ABORT ON shows, ARITHABORT does not",
                "XACT_ABORT" in o1 and "ARITHABORT" not in o1 + o2, "1=%s 2=%s" % (o1, o2))
        R.check(group, "SET options: ANSI_NULLS OFF does not show, ANSI_WARNINGS does",
                "ANSI_NULLS" not in o1 + o2 and "ANSI_WARNINGS" in o2, "1=%s 2=%s" % (o1, o2))

        b = of("hold_a", "blocking")
        got = [(r.get("last_transaction_started"), r.get("last_transaction_completed"),
                r.get("last_batch_started"), r.get("last_batch_completed")) for r in b]
        R.check(group, "blocking row: no transaction times, batch times in their own columns",
                len(got) == 1 and got[0][0] == "NULL" and got[0][1] == "NULL"
                and str(got[0][2]).startswith("20") and str(got[0][3]).startswith("20"),
                "times=%s" % got)
        t = of("two_waits", "blocked")
        R.check(group, "blocked row: transaction and batch start times",
                bool(t) and all(str(r.get("last_transaction_started")).startswith("20")
                                and str(r.get("last_batch_started")).startswith("20") for r in t),
                "rows=%s" % [(r.get("last_transaction_started"), r.get("last_batch_started")) for r in t])

        # each middle session of the chain is a blocked row and a blocking row
        own = [(set(r["transaction_id"] for r in of("c%d" % i, "blocked")),
                set(r["transaction_id"] for r in of("c%d" % i, "blocking"))) for i in range(1, chain)]
        R.check(group, "blocking row: the transaction of the blocking process",
                bool(own) and all(len(a) == 1 and a == b for a, b in own), "blocked, blocking=%s" % own)

        levels = chain_levels()
        R.check(group, "chain of %d: every level is there, in order" % chain,
                chain_whole(levels),
                "levels=%s" % levels)

        out, rows, spids = sample(
            ", @seconds_sample = 28, @object_name = N'[dbo].[bs_a]'",
            [("hold_a", 0, holds("bs_a", 20)), ("hold_b", 0, holds("bs_b", 20)),
             ("vic_a", 1, once_held("bs_a") + "UPDATE dbo.bs_a SET v += 1 WHERE id = 1;"),
             ("vic_b", 1, once_held("bs_b") + "UPDATE dbo.bs_b SET v += 1 WHERE id = 1;")])
        got = sorted((r["activity"], r["contentious_object"]) for r in rows)
        R.check(group, "@object_name in brackets: key lock blocking on that table, and no other",
                got == [("blocked", "bs_a"), ("blocking", "bs_a")], "rows=%s" % got)
    finally:
        _sqlcmd(server, password, "SET NOCOUNT ON; " + drop_db)


def group_lock_names(server, password, R, caps):
    """Names of the tables in real key, heap row and page lock waits, in a
    blocking sample and in sp_HumanEventsBlockViewer. On SQL Server 2025 the
    database has optimized locking, so row waits are on the transaction."""
    G = "LockNames"
    db = "sp_HumanEvents_test_ln"
    session = "he_test_lock_names"
    xact = caps["v"] >= 17
    pages = caps["v"] >= 15  # sys.dm_db_page_info
    drop = (
        "IF EXISTS (SELECT 1/0 FROM sys.server_event_sessions AS s WHERE s.name = N'" + session + "') "
        "DROP EVENT SESSION " + session + " ON SERVER; "
        "IF DB_ID(N'" + db + "') IS NOT NULL BEGIN "
        "ALTER DATABASE [" + db + "] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; "
        "DROP DATABASE [" + db + "]; END; ")

    def run(sql, database="master"):
        out, err = _sqlcmd(server, password, "SET NOCOUNT ON; " + sql, database=database)
        return out + "\n" + err

    def start(call):
        return subprocess.Popen(
            _sqlcmd_prefix() + ["-S", server, "-U", "sa", "-P", password, "-d", "master", "-W", "-s", "~", "-Q",
                                "SET NOCOUNT ON; EXECUTE dbo." + call + ";"],
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT)

    def read(proc):
        out = proc.communicate(timeout=120)[0].decode("utf-8", errors="replace").replace("\r\n", "\n")
        rows, names = [], None
        for chunk in re.split(r"(?m)^(?=blocked_process_report[~ ])", out):
            if chunk.startswith("blocked_process_report~event_time~"):
                names = chunk.split("\n", 1)[0].split("~")
            elif names and chunk.startswith("blocked_process_report~"):
                rows.append(dict(zip(names, chunk.split("~"))))
        return out, rows

    def names_of(rows, activity="blocked"):
        return sorted(set(r["contentious_object"] for r in rows if r["activity"] == activity))

    def is_named(names, table):
        return any(n.split(".")[-1] == table for n in names)

    try:
        out = run(drop + "CREATE DATABASE [" + db + "];")
        if xact:
            out += run("ALTER DATABASE [" + db + "] SET ACCELERATED_DATABASE_RECOVERY = ON WITH ROLLBACK IMMEDIATE; "
                       "ALTER DATABASE [" + db + "] SET READ_COMMITTED_SNAPSHOT ON WITH ROLLBACK IMMEDIATE; "
                       "ALTER DATABASE [" + db + "] SET OPTIMIZED_LOCKING = ON WITH ROLLBACK IMMEDIATE;")
        out += run("CREATE TABLE dbo.ln_key (id integer NOT NULL PRIMARY KEY, v integer NOT NULL); "
                   "CREATE TABLE dbo.ln_heap (id integer NOT NULL, v integer NOT NULL); "
                   "CREATE TABLE dbo.ln_page (id integer NOT NULL PRIMARY KEY, v integer NOT NULL); "
                   "INSERT dbo.ln_key (id, v) VALUES (1, 0); INSERT dbo.ln_heap (id, v) VALUES (1, 0); "
                   "INSERT dbo.ln_page (id, v) VALUES (1, 0);", db)
        out += run("CREATE EVENT SESSION " + session + " ON SERVER ADD EVENT sqlserver.blocked_process_report "
                   "(WHERE sqlserver.database_name = N'" + db + "' OR database_name = N'" + db + "') "
                   "ADD TARGET package0.ring_buffer WITH (MAX_DISPATCH_LATENCY = 1 SECONDS); "
                   "ALTER EVENT SESSION " + session + " ON SERVER STATE = START;")
        R.check(G, "setup: database and event session", not find_sql_errors(out), out[-600:])

        tables = (("ln_key", ""), ("ln_heap", ""), ("ln_page", " WITH (PAGLOCK, HOLDLOCK)"))
        heap = "@object_name = N'dbo.ln_heap'"
        # now and then SQL Server raises no report for a wait: try again
        for _ in range(3):
            call = ("sp_HumanEvents @event_type = N'blocking', @seconds_sample = 26, "
                    "@database_name = N'" + db + "'")
            samples = [start(call), start(call + ", " + heap)]
            _f1039_wait(lambda: _f1039_objects(
                server, password, "master",
                "SELECT 'RESULT|v|' + CONVERT(varchar(11), COUNT(*)) FROM sys.dm_xe_sessions AS s "
                "WHERE s.name LIKE N'HumanEvents[_]blocking%';") == "2", 60)
            time.sleep(1)  # the session is listed before its events are on
            work = [_sqlcmd_popen(
                server, password,
                "SET NOCOUNT ON; BEGIN TRANSACTION; UPDATE t SET t.v += 1 FROM dbo." + t + " AS t" + hint + "; "
                "WAITFOR DELAY '00:00:20'; ROLLBACK;", database=db) for t, hint in tables]
            time.sleep(2)
            work += [_sqlcmd_popen(
                server, password, "SET NOCOUNT ON; UPDATE t SET t.v += 1 FROM dbo." + t + " AS t" + hint + ";",
                database=db) for t, hint in tables]
            (out, rows), (heap_out, heap_rows) = [read(p) for p in samples]
            for p in work:
                p.communicate(timeout=60)
            if len(set(r["wait_resource"] for r in rows if r["activity"] == "blocked")) >= 3 and heap_rows:
                break

        waits = sorted((r["wait_resource"], r["lock_mode"], r["contentious_object"])
                       for r in rows if r["activity"] == "blocked")
        R.check(G, "samples: no SQL error", not find_sql_errors(out + heap_out), str(find_sql_errors(out + heap_out)))
        for kind in ("KEY: ", "RID: "):
            R.check(G, "setup: a %swait%s" % (kind, " on the transaction" if xact else ""),
                    any(kind in w[0] and w[0].startswith("XACT: ") == xact for w in waits), str(waits))
        R.check(G, "setup: a PAGE: wait", any("PAGE: " in w[0] for w in waits), str(waits))

        want = ["ln_heap", "ln_key", "ln_page"] if pages else ["ln_key"]
        for activity in ("blocked", "blocking"):
            got = names_of(rows, activity)
            R.check(G, "sample: the %s rows have the names of the tables" % activity,
                    [n for n in got if not n.startswith("Unresolved")] == want
                    and any(n.startswith("Unresolved") for n in got) != pages, "%s %s" % (got, waits))
        got = names_of(heap_rows)
        if pages:
            R.check(G, "sample with @object_name: the waits on the heap, and no other", got == ["ln_heap"], str(got))
        else:
            R.check(G, "sample with @object_name: row and page waits stay, marked, with a message",
                    len(got) == 1 and got[0].startswith("Unresolved")
                    and "key, page, or row lock(s)" in heap_out, "%s %s" % (got, heap_out[:600]))

        out, rows = read(start("sp_HumanEventsBlockViewer @session_name = N'" + session + "', "
                               "@target_type = N'ring_buffer', @database_name = N'" + db + "'"))
        got = names_of(rows)
        R.check(G, "BlockViewer: no SQL error", not find_sql_errors(out), str(find_sql_errors(out)))
        R.check(G, "BlockViewer: the names of the tables",
                [t for t, _ in tables if is_named(got, t)] == (["ln_key", "ln_heap", "ln_page"] if pages else ["ln_key"]),
                str(got))
    finally:
        run(drop)


def group_sample_names(server, password, R, caps):
    """Cases for issue #1264: names in the one-shot samples.

    1. A transaction that altered a procedure does not hold up a blocking
       sample with an RPC to that procedure, and the name is still read.
    2. With @object_name, key waits stay when their table can't be looked up.
    3. Compiles and recompiles of procedures with one name in two schemas
       stay apart, with the schema in the name."""
    G = "SampleNames"
    db = "sp_HumanEvents_test_1264"
    host = "he_1264_test"
    login = "he_low_1264"
    drop_db = (
        "IF DB_ID('" + db + "') IS NOT NULL BEGIN "
        "ALTER DATABASE [" + db + "] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; "
        "DROP DATABASE [" + db + "]; END; ")
    drop_login = (
        "IF USER_ID(N'" + login + "') IS NOT NULL DROP USER " + login + "; "
        "IF SUSER_ID(N'" + login + "') IS NOT NULL DROP LOGIN " + login + "; ")

    def run(sql, database="master"):
        out, err = _sqlcmd(server, password, "SET NOCOUNT ON; " + sql, database=database)
        return out + "\n" + err

    def session_up():
        return _f1039_objects(
            server, password, "master",
            "SELECT 'RESULT|v|' + CONVERT(varchar(11), COUNT(*)) FROM sys.dm_xe_sessions AS s "
            "WHERE EXISTS (SELECT 1 FROM sys.dm_exec_sessions AS es WHERE es.host_name = N'" + host + "' "
            "AND s.name LIKE N'HumanEvents[_]%[_]' + CONVERT(nvarchar(11), es.session_id))"
            + _F1039_EVENTS_ON + ";") not in (None, "0")

    def sample(params, work, before="", after=""):
        """Start a sample, run the work once its session is there, and give the
        output and its rows split into columns."""
        cmd = _sqlcmd_prefix() + [
            "-S", server, "-U", "sa", "-P", password, "-d", "master",
            "-W", "-s", "~", "-y", "0", "-H", host, "-t", "120", "-Q",
            "SET NOCOUNT ON; " + before + "EXECUTE dbo.sp_HumanEvents " + params + "; " + after]
        proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        up = _f1039_wait(session_up, 60, proc)
        if up:
            work()
        try:
            out = proc.communicate(timeout=150)[0]
        except subprocess.TimeoutExpired:
            proc.kill()
            out = proc.communicate()[0]
        out = out.decode("utf-8", errors="replace").replace("\r\n", "\n")
        R.check(G, "sample ran: " + params[:40], up and not find_sql_errors(out),
                "%s %s" % (up, find_sql_errors(out)))
        return out, [line.split("~") for line in out.splitlines() if "~" in line]

    def blocked(seconds):
        """A session holds the row, and an RPC to dbo.n_rpc waits for it. The
        report of a wait can take 10 seconds, so hold it for about twice that."""
        _sqlcmd_popen(server, password,
                      "SET NOCOUNT ON; BEGIN TRANSACTION; UPDATE dbo.n_a SET v = 5 WHERE id = 1; "
                      "WAITFOR DELAY '00:00:%02d'; ROLLBACK;" % seconds, database=db)
        _f1039_wait(lambda: _f1039_objects(
            server, password, db,
            "SELECT 'RESULT|v|' + CONVERT(varchar(11), a.v) FROM dbo.n_a AS a WITH (NOLOCK);") == "5", 15)
        # the go-based sqlcmd sends a procedure name without spaces as an RPC
        rpc = subprocess.Popen(
            _sqlcmd_prefix() + ["-S", server, "-U", "sa", "-P", password, "-d", db,
                                "-H", host + "_w", "-Q", "dbo.n_rpc"],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        waits = _f1039_wait(lambda: _f1039_objects(
            server, password, "master",
            "SELECT 'RESULT|v|' + CONVERT(varchar(11), COUNT(*)) FROM sys.dm_exec_requests AS r "
            "JOIN sys.dm_exec_sessions AS s ON s.session_id = r.session_id "
            "WHERE s.host_name = N'" + host + "_w' AND r.blocking_session_id > 0;") == "1", 10)
        is_rpc = _f1039_objects(
            server, password, "master",
            "SELECT 'RESULT|v|' + CONVERT(varchar(11), COUNT(*)) FROM sys.dm_exec_sessions AS s "
            "CROSS APPLY sys.dm_exec_input_buffer(s.session_id, NULL) AS ib "
            "WHERE s.host_name = N'" + host + "_w' AND ib.event_type = N'RPC Event';")
        R.check(G, "setup: the RPC waits for the row", waits and is_rpc == "1",
                "%s %s %s" % (waits, is_rpc, rpc.poll()))

    try:
        out = run(drop_login + drop_db + "CREATE DATABASE [" + db + "];")
        out += run("CREATE TABLE dbo.n_a (id integer NOT NULL PRIMARY KEY, v integer NOT NULL); "
                   "INSERT dbo.n_a (id, v) VALUES (1, 0); "
                   "EXECUTE (N'CREATE SCHEMA stage;'); "
                   "EXECUTE (N'CREATE PROCEDURE dbo.n_rpc AS UPDATE dbo.n_a SET v += 1 WHERE id = 1;'); "
                   "EXECUTE (N'CREATE PROCEDURE dbo.n_same AS SELECT c = COUNT_BIG(*) FROM dbo.n_a AS a WHERE a.v = 1;'); "
                   "EXECUTE (N'CREATE PROCEDURE stage.n_same AS SELECT c = COUNT_BIG(*) FROM dbo.n_a AS a WHERE a.v = 1;'); "
                   "EXECUTE (N'CREATE PROCEDURE dbo.n_again AS SELECT c = COUNT_BIG(*) FROM dbo.n_a AS a WHERE a.v = 2 OPTION (RECOMPILE);'); "
                   "EXECUTE (N'CREATE PROCEDURE stage.n_again AS SELECT c = COUNT_BIG(*) FROM dbo.n_a AS a WHERE a.v = 2 OPTION (RECOMPILE);');",
                   database=db)
        R.check(G, "setup: scratch database", not find_sql_errors(out), out[-400:])

        # ----- 1: the procedure of an RPC is being altered ----------------
        ddl = []

        def rpc_and_ddl():
            blocked(20)
            time.sleep(18)
            ddl.append(_sqlcmd_popen(
                server, password,
                "SET NOCOUNT ON; BEGIN TRANSACTION; "
                "EXECUTE (N'ALTER PROCEDURE dbo.n_rpc AS UPDATE dbo.n_a SET v += 2 WHERE id = 1;'); "
                "WAITFOR DELAY '00:00:40'; ROLLBACK;", database=db))

        # now and then SQL Server raises no report for a wait: try again
        for _ in range(3):
            out, rows = sample(
                "@event_type = N'blocking', @seconds_sample = 28, @database_name = N'" + db + "'",
                rpc_and_ddl,
                after="SELECT 'RESULT~locks~' + CONVERT(varchar(11), COUNT_BIG(*)) FROM sys.dm_tran_locks AS l "
                      "WHERE l.request_mode = N'Sch-M' AND l.request_status = N'GRANT' "
                      "AND l.resource_database_id = DB_ID(N'" + db + "');")
            for p in ddl:
                p.communicate(timeout=90)
            del ddl[:]
            if "blocked_process_report~2" in out:
                break
        held = [r[2] for r in rows if r[:2] == ["RESULT", "locks"]]
        R.check(G, "1: the sample ends while the procedure is still being altered",
                bool(held) and held[0] != "0", "%s %s" % (held, out[-300:]))
        R.check(G, "1: the RPC shows the name of its procedure",
                "<?query dbo.n_rpc?>" in out,
                " ".join("; ".join(re.findall(r"<\?query\s+([^~]{0,80})", out)).split()) + " " + " ".join(out[:300].split()))

        # ----- 2: the caller loses the database during the sample ---------
        run("DECLARE @c nvarchar(400) = N'CREATE LOGIN " + login + " WITH PASSWORD = ''aA1!' + "
            "CONVERT(nvarchar(36), NEWID()) + N''';'; EXECUTE (@c); "
            "GRANT VIEW SERVER STATE TO " + login + "; GRANT ALTER ANY EVENT SESSION TO " + login + "; "
            "CREATE USER " + login + " FOR LOGIN " + login + "; "
            "GRANT EXECUTE ON dbo.sp_HumanEvents TO " + login + ";")

        def rpc_and_revoke():
            blocked(20)
            run("DROP USER " + login + ";", database=db)

        for _ in range(3):
            run("CREATE USER " + login + " FOR LOGIN " + login + "; "
                "GRANT VIEW DEFINITION TO " + login + ";", database=db)
            out, rows = sample(
                "@event_type = N'blocking', @seconds_sample = 24, @database_name = N'" + db + "', "
                "@object_name = N'n_a'", rpc_and_revoke, before="EXECUTE AS LOGIN = N'" + login + "'; ")
            if "blocked_process_report~2" in out:
                break
        got = sorted(r[5] for r in rows if r[0] == "blocked_process_report" and len(r) > 5
                     and r[4].startswith("Unresolved"))
        R.check(G, "2: key waits on an unknown table stay and are marked",
                got == ["blocked", "blocking"], "%s %s" % (got, out[-600:]))

        # ----- 3: one name in two schemas ---------------------------------
        if caps["compile_events"]:
            def calls(name, tail=""):
                return lambda: run(("EXECUTE dbo." + name + tail + "; ") * 4
                                   + ("EXECUTE stage." + name + tail + "; ") * 7, database=db)
            for event_type, work, column, count in (
                    ("compiles", calls("n_same", " WITH RECOMPILE"), 2, 4),
                    ("recompiles", calls("n_again"), 3, 5)):
                out, rows = sample("@event_type = N'" + event_type + "', @seconds_sample = 6, "
                                   "@database_name = N'" + db + "'", work)
                got = sorted((r[column], r[count]) for r in rows
                             if r[0] == "total " + event_type and "dbo.n_a" in r[count - 1])
                name = "n_same" if event_type == "compiles" else "n_again"
                want = ["dbo." + name, "stage." + name]
                R.check(G, "3: %s of two procedures with one name have their own row" % event_type,
                        [g[0] for g in got] == want and int(got[1][1]) - int(got[0][1]) == 3, str(got))
    finally:
        run(drop_db)
        run(drop_login)


def _bv_event(minutes_ago, wait_ms, loop, xid, vspid, vres, vtext,
              bspid, bstatus, bres, bframes, btext):
    """One blocked_process_report event as XML text, shaped like a real one
    (blocked-process-report with a blocked-process and a blocking-process).
    {dbid}, {dbname}, {t1} and {t2} are filled in by the batch (see
    _bv_load_sql). bframes is the blocking process's execution stack: a sleeping
    blocker (open transaction, nothing running) reports an empty stack."""
    ts = time.strftime("%Y-%m-%dT%H:%M:%S.000Z",
                       time.gmtime(time.time() - minutes_ago * 60))
    frames = ("<executionStack>%s</executionStack>" % bframes) if bframes else "<executionStack/>"
    return (
        '<event name="blocked_process_report" package="sqlserver" timestamp="%s">'
        '<data name="duration"><type name="uint64" package="package0"/><value>%d</value></data>'
        '<data name="database_id"><type name="int16" package="package0"/><value>{dbid}</value></data>'
        '<data name="object_id"><type name="int32" package="package0"/><value>0</value></data>'
        '<data name="transaction_id"><type name="int64" package="package0"/><value>%d</value></data>'
        '<data name="resource_owner_type"><type name="resource_owner_type" package="sqlserver"/>'
        '<value>0x00000001</value><text>LOCK</text></data>'
        '<data name="blocked_process"><type name="xml" package="package0"/><value>'
        '<blocked-process-report monitorLoop="%d"><blocked-process>'
        '<process id="process%d" taskpriority="0" logused="0" waitresource="%s" waittime="%d" '
        'ownerId="%d" transactionname="user_transaction" lasttranstarted="2026-12-01T10:00:00.000" '
        'lockMode="X" status="suspended" spid="%d" sbid="0" ecid="0" priority="0" trancount="1" '
        'lastbatchstarted="2026-12-01T10:00:00.000" lastbatchcompleted="2026-12-01T10:00:00.000" '
        'clientapp="bv-test" hostname="testhost" loginname="testlogin" '
        'isolationlevel="read committed (2)" xactid="%d" currentdb="{dbid}" currentdbname="{dbname}" '
        'clientoption1="671088672" clientoption2="128056">'
        '<executionStack/><inputbuf>%s</inputbuf></process></blocked-process>'
        '<blocking-process><process status="%s" spid="%d" sbid="0" ecid="0" priority="0" '
        'trancount="1" waitresource="%s" waittime="%d" lastbatchstarted="2026-12-01T09:00:00.000" '
        'lastbatchcompleted="2026-12-01T09:00:00.000" clientapp="bv-test" hostname="testhost" '
        'loginname="testlogin" isolationlevel="read committed (2)" xactid="%d" currentdb="{dbid}" '
        'currentdbname="{dbname}" clientoption1="671088672" clientoption2="128056">'
        '%s<inputbuf>%s</inputbuf></process></blocking-process>'
        '</blocked-process-report></value></data></event>'
    ) % (ts, wait_ms * 1000, xid, loop, vspid, vres, wait_ms, xid, vspid, xid, vtext,
         bstatus, bspid, bres, wait_ms if bres else 0, xid + 1000, frames, btext)


def _bv_load_sql(table, events):
    """Batch that (re)creates a fixture table of events in the current
    database and fills it. {t1} / {t2} are the OBJECT wait_resource strings
    for dbo.t1 / dbo.t2, built from the real database and object ids."""
    sql = [
        "SET NOCOUNT ON; SET QUOTED_IDENTIFIER ON;",
        "DROP TABLE IF EXISTS dbo." + table + ";",
        "CREATE TABLE dbo." + table + " (x xml NOT NULL);",
        "DECLARE @dbid nvarchar(20) = CONVERT(nvarchar(20), DB_ID()), @dbname sysname = DB_NAME(), "
        "@t1 nvarchar(100) = N'OBJECT: ' + CONVERT(nvarchar(20), DB_ID()) + N':' + "
        "CONVERT(nvarchar(20), OBJECT_ID(N'dbo.t1')) + N':0 ', "
        "@t2 nvarchar(100) = N'OBJECT: ' + CONVERT(nvarchar(20), DB_ID()) + N':' + "
        "CONVERT(nvarchar(20), OBJECT_ID(N'dbo.t2')) + N':0 ';",
    ]
    for ev in events:
        sql.append(
            "INSERT dbo." + table + " (x) SELECT CONVERT(xml, REPLACE(REPLACE(REPLACE(REPLACE("
            "N'" + _esc(ev) + "', N'{dbid}', @dbid), N'{dbname}', @dbname), N'{t1}', @t1), N'{t2}', @t2));")
    return "\n".join(sql)


def _bv_fixture_h1():
    """Two sleeping lead blockers (empty execution stack, open transaction) with
    long waits behind them, and one short-lived running lead. Each event is one
    blocked process and its blocker. Leads 55 and 56 sleep; 80 runs."""
    sleepA = "update dbo.t1 set id = id; /* sleeping lead A */"
    sleepB = "update dbo.t2 set id = id; /* sleeping lead B */"
    frame = ('<frame line="1" stmtstart="0" stmtend="40" '
             'sqlhandle="0x02000000AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
             '0000000000000000000000000000000000000000"/>')
    return [
        # lead 55 (sleeping) blocks 60, who blocks 70: one chain, loop 1
        _bv_event(30, 600000, 1, 5001, 60, "{t1}", "select 60;", 55, "sleeping", "", "", sleepA),
        _bv_event(30, 590000, 1, 5002, 70, "{t1}", "select 70;", 60, "suspended", "{t1}", frame, "select 60;"),
        # lead 80 (running, has a handle) blocks 90 for ten seconds: loop 2
        _bv_event(20, 10000, 2, 5003, 90, "{t1}", "select 90;", 80, "running", "", frame, "select 80;"),
        # lead 56 (sleeping, different text) blocks 61: loop 3
        _bv_event(10, 500000, 3, 5004, 61, "{t2}", "select 61;", 56, "sleeping", "", "", sleepB),
    ]


def _bv_fixture_h2():
    """A chain: 59 holds t1 (sleeping); 61 waits on t1 but holds t2; 62 waits
    on t2. The report for 62 names 61 as the blocker, and 61's own wait is on t1."""
    frame = ('<frame line="1" stmtstart="0" stmtend="40" '
             'sqlhandle="0x02000000BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB'
             '0000000000000000000000000000000000000000"/>')
    return [
        _bv_event(30, 60000, 11, 6001, 61, "{t1}", "update dbo.t1 set id = 1;", 59, "sleeping", "", "",
                  "update dbo.t1 set id = 0;"),
        _bv_event(30, 50000, 11, 6002, 62, "{t2}", "update dbo.t2 set id = 1;", 61, "suspended", "{t1}", frame,
                  "update dbo.t2 set id = 0;"),
    ]


def group_blockviewer_analysis(server, password, R, caps):
    """sp_HumanEventsBlockViewer analysis findings, read from fixture XML in a
    table (no Extended Events session, no blocked process threshold).

    Top Lead Blocker keeps a lead whose execution stack is empty (a session
    sleeping with an open transaction), and two different sleeping leads do not
    merge into one row. Without that, only the short running lead was listed,
    at 100 percent. A blocker in the middle of a chain is counted under the
    object it holds, not the one it waits on. And an object name lookup stuck
    behind another session's schema modification lock gives up after about a
    second and labels the object by id, instead of hanging until the lock goes."""
    db = "sp_HumanEvents_test_bva"
    group = "BlockViewerAnalysis"
    drop_db = (
        "IF DB_ID('" + db + "') IS NOT NULL BEGIN "
        "ALTER DATABASE [" + db + "] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; "
        "DROP DATABASE [" + db + "]; END;"
    )
    out, err = _sqlcmd(server, password,
                       "SET NOCOUNT ON; " + drop_db + " CREATE DATABASE [" + db + "];")
    setup_err = find_sql_errors(out) + find_sql_errors(err)
    R.check(group, "setup: scratch database created", not setup_err, str(setup_err))
    if setup_err:
        _sqlcmd(server, password, "SET NOCOUNT ON; " + drop_db)
        return

    def run_viewer(table, extra=""):
        sql = ("SET NOCOUNT ON; EXECUTE master.dbo.sp_HumanEventsBlockViewer "
               "@target_type = N'table', @target_database = N'" + db + "', "
               "@target_schema = N'dbo', @target_table = N'" + table + "', "
               "@target_column = N'x'" + extra + ";")
        t0 = time.time()
        o, e = _sqlcmd(server, password, sql, subprocess_timeout=90)
        return o + "\n" + e, time.time() - t0

    procs = []
    try:
        _sqlcmd(server, password,
                "SET NOCOUNT ON; CREATE TABLE dbo.t1 (id integer NOT NULL); "
                "CREATE TABLE dbo.t2 (id integer NOT NULL); "
                "INSERT dbo.t1 (id) VALUES (1); INSERT dbo.t2 (id) VALUES (1);", database=db)

        # --- Top Lead Blocker keeps sleeping leads
        _sqlcmd(server, password, _bv_load_sql("bv_h1", _bv_fixture_h1()), database=db)
        o, _ = run_viewer("bv_h1")
        R.check(group, "Top Lead Blocker: no severe SQL error",
                not find_sql_errors(o), str(find_sql_errors(o)))
        tops = [l for l in o.splitlines()
                if l.startswith("findings") and "Top Lead Blocker" in l]
        R.check(group, "Top Lead Blocker: both sleeping leads are listed",
                any("sleeping lead A" in l for l in tops) and any("sleeping lead B" in l for l in tops),
                "rows=%s" % [l[:160] for l in tops])
        R.check(group, "Top Lead Blocker: the running lead (about 1 percent of the wait) is not listed",
                not any("select 80" in l for l in tops),
                "rows=%s" % [l[:160] for l in tops])
        R.check(group, "Top Lead Blocker: two sleeping leads stay two rows (not merged)",
                len(tops) == 2, "rows=%d" % len(tops))

        # --- middle-of-chain blocker is charged to the object it holds
        _sqlcmd(server, password, _bv_load_sql("bv_h2", _bv_fixture_h2()), database=db)
        o, _ = run_viewer("bv_h2")
        R.check(group, "middle blocker: no severe SQL error",
                not find_sql_errors(o), str(find_sql_errors(o)))
        mid = [l for l in o.splitlines()
               if l.startswith("blocked_process_report") and re.search(r"\sblocking\s", l)
               and re.search(r"\s61\s", l)]
        R.check(group, "middle blocker 61 (waits on t1, holds t2): its blocking row is dbo.t2",
                len(mid) == 1 and "dbo.t2" in mid[0] and "dbo.t1" not in mid[0],
                "rows=%s" % [l[:200] for l in mid])
        locks_t1 = [l for l in o.splitlines()
                    if l.startswith("findings") and "Object Locks" in l and "dbo.t1" in l]
        R.check(group, "middle blocker: dbo.t1 is involved in 1 blocking session (59), not 2",
                len(locks_t1) == 1 and "involved in 1 blocking" in locks_t1[0],
                "rows=%s" % [l[-120:] for l in locks_t1])

        # --- name lookup behind a schema modification lock times out
        _sqlcmd(server, password, _bv_load_sql("bv_h3", _bv_fixture_h2()), database=db)
        hold = _sqlcmd_popen(
            server, password,
            "SET NOCOUNT ON; BEGIN TRANSACTION; ALTER TABLE dbo.t2 ADD c2 integer NULL; "
            "WAITFOR DELAY '00:00:25'; ROLLBACK TRANSACTION;", db)
        procs.append(hold)
        time.sleep(3)
        o, secs = run_viewer("bv_h3")
        still_held = hold.poll() is None
        R.check(group, "schema lock held: the viewer finished while the lock was still held",
                still_held, "elapsed %.1f s, hold already ended" % secs)
        R.check(group, "schema lock held: the viewer did not wait for the lock (under 15 seconds)",
                secs < 15, "elapsed %.1f s" % secs)
        R.check(group, "schema lock held: no severe SQL error (lock timeout is caught)",
                not find_sql_errors(o), str(find_sql_errors(o)))
        R.check(group, "schema lock held: the object is labelled by id when its name times out",
                "name lookup timed out" in o, "no timed-out label in output")
        try:
            hold.communicate(timeout=40)
        except subprocess.TimeoutExpired:
            hold.kill()
        procs = []
    finally:
        for p in procs:
            p.kill()
        _sqlcmd(server, password, "SET NOCOUNT ON; " + drop_db)
        out, _ = _sqlcmd(server, password,
                         "SET NOCOUNT ON; SELECT line = 'RESULT|left|' + CONVERT(varchar(11), "
                         "(SELECT COUNT_BIG(*) FROM sys.databases WHERE name = N'" + db + "'));")
        mm = re.search(r"RESULT\|left\|(\d+)", out)
        R.check(group, "cleanup: scratch database dropped",
                mm is not None and mm.group(1) == "0",
                "residual objects = %s" % (mm.group(1) if mm else "?"))


def group_blockviewer_chains(server, password, R, caps):
    """sp_HumanEventsBlockViewer chains and wait totals, read from fixture XML
    in a table: each wait is counted once, chains follow the session, reports
    from before a restart stay apart, and the list is in tree order."""
    db = "sp_HumanEvents_test_bvc"
    group = "BlockViewerChains"
    drop_db = (
        "IF DB_ID('" + db + "') IS NOT NULL BEGIN "
        "ALTER DATABASE [" + db + "] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; "
        "DROP DATABASE [" + db + "]; END;"
    )
    out, err = _sqlcmd(server, password,
                       "SET NOCOUNT ON; " + drop_db + " CREATE DATABASE [" + db + "];")
    setup_err = find_sql_errors(out) + find_sql_errors(err)
    R.check(group, "setup: scratch database created", not setup_err, str(setup_err))
    if setup_err:
        _sqlcmd(server, password, "SET NOCOUNT ON; " + drop_db)
        return

    base = time.time() - 3600

    def frame(letter):
        return ('<frame line="1" stmtstart="0" stmtend="40" sqlhandle="0x02000000%s%s"/>'
                % (letter * 40, "0" * 40))

    def ev(sec, wait_ms, loop, vspid, bspid, xid=None, stmt="A", vecid=0, becid=0, ms=0):
        """One report, sec seconds (and ms) after a fixed point an hour ago."""
        xml = _bv_event(0, wait_ms, loop, 9000 + vspid if xid is None else xid, vspid, "{t1}",
                        "select %d;" % vspid, bspid, "suspended", "", frame(stmt),
                        "update %d %s;" % (bspid, stmt))
        stamp = time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime(base + sec)) + ".%03dZ" % ms
        xml = re.sub(r'timestamp="[^"]*"', 'timestamp="%s"' % stamp, xml, count=1)
        for spid, ecid in ((vspid, vecid), (bspid, becid)):
            xml = xml.replace('spid="%d" sbid="0" ecid="0"' % spid,
                              'spid="%d" sbid="0" ecid="%d"' % (spid, ecid))
        return xml

    def run(table, events, extra=""):
        # a few reports a batch: the batch goes on the command line
        for i in range(0, len(events), 8):
            load = _bv_load_sql(table, events[i:i + 8]).split("\n")
            if i:
                load = [l for l in load if not l.startswith(("DROP TABLE", "CREATE TABLE"))]
            _sqlcmd(server, password, "\n".join(load), database=db)
        o, e = _sqlcmd(server, password,
                       "SET NOCOUNT ON; EXECUTE master.dbo.sp_HumanEventsBlockViewer "
                       "@target_type = N'table', @target_database = N'" + db + "', "
                       "@target_schema = N'dbo', @target_table = N'" + table + "', "
                       "@target_column = N'x'" + extra + ";", subprocess_timeout=90)
        out = o + "\n" + e
        R.check(group, table + ": no severe SQL error", not find_sql_errors(out),
                str(find_sql_errors(out)))
        return out

    def rows(out):
        """(level, the tree text, wait ms) of each list row, in order."""
        found = []
        for line in out.splitlines():
            m = re.search(r"((?:>\s+)*)(\(+[^()]*\)+ is (?:blocking|blocked by) \(+[^()]*\)+)", line)
            if line.startswith("blocked_process_report") and m:
                wait = re.search(r"\?>\s+(\d+)\s", line)
                level = m.group(1).count(">") - (1 if "blocked by" in m.group(2) else 0)
                text = m.group(2).replace("((", "(").replace("))", ")")
                found.append((level, text, int(wait.group(1)) if wait else None))
        return found

    def finding(out, check_id):
        return [l for l in out.splitlines() if re.match(r"findings\s+%d\s" % check_id, l)]

    def seconds(line):
        m = re.search(r"(\d+) (\d\d):(\d\d):(\d\d)", line)
        d, h, mi, s = (int(x) for x in m.groups())
        return d * 86400 + h * 3600 + mi * 60 + s

    def totals(out):
        """(database wait seconds, seconds of each Top Lead Blocker row)"""
        return ([seconds(l) for l in finding(out, 1000)],
                sorted(seconds(l) for l in finding(out, 9)))

    try:
        _sqlcmd(server, password,
                "SET NOCOUNT ON; CREATE TABLE dbo.t1 (id integer NOT NULL); "
                "CREATE TABLE dbo.t2 (id integer NOT NULL);", database=db)

        # --- one transaction, two waits; the second is reported twice
        o = run("bv_twice", [ev(100, 17000, 1, 60, 55, xid=500), ev(200, 19000, 2, 60, 55, xid=500),
                             ev(205, 24000, 3, 60, 55, xid=500)])
        waits = sorted(w for _, t, w in rows(o) if "blocked by" in t)
        R.check(group, "two waits of one transaction: each has its own blocked row",
                waits == [17000, 24000], "waits=%s" % waits)
        R.check(group, "two waits of one transaction: both are in the totals",
                totals(o) == ([41], [41]) and [seconds(l) for l in finding(o, 1001)] == [41],
                "totals=%s %s" % (totals(o), finding(o, 1001)))

        # --- session-owned application locks: every wait has transaction id 0
        o = run("bv_applock", [ev(100, 18000, 1, 104, 103, xid=0), ev(100, 19000, 1, 105, 103, xid=0),
                               ev(100, 17000, 1, 98, 106, xid=0), ev(300, 18000, 2, 105, 103, xid=0)])
        got = rows(o)
        R.check(group, "transaction id 0: four waits are four blocked and four blocking rows",
                len([1 for r in got if "blocked by" in r[1]]) == 4
                and len([1 for r in got if "is blocking" in r[1]]) == 4, "rows=%s" % got)
        R.check(group, "transaction id 0: the total is all four waits",
                totals(o)[0] == [72] and sum(totals(o)[1]) == 72, "totals=%s" % (totals(o),))
        R.check(group, "transaction id 0: the waits are not one blocking session",
                len(finding(o, 1)) == 1 and "involved in 4 blocking" in finding(o, 1)[0],
                str(finding(o, 1)))

        # --- the lead runs a second statement, and a lead changes, inside a wait
        o = run("bv_statement", [ev(100, 10000, 1, 60, 55, stmt="A"), ev(113, 23000, 2, 60, 55, stmt="B"),
                                 ev(400, 12000, 3, 70, 71, stmt="C"), ev(410, 22000, 4, 70, 72, stmt="D")])
        R.check(group, "lead blockers: each second of a wait is counted once, and they add up to the total",
                totals(o) == ([45], [10, 10, 12, 13]), "totals=%s" % (totals(o),))

        # --- one statement in two databases, the same wait reported late, a reused database id
        master = ev(100, 20000, 1, 62, 57).replace("<value>{dbid}</value>", "<value>1</value>", 1)
        master = master.replace('currentdb="{dbid}" currentdbname="{dbname}"', 'currentdb="1" currentdbname="master"')
        o = run("bv_shared", [ev(100, 20000, 1, 60, 55), master])
        leads = dict((m.group(1), m.group(2)) for m in
                     (re.search(r"findings\s+9\s+(\S+)\s+(update \d+ A;)", l) for l in finding(o, 9)) if m)
        R.check(group, "lead blockers: one statement in two databases has the text of its own database",
                leads == {db: "update 55 A;", "master": "update 57 A;"}, str(finding(o, 9)))
        o = run("bv_late", [ev(100, 8000, 1, 60, 55), ev(105, 13000, 2, 60, 55), ev(111, 18000, 3, 60, 55, ms=600)])
        R.check(group, "one wait with a report written late is counted once",
                totals(o) == ([18], [18]), "totals=%s" % (totals(o),))
        o, _ = _sqlcmd(server, password, "SET NOCOUNT ON; SELECT line = CONCAT('RESULT|id|', OBJECT_ID(N'dbo.t1'));",
                       database=db)
        proc = "&#x0A;Proc [Database Id = {dbid} Object Id = %s]" % re.search(r"RESULT\|id\|(\d+)", o).group(1)
        live = ev(100, 20000, 1, 60, 55).replace("update 55 A;", proc)
        gone = live.replace('currentdbname="{dbname}"', 'currentdbname="gone_db"').replace(
            '<data name="object_id">', '<data name="database_name"><value>gone_db</value></data><data name="object_id">')
        o = run("bv_live", [live])
        R.check(group, "lead blockers: a procedure call shows the procedure's name",
                len(finding(o, 9)) == 1 and "dbo.t1" in finding(o, 9)[0], str(finding(o, 9)))
        o = run("bv_gone", [gone])
        R.check(group, "lead blockers: a reused database id does not give another database's name",
                len(finding(o, 9)) == 1 and "dbo.t1" not in finding(o, 9)[0]
                and "Proc [Database Id" in finding(o, 9)[0], str(finding(o, 9)))

        # --- @database_name: a session of this database blocked in another one
        cross = ev(100, 20000, 1, 60, 55).replace("<value>{dbid}</value>", "<value>1</value>", 1)
        cross = cross.replace('currentdbname="{dbname}"', 'currentdbname="master"')
        cross = cross.replace('currentdbname="master"', 'currentdbname="{dbname}"', 1)
        o = run("bv_cross", [cross], ", @database_name = N'" + db + "'")
        got = [t for _, t, _ in rows(o)]
        R.check(group, "@database_name: a cross-database block keeps its blocker row",
                len(got) == 2, "rows=%s" % got)
        R.check(group, "@database_name: a cross-database block keeps its findings",
                len(finding(o, 1)) == 1 and len(finding(o, 2)) == 1 and len(finding(o, 8)) > 0
                and totals(o) == ([20], [20]) and len(finding(o, 1001)) == 1,
                "totals=%s 1=%s" % (totals(o), finding(o, 1)))

        # --- two chains of one pass, reported in no chain order
        o = run("bv_tree", [ev(100, 8000, 7, 131, 128, ms=3), ev(100, 8000, 7, 202, 201, ms=9),
                            ev(100, 8000, 7, 128, 129, ms=20), ev(100, 8000, 7, 201, 200, ms=31),
                            ev(100, 8000, 7, 132, 129, ms=44)])
        got = [(l, t) for l, t, _ in rows(o)]
        want = []
        for level, b, v in ((0, 129, 128), (1, 128, 131), (0, 129, 132), (0, 200, 201), (1, 201, 202)):
            want += [(level, "(%d:0) is blocking (%d:0)" % (b, v)),
                     (level, "(%d:0) is blocked by (%d:0)" % (v, b))]
        R.check(group, "blocking_tree: rows are in tree order, one chain after the other",
                got == want, "rows=%s" % got)

        # --- the same loop number and spid a day apart (a restart, or two servers)
        o = run("bv_restart", [ev(-86400, 17000, 5, 60, 55), ev(100, 17000, 5, 70, 60, stmt="B")])
        got = [l for l, _, _ in rows(o)]
        R.check(group, "same monitorLoop a day apart: two chains, two leads",
                got == [0, 0, 0, 0] and totals(o) == ([34], [17, 17]),
                "levels=%s totals=%s" % (got, totals(o)))

        # --- the middle session waits in worker 4, its victim names worker 0
        o = run("bv_parallel", [ev(100, 20000, 1, 56, 61, vecid=4), ev(100, 15000, 1, 54, 56)])
        got = [(l, t) for l, t, _ in rows(o)]
        R.check(group, "parallel worker: the chain goes on through the session",
                (1, "(56:0) is blocking (54:0)") in got and len(finding(o, 9)) == 1
                and totals(o) == ([35], [35]) and "across 2 blocked" in finding(o, 9)[0],
                "rows=%s leads=%s" % (got, finding(o, 9)))

        # --- a chain of 121 sessions, and two sessions that block each other
        o = run("bv_deep", [ev(100, 6000, 1, 101 + i, 100 + i) for i in range(120)])
        levels = [l for l, t, _ in rows(o) if "blocked by" in t]
        R.check(group, "a chain of 121 sessions: all of it, one lead",
                levels == list(range(120)) and len(finding(o, 9)) == 1 and totals(o) == ([720], [720]),
                "levels=%s totals=%s" % (levels[-3:], totals(o)))
        o = run("bv_cycle", [ev(100, 6000, 1, 81, 80), ev(100, 7000, 1, 80, 81), ev(100, 5000, 1, 82, 81)])
        got = [(l, t) for l, t, _ in rows(o) if "blocked by" in t]
        R.check(group, "a cycle: led by its lowest session, all waits counted",
                got == [(0, "(81:0) is blocked by (80:0)"), (1, "(80:0) is blocked by (81:0)"),
                        (1, "(82:0) is blocked by (81:0)")] and totals(o) == ([18], [18]),
                "rows=%s totals=%s" % (got, totals(o)))

        # --- a blocker with no spid
        gone = re.sub(r"<blocking-process><process .*?</process></blocking-process>",
                      "<blocking-process><process/></blocking-process>", ev(100, 9000, 1, 60, 55))
        o = run("bv_unresolved", [gone])
        got = [(l, t) for l, t, _ in rows(o) if "blocked by" in t]
        R.check(group, "unresolved blocker: shown, and it leads its chain",
                got == [(0, "(60:0) is blocked by (unresolved process)")]
                and totals(o) == ([9], [9]), "rows=%s totals=%s" % (rows(o), totals(o)))
    finally:
        _sqlcmd(server, password, "SET NOCOUNT ON; " + drop_db)
        out, _ = _sqlcmd(server, password,
                         "SET NOCOUNT ON; SELECT line = 'RESULT|left|' + CONVERT(varchar(11), "
                         "(SELECT COUNT_BIG(*) FROM sys.databases WHERE name = N'" + db + "'));")
        mm = re.search(r"RESULT\|left\|(\d+)", out)
        R.check(group, "cleanup: scratch database dropped",
                mm is not None and mm.group(1) == "0",
                "residual objects = %s" % (mm.group(1) if mm else "?"))


def group_blockviewer_logging(server, password, R, caps):
    """sp_HumanEventsBlockViewer logging and small findings, read from fixture
    XML in a table.

    The logging watermark is the newest event time in UTC, so a run after the
    clocks change does not skip or repeat an hour. A log table made before the
    UTC column existed gets the column and keeps working. Lock wait totals and
    Top Lead Blocker leave out reports for waits that are not lock waits. With no
    @target_type, a session that has an event_counter target next to its
    ring_buffer is read from the ring_buffer. A system_health run says that
    @object_name is ignored."""
    db = "sp_HumanEvents_test_bvl"
    group = "BlockViewerLogging"
    drop_db = (
        "IF DB_ID('" + db + "') IS NOT NULL BEGIN "
        "ALTER DATABASE [" + db + "] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; "
        "DROP DATABASE [" + db + "]; END;"
    )
    sname = "bv_logging_h6"
    drop_session = (
        "IF EXISTS (SELECT 1 FROM sys.server_event_sessions WHERE name = N'" + sname + "') "
        "BEGIN BEGIN TRY ALTER EVENT SESSION [" + sname + "] ON SERVER STATE = STOP; END TRY "
        "BEGIN CATCH END CATCH; DROP EVENT SESSION [" + sname + "] ON SERVER; END;"
    )
    out, err = _sqlcmd(server, password,
                       "SET NOCOUNT ON; " + drop_db + " CREATE DATABASE [" + db + "];")
    setup_err = find_sql_errors(out) + find_sql_errors(err)
    R.check(group, "setup: scratch database created", not setup_err, str(setup_err))
    if setup_err:
        _sqlcmd(server, password, "SET NOCOUNT ON; " + drop_db)
        return

    def run_viewer(table, extra=""):
        sql = ("SET NOCOUNT ON; EXECUTE master.dbo.sp_HumanEventsBlockViewer "
               "@target_type = N'table', @target_database = N'" + db + "', "
               "@target_schema = N'dbo', @target_table = N'" + table + "', "
               "@target_column = N'x'" + extra + ";")
        o, e = _sqlcmd(server, password, sql, subprocess_timeout=90)
        return o + "\n" + e

    log_args = (", @log_to_table = 1, @log_database_name = N'" + db + "', "
                "@log_schema_name = N'dbo'")
    log_table = "dbo.HumanEventsBlockViewer_BlockedProcessReport"

    def scalar(sql):
        o, _ = _sqlcmd(server, password,
                       "SET NOCOUNT ON; SELECT line = 'RESULT|v|' + CONVERT(varchar(40), (" + sql + "));",
                       database=db)
        mm = re.search(r"RESULT\|v\|(\S+)", o)
        return mm.group(1) if mm else "?"

    try:
        _sqlcmd(server, password,
                "SET NOCOUNT ON; CREATE TABLE dbo.t1 (id integer NOT NULL); "
                "CREATE TABLE dbo.t2 (id integer NOT NULL);", database=db)

        # --- the log watermark is in UTC
        _sqlcmd(server, password, _bv_load_sql("bv_l1", _bv_fixture_h1()), database=db)
        o = run_viewer("bv_l1", log_args)
        R.check(group, "logging: no severe SQL error", not find_sql_errors(o), str(find_sql_errors(o)))
        n1 = scalar("SELECT COUNT_BIG(*) FROM " + log_table)
        R.check(group, "logging: the first run logged rows", n1 not in ("?", "0"), "rows=%s" % n1)
        nulls = scalar("SELECT COUNT_BIG(*) FROM " + log_table + " WHERE event_time_utc IS NULL")
        R.check(group, "logging: every new row carries event_time_utc", nulls == "0", "NULL rows=%s" % nulls)
        o = run_viewer("bv_l1", log_args)
        n2 = scalar("SELECT COUNT_BIG(*) FROM " + log_table)
        R.check(group, "logging: a second run over the same reports adds no rows", n2 == n1,
                "before=%s after=%s" % (n1, n2))
        # Replay a daylight saving change: the stored local times are an hour
        # off the UTC ones (autumn, then spring). The watermark must not move.
        _sqlcmd(server, password, "SET NOCOUNT ON; UPDATE " + log_table +
                " SET event_time = DATEADD(HOUR, -1, event_time);", database=db)
        o = run_viewer("bv_l1", log_args)
        n3 = scalar("SELECT COUNT_BIG(*) FROM " + log_table)
        R.check(group, "logging: local times an hour early (autumn change): no events logged twice", n3 == n1,
                "before=%s after=%s" % (n1, n3))
        _sqlcmd(server, password, "SET NOCOUNT ON; UPDATE " + log_table +
                " SET event_time = DATEADD(HOUR, 2, event_time);", database=db)
        o = run_viewer("bv_l1", log_args)
        n4 = scalar("SELECT COUNT_BIG(*) FROM " + log_table)
        R.check(group, "logging: local times an hour late (spring change): events not skipped or repeated",
                n4 == n1, "before=%s after=%s" % (n1, n4))

        # --- a log table made before event_time_utc existed
        _sqlcmd(server, password, "SET NOCOUNT ON; DROP TABLE " + log_table + ";", database=db)
        _sqlcmd(server, password,
                "SET NOCOUNT ON; CREATE TABLE " + log_table + " (id bigint IDENTITY, "
                "collection_time datetime2(7) NOT NULL DEFAULT SYSDATETIME(), "
                "blocked_process_report varchar(22) NOT NULL, event_time datetime2(7) NULL, "
                "database_name sysname NULL, currentdbname sysname NULL, "
                "contentious_object nvarchar(4000) NULL, activity varchar(8) NULL, "
                "blocking_tree varchar(8000) NULL, spid integer NULL, ecid integer NULL, "
                "query_text xml NULL, wait_time_ms bigint NULL, status nvarchar(10) NULL, "
                "isolation_level nvarchar(50) NULL, lock_mode nvarchar(10) NULL, "
                "resource_owner_type nvarchar(256) NULL, transaction_count integer NULL, "
                "transaction_name nvarchar(1024) NULL, last_transaction_started datetime2(7) NULL, "
                "last_transaction_completed datetime2(7) NULL, client_option_1 varchar(261) NULL, "
                "client_option_2 varchar(307) NULL, wait_resource nvarchar(1024) NULL, "
                "priority integer NULL, log_used bigint NULL, client_app nvarchar(256) NULL, "
                "host_name nvarchar(256) NULL, login_name nvarchar(256) NULL, "
                "transaction_id bigint NULL, blocked_process_report_xml xml NULL, "
                "PRIMARY KEY CLUSTERED (collection_time, id));", database=db)
        # The old shape holds the newest local event time, as an older run wrote it.
        _sqlcmd(server, password,
                "SET NOCOUNT ON; INSERT " + log_table + " (blocked_process_report, event_time) "
                "VALUES ('blocked_process_report', "
                "DATEADD(MINUTE, DATEDIFF(MINUTE, GETUTCDATE(), SYSDATETIME()), DATEADD(MINUTE, -1, GETUTCDATE())));",
                database=db)
        o = run_viewer("bv_l1", log_args)
        R.check(group, "old log table: no severe SQL error", not find_sql_errors(o), str(find_sql_errors(o)))
        has_col = scalar("SELECT COUNT_BIG(*) FROM sys.columns WHERE object_id = OBJECT_ID(N'" +
                         log_table + "') AND name = N'event_time_utc'")
        R.check(group, "old log table: event_time_utc is added", has_col == "1", "columns=%s" % has_col)

        # --- a table with the name of the log table that somebody else made
        _sqlcmd(server, password,
                "SET NOCOUNT ON; CREATE TABLE dbo.Orders_BlockedProcessReport "
                "(id integer, note varchar(10), collection_time datetime2); "
                "INSERT dbo.Orders_BlockedProcessReport VALUES (1, 'old', '20200101'), (2, 'new', SYSDATETIME());",
                database=db)
        o = run_viewer("bv_l1", log_args + ", @log_table_name_prefix = N'Orders', @log_retention_days = 30")
        state = scalar("SELECT CONCAT(COUNT_BIG(*), '/', (SELECT COUNT_BIG(*) FROM sys.columns AS c "
                       "WHERE c.object_id = OBJECT_ID(N'dbo.Orders_BlockedProcessReport'))) "
                       "FROM dbo.Orders_BlockedProcessReport")
        R.check(group, "a table that is not a log table keeps its rows and columns, and the run stops",
                state == "2/3" and "Level 11" in o, "rows/columns=%s %s" % (state, o[-300:]))
        old_rows = scalar("SELECT COUNT_BIG(*) FROM " + log_table)
        R.check(group, "old log table: a row newer than every report keeps those reports from being logged again",
                old_rows == "1", "rows=%s" % old_rows)

        # --- lock wait totals and Top Lead Blocker leave out non-lock reports
        ev = [
            _bv_event(30, 20000, 21, 7001, 60, "{t1}", "select 60;", 55, "sleeping", "", "",
                      "update dbo.t1 set id = id; /* real lock lead */"),
            _bv_event(20, 600000, 22, 7002, 78, "{t2}", "select 78;", 77, "sleeping", "", "",
                      "select 1; /* memory grant lead */").replace("<text>LOCK</text>", "<text>GENERIC</text>"),
        ]
        _sqlcmd(server, password, _bv_load_sql("bv_l4", ev), database=db)
        o = run_viewer("bv_l4")
        R.check(group, "non-lock report: no severe SQL error", not find_sql_errors(o), str(find_sql_errors(o)))
        fl = [l for l in o.splitlines() if l.startswith("findings")]
        tops = [l for l in fl if "Top Lead Blocker" in l]
        R.check(group, "non-lock report: Top Lead Blocker lists the lock lead only",
                len(tops) == 1 and "real lock lead" in tops[0], "rows=%s" % [l[:160] for l in tops])
        tot = [l for l in fl if "Total database block wait time" in l]
        R.check(group, "non-lock report: database lock wait time is the 20 seconds of the lock report",
                len(tot) == 1 and "0 00:00:20:000" in tot[0], "rows=%s" % [l[:200] for l in tot])
        obj = [l for l in fl if "Total database and object block wait time" in l]
        R.check(group, "non-lock report: object lock wait time lists dbo.t1 only",
                len(obj) == 1 and "dbo.t1" in obj[0], "rows=%s" % [l[:200] for l in obj])

        # --- an auto-detected target skips target types that cannot be read
        _sqlcmd(server, password, "SET NOCOUNT ON; " + drop_session)
        out, err = _sqlcmd(server, password,
                           "SET NOCOUNT ON; CREATE EVENT SESSION [" + sname + "] ON SERVER "
                           "ADD EVENT sqlserver.blocked_process_report "
                           "ADD TARGET package0.event_counter, ADD TARGET package0.ring_buffer "
                           "WITH (MAX_MEMORY = 1024 KB, STARTUP_STATE = OFF); "
                           "ALTER EVENT SESSION [" + sname + "] ON SERVER STATE = START;")
        sess_err = find_sql_errors(out) + find_sql_errors(err)
        R.check(group, "target pick: test session with event_counter and ring_buffer created",
                not sess_err, str(sess_err))
        if not sess_err:
            o, e = _sqlcmd(server, password,
                           "SET NOCOUNT ON; EXECUTE master.dbo.sp_HumanEventsBlockViewer "
                           "@session_name = N'" + sname + "', @debug = 1;", subprocess_timeout=90)
            o = o + "\n" + e
            R.check(group, "target pick: no @target_type picks the ring_buffer, not the event_counter",
                    "target type: ring_buffer" in o and "target type: event_counter" not in o,
                    "output has ring_buffer=%s event_counter=%s" %
                    ("target type: ring_buffer" in o, "target type: event_counter" in o))

        # --- system_health says that @object_name is ignored
        o, e = _sqlcmd(server, password,
                       "SET NOCOUNT ON; EXECUTE master.dbo.sp_HumanEventsBlockViewer "
                       "@session_name = N'system_health', @object_name = N'dbo.t1';", subprocess_timeout=90)
        R.check(group, "system_health: @object_name gets an 'ignored' message",
                "@object_name is ignored for the system_health session" in (o + e),
                "message not in output")
    finally:
        _sqlcmd(server, password, "SET NOCOUNT ON; " + drop_session + drop_db)
        out, _ = _sqlcmd(server, password,
                         "SET NOCOUNT ON; SELECT line = 'RESULT|left|' + CONVERT(varchar(11), "
                         "(SELECT COUNT_BIG(*) FROM sys.databases WHERE name = N'" + db + "') + "
                         "(SELECT COUNT_BIG(*) FROM sys.server_event_sessions WHERE name = N'" + sname + "'));")
        mm = re.search(r"RESULT\|left\|(\d+)", out)
        R.check(group, "cleanup: scratch database and test session dropped",
                mm is not None and mm.group(1) == "0",
                "residual objects = %s" % (mm.group(1) if mm else "?"))


def _bvf_event(n, loop, victim, blocker):
    """One report. victim and blocker are dicts of the process attributes that
    the findings read; {dbid} and {dbname} are filled in by _bv_load_sql."""
    v = dict(spid=60, name="SELECT", lock="S", log=0, tc=1, res="KEY: 5:1 (a)",
             status="suspended", text="select 1;")
    v.update(victim)
    b = dict(spid=50, status="suspended", tc=1, o2=128056, iso="read committed (2)", text="update 1;")
    b.update(blocker)
    ts = time.strftime("%Y-%m-%dT%H:%M:%S.000Z", time.gmtime(time.time() - 3600 + n))
    return (
        '<event name="blocked_process_report" package="sqlserver" timestamp="' + ts + '">'
        '<data name="database_id"><value>{dbid}</value></data>'
        '<data name="object_id"><value>0</value></data>'
        '<data name="transaction_id"><value>%d</value></data>'
        '<data name="resource_owner_type"><value>1</value><text>%s</text></data>'
        '<data name="blocked_process"><value><blocked-process-report monitorLoop="%d">'
        '<blocked-process><process waitresource="%s" waittime="10000" transactionname="%s" '
        'lasttranstarted="2026-12-01T10:00:00.000" lockMode="%s" status="%s" spid="%d" ecid="0" '
        'trancount="%d" logused="%d" lastbatchstarted="2026-12-01T10:00:00.000" '
        'isolationlevel="read committed (2)" currentdb="{dbid}" currentdbname="{dbname}" '
        'clientoption1="671088672" clientoption2="128056">'
        '<executionStack/><inputbuf>%s</inputbuf></process></blocked-process>'
        '<blocking-process><process status="%s" spid="%d" ecid="0" trancount="%d" '
        'lastbatchstarted="2026-12-01T09:00:00.000" isolationlevel="%s" currentdb="{dbid}" '
        'currentdbname="{dbname}" clientoption1="671088672" clientoption2="%d">'
        '<executionStack/><inputbuf>%s</inputbuf></process></blocking-process>'
        '</blocked-process-report></value></data></event>'
    ) % (7000 + n, v.get("owner", "LOCK"), loop, v["res"], v["name"], v["lock"],
         v["status"], v["spid"], v["tc"], v["log"], v["text"], b["status"], b["spid"], b["tc"], b["iso"], b["o2"], b["text"])


def _bvf_fixtures():
    """Table name to events. Each table is one case of the findings."""
    def behind(blocker, first=61, **victim):
        """Three victims, each with its own transaction, behind one blocker."""
        return [_bvf_event(i, i + 1, dict(victim, spid=first + i), blocker) for i in range(3)]

    xact = "XACT: 5:100:0 KEY: 5:1 (a)"
    reads = [
        _bvf_event(1, 1, dict(spid=61), {}),
        _bvf_event(2, 2, dict(spid=62, name="user_transaction"), {}),
        # the same session again, in a later transaction
        _bvf_event(3, 3, dict(spid=61), {}),
        # writes: optimized locking, then foreign key checks
        _bvf_event(4, 4, dict(spid=63, name="UPDATE", res=xact, tc=2), {}),
        _bvf_event(5, 5, dict(spid=64, name="user_transaction", res=xact, tc=2), {}),
        _bvf_event(6, 6, dict(spid=65, name="INSERT", log=216), {}),
        _bvf_event(7, 7, dict(spid=66, name="user_transaction", log=236), {}),
        _bvf_event(8, 8, dict(spid=67, name="DELETE"), {}),
        # reads: optimized locking, then a write that reads its source
        _bvf_event(9, 9, dict(spid=68, name="SELECT", res=xact, tc=2), {}),
        _bvf_event(10, 10, dict(spid=69, name="user_transaction", res=xact), {}),
        _bvf_event(11, 11, dict(spid=70, name="INSERT"), {}),
    ]
    # background tasks that wait for a S lock, then two reads, then one read
    # of a report without a status
    bg_waits = [_bvf_event(i, i, dict(spid=20 + i, name="user_transaction", status="background"), {})
                for i in (1, 2, 3)]
    bg_and_reads = bg_waits + [_bvf_event(i, i, dict(spid=60 + i), {}) for i in (4, 5)] + [
        _bvf_event(6, 6, dict(spid=66), {}).replace('status="suspended" spid="66"', 'spid="66"')]
    # a Service Broker activated procedure reads, next to tasks of the server
    bg_activated = [_bvf_event(i, i, dict(spid=20 + i, name=name, status="background"), {})
                    for i, name in ((1, "SELECT"), (2, "SELECT"), (3, "GhostCleanupTask"),
                                    (4, "GhostCleanupTask"))]
    # threads of one parallel query: the event has no database, the report has
    no_db = [_bvf_event(1, 1, dict(spid=61, owner="EXCHANGE", name="SELECT", lock="", res=""), dict(spid=61))
             .replace("<value>{dbid}</value>", '<value>0</value></data><data name="database_name"><value/>')
             .replace('currentdbname="{dbname}"', 'currentdbname="msdb"')]
    db_lock = [_bvf_event(1, 1, dict(spid=61, name="", res="DATABASE: {dbid}:0 "), {})]
    one_time = [
        _bvf_event(1, 1, dict(spid=60 + i, owner="EXCHANGE", name="SELECT", lock="", res=""),
                   dict(spid=60 + i))
        for i in range(3)
    ]
    return {
        "reads": reads,
        "sleeper": behind(dict(status="sleeping")),
        "implicit": behind(dict(status="sleeping", o2=128058)),
        "running": behind(dict(tc=2)),
        "repeatable": behind(dict(iso="repeatable read (3)")),
        "serializable": behind(dict(iso="serializable (4)")),
        "background": behind(dict(status="background")),
        "done": behind(dict(status="done")),
        "compile": behind({}, lock="X", res="OBJECT: 5:100:0 [[COMPILE]]"),
        "applock": behind({}, lock="X", res="APPLICATION: 5:0:[r1]:(a)"),
        "stats": [_bvf_event(1, 1, dict(spid=61, name="UpdateQPStats"), {})],
        "sqlsource": [_bvf_event(i, i, dict(spid=60 + i, name="sqlsource_transform", lock="Sch-S"), {})
                      for i in (1, 2)],
        "nonlock": one_time,
        "bg_waits": bg_waits,
        "bg_and_reads": bg_and_reads,
        "bg_activated": bg_activated,
        "no_db": no_db,
        "db_lock": db_lock,
    }


def group_blockviewer_findings(server, password, R, caps):
    """sp_HumanEventsBlockViewer: what the findings count, read from fixture
    XML in a table.

    Blocked writes are not select queries. The blocking process counts for the
    implicit and user transaction findings. A compile is not a statistics
    update. The findings count sessions or lock resources, not victims'
    transactions, and non-lock reports are counted per report. Background tasks
    are not select queries. No aggregate reads a NULL. On Amazon RDS the setup
    messages name the DB parameter group and not sp_configure (#1239)."""
    db = "sp_HumanEvents_test_bvf"
    group = "BlockViewerFindings"
    drop_db = ("IF DB_ID('" + db + "') IS NOT NULL BEGIN "
               "ALTER DATABASE [" + db + "] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; "
               "DROP DATABASE [" + db + "]; END;")

    def execute(sql, database=db):
        o, e = _sqlcmd(server, password, sql, database=database, subprocess_timeout=120)
        return o + "\n" + e

    o = execute("SET NOCOUNT ON; " + drop_db + " CREATE DATABASE [" + db + "];", "master")
    R.check(group, "setup: scratch database created", not find_sql_errors(o), str(find_sql_errors(o)))
    if find_sql_errors(o):
        return
    try:
        install = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..",
                               "sp_HumanEventsBlockViewer.sql")
        r = subprocess.run(
            _sqlcmd_prefix() + ["-S", server, "-U", "sa", "-P", password, "-d", db, "-b", "-i", install],
            capture_output=True, timeout=300)
        R.check(group, "setup: procedure installed", r.returncode == 0,
                r.stdout.decode("utf-8", errors="replace")[:300])
        execute("SET NOCOUNT ON; CREATE TABLE dbo.t1 (id integer NOT NULL); "
                "CREATE TABLE dbo.t2 (id integer NOT NULL);")

        found = {}
        for table, events in _bvf_fixtures().items():
            o = execute(_bv_load_sql(table, events))
            R.check(group, table + ": fixture loaded", not find_sql_errors(o), str(find_sql_errors(o)))
            o = execute("SET NOCOUNT ON; EXECUTE dbo.sp_HumanEventsBlockViewer "
                        "@target_type = N'table', @target_database = N'" + db + "', "
                        "@target_schema = N'dbo', @target_table = N'" + table + "', "
                        "@target_column = N'x', @skip_execution_plans = 1;")
            R.check(group, table + ": no errors", not find_sql_errors(o), str(find_sql_errors(o)))
            found[table] = o

        def says(table, text, name):
            lines = [l.strip()[:250] for l in found[table].splitlines()
                     if "There have been" in l or "has had" in l]
            R.check(group, name, text in found[table], "%r not in %s" % (text, lines))

        def silent(table, text, name):
            R.check(group, name, text not in found[table], "%r was found" % text)

        says("reads", "been 6 select queries", "check 3: six reads of five sessions, no writes")
        says("sleeper", "been 1 sleeping queries", "check 6: one sleeping blocker counts once")
        says("sleeper", "been 1 user transaction queries", "check 7: a sleeping blocker is found")
        silent("sleeper", "implicit transaction queries", "check 7: not an implicit transaction")
        says("implicit", "been 1 implicit transaction queries", "check 7: an implicit blocker is found")
        silent("implicit", "user transaction queries", "check 7: implicit is not a user transaction")
        silent("running", "user transaction queries", "check 7: a running statement is not counted")
        says("repeatable", "been 1 repeatable read queries", "check 4: one repeatable read blocker")
        says("serializable", "been 1 serializable queries", "check 5: one serializable blocker")
        says("background", "been 1 background queries", "check 6: one background blocker")
        says("done", "been 1 done queries", "check 6: one done blocker")
        says("compile", "been 1 compile locks", "check 6: one compile lock")
        says("applock", "been 1 application locks", "check 6: one application lock")
        says("stats", "been 1 auto stats updates", "check 7: a statistics update")
        silent("sqlsource", "auto stats updates", "check 7: a compile is not a statistics update")
        says("sqlsource", "been 2 queries waiting for a lock while compiling",
             "check 7: waits during compile")
        says("nonlock", "has had 3 blocked process report(s)", "check 10: reports of the same time")
        silent("bg_waits", "select queries", "check 3: background tasks are not select queries")
        says("bg_waits", "been 3 background queries", "check 6: the three background tasks")
        says("bg_and_reads", "been 3 select queries",
             "check 3: only the reads count, also the one without a status")
        says("bg_and_reads", "been 3 background queries", "check 6: background tasks next to reads")
        says("bg_activated", "been 2 select queries",
             "check 3: reads of an activated procedure count, background tasks do not")
        says("no_db", "The database msdb has had", "check 10: no database in the event, the report has it")
        says("no_db", "Unresolved: database: msdb", "no database in the event: the rows have the report's")
        silent("no_db", "unknown", "no database in the event: nothing says unknown")
        says("db_lock", "The database " + db + " has been involved in 1 blocking sessions",
             "check 2: a database lock names the database")
        silent("db_lock", "Unresolved", "a database lock is not unresolved")
        o = execute("SET NOCOUNT ON; EXECUTE dbo.sp_HumanEventsBlockViewer "
                    "@target_type = N'table', @target_database = N'" + db + "', "
                    "@target_schema = N'dbo', @target_table = N'db_lock', @target_column = N'x', "
                    "@skip_execution_plans = 1, @object_name = N'Database: " + db + "';")
        R.check(group, "@object_name can be the database of a database lock",
                "1 blocking sessions" in o and "needs a schema" not in o, o[-400:])
        warned = [table for table, o in found.items() if "Null value is eliminated" in o]
        R.check(group, "no NULL aggregate warning", not warned, "warning for %s" % warned)

        # --- setup messages on RDS and off it, from copies of the procedures. The
        # copy looks for this scratch database and not for rdsadmin, and its
        # threshold checks take any setting.
        here = os.path.dirname(os.path.abspath(__file__))
        gate = "CONVERT(integer, c.value_in_use) "

        def copy_says(name, rds, edits, call, start):
            with open(os.path.join(here, "..", name + ".sql"), encoding="utf-8-sig") as f:
                text = f.read()
            for a, b in edits + ([("DB_ID(N'rdsadmin')", "DB_ID(N'" + db + "')")] if rds else []):
                if a not in text:
                    return "%s is not in %s" % (a, name)
                text = text.replace(a, b)
            path = os.path.join(tempfile.gettempdir(), "%s_%d_%s.sql" % (db, os.getpid(), re.sub(r"\W", "_", server)))
            try:
                with open(path, "w", encoding="utf-8") as f:
                    f.write(text)
                r = subprocess.run(
                    _sqlcmd_prefix() + ["-S", server, "-U", "sa", "-P", password, "-d", db, "-b", "-i", path],
                    capture_output=True, timeout=300)
            finally:
                if os.path.exists(path):
                    os.remove(path)
            if r.returncode != 0:
                return "copy not installed: " + r.stdout.decode("utf-8", errors="replace")[:300]
            o = execute("SET NOCOUNT ON; EXECUTE dbo." + name + " " + call + ";")
            at = o.find(start)
            return o[at:at + 400] if at >= 0 else "not found: " + start

        viewer = "sp_HumanEventsBlockViewer"
        on = [(gate + "= 0", gate + ">= 0")]
        advice = [(gate + "= 0", gate + "< 0"), (gate + "<> 5", gate + ">= 0")]
        for what, name, edits, call, start in (
                ("help", viewer, on, "@help = 1", "Unless you want to use the lousy version"),
                ("threshold 0", viewer, on, "@session_name = N'bvf_none'",
                 "Unless you want to use the lousy version"),
                ("threshold not 5", viewer, advice, "@session_name = N'bvf_none'", "For best results"),
                ("sp_HumanEvents", "sp_HumanEvents", on, "@event_type = N'blocking'",
                 "You need to set up the blocked process report")):
            o = copy_says(name, True, edits, call, start)
            R.check(group, "setup message on RDS: " + what,
                    "to 5 in the DB parameter group" in o and "EXECUTE sys.sp_configure" not in o, o)
            o = copy_says(name, False, edits, call, start)
            R.check(group, "setup message off RDS: " + what,
                    "EXECUTE sys.sp_configure 'blocked process threshold', 5;" in o
                    and "parameter group" not in o, o)
        o = copy_says(viewer, True, on, "@help = 1", "RDS does not accept the file name")
        R.check(group, "help on RDS: what to use for the session script",
                "@event_type = N'blocking', @keep_alive = 1;" in o and "D:\\rdsdbdata\\Log\\" in o, o)
        o = copy_says(viewer, False, on, "@help = 1", "RDS does not accept the file name")
        R.check(group, "help off RDS: no line about it", o.startswith("not found"), o)
    finally:
        execute("SET NOCOUNT ON; " + drop_db, "master")


def group_blockviewer_pairs(server, password, R, caps):
    """sp_HumanEventsBlockViewer: the two rows of a report (#1266), read from
    fixture XML in a table.

    A blocking row has the transaction of the blocker, or none if the report has
    none. A wait behind two blockers in turn keeps a pair of rows for each, from
    the newest report of each, and a second logging run adds only new reports.
    The select finding counts reads at read committed only."""
    db = "sp_HumanEvents_test_bvp"
    group = "BlockViewerPairs"
    drop_db = ("IF DB_ID('" + db + "') IS NOT NULL BEGIN "
               "ALTER DATABASE [" + db + "] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; "
               "DROP DATABASE [" + db + "]; END;")
    log_table = "dbo.HumanEventsBlockViewer_BlockedProcessReport"

    def execute(sql, database=db):
        o, e = _sqlcmd(server, password, sql, database=database, subprocess_timeout=120)
        return o + "\n" + e

    def run_viewer(table, extra):
        o = execute("SET NOCOUNT ON; EXECUTE dbo.sp_HumanEventsBlockViewer "
                    "@target_type = N'table', @target_database = N'" + db + "', "
                    "@target_schema = N'dbo', @target_table = N'" + table + "', "
                    "@target_column = N'x'" + extra + ";")
        R.check(group, table + ": no errors", not find_sql_errors(o), str(find_sql_errors(o)))
        return o

    def logged(table, events):
        """Log the events, and return the rows of the log table."""
        execute(_bv_load_sql(table, events))
        run_viewer(table, ", @log_to_table = 1, @log_database_name = N'" + db + "', "
                          "@log_schema_name = N'dbo'")
        o = execute("SET NOCOUNT ON; SELECT line = CONCAT('RESULT|', l.activity, '|', l.spid, '|', "
                    "l.wait_time_ms, '|', ISNULL(CONVERT(varchar(20), l.transaction_id), 'none')) "
                    "FROM " + log_table + " AS l;")
        return sorted(tuple(m) for m in re.findall(r"RESULT\|(\w+)\|(\d+)\|(\d+)\|(\w+)", o))

    def report(seconds_ago, wait_ms, loop, blocker, xactid):
        """One wait of session 60, transaction 9001, that began 100 seconds ago."""
        ev = _bv_event(seconds_ago / 60.0, wait_ms, loop, 9001, 60, "{t1}", "update 1;",
                       blocker, "sleeping", "{t2}", "", "select 1;")
        return ev.replace(' xactid="10001"', "" if xactid is None else ' xactid="%d"' % xactid)

    o = execute("SET NOCOUNT ON; " + drop_db + " CREATE DATABASE [" + db + "];", "master")
    R.check(group, "setup: scratch database created", not find_sql_errors(o), str(find_sql_errors(o)))
    if find_sql_errors(o):
        return
    try:
        install = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..",
                               "sp_HumanEventsBlockViewer.sql")
        r = subprocess.run(
            _sqlcmd_prefix() + ["-S", server, "-U", "sa", "-P", password, "-d", db, "-b", "-i", install],
            capture_output=True, timeout=300)
        R.check(group, "setup: procedure installed", r.returncode == 0,
                r.stdout.decode("utf-8", errors="replace")[:300])
        execute("SET NOCOUNT ON; CREATE TABLE dbo.t1 (id integer NOT NULL); "
                "CREATE TABLE dbo.t2 (id integer NOT NULL);")

        # --- three reports behind session 55, which starts new transactions,
        # then two behind session 56
        events = [report(90, 10000, 1, 55, 501), report(85, 15000, 2, 55, 502),
                  report(80, 20000, 3, 55, 503), report(75, 25000, 4, 56, 601),
                  report(70, 30000, 5, 56, 601)]
        first = [("blocked", "60", "20000", "9001"), ("blocked", "60", "30000", "9001"),
                 ("blocking", "55", "20000", "503"), ("blocking", "56", "30000", "601")]
        got = logged("pairs", events)
        # the wait time of a blocking row is the blocker's own, and the fixture gives it the victim's
        R.check(group, "one pair for each blocker, the newest, with each session's own transaction",
                got == first, "rows=%s" % got)
        got = logged("pairs", events)
        R.check(group, "a second run logs nothing twice", got == first, "rows=%s" % got)
        got = logged("pairs", events + [report(65, 35000, 6, 56, 601)])
        R.check(group, "a new report adds its own pair only",
                got == sorted(first + [("blocked", "60", "35000", "9001"),
                                       ("blocking", "56", "35000", "601")]), "rows=%s" % got)

        execute("SET NOCOUNT ON; DROP TABLE " + log_table + ";")
        got = logged("no_xactid", [report(90, 10000, 1, 55, None)])
        R.check(group, "no transaction in the report: the blocking row has none",
                got == [("blocked", "60", "10000", "9001"), ("blocking", "55", "10000", "none")],
                "rows=%s" % got)

        # --- the select finding and the isolation level of the readers
        def reads(table, levels):
            events = []
            for i, level in enumerate(levels, 1):
                ev = _bvf_event(i, i, dict(spid=60 + i), {})
                new = "" if level is None else 'isolationlevel="%s"' % level
                events.append(ev.replace('isolationlevel="read committed (2)"', new, 1))
            execute(_bv_load_sql(table, events))
            return re.findall(r"been (\d+) select queries", run_viewer(table, ", @skip_execution_plans = 1"))

        rc, rr, ser = "read committed (2)", "repeatable read (3)", "serializable (4)"
        got = reads("reads_rr", [rr, rr, ser])
        R.check(group, "check 3: repeatable read and serializable reads do not count", got == [], str(got))
        got = reads("reads_mixed", [rc, rc, rr, ser])
        R.check(group, "check 3: only the read committed reads count", got == ["2"], str(got))
        got = reads("reads_unknown", [None, None])
        R.check(group, "check 3: reads with no isolation level count", got == ["2"], str(got))
    finally:
        execute("SET NOCOUNT ON; " + drop_db, "master")


def group_blockviewer_results(server, password, R, caps):
    """sp_HumanEventsBlockViewer results (#1025), from fixture XML in a table,
    plus two event sessions for the file pattern.

    An object filter keeps a session that later waited on something else, and
    both sides of a self-blocking report. A self-blocking report does not take
    the lead from a lead blocker. A procedure name that cannot be found leaves
    the input buffer text. Logging does not reach back past the retention
    period. The findings work when the procedure's database and tempdb have
    different collations. A session's file read does not take the files of
    sessions whose names start the same. The setup scripts run RECONFIGURE
    after 'show advanced options'."""
    db = "sp_HumanEvents_test_bvr"
    cdb = "sp_HumanEvents_test_bvr_coll"
    group = "BlockViewerResults"

    def drop_db(name):
        return ("IF DB_ID('" + name + "') IS NOT NULL BEGIN "
                "ALTER DATABASE [" + name + "] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; "
                "DROP DATABASE [" + name + "]; END; ")

    stamp = str(int(time.time()))
    sess = "bv_results_sess_" + stamp
    sess_names = [sess, sess + "_app1", sess + "_0_app"]
    drop_sessions = "".join(
        "IF EXISTS (SELECT 1 FROM sys.server_event_sessions WHERE name = N'" + s + "') "
        "DROP EVENT SESSION [" + s + "] ON SERVER; " for s in sess_names)

    out, err = _sqlcmd(server, password,
                       "SET NOCOUNT ON; " + drop_db(db) + drop_db(cdb) +
                       "CREATE DATABASE [" + db + "]; "
                       "CREATE DATABASE [" + cdb + "] COLLATE Turkish_CI_AS;")
    setup_err = find_sql_errors(out) + find_sql_errors(err)
    R.check(group, "setup: scratch databases created", not setup_err, str(setup_err))
    if setup_err:
        _sqlcmd(server, password, "SET NOCOUNT ON; " + drop_db(db) + drop_db(cdb))
        return

    def execute(sql, database="master"):
        o, e = _sqlcmd(server, password, sql, database=database, subprocess_timeout=120)
        return o + "\n" + e

    def run_viewer(table, extra="", procdb="master", tabledb=db):
        return execute(
            "SET NOCOUNT ON; EXECUTE " + procdb + ".dbo.sp_HumanEventsBlockViewer "
            "@target_type = N'table', @target_database = N'" + tabledb + "', "
            "@target_schema = N'dbo', @target_table = N'" + table + "', "
            "@target_column = N'x'" + extra + ";")

    def load(table, events, database=db):
        execute(_bv_load_sql(table, events), database)

    def details(o):
        """(activity, spid, line) for each detail row. The query text spans
        lines, so a row runs from one row marker to the next."""
        rows = []
        for chunk in re.split(r"(?m)^(?=blocked_process_report |findings )", o):
            if chunk.startswith("blocked_process_report "):
                mm = re.search(r"\s(blocked|blocking)\s.*?\)\s(\d+)\s0\s", chunk, re.S)
                if mm:
                    rows.append((mm.group(1), int(mm.group(2)), chunk))
        return rows

    def findings(o, name):
        return [l for l in o.splitlines() if l.startswith("findings") and name in l]

    log_args = (", @log_to_table = 1, @log_database_name = N'" + db + "', "
                "@log_schema_name = N'dbo'")
    log_table = "dbo.HumanEventsBlockViewer_BlockedProcessReport"

    def scalar(sql):
        o = execute("SET NOCOUNT ON; SELECT line = 'RESULT|v|' + CONVERT(varchar(40), (" + sql + "));", db)
        mm = re.search(r"RESULT\|v\|(\S+)", o)
        return mm.group(1) if mm else "?"

    holds = []
    try:
        for d in (db, cdb):
            execute("SET NOCOUNT ON; CREATE TABLE dbo.t1 (id integer NOT NULL); "
                    "CREATE TABLE dbo.t2 (id integer NOT NULL); "
                    "INSERT dbo.t1 (id) VALUES (1); INSERT dbo.t2 (id) VALUES (1);", d)

        # --- setup scripts
        o = execute("EXECUTE master.dbo.sp_HumanEventsBlockViewer @help = 1;")
        R.check(group, "help: RECONFIGURE comes between the two sp_configure calls",
                re.search(r"'show advanced options', 1;\s+RECONFIGURE;\s+"
                          r"EXECUTE sys\.sp_configure 'blocked process threshold'", o) is not None,
                "setup script not as expected")

        # --- one transaction waits on t1, then on t2
        ev = [
            _bv_event(30, 20000, 1, 8001, 60, "{t1}", "select 1;", 55, "sleeping", "", "", "select 0;"),
            _bv_event(20, 30000, 2, 8001, 60, "{t2}", "select 2;", 56, "sleeping", "", "", "select 0;"),
        ]
        load("two_waits", ev)
        o = run_viewer("two_waits", ", @object_name = N'dbo.t1'")
        got = sorted((a, s) for a, s, _ in details(o))
        R.check(group, "object filter: the session that later waited elsewhere is still listed",
                got == [("blocked", 60), ("blocking", 55)], "rows=%s" % got)
        o = run_viewer("two_waits")
        got = sorted((a, s) for a, s, _ in details(o))
        R.check(group, "no filter: both waits of one transaction are listed",
                got == [("blocked", 60), ("blocked", 60), ("blocking", 55), ("blocking", 56)],
                "rows=%s" % got)

        # --- a normal chain has one row for each report and side
        load("chain", _bv_fixture_h1())
        o = run_viewer("chain")
        got = sorted((a, s) for a, s, _ in details(o))
        want = sorted([("blocked", 60), ("blocking", 55), ("blocked", 70), ("blocking", 60),
                       ("blocked", 90), ("blocking", 80), ("blocked", 61), ("blocking", 56)])
        R.check(group, "normal chain: no duplicate rows", got == want, "rows=%s" % got)
        # the fixture's clientoption1 is 0x28000020 and clientoption2 is 0x1F438
        R.check(group, "SET options: the names are the ones in the stored report",
                all(re.search(r"\sQUOTED_IDENTIFIER, ANSI_NULL_DFLT_ON\s+"
                              r"ANSI_WARNINGS, ANSI_PADDING, ANSI_NULLS, CONCAT_NULL_YIELDS_NULL\s", c)
                    for _, _, c in details(o)),
                "rows=%s" % [c[-700:] for _, _, c in details(o)][:1])
        execute("SET NOCOUNT ON; DROP TABLE IF EXISTS " + log_table + ";", db)
        run_viewer("chain", log_args)
        n1 = scalar("SELECT COUNT_BIG(*) FROM " + log_table)
        run_viewer("chain", log_args)
        n2 = scalar("SELECT COUNT_BIG(*) FROM " + log_table)
        R.check(group, "normal chain: logging keeps one row for each report and side, once",
                n1 == "8" and n2 == "8", "first=%s second=%s" % (n1, n2))

        # --- a self-blocking report does not take the lead
        frame = ('<frame line="1" stmtstart="0" stmtend="40" '
                 'sqlhandle="0x02000000CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC'
                 '0000000000000000000000000000000000000000"/>')
        ev = [
            _bv_event(30, 200000, 5, 8101, 60, "{t1}", "select 60;", 52, "sleeping", "", "",
                      "select 1; /* the lead */"),
            _bv_event(30, 150000, 5, 8102, 70, "{t1}", "select 70;", 60, "suspended", "{t1}", frame,
                      "select 60;"),
            _bv_event(30, 100000, 5, 8103, 52, "{t1}", "select 1; /* the lead */", 52, "suspended", "{t1}",
                      "", "select 1; /* the lead */"),
        ]
        load("self_block", ev)
        o = run_viewer("self_block")
        tops = findings(o, "Top Lead Blocker")
        R.check(group, "self-blocking report: the lead blocker is still the only one",
                len(tops) == 1 and "the lead" in tops[0], "rows=%s" % [l[:200] for l in tops])
        R.check(group, "self-blocking report: the lead has the wait of its two victims only",
                len(tops) == 1 and "0 00:05:50" in tops[0], "rows=%s" % [l[-200:] for l in tops])
        rows = details(o)
        R.check(group, "self-blocking report: both of its sides are in the details",
                any(a == "blocked" and s == 52 for a, s, _ in rows) and
                any(a == "blocking" and s == 52 and "((52:0)) is blocking ((52:0))" in c for a, s, c in rows),
                "rows=%s" % [(a, s) for a, s, _ in rows])
        R.check(group, "self-blocking report: the chain keeps its levels",
                any(" > ((60:0)) is blocking ((70:0))" in c for _, _, c in rows),
                "no second level row")

        # --- the input buffer is kept when the procedure name cannot be found
        execute("CREATE PROCEDURE dbo.bv_named AS RETURN;", db)
        oid = scalar("SELECT OBJECT_ID(N'dbo.bv_named')")
        gone = "&#x0A;Proc [Database Id = {dbid} Object Id = 999999999]"
        here = "&#x0A;Proc [Database Id = {dbid} Object Id = %s]" % oid
        ev = [
            _bv_event(30, 20000, 1, 8201, 60, "{t1}", gone, 55, "sleeping", "", "", here),
        ]
        load("proc_names", ev)
        o = run_viewer("proc_names")
        rows = details(o)
        R.check(group, "procedure not found: query_text keeps the database and object ids",
                any(a == "blocked" and
                    re.search(r"<\?query\s+Proc \[Database Id = \d+ Object Id = 999999999\]", c)
                    for a, s, c in rows),
                "rows=%s" % [c[:300] for _, _, c in rows])
        R.check(group, "procedure found: query_text is its name",
                any(a == "blocking" and re.search(r"<\?query\s+dbo\.bv_named", c) for a, s, c in rows),
                "rows=%s" % [c[:300] for _, _, c in rows])

        # --- the plan rows keep query text that holds the end of an XML instruction
        plan_text = "select bv_plan_text = count_big(*) from dbo.t1 as t where t.id < 5 and '<?a?>' <> '<?b?>>';"
        execute("SET NOCOUNT ON; DECLARE @s nvarchar(max) = N'" + _esc(plan_text) + "'; "
                "EXECUTE (@s); EXECUTE (@s);", db)
        o = execute("SET NOCOUNT ON; SELECT line = 'RESULT|h|' + CONVERT(varchar(130), qs.sql_handle, 1) + '|' + "
                    "CONVERT(varchar(11), qs.statement_start_offset) + '|' + "
                    "CONVERT(varchar(11), qs.statement_end_offset) "
                    "FROM sys.dm_exec_query_stats AS qs CROSS APPLY sys.dm_exec_sql_text(qs.sql_handle) AS st "
                    "WHERE st.text = N'" + _esc(plan_text) + "';", db)
        mm = re.search(r"RESULT\|h\|(0x\w+)\|(-?\d+)\|(-?\d+)", o)
        R.check(group, "plan text: the statement is in the plan cache", mm is not None, "no sql_handle")
        if mm:
            frame = '<frame line="1" sqlhandle="%s" stmtstart="%s" stmtend="%s"/>' % mm.groups()
            shown = plan_text.replace("<", "&lt;").replace(">", "&gt;")
            load("plan_text", [_bv_event(30, 20000, 1, 8251, 60, "{t1}", "select 60;", 55, "running", "",
                                         frame, shown)])
            o = run_viewer("plan_text")
            at = o.find("available_plans")
            R.check(group, "plan text: the plan row shows the query text",
                    at >= 0 and "bv_plan_text" in o[at:at + 400],
                    "row=%s" % (o[at:at + 300] if at >= 0 else "none"))

        # --- ?> in a query text becomes ? > (#1147)
        R.check(group, "end mark: the text of the report and of the plan", bool(mm) and
                o.count("<?a? >'") >= 2 and o.count("<?b? >>'") >= 2 and "<?b?>>';?>" not in o, "o=%s" % re.findall(r".{60}<\?a.{60}", o)[:6])
        execute("CREATE PROCEDURE dbo.[bv_end?>>] AS RETURN;", db)
        end = "&#x0A;Proc [Database Id = {dbid} Object Id = %s]" % scalar(
            "SELECT OBJECT_ID(N'dbo.[bv_end?>>]')")
        load("end_mark", [_bv_event(30, 20000, 1, 8261, 60, "{t1}", "select 60;", 55, "sleeping",
                                    "", "", end)])
        o = run_viewer("end_mark")
        R.check(group, "end mark: a procedure name", "<?query dbo.bv_end? >>?>" in o and "<?query dbo.bv_end?>" not in o,
                "rows=%s" % [c[:300] for _, _, c in details(o)])

        # --- logging does not reach back past the retention period
        ev = [
            _bv_event(5 * 24 * 60, 20000, 1, 8301, 60, "{t1}", "select 1;", 55, "sleeping", "", "", "select 0;"),
            _bv_event(24 * 60, 20000, 2, 8302, 61, "{t1}", "select 2;", 56, "sleeping", "", "", "select 0;"),
        ]
        load("old_events", ev)
        execute("SET NOCOUNT ON; DROP TABLE IF EXISTS " + log_table + ";", db)
        o = run_viewer("old_events", log_args + ", @log_retention_days = 3")
        R.check(group, "retention: no severe SQL error", not find_sql_errors(o), str(find_sql_errors(o)))
        xids = scalar("SELECT CONVERT(varchar(20), MIN(transaction_id)) + '-' + "
                      "CONVERT(varchar(20), COUNT_BIG(*)) FROM " + log_table)
        R.check(group, "retention 3 days: a report 5 days old is not logged", xids == "8302-2",
                "lowest transaction and rows=%s" % xids)

        # --- the procedure's database and tempdb have different collations
        install = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..",
                               "sp_HumanEventsBlockViewer.sql")
        r = subprocess.run(
            _sqlcmd_prefix() + ["-S", server, "-U", "sa", "-P", password, "-d", cdb, "-b", "-i", install],
            capture_output=True, timeout=300)
        R.check(group, "collation: procedure installed in a Turkish_CI_AS database", r.returncode == 0,
                r.stdout.decode("utf-8", errors="replace")[:300])
        load("chain", _bv_fixture_h1(), cdb)
        o = run_viewer("chain", procdb=cdb, tabledb=cdb)
        R.check(group, "collation: no collation conflict", "Msg 468" not in o and not find_sql_errors(o),
                str(find_sql_errors(o)))
        tops = findings(o, "Top Lead Blocker")
        R.check(group, "collation: the findings come back", len(tops) == 2,
                "rows=%s" % [l[:200] for l in tops])

        # --- a session's file read leaves out the files of like-named sessions
        create = "".join(
            "CREATE EVENT SESSION [" + s + "] ON SERVER ADD EVENT sqlserver.blocked_process_report "
            "ADD TARGET package0.event_file (SET filename = N'" + s + ".xel') "
            "WITH (MAX_DISPATCH_LATENCY = 1 SECONDS, STARTUP_STATE = OFF); " for s in sess_names)
        o = execute("SET NOCOUNT ON; " + create)
        R.check(group, "file pattern: event sessions created", not find_sql_errors(o), str(find_sql_errors(o)))

        def state(names, value):
            execute("SET NOCOUNT ON; " + "".join(
                "ALTER EVENT SESSION [" + s + "] ON SERVER STATE = " + value + "; " for s in names))

        def block(table):
            hold = _sqlcmd_popen(
                server, password,
                "SET NOCOUNT ON; BEGIN TRANSACTION; UPDATE dbo." + table + " SET id = id; "
                "WAITFOR DELAY '00:00:14'; ROLLBACK TRANSACTION;", db)
            holds.append(hold)
            # the second update only waits when the first one has its lock
            execute("SET NOCOUNT ON; DECLARE @i integer = 0; WHILE @i < 100 AND NOT EXISTS "
                    "(SELECT 1/0 FROM sys.dm_tran_locks AS l WHERE l.resource_type = N'OBJECT' "
                    "AND l.resource_database_id = DB_ID() AND l.request_mode IN (N'IX', N'X') "
                    "AND l.resource_associated_entity_id = OBJECT_ID(N'dbo." + table + "')) "
                    "BEGIN WAITFOR DELAY '00:00:00.100'; SET @i += 1; END; "
                    "UPDATE dbo." + table + " SET id = id;", db)
            hold.communicate(timeout=60)

        state(sess_names[1:], "START")
        block("t2")
        state(sess_names[1:], "STOP")
        state(sess_names[:1], "START")
        # the session has to be running for the procedure to find it, and the
        # event reaches the file a moment after the report. Once in CI no report
        # was found (cause not known), so block again when none comes.
        objs = []
        reports = "not counted"
        for _ in range(3):
            block("t1")
            for _ in range(4):
                time.sleep(3)
                o = execute("SET NOCOUNT ON; EXECUTE master.dbo.sp_HumanEventsBlockViewer "
                            "@session_name = N'" + sess + "', @target_type = N'event_file', "
                            "@database_name = N'" + db + "', @skip_execution_plans = 1;")
                objs = sorted(set(re.findall(r"dbo\.t[12]\b", "".join(c for _, _, c in details(o)))))
                if objs:
                    break
            if objs:
                break
            reports = scalar("SELECT COUNT_BIG(*) FROM sys.fn_xe_file_target_read_file("
                             "N'" + sess + "_0_1*.xel', NULL, NULL, NULL)")
        R.check(group, "file pattern: only the session's own blocking is read", objs == ["dbo.t1"],
                "objects=%s reports in the file=%s errors=%s" % (objs, reports, find_sql_errors(o)))
    finally:
        for p in holds:
            if p.poll() is None:
                p.kill()
        _sqlcmd(server, password, "SET NOCOUNT ON; " + drop_sessions + drop_db(db) + drop_db(cdb))
        out, _ = _sqlcmd(server, password,
                         "SET NOCOUNT ON; SELECT line = 'RESULT|left|' + CONVERT(varchar(11), "
                         "(SELECT COUNT_BIG(*) FROM sys.databases WHERE name IN (N'" + db + "', N'" + cdb + "')) + "
                         "(SELECT COUNT_BIG(*) FROM sys.server_event_sessions WHERE name LIKE N'bv[_]results[_]sess[_]%'));")
        mm = re.search(r"RESULT\|left\|(\d+)", out)
        R.check(group, "cleanup: scratch databases and test sessions dropped",
                mm is not None and mm.group(1) == "0",
                "residual objects = %s" % (mm.group(1) if mm else "?"))


def group_blockviewer_objects(server, password, R, caps):
    """sp_HumanEventsBlockViewer object names, plans and query text (#1117),
    from made-up reports in a table. The procedure is installed in the group's
    own database."""
    db = "sp_HumanEvents_test_bvo"
    group = "BlockViewerObjects"
    drop_db = ("IF DB_ID('" + db + "') IS NOT NULL BEGIN "
               "ALTER DATABASE [" + db + "] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; "
               "DROP DATABASE [" + db + "]; END; ")

    def execute(sql, database=db):
        o, e = _sqlcmd(server, password, sql, database=database, subprocess_timeout=120)
        return o + "\n" + e

    def run_viewer(table, extra=", @skip_execution_plans = 1"):
        return execute(
            "SET NOCOUNT ON; EXECUTE dbo.sp_HumanEventsBlockViewer @target_type = N'table', "
            "@target_database = N'" + db + "', @target_schema = N'dbo', "
            "@target_table = N'" + table + "', @target_column = N'x'" + extra + ";")

    def rows(o):
        """The blocked detail rows, keyed by the spid that waits."""
        found = {}
        for chunk in re.split(r"(?m)^(?=blocked_process_report |findings |available_plans )", o):
            mm = re.search(r"\sblocked\s.*?\)\s(\d+)\s0\s", chunk, re.S)
            if chunk.startswith("blocked_process_report ") and mm:
                found[int(mm.group(1))] = chunk
        return found

    def event(spid, resource, text="select 1;", object_id=0, gone=False, frames=""):
        ev = _bv_event(30, 20000, spid, 9000 + spid, spid, resource, text,
                       spid + 100, "sleeping", "", frames, "select 0;")
        ev = ev.replace('<value>0</value></data><data name="transaction_id">',
                        '<value>%s</value></data><data name="transaction_id">' % object_id)
        name = "gone_db" if gone else "{dbname}"
        ev = ev.replace('<data name="object_id">',
                        '<data name="database_name"><value>%s</value></data>'
                        '<data name="object_id">' % name)
        return ev.replace('currentdbname="{dbname}"', 'currentdbname="%s"' % name)

    def load(table, events, ids):
        """ids maps a token in the events to a T-SQL string expression."""
        sql = _bv_load_sql(table, events)
        for token, expression in ids.items():
            sql += ("\nUPDATE dbo." + table + " SET x = CONVERT(xml, REPLACE(CONVERT(nvarchar(max), x), "
                    "N'" + token + "', " + expression + "));")
        o = execute(sql)
        R.check(group, "setup: " + table + " loaded", not find_sql_errors(o), str(find_sql_errors(o)))

    def hobt(name):
        return ("(SELECT CONVERT(nvarchar(20), p.hobt_id) FROM sys.partitions AS p "
                "WHERE p.object_id = OBJECT_ID(N'" + name + "'))")

    out = execute("SET NOCOUNT ON; " + drop_db + "CREATE DATABASE [" + db + "];", "master")
    R.check(group, "setup: scratch database created", not find_sql_errors(out), out[:300])
    if find_sql_errors(out):
        return
    hold = None
    try:
        install = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..",
                               "sp_HumanEventsBlockViewer.sql")
        r = subprocess.run(
            _sqlcmd_prefix() + ["-S", server, "-U", "sa", "-P", password, "-d", db, "-b", "-i", install],
            capture_output=True, timeout=300)
        R.check(group, "setup: procedure installed", r.returncode == 0,
                r.stdout.decode("utf-8", errors="replace")[:300])
        execute("SET NOCOUNT ON; CREATE TABLE dbo.t1 (id integer NOT NULL PRIMARY KEY); "
                "CREATE TABLE dbo.t2 (id integer NOT NULL PRIMARY KEY); "
                "INSERT dbo.t1 (id) VALUES (1); INSERT dbo.t2 (id) VALUES (1);")
        dbid = "CONVERT(nvarchar(20), DB_ID())"
        ids = {"HOBT1": hobt("dbo.t1"), "DBID": dbid,
               "SYSID": "CONVERT(nvarchar(20), OBJECT_ID(N'sys.sysschobjs'))",
               "T1ID": "CONVERT(nvarchar(20), OBJECT_ID(N'dbo.t1'))"}
        proc = "&#x0A;Proc [Database Id = DBID Object Id = T1ID]"

        load("names", [
            event(61, "KEY: DBID:HOBT1 (aaaa)", gone=True),
            event(62, "{t1}", proc, object_id="T1ID", gone=True),
            event(63, "HOBT: DBID:HOBT1"),
            event(64, "ROWGROUP: DBID:HOBT1:0"),
            event(65, "KEY: DBID:1 (aaaa)", object_id="SYSID"),
            event(66, "KEY: DBID:HOBT1 (aaaa)"),
            event(67, "{t1}", "&#x0A;Proc [Database Id = DBID Object Id = 12345]"),
            event(68, "{t1}", proc),
            event(69, "HOBT: DBID:1", object_id="SYSID"),
        ], ids)
        o = run_viewer("names")
        got = rows(o)

        def has(spid, text):
            return text in got.get(spid, "")

        def show(spid):
            return got.get(spid, o)[:300]

        R.check(group, "another database's name: a KEY lock is not resolved by the id",
                has(61, "Unresolved: key lock, database: gone_db"), show(61))
        R.check(group, "another database's name: OBJECT lock and Proc text are not resolved",
                has(62, "Unresolved: object lock") and has(62, "Proc [Database Id = ")
                and not has(62, "dbo.t1"), show(62))
        R.check(group, "HOBT lock names the table", has(63, "dbo.t1"), show(63))
        R.check(group, "ROWGROUP lock names the table", has(64, "dbo.t1"), show(64))
        R.check(group, "KEY lock: a system table from the event object_id is not used",
                has(65, "Unresolved: key lock") and not has(65, "sys."), show(65))
        R.check(group, "HOBT lock: a system table from the event object_id is not used",
                has(69, "Unresolved: hobt lock") and not has(69, "sys."), show(69))
        R.check(group, "KEY lock of a live database still resolves", has(66, "dbo.t1"), show(66))
        R.check(group, "Proc that cannot be found leaves the input buffer text",
                has(67, "Object Id = 12345]"), show(67))
        R.check(group, "Proc that is found shows its name",
                len(re.findall(r"dbo\.t1", got.get(68, ""))) >= 2, show(68))

        # --- the blocker's batch start is 09:00, the victim's transaction start and batch end are 10:00
        R.check(group, "batch times are not shown as transaction times",
                "2026-12-01 09:00:00" not in o
                and all(c.count("2026-12-01 10:00:00") == 1 for c in got.values()), o[:400])

        # --- the owner of a page is read now: it counts only when the statement agrees
        if caps["v"] >= 15:
            execute("CREATE PROCEDURE dbo.p1 AS UPDATE /*bvo_page*/ dbo.t1 SET id = id WHERE id = 0;")
            execute("EXECUTE dbo.p1;")
            page = ("(SELECT TOP (1) CONCAT(DB_ID(), N':', a.allocated_page_file_id, N':', a.allocated_page_page_id) "
                    "FROM sys.dm_db_database_page_allocations(DB_ID(), OBJECT_ID(N'dbo.t1'), NULL, NULL, 'DETAILED') AS a "
                    "WHERE a.page_type = 1 AND a.is_allocated = 1)")
            module = ("(SELECT TOP (1) CONCAT(CONVERT(nvarchar(130), s.sql_handle, 1), "
                      "N'\" stmtstart=\"', s.statement_start_offset, N'\" stmtend=\"', s.statement_end_offset) "
                      "FROM sys.dm_exec_procedure_stats AS p JOIN sys.dm_exec_query_stats AS s "
                      "ON s.sql_handle = p.sql_handle WHERE p.database_id = DB_ID() "
                      "AND p.object_id = OBJECT_ID(N'dbo.p1'))")
            events = [event(71, "PAGE: T1PAGE ", "update dbo.t1 set id = 2;"),
                      event(72, "RID: T1PAGE:0", "update [dbo].[T1] set id = 2;"),
                      event(73, "PAGE: T1PAGE ", "update dbo.t2 set id = 2;"),
                      event(74, "RID: T1PAGE:0", "update dbo.t11 set id = 2;"),
                      event(75, "PAGE: T1PAGE ", "select /*call*/ 1;"),
                      event(76, "KEY: DBID:HOBT1 (aaaa)", "update dbo.t2 set id = 2;")]
            events[4] = events[4].replace(
                "<executionStack/><inputbuf>select /*call*/",
                '<executionStack><frame line="1" sqlhandle="MODULE"/></executionStack><inputbuf>select /*call*/')
            load("pages", events, dict(ids, T1PAGE=page, MODULE=module))
            unsure = "owner at the time of the run: dbo.t1, database: "
            got = rows(run_viewer("pages"))
            R.check(group, "page owner: confirmed by the input buffer or the cached statement",
                    all("dbo.t1" in got.get(n, "") and unsure not in got[n] for n in (71, 72, 75, 76)),
                    str({n: c[:150] for n, c in got.items()}))
            R.check(group, "page owner: marked when the statement has another table",
                    all(unsure in got.get(n, "") for n in (73, 74)),
                    str({n: c[:150] for n, c in got.items()}))
            got = rows(run_viewer("pages", ", @skip_execution_plans = 1, @object_name = N'dbo.t2'"))
            R.check(group, "page owner: @object_name keeps the unsure rows and no others",
                    sorted(got) == [73, 74], str(sorted(got)))

        # --- a name lookup that times out
        load("locked", [event(81, "{t1}"), event(82, "{t2}")], {})
        hold = subprocess.Popen(
            _sqlcmd_prefix() + ["-S", server, "-U", "sa", "-P", password, "-d", db, "-Q",
                                "BEGIN TRANSACTION; ALTER TABLE dbo.t2 ADD c integer NULL; "
                                "WAITFOR DELAY '00:00:40'; ROLLBACK TRANSACTION;"],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        time.sleep(3)
        o = run_viewer("locked", ", @skip_execution_plans = 1, @object_name = N'dbo.t1'")
        R.check(group, "time-out: the other table keeps its name",
                list(rows(o)) == [81], o[:400])
        R.check(group, "time-out: a warning says the filter can miss rows",
                "A name lookup timed out" in o, o[:400])
        hold.kill()
        hold.wait()
        hold = None
        execute("SET NOCOUNT ON; DECLARE @k nvarchar(max) = N''; SELECT @k += N'KILL ' + "
                "CONVERT(nvarchar(10), s.session_id) + N';' FROM sys.dm_exec_sessions AS s "
                "WHERE s.database_id = DB_ID() AND s.session_id <> @@SPID AND s.is_user_process = 1; "
                "EXECUTE (@k);")

        # --- plans: compiled from master, and one too deep for xml
        deep = ("SELECT /*bvo_deep*/ COUNT_BIG(*) FROM " + db + ".dbo.t1 AS a0 "
                + " ".join("JOIN %s.dbo.t1 AS a%d ON a%d.id = a0.id" % (db, i, i) for i in range(1, 90))
                + " OPTION (FORCE ORDER, LOOP JOIN, MAXDOP 1);")
        execute("SELECT /*bvo_caller*/ COUNT_BIG(*) FROM " + db + ".dbo.t1 AS c;", "master")
        execute(deep)
        for other in ("master", "msdb"):
            execute("SELECT /*bvo_shared*/ COUNT_BIG(*) FROM " + db + ".dbo.t1 AS c;", other)

        def handle(marker):
            return ("(SELECT TOP (1) CONCAT(CONVERT(nvarchar(130), s.sql_handle, 1), "
                    "N'\" stmtstart=\"', s.statement_start_offset, N'\" stmtend=\"', s.statement_end_offset) "
                    "FROM sys.dm_exec_query_stats AS s CROSS APPLY sys.dm_exec_sql_text(s.sql_handle) AS t "
                    "WHERE t.text LIKE N'SELECT /*' + N'" + marker + "*/%' "
                    "ORDER BY s.last_execution_time DESC)")

        def frame(token):
            return '<frame line="1" sqlhandle="%s"/>' % token

        load("plans", [event(91, "{t1}", frames=frame("CALLER")),
                       event(92, "{t2}", frames=frame("CALLER")),
                       event(93, "{t1}", frames=frame("DEEP")),
                       event(94, "{t1}", frames=frame("SHARED"))],
             {"CALLER": handle("bvo_caller"), "DEEP": handle("bvo_deep"),
              "SHARED": handle("bvo_shared")})
        o = run_viewer("plans", "")
        plans = [l for l in re.split(r"(?m)^(?=available_plans |findings )", o)
                 if l.startswith("available_plans ")]
        callers = [p for p in plans if "bvo_caller" in p]
        # a row with no plan has no statement text to search for
        deeps = [p for p in plans if "bvo_caller" not in p and "bvo_shared" not in p]
        R.check(group, "plans: a text cached in two other databases is not listed",
                not [p for p in plans if "bvo_shared" in p], str(find_sql_errors(o)))
        R.check(group, "plans: a caller compiled in another database is listed once",
                len(callers) == 1, "rows=%d %s" % (len(callers), str(find_sql_errors(o))))
        R.check(group, "plans: a plan too deep for xml keeps its row",
                len(deeps) == 1 and "NULL" in deeps[0], "rows=%d" % len(deeps))
        R.check(group, "plans: the warning says how to get the deep plan",
                "too deeply nested" in o, str(find_sql_errors(o)))
        R.check(group, "plans: no message about a schema change without one",
                "Some execution plans were left out" not in o, o[-400:])

        # --- a plan of a table that another session changes
        execute("CREATE TABLE dbo.t3 (id integer NOT NULL PRIMARY KEY); INSERT dbo.t3 (id) VALUES (1);")
        execute("SELECT /*bvo_free*/ COUNT_BIG(*) FROM dbo.t1 AS c;")
        execute("SELECT /*bvo_held*/ COUNT_BIG(*) FROM dbo.t3 AS c JOIN dbo.t3 AS d ON d.id = c.id WHERE c.id > 0;")
        load("held", [event(95, "{t1}", "select /*text_free*/ 1;", frames=frame("FREE")),
                      event(96, "{t1}", "select /*text_held*/ 1;", frames=frame("HELD"))],
             {"FREE": handle("bvo_free"), "HELD": handle("bvo_held")})
        o = run_viewer("held", "")
        R.check(group, "plans, no schema change: both are listed",
                "/*bvo_free*/" in o and "/*bvo_held*/" in o, o[-400:])
        hold = _sqlcmd_popen(server, password,
                             "BEGIN TRANSACTION; ALTER TABLE dbo.t3 ADD c integer NULL; "
                             "WAITFOR DELAY '00:00:20'; ROLLBACK TRANSACTION;", database=db)
        time.sleep(2)
        # SQL Server 2025 can read the plan without a wait, and then it is listed
        o = execute("SET NOCOUNT ON; SET LOCK_TIMEOUT 500; DECLARE @n bigint; SELECT @n = COUNT_BIG(p.query_plan) "
                    "FROM sys.dm_exec_query_stats AS s CROSS APPLY sys.dm_exec_sql_text(s.sql_handle) AS t "
                    "CROSS APPLY sys.dm_exec_text_query_plan(s.plan_handle, s.statement_start_offset, "
                    "s.statement_end_offset) AS p WHERE t.text LIKE N'SELECT /*' + N'bvo_held*/%';")
        waits = "Msg 1222" in o
        started = time.time()
        o = execute("SET NOCOUNT ON; SET LOCK_TIMEOUT 7000; EXECUTE dbo.sp_HumanEventsBlockViewer "
                    "@target_type = N'table', @target_database = N'" + db + "', @target_schema = N'dbo', "
                    "@target_table = N'held', @target_column = N'x'; "
                    "SELECT line = 'RESULT|timeout|' + CONVERT(varchar(11), @@LOCK_TIMEOUT);")
        took = time.time() - started
        held = hold.poll() is None
        R.check(group, "plans, schema change: the run does not wait for it",
                held and took < 12, "held=%s took=%.1f" % (held, took))
        R.check(group, "plans, schema change: the plan of the other table is listed",
                "/*bvo_free*/" in o and ("/*bvo_held*/" not in o) == waits and not find_sql_errors(o),
                "waits=%s %s" % (waits, o[-400:]))
        R.check(group, "plans, schema change: a message says one is left out, when one is",
                ("Some execution plans were left out (1)" in o) == waits, "waits=%s %s" % (waits, o[-400:]))
        R.check(group, "plans, schema change: the caller's lock time-out is back",
                "RESULT|timeout|7000" in o, o[-400:])
    finally:
        if hold is not None:
            hold.kill()
            hold.wait()
        execute("SET NOCOUNT ON; " + drop_db, "master")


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


def group_blockviewer_time_zone(server, password, R, caps):
    """Local dates of sp_HumanEventsBlockViewer before SQL Server 2022 (#1275).
    A report half an hour after the exact start of the window and one half an
    hour after the start with today's offset say which start was used."""
    db = "sp_HumanEvents_test_bvtz"
    group = "BlockViewerTimeZone"
    drop_db = ("IF DB_ID('" + db + "') IS NOT NULL BEGIN "
               "ALTER DATABASE [" + db + "] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; "
               "DROP DATABASE [" + db + "]; END; ")

    def execute(sql, database=db):
        o, e = _sqlcmd(server, password, sql, database=database, subprocess_timeout=120)
        return o + "\n" + e

    def shifted(text, minutes):
        moment = datetime.datetime.strptime(text, "%Y-%m-%d %H:%M:%S")
        return (moment + datetime.timedelta(minutes=minutes)).strftime("%Y-%m-%d %H:%M:%S")

    out = execute("SET NOCOUNT ON; " + drop_db + "CREATE DATABASE [" + db + "];", "master")
    pick = re.search(r"TZ!(.+?)!(.+?)!(.+?)!(.+?)!(.+?)!", execute(TZ_PICK_SQL, "master"))
    R.check(group, "setup: a database and a time zone", not find_sql_errors(out) and bool(pick), out[:300])
    if find_sql_errors(out) or not pick:
        return
    zone, local, exact, today, wrong = pick.groups()
    try:
        execute("SET NOCOUNT ON; CREATE TABLE dbo.t1 (id integer NOT NULL); "
                "CREATE TABLE dbo.t2 (id integer NOT NULL);")
        events = []
        for wait, start, xid in ((7000, exact, 9001), (67000, today, 9002)):
            ev = _bv_event(0, wait, xid, xid, 60 + xid % 10, "{t1}", "select 1;", 55, "sleeping",
                           "", "", "select 0;")
            events.append(re.sub(r'timestamp="[^"]+"',
                                 'timestamp="%s.000Z"' % shifted(start, 30).replace(" ", "T"), ev))
        execute(_bv_load_sql("reports", events))
        path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "sp_HumanEventsBlockViewer.sql")
        with open(path, encoding="utf-8-sig") as f:
            source = f.read()

        def run(name, extra):
            return execute("SET NOCOUNT ON; SET XACT_ABORT ON; BEGIN TRANSACTION; EXECUTE dbo." + name +
                           " @target_type = N'table', @target_database = N'" + db + "', @target_schema = N'dbo', "
                           "@target_table = N'reports', @target_column = N'x', @skip_execution_plans = 1" + extra +
                           "; SELECT 'XS!' + CONVERT(varchar(2), XACT_STATE()) + '!'; ROLLBACK;")

        window = ", @start_date = '%s', @end_date = '%s'" % (local, shifted(local, 60))
        for name, registry, wait, said in (("tz_known", zone, "7000", 0), ("tz_wrong", wrong, "67000", 1),
                                           ("tz_none", None, "67000", 1), ("tz_off", zone, "67000", 0)):
            fd, copy = tempfile.mkstemp(suffix=".sql")
            os.close(fd)
            try:
                with open(copy, "w", encoding="utf-8-sig") as f:
                    f.write(tz_patch(source, registry, name == "tz_off").replace("dbo.sp_HumanEventsBlockViewer", "dbo." + name))
                r = subprocess.run(
                    _sqlcmd_prefix() + ["-S", server, "-U", "sa", "-P", password, "-d", db, "-b", "-i", copy],
                    capture_output=True, timeout=300)
            finally:
                os.remove(copy)
            R.check(group, name + ": the copy is installed", r.returncode == 0,
                    r.stdout.decode("utf-8", errors="replace")[:300])
            o = run(name, window)
            found = set(re.findall(r"\s(7000|67000)\s", o))
            R.check(group, name + ": the window starts at the right time", found == {wait},
                    "waits=%s errors=%s" % (found, find_sql_errors(o)))
            R.check(group, name + ": %d messages about the time zone" % said, o.count(TZ_MESSAGE) == said, o[:400])
            R.check(group, name + ": the caller's transaction is not doomed", "XS!1!" in o, o[-300:])
        o = run("tz_none", "")
        R.check(group, "no message without dates", TZ_MESSAGE not in o and "XS!" in o, o[:400])
    finally:
        execute("SET NOCOUNT ON; " + drop_db, "master")


def group_blockviewer_dst(server, password, R, caps):
    """sp_HumanEventsBlockViewer in the repeated autumn hour (#1057). The
    installed copy is made to use US Eastern time, so the local times repeat
    on any server, whatever its own time zone or version."""
    db = "sp_HumanEvents_test_bvz"
    group = "BlockViewerDst"
    zone = "N'Eastern Standard Time'"
    drop_db = ("IF DB_ID('" + db + "') IS NOT NULL BEGIN "
               "ALTER DATABASE [" + db + "] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; "
               "DROP DATABASE [" + db + "]; END; ")

    def execute(sql, database=db):
        o, e = _sqlcmd(server, password, sql, database=database, subprocess_timeout=120)
        return o + "\n" + e

    def run_viewer(table, extra=""):
        return execute(
            "SET NOCOUNT ON; EXECUTE " + db + ".dbo.sp_HumanEventsBlockViewer "
            "@target_type = N'table', @target_database = N'" + db + "', "
            "@target_schema = N'dbo', @target_table = N'" + table + "', @target_column = N'x', "
            "@start_date = '20261101', @end_date = '20261102', @skip_execution_plans = 1" + extra + ";")

    def event(utc, wait_ms, xid):
        ev = _bv_event(0, wait_ms, xid, xid, 60 + xid % 10, "{t1}", "select 1;", 55, "sleeping",
                       "", "", "select 0;")
        return re.sub(r'timestamp="[^"]+"', 'timestamp="2026-11-01T%s.000Z"' % utc, ev)

    def load(table, events):
        execute(_bv_load_sql(table, events))

    def waits(o):
        """Wait times of the blocked detail rows, in output order."""
        found = []
        for chunk in re.split(r"(?m)^(?=blocked_process_report |findings )", o):
            if chunk.startswith("blocked_process_report ") and "is blocked by" in chunk:
                found += [int(w) for w in re.findall(r"\s(7000|67000|3607000)\s", chunk)[:1]]
        return found

    log_table = "dbo.HumanEventsBlockViewer_BlockedProcessReport"
    log_args = (", @log_to_table = 1, @log_database_name = N'" + db + "', "
                "@log_schema_name = N'dbo', @log_retention_days = 0")

    def logged():
        o = execute("SET NOCOUNT ON; SELECT line = 'RESULT|v|' + CONCAT(COUNT_BIG(*), '/', "
                    "MAX(l.wait_time_ms), '/', CONVERT(varchar(19), MAX(l.event_time_utc), 126)) "
                    "FROM " + log_table + " AS l;")
        mm = re.search(r"RESULT\|v\|(\S+)", o)
        return mm.group(1) if mm else "?"

    out = execute("SET NOCOUNT ON; " + drop_db + "CREATE DATABASE [" + db + "];", "master")
    R.check(group, "setup: scratch database created", not find_sql_errors(out), out[:300])
    if find_sql_errors(out):
        return
    install = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..",
                           "sp_HumanEventsBlockViewer.sql")
    fd, patched = tempfile.mkstemp(suffix=".sql")
    os.close(fd)
    try:
        with open(install, encoding="utf-8-sig") as f:
            text = f.read()
        text, n1 = re.subn(r"@server_time_zone sysname = NULL,",
                           "@server_time_zone sysname = " + zone + ",", text)
        text, n2 = re.subn(r"CURRENT_TIMEZONE_ID\(\);", zone.replace("'", "''") + ";", text)
        # before 2022 the name comes from the registry, which must not replace it
        n3 = text.count("N''TimeZoneKeyName''")
        text = text.replace("N''TimeZoneKeyName''", "N''NoSuchValue''")
        R.check(group, "setup: the time zone can be fixed in the installed copy",
                (n1, n2, n3) == (1, 1, 1), "replaced %d, %d and %d" % (n1, n2, n3))
        with open(patched, "w", encoding="utf-8-sig") as f:
            f.write(text)
        r = subprocess.run(
            _sqlcmd_prefix() + ["-S", server, "-U", "sa", "-P", password, "-d", db, "-b", "-i", patched],
            capture_output=True, timeout=300)
        R.check(group, "setup: procedure installed", r.returncode == 0,
                r.stdout.decode("utf-8", errors="replace")[:300])
        execute("SET NOCOUNT ON; CREATE TABLE dbo.t1 (id integer NOT NULL); "
                "CREATE TABLE dbo.t2 (id integer NOT NULL);")

        # one wait reported twice: the older report is first in each table, and
        # the waittime of the newer one says that both began at the same time
        cases = (
            ("an hour repeated", "05:59:30", "06:00:30", 67000),
            ("same local time", "05:30:00", "06:30:00", 3607000),
        )
        for label, early, late, wait in cases:
            load("first_only", [event(early, 7000, 9001)])
            load("both", [event(early, 7000, 9001), event(late, wait, 9001)])
            o = run_viewer("both")
            R.check(group, label + ": details show the newest report", waits(o) == [wait],
                    "waits=%s errors=%s" % (waits(o), find_sql_errors(o)))
            R.check(group, label + ": both reports are counted", "(2 total events" in o,
                    "no '(2 total events' in the header")

            execute("SET NOCOUNT ON; DROP TABLE IF EXISTS " + log_table + ";")
            run_viewer("first_only", log_args)
            n1 = logged()
            run_viewer("both", log_args)
            n2 = logged()
            run_viewer("both", log_args)
            n3 = logged()
            want = "4/%d/2026-11-01T%s" % (wait, late)
            R.check(group, label + ": logging takes the first report",
                    n1 == "2/7000/2026-11-01T%s" % early, "rows/wait/utc=%s" % n1)
            R.check(group, label + ": logging adds the newer report", n2 == want, "rows/wait/utc=%s" % n2)
            R.check(group, label + ": a third run adds no rows", n3 == want, "rows/wait/utc=%s" % n3)

            # rows from a version without event_time_utc have it NULL
            execute("SET NOCOUNT ON; DROP TABLE IF EXISTS " + log_table + ";")
            run_viewer("first_only", log_args)
            execute("SET NOCOUNT ON; UPDATE " + log_table + " SET event_time_utc = NULL;")
            run_viewer("both", log_args)
            run_viewer("both", log_args)
            n4 = logged()
            R.check(group, label + ": old log rows keep working", n4 == want, "rows/wait/utc=%s" % n4)

        # two transactions come out in the order they happened
        load("two", [event("05:59:30", 7000, 9001), event("06:00:30", 67000, 9002)])
        o = run_viewer("two")
        R.check(group, "details are in time order across the repeated hour", waits(o) == [7000, 67000],
                "waits=%s" % waits(o))
        R.check(group, "header: first and last report, as local time",
                re.search(r"from 2026-11-01T01:59:30(\.0+)? to 2026-11-01T01:00:30", o) is not None,
                "header=%s" % re.findall(r"blocking events from .{0,70}", o))
    finally:
        os.remove(patched)
        execute("SET NOCOUNT ON; " + drop_db, "master")


def _bv_sh_process(spid, waitresource, dbname, text):
    """One <process> of a system_health blocked-process-report."""
    return ('<process spid="%d" ecid="0" waitresource="%s" waittime="60000" status="suspended" '
            'currentdbname="%s" trancount="1"><executionStack/><inputbuf>%s</inputbuf></process>'
            % (spid, waitresource, dbname, text))


def _bv_sh_event(minutes_ago, reports):
    """A system_health sp_server_diagnostics_component_result event. reports is
    a list of (victim spid, its wait resource, its database, blocker spid or
    None for an empty blocking-process, the blocker's database, marker)."""
    ts = time.strftime("%Y-%m-%dT%H:%M:%S.000Z",
                       time.gmtime(time.time() - minutes_ago * 60))
    body = ""
    for vspid, vres, vdb, bspid, bdb, mark in reports:
        blocker = ("<process/>" if bspid is None
                   else _bv_sh_process(bspid, "", bdb, "select /*blocker_%s*/ 1;" % mark))
        body += ('<blocked-process-report monitorLoop="1"><blocked-process>%s</blocked-process>'
                 '<blocking-process>%s</blocking-process></blocked-process-report>'
                 % (_bv_sh_process(vspid, vres, vdb, "select /*victim_%s*/ 1;" % mark), blocker))
    return ('<event name="sp_server_diagnostics_component_result" package="sqlserver" timestamp="%s">'
            '<data name="data"><value><queryProcessing><blockingTasks>%s</blockingTasks>'
            '</queryProcessing></value></data></event>' % (ts, body))


def group_blockviewer_sources(server, password, R, caps):
    """sp_HumanEventsBlockViewer sources and parameters (#1118). The installed
    copy reads its ring buffer XML from dbo.bv_ring and does not ask for a
    blocked process threshold. A second copy reads blob files from a stand-in
    function that matches by prefix, because there is no blob storage here. The event file part needs real reports, so it
    sets the threshold for a moment on a server that has none."""
    db = "sp_HumanEvents_test_bvs"
    group = "BlockViewerSources"
    ring_only = db + "_ring"
    counter_only = db + "_counter"
    file_session = db + "_file"
    # Any name like system%health takes the system_health path.
    health_ring = "system_bvs_ring_health"
    health_both = "system_bvs_both_health"
    threshold = "blocked process threshold (s)"
    old_advanced = None
    holder = None
    login = db + "_login"
    login_password = "Bv1!" + uuid.uuid4().hex
    cleanup = "".join(
        "IF EXISTS (SELECT 1/0 FROM sys.server_event_sessions WHERE name = N'" + s + "') "
        "DROP EVENT SESSION [" + s + "] ON SERVER; " for s in (health_ring, health_both)) + (
        "IF EXISTS (SELECT 1/0 FROM sys.server_event_sessions WHERE name = N'" + ring_only + "') "
        "DROP EVENT SESSION [" + ring_only + "] ON SERVER; "
        "IF EXISTS (SELECT 1/0 FROM sys.server_event_sessions WHERE name = N'" + counter_only + "') "
        "DROP EVENT SESSION [" + counter_only + "] ON SERVER; "
        "IF EXISTS (SELECT 1/0 FROM sys.server_event_sessions WHERE name = N'" + file_session + "') "
        "DROP EVENT SESSION [" + file_session + "] ON SERVER; "
        "IF DB_ID('" + db + "') IS NOT NULL BEGIN "
        "ALTER DATABASE [" + db + "] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; "
        "DROP DATABASE [" + db + "]; END; "
        "IF SUSER_ID(N'" + login + "') IS NOT NULL DROP LOGIN [" + login + "];")

    def execute(sql, database=db):
        o, e = _sqlcmd(server, password, sql, database=database, subprocess_timeout=120)
        return o + "\n" + e

    def viewer(args, before=""):
        return execute("SET NOCOUNT ON; SET QUOTED_IDENTIFIER ON; " + before +
                       "EXECUTE dbo.sp_HumanEventsBlockViewer " + args + ";")

    table_args = ("@target_type = N'table', @target_database = N'" + db + "', @target_schema = N'dbo', "
                  "@target_table = N'bv_two', @target_column = N'x', @skip_execution_plans = 1")

    out = execute("SET NOCOUNT ON; " + cleanup + " CREATE DATABASE [" + db + "];", "master")
    R.check(group, "setup: scratch database created", not find_sql_errors(out), out[:300])
    if find_sql_errors(out):
        return
    install = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..",
                           "sp_HumanEventsBlockViewer.sql")
    fd, patched = tempfile.mkstemp(suffix=".sql")
    os.close(fd)
    try:
        with open(install, encoding="utf-8-sig") as f:
            text = f.read()
        text, n1 = re.subn(r"@ring_buffer_data = t\.target_data",
                           "@ring_buffer_data = (SELECT TOP (1) r.x FROM dbo.bv_ring AS r)", text)
        text, n2 = re.subn(r"AND   CONVERT\(integer, c\.value_in_use\) = 0", "AND   1 = 0", text)
        R.check(group, "setup: the installed copy can be given ring buffer XML", n1 == 2 and n2 == 1,
                "replaced %d and %d" % (n1, n2))
        with open(patched, "w", encoding="utf-8-sig") as f:
            f.write(text)
        r = subprocess.run(
            _sqlcmd_prefix() + ["-S", server, "-U", "sa", "-P", password, "-d", db, "-b", "-i", patched],
            capture_output=True, timeout=300)
        R.check(group, "setup: procedure installed", r.returncode == 0,
                r.stdout.decode("utf-8", errors="replace")[:300])
        execute("SET NOCOUNT ON; CREATE TABLE dbo.t1 (id integer NOT NULL); "
                "CREATE TABLE dbo.t2 (id integer NOT NULL); CREATE TABLE dbo.bv_ring (x nvarchar(max) NOT NULL);")
        execute(_bv_load_sql("bv_two", [
            _bv_event(30, 7000, 1, 9001, 61, "{t1}", "select 1;", 55, "sleeping", "", "", "select 0;"),
            _bv_event(20, 8000, 2, 9002, 62, "{t2}", "select 2;", 56, "sleeping", "", "", "select 0;")]))
        execute(_bv_load_sql("bv_old", [
            _bv_event(60 * 24 * 30, 7000, 1, 9101, 61, "{t1}", "select 1;", 55, "sleeping", "", "",
                      "select 0;")]))

        # --- SET ROWCOUNT in the caller's session
        o = viewer(table_args, "SET ROWCOUNT 1; ")
        R.check(group, "SET ROWCOUNT 1: both reports are still read", "(2 total events" in o, o[-400:])
        o = viewer(table_args + "; SELECT 'BV_TRAN:' + CONVERT(varchar(10), @@TRANCOUNT) + ':' + "
                   "CONVERT(varchar(10), @@OPTIONS & 2); IF @@TRANCOUNT > 0 ROLLBACK",
                   "SET IMPLICIT_TRANSACTIONS ON; ")
        R.check(group, "IMPLICIT_TRANSACTIONS ON leaves no transaction open, and it comes back",
                "(2 total events" in o and "BV_TRAN:0:2" in o, o[-400:])

        # --- dates
        old_end = time.strftime("%Y-%m-%dT%H:%M:%S",
                                time.localtime(time.time() - 29 * 86400))
        o = viewer(table_args.replace("bv_two", "bv_old") + ", @end_date = '" + old_end + "'")
        R.check(group, "@end_date alone: the 7 days before it are read", "(1 total events" in o, o[-400:])
        o = viewer(table_args + ", @start_date = '20260102', @end_date = '20260101'")
        R.check(group, "reversed dates are refused", "@start_date must be before @end_date" in o, o[-400:])

        # --- @object_name
        o = viewer(table_args + ", @object_name = N'[dbo].[t1]'")
        R.check(group, "@object_name in brackets matches", "(1 total events" in o, o[-400:])
        o = viewer(table_args + ", @object_name = N't1'")
        R.check(group, "@object_name without a schema warns", "needs a schema" in o, o[-400:])
        o = viewer(table_args + ", @object_name = N'Unresolved: key lock, database: x'")
        R.check(group, "@object_name with an Unresolved value does not warn", "needs a schema" not in o
                and not find_sql_errors(o), o[-400:])

        # --- @timestamp_column
        execute("SET NOCOUNT ON; SELECT b.x, d = CONVERT(date, SYSUTCDATETIME()), "
                "d2 = SYSUTCDATETIME() INTO dbo.bv_stamped FROM dbo.bv_two AS b;")
        stamped = table_args.replace("bv_two", "bv_stamped")
        o = viewer(stamped + ", @timestamp_column = N'd'")
        R.check(group, "a date @timestamp_column is refused", "must be of datetime" in o, o[-400:])
        o = viewer(stamped + ", @timestamp_column = N'd2'")
        R.check(group, "a datetime2 @timestamp_column is accepted", "(2 total events" in o, o[-400:])

        # --- logging with the limit reached
        log_args = (table_args + ", @log_to_table = 1, @log_database_name = N'" + db + "', "
                    "@log_schema_name = N'dbo', @log_retention_days = 0, @max_blocking_events = ")
        o = viewer(log_args + "1")
        R.check(group, "logging: a reached limit warns", "older reports may have been skipped" in o, o[-400:])
        execute("SET NOCOUNT ON; DROP TABLE IF EXISTS dbo.HumanEventsBlockViewer_BlockedProcessReport;")
        o = viewer(log_args + "100")
        R.check(group, "logging: no warning under the limit",
                "older reports may have been skipped" not in o and not find_sql_errors(o), o[-400:])

        # --- targets
        o = execute(
            "SET NOCOUNT ON; CREATE EVENT SESSION [" + ring_only + "] ON SERVER "
            "ADD EVENT sqlserver.blocked_process_report ADD TARGET package0.ring_buffer; "
            "ALTER EVENT SESSION [" + ring_only + "] ON SERVER STATE = START; "
            "CREATE EVENT SESSION [" + counter_only + "] ON SERVER "
            "ADD EVENT sqlserver.blocked_process_report ADD TARGET package0.event_counter; "
            "ALTER EVENT SESSION [" + counter_only + "] ON SERVER STATE = START;")
        R.check(group, "setup: event sessions started", not find_sql_errors(o), o[:300])
        o = viewer("@session_name = N'" + ring_only + "', @target_type = N'event_file'")
        R.check(group, "a target the session does not have is an error",
                "has no event_file target" in o, o[-400:])
        o = viewer("@session_name = N'" + counter_only + "'")
        R.check(group, "a session with no readable target is an error",
                "has no ring_buffer or event_file target" in o, o[-400:])

        # --- a truncated ring buffer
        event = _bv_event(10, 7000, 1, 9001, 61, "OBJECT: 1:1:0 ", "select 1;", 55, "sleeping",
                          "", "", "select 0;").replace("{dbid}", "1").replace("{dbname}", "master")

        other = _bv_event(8, 8000, 2, 9002, 62, "OBJECT: 1:2:0 ", "select 2;", 56, "sleeping",
                          "", "", "select 0;").replace("{dbid}", "1").replace("{dbname}", "master")

        def ring(events, truncated, counts=""):
            execute("SET NOCOUNT ON; DELETE dbo.bv_ring; INSERT dbo.bv_ring (x) SELECT N'" +
                    _esc('<RingBufferTarget truncated="%d"%s>%s</RingBufferTarget>'
                         % (truncated, counts, "".join(events))) + "';")

        ring_args = "@session_name = N'" + ring_only + "', @skip_execution_plans = 1"
        ring([event], 1)
        o = viewer(ring_args)
        R.check(group, "truncated ring buffer: a warning is raised", "was truncated" in o, o[-400:])
        R.check(group, "truncated ring buffer: the header finding says so",
                "The ring buffer XML was truncated" in o, o[-600:])
        ring([event], 0)
        o = viewer(ring_args)
        R.check(group, "complete ring buffer: no truncation warning",
                "(1 total events" in o and "truncated" not in o, o[-400:])

        # --- a full ring buffer: totalEventsProcessed counts the events that it removed
        def counts(total, held, dropped=0):
            return ' totalEventsProcessed="%d" eventCount="%d" droppedCount="%d"' % (total, held, dropped)

        def at(minutes_ago):
            return "'" + time.strftime("%Y-%m-%dT%H:%M:%S", time.localtime(time.time() - minutes_ago * 60)) + "'"

        for name, ring_counts, start, warned in (
                ("removed events in the window", counts(50, 1), "NULL", True),
                ("a window that starts after the oldest event", counts(50, 1), at(5), False),
                ("nothing removed", counts(1, 1), "NULL", False),
                ("dropped events", counts(5, 1, 4), "NULL", True)):
            ring([event], 0, ring_counts)
            o = viewer(ring_args + ", @start_date = " + start)
            said = len(re.findall(r"Warning: the ring buffer of session", o))
            finding = len(re.findall(r"total events\)\. The ring buffer ", o))
            R.check(group, "full ring buffer: %s: %s" % (name, "said once in a message and a finding"
                                                         if warned else "no warning"),
                    (said, finding) == ((1, 1) if warned else (0, 0)) and not find_sql_errors(o),
                    "messages=%d findings=%d %s" % (said, finding, o[-300:]))

        # --- a logging run: only events that were not logged yet are missing
        ring_log = (ring_args + ", @log_to_table = 1, @log_database_name = N'" + db + "', @log_schema_name = N'dbo'"
                    ", @log_table_name_prefix = N'bv_ring_log', @log_retention_days = 0")
        ring([event], 0, counts(1, 1))
        o = viewer(ring_log)
        ring([event], 0, counts(50, 1))
        o2 = viewer(ring_log)
        R.check(group, "full ring buffer: no warning when the removed events were logged",
                "removed" not in o + o2 and not find_sql_errors(o + o2), (o + o2)[-400:])
        ring([event.replace(re.search(r'timestamp="([^"]+)"', event).group(1),
                            time.strftime("%Y-%m-%dT%H:%M:%S.000Z", time.gmtime(time.time() - 120)))], 0,
             counts(90, 1))
        o = viewer(ring_log)
        R.check(group, "full ring buffer: a logging run warns about a gap",
                "removed 89 older events" in o and not find_sql_errors(o), o[-400:])

        # --- one event that can't be converted
        deep = ('<event name="query_post_execution_showplan" package="sqlserver" timestamp="2026-01-01T00:00:00.000Z">'
                + "<b>" * 140 + "</b>" * 140 + "</event>")
        for name, events in (("first", [deep, event, other]), ("in the middle", [event, deep, other]),
                             ("last", [event, other, deep])):
            ring(events, 0, counts(3, 3))
            o = viewer(ring_args)
            R.check(group, "an event that can't be converted, %s: the others are read" % name,
                    "(2 total events" in o and "Warning: 1 events of" in o and not find_sql_errors(o), o[-400:])
        deep_report = deep.replace("query_post_execution_showplan", "blocked_process_report")
        ring([event, deep_report], 1, counts(2, 2))
        o = viewer(ring_args)
        R.check(group, "a report that can't be converted is counted, and a truncated buffer still says so",
                "1 blocked process reports could not be converted" in o and "was truncated" in o
                and "(1 total events" in o, o[-600:])
        ring([event, other], 0, counts(2, 2))
        o = viewer(ring_args)
        R.check(group, "all events can be converted: no warning",
                "(2 total events" in o and "Warning" not in o, o[-400:])

        # --- a login that cannot see the session
        execute("SET NOCOUNT ON; CREATE LOGIN [" + login + "] WITH PASSWORD = N'" + login_password +
                "', CHECK_POLICY = OFF; CREATE USER [" + login + "] FOR LOGIN [" + login + "]; "
                "GRANT EXECUTE ON dbo.sp_HumanEventsBlockViewer TO [" + login + "];")
        o = viewer(ring_args, "EXECUTE AS LOGIN = N'" + login + "'; ")
        R.check(group, "no permission: the missing permission is named",
                re.search(r"You do not have the VIEW SERVER (PERFORMANCE )?STATE permission", o) is not None
                and "does not exist" not in o, o[-400:])

        # --- system_health
        def rows(output):
            found = []
            for line in output.splitlines():
                m = re.match(r"\S+ \S+ (\S+) (blocked|blocking) (\d+) ", line)
                if m:
                    found.append((m.group(2), int(m.group(3))))
            return sorted(found)

        sh_args = "@session_name = N'system_health', @target_type = N'ring_buffer', @skip_execution_plans = 1"
        ring([_bv_sh_event(30, [
            (61, "KEY: 5:1:1 (a)", "dba", 55, "dba", "other"),
            (62, "KEY: 5:1:1 (a)", "dba", None, "", "lock"),
            (63, "", "dba", None, "", "idle"),
            (64, "", "dba", 64, "dba", "self")])], 0)
        o = viewer(sh_args)
        R.check(group, "system_health: only real blocking is listed",
                rows(o) == [("blocked", 61), ("blocked", 62), ("blocking", 55)], "rows=%s" % rows(o))
        R.check(group, "system_health: the left out reports are counted",
                "2 system_health reports were left out" in o, o[-600:])

        ring([_bv_sh_event(30, [(61, "KEY: 5:1:1 (a)", "dba", 55, "dba", "end?&gt; ?&gt;&gt;")])], 0)
        o = viewer(sh_args)
        R.check(group, "system_health: ?> in a query text becomes ? >",
                "victim_end? > ? >>" in o and "blocker_end? > ? >>" in o and "_end?>" not in o, o[-600:])

        # --- system_health: no transaction times, and plans of the report's database only
        execute("CREATE TABLE dbo.sh1 (id integer NOT NULL);")
        execute("CREATE PROCEDURE dbo.shp AS SELECT /*bvs_module*/ n = COUNT_BIG(*) FROM dbo.sh1 AS s;")
        execute("EXECUTE " + db + ".dbo.shp;", "msdb")
        twin = "SELECT /*bvs_twin*/ COUNT_BIG(*) FROM " + db + ".dbo.sh1 AS s;"
        for where in (db, "tempdb"):
            execute(twin, where)
        frames = {}
        for marker in ("bvs_twin", "bvs_module"):
            m = re.search(r"H\|(\w+)\|(\d+)\|(-?\d+)\|", execute(
                "SET NOCOUNT ON; SELECT TOP (1) CONCAT('H|', CONVERT(varchar(130), s.sql_handle, 1), '|', "
                "s.statement_start_offset, '|', s.statement_end_offset, '|') FROM sys.dm_exec_query_stats AS s "
                "CROSS APPLY sys.dm_exec_sql_text(s.sql_handle) AS t WHERE t.text LIKE N'%/*' + N'" + marker + "*/%' "
                "AND t.text NOT LIKE N'%dm_exec_query_stats%' ORDER BY s.last_execution_time DESC;"))
            frames[marker] = m and '<frame line="1" stmtstart="%s" stmtend="%s" sqlhandle="%s"/>' % (m[2], m[3], m[1])
        R.check(group, "system_health plans: setup", all(frames.values()), str(frames))

        def sh_plans(database, marker):
            # other work on the server can empty the plan cache: the handles stay the same
            execute("EXECUTE " + db + ".dbo.shp;", "msdb")
            for where in (db, "tempdb"):
                execute(twin, where)
            ev = _bv_sh_event(30, [(61, "KEY: 5:1:1 (a)", database, 55, database, "plan")])
            ev = ev.replace("<executionStack/>", "<executionStack>%s</executionStack>" % frames[marker], 1)
            ring([ev.replace('trancount="1"', 'trancount="1" lastbatchstarted="2026-12-01T09:09:09.000" '
                             'lastbatchcompleted="2026-12-01T08:08:08.000"')], 0)
            o = viewer("@session_name = N'system_health', @target_type = N'ring_buffer'")
            return o, len(re.findall(r"(?m)^available_plans ", o))

        for database, marker, expected in ((db, "bvs_twin", 1), ("tempdb", "bvs_twin", 1), ("model", "bvs_twin", 0),
                                           ("model", "bvs_module", 1)):
            o, n = sh_plans(database, marker)
            R.check(group, "system_health plans: %s in a report of %s" % (marker, "its database" if database == db else database),
                    n == expected and not find_sql_errors(o), "plans=%d %s" % (n, o[-400:]))
        o = viewer(sh_args)
        R.check(group, "system_health: batch times are not shown as transaction times",
                rows(o) == [("blocked", 61), ("blocking", 55)]
                and "2026-12-01 09:09" not in o and "2026-12-01 08:08" not in o, o[:600])

        ring([_bv_sh_event(30, [(61, "KEY: 5:1:1 (a)", "dba", 55, "dba", "old")]),
              _bv_sh_event(20, []), _bv_sh_event(10, [])], 0)
        o = viewer(sh_args + ", @max_blocking_events = 1")
        R.check(group, "system_health ring buffer: events without blocking do not use up the limit",
                rows(o) == [("blocked", 61), ("blocking", 55)], "rows=%s" % rows(o))

        ring([_bv_sh_event(30, [
            (61, "KEY: 5:1:1 (a)", "dba", 55, "dbb", "cross"),
            (62, "KEY: 5:1:1 (a)", "dbc", 56, "dbc", "elsewhere")])], 0)
        for name in ("dba", "dbb"):
            o = viewer(sh_args + ", @database_name = N'" + name + "'")
            R.check(group, "system_health: @database_name = " + name + " keeps both sides of the pair",
                    rows(o) == [("blocked", 61), ("blocking", 55)], "rows=%s" % rows(o))

        # --- system_health without @target_type: the event file if there is one, else the ring buffer
        o = execute("SET NOCOUNT ON; " + "".join(
            "CREATE EVENT SESSION [" + s + "] ON SERVER ADD EVENT sqlserver.blocked_process_report "
            "ADD TARGET package0.ring_buffer" + files + "; "
            "ALTER EVENT SESSION [" + s + "] ON SERVER STATE = START; "
            for s, files in ((health_ring, ""), (health_both, ", ADD TARGET package0.event_file "
                                                 "(SET filename = N'" + db + "_health.xel')"))))
        R.check(group, "system_health targets: sessions started", not find_sql_errors(o), o[:300])
        ring([_bv_sh_event(30, [(61, "KEY: 5:1:1 (a)", "dba", 55, "dba", "auto")])], 0)
        o = viewer("@session_name = N'" + health_ring + "', @skip_execution_plans = 1")
        R.check(group, "system_health with only a ring buffer: it is read",
                rows(o) == [("blocked", 61), ("blocking", 55)] and not find_sql_errors(o), o[-400:])
        o = viewer("@session_name = N'" + health_both + "', @skip_execution_plans = 1, @debug = 1")
        R.check(group, "system_health with both targets: the event file is read",
                "target type: event_file" in o and "target type: ring_buffer" not in o, o[-400:])

        # --- event files: other events in the same files, and both edges of the window
        if not get_config(server, password, threshold):
            old_advanced = get_config(server, password, "show advanced options")
            set_config(server, password, "show advanced options", 1)
            set_config(server, password, threshold, 5)
        o = execute(
            "SET NOCOUNT ON; INSERT dbo.t1 (id) VALUES (1); "
            "CREATE EVENT SESSION [" + file_session + "] ON SERVER "
            "ADD EVENT sqlserver.blocked_process_report, ADD EVENT sqlserver.user_event "
            "ADD TARGET package0.event_file (SET filename = N'" + file_session + ".xel') "
            "WITH (MAX_DISPATCH_LATENCY = 1 SECONDS); "
            "ALTER EVENT SESSION [" + file_session + "] ON SERVER STATE = START; "
            "DECLARE @i integer = 0; WHILE @i < 50 BEGIN "
            "EXECUTE sys.sp_trace_generateevent 82, N'bv_noise', 0x01; SET @i += 1; END;")
        R.check(group, "event file: session started", not find_sql_errors(o), o[:300])
        # The files of an earlier run can still be there: only this run is read.
        # The time comes from the XML, so that it does not depend on timestamp_utc.
        since = time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime(time.time() - 3600))
        file_events = (
            "(SELECT f.object_name, t = CONVERT(datetime2(3), SUBSTRING(f.event_data, "
            "CHARINDEX(N'timestamp=\"', f.event_data) + 11, 23)) "
            "FROM sys.fn_xe_file_target_read_file(N'" + file_session + "_0_*.xel', NULL, NULL, NULL) AS f) AS e "
            "WHERE e.t >= '" + since + "' AND e.object_name = N'")
        found = None
        for _ in range(3):
            holder = _sqlcmd_popen(
                server, password, "SET NOCOUNT ON; BEGIN TRANSACTION; UPDATE dbo.t1 SET id = id; "
                "WAITFOR DELAY '00:00:18'; ROLLBACK;", db)
            time.sleep(2)
            execute("SET NOCOUNT ON; UPDATE dbo.t1 SET id = id;")
            holder.communicate(timeout=60)
            time.sleep(3)
            o = execute(
                "SET NOCOUNT ON; DECLARE @m integer = DATEDIFF(MINUTE, GETUTCDATE(), SYSDATETIME()); "
                "SELECT line = 'RESULT|edge|' + CONVERT(varchar(23), DATEADD(MINUTE, @m, MIN(e.t)), 126) + '|' + "
                "CONVERT(varchar(23), DATEADD(MINUTE, @m, MAX(e.t)), 126) FROM " + file_events +
                "blocked_process_report' HAVING MIN(e.t) < MAX(e.t);")
            found = re.search(r"RESULT\|edge\|([^|\s]+)\|(\S+)", o)
            if found:
                break
        R.check(group, "event file: two reports are in the files", found is not None, o[-300:])
        if found:
            first, last = found.groups()

            def in_file(where):
                m = re.search(r"RESULT\|n\|(\d+)", execute(
                    "SET NOCOUNT ON; DECLARE @m integer = DATEDIFF(MINUTE, GETUTCDATE(), SYSDATETIME()); "
                    "SELECT line = 'RESULT|n|' + CONVERT(varchar(11), COUNT_BIG(*)) FROM " + file_events + where))
                return int(m.group(1)) if m else None

            def in_viewer(start, end):
                o = viewer("@session_name = N'" + file_session + "', @target_type = N'event_file', "
                           "@skip_execution_plans = 1, @start_date = '" + start + "', @end_date = " + end)
                m = re.search(r"\((\d+) total events", o)
                return (int(m.group(1)) if m else 0) if not find_sql_errors(o) else o[-300:]

            def after(moment):
                """One millisecond later, as a @end_date that leaves the moment in."""
                m = re.search(r"RESULT\|t\|(\S+)", execute(
                    "SELECT line = 'RESULT|t|' + CONVERT(varchar(23), DATEADD(MILLISECOND, 1, "
                    "CONVERT(datetime2(3), '" + moment + "')), 126);"))
                return "'" + m.group(1) + "'"

            shifted = "blocked_process_report' AND DATEADD(MINUTE, @m, e.t) "
            noise = in_file("user_event'")
            R.check(group, "event file: other events are in the same files", (noise or 0) >= 50, "events=%s" % noise)
            for name, start, end, where in (
                    ("all reports are read, other events are not", first, after(last),
                     "<= '" + last + "'"),
                    ("a report at @start_date is in", last, after(last), "= '" + last + "'"),
                    ("a report at @end_date is out", first, "'" + last + "'", "< '" + last + "'")):
                want, got = in_file(shifted + where + ";"), in_viewer(start, end)
                R.check(group, "event file: " + name, bool(want) and got == want,
                        "in the file=%s read=%s" % (want, got))
            got = in_viewer("2020-01-01", "'2020-01-02'")
            R.check(group, "event file: a window without reports is empty", got == 0, "read=%s" % got)

        # --- blob files: the path is a prefix, and only the files of the session are read
        blob = "https://bvs.blob.invalid/box/bv_blob"
        text, n1 = re.subn(r"FROM sys\.fn_xe_file_target_read_file\n", "FROM dbo.bv_files\n", text)
        text, n2 = re.subn(r"nvarchar\(4000\),\n( +)f\.value\n",
                           lambda m: "nvarchar(4000),\n" + m.group(1) + "N'" + blob + ".xel'\n", text)
        text = text.replace("dbo.sp_HumanEventsBlockViewer", "dbo.bv_blob_viewer")
        R.check(group, "setup: a copy can be given blob files", n1 == 1 and n2 == 2, "replaced %d and %d" % (n1, n2))
        with open(patched, "w", encoding="utf-8-sig") as f:
            f.write(text)
        execute("CREATE FUNCTION dbo.bv_files (@path nvarchar(260), @m nvarchar(260), @f nvarchar(260), @o bigint) "
                "RETURNS table AS RETURN SELECT object_name = N'blocked_process_report', event_data = CONVERT(nvarchar(max), "
                "CASE WHEN v.file_name LIKE N'%1.xel' THEN N'" + _esc(event) + "' "
                "WHEN v.file_name LIKE N'%2.xel' THEN N'" + _esc(other) + "' ELSE N'" +
                _esc(other.replace("select 2;", "select 3;").replace("9002", "9003")) + "' END), v.file_name, timestamp_utc = CONVERT(datetime2(7), DATEADD(MINUTE, -10, SYSUTCDATETIME())) "
                "FROM (VALUES (N'" + blob + "_0_1.xel'), (N'" + blob + "_0_2.xel'), (N'" + blob + "2_0_3.xel'), "
                "(N'" + blob + "_0_other_0_4.xel')) AS v (file_name) "
                "WHERE LEFT(v.file_name, LEN(@path)) = @path;")
        r = subprocess.run(
            _sqlcmd_prefix() + ["-S", server, "-U", "sa", "-P", password, "-d", db, "-b", "-i", patched],
            capture_output=True, timeout=300)
        o = execute("SET NOCOUNT ON; EXECUTE dbo.bv_blob_viewer @session_name = N'" + file_session +
                    "', @skip_execution_plans = 1;")
        R.check(group, "blob files: both files of the session are read, others are not",
                r.returncode == 0 and "(2 total events" in o and "select 3;" not in o, o[-400:])
    finally:
        if holder is not None and holder.poll() is None:
            holder.kill()
        if old_advanced is not None:
            set_config(server, password, threshold, 0)
            set_config(server, password, "show advanced options", old_advanced)
        os.remove(patched)
        out = execute("SET NOCOUNT ON; " + cleanup, "master")
        R.check(group, "cleanup: database, sessions and login dropped", not find_sql_errors(out), out[:300])


# ---------------------------------------------------------------- main
def _collector_fixes_1263(server, password, R, caps):
    """Collector cases for issue #1263. They use copies of the procedure in a
    scratch database.

    1. An output database that can't be written to is refused before the
       running keeper session of the same name is dropped.
    2. The retention delete leaves the table of a dropped session alone. It
       runs in the first minutes of an hour, so its copy runs it on every pass.
    3. A log table dropped by hand is made again and logged to, and never over
       an object of another type.
    4. A stopped session that the login may not start gets one warning.
    5. A second procedure named sp_HumanEvents in another schema is ignored."""
    G = "CollectorFixes"
    db = "fix_dd_1263_test"
    out_db = "fix_dd_1263_out"
    host = "he_1263_test"
    login = "he_low_1263"
    q = "keeper_HumanEvents_query_fixdd1263"
    w = "keeper_HumanEvents_waits_fixdd1263"
    c = "keeper_HumanEvents_compiles_fixdd1263"
    cp = c + "_parameterization"
    target = "@output_database_name = N'" + db + "', @output_schema_name = N'dbo'"
    drop_db = " ".join(
        "IF DB_ID('" + d + "') IS NOT NULL BEGIN "
        "IF DATABASEPROPERTYEX('" + d + "', 'Status') = 'ONLINE' "
        "ALTER DATABASE [" + d + "] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; "
        "ELSE ALTER DATABASE [" + d + "] SET ONLINE; "
        "DROP DATABASE [" + d + "]; END;" for d in (db, out_db))
    drop_login = "IF SUSER_ID(N'" + login + "') IS NOT NULL DROP LOGIN " + login + ";"
    procs = []

    def run(sql, database="master"):
        out, err = _sqlcmd(server, password, "SET NOCOUNT ON; " + sql, database=database)
        return out + "\n" + err

    def value(sql):
        return _f1039_objects(server, password, db, sql)

    def number(sql):
        v = value("SELECT 'RESULT|v|' + CONVERT(varchar(20), (" + sql + "));")
        return int(v) if v and v.isdigit() else -1

    def rows(table, where="1 = 1"):
        if not is_table(table):
            return 0
        return number("SELECT COUNT_BIG(*) FROM dbo." + table + " AS t WITH (NOLOCK) WHERE " + where)

    def is_table(name):
        return number("SELECT COUNT_BIG(*) FROM sys.tables AS t WHERE t.name = N'" + name + "'") == 1

    def is_view(name):
        return number("SELECT COUNT_BIG(*) FROM sys.views AS v WHERE v.name = N'" + name + "'") == 1

    def copy(proc_name, *changes):
        """Put a copy of the installed procedure in the scratch database."""
        return run(
            "SET QUOTED_IDENTIFIER ON; SET ANSI_NULLS ON; "
            "DECLARE @d nvarchar(max) = (SELECT m.definition FROM " + QS_PROC_DB + ".sys.sql_modules AS m "
            "WHERE m.object_id = OBJECT_ID(N'" + QS_PROC_DB + ".dbo.sp_HumanEvents')); " +
            "".join("IF CHARINDEX(N'" + _esc(old) + "', @d) = 0 RAISERROR(N'marker not found', 16, 1); "
                    "SET @d = REPLACE(@d, N'" + _esc(old) + "', N'" + _esc(new) + "'); "
                    for old, new in changes) +
            "SET @d = STUFF(@d, CHARINDEX(N'dbo.sp_HumanEvents', @d), LEN(N'dbo.sp_HumanEvents'), "
            "N'dbo." + proc_name + "'); "
            "EXECUTE [" + db + "].sys.sp_executesql @d;")

    def session(name, extra):
        parts = name.split("_")
        return run("EXECUTE dbo.he_copy @event_type = N'" + parts[2] + "', @keep_alive = 1, "
                   "@custom_name = N'" + parts[3] + "', @database_name = N'" + db + "'" + extra + ";", db)

    def drop(*names):
        run(" ".join(
            "IF EXISTS (SELECT 1 FROM sys.server_event_sessions WHERE name = N'" + n + "') "
            "DROP EVENT SESSION " + n + " ON SERVER;" for n in names))

    def running(name):
        """The id of a running session: a session that is made again gets a new one."""
        return value("SELECT 'RESULT|v|' + CONVERT(varchar(11), MAX(ses.event_session_id)) "
                     "FROM sys.server_event_sessions AS ses JOIN sys.dm_xe_sessions AS s "
                     "ON s.name = ses.name WHERE ses.name = N'" + name + "';")

    def between_passes(p):
        """A table dropped while a pass writes to it ends the run, so wait for its WAITFOR."""
        return _f1039_wait(lambda: number(
            "SELECT COUNT_BIG(*) FROM sys.dm_exec_requests AS r "
            "JOIN sys.dm_exec_sessions AS s ON s.session_id = r.session_id "
            "WHERE s.host_name = N'" + host + "' AND r.wait_type = N'WAITFOR' "
            "AND r.wait_time < 2500") == 1, 30, p)

    def start(proc_name, prefix=""):
        p = _f1039_start(server, password,
                         "SET NOCOUNT ON; " + prefix + "EXECUTE dbo." + proc_name +
                         " @event_type = N'waits', " + target + ";", host, db)
        procs.append(p)
        return p

    def stop(p):
        return _f1039_stop(server, password, p, host)

    def work():
        run("SELECT x = COUNT_BIG(*) FROM dbo.marker_1263 AS m;", db)

    old_row = "INSERT dbo.%s (event_time, event_type) VALUES ('20200101', N'old_1263');"
    is_old = "t.event_type = N'old_1263'"

    try:
        drop(q, w, c)
        o = run(drop_db + " CREATE DATABASE [" + db + "]; CREATE DATABASE [" + out_db + "];")
        o += run("CREATE TABLE dbo.marker_1263 (i integer);", db)
        o += copy("he_copy")
        o += copy("he_purge", (") <= 5", ") <= 59"),
                  ("SET @delete_tracker = DATEPART(HOUR, SYSDATETIME());", "SET @delete_tracker = NULL;"))
        o += run(drop_login + " DECLARE @c nvarchar(400) = N'CREATE LOGIN " + login + " WITH PASSWORD = ''aA1!' + "
                 "CONVERT(nvarchar(36), NEWID()) + N''';'; EXECUTE (@c); "
                 "GRANT VIEW SERVER STATE TO " + login + "; GRANT ALTER ANY EVENT SESSION TO " + login + ";")
        o += run("CREATE USER " + login + " FOR LOGIN " + login + "; "
                 "ALTER ROLE db_owner ADD MEMBER " + login + ";", db)
        R.check(G, "1263 setup", not find_sql_errors(o), o[-400:])

        # ----- an output database that can't be written to -------------
        o = session(q, ", @query_duration_ms = 0, @skip_plans = 1")
        R.check(G, "1263 setup: query session", running(q) is not None, o[-400:])
        for label, change, prefix in (
                ("a database without a user for the login", "", "EXECUTE AS LOGIN = N'" + login + "'; "),
                ("a read-only database", "SET READ_ONLY WITH ROLLBACK IMMEDIATE", ""),
                ("an offline database", "SET OFFLINE WITH ROLLBACK IMMEDIATE", "")):
            if change:
                run("ALTER DATABASE [" + out_db + "] " + change + ";")
            before = running(q)
            o, e = _sqlcmd(server, password,
                           "SET NOCOUNT ON; " + prefix + "EXECUTE dbo.he_copy @event_type = N'query', "
                           "@keep_alive = 1, @custom_name = N'fixdd1263', @output_database_name = N'" + out_db +
                           "', @output_schema_name = N'dbo';", database=db, query_timeout=20, subprocess_timeout=60)
            R.check(G, label + " for output: the call fails and the running session stays",
                    before is not None and running(q) == before and "Level 11" in o + e and out_db in o + e,
                    "%s, then %s: %s" % (before, running(q), (o + e)[-400:]))

        # ----- the retention delete and a dropped session --------------
        tables = [w]
        session(w, ", @wait_duration_ms = 60000")
        if caps["compile_events"] and caps["param_events"]:
            session(c, "")
            tables += [c, cp]
        p = start("he_purge")
        _f1039_wait(lambda: is_view("HumanEvents_WaitsTotal"), 60, p)
        run(" ".join(old_row % name for name in tables), db)
        R.check(G, "old rows of sessions that exist are deleted",
                _f1039_wait(lambda: all(is_table(n) and rows(n, is_old) == 0 for n in tables), 40, p),
                "%s" % [(n, rows(n, is_old)) for n in tables])
        drop(w, c)
        run(" ".join(old_row % name for name in tables), db)
        time.sleep(13)
        kept = [(n, rows(n, is_old)) for n in tables]
        o = stop(p)
        R.check(G, "old rows of dropped sessions stay",
                all(n == 1 for _, n in kept) and not find_sql_errors(o.split("Msg 596")[0]), "%s %s" % (kept, o[-300:]))

        # ----- a log table dropped by hand -----------------------------
        run(" ".join("DROP TABLE IF EXISTS dbo." + n + ";" for n in tables), db)
        session(w, ", @wait_duration_ms = 60000")
        if len(tables) > 1:
            session(c, "")
        p = start("he_copy")

        def logs():
            before = rows(q)
            work()
            return _f1039_wait(lambda: rows(q) > before, 40, p)

        R.check(G, "setup: the collector logs", logs(), "no row in " + q)
        _f1039_wait(lambda: is_view("HumanEvents_WaitsTotal") and all(is_table(n) for n in tables), 40, p)
        between_passes(p)
        run("DROP TABLE dbo." + q + ";", db)
        R.check(G, "a dropped log table is made again",
                _f1039_wait(lambda: is_table(q), 40, p), "no table")
        R.check(G, "events are logged to the table that was made again", logs(), "no new row")
        if len(tables) > 1:
            for name in (cp, c):
                between_passes(p)
                run("DROP TABLE dbo." + name + ";", db)
                R.check(G, "a dropped table of a compiles session is made again: " + name,
                        _f1039_wait(lambda: is_table(name), 40, p), "ended: %s" % p.poll())
        # a dropped session does not get its table back
        between_passes(p)
        drop(c)
        run("DROP TABLE IF EXISTS dbo." + c + ", dbo." + cp + ";", db)
        run("DROP TABLE dbo." + w + "; EXECUTE (N'CREATE VIEW dbo." + w + " AS SELECT x = 1;');", db)
        time.sleep(13)
        R.check(G, "a view with the name of a dropped log table stays, and other sessions are logged",
                is_view(w) and not is_table(w) and logs(), "view %s, ended: %s" % (is_view(w), p.poll()))
        R.check(G, "the table of a dropped session is not made again", not is_table(c), "made again")
        between_passes(p)
        run("DROP VIEW dbo." + w + ";", db)
        R.check(G, "the table is made again when the view is gone",
                _f1039_wait(lambda: is_table(w), 40, p), "no table")
        o = stop(p)
        R.check(G, "the run names the tables that were gone",
                q in o and w in o, o[-600:])

        # ----- a stopped session that can't be started -----------------
        run("REVOKE ALTER ANY EVENT SESSION TO " + login + ";")
        run("ALTER EVENT SESSION " + q + " ON SERVER STATE = STOP; "
            "ALTER EVENT SESSION " + w + " ON SERVER STATE = STOP;")
        p = start("he_copy", "EXECUTE AS LOGIN = N'" + login + "'; ")
        time.sleep(17)
        alive = p.poll() is None
        o = stop(p)
        R.check(G, "a login that can't start a stopped session is told once for each session",
                alive and running(q) is None
                and all(sum(1 for line in o.splitlines() if n in line) == 1 for n in (q, w)), o[-600:])
        # a session dropped between the check and the start
        o = copy("he_gone", ("    ALTER EVENT SESSION {name} ON SERVER STATE = START;",
                             "    DROP EVENT SESSION {name} ON SERVER; ALTER EVENT SESSION {name} ON SERVER STATE = START;"))
        p = start("he_gone")
        time.sleep(8)
        alive = p.poll() is None
        o += stop(p)
        R.check(G, "a session dropped before it could be started gets no warning",
                alive and "marker not found" not in o and q not in o and w not in o
                and number("SELECT COUNT_BIG(*) FROM sys.server_event_sessions AS s "
                           "WHERE s.name IN (N'" + q + "', N'" + w + "')") == 0, o[-600:])

        # ----- two procedures with the same name -----------------------
        o = copy("sp_HumanEvents")
        proc = "EXECUTE [" + db + "].dbo.sp_HumanEvents "
        alone = run(proc + "@help = 1;", db)
        o += run("EXECUTE (N'CREATE SCHEMA he1263;'); EXECUTE (N'CREATE PROCEDURE he1263.sp_HumanEvents "
                 "@sample_divisor integer AS SELECT x = 1;');", db)
        R.check(G, "@help = 1 lists only the parameters of the procedure that runs",
                "@sample_divisor" in alone and run(proc + "@help = 1;", db) == alone, o[-300:])
        run("EXECUTE (N'DROP VIEW IF EXISTS dbo.HumanEvents_WaitsTotal;');", db)
        session(w, ", @wait_duration_ms = 60000")
        p = start("sp_HumanEvents")
        ok = _f1039_wait(lambda: is_view("HumanEvents_WaitsTotal"), 40, p)
        time.sleep(7)
        ok = ok and p.poll() is None
        o = stop(p)
        R.check(G, "a second sp_HumanEvents in another schema does not stop the collector", ok, o[-400:])
    finally:
        for p in procs:
            if p.poll() is None:
                stop(p)
        drop(q, w, c)
        run(drop_db + " " + drop_login)
        left = run("SELECT line = 'RESULT|left|' + CONVERT(varchar(11), "
                   "(SELECT COUNT_BIG(*) FROM sys.databases WHERE name IN (N'" + db + "', N'" + out_db + "')) + "
                   "(SELECT COUNT_BIG(*) FROM sys.server_event_sessions WHERE name LIKE N'%fixdd1263%') + "
                   "(SELECT COUNT_BIG(*) FROM sys.server_principals WHERE name = N'" + login + "') + "
                   "(SELECT COUNT_BIG(*) FROM sys.dm_exec_sessions WHERE host_name = N'" + host + "'));")
        R.check(G, "1263 cleanup: nothing is left", "RESULT|left|0" in left, left)


def group_blockviewer_access(server, password, R, caps):
    """sp_HumanEventsBlockViewer without something it would like to have (#1265):
    a blocked process threshold, metadata access, the plan cache. The installed
    copy reads its ring buffer XML from dbo.bv_ring, and the second copy, _off,
    takes any threshold for 0. No server setting is changed."""
    db = "sp_HumanEvents_test_bva"
    group = "BlockViewerAccess"
    session = db + "_ring"
    login = db + "_login"
    login_password = "Bv1!" + uuid.uuid4().hex
    cleanup = (
        "IF EXISTS (SELECT 1/0 FROM sys.server_event_sessions WHERE name = N'" + session + "') "
        "DROP EVENT SESSION [" + session + "] ON SERVER; "
        "IF DB_ID('" + db + "') IS NOT NULL BEGIN "
        "ALTER DATABASE [" + db + "] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; "
        "DROP DATABASE [" + db + "]; END; "
        "IF SUSER_ID(N'" + login + "') IS NOT NULL DROP LOGIN [" + login + "];")

    def execute(sql, database=db):
        o, e = _sqlcmd(server, password, sql, database=database, subprocess_timeout=120)
        return o + "\n" + e

    def reports(o):
        m = re.search(r"\((\d+) total events", o)
        return int(m.group(1)) if m else None

    def left_out(o):
        """The number of rows in the line that names this database, or None."""
        m = re.search(r"(?m)^Warning: (\d+) rows .*" + db + r"\s*$", o)
        return int(m.group(1)) if m else None

    out = execute("SET NOCOUNT ON; " + cleanup + " CREATE DATABASE [" + db + "];", "master")
    R.check(group, "setup: scratch database created", not find_sql_errors(out), out[:300])
    if find_sql_errors(out):
        return
    install = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..",
                           "sp_HumanEventsBlockViewer.sql")
    fd, patched = tempfile.mkstemp(suffix=".sql")
    os.close(fd)
    try:
        with open(install, encoding="utf-8-sig") as f:
            text = f.read()
        text, n1 = re.subn(r"@ring_buffer_data = t\.target_data",
                           "@ring_buffer_data = (SELECT TOP (1) r.x FROM dbo.bv_ring AS r)", text)
        off, n2 = re.subn(r"AND   CONVERT\(integer, c\.value_in_use\) = 0", "AND   1 = 1", text)
        R.check(group, "setup: the copies can be made", n1 == 2 and n2 == 1, "replaced %d and %d" % (n1, n2))
        for copy in (text, off.replace("sp_HumanEventsBlockViewer", "sp_HumanEventsBlockViewer_off")):
            with open(patched, "w", encoding="utf-8-sig") as f:
                f.write(copy)
            r = subprocess.run(
                _sqlcmd_prefix() + ["-S", server, "-U", "sa", "-P", password, "-d", db, "-b", "-i", patched],
                capture_output=True, timeout=300)
            R.check(group, "setup: procedure installed", r.returncode == 0,
                    r.stdout.decode("utf-8", errors="replace")[:300])

        frame = ('<frame line="1" stmtstart="0" stmtend="-1" '
                 'sqlhandle="0x02000000' + "ab" * 40 + '"/>')
        out = execute("SET NOCOUNT ON; CREATE TABLE dbo.t1 (id integer NOT NULL PRIMARY KEY); "
                      "CREATE TABLE dbo.t2 (id integer NOT NULL); CREATE TABLE dbo.bv_ring (x nvarchar(max) NOT NULL);")
        out += execute(_bv_load_sql("bv_src", [
            _bv_event(30, 7000, 1, 9001, 61, "{t1}", "select 1;", 55, "sleeping", "", frame, "select 0;"),
            _bv_event(25, 7000, 2, 9002, 62, "KEY: {dbid}:HOBT (a1)", "select 2;", 56, "sleeping", "",
                      frame, "select 0;"),
            _bv_event(20, 8000, 3, 9003, 63, "DATABASE: {dbid}:0 ", "select 3;", 57, "sleeping", "",
                      "", "select 0;")]) +
            "\nUPDATE dbo.bv_src SET x = CONVERT(xml, REPLACE(CONVERT(nvarchar(max), x), N'HOBT', "
            "(SELECT CONVERT(nvarchar(20), p.hobt_id) FROM sys.partitions AS p "
            "WHERE p.object_id = OBJECT_ID(N'dbo.t1'))));")
        out += execute(
            "SET NOCOUNT ON; CREATE EVENT SESSION [" + session + "] ON SERVER "
            "ADD EVENT sqlserver.blocked_process_report ADD TARGET package0.ring_buffer; "
            "ALTER EVENT SESSION [" + session + "] ON SERVER STATE = START;")
        out += execute(
            "SET NOCOUNT ON; CREATE LOGIN [" + login + "] WITH PASSWORD = N'" + login_password +
            "', CHECK_POLICY = OFF; CREATE USER [" + login + "] FOR LOGIN [" + login + "]; "
            "GRANT EXECUTE ON dbo.sp_HumanEventsBlockViewer TO [" + login + "]; "
            "GRANT SELECT ON dbo.bv_src TO [" + login + "];")
        R.check(group, "setup: reports, session and login", not find_sql_errors(out), str(find_sql_errors(out)))

        # --- the threshold is 0 and a session is read
        def ring(content, args=""):
            execute("SET NOCOUNT ON; SET QUOTED_IDENTIFIER ON; TRUNCATE TABLE dbo.bv_ring; "
                    "INSERT dbo.bv_ring (x) SELECT " + content + ";")
            return execute("SET NOCOUNT ON; SET QUOTED_IDENTIFIER ON; "
                           "EXECUTE dbo.sp_HumanEventsBlockViewer_off @session_name = N'" + session + "', "
                           "@skip_execution_plans = 1" + args + ";")

        full = ("N'<RingBufferTarget>' + (SELECT CONVERT(nvarchar(max), s.x) "
                "FROM dbo.bv_src AS s FOR XML PATH(N''), TYPE).value('.', 'nvarchar(max)') "
                "+ N'</RingBufferTarget>'")
        o = ring(full)
        R.check(group, "threshold 0: the reports of the session are shown",
                reports(o) == 3 and not find_sql_errors(o), "reports=%s %s" % (reports(o), find_sql_errors(o)))
        o = ring("N'<RingBufferTarget/>'")
        R.check(group, "threshold 0, no reports: an error with the setup command",
                "Level 11" in o and "sp_configure 'blocked process threshold'" in o and reports(o) is None,
                o[-400:])
        o = ring(full, ", @log_to_table = 1, @log_database_name = N'" + db + "'")
        made = execute("SET NOCOUNT ON; SELECT line = 'RESULT|n|' + CONVERT(varchar(11), COUNT_BIG(*)) "
                       "FROM sys.tables AS t WHERE t.name LIKE N'HumanEventsBlockViewer%';")
        R.check(group, "threshold 0: a logging run is refused and makes no table",
                "Level 11" in o and "RESULT|n|0" in made, o[-400:])

        # --- a login with SELECT on the table source, and nothing else
        def as_login(args):
            return execute(
                "SET NOCOUNT ON; SET QUOTED_IDENTIFIER ON; EXECUTE AS LOGIN = N'" + login + "'; "
                "EXECUTE dbo.sp_HumanEventsBlockViewer @target_type = N'table', @target_database = N'" + db +
                "', @target_schema = N'dbo', @target_table = N'bv_src', @target_column = N'x'" + args + ";")

        o = as_login("")
        R.check(group, "no plan cache permission: the run reaches the findings",
                reports(o) == 3 and not find_sql_errors(o), "reports=%s %s" % (reports(o), find_sql_errors(o)))
        R.check(group, "no plan cache permission: the message names it and the parameter",
                len(re.findall(r"VIEW SERVER (?:PERFORMANCE )?STATE.*@skip_execution_plans = 1", o)) == 1, o[-400:])
        o = as_login(", @skip_execution_plans = 1")
        R.check(group, "@skip_execution_plans = 1: nothing about a permission",
                "VIEW SERVER" not in o and left_out(o) is None, o[-400:])
        filtered = ", @skip_execution_plans = 1, @object_name = N'dbo.t1'"
        o = as_login(filtered)
        R.check(group, "@object_name without metadata access: rows are counted, not shown",
                reports(o) == 0 and left_out(o) == 4, "reports=%s left out=%s" % (reports(o), left_out(o)))
        for grant in ("VIEW DEFINITION", "SELECT"):
            execute("GRANT " + grant + " TO [" + login + "];")
            o = as_login(filtered)
            R.check(group, "@object_name with " + grant + " on the database: rows are shown",
                    reports(o) == 2 and left_out(o) is None,
                    "reports=%s left out=%s" % (reports(o), left_out(o)))
            if grant == "SELECT":
                execute("DROP TABLE dbo.t1;")
                o = as_login(filtered)
                R.check(group, "@object_name of a dropped table: no word about metadata access",
                        reports(o) == 0 and left_out(o) is None,
                        "reports=%s left out=%s" % (reports(o), left_out(o)))
            execute("REVOKE " + grant + " TO [" + login + "];")
    finally:
        os.remove(patched)
        out = execute("SET NOCOUNT ON; " + cleanup, "master")
        R.check(group, "cleanup: database, session and login dropped", not find_sql_errors(out), out[:300])


def group_collector_fixes(server, password, R, caps):
    """Collector cases from the December 2026 review.

    1. A mixed-case @event_type ('Query') has to make the keeper session
       keeper_HumanEvents_query. The name was built before @event_type was
       lower-cased, so on a case-sensitive server it matched no table
       pattern and no table was made. The session name is compared with a
       binary collation so the check also fails on a case-insensitive server.
    2. @event_type = 'compilations' (a spelling other than 'compiles') has
       to get the parameterization table's worker row and view: the view
       target and the worker row both looked for 'compiles'.
    3. With the collector running, a logging table dropped by hand must not
       leave it spinning (the insert loop never moved past a worker row
       whose table was missing, and had no wait), and a keeper session
       created after the collector started has to get its table and view
       (the worker table was only filled while empty).
    The cases of issue #1263 come first, in _collector_fixes_1263."""
    _collector_fixes_1263(server, password, R, caps)
    db = "sp_HumanEvents_test_fix"
    drop_db = (
        "IF DB_ID('" + db + "') IS NOT NULL BEGIN "
        "ALTER DATABASE [" + db + "] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; "
        "DROP DATABASE [" + db + "]; END;"
    )
    out, err = _sqlcmd(server, password,
                       "SET NOCOUNT ON; " + drop_db + " CREATE DATABASE [" + db + "];")
    setup_err = find_sql_errors(out) + find_sql_errors(err)
    R.check("CollectorFixes", "setup: scratch database created", not setup_err, str(setup_err))
    if setup_err:
        _sqlcmd(server, password, "SET NOCOUNT ON; " + drop_db)
        return

    obj_chk = (
        "SET NOCOUNT ON;\n"
        "SELECT line = 'RESULT|table|' + t.name FROM sys.tables AS t;\n"
        "SELECT line = 'RESULT|view|' + v.name FROM sys.views AS v;\n"
    )
    ses_chk = (
        "SET NOCOUNT ON; SELECT line = 'RESULT|ses|' + s.name FROM sys.server_event_sessions AS s "
        "WHERE s.name LIKE N'keeper[_]HumanEvents[_]%';"
    )

    def collector(event_type, extra=""):
        return ("SET NOCOUNT ON; EXECUTE dbo.sp_HumanEvents "
                "@event_type = N'" + event_type + "', @keep_alive = 1" + extra + ", "
                "@output_database_name = N'" + db + "', @output_schema_name = N'dbo';")

    def cleanup():
        return _sqlcmd(server, password,
                       "SET NOCOUNT ON; EXECUTE dbo.sp_HumanEvents @event_type = N'query', "
                       "@cleanup = 1, @output_database_name = N'" + db + "', "
                       "@output_schema_name = N'dbo';")

    p = None
    try:
        # ----- case 1: mixed-case @event_type ---------------------------
        o, e = _sqlcmd(server, password, collector("Query", ", @skip_plans = 1"),
                       query_timeout=15, subprocess_timeout=60)
        R.check("CollectorFixes", "mixed-case @event_type: no severe SQL error",
                not find_sql_errors(o + "\n" + e), str(find_sql_errors(o + "\n" + e)))
        o, _ = _sqlcmd(server, password, ses_chk)
        names = re.findall(r"RESULT\|ses\|(\S+)", o)
        R.check("CollectorFixes", "mixed-case @event_type: keeper session name is lower case",
                "keeper_HumanEvents_query" in names, "sessions=%s" % names)
        o, _ = _sqlcmd(server, password, obj_chk, database=db)
        d = parse_results(o)
        R.check("CollectorFixes", "mixed-case @event_type: the collector made the logging table",
                "keeper_HumanEvents_query" in d["tables"], "tables=%s" % sorted(d["tables"]))
        cleanup()

        # ----- case 2: 'compilations' parameterization view -------------
        if caps["compile_events"] and caps["param_events"]:
            o, e = _sqlcmd(server, password, collector("compilations"),
                           query_timeout=15, subprocess_timeout=60)
            R.check("CollectorFixes", "compilations: no severe SQL error",
                    not find_sql_errors(o + "\n" + e), str(find_sql_errors(o + "\n" + e)))
            o, _ = _sqlcmd(server, password, obj_chk, database=db)
            d = parse_results(o)
            R.check("CollectorFixes", "compilations: parameterization table made",
                    "keeper_HumanEvents_compilations_parameterization" in d["tables"],
                    "tables=%s" % sorted(d["tables"]))
            R.check("CollectorFixes", "compilations: HumanEvents_Parameterization view made",
                    "HumanEvents_Parameterization" in d["views"], "views=%s" % sorted(d["views"]))
            cleanup()

        # ----- case 3: dropped table, then a session added late ----------
        p = _sqlcmd_popen(server, password, collector("waits", ", @wait_duration_ms = 1"),
                          database="master", query_timeout=60)
        time.sleep(10)
        _sqlcmd(server, password, "SET NOCOUNT ON; DROP TABLE dbo.keeper_HumanEvents_waits;",
                database=db)
        o, e = _sqlcmd(server, password,
                       "SET NOCOUNT ON; EXECUTE dbo.sp_HumanEvents @event_type = N'query', "
                       "@keep_alive = 1, @skip_plans = 1;", subprocess_timeout=60)
        R.check("CollectorFixes", "second keeper session created while the collector runs: no severe SQL error",
                not find_sql_errors(o + "\n" + e), str(find_sql_errors(o + "\n" + e)))
        cpu_sql = (
            "SET NOCOUNT ON; SELECT line = 'RESULT|cpu|' + CONVERT(varchar(20), r.cpu_time) + '|' + "
            "CONVERT(varchar(20), r.total_elapsed_time) FROM sys.dm_exec_requests AS r "
            "CROSS APPLY sys.dm_exec_input_buffer(r.session_id, r.request_id) AS ib "
            "WHERE ib.event_info LIKE N'%keep_alive = 1%output_database_name = N''" + db + "''%' "
            "AND r.session_id <> @@SPID;"
        )

        def sample():
            out, _ = _sqlcmd(server, password, cpu_sql)
            m = re.search(r"RESULT\|cpu\|(\d+)\|(\d+)", out)
            return (int(m.group(1)), int(m.group(2))) if m else None

        time.sleep(3)
        # The collector makes the table and its views again, so it does real work here. A spin is near 100 percent.
        s1 = sample()
        time.sleep(7)
        s2 = sample()
        if s1 and s2 and s2[1] > s1[1]:
            ratio = (s2[0] - s1[0]) / float(s2[1] - s1[1])
            R.check("CollectorFixes", "dropped logging table: the collector does not spin (cpu under 50 percent of elapsed)",
                    ratio < 0.5, "cpu %d ms over %d ms" % (s2[0] - s1[0], s2[1] - s1[1]))
        else:
            R.check("CollectorFixes", "dropped logging table: the collector does not spin (cpu under 50 percent of elapsed)",
                    False, "collector request not found: %s %s" % (s1, s2))
        o, _ = _sqlcmd(server, password, obj_chk, database=db)
        d = parse_results(o)
        R.check("CollectorFixes", "a keeper session created after the collector started gets its table",
                "keeper_HumanEvents_query" in d["tables"], "tables=%s" % sorted(d["tables"]))
        R.check("CollectorFixes", "a keeper session created after the collector started gets its view",
                bool(d["views"] & {"HumanEvents_Queries", "HumanEvents_Queries_np"}),
                "views=%s" % sorted(d["views"]))
    finally:
        if p is not None:
            p.kill()
        cleanup()
        _sqlcmd(server, password,
                "SET NOCOUNT ON; DECLARE @n sysname, @s nvarchar(400); "
                "DECLARE c CURSOR LOCAL FAST_FORWARD FOR SELECT s.name FROM sys.server_event_sessions AS s "
                "WHERE s.name LIKE N'keeper[_]HumanEvents[_]%'; OPEN c; FETCH NEXT FROM c INTO @n; "
                "WHILE @@FETCH_STATUS = 0 BEGIN SET @s = N'DROP EVENT SESSION ' + QUOTENAME(@n) + N' ON SERVER;'; "
                "EXECUTE sys.sp_executesql @s; FETCH NEXT FROM c INTO @n; END; CLOSE c; DEALLOCATE c; " + drop_db)
        o, _ = _sqlcmd(server, password,
                       "SET NOCOUNT ON; SELECT line = 'RESULT|left|' + CONVERT(varchar(11), "
                       "(SELECT COUNT_BIG(*) FROM sys.databases WHERE name = N'" + db + "') + "
                       "(SELECT COUNT_BIG(*) FROM sys.server_event_sessions WHERE name LIKE N'keeper[_]HumanEvents[_]%'));")
        mm = re.search(r"RESULT\|left\|(\d+)", o)
        R.check("CollectorFixes", "cleanup: scratch database and keeper sessions dropped",
                mm is not None and mm.group(1) == "0",
                "residual objects = %s" % (mm.group(1) if mm else "?"))



def group_review_misc(server, password, R, caps):
    """Cases from the December 2026 review.

    1. A session made by hand with a space in its name (HumanEvents_hand made,
       keeper_HumanEvents_waits_hand made%d) must not break a normal run: the
       startup sweep built DROP EVENT SESSION from the unquoted name and every
       run failed with a syntax error. The first one is not a name that the
       procedure makes, so it is never dropped. The sweep leaves the keeper too,
       but @cleanup = 1 has to remove it. The name carries a % so the
       @debug line that prints the DROP also proves the text is not used as a
       RAISERROR format string.
    2. @keep_alive = 1 with a mistyped @output_schema_name must leave the
       running keeper session in place: it was dropped before the schema
       check rejected the call.
    3. @wait_type = LCK_M_RIn_NL is a real wait that the case-sensitive
       compare rejected. It has to be accepted and has to land in the session
       filter as its wait_types map key.
    4. @requested_memory_mb with @skip_plans = 1 raises a warning (severity
       10, so the call still runs); without @skip_plans it does not."""
    hand = ["HumanEvents_hand made", "keeper_HumanEvents_waits_hand made%d"]
    mk = ("CREATE EVENT SESSION [%s] ON SERVER ADD EVENT sqlos.wait_info(ACTION(sqlserver.session_id)) "
          "ADD TARGET package0.ring_buffer WITH (STARTUP_STATE = OFF);")
    cnt = ("SET NOCOUNT ON; SELECT line = 'RESULT|exists|' + CONVERT(varchar(11), COUNT_BIG(*)) "
           "FROM sys.server_event_sessions AS s WHERE s.name IN (%s);")

    def count(*names):
        o, _ = _sqlcmd(server, password,
                       cnt % ", ".join("N'" + _esc(n) + "'" for n in names))
        m = re.search(r"RESULT\|exists\|(\d+)", o)
        return int(m.group(1)) if m else -1

    def drop_all():
        _sqlcmd(server, password,
                "SET NOCOUNT ON; DECLARE @d nvarchar(max) = N''; "
                "SELECT @d += N'DROP EVENT SESSION ' + QUOTENAME(s.name) + N' ON SERVER;' + NCHAR(10) "
                "FROM sys.server_event_sessions AS s WHERE s.name LIKE N'%hand made%' "
                "OR s.name = N'keeper_HumanEvents_waits'; "
                "IF LEN(@d) > 0 EXECUTE sys.sp_executesql @d;")

    try:
        # ----- case 1: hand-made session with a space in its name -------
        out, err = _sqlcmd(server, password,
                           "SET NOCOUNT ON;\n" + "\n".join(mk % n for n in hand) + "\n"
                           "ALTER EVENT SESSION [" + hand[1] + "] ON SERVER STATE = START;")
        setup_err = find_sql_errors(out + "\n" + err)
        R.check("ReviewMisc", "setup: sessions with a space in the name created",
                not setup_err and count(*hand) == 2, str(setup_err))
        out, err = _sqlcmd(server, password,
                           "SET NOCOUNT ON; EXECUTE dbo.sp_HumanEvents @event_type = N'waits', "
                           "@seconds_sample = 1, @wait_duration_ms = 100000;", subprocess_timeout=60)
        R.check("ReviewMisc", "session with a space in its name: a normal run does not fail",
                not find_sql_errors(out + "\n" + err) and "Incorrect syntax" not in out + err,
                (out + err)[:200])
        R.check("ReviewMisc", "session with a space in its name: the startup sweep leaves a session that is not ours",
                count(hand[0]) == 1, "left=%d" % count(hand[0]))
        R.check("ReviewMisc", "session with a space in its name: the sweep leaves the keeper session alone",
                count(hand[1]) == 1, "left=%d" % count(hand[1]))
        out, err = _sqlcmd(server, password,
                           "SET NOCOUNT ON; EXECUTE dbo.sp_HumanEvents @event_type = N'query', "
                           "@cleanup = 1, @debug = 1, @output_database_name = N'master', "
                           "@output_schema_name = N'dbo';", subprocess_timeout=60)
        R.check("ReviewMisc", "@cleanup = 1 removes the keeper session with a space in its name",
                count(hand[1]) == 0 and not find_sql_errors(out + "\n" + err),
                "left=%d %s" % (count(hand[1]), (out + err)[:200]))
        R.check("ReviewMisc", "@debug prints a session name that holds a % exactly as it is",
                "DROP EVENT SESSION [" + hand[1] + "] ON SERVER;" in out,
                "debug output did not carry the literal DROP line")

        # ----- case 2: rejected call keeps the running keeper session ----
        keeper = "keeper_HumanEvents_waits"
        out, err = _sqlcmd(server, password,
                           "SET NOCOUNT ON; EXECUTE dbo.sp_HumanEvents @event_type = N'waits', "
                           "@keep_alive = 1, @wait_duration_ms = 1;", subprocess_timeout=60)
        R.check("ReviewMisc", "keeper session created for the rejected-call case",
                count(keeper) == 1, (out + err)[:200])
        out, err = _sqlcmd(server, password,
                           "SET NOCOUNT ON; EXECUTE dbo.sp_HumanEvents @event_type = N'waits', "
                           "@keep_alive = 1, @wait_duration_ms = 1, @output_database_name = N'master', "
                           "@output_schema_name = N'zz_no_such_schema';", subprocess_timeout=60)
        R.check("ReviewMisc", "rejected call: the schema error is raised",
                "zz_no_such_schema" in out + err, (out + err)[:200])
        R.check("ReviewMisc", "rejected call: the running keeper session is still there",
                count(keeper) == 1, "left=%d" % count(keeper))
        drop_all()

        # ----- case 3: mixed-case wait type ------------------------------
        out, err = _sqlcmd(server, password,
                           "SET NOCOUNT ON; EXECUTE dbo.sp_HumanEvents @event_type = N'waits', "
                           "@keep_alive = 1, @wait_type = N'LCK_M_RIn_NL';", subprocess_timeout=60)
        R.check("ReviewMisc", "@wait_type = LCK_M_RIn_NL is accepted",
                "invalid wait types" not in out + err and count(keeper) == 1, (out + err)[:200])
        out, _ = _sqlcmd(server, password,
                         "SET NOCOUNT ON; SELECT line = 'RESULT|event|' + CONVERT(nvarchar(10), "
                         "(SELECT COUNT_BIG(*) FROM sys.server_event_session_events AS e "
                         "JOIN sys.server_event_sessions AS s ON s.event_session_id = e.event_session_id "
                         "CROSS JOIN sys.dm_xe_map_values AS m "
                         "WHERE s.name = N'" + keeper + "' AND m.name = N'wait_types' "
                         "AND m.map_value COLLATE Latin1_General_BIN2 = N'LCK_M_RIn_NL' "
                         "AND e.predicate LIKE N'%[[]wait_type]=(' + CONVERT(nvarchar(10), m.map_key) + N')%'));")
        R.check("ReviewMisc", "@wait_type = LCK_M_RIn_NL lands in the session filter",
                "RESULT|event|1" in out, out[:200])
        drop_all()

        # ----- case 4: @requested_memory_mb with @skip_plans = 1 ---------
        q = ("SET NOCOUNT ON; EXECUTE dbo.sp_HumanEvents @event_type = N'query', "
             "@seconds_sample = 1, @query_duration_ms = 100000, @requested_memory_mb = 100, "
             "@skip_plans = %d;")
        out, err = _sqlcmd(server, password, q % 1, subprocess_timeout=60)
        R.check("ReviewMisc", "@requested_memory_mb with @skip_plans = 1: a warning is raised",
                "@requested_memory_mb is ignored" in out + err, (out + err)[:200])
        R.check("ReviewMisc", "@requested_memory_mb with @skip_plans = 1: the call still runs",
                not find_sql_errors(out + "\n" + err), str(find_sql_errors(out + "\n" + err)))
        out, err = _sqlcmd(server, password, q % 0, subprocess_timeout=60)
        R.check("ReviewMisc", "@requested_memory_mb without @skip_plans: no warning",
                "@requested_memory_mb is ignored" not in out + err, (out + err)[:200])
    finally:
        drop_all()


def group_collector_restart_targets(server, password, R, caps):
    """Cases for issue #1018.

    1. A rejected @keep_alive = 1 call without an output database must leave
       the running keeper session of the same name alone.
    2. A restarted collector must not log the events it already logged, on a
       table it made and on one made without event_time_utc.
    4. Sessions on ring_buffer and event_file are each read from their own
       target, whatever @target_output the collector run was given.
    5. A session must not read the files of one whose name starts the same
       (keeper_HumanEvents_query and keeper_HumanEvents_query_Foo).

    Two scratch databases hold the load: each session is filtered to one, so
    a row from the wrong session shows up by its database_name. The tables go
    in a third database, because the collector makes its views there and
    those statements would be captured by a session filtered to it."""
    db_a = "sp_HumanEvents_test_restart"
    db_b = "sp_HumanEvents_test_restart_b"
    db_log = "sp_HumanEvents_test_restart_log"
    plain = "keeper_HumanEvents_query"
    sister = "keeper_HumanEvents_query_Foo"
    ring = "keeper_HumanEvents_query_ring"
    drop_db = " ".join(
        "IF DB_ID('" + d + "') IS NOT NULL BEGIN "
        "ALTER DATABASE [" + d + "] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; "
        "DROP DATABASE [" + d + "]; END;" for d in (db_a, db_b, db_log))
    drop_ses = (
        "SET NOCOUNT ON; DECLARE @d nvarchar(max) = N''; "
        "SELECT @d += N'DROP EVENT SESSION ' + QUOTENAME(s.name) + N' ON SERVER;' + NCHAR(10) "
        "FROM sys.server_event_sessions AS s WHERE s.name IN "
        "(N'" + plain + "', N'" + sister + "', N'" + ring + "', N'keeper_HumanEvents_waits'); "
        "IF LEN(@d) > 0 EXECUTE sys.sp_executesql @d;"
    )
    out, err = _sqlcmd(server, password,
                       "SET NOCOUNT ON; " + drop_db + " CREATE DATABASE [" + db_a + "]; "
                       "CREATE DATABASE [" + db_b + "]; CREATE DATABASE [" + db_log + "];")
    setup_err = find_sql_errors(out) + find_sql_errors(err)
    R.check("RestartTargets", "setup: scratch databases created", not setup_err, str(setup_err))
    if setup_err:
        _sqlcmd(server, password, "SET NOCOUNT ON; " + drop_db)
        return

    def make(extra):
        return _sqlcmd(server, password,
                       "SET NOCOUNT ON; EXECUTE dbo.sp_HumanEvents @event_type = N'query', "
                       "@keep_alive = 1, @skip_plans = 1, @query_duration_ms = 0" + extra + ";",
                       subprocess_timeout=60)

    def load(db):
        _sqlcmd(server, password,
                "SET NOCOUNT ON; DECLARE @i integer = 0, @c integer; WHILE @i < 20 BEGIN "
                "SELECT @c = COUNT_BIG(*) FROM sys.all_objects AS o WHERE o.object_id > @i; "
                "SET @i += 1; END;", database=db)

    def collect():
        # The collector never ends: the query timeout stops it.
        return _sqlcmd(server, password,
                       "SET NOCOUNT ON; EXECUTE dbo.sp_HumanEvents "
                       "@output_database_name = N'" + db_log + "', @output_schema_name = N'dbo';",
                       query_timeout=20, subprocess_timeout=90)

    def counts(table):
        # The last number counts the rows with no event_time_utc, and every row
        # when the table has no such column.
        o, _ = _sqlcmd(server, password,
                       "SET NOCOUNT ON; DECLARE @s nvarchar(max) = N'SELECT line = ''RESULT|n|'' + "
                       "CONVERT(varchar(11), COUNT_BIG(*)) + ''|'' + CONVERT(varchar(11), "
                       "ISNULL(SUM(CASE WHEN t.database_name = N''" + db_b + "'' THEN 1 ELSE 0 END), 0)) + ''|'' + "
                       "CONVERT(varchar(11), ' + CASE WHEN COL_LENGTH(N'" + db_log + ".dbo." + table + "', N'event_time_utc') IS NULL "
                       "THEN N'COUNT_BIG(*)' ELSE N'ISNULL(SUM(CASE WHEN t.event_time_utc IS NULL THEN 1 ELSE 0 END), 0)' "
                       "END + N') FROM " + db_log + ".dbo." + table + " AS t "
                       "WHERE t.statement LIKE N''%sys.all_objects AS o WHERE o.object_id > @i%'';'; "
                       "EXECUTE sys.sp_executesql @s;")
        m = re.search(r"RESULT\|n\|(\d+)\|(\d+)\|(\d+)", o)
        return tuple(int(x) for x in m.groups()) if m else (-1, -1, -1)

    try:
        # ----- case 1: rejected call keeps the running session ----------
        _sqlcmd(server, password,
                "SET NOCOUNT ON; EXECUTE dbo.sp_HumanEvents @event_type = N'waits', "
                "@keep_alive = 1, @wait_duration_ms = 100000;", subprocess_timeout=60)
        o, e = _sqlcmd(server, password,
                       "SET NOCOUNT ON; EXECUTE dbo.sp_HumanEvents @event_type = N'waits', "
                       "@keep_alive = 1, @database_name = N'zz_no_such_database';",
                       subprocess_timeout=60)
        R.check("RestartTargets", "rejected call: the database error is raised",
                "zz_no_such_database" in o + e, (o + e)[:200])
        o, _ = _sqlcmd(server, password,
                       "SET NOCOUNT ON; SELECT line = 'RESULT|exists|' + CONVERT(varchar(11), COUNT_BIG(*)) "
                       "FROM sys.dm_xe_sessions AS s WHERE s.name = N'keeper_HumanEvents_waits';")
        R.check("RestartTargets", "rejected call: the running keeper session is still there",
                "RESULT|exists|1" in o, o[:200])
        _sqlcmd(server, password, drop_ses)

        # ----- cases 2, 4, 5 --------------------------------------------
        make(", @target_output = N'event_file', @database_name = N'" + db_a + "'")
        make(", @target_output = N'event_file', @custom_name = N'Foo', @database_name = N'" + db_b + "'")
        make(", @custom_name = N'ring', @database_name = N'" + db_a + "'")
        load(db_a)
        load(db_b)
        # Events read from a file wait until they are 10 seconds old.
        time.sleep(12)
        o, e = collect()
        R.check("RestartTargets", "first collector run: no severe SQL error",
                not find_sql_errors(o + "\n" + e), str(find_sql_errors(o + "\n" + e)))
        first = {t: counts(t) for t in (plain, sister, ring)}
        R.check("RestartTargets", "mixed targets: both event_file sessions are logged",
                first[plain][0] > 0 and first[sister][0] > 0, str(first))
        R.check("RestartTargets", "mixed targets: the ring_buffer session is logged",
                first[ring][0] > 0, str(first))
        R.check("RestartTargets", "sister session: its events stay out of the other table",
                first[plain][0] > 0 and first[plain][1] == 0, str(first))
        R.check("RestartTargets", "logged rows carry event_time_utc",
                all(v[2] == 0 for v in first.values()), str(first))

        o, e = collect()
        second = {t: counts(t) for t in (plain, sister, ring)}
        R.check("RestartTargets", "restart: no event is logged twice",
                all(first[t][0] > 0 and second[t][0] == first[t][0] for t in first),
                "first=%s second=%s" % (first, second))

        # A table made by an older version has no event_time_utc.
        _sqlcmd(server, password,
                "SET NOCOUNT ON; ALTER TABLE " + db_log + ".dbo." + ring + " DROP COLUMN event_time_utc;")
        o, e = collect()
        third = counts(ring)
        col, _ = _sqlcmd(server, password,
                         "SET NOCOUNT ON; SELECT line = 'RESULT|col|' + CONVERT(varchar(11), "
                         "COL_LENGTH(N'" + db_log + ".dbo." + ring + "', N'event_time_utc'));")
        R.check("RestartTargets", "upgrade: the collector adds event_time_utc and repeats nothing",
                not find_sql_errors(o + "\n" + e) and third[0] == first[ring][0] > 0
                and third[2] == third[0] and "RESULT|col|8" in col,
                "first=%s after=%s %s" % (first[ring], third, find_sql_errors(o + "\n" + e)))
    finally:
        _sqlcmd(server, password, drop_ses)
        _sqlcmd(server, password, "SET NOCOUNT ON; " + drop_db)


def group_collector_collision(server, password, R, caps):
    """Logging-to-table mode when a view or synonym already holds the name of an
    output table. The collector has to stop with a clear message and leave the
    object's target alone: it must not insert into it, and its hourly retention
    DELETE must not run against it. The target holds one seed row dated far past
    the retention window, so a DELETE through the name would remove it and an
    INSERT through the name would add to it. A scratch database holds everything."""
    db = "sp_HumanEvents_test_collision"
    sname = "keeper_HumanEvents_waits"
    drop_db = (
        "IF DB_ID('" + db + "') IS NOT NULL BEGIN "
        "ALTER DATABASE [" + db + "] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; "
        "DROP DATABASE [" + db + "]; END;"
    )
    out, err = _sqlcmd(server, password,
                       "SET NOCOUNT ON; " + drop_db + " CREATE DATABASE [" + db + "];")
    setup_err = find_sql_errors(out) + find_sql_errors(err)
    R.check("Collision", "setup: scratch database created", not setup_err, str(setup_err))
    if setup_err:
        _sqlcmd(server, password, "SET NOCOUNT ON; " + drop_db)
        return

    def count_of(text, key):
        m = re.search(r"RESULT\|" + key + r"\|(\d+)", text)
        return int(m.group(1)) if m else None

    try:
        for kind in ("synonym", "view"):
            if kind == "synonym":
                make_name = "CREATE SYNONYM dbo.keeper_HumanEvents_waits FOR dbo.collision_target;"
            else:
                make_name = ("EXECUTE (N'CREATE VIEW dbo.keeper_HumanEvents_waits AS "
                             "SELECT * FROM dbo.collision_target;');")
            fixture = (
                "SET NOCOUNT ON;\n"
                "IF OBJECT_ID(N'dbo.keeper_HumanEvents_waits', N'SN') IS NOT NULL "
                "DROP SYNONYM dbo.keeper_HumanEvents_waits;\n"
                "IF OBJECT_ID(N'dbo.keeper_HumanEvents_waits', N'V') IS NOT NULL "
                "DROP VIEW dbo.keeper_HumanEvents_waits;\n"
                "IF OBJECT_ID(N'dbo.collision_target', N'U') IS NOT NULL "
                "DROP TABLE dbo.collision_target;\n"
                "CREATE TABLE dbo.collision_target ( id bigint PRIMARY KEY IDENTITY, "
                "server_name sysname NULL, event_time datetime2 NULL, event_type sysname NULL, "
                "database_name sysname NULL, wait_type nvarchar(60) NULL, duration_ms bigint NULL, "
                "signal_duration_ms bigint NULL, wait_resource sysname NULL, "
                "query_plan_hash_signed binary(8) NULL, query_hash_signed binary(8) NULL, "
                "plan_handle varbinary(64) NULL );\n"
                "INSERT INTO dbo.collision_target (server_name, event_time, event_type, "
                "database_name, wait_type, duration_ms) "
                "VALUES (N'seed', '20000101', N'seed', N'seed', N'SEED', 1);\n"
                + make_name + "\n"
            )
            out, err = _sqlcmd(server, password, fixture, database=db)
            fix_err = find_sql_errors(out) + find_sql_errors(err)
            R.check("Collision", "%s: fixture created" % kind, not fix_err, str(fix_err))
            if fix_err:
                continue

            # The proc stops quickly with the fix; without it the loop runs until
            # the query timeout cancels it.
            collector = (
                "SET NOCOUNT ON; EXECUTE dbo.sp_HumanEvents "
                "@event_type = N'waits', @keep_alive = 1, @wait_duration_ms = 1, "
                "@output_database_name = N'" + db + "', @output_schema_name = N'dbo';"
            )
            out, err = _sqlcmd(server, password, collector,
                               query_timeout=15, subprocess_timeout=60)
            combined = out + "\n" + err
            R.check("Collision", "%s: collector stops with a clear 'is not a table' message" % kind,
                    "is not a table" in combined,
                    "output did not contain the message: %s" % combined.strip()[:200])

            out2, _ = _sqlcmd(server, password,
                              "SET NOCOUNT ON;\n"
                              "SELECT line = 'RESULT|total|' + CONVERT(varchar(20), COUNT_BIG(*)) "
                              "FROM dbo.collision_target AS ct;\n"
                              "SELECT line = 'RESULT|seed|' + CONVERT(varchar(20), COUNT_BIG(*)) "
                              "FROM dbo.collision_target AS ct WHERE ct.event_type = N'seed';\n",
                              database=db)
            total, seed = count_of(out2, "total"), count_of(out2, "seed")
            R.check("Collision", "%s: no rows were inserted through the name" % kind,
                    total == 1, "rows in target = %s" % total)
            R.check("Collision", "%s: the target's old row survived (no DELETE through the name)" % kind,
                    seed == 1, "seed rows = %s" % seed)
    finally:
        _sqlcmd(server, password,
                "SET NOCOUNT ON; "
                "IF EXISTS (SELECT 1 FROM sys.server_event_sessions WHERE name = N'" + sname + "') "
                "DROP EVENT SESSION " + sname + " ON SERVER; " + drop_db)
        out, _ = _sqlcmd(server, password,
                         "SET NOCOUNT ON; SELECT line = 'RESULT|after|' + CONVERT(varchar(11), "
                         "(SELECT COUNT_BIG(*) FROM sys.databases WHERE name = N'" + db + "') + "
                         "(SELECT COUNT_BIG(*) FROM sys.server_event_sessions WHERE name = N'" + sname + "'));")
        left = parse_results(out)["after"]
        R.check("Collision", "cleanup: scratch database and keeper session dropped",
                left == 0, "residual objects = %s" % left)


def _f1039_objects(server, password, db, sql):
    """Run a query that returns RESULT|v|<value> lines and give the value."""
    out, _ = _sqlcmd(server, password, "SET NOCOUNT ON; " + sql, database=db)
    for line in out.splitlines():
        if line.startswith("RESULT|v|"):
            return line[len("RESULT|v|"):].strip()
    return None


def _f1039_wait(check, limit=60, proc=None):
    """Poll until check() is true. Stops early when proc has ended."""
    end = time.monotonic() + limit
    while time.monotonic() < end:
        if check():
            return True
        if proc is not None and proc.poll() is not None:
            return False
        time.sleep(0.5)
    return False


# A session is listed in sys.dm_xe_sessions before its events are on, and what
# runs until then is lost. A wait for a session s adds this to its WHERE clause.
_F1039_EVENTS_ON = (" AND EXISTS (SELECT 1 FROM sys.dm_xe_session_targets AS st "
                    "WHERE st.event_session_address = s.address)")


def _f1039_stop(server, password, proc, host):
    """Kill the server session of a background call, so that the client ends
    by itself and keeps its messages. Returns the client's output."""
    if proc.poll() is None:
        _sqlcmd(server, password,
                "DECLARE @k nvarchar(max) = N''; SELECT @k += N'KILL ' + "
                "CONVERT(nvarchar(11), s.session_id) + N';' FROM sys.dm_exec_sessions AS s "
                "WHERE s.host_name = N'" + host + "'; EXECUTE (@k);")
    try:
        out, err = proc.communicate(timeout=15)
    except subprocess.TimeoutExpired:
        proc.kill()
        out, err = proc.communicate()
    return (out + err).decode("utf-8", errors="replace")


def _f1039_start(server, password, sql, host, database="master"):
    cmd = _sqlcmd_prefix() + [
        "-S", server, "-U", "sa", "-P", password, "-d", database,
        "-W", "-y", "0", "-b", "-H", host, "-t", "150", "-Q", sql,
    ]
    return subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE)


def group_samples_and_logging(server, password, R, caps):
    """Cases for issue #1039.

    1. A one-shot ring buffer session has no event limit, and a sample that
       lost events says so. A keeper session says so once.
    2. A one-shot event_file run returns events from the end of the sample.
    3. @requested_memory_mb keeps a query whose plan handles do not all have
       a plan.
    4. Each compiles table is created on its own.
    5. Parameterization compile times are decimals, also on older tables.
    6. A keeper session added to a running collector, with a table that
       exists, does not stop it.
    7. HumanEvents_WaitsByDatabase rates come from elapsed time, and an
       existing view is replaced."""
    G = "SamplesAndLogging"
    db = "sp_HumanEvents_test_samples"
    log = "sp_HumanEvents_test_samples_log"
    name = "fixdd1039"
    host = "he_samples_test"
    ses_q = "keeper_HumanEvents_query_" + name
    ses_w = "keeper_HumanEvents_waits_" + name
    ses_w2 = ses_w + "b"
    ses_c = "keeper_HumanEvents_compiles_" + name
    drop_db = " ".join(
        "IF DB_ID('" + d + "') IS NOT NULL BEGIN "
        "ALTER DATABASE [" + d + "] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; "
        "DROP DATABASE [" + d + "]; END;" for d in (db, log))
    drop_ses = (
        "SET NOCOUNT ON; DECLARE @d nvarchar(max) = N''; "
        "SELECT @d += N'DROP EVENT SESSION ' + QUOTENAME(s.name) + N' ON SERVER;' "
        "FROM sys.server_event_sessions AS s "
        "WHERE s.name LIKE N'%HumanEvents[_]%" + name + "%'; "
        "IF LEN(@d) > 0 EXECUTE sys.sp_executesql @d;"
    )

    def value(database, sql):
        return _f1039_objects(server, password, database, sql)

    def run(sql, database="master", timeout=180):
        out, err = _sqlcmd(server, password, "SET NOCOUNT ON; " + sql,
                           database=database, subprocess_timeout=timeout)
        return out + "\n" + err

    # a one-shot session name ends with the spid of the call that made it
    mine = ("EXISTS (SELECT 1 FROM sys.dm_exec_sessions AS es "
            "WHERE es.host_name = N'" + host + "' "
            "AND s.name LIKE N'HumanEvents[_]%[_]' + CONVERT(nvarchar(11), es.session_id))")

    def exists():
        return value("master",
                     "SELECT 'RESULT|v|' + CONVERT(varchar(11), COUNT(*)) "
                     "FROM sys.dm_xe_sessions AS s WHERE " + mine
                     + _F1039_EVENTS_ON + ";") not in (None, "0")

    def session(event_type, custom, extra=""):
        return run("EXECUTE dbo.sp_HumanEvents @event_type = N'" + event_type + "', "
                   "@keep_alive = 1, @database_name = N'" + db + "', "
                   "@custom_name = N'" + custom + "'" + extra + ";")

    def collector(event_type, extra=""):
        return _f1039_start(
            server, password,
            "SET NOCOUNT ON; EXECUTE dbo.sp_HumanEvents @event_type = N'" + event_type + "', "
            "@output_database_name = N'" + log + "', @output_schema_name = N'dbo'" + extra + ";",
            host)

    def count(table):
        v = value(log,
                  "IF OBJECT_ID(N'dbo." + table + "') IS NULL SELECT 'RESULT|v|-1' "
                  "ELSE EXECUTE (N'SELECT ''RESULT|v|'' + CONVERT(varchar(11), COUNT(*)) "
                  "FROM dbo." + table + ";');")
        return int(v) if v else -1

    def column_type(table, column):
        return value(log,
                     "SELECT 'RESULT|v|' + TYPE_NAME(c.system_type_id) FROM sys.columns AS c "
                     "WHERE c.object_id = OBJECT_ID(N'dbo." + table + "') "
                     "AND c.name = N'" + column + "';")

    def one_shot(params, work):
        """Start a one-shot sample, run work when its session takes events."""
        proc = _f1039_start(
            server, password,
            "SET NOCOUNT ON; EXECUTE dbo.sp_HumanEvents " + params + ", "
            "@database_name = N'" + db + "';",
            host)
        started = _f1039_wait(exists, 60, proc)
        limit = None
        if started:
            limit = value("master",
                          "SELECT 'RESULT|v|' + ISNULL(MAX(CONVERT(varchar(20), f.value)), 'none') "
                          "FROM sys.server_event_sessions AS s "
                          "JOIN sys.server_event_session_fields AS f "
                          "ON f.event_session_id = s.event_session_id "
                          "AND f.name = N'max_events_limit' "
                          "WHERE " + mine + ";") if "ring" in work[0] else None
            run(work[1], database=db)
        try:
            out, err = proc.communicate(timeout=180)
        except subprocess.TimeoutExpired:
            proc.kill()
            out, err = proc.communicate()
        return started, limit, (out + err).decode("utf-8", errors="replace")

    _sqlcmd(server, password, drop_ses)
    setup = run(drop_db + " CREATE DATABASE [" + db + "]; CREATE DATABASE [" + log + "];")
    R.check(G, "setup: scratch databases created", not find_sql_errors(setup),
            str(find_sql_errors(setup)))
    if find_sql_errors(setup):
        _sqlcmd(server, password, "SET NOCOUNT ON; " + drop_db)
        return

    try:
        setup = run(
            "CREATE TABLE dbo.big (id integer NOT NULL PRIMARY KEY, filler char(200) NOT NULL); "
            "INSERT dbo.big (id, filler) SELECT TOP (200000) "
            "ROW_NUMBER() OVER (ORDER BY (SELECT NULL)), CONVERT(char(36), NEWID()) "
            "FROM sys.all_columns AS a CROSS JOIN sys.all_columns AS b;", database=db)
        setup += run(
            "EXECUTE (N'CREATE PROCEDURE dbo.spin @n integer AS BEGIN SET NOCOUNT ON; "
            "DECLARE @i integer = 0, @x integer; WHILE @i < @n BEGIN "
            "SELECT TOP (1) @x = b.id FROM dbo.big AS b WHERE b.id = @i; SET @i += 1; END; END;');", database=db)
        R.check(G, "setup: load objects created", not find_sql_errors(setup),
                str(find_sql_errors(setup)))

        # ----- 1: no event limit, and a lost event is reported -------------
        # the smallest buffer that SQL Server takes grows with the CPUs: over 2.5 MB on 16
        started, limit, out = one_shot(
            "@event_type = N'query', @skip_plans = 1, @query_duration_ms = 0, "
            "@seconds_sample = 10, @max_memory_kb = 4096",
            ("ring", "EXECUTE dbo.spin @n = 20000;"))
        R.check(G, "1: one-shot ring buffer session has no event limit",
                started and limit == "0", "started=%s limit=%s" % (started, limit))
        R.check(G, "1: one-shot sample that lost events warns",
                "counts and totals are not complete" in out, out[-600:])

        # ----- 2: event_file returns the end of the sample -----------------
        started, _, out = one_shot(
            "@event_type = N'query', @target_output = N'event_file', "
            "@skip_plans = 1, @query_duration_ms = 0, @seconds_sample = 4",
            ("file", "DECLARE @late_event_marker bigint; "
                     "SELECT @late_event_marker = COUNT_BIG(*) FROM sys.all_columns AS a;"))
        R.check(G, "2: event_file sample shorter than the dispatch latency returns its events",
                started and "late_event_marker" in out, out[-600:])

        # ----- 3: a query with a plan on only some of its handles ----------
        # 12 small sorts and one large one share a query and plan hash. Only
        # the large one passes the memory filter, so only its handle has a plan.
        sorts = "".join(
            "EXECUTE (N'DECLARE @f char(200); SELECT @f = b.filler FROM dbo.big AS b "
            "WHERE b.id <= %d ORDER BY b.filler OPTION (MAXDOP 1);'); " % n
            for n in [1001, 1002, 1003, 1004, 1005, 1006, 170000,
                      1007, 1008, 1009, 1010, 1011, 1012])
        started, _, out = one_shot(
            "@event_type = N'query', @requested_memory_mb = 10, "
            "@query_duration_ms = 0, @seconds_sample = 20",
            ("file", sorts))
        R.check(G, "3: @requested_memory_mb returns the query that met it",
                started and "b.id <= 170000" in out, "started=%s %s" % (started, out[-600:]))

        # ----- 7: rates from elapsed time, on a view that already exists ---
        session("waits", name, ", @wait_duration_ms = 1000")
        run("EXECUTE (N'CREATE VIEW dbo.HumanEvents_WaitsByDatabase AS SELECT old_view = 1;');",
            database=log)
        proc = collector("waits")
        replaced = _f1039_wait(
            lambda: value(log,
                          "SELECT 'RESULT|v|' + CASE WHEN m.definition LIKE N'%waits_per_hour%' "
                          "THEN '1' ELSE '0' END FROM sys.sql_modules AS m "
                          "WHERE m.object_id = OBJECT_ID(N'dbo.HumanEvents_WaitsByDatabase');") == "1",
            90, proc)
        out = _f1039_stop(server, password, proc, host)
        R.check(G, "7: collector replaces an existing view", replaced, out[-600:])
        run("DELETE dbo." + ses_w + "; "
            "INSERT dbo." + ses_w + " (event_time, database_name, wait_type, duration_ms, signal_duration_ms) "
            "SELECT DATEADD(SECOND, CASE WHEN x.n = 600 THEN 120 ELSE 0 END, '20200101 10:59'), "
            "v.d, N'LCK_M_S', 1, 0 FROM (SELECT TOP (600) n = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) "
            "FROM sys.all_columns) AS x CROSS JOIN (VALUES (N'across_hour')) AS v(d); "
            "INSERT dbo." + ses_w + " (event_time, database_name, wait_type, duration_ms, signal_duration_ms) "
            "SELECT DATEADD(SECOND, CASE WHEN x.n = 600 THEN 3480 ELSE 0 END, '20200101 10:01'), "
            "v.d, N'LCK_M_S', 1, 0 FROM (SELECT TOP (600) n = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) "
            "FROM sys.all_columns) AS x CROSS JOIN (VALUES (N'within_hour')) AS v(d);", database=log)
        for d, hourly, daily in (("across_hour", "18000.00", "432000.00"),
                                 ("within_hour", "620.69", "14896.55")):
            got = value(log,
                        "SELECT 'RESULT|v|' + CONVERT(varchar(40), v.waits_per_hour) + '/' + "
                        "CONVERT(varchar(40), v.waits_per_day) FROM dbo.HumanEvents_WaitsByDatabase AS v "
                        "WHERE v.database_name = N'" + d + "';")
            R.check(G, "7: waits_per_hour and waits_per_day, %s" % d,
                    got == hourly + "/" + daily, "got %s" % got)

        # ----- 6: a session with a table, added to a running collector -----
        session("waits", name + "b", ", @wait_duration_ms = 1000")
        proc = collector("waits")
        made = _f1039_wait(lambda: count(ses_w2) >= 0, 90, proc)
        _f1039_stop(server, password, proc, host)
        run("DROP EVENT SESSION " + ses_w2 + " ON SERVER;")
        proc = collector("waits", ", @debug = 0")
        running = _f1039_wait(
            lambda: value("master",
                          "SELECT 'RESULT|v|' + CONVERT(varchar(11), COUNT(*)) "
                          "FROM sys.dm_exec_requests AS r JOIN sys.dm_exec_sessions AS s "
                          "ON s.session_id = r.session_id WHERE s.host_name = N'" + host + "' "
                          "AND r.wait_type = N'WAITFOR';") == "1", 90, proc)
        session("waits", name + "b", ", @wait_duration_ms = 1000")
        # several passes of the loop, each 5 seconds
        ended = _f1039_wait(lambda: proc.poll() is not None, 25)
        out = _f1039_stop(server, password, proc, host)
        R.check(G, "6: collector keeps running when such a session appears",
                made and running and not ended and "Msg 137" not in out,
                "made=%s running=%s ended=%s %s" % (made, running, ended, out[-600:]))
        run("DROP EVENT SESSION " + ses_w + " ON SERVER; DROP EVENT SESSION " + ses_w2 + " ON SERVER;")

        # ----- 1, keeper: one message when events are first lost -----------
        session("query", name, ", @skip_plans = 1, @query_duration_ms = 0")
        proc = collector("query")
        logged = _f1039_wait(lambda: count(ses_q) >= 0, 90, proc)
        run("EXECUTE dbo.spin @n = 10;", database=db)
        logged = logged and _f1039_wait(lambda: count(ses_q) > 0, 90, proc)
        for _ in range(2):
            before = count(ses_q)
            run("EXECUTE dbo.spin @n = 5000;", database=db)
            logged = logged and _f1039_wait(lambda: count(ses_q) > before, 90, proc)
        out = _f1039_stop(server, password, proc, host)
        R.check(G, "1: collector says once that a keeper session lost events",
                logged and out.count("lost events before they could be logged") == 1,
                "logged=%s count=%d %s" % (logged, out.count("lost events before"), out[-600:]))
        run("DROP EVENT SESSION " + ses_q + " ON SERVER;")

        # ----- 4 and 5: the two compiles tables ----------------------------
        if caps["param_events"]:
            base = ses_c
            param = ses_c + "_parameterization"
            session("compiles", name)

            def pass_of_collector(ready):
                p = collector("compiles")
                ok = _f1039_wait(ready, 90, p)
                return ok, _f1039_stop(server, password, p, host)

            both = lambda: count(base) >= 0 and count(param) >= 0
            ok, out = pass_of_collector(both)
            R.check(G, "4: both compiles tables created", ok, out[-600:])
            R.check(G, "5: new parameterization table has decimal compile times",
                    column_type(param, "compile_cpu_time_ms") == "decimal"
                    and column_type(param, "compile_duration_ms") == "decimal",
                    "types %s %s" % (column_type(param, "compile_cpu_time_ms"),
                                     column_type(param, "compile_duration_ms")))

            view_ok = lambda: value(log, "SELECT 'RESULT|v|' + CASE WHEN OBJECT_ID("
                                    "N'dbo.HumanEvents_Parameterization') IS NULL "
                                    "THEN '0' ELSE '1' END;") == "1"
            run("DROP VIEW IF EXISTS dbo.HumanEvents_Parameterization; DROP TABLE dbo." + param + ";",
                database=log)
            ok, out = pass_of_collector(lambda: count(param) >= 0 and view_ok())
            R.check(G, "4: base table only: parameterization table and view created",
                    ok and "Msg 208" not in out, out[-600:])

            run("DROP TABLE dbo." + base + ";", database=log)
            ok, out = pass_of_collector(both)
            R.check(G, "4: parameterization table only: base table created",
                    ok and "Msg 2714" not in out, out[-600:])

            run("ALTER TABLE dbo." + param + " ALTER COLUMN compile_cpu_time_ms bigint NULL; "
                "ALTER TABLE dbo." + param + " ALTER COLUMN compile_duration_ms bigint NULL; "
                "DELETE dbo." + param + "; "
                "INSERT dbo." + param + " (event_time, compile_cpu_time_ms, compile_duration_ms) "
                "VALUES (SYSDATETIME(), 7, 8);", database=log)
            ok, out = pass_of_collector(
                lambda: column_type(param, "compile_cpu_time_ms") == "decimal"
                and column_type(param, "compile_duration_ms") == "decimal")
            kept = value(log, "SELECT 'RESULT|v|' + CONVERT(varchar(11), COUNT(*)) FROM dbo." + param
                         + " AS p WHERE p.compile_cpu_time_ms = 7 AND p.compile_duration_ms = 8;")
            R.check(G, "5: bigint columns changed to decimal, rows kept",
                    ok and kept == "1", "ok=%s kept=%s %s" % (ok, kept, out[-600:]))
    finally:
        _sqlcmd(server, password, drop_ses)
        _sqlcmd(server, password, "SET NOCOUNT ON; " + drop_db)


def group_logging_views(server, password, R, caps):
    """Cases for issue #1047: which table each logging view reads when there is
    more than one keeper session of an event type.

    A view keeps the table it reads while that table exists. Otherwise it reads
    the session without a @custom_name, else the first by name.
    HumanEvents_Queries takes sessions that collect plans and
    HumanEvents_Queries_np ones that do not."""
    G = "LoggingViews"
    db = "fix_dd_1047_views"
    name = "fixdd1047"
    host = "he_views_test"
    w = "keeper_HumanEvents_waits"
    w_a = w + "_" + name + "a"
    w_b = w + "_" + name + "b"
    q = "keeper_HumanEvents_query"
    q_p = q + "_" + name + "p"
    q_n = q + "_" + name + "n"
    sessions = (w, w_a, w_b, q, q_p, q_n)
    waits = ("HumanEvents_WaitsByDatabase", "HumanEvents_WaitsByQueryAndDatabase",
             "HumanEvents_WaitsTotal")
    plans, no_plans = "HumanEvents_Queries", "HumanEvents_Queries_np"
    views = waits + (plans, no_plans)
    drop_db = (
        "IF DB_ID('" + db + "') IS NOT NULL BEGIN "
        "ALTER DATABASE [" + db + "] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; "
        "DROP DATABASE [" + db + "]; END;")

    def run(sql, database="master"):
        out, err = _sqlcmd(server, password, "SET NOCOUNT ON; " + sql, database=database)
        return out + "\n" + err

    def value(sql):
        return _f1039_objects(server, password, db, sql)

    def reads(view):
        return value(
            "SELECT 'RESULT|v|' + CASE COUNT(DISTINCT d.referenced_entity_name) "
            "WHEN 0 THEN 'none' WHEN 1 THEN MIN(d.referenced_entity_name) ELSE 'several' END "
            "FROM sys.sql_expression_dependencies AS d "
            "WHERE d.referencing_id = OBJECT_ID(N'dbo." + view + "') "
            "AND d.referenced_entity_name LIKE N'keeper%';")

    def stamp(view):
        return value("SELECT 'RESULT|v|' + ISNULL((SELECT CONVERT(varchar(30), v.modify_date, 121) "
                     "FROM sys.views AS v WHERE v.object_id = OBJECT_ID(N'dbo." + view + "')), 'none');")

    def stamps(names):
        return dict((v, stamp(v)) for v in names)

    def remade(before):
        return lambda: all(stamp(v) not in ("none", before[v]) for v in before)

    def reading(names, table):
        return lambda: all(reads(v) == table for v in names)

    def session(sname):
        parts = sname.split("_")
        custom = parts[3] if len(parts) > 3 else ""
        if parts[2] == "waits":
            extra = "@wait_duration_ms = 60000"
        else:
            extra = "@query_duration_ms = 60000, @skip_plans = " + ("1" if sname in no_plan_names else "0")
        out = run("EXECUTE dbo.sp_HumanEvents @event_type = N'" + parts[2] + "', "
                  "@keep_alive = 1, @database_name = N'" + db + "', "
                  "@custom_name = N'" + custom + "', " + extra + ";")
        R.check(G, "setup: session " + sname, not find_sql_errors(out), out[-400:])

    def drop(*names):
        run(" ".join(
            "IF EXISTS (SELECT 1 FROM sys.server_event_sessions WHERE name = N'" + n + "') "
            "DROP EVENT SESSION " + n + " ON SERVER;" for n in names))

    def drop_views():
        run(" ".join("DROP VIEW IF EXISTS dbo." + v + ";" for v in views), database=db)

    def reset():
        drop(*sessions)
        drop_views()
        run(" ".join("DROP TABLE IF EXISTS dbo." + t + ";" for t in sessions), database=db)
        del no_plan_names[:]

    def start():
        return _f1039_start(
            server, password,
            "SET NOCOUNT ON; EXECUTE dbo.sp_HumanEvents @event_type = N'waits', "
            "@output_database_name = N'" + db + "', @output_schema_name = N'dbo';",
            host)

    def stop(proc):
        return _f1039_stop(server, password, proc, host)

    def one_pass(ready):
        proc = start()
        ok = _f1039_wait(ready, 60, proc)
        return ok, stop(proc)

    def check_reads(label, names, table, ok=True, out=""):
        got = [reads(v) for v in names]
        R.check(G, label, ok and all(g == table for g in got),
                "ready=%s want %s got %s %s" % (ok, table, got, out[-600:]))

    def check_message(label, out, event, text):
        n = out.count("There is more than one " + event + " session")
        R.check(G, label, n == 1 and text in out, "messages=%d %s" % (n, out[-600:]))

    others = _f1039_objects(
        server, password, "master",
        "SELECT 'RESULT|v|' + CONVERT(varchar(11), COUNT(*)) FROM sys.server_event_sessions AS s "
        "WHERE s.name LIKE N'keeper[_]HumanEvents[_]%';")
    R.check(G, "setup: no other keeper session on the server", others == "0", "found %s" % others)
    if others != "0":
        return

    no_plan_names = []
    setup = run(drop_db + " CREATE DATABASE [" + db + "];")
    R.check(G, "setup: scratch database created", not find_sql_errors(setup),
            str(find_sql_errors(setup)))
    if find_sql_errors(setup):
        return

    try:
        # ----- one table per view: second session added while running -----
        for first, second, label in ((w, w_a, "plain first"), (w_a, w, "custom first")):
            reset()
            session(first)
            proc = start()
            ok = _f1039_wait(reading(waits, first), 60, proc)
            before = stamps(waits)
            session(second)
            ok = ok and _f1039_wait(remade(before), 60, proc)
            # several more passes, to see that the message is not repeated
            time.sleep(12)
            out = stop(proc)
            check_reads("%s, second added while running: views stay" % label, waits, first, ok, out)
            check_message("%s, second added while running: one message names the table" % label,
                          out, "waits", "The views read [dbo].[" + first + "].")
            ok, out = one_pass(remade(stamps(waits)))
            check_reads("%s: views stay after a restart" % label, waits, first, ok, out)
            check_message("%s: restart says which table" % label,
                          out, "waits", "The views read [dbo].[" + first + "].")

        # ----- both sessions there when the views are first made ----------
        drop_views()
        ok, out = one_pass(reading(waits, w))
        check_reads("both at start: views read the plain name", waits, w, ok, out)

        reset()
        session(w_b)
        session(w_a)
        ok, out = one_pass(reading(waits, w_a))
        check_reads("no plain name: views read the first by name", waits, w_a, ok, out)

        # ----- the table a view reads is gone -----------------------------
        drop(w_a)
        run("DROP TABLE dbo." + w_a + ";", database=db)
        ok, out = one_pass(reading(waits, w_b))
        check_reads("table gone: views choose again", waits, w_b, ok, out)

        # ----- upgrade: old text, table name without brackets -------------
        session(w)
        one_pass(reading(waits, w_b))
        for v in waits:
            run("EXECUTE (N'ALTER VIEW dbo." + v + " AS SELECT old_view = 1 FROM [dbo]." + w_b + ";');",
                database=db)
        ok, out = one_pass(lambda: all(value(
            "SELECT 'RESULT|v|' + CASE WHEN OBJECT_DEFINITION(OBJECT_ID(N'dbo." + v + "')) "
            "LIKE N'%old[_]view%' THEN '0' ELSE '1' END;") == "1" for v in waits))
        check_reads("old view: new text, same table", waits, w_b, ok, out)

        # ----- Queries views: plans and no plans --------------------------
        for first, second, label in ((q_n, q_p, "no plans first"), (q_p, q_n, "plans first")):
            reset()
            no_plan_names.append(q_n)
            first_view, second_view = (no_plans, plans) if first == q_n else (plans, no_plans)
            session(first)
            proc = start()
            ok = _f1039_wait(reading((first_view,), first), 60, proc)
            none_yet = stamp(second_view) == "none"
            session(second)
            ok = ok and _f1039_wait(reading((second_view,), second), 60, proc)
            out = stop(proc)
            check_reads("%s: HumanEvents_Queries reads the plans session" % label,
                        (plans,), q_p, ok and none_yet, out)
            check_reads("%s: HumanEvents_Queries_np reads the other one" % label,
                        (no_plans,), q_n, ok, out)
            check_message("%s: one message names both tables" % label, out, "queries",
                          "HumanEvents_Queries reads [dbo].[" + q_p + "].")
            ok, out = one_pass(remade(stamps((plans, no_plans))))
            check_reads("%s: restart keeps the plans view" % label, (plans,), q_p, ok, out)
            check_reads("%s: restart keeps the other view" % label, (no_plans,), q_n, ok, out)

        drop_views()
        ok, out = one_pass(lambda: reads(plans) == q_p and reads(no_plans) == q_n)
        check_reads("both query sessions at start: plans", (plans,), q_p, ok, out)
        check_reads("both query sessions at start: no plans", (no_plans,), q_n, ok, out)

        for plain_has_plans in (True, False):
            reset()
            if plain_has_plans:
                no_plan_names.append(q_n)
                other, want_plans, want_np = (q_p, q_n), q, q_n
            else:
                no_plan_names.extend((q, q_n))
                other, want_plans, want_np = (q_n, q_p), q_p, q
            for sname in other + (q,):
                session(sname)
            ok, out = one_pass(lambda: reads(plans) == want_plans and reads(no_plans) == want_np)
            label = "plain name %s plans" % ("with" if plain_has_plans else "without")
            check_reads(label + ": HumanEvents_Queries", (plans,), want_plans, ok, out)
            check_reads(label + ": HumanEvents_Queries_np", (no_plans,), want_np, ok, out)

        # ----- views an older version left on the other kind of session ---
        run("EXECUTE (N'ALTER VIEW dbo." + plans + " AS SELECT old_view = 1 FROM [dbo]." + q + ";'); "
            "EXECUTE (N'ALTER VIEW dbo." + no_plans + " AS SELECT old_view = 1 FROM [dbo]." + q_p + ";');",
            database=db)
        ok, out = one_pass(lambda: reads(plans) == q_p and reads(no_plans) == q)
        check_reads("wrong kind: HumanEvents_Queries moves to plans", (plans,), q_p, ok, out)
        check_reads("wrong kind: HumanEvents_Queries_np moves off them", (no_plans,), q, ok, out)
    finally:
        drop(*sessions)
        run(drop_db)


def group_startup(server, password, R, caps):
    """How a run starts, reads its settings and cleans up (issue 1061)."""
    def sql(text, database="master"):
        out, err = _sqlcmd(server, password, "SET NOCOUNT ON; " + text, database=database)
        return out + "\n" + err

    def check(name, cond, detail=""):
        R.check("Startup", name, cond, detail[-600:])

    def done(p):
        out, err = p.communicate(timeout=90)
        return (out + err).decode("utf-8", errors="replace")

    exists = ("SELECT line = 'RESULT|%s|' + CONVERT(varchar(20), ISNULL(MAX(s.event_session_id), 0)) "
              "FROM sys.server_event_sessions AS s WHERE s.name = N'%s';")

    def session_id(name):
        m = re.search(r"RESULT\|id\|(\d+)", sql(exists % ("id", name)))
        return int(m.group(1)) if m else -1

    # a small buffer: six of the default 100 MB don't fit on a server with 1 GB
    sample = ("EXECUTE dbo.sp_HumanEvents @event_type = N'compiles', @seconds_sample = 1, "
              "@max_memory_kb = 10240; SELECT 'B_DONE';")
    sweep_he_sessions(server, password)

    # The caller's input buffer does not name the procedure, as with a wrapper.
    first = _sqlcmd_popen(server, password,
                          "SET NOCOUNT ON; DECLARE @p sysname = N'dbo.sp_Human' + N'Events'; "
                          "EXECUTE @p @event_type = N'waits', @seconds_sample = 8; SELECT 'A_DONE';")
    time.sleep(4)
    b = sql(sample)
    a = done(first)
    check("a second run leaves a sample started through another caller alone",
          "A_DONE" in a and "Msg " not in a and "B_DONE" in b, a + b)

    runs = [_sqlcmd_popen(server, password, "SET NOCOUNT ON; " + sample) for _ in range(6)]
    outs = [done(p) for p in runs]
    check("6 runs started at the same moment do not drop each other's sessions",
          all("B_DONE" in o and "Msg " not in o for o in outs),
          "".join(o for o in outs if "Msg " in o))

    # One connection: a session made by an earlier batch is an orphan (the spid
    # was reused), one made by the batch that is still running is not.
    old = "HumanEvents_waits_cccccccccccccccccccccccccccccccc_"
    live = "HumanEvents_waits_dddddddddddddddddddddddddddddddd_"
    make = ("DECLARE @s nvarchar(max) = N'CREATE EVENT SESSION %s' + CONVERT(nvarchar(11), @@SPID) + "
            "N' ON SERVER ADD EVENT sqlos.wait_info ADD TARGET package0.ring_buffer; "
            "ALTER EVENT SESSION %s' + CONVERT(nvarchar(11), @@SPID) + N' ON SERVER STATE = START;'; "
            "EXECUTE (@s);")
    holder = subprocess.Popen(
        _sqlcmd_prefix() + ["-S", server, "-U", "sa", "-P", password, "-d", "master"],
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    holder.stdin.write((make % (old, old) + " WAITFOR DELAY '00:00:02';\nGO\n" +
                        make % (live, live) + " WAITFOR DELAY '00:00:15';\nGO\n").encode())
    holder.stdin.close()
    holder.stdin = None
    listing = "SELECT s.name FROM sys.server_event_sessions AS s WHERE s.name LIKE N'HumanEvents[_]%';"
    names = ""
    for _ in range(30):
        names = sql(listing)
        if live in names:
            break
        time.sleep(0.5)
    made = old in names and live in names
    b = sql(sample)
    names = sql(listing)
    detail = "made=%s after: %s B: %s holder: %s" % (made, names, b, done(holder))
    check("a session is dropped when its spid now runs a later request", made and old not in names, detail)
    check("a session is kept while the request that made it is running", made and live in names, detail)
    sweep_he_sessions(server, password)

    keep = "EXECUTE dbo.sp_HumanEvents @event_type = N'waits', @keep_alive = 1"
    sql(keep + ";")
    before = session_id("keeper_HumanEvents_waits")
    o = sql(keep + ", @max_memory_kb = 512;")
    after = session_id("keeper_HumanEvents_waits")
    check("a definition CREATE EVENT SESSION refuses leaves the keeper session in place",
          "25632" in o and before > 0 and after == before, "before=%s after=%s %s" % (before, after, o))
    sweep_he_sessions(server, password)

    o = sql("DECLARE @t datetime2 = SYSDATETIME(); "
            "EXECUTE dbo.sp_HumanEvents @event_type = N'waits', @seconds_sample = NULL, @sample_divisor = NULL, "
            "@session_id = N'sample', @target_output = NULL, @max_memory_kb = NULL, @keep_alive = NULL; "
            "SELECT 'MS=' + CONVERT(varchar(11), DATEDIFF(MILLISECOND, @t, SYSDATETIME()));")
    m = re.search(r"MS=(\d+)", o)
    check("NULL settings get their defaults", "Msg " not in o and m is not None and int(m.group(1)) >= 9500, o)

    for name, args in (("a trailing space in @event_type", "@event_type = N'waits '"),
                       ("the largest @requested_memory_mb", "@requested_memory_mb = 2147483647")):
        o = sql("EXECUTE dbo.sp_HumanEvents " + args + ", @seconds_sample = 1; SELECT 'OK_DONE';")
        check(name + " runs", "OK_DONE" in o and "Msg " not in o, o)

    o = sql("EXECUTE dbo.sp_HumanEvents @output_schema_name = N'nope';")
    check("a schema without a database gets the written message",
          "@output_database_name can" in o and "Msg 1038" not in o, o)

    schema = u"\u0416\u0443\u043a"
    sql(u"IF SCHEMA_ID(N'%s') IS NULL EXECUTE (N'CREATE SCHEMA [%s];');" % (schema, schema), "tempdb")
    o = sql(u"EXECUTE dbo.sp_HumanEvents @output_database_name = N'tempdb', "
            u"@output_schema_name = N'%s', @cleanup = 1; SELECT 'OK_DONE';" % schema)
    check("an output schema outside the code page is found", "OK_DONE" in o and "Msg " not in o, o)
    sql(u"DROP SCHEMA [%s];" % schema, "tempdb")

    # Two different waits from another connection: two rows by query.
    load = _sqlcmd_popen(server, password,
                         "SET NOCOUNT ON; WAITFOR DELAY '00:00:02'; WAITFOR DELAY '00:00:01'; "
                         "EXEC (N'WAITFOR DELAY ''00:00:01'';');")
    o = sql("SET ROWCOUNT 1; EXECUTE dbo.sp_HumanEvents @event_type = N'waits', @wait_type = N'WAITFOR', "
            "@wait_duration_ms = 100, @seconds_sample = 5;")
    done(load)
    check("the caller's SET ROWCOUNT does not cut the results",
          o.count("total waits by query and database") >= 2, o)

    # .xel files: none left after a sample, or after a sample that fails.
    count = ("DECLARE @e nvarchar(4000) = CONVERT(nvarchar(4000), SERVERPROPERTY('ErrorLogFileName')), @n bigint = 0; "
             "IF OBJECT_ID(N'sys.dm_os_enumerate_filesystem') IS NOT NULL "
             "BEGIN SET @e = LEFT(@e, LEN(@e) - CHARINDEX(N'\\', REPLACE(REVERSE(@e), N'/', N'\\')) + 1); "
             "EXEC sys.sp_executesql N'SELECT @n = COUNT_BIG(*) FROM "
             "sys.dm_os_enumerate_filesystem(@e, N''HumanEvents_waits_*.xel'');', "
             "N'@e nvarchar(4000), @n bigint OUTPUT', @e, @n OUTPUT; END; "
             "SELECT 'FILES=' + CONVERT(varchar(11), @n);")

    def files():
        m = re.search(r"FILES=(\d+)", sql(count))
        return int(m.group(1)) if m else -1

    event_file = "EXECUTE dbo.sp_HumanEvents @event_type = N'waits', @target_output = N'event_file', @seconds_sample = %d"
    if caps["v"] >= 14:
        start = files()
        o = sql(event_file % 1 + ";")
        check("an event_file sample deletes its files", files() == start and "Msg " not in o, o)

        start = files()
        p = _sqlcmd_popen(server, password, "SET NOCOUNT ON; " + event_file % 6 + ";")
        time.sleep(3)
        sweep_he_sessions(server, password)
        o = done(p)
        check("an event_file sample that fails deletes its files", "15151" in o and files() == start, o)

    low = ("IF SUSER_ID(N'he_low_1061') IS NULL BEGIN DECLARE @c nvarchar(400) = "
           "N'CREATE LOGIN he_low_1061 WITH PASSWORD = ''aA1!' + CONVERT(nvarchar(36), NEWID()) + N''';'; "
           "EXECUTE (@c); END; GRANT VIEW SERVER STATE TO he_low_1061; GRANT ALTER ANY EVENT SESSION TO he_low_1061; "
           "IF USER_ID(N'he_low_1061') IS NULL CREATE USER he_low_1061 FOR LOGIN he_low_1061; "
           "GRANT EXECUTE ON dbo.sp_HumanEvents TO he_low_1061;")
    sql(low)
    o = sql("EXECUTE AS LOGIN = N'he_low_1061'; " + event_file % 1 + "; REVERT;")
    check("a caller without sysadmin is told which files stay",
          "left behind" in o and "Permission denied" not in o, o)
    sql("DROP USER he_low_1061; DROP LOGIN he_low_1061;")

    # The installer, the way the README runs it (:r paths work on Linux too).
    db = "he_install_1061"
    drop = "IF DB_ID(N'%s') IS NOT NULL BEGIN ALTER DATABASE %s SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE %s; END;" % (db, db, db)
    sql(drop + " CREATE DATABASE " + db + ";")
    folder = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
    r = subprocess.run(
        _sqlcmd_prefix() + ["-S", server, "-U", "sa", "-P", password, "-b",
                            "-i", "./install-human-events.sql", "-v", "TargetDB=" + db],
        cwd=folder, capture_output=True, timeout=120)
    o = (r.stdout + r.stderr).decode("utf-8", errors="replace")
    check("install-human-events.sql installs both procedures",
          r.returncode == 0 and o.count("has been successfully installed") == 2, o)
    sql(drop)
    sweep_he_sessions(server, password)


# the database that holds the sp_HumanEvents the QuerySamples and SampleAttribution groups run
QS_PROC_DB = "master"


def _qs_parse(text):
    """The query rows and the prepared-statement RPC rows of one sample, which
    sqlcmd prints with ^ between the columns."""
    rows, rpc = [], []
    for line in text.splitlines():
        c = line.split("^")
        if "<?statement_text" in line and len(c) > 25:
            rows.append({
                "database": c[1], "object": c[2], "statement": c[3], "plan": c[5],
                "executions": c[6], "total_cpu": c[7], "total_rows": c[23],
                "avg_rows": c[24],
            })
        elif len(c) > 4 and c[1] == "rpc_completed" and c[4].startswith("<?statement "):
            # a prepare's statement has line breaks, so only its start is here
            rpc.append({"object": c[3], "statement": c[4]})
    return rows, rpc


def _qs_rpc(server, password, database, host, calls):
    """Real RPC calls, which sqlcmd can't make."""
    import pyodbc
    conn = pyodbc.connect(
        "DRIVER={ODBC Driver 17 for SQL Server};SERVER=%s;DATABASE=%s;UID=sa;PWD=%s;WSID=%s"
        % (server, database, password, host), autocommit=True)
    try:
        calls(conn)
    finally:
        conn.close()


def group_query_samples(server, password, R, caps):
    """Query samples, issue #1058: a plan too deep for xml, one row per database
    and object, statements without a plan, events without a query hash,
    @object_name without plans, the prepared-statement RPC list, avg_rows and
    the memory sort orders without plans. The RPC cases need pyodbc and an ODBC
    driver, and are left out without them."""
    G = "QuerySamples"
    proc_db = QS_PROC_DB
    db = "sp_HumanEvents_test_qs"
    db2 = db + "_b"
    log = db + "_log"
    host = "he_qs_sampler"
    work_host = "he_qs_work"
    try:
        import pyodbc
        have_rpc = "ODBC Driver 17 for SQL Server" in pyodbc.drivers()
    except ImportError:
        have_rpc = False

    drop = " ".join(
        "IF DB_ID(N'" + d + "') IS NOT NULL BEGIN "
        "ALTER DATABASE [" + d + "] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; "
        "DROP DATABASE [" + d + "]; END;" for d in (db, db2, log))

    def run(sql, database="master"):
        out, err = _sqlcmd(server, password, "SET NOCOUNT ON; " + sql, database=database)
        return out + "\n" + err

    run(drop)
    run("CREATE DATABASE [%s]; CREATE DATABASE [%s]; CREATE DATABASE [%s];" % (db, db2, log))
    for d in (db, db2):
        run("CREATE TABLE dbo.t (id integer NOT NULL, x integer NULL); "
            "INSERT dbo.t (id, x) VALUES (1, 1), (2, 2), (3, 3);", d)
    same = "PROCEDURE dbo.usp_same AS SELECT COUNT_BIG(*) AS n FROM dbo.t AS t WHERE t.id > 0"
    run("CREATE TABLE dbo.t_trig (id integer NOT NULL);", db)
    for d, sql in (
        (db, "CREATE " + same), (db2, "CREATE " + same), (db, "CREATE SCHEMA s2;"),
        (db, "CREATE " + same.replace("dbo.usp_same", "s2.usp_same")),
        (db, "CREATE PROCEDURE dbo.usp_dyn AS EXECUTE sys.sp_executesql N'SELECT SUM(t.x) AS s FROM dbo.t AS t'"),
        (db, "CREATE PROCEDURE dbo.usp_rows @n integer AS SELECT t.id FROM dbo.t AS t WHERE t.id <= @n"),
        (db, "CREATE PROCEDURE dbo.usp_executeAll AS SELECT MAX(t.x) AS m FROM dbo.t AS t"),
        (db, "CREATE PROCEDURE dbo.usp_sleep AS WAITFOR DELAY '00:00:03'"),
        (db, "CREATE TRIGGER dbo.t_trig_slow ON dbo.t_trig AFTER INSERT AS BEGIN SET NOCOUNT ON; "
             "DECLARE @n bigint; SELECT @n = COUNT_BIG(*) FROM dbo.t AS t; WAITFOR DELAY '00:00:00.700'; END"),
    ):
        run("EXECUTE (N'" + _esc(sql) + "');", d)

    # 61 tables in a loop join make a plan nested deeper than 128 levels
    deep = ("SELECT COUNT_BIG(*) AS deep_join FROM dbo.t AS t1 " +
            " ".join("JOIN dbo.t AS t%d ON t%d.id = t1.id" % (i, i) for i in range(2, 62)) +
            " OPTION (LOOP JOIN, FORCE ORDER);")
    adhoc = "SELECT COUNT_BIG(*) AS adhoc_q FROM dbo.t AS t WHERE t.x > 0;"
    cursor = ("DECLARE @i integer; DECLARE cu CURSOR LOCAL STATIC FOR SELECT t.id FROM dbo.t AS t; "
              "OPEN cu; FETCH NEXT FROM cu INTO @i; CLOSE cu; DEALLOCATE cu;")
    workload = [
        (db, deep), (db, adhoc), (db, "EXECUTE dbo.usp_same;"),
        (db2, "EXECUTE dbo.usp_same; EXECUTE dbo.usp_same;"),
        (db, "EXECUTE s2.usp_same;"), (db, "EXECUTE dbo.usp_dyn; EXECUTE (N'SELECT MIN(t.x) AS exec_q FROM dbo.t AS t');"),
        (db, "EXECUTE dbo.usp_rows 3;"),
        (db, "EXECUTE dbo.usp_rows 1; EXECUTE dbo.usp_rows 2; EXECUTE dbo.usp_rows 2;"),
        (db, cursor), (db, "WAITFOR DELAY '00:00:00.100';"),
    ]

    def work(batches):
        for d, sql in batches:
            _sqlcmd_as(d, sql)

    def _sqlcmd_as(d, sql):
        cmd = _sqlcmd_prefix() + [
            "-S", server, "-U", "sa", "-P", password, "-d", d,
            "-H", work_host, "-Q", "SET NOCOUNT ON; " + sql]
        subprocess.run(cmd, capture_output=True, timeout=60)

    # compile and create statistics first, so that neither is part of a sample
    work(workload)

    def session_up():
        return _f1039_objects(
            server, password, "master",
            "SELECT 'RESULT|v|' + CONVERT(varchar(11), COUNT(*)) FROM sys.dm_xe_sessions AS s "
            "WHERE EXISTS (SELECT 1 FROM sys.dm_exec_sessions AS es WHERE es.host_name = N'" + host + "' "
            "AND s.name LIKE N'HumanEvents[_]%[_]' + CONVERT(nvarchar(11), es.session_id));") not in (None, "0")

    def sample(params, job, database="master", seconds=6):
        cmd = _sqlcmd_prefix() + [
            "-S", server, "-U", "sa", "-P", password, "-d", database,
            "-W", "-h", "-1", "-y", "0", "-s", "^", "-w", "65535", "-H", host, "-t", "150", "-Q",
            "SET NOCOUNT ON; EXECUTE " + proc_db + ".dbo.sp_HumanEvents @seconds_sample = %d, "
            % seconds + params + ";"]
        proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        if _f1039_wait(session_up, 60, proc):
            time.sleep(1)  # the session is listed before its events are on
            job()
        try:
            out, err = proc.communicate(timeout=180)
        except subprocess.TimeoutExpired:
            proc.kill()
            out, err = proc.communicate()
        text = (out + err).decode("utf-8", errors="replace")
        rows, rpc = _qs_parse(text)
        return rows, rpc, text

    def find(rows, needle, **more):
        return [r for r in rows if needle in r["statement"]
                and all(r[k] == v for k, v in more.items())]

    def detail(rows, text):
        errors = find_sql_errors(text)
        return "%s rows=%s" % (errors[:2], [
            (r["database"][-4:], r["object"], r["executions"], r["statement"][17:50]) for r in rows])

    mine = "@client_hostname = N'" + work_host + "'"
    same_text = "COUNT_BIG(*) AS n FROM"

    def grouped(label, rows, text):
        got = sorted((r["database"], r["object"], r["executions"]) for r in find(rows, same_text))
        want = sorted([(db, "usp_same", "1"), (db, "usp_same", "1"), (db2, "usp_same", "2")])
        R.check(G, label + ": one row per database and schema of the same procedure",
                got == want, detail(rows, text))
        for name, needle in (("ad hoc query", "AS adhoc_q"), ("dynamic SQL in a procedure", "SUM(t.x) AS s"),
                             ("EXECUTE (N'...') statement", "AS exec_q")):
            found = [r for r in find(rows, needle) if "EXECUTE (" not in r["statement"]]
            R.check(G, label + ": the object name of the " + name + " is NULL",
                    [r["object"] for r in found] == ["NULL"], detail(rows, text))
            R.check(G, label + ": one row for the " + name + ", 1 execution",
                    [r["executions"] for r in found] == ["1"], detail(rows, text))

    # ----- plans --------------------------------------------------------
    rows, _, text = sample("@query_duration_ms = 0, " + mine, lambda: work(workload))
    R.check(G, "a plan nested too deep for xml doesn't lose the sample",
            "Msg 6335" not in text and len(find(rows, "AS adhoc_q")) == 1, detail(rows, text))
    R.check(G, "the skipped events are counted and @skip_plans = 1 is named",
            re.search(r"skipped [1-9]\d* events .*@skip_plans = 1", text) is not None,
            text[-600:])
    R.check(G, "the statement with the deep plan is returned with a NULL plan",
            [r["plan"] for r in find(rows, "AS deep_join")] == ["NULL"], detail(rows, text))
    grouped("plans", rows, text)
    found = find(rows, "t.id <= @n")
    R.check(G, "avg_rows keeps its decimals (rows of 3, 1, 2, 2 give 2)",
            [(r["executions"], r["total_rows"], float(r["avg_rows"])) for r in found]
            == [("4", "8", 2.0)] and "." in found[0]["avg_rows"], str(found[:1])[:300])
    R.check(G, "events without a query hash are counted in a message",
            re.search(r"[1-9]\d* statements and RPC calls .* had no query hash", text) is not None,
            text[-600:])

    rows, _, text = sample("@query_duration_ms = 0, " + mine, lambda: work([(db, "EXECUTE dbo.usp_same;")]))
    R.check(G, "a procedure call alone gives no message about events without a query hash",
            len(find(rows, same_text)) == 1 and "had no query hash" not in text, text[-600:])

    # ----- a statement whose plan event is under the duration floor ------
    insert = [(db, "INSERT dbo.t_trig (id) VALUES (1);")]
    work(insert)
    rows, _, text = sample(mine, lambda: work(insert))
    R.check(G, "a statement that is slow only through its trigger is returned, plan NULL",
            [(r["plan"], r["executions"]) for r in find(rows, "INSERT dbo.t_trig")] == [("NULL", "1")],
            detail(rows, text))
    rows, _, text = sample(mine + ", @requested_memory_mb = 1", lambda: work(insert))
    R.check(G, "@requested_memory_mb still asks for a plan",
            not find(rows, "INSERT dbo.t_trig") and not find_sql_errors(text), detail(rows, text))

    # ----- @skip_plans = 1 -----------------------------------------------
    rows, _, text = sample("@query_duration_ms = 0, @skip_plans = 1, @query_sort_order = N'avg memory', " + mine,
                           lambda: work(workload + insert))
    grouped("skip plans", rows, text)
    R.check(G, "skip plans: one row for the trigger's statement, 1 execution",
            [(r["object"], r["executions"]) for r in find(rows, "SELECT @n = COUNT_BIG")]
            == [("t_trig_slow", "1")], detail(rows, text))
    cpu = [float(r["total_cpu"]) / int(r["executions"]) for r in rows]
    R.check(G, "avg memory without plans warns and sorts by avg cpu",
            "needs actual plans" in text and len(cpu) > 3 and cpu == sorted(cpu, reverse=True),
            str(cpu[:8]))

    rows, _, text = sample(
        "@query_duration_ms = 0, @skip_plans = 1, @object_name = N'[dbo].[usp_same]', " + mine,
        lambda: work(workload))
    R.check(G, "@object_name in brackets with @skip_plans = 1 returns the procedure and no ad hoc query",
            len(rows) == 3 and {r["object"] for r in rows} == {"usp_same"}, detail(rows, text))

    # ----- real RPC calls -------------------------------------------------
    if have_rpc:
        def rpc_calls(conn):
            cur = conn.cursor()
            cur.execute("{CALL dbo.usp_executeAll}").fetchall()
            cur.execute("{CALL dbo.usp_same}").fetchall()
            many = conn.cursor()
            many.fast_executemany = True
            many.executemany("UPDATE dbo.t SET x = x /* sp_executesql */ WHERE id = ?;", [(1,), (2,)])
            conn.timeout = 1
            try:
                conn.cursor().execute("{CALL dbo.usp_sleep}")
            except pyodbc.Error:
                pass

        rows, rpc, text = sample(
            "@query_duration_ms = 0, @keep_prepare_rpc = 1, " + mine,
            lambda: _qs_rpc(server, password, db, work_host, rpc_calls), seconds=8)
        objects = [r["object"] for r in rpc]
        R.check(G, "@keep_prepare_rpc lists sp_prepare and sp_execute, not usp_executeAll",
                "sp_prepare" in objects and objects.count("sp_execute") == 2
                and "usp_executeAll" not in objects, str(objects))
        # the call that timed out, maybe the WAITFOR in it, and a SET that was slow
        R.check(G, "only the RPC call that timed out is counted as without a query hash",
                re.search(r"(?<!\d)[1-3] statements and RPC calls .* had no query hash", text) is not None,
                str(re.findall(r".*had no query hash.*", text))[:300])
        R.check(G, "a procedure called by RPC gives one row, 1 execution",
                [r["executions"] for r in find(rows, same_text)] == ["1"], detail(rows, text))
    else:
        print("QuerySamples: pyodbc or ODBC Driver 17 is missing, RPC cases left out.")

    # ----- a deep plan, logged to a table ---------------------------------
    name = "fixdd1058"
    ses = "keeper_HumanEvents_query_" + name
    run("EXECUTE " + proc_db + ".dbo.sp_HumanEvents @event_type = N'query', @keep_alive = 1, "
        "@query_duration_ms = 0, @client_hostname = N'" + work_host + "', @custom_name = N'" + name + "';")
    collector = _f1039_start(
        server, password,
        "SET NOCOUNT ON; EXECUTE " + proc_db + ".dbo.sp_HumanEvents @output_database_name = N'" + log + "', "
        "@output_schema_name = N'dbo';", host)

    def logged(where):
        return _f1039_objects(
            server, password, log,
            "IF OBJECT_ID(N'dbo." + ses + "') IS NULL SELECT 'RESULT|v|-1' ELSE EXECUTE (N'SELECT "
            "''RESULT|v|'' + CONVERT(varchar(11), COUNT(*)) FROM dbo." + ses + " AS k WHERE " + where + ";');")

    _f1039_wait(lambda: logged("1 = 1") != "-1", 60, collector)
    work([(db, deep), (db, adhoc)])
    arrived = _f1039_wait(
        lambda: logged("k.statement LIKE N''%AS adhoc[_]q%''") not in ("-1", "0"), 60, collector)
    labeled = logged("k.object_name = N''Dynamic SQL''")
    R.check(G, "no logged statement has the object name Dynamic SQL", labeled == "0", str(labeled))
    out = _f1039_stop(server, password, collector, host)
    R.check(G, "logging goes on past a plan too deep for xml",
            arrived and "Msg 6335" not in out, out[-400:])
    R.check(G, "logging says once that events were skipped",
            out.count("They are not logged") == 1, out[-600:])
    run("EXECUTE " + proc_db + ".dbo.sp_HumanEvents @cleanup = 1, @output_database_name = N'" + log + "', "
        "@output_schema_name = N'dbo';")
    run("IF EXISTS (SELECT 1 FROM sys.server_event_sessions WHERE name = N'" + ses + "') "
        "DROP EVENT SESSION " + ses + " ON SERVER;")
    run(drop)


def group_query_sample_messages(server, password, R, caps):
    """Query samples, issues #1201 and #1202: the plan is kept apart from the
    rest of its event, an unknown sort order falls back to cpu, no NULL
    aggregate warning, and what the dropped events warnings say."""
    G = "QuerySampleMessages"
    db = "sp_HumanEvents_test_1202"
    host = "he_1202_test"
    work_host = "he_1202_work"
    null_warning = "Null value is eliminated"
    drop = ("SET NOCOUNT ON; IF DB_ID(N'" + db + "') IS NOT NULL BEGIN "
            "ALTER DATABASE [" + db + "] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; "
            "DROP DATABASE [" + db + "]; END;")

    def session_up():
        return _f1039_objects(
            server, password, "master",
            "SELECT 'RESULT|v|' + CONVERT(varchar(11), COUNT(*)) FROM sys.dm_xe_sessions AS s "
            "WHERE EXISTS (SELECT 1 FROM sys.dm_exec_sessions AS es WHERE es.host_name = N'" + host + "' "
            "AND s.name LIKE N'HumanEvents[_]%[_]' + CONVERT(nvarchar(11), es.session_id));") not in (None, "0")

    def sample(params, sql):
        """The rows and the whole output of one sample of sql."""
        args = _sqlcmd_prefix() + ["-S", server, "-U", "sa", "-P", password]
        proc = subprocess.Popen(
            args + ["-d", "master", "-W", "-h", "-1", "-y", "0", "-s", "^", "-w", "65535",
                    "-H", host, "-t", "150", "-Q",
                    "SET NOCOUNT ON; EXECUTE dbo.sp_HumanEvents @event_type = N'query', "
                    "@query_duration_ms = 0, @seconds_sample = 8, "
                    "@client_hostname = N'" + work_host + "', " + params + ";"],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        if _f1039_wait(session_up, 60, proc):
            time.sleep(1)  # the session is listed before its events are on
            subprocess.run(args + ["-d", db, "-H", work_host, "-Q", "SET NOCOUNT ON; " + sql],
                           capture_output=True, timeout=60)
        try:
            out, err = proc.communicate(timeout=180)
        except subprocess.TimeoutExpired:
            proc.kill()
            out, err = proc.communicate()
        text = (out + err).decode("utf-8", errors="replace")
        return _qs_parse(text)[0], text

    def warnings(text):
        return [line for line in text.splitlines() if line.startswith("Warning: ")]

    def union_all(branches):
        return ("DECLARE @s nvarchar(max) = N'', @i integer = 1; WHILE @i <= %d "
                "SELECT @s += CASE WHEN @i > 1 THEN N' UNION ALL ' ELSE N'' END + "
                "N'SELECT o.object_id FROM sys.objects AS o WHERE o.object_id > ' + RTRIM(@i), @i += 1; "
                "SET @s = N'SELECT big_plan = COUNT_BIG(*) INTO #x FROM (' + @s + N') AS x OPTION (RECOMPILE);'; "
                "EXECUTE sys.sp_executesql @s;" % branches)

    # more bytes than any buffer of a 4 MB session, with no plan involved
    long_text = ("DECLARE @s nvarchar(max) = N'SELECT long_text = COUNT_BIG(*) /*' + "
                 "REPLICATE(CONVERT(nvarchar(max), N'x'), 3000000) + N'*/ FROM dbo.t AS t;'; EXECUTE (@s);")

    _sqlcmd(server, password, drop)
    out, err = _sqlcmd(server, password, "CREATE DATABASE [" + db + "];")
    R.check(G, "setup: scratch database created", not find_sql_errors(out + err), (out + err)[:300])
    try:
        out, err = _sqlcmd(
            server, password,
            "SET NOCOUNT ON; CREATE TABLE dbo.t (id integer NOT NULL); INSERT dbo.t (id) "
            "SELECT TOP (50000) ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) "
            "FROM sys.all_columns AS a CROSS JOIN sys.all_columns AS b;", database=db)
        R.check(G, "setup: table filled", not find_sql_errors(out + err), (out + err)[:300])

        for target in ("event_file", "ring_buffer"):
            rows, text = sample("@debug = 1, @target_output = N'" + target + "'", union_all(3))
            events = [line for line in text.splitlines()
                      if line.startswith("#human_events_xml^") and 'name="query_post_execution_showplan"' in line]
            R.check(G, target + ": the plan is not in the xml that is read for each column",
                    len(events) > 0 and not any('<data name="showplan_xml"' in line for line in events),
                    "%d plan events" % len(events))
            found = [r for r in rows if "big_plan" in r["statement"]]
            R.check(G, target + ": the statement has its plan, with StatementId and StatementText",
                    len(found) == 1 and found[0]["plan"].startswith("<ShowPlanXML")
                    and "StatementId=" in found[0]["plan"] and "StatementText=" in found[0]["plan"],
                    str(found)[:300])
            R.check(G, target + ": no NULL aggregate warning", len(rows) > 0 and null_warning not in text,
                    str(re.findall(r".*" + null_warning + r".*", text)[:1]))

        # many cheap statements against one that costs more than each of them
        rows, text = sample(
            "@skip_plans = 1, @query_sort_order = N'banana'",
            "DECLARE @i integer = 0, @x integer; WHILE @i < 200 BEGIN "
            "SELECT @x = COUNT(*) FROM dbo.t AS t WHERE t.id % 7 = 1; SET @i += 1; END; "
            "SELECT @x = COUNT(DISTINCT t.id % 1000) FROM dbo.t AS t CROSS JOIN "
            "(SELECT TOP (50) c.column_id FROM sys.all_columns AS c) AS v (n) OPTION (MAXDOP 1);")
        total = [float(r["total_cpu"]) for r in rows]
        average = [float(r["total_cpu"]) / max(int(r["executions"]), 1) for r in rows]
        R.check(G, "an unknown @query_sort_order sorts by cpu, not by avg cpu",
                len(rows) > 1 and total == sorted(total, reverse=True)
                and average != sorted(average, reverse=True), "%s %s" % (total[:5], average[:5]))
        R.check(G, "an unknown @query_sort_order says that it sorts by cpu",
                "(banana)" in text and "ignoring it. Sorting by cpu." in text, text[:300])
        R.check(G, "@skip_plans = 1: no NULL aggregate warning", len(rows) > 0 and null_warning not in text,
                str(re.findall(r".*" + null_warning + r".*", text)[:1]))

        rows, text = sample("@target_output = N'event_file', @max_memory_kb = 4096", union_all(400))
        found = [r for r in rows if "big_plan" in r["statement"]]
        said = warnings(text)
        R.check(G, "a plan too big for the session: the warning says so and doesn't name event_file",
                len(said) == 1 and re.search(r"dropped [1-9]\d* events\. The largest was \d{7} bytes, too big", said[0])
                is not None and "event_file" not in said[0], str(said)[:600])
        R.check(G, "a plan too big for the session: the execution is counted, the plan is NULL",
                [(r["executions"], r["plan"]) for r in found] == [("1", "NULL")], str(found)[:300])

        for target in ("event_file", "ring_buffer"):
            rows, text = sample("@skip_plans = 1, @max_memory_kb = 4096, @target_output = N'" + target + "'", long_text)
            said = [w for w in warnings(text) if "dropped events, so counts and totals are not complete" in w]
            R.check(G, target + ": a lost statement is reported, and event_file is suggested only for ring_buffer",
                    len(said) == 1 and ("event_file" in said[0]) == (target == "ring_buffer"), str(warnings(text))[:600])
    finally:
        _sqlcmd(server, password, drop)


def group_compiles_and_waits(server, password, R, caps):
    """Cases for issue #1059: samples of compiles, recompiles and waits.

    1. Compiles and recompiles of different statements stay apart, in the
       samples and in the logging views.
    2. Average compile and recompile times keep their decimals.
    3. A parameterization row has the text of its own database, and no query
       is lost when the query hash is read.
    4. Without sql_statement_post_compile, compiles take @object_name.
    5. @wait_type takes the names of sys.dm_os_wait_stats.
    6. @object_name with waits prints a message.
    7. A sample of WAITFOR waits leaves out the procedure's own wait.
    8. On 2012 a wait counts once with @gimme_danger = 1.
    9. @wait_type = NULL is the default list.
    10. @object_name takes brackets, a schema and a database (issue #1211).
    11. A schema change does not hold up the plans of a waits sample (issue #1239).
    12. A logging run logs compiles without sql_statement_post_compile (issue #1263).
    13. Its tables take the rows of a build that has the event.
    14. The session, not the logging run, decides about zero-duration waits.
    4, 8 and 12 use a copy of the procedure with only the version probe forced."""
    G = "CompilesAndWaits"
    db = "sp_HumanEvents_test_1059"
    db2 = db + "b"
    log = db + "_log"
    name = "fixdd1059"
    host = "he_1059_test"
    ses_w = "keeper_HumanEvents_waits_" + name
    ses_c = "keeper_HumanEvents_compiles_" + name
    ses_r = "keeper_HumanEvents_recompiles_" + name
    drop_db = " ".join(
        "IF DB_ID('" + d + "') IS NOT NULL BEGIN "
        "ALTER DATABASE [" + d + "] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; "
        "DROP DATABASE [" + d + "]; END;" for d in (db, db2, log))
    drop_ses = (
        "SET NOCOUNT ON; DECLARE @d nvarchar(max) = N''; "
        "SELECT @d += N'DROP EVENT SESSION ' + QUOTENAME(s.name) + N' ON SERVER;' "
        "FROM sys.server_event_sessions AS s "
        "WHERE s.name LIKE N'%HumanEvents[_]%" + name + "%'; "
        "IF LEN(@d) > 0 EXECUTE sys.sp_executesql @d;"
    )

    def run(sql, database="master", timeout=120):
        out, err = _sqlcmd(server, password, "SET NOCOUNT ON; " + sql,
                           database=database, subprocess_timeout=timeout)
        return out + "\n" + err

    def value(sql, database="master"):
        return _f1039_objects(server, password, database, sql)

    def start(sql):
        cmd = _sqlcmd_prefix() + [
            "-S", server, "-U", "sa", "-P", password, "-d", "master",
            "-W", "-s", "|", "-y", "0", "-b", "-H", host, "-t", "150", "-Q",
            "SET NOCOUNT ON; " + sql,
        ]
        return subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE)

    # a one-shot session name ends with the spid of the call that made it
    mine = ("SELECT 'RESULT|v|' + CONVERT(varchar(11), COUNT(*)) "
            "FROM sys.dm_xe_sessions AS s WHERE EXISTS "
            "(SELECT 1 FROM sys.dm_exec_sessions AS es WHERE es.host_name = N'" + host + "' "
            "AND s.name LIKE N'HumanEvents[_]%[_]' + CONVERT(nvarchar(11), es.session_id));")

    def sample(procedure, params, work, before=()):
        """Start a one-shot sample, run 'before' and then the work once its session is there,
        and give the output rows split into columns."""
        proc = start("EXECUTE " + procedure + " " + params + ";")
        if _f1039_wait(lambda: value(mine) not in (None, "0"), 60, proc):
            time.sleep(1)  # the session is listed before its events are on
            for database, sql in before:
                run(sql, database=database)
            # at the same time: one after the other, the last ones can miss the
            # sample on a busy server
            with ThreadPoolExecutor(max_workers=6) as pool:
                list(pool.map(lambda w: run(w[1], database=w[0]), work))
        try:
            out, err = proc.communicate(timeout=180)
        except subprocess.TimeoutExpired:
            proc.kill()
            out, err = proc.communicate()
        out = (out + err).decode("utf-8", errors="replace")
        return out, [line.strip().split("|") for line in out.splitlines() if "|" in line]

    def keeper(procedure, event_type, params=""):
        """Create a keeper session, give its events and predicates, drop it."""
        sname = "keeper_HumanEvents_" + event_type + "_" + name
        run(drop_ses)
        out = run("EXECUTE " + procedure + " @event_type = N'" + event_type + "', "
                  "@keep_alive = 1, @custom_name = N'" + name + "'" + params + ";")
        cat = run("SELECT 'RESULT|event|' + see.name FROM sys.server_event_sessions AS s "
                  "JOIN sys.server_event_session_events AS see "
                  "ON see.event_session_id = s.event_session_id WHERE s.name = N'" + sname + "'; "
                  "SELECT 'RESULT|pred|' + REPLACE(REPLACE(see.predicate, NCHAR(10), N' '), NCHAR(13), N' ') "
                  "FROM sys.server_event_sessions AS s "
                  "JOIN sys.server_event_session_events AS see "
                  "ON see.event_session_id = s.event_session_id WHERE s.name = N'" + sname + "';")
        run(drop_ses)
        events = parse_results(cat)["events"]
        pred = " ".join(l for l in cat.splitlines() if l.startswith("RESULT|pred|"))
        return out, events, pred

    def forced(proc_name, old, new):
        """Put a copy of the installed procedure in the log database."""
        return run(
            "DECLARE @d nvarchar(max) = (SELECT m.definition FROM master.sys.sql_modules AS m "
            "WHERE m.object_id = OBJECT_ID(N'master.dbo.sp_HumanEvents')); "
            "IF CHARINDEX(N'" + _esc(old) + "', @d) = 0 RAISERROR(N'marker not found', 16, 1); "
            "SET @d = REPLACE(@d, N'" + _esc(old) + "', N'" + _esc(new) + "'); "
            "SET @d = STUFF(@d, CHARINDEX(N'dbo.sp_HumanEvents', @d), LEN(N'dbo.sp_HumanEvents'), "
            "N'dbo." + proc_name + "'); "
            "EXECUTE [" + log + "].sys.sp_executesql @d;")

    def decimals(row, at):
        """Total, average and maximum start at column 'at', as CPU then duration."""
        total = int(row[at])
        for offset in (1, 4):
            if not re.match(r"^\d*\.\d\d$", row[at + offset]):
                return False
        count = int(row[at - 1])
        return (abs(float(row[at + 1]) - total / count) < 0.006
                and abs(float(row[at + 4]) - int(row[at + 3]) / count) < 0.006)

    run(drop_ses)
    try:
        setup = run(drop_db + " CREATE DATABASE [" + db + "]; CREATE DATABASE [" + db2 + "]; "
                    "CREATE DATABASE [" + log + "];")
        for database in (db, db2):
            setup += run("CREATE TABLE dbo.he1059 (a integer NOT NULL);", database=database)
        for p in ("p1", "p2"):
            setup += run("EXECUTE (N'CREATE PROCEDURE dbo." + p + " AS SELECT c = COUNT_BIG(*) "
                         "FROM dbo.he1059 AS t WHERE t.a = 1 OPTION (RECOMPILE);');", database=db)
        R.check(G, "setup: scratch databases and objects", not find_sql_errors(setup),
                str(find_sql_errors(setup)))

        # two literals whose statements have the same CHECKSUM
        query = "SELECT c = COUNT_BIG(*) FROM dbo.he1059 AS t WHERE t.a = "
        pair = value(
            "WITH n AS (SELECT TOP (90000) n = 9999 + ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) "
            "FROM sys.all_columns AS a CROSS JOIN sys.all_columns AS b) "
            "SELECT TOP (1) 'RESULT|v|' + CONVERT(varchar(11), MIN(n.n)) + ',' + "
            "CONVERT(varchar(11), MAX(n.n)) FROM n "
            "GROUP BY CHECKSUM(N'" + query + "' + CONVERT(nvarchar(11), n.n)) "
            "HAVING COUNT(*) > 1 ORDER BY MIN(n.n);", database=db)
        R.check(G, "setup: found two statements with one CHECKSUM", pair is not None, str(pair))
        first, second = (pair or "101,102").split(",")

        # ----- 1, 2 and 3: compiles --------------------------------------
        if caps["compile_events"]:
            shapes = ["t.a = 111", "t.a > 111", "t.a < 111", "t.a <> 111", "t.a >= 111",
                      "t.a <= 111", "t.a BETWEEN 111 AND 112", "t.a IN (111, 112, 113)"]
            count = "SELECT c = COUNT_BIG(*) FROM dbo.he1059 AS t WHERE "
            # these two have the query hash of the first shape, and a parameterization
            # row shows the newest text of its hash, so they go first
            before = [(db, query + first + ";"), (db, query + second + ";")]
            work = [(db, count + s + " AND 1 = 1;") for s in shapes]
            work += [(db2, count + s.replace("11", "99") + " AND 1 = 1;") for s in shapes]
            # event_file: this sample has no database filter, and on a busy server
            # the ring buffer's XML leaves out the newest events
            out, rows = sample("dbo.sp_HumanEvents",
                               "@event_type = N'compiles', @seconds_sample = 8, "
                               "@target_output = N'event_file'", work, before)

            compiled = [r for r in rows if r[0] == "total compiles" and r[1] == db
                        and "dbo.he1059" in r[3]]
            texts = [r[3] for r in compiled]
            R.check(G, "1: compiles of statements with one CHECKSUM stay apart",
                    any("t.a = " + first in t for t in texts)
                    and any("t.a = " + second in t for t in texts), str(texts)[:600])
            R.check(G, "2: average compile times keep decimals",
                    bool(compiled) and all(decimals(r, 5) for r in compiled),
                    str([r[4:] for r in compiled])[:600])

            params = []
            if caps["param_events"]:
                params = [r for r in rows if r[0] == "parameterization opportunities"
                          and "dbo.he1059" in r[2] and " AND 1 = 1" in r[2]]
            # some builds do not raise the event for these statements
            if params:
                one = [r for r in params if r[1] == db]
                two = [r for r in params if r[1] == db2]
                R.check(G, "3: no query is lost from the parameterization rows",
                        len(one) == 8 and len(two) == 8,
                        "%d and %d rows of 8" % (len(one), len(two)))
                R.check(G, "3: parameterization rows show their own database's text",
                        bool(one) and bool(two)
                        and all("99" not in r[2].split("he1059")[1] for r in one)
                        and all("99" in r[2].split("he1059")[1] for r in two),
                        str([(r[1], r[2][-40:]) for r in one + two])[:600])

        # ----- 1 and 2: recompiles ---------------------------------------
        calls = "EXECUTE dbo.p1; " * 16 + "EXECUTE dbo.p2; " * 26
        out, rows = sample("dbo.sp_HumanEvents",
                           "@event_type = N'recompiles', @seconds_sample = 6, "
                           "@database_name = N'" + db + "'", [(db, calls)])
        recompiled = [r for r in rows if r[0] == "total recompiles" and "dbo.he1059" in r[4]]
        if caps["compile_events"]:
            by_object = dict((r[3], int(r[5])) for r in recompiled)
            R.check(G, "1: the same statement in two procedures stays apart",
                    sorted(by_object) == ["dbo.p1", "dbo.p2"] and by_object["dbo.p2"] - by_object["dbo.p1"] == 10,
                    str(by_object) + out[-300:])
            R.check(G, "2: average recompile times keep decimals",
                    bool(recompiled) and all(decimals(r, 6) for r in recompiled),
                    str([r[5:] for r in recompiled])[:600])

        # ----- 4: the copy without sql_statement_post_compile ------------
        made = forced("sp_HumanEvents_nopost",
                      "WHERE dxo.name = N'sql_statement_post_compile'",
                      "WHERE dxo.name = N'he1059_no_such_event'")
        R.check(G, "4: forced copy created", not find_sql_errors(made), str(find_sql_errors(made)))
        nopost = "[" + log + "].dbo.sp_HumanEvents_nopost"
        out, events, pred = keeper(nopost, "compiles", ", @object_name = N'p1'")
        R.check(G, "4: compiles with @object_name run without sql_statement_post_compile",
                not find_sql_errors(out) and "sql_statement_recompile" in events
                and "uncached_sql_batch_statistics" not in events,
                "%s %s" % (find_sql_errors(out), sorted(events)))
        out, events, pred = keeper(nopost, "compiles")
        R.check(G, "4: without @object_name both events are still there",
                "sql_statement_recompile" in events and "uncached_sql_batch_statistics" in events,
                str(sorted(events)))

        # ----- 5 and 9: wait type names -----------------------------------
        for typed, xe in (("ASYNC_NETWORK_IO", "NETWORK_IO"), ("network_io", "NETWORK_IO"),
                          ("THREADPOOL", "SOS_WORKER"), ("HTBUILD", "HASH_TABLE_BUILD"),
                          ("HTDELETE", "HASH_TABLE_DELETE"), ("HTMEMO", "HASH_TABLE_MEMO"),
                          ("HTREINIT", "HASH_TABLE_REINIT"),
                          ("HTREPARTITION", "HASH_TABLE_REPARTITION"),
                          ("PREEMPTIVE_XE_CONFIG_CHANGE", "PREEMPTIVE_XE_CONFIG_CHANGE")):
            # 2025 has HASH_TABLE_BUILD_AGG and HASH_TABLE_BUILD_JOIN, and the same for DELETE
            keys = value("SELECT 'RESULT|v|' + CONVERT(varchar(11), MIN(m.map_key)) + ',' + "
                         "CONVERT(varchar(11), MAX(m.map_key)) "
                         "FROM sys.dm_xe_map_values AS m WHERE m.name = N'wait_types' "
                         "AND UPPER(m.map_value) IN (N'" + xe + "', N'" + xe + "_AGG', N'" + xe + "_JOIN');")
            out, events, pred = keeper("dbo.sp_HumanEvents", "waits",
                                       ", @wait_type = N'" + typed + "'")
            R.check(G, "5: @wait_type = " + typed,
                    bool(events) and bool(keys)
                    and all(re.search(r"wait_type\D{0,10}\(%s\)" % k, pred) for k in keys.split(",")),
                    "keys %s %s %s" % (keys, pred[-300:], out[-200:]))
        out, events, pred = keeper("dbo.sp_HumanEvents", "waits", ", @wait_type = N'HTNOTHING'")
        R.check(G, "5: an unknown wait type is still refused",
                "invalid wait types" in out and not events, out[-300:])
        out, events, pred = keeper("dbo.sp_HumanEvents", "waits", ", @wait_type = NULL")
        R.check(G, "9: @wait_type = NULL filters to the default list",
                "wait_type" in pred, pred[-300:])

        # ----- 6: @object_name with waits ---------------------------------
        message = "@object_name does not apply to waits"
        out, events, pred = keeper("dbo.sp_HumanEvents", "waits", ", @object_name = N'p1'")
        R.check(G, "6: waits with @object_name say that it does not apply",
                message in out and bool(events), out[-300:])
        out, events, pred = keeper("dbo.sp_HumanEvents", "waits")
        R.check(G, "6: waits without @object_name say nothing", message not in out, out[-300:])

        # ----- 10: brackets, a schema or a database in @object_name -------
        in_schema = "The schema in @object_name is not used"
        in_database = "The database in @object_name"
        for event_type, typed, bare, messages in (
                ("query", "p1", "p1", ()),
                ("query", "[p1]", "p1", ()),
                ("query", '"p1"', "p1", ()),
                ("query", "dbo.p1", "p1", (in_schema,)),
                ("query", "[x].[dbo].[p1]", "p1", (in_schema, in_database)),
                ("query", "[a.b]", "a.b", ()),
                ("query", "[a]]b]", "a]b", ()),
                ("query", "a]b", "a]b", ()),
                ("query", "a.b.c.d.e", "a.b.c.d.e", ()),
                ("compiles", "[p1]", "p1", ()),
                ("recompiles", "[dbo].[p1]", "p1", (in_schema,))):
            out, events, pred = keeper("dbo.sp_HumanEvents", event_type,
                                       ", @object_name = N'" + typed + "'")
            names = set(re.findall(r"\[object_name\]=N'(.*?)'", pred))
            said = tuple(m for m in (in_schema, in_database) if m in out)
            R.check(G, "10: %s, @object_name = %s" % (event_type, typed),
                    names == {bare} and said == messages, "%s %s %s" % (names, said, out[-300:]))

        run("CREATE TABLE dbo.t1211 (id integer NOT NULL); CREATE TABLE dbo.[a.b] (id integer NOT NULL); "
            "EXECUTE (N'CREATE SCHEMA s1211;'); EXECUTE (N'CREATE TABLE s1211.t1211 (id integer NOT NULL);');", db)
        in_db = ", @database_name = N'" + db + "'"
        for typed, bare in (("a.b", "a.b"), ("dbo.p1", "p1")):
            out, events, pred = keeper("dbo.sp_HumanEvents", "query", ", @object_name = N'" + typed + "'" + in_db)
            names = set(re.findall(r"\[object_name\]=N'(.*?)'", pred))
            R.check(G, "10: query with @database_name, @object_name = %s" % typed,
                    names == {bare}, "%s %s" % (names, out[-300:]))
        for typed, extra, table in (
                ("t1211", in_db, "dbo.t1211"),
                ("[t1211]", in_db, "dbo.t1211"),
                ("[t1211]", in_db + ", @object_schema = N's1211'", "s1211.t1211"),
                ("s1211.t1211", in_db, "s1211.t1211"),
                (db + ".s1211.t1211", "", "s1211.t1211"),
                ("a.b", in_db, "dbo.[a.b]"),
                ("[a.b]", in_db, "dbo.[a.b]")):
            out, events, pred = keeper("dbo.sp_HumanEvents", "blocking",
                                       ", @object_name = N'" + typed + "'" + extra)
            oid = value("SELECT 'RESULT|v|' + CONVERT(varchar(11), OBJECT_ID(N'" + table + "'));", db)
            R.check(G, "10: blocking, @object_name = %s finds %s" % (typed, table),
                    bool(oid) and re.search(r"object_id\D{0,5}\(?%s\)" % oid, pred) is not None,
                    "%s %s %s" % (oid, pred[-300:], out[-300:]))
        out, events, pred = keeper("dbo.sp_HumanEvents", "blocking",
                                   ", @object_name = N'master.dbo.t1211'" + in_db)
        R.check(G, "10: blocking, another database in @object_name is refused",
                "Use the same database in both" in out and not events, out[-300:])

        # ----- 7: the procedure's own WAITFOR -----------------------------
        waits = [(db, "WAITFOR DELAY '00:00:00.100'; " * 10)]
        out, rows = sample("dbo.sp_HumanEvents",
                           "@event_type = N'waits', @wait_type = N'WAITFOR', @seconds_sample = 5",
                           waits)
        total = [r for r in rows if r[0] == "total waits"]
        R.check(G, "7: a WAITFOR sample leaves out its own wait",
                len(total) == 1 and int(total[0][4]) >= 10 and int(total[0][5]) < 4000,
                str(total) + out[-300:])

        # ----- 8: the 2012 wait event -------------------------------------
        made = forced("sp_HumanEvents_2012",
                      "/*check to make sure we're on a usable version*/",
                      "SELECT @v = 11, @mv = 7001;")
        R.check(G, "8: forced copy created", not find_sql_errors(made), str(find_sql_errors(made)))
        out, rows = sample("[" + log + "].dbo.sp_HumanEvents_2012",
                           "@event_type = N'waits', @wait_type = N'WAITFOR', @seconds_sample = 5, "
                           "@gimme_danger = 1, @wait_duration_ms = 0, "
                           "@database_name = N'" + db + "'", waits)
        total = [r for r in rows if r[0] == "total waits"]
        R.check(G, "8: wait_info counts each wait once",
                len(total) == 1 and int(total[0][4]) == 10, str(total) + out[-300:])

        # ----- 11: a plan of a table that another session changes ----------
        run("CREATE TABLE dbo.w_free (id integer NOT NULL PRIMARY KEY, v integer NOT NULL); "
            "CREATE TABLE dbo.w_held (id integer NOT NULL PRIMARY KEY, v integer NOT NULL); "
            "INSERT dbo.w_free (id, v) VALUES (1, 1); INSERT dbo.w_held (id, v) VALUES (1, 1);", db)
        waits = [(db, "BEGIN TRANSACTION; UPDATE dbo.w_free SET v = 2; UPDATE dbo.w_held SET v = 2; "
                      "WAITFOR DELAY '00:00:02.500'; ROLLBACK;"),
                 (db, "WAITFOR DELAY '00:00:05'; BEGIN TRANSACTION; ALTER TABLE dbo.w_held ADD c integer NULL; "
                      "WAITFOR DELAY '00:00:20'; ROLLBACK;")]
        waits += [(db, "WAITFOR DELAY '00:00:01'; SELECT /*" + t + "*/ c = COUNT_BIG(*) FROM dbo." + t +
                       " AS a JOIN dbo." + t + " AS b ON b.id = a.id WHERE a.v > 0;")
                  for t in ("w_free", "w_held")]
        out, rows = sample("dbo.sp_HumanEvents",
                           "@event_type = N'waits', @wait_type = N'LCK_M_S', @seconds_sample = 8, "
                           "@database_name = N'" + db + "'; "
                           "SELECT 'RESULT|locks|' + CONVERT(varchar(11), COUNT_BIG(*)) FROM sys.dm_tran_locks AS l "
                           "WHERE l.request_mode = N'Sch-M' AND l.request_status = N'GRANT' "
                           "AND l.resource_database_id = DB_ID(N'" + db + "')", waits)
        held = [r[2] for r in rows if r[:2] == ["RESULT", "locks"]]
        R.check(G, "11: waits, schema change: the sample does not wait for it",
                bool(held) and held[0] != "0" and not find_sql_errors(out), "%s %s" % (held, out[-300:]))
        # SQL Server 2025 can read the plan without a wait, and then it is there
        plans = [t for t in ("w_free", "w_held") if 'StatementText="SELECT /*' + t + "*/" in out]
        left = "Some execution plans were left out (1)" in out
        R.check(G, "11: waits, schema change: the other plan is there, a message counts the one left out",
                plans == (["w_free"] if left else ["w_free", "w_held"]),
                "plans=%s left out=%s %s" % (plans, left, out[-300:]))
        R.check(G, "11: waits, schema change: both queries are there",
                all("<?statement_text" in out and "/*" + t + "*/" in out for t in ("w_free", "w_held")), out[-300:])

        # ----- 1, 2 and 3 in the logging views ----------------------------
        run(drop_ses)
        for event_type in ("compiles", "recompiles"):
            run("EXECUTE dbo.sp_HumanEvents @event_type = N'" + event_type + "', "
                "@keep_alive = 1, @database_name = N'" + db + "', @custom_name = N'" + name + "';")
        collector = start("EXECUTE dbo.sp_HumanEvents @output_database_name = N'" + log + "', "
                          "@output_schema_name = N'dbo';")
        wanted = 8 if caps["param_events"] else 6
        views = ("SELECT 'RESULT|v|' + CONVERT(varchar(11), COUNT(*)) FROM sys.views AS v "
                 "WHERE v.name LIKE N'HumanEvents[_]%ompiles%' "
                 "OR v.name LIKE N'HumanEvents[_]Param%';")
        made_views = _f1039_wait(lambda: int(value(views, log) or 0) >= wanted - 1, 60, collector)
        time.sleep(2)
        out = _f1039_stop(server, password, collector, host)
        R.check(G, "logging: compiles and recompiles views created", made_views, out[-600:])

        if made_views and caps["compile_events"]:
            stem = "dbo.keeper_HumanEvents_"
            for table in (stem + "compiles_" + name, stem + "recompiles_" + name):
                insert = ("INSERT " + table + " (event_time, database_name, object_name, "
                          "statement_text, compile_cpu_ms, compile_duration_ms) "
                          "SELECT SYSDATETIME(), N'd', x.o, x.t, 5 + x.i %% 2, 2000 + x.i %% 2 "
                          "FROM (SELECT TOP (%d) i = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)), "
                          "o = %s, t = N'%s' FROM sys.all_columns) AS x;")
                fill = "".join(insert % args for args in (
                    (10, "N''", query + first), (10, "N''", query + second),
                    (16, "N'p1'", "same"), (26, "N'p2'", "same"),
                    (10, "CONVERT(sysname, NULL)", "none"), (10, "CONVERT(sysname, NULL)", "none")))
                made = run(fill, database=log)
                prefix = "Recompiles" if "recompiles" in table else "Compiles"
                expected = "%s:10,%s:10,p1:16,p2:26,none:20," % (first, second)
                for suffix in ("ByQuery", "ByDuration"):
                    view = "dbo.HumanEvents_" + prefix + suffix
                    n = ("total_recompiles" if (prefix, suffix) == ("Recompiles", "ByQuery")
                         else "total_compiles")
                    got = value(
                        "SELECT 'RESULT|v|' + (SELECT CASE WHEN v.statement_text = N'same' "
                        "THEN v.object_name WHEN v.statement_text = N'none' THEN N'none' "
                        "ELSE REPLACE(REPLACE(v.statement_text, N'" + query + "', N''), N';', N'') END + N':' + "
                        "CONVERT(nvarchar(11), v." + n + ") + N',' FROM " + view + " AS v "
                        "ORDER BY CASE WHEN v.statement_text LIKE N'SELECT%' THEN 0 ELSE 1 END, "
                        "v.statement_text, v.object_name FOR XML PATH(N'')) + N'|' + "
                        "(SELECT TOP (1) CONVERT(nvarchar(40), v.avg_compile_cpu) FROM " + view +
                        " AS v WHERE v.statement_text = N'none');", log)
                    parts = (got or "|").split("|")
                    R.check(G, "1: view " + prefix + suffix + " keeps different statements apart",
                            sorted(parts[0].split(",")) == sorted(expected.split(",")),
                            str(got) + find_sql_errors(made).__str__())
                    R.check(G, "2: view " + prefix + suffix + " averages keep decimals",
                            re.match(r"^5\.50", parts[-1]) is not None, str(got))
                got = value(
                    "SELECT 'RESULT|v|' + CONVERT(nvarchar(40), v.avg_compile_cpu) FROM dbo.HumanEvents_"
                    + prefix + "ByDatabaseAndObject AS v WHERE v.object_name = N'p1';", log)
                R.check(G, "2: view " + prefix + "ByDatabaseAndObject averages keep decimals",
                        got is not None and got.startswith("5.50"), str(got))

            if caps["param_events"]:
                table = stem + "compiles_" + name + "_parameterization"
                run("INSERT " + table + " (event_time, database_name, sql_text, query_hash) VALUES "
                    "(SYSDATETIME(), N'd1', N'first', 0x01), (SYSDATETIME(), NULL, N'nobody', 0x01), "
                    "(SYSDATETIME(), N'd2', N'second', 0x01);", database=log)
                # the session can have collected a real event too, so read only these rows
                got = value(
                    "SELECT 'RESULT|v|' + (SELECT ISNULL(v.database_name, N'-') + N':' + v.sql_text + N',' "
                    "FROM dbo.HumanEvents_Parameterization AS v "
                    "WHERE v.sql_text IN (N'first', N'nobody', N'second') ORDER BY v.sql_text "
                    "FOR XML PATH(N''));", log)
                R.check(G, "3: view Parameterization shows each database's own text",
                        got == "d1:first,-:nobody,d2:second,", str(got))

        # ----- 12 and 13: logging without the event, then with it ----------
        def count(table, where="1 = 1"):
            if value("SELECT 'RESULT|v|' + CONVERT(varchar(11), COUNT(*)) FROM sys.tables AS t "
                     "WHERE t.schema_id = SCHEMA_ID(N'old') AND t.name = N'" + table + "';", log) != "1":
                return -1
            got = value("SELECT 'RESULT|v|' + CONVERT(varchar(11), COUNT(*)) FROM old." + table +
                        " AS t WITH (NOLOCK) WHERE " + where + ";", log)
            return int(got) if got and got.isdigit() else -1

        def filled(tables, where, proc):
            def check():
                run("EXECUTE dbo.p1; EXECUTE dbo.p1; EXECUTE dbo.p2;", database=db)
                return all(count(t, where) > 0 for t in tables)
            return _f1039_wait(check, 60, proc)

        def log_run(procedure):
            return start("EXECUTE " + procedure + " @output_database_name = N'" + log + "', "
                         "@output_schema_name = N'old';")

        def make(procedure, event_type, suffix="", params=""):
            return run("EXECUTE " + procedure + " @event_type = N'" + event_type + "', @keep_alive = 1, "
                       "@database_name = N'" + db + "', @custom_name = N'" + name + suffix + "'" + params + ";")

        run("EXECUTE (N'CREATE SCHEMA old;');", database=log)
        run(drop_ses)
        made = make(nopost, "compiles") + make(nopost, "recompiles")
        collector = log_run(nopost)
        done = filled((ses_c, ses_r), "t.statement_text LIKE N'%he1059%'", collector)
        out = _f1039_stop(server, password, collector, host)
        R.check(G, "12: compiles are logged without sql_statement_post_compile", done,
                "%d %d %s" % (count(ses_c), count(ses_r), (made + out)[-500:]))
        R.check(G, "12: only the two compile events are in the log table",
                count(ses_c, "t.event_type NOT IN (N'uncached_sql_batch_statistics', N'sql_statement_recompile')") == 0,
                "other events")
        got = value("SELECT 'RESULT|v|' + CONVERT(varchar(11), COUNT(*)) "
                    "FROM old.HumanEvents_Compiles_Legacy AS v;", log)
        R.check(G, "12: the legacy view has rows", got not in (None, "0"), str(got))

        run(drop_ses)
        zero = ", @wait_duration_ms = 0, @wait_type = N'SOS_SCHEDULER_YIELD'"
        made = make("dbo.sp_HumanEvents", "waits", "", zero + ", @gimme_danger = 1")
        made += make("dbo.sp_HumanEvents", "waits", "z", zero)
        if caps["compile_events"]:
            before = (count(ses_c), count(ses_r))
            made += make("dbo.sp_HumanEvents", "compiles") + make("dbo.sp_HumanEvents", "recompiles")
        collector = log_run("dbo.sp_HumanEvents")
        if caps["compile_events"]:
            # NOLOCK and a missing column: the count is -1 until the column is there
            done = filled((ses_r,), "t.compile_cpu_ms IS NOT NULL", collector)
            run("SELECT c = COUNT_BIG(*) FROM dbo.he1059 AS t WHERE t.a = 131313;", database=db)
            done = done and _f1039_wait(
                lambda: count(ses_c, "t.compile_cpu_ms IS NOT NULL") > 0, 30, collector)
            R.check(G, "13: tables made without the event take its rows and keep their own",
                    done and count(ses_c, "t.compile_cpu_ms IS NULL") >= before[0] > 0
                    and count(ses_r, "t.compile_cpu_ms IS NULL") >= before[1] > 0,
                    "%s %d %d" % (before, count(ses_c), count(ses_r)))

        # ----- 14: zero-duration waits of a permanent session --------------
        run("DECLARE @x bigint, @e datetime2 = DATEADD(SECOND, 3, SYSDATETIME()); WHILE SYSDATETIME() < @e "
            "SELECT @x = COUNT_BIG(*) FROM (SELECT TOP (300000) a.object_id FROM sys.all_columns AS a "
            "CROSS JOIN sys.all_columns AS b) AS c OPTION (MAXDOP 1);", database=db)
        done = _f1039_wait(lambda: count(ses_w, "t.duration_ms = 0") > 0, 30, collector)
        out = _f1039_stop(server, password, collector, host)
        R.check(G, "14: a session made with @gimme_danger = 1 logs its zero-duration waits", done,
                "%d rows %s" % (count(ses_w), (made + out)[-500:]))
        got = value("SET QUOTED_IDENTIFIER ON; SELECT 'RESULT|v|' + CONVERT(varchar(11), "
                    "x.x.value('count(/RingBufferTarget/event[data[@name=\"duration\"]/value = 0])', 'integer')) "
                    "FROM (SELECT x = CONVERT(xml, t.target_data) FROM sys.dm_xe_sessions AS s "
                    "JOIN sys.dm_xe_session_targets AS t ON t.event_session_address = s.address "
                    "WHERE s.name = N'" + ses_w + "z' AND t.target_name = N'ring_buffer') AS x;")
        R.check(G, "14: a session made without it does not collect them", got == "0", "zero waits: %s" % got)
    finally:
        _sqlcmd(server, password, drop_ses)
        _sqlcmd(server, password, "SET NOCOUNT ON; " + drop_db)


def group_logging_fixes(server, password, R, caps):
    """Cases for issue #1062: one logging run per output database and schema,
    the lock's release, a session made again while a run goes on, implicit and
    open transactions, a ring buffer that overflowed before the first pass,
    two refused or capped parameters, the name of a session left behind, two
    row waits of one blocked transaction, and two on one blocker (#1263)."""
    G = "LoggingFixes"
    db = "fix_dd_1062_test"
    c = "fixdd1062"
    q = "keeper_HumanEvents_query_" + c
    blk = "keeper_HumanEvents_blocking"
    sessions = (q, q + "b", blk, "keeper_HumanEvents_compiles_Parameterization")
    out_args = ("@output_database_name = N'" + db + "', "
                "@output_schema_name = N'dbo'")
    collect = "EXECUTE dbo.sp_HumanEvents @event_type = N'query', " + out_args
    drop_db = (
        "IF DB_ID('" + db + "') IS NOT NULL BEGIN "
        "ALTER DATABASE [" + db + "] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; "
        "DROP DATABASE [" + db + "]; END;")
    procs = []

    def run(sql, database="master"):
        out, err = _sqlcmd(server, password, "SET NOCOUNT ON; " + sql,
                           database=database)
        return out + "\n" + err

    def value(sql):
        return _f1039_objects(server, password, db, "SET DEADLOCK_PRIORITY LOW; " + sql)

    def number(sql):
        v = value("SELECT 'RESULT|v|' + CONVERT(varchar(20), (" + sql + "));")
        return int(v) if v and v.isdigit() else -1

    def rows(table, where="1 = 1"):
        if number("SELECT COUNT_BIG(*) FROM sys.tables WHERE name = N'" + table + "'") != 1:
            return 0
        return number("SELECT COUNT_BIG(*) FROM dbo." + table + " AS t WITH (NOLOCK) WHERE " + where)

    def session(name, skip_plans=1):
        return run("EXECUTE dbo.sp_HumanEvents @event_type = N'query', @keep_alive = 1, "
                   "@query_duration_ms = 0, @skip_plans = " + str(skip_plans) + ", "
                   "@database_name = N'" + db + "', @custom_name = N'" + name.split("_")[3] + "';")

    def drop(*names):
        run(" ".join(
            "IF EXISTS (SELECT 1 FROM sys.server_event_sessions WHERE name = N'" + n + "') "
            "DROP EVENT SESSION " + n + " ON SERVER;" for n in names))

    def work(times=1):
        run("DECLARE @i integer = 0, @x bigint; WHILE @i < %d BEGIN "
            "SELECT @x = COUNT_BIG(*) FROM dbo.marker_1062 AS m; SET @i += 1; END;" % times, db)

    def logged(table=q):
        return rows(table, "t.sql_text LIKE N'%marker[_]1062%' OR t.statement LIKE N'%marker[_]1062%'")

    def logs(table=q):
        before = logged(table)
        work()
        return _f1039_wait(lambda: logged(table) > before, 60)

    def locked():
        return number("SELECT COUNT_BIG(*) FROM sys.dm_tran_locks AS l "
                      "WHERE l.resource_type = N'APPLICATION' AND l.resource_database_id = DB_ID() "
                      "AND l.resource_description LIKE N'%HumanEvents logging%'")

    def asleep():
        # between two passes, with time left before the next one
        return number("SELECT COUNT_BIG(*) FROM sys.dm_exec_requests AS r "
                      "JOIN sys.dm_exec_sessions AS s ON s.session_id = r.session_id "
                      "WHERE s.host_name = N'" + procs[-1][1] + "' "
                      "AND r.wait_type = N'WAITFOR' AND r.wait_time < 2000") == 1

    def start(prefix="", args=""):
        host = "he1062_%d" % len(procs)
        p = _f1039_start(server, password,
                         "SET NOCOUNT ON; " + prefix + collect + args + ";", host)
        procs.append((p, host))
        _f1039_wait(lambda: locked() == 1, 60, p)
        return p, host

    def stop(started):
        out = _f1039_stop(server, password, *started[:1], started[1])
        _f1039_wait(lambda: locked() == 0, 30)
        return out

    def reset():
        for p, host in procs:
            _f1039_stop(server, password, p, host)
        del procs[:]
        drop(*sessions)
        run("IF DB_ID('" + db + "') IS NOT NULL EXECUTE(N'USE [" + db + "]; "
            "DROP VIEW IF EXISTS dbo.HumanEvents_Queries, dbo.HumanEvents_Queries_np, dbo." + q + ", "
            "dbo.HumanEvents_Blocking; "
            "DROP TABLE IF EXISTS dbo." + q + ", dbo." + q + "b, dbo." + blk + ";');")

    touched_bpr = False
    orig_show = None
    try:
        out = run(drop_db + " CREATE DATABASE [" + db + "];")
        out += run("CREATE TABLE dbo.marker_1062 (i integer); "
                   "CREATE TABLE dbo.heap_a (id integer NOT NULL, v integer NOT NULL); "
                   "CREATE TABLE dbo.heap_b (id integer NOT NULL, v integer NOT NULL); "
                   "INSERT dbo.heap_a VALUES (1, 0); INSERT dbo.heap_b VALUES (1, 0);", db)
        R.check(G, "setup: database", not find_sql_errors(out), out[-400:])
        reset()

        # refused parameters
        out = run("EXECUTE dbo.sp_HumanEvents @event_type = N'compiles', @keep_alive = 1, "
                  "@custom_name = N'Parameterization';")
        R.check(G, "@custom_name = parameterization is refused",
                "can't be parameterization" in out, out[-400:])

        # a second run, a stopped run, and a run after an error
        session(q)
        first = start()
        R.check(G, "the first run logs", logs(), "no row in " + q)
        out = run(collect + ", @keep_alive = 1, @query_duration_ms = 0, @skip_plans = 1, "
                  "@database_name = N'" + db + "', @custom_name = N'" + c + "b';")
        R.check(G, "a second run returns", "Another run of sp_HumanEvents" in out
                and "[subprocess timeout]" not in out, out[-600:])
        R.check(G, "the first run picks up the second session", logs(q + "b"), "no row")
        work()
        time.sleep(12)
        R.check(G, "no event is logged twice",
                number("SELECT COUNT_BIG(*) FROM (SELECT t.event_time_utc, t.event_type, t.statement "
                       "FROM dbo." + q + " AS t WHERE t.statement LIKE N'%marker[_]1062%' "
                       "GROUP BY t.event_time_utc, t.event_type, t.statement "
                       "HAVING COUNT_BIG(*) > 1) AS d") == 0, "duplicate rows")

        # a session made again with plans, then cleanup and a new one
        session(q, 0)
        R.check(G, "a session made again with plans gets its view",
                _f1039_wait(lambda: number("SELECT COUNT_BIG(*) FROM sys.views "
                                           "WHERE name = N'HumanEvents_Queries'") == 1, 60),
                "no HumanEvents_Queries")
        stop(first)
        R.check(G, "a stopped run frees the lock", locked() == 0, "still held")
        reset()
        session(q)
        first = start()
        R.check(G, "a run after a stopped one logs", logs(), "no row")
        # A cleanup in the middle of a pass ends the run (the README says so).
        _f1039_wait(asleep, 30, first[0])
        out = run("EXECUTE dbo.sp_HumanEvents @cleanup = 1, " + out_args + ";")
        out += session(q)
        again = logs()
        out += stop(first)
        R.check(G, "a session made after @cleanup = 1 is logged by the running run",
                again, "no row in the new table: " + out[-600:])

        reset()
        session(q)
        out = run("EXECUTE (N'USE [" + db + "]; EXECUTE (N''CREATE VIEW dbo." + q +
                  " AS SELECT x = 1;'');');")
        out = run(collect + ", @keep_alive = 1, @custom_name = N'" + c + "b'; "
                  "SELECT 'RESULT|v|' + CONVERT(varchar(10), 1);")
        R.check(G, "a failed logging call names the session it leaves",
                "Session " + q + "b was created by this call" in out, out[-600:])
        out = run(collect + "; ")
        R.check(G, "a run that fails frees the lock",
                "is not a table" in out and locked() == 0, out[-400:])
        # the same connection stays open after the error
        p = _f1039_start(server, password,
                         "SET NOCOUNT ON; " + collect + "; \nGO\nWAITFOR DELAY '00:00:30';",
                         "he1062_err")
        procs.append((p, "he1062_err"))
        _f1039_wait(lambda: number("SELECT COUNT_BIG(*) FROM sys.dm_exec_sessions "
                                   "WHERE host_name = N'he1062_err'") == 1, 30, p)
        time.sleep(3)
        R.check(G, "the lock is free while the failed connection stays open",
                locked() == 0, "held")

        # implicit transactions, retention, and an open transaction
        reset()
        session(q)
        first = start("SET IMPLICIT_TRANSACTIONS ON; ", ", @delete_retention_days = 1000000")
        R.check(G, "a run with implicit transactions and a huge retention logs", logs(), "no row")
        # logs() reads with NOLOCK, so its row can belong to a pass that has not
        # committed yet. Stop the run between two passes, not in the middle of one.
        _f1039_wait(asleep, 30, first[0])
        out = stop(first)
        R.check(G, "its rows stay after it is stopped, without Msg 517",
                logged() > 0 and "Msg 517" not in out, out[-400:])
        out = run("BEGIN TRANSACTION; " + collect + "; "
                  "SELECT 'RESULT|v|' + CONVERT(varchar(10), @@TRANCOUNT); ROLLBACK;")
        R.check(G, "a logging run inside a transaction is refused and the transaction stays",
                "inside a transaction" in out and "RESULT|v|1" in out, out[-500:])

        # the ring buffer overflows before the first pass
        reset()
        session(q)
        work(1500)
        first = start()
        _f1039_wait(lambda: logged() > 0, 60, first[0])
        out = stop(first)
        R.check(G, "events lost before the first one is logged are warned about",
                "lost events before they could be logged" in out, out[-600:])

        # one transaction blocked on two heaps, one row each
        # not caps["bpr"]: main() may have turned it on for the groups that follow
        thr = get_config(server, password, "blocked process threshold (s)") or 0
        if thr == 0:
            orig_show = get_config(server, password, "show advanced options")
            set_config(server, password, "show advanced options", 1)
            set_config(server, password, "blocked process threshold (s)", 5)
            touched_bpr = True
        thr = thr or 5
        # A busy server can send a blocked process report late or not at all. Block again
        # only when the session itself holds fewer than two: a report that is in the
        # session and not in the table is a failure.
        for attempt in range(3):
            reset()
            run("EXECUTE dbo.sp_HumanEvents @event_type = N'blocking', @keep_alive = 1, "
                "@database_name = N'" + db + "';")
            blockers = []
            for table, hold in (("heap_a", int(thr * 3.4)), ("heap_b", thr * 7)):
                blockers.append(_sqlcmd_popen(
                    server, password,
                    "BEGIN TRANSACTION; UPDATE dbo." + table + " SET v = v + 1; "
                    "WAITFOR DELAY '00:%02d:%02d'; COMMIT TRANSACTION;" % (hold // 60, hold % 60), db))
            time.sleep(2)
            blockers.append(_sqlcmd_popen(
                server, password,
                "BEGIN TRANSACTION; UPDATE dbo.heap_a SET v = v + 10; "
                "UPDATE dbo.heap_b SET v = v + 10; COMMIT TRANSACTION;", db))
            for p in blockers:
                p.communicate(timeout=thr * 12 + 30)
            reported = value(
                "SET QUOTED_IDENTIFIER ON; SELECT 'RESULT|v|' + CONVERT(varchar(20), COUNT_BIG(DISTINCT "
                "e.x.value('(data[@name=\"blocked_process\"]/value/blocked-process-report/blocked-process/process/@waitresource)[1]', "
                "'varchar(200)'))) FROM (SELECT x = TRY_CONVERT(xml, t.target_data) FROM sys.dm_xe_sessions AS s "
                "JOIN sys.dm_xe_session_targets AS t ON t.event_session_address = s.address "
                "WHERE s.name = N'" + blk + "' AND t.target_name = N'ring_buffer') AS r "
                "CROSS APPLY r.x.nodes('/RingBufferTarget/event[@name=\"blocked_process_report\"]') AS e(x);")
            if reported == "2":
                break
            print("LoggingFixes: the server sent reports for %s of 2 waits, attempt %d" % (reported, attempt + 1))
        first = start()
        _f1039_wait(lambda: rows(blk, "t.activity = N'blocked'") >= 2, 60, first[0])
        time.sleep(8)
        R.check(G, "two row waits of one transaction are two rows",
                rows(blk, "t.activity = N'blocked'") == 2
                and number("SELECT COUNT_BIG(DISTINCT t.wait_resource) FROM dbo." + blk +
                           " AS t WHERE t.activity = N'blocked'") == 2,
                "blocked rows: %d" % rows(blk, "t.activity = N'blocked'"))
        stop(first)
        first = start()
        time.sleep(12)
        R.check(G, "a second run adds no duplicate blocking rows",
                rows(blk, "t.activity = N'blocked'") == 2,
                "blocked rows: %d" % rows(blk, "t.activity = N'blocked'"))
        stop(first)

        # one blocker holds two row locks, and one transaction waits on both:
        # the first wait ends at its lock timeout
        def sides():
            return (rows(blk, "t.activity = N'blocked'"), rows(blk, "t.activity = N'blocking'"),
                    number("SELECT COUNT_BIG(DISTINCT t.blocked_process_report.value("
                           "'(//blocked-process/process/@waitresource)[1]', 'nvarchar(100)')) "
                           "FROM dbo." + blk + " AS t WHERE t.activity = N'blocking'"))

        for attempt in range(3):
            reset()
            run("EXECUTE dbo.sp_HumanEvents @event_type = N'blocking', @keep_alive = 1, "
                "@database_name = N'" + db + "';")
            first = start()
            hold = thr * 6
            both = [_sqlcmd_popen(
                server, password,
                "BEGIN TRANSACTION; UPDATE dbo.heap_a SET v = v + 1; UPDATE dbo.heap_b SET v = v + 1; "
                "WAITFOR DELAY '00:%02d:%02d'; COMMIT TRANSACTION;" % (hold // 60, hold % 60), db)]
            time.sleep(2)
            both.append(_sqlcmd_popen(
                server, password,
                "SET LOCK_TIMEOUT %d; BEGIN TRANSACTION; "
                "BEGIN TRY UPDATE dbo.heap_a SET v = v + 10; END TRY BEGIN CATCH PRINT ERROR_NUMBER(); END CATCH; "
                "BEGIN TRY UPDATE dbo.heap_b SET v = v + 10; END TRY BEGIN CATCH PRINT ERROR_NUMBER(); END CATCH; "
                "COMMIT TRANSACTION;" % (thr * 2600), db))
            for p in both:
                p.communicate(timeout=thr * 12 + 30)
            _f1039_wait(lambda: sides()[0] == 2, 15, first[0])
            time.sleep(6)
            across = sides()
            stop(first)
            if across[0] == 2:
                break
            print("LoggingFixes: %d of 2 waits on one blocker were logged, attempt %d" % (across[0], attempt + 1))
        R.check(G, "two waits on one blocker, several passes: a blocking row for each",
                across == (2, 2, 2), "blocked, blocking, locks: %s" % (across,))
        run("DROP TABLE dbo." + blk + ";", db)
        first = start()
        _f1039_wait(lambda: sides()[0] == 2, 60, first[0])
        time.sleep(6)
        R.check(G, "two waits on one blocker, one pass: a blocking row for each",
                sides() == (2, 2, 2), "blocked, blocking, locks: %s" % (sides(),))
        stop(first)
    finally:
        reset()
        if touched_bpr:
            set_config(server, password, "blocked process threshold (s)", 0)
            set_config(server, password, "show advanced options", orig_show)
        run(drop_db)


# What Amazon RDS refuses in CREATE EVENT SESSION, as a server DDL trigger.
# The allowed event_file folder is the folder of the error log.
FAKE_RDS_TRIGGER = r"""CREATE TRIGGER sp_HumanEvents_test_rds
ON ALL SERVER FOR CREATE_EVENT_SESSION, ALTER_EVENT_SESSION
AS
BEGIN
    DECLARE
        @c nvarchar(max) = EVENTDATA().value(N'(/EVENT_INSTANCE/TSQLCommand/CommandText)[1]', N'nvarchar(max)'),
        @log nvarchar(4000) = CONVERT(nvarchar(4000), SERVERPROPERTY('ErrorLogFileName')),
        @s nvarchar(max), @m nvarchar(2000) = N'', @p integer, @file nvarchar(4000);
    SET @log = LEFT(@log, LEN(@log) - CHARINDEX(N'\', REPLACE(REVERSE(@log), N'/', N'\')) + 1);
    SET @s = UPPER(REPLACE(REPLACE(REPLACE(REPLACE(@c, N' ', N''), NCHAR(10), N''), NCHAR(13), N''), NCHAR(9), N''));
    IF CHARINDEX(N'MEMORY_PARTITION_MODE=PER_', @s) > 0
        SET @m += N'Only ''NONE'' is allowed for memory_partition_mode. ';
    SET @p = CHARINDEX(N'RING_BUFFER(SETMAX_MEMORY=', @s);
    IF @p > 0 AND ISNULL(NULLIF(TRY_CONVERT(bigint, LEFT(SUBSTRING(@s, @p + 26, 30), PATINDEX(N'%[^0-9]%', SUBSTRING(@s, @p + 26, 30) + N'x') - 1)), 0), 999999) > 4096
        SET @m += N'ring buffer target memory cannot exceed 4 MB. ';
    SET @p = CHARINDEX(N'WITH(MAX_MEMORY=', @s);
    IF @p > 0 AND TRY_CONVERT(bigint, LEFT(SUBSTRING(@s, @p + 16, 30), PATINDEX(N'%[^0-9]%', SUBSTRING(@s, @p + 16, 30) + N'x') - 1)) > 4096
        SET @m += N'max_memory can''t exceed 4 MB. ';
    SET @p = CHARINDEX(N'MAX_EVENT_SIZE=', @s);
    IF @p > 0 AND TRY_CONVERT(bigint, LEFT(SUBSTRING(@s, @p + 15, 30), PATINDEX(N'%[^0-9]%', SUBSTRING(@s, @p + 15, 30) + N'x') - 1)) > 4096
        SET @m += N'max_event_size can''t exceed 4 MB. ';
    IF CHARINDEX(N'PACKAGE0.EVENT_FILE', @s) > 0
    BEGIN
        SET @p = CHARINDEX(N'MAX_FILE_SIZE=', @s);
        IF @p = 0 OR TRY_CONVERT(bigint, LEFT(SUBSTRING(@s, @p + 14, 30), PATINDEX(N'%[^0-9]%', SUBSTRING(@s, @p + 14, 30) + N'x') - 1)) > 100
            SET @m += N'max file size can''t exceed 100 MB. ';
        SET @p = CHARINDEX(N'''', @c, CHARINDEX(N'FILENAME', UPPER(@c))) + 1;
        SET @file = SUBSTRING(@c, @p, CHARINDEX(N'''', @c, @p) - @p);
        IF LOWER(LEFT(@file, LEN(@log))) <> LOWER(@log)
            SET @m += N'event_file target is allowed only to ' + @log + N' ';
    END;
    IF @m <> N''
    BEGIN
        RAISERROR(N'%s', 16, 1, @m);
        ROLLBACK;
    END;
END;"""


def group_rds(server, password, R, caps):
    """sp_HumanEvents on Amazon RDS. Off RDS the session text is unchanged.
    The RDS half runs only on a throwaway server (SPHE_TEST_FAKE_RDS=1, set by
    the workflow) with no rdsadmin database, and removes what it creates."""
    G = "RDS"
    out, _ = _sqlcmd(server, password,
                     "SET NOCOUNT ON; SELECT 'RESULT|rds|' + CASE WHEN DB_ID(N'rdsadmin') IS NULL THEN '0' ELSE '1' END;")
    if "RESULT|rds|0" not in out:
        print("[rds] skipped: the server has an rdsadmin database")
        return

    def run(sql, database="master", **kwargs):
        o, e = _sqlcmd(server, password, sql, database, **kwargs)
        return o + "\n" + e

    def keeper(event_type, target, extra=""):
        return run("EXECUTE dbo.sp_HumanEvents @event_type = N'%s', @keep_alive = 1, "
                   "@target_output = N'%s'%s;" % (event_type, target, extra))

    def drop_keeper(event_type):
        sname = session_name(event_type)
        run("IF EXISTS (SELECT 1 FROM sys.server_event_sessions WHERE name = N'%s') "
            "EXECUTE (N'DROP EVENT SESSION %s ON SERVER;');" % (sname, sname))

    # recompiles has the shortest DDL, which sqlcmd prints whole
    ring = keeper("recompiles", "ring_buffer", ", @debug = 1")
    drop_keeper("recompiles")
    xel = keeper("recompiles", "event_file", ", @debug = 1")
    drop_keeper("recompiles")
    for text in ("MEMORY_PARTITION_MODE = PER_CPU", "max_memory = 102400",
                 "MAX_MEMORY = 102400KB", "MAX_EVENT_SIZE = 0KB"):
        R.check(G, "off RDS: session text has %s" % text, text in ring, ring[-600:])
    R.check(G, "off RDS: event_file has a bare name and 1024 MB files",
            "filename = N'keeper_HumanEvents_recompiles.xel', max_file_size = 1024" in xel, xel[-600:])

    if os.environ.get("SPHE_TEST_FAKE_RDS") != "1":
        print("[rds] the fake RDS checks were skipped: SPHE_TEST_FAKE_RDS is not set")
        return

    db = "sp_HumanEvents_test_rds"
    logged = "compiles" if caps["compile_events"] else "recompiles"
    try:
        run("CREATE DATABASE rdsadmin; CREATE DATABASE %s;" % db)
        o = run("SET QUOTED_IDENTIFIER ON; EXECUTE (N'%s');" % _esc(FAKE_RDS_TRIGGER))
        R.check(G, "fake RDS trigger installed", not find_sql_errors(o), o[-600:])
        o = run("CREATE EVENT SESSION HumanEvents_trial_rds_0 ON SERVER ADD EVENT sqlos.wait_completed "
                "WITH (MAX_MEMORY = 102400KB, MEMORY_PARTITION_MODE = PER_CPU);")
        R.check(G, "fake RDS refuses PER_CPU", "Only 'NONE'" in o, o[-600:])

        for target in ("ring_buffer", "event_file"):
            o = run("EXECUTE dbo.sp_HumanEvents @event_type = N'waits', @seconds_sample = 1, "
                    "@target_output = N'%s';" % target)
            R.check(G, "one-shot %s runs" % target,
                    not find_sql_errors(o) and "Msg 50000" not in o, o[-600:])
            R.check(G, "one-shot %s says RDS allows 4 MB" % target,
                    "Amazon RDS allows 4 MB of session memory." in o, o[-600:])

        o = keeper(logged, "ring_buffer", ", @max_memory_kb = 8000, @debug = 1")
        drop_keeper(logged)
        R.check(G, "a larger @max_memory_kb is lowered and said", "lowered from 8000 to 4096" in o, o[-600:])
        o = keeper("recompiles", "ring_buffer", ", @max_memory_kb = 2048, @debug = 1")
        drop_keeper("recompiles")
        for text in ("max_memory = 2048", "MAX_MEMORY = 2048KB", "MEMORY_PARTITION_MODE = NONE",
                     "MAX_EVENT_SIZE = 4096KB"):
            R.check(G, "session text has %s" % text, text in o, o[-600:])
        R.check(G, "a smaller @max_memory_kb gets no message", "Amazon RDS allows" not in o, o[-600:])

        o = keeper(logged, "event_file")
        R.check(G, "event_file keeper is created", not find_sql_errors(o), o[-600:])
        o = run("SET NOCOUNT ON; SELECT 'RESULT|path|' + CASE WHEN CONVERT(nvarchar(4000), f.value) "
                "LIKE N'%%[/\\\\]keeper[_]HumanEvents[_]%s.xel' THEN '1' ELSE '0' END "
                "FROM sys.server_event_sessions AS s JOIN sys.server_event_session_fields AS f "
                "ON f.event_session_id = s.event_session_id AND f.name = N'filename' "
                "WHERE s.name = N'%s';" % (logged, session_name(logged)))
        R.check(G, "event_file keeper has a full path", "RESULT|path|1" in o, o[-600:])
        run("DECLARE @s nvarchar(200) = N'SELECT TOP (1) name FROM sys.objects WHERE name <> N''' "
            "+ CONVERT(nvarchar(36), NEWID()) + N''';'; EXECUTE (@s); WAITFOR DELAY '00:00:11';", db)
        run("EXECUTE dbo.sp_HumanEvents @output_database_name = N'%s', @output_schema_name = N'dbo';" % db,
            query_timeout=12)
        o = run("SET NOCOUNT ON; SELECT 'RESULT|logged|' + CASE WHEN EXISTS (SELECT 1 FROM dbo.%s) "
                "THEN '1' ELSE '0' END;" % session_name(logged), db)
        R.check(G, "logging reads an event_file with a full path", "RESULT|logged|1" in o, o[-600:])
    finally:
        sweep_he_sessions(server, password)
        run("IF EXISTS (SELECT 1 FROM sys.server_triggers WHERE name = N'sp_HumanEvents_test_rds') "
            "DROP TRIGGER sp_HumanEvents_test_rds ON ALL SERVER;")
        for name in ("rdsadmin", db):
            run("IF DB_ID(N'%s') IS NOT NULL BEGIN ALTER DATABASE %s SET SINGLE_USER WITH ROLLBACK IMMEDIATE; "
                "DROP DATABASE %s; END;" % (name, name, name))


def group_sample_attribution(server, password, R, caps):
    """Cases for issue #1264: what a one-shot sample counts, and which statement
    its numbers and text belong to.

    1. @requested_memory_mb limits the executions and totals, not only the plans.
    2. compiles with @object_name returns only that object's parameterization rows.
    3. An event_file sample that lost its first file warns, another does not.
    4. The statement text of a query row belongs to the plan of that row.
    5. Two statements of one procedure with the same wait type are two rows.
    3 uses a copy of the procedure with event files of 3 MB."""
    G = "SampleAttribution"
    db = "sp_HumanEvents_test_1264"
    host = "he_1264_test"
    work_host = "he_1264_work"
    proc_name = QS_PROC_DB + ".dbo.sp_HumanEvents"
    drop = ("SET NOCOUNT ON; IF DB_ID(N'" + db + "') IS NOT NULL BEGIN "
            "ALTER DATABASE [" + db + "] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; "
            "DROP DATABASE [" + db + "]; END;")

    def run(sql, database=db):
        out, err = _sqlcmd(server, password, "SET NOCOUNT ON; " + sql, database=database)
        return out + "\n" + err

    def session_up():
        return _f1039_objects(
            server, password, "master",
            "SELECT 'RESULT|v|' + CONVERT(varchar(11), COUNT(*)) FROM sys.dm_xe_sessions AS s "
            "WHERE EXISTS (SELECT 1 FROM sys.dm_exec_sessions AS es WHERE es.host_name = N'" + host + "' "
            "AND s.name LIKE N'HumanEvents[_]%[_]' + CONVERT(nvarchar(11), es.session_id))"
            + _F1039_EVENTS_ON + ";") not in (None, "0")

    def sample(params, sql, procedure=proc_name, seconds=8):
        args = _sqlcmd_prefix() + ["-S", server, "-U", "sa", "-P", password]
        proc = subprocess.Popen(
            args + ["-d", "master", "-W", "-h", "-1", "-y", "0", "-s", "^", "-w", "65535",
                    "-H", host, "-t", "150", "-Q",
                    "SET NOCOUNT ON; EXECUTE " + procedure + " @seconds_sample = %d, " % seconds +
                    "@client_hostname = N'" + work_host + "', " + params + ";"],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        if _f1039_wait(session_up, 60, proc):
            time.sleep(1)
            subprocess.run(args + ["-d", db, "-H", work_host, "-Q", "SET NOCOUNT ON; " + sql],
                           capture_output=True, timeout=60)
        try:
            out, err = proc.communicate(timeout=180)
        except subprocess.TimeoutExpired:
            proc.kill()
            out, err = proc.communicate()
        return (out + err).decode("utf-8", errors="replace")

    def lines(text, first):
        return [line.split("^") for line in text.splitlines() if line.startswith(first + "^")]

    def sorts(numbers):
        """The same query with other literals: one hash pair, one plan handle for each."""
        return "".join(
            "EXECUTE (N'DECLARE @f char(200); SELECT @f = b.filler FROM dbo.big AS b "
            "WHERE b.id <= %d ORDER BY b.filler OPTION (MAXDOP 1);'); " % n for n in numbers)

    _sqlcmd(server, password, drop)
    try:
        # 130 has no memory grant feedback, which gives a small sort the grant of a large one
        setup = run("CREATE DATABASE [" + db + "]; ALTER DATABASE [" + db + "] "
                    "SET COMPATIBILITY_LEVEL = 130;", "master")
        setup += run(
            "CREATE TABLE dbo.big (id integer NOT NULL PRIMARY KEY, filler char(200) NOT NULL); "
            "INSERT dbo.big (id, filler) SELECT TOP (200000) "
            "ROW_NUMBER() OVER (ORDER BY (SELECT NULL)), CONVERT(char(36), NEWID()) "
            "FROM sys.all_columns AS a CROSS JOIN sys.all_columns AS b; "
            "UPDATE STATISTICS dbo.big WITH FULLSCAN;")
        for body in (
            "dbo.usp_sort @n integer AS DECLARE @f char(200); SELECT @f = b.filler FROM dbo.big AS b "
            "WHERE b.id <= @n ORDER BY b.filler OPTION (RECOMPILE, MAXDOP 1);",
            "dbo.usp_named AS SELECT named_q = COUNT_BIG(*) FROM dbo.big AS b WHERE b.id < 5;",
            "dbo.usp_waits AS WAITFOR DELAY '00:00:00.300'; WAITFOR DELAY '00:00:00.900';",
        ):
            setup += run("EXECUTE (N'CREATE PROCEDURE " + _esc(body) + "');")
        setup += run(
            "DECLARE @d nvarchar(max) = (SELECT m.definition FROM " + QS_PROC_DB + ".sys.sql_modules AS m "
            "WHERE m.object_id = OBJECT_ID(N'" + proc_name + "')), @old nvarchar(100) = N'ELSE N''1024'''; "
            "IF CHARINDEX(@old, @d) = 0 RAISERROR(N'marker not found', 16, 1); "
            "SET @d = REPLACE(@d, @old, N'ELSE N''3'''); "
            "SET @d = STUFF(@d, CHARINDEX(N'dbo.sp_HumanEvents', @d), LEN(N'dbo.sp_HumanEvents'), "
            "N'dbo.sp_HumanEvents_3mb'); EXECUTE sys.sp_executesql @d;")
        R.check(G, "setup: database, objects and a copy with small files",
                not find_sql_errors(setup), str(find_sql_errors(setup)))
        run(sorts([1001, 170000]) + "EXECUTE dbo.usp_sort 10; EXECUTE dbo.usp_named; EXECUTE dbo.usp_waits;")

        # ----- 1: only the executions that asked for the memory -------------
        small = list(range(1001, 1013))
        for target in ("ring_buffer", "event_file"):
            text = sample(
                "@event_type = N'query', @query_duration_ms = 0, @requested_memory_mb = 10, "
                "@target_output = N'" + target + "'",
                sorts(small[:6] + [170000] + small[6:]) +
                "EXECUTE dbo.usp_sort 1500; EXECUTE dbo.usp_sort 160000; EXECUTE dbo.usp_sort 1501; "
                "EXECUTE dbo.usp_sort 150000; EXECUTE dbo.usp_sort 1502;", seconds=15)
            rows = [r for r in _qs_parse(text)[0] if "b.filler FROM dbo.big" in r["statement"]]
            got = sorted((r["object"], r["executions"], r["total_rows"].split(".")[0]) for r in rows)
            R.check(G, "1: " + target + ": counts and rows are those of the large sorts only",
                    got == [("NULL", "1", "170000"), ("usp_sort", "2", "310000")],
                    "%s %s" % (got, find_sql_errors(text)))
            R.check(G, "1: " + target + ": the text is the one of the large sort",
                    [r for r in rows if "b.id <= 170000" in r["statement"]] != [], str(got))

        # ----- 4: the plan and the text have the same literal ---------------
        text = sample("@event_type = N'query', @query_duration_ms = 0", sorts(small))
        rows = [r for r in _qs_parse(text)[0] if "b.filler FROM dbo.big" in r["statement"]]
        literal = [re.search(r"b\.id <= (\d+)", r["statement"]) for r in rows]
        R.check(G, "4: one row for all literals, with a plan for the literal of its text",
                len(rows) == 1 and rows[0]["executions"] == "12" and literal[0] is not None
                and 'ConstValue="(%s)"' % literal[0].group(1) in rows[0]["plan"],
                "%s %s" % ([(r["statement"][:160], r["executions"]) for r in rows], find_sql_errors(text)))

        # ----- 2: parameterization rows of the named procedure --------------
        if caps["compile_events"] and caps["param_events"]:
            # a new alias each time, so that the ad hoc query compiles too
            for named, want in (("", 2), (", @object_name = N'usp_named'", 1)):
                text = sample("@event_type = N'compiles'" + named,
                              "EXECUTE sys.sp_recompile N'dbo.usp_named'; EXECUTE dbo.usp_named; "
                              "EXECUTE (N'SELECT other_%d = COUNT_BIG(*) FROM dbo.big AS b "
                              "JOIN dbo.big AS b2 ON b2.id = b.id WHERE b.id < 6;');" % want)
                rows = lines(text, "parameterization opportunities")
                if not named and not rows and not find_sql_errors(text):
                    # some builds have the event and do not raise it (2017 CU31 on Linux)
                    print("SampleAttribution: no parameterization events here, case 2 left out.")
                    break
                R.check(G, "2: %d parameterization row(s) %s @object_name" % (want, "with" if named else "without"),
                        len(rows) == want, "%s %s" % (rows, find_sql_errors(text)))

        # ----- 3: a first event file that is gone ---------------------------
        def full(text):
            return [line for line in text.splitlines()
                    if line.startswith("Warning: ") and "event files" in line]

        marker = "DECLARE @n bigint; SELECT @n = COUNT_BIG(*) FROM dbo.big AS early_marker; "
        fill = ("DECLARE @i integer = 1, @s nvarchar(max) = N'DECLARE @n bigint; SELECT @n = COUNT_BIG(*) FROM "
                "dbo.big AS b WHERE b.id = 1 /*' + REPLICATE(CONVERT(nvarchar(max), N'x'), 10000) + N'*/;'; "
                "DECLARE @until datetime2(7) = DATEADD(SECOND, %d, SYSDATETIME()); "
                "WHILE @i <= %d AND SYSDATETIME() < @until BEGIN EXECUTE (@s); SET @i += 1; END;")
        files = "@event_type = N'query', @skip_plans = 1, @query_duration_ms = 0, @target_output = N'event_file', @max_memory_kb = 4096"
        for label, extra, lost in (("rolled over", fill, True), ("not full", "", False)):
            # a batch each, so that the filler has its own sql_text
            # a slow server can write too few events to fill the files, so take
            # a longer sample with more events then
            for seconds in (8, 20, 35):
                text = sample(files, "EXECUTE (N'" + marker + "'); WAITFOR DELAY '00:00:01'; "
                              + (extra % (seconds - 3, seconds * 625) if extra else ""),
                              "[" + db + "].dbo.sp_HumanEvents_3mb", seconds=seconds)
                kept = [r for r in _qs_parse(text)[0] if "AS early_marker" in r["statement"]
                        and "SELECT @n" in r["statement"][:40]]
                if not lost or not kept:
                    break
            R.check(G, "3: files " + label + ": first event " + ("lost, with a warning" if lost else "kept, no warning"),
                    (not kept) == lost and bool(full(text)) == lost,
                    "kept=%d warnings=%s %s" % (len(kept), full(text), find_sql_errors(text)))

        # ----- 5: waits of two statements -----------------------------------
        text = sample("@event_type = N'waits', @wait_type = N'WAITFOR', @wait_duration_ms = 100",
                      "EXECUTE dbo.usp_waits; EXECUTE dbo.usp_waits; EXECUTE sys.sp_recompile N'dbo.usp_waits';")
        rows = lines(text, "total waits by query and database")
        got = sorted((r[5], re.sub(r"^<\?statement_text |\?>$", "", r[9]).strip()) for r in rows)
        R.check(G, "5: one row for each statement that waited, with its own text",
                got == [("2", "WAITFOR DELAY '00:00:00.300';"), ("2", "WAITFOR DELAY '00:00:00.900';")],
                "%s %s" % (got, find_sql_errors(text)))
    finally:
        _sqlcmd(server, password, drop)


# Every group, in run order, with the CI part that runs it (--part k/PART_COUNT).
# CI runs each part on its own server, so balance the parts by the seconds in
# the [timing] lines, not by the number of groups.
PART_COUNT = 3
def group_xml_end_mark(server, password, R, caps):
    """?> in a query text becomes ? >, in the live samples (#1147)."""
    G = "XmlEndMark"
    db = "sp_HumanEvents_test_xml"
    drop = ("IF DB_ID(N'" + db + "') IS NOT NULL BEGIN ALTER DATABASE [" + db +
            "] SET SINGLE_USER WITH ROLLBACK IMMEDIATE; DROP DATABASE [" + db + "]; END;")

    def run(sql, database="master"):
        out, err = _sqlcmd(server, password, "SET NOCOUNT ON; " + sql, database=database)
        return out + "\n" + err

    run(drop)
    run("CREATE DATABASE [" + db + "];")
    run("CREATE TABLE dbo.t (i integer NOT NULL, v integer NOT NULL); INSERT dbo.t VALUES (1, 1);", db)
    run("EXECUTE (N'CREATE PROCEDURE dbo.p AS SELECT /*hp_end?> ?>>*/ COUNT_BIG(*) FROM dbo.t AS t "
        "OPTION (RECOMPILE);');", db)
    select = "EXECUTE sys.sp_executesql N'SELECT /*hp_end?> ?>>*/ COUNT_BIG(*) FROM dbo.t AS t;';"
    work = select + " EXECUTE dbo.p; " * 3
    hold = ("BEGIN TRANSACTION; UPDATE dbo.t SET v += 1 /*hp_end?> ?>>*/; "
            "WAITFOR DELAY '00:00:12'; ROLLBACK;")
    wait = "SELECT /*hp_end?> ?>>*/ COUNT_BIG(*) FROM dbo.t AS t;"
    # the session is running, and it is the one of the sample started here
    started = ("SELECT 'RESULT|ready' FROM sys.dm_xe_sessions AS s JOIN sys.dm_exec_sessions AS es "
               "ON s.name LIKE N'HumanEvents[_]%[_]' + CONVERT(nvarchar(11), es.session_id) "
               "WHERE es.host_name = N'he_xml';")
    # the update of the holder has its row lock
    locked = ("SELECT TOP (1) 'RESULT|ready' FROM sys.dm_tran_locks AS l WHERE l.resource_database_id = DB_ID(N'" +
              db + "') AND l.resource_type = N'RID' AND l.request_mode = N'X' AND l.request_status = N'GRANT';")

    def ready(sql, proc):
        return _f1039_wait(lambda: "RESULT|ready" in run(sql), 60, proc)

    cases = [("query", "@query_duration_ms = 0", 10), ("recompiles", "@seconds_sample = 8", 8)]
    if caps["compile_events"]:
        cases.append(("compiles", "@seconds_sample = 8", 8))
    cases.append(("blocking", "@blocking_duration_ms = 1000", 20))
    cases.append(("waits", "@wait_duration_ms = 1", 20))
    try:
        # A busy server can send a blocked process report late or not at all, and then
        # the sample is empty: neither form of the text is in it. Only that is run again.
        cases = [case + (2,) if case[0] == "blocking" else case + (0,) for case in cases]
        while cases:
            et, extra, seconds, again = cases.pop(0)
            call = "EXECUTE dbo.sp_HumanEvents @event_type = N'%s', @database_name = N'%s'" % (et, db)
            if "@seconds_sample" not in extra:
                call += ", @seconds_sample = %d" % seconds
            p = _f1039_start(server, password, "SET NOCOUNT ON; " + call + ", " + extra + ";", "he_xml")
            R.check(G, "%s: the event session starts" % et, ready(started, p), "not seen")
            time.sleep(1)  # the session is listed before its events are on
            if et in ("blocking", "waits"):
                holder = _sqlcmd_popen(server, password, hold, database=db)
                R.check(G, "%s: the holder has its lock" % et, ready(locked, holder), "not seen")
                run(wait, db)
                holder.communicate(timeout=60)
            else:
                for _ in range(3):
                    # a cached plan does not compile again
                    run("ALTER DATABASE SCOPED CONFIGURATION CLEAR PROCEDURE_CACHE; " + work, db)
            out = b"".join(p.communicate(timeout=120)).decode("utf-8", errors="replace")
            if again and "hp_end" not in out and not find_sql_errors(out):
                print("XmlEndMark: no blocked process report in the sample, %d more tries" % again)
                cases.insert(0, (et, extra, seconds, again - 1))
                continue
            R.check(G, "%s: the sample has no errors" % et, not find_sql_errors(out),
                    str(find_sql_errors(out))[:300])
            R.check(G, "%s: ?> in the text is shown as ? >" % et,
                    "hp_end? > ? >>" in out and "hp_end?>" not in out,
                    "shown %d, raw %d: %d chars %s" % (out.count("hp_end? > ? >>"), out.count("hp_end?>"), len(out), " ".join(out.split())[:300]))
    finally:
        run(drop)


GROUPS = (
    (group_smoke, 1),
    (group_matrix_base, 1),
    (group_matrix_filters, 1),
    (group_debug_ddl, 1),
    (group_rds, 1),
    (group_live_sample, 3),
    (group_orphan_cleanup, 2),
    (group_startup, 1),
    (group_collector, 3),
    (group_collector_fixes, 3),
    (group_collector_blocking, 2),
    (group_collector_views, 3),
    (group_collector_collision, 3),
    (group_review_misc, 3),
    (group_collector_restart_targets, 1),
    (group_samples_and_logging, 3),
    (group_logging_views, 3),
    (group_blocking_sample, 2),
    (group_lock_names, 1),
    (group_sample_names, 2),
    (group_query_samples, 2),
    (group_query_sample_messages, 1),
    (group_logging_fixes, 1),
    (group_foreign_names, 1),
    (group_compiles_and_waits, 1),
    (group_xml_end_mark, 1),
    (group_sample_attribution, 3),
    (group_blockviewer_analysis, 2),
    (group_blockviewer_chains, 2),
    (group_blockviewer_logging, 2),
    (group_blockviewer_findings, 2),
    (group_blockviewer_pairs, 2),
    (group_blockviewer_results, 2),
    (group_blockviewer_objects, 2),
    (group_blockviewer_dst, 2),
    (group_blockviewer_time_zone, 2),
    (group_blockviewer_sources, 2),
    (group_blockviewer_access, 2),
)


def select_groups(part):
    """The groups to run: all of them, or those of one part ("k/n"). Exits if a
    group_* function is not in GROUPS exactly once, with a part that exists."""
    listed = [func.__name__ for func, _ in GROUPS]
    wrong = [n for n in globals() if n.startswith("group_") and listed.count(n) != 1]
    wrong += [f.__name__ for f, p in GROUPS if p not in range(1, PART_COUNT + 1)]
    if wrong:
        sys.exit("ERROR: each group must be in GROUPS once, in one part: %s"
                 % ", ".join(wrong))
    if part is None:
        return [func for func, _ in GROUPS]
    wanted = ["%d/%d" % (k, PART_COUNT) for k in range(1, PART_COUNT + 1)]
    if part not in wanted:
        sys.exit("ERROR: --part must be one of %s" % ", ".join(wanted))
    return [func for func, p in GROUPS if p == wanted.index(part) + 1]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--server", default="SQL2022")
    ap.add_argument("--password", default="L!nt0044")
    ap.add_argument("--part", help="run one part of the groups, such as 1/3")
    args = ap.parse_args()
    groups = select_groups(args.part)

    try:
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    except Exception:
        pass

    print("Running sp_HumanEvents DDL-validity tests against %s..." % args.server)
    print()

    caps, _raw = detect_caps(args.server, args.password)
    if not caps["installed"]:
        print("ERROR: dbo.sp_HumanEvents is not installed in master on %s." % args.server)
        print("Install sp_HumanEvents.sql before running this harness.")
        sys.exit(1)
    if caps["azure"]:
        print("ERROR: this harness targets a box-product instance "
              "(server-scoped sessions); the target reports Azure SQL DB.")
        sys.exit(1)

    print("Server: v=%d mv=%d  compile_events=%s  param_events=%s  bpr=%d"
          % (caps["v"], caps["mv"], caps["compile_events"],
             caps["param_events"], caps["bpr"]))

    R = Results()

    # ----- session hygiene: idempotent start ------------------------------
    sweep_he_sessions(args.server, args.password)
    before = list_he_sessions(args.server, args.password)
    print("Sessions before run (post-sweep): %s" % (before if before else "(none)"))
    print()

    # ----- blocked process report: blocking needs threshold > 0 ----------
    touched_bpr = False
    orig_show = None
    if caps["bpr"] == 0:
        orig_show = get_config(args.server, args.password, "show advanced options")
        set_config(args.server, args.password, "show advanced options", 1)
        set_config(args.server, args.password, "blocked process threshold (s)", 5)
        touched_bpr = True
        print("blocked process threshold was 0; temporarily set to 5 for the "
              "blocking cases (will be restored).")
        print()

    try:
        for group in groups:
            group(args.server, args.password, R, caps)
    finally:
        # ----- session hygiene: measure leaks, then sweep ----------------
        after_tests = list_he_sessions(args.server, args.password)
        sweep_he_sessions(args.server, args.password)
        after_final = list_he_sessions(args.server, args.password)

        # ----- restore blocked process report ----------------------------
        if touched_bpr:
            set_config(args.server, args.password, "blocked process threshold (s)", 0)
            set_config(args.server, args.password, "show advanced options",
                       orig_show if orig_show is not None else 0)
            now_bpr = get_config(args.server, args.password, "blocked process threshold (s)")
            R.check("Hygiene", "blocked process threshold restored to 0",
                    now_bpr == 0, "bpr now %s" % now_bpr)

    R.check("Hygiene", "zero net Extended Events sessions after the run",
            after_tests == before,
            "leaked: %s" % [s for s in after_tests if s not in before])
    R.check("Hygiene", "no sp_HumanEvents sessions remain after sweep",
            after_final == before,
            "still present: %s" % after_final)

    print()
    print("Sessions after tests (pre-final-sweep): %s"
          % (after_tests if after_tests else "(none)"))
    print("Sessions after final sweep:             %s"
          % (after_final if after_final else "(none)"))
    net_new = [s for s in after_tests if s not in before]
    print("Net-new sessions (diff):                %s"
          % (net_new if net_new else "(none)  -> zero net"))
    print()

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
