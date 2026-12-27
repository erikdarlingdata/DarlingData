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
PD_TEST_FAKE_RDS=1 (set by the workflow, for a throwaway server only) lets the
dac group make a database named rdsadmin, and drop it.
Exits 1 if any assertion fails.
"""

import argparse
import atexit
import base64
import contextlib
import datetime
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


def null_warnings(out):
    """The messages that say an aggregate dropped a NULL."""
    return [m for m in out.messages if m["number"] == 8153]


def padded(rows):
    """The text values that end in a space, by column."""
    return {k: v for r in rows for k, v in r.items() if isinstance(v, str) and v != v.rstrip(" ")}


def group_basic(server, password, R):
    T, check = begin(server, password, R, "basic")
    for name, parameters, sets in (("default run", "", 12),
                                   ("@what_to_check = 'cpu'", "@what_to_check = 'cpu'", 6),
                                   ("@what_to_check = 'memory'", "@what_to_check = 'memory'", 6)):
        out = T.run_proc(parameters)
        ran(check, name, out, sets)
        check(name + ": no NULL warning", not null_warnings(out), null_warnings(out))
    consumers = [r for s in out.with_columns("memory_consumer") for r in s]
    check("the memory consumers have no trailing spaces",
          any(r["memory_consumer"] == "Stolen Server Memory" for r in consumers)
          and not padded(consumers), consumers)
    wrong = []
    for parameter, sets in (("@skip_queries", 10), ("@skip_plan_xml", 12),
                            ("@skip_waits", 11), ("@skip_perfmon", 11)):
        ran(lambda name, ok, detail: ok or wrong.append((name, detail)),
            parameter, T.run_proc(parameter + " = 1"), sets)
    check("each @skip_ parameter", not wrong, wrong)
    out = T.sql("SET IMPLICIT_TRANSACTIONS ON;\nEXECUTE dbo.sp_PressureDetector @what_to_check = 'memory';\n"
                "SELECT trans = @@TRANCOUNT, implicit = @@OPTIONS & 2;\n"
                "IF @@TRANCOUNT > 0 ROLLBACK;\nSET IMPLICIT_TRANSACTIONS OFF;", check=False)
    left = out.with_columns("trans", "implicit")
    check("IMPLICIT_TRANSACTIONS of the caller: no transaction is left open, and it comes back",
          not out.errors and [[int(v) for v in r.values()] for s in left for r in s] == [[0, 2]],
          (out.errors[:2], left))
    ran(check, "@debug = 1", T.run_proc("@debug = 1"), 19)
    ran(check, "@help = 1", T.run_proc("@help = 1"), 3)


def group_dac(server, password, R):
    """The advice to enable the DAC, which Amazon RDS does not allow."""
    T, check = begin(server, password, R, "dac")
    # A setting that is 0 on every server in the place of the DAC's.
    off = {"N'remote admin connections'": "N'user connections'"}
    parameters = "@skip_queries = 1, @skip_waits = 1, @skip_perfmon = 1"

    def advice(procedure):
        out = T.run_proc(parameters, procedure)
        return out.errors[:3], sum(len(s) for s in out.with_columns("how_to_use_the_dac"))

    copy = T.install("sp_pd_dac", off)
    rds = T.rows("SELECT id = DB_ID(N'rdsadmin');")[0]["id"]
    if rds is None:
        got = advice(copy)
        check("the DAC is off: one row of advice", got == ([], 1), got)
        if os.environ.get("PD_TEST_FAKE_RDS") == "1":
            try:
                T.sql("CREATE DATABASE rdsadmin;", "master")
                got = advice(copy)
                check("a database named rdsadmin: no advice", got == ([], 0), got)
            finally:
                T.sql("IF DB_ID(N'rdsadmin') IS NOT NULL BEGIN ALTER DATABASE rdsadmin SET SINGLE_USER "
                      "WITH ROLLBACK IMMEDIATE; DROP DATABASE rdsadmin; END;", "master")
        else:
            print("[dac] the rdsadmin database check was skipped: PD_TEST_FAKE_RDS is not set")
    # The same check on a shared server: the copy looks for the scratch database.
    got = advice(T.install("sp_pd_dac_rds", dict(off, rdsadmin=DATABASE)))
    check("the RDS database is there: no advice", got == ([], 0), got)


def group_grants(server, password, R):
    T, check = begin(server, password, R, "grants")

    def column(out, name):
        """The text of the one result column with this name."""
        sets = out.with_columns(name)
        return sets[0][0].get(name) or "" if sets and sets[0] else ""

    # No statement may queue on the large memory grant semaphore.
    proc = T.install("pd_plans", {"SET STATISTICS XML OFF;": ""})
    over = []
    log = "@log_to_table = 1, @log_database_name = N'%s', @log_table_name_prefix = N'pd_grants'" % DATABASE
    # The second logging run has rows to compare with.
    for parameters in ("", "@what_to_check = 'memory'", "@what_to_check = 'cpu'", log, log):
        out = T.sql("SET STATISTICS XML ON;\nGO\nEXECUTE %s %s;" % (proc, parameters), check=False)
        plans = [row[s.columns[0]] for s in out.sets if "Showplan" in s.columns[0] for row in s]
        for plan in plans:
            for statement in re.split(r"(?=<StmtSimple )", plan):
                grant = re.search(r'<MemoryGrantInfo [^>]*?GrantedMemory="(\d+)"', statement)
                if not grant or int(grant.group(1)) == 0:
                    continue
                cost = float(re.search(r'StatementSubTreeCost="([^"]+)"', statement).group(1))
                text = re.search(r'StatementText="([^"]*)"', statement).group(1)
                if int(grant.group(1)) > 5120 or cost > 3:
                    over.append((parameters, int(grant.group(1)), cost, " ".join(text.split())[:80]))
        check("actual plans of '%s'" % parameters, len(plans) > 5 and not out.errors, (len(plans), out.errors[:3]))
    check("no statement has a grant over 5 MB or a cost over 3", not over, over[:4])

    # The temp tables of the procedure do not mix with those of the caller.
    out = T.sql("CREATE TABLE #stolen_memory (z integer);\nCREATE TABLE #dm_os_memory_clerks (z integer);\n"
                "EXECUTE %s @what_to_check = 'memory';" % proc, check=False)
    check("a caller with temp tables of its own", not out.errors and out.sets, out.errors[:3])

    # CPU and low memory, from made-up ring buffer records.
    T.sql("DROP TABLE IF EXISTS dbo.made_ring;\n"
          "CREATE TABLE dbo.made_ring ([timestamp] bigint, ring_buffer_type nvarchar(60), record nvarchar(3072));")

    def ring(samples, monitor=()):
        """Replace the records: (process, idle) per minute, (notification, process, system) per second."""
        rows = ["(%d, N'RING_BUFFER_SCHEDULER_MONITOR', N'<Record><SchedulerMonitorEvent><SystemHealth>"
                "<ProcessUtilization>%d</ProcessUtilization><SystemIdle>%d</SystemIdle>"
                "</SystemHealth></SchedulerMonitorEvent></Record>')" % (60000 * (i + 1), p, idle)
                for i, (p, idle) in enumerate(samples)]
        rows += ["(%d, N'RING_BUFFER_RESOURCE_MONITOR', N'<Record><ResourceMonitor><Notification>%s</Notification>"
                 "<IndicatorsProcess>%d</IndicatorsProcess><IndicatorsSystem>%d</IndicatorsSystem></ResourceMonitor>"
                 "<MemoryRecord><AvailablePhysicalMemory>1048576</AvailablePhysicalMemory><AvailableVirtualAddressSpace>"
                 "2097152</AvailableVirtualAddressSpace></MemoryRecord></Record>')" % (1000 * (i + 1), n, p, system)
                 for i, (n, p, system) in enumerate(monitor)]
        T.sql("TRUNCATE TABLE dbo.made_ring;\nINSERT dbo.made_ring SELECT osi.ms_ticks - v.age, v.t, v.r "
              "FROM sys.dm_os_sys_info AS osi CROSS JOIN (VALUES %s) AS v (age, t, r);" % ", ".join(rows))

    def values(text, name):
        return re.findall("<%s>([^<]*)</%s>" % (name, name), text)

    def panels(out):
        return column(out, "cpu_utilization_over_threshold"), column(out, "external_cpu_utilization_over_threshold")

    windows = T.install("pd_windows", {"sys.dm_os_ring_buffers": "dbo.made_ring", "@@VERSION": "N'on Windows'"})
    linux = T.install("pd_linux", {"sys.dm_os_ring_buffers": "dbo.made_ring", "@@VERSION": "N'on Linux'"})

    ring([(60, 30), (5, 10)], [("RESOURCE_MEMPHYSICAL_LOW", 2, 0), ("RESOURCE_MEMPHYSICAL_LOW", 1, 1),
                               ("RESOURCE_MEMPHYSICAL_HIGH", 2, 2), ("RESOURCE_MEMVIRTUAL_LOW", 0, 3)])
    out = T.run_proc(procedure=windows)
    sql, external = panels(out)
    check("Windows: SQL Server CPU sample", [values(sql, n) for n in (
        "sqlserver_cpu_utilization", "other_process_cpu_utilization", "total_cpu_utilization")]
        == [["60"], ["10"], ["70"]], (out.errors[:3], sql[:300]))
    check("Windows: other process CPU sample", [values(external, n) for n in (
        "sqlserver_cpu_utilization", "other_process_cpu_utilization", "total_cpu_utilization")]
        == [["5"], ["85"], ["90"]], external[:300])
    low = column(out, "low_memory")
    check("low memory: the 2 rows with a low notification and an indicator, newest first",
          (values(low, "notification_type"), values(low, "physical_memory_available_gb"))
          == (["RESOURCE_MEMPHYSICAL_LOW", "RESOURCE_MEMVIRTUAL_LOW"], ["1.00", "1.00"]), low[:600])

    ring([(60, 0), (5, 0)])
    sql, external = panels(T.run_proc(procedure=windows))
    check("Windows with no idle time is busy", (values(external, "other_process_cpu_utilization"),
          values(external, "total_cpu_utilization")) == (["95"], ["100"]), external[:300])
    out = T.run_proc(procedure=linux)
    sql, external = panels(out)
    check("Linux: no other process or total CPU", values(sql, "sqlserver_cpu_utilization") == ["60"]
          and "total_cpu" not in sql and "other_process" not in sql, sql[:300])
    check("Linux: the other process panel says why", external == "<cpu_utilization>Not available: SQL Server on "
          "Linux does not report system idle time.</cpu_utilization>", external[:300])
    T.sql("DROP TABLE IF EXISTS dbo.pd_lnx_CPUEvents;")
    out = T.run_proc("@log_to_table = 1, @log_database_name = N'%s', @log_table_name_prefix = N'pd_lnx'"
                     % DATABASE, procedure=linux)
    logged = T.rows("SELECT e.sqlserver_cpu_utilization AS s, e.other_process_cpu_utilization AS o, "
                    "e.total_cpu_utilization AS t FROM dbo.pd_lnx_CPUEvents AS e ORDER BY s;")
    check("Linux: logged with NULL", not out.errors and [(r.get("s"), r.get("o"), r.get("t")) for r in logged]
          == [(5, None, None), (60, None, None)], (out.errors[:3], logged))

    # A sample is logged once, and one that only the other processes made busy is logged too.
    T.sql("DROP TABLE IF EXISTS dbo.pd_win_CPUEvents;")
    ring([(60, 30), (5, 10), (0, 0)])
    both = []
    for _ in range(2):
        both.append(T.run_proc("@log_to_table = 1, @log_database_name = N'%s', @log_table_name_prefix = N'pd_win'"
                               % DATABASE, procedure=windows))
    logged = T.rows("SELECT e.sqlserver_cpu_utilization AS s, e.other_process_cpu_utilization AS o, "
                    "e.total_cpu_utilization AS t FROM dbo.pd_win_CPUEvents AS e ORDER BY s;")
    check("Windows: two runs log each CPU sample once", not both[0].errors + both[1].errors
          and [(r.get("s"), r.get("o"), r.get("t")) for r in logged] == [(0, 100, 100), (5, 85, 90), (60, 10, 70)],
          (both[0].errors[:2], both[1].errors[:2], logged))

    # tempdb: deferred deallocations, MARS connections and half a surrogate pair.
    T.sql("IF (SELECT d.snapshot_isolation_state FROM sys.databases AS d WHERE d.database_id = DB_ID()) = 0\n"
          "    ALTER DATABASE CURRENT SET ALLOW_SNAPSHOT_ISOLATION ON;\n"
          "DROP TABLE IF EXISTS dbo.snap, dbo.made_space, dbo.made_connections;\n"
          "CREATE TABLE dbo.snap (x integer);\n"
          "CREATE TABLE dbo.made_space (session_id integer, user_objects_alloc_page_count bigint,\n"
          "    internal_objects_alloc_page_count bigint, user_objects_dealloc_page_count bigint,\n"
          "    internal_objects_dealloc_page_count bigint, user_objects_deferred_dealloc_page_count bigint);\n"
          "INSERT dbo.made_space VALUES (32001, 131072, 0, 0, 0, 65536), (32002, 1000, 0, 0, 0, 200000);\n"
          "CREATE TABLE dbo.made_connections (session_id integer, most_recent_sql_handle varbinary(64), "
          "last_read datetime);")
    made = T.install("pd_tempdb", {"sys.dm_db_session_space_usage": "dbo.made_space",
                                   "sys.dm_exec_connections": "dbo.made_connections"})

    def current(info, session_id):
        return re.findall("<session_id>%d</session_id><tempdb_allocations_gb>([^<]*)</tempdb_allocations_gb>"
                          "<tempdb_current_gb>([^<]*)<" % session_id, info)

    info = column(T.run_proc(procedure=made), "tempdb_info")
    check("deferred deallocations are not in use", current(info, 32001) == [("1.00", "0.50")],
          current(info, 32001) or info[:300])
    check("tempdb in use is never under 0", current(info, 32002) == [("0.01", "0.00")], current(info, 32002))

    spid = ("SELECT s.session_id FROM sys.dm_exec_sessions AS s WHERE s.program_name = N'{app}' "
            "AND s.status = N'sleeping'")
    dropped = ("SELECT TOP (5000) pad = CONVERT(char(8000), 'x') INTO #t FROM sys.all_columns AS a "
               "CROSS JOIN sys.all_columns AS b; DROP TABLE #t;")
    used = (spid + " AND EXISTS (SELECT 1/0 FROM sys.dm_db_session_space_usage AS u "
            "WHERE u.session_id = s.session_id AND u.user_objects_alloc_page_count > 4000)")
    with T.background("dropped", dropped, used) as app:
        session_id = T.rows(spid.replace("{app}", app))[0]["session_id"]
        info = column(T.run_proc(), "tempdb_info")
        check("a dropped temp table uses no tempdb", [c for _, c in current(info, session_id)] == ["0.00"],
              current(info, session_id) or info[:300])
    snapshot = ("SET TRANSACTION ISOLATION LEVEL SNAPSHOT; BEGIN TRANSACTION; "
                "SELECT /* pd_mars */ s.x FROM dbo.snap AS s;")

    def blocker(session_id, procedure):
        out = T.run_proc(procedure=procedure)
        info = column(out, "tempdb_info")
        rows = [b for b in re.findall("<version_store_blockers><session_id>.*?</version_store_blockers>", info)
                if "<session_id>%d</session_id>" % session_id in b]
        return out, info, rows

    with T.background("mars", snapshot, spid + " AND s.open_transaction_count > 0") as app:
        session_id = T.rows(spid.replace("{app}", app))[0]["session_id"]
        T.sql("INSERT dbo.made_connections SELECT c.session_id, v.h, DATEADD(SECOND, -v.age, GETDATE()) "
              "FROM sys.dm_exec_connections AS c CROSS APPLY (VALUES (c.most_recent_sql_handle, 0), "
              "(NULL, 60), (NULL, 120)) AS v (h, age) WHERE c.session_id = %d;" % session_id)
        out, info, rows = blocker(session_id, made)
        check("3 connections give 1 blocker row, with the query read last",
              len(rows) == 1 and "pd_mars" in rows[0], (out.errors[:2], ascii(rows[:2] or info[:200])))
        # A lone high surrogate, a NUL, a whole pair and U+FFFE. From a table, so that no cached plan has them.
        T.sql("DROP TABLE IF EXISTS dbo.made_text;\nCREATE TABLE dbo.made_text (text nvarchar(max));\n"
              "INSERT dbo.made_text SELECT N'pd_half ' + NCHAR(55357) + N'| ' + NCHAR(0) + N'| ' + "
              "NCHAR(55357) + NCHAR(56832) + N'|' + NCHAR(65534) + N'|';")
        half = T.install("pd_half", {"sys.dm_exec_sql_text(@query_handle)":
                                     "(SELECT mt.text, dbid = NULL FROM dbo.made_text AS mt)"})
        out, info, rows = blocker(session_id, half)
        check("half a surrogate pair, NUL and U+FFFE in last_query become ?",
              not out.errors and len(rows) == 1 and "pd_half ?| ?| \U0001F600|?|" in rows[0],
              (out.errors[:2], ascii(rows[:1] or info[:200])))
        T.sql("DROP PROCEDURE IF EXISTS %s;" % half)
    T.sql("".join("DROP PROCEDURE IF EXISTS %s;\n" % p for p in (proc, windows, linux, made)))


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


def group_waits_disk_perfmon(server, password, R):
    T, check = begin(server, password, R, "waits_disk_perfmon")
    # Made-up tables, so that the numbers do not depend on the server.
    # dbo.between_samples runs in the copy between the two samples.
    T.sql("""
DROP TABLE IF EXISTS dbo.wdp_waits, dbo.wdp_perf, dbo.wdp_io, dbo.wdp_files;
DROP FUNCTION IF EXISTS dbo.wdp_file_stats;
DROP TABLE IF EXISTS dbo.wdp_log_FileMetrics;
SELECT * INTO dbo.wdp_waits FROM sys.dm_os_wait_stats;
DELETE dbo.wdp_waits WHERE wait_type IN
(N'HTBUILD_AGG', N'HTBUILD_JOIN', N'HTDELETE_AGG', N'HTDELETE_JOIN', N'LATCH_EX', N'LATCH_SH', N'LCK_M_S', N'LCK_M_X');
INSERT dbo.wdp_waits (wait_type, waiting_tasks_count, wait_time_ms, max_wait_time_ms, signal_wait_time_ms)
SELECT v.wait_type, 100, 7200000, 500, 100
FROM (VALUES (N'HTBUILD_AGG'), (N'HTBUILD_JOIN'), (N'HTDELETE_AGG'), (N'HTDELETE_JOIN'),
             (N'LATCH_EX'), (N'LATCH_SH'), (N'LCK_M_S'), (N'LCK_M_X')) AS v (wait_type);
SELECT * INTO dbo.wdp_perf FROM sys.dm_os_performance_counters;
CREATE TABLE dbo.wdp_io
(
    database_id integer, file_id integer,
    num_of_reads bigint, num_of_bytes_read bigint, io_stall_read_ms bigint,
    num_of_writes bigint, num_of_bytes_written bigint, io_stall_write_ms bigint,
    size_on_disk_bytes bigint
);
SELECT * INTO dbo.wdp_files FROM sys.master_files;
SELECT * INTO #f FROM sys.master_files WHERE database_id = 1 AND file_id = 1;
UPDATE #f SET database_id = DB_ID(), file_id = 998, name = N'wdp_old';
INSERT dbo.wdp_files SELECT * FROM #f;
UPDATE #f SET file_id = 999, name = N'wdp_new';
INSERT dbo.wdp_files SELECT * FROM #f;
GO
CREATE FUNCTION dbo.wdp_file_stats (@database_id integer, @file_id integer)
RETURNS table AS RETURN SELECT w.* FROM dbo.wdp_io AS w;
GO
CREATE OR ALTER PROCEDURE dbo.wdp_between_samples AS RETURN;
""")
    waits = T.install("wdp_waits_copy", {
        "sys.dm_os_wait_stats": "dbo.wdp_waits",
        "sys.dm_os_performance_counters": "dbo.wdp_perf",
        "sys.dm_io_virtual_file_stats": "dbo.wdp_file_stats",
        "sys.master_files": "dbo.wdp_files",
        "WAITFOR DELAY @waitfor": "EXECUTE dbo.wdp_between_samples; WAITFOR DELAY @waitfor"})
    skip = "@skip_queries = 1, @skip_plan_xml = 1"

    def between(body):
        T.sql("CREATE OR ALTER PROCEDURE dbo.wdp_between_samples AS %s" % body)

    def wait_rows(out):
        return {r["wait_type"]: r for s in out.with_columns("wait_type", "description") for r in s}

    # The list of waits
    out = T.run_proc(skip, waits)
    found = wait_rows(out)
    batch = "Potential batch mode performance issues"
    latch = "Non-page latches: parallel scans, file and heap growth"
    expected = {"HTBUILD_AGG": batch, "HTBUILD_JOIN": batch, "HTDELETE_AGG": batch,
                "HTDELETE_JOIN": batch, "LATCH_EX": latch, "LATCH_SH": latch}
    got = {w: found.get(w, {}).get("description") for w in expected}
    check("batch mode hash and latch waits are listed", not out.errors and got == expected,
          (out.errors[:3], got))

    # Wait statistics that are cleared during a sample
    def cleared(out):
        return [m for m in out.messages if "cleared during the sample" in m["text"]]

    between("UPDATE dbo.wdp_waits SET waiting_tasks_count = waiting_tasks_count + 1, "
            "wait_time_ms = wait_time_ms + 2000 WHERE wait_type = N'LCK_M_X';")
    out = T.run_proc(skip + ", @sample_seconds = 1", waits)
    found = wait_rows(out)
    check("no clear gives no message",
          not out.errors and not cleared(out) and list(found) == ["LCK_M_X"],
          (out.errors[:3], cleared(out), list(found)))
    # Short background sleeps are not hash spills
    for label, count, wait_ms, expected in (("short sleeps are left out of a sample", 200, 10000, []),
                                            ("long sleeps are shown in a sample", 2, 5000, ["SLEEP_TASK"])):
        between("UPDATE dbo.wdp_waits SET waiting_tasks_count = waiting_tasks_count + %d, "
                "wait_time_ms = wait_time_ms + %d WHERE wait_type = N'SLEEP_TASK';" % (count, wait_ms))
        out = T.run_proc(skip + ", @sample_seconds = 1", waits)
        found = wait_rows(out)
        check(label, not out.errors and list(found) == expected, (out.errors[:3], list(found)))
    between("UPDATE dbo.wdp_waits SET waiting_tasks_count = 3, wait_time_ms = 4500, "
            "max_wait_time_ms = 4000, signal_wait_time_ms = 9 WHERE wait_type = N'LCK_M_S';")
    out = T.run_proc(skip + ", @sample_seconds = 1", waits)
    row = wait_rows(out).get("LCK_M_S", {})
    check("waits since a clear are shown",
          not out.errors and (row.get("wait_time_seconds"), row.get("waiting_tasks_count"),
                              row.get("max_wait_time_ms"), row.get("percent_signal_waits"))
          == (4.5, "3", "4,000", 0.2), (out.errors[:3], row))
    check("a clear gives one message", len(cleared(out)) == 1, out.messages)

    # A clear resets every wait, also one that is higher than before the clear
    T.sql("UPDATE dbo.wdp_waits SET waiting_tasks_count = 2, wait_time_ms = 1000, "
          "signal_wait_time_ms = 9 WHERE wait_type = N'LCK_M_S';\n"
          "UPDATE dbo.wdp_waits SET waiting_tasks_count = 100, wait_time_ms = 7200000 "
          "WHERE wait_type = N'LCK_M_X';")
    between("BEGIN UPDATE dbo.wdp_waits SET waiting_tasks_count = 5, wait_time_ms = 6000, "
            "signal_wait_time_ms = 6 WHERE wait_type = N'LCK_M_S'; "
            "UPDATE dbo.wdp_waits SET waiting_tasks_count = 1, wait_time_ms = 10 "
            "WHERE wait_type = N'LCK_M_X'; END;")
    out = T.run_proc(skip + ", @sample_seconds = 1", waits)
    row = wait_rows(out).get("LCK_M_S", {})
    check("a wait that went up over a clear counts from zero",
          not out.errors and (row.get("wait_time_seconds"), row.get("waiting_tasks_count"),
                              row.get("percent_signal_waits")) == (6, "5", 0.1),
          (out.errors[:3], row))

    # The rate in a sample is over the real milliseconds
    difference = 1000000000
    between("BEGIN UPDATE dbo.wdp_perf SET cntr_value = cntr_value + %d "
            "WHERE counter_name = N'Batch Requests/sec'; WAITFOR DELAY '00:00:00.500'; END;"
            % difference)
    out = T.run_proc(skip + ", @sample_seconds = 1, @debug = 1", waits)
    shown = [r for s in out.with_columns("total_difference_per_second") for r in s
             if r["counter_name"].strip() == "Batch Requests/sec"]
    times = sorted(datetime.datetime.fromisoformat(r["sample_time"])
                   for s in out.with_columns("table_name", "cntr_value") for r in s
                   if r["table_name"] == "@dm_os_performance_counters"
                   and r["counter_name"].strip() == "Batch Requests/sec")
    ms = (times[-1] - times[0]).total_seconds() * 1000 if times else 0
    rate = int(shown[0]["total_difference_per_second"].replace(",", "")) if shown else 0
    # datetime is exact to about 3 ms only
    check("the rate is over the real milliseconds",
          not out.errors and ms > 0
          and difference * 1000 / (ms + 5) - 1 <= rate <= difference * 1000 / (ms - 5),
          (out.errors[:3], ms, rate))

    # A file that is new in a sample
    T.sql("INSERT dbo.wdp_io VALUES (DB_ID(), 998, 10, 81920, 100, 10, 81920, 100, 1073741824);")
    between("BEGIN UPDATE dbo.wdp_io SET num_of_reads += 5, io_stall_read_ms += 50; "
            "INSERT dbo.wdp_io VALUES (DB_ID(), 999, 4, 32768, 800, 2, 16384, 100, 2147483648); END;")
    out = T.run_proc(skip + ", @sample_seconds = 1, @minimum_disk_latency_ms = -1", waits)
    files = {r["database_file_details"].split()[0]: r
             for s in out.with_columns("drive", "sample_seconds") for r in s}
    old, new = files.get("wdp_old", {}), files.get("wdp_new", {})
    check("an old file has the change in the sample",
          not out.errors and (old.get("total_read_count"), old.get("total_write_count"),
                              old.get("avg_read_stall_ms")) == ("5", "0", 10), (out.errors[:3], old))
    check("a file that is new in the sample is listed from zero",
          (new.get("total_read_count"), new.get("total_write_count"), new.get("avg_read_stall_ms"),
           new.get("avg_write_stall_ms"), new.get("file_size_gb"))
          == ("4", "2", 200, 50, 2) and new.get("sample_seconds", 0) >= 1, (files.keys(), new))

    # A login without VIEW ANY DEFINITION sees no row in sys.master_files.
    # Database 32000 is one that was just dropped.
    login = "pd_test_limited_" + DATABASE
    files_copy = T.install("wdp_files_copy", {"sys.dm_io_virtual_file_stats": "dbo.wdp_file_stats"})
    drop_login = "IF SUSER_ID(N'%s') IS NOT NULL DROP LOGIN %s;" % (login, login)
    try:
        T.sql("%s CREATE LOGIN %s WITH PASSWORD = N'Aa1!%s'; GRANT VIEW SERVER STATE TO %s;"
              % (drop_login, login, uuid.uuid4(), login), "master")
        T.sql("CREATE USER {0} FOR LOGIN {0};\nALTER ROLE db_owner ADD MEMBER {0};".format(login))
        T.sql("DELETE dbo.wdp_io;\n"
              "INSERT dbo.wdp_io VALUES (DB_ID(), 1, 10, 81920, 5000, 10, 81920, 5000, 1073741824), "
              "(DB_ID(), 2, 10, 81920, 10, 10, 81920, 10, 1073741824), "
              "(32000, 1, 10, 81920, 5000, 10, 81920, 5000, 1073741824);")
        as_login = "EXECUTE AS LOGIN = N'%s';" % login

        def file_rows(parameters):
            out = T.run_proc(skip + parameters + "; REVERT", files_copy, before=as_login)
            return out, [r for s in out.with_columns("drive", "database_file_details") for r in s]

        def told(out):
            return [m for m in out.messages if "VIEW ANY DEFINITION" in m["text"]]

        details = "file id %d (file names and sizes need VIEW ANY DEFINITION)"
        for label, parameters in (("", ""), (" in a sample", ", @sample_seconds = 1")):
            if parameters:
                T.sql("CREATE OR ALTER PROCEDURE dbo.wdp_between_samples AS "
                      "UPDATE dbo.wdp_io SET num_of_reads += 10, io_stall_read_ms += 5000 "
                      "WHERE file_id = 1;")
                files_copy = T.install("wdp_files_copy", {
                    "sys.dm_io_virtual_file_stats": "dbo.wdp_file_stats",
                    "WAITFOR DELAY @waitfor":
                        "EXECUTE dbo.wdp_between_samples; WAITFOR DELAY @waitfor"})
            out, rows = file_rows(parameters)
            check("without the permission a slow file is listed" + label,
                  not out.errors and [(r["drive"], r["database_name"], r["database_file_details"],
                                       r["file_size_gb"]) for r in rows]
                  == [("Unknown", DATABASE, details % 1, None)], (out.errors[:3], rows))
            check("one message names the permission" + label, len(told(out)) == 1, out.messages)

        out = T.run_proc("@log_to_table = 1, @log_database_name = N'%s', "
                         "@log_table_name_prefix = N'wdp_log'; REVERT" % DATABASE, files_copy, before=as_login)
        # The CPU sections log what runs on the server, so their errors do not count.
        logged = T.rows("SELECT l.drive, l.database_file_details FROM dbo.wdp_log_FileMetrics AS l "
                        "ORDER BY l.database_file_details;")
        check("without the permission the files are logged",
              [(r["drive"], r["database_file_details"]) for r in logged]
              == [("Unknown", details % 1), ("Unknown", details % 2)], (out.errors[:3], logged))
        # Two databases whose names differ only in case, as on a case-sensitive server
        T.sql("CREATE OR ALTER FUNCTION dbo.wdp_db_name (@database_id integer) "
              "RETURNS sysname AS BEGIN RETURN CASE @database_id WHEN 1 THEN N'wdp_case' "
              "ELSE N'WDP_CASE' END; END;")
        T.sql("DELETE dbo.wdp_io;\n"
              "INSERT dbo.wdp_io VALUES (1, 1, 10, 81920, 100, 10, 81920, 100, 1073741824), "
              "(2, 1, 4010, 81920, 100, 10, 81920, 100, 1073741824);")
        T.sql("CREATE OR ALTER PROCEDURE dbo.wdp_between_samples AS "
              "UPDATE dbo.wdp_io SET num_of_reads += 10;")
        case_copy = T.install("wdp_case_copy", {
            # The names are compared in the collation of the database of the procedure.
            "database_name nvarchar(128)":
                "database_name nvarchar(128) COLLATE Latin1_General_100_CI_AS",
            "sys.dm_io_virtual_file_stats": "dbo.wdp_file_stats",
            "DB_NAME(vfs.database_id)": "dbo.wdp_db_name(vfs.database_id)",
            "WAITFOR DELAY @waitfor": "EXECUTE dbo.wdp_between_samples; WAITFOR DELAY @waitfor"})
        out = T.run_proc(skip + ", @sample_seconds = 1, @minimum_disk_latency_ms = -1; REVERT",
                         case_copy, before=as_login)
        rows = [r for s in out.with_columns("drive", "database_file_details") for r in s]
        check("names that differ only in case are not paired",
              not out.errors and sorted((r["database_name"], r["total_read_count"]) for r in rows)
              == [("WDP_CASE", "10"), ("wdp_case", "10")], (out.errors[:3], rows))

        # ALTER ANY DATABASE shows sys.master_files. File 997 has no row in it.
        T.sql("DELETE dbo.wdp_io;\n"
              "INSERT dbo.wdp_io VALUES (DB_ID(), 1, 10, 81920, 100, 10, 81920, 100, 1073741824), "
              "(DB_ID(), 997, 10, 81920, 100, 10, 81920, 100, 1073741824);")
        T.sql("GRANT ALTER ANY DATABASE TO %s;" % login, "master")
        out, rows = file_rows(", @minimum_disk_latency_ms = -1")
        check("a login that sees sys.master_files gets no nameless file and no message",
              not out.errors and not told(out) and len(rows) == 1 and rows[0]["drive"] != "Unknown"
              and "file id" not in rows[0]["database_file_details"], (out.errors[:3], told(out), rows))

        out = T.run_proc(skip, files_copy)
        check("with the permission there is no message", not out.errors and not told(out),
              (out.errors[:3], told(out)))
    finally:
        T.sql("DROP USER IF EXISTS %s;" % login)
        T.sql(drop_login, "master")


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
        with T.background("waiter", "DECLARE @v integer = 2; UPDATE dbo.block_me /*?> ?>>*/ SET x = @v;",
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
    check("?> in the text of a blocking row becomes ? >",
          "/*? > ? >>*/" in (blocked.get("query_text") or ""), blocked.get("query_text"))
    check("the text columns have no trailing spaces",
          rows and not padded(rows) and blocked.get("wait_type") == "LCK_M_U"
          and lead.get("wait_resource") == "", (padded(rows), blocked.get("wait_type")))
    elapsed = [r["dd hh:mm:ss.mss"] for r in rows]
    check("one space in the elapsed time",
          elapsed and all(re.match(r"\d\d \d\d:\d\d:\d\d\.\d{3}$", e) for e in elapsed), elapsed)
    check("no NULL warning", not null_warnings(out), null_warnings(out))
    out, rows = blocking()
    check("no blocking gives no rows", not out.errors and not rows, (out.errors[:3], rows))


def group_blocking_chains(server, password, R):
    T, check = begin(server, password, R, "blocking_chains")

    # A copy that reads made-up sessions, so the shapes are exact.
    fake = T.install("sp_pd_blocking_fake", {"sys.sysprocesses": "dbo.fake_processes",
                                             "sys.dm_os_waiting_tasks AS wt": "dbo.fake_waits AS wt"})
    T.sql("DROP TABLE IF EXISTS dbo.fake_processes, dbo.fake_waits;\n"
          "CREATE TABLE dbo.fake_processes (spid smallint NOT NULL, ecid smallint NOT NULL DEFAULT 0,"
          " request_id integer NOT NULL DEFAULT 0, blocked smallint NOT NULL, waittime bigint NOT NULL DEFAULT 0,"
          " lastwaittype nchar(32) NOT NULL DEFAULT N'', waitresource nchar(256) NOT NULL DEFAULT N'',"
          " dbid smallint NOT NULL DEFAULT 1, cpu integer NOT NULL DEFAULT 0, physical_io bigint NOT NULL DEFAULT 0,"
          " memusage integer NOT NULL DEFAULT 0, open_tran smallint NOT NULL DEFAULT 0,"
          " status nchar(30) NOT NULL DEFAULT N'sleeping', cmd nchar(16) NOT NULL DEFAULT N'',"
          " sql_handle varbinary(64) NULL, stmt_start integer NOT NULL DEFAULT 0, stmt_end integer NOT NULL DEFAULT 0,"
          " loginame nchar(128) NOT NULL DEFAULT N'', hostname nchar(128) NOT NULL DEFAULT N'',"
          " program_name nchar(128) NOT NULL DEFAULT N'', login_time datetime NOT NULL DEFAULT GETDATE(),"
          " last_batch datetime NOT NULL DEFAULT GETDATE());\n"
          "CREATE TABLE dbo.fake_waits (session_id smallint NULL, blocking_session_id smallint NULL,"
          " wait_duration_ms bigint NOT NULL DEFAULT 60000);")

    def fill(pairs, waits=(), waited=60000):
        sql = "TRUNCATE TABLE dbo.fake_processes;\nTRUNCATE TABLE dbo.fake_waits;\n"
        sql += "INSERT dbo.fake_processes (spid, blocked, waittime) VALUES %s;\n" % ", ".join(
            "(%d, %d, %d)" % (p + (waited,)) for p in pairs)
        if waits:
            sql += "INSERT dbo.fake_waits (session_id, blocking_session_id) VALUES %s;\n" % ", ".join(
                "(%d, %d)" % p for p in waits)
        T.sql(sql)

    def report(parameters=""):
        out = T.run_proc("@troubleshoot_blocking = 1" + parameters, procedure=fake)
        sets = [s for s in out.with_columns("blocking_chain", "query_plan")]
        return out, {r["session_id"]: r for s in sets for r in s}

    def shape(found):
        return {k: (r["blocking_level"], r["blocking_chain"], r["blocked_session_count"])
                for k, r in found.items()}

    fill([(20000, 0), (20001, 20000), (20002, 20001)])
    out, found = report()
    check("a plain chain keeps its text",
          not out.errors and shape(found) == {
              20000: (0, "20000 lead blocker", 2),
              20001: (1, " > 20000 blocking 20001", 1),
              20002: (2, " >  > 20001 blocking 20002", 0)}, (out.errors[:3], shape(found)))

    fill([(20000, 0), (20001, 0), (20002, 20000)], [(20002, 20000), (20002, 20001)])
    out, found = report()
    check("two blockers of one session are both leads that hold it",
          {k: (r["blocking_level"], r["blocked_session_count"]) for k, r in found.items()}
          == {20000: (0, 1), 20001: (0, 1), 20002: (1, 0)}, (out.errors[:3], shape(found)))

    fill([(20000, 20001), (20001, 20000), (20002, 20001)])
    out, found = report()
    check("an unresolved deadlock is shown",
          shape(found) == {
              20000: (0, "20000 blocking cycle (deadlock)", 2),
              20001: (1, " > 20000 blocking 20001", 2),
              20002: (2, " >  > 20001 blocking 20002", 0)}, (out.errors[:3], shape(found)))

    fill([(20005, 20010), (20007, 20005), (20010, 20011), (20011, 20010)])
    out, found = report()
    check("the anchor of a cycle is in the cycle, not in the queue behind it",
          len(found) == 4 and found[20010]["blocking_chain"] == "20010 blocking cycle (deadlock)"
          and found[20010]["blocked_session_count"] == 3 and found[20005]["blocking_level"] == 1,
          (out.errors[:3], shape(found)))

    fill([(20000, 20001), (20001, 20000), (20002, 20001)], waited=999)
    out, found = report()
    check("a cycle of short waits is not a deadlock",
          shape(found) == {
              20000: (0, "20000 lead blocker", 2),
              20001: (1, " > 20000 blocking 20001", 2),
              20002: (2, " >  > 20001 blocking 20002", 0)}, (out.errors[:3], shape(found)))

    # A waiting task that is younger than the snapshot closes a cycle with it.
    fill([(20000, 0), (20001, 20000)])
    T.sql("INSERT dbo.fake_waits (session_id, blocking_session_id, wait_duration_ms) VALUES (20000, 20001, -1);")
    out, found = report()
    check("a wait that began after the snapshot is not an edge",
          shape(found) == {
              20000: (0, "20000 lead blocker", 1),
              20001: (1, " > 20000 blocking 20001", 0)}, (out.errors[:3], shape(found)))

    # A parallel victim: the main thread waits on its workers, one worker on a lock.
    T.sql("TRUNCATE TABLE dbo.fake_processes;\nTRUNCATE TABLE dbo.fake_waits;\n"
          "INSERT dbo.fake_processes (spid, ecid, blocked, waittime, lastwaittype, waitresource) VALUES "
          "(20000, 0, 0, 0, N'', N''), (20001, 0, 0, 0, N'', N''), (20002, 0, 0, 90000, N'CXPACKET', N''), "
          "(20002, 1, 20001, 60000, N'LCK_M_S', N'PAG: 1:1:1');\n"
          "INSERT dbo.fake_waits (session_id, blocking_session_id, wait_duration_ms) VALUES "
          "(20002, 20000, 80000), (20002, 20001, 60000);")
    out, found = report()
    victim = found.get(20002, {})
    check("a parallel victim of two blockers keeps its lock wait",
          (victim.get("blocking_session_id"), str(victim.get("wait_type")).strip(),
           str(victim.get("wait_resource")).strip()) == (20001, "LCK_M_S", "PAG: 1:1:1"),
          (out.errors[:3], victim))

    # A start time after now, and one 30 days ago.
    fill([(20000, 0), (20001, 20000)])
    T.sql("UPDATE dbo.fake_processes SET last_batch = DATEADD(MINUTE, 1, GETDATE()) WHERE spid = 20000;\n"
          "UPDATE dbo.fake_processes SET last_batch = DATEADD(DAY, -30, GETDATE()) WHERE spid = 20001;")
    out, found = report()
    elapsed = [str(found.get(i, {}).get("dd hh:mm:ss.mss")) for i in (20000, 20001)]
    check("elapsed time is never negative",
          elapsed[0] == "00 00:00:00.000" and re.match(r"30 00:0\d:\d\d\.000$", elapsed[1]),
          (out.errors[:3], elapsed))

    fill([(20000, -2), (20001, -3), (20002, -4), (20003, -5)])
    out, found = report()
    check("sessions blocked by no session are shown",
          {k: (r["blocking_session_id"], r["blocking_chain"]) for k, r in found.items()} == {
              20000: (-2, "20000 blocked by an orphaned distributed transaction"),
              20001: (-3, "20001 blocked by deferred recovery"),
              20002: (-4, "20002 blocked by an unknown latch owner"),
              20003: (-5, "20003 blocked by an unknown latch owner")}, (out.errors[:3], shape(found)))

    T.sql("TRUNCATE TABLE dbo.fake_processes;\nTRUNCATE TABLE dbo.fake_waits;\n"
          "INSERT dbo.fake_processes (spid, blocked) SELECT TOP (500) 20000 + x.n, "
          "CASE x.n WHEN 0 THEN 0 ELSE 19999 + x.n END FROM (SELECT n = ROW_NUMBER() OVER "
          "(ORDER BY 1/0) - 1 FROM sys.all_columns) AS x ORDER BY x.n;")
    start = time.monotonic()
    out, found = report()
    seconds = time.monotonic() - start
    # 11 seconds before the loop; the limit leaves room for a busy server.
    check("a chain of 500 is fast",
          not out.errors and len(found) == 500 and found[20000]["blocked_session_count"] == 499
          and found[20499]["blocking_level"] == 499 and seconds < 6,
          (out.errors[:3], len(found), seconds))

    fill([(20000, 0), (20001, 20000)])
    out, found = report(", @log_to_table = 1, @sample_seconds = 5, @what_to_check = 'cpu'")
    check("ignored parameters get one message",
          len(found) == 2 and [m["text"] for m in out.messages if "ignores" in m["text"]]
          == ["@troubleshoot_blocking = 1 ignores these parameters: "
              "@log_to_table, @sample_seconds, @what_to_check"], out.messages)
    out = T.run_proc("@troubleshoot_blocking = 1, @debug = 1", procedure=fake)
    names = [s[0]["table_name"] for s in out.with_columns("table_name") if s]
    check("@debug = 1 shows the edges and the chain",
          names == ["@blocking_edges", "@blocking_chain"], (out.errors[:3], names))

    # Real sessions from here on.
    T.sql("DROP TABLE IF EXISTS dbo.chain_me;\n"
          "CREATE TABLE dbo.chain_me (id integer NOT NULL PRIMARY KEY, x integer NOT NULL);\n"
          "INSERT dbo.chain_me (id, x) VALUES (1, 0);")
    T.sql("CREATE OR ALTER PROCEDURE dbo.chain_victim AS UPDATE dbo.chain_me SET x = 2 WHERE id = 1;")
    spid = "SELECT s.session_id FROM sys.dm_exec_sessions AS s WHERE s.program_name = N'{app}'"
    holds = spid + " AND s.open_transaction_count > 0 AND s.status = N'sleeping'"
    blocked = (spid + " AND EXISTS (SELECT 1/0 FROM sys.dm_exec_requests AS r "
               "WHERE r.session_id = s.session_id AND r.blocking_session_id > 0)")

    def session(app):
        return T.rows(spid.replace("{app}", app))[0]["session_id"]

    def real(parameters=""):
        out = T.run_proc("@troubleshoot_blocking = 1" + parameters)
        return out, {r["session_id"]: r for s in out.with_columns("blocking_chain") for r in s}

    reader = ("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ; BEGIN TRANSACTION; "
              "SELECT x FROM dbo.chain_me WHERE id = 1;")
    with T.background("reader1", reader, holds) as one, \
         T.background("reader2", reader, holds) as two, \
         T.background("writer", "UPDATE dbo.chain_me SET x = 9 WHERE id = 1;", blocked) as three:
        ids = [session(a) for a in (one, two, three)]
        out, found = real()
    check("a writer behind two readers is counted under both",
          [(found.get(i, {}).get("blocking_level"), found.get(i, {}).get("blocked_session_count"))
           for i in ids] == [(0, 1), (0, 1), (1, 0)], (out.errors[:3], ids, shape(found)))

    # A NUL in front of the statement, half of an emoji and U+FFFE inside it.
    odd = ("DECLARE @s nvarchar(max) = N'/*' + NCHAR(0) + N'*/ UPDATE dbo.chain_me SET x = 2 /*' "
           "+ NCHAR(55357) + N'|' + NCHAR(65534) + N'*/ WHERE id = 1 OPTION (MAXDOP 1);'; EXECUTE (@s);")
    with T.background("holder", "BEGIN TRANSACTION; UPDATE dbo.chain_me SET x = 1;", holds):
        with T.background("odd", odd, blocked) as app:
            victim = session(app)
            out, found = real()
            text_of = str(found.get(victim, {}).get("query_text"))
            check("half a surrogate pair, a NUL and U+FFFE become ?",
                  not out.errors and "UPDATE dbo.chain_me SET x = 2 /*?|?*/ WHERE id = 1" in text_of,
                  (out.errors[:3], text_of))
            out, found = real(", @skip_plan_xml = 1")
            check("@skip_plan_xml = 1 reads no plans",
                  len(found) >= 2 and all(r.get("query_plan") is None for r in found.values())
                  and found.get(victim, {}).get("query_text"), (out.errors[:3], shape(found)))

    # The lead blocker alters the procedure that the blocked session runs.
    holder = ("BEGIN TRANSACTION; UPDATE dbo.chain_me SET x = 1; WAITFOR DELAY '00:00:04'; "
              "EXECUTE (N'ALTER PROCEDURE dbo.chain_victim AS RETURN;');")
    with T.background("holder", holder, spid + " AND s.open_transaction_count > 0") as lead:
        with T.background("victim", "EXECUTE dbo.chain_victim;", blocked) as app:
            ids = [session(lead), session(app)]
            deadline = time.monotonic() + 30
            while not T.rows(holds.replace("{app}", lead)) and time.monotonic() < deadline:
                time.sleep(0.2)
            start = time.monotonic()
            out = T.sql("SET LOCK_TIMEOUT 8000; SET XACT_ABORT ON;\n"
                        "BEGIN TRANSACTION;\n"
                        "EXECUTE dbo.sp_PressureDetector @troubleshoot_blocking = 1;\n"
                        "SELECT lock_timeout = @@LOCK_TIMEOUT, xact_abort = @@OPTIONS & 16384, "
                        "state = XACT_STATE();\nROLLBACK TRANSACTION;", check=False)
            seconds = time.monotonic() - start
    found = {r["session_id"]: r for s in out.with_columns("blocking_chain") for r in s}
    check("the chain comes back when the text waits on a lock",
          not out.errors and set(ids) <= set(found) and found[ids[1]]["query_text"] is None
          and seconds < 30, (out.errors[:3], ids, shape(found), seconds, found.get(ids[1], {}).get("query_text"), out.messages))
    check("one message for the text that was not read",
          len([m for m in out.messages if "could not be read" in m["text"]]) == 1, out.messages)
    after = out.with_columns("lock_timeout")
    check("the caller keeps LOCK_TIMEOUT, XACT_ABORT and a usable transaction",
          after and after[0][0] == {"lock_timeout": 8000, "xact_abort": 16384, "state": 1}, after)

    # The same, in a copy that says which plans it reads.
    T.sql("CREATE OR ALTER FUNCTION dbo.fake_plan (@h varbinary(64), @s integer, @e integer) "
          "RETURNS table AS RETURN SELECT query_plan = N'<read />';")
    counting = T.install("sp_pd_count_plans", {"sys.dm_exec_text_query_plan": "dbo.fake_plan"})
    with T.background("holder", holder.replace("AS RETURN;", "AS SELECT 1 AS x;"),
                      spid + " AND s.open_transaction_count > 0") as lead:
        with T.background("victim", "EXECUTE dbo.chain_victim;", blocked) as app:
            victim = session(app)
            deadline = time.monotonic() + 30
            while not T.rows(holds.replace("{app}", lead)) and time.monotonic() < deadline:
                time.sleep(0.2)
            out = T.run_proc("@troubleshoot_blocking = 1", procedure=counting)
    found = {r["session_id"]: r for s in out.with_columns("blocking_chain") for r in s}
    check("no plan is read when the text could not be read",
          not out.errors and victim in found and found[victim]["query_plan"] is None,
          (out.errors[:3], found.get(victim)))

    # A caller with the SET options that XML methods do not take.
    wrong = []
    for option in ("ANSI_WARNINGS OFF", "ANSI_PADDING OFF", "CONCAT_NULL_YIELDS_NULL OFF",
                   "NUMERIC_ROUNDABORT ON"):
        out = T.sql("SET %s;\nSELECT o = @@OPTIONS;\n"
                    "EXECUTE dbo.sp_PressureDetector @what_to_check = 'memory';\n"
                    "SELECT o = @@OPTIONS;" % option, check=False)
        options = [s[0]["o"] for s in out.with_columns("o")]
        if out.errors or len(options) != 2 or options[0] != options[1]:
            wrong.append((option, out.errors[:2], options))
    check("runs with the caller's SET options and gives them back", not wrong, wrong)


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

    # Tables from an older version do not have every column. They are upgraded.
    T.sql("ALTER TABLE dbo.PressureDetector_Waits DROP COLUMN server_hours_uptime, "
          "server_hours_cpu_time, max_wait_time_ms;\n"
          "ALTER TABLE dbo.PressureDetector_FileMetrics DROP COLUMN server_hours_uptime, "
          "avg_read_kb, avg_write_kb, num_of_bytes_read, num_of_bytes_written;")
    out = T.run_proc(parameters)
    third = counts()
    check("an older log table is still logged to",
          not out.errors and third["PressureDetector_FileMetrics"] > second["PressureDetector_FileMetrics"],
          (out.errors[:3], second, third))

    # A table with the name of a log table that somebody else made
    T.sql("DROP TABLE IF EXISTS dbo.Orders_Waits;\n"
          "CREATE TABLE dbo.Orders_Waits (id integer, note varchar(10), collection_time datetime2);\n"
          "INSERT dbo.Orders_Waits VALUES (1, 'old', '20200101'), (2, 'new', SYSDATETIME());")
    out = T.run_proc(parameters + ", @log_table_name_prefix = N'Orders'")
    state = T.rows("SELECT row_count = COUNT_BIG(*), columns = (SELECT COUNT_BIG(*) FROM sys.columns AS c "
                   "WHERE c.object_id = OBJECT_ID(N'dbo.Orders_Waits')), tables = (SELECT COUNT_BIG(*) "
                   "FROM sys.tables AS t WHERE t.name LIKE N'Orders[_]%') FROM dbo.Orders_Waits;")[0]
    check("a table that is not a log table stops the run with nothing changed",
          (state["row_count"], state["columns"], state["tables"]) == (2, 3, 1) and out.errors,
          (dict(state), out.errors[:3]))


def group_memory(server, password, R):
    """Memory results, read from made-up tables in the place of the system views."""
    T, check = begin(server, password, R, "memory")
    snapshot = DATABASE + "_snapshot"
    drop_snapshot = "IF DB_ID(N'%s') IS NOT NULL DROP DATABASE %s;" % (snapshot, snapshot)
    T.sql(drop_snapshot, "master")
    T.sql("""
DROP TABLE IF EXISTS dbo.mem_caches, dbo.mem_semaphores, dbo.mem_health,
    dbo.mem_files, dbo.mem_clerks, dbo.mem_groups;
CREATE TABLE dbo.mem_caches (name nvarchar(256), pages_kb bigint, pages_in_use_kb bigint,
    entries_count bigint, entries_in_use_count bigint);
INSERT dbo.mem_caches VALUES (N'TokenAndPermUserStore', 2097152, NULL, 1, 0),
    (N'Bound Trees', 1048576, 0, 1, 0), (N'Empty Cache', 0, 0, 0, 0),
    (N'Tiny Cache', 4000, 4000, 1, 1), (N'Small A', 10486, 0, 1, 0), (N'Small B', 12000, 0, 1, 0);
CREATE TABLE dbo.mem_semaphores (resource_semaphore_id smallint, target_memory_kb bigint,
    max_target_memory_kb bigint, total_memory_kb bigint, available_memory_kb bigint,
    granted_memory_kb bigint, used_memory_kb bigint, grantee_count int, waiter_count int,
    timeout_error_count bigint, forced_grant_count bigint, pool_id int);
INSERT dbo.mem_semaphores (resource_semaphore_id, max_target_memory_kb, grantee_count,
    waiter_count, timeout_error_count, pool_id)
VALUES (0, 1024, 0, 0, 0, 1), (1, NULL, 0, 0, 0, 1), (0, 1024, 0, 0, 0, 2), (1, NULL, 1, 0, 0, 2),
    (1, NULL, 0, 1, 0, 3), (1, NULL, 0, 0, 1, 4);
CREATE TABLE dbo.mem_health (snapshot_time datetime, severity_level int,
    allocation_potential_memory_mb bigint, reclaimable_cache_memory_mb bigint,
    top_memory_clerks nvarchar(max));
CREATE TABLE dbo.mem_clerks (type nvarchar(60), memory_node_id smallint, pages_kb bigint,
    virtual_memory_committed_kb bigint, awe_allocated_kb bigint,
    shared_memory_committed_kb bigint);
INSERT dbo.mem_clerks VALUES (N'MEMORYCLERK_SQLBUFFERPOOL', 0, 2097152, 1048576, 1048576, 1048576);
CREATE TABLE dbo.mem_groups (name sysname, request_max_memory_grant_percent int,
    request_max_memory_grant_percent_numeric float, total_reduced_memgrant_count bigint,
    pool_id int, total_cpu_usage_ms bigint, active_request_count int, queued_request_count int,
    blocked_task_count int, active_parallel_thread_count bigint);
INSERT dbo.mem_groups (name, request_max_memory_grant_percent,
    request_max_memory_grant_percent_numeric, total_reduced_memgrant_count,
    total_cpu_usage_ms, pool_id)
VALUES (N'whole', 25, 25, 0, 0, 1), (N'half', 0, 0.5, 0, 0, 2);
CREATE TABLE dbo.mem_files (database_id int, size int);
GO
DECLARE @sql nvarchar(max) = N'CREATE DATABASE {1} ON ';
SELECT @sql += N'(NAME = ' + QUOTENAME(df.name) + N', FILENAME = N''' +
    REPLACE(df.physical_name, N'''', N'''''') + N'.ss''),'
FROM sys.database_files AS df
WHERE df.type = 0;
SET @sql = LEFT(@sql, LEN(@sql) - 1) + N' AS SNAPSHOT OF {0};';
EXECUTE (@sql);
GO
INSERT dbo.mem_files VALUES (DB_ID(N'{0}'), 131072), (DB_ID(N'{1}'), 131072);
""".format(DATABASE, snapshot))

    copy = {"sys.dm_os_memory_cache_counters": "dbo.mem_caches",
            "sys.dm_exec_query_resource_semaphores": "dbo.mem_semaphores",
            "sys.dm_os_memory_health_history": "dbo.mem_health",
            "sys.master_files": "dbo.mem_files",
            "sys.dm_os_memory_clerks": "dbo.mem_clerks",
            "sys.dm_resource_governor_workload_groups": "dbo.mem_groups",
            "CONVERT(bigint, c.value_in_use)": "CONVERT(bigint, 6656)"}
    def run(parameters="@what_to_check = 'memory'", procedure="dbo.sp_pd_memory"):
        out = T.run_proc(parameters, procedure)
        check("%s runs without an error" % parameters[:40], not out.errors, out.errors[:3])
        check("%s gives no NULL warning" % parameters[:40], not null_warnings(out), null_warnings(out))
        return out

    def column(out, wanted):
        """One column of the first result set that has it, as a list."""
        sets = out.with_columns(wanted)
        return [r[wanted] for r in sets[0]] if sets else []

    try:
        name = T.install("sp_pd_memory", copy)
        out = run()
        caches = "".join(column(out, "cache_memory"))
        check("a cache with pages but none in use is listed",
              "UserStore" in caches and "Bound Trees" in caches and "Empty Cache" not in caches,
              caches)
        check("a cache that rounds to 0.00 GB is left out", "Tiny Cache" not in caches, caches)
        check("caches are ordered by their unrounded size",
              -1 < caches.find("Small B") < caches.find("Small A"), caches)
        rows = [(r["pool_id"], r["resource_semaphore_id"]) for s in
                out.with_columns("resource_semaphore_id") for r in s]
        check("semaphore 1 is shown only with a grantee, waiter or timeout",
              rows == [(1, 0), (2, 0), (2, 1), (3, 1), (4, 1)], rows)
        size = column(out, "total_database_size_gb")
        check("a database snapshot is not counted", size[:1] == ["1.00"], size[:1])
        pool = [r["memory_consumed_gb"] for s in out.with_columns("memory_source") for r in s
                if r["memory_source"] == "Buffer Pool Memory"]
        check("buffer pool is pages only", pool == [2.0], pool)
        cap = "".join(column(out, "max_memory_grant_cap")[:1])
        check("a grant cap keeps its fraction, a whole one stays whole",
              ">25<" in cap and ">0.5<" in cap, cap)

        history = "".join(column(out, "memory_health_history"))
        check("an empty history", "No memory health history available" in history, history)
        T.sql("INSERT dbo.mem_health VALUES (GETDATE(), 1, 1, 1, N'[]');")
        history = "".join(column(run(), "memory_health_history"))
        check("a healthy history",
              "No medium or high severity memory health history" in history, history)

        log = "@log_to_table = 1, @log_database_name = N'%s', @log_table_name_prefix = N'MemLog'" % DATABASE
        logged = ("SELECT type_name = TYPE_NAME(c.system_type_id), c.scale, "
                  "gb = (SELECT TOP (1) m.max_server_memory_gb FROM dbo.MemLog_Memory AS m "
                  "ORDER BY m.id DESC) FROM sys.columns AS c WHERE c.object_id = "
                  "OBJECT_ID(N'dbo.MemLog_Memory') AND c.name = N'max_server_memory_gb';")
        T.sql("DROP TABLE IF EXISTS dbo.MemLog_Memory;")
        # Logging reads more of these views than the copy's tables hold.
        log_copy = T.install("sp_pd_memory_log",
                             {"CONVERT(bigint, c.value_in_use)": "CONVERT(bigint, 6656)"})
        run(log, log_copy)
        row = T.rows(logged)[0]
        check("a new log table keeps the decimals",
              (row["type_name"], row["scale"], row["gb"]) == ("decimal", 2, 6.5), row)
        T.sql("ALTER TABLE dbo.MemLog_Memory ALTER COLUMN max_server_memory_gb bigint NULL;")
        run(log, log_copy)
        row = T.rows(logged)[0]
        check("a bigint column is changed to decimal",
              (row["type_name"], row["scale"], row["gb"]) == ("decimal", 2, 6.5), row)

        # The real view: a grant for the statement that reads it would be counted.
        plans = T.install("sp_pd_memory_plan", {"SET STATISTICS XML OFF;": "SET STATISTICS XML ON;"})
        out = run(procedure=plans)
        showplan = "{http://schemas.microsoft.com/sqlserver/2004/07/showplan}"
        grants = [[g.get("GrantedMemory", "0") for g in statement.iter(showplan + "MemoryGrantInfo")]
                  for s in out.sets for r in s for v in r.values()
                  if isinstance(v, str) and v.startswith("<ShowPlanXML")
                  for statement in ElementTree.fromstring(v).iter(showplan + "StmtSimple")
                  if "dm_exec_query_resource_semaphores" in statement.get("StatementText", "")]
        check("the semaphores are read with no memory grant",
              len(grants) == 1 and set(grants[0]) <= {"0"}, grants)

        # A log table from before the column was decimal, where it cannot be changed.
        note = "max_server_memory_gb is still bigint"
        bigint = ("DELETE dbo.MemLog_Memory; "
                  "ALTER TABLE dbo.MemLog_Memory ALTER COLUMN max_server_memory_gb bigint NULL;")

        def kept(case, out):
            row = T.rows(logged)[0]
            notes = [m for m in out.messages if note in m["text"]]
            check("%s: logs into the bigint column and says so once" % case,
                  not out.errors and (row["type_name"], row["gb"]) == ("bigint", 6)
                  and len(notes) == 1 and notes[0]["severity"] <= 10,
                  (out.errors[:3], row, notes))

        T.sql(bigint + " CREATE INDEX i_max ON dbo.MemLog_Memory (max_server_memory_gb);")
        kept("an index on the column", T.run_proc(log, log_copy))
        T.sql("DROP INDEX i_max ON dbo.MemLog_Memory; " + bigint)
        kept("in a transaction",
             T.sql("BEGIN TRANSACTION;\nEXECUTE %s %s;\nCOMMIT;" % (log_copy, log), check=False))

        writer = DATABASE + "_writer"
        drop_writer = "IF SUSER_ID(N'%s') IS NOT NULL DROP LOGIN %s;" % (writer, writer)
        T.sql(bigint)
        T.sql(drop_writer, "master")
        try:
            T.sql("CREATE LOGIN %s WITH PASSWORD = N'Pd!%s', CHECK_POLICY = OFF;\n"
                  "GRANT VIEW SERVER STATE TO %s;" % (writer, os.urandom(12).hex(), writer), "master")
            T.sql("CREATE USER %s FOR LOGIN %s;\nGRANT EXECUTE ON %s TO %s;\n"
                  "GRANT INSERT, SELECT ON SCHEMA::dbo TO %s;" % (writer, writer, log_copy, writer, writer))
            kept("a login that can only insert", T.sql(
                "EXECUTE AS LOGIN = N'%s';\n"
                "BEGIN TRY EXECUTE %s %s, @log_retention_days = 0; END TRY\n"
                "BEGIN CATCH REVERT; THROW; END CATCH;\nREVERT;"
                % (writer, log_copy, log), check=False))
        finally:
            T.sql("DROP USER IF EXISTS %s;" % writer)
            T.sql(drop_writer, "master")

        # Names as long as they can be: a create string over 4,000 characters is cut.
        long_database = (DATABASE + "_" + "d" * 123)[:123]
        drop_long = ("IF DB_ID(N'%s') IS NOT NULL BEGIN ALTER DATABASE %s SET SINGLE_USER WITH "
                     "ROLLBACK IMMEDIATE; DROP DATABASE %s; END;" % ((long_database,) * 3))
        T.sql(drop_long, "master")
        try:
            T.sql("CREATE DATABASE %s;" % long_database, "master")
            prefix = "p" * 112
            long_log = ("@log_to_table = 1, @what_to_check = 'memory', @log_database_name = N'%s', "
                        "@log_table_name_prefix = N'%s'" % (long_database, prefix))
            run(long_log, log_copy)
            T.sql("ALTER TABLE dbo.%s_Memory ALTER COLUMN max_server_memory_gb bigint NULL;" % prefix,
                  long_database)
            run(long_log, log_copy)
            row = T.rows("SELECT type_name = TYPE_NAME(system_type_id) FROM sys.columns WHERE "
                         "object_id = OBJECT_ID(N'dbo.%s_Memory') AND name = N'max_server_memory_gb';"
                         % prefix, long_database)
            check("long names, another database: made, then changed",
                  row and row[0]["type_name"] == "decimal", row)
        finally:
            T.sql(drop_long, "master")

        T.sql("ALTER TABLE dbo.mem_groups DROP COLUMN request_max_memory_grant_percent_numeric;")
        cap = "".join(column(run(), "max_memory_grant_cap")[:1])
        check("without the _numeric column the integer one is read",
              ">25<" in cap and ">0<" in cap, cap)

        copy["sys.dm_os_memory_health_history"] = "dbo.mem_no_view"
        T.install("sp_pd_memory", copy)
        history = "".join(column(run(), "memory_health_history"))
        check("no history view", "No memory health history available" in history, history)
    finally:
        T.sql(drop_snapshot, "master")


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
                  re.match(r"00 00:00:00\.000$", elapsed.get(30002, "")), elapsed.get(30002))
            check(name + ": elapsed time, short and older than 576 hours",
                  re.match(r"00 00:00:\d\d\.\d{3}$", elapsed.get(30001, ""))
                  and re.match(r"29 04:0\d:\d\d\.000$", elapsed.get(30003, "")),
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

    # Requests that have no text: the CPU list leaves them out, the memory list shows them.
    T.sql("UPDATE dbo.pd_requests SET sql_handle = NULL, plan_handle = NULL;\n"
          "UPDATE dbo.pd_grants SET sql_handle = NULL, plan_handle = NULL;")
    for what, want in (("cpu", []), ("memory", [""] * 5)):
        out = T.run_proc("@what_to_check = '%s'" % what, procedure=copy)
        texts = [r["query_text"] for s in out.sets if "query_text" in s.columns for r in s]
        check(what + ": requests with no text give no NULL warning",
              not out.errors and texts == want and not null_warnings(out),
              (out.errors[:3], texts, null_warnings(out)))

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

    def listed(case, comment):
        """Each list's text and time for a whole batch that has this in a comment."""
        sql = ("DECLARE @q nvarchar(max) = N'/*' + %s + N'*/ WAITFOR DELAY ''00:02:00'';'; "
               "EXECUTE sys.sp_executesql @q;" % comment)
        found = {}
        with T.background(case, sql, spid) as app:
            T.sql("DELETE dbo.pd_requests; DELETE dbo.pd_grants;\n"
                  "SELECT r.* INTO #r FROM sys.dm_exec_requests AS r WHERE r.session_id = %d;\n"
                  "UPDATE #r SET session_id = 30001, statement_start_offset = 0, "
                  "statement_end_offset = -1;\n"
                  "INSERT dbo.pd_requests SELECT * FROM #r;\n"
                  "INSERT dbo.pd_grants (session_id, request_id, sql_handle, plan_handle, requested_memory_kb) "
                  "SELECT r.session_id, r.request_id, r.sql_handle, r.plan_handle, 1024 FROM #r AS r;"
                  % T.rows(spid.replace("{app}", app))[0]["session_id"])
            for what in ("cpu", "memory"):
                started = time.monotonic()
                out = T.run_proc("@what_to_check = '%s', @skip_plan_xml = 1" % what, procedure=copy)
                seconds = time.monotonic() - started
                texts = [text_of(r) for s in out.sets if "query_text" in s.columns for r in s]
                found[what] = (texts, seconds, out.errors[:1])
        return found

    tail = "*/ WAITFOR DELAY '00:02:00';"
    long = "/*" + "a" * 16000
    for what, (texts, seconds, errors) in listed(
            "half", "REPLICATE(CONVERT(nvarchar(max), N'a'), 16000) + NCHAR(55357)").items():
        check(what + ": half of a pair in a long statement is listed within 20 seconds",
              not errors and texts == [long + "?" + tail] and seconds < 20,
              (errors, round(seconds, 1), [t[-40:] for t in texts]))
    for what, (texts, seconds, errors) in listed("fffe", "NCHAR(65534) + N'b' + NCHAR(65535)").items():
        check(what + ": U+FFFE and U+FFFF show as ?",
              not errors and texts == ["/*?b?" + tail], (errors, texts))
    for what, (texts, seconds, errors) in listed("end", "N'?> ?>>'").items():
        check(what + ": ?> in a query text becomes ? >",
              not errors and texts == ["/*? > ? >>" + tail], (errors, texts))
    T.sql(drop_rcsi, "master")


def group_locked_text(server, password, R):
    """Running statements whose text cannot be read: an open ALTER PROCEDURE, an encrypted module.

    A copy of the procedure reads the memory grants from a table, with one row
    for each of the sessions here.
    """
    T, check = begin(server, password, R, "locked_text")
    T.sql("IF (SELECT d.snapshot_isolation_state FROM sys.databases AS d WHERE d.database_id = DB_ID()) = 0\n"
          "    ALTER DATABASE CURRENT SET ALLOW_SNAPSHOT_ISOLATION ON;")
    T.sql("DROP TABLE IF EXISTS dbo.pd_locked_grants, dbo.pd_locked_x, dbo.pd_l_CPUQueries, dbo.pd_l_MemoryQueries;\n"
          "CREATE TABLE dbo.pd_locked_x (x integer NOT NULL);\n"
          "SELECT TOP (0) g.* INTO dbo.pd_locked_grants FROM sys.dm_exec_query_memory_grants AS g;")
    T.sql("CREATE OR ALTER PROCEDURE dbo.pd_locked AS SET TRANSACTION ISOLATION LEVEL SNAPSHOT; "
          "BEGIN TRANSACTION; SELECT x FROM dbo.pd_locked_x; WAITFOR DELAY '00:02:30'; COMMIT;\nGO\n"
          "CREATE OR ALTER PROCEDURE dbo.pd_encrypted WITH ENCRYPTION AS WAITFOR DELAY '00:02:30';")
    copy = T.install("pd_locked_copy", {"sys.dm_exec_query_memory_grants": "dbo.pd_locked_grants"})
    spid = ("SELECT r.session_id FROM sys.dm_exec_requests AS r JOIN sys.dm_exec_sessions AS s "
            "ON s.session_id = r.session_id WHERE s.program_name = N'{app}' "
            "AND r.wait_type = N'WAITFOR'")
    holds = ("SELECT s.session_id FROM sys.dm_exec_sessions AS s WHERE s.program_name = N'{app}' "
             "AND s.status = N'sleeping' AND s.open_transaction_count > 0")
    marks = {"cpu": "statement_start_offset", "memory": "requested_memory_gb"}

    with T.background("locked", "EXECUTE dbo.pd_locked;", spid) as one, \
         T.background("encrypted", "EXECUTE dbo.pd_encrypted;", spid) as two, \
         T.background("plain", "WAITFOR DELAY '00:02:30';", spid) as three:
        ids = [T.rows(spid.replace("{app}", a))[0]["session_id"] for a in (one, two, three)]
        T.sql("INSERT dbo.pd_locked_grants (session_id, request_id, sql_handle, plan_handle, requested_memory_kb) "
              "SELECT r.session_id, r.request_id, r.sql_handle, r.plan_handle, 1024 "
              "FROM sys.dm_exec_requests AS r WHERE r.session_id IN (%d, %d, %d);" % tuple(ids))

        def listed(out, what):
            """Session: has a text, from the last list (a list that timed out can come first)."""
            lists = out.with_columns("query_text", marks[what])
            return {r["session_id"]: "WAITFOR" in (r["query_text"] or "")
                    for r in (lists[-1] if lists else []) if r["session_id"] in ids}

        for what in marks:
            out = T.run_proc("@what_to_check = '%s'" % what, procedure=copy)
            got = listed(out, what)
            check(what + ": a request of an encrypted module is listed with no text",
                  not out.errors and got == {ids[0]: True, ids[1]: False, ids[2]: True},
                  (out.errors[:3], got))
        system = T.rows("SELECT n = COUNT(*) FROM sys.dm_exec_requests AS r JOIN sys.dm_exec_sessions AS s "
                        "ON s.session_id = r.session_id WHERE s.is_user_process = 0 "
                        "AND COALESCE(r.sql_handle, r.plan_handle) IS NOT NULL;")[0]["n"]
        check("cpu: system requests have no handle, so they stay out", system == 0, system)

        plans = re.compile(r"dm_exec_(text_query_plan|query_statistics_xml|query_plan)")
        for what in marks:
            for skip in (0, 1):
                out = T.run_proc("@what_to_check = '%s', @skip_plan_xml = %d, @debug = 1" % (what, skip),
                                 procedure=copy)
                found = plans.findall("".join(m["text"] for m in out.messages))
                got = listed(out, what)
                check("%s: @skip_plan_xml = %d %s plan functions" % (what, skip, "has no" if skip else "has"),
                      not out.errors and bool(found) != bool(skip) and set(got) == set(ids),
                      (out.errors[:3], found, got))

        with T.background("alter", "BEGIN TRANSACTION; EXECUTE (N'ALTER PROCEDURE dbo.pd_locked AS RETURN;');",
                          holds):
            for what in ("cpu", "memory", "all"):
                started = time.monotonic()
                out = T.sql("SET LOCK_TIMEOUT 60000; SET XACT_ABORT ON;\nBEGIN TRANSACTION;\n"
                            "EXECUTE %s @what_to_check = '%s';\n"
                            "SELECT lock_timeout = @@LOCK_TIMEOUT, xact_abort = @@OPTIONS & 16384, "
                            "state = XACT_STATE();\nIF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;" % (copy, what),
                            check=False)
                seconds = time.monotonic() - started
                after = out.with_columns("lock_timeout")
                check(what + ": the caller keeps LOCK_TIMEOUT, XACT_ABORT and a usable transaction",
                      not out.errors and after
                      and after[0][0] == {"lock_timeout": 60000, "xact_abort": 16384, "state": 1},
                      (out.errors[:3], after))
                for name in marks if what == "all" else (what,):
                    got = listed(out, name)
                    check("%s: @what_to_check = '%s' only lacks the text that waits on a lock" % (name, what),
                          got == {ids[0]: False, ids[1]: False, ids[2]: True} and seconds < 30,
                          (got, round(seconds, 1), out.messages[:3]))
            started = time.monotonic()
            out = T.sql("SET LOCK_TIMEOUT 60000;\nEXECUTE %s @log_to_table = 1, @log_database_name = N'%s', "
                        "@log_table_name_prefix = N'pd_l';" % (copy, DATABASE), check=False)
            seconds = time.monotonic() - started
            for table in ("CPUQueries", "MemoryQueries"):
                got = {r["session_id"]: "WAITFOR" in (r["q"] or "") for r in T.rows(
                    "SELECT q.session_id, q = CONVERT(nvarchar(max), q.sql_text) FROM dbo.pd_l_%s AS q "
                    "WHERE q.session_id IN (%d, %d, %d);" % ((table,) + tuple(ids)))}
                check(table + ": logged within 30 seconds, only without the text that waits on a lock",
                      not out.errors and got == {ids[0]: False, ids[1]: False, ids[2]: True} and seconds < 30,
                      (out.errors[:3], got, round(seconds, 1)))


def group_cpu_events(server, password, R):
    """Which CPU samples are logged, with made-up ring buffer records and log rows."""
    T, check = begin(server, password, R, "cpu_events")
    T.sql("DROP TABLE IF EXISTS dbo.pd_ring, dbo.pd_e_CPUEvents;\n"
          "CREATE TABLE dbo.pd_ring (ring_buffer_type nvarchar(60) NOT NULL, "
          "timestamp bigint NOT NULL, record nvarchar(max) NULL);\n"
          "INSERT dbo.pd_ring (ring_buffer_type, timestamp, record)\n"
          "SELECT N'RING_BUFFER_SCHEDULER_MONITOR', i.ms_ticks - v.minutes * 60000, "
          "N'<Record><SchedulerMonitorEvent><SystemHealth><ProcessUtilization>10</ProcessUtilization>"
          "<SystemIdle>80</SystemIdle></SystemHealth></SchedulerMonitorEvent></Record>'\n"
          "FROM sys.dm_os_sys_info AS i CROSS JOIN (VALUES (2), (3), (4)) AS v (minutes);")
    copy = T.install("pd_events_copy", {"sys.dm_os_ring_buffers": "dbo.pd_ring"})

    def log():
        return T.run_proc("@log_to_table = 1, @log_database_name = N'%s', "
                          "@log_table_name_prefix = N'pd_e'" % DATABASE, procedure=copy)

    def count():
        return T.rows("SELECT n = COUNT(*) FROM dbo.pd_e_CPUEvents AS e WHERE e.total_cpu_utilization = 20;")[0]["n"]

    def case(name, change, want):
        """The first log of the 3 samples, a change of the log rows, and a second log."""
        T.sql("IF OBJECT_ID(N'dbo.pd_e_CPUEvents') IS NOT NULL TRUNCATE TABLE dbo.pd_e_CPUEvents;")
        first = log()
        n = count()
        if change:
            T.sql(change)
        second = log()
        check(name, not first.errors and not second.errors and (n, count()) == (3, want),
              (first.errors[:2], second.errors[:2], n, count(), want))

    case("a sample is logged once", "", 3)
    row = T.rows("SELECT TOP (1) minutes = DATEDIFF(SECOND, e.sample_time_utc, e.sample_time) / 60, "
                 "want = DATEPART(TZOFFSET, SYSDATETIMEOFFSET()), "
                 "age = DATEDIFF(SECOND, e.sample_time, SYSDATETIME()) "
                 "FROM dbo.pd_e_CPUEvents AS e ORDER BY e.sample_time DESC;")[0]
    check("sample_time is local time", row["minutes"] == row["want"] and 100 < row["age"] < 300, row)
    # The clock went back an hour: the rows that are there have a later local time.
    case("samples after the clock went back are logged",
         "UPDATE dbo.pd_e_CPUEvents SET sample_time = DATEADD(MINUTE, 30, SYSDATETIME()), "
         "sample_time_utc = DATEADD(MINUTE, -30, SYSUTCDATETIME());", 6)
    # The clock went forward an hour: the same samples have an earlier local time.
    case("samples are not logged again after the clock went forward",
         "UPDATE dbo.pd_e_CPUEvents SET sample_time = DATEADD(HOUR, -1, sample_time);", 3)

    # A log table from before it had sample_time_utc.
    old = "ALTER TABLE dbo.pd_e_CPUEvents DROP COLUMN sample_time_utc;"
    case("a table without sample_time_utc: its samples are not logged again", old, 3)
    has = lambda: T.rows("SELECT n = COL_LENGTH(N'dbo.pd_e_CPUEvents', N'sample_time_utc');")[0]["n"]
    check("the column is added", has() is not None, has())
    T.sql("TRUNCATE TABLE dbo.pd_e_CPUEvents;\nGO\n" + old)
    out = T.sql("BEGIN TRANSACTION;\nEXECUTE %s @log_to_table = 1, @log_database_name = N'%s', "
                "@log_table_name_prefix = N'pd_e';\nSELECT n = COUNT(*), state = XACT_STATE() "
                "FROM dbo.pd_e_CPUEvents;\nROLLBACK TRANSACTION;" % (copy, DATABASE), check=False)
    check("a table without the column still gets its rows",
          not out.errors and out.sets and out.sets[-1][0] == {"n": 3, "state": 1}, (out.errors[:3], out.sets))


GROUPS = [
    group_basic,
    group_dac,
    group_grants,
    group_sample,
    group_waits_disk_perfmon,
    group_blocking,
    group_blocking_chains,
    group_logging,
    group_memory,
    group_queries,
    group_locked_text,
    group_cpu_events,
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
