"""Dates, messages, ROWCOUNT, permission and collation (#1109).

The cases of a stopped, moved or dropped system_health session change the
server's own session, so they are not tested here.
"""

import datetime

from run_tests import DATABASE, diagnostics_event, find_sql_errors

IO = ('<ioSubsystem ioLatchTimeouts="0" intervalLongIos="12" totalLongIos="40">'
      '<longestPendingRequests>'
      '<pendingRequest duration="20000" filePath="D:\\%s.mdf" offset="1" handle="0x1"/>'
      '</longestPendingRequests></ioSubsystem>')

DISK = "@what_to_check = 'disk', @start_date = '2026-11-09', @end_date = '2026-11-12'"


def two_disk_events(T):
    T.events([diagnostics_event("2026-11-10T01:00:00", "IO_SUBSYSTEM", "WARNING", IO % "a"),
              diagnostics_event("2026-11-10T01:05:00", "IO_SUBSYSTEM", "WARNING", IO % "b")])


def date_default_tests(T, R):
    G = "Dates"
    two_disk_events(T)
    found, out = T.run("@what_to_check = 'disk', @end_date = '2026-11-12'")
    R.check(G, "@end_date alone starts seven days before it",
            len(found.get("potential io issues", [])) == 2 and not find_sql_errors(out),
            (found, out[-600:]))
    found, out = T.run("@what_to_check = 'disk', @end_date = '2026-11-20'")
    R.check(G, "events older than those seven days are left out",
            not found.get("potential io issues"), found)
    found, out = T.run("@what_to_check = 'disk', @start_date = '2026-11-12 10:00', "
                       "@end_date = '2026-11-09 11:00'")
    R.check(G, "a start after the end is an error that shows both",
            "Level 16" in out and "2026-11-12 10:00:00" in out and "2026-11-09 11:00:00" in out
            and not found, out[-600:])
    found, out = T.run("@what_to_check = 'disk', @start_date = '2026-11-12', "
                       "@end_date = '2026-11-12'")
    R.check(G, "a start equal to the end is not an error", not find_sql_errors(out), out[-600:])


def future_end_tests(T, R):
    G = "Dates"
    now = datetime.datetime.now(datetime.timezone.utc)
    recent, old = [(now - datetime.timedelta(days=d)).strftime("%Y-%m-%dT%H:%M:%S") for d in (2, 20)]
    T.events([diagnostics_event(recent, "IO_SUBSYSTEM", "WARNING", IO % "a"),
              diagnostics_event(old, "IO_SUBSYSTEM", "WARNING", IO % "b")])
    later = (now + datetime.timedelta(days=30)).strftime("%Y-%m-%d")
    for end in (later, "9999-12-31"):
        found, out = T.run("@what_to_check = 'disk', @end_date = '%s'" % end)
        R.check(G, "@end_date %s alone shows the last seven days" % end,
                len(found.get("potential io issues", [])) == 1 and not find_sql_errors(out),
                (found, out[-600:]))
    for end in ("0001-01-01", "0001-01-08"):
        found, out = T.run("@what_to_check = 'disk', @end_date = '%s'" % end)
        R.check(G, "@end_date %s alone is a clear error, not an overflow" % end,
                "@end_date is too early" in out and "overflow" not in out.lower() and not found,
                out[-600:])


def message_date_tests(T, R):
    G = "Messages"
    T.events([diagnostics_event("2026-01-01T00:00:00", "SYSTEM", "CLEAN", "<system/>")])
    # one window late in a local day and one early, so that the UTC date differs on either side of UTC
    for start, end in (("23:00", "23:30"), ("00:10", "00:40")):
        window = "@start_date = '2026-11-10 %s', @end_date = '2026-11-10 %s'" % (start, end)
        for area, text in (("disk", "no io issues found"), ("locking", "no blocking found"),
                           ("locking", "no deadlocks found")):
            found, out = T.run("@what_to_check = '%s', %s" % (area, window))
            R.check(G, "%s shows the local dates, %s" % (text, start),
                    "%s between 2026-11-10 and 2026-11-10" % text in out, out[-900:])
    found, out = T.run("@what_to_check = 'locking', @database_name = 'master', "
                       "@start_date = '2026-11-10', @end_date = '2026-11-11'")
    for text in ("no blocking found", "no deadlocks found"):
        R.check(G, "%s names the database" % text,
                "%s between 2026-11-10 and 2026-11-11 in database master" % text in out, out[-900:])


def rowcount_tests(T, R):
    G = "RowCount"
    two_disk_events(T)
    found, out = T.run(DISK, before="SET ROWCOUNT 1;")
    R.check(G, "the caller's ROWCOUNT does not cut the results",
            len(found.get("potential io issues", [])) == 2, (found, out[-600:]))


def permission_tests(T, R):
    G = "Permission"
    two_disk_events(T)
    login = DATABASE + "_noperm"
    password = "Aa1!" + datetime.datetime.now().strftime("%H%M%S%f")
    drop = "IF SUSER_ID(N'%s') IS NOT NULL DROP LOGIN %s;" % (login, login)
    major = int(T.rows("SELECT v = CONVERT(integer, PARSENAME(CONVERT(sysname, "
                       "SERVERPROPERTY('ProductVersion')), 4))")[0]["v"])
    name = "VIEW SERVER PERFORMANCE STATE" if major >= 16 else "VIEW SERVER STATE"
    try:
        T.sql(drop + "\nCREATE LOGIN %s WITH PASSWORD = N'%s', CHECK_POLICY = OFF;"
              % (login, password), "master")
        T.sql("CREATE USER %s FOR LOGIN %s;\nALTER ROLE db_owner ADD MEMBER %s;"
              % (login, login, login))
        as_login = "EXECUTE AS LOGIN = N'%s';" % login
        for what in ("disk", "all"):
            found, out = T.run("@what_to_check = '%s', @end_date = '2026-11-12'" % what,
                               before=as_login)
            R.check(G, "%s: without the permission, an error names it and nothing is returned" % what,
                    "Level 16" in out and "needs the %s permission" % name in out and not found
                    and "found between" not in out, out[-900:])
        T.sql("GRANT VIEW SERVER STATE TO %s;" % login, "master")
        found, out = T.run(DISK, before=as_login)
        R.check(G, "with the permission the results are returned",
                len(found.get("potential io issues", [])) == 2, out[-600:])
    finally:
        T.sql("IF USER_ID(N'%s') IS NOT NULL DROP USER %s;" % (login, login))
        T.sql(drop, "master")


def turkish_collation_tests(T, R):
    G = "Turkish"
    two_disk_events(T)
    collation = T.rows("SELECT c = CONVERT(sysname, DATABASEPROPERTYEX(DB_NAME(), 'Collation'))")[0]["c"]
    change = ("ALTER DATABASE %s SET SINGLE_USER WITH ROLLBACK IMMEDIATE;\n"
              "ALTER DATABASE %s COLLATE %s;\nALTER DATABASE %s SET MULTI_USER;")
    try:
        out = T.sql(change % (DATABASE, DATABASE, "Turkish_100_CI_AS", DATABASE), "master")
        R.check(G, "the database is Turkish", not find_sql_errors(out), out[-600:])
        found, out = T.run(DISK.replace("'disk'", "'DISK'"))
        R.check(G, "@what_to_check in capitals works",
                len(found.get("potential io issues", [])) == 2 and not find_sql_errors(out),
                out[-900:])
    finally:
        T.sql(change % (DATABASE, DATABASE, collation, DATABASE), "master")


def oldest_file_tests(T, R):
    """The names of the files are made up. The session keeps max_rollover_files of them."""
    G = "OldestFile"
    two_disk_events(T)
    keeps = int(T.rows(
        "SELECT v = CONVERT(integer, f.value) FROM sys.server_event_sessions AS s "
        "JOIN sys.server_event_session_fields AS f ON f.event_session_id = s.event_session_id "
        "WHERE s.name = N'system_health' AND f.name = N'max_rollover_files'")[0]["v"])
    text = "the oldest system_health file that is left starts at "
    first = datetime.datetime(2026, 11, 10, 0, 30)
    for label, count, start, expected in (
            ("files were deleted, the window starts before the oldest", keeps, "2026-11-09T00:00:00", True),
            ("files were deleted, the window starts after the oldest", keeps, "2026-11-10T00:45:00", False),
            ("a new server, no file was deleted yet", keeps - 1, "2026-11-09T00:00:00", False)):
        names = ["system_health_0_%d0000000.xel" % (
            (first + datetime.timedelta(hours=n) - datetime.datetime(1601, 1, 1)).total_seconds())
            for n in range(count)]
        T.sql("TRUNCATE TABLE dbo.hp_files; INSERT dbo.hp_files VALUES %s;"
              % ", ".join("(N'%s')" % n for n in reversed(names)))
        found, out = T.run("@what_to_check = 'disk', @start_date = '%s', @end_date = '2026-11-12'"
                           % T.local(start))
        shown = text + T.local("2026-11-10T00:30:00").replace("T", " ") in out
        R.check(G, label, not find_sql_errors(out) and (shown if expected else text not in out), out[-600:])
        R.check(G, label + ": the events that are left are shown",
                len(found.get("potential io issues", [])) == 2, found)
    T.sql("TRUNCATE TABLE dbo.hp_files;")
