"""The harness itself, and results that no other file covers."""

from run_tests import diagnostics_event, find_sql_errors, plain_event

DAY = "@start_date = '2026-11-09', @end_date = '2026-11-12'"


def disk_tests(T, R):
    G = "Disk"
    T.events([
        diagnostics_event("2026-11-10T01:00:00", "IO_SUBSYSTEM", "WARNING",
                          '<ioSubsystem ioLatchTimeouts="0" intervalLongIos="12" totalLongIos="40">'
                          '<longestPendingRequests>'
                          '<pendingRequest duration="20000" filePath="D:\\a.mdf" offset="1" handle="0x1"/>'
                          '<pendingRequest duration="15001" filePath="D:\\a.mdf" offset="2" handle="0x1"/>'
                          '</longestPendingRequests></ioSubsystem>'),
        diagnostics_event("2026-11-10T01:05:00", "IO_SUBSYSTEM", "CLEAN",
                          '<ioSubsystem ioLatchTimeouts="0" intervalLongIos="0" totalLongIos="40">'
                          '<longestPendingRequests></longestPendingRequests></ioSubsystem>'),
    ])
    found, out = T.run("@what_to_check = 'disk', " + DAY)
    rows = found.get("potential io issues", [])
    R.check(G, "the run has no errors", not find_sql_errors(out), find_sql_errors(out)[:2])
    R.check(G, "two requests on one file are one row with the longest", len(rows) == 1
            and str(rows[0]["longestPendingRequests_duration_ms"]).replace(",", "") == "20000", rows)
    R.check(G, "the time is shown in server local time",
            len(rows) == 1 and rows[0]["event_time"][:19] == T.local("2026-11-10T01:00:00"), rows)


def scheduler_monitor_tests(T, R):
    G = "SchedulerMonitor"
    def sample(utc, sql, idle, memory):
        return plain_event("scheduler_monitor_system_health_ring_buffer_recorded", utc, {
            "id": 0, "timestamp": 0, "process_utilization": sql, "system_idle": idle,
            "user_mode_time": 0, "kernel_mode_time": 0, "page_faults": 10,
            "working_set_delta": -5368709120, "memory_utilization": memory})
    T.events([sample("2026-11-10T01:00:00", 95, 3, 100), sample("2026-11-10T01:01:00", 10, 85, 100)])
    found, out = T.run("@what_to_check = 'system', " + DAY)
    rows = found.get("scheduler monitor health", [])
    R.check(G, "every sample is shown", len(rows) == 2 and not find_sql_errors(out), rows)
    R.check(G, "other_process_cpu is what is left",
            sorted(r["other_process_cpu"] for r in rows) == [2, 5], rows)
    found, out = T.run("@what_to_check = 'system', @warnings_only = 1, " + DAY)
    rows = found.get("scheduler monitor health", [])
    R.check(G, "@warnings_only = 1 keeps the busy sample only",
            [r["sql_cpu_utilization"] for r in rows] == [95], rows)
