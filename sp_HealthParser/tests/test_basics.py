"""The harness itself, and results that no other file covers."""

import re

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


def io_rule_tests(T, R):
    """A CLEAN snapshot needs a pending request of 100 ms, or a counter that moved (#1218)."""
    G = "IORule"
    def io(minute, state, durations, long_ios=0, timeouts=0):
        return diagnostics_event(
            "2026-11-10T01:%02d:00" % minute, "IO_SUBSYSTEM", state,
            '<ioSubsystem ioLatchTimeouts="%d" intervalLongIos="%d" totalLongIos="40">'
            '<longestPendingRequests>%s</longestPendingRequests></ioSubsystem>'
            % (timeouts, long_ios, "".join(
                '<pendingRequest duration="%d" filePath="D:\\%d_%d.mdf" offset="1" handle="0x1"/>'
                % (d, minute, i) for i, d in enumerate(durations))))
    def files(found):
        return sorted(r["longestPendingRequests_filePath"].replace("D:\\", "").replace(".mdf", "")
                      for r in found.get("potential io issues", []))
    T.events([io(1, "CLEAN", [99]), io(2, "CLEAN", [100]), io(3, "CLEAN", [5, 250]),
              io(4, "CLEAN", [5], long_ios=1), io(5, "CLEAN", [5], timeouts=1),
              io(6, "WARNING", [5]), io(7, "WARNING", []), io(8, "CLEAN", [])])
    found, out = T.run("@what_to_check = 'disk', " + DAY)
    R.check(G, "only quiet CLEAN snapshots are left out, and a kept one is whole",
            files(found) == ["2_0", "3_0", "3_1", "4_0", "5_0", "6_0", "N/A"]
            and not find_sql_errors(out), (files(found), find_sql_errors(out)[:2]))
    R.check(G, "no warning about NULL values", "Null value is eliminated" not in out, out[-600:])
    T.events([io(1, "CLEAN", [99])])
    found, out = T.run("@what_to_check = 'disk', " + DAY)
    R.check(G, "the message states the rule", not found and "no io issues found" in out
            and "under 100 ms are left out" in out, out[-600:])


SCHEDULER = ["scheduler_monitor_%s_ring_buffer_recorded" % n for n in (
    "deadlock", "non_yielding", "non_yielding_iocp", "non_yielding_rm", "stalled_dispatcher",
    "system_health")]
DIAGNOSTICS = "sp_server_diagnostics_component_result"
READS = {
    "cpu": SCHEDULER + [DIAGNOSTICS],
    "disk": [DIAGNOSTICS],
    "locking": [DIAGNOSTICS, "xml_deadlock_report"],
    "memory": [DIAGNOSTICS, "memory_broker_ring_buffer_recorded",
               "memory_node_oom_ring_buffer_recorded"],
    "system": SCHEDULER + [DIAGNOSTICS, "error_reported"],
    "waits": [DIAGNOSTICS, "wait_info", "wait_info_external"],
}
READS["all"] = sorted({name for names in READS.values() for name in names})


def file_read_tests(T, R):
    """The file reader filters one event name itself, but not a list of names (#1217).

    SQL Server 2016 gains too little from that, so it reads three or more types in one pass.
    """
    G = "FileReads"
    old = "OLD|1" in T.sql("SELECT 'OLD|' + CASE WHEN CONVERT(varchar(20), "
                           "SERVERPROPERTY('ProductVersion')) LIKE '13.%' THEN '1' ELSE '0' END;")
    utc = "2026-11-10T01:00:00"
    T.events([
        diagnostics_event(utc, "IO_SUBSYSTEM", "WARNING",
                          '<ioSubsystem ioLatchTimeouts="1" intervalLongIos="1" totalLongIos="1"/>'),
        plain_event("scheduler_monitor_system_health_ring_buffer_recorded", utc, {
            "id": 0, "process_utilization": 95, "system_idle": 3, "memory_utilization": 100}),
        plain_event("scheduler_monitor_deadlock_ring_buffer_recorded", utc, {
            "id": 0, "opcode": ("0", "Begin")}),
        plain_event("memory_broker_ring_buffer_recorded", utc, {
            "id": 0, "broker": "MEMORYBROKER_FOR_CACHE", "notification": "SHRINK"}),
        plain_event("wait_info", utc, {"wait_type": (1, "LCK_M_X"), "duration": 20000},
                    {"session_id": 60, "sql_text": "SELECT 1;"}),
        plain_event("error_reported", utc, {"error_number": 50000, "severity": 20, "state": 1,
                                            "message": "made up"}, package="sqlserver"),
    ] + [plain_event("security_error_ring_buffer_recorded", utc, {"id": i}) for i in range(50)])
    everything, _ = T.run(DAY)
    seen = {}
    for area, names in READS.items():
        parameters = "@what_to_check = '%s', %s" % (area, DAY)
        found, out = T.run(parameters)
        R.check(G, area + ": no errors", not find_sql_errors(out), find_sql_errors(out)[:2])
        if area != "all":
            seen.update(found)
            R.check(G, area + ": the same rows as the default run",
                    all(everything.get(f) == rows for f, rows in found.items()), found)
        out = T.run(parameters + ", @debug = 1")[1]
        filters = re.findall(r"^\s*WHERE fx\.object_name (.*?)\s*$", out, re.M)
        want = ["= N'%s'" % n for n in names]
        if old and area in ("all", "cpu", "memory", "system"):
            want = ["IN (%s)" % ", ".join("N'%s'" % n for n in sorted(names))]
        R.check(G, area + ": the reads of the files", sorted(filters) == sorted(want), filters)
    R.check(G, "the areas together show what the default run shows",
            len(everything) >= 5 and seen == everything, (list(everything), list(seen)))


def implicit_transactions_tests(T, R):
    out = T.run(DAY + ";\nSELECT 'TRAN|' + CONVERT(varchar(10), @@TRANCOUNT) + '|' + "
                "CONVERT(varchar(10), @@OPTIONS & 2);\nIF @@TRANCOUNT > 0 ROLLBACK",
                "SET IMPLICIT_TRANSACTIONS ON;")[1]
    R.check("Session", "IMPLICIT_TRANSACTIONS ON leaves no transaction open, and it comes back",
            "TRAN|0|2" in out and not find_sql_errors(out), out[-300:])


def help_tests(T, R):
    out = T.run("@help = 1")[1]
    R.check("Help", "@wait_duration_ms is also the minimum average for waits by duration",
            "minimum average for waits by duration" in out, "")
