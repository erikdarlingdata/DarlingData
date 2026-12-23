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


GROUPS = [
    group_basic,
    group_sample,
    group_waits_disk_perfmon,
    group_blocking,
    group_logging,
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
