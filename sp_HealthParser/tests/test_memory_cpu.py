"""Memory, CPU, scheduler and severe error results (#1107)."""

import re

from run_tests import DATABASE, FILE_READ, SOURCE, diagnostics_event, find_sql_errors, plain_event

DAY = "@start_date = '2026-11-09', @end_date = '2026-11-12'"


def resource_event(utc, state="CLEAN", low=None, **manager):
    """A RESOURCE snapshot. low names the one memory flag that is set."""
    def report(name, unit, values):
        return '<memoryReport name="%s" unit="%s">%s</memoryReport>' % (
            name, unit, "".join('<entry description="%s" value="%s"/>' % v for v in values))
    counts = [("Available Physical Memory", 1635987456), ("Available Virtual Memory", 1073741824),
              ("Available Paging File", 536870912), ("Working Set", 216248320),
              ("System physical memory high", 0)]
    counts += [(flag, int(flag == low)) for flag in (
        "System physical memory low", "Process physical memory low", "Process virtual memory low")]
    values = {"VM Reserved": 19922944, "Locked Pages Allocated": 3937784,
              "Pages Allocated": 3770216, "Emergency Memory": 1024}
    values.update(manager)
    node = [("VM Reserved", 0), ("Locked Pages Allocated", 8152), ("Pages Allocated", 98648)]
    return diagnostics_event(
        utc, "RESOURCE", state,
        '<resource lastNotification="RESOURCE_MEM_STEADY" outOfMemoryExceptions="0" '
        'isAnyPoolOutOfMemory="0" processOutOfMemoryPeriod="0">'
        + report("Process/System Counts", "Value", counts)
        + report("Memory Manager", "KB", values.items())
        + report("Memory node Id = 0", "KB", node)
        + "</resource>")


def cpu_event(utc, state, pending, unresolvable=0, deadlocked=0):
    return diagnostics_event(
        utc, "QUERY_PROCESSING", state,
        '<queryProcessing maxWorkers="576" workersCreated="100" workersIdle="10" '
        'tasksCompletedWithinInterval="5" pendingTasks="%d" oldestPendingTaskWaitingTime="0" '
        'hasUnresolvableDeadlockOccurred="%d" hasDeadlockedSchedulersOccurred="%d">'
        '<pendingTasks></pendingTasks><blockingTasks></blockingTasks></queryProcessing>'
        % (pending, unresolvable, deadlocked))


def scheduler_event(name, utc, opcode, extra=None):
    data = {"id": 0, "timestamp": 0, "opcode": (str(opcode), "Begin" if opcode == 0 else "End"),
            "node_id": 0}
    data.update({"process_utilization": 90, "system_idle": 4, "user_mode_time": 156250,
                 "kernel_mode_time": 0, "page_faults": 5, "working_set_delta": 0,
                 "memory_utilization": 100})
    data.update(extra or {})
    return plain_event("scheduler_monitor_%s_ring_buffer_recorded" % name, utc, data)


def memory_broker_tests(T, R):
    G = "MemoryBroker"
    T.events([plain_event("memory_broker_ring_buffer_recorded", "2026-11-10T01:00:00", {
        "id": 0, "pool_metadata_id": 2, "delta_time": 1, "memory_ratio": 100,
        "new_target": 4858581, "overall": 4858581, "rate": 0, "currently_predicated": 262144,
        "currently_allocated": 131072, "previously_allocated": 393216,
        "broker": "MEMORYBROKER_FOR_CACHE", "notification": "GROW"})])
    found, out = T.run("@what_to_check = 'memory', " + DAY)
    rows = found.get("memory broker notifications", [])
    got = [[str(r[c + "_gb"]) for c in ("new_target", "overall", "currently_predicated",
                                        "currently_allocated", "previously_allocated")]
           for r in rows]
    R.check(G, "the values are 8 KB pages", got == [["37.07", "37.07", "2", "1", "3"]], got)


def memory_conditions_tests(T, R):
    G = "MemoryConditions"
    T.events([resource_event("2026-11-10T01:00:00")])
    found, out = T.run("@what_to_check = 'memory', " + DAY)
    rows = found.get("memory conditions", [])
    row = rows[0] if len(rows) == 1 else {}
    R.check(G, "node reports do not replace the server totals",
            (row.get("vm_reserved_gb"), row.get("locked_pages_allocated"),
             row.get("pages_allocated")) == (19, 3937784, 3770216), rows)
    R.check(G, "the _gb columns have two decimals",
            (row.get("available_physical_memory_gb"), row.get("available_paging_file_gb"),
             row.get("working_set_gb")) == (1.52, 0.5, 0.2), rows)

    out = T.sql("EXECUTE dbo.sp_HealthParser @what_to_check = 'memory', @log_to_table = 1, "
                "@log_database_name = N'%s', @log_retention_days = 0, %s;" % (DATABASE, DAY))
    logged = T.rows("SELECT m.available_physical_memory_gb, m.working_set_gb, m.vm_reserved_gb "
                    "FROM dbo.HealthParser_MemoryConditions AS m")
    R.check(G, "the logging table gets the same whole numbers as before",
            logged == [{"available_physical_memory_gb": 1, "working_set_gb": 0,
                        "vm_reserved_gb": 19}], (logged, find_sql_errors(out)[:2]))

    flags = ("System physical memory low", "Process physical memory low",
             "Process virtual memory low")
    T.events([resource_event("2026-11-10T01:0%d:00" % i, low=flag)
              for i, flag in enumerate(flags)] + [resource_event("2026-11-10T01:05:00")])
    found, out = T.run("@what_to_check = 'memory', @warnings_only = 1, " + DAY)
    rows = found.get("memory conditions", [])
    R.check(G, "@warnings_only = 1 keeps each of the three low memory flags", len(rows) == 3, rows)


def cpu_task_tests(T, R):
    G = "CPUTasks"
    T.events([cpu_event("2026-11-10T01:00:00", "ERROR", 0, unresolvable=1),
              cpu_event("2026-11-10T01:01:00", "CLEAN", 1, deadlocked=1),
              cpu_event("2026-11-10T01:02:00", "WARNING", 2)])
    for warnings_only in (0, 1):
        found, out = T.run("@what_to_check = 'cpu', @warnings_only = %d, %s" % (warnings_only, DAY))
        rows = found.get("cpu task details", [])
        R.check(G, "a deadlock flag is always shown, @warnings_only = %d" % warnings_only,
                sorted(r["pendingTasks"] for r in rows) == [0, 1], rows)
    T.events([cpu_event("2026-11-10T01:02:00", "WARNING", 2)])
    found, out = T.run("@what_to_check = 'cpu', " + DAY)
    R.check(G, "the message names the threshold",
            "@pending_task_threshold set to 10" in out, out[-600:])


def scheduler_problem_tests(T, R):
    G = "SchedulerProblems"
    T.events([scheduler_event("deadlock", "2026-11-10T01:00:00", 0),
              scheduler_event("deadlock", "2026-11-10T01:01:00", 1),
              scheduler_event("non_yielding", "2026-11-10T01:02:00", 0,
                              {"scheduler": "0x1", "worker": "0x2", "worker_utilization": 7}),
              scheduler_event("non_yielding_iocp", "2026-11-10T01:03:00", 0),
              scheduler_event("non_yielding_rm", "2026-11-10T01:04:00", 0),
              scheduler_event("stalled_dispatcher", "2026-11-10T01:05:00", 0)])
    names = ["stalled dispatcher", "non-yielding resource monitor", "non-yielding IOCP listener",
             "non-yielding scheduler", "deadlocked schedulers", "deadlocked schedulers"]
    for parameters in ("@what_to_check = 'system', ", "@what_to_check = 'cpu', ", "",
                       "@what_to_check = 'system', @warnings_only = 1, "):
        found, out = T.run(parameters + DAY)
        rows = found.get("scheduler problems", [])
        R.check(G, "every event is shown (%s)" % (parameters or "all"),
                [r["problem"] for r in rows] == names and not find_sql_errors(out),
                (rows, find_sql_errors(out)[:2]))
    by_name = {(r["problem"], r["opcode"]): r for r in found.get("scheduler problems", [])}
    row = by_name.get(("non-yielding scheduler", "Begin"), {})
    R.check(G, "node, scheduler and CPU numbers",
            (row.get("node_id"), row.get("scheduler"), row.get("sql_cpu_utilization"),
             row.get("system_idle"), row.get("worker_utilization")) == (0, "0x1", 90, 4, 7), row)
    R.check(G, "End is shown", ("deadlocked schedulers", "End") in by_name, list(by_name))

    T.events([scheduler_event("deadlock", "2026-11-10T01:00:00", 0,
                              {"user_mode_time": 18446744073709451616})])
    found, out = T.run("@what_to_check = 'cpu', " + DAY)
    rows = found.get("scheduler problems", [])
    R.check(G, "a CPU time below zero, written as unsigned, keeps the row",
            [r["user_mode_time_ms"] for r in rows] == [-10] and not find_sql_errors(out),
            (rows, find_sql_errors(out)[:2]))

    T.events([cpu_event("2026-11-10T01:00:00", "CLEAN", 0)])
    found, out = T.run("@what_to_check = 'system', " + DAY)
    R.check(G, "no event, no result set", "scheduler problems" not in found
            and not find_sql_errors(out), list(found))


def error_tests(T, R):
    G = "SevereErrors"
    T.events([plain_event("error_reported", "2026-11-10T01:00:00", {
        "error_number": 17830, "severity": 20, "state": 1, "message": "made up"},
        package="sqlserver")])
    found, out = T.run("@what_to_check = 'system', " + DAY)
    messages = [r["finding"] for rows in found.values() for r in rows]
    R.check(G, "the message names the left out errors",
            "17830" in out and "18056" in out and "no severe errors found" in out,
            out[-900:])


def ignored_error_tests(T, R):
    G = "IgnoredErrors"
    def error(number, message, minute=0):
        return plain_event("error_reported", "2026-11-10T01:%02d:00" % minute, {
            "error_number": number, "severity": 20, "state": 1, "message": message},
            package="sqlserver")
    spaced = error(17830, "spaced")
    spaced = (spaced[0], spaced[1], spaced[2].replace("><", ">\r\n\t <"))
    T.events([error(17830, "reset"), error(18056, "reset"), spaced,
              error(50001, "17830"), error(50002, '<data name="error_number"><value>17830</value>'),
              error(178301, "longer"), error(1783, "shorter"), error(50003, "18056 17830")])
    for area in ("system", "all"):
        parameters = "@what_to_check = '%s', %s, @debug = 1" % (area, DAY)
        found, out = T.run(parameters)
        R.check(G, area + ": no errors", not find_sql_errors(out), find_sql_errors(out)[:2])
        R.check(G, area + ": only the two numbers are left out",
                sorted(r["error_number"] for r in found.get("severe errors reported", []))
                == [1783, 50001, 50002, 50003, 178301], found.get("severe errors reported"))
    # A copy that counts what the file read kept, before the later filter.
    text = open(SOURCE, encoding="utf-8-sig").read()
    text = FILE_READ.sub("dbo.hp_events", text).replace("dbo.sp_HealthParser", "dbo.sp_HealthParser_raw")
    text, n = re.subn(r"/\*Parse error_reported data\*/",
                      "SELECT 'KEPT|' + RTRIM(COUNT_BIG(*)) FROM #error_reported AS er;", text)
    out = T.sql(text) + T.sql("EXECUTE dbo.sp_HealthParser_raw @what_to_check = 'system', %s;" % DAY)
    kept = re.search(r"KEPT\|(\d+)", out)
    R.check(G, "they are left out in the file read, before the conversion",
            n == 1 and kept and kept.group(1) == "5", (n, out[-500:]))


def shared_committed_tests(T, R):
    G = "MemoryNodeOOM"
    T.events([plain_event("memory_node_oom_ring_buffer_recorded", "2026-11-10T01:00:00", {
        "id": 0, "memory_node_id": 0, "shared_committed_kb": "18446744073709551612",
        "reserved_kb": 2097152})])
    found, out = T.run("@what_to_check = 'memory', " + DAY)
    rows = [r for f, v in found.items() for r in v if "shared_committed_gb" in r]
    R.check(G, "a value above 2^63 is negative",
            [str(r["shared_committed_gb"]) for r in rows] == ["0"], (rows, found.keys()))
