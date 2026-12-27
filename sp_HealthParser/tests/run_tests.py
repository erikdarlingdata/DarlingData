"""
sp_HealthParser assertion test harness
======================================
sp_HealthParser turns the XML events of the system_health session into result
sets. A wrong path, unit or filter gives an answer that looks right, so these
tests compare values, not only "it finished".

system_health holds other events on every server, and the rare ones (out of
memory, deadlocked schedulers) are almost never there. So the tests run a COPY
of the procedure, made from the source file next to this folder:

  * it is created in a scratch database and reads its events from the table
    dbo.hp_events instead of the .xel files, and the names of the files from
    the table dbo.hp_files, which is empty
  * it writes each of its dynamic result sets, and the two plan results, to
    dbo.hp_results as JSON, so a test can look at a column by name

Everything else in the copy is the text of the source file. The procedure in
master is not used, except where a test says so.

Each file named test_<area>.py in this folder holds the tests of one area. Its
functions that end in _tests are found and run in their order in the file, each
as function(T, R): T is the Tester below, R collects the checks.

Usage:
    python run_tests.py [--server SQL2022] [--password ...] [--only text]

--only runs the test functions with that text in their name.
Exits 1 if any assertion fails.
"""

import argparse
import datetime
import glob
import importlib.util
import json
import os
import re
import shlex
import subprocess
import sys
import tempfile
import time
import traceback
from xml.sax.saxutils import escape

HERE = os.path.dirname(os.path.abspath(__file__))
SOURCE = os.path.join(os.path.dirname(HERE), "sp_HealthParser.sql")
# Two runs on one server at the same time need two names.
DATABASE = os.environ.get("HP_TEST_DATABASE", "healthparser_test")

FILE_READ = re.compile(r"sys\.fn_xe_file_target_read_file\s*\([^)]*\)")
RESULT_RUN = re.compile(
    r"EXECUTE sys\.sp_executesql\s*\n\s*@dsql"
    r"(?:;|,\s*N'@server_time_zone sysname',\s*@server_time_zone;)")
# The two plan results are static SELECTs, not dynamic SQL.
PLAN_RUN = re.compile(
    r"SELECT\s+aap\.\*\s+(FROM #all_available_plans AS aap\s+WHERE [^\n]+\s+ORDER BY\s+"
    r"aap\.avg_worker_time_ms DESC)\s+OPTION\(RECOMPILE\);")


def find_sql_errors(text):
    """Return the SQL errors of severity 11 or higher in text."""
    return re.findall(r"Msg \d+, Level (?:1[1-9]|2\d)[^\n]*(?:\n[^\n]*)?", text or "")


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


# ---- made-up events, in the shape that system_health writes ----

COMPONENTS = {"SYSTEM": 0, "RESOURCE": 1, "QUERY_PROCESSING": 2, "IO_SUBSYSTEM": 3}
STATES = {"CLEAN": 1, "WARNING": 2, "ERROR": 3}


def diagnostics_event(utc, component, state, body):
    """One sp_server_diagnostics event. utc is '2026-11-10T01:00:00'."""
    return ("sp_server_diagnostics_component_result", utc,
            '<event name="sp_server_diagnostics_component_result" package="sqlserver" '
            'timestamp="%s.000Z"><data name="component"><value>%d</value>'
            '<text><![CDATA[%s]]></text></data><data name="state"><value>%d</value>'
            '<text><![CDATA[%s]]></text></data><data name="data"><value>%s</value></data>'
            '</event>' % (utc, COMPONENTS[component], component, STATES[state], state, body))


def plain_event(name, utc, data, actions=None, package="sqlos"):
    """Any other event. A value is text, or (value, text) for a mapped value."""
    def one(tag, key, value):
        if isinstance(value, tuple):
            return ('<%s name="%s"><value>%s</value><text><![CDATA[%s]]></text></%s>'
                    % (tag, key, value[0], value[1], tag))
        return '<%s name="%s"><value>%s</value></%s>' % (tag, key, escape(str(value)), tag)
    return (name, utc,
            '<event name="%s" package="%s" timestamp="%s.000Z">%s%s</event>'
            % (name, package, utc,
               "".join(one("data", k, v) for k, v in data.items()),
               "".join(one("action", k, v) for k, v in (actions or {}).items())))


class Tester:
    """Runs SQL and the copy of the procedure on one server."""

    def __init__(self, server, password):
        self.server, self.password = server, password

    def sql(self, sql, database=DATABASE, timeout=170):
        """Run a script (GO works) and return its output and messages as one text."""
        fd, path = tempfile.mkstemp(suffix=".sql", prefix="hp_")
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(":setvar SQLCMDMAXVARTYPEWIDTH 0\nSET NOCOUNT ON;\n"
                    "SET QUOTED_IDENTIFIER ON;\nGO\n" + sql + "\nGO\n")
        try:
            r = subprocess.run(
                [os.environ.get("SQLCMD_BIN", "sqlcmd")]
                + shlex.split(os.environ.get("SQLCMD_CONN_ARGS", ""))
                + ["-S", self.server, "-U", "sa", "-P", self.password,
                   "-d", database, "-i", path],
                capture_output=True, timeout=timeout)
        finally:
            os.remove(path)
        return (r.stdout + b"\n" + r.stderr).decode("utf-8", errors="replace")

    def rows(self, select, database=DATABASE):
        """Run one SELECT and return its rows as a list of dictionaries."""
        out = self.sql("SELECT j = (%s FOR JSON PATH, INCLUDE_NULL_VALUES);" % select, database)
        for line in out.splitlines():
            if line.strip().startswith("[{"):
                return json.loads(line.strip(), strict=False)
        errors = find_sql_errors(out)
        if errors:
            raise RuntimeError(errors[0])
        return []

    def create(self):
        """Build the scratch database and the copy. Raises when the copy is not what it should be."""
        self.drop()
        errors = find_sql_errors(self.sql(
            "CREATE DATABASE %s;\nGO\nALTER DATABASE %s SET RECOVERY SIMPLE;" % (DATABASE, DATABASE),
            "master"))
        errors += find_sql_errors(self.sql(
            "CREATE TABLE dbo.hp_events (object_name sysname NOT NULL, event_data nvarchar(max) "
            "NOT NULL, timestamp_utc datetime2(7) NOT NULL, file_name nvarchar(260) NULL);\n"
            "CREATE TABLE dbo.hp_files (file_or_directory_name nvarchar(260) NOT NULL);\n"
            "CREATE TABLE dbo.hp_results (id integer IDENTITY PRIMARY KEY, j nvarchar(max) NULL);"))
        text = open(SOURCE, encoding="utf-8-sig").read()
        text, reads = FILE_READ.subn("dbo.hp_events", text)
        text = text.replace("sys.dm_os_enumerate_filesystem(@folder, @file_name)", "dbo.hp_files")
        text, results = RESULT_RUN.subn(
            "SET @dsql = N'INSERT dbo.hp_results (j) SELECT (' + REPLACE(@dsql, "
            "N'OPTION(RECOMPILE);', N'FOR JSON PATH, INCLUDE_NULL_VALUES)'); "
            "EXECUTE sys.sp_executesql @dsql, N'@server_time_zone sysname', "
            "@server_time_zone;", text)
        text, plans = PLAN_RUN.subn(
            r"INSERT dbo.hp_results (j) SELECT (SELECT aap.* \1 "
            r"FOR JSON PATH, INCLUDE_NULL_VALUES);", text)
        if plans != 2:
            raise RuntimeError("the copy saves %d plan results; 2 are expected" % plans)
        if reads < 1 or results < 12:
            raise RuntimeError("the copy reads %d times from the table and saves %d results; "
                               "at least 1 and 12 are expected" % (reads, results))
        errors += find_sql_errors(self.sql(text))
        if errors:
            raise RuntimeError("setup: %s" % errors[:3])

    def drop(self):
        self.sql("IF DB_ID(N'%s') IS NOT NULL BEGIN ALTER DATABASE %s SET SINGLE_USER WITH "
                 "ROLLBACK IMMEDIATE; DROP DATABASE %s; END;" % ((DATABASE,) * 3), "master")

    def events(self, events):
        """Replace the events that the copy reads."""
        out = self.sql("TRUNCATE TABLE dbo.hp_events;\n" + "\n".join(
            "INSERT dbo.hp_events (object_name, event_data, timestamp_utc) "
            "VALUES (N'%s', N'%s', '%s');" % (name, data.replace("'", "''"), utc)
            for name, utc, data in events))
        errors = find_sql_errors(out)
        if errors:
            raise RuntimeError("loading events: %s" % errors[0])

    def run(self, parameters="", before=""):
        """Run the copy. Returns ({finding: rows}, all output and messages)."""
        out = self.sql("TRUNCATE TABLE dbo.hp_results;\n%s\nEXECUTE dbo.sp_HealthParser %s;"
                       % (before, parameters))
        found = {}
        for line in self.sql("SELECT r.j FROM dbo.hp_results AS r WHERE r.j IS NOT NULL "
                             "ORDER BY r.id;").splitlines():
            if line.strip().startswith("[{"):
                rows = json.loads(line.strip(), strict=False)
                found.setdefault(rows[0].get("finding", "?"), []).extend(rows)
        return found, out

    def local(self, utc):
        """The server local time of a UTC time, as the results show it (to the second)."""
        out = self.sql(
            "DECLARE @z sysname; "
            "BEGIN TRY EXECUTE master.dbo.xp_regread N'HKEY_LOCAL_MACHINE', "
            "N'SYSTEM\\CurrentControlSet\\Control\\TimeZoneInformation', N'TimeZoneKeyName', "
            "@z OUTPUT; END TRY BEGIN CATCH END CATCH; "
            "IF NOT EXISTS (SELECT 1/0 FROM sys.time_zone_info AS t WHERE t.name = @z) "
            "SELECT 'LOCAL|' + CONVERT(varchar(19), DATEADD(MINUTE, DATEDIFF(MINUTE, "
            "GETUTCDATE(), SYSDATETIME()), CONVERT(datetime2(0), '%s')), 126); "
            "ELSE SELECT 'LOCAL|' + CONVERT(varchar(19), CONVERT(datetime2(0), "
            "CONVERT(datetime2(0), '%s') AT TIME ZONE 'UTC' AT TIME ZONE @z), 126);" % (utc, utc))
        return re.search(r"LOCAL\|(\S{19})", out).group(1)


def test_functions():
    found = []
    for path in sorted(glob.glob(os.path.join(HERE, "test_*.py"))):
        spec = importlib.util.spec_from_file_location(os.path.basename(path)[:-3], path)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        found += [(n, f) for n, f in vars(module).items() if n.endswith("_tests") and callable(f)]
    return found


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--server", default="SQL2022")
    ap.add_argument("--password", default="L!nt0044")
    ap.add_argument("--only", default="")
    args = ap.parse_args()
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    sys.modules["run_tests"] = sys.modules["__main__"]
    sys.path.insert(0, HERE)

    print("Running sp_HealthParser assertion tests against %s..." % args.server)
    T, R = Tester(args.server, args.password), Results()
    chosen = [(n, f) for n, f in test_functions() if args.only in n]
    if not chosen:
        sys.exit("No test function has '%s' in its name." % args.only)
    try:
        T.create()
        for name, function in chosen:
            start = time.monotonic()
            try:
                function(T, R)
            except Exception:
                R.check(name, "the test function finished", False, traceback.format_exc()[-1500:])
            print("[timing] %5.1fs %s" % (time.monotonic() - start, name), flush=True)
    finally:
        T.drop()

    for r in R.items:
        print("  [%s] %s: %s%s" % ("PASS" if r["passed"] else "FAIL", r["group"], r["name"],
                                   "" if r["passed"] else "  (%s)" % r["detail"][:600]))
    print("\nResults: %d passed, %d failed, %d total" % (R.passed, R.failed, len(R.items)))
    sys.exit(1 if R.failed or not R.items else 0)


if __name__ == "__main__":
    main()
