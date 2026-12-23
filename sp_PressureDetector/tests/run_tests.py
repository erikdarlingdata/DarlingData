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


GROUPS = [
    group_basic,
    group_sample,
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
