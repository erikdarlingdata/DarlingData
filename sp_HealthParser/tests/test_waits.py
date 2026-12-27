"""Queries with significant waits, waits by count and waits by duration."""

import re

from run_tests import (DATABASE, FILE_READ, RESULT_RUN, SOURCE, diagnostics_event,
                       find_sql_errors, plain_event)

DAY = "@what_to_check = 'waits', @start_date = '2026-11-09', @end_date = '2026-11-12'"
ALL = "@what_to_check = 'all', @start_date = '2026-11-09', @end_date = '2026-11-12'"


def wait(utc, wait_type, duration, session=None, text=None, name="wait_info"):
    data = {"wait_type": (1, wait_type), "duration": duration}
    if name == "wait_info":
        data.update({"signal_duration": 0, "wait_resource": "0x0"})
    actions = {}
    if session is not None:
        actions["session_id"] = session
    if text is not None:
        actions["sql_text"] = text
    return plain_event(name, utc, data, actions)


def significant(found):
    return sorted((r["wait_type"], str(r["duration_ms"]).replace(",", ""))
                  for r in found.get("queries with significant waits", []))


def queries_tests(T, R):
    G = "SignificantWaits"
    T.events([
        wait("2026-11-10T01:00:00", "SOS_WORKER", 225000, session=0),
        wait("2026-11-10T01:00:01", "SOS_WORKER", 100, session=0),
        wait("2026-11-10T01:00:02", "LCK_M_X", 16000, session=0, text="SELECT 1;"),
        wait("2026-11-10T01:00:03", "LCK_M_S", 17000, session=60),
        wait("2026-11-10T01:00:04", "LCK_M_U", 18000, session=61, text="SELECT 2;"),
        wait("2026-11-10T01:00:05", "PREEMPTIVE_OS_FILEOPS", 60000, session=62,
             text="SELECT 3;", name="wait_info_external"),
        wait("2026-11-10T01:00:06", "PREEMPTIVE_OS_FILEOPS", 61000, session=0,
             text="SELECT 4;", name="wait_info_external"),
        wait("2026-11-10T01:00:07", "LCK_M_IX", 19000, session=0),
        wait("2026-11-10T01:00:08", "PAGELATCH_EX", 20000, session=63),
        wait("2026-11-10T01:00:09", "LCK_M_SCH_M", 100, session=64),
    ])
    expected = [("LCK_M_S", "17000"), ("LCK_M_U", "18000"), ("PREEMPTIVE_OS_FILEOPS", "60000"), ("SOS_WORKER", "225000")]
    for label, parameters in (("waits only", DAY), ("all areas", ALL)):
        found, out = T.run(parameters)
        R.check(G, label + ": no errors", not find_sql_errors(out), find_sql_errors(out)[:2])
        R.check(G, label + ": worker, preemptive and background lock waits are shown, others stay out",
                significant(found) == expected, significant(found))
    rows = {r["wait_type"]: r for r in found.get("queries with significant waits", [])}
    R.check(G, "a worker wait has no query text",
            "SOS_WORKER" in rows and rows["SOS_WORKER"]["query_text"] is None, rows.get("SOS_WORKER"))
    R.check(G, "a background lock wait has no query text",
            "LCK_M_S" in rows and rows["LCK_M_S"]["query_text"] is None, rows.get("LCK_M_S"))
    external = rows.get("PREEMPTIVE_OS_FILEOPS", {})
    R.check(G, "a preemptive wait has its text and no signal duration or resource",
            "SELECT 3;" in str(external.get("query_text")) and external.get("signal_duration_ms") is None
            and external.get("wait_resource") is None, external)


def ring_buffer_tests(T, R):
    """A second copy, whose ring buffer is the table dbo.hp_ring."""
    G = "RingBuffer"
    text = open(SOURCE, encoding="utf-8-sig").read()
    text = FILE_READ.sub("dbo.hp_events", text)
    text = RESULT_RUN.sub(
        "SET @dsql = N'INSERT dbo.hp_results (j) SELECT (' + REPLACE(@dsql, "
        "N'OPTION(RECOMPILE);', N'FOR JSON PATH, INCLUDE_NULL_VALUES)'); "
        "EXECUTE sys.sp_executesql @dsql, N'@server_time_zone sysname', "
        "@server_time_zone;", text)
    text, targets = re.subn(
        r"sys\.dm_xe_session_targets AS t\s+JOIN sys\.dm_xe_sessions AS s\s+ON[^\n]*\s+"
        r"WHERE s\.name = N'system_health'\s+AND\s+t\.target_name = N'ring_buffer'",
        "dbo.hp_ring AS t", text)
    text = text.replace("dbo.sp_HealthParser", "dbo.sp_HealthParser_ring")
    events = (wait("2026-11-10T01:00:00", "LCK_M_U", 18000, session=61, text="SELECT 2;"),
              wait("2026-11-10T01:00:05", "PREEMPTIVE_OS_FILEOPS", 60000, session=62,
                   text="SELECT 3;", name="wait_info_external"))
    # The oldest event is not the first one.
    T.sql("CREATE TABLE dbo.hp_ring (target_data nvarchar(max) NOT NULL);\n"
          "INSERT dbo.hp_ring VALUES (N'<RingBufferTarget truncated=\"0\">%s</RingBufferTarget>');"
          % "".join(e[2] for e in reversed(events)).replace("'", "''"))
    errors = find_sql_errors(T.sql(text))
    out = T.sql("TRUNCATE TABLE dbo.hp_results;\nEXECUTE dbo.sp_HealthParser_ring "
                "@use_ring_buffer = 1, %s;" % DAY)
    errors += find_sql_errors(out)
    R.check(G, "the copy runs", targets == 1 and not errors, errors[:2])
    rows = T.rows("SELECT w.wait_type FROM dbo.hp_results AS r CROSS APPLY OPENJSON(r.j) WITH "
                  "(finding nvarchar(100), wait_type nvarchar(60)) AS w WHERE w.finding = "
                  "N'queries with significant waits' ORDER BY w.wait_type", DATABASE)
    R.check(G, "both events are collected from the ring buffer",
            [r["wait_type"] for r in rows] == ["LCK_M_U", "PREEMPTIVE_OS_FILEOPS"], rows)
    text = "the oldest event in the system_health ring buffer is from "
    R.check(G, "a window that starts before the oldest event says so, in local time",
            text + T.local("2026-11-10T01:00:00").replace("T", " ") in out, out[-900:])
    inside = T.local("2026-11-10T01:00:02").replace("T", " ")
    out = T.sql("EXECUTE dbo.sp_HealthParser_ring @use_ring_buffer = 1, @what_to_check = 'waits', "
                "@start_date = '%s', @end_date = '2026-11-12';" % inside)
    R.check(G, "a window that starts after the oldest event has no such line",
            text not in out and not find_sql_errors(out), out[-900:])


def snapshot(utc, by_count, by_duration):
    def waits(rows):
        return "".join('<wait waitType="%s" waits="%d" averageWaitTime="%d" maxWaitTime="%d"/>' % r
                       for r in rows)
    return diagnostics_event(
        utc, "QUERY_PROCESSING", "CLEAN",
        "<queryProcessing><topWaits><nonPreemptive><byCount>%s</byCount><byDuration>%s</byDuration>"
        "</nonPreemptive></topWaits></queryProcessing>" % (waits(by_count), waits(by_duration)))


def numbers(found, finding):
    def number(v):
        return int(str(v).replace(",", ""))
    return [(r["wait_type"], number(r["waits"]) if "waits" in r else None,
             number(r["average_wait_time_ms"]), number(r["max_wait_time_ms"]))
            for r in found.get(finding, [])]


def snapshot_tests(T, R):
    G = "Snapshots"
    # A restart between the two snapshots: the counts start again.
    old = [("WRITELOG", 5000000, 900, 60000), ("LCK_M_X", 10, 100, 200),
           ("CMEMTHREAD", 10, 900, 900)]
    new = [("WRITELOG", 40, 700, 800), ("LCK_M_X", 30, 1900, 3000),
           ("CMEMTHREAD", 20, 100, 900)]
    T.events([snapshot("2026-11-10T01:10:00", new, new),
              snapshot("2026-11-10T01:00:00", old, old)])
    found, out = T.run(DAY)
    R.check(G, "no errors", not find_sql_errors(out), find_sql_errors(out)[:2])
    rows = sorted(numbers(found, "waits by count"))
    R.check(G, "waits by count takes the newest snapshot",
            rows == [("CMEMTHREAD", 20, 100, 900), ("LCK_M_X", 30, 1900, 3000),
                     ("WRITELOG", 40, 700, 800)], rows)
    rows = numbers(found, "waits by duration")
    R.check(G, "waits by duration takes the newest snapshot, also when it is under the minimum",
            sorted(r[0:1] + r[2:] for r in rows)
            == [("LCK_M_X", 1900, 3000), ("WRITELOG", 700, 800)], rows)
    R.check(G, "waits by duration shows the count right after the wait type",
            [r[:2] for r in sorted(rows)] == [("LCK_M_X", 30), ("WRITELOG", 40)]
            and all(list(r)[2:4] == ["wait_type", "waits"] for r in found["waits by duration"]),
            found.get("waits by duration"))
    out = T.run(DAY + ", @wait_duration_ms = 5000")[1]
    R.check(G, "averages under the minimum: the message says so",
            "no wait type had an average wait of at least 5000ms between 2026-11-09" in out
            and "waits by count lists" in out, out[-900:])
    R.check(G, "waits by duration is sorted by the average wait, longest first",
            [r[0] for r in rows] == ["LCK_M_X", "WRITELOG"], rows)


def logging_tests(T, R):
    G = "Logging"
    T.events([
        wait("2026-11-10T01:00:00", "SOS_WORKER", 225000, session=0),
        wait("2026-11-10T01:00:05", "PREEMPTIVE_OS_FILEOPS", 60000, session=62,
             text="SELECT 3;", name="wait_info_external"),
        snapshot("2026-11-10T01:00:00", [("LCK_M_X", 10, 100, 200)], [("LCK_M_X", 10, 900, 950)]),
        snapshot("2026-11-10T01:10:00", [("LCK_M_X", 30, 1900, 3000)], [("LCK_M_X", 30, 1900, 3000)]),
    ])
    T.sql("DROP TABLE IF EXISTS dbo.HPW_SignificantWaits, dbo.HPW_WaitsByCount, "
          "dbo.HPW_WaitsByDuration;")
    # The log tables start @log_retention_days back, so keep everything.
    found, out = T.run("%s, @log_to_table = 1, @log_database_name = '%s', "
                       "@log_table_name_prefix = 'HPW', @log_retention_days = 0" % (DAY, DATABASE))
    R.check(G, "no errors", not find_sql_errors(out), find_sql_errors(out)[:2])
    rows = T.rows("SELECT w.wait_type, has_text = IIF(w.query_text IS NULL, 0, 1) "
                  "FROM dbo.HPW_SignificantWaits AS w ORDER BY w.wait_type")
    R.check(G, "both waits are logged, the worker wait with no text",
            [(r["wait_type"], r["has_text"]) for r in rows]
            == [("PREEMPTIVE_OS_FILEOPS", 1), ("SOS_WORKER", 0)], rows)
    for table, extra in (("WaitsByCount", "w.waits, "), ("WaitsByDuration", "")):
        rows = T.rows("SELECT w.wait_type, %sw.average_wait_time_ms, w.max_wait_time_ms "
                      "FROM dbo.HPW_%s AS w" % (extra, table))
        R.check(G, table + " logs the newest snapshot",
                [(str(r["average_wait_time_ms"]).replace(",", ""),
                  str(r["max_wait_time_ms"]).replace(",", "")) for r in rows]
                == [("1900", "3000")], rows)


def adjacent_window_tests(T, R):
    """A job whose windows touch, and that runs at the end of each window."""
    G = "AdjacentWindows"
    io = ('<ioSubsystem ioLatchTimeouts="0" intervalLongIos="12" totalLongIos="40">'
          '<longestPendingRequests><pendingRequest duration="20000" filePath="D:\\a.mdf" '
          'offset="1" handle="0x1"/></longestPendingRequests></ioSubsystem>')

    def at(clock):
        return "2026-11-10T%s:00" % clock

    def waits(count):
        return [("LCK_M_X", count, 1900, 3000)]

    counts = {"10:05": 1, "10:55": 2, "11:30": 3, "12:30": 4}
    T.events([snapshot(at(c), waits(n), waits(n)) for c, n in counts.items()]
             + [diagnostics_event(at(c), "IO_SUBSYSTEM", "WARNING", io) for c in ("08:30", "10:30", "11:40")]
             + [wait(at("10:40"), "LCK_M_U", 18000, session=61, text="SELECT 2;")])
    definition = open(SOURCE, encoding="utf-8-sig").read()
    definition = FILE_READ.sub("dbo.hp_events", definition)
    definition, clocks = re.subn(r"DATEADD\(MINUTE, -2, SYSUTCDATETIME\(\)\)",
                                 "(SELECT DATEADD(MINUTE, -2, n.utc) FROM dbo.hp_now AS n)", definition)
    mode = "    IF @timestamp_utc_mode = 0\n    BEGIN\n        /* Pre-2017"
    definition = definition.replace("\r\n", "\n")
    R.check(G, "the copy has a made-up clock", clocks == 2 and mode in definition, clocks)
    T.sql("CREATE TABLE dbo.hp_now (utc datetime2(7) NOT NULL);")
    # The second copy reads all events in one pass, as on SQL Server 2016
    for label, copy in (("one read for each event", definition),
                        ("one pass", definition.replace(mode, "    SET @timestamp_utc_mode = 0;\n" + mode))):
        errors = find_sql_errors(T.sql(copy.replace("dbo.sp_HealthParser", "dbo.sp_HealthParser_clock")))
        T.sql("DROP TABLE IF EXISTS %s;" % ", ".join(
            "dbo.HPA_" + t for t in ("SignificantWaits", "WaitsByCount", "WaitsByDuration", "IOIssues")))

        def run(what, start, end):
            errors.extend(find_sql_errors(T.sql(
                "TRUNCATE TABLE dbo.hp_now; INSERT dbo.hp_now VALUES ('%s');\n"
                "EXECUTE dbo.sp_HealthParser_clock @what_to_check = '%s', @start_date = '%s', "
                "@end_date = '%s', @log_to_table = 1, @log_database_name = '%s', "
                "@log_table_name_prefix = 'HPA', @log_retention_days = 0;"
                % (at(end), what, T.local(at(start)), T.local(at(end)), DATABASE))))

        def logged(table):
            return [int(str(r["waits"]).replace(",", "")) for r in T.rows(
                "SELECT w.waits FROM dbo.HPA_%s AS w ORDER BY w.event_time_utc "
                "OFFSET 0 ROWS" % table)]

        run("disk", "08:00", "09:00")
        run("waits", "10:00", "11:00")
        R.check(G, label + ": a bucket that just ended is put off", logged("WaitsByCount") == [],
                logged("WaitsByCount"))
        run("all", "11:00", "12:00")
        run("all", "12:00", "13:00")
        run("all", "13:00", "14:00")
        R.check(G, label + ": no errors", not errors, errors[:2])
        R.check(G, label + ": each bucket is logged once, by count", logged("WaitsByCount") == [2, 3, 4],
                logged("WaitsByCount"))
        rows = T.rows("SELECT w.event_time_utc FROM dbo.HPA_WaitsByDuration AS w")
        R.check(G, label + ": each bucket is logged once, by duration",
                sorted(r["event_time_utc"][11:16] for r in rows) == ["10:00", "11:00", "12:00"], rows)
        rows = T.rows("SELECT w.event_time_utc FROM dbo.HPA_IOIssues AS w")
        R.check(G, label + ": the other areas keep to the window",
                sorted(r["event_time_utc"][11:16] for r in rows) == ["08:30", "11:40"], rows)
        rows = T.rows("SELECT w.event_time_utc FROM dbo.HPA_SignificantWaits AS w")
        R.check(G, label + ": a significant wait is logged once", len(rows) == 1, rows)

    found, out = T.run("@what_to_check = 'waits', @start_date = '%s', @end_date = '%s'"
                       % (T.local(at("11:00")), T.local(at("12:00"))))
    R.check(G, "the result of a run without logging keeps to its dates",
            [r[1] for r in numbers(found, "waits by count")] == [3], found.get("waits by count"))
