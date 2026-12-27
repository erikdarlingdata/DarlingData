#!/usr/bin/env python3
"""Assertion tests for sp_QuickieCache.

    python run_tests.py --server SQL2022 --password <sa password>

Installs the procedure in its own scratch database (QC_TEST_DATABASE) and
drops the database at the end. Needs pwsh. Never installs in master.

The procedure reads the live plan cache, so most groups run a copy that reads
made-up tables instead: T.workload(rows) fills them and returns the copy's
name. Every share and score is then known before the call. To add a test,
write a group_ function and add it to GROUPS.
"""

import argparse
import atexit
import base64
import contextlib
import datetime
from decimal import Decimal, ROUND_HALF_UP
import json
import os
import re
import subprocess
import sys
import threading
import time
import traceback
import uuid
from xml.etree import ElementTree

HERE = os.path.dirname(os.path.abspath(__file__))
SOURCE = os.path.join(os.path.dirname(HERE), "sp_QuickieCache.sql")
# Two runs on one server at the same time need two names.
DATABASE = os.environ.get("QC_TEST_DATABASE", "quickiecache_test")
PROCEDURE = "dbo.sp_QuickieCache"

# Reads one JSON request per line, answers with one JSON line.
CLIENT = r"""
$ErrorActionPreference = 'Stop'
[Console]::InputEncoding = [Text.UTF8Encoding]::new($false)
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
$script:messages = [Collections.Generic.List[object]]::new()
function Add-Errors($errors) {
    foreach ($e in $errors) {
        $script:messages.Add(@{number = $e.Number; severity = [int]$e.Class; text = $e.Message})
    }
}
while ($null -ne ($line = [Console]::In.ReadLine())) {
    $request = $line | ConvertFrom-Json
    $script:messages.Clear()
    $sets = [Collections.Generic.List[object]]::new()
    $connection = $null
    try {
        $connection = [System.Data.SqlClient.SqlConnection]::new($request.connection)
        $connection.FireInfoMessageEventOnUserErrors = $true
        $connection.add_InfoMessage({ param($s, $a) Add-Errors $a.Errors })
        $connection.Open()
        foreach ($batch in $request.batches) {
            $command = $connection.CreateCommand()
            $command.CommandText = $batch
            $command.CommandTimeout = 170
            $reader = $command.ExecuteReader()
            do {
                if ($reader.FieldCount -gt 0) {
                    $columns = @(for ($i = 0; $i -lt $reader.FieldCount; $i++) { $reader.GetName($i) })
                    $rows = [Collections.Generic.List[object]]::new()
                    while ($reader.Read()) {
                        $row = [object[]]::new($reader.FieldCount)
                        for ($i = 0; $i -lt $reader.FieldCount; $i++) {
                            if ($reader.IsDBNull($i)) { continue }
                            $value = $reader.GetValue($i)
                            if ($value -is [datetime]) { $value = $value.ToString('yyyy-MM-ddTHH:mm:ss.fff') }
                            elseif ($value -is [byte[]]) { $value = '0x' + [Convert]::ToHexString($value) }
                            elseif ($value -is [timespan] -or $value -is [datetimeoffset] -or $value -is [guid]) { $value = "$value" }
                            $row[$i] = $value
                        }
                        $rows.Add($row)
                    }
                    $sets.Add(@{columns = $columns; rows = $rows})
                }
            } while ($reader.NextResult())
            $reader.Close()
        }
    }
    catch {
        $e = $_.Exception.GetBaseException()
        if ($e -is [System.Data.SqlClient.SqlException]) { Add-Errors $e.Errors }
        else { $script:messages.Add(@{number = 0; severity = 16; text = "$e"}) }
    }
    # A held connection stays open, with its transaction, until the process ends.
    if (-not $request.hold -and $null -ne $connection) { $connection.Dispose() }
    [Console]::Out.WriteLine((@{messages = $script:messages; sets = $sets} | ConvertTo-Json -Depth 6 -Compress))
}
"""


class Results:
    def __init__(self):
        self.items = []

    def check(self, group, name, condition, detail=""):
        self.items.append({"group": group, "name": name,
                           "passed": bool(condition), "detail": str(detail)})

    @property
    def passed(self):
        return sum(1 for i in self.items if i["passed"])

    @property
    def failed(self):
        return sum(1 for i in self.items if not i["passed"])


class ResultSet(list):
    """The rows of one result set as dictionaries; .columns is there when it has no rows."""

    def __init__(self, columns, rows):
        # A column with no name, or a name used twice, gets its position added.
        self.columns = []
        for i, name in enumerate(columns):
            self.columns.append(name if name and name not in self.columns else "%s#%d" % (name, i))
        super().__init__(dict(zip(self.columns, row)) for row in rows)


class Output:
    """What one call returned: .messages, .errors (severity 11 and up) and .sets."""

    def __init__(self, reply):
        self.messages = reply["messages"]
        self.errors = [m for m in self.messages if m["severity"] >= 11]
        # Result sets are told apart by their order here, and by their column
        # names (see with_columns): SqlClient hands them over one at a time.
        self.sets = [ResultSet(s["columns"], s["rows"]) for s in reply["sets"]]

    def with_columns(self, *columns):
        """The result sets that have all of these columns."""
        return [s for s in self.sets if set(columns) <= set(s.columns)]


class Client:
    """One pwsh process that runs batches."""

    def __init__(self):
        self.process = subprocess.Popen(
            [os.environ.get("PWSH_BIN", "pwsh"), "-NoProfile", "-NonInteractive",
             "-EncodedCommand", base64.b64encode(CLIENT.encode("utf-16-le")).decode()],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)

    def send(self, connection, batches, hold=False):
        request = {"connection": connection, "batches": batches, "hold": hold}
        self.process.stdin.write((json.dumps(request) + "\n").encode())
        self.process.stdin.flush()

    def receive(self):
        line = self.process.stdout.readline()
        if not line:
            raise RuntimeError("the pwsh client ended without an answer")
        return Output(json.loads(line.decode("utf-8")))

    def close(self):
        self.process.kill()
        self.process.wait()


class Tester:
    """Runs SQL and the procedure on one server."""

    def __init__(self, server, password):
        self.server, self.password = server, password
        self.client = Client()

    def connection(self, database, app="qc_test"):
        """The connection string for one database."""
        def quoted(value):
            return '"%s"' % value.replace('"', '""')
        return ("Server=%s;Database=%s;User ID=sa;Password=%s;Application Name=%s;"
                "Encrypt=False;TrustServerCertificate=True"
                % (quoted(self.server), quoted(database), quoted(self.password), quoted(app)))

    def sql(self, sql, database=DATABASE, check=True):
        """Run a script (GO on its own line works). Raises on an error unless check=False."""
        batches = [b for b in re.split(r"(?im)^[ \t]*GO[ \t]*\r?$", sql) if b.strip()]
        self.client.send(self.connection(database), batches)
        out = self.client.receive()
        if check and out.errors:
            raise RuntimeError("Msg %(number)s, Level %(severity)s: %(text)s" % out.errors[0])
        return out

    def rows(self, select, database=DATABASE):
        """Run one SELECT and return its rows."""
        return self.sql(select, database).sets[0]

    def run_proc(self, parameters="", procedure=PROCEDURE, before=""):
        """Run the procedure (or a copy) and return its messages and every result set."""
        return self.sql("%s\nEXECUTE %s %s;" % (before, procedure, parameters), check=False)

    def install(self, name=PROCEDURE.split(".")[1], replacements=None):
        """Install the source file as dbo.<name>, with {old text: new text} replaced."""
        text = open(SOURCE, encoding="utf-8-sig").read()
        for old, new in (replacements or {}).items():
            # The whole file is replaced, so the text inside dynamic SQL is too.
            text, count = re.subn(re.escape(old) + r"(?![A-Za-z0-9_])", lambda m: new, text,
                                  flags=re.IGNORECASE)
            if not count:
                raise RuntimeError("install: '%s' is not in the procedure" % old)
        text = re.sub(r"dbo\.sp_QuickieCache\b", "dbo." + name, text)
        self.sql(text)
        return "dbo." + name

    def create(self):
        """Make the scratch database and install the procedure."""
        self.drop()
        self.sql("CREATE DATABASE %s;\nGO\nALTER DATABASE %s SET RECOVERY SIMPLE;"
                 % (DATABASE, DATABASE), "master")
        self.install()

    def drop(self):
        """Drop the scratch database."""
        self.sql("IF DB_ID(N'%s') IS NOT NULL BEGIN ALTER DATABASE %s SET SINGLE_USER WITH "
                 "ROLLBACK IMMEDIATE; DROP DATABASE %s; END;" % ((DATABASE,) * 3), "master")

    @contextlib.contextmanager
    def background(self, name, sql, until, timeout=30):
        """Hold a session that runs sql until the block ends; wait first until 'until' gives a row.

        {app} in until is the program_name of that session. The session stays
        connected after sql ends, so an open transaction stays open.
        """
        app = "qc_bg_%s_%d" % (name, os.getpid())
        until = until.replace("{app}", app)
        client, answer = Client(), []

        def read():
            with contextlib.suppress(Exception):
                answer.append(client.receive())

        try:
            client.send(self.connection(DATABASE, app), [sql], hold=True)
            reader = threading.Thread(target=read, daemon=True)
            reader.start()
            deadline = time.monotonic() + timeout
            while not self.rows(until):
                if answer and answer[0].errors:
                    raise RuntimeError("background %s: %s" % (name, answer[0].errors[0]["text"]))
                if time.monotonic() > deadline:
                    raise RuntimeError("background %s: no row in %ss from %s" % (name, timeout, until))
                time.sleep(0.2)
            yield app
        finally:
            client.close()
            # The server can take a moment to see that the client is gone.
            self.sql(
                "DECLARE @i integer = 0, @kill nvarchar(max) = N'';\n"
                "WHILE @i < 50 AND EXISTS (SELECT 1/0 FROM sys.dm_exec_sessions AS s "
                "WHERE s.program_name = N'{0}') BEGIN WAITFOR DELAY '00:00:00.100'; "
                "SET @i += 1; END;\n"
                "SELECT @kill += N'KILL ' + CONVERT(nvarchar(11), s.session_id) + N';' "
                "FROM sys.dm_exec_sessions AS s WHERE s.program_name = N'{0}';\n"
                "EXECUTE sys.sp_executesql @kill;".format(app))


TESTERS = {}


def begin(server, password, R, group):
    """Start a group: returns the Tester (database made once) and check(name, condition, detail)."""
    T = TESTERS.get((server, password))
    if T is None:
        T = TESTERS[(server, password)] = Tester(server, password)
        atexit.register(cleanup, server, password)
        T.create()

    def check(name, condition, detail=""):
        R.check(group, name, condition, detail)

    return T, check


def cleanup(server, password):
    """Drop the database and end the client of one server, once."""
    T = TESTERS.pop((server, password), None)
    if T:
        try:
            T.drop()
        finally:
            T.client.close()


def ran(check, name, out, sets):
    """Check that a call gave no error and this many result sets."""
    check(name, not out.errors and len(out.sets) == sets,
          "errors %s; %d result sets, %d expected: %s"
          % (out.errors[:3], len(out.sets), sets, [s.columns[:2] for s in out.sets]))


# What the copy of the procedure reads in place of the plan cache.
MADE = {
    "sys.dm_exec_query_stats": "dbo.made_query_stats",
    "sys.dm_exec_procedure_stats": "dbo.made_procedure_stats",
    "sys.dm_exec_function_stats": "dbo.made_function_stats",
    "sys.dm_exec_trigger_stats": "dbo.made_trigger_stats",
    "sys.dm_exec_cached_plans": "dbo.made_cached_plans",
    "sys.dm_exec_plan_attributes": "dbo.made_plan_attributes",
    # The server raises error 569 on a made-up handle, so these are made up too.
    "sys.dm_exec_sql_text": "dbo.made_sql_text",
    "sys.dm_exec_text_query_plan": "dbo.made_query_plan",
    "sys.dm_os_memory_clerks": "dbo.made_memory_clerks",
}

OBJECT_KINDS = ("procedure", "function", "trigger")


def row(kind="statement", hash=1, plan=None, execs=10, cpu=0, dur=0, reads=0, writes=0,
        grant=0, spills=0, rows=0, db=None, obj=None, created=2880, **more):
    """One row of a made-up workload.

    kind: statement, procedure, function, trigger, or plan (a cached plan with
    no stats). cpu and dur are total milliseconds, reads are physical reads,
    writes logical, grant total MB. created is minutes ago, or a 'yyyymmdd'
    string. db None is the scratch database. plan is a number that stands for
    the plan handle; rows with one number share a plan. A statement of a
    procedure has the procedure's plan number.
    A statement with obj is a statement of that module.
    more: sql, start, gen, shape, objtype, usecounts, size, text, cached.
    """
    r = dict(kind=kind, hash=hash, plan=hash if plan is None else plan, execs=execs, cpu=cpu,
             dur=dur, reads=reads, writes=writes, grant=grant, spills=spills, rows=rows,
             db=db or DATABASE, obj=obj, created=created, start=0, gen=1, shape=hash,
             objtype="Proc" if kind in OBJECT_KINDS else "Adhoc", usecounts=execs, size=16384,
             cached=True, text=None)
    r.update(more)
    r.setdefault("sql", r["plan"])
    return r


def handle(prefix, number):
    return "0x%s%036X" % (prefix, number)


def when(created):
    if isinstance(created, str):
        return "'%s'" % created
    return "DATEADD(MINUTE, -%d, GETDATE())" % created


MADE_TABLES = """
DROP TABLE IF EXISTS dbo.made_query_stats, dbo.made_procedure_stats, dbo.made_function_stats,
    dbo.made_trigger_stats, dbo.made_cached_plans, dbo.made_attributes, dbo.made_texts,
    dbo.made_memory_clerks;
%s
CREATE TABLE dbo.made_attributes (plan_handle varbinary(64) NOT NULL, dbid integer NOT NULL);
CREATE TABLE dbo.made_texts (handle varbinary(64) NOT NULL, dbid integer NULL, objectid integer NULL,
    text nvarchar(max) NOT NULL);
CREATE TABLE dbo.made_memory_clerks (type nvarchar(60) NOT NULL, pages_kb bigint NOT NULL);
GO
CREATE OR ALTER FUNCTION dbo.made_plan_attributes (@handle varbinary(64))
RETURNS TABLE AS RETURN
SELECT attribute = N'dbid', value = CONVERT(sql_variant, a.dbid)
FROM dbo.made_attributes AS a WHERE a.plan_handle = @handle;
GO
CREATE OR ALTER FUNCTION dbo.made_sql_text (@handle varbinary(64))
RETURNS TABLE AS RETURN
SELECT t.dbid, t.objectid, t.text FROM dbo.made_texts AS t WHERE t.handle = @handle;
GO
CREATE OR ALTER FUNCTION dbo.made_query_plan (@handle varbinary(64), @start integer, @end integer)
RETURNS TABLE AS RETURN
SELECT query_plan = CONVERT(nvarchar(max), NULL);
""" % "\n".join(
    # The outer join makes every column of the view nullable.
    "SELECT TOP (0) v.* INTO dbo.made_%s FROM (SELECT one = 1) AS o "
    "LEFT JOIN sys.dm_exec_%s AS v ON 1 = 0;" % (name, name)
    for name in ("query_stats", "procedure_stats", "function_stats", "trigger_stats",
                 "cached_plans"))


def insert(table, values):
    return "INSERT dbo.%s (%s) SELECT %s;" % (
        table, ", ".join(values), ", ".join(str(v) for v in values.values()))


def workload(self, rows, replacements=None, name="qc_made"):
    """Fill the made-up plan cache with these rows; return the copy that reads it.

    replacements are extra changes to the source, on top of MADE.
    """
    script, objects, plans, texts, modules = [], {}, {}, {}, {}
    # As on a server: the sql_handle of an object starts with 0x03, any other with 0x02.
    object_sql = {r["sql"] for r in rows if r["obj"] or r["objtype"] in ("Proc", "Trigger")}
    for r in rows:
        plan, sql = handle("0600", r["plan"]), handle("0300" if r["sql"] in object_sql else "0200", r["sql"])
        dbid = "DB_ID(N'%s')" % r["db"]
        times = {"last_execution_time": "GETDATE()"}
        texts.setdefault(sql, r["text"] or "SELECT /* made %d */ 1;" % r["sql"])
        if r["obj"]:
            objects[r["obj"]] = None
            modules[sql] = ("DB_ID(N'%s')" % r["db"], "OBJECT_ID(N'%s')" % r["obj"])
        if r["cached"]:
            plans.setdefault(plan, (r, dbid))
        if r["kind"] == "statement":
            per = max(r["execs"], 1)
            values = dict(
                query_hash="0x%016X" % r["hash"], query_plan_hash="0x%016X" % r["shape"],
                plan_handle=plan, sql_handle=sql, statement_start_offset=r["start"],
                statement_end_offset=-1, plan_generation_num=r["gen"],
                execution_count=r["execs"], total_logical_reads=r["reads"],
                total_logical_writes=r["writes"], max_dop=1,
                total_grant_kb=r["grant"] * 1024, total_used_grant_kb=r["grant"] * 1024,
                max_grant_kb=r["grant"] * 1024 // per, max_used_grant_kb=r["grant"] * 1024 // per,
                total_spills=r["spills"], max_spills=r["spills"],
                creation_time=when(r["created"]), **times)
            for column, total in (("worker_time", r["cpu"] * 1000), ("elapsed_time", r["dur"] * 1000),
                                  ("physical_reads", r["reads"]), ("rows", r["rows"])):
                values["total_" + column] = total
                values["min_" + column] = values["max_" + column] = total // per
            script.append(insert("made_query_stats", values))
        elif r["kind"] in OBJECT_KINDS:
            per = max(r["execs"], 1)
            extra = {}
            for column, total in (("worker_time", r["cpu"] * 1000), ("elapsed_time", r["dur"] * 1000),
                                  ("physical_reads", r["reads"])):
                extra["min_" + column] = r.get("min_" + column, total // per)
                extra["max_" + column] = r.get("max_" + column, total // per)
            if r["kind"] != "function":
                extra.update(total_spills=r["spills"], min_spills=0, max_spills=r["spills"])
            script.append(insert("made_%s_stats" % r["kind"], dict(
                extra, database_id=dbid, object_id="OBJECT_ID(N'%s')" % r["obj"], plan_handle=plan,
                sql_handle=sql, execution_count=r["execs"], total_worker_time=r["cpu"] * 1000,
                total_elapsed_time=r["dur"] * 1000, total_logical_reads=r["reads"],
                total_logical_writes=r["writes"], total_physical_reads=r["reads"],
                cached_time=when(r["created"]), **times)))
    for plan, (r, dbid) in plans.items():
        script.append(insert("made_cached_plans", dict(
            plan_handle=plan, cacheobjtype="N'Compiled Plan'", objtype="N'%s'" % r["objtype"],
            usecounts=r["usecounts"], size_in_bytes=r["size"])))
        script.append(insert("made_attributes", dict(plan_handle=plan, dbid=dbid)))
    for sql, text in texts.items():
        literal = "N'%s'" % text.replace("'", "''")
        dbid, objectid = modules.get(sql, ("NULL", "NULL"))
        script.append(insert("made_texts", dict(handle=sql, dbid=dbid, objectid=objectid, text=literal)))
        # A plan with no stats gets its text from the plan handle.
        script.append(insert("made_texts", dict(handle="0x0600" + sql[6:], text=literal)))
    # Real procedures, so that OBJECT_NAME has a name to give.
    made = "".join("IF OBJECT_ID(N'%s') IS NULL EXECUTE(N'CREATE PROCEDURE %s AS RETURN;');\n"
                   % (o, o) for o in objects)
    self.sql(MADE_TABLES)
    self.sql(made + "\n".join(script) or "SELECT 1;")
    if replacements or name not in self.copies:
        self.copies[name] = self.install(name, dict(MADE, **(replacements or {})))
    return self.copies[name]


Tester.workload = workload
Tester.copies = None


def made(server, password, R, group):
    """begin() for a group that uses T.workload."""
    T, check = begin(server, password, R, group)
    if T.copies is None:
        T.copies = {}
    return T, check


def group_basic(server, password, R):
    T, check = made(server, password, R, "basic")
    proc = T.workload([row(hash=1, execs=5, cpu=100, dur=100), row(hash=2, execs=3, cpu=50, dur=60)])

    for name, parameters, sets in (
            ("default call", "", 3),
            ("single-use list", "@find_single_use_plans = 1", 1),
            ("duplicate list", "@find_duplicate_plans = 1", 1),
            ("both lists", "@find_single_use_plans = 1, @find_duplicate_plans = 1", 2),
            ("@help = 1", "@help = 1", 3)):
        ran(check, name, T.run_proc(parameters, proc), sets)
        if name != "default call":
            ran(check, name + ", live cache", T.run_proc(parameters), sets)

    out = T.run_proc("@debug = 1", proc)
    ran(check, "@debug = 1", out, 3)
    check("@debug = 1 prints", any("Unique candidates" in m["text"] for m in out.messages), out.messages[:5])

    # The live cache decides whether there are queries (3 sets) or only health findings (1).
    for parameters in ("", "@debug = 1"):
        out = T.run_proc(parameters)
        check("live cache %s" % (parameters or "default call"),
              not out.errors and len(out.sets) in (1, 3) and "priority" in out.sets[-1].columns,
              (out.errors[:3], len(out.sets)))

    for parameters, text in (
            ("@database_name = N'no_such_database_qc'", "does not exist"),
            ("@impact_threshold = 1.01", "@impact_threshold must be"),
            ("@impact_threshold = -0.01", "@impact_threshold must be"),
            ("@top = 0", "@top must be"),
            ("@sort_order = 'nope'", "@sort_order must be"),
            ("@start_date = '20260102', @end_date = '20260101'", "@start_date must be before"),
            ("@start_date = '20260101', @end_date = '20260101'", "@start_date must be before")):
        out = T.run_proc(parameters)
        check("bad value: " + parameters,
              len(out.sets) == 0 and len(out.errors) == 1 and text in out.errors[0]["text"],
              (out.errors[:3], len(out.sets)))


DIMENSIONS = ("cpu", "dur", "reads", "writes", "grant", "spills", "execs")


def rounded(value, places):
    return Decimal(value).quantize(Decimal(1).scaleb(-places), rounding=ROUND_HALF_UP)


def percent(part, whole):
    return float(min(rounded(Decimal(part) * 100 / whole, 2), Decimal(100))) if whole else 0.0


def unknown(kind, dimension):
    return ((dimension == "grant" and kind != "statement")
            or (dimension == "spills" and kind == "function"))


def expected(rows, top=10, threshold="0.50", min_execs=2, database=None):
    """What the README says the report holds for these rows, worked out here."""
    scope = [r for r in rows if (r["db"] == database if database
                                 else r["db"] not in ("master", "tempdb", "model", "msdb"))]
    statements = [r for r in scope if r["kind"] == "statement"]
    totals = {d: sum(r[d] for r in statements) for d in DIMENSIONS}
    groups = {}
    for r in scope:
        key = "0x%016X" % r["hash"] if r["kind"] == "statement" else r["obj"]
        entry = groups.setdefault(key, dict({d: 0 for d in DIMENSIONS},
                                            key=key, kind=r["kind"], plans=set()))
        entry["plans"].add(r["plan"])
        for d in DIMENSIONS:
            # No DMV of an object has grants; the function view has no spills.
            entry[d] += 0 if unknown(r["kind"], d) else r[d]
    entries = [e for e in groups.values() if e["execs"] >= min_execs]

    candidates = set()
    for d in DIMENSIONS:
        ranked = [e for e in entries
                  if e[d] > 0 or d not in ("reads", "writes", "grant", "spills")]
        candidates |= {e["key"] for e in sorted(ranked, key=lambda e: -e[d])[:top]}

    surfaced = []
    for e in entries:
        ranks = {}
        for d in DIMENSIONS:
            if totals[d] and e[d] * 1000 >= totals[d]:
                below = sum(1 for o in entries if o[d] < e[d])
                ranks[d] = rounded(Decimal(below) / (len(entries) - 1) if len(entries) > 1 else 1, 4)
        if not ranks or e["key"] not in candidates:
            continue
        score = rounded(sum(ranks.values()) / len(ranks), 2)
        big = ["cpu"] + (["reads"] if totals["reads"] >= 10000 else [])
        if score >= Decimal(threshold) or any(percent(e[d], totals[d]) >= 20 for d in big):
            names = ("cpu", "duration", "physical reads", "writes", "memory", "spills", "executions")
            signals = [n for n, d in zip(names, DIMENSIONS) if ranks.get(d, 0) >= Decimal("0.80")]
            surfaced.append(dict(
                e, score=float(score), signals=", ".join(signals) or None,
                shares={d: None if unknown(e["kind"], d) else percent(e[d], totals[d])
                        for d in DIMENSIONS}))

    hashes = {e["key"] for e in surfaced if e["kind"] == "statement"}
    plans = set().union(*[e["plans"] for e in surfaced if e["kind"] != "statement"])
    captured = [r for r in statements if "0x%016X" % r["hash"] in hashes or r["plan"] in plans]
    shown = {d: max([percent(sum(r[d] for r in captured), totals[d])]
                    + [e["shares"][d] for e in surfaced if e["shares"][d] is not None])
             for d in ("cpu", "reads", "dur", "writes", "grant")}
    # Reads and writes count from 10,000 pages, grants from 100 MB.
    counted = [shown[d] for d, least in (("cpu", 0), ("dur", 0), ("reads", 10000),
                                         ("writes", 10000), ("grant", 100)) if totals[d] >= least]
    return dict(entries=len(entries), surfaced=surfaced, captured=shown, most=max(counted))


SHARE_COLUMNS = ("cpu_share", "duration_share", "reads_share", "writes_share", "grant_share",
                 "spills_share", "executions_share")


def report_checks(check, name, out, want):
    """Check all three result sets of a report against expected()."""
    ran(check, name + ": result sets", out, 3)
    if out.errors or len(out.sets) != 3:
        return
    summary, queries = out.sets[0][0], out.sets[1]
    wanted = {e["key"]: e for e in want["surfaced"]}
    got = {(q["query_hash"] if q["query_type"] == "Statement"
            else q["object_name"].replace("[", "").replace("]", "")): q for q in queries}
    check(name + ": surfaced rows", sorted(got) == sorted(wanted) and len(got) == len(queries),
          "got %s, expected %s" % (sorted(got), sorted(wanted)))
    for label, value in (("impact_score", lambda e: e["score"]),
                         ("high_signals", lambda e: e["signals"]),
                         ("total_executions", lambda e: e["execs"])):
        wrong = [(k, got[k][label], value(e)) for k, e in wanted.items()
                 if k in got and got[k][label] != value(e)]
        check("%s: %s" % (name, label), not wrong, "key, got, expected: %s" % wrong[:4])
    wrong = [(k, column, got[k][column], e["shares"][d]) for k, e in wanted.items() if k in got
             for column, d in zip(SHARE_COLUMNS, DIMENSIONS)
             if (got[k][column] is None) != (e["shares"][d] is None)
                   or e["shares"][d] is not None and abs(got[k][column] - e["shares"][d]) > 0.001]
    check(name + ": shares", not wrong, "key, column, got, expected: %s" % wrong[:4])
    wrong = []
    for k, e in wanted.items():
        if k not in got:
            continue
        metrics = ElementTree.fromstring(got[k]["resource_metrics"])
        for element, attribute, d in (("cpu", "total_ms", "cpu"), ("duration", "total_ms", "dur"),
                                      ("physical_reads", "total", "reads"),
                                      ("logical_writes", "total", "writes"),
                                      ("grant", "total_mb", "grant"), ("spills", "total", "spills")):
            found = metrics.find(element)
            if unknown(e["kind"], d):
                if found is not None:
                    wrong.append((k, element, found.get(attribute), None))
                continue
            value = float(found.get(attribute))
            if abs(value - e[d]) > 0.001:
                wrong.append((k, element, value, e[d]))
    check(name + ": resource_metrics totals", not wrong, "key, metric, got, expected: %s" % wrong[:4])
    order = [(q["impact_score"], q["cpu_share"]) for q in queries]
    check(name + ": order", order == sorted(order, reverse=True), order)
    counts = (summary["total_plan_cache_entries"], summary["surfaced_entries"])
    check(name + ": entry counts", counts == (want["entries"], len(wanted)),
          "got %s, expected %s" % (counts, (want["entries"], len(wanted))))
    got_pct = [summary[c] for c in ("cpu_captured_pct", "reads_captured_pct",
                                    "duration_captured_pct", "grant_captured_pct")]
    want_pct = [want["captured"][d] for d in ("cpu", "reads", "dur", "grant")]
    check(name + ": captured", all(abs(g - w) <= 0.011 for g, w in zip(got_pct, want_pct)),
          "got %s, expected %s" % (got_pct, want_pct))
    most = want["most"]
    profile = "Concentrated" if most >= 50 else "Moderate" if most >= 25 else "Flat"
    check(name + ": profile", summary["workload_profile"].startswith(profile),
          (summary["workload_profile"], profile))


def shares_rows():
    def s(number, execs, cpu, dur, reads, writes, grant=0, spills=0, **more):
        return row(hash=number, execs=execs, cpu=cpu, dur=dur, reads=reads, writes=writes,
                   grant=grant, spills=spills, rows=execs, **more)

    def p(name, plan, execs, cpu, dur, reads, writes):
        return row("procedure", plan=plan, obj=name, execs=execs, cpu=cpu, dur=dur,
                   reads=reads, writes=writes)

    return [
        s(1, 200, 40000, 50000, 9000, 800, 100, 50),
        s(2, 50, 25000, 20000, 30000, 100, 300),
        s(3, 1000, 12000, 60000, 500, 4000, 0, 200),
        s(4, 5000, 8000, 8100, 7000, 50, 50),
        s(5, 20, 5000, 4000, 100, 2000, 20, 10),
        s(6, 300, 3000, 3100, 2000, 20),
        s(7, 8, 400, 600, 40000, 10, 5),
        s(8, 90, 300, 350, 90, 900),
        s(9, 45, 2000, 2200, 600, 300, 10, plan=100),
        s(10, 41, 1500, 1600, 300, 200, plan=100, start=2),
        s(11, 13, 900, 950, 1000, 30, 0, 5, plan=101),
        s(12, 1, 1000, 1100, 200, 60, 2),
        # Under 0.1% of every resource, so it has no score.
        s(13, 3, 20, 25, 30, 1),
        s(14, 70, 500000, 500000, 500000, 50000, db="msdb"),
        p("dbo.made_proc_a", 100, 40, 3700, 3900, 950, 520),
        p("dbo.made_proc_b", 101, 12, 950, 1000, 1100, 35),
    ]


def group_shares(server, password, R):
    T, check = made(server, password, R, "shares")
    rows = shares_rows()
    proc = T.workload(rows)

    for name, parameters, arguments in (
            ("default", "", {}),
            ("threshold 0", "@impact_threshold = 0", dict(threshold="0")),
            ("threshold 0.75", "@impact_threshold = 0.75", dict(threshold="0.75")),
            ("@top 1", "@top = 1, @impact_threshold = 0", dict(top=1, threshold="0")),
            ("@top 3", "@top = 3", dict(top=3)),
            ("@minimum_execution_count 1", "@minimum_execution_count = 1, @impact_threshold = 0",
             dict(min_execs=1, threshold="0")),
            ("@minimum_execution_count 100", "@minimum_execution_count = 100", dict(min_execs=100)),
            ("@database_name", "@database_name = N'%s'" % DATABASE, dict(database=DATABASE)),
            ("@database_name msdb", "@database_name = N'msdb'", dict(database="msdb"))):
        report_checks(check, name, T.run_proc(parameters, proc), expected(rows, **arguments))

    out = T.run_proc("@impact_threshold = 0", proc)
    names = {q["query_hash"]: q["object_name"] for q in out.sets[1] if q["query_type"] == "Statement"}
    check("a statement of a procedure carries its name",
          names.get("0x%016X" % 9) == "[dbo].[made_proc_a]" and names.get("0x%016X" % 1) is None, names)

    # Two rows with one score each: the sort order's share decides which comes first.
    columns = dict(cpu="cpu", duration="dur", reads="reads", writes="writes", memory="grant",
                   spills="spills", executions="execs")
    for order, column in columns.items():
        other = "dur" if column == "cpu" else "cpu"
        for winner in (1, 2):
            pair = []
            for number in (1, 2):
                values = {d: 100 for d in DIMENSIONS}
                values[column if number == winner else other] = 200
                pair.append(row(hash=number, **values))
            T.workload(pair)
            out = T.run_proc("@sort_order = '%s', @impact_threshold = 0" % order, proc)
            got = [(q["query_hash"], q["impact_score"]) for q in out.sets[1]] if len(out.sets) == 3 else []
            check("@sort_order %s, row %d has the larger share" % (order, winner),
                  [g[0] for g in got] == ["0x%016X" % n for n in (winner, 3 - winner)]
                  and got[0][1] == got[1][1], (out.errors[:2], got))


def group_totals(server, password, R):
    T, check = made(server, password, R, "totals")
    every = "@impact_threshold = 0"

    def s(number, cpu, execs=10, **more):
        return row(hash=number, execs=execs, cpu=cpu, dur=cpu, **more)

    def obj(kind, name, plan, cpu, execs=10, **more):
        return row(kind, plan=plan, obj=name, execs=execs, cpu=cpu, dur=cpu, **more)

    def run(rows, parameters=every):
        out = T.run_proc(parameters, T.workload(rows))
        ran(check, "call without error", out, 3)
        if len(out.sets) != 3:
            return {}, {}
        queries = {(int(q["query_hash"], 16) if q["query_type"] == "Statement"
                    else q["object_name"].split(".")[-1].strip("[]")): q for q in out.sets[1]}
        return out.sets[0][0], queries

    def share(queries, key):
        return queries.get(key, {}).get("cpu_share")

    def total(name, true_total, rows, parameters=every):
        out = T.run_proc(parameters + ", @debug = 1", T.workload(rows))
        found = [m.group(1) for m in (re.search(r"Workload totals .*?CPU: ([0-9.]+)", x["text"])
                                      for x in out.messages) if m]
        check(name, not out.errors and len(found) == 1 and float(found[0]) == true_total,
              (found, out.errors[:2]))

    def module(kind, name, plan, cpu):
        """A module's object row and its one statement."""
        return [s(plan, cpu, plan=plan, obj=name), obj(kind, name, plan, cpu)]

    filler = s(1, 100)
    fn = module("function", "dbo.made_fa", 101, 900)

    def caller(text, cpu, number=2, **more):
        return s(number, cpu, text=text, **more)

    total("a function with no caller row counts", 1000, [filler] + fn)
    total("three functions with no caller row count", 1000,
          [filler] + module("function", "dbo.made_fa", 101, 300)
          + module("function", "dbo.made_fb", 102, 300) + module("function", "dbo.made_fc", 103, 300))
    total("a cached caller's work is counted once", 1000,
          [filler, caller("SELECT dbo.made_fa(1);", 900)] + fn)
    total("a caller that holds only its last run", 1000,
          [filler, caller("SELECT dbo.MADE_FA(1);", 90)] + fn)
    total("a caller outside @database_name", 1000,
          [filler, caller("SELECT dbo.made_fa(1);", 900, db="master")] + fn,
          every + ", @database_name = '%s'" % DATABASE)
    total("a caller before @start_date", 1000,
          [filler, caller("SELECT dbo.made_fa(1);", 900, created="20190101")] + fn,
          every + ", @start_date = '20200101'")
    total("a multi-statement function", 1000,
          [filler, caller("SELECT * FROM dbo.made_ms(1);", 900),
           s(101, 400, plan=101, obj="dbo.made_ms"),
           s(102, 500, plan=101, obj="dbo.made_ms", start=2)])
    proc = module("procedure", "dbo.made_ie", 101, 800)
    total("INSERT ... EXECUTE is counted once", 900,
          [filler, caller("INSERT #t (c) EXECUTE dbo.made_ie;", 800)] + proc)
    total("a procedure's name without INSERT ... EXECUTE takes nothing", 1700,
          [filler, caller("SELECT c FROM dbo.made_ie;", 800)] + proc)
    # A trigger is named by its table, so this one is real.
    T.sql("DROP TABLE IF EXISTS dbo.made_tt; CREATE TABLE dbo.made_tt (c integer);")
    T.sql("CREATE OR ALTER TRIGGER dbo.made_tr ON dbo.made_tt AFTER INSERT AS RETURN;")
    trigger = module("trigger", "dbo.made_tr", 101, 600)
    total("a trigger", 800,
          [filler, caller("INSERT dbo.made_tt (c) VALUES (1);", 700)] + trigger)
    total("a data change of another table is no caller of a trigger", 1400,
          [filler, caller("UPDATE dbo.made_tt2 SET c = 1;", 700)] + trigger)
    total("a call after character 4,000 is not found", 1900,
          [filler, caller("SELECT " + "1, " * 1500 + "dbo.made_fa(1);", 900)] + fn)
    for text in ("SELECT made_fa = SUM(c) FROM dbo.t;", "SELECT t.made_fa FROM dbo.t AS t WHERE made_fa IN (1);"):
        total("an alias or a column is no caller of a function: " + text[:22], 1900,
              [filler, caller(text, 900)] + fn)
    for text in ("SELECT [dbo].[made_fa] (1);", 'SELECT "dbo"."made_fa"(1);'):
        total("a quoted function name: " + text, 1000, [filler, caller(text, 900)] + fn)
    # A caller has to be able to reach the module: 1000 is a caller, 1900 is not.
    T.sql("IF SCHEMA_ID(N's2') IS NULL EXECUTE(N'CREATE SCHEMA s2;');")
    q = DATABASE
    for text, db, held in (
            ("SELECT s2.made_fa(1);", None, False),
            ("SELECT [s2].[made_fa] (1);", None, False),
            ("SELECT made_fa(1);", None, False),
            ("SELECT s2.made_fa(1), dbo.made_fa(1);", None, True),
            ("SELECT dbo.made_fa(1), s2.made_fa(1);", None, True),
            ("SELECT [dbo] . [made_fa] (1);", None, True),
            ("SELECT\tdbo\r\n  .\tmade_fa\r\n(1);", None, True),
            ('SELECT[dbo]."made_fa"(1);', None, True),
            ("SELECT %s.dbo.made_fa(1);" % q, None, True),
            ("SELECT otherdb.dbo.made_fa(1);", None, False),
            ("SELECT dbo.made_fa(1);", "master", False),
            ("SELECT %s.dbo.made_fa(1);" % q, "master", True),
            ("SELECT [%s] . [dbo] . [made_fa] (1);" % q, "master", True),
            ("SELECT %s.s2.made_fa(1), dbo.made_fa(1);" % q, "master", False)):
        total("function from %s: %s" % (db or "its database", text), 1000 if held else 1900,
              [filler, caller(text, 900, db=db)] + fn, every + ", @ignore_system_databases = 0")
    for text, held in (("SELECT * FROM made_ms(1);", True), ("SELECT * FROM s2.made_ms(1);", False),
                       ("SELECT * FROM %s..made_ms(1);" % q, True)):
        total("table function: " + text, 1000 if held else 1900,
              [filler, caller(text, 900), s(101, 900, plan=101, obj="dbo.made_ms")])
    for text, db, held in (
            ("INSERT #t EXEC made_ie;", None, True),
            ("INSERT #t EXECUTE [made_ie] @a = 1;", None, True),
            ("INSERT #t EXEC[dbo].[made_ie];", None, True),
            ("INSERT #t EXEC s2.made_ie;", None, False),
            ("INSERT #t EXEC made_ie;", "master", False),
            ("INSERT #t EXEC dbo.made_ie;", "master", False),
            ("INSERT #t EXEC %s..made_ie;" % q, "master", True),
            ('INSERT #t EXEC "%s"."dbo"."made_ie";' % q, "master", True),
            ("INSERT #t EXEC linked.%s.dbo.made_ie;" % q, None, False)):
        total("procedure from %s: %s" % (db or "its database", text), 900 if held else 1700,
              [filler, caller(text, 800, db=db)] + proc, every + ", @ignore_system_databases = 0")
    for text, db, held in (
            ("UPDATE made_tt SET c = 1;", None, True),
            ("DELETE t FROM [dbo].[made_tt] AS t;", None, True),
            ("UPDATE s2.made_tt SET c = 1 WHERE made_tt.c = 2;", None, False),
            ("UPDATE dbo.made_tt SET c = 1;", "master", False),
            ("UPDATE %s.dbo.made_tt SET c = 1;" % q, "master", True)):
        total("trigger from %s: %s" % (db or "its database", text), 800 if held else 1400,
              [filler, caller(text, 700, db=db)] + trigger, every + ", @ignore_system_databases = 0")
    # After USE, a plan keeps the database that the batch started in.
    both = every + ", @ignore_system_databases = 0"
    for start, held in (("USE %s; " % q, True), ("use [%s]\r\n" % q, True), ("SELECT used = 1; ", False),
                        ("SELECT c FROM dbo.reuse; ", False)):
        total("a batch that starts with: " + start.strip(), 1000 if held else 1900,
              [filler, caller(start + "SELECT dbo.made_fa(1);", 900, db="master", start=2 * len(start))] + fn, both)
    # USE names another database, or is a hint and not a database.
    for start, held in (("USE tempdb; ", False), ("USE [tempdb]; ", False), ('USE "tempdb"\r\n', False),
                        ("USE tempdb; USE %s; " % q, True), ("USE %s; USE [tempdb]; " % q, False),
                        ("USE %s; SELECT 1 OPTION (USE HINT('FORCE_LEGACY_CARDINALITY_ESTIMATION')); " % q, True)):
        text = start + "SELECT dbo.made_fa(1);"
        total("the database of USE: " + start.strip(), 1000 if held else 1900,
              [filler, caller(text, 900, db="master", start=2 * len(start))] + fn, both)
    total("USE after the call", 1900,
          [filler, caller("SELECT dbo.made_fa(1); USE %s;" % q, 900, db="master")] + fn, both)
    # A synonym with the module's name, in the caller's database.
    T.sql("USE tempdb; DROP SYNONYM IF EXISTS dbo.made_fa, dbo.made_ie; "
          "CREATE SYNONYM dbo.made_fa FOR {0}.dbo.made_fa; CREATE SYNONYM dbo.made_ie FOR {0}.dbo.made_ie;".format(q))
    try:
        total("a function through a synonym", 1000,
              [filler, caller("SELECT dbo.made_fa(1);", 900, db="tempdb")] + fn, both)
        total("a function of another schema than the synonym", 1900,
              [filler, caller("SELECT s2.made_fa(1);", 900, db="tempdb")] + fn, both)
        total("a procedure through a synonym", 900,
              [filler, caller("INSERT #t EXECUTE made_ie;", 800, db="tempdb")] + proc, both)
    finally:
        T.sql("USE tempdb; DROP SYNONYM IF EXISTS dbo.made_fa, dbo.made_ie;")
    # A module of another schema, and one with a bracket, a dot and a space in its name.
    odd = module("function", "s2.[made ]].fb]", 101, 900)
    for text, held in (("SELECT s2.[made ]].fb](1);", True), ("SELECT dbo.[made ]].fb](1);", False)):
        total("an odd name: " + text, 1000 if held else 1900, [filler, caller(text, 900)] + odd)
    # One run of a caller holds no more than one average run of the module.
    total("a caller holds at most an average run for each of its runs", 1720,
          [filler, caller("INSERT dbo.t (c) VALUES (N'EXEC dbo.made_ie');", 900, execs=1)] + proc)
    total("the same for a trigger", 1540,
          [filler, caller("INSERT dbo.made_tt (c) VALUES (1);", 900, execs=1)] + trigger)
    total("a nested function", 1100,
          [filler, caller("SELECT dbo.made_outer(1);", 1000),
           s(101, 900, plan=101, obj="dbo.made_outer", text="SELECT @r = dbo.made_inner(1);"),
           obj("function", "dbo.made_outer", 101, 900)]
          + module("function", "dbo.made_inner", 102, 800))
    total("a name that is part of a longer name", 1000,
          [filler, caller("SELECT dbo.made_f10(1);", 400)]
          + module("function", "dbo.made_f1", 101, 500)
          + module("function", "dbo.made_f10", 102, 400))
    for name, runs in (("a statistics recompile right before the last run", 1),
                       ("a statistics recompile two runs before the last", 2)):
        total(name, 1000,
              [s(1, 8 * runs, execs=runs, gen=3, plan=100), s(2, 200, execs=100, plan=100),
               obj("procedure", "dbo.made_stats", 100, 1000, execs=100)])

    hinted = "SELECT /* made */ 1 OPTION (RECOMPILE);"
    # 500 runs of an OPTION (RECOMPILE) statement in a loop: one is cached.
    _, got = run([s(1, 8, execs=1, gen=501, plan=100, text=hinted), s(2, 39),
                  obj("procedure", "dbo.made_loop", 100, 4075, execs=1)])
    check("recompiles in a loop are in the total", share(got, 2) == 0.97, share(got, 2))
    # The branch ran twice in 20 calls; the rest of the gap is a called procedure.
    _, got = run([s(1, 10, execs=1, gen=3, plan=100, text=hinted), s(2, 980),
                  obj("procedure", "dbo.made_branch", 100, 1200, execs=20)])
    check("a rare branch adds one run", share(got, 2) == 98.0, share(got, 2))

    flat = [s(n, 10, execs=5) for n in range(100, 200)]
    summary, got = run(flat + [obj("procedure", "dbo.made_dynamic", 500, 3000)],
                       "@impact_threshold = 0.5")
    check("captured is at least a surfaced row's share",
          summary.get("cpu_captured_pct", 0) >= share(got, "made_dynamic") > 50,
          (summary.get("cpu_captured_pct"), share(got, "made_dynamic")))

    summary, _ = run(flat + [s(1, 4000, execs=1)], "@impact_threshold = 0.99")
    note = "80% of the CPU is in queries that ran fewer than 2 times: lower"
    check("hidden work: Unclear and the sentence",
          summary.get("workload_profile", "").startswith("Unclear")
          and note in summary.get("recommendation", ""), summary)

    summary, _ = run(flat + [s(1, 10, execs=5, reads=2)])
    check("2 physical reads do not make a profile",
          summary.get("workload_profile", "").startswith("Flat"), summary.get("workload_profile"))
    summary, _ = run(flat + [s(1, 10, execs=5, writes=50000)], "@impact_threshold = 0.25")
    check("writes decide a profile and are named",
          summary.get("workload_profile", "").startswith("Concentrated")
          and summary.get("workload_profile", "").endswith("(writes)"), summary.get("workload_profile"))

    _, got = run([s(n, n, execs=n + 2) for n in range(1, 61)], "@top = 3, @impact_threshold = 0")
    check("no reads or writes add no candidates", sorted(got) == [58, 59, 60], sorted(got))

    _, got = run([s(1, 100, plan=100), obj("procedure", "dbo.made_one", 100, 100)], "")
    check("one procedure of one statement is listed", sorted(map(str, got)) == ["1", "made_one"], got)
    check("and says why", all((q["diagnostics"] or "").startswith(
        "Listed for its share (under @impact_threshold)") for q in got.values()), got)
    check("and the statement has its object's name",
          got.get(1, {}).get("object_name") == "[dbo].[made_one]", got.get(1))


def findings(out):
    """(finding_group, database_name, priority) of the health findings, plan age left out."""
    return sorted((f["finding_group"], f["database_name"], f["priority"])
                  for f in out.sets[-1] if not f["finding_group"].startswith("Plan Cache"))


def age(out):
    return [f for f in out.sets[-1] if f["finding_group"].startswith("Plan Cache")]


def group_health(server, password, R):
    T, check = made(server, password, R, "health")
    every = "@ignore_system_databases = 0"

    def cache(db, first, count, single, hashes=None, **more):
        """count plans of one database, the first 'single' of them used once."""
        return [row(hash=hashes[i] if hashes and i < len(hashes) else first + i, plan=first + i,
                    db=db, execs=1 if i < single else 5, cpu=10, dur=10, **more)
                for i in range(count)]

    def run(rows, parameters=every):
        proc = T.workload(rows)
        out = T.run_proc(parameters, proc)
        check("call without error", not out.errors and len(out.sets) in (1, 3), out.errors[:3])
        return out

    out = run(cache(DATABASE, 100, 10, 0))
    check("healthy cache has no finding", findings(out) == [], findings(out))
    ages = age(out)
    check("healthy plan age row", len(ages) == 1 and ages[0]["priority"] == 254
          and ages[0]["finding"] == "Plan age distribution looks healthy"
          and "10 cached compiled plans, 10 have execution stats" in ages[0]["details"]
          and "0.00% were compiled in the last 24 hours" in ages[0]["details"], ages)

    for name, created, priority, pcts in (
            ("8 of 10 plans recent", [30] * 4 + [180] * 2 + [720] * 2 + [2880] * 2, 254,
             ("80.00", "60.00", "40.00")),
            ("7 of 10 plans recent", [720] * 7 + [2880] * 3, 254, ("70.00", "0.00", "0.00"))):
        rows = cache(DATABASE, 100, 10, 0)
        for r, minutes in zip(rows, created):
            r["created"] = minutes
        ages = age(run(rows))
        text = "%s%% were compiled in the last 24 hours, %s%% in the last 4 hours, %s%% in the last 1 hour" % pcts
        check(name, len(ages) == 1 and ages[0]["priority"] == priority and text in ages[0]["details"], ages)

    out = run(cache(DATABASE, 100, 10, 8) + cache("msdb", 200, 10, 1))
    check("single-use: 80% is reported, 10% is not",
          findings(out) == [("Single-Use Plans", DATABASE, 254)], findings(out))
    detail = [f["details"] for f in out.sets[-1] if f["database_name"] == DATABASE]
    check("single-use details", detail and detail[0].startswith("8 of 10 cached plans (80.00%)"), detail)

    out = run(cache(DATABASE, 100, 10, 2) + cache("msdb", 200, 20, 16))
    check("single-use: a finding for each of two databases", findings(out) == sorted([
        ("Single-Use Plans", DATABASE, 254), ("Single-Use Plans", "msdb", 254)]), findings(out))
    out = run(cache(DATABASE, 100, 10, 2) + cache("msdb", 200, 20, 16), "")
    check("single-use: system databases left out by default",
          findings(out) == [("Single-Use Plans", DATABASE, 254)], findings(out))

    out = run(cache(DATABASE, 100, 10, 0, hashes=[1] * 6) + cache("msdb", 200, 10, 0, hashes=[2] * 5))
    check("duplicates: 6 plans of a hash are reported, 5 are not",
          findings(out) == [("Plan Duplication", DATABASE, 254)], findings(out))
    detail = [f["details"] for f in out.sets[-1] if f["finding_group"] == "Plan Duplication"]
    check("duplicate details", detail and detail[0].startswith(
        "1 query hashes with more than 5 plans in this database, totaling 6 plans (60.00%"), detail)

    out = run(cache(DATABASE, 100, 10, 0, hashes=[1] * 8) + cache("msdb", 200, 20, 0, hashes=[2] * 6))
    check("duplicates: each database by its own plans", findings(out) == sorted([
        ("Plan Duplication", DATABASE, 254), ("Plan Duplication", "msdb", 254)]), findings(out))


def group_findings(server, password, R):
    T, check = made(server, password, R, "findings")
    extra = [DATABASE + "_f%d" % i for i in (1, 2, 3)]

    def plans(first, count, db=DATABASE, execs=5, **more):
        """count plans with stats, each with its own hash."""
        return [row(hash=first + i, plan=first + i, db=db, execs=execs, cpu=10, dur=10, **more)
                for i in range(count)]

    def shells(first, count, db=DATABASE):
        """count single-use plans with no stats."""
        return [row(kind="plan", plan=first + i, db=db, usecounts=1) for i in range(count)]

    def run(rows, stubs=None, nameless=None):
        proc = T.workload(rows)
        if nameless:
            # A database id that DB_NAME has no name for.
            T.sql("UPDATE dbo.made_attributes SET dbid = 32000 WHERE plan_handle IN (%s);"
                  % ", ".join(handle("0600", n) for n in nameless))
        if stubs:
            T.sql("UPDATE dbo.made_cached_plans SET cacheobjtype = N'Compiled Plan Stub' "
                  "WHERE plan_handle IN (%s);" % ", ".join(handle("0600", n) for n in stubs))
        out = T.run_proc("@ignore_system_databases = 0", proc)
        check("call without error", not out.errors and len(out.sets) in (1, 3), out.errors[:3])
        return out

    def part(out, word):
        """The findings whose group or finding name holds word."""
        return [f for f in out.sets[-1] if word in f["finding_group"] + " " + f["finding"].lower()]

    def names(out, word):
        return [(f["finding_group"], f["database_name"], f["priority"]) for f in part(out, word)]

    # Single-use plans with no query of their own.
    out = run(plans(1, 40) + plans(100, 60, execs=1) + shells(200, 100) + shells(400, 10, "msdb"))
    got = part(out, "single-use")
    check("shells are not single-use plans", len(got) == 1 and got[0]["database_name"] == DATABASE
          and got[0]["details"].startswith("60 of 200 cached plans (30.00%)")
          and got[0]["details"].endswith(" 100 more have no execution stats: most often SQL Server already "
                                         "parameterized them, or they only call a procedure."), got)
    got = part(run(plans(1, 40) + plans(100, 60, execs=1)), "single-use")
    check("no sentence without shells", len(got) == 1 and "more have no execution stats" not in got[0]["details"], got)

    # Statements that objects share are not duplicates.
    def copies(first, count, **more):
        return [row(hash=7, plan=first + i, execs=5, cpu=10, dur=10, **more) for i in range(count)]

    out = run([r for i in range(8) for r in copies(1 + i, 1, objtype="Proc")])
    check("a statement of 8 procedures is no duplicate", part(out, "duplicat") == [], names(out, "duplicat"))
    got = part(run(copies(1, 6, objtype="Proc", sql=900)), "duplicat")
    check("6 plans of one procedure are duplicates", len(got) == 1
          and "totaling 6 plans" in got[0]["details"], got)
    out = run(copies(1, 3) + copies(10, 3, objtype="Proc", sql=900))
    check("3 ad hoc and 3 procedure plans are under the limit", part(out, "duplicat") == [], names(out, "duplicat"))
    got = part(run(copies(1, 6) + copies(10, 6, objtype="Proc", sql=900) + copies(20, 2, objtype="Proc", sql=901)), "duplicat")
    check("a hash in two groups: many texts, and one procedure's text", [
          (g["finding"], g["details"].split(" (")[0]) for g in got] == [
          (finding, "1 query hashes with more than 5 plans in this database, totaling 6 plans") for finding in
          ("Notable duplicate plan compilation", "Duplicate plans of the same query text")], got)
    got = part(run(copies(1, 12) + copies(10, 6, objtype="Proc", sql=900, start=2)), "duplicat")
    check("a plan counts once for each kind", [g["details"].split("totaling ")[1].split(" ")[0] for g in got]
          == ["12", "6"], got)

    # Copies of one text are not unparameterized queries.
    for name, rows, same in (
            ("60 plans of one text", copies(1, 60, sql=900), True),
            ("60 plans of 5 texts", [dict(r, sql=900 + i % 5) for i, r in enumerate(copies(1, 60))], True),
            ("60 plans of 6 texts", [dict(r, sql=900 + i % 6) for i, r in enumerate(copies(1, 60))], False),
            ("420 plans of 60 texts", [dict(r, sql=900 + i % 60) for i, r in enumerate(copies(1, 420))], False)):
        got = part(run(rows), "plan")
        got = [g for g in got if g["finding_group"].endswith("Duplication")]
        check(name, len(got) == 1 and got[0]["priority"] == (254 if same else 1)
              and got[0]["finding"] == ("Duplicate plans of the same query text" if same
                                        else "Massive duplicate plan compilation")
              and ("Forced Parameterization does not help" in got[0]["details"]) == same
              and ("Consider Forced Parameterization" in got[0]["details"]) != same, got)

    # The stubs of optimize for ad hoc workloads.
    out = run(plans(1, 11) + plans(100, 9, execs=1), stubs=range(100, 109))
    got = age(out)
    check("stubs are counted and named in the plan age", len(got) == 1
          and got[0]["details"].startswith("Of 20 cached compiled plans (9 of them stubs), 20 have"), got)
    check("stubs are not single-use plans", part(out, "single-use") == [], names(out, "single-use"))
    got = age(run(plans(1, 20)))
    check("no word of stubs without them", len(got) == 1 and "stubs" not in got[0]["details"], got)

    # Priority 1 and the severe names need 50 plans.
    for count, priority in ((49, 254), (50, 1)):
        got = age(run(plans(1, count, created=30)))
        check("%d recent plans" % count, len(got) == 1 and got[0]["finding"] == "Most plans are recent"
              and got[0]["priority"] == priority
              and ("Only 49 plans, so this says little." in got[0]["details"]) == (count == 49), got)
        out = run(plans(1, count, execs=1))
        want = [("Single-Use Plans" if count == 49 else "Single-Use Plan Bloat", DATABASE, priority)]
        check("%d single-use plans" % count, names(out, "single-use") == want, names(out, "single-use"))
        out = run(copies(1, count))
        want = [("Plan Duplication" if count == 49 else "Severe Plan Duplication", DATABASE, priority)]
        check("%d duplicate plans" % count, names(out, "duplicat") == want, names(out, "duplicat"))

    # More than 5 databases over the limit: severe first, then the count.
    try:
        for db in extra:
            T.sql("IF DB_ID(N'%s') IS NULL CREATE DATABASE %s;" % (db, db), "master")
        rows = []
        # (database, plans, of them single-use and of one hash): the first is severe with the lowest count.
        for n, (db, count, single) in enumerate(
                [(extra[0], 50, 50), (DATABASE, 200, 70), ("msdb", 200, 69), ("master", 200, 68),
                 ("model", 200, 67), (extra[1], 200, 66), (extra[2], 60, 30)]):
            first = 1000 * (n + 1)
            rows += [row(hash=first if i < single else first + i, plan=first + i, db=db,
                         execs=1 if i < single else 5, cpu=10, dur=10) for i in range(count)]
        out = run(rows)
        for word, group, finding, severe in (
                ("single-use", "Single-Use Plans", "More databases with single-use plans", "Single-Use Plan Bloat"),
                ("duplicat", "Plan Duplication", "More databases with duplicate plans", "Severe Plan Duplication")):
            got = names(out, word)
            shown = sorted((g for g in got if g[1] is not None), key=lambda g: g[1])
            want = sorted([(severe, extra[0], 1)] + [(group, db, 254) for db in
                          (DATABASE, "msdb", "master", "model")], key=lambda g: g[1])
            check(word + ": severe first, then the count", shown == want, got)
            more = [f for f in part(out, word) if f["database_name"] is None]
            check(word + ": a row for the databases not shown", len(more) == 1
                  and (more[0]["finding_group"], more[0]["finding"], more[0]["priority"]) == (group, finding, 254)
                  and more[0]["details"] == "2 more databases are over the limit and not shown. The highest "
                  "percentage among them is 50.00%%, in %s. Use @database_name to see one of them." % extra[2], more)
        out = run(rows, nameless=[r["plan"] for r in rows if r["db"] == extra[2]])
        for word in ("single-use", "duplicat"):
            more = [f for f in part(out, word) if "More databases" in f["finding"]]
            check(word + ": a database with no name is shown by its id", len(more) == 1
                  and "50.00%, in database id 32000. " in (more[0]["details"] or ""), more)
        out = run([r for r in rows if r["db"] != extra[2] and r["db"] != extra[1]])
        check("5 databases have no extra row", [f for f in out.sets[-1] if "More databases" in f["finding"]] == [],
              [f["finding"] for f in out.sets[-1]])
    finally:
        for db in extra:
            T.sql("IF DB_ID(N'%s') IS NOT NULL BEGIN ALTER DATABASE %s SET SINGLE_USER WITH ROLLBACK "
                  "IMMEDIATE; DROP DATABASE %s; END;" % (db, db, db), "master")


def group_lists(server, password, R):
    T, check = made(server, password, R, "lists")

    def plan(number, size, **more):
        more.setdefault("execs", 1)
        return row(hash=number, plan=number, size=size * 1024, **more)

    rows = [
        plan(1, 40, created=2880),
        plan(2, 80, created="20200115"),
        # Two statements in one plan are one row.
        plan(3, 60), row(hash=33, plan=3, execs=1, start=2, size=60 * 1024),
        # A plan with no query stats.
        plan(4, 100, kind="plan", text="EXECUTE dbo.only_a_call;"),
        plan(5, 500, usecounts=2),
        plan(6, 500, objtype="Proc"),
        plan(7, 20, db="msdb"),
    ]
    proc = T.workload(rows)

    def sizes(parameters=""):
        out = T.run_proc("@find_single_use_plans = 1, " + (parameters or "@top = 10"), proc)
        ran(check, "single-use list %s" % parameters, out, 1)
        return (out.sets[0] if len(out.sets) == 1 else []), [
            r["cached_plan_size_kb"] for s in out.sets for r in s]

    listed, got = sizes()
    check("single-use: one row per plan, largest first", got == [100, 80, 60, 40], got)
    if got == [100, 80, 60, 40]:
        only = listed[0]
        check("plan with no stats has text and no times",
              "only_a_call" in only["query_text"] and only["creation_time"] is None
              and only["query_hash"] is None and only["plan_age"] is None, only)
        check("single-use columns", listed[3]["database_name"] == DATABASE
              and listed[3]["query_hash"] == "0x%016X" % 1 and listed[3]["plan_age"].startswith("2d 0h ")
              and listed[3]["clear_plan_command"].startswith("DBCC FREEPROCCACHE (0x0600"), listed[3])
    for parameters, want in (
            ("@top = 2", [100, 80]),
            ("@ignore_system_databases = 0", [100, 80, 60, 40, 20]),
            ("@database_name = N'msdb'", [20]),
            ("@start_date = '20210101'", [60, 40]),
            ("@end_date = '20210101'", [80])):
        got = sizes(parameters)[1]
        check("single-use " + parameters, got == want, "got %s, expected %s" % (got, want))

    # The plan comes back as XML, as text when it can't be XML, and as NULL when there is none.
    T.sql("CREATE OR ALTER FUNCTION dbo.made_plans (@handle varbinary(64), @start integer, @end integer) "
          "RETURNS TABLE AS RETURN SELECT query_plan = CASE @handle WHEN %s THEN N'<a><RelOp/></a>' "
          "WHEN %s THEN REPLICATE(CONVERT(nvarchar(max), N'<RelOp>'), 200) "
          "+ REPLICATE(CONVERT(nvarchar(max), N'</RelOp>'), 200) END;" % (handle("0600", 2), handle("0600", 3)))
    plans = T.workload(rows, {"sys.dm_exec_text_query_plan": "dbo.made_plans"}, "qc_made_plans")
    for parameters, sets, index in (("@find_single_use_plans = 1", 1, 0),
                                    ("@impact_threshold = 0, @minimum_execution_count = 1", 3, 1)):
        out = T.run_proc(parameters, plans)
        ran(check, "plans " + parameters, out, sets)
        found = {r["query_hash"]: r["query_plan"] for r in out.sets[index]} if len(out.sets) == sets else {}
        one, two, three = (found.get("0x%016X" % n) for n in (1, 2, 3))
        check("a plan as XML, " + parameters, two == "<a><RelOp /></a>", two)
        check("a plan too deep for XML, " + parameters, (three or "").startswith("<?query_plan --")
              and "This is a huge query plan." in three and three.count("\n<RelOp>") == 200, (three or "")[:300])
        check("no plan, " + parameters, not one or one == "<?query_plan ?>", one)

    # An open ALTER TABLE: the plan of an UPDATE and the name of a trigger wait for its lock.
    # In a database of its own: the large batches of the other groups would fill the lists.
    locks = DATABASE + "_locks"
    drop = ("IF DB_ID(N'%s') IS NOT NULL BEGIN ALTER DATABASE %s SET SINGLE_USER WITH ROLLBACK IMMEDIATE; "
            "DROP DATABASE %s; END;" % ((locks,) * 3))
    T.sql(drop + "\nGO\nCREATE DATABASE %s;" % locks, "master")
    T.sql("CREATE TABLE dbo.lock_t (i integer NOT NULL PRIMARY KEY, z bigint NULL);\n"
          "INSERT dbo.lock_t (i, z) SELECT TOP (1000) 1000 + ROW_NUMBER() OVER (ORDER BY (SELECT 1)), 1 "
          "FROM sys.all_columns AS c;\n"
          "SELECT i = NULLIF(t.i, 0) INTO dbo.lock_u FROM dbo.lock_t AS t;\n"
          "CREATE STATISTICS z ON dbo.lock_t (z);\nGO\n"
          "CREATE TRIGGER dbo.lock_tr ON dbo.lock_t AFTER UPDATE AS "
          "BEGIN SET NOCOUNT ON; DECLARE @c bigint; SELECT @c = COUNT_BIG(*) FROM inserted AS i; END;\nGO\n"
          "EXECUTE sys.sp_executesql N'UPDATE t SET t.z = o.n /*qc_lock_update*/ "
          "FROM dbo.lock_t AS t JOIN (SELECT i = u.i % 1000, n = SUM(u.i) FROM dbo.lock_u AS u "
          "GROUP BY u.i % 1000) AS o ON o.i = t.i WHERE t.z > 0;';\n"
          "EXECUTE sys.sp_executesql N'SELECT n = COUNT_BIG(*) /*qc_lock_select*/ "
          "FROM dbo.lock_u AS t JOIN sys.all_columns AS c ON c.column_id = t.i - 1000;';\nGO\n"
          # Two settings: the statement in the trigger gets two plans.
          "SET ARITHABORT ON;\nGO\nUPDATE t SET t.z = 1 FROM dbo.lock_t AS t WHERE t.i = 1001;\nGO\n"
          "SET ARITHABORT OFF;\nGO\nUPDATE t SET t.z = 1 FROM dbo.lock_t AS t WHERE t.i = 1001;", locks)
    with T.background(
            "alter", "BEGIN TRANSACTION; ALTER TABLE " + locks + ".dbo.lock_t ADD y integer NULL; "
            "WAITFOR DELAY '00:00:14'; ROLLBACK;",
            "SELECT n = 1 FROM sys.dm_exec_requests AS r JOIN sys.dm_exec_sessions AS s "
            "ON s.session_id = r.session_id WHERE s.program_name = N'{app}' AND r.wait_type = N'WAITFOR'"):
        for parameters, sets, index in (("@find_single_use_plans = 1", 2, 0),
                                        ("@find_duplicate_plans = 1", 2, None),
                                        ("@impact_threshold = 0, @minimum_execution_count = 1", 4, 1)):
            started = time.monotonic()
            out = T.sql("SET XACT_ABORT ON; SET LOCK_TIMEOUT 20000; BEGIN TRANSACTION;\n"
                        "EXECUTE %s @top = 100, @database_name = N'%s', %s;\n"
                        "SELECT lock_timeout = @@LOCK_TIMEOUT, xact_abort = @@OPTIONS & 16384, "
                        "trans = @@TRANCOUNT, state = XACT_STATE();\nROLLBACK;"
                        % (PROCEDURE, locks, parameters), check=False)
            took = time.monotonic() - started
            ran(check, "open ALTER TABLE, " + parameters, out, sets)
            check("open ALTER TABLE: the wait is short, " + parameters, took < 6, "%.1f s" % took)
            if len(out.sets) != sets:
                continue
            if index is None:
                texts = [r["sample_query_text"] or "" for r in out.sets[0]]
                check("open ALTER TABLE: the duplicate list says why a text is missing",
                      len([t for t in texts if "schema change holds a lock" in t]) == 1
                      and not [t for t in texts if t in ("", "<?query ?>")], [t[:80] for t in texts])
                continue
            found = out.sets[index]
            for marker, locked in (("qc_lock_update", True), ("qc_lock_select", False)):
                got = [r["query_plan"] or "" for r in found if marker in (r["query_text"] or "")]
                check("open ALTER TABLE: the row of %s, %s" % (marker, parameters),
                      len(got) == 1 and ("ShowPlanXML" in got[0]) != locked, [g[:80] for g in got])
            check("open ALTER TABLE: one message, " + parameters,
                  len([m for m in out.messages if "could not be read" in m["text"]]) == 1, out.messages[:4])
            check("open ALTER TABLE: the caller's settings and transaction, " + parameters,
                  [str(v) for v in out.sets[-1][0].values()] == ["20000", "16384", "1", "1"], out.sets[-1][0])
            if index:
                names = [r["object_name"] for r in found if r["query_type"] == "Trigger"]
                check("open ALTER TABLE: the trigger stays, without its name",
                      any("schema change holds a lock" in n for n in names), names)
    out = T.run_proc("@database_name = N'%s', @find_single_use_plans = 1, @top = 100" % locks)
    check("no lock: no message, and the UPDATE has its plan",
          not [m for m in out.messages if "could not be read" in m["text"]]
          and [r for r in out.sets[0] if "qc_lock_update" in r["query_text"] and "ShowPlanXML" in r["query_plan"]],
          out.messages[:4])
    T.sql(drop, "master")

    def dup(number, plan_number, cpu, **more):
        # One handle per hash: plans of one object, not of several.
        more.setdefault("sql", number)
        return row(hash=number, plan=plan_number, execs=2, cpu=cpu, dur=cpu * 2, reads=7,
                   writes=3, rows=4, size=524288, **more)

    rows = [
        dup(1, 11, 5), dup(1, 12, 5),
        dup(2, 21, 100), dup(2, 22, 100, created="20200115"), dup(2, 23, 100),
        # A second statement with the hash in one plan: the size counts once.
        dup(2, 23, 100, start=2),
        dup(3, 31, 900), dup(3, 32, 900),
        dup(4, 41, 9999),
    ]
    T.workload(rows)

    def hashes(parameters=""):
        out = T.run_proc("@find_duplicate_plans = 1, " + (parameters or "@top = 10"), proc)
        ran(check, "duplicate list %s" % parameters, out, 1)
        return {int(r["query_hash"], 16): r for s in out.sets for r in s}

    got = hashes()
    check("duplicates: most plans first, then most CPU", list(got) == [2, 3, 1], list(got))
    if 2 in got:
        want = dict(plan_count="3", total_executions="8", total_cpu_ms="400.000",
                    total_duration_ms="800.000", total_logical_reads="28", total_logical_writes="12",
                    total_physical_reads="28", total_rows="16", min_rows="2", max_rows="2",
                    total_cached_size_mb="1.50", database_name=DATABASE)
        wrong = {k: got[2][k] for k, v in want.items() if got[2][k] != v}
        check("duplicates: counts and size", not wrong, (wrong, want))
        check("duplicates: dates and text", got[2]["oldest_plan"].startswith("2020-01-15")
              and "made" in got[2]["sample_query_text"], got[2])
    for parameters, want in (
            ("@top = 2", [2, 3]),
            ("@start_date = '20210101'", [3, 2, 1]),
            ("@end_date = '20210101'", [])):
        found = list(hashes(parameters))
        # With the old plan left out, hashes 2 and 3 have two plans each and CPU decides.
        check("duplicates " + parameters, found == want, "got %s, expected %s" % (found, want))


def group_outside(server, password, R):
    """Time of a module that no cached statement holds."""
    T, check = made(server, password, R, "outside")

    def module(name, plan, own, elapsed, text, cpu=1, kind="procedure"):
        """An object row, and its one statement when own is not 0."""
        statement = [row(hash=plan, plan=plan, obj=name, cpu=cpu, dur=own, text=text)] if own else []
        return statement + [row(kind, plan=plan, obj=name, cpu=cpu, dur=elapsed, text=text)]

    def run(rows):
        out = T.run_proc("@impact_threshold = 0, @top = 500", T.workload(rows))
        ran(check, "call without error", out, 3)
        if len(out.sets) != 3:
            return {}, {}
        return out.sets[0][0], {q["object_name"].split(".")[-1].strip("[]"): q
                                for q in out.sets[1] if q["query_type"] != "Statement"}

    def share(got, name):
        return got.get(name, {}).get("duration_share")

    flat = [row(hash=n, cpu=10, dur=10) for n in range(200, 299)]
    waiter = module("dbo.made_waiter", 100, 10, 10000,
                    "CREATE PROCEDURE dbo.made_waiter AS SELECT 1; WAITFOR DELAY '00:01';")
    _, got = run(flat + waiter)
    check("a waiting procedure has its statements' share", share(got, "made_waiter") == 1.0, got)
    check("its total and its label stay", 'duration total_ms="10000.00"'
          in str(got.get("made_waiter", {}).get("resource_metrics"))
          and "Wait-bound" in str(got.get("made_waiter", {}).get("diagnostics")), got)

    # Only the waiting procedure surfaces.
    out = T.run_proc("@impact_threshold = 0.3", T.workload(flat + waiter))
    ran(check, "only the waiting procedure", out, 3)
    summary = out.sets[0][0]
    check("the profile is not concentrated on duration", summary["surfaced_entries"] >= 1
          and summary["duration_captured_pct"] < 25 and summary["workload_profile"].startswith("Flat"), summary)

    _, got = run(flat[:1] + module("dbo.made_caller", 101, 0, 1100,
                                   "CREATE PROC dbo.made_caller AS EXEC [dbo].[Made_Middle];")
                 + module("dbo.made_middle", 102, 0, 1090, "CREATE PROC dbo.made_middle AS EXEC dbo.made_inner;")
                 + module("dbo.made_inner", 103, 990, 1050, "CREATE PROC dbo.made_inner AS SELECT 1;"))
    check("a caller has the share of the procedures it calls",
          [share(got, "made_" + n) for n in ("caller", "middle", "inner")] == [99.0] * 3, got)

    _, got = run(flat + module("dbo.made_caller", 101, 0, 11000,
                               "CREATE PROC dbo.made_caller AS EXEC dbo.made_waiter;") + waiter)
    check("a caller of a waiting procedure", share(got, "made_caller") == 1.0, got)

    # The CPU of dynamic SQL is in the procedure's row and in no statement of it.
    for name, cpu, want in (("serial", 9900, 100), ("parallel", 80000, 100), ("mostly waiting", 495, 50.25)):
        rows = flat + module("dbo.made_dynamic", 101, 5, 10000, "CREATE PROC dbo.made_dynamic AS EXEC(@s);", cpu=1)
        rows[-1]["cpu"] = cpu + 1
        _, got = run(rows)
        check("dynamic SQL, %s: its CPU counts" % name, share(got, "made_dynamic") == want, got)

    # A procedure of the same name in another database counts only when the text names that database.
    for text, held in (("CREATE PROC dbo.sp_help_job AS WAITFOR DELAY '00:01';", 10),
                       ("CREATE PROC dbo.sp_help_job AS EXEC msdb.dbo.sp_help_job;", 1010)):
        rows = flat[:98] + module("dbo.sp_help_job", 101, 10, 9000, text)
        rows += [dict(r, db="msdb") for r in module("msdb.dbo.sp_help_job", 102, 1000, 1000, "CREATE PROC dbo.sp_help_job AS SELECT 1;")]
        out = T.run_proc("@impact_threshold = 0, @top = 500, @ignore_system_databases = 0", T.workload(rows))
        ran(check, "same name in two databases", out, 3)
        got = [q for q in out.sets[1] if q["query_type"] != "Statement" and q["database_name"] == DATABASE]
        want = percent(held, 1990)
        check("same name in two databases: " + text[34:], len(got) == 1 and abs(got[0]["duration_share"] - want) < 0.011,
              (want, got))

    # The same name in two schemas: the schema in the text says which one is called.
    T.sql("IF SCHEMA_ID(N'made_reporting') IS NULL EXECUTE(N'CREATE SCHEMA made_reporting;');")
    head = "CREATE PROCEDURE dbo.made_refresh AS "
    for text, held in ((head + "WAITFOR DELAY '00:01';", 10),
                       ("CREATE PROCEDURE [dbo].[made_refresh] AS WAITFOR DELAY '00:01';", 10),
                       (head + "EXEC made_refresh;", 10),
                       (head + "EXEC made_reporting.made_refresh;", 1010),
                       (head + "EXEC [made_reporting] . [Made_Refresh];", 1010),
                       (head + "EXEC other.made_single;", 10),
                       (head + "EXEC made_single;", 110),
                       (head + "EXEC dbo.made_single;", 110)):
        rows = flat[:88] + module("dbo.made_refresh", 101, 10, 9000, text)
        rows += module("made_reporting.made_refresh", 102, 1000, 1000,
                       "CREATE PROCEDURE made_reporting.made_refresh AS SELECT 1;")
        rows += module("dbo.made_single", 103, 100, 100, "CREATE PROCEDURE dbo.made_single AS SELECT 1;")
        out = T.run_proc("@impact_threshold = 0, @top = 500", T.workload(rows))
        ran(check, "same name in two schemas", out, 3)
        got = [q for q in out.sets[1] if q["query_type"] != "Statement"
               and q["object_name"] == "[dbo].[made_refresh]"]
        check("same name in two schemas: " + text, len(got) == 1
              and abs(got[0]["duration_share"] - percent(held, 1990)) < 0.011, (percent(held, 1990), got))

    # Two procedures that call each other, and a name inside a longer name
    _, got = run(flat + module("dbo.made_ping", 101, 10, 9000, "CREATE PROC dbo.made_ping AS EXEC dbo.made_pong;")
                 + module("dbo.made_pong", 102, 20, 9000, "CREATE PROC dbo.made_pong AS EXEC dbo.made_ping;")
                 + module("dbo.made_pon", 103, 500, 9000, "CREATE PROC dbo.made_pon AS SELECT 1;"))
    check("procedures that call each other", share(got, "made_ping") == share(got, "made_pong") == 1.97, got)

    _, got = run(flat + module("dbo.made_normal", 101, 500, 600, "CREATE PROC dbo.made_normal AS SELECT 1;"))
    check("a normal procedure keeps its number", share(got, "made_normal") == 40.27, got)


def group_warnings(server, password, R):
    """No 'Null value is eliminated by an aggregate' message."""
    T, check = made(server, password, R, "warnings")
    rows = [row(hash=1, plan=10 + i, sql=9, cpu=10, dur=10, objtype="Proc") for i in range(2)]
    rows += [row(hash=2, cpu=5, dur=5), row("procedure", plan=10, sql=9, obj="dbo.made_p", cpu=10, dur=10)]
    proc = T.workload(rows)
    T.sql("ALTER TABLE dbo.made_texts ALTER COLUMN text nvarchar(max) NULL;\nGO\n"
          "UPDATE dbo.made_texts SET text = NULL WHERE handle IN (%s, %s);"
          % (handle("0300", 9), handle("0600", 9)))
    for parameters in ("", "@impact_threshold = 0", "@find_single_use_plans = 1",
                       "@find_duplicate_plans = 1"):
        for name, target in (("made", proc), ("live", PROCEDURE)):
            out = T.run_proc(parameters, target)
            check("%s %s" % (name, parameters or "default call"), not out.errors
                  and not [m for m in out.messages if m["number"] == 8153 or "Null value" in m["text"]],
                  out.messages[:4])
    out = T.run_proc("@find_duplicate_plans = 1", proc)
    check("the text of an encrypted module stays empty", len(out.sets) == 1 and len(out.sets[0]) == 1
          and "?>" in (out.sets[0][0]["sample_query_text"] or "?>"), out.sets)


def group_rdsadmin(server, password, R):
    """A copy with another name in place of rdsadmin: a real one makes other procedures see RDS."""
    T, check = made(server, password, R, "rdsadmin")
    rds = DATABASE + "_rds"
    drop = ("IF DB_ID(N'%s') IS NOT NULL BEGIN ALTER DATABASE %s SET SINGLE_USER WITH ROLLBACK "
            "IMMEDIATE; DROP DATABASE %s; END;" % (rds, rds, rds))
    rows = [row(hash=1, cpu=10, dur=10)]
    rows += [row(hash=2, plan=10 + i, cpu=10, dur=10, execs=1, db=rds) for i in range(8)]
    rows += [row(hash=3, plan=30, cpu=10, dur=10, db="msdb")]
    rows += [row(kind, plan=40 + i, obj="dbo.made_rds_%s" % kind, cpu=10, dur=10, db=rds)
             for i, kind in enumerate(OBJECT_KINDS)]

    def seen(parameters, proc):
        out = T.run_proc("@impact_threshold = 0, @minimum_execution_count = 1" + parameters, proc)
        ran(check, "report" + parameters, out, 3)
        if len(out.sets) != 3:
            return None
        return (sorted({q["database_name"] for q in out.sets[1]}),
                sorted({q["query_type"] for q in out.sets[1]}),
                sorted({f["database_name"] for f in out.sets[2] if f["database_name"]}))

    try:
        T.sql(drop, "master")
        T.sql("CREATE DATABASE %s;" % rds, "master")
        kinds = ["Function", "Procedure", "Statement", "Trigger"]
        proc = T.workload(rows, {"N'rdsadmin'": "N'%s'" % rds}, "qc_rds")
        got = seen("", proc)
        check("left out by default", got == ([DATABASE], ["Statement"], []), got)
        got = seen(", @database_name = N'%s'" % rds, proc)
        check("named in @database_name", got == ([rds], kinds, [rds]), got)
        got = seen(", @ignore_system_databases = 0", proc)
        check("with system databases", got and got[0] == sorted([DATABASE, rds, "msdb"]), got)
        for mode in ("@find_single_use_plans = 1", "@find_duplicate_plans = 1"):
            for more, there in (("", False), (", @database_name = N'%s'" % rds, True)):
                out = T.run_proc(mode + more, proc)
                ran(check, mode + more, out, 1)
                names = {r["database_name"] for s in out.sets for r in s}
                check("list: " + mode + more, (rds in names) == there, names)
        got = seen("", T.workload(rows, {"N'rdsadmin'": "N'no_such_database_qc'"}, "qc_no_rds"))
        check("no such database: nothing else is left out",
              got and got[:2] == (sorted([DATABASE, rds]), kinds), got)
    finally:
        T.sql(drop, "master")


def set_text(T, number, text):
    """Give one made-up sql handle (and its plan) a text written in T-SQL."""
    T.sql("UPDATE dbo.made_texts SET text = %s WHERE CONVERT(integer, SUBSTRING(handle, 17, 4)) = %d;"
          % (text, number))


def group_text(server, password, R):
    T, check = made(server, password, R, "text")

    def nchars(*codes):
        return " + ".join("NCHAR(%d)" % c for c in codes)

    # The text in T-SQL, and what every list and result must show.
    emoji = "\U0001F600"
    cases = {
        1: ("N'SELECT /*a' + NCHAR(65534) + N'b*/ 1;'", "SELECT /*a?b*/ 1;"),
        2: ("N'SELECT /*a' + NCHAR(65535) + N'b*/ 1;'", "SELECT /*a?b*/ 1;"),
        3: ("N'SELECT /*a' + NCHAR(55357) + N'b*/ 1;'", "SELECT /*a?b*/ 1;"),
        4: ("N'SELECT /*a' + NCHAR(56832) + N'b*/ 1;' + NCHAR(55357)", "SELECT /*a?b*/ 1;?"),
        5: ("N'SELECT /*' + %s + N'a' + NCHAR(1) + NCHAR(0) + NCHAR(65534) + N'b*/ 1;'"
            % nchars(55357, 56832), "SELECT /*%sa??b*/ 1;" % emoji),
        6: ("N'SELECT /*' + %s + N' <a> & ]]> */ 1;'" % nchars(55357, 56832),
            "SELECT /*%s <a> & ]]> */ 1;" % emoji),
        # The mark that ends an XML processing instruction, in the text and made by the repair.
        8: ("N'SELECT ''<?x --a?>'' + ''<'' /*' + NCHAR(1) + N'>*/;'", "SELECT '<?x --a? >' + '<' /*? >*/;"),
        9: ("N'SELECT ''a?>>'' /*' + NCHAR(65534) + N'>>*/;'", "SELECT 'a? >>' /*? >>*/;"),
        # The statement starts in the middle of the batch.
        7: ("N'SELECT 1; SELECT /*c' + NCHAR(65534) + N'd*/ 2;'", "SELECT /*c?d*/ 2;"),
        # More bad characters than are replaced one at a time.
        10: ("N'SELECT /*' + %s + REPLICATE(NCHAR(65534), 60) + NCHAR(55357) + N'*/ 1;'"
             % nchars(55357, 56832), "SELECT /*%s%s*/ 1;" % (emoji, "?" * 61)),
    }
    long_text = ("REPLICATE(CONVERT(nvarchar(max), N'x'), 50000) + NCHAR(55357) + "
                 "REPLICATE(CONVERT(nvarchar(max), N'y'), 50000)")
    long_want = "x" * 50000 + "?" + "y" * 50000

    modes = (("results", "@impact_threshold = 0, @top = 100", "query_text"),
             ("single-use list", "@find_single_use_plans = 1, @top = 100", "query_text"),
             ("duplicate list", "@find_duplicate_plans = 1, @top = 100", "sample_query_text"))

    def texts(mode, rows, sets):
        parameters, column = mode[1], mode[2]
        proc = T.workload(rows)
        for number, text in sets.items():
            set_text(T, number, text)
        start = time.monotonic()
        out = T.run_proc(parameters, proc)
        seconds = time.monotonic() - start
        check("%s: no error from the text" % mode[0], not out.errors, out.errors[:2])
        return [r[column] for s in out.sets if column in s.columns for r in s], seconds

    for mode in modes:
        def rows_of(numbers):
            if mode[0] == "duplicate list":
                return [row(hash=n, plan=n * 100 + i, sql=n, start=20 if n == 7 else 0, cpu=10)
                        for n in numbers for i in range(2)]
            execs = 1 if mode[0] == "single-use list" else 10
            return [row(hash=n, execs=execs, start=20 if n == 7 else 0, cpu=10) for n in numbers]

        # The single-use list shows the whole batch of a plan, not one statement.
        wanted = {n: w for n, (_, w) in cases.items() if n != 7 or mode[0] != "single-use list"}
        got = texts(mode, rows_of(wanted), {n: cases[n][0] for n in wanted})[0]
        shown = sorted(got)
        expected_text = sorted("<?query %s?>" % w for w in wanted.values())
        check("%s: bad characters become ?, the rest is unchanged" % mode[0],
              shown == expected_text, "got %r, expected %r" % (shown, expected_text))

        got, seconds = texts(mode, rows_of([1]), {1: long_text})
        check("%s: 100,000 characters with half a pair" % mode[0],
              got == ["<?query %s?>" % long_want] and seconds < 60,
              "%.1fs, lengths %s" % (seconds, [len(g) for g in got]))

    # One very long text, and many long ones.
    huge = ("REPLICATE(CONVERT(nvarchar(max), N'x'), 125000) + NCHAR(55357) + "
            "REPLICATE(CONVERT(nvarchar(max), N'y'), 125000)")
    got, seconds = texts(modes[0], [row(hash=1, cpu=10)], {1: huge})
    check("250,000 characters with half a pair",
          got == ["<?query %s?>" % ("x" * 125000 + "?" + "y" * 125000)] and seconds < 20,
          "%.1fs, lengths %s" % (seconds, [len(g) for g in got]))
    many = {n: "REPLICATE(N'x', 3990) + NCHAR(65534) + N'%d'" % n for n in range(1, 101)}
    got, seconds = texts(modes[0], [row(hash=n, cpu=10) for n in many], many)
    want = sorted("<?query %s?%d?>" % ("x" * 3990, n) for n in many)
    check("100 long texts with a bad character",
          sorted(got) == want and seconds < 20, "%.1fs, %d texts" % (seconds, len(got)))

    # The caller's SET options: no effect on the answer, and they come back.
    proc = T.workload([row(hash=n, plan=n * 10 + i, sql=n, execs=1 if n > 3 else 10, cpu=100,
                           dur=100) for n in range(1, 6) for i in range(2 if n < 4 else 1)])
    options = "SET ROWCOUNT 1; SET NUMERIC_ROUNDABORT ON;"
    for name, parameters in (("results", ""), ("single-use list", "@find_single_use_plans = 1"),
                             ("duplicate list", "@find_duplicate_plans = 1")):
        plain = T.run_proc(parameters, proc)
        limited = T.run_proc(parameters, proc, before=options)
        want, got = [len(s) for s in plain.sets], [len(s) for s in limited.sets]
        check("SET options of the caller: %s" % name,
              not limited.errors and got == want and max(want) > 1,
              "errors %s; rows %s, expected %s" % (limited.errors[:2], got, want))
    out = T.sql("%s\nEXECUTE %s;\nSELECT v.x FROM (VALUES (1), (2)) AS v (x);\n"
                "SELECT r = SESSIONPROPERTY('NUMERIC_ROUNDABORT');" % (options, proc), check=False)
    check("SET options of the caller come back",
          len(out.sets[-2]) == 1 and out.sets[-1][0]["r"] == 1, out.sets[-2:])
    out = T.sql("SET IMPLICIT_TRANSACTIONS ON;\nEXECUTE %s;\n"
                "SELECT trans = @@TRANCOUNT, implicit = @@OPTIONS & 2;\n"
                "IF @@TRANCOUNT > 0 ROLLBACK;\nSET IMPLICIT_TRANSACTIONS OFF;" % proc, check=False)
    check("IMPLICIT_TRANSACTIONS of the caller: no transaction is left open, and it comes back",
          not out.errors and out.sets[-1][0] == {"trans": 0, "implicit": 2},
          (out.errors[:2], out.sets[-1:]))
    # A caller's temp tables are visible in the procedure: one with a name that it uses breaks it.
    names = ("query_stats", "scored", "candidates", "callers", "dm_exec_query_stats",
             "dm_exec_object_stats", "plan_cache_health", "health_plans", "single_use_plans",
             "single_use_statements", "duplicate_plans", "duplicate_rows", "list_texts")
    tables = " ".join("CREATE TABLE #%s (x integer NULL);" % n for n in names)
    for name, parameters in (("results", ""), ("both lists", "@find_single_use_plans = 1, @find_duplicate_plans = 1")):
        plain, out = T.run_proc(parameters, proc), T.run_proc(parameters, proc, before=tables)
        check("temp tables of the caller: %s" % name,
              not out.errors and [len(s) for s in out.sets] == [len(s) for s in plain.sets], out.errors[:2])
    check("@top still limits the rows", len(T.run_proc(
        "@find_single_use_plans = 1, @top = 1", proc).sets[0]) == 1)

    # Duplicates: by object, and by @minimum_execution_count.
    rows = [row(hash=1, plan=10 + i, execs=2, objtype="Proc") for i in range(6)]  # six procedures
    rows += [row(hash=2, plan=20 + i, sql=2, execs=2, objtype="Proc") for i in range(2)]  # one procedure
    rows += [row(hash=3, plan=30 + i, execs=3) for i in range(2)]  # ad hoc
    proc = T.workload(rows)
    for minimum, want in ((2, {2: "2", 3: "2"}), (4, {2: "2", 3: "2"}), (5, {3: "2"}), (7, {})):
        out = T.run_proc("@find_duplicate_plans = 1, @minimum_execution_count = %d" % minimum, proc)
        got = {int(r["query_hash"], 16): r["plan_count"] for s in out.sets for r in s}
        check("duplicates by object, @minimum_execution_count = %d" % minimum,
              not out.errors and got == want, "got %s, expected %s" % (got, want))


def rows_workload():
    spiller = dict(plan=200, obj="dbo.made_spiller")
    return [
        row(hash=1, execs=100, cpu=1000, dur=1000, reads=1000, writes=100, spills=1000, grant=100),
        # C11
        row("procedure", execs=10, cpu=500, dur=500, spills=4000, min_worker_time=1000,
            max_worker_time=400000, **spiller),
        row("trigger", plan=201, obj="dbo.made_trigger", execs=10, cpu=300, dur=300, spills=500),
        row("function", plan=202, obj="dbo.made_function", execs=10, cpu=300, dur=300),
        # C12: one hash in two procedures; the cheap one runs more
        row(hash=2, plan=210, execs=30, cpu=30, dur=30, sql=210),
        row(hash=2, plan=211, execs=3, cpu=900, dur=900, sql=211),
        row("procedure", plan=210, obj="dbo.made_cheap", execs=30, cpu=30, dur=30, sql=210),
        row("procedure", plan=211, obj="dbo.made_costly", execs=3, cpu=900, dur=900, sql=211),
        # C13: one run each, the costly one has the higher handle
        row(hash=3, plan=220, execs=1, cpu=1, dur=1, sql=220, text="SELECT 'cheap';"),
        row(hash=3, plan=221, execs=1, cpu=700, dur=700, sql=221, text="SELECT 'costly';"),
        # C15: one run of 41 used its grant
        row(hash=4, execs=41, cpu=200, dur=200, grant=1800),
        # C16: a statement of a function, one of a procedure older than @start_date
        row(hash=5, plan=202, execs=10, cpu=250, dur=250),
        row(hash=6, plan=230, execs=10, cpu=260, dur=260, created=10),
        row("procedure", plan=230, obj="dbo.made_old", execs=10, cpu=260, dur=260, created=5000),
        # C17
        row(hash=7, execs=10, cpu=270, dur=270),
        # C18: 150 runs in 102 seconds
        row(hash=8, execs=150, cpu=280, dur=280),
        row(hash=9, execs=1000, cpu=290, dur=290),
    ]


def group_table_functions(server, password, R):
    """Statements of multi-statement table functions, which no object stats hold."""
    T, check = begin(server, password, R, "table functions")
    other = DATABASE + "_tvf"
    drop = ("IF DB_ID(N'%s') IS NOT NULL BEGIN ALTER DATABASE %s SET SINGLE_USER WITH ROLLBACK "
            "IMMEDIATE; DROP DATABASE %s; END;" % ((other,) * 3))
    T.sql(drop + "\nGO\nCREATE DATABASE %s;" % other, "master")
    try:
        # The same statement in two functions, run from another database.
        body = ("CREATE FUNCTION dbo.qc_tvf_%s () RETURNS @r TABLE (n bigint NULL) AS BEGIN "
                "INSERT @r (n) SELECT COUNT_BIG(*) FROM sys.all_columns AS qc_tvf_mark; RETURN; END;\nGO\n")
        T.sql(body % "one" + body % "two", other)
        T.sql("DECLARE @i integer = 0; WHILE @i < 20 BEGIN SET @i += 1; "
              "SELECT x = (SELECT MAX(o.n) FROM {0}.dbo.qc_tvf_one() AS o) INTO #o; DROP TABLE #o; "
              "SELECT x = (SELECT MAX(o.n) FROM {0}.dbo.qc_tvf_two() AS o) INTO #t; DROP TABLE #t; END;"
              .format(other))
        parameters = "@impact_threshold = 0, @database_name = N'%s'" % other

        out = T.run_proc(parameters)
        ran(check, "call without error", out, 3)
        got = [q for q in (out.sets[1] if len(out.sets) == 3 else []) if "INSERT @r" in (q["query_text"] or "")]
        check("the statement has the name of a function", len(got) == 1
              and got[0]["object_name"] in ("[dbo].[qc_tvf_one]", "[dbo].[qc_tvf_two]"), got)
        check("both functions are counted", len(got) == 1 and "In 2 objects" in (got[0]["diagnostics"] or ""), got)
    finally:
        T.sql(drop, "master")


def group_rows(server, password, R):
    T, check = made(server, password, R, "rows")
    rows = rows_workload()
    proc = T.workload(rows)
    # Values that row() does not take
    T.sql("UPDATE dbo.made_query_stats SET total_used_grant_kb = 46080, max_grant_kb = 45056, "
          "max_used_grant_kb = 45056 WHERE query_hash = 0x%016X;\n"
          "UPDATE dbo.made_query_stats SET min_rows = 0, max_rows = 75000 WHERE query_hash = 0x%016X;\n"
          "UPDATE dbo.made_query_stats SET creation_time = DATEADD(SECOND, -102, GETDATE()) "
          "WHERE query_hash = 0x%016X;\n"
          "UPDATE dbo.made_query_stats SET creation_time = '19000101' WHERE query_hash = 0x%016X;"
          % (4, 7, 8, 9))
    everything = "@impact_threshold = 0, @top = 100, @minimum_execution_count = 1"

    def read(parameters=everything):
        out = T.run_proc(parameters, proc)
        ran(check, "rows: " + parameters, out, 3)
        if out.errors or len(out.sets) != 3:
            return {}
        return {(q["object_name"] if q["query_type"] != "Statement" else int(q["query_hash"], 16)): q
                for q in out.sets[1]}

    got = read()
    if not got:
        return

    def text(key, column="diagnostics"):
        return str(got.get(key, {}).get(column) or "")

    spiller = got.get("[dbo].[made_spiller]", {})
    check("C11 procedure spills", spiller.get("spills_share") == 100
          and "Spills (4,000 total)" in text("[dbo].[made_spiller]")
          and '<spills total="4000"' in text("[dbo].[made_spiller]", "resource_metrics")
          and "spills" in text("[dbo].[made_spiller]", "high_signals"), spiller)
    check("C11 trigger spills", "Spills (500 total)" in text("[dbo].[made_trigger]"),
          got.get("[dbo].[made_trigger]"))
    function = got.get("[dbo].[made_function]", {})
    metrics = text("[dbo].[made_function]", "resource_metrics")
    check("C11 unknown is NULL", function and function["spills_share"] is None
          and function["grant_share"] is None and spiller.get("grant_share", 0) is None
          and not any(tag in metrics for tag in ("<spills", "<grant", "<used_grant", "<rows"))
          and function["impact_score"] is not None, (function, metrics))
    check("C11 object parameter sniffing",
          "Parameter sniffing (CPU 1-400 ms, avg 50 ms)" in text("[dbo].[made_spiller]"),
          text("[dbo].[made_spiller]"))
    check("C12 the plan with the most CPU", text(2, "object_name") == "[dbo].[made_costly]"
          and "In 2 objects (the one with the most CPU is shown)" in text(2), got.get(2))
    check("C12 one object, no label", "objects (" not in text(6), text(6))
    check("C13 the costly text", "costly" in text(3, "query_text"), text(3, "query_text"))
    check("C15 wasteful grant", "Wasteful grant (1,800 MB granted, 2.5% used)" in text(4), text(4))
    check("C16 function statement", text(5, "object_name") == "[dbo].[made_function]", got.get(5))
    check("C17 minimum of 0 rows", "Row count variance (0 to 75,000)" in text(7), text(7))
    check("C18 young plan", "High frequency" not in text(8), text(8))
    check("C18 old plan", "High frequency" not in text(9), text(9))

    got = read(everything + ", @start_date = '%s'"
               % T.rows("SELECT d = CONVERT(varchar(23), DATEADD(MINUTE, -4000, GETDATE()), 126)")[0]["d"])
    check("C16 object left out by the date keeps its name",
          text(6, "object_name") == "[dbo].[made_old]" and "[dbo].[made_old]" not in got, got.get(6))

    # C16 PSP and C23: the text names the object; 123 is an object that does not exist
    for number, object_id in ((5, "OBJECT_ID(N'dbo.made_function')"), (7, "123")):
        T.sql("UPDATE t SET t.text = CONCAT(N'SELECT 1 option (PLAN PER VALUE(ObjectID = ', %s, "
              "N', QueryVariantID = 1, predicate_range([a].[dbo].[b].[k] = @k, 100.0, 1000.0)))') FROM dbo.made_texts AS t WHERE t.handle IN "
              "(SELECT s.sql_handle FROM dbo.made_query_stats AS s WHERE s.query_hash = 0x%016X);"
              % (object_id, number))
    T.sql("UPDATE dbo.made_query_stats SET sql_handle = 0x03000000 + plan_handle "
          "WHERE query_hash = 0x%016X;\n"
          "UPDATE t SET t.handle = 0x03000000 + s.plan_handle FROM dbo.made_texts AS t "
          "JOIN dbo.made_query_stats AS s ON s.query_hash = 0x%016X "
          "AND t.handle = 0x0300 + SUBSTRING(s.plan_handle, 3, 62);" % (5, 5))
    T.sql("UPDATE dbo.made_procedure_stats SET object_id = 123 "
          "WHERE object_id = OBJECT_ID(N'dbo.made_cheap');")
    got = read()
    lost = "object_id 123 (no permission to see its name, or it was dropped)"
    check("C16 PSP variant", text(5, "object_name") == "[dbo].[made_function]", got.get(5))
    check("C23 PSP variant of an unseen object", text(7, "object_name") == lost, got.get(7))
    check("C23 unseen object", lost in got, sorted(map(str, got)))

    # Variants in two objects, one with a hint of its own; a plan of no object
    # costs most; a query that only mentions the words
    hint = ("PLAN PER VALUE(ObjectID = %d, QueryVariantID = 1, "
            "predicate_range([a].[dbo].[b].[k] = @k, 100.0, 1000.0))")
    ids = T.rows("SELECT a = OBJECT_ID(N'dbo.made_function'), b = OBJECT_ID(N'dbo.made_trigger')")[0]
    mention = "SELECT 'option (PLAN PER VALUE(ObjectID = 5,';"
    proc = T.workload(rows + [
        row(hash=20, plan=300, sql=300, cpu=900, text="SELECT 2 option (%s)" % (hint % ids["a"])),
        row(hash=20, plan=301, sql=301, cpu=100,
            text="SELECT 2 OPTION ( %s, MAXDOP 1)" % (hint % ids["b"])),
        row(hash=21, plan=210, sql=210, cpu=10),
        row(hash=21, plan=211, sql=211, cpu=20),
        row(hash=21, plan=302, sql=302, cpu=900, text="SELECT 3;"),
        row(hash=22, plan=303, sql=303, cpu=800, text=mention),
        row(hash=23, plan=304, sql=304, cpu=800,
            text="SELECT 'PLAN PER VALUE(ObjectID = 5, QueryVariantID = 1)' OPTION (MAXDOP 1);"),
    ])
    got = read()
    check("C16 two variants", "In 2 objects" in text(20)
          and text(20, "object_name") == "[dbo].[made_function]", got.get(20))
    check("C12 shown plan of no object", "Also in 2 objects" in text(21)
          and "most CPU is shown" not in text(21) and not text(21, "object_name"), got.get(21))
    for number in (22, 23):
        check("C16 a mention is no hint %d" % number,
              number in got and not text(number, "object_name") and "objects" not in text(number),
              got.get(number))

    # TRY_CONVERT and the like do not compile at compatibility level 100
    level = T.rows("SELECT l = compatibility_level FROM sys.databases WHERE name = DB_NAME()")[0]["l"]
    T.sql("ALTER DATABASE CURRENT SET COMPATIBILITY_LEVEL = 100;")
    try:
        T.install(proc.split(".")[1], MADE)
        ran(check, "compatibility level 100", T.run_proc("@impact_threshold = 0", proc), 3)
    finally:
        T.sql("ALTER DATABASE CURRENT SET COMPATIBILITY_LEVEL = %d;" % level)

    # A view without the spill columns
    T.sql("ALTER TABLE dbo.made_procedure_stats DROP COLUMN total_spills, min_spills, max_spills;")
    got = read()
    spiller = got.get("[dbo].[made_spiller]", {})
    check("C11 no spill columns", spiller and spiller["spills_share"] is None
          and "Spills" not in text("[dbo].[made_spiller]"), spiller)


GROUPS = [
    group_basic,
    group_rows,
    group_shares,
    group_totals,
    group_health,
    group_findings,
    group_lists,
    group_text,
    group_outside,
    group_table_functions,
    group_warnings,
    group_rdsadmin,
]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--server", default="SQL2022")
    ap.add_argument("--password", default="L!nt0044")
    ap.add_argument("--groups", default="", help="only these groups, for example: basic,health")
    args = ap.parse_args()
    groups = [g for g in GROUPS if not args.groups or g.__name__[6:] in args.groups.split(",")]
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")

    print("Running sp_QuickieCache assertion tests against %s..." % args.server)
    R = Results()
    try:
        for function in groups:
            start = time.monotonic()
            try:
                function(args.server, args.password, R)
            except Exception:
                R.check(function.__name__, "the test function finished", False,
                        traceback.format_exc()[-1500:])
            print("[timing] %5.1fs %s" % (time.monotonic() - start, function.__name__), flush=True)
    finally:
        cleanup(args.server, args.password)

    for r in R.items:
        print("  [%s] %s: %s%s" % ("PASS" if r["passed"] else "FAIL", r["group"], r["name"],
                                   "" if r["passed"] else "  (%s)" % r["detail"][:600]))
    print("\nResults: %d passed, %d failed, %d total" % (R.passed, R.failed, len(R.items)))
    sys.exit(1 if R.failed or not R.items else 0)


if __name__ == "__main__":
    main()
