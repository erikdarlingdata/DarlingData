"""
sp_PressureDetector assertion test harness
==========================================
The suite makes a scratch database, installs the procedure from the source file
next to this folder into it, runs the test groups and drops the database. The
procedure in master is not used or changed.

The procedure returns many result sets and XML columns, and sqlcmd text output
cannot be split into them reliably, so the statements are sent through a small
PowerShell 7 (pwsh) client that uses System.Data.SqlClient, which pwsh ships.

To add a test group: write group_<area>(server, password, R), start it with
    T, check = begin(server, password, R, "<area>")
and add it to GROUPS. A group must run on its own and more than once, and its
checks must pass on an idle server and on a busy one.

Usage:
    python run_tests.py [--server SQL2022] [--password ...]

PD_TEST_DATABASE names the scratch database, PWSH_BIN the pwsh to use.
Exits 1 if any assertion fails.
"""

import argparse
import atexit
import base64
import contextlib
import json
import os
import re
import subprocess
import sys
import threading
import time
import traceback

HERE = os.path.dirname(os.path.abspath(__file__))
SOURCE = os.path.join(os.path.dirname(HERE), "sp_PressureDetector.sql")
# Two runs on one server at the same time need two names.
DATABASE = os.environ.get("PD_TEST_DATABASE", "pressuredetector_test")
PROCEDURE = "dbo.sp_PressureDetector"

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

    def connection(self, database, app="pd_test"):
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
        text = re.sub(r"dbo\.sp_PressureDetector\b", "dbo." + name, text)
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
        app = "pd_bg_%s_%d" % (name, os.getpid())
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
    # The DAC notes depend on the server's settings and sessions, so they are not counted.
    got = [s for s in out.sets if not {"how_to_use_the_dac", "dac_thief"} & set(s.columns)]
    check(name, not out.errors and len(got) == sets,
          "errors %s; %d result sets, %d expected: %s"
          % (out.errors[:3], len(got), sets, [s.columns[:2] for s in got]))


def group_basic(server, password, R):
    T, check = begin(server, password, R, "basic")
    ran(check, "default run", T.run_proc(), 12)
    ran(check, "@what_to_check = 'cpu'", T.run_proc("@what_to_check = 'cpu'"), 6)
    ran(check, "@what_to_check = 'memory'", T.run_proc("@what_to_check = 'memory'"), 6)
    wrong = []
    for parameter, sets in (("@skip_queries", 10), ("@skip_plan_xml", 12),
                            ("@skip_waits", 11), ("@skip_perfmon", 11)):
        ran(lambda name, ok, detail: ok or wrong.append((name, detail)),
            parameter, T.run_proc(parameter + " = 1"), sets)
    check("each @skip_ parameter", not wrong, wrong)
    ran(check, "@debug = 1", T.run_proc("@debug = 1"), 19)
    ran(check, "@help = 1", T.run_proc("@help = 1"), 3)


def group_sample(server, password, R):
    T, check = begin(server, password, R, "sample")
    out = T.run_proc("@sample_seconds = 2")
    check("@sample_seconds = 2 runs without an error", not out.errors, out.errors[:3])
    for name, column in (("waits", "wait_type"), ("disk", "drive"), ("perfmon", "counter_name")):
        sets = out.with_columns(column, "sample_seconds")
        # A sample can have no rows. The column is the time that really passed,
        # so it can be more than the 2 that were asked for.
        check("%s result has sample_seconds" % name,
              len(sets) == 1 and all(r["sample_seconds"] >= 2 for r in sets[0]),
              [s[:2] for s in sets] or [s.columns[:3] for s in out.sets])


def group_blocking(server, password, R):
    T, check = begin(server, password, R, "blocking")
    T.sql("DROP TABLE IF EXISTS dbo.block_me;\n"
          "CREATE TABLE dbo.block_me (id integer NOT NULL PRIMARY KEY, x integer NOT NULL);\n"
          "INSERT dbo.block_me (id, x) VALUES (1, 0);")

    def blocking():
        """The procedure's blocking rows for the scratch database only."""
        out = T.run_proc("@troubleshoot_blocking = 1")
        return out, [r for s in out.with_columns("blocking_level") for r in s
                     if r["database_name"] == DATABASE]

    spid = ("SELECT s.session_id FROM sys.dm_exec_sessions AS s "
            "WHERE s.program_name = N'{app}'")
    with T.background("holder", "BEGIN TRANSACTION; UPDATE dbo.block_me SET x = 1;",
                      spid + " AND s.status = N'sleeping' AND s.open_transaction_count > 0") as holder:
        with T.background("waiter", "UPDATE dbo.block_me SET x = 2;",
                          spid + " AND EXISTS (SELECT 1/0 FROM sys.dm_exec_requests AS r "
                          "WHERE r.session_id = s.session_id AND r.blocking_session_id > 0)") as waiter:
            ids = [T.rows(spid.replace("{app}", app))[0]["session_id"] for app in (holder, waiter)]
            out, rows = blocking()

    found = {r["session_id"]: r for r in rows}
    lead, blocked = found.get(ids[0], {}), found.get(ids[1], {})
    check("runs without an error", not out.errors, out.errors[:3])
    check("gives the 2 sessions", len(rows) == 2 and set(found) == set(ids), (ids, rows))
    check("lead blocker is level 0 and blocks 1",
          (lead.get("blocking_level"), lead.get("blocked_session_count"),
           lead.get("blocking_session_id", 0)) == (0, 1, None), lead)
    check("waiter is level 1, blocked by the lead blocker",
          (blocked.get("blocking_level"), blocked.get("blocking_session_id"),
           blocked.get("top_level_blocker"), blocked.get("blocked_session_count"))
          == (1, ids[0], ids[0], 0), blocked)
    out, rows = blocking()
    check("no blocking gives no rows", not out.errors and not rows, (out.errors[:3], rows))


def group_logging(server, password, R):
    T, check = begin(server, password, R, "logging")
    tables = ["PressureDetector_" + t for t in (
        "CPU", "CPUEvents", "CPUQueries", "FileMetrics", "Memory", "MemoryConsumers",
        "MemoryQueries", "Perfmon", "Waits")]
    T.sql("".join("DROP TABLE IF EXISTS dbo.%s;\n" % t for t in tables))
    parameters = "@log_to_table = 1, @log_database_name = N'%s'" % DATABASE

    def counts():
        """Rows per log table."""
        return {r["name"]: r["row_count"] for r in T.rows(
            "SELECT t.name, row_count = SUM(p.rows) FROM sys.tables AS t "
            "JOIN sys.partitions AS p ON p.object_id = t.object_id AND p.index_id IN (0, 1) "
            "WHERE t.name LIKE N'PressureDetector[_]%' GROUP BY t.name;")}

    out = T.run_proc(parameters)
    first = counts()
    check("first run has no error and no result sets", not out.errors and not out.sets,
          (out.errors[:3], len(out.sets)))
    check("first run makes the tables", set(first) == set(tables), first)
    out = T.run_proc(parameters)
    second = counts()
    check("second run has no error", not out.errors, out.errors[:3])
    # Tables that get rows from every run, however idle the server is.
    check("second run adds rows",
          all(second.get(t, 0) > first.get(t, 0) for t in
              ("PressureDetector_" + n for n in ("CPU", "FileMetrics", "Memory", "Perfmon"))),
          (first, second))


def group_queries(server, password, R):
    """The two lists of running queries and the thread counts.

    A copy of the procedure reads made-up tables in place of the request, memory
    grant and task views, so the rows are known on a busy server too.
    """
    T, check = begin(server, password, R, "queries")
    rcsi = DATABASE + "_rcsi"
    drop_rcsi = ("IF DB_ID(N'%s') IS NOT NULL BEGIN ALTER DATABASE %s SET SINGLE_USER WITH "
                 "ROLLBACK IMMEDIATE; DROP DATABASE %s; END;" % ((rcsi,) * 3))
    T.sql(drop_rcsi, "master")
    T.sql("CREATE DATABASE %s;\nGO\nALTER DATABASE %s SET READ_COMMITTED_SNAPSHOT ON;\nGO\n"
          "ALTER DATABASE %s SET ALLOW_SNAPSHOT_ISOLATION ON;" % (rcsi, rcsi, DATABASE), "master")
    T.sql("DROP TABLE IF EXISTS dbo.pd_q_write, dbo.pd_requests, dbo.pd_grants, dbo.pd_tasks, "
          "dbo.pd_q_CPUQueries, dbo.pd_q_MemoryQueries;\n"
          "CREATE TABLE dbo.pd_q_write (x integer NOT NULL);\n"
          "INSERT dbo.pd_q_write (x) VALUES (0);\n"
          "SELECT TOP (0) r.* INTO dbo.pd_requests FROM sys.dm_exec_requests AS r;\n"
          "SELECT TOP (0) g.* INTO dbo.pd_grants FROM sys.dm_exec_query_memory_grants AS g;\n"
          "CREATE TABLE dbo.pd_tasks (task_address varbinary(8) NULL, request_id integer NULL, "
          "session_id smallint NULL, worker_address varbinary(8) NULL);")
    copy = T.install("pd_queries_copy", {
        "sys.dm_exec_requests": "dbo.pd_requests",
        "sys.dm_exec_query_memory_grants": "dbo.pd_grants",
        "sys.dm_os_tasks": "dbo.pd_tasks",
    })
    # NULs, a half of each kind, and a whole pair, in the batch of a real request.
    batch = ("N'/*z' + NCHAR(0) + N'y' + NCHAR(0) + NCHAR(0) + N' h:' + NCHAR(55357) + N' l:' "
             "+ NCHAR(56832) + N' e:' + NCHAR(55357) + NCHAR(56832) + N' x*/ "
             "WAITFOR DELAY ''00:02:00'';'")
    spid = ("SELECT r.session_id FROM sys.dm_exec_requests AS r JOIN sys.dm_exec_sessions AS s "
            "ON s.session_id = r.session_id WHERE s.program_name = N'{app}' "
            "AND r.wait_type = N'WAITFOR'")

    def rows_of(out, column):
        return {r["session_id"]: r for s in out.with_columns("query_text", column) for r in s}

    def text_of(row):
        found = re.match(r"<\?query (.*)\?>$", row.get("query_text") or "", re.S)
        return found.group(1) if found else row.get("query_text")

    # A plain write in a database that allows snapshot isolation, for the isolation level.
    # It is a session of its own: the text above must not reach the list of snapshot
    # transactions, which reads the text of each session that has one.
    idle = ("SELECT s.session_id FROM sys.dm_exec_sessions AS s WHERE s.program_name = N'{app}' "
            "AND s.status = N'sleeping' AND s.open_transaction_count > 0")
    with T.background("writer", "BEGIN TRANSACTION; UPDATE dbo.pd_q_write SET x = 1;",
                      idle) as holder, \
         T.background("text", "DECLARE @q nvarchar(max) = %s; EXECUTE sys.sp_executesql @q;"
                      % batch, spid) as app:
        real = T.rows(idle.replace("{app}", holder))[0]["session_id"]
        running = T.rows(spid.replace("{app}", app))[0]["session_id"]
        # One made-up request for each case, all with the text of the real one.
        T.sql("""
SELECT r.* INTO #r FROM sys.dm_exec_requests AS r WHERE r.session_id = %d;

DECLARE
    @text nvarchar(max), @w integer, @semi integer, @e integer;

SELECT
    @text = t.text COLLATE Latin1_General_BIN2
FROM #r AS r
CROSS APPLY sys.dm_exec_sql_text(r.sql_handle) AS t;

SELECT
    @w = CHARINDEX(N'WAITFOR', @text),
    @semi = DATALENGTH(@text) / 2,
    @e = CHARINDEX(N' e:', @text) + 3;

DECLARE
    @cases table
    (
        id integer, s integer, f integer, level integer,
        db integer, age_seconds integer
    );

INSERT @cases VALUES
    (30001, 0, -1, 2, DB_ID(), 10),
    (30002, (@w - 1) * 2, (@semi - 1) * 2, 2, DB_ID(N'%s'), -3600),
    (30003, @e * 2, -1, 4, DB_ID(), 2520000),
    (30004, 0, (@e - 1) * 2, 4, DB_ID(), 10),
    (%d, (@w - 1) * 2, -1, 2, DB_ID(), 10);

DECLARE @id integer, @s integer, @f integer, @level integer, @db integer, @age integer;
DECLARE c CURSOR LOCAL FAST_FORWARD FOR SELECT * FROM @cases;
OPEN c;
FETCH NEXT FROM c INTO @id, @s, @f, @level, @db, @age;
WHILE @@FETCH_STATUS = 0
BEGIN
    UPDATE #r SET session_id = @id, statement_start_offset = @s, statement_end_offset = @f,
        transaction_isolation_level = @level, database_id = @db,
        start_time = DATEADD(SECOND, -@age, SYSDATETIME());
    INSERT dbo.pd_requests SELECT * FROM #r;
    INSERT dbo.pd_grants (session_id, request_id, sql_handle, plan_handle, requested_memory_kb)
    SELECT r.session_id, r.request_id, r.sql_handle, r.plan_handle, 1024 FROM #r AS r;
    FETCH NEXT FROM c INTO @id, @s, @f, @level, @db, @age;
END;
""" % (running, rcsi, real))
        positions = T.rows("SELECT w = CHARINDEX(N'WAITFOR', t.text COLLATE Latin1_General_BIN2), "
                           "n = DATALENGTH(t.text) / 2 FROM dbo.pd_requests AS r "
                           "CROSS APPLY sys.dm_exec_sql_text(r.sql_handle) AS t "
                           "WHERE r.session_id = 30001;")[0]
        out = T.run_proc("@what_to_check = 'all'", procedure=copy)
        logged = T.run_proc("@log_to_table = 1, @log_database_name = N'%s', "
                            "@log_table_name_prefix = N'pd_q'" % DATABASE, procedure=copy)

        cpu = rows_of(out, "statement_start_offset")
        memory = rows_of(out, "requested_memory_gb")
        ids = {30001, 30002, 30003, 30004, real}
        check("both lists have the made-up requests",
              not out.errors and set(cpu) == ids and set(memory) == ids,
              (out.errors[:3], sorted(cpu), sorted(memory), [m["text"] for m in out.messages][:3]))

        whole = "/*z?y?? h:? l:? e:\U0001F600 x*/ WAITFOR DELAY '00:02:00';"
        statement = "WAITFOR DELAY '00:02:00';"
        for name, rows in (("cpu", cpu), ("memory", memory)):
            text = {i: text_of(r) for i, r in rows.items()}
            check(name + ": NUL and half of a pair show as ?, a whole pair stays",
                  text.get(30001) == whole, repr(text.get(30001)))
            check(name + ": the statement is cut right after NULs",
                  text.get(30002) == statement and text.get(real) == statement,
                  (text.get(30002), text.get(real)))
            check(name + ": a statement that starts or ends with half of a pair",
                  text.get(30003) == "? x*/ " + statement
                  and text.get(30004) == whole[:whole.index(" e:")] + " e:?",
                  (repr(text.get(30003)), repr(text.get(30004))))
            elapsed = {i: r["dd hh:mm:ss.mss"] for i, r in rows.items()}
            check(name + ": a request that started after the statement shows 0",
                  re.match(r"00 +00:00:00\.000$", elapsed.get(30002, "")), elapsed.get(30002))
            check(name + ": elapsed time, short and older than 576 hours",
                  re.match(r"00 +00:00:\d\d\.\d{3}$", elapsed.get(30001, ""))
                  and re.match(r"29 +04:0\d:\d\d\.000$", elapsed.get(30003, "")),
                  (elapsed.get(30001), elapsed.get(30003)))

        level = {i: r["transaction_isolation_level"] for i, r in cpu.items()}
        check("RCSI only when the database of the request has it on",
              (level.get(30002), level.get(real), level.get(30001))
              == ("Read Committed Snapshot Isolation", "Read Committed", "Read Committed"), level)
        ends = {i: (r["statement_start_offset"], r["statement_end_offset"]) for i, r in cpu.items()}
        want = {30001: (1, positions["n"]), 30002: (positions["w"], positions["n"])}
        check("statement_end_offset is the end position in characters",
              all(ends.get(i) == v for i, v in want.items()), (ends, want))
        log = T.sql("SELECT q.session_id, q.statement_end_offset, "
                    "sql_text = CONVERT(nvarchar(max), q.sql_text) "
                    "FROM dbo.pd_q_CPUQueries AS q WHERE q.session_id = 30001;", check=False)
        row = log.sets[0][0] if log.sets and log.sets[0] else {}
        check("the log table has the same end position and text",
              not logged.errors and row.get("statement_end_offset") == positions["n"]
              and "? l:?" in (row.get("sql_text") or ""), (logged.errors[:3], log.errors[:3], row))

    # Threads: 2 tasks of a user session with a worker, 1 without, 5 of a system session.
    threads = lambda: T.run_proc("@what_to_check = 'cpu', @skip_queries = 1", procedure=copy)
    add = ("INSERT dbo.pd_tasks (session_id, worker_address) "
           "SELECT TOP (%s) %s, %s FROM sys.all_columns AS a CROSS JOIN sys.all_columns AS b;")
    with T.background("user", "WAITFOR DELAY '00:02:00';", spid) as app:
        user = T.rows(spid.replace("{app}", app))[0]["session_id"]
        T.sql("\n".join((add % (2, user, "0x01"), add % (1, user, "NULL"), add % (5, 1, "0x02"))))
        few = threads()
        T.sql(add % (40000, user, "0x01"))
        many = threads()
    for name, out, used in (("2", few, 2), ("40002", many, 40002)):
        row = (out.with_columns("used_threads") or [[{}]])[0][0]
        check("%s user tasks with a worker are the used threads" % name,
              not out.errors and row.get("used_threads") == used
              and row.get("available_threads") == max(row.get("total_threads", 0) - used, 0),
              (out.errors[:3], row))

    # A statement at the end of a batch of 5 million characters.
    T.sql("DELETE dbo.pd_requests; DELETE dbo.pd_grants;")

    def seconds(size):
        """The time of the list of CPU queries for 6 requests of a batch of this size."""
        big = ("DECLARE @q nvarchar(max) = N'/*' + REPLICATE(CONVERT(nvarchar(max), N'a'), %d) "
               "+ N'*/ WAITFOR DELAY ''00:02:00'';'; EXECUTE sys.sp_executesql @q;" % size)
        with T.background("big%d" % size, big, spid) as app:
            T.sql("DELETE dbo.pd_requests;\n"
                  "SELECT r.* INTO #r FROM sys.dm_exec_requests AS r WHERE r.session_id = %d;\n"
                  "UPDATE #r SET session_id = 30001, statement_start_offset = %d;\n"
                  "INSERT dbo.pd_requests SELECT r.* FROM #r AS r CROSS JOIN "
                  "(VALUES (1), (2), (3), (4), (5), (6)) AS v (x);"
                  % (T.rows(spid.replace("{app}", app))[0]["session_id"], (size + 5) * 2))
            times = []
            for _ in range(3):
                started = time.monotonic()
                out = T.run_proc("@what_to_check = 'cpu'", procedure=copy)
                times.append(time.monotonic() - started)
            return min(times), out

    small, _ = seconds(10)
    large, out = seconds(5000000)
    texts = [text_of(r) for s in out.with_columns("query_text", "statement_start_offset") for r in s]
    check("a batch of 5 million characters costs nothing",
          texts == ["WAITFOR DELAY '00:02:00';"] * 6 and large - small < 4,
          (round(small, 2), round(large, 2), texts[:1]))
    T.sql(drop_rcsi, "master")


GROUPS = [
    group_basic,
    group_sample,
    group_blocking,
    group_logging,
    group_queries,
]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--server", default="SQL2022")
    ap.add_argument("--password", default="L!nt0044")
    args = ap.parse_args()
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")

    print("Running sp_PressureDetector assertion tests against %s..." % args.server)
    R = Results()
    try:
        for function in GROUPS:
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
