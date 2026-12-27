"""Blocked process reports, deadlocks and the plans of their queries."""

import threading
import time
from xml.sax.saxutils import escape, quoteattr

from run_tests import DATABASE, diagnostics_event, find_sql_errors, plain_event

DAY = "@what_to_check = 'locking', @start_date = '2026-11-09', @end_date = '2026-11-12'"
BLOCKS = "blocked process report"
DEADLOCKS = "xml deadlock report"
DB_A, DB_B = DATABASE + "_a", DATABASE + "_b"
NO_HANDLE = "0x" + "0" * 88


def process(spid=None, db="db_one", dbid=201, resource=None, text="SELECT 1;",
            frames=(), process_id=None):
    """One <process>. Without a spid it is the empty one of a missing blocker."""
    if spid is None:
        return "<process/>"
    attributes = {
        "id": process_id or "process%d" % spid, "spid": spid, "ecid": 0,
        "currentdb": dbid, "currentdbname": db, "waittime": 5000, "trancount": 1,
        "status": "suspended", "lastbatchstarted": "2026-11-10T00:59:50.000",
        "lastbatchcompleted": "2026-11-10T00:59:49.000"}
    if resource:
        attributes["waitresource"] = resource
        attributes["lockMode"] = "S"
    stack = "".join(
        '<frame sqlhandle="%s" stmtstart="%d" stmtend="%d"/>' % f for f in frames)
    return "<process %s><executionStack>%s</executionStack><inputbuf>%s</inputbuf></process>" % (
        " ".join("%s=%s" % (k, quoteattr(str(v))) for k, v in attributes.items()),
        stack, escape(text))


def report(blocked, blocking):
    return ('<blocked-process-report monitorLoop="1"><blocked-process>%s</blocked-process>'
            '<blocking-process>%s</blocking-process></blocked-process-report>' % (blocked, blocking))


def blocking_event(*reports):
    return diagnostics_event(
        "2026-11-10T01:00:00", "QUERY_PROCESSING", "WARNING",
        "<queryProcessing><blockingTasks>%s</blockingTasks></queryProcessing>" % "".join(reports))


def deadlock_event(*processes):
    return plain_event(
        "xml_deadlock_report", "2026-11-10T01:00:00",
        {"xml_report": ("", "")}, package="sqlserver")[:2] + (
        '<event name="xml_deadlock_report" package="sqlserver" timestamp="2026-11-10T01:00:00.000Z">'
        '<data name="xml_report"><value><deadlock><victim-list><victimProcess id="process51"/>'
        '</victim-list><process-list>%s</process-list><resource-list/></deadlock></value></data>'
        '</event>' % "".join(processes),)


def spids(rows, activity):
    return sorted(r["spid"] for r in rows if r["activity"] == activity)


def report_filter_tests(T, R):
    G = "Reports that show no blocking"
    key = "KEY: 201:72057594043170816 (8194443284a0)"
    # (blocked spid, wait resource, blocker spid or None)
    dropped = [(51, None, None), (52, "2:3:130", None), (53, "NESTING_TRANSACTION_FULL (0x0)", None),
               (54, "SPACEMGR_ALLOCEXTENT_CACHE (0x0)", None), (55, None, 55), (56, key, 56)]
    locks = ["KEY", "PAGE", "RID", "OBJECT", "APPLICATION", "DATABASE", "FILE", "EXTENT",
             "METADATA", "HOBT", "ALLOCATION_UNIT", "XACT", "ROWGROUP", "ROW_GROUP", "OIB"]
    kept = [(60 + i, "%s: 201:1" % name, None) for i, name in enumerate(locks)]
    kept += [(80, key, 81), (82, None, 83)]
    T.events([blocking_event(*[
        report(process(s, resource=w), process(b)) for s, w, b in dropped + kept])])
    found, out = T.run(DAY)
    rows = found.get(BLOCKS, [])
    R.check(G, "the run has no errors", not find_sql_errors(out), find_sql_errors(out)[:2])
    R.check(G, "only lock waits and waits on another spid are blocked",
            spids(rows, "blocked") == sorted(k[0] for k in kept), spids(rows, "blocked"))
    R.check(G, "a report that goes takes its blocking row with it",
            spids(rows, "blocking") == [81, 83], spids(rows, "blocking"))
    pairs = {r["spid"]: r.get("blocking_spid") for r in rows}
    R.check(G, "blocking_spid names the blocker of each blocked row",
            (pairs.get(80), pairs.get(82), pairs.get(60)) == (81, 83, None), pairs)
    R.check(G, "blocking_spid is NULL on blocker rows",
            [pairs.get(81, 0), pairs.get(83, 0)] == [None, None], pairs)
    names = list(rows[0]) if rows else []
    R.check(G, "blocking_spid comes after ecid",
            "blocking_spid" in names and names[names.index("ecid") + 1] == "blocking_spid", names)
    R.check(G, "the batch times have their own names",
            "last_batch_started" in names and "last_batch_completed" in names
            and "last_transaction_started" not in names, names)

    T.events([blocking_event(report(process(51), process()))])
    found, out = T.run(DAY)
    R.check(G, "with nothing left the result says so", not found.get(BLOCKS)
            and "no blocking found between" in out, out[-600:])


def blocking_flag_tests(T, R):
    G = "didBlockingOccur in the CPU task details"
    for name, one, want in [("a task that waits on nobody", report(process(51), process()), 0),
                            ("a task that waits on itself", report(process(52), process(52)), 0),
                            ("a wait on another spid", report(process(53), process(54)), 1),
                            ("a lock wait with no blocker named",
                             report(process(55, resource="KEY: 201:1"), process()), 1)]:
        T.events([diagnostics_event(
            "2026-11-10T01:00:00", "QUERY_PROCESSING", "WARNING",
            '<queryProcessing pendingTasks="50"><blockingTasks>%s</blockingTasks></queryProcessing>' % one)])
        found, out = T.run(DAY.replace("'locking'", "'cpu'"))
        rows = found.get("cpu task details", [])
        R.check(G, "%s gives %d" % (name, want),
                [int(r["didBlockingOccur"]) for r in rows] == [want] and not find_sql_errors(out),
                (rows, find_sql_errors(out)[:2]))


def logging_tests(T, R):
    G = "Logging tables"
    T.events([blocking_event(report(process(80, resource="KEY: 201:1"), process(81))),
              deadlock_event(process(51), process(52))])
    tables = "hp_lock_Blocking"
    out = T.sql("EXECUTE dbo.sp_HealthParser %s, @log_to_table = 1, @log_database_name = N'%s', "
                "@log_table_name_prefix = 'hp_lock', @log_retention_days = 3650;" % (DAY, DATABASE))
    R.check(G, "the logging run has no errors", not find_sql_errors(out), find_sql_errors(out)[:2])
    rows = T.rows("SELECT * FROM dbo.%s ORDER BY activity" % tables)
    logged = T.rows("SELECT * FROM dbo.hp_lock_Deadlocks")
    R.check(G, "the deadlock is logged with its query", len(logged) == 2
            and "SELECT 1;" in logged[0]["query_text"], logged)
    R.check(G, "the logging table keeps its columns", len(rows) == 2
            and "blocking_spid" not in rows[0]
            and rows[0]["last_transaction_started"] is not None, rows)


def database_filter_tests(T, R):
    G = "@database_name"
    # The filter needs a database that exists.
    T.sql("IF DB_ID(N'%s') IS NULL CREATE DATABASE %s;" % (DB_A, DB_A), "master")
    try:
        dbid = T.rows("SELECT d = DB_ID(N'%s')" % DB_A, "master")[0]["d"]
        key = "KEY: 201:1"
        T.events([
            blocking_event(
                report(process(61, db=DB_A, dbid=dbid, resource=key), process(62)),
                report(process(63, resource=key), process(64, db=DB_A, dbid=dbid)),
                report(process(65, db="old_name", dbid=dbid, resource=key), process(66)),
                report(process(67, resource=key), process(68))),
            deadlock_event(process(51, db=DB_A, dbid=dbid), process(52)),
            deadlock_event(process(53), process(54))])
        found, out = T.run("%s, @database_name = '%s'" % (DAY, DB_A))
        rows = found.get(BLOCKS, [])
        R.check(G, "the run has no errors", not find_sql_errors(out), find_sql_errors(out)[:2])
        R.check(G, "both sides of a pair stay when one is in the database",
                (spids(rows, "blocked"), spids(rows, "blocking")) == ([61, 63, 65], [62, 64, 66]),
                (spids(rows, "blocked"), spids(rows, "blocking")))
        names = sorted(r["current_database_name"] for r in found.get(DEADLOCKS, []))
        R.check(G, "a deadlock keeps every process", names == sorted([DB_A, "db_one"]), names)
    finally:
        T.sql("DROP DATABASE IF EXISTS %s;" % DB_A, "master")


def frame(T, database, marker):
    """The handle and offsets of the cached statement that holds marker."""
    row = T.rows(
        "SELECT TOP (1) h = CONVERT(varchar(130), qs.sql_handle, 1), s = qs.statement_start_offset, "
        "e = qs.statement_end_offset FROM sys.dm_exec_query_stats AS qs "
        "CROSS APPLY sys.dm_exec_sql_text(qs.sql_handle) AS st "
        "WHERE st.text LIKE N'%%%s%%' AND st.text NOT LIKE N'%%dm[_]exec%%'" % marker, database)[0]
    return row["h"], row["s"], row["e"]


def plan_tests(T, R):
    G = "Plans"
    adhoc = "SELECT /*hp_lock_same*/ COUNT_BIG(*) FROM dbo.t AS t;"
    try:
        for db in (DB_A, DB_B):
            T.sql("CREATE DATABASE %s;" % db, "master")
            T.sql("CREATE TABLE dbo.t (i integer NOT NULL); INSERT dbo.t VALUES (1);", db)
            T.sql("EXECUTE sys.sp_executesql N'%s';" % adhoc, db)
        ids = T.rows("SELECT a = DB_ID(N'%s'), b = DB_ID(N'%s')" % (DB_A, DB_B), "master")[0]
        T.sql("CREATE PROCEDURE dbo.p AS SELECT /*hp_lock_proc*/ COUNT_BIG(*) FROM dbo.t AS t;", DB_A)
        T.sql("EXECUTE dbo.p;", DB_A)
        # More than 128 levels of XML: a long chain of joins
        deep = "SELECT /*hp_lock_deep*/ COUNT_BIG(*) FROM dbo.t AS t0 " + " ".join(
            "JOIN dbo.t AS t%d ON t%d.i = t%d.i" % (n, n, n - 1) for n in range(1, 90)
        ) + " OPTION (FORCE ORDER, LOOP JOIN, MAXDOP 1);"
        T.sql("EXECUTE sys.sp_executesql N'%s';" % deep, DB_A)

        same = frame(T, DB_A, "hp_lock_same")
        R.check(G, "both databases have the same handle", same == frame(T, DB_B, "hp_lock_same")
                and same[0].startswith("0x02"), same)
        proc = frame(T, DB_A, "hp_lock_proc")
        rpc = "\nProc [Database Id = %d Object Id = %d]    " % (
            ids["a"], T.rows("SELECT o = OBJECT_ID(N'dbo.p')", DB_A)[0]["o"])
        nothing = (NO_HANDLE, 0, -1)

        def mine(spid, database, frames, text, resource="KEY: 201:1"):
            return process(spid, db=database, dbid=ids["a" if database == DB_A else "b"],
                           frames=frames, text=text, resource=resource)

        T.events([
            blocking_event(report(mine(61, DB_A, [same], adhoc), process(62))),
            deadlock_event(mine(51, DB_A, [same, nothing], adhoc),
                           # a procedure's handle needs no database filter
                           mine(52, DB_B, [proc], rpc))])
        found, out = T.run(DAY)
        R.check(G, "the run has no errors", not find_sql_errors(out), find_sql_errors(out)[:2])
        for kind in ("blocking", "deadlocks"):
            rows = found.get("available plans for " + kind, [])
            plans = [r for r in rows if "hp_lock_same" in r["query_text"]]
            R.check(G, "with both cached, only the plan of the process's database (%s)" % kind,
                    len(plans) == 1 and plans[0].get("plan_database_name") == DB_A, rows)
            names = list(rows[0]) if rows else []
            R.check(G, "plan_database_name comes after currentdbname (%s)" % kind,
                    "plan_database_name" in names
                    and names[names.index("currentdbname") + 1] == "plan_database_name", names)
        rows = found.get("available plans for deadlocks", [])
        R.check(G, "the plan of a procedure shows its name",
                any("dbo.p" in r["query_text"] and "Proc [" not in r["query_text"] for r in rows),
                [r["query_text"] for r in rows])
        texts = [r["query_text"] for r in found.get(DEADLOCKS, [])]
        R.check(G, "the deadlock result shows the same name",
                any("dbo.p" in t and "Proc [" not in t for t in texts), texts)

        R.check(G, "a procedure's plan has no plan_database_name",
                [r.get("plan_database_name", "missing") for r in rows if "dbo.p" in r["query_text"]] == [None], rows)

        # A plan cached only in another database, and a process without a currentdb
        other = "SELECT /*hp_lock_other*/ COUNT_BIG(*) FROM dbo.t AS t;"
        T.sql("EXECUTE sys.sp_executesql N'%s';" % other, DB_B)
        unknown = mine(51, DB_A, [same], adhoc).replace(
            ' currentdb="%d"' % ids["a"], "").replace(" currentdbname=%s" % quoteattr(DB_A), "")
        T.events([
            blocking_event(report(mine(61, DB_A, [frame(T, DB_B, "hp_lock_other")], other),
                                  process(62))),
            deadlock_event(unknown)])
        found, out = T.run(DAY)

        def shown(kind):
            return sorted(str(r.get("plan_database_name"))
                          for r in found.get("available plans for " + kind, []))

        R.check(G, "with no plan in its database, the other one is shown with its name",
                shown("blocking") == [DB_B], found.get("available plans for blocking"))
        R.check(G, "a process without a currentdb gets the plans",
                shown("deadlocks") == [DB_A, DB_B], found.get("available plans for deadlocks"))

        deep_frame = frame(T, DB_A, "hp_lock_deep")
        T.events([blocking_event(report(mine(61, DB_A, [deep_frame], "deep"), process(62)))])
        found, out = T.run(DAY)
        rows = found.get("available plans for blocking", [])
        R.check(G, "a plan that is not XML keeps its numbers", len(rows) == 1
                and rows[0]["execution_count"] == 1
                and "cannot be shown as XML" in rows[0]["query_plan"], (rows, out[-600:]))

        missing = ("0x02" + "1" * 86, 0, -1)
        T.events([
            blocking_event(report(mine(61, DB_A, [missing], "gone"), process(62))),
            deadlock_event(mine(51, DB_A, [missing], "gone"))])
        found, out = T.run(DAY)
        for kind in ("blocking", "deadlock"):
            R.check(G, "the message says what was looked for (%s)" % kind,
                    "no cached plans with execution statistics found for %s queries" % kind in out,
                    out[-600:])
    finally:
        for db in (DB_A, DB_B):
            T.sql("DROP DATABASE IF EXISTS %s;" % db, "master")


def schema_change_tests(T, R):
    """An open schema change: the plan of an UPDATE and the name of a procedure wait for its lock."""
    G = "Schema change"
    try:
        T.sql("CREATE DATABASE %s;" % DB_A, "master")
        T.sql("CREATE TABLE dbo.t (i integer NOT NULL PRIMARY KEY, z bigint NULL);\n"
              "INSERT dbo.t (i, z) SELECT TOP (1000) 1000 + ROW_NUMBER() OVER (ORDER BY (SELECT 1)), 1 "
              "FROM sys.all_columns AS c;\nSELECT i = NULLIF(t.i, 0) INTO dbo.u FROM dbo.t AS t;\n"
              "CREATE STATISTICS z ON dbo.t (z);\nGO\n"
              "CREATE PROCEDURE dbo.p AS SELECT 1;\nGO\n"
              "EXECUTE sys.sp_executesql N'UPDATE t SET t.z = o.n /*hp_change_update*/ "
              "FROM dbo.t AS t JOIN (SELECT i = u.i % 1000, n = SUM(u.i) FROM dbo.u AS u "
              "GROUP BY u.i % 1000) AS o ON o.i = t.i WHERE t.z > 0;';\n"
              "EXECUTE sys.sp_executesql N'SELECT n = COUNT_BIG(*) /*hp_change_select*/ "
              "FROM dbo.u AS t JOIN sys.all_columns AS c ON c.column_id = t.i - 1000;';", DB_A)
        ids = T.rows("SELECT d = DB_ID(), o = OBJECT_ID(N'dbo.p')", DB_A)[0]
        rpc = "\nProc [Database Id = %d Object Id = %d]    " % (ids["d"], ids["o"])
        update, select = frame(T, DB_A, "hp_change_update"), frame(T, DB_A, "hp_change_select")

        def mine(spid, a_frame, text):
            return process(spid, db=DB_A, dbid=ids["d"], frames=[a_frame], text=text, resource="KEY: 201:1")

        T.events([
            blocking_event(report(mine(61, update, "the update"), process(62)),
                           report(mine(63, select, "the select"), process(64)),
                           report(mine(65, select, rpc), process(66))),
            deadlock_event(mine(51, update, "the update"), mine(52, select, rpc))])
        holder = threading.Thread(target=T.sql, args=(
            "BEGIN TRANSACTION;\nGO\nALTER TABLE dbo.t ADD y integer NULL;\nGO\n"
            "ALTER PROCEDURE dbo.p AS SELECT 2;\nGO\nWAITFOR DELAY '00:00:14'; /*hp_change_hold*/ ROLLBACK;", DB_A))
        holder.start()
        for _ in range(50):
            if T.rows("SELECT r.session_id FROM sys.dm_exec_requests AS r WHERE r.wait_type = N'WAITFOR' "
                      "AND r.database_id = DB_ID(N'%s')" % DB_A, "master"):
                break
            time.sleep(0.2)
        started = time.monotonic()
        # @@LOCK_TIMEOUT and the transaction are read after the run, in the same batch
        found, out = T.run(DAY + "; SELECT s = CONCAT('AFTER|', @@LOCK_TIMEOUT, '|', @@OPTIONS & 16384, "
                           "'|', @@TRANCOUNT, '|', XACT_STATE()); COMMIT",
                           "SET XACT_ABORT ON; SET LOCK_TIMEOUT 20000; BEGIN TRANSACTION;")
        took = time.monotonic() - started
        R.check(G, "the wait is short", took < 9, "%.1f s" % took)
        holder.join()
        R.check(G, "the run has no errors", not find_sql_errors(out), find_sql_errors(out)[:2])
        R.check(G, "the caller's settings and transaction stay", "AFTER|20000|16384|1|1" in out, out[-600:])
        R.check(G, "one message", out.count("could not be read") == 1, out[-600:])
        for kind in ("blocking", "deadlocks"):
            rows = found.get("available plans for " + kind, [])
            locked = [r for r in rows if "the update" in r["query_text"]]
            others = [r for r in rows if "the update" not in r["query_text"]]
            R.check(G, "the row of the locked plan stays, without its plan (%s)" % kind,
                    len(locked) == 1 and locked[0]["query_plan"] is None
                    and locked[0]["execution_count"] == 1, locked)
            R.check(G, "the other plans are there (%s)" % kind,
                    others and all("ShowPlanXML" in (r["query_plan"] or "") for r in others), others)
            R.check(G, "a locked procedure keeps its ids (%s)" % kind,
                    any("Object Id = %d" % ids["o"] in r["query_text"] for r in others), others)

        found, out = T.run(DAY)
        texts = [r["query_text"] for kind in (BLOCKS, "available plans for blocking") for r in found.get(kind, [])]
        R.check(G, "no lock: a procedure that is only blocked shows its name",
                sum("dbo.p" in t for t in texts) == 2 and not any("Proc [" in t for t in texts), texts)
        rows = found.get("available plans for deadlocks", [])
        R.check(G, "no lock: every plan, the name, and no message",
                len(rows) == 2 and all("ShowPlanXML" in (r["query_plan"] or "") for r in rows)
                and any("dbo.p" in r["query_text"] for r in rows) and "could not be read" not in out,
                (rows, out[-300:]))
    finally:
        T.sql("DROP DATABASE IF EXISTS %s;" % DB_A, "master")


def end_mark_ok(rows):
    """Every text has no ?> left before the end mark, shows ? > for it, and there is at least one."""
    texts = [str(r.get("query_text")) for r in rows if "hp_end" in str(r.get("query_text"))]
    return bool(texts) and all(t.count("?>") == 1 and t.endswith("?>") and "? >>" in t for t in texts)


def xml_end_mark_tests(T, R):
    G = "?> in a query text"
    text = "SELECT /*hp_end_mark ?> ?>>*/ COUNT_BIG(*) FROM dbo.hp_events AS e;"
    T.sql("EXECUTE sys.sp_executesql N'%s';" % text)
    T.sql("CREATE PROCEDURE dbo.[hp_end?>>] AS SELECT 1;")
    ids = T.rows("SELECT d = DB_ID(), o = OBJECT_ID(N'dbo.[hp_end?>>]')")[0]
    rpc = "\nProc [Database Id = %d Object Id = %d]    " % (ids["d"], ids["o"])
    frames = [frame(T, DATABASE, "hp_end_mark")]

    def mine(spid, body):
        return process(spid, db=DATABASE, dbid=ids["d"], frames=frames, text=body,
                       resource="KEY: 201:1")

    T.events([
        blocking_event(report(mine(61, text), mine(62, rpc))),
        deadlock_event(mine(51, text), mine(52, rpc)),
        plain_event("wait_info", "2026-11-10T01:00:00",
                    {"wait_type": (1, "LCK_M_S"), "duration": 60000, "signal_duration": 0,
                     "wait_resource": "0x0"}, {"session_id": 61, "sql_text": text})])
    for parameters in (DAY, DAY.replace("'locking'", "'waits'")):
        found, out = T.run(parameters)
        R.check(G, "the run has no errors", not find_sql_errors(out), find_sql_errors(out)[:2])
        kinds = ((BLOCKS, DEADLOCKS, "available plans for blocking", "available plans for deadlocks")
                 if parameters == DAY else ("queries with significant waits",))
        for kind in kinds:
            R.check(G, kind, end_mark_ok(found.get(kind, [])), found.get(kind))
        if parameters == DAY:
            for kind in (BLOCKS, DEADLOCKS):
                names = [r["query_text"] for r in found.get(kind, []) if "Proc [" not in r["query_text"]]
                R.check(G, "a procedure name with ?> (%s)" % kind,
                        any("dbo.hp_end? >>" in t for t in names), found.get(kind))

    T.sql("DROP TABLE IF EXISTS dbo.hp_end_Blocking, dbo.hp_end_Deadlocks, "
          "dbo.hp_end_SignificantWaits;")
    for what in ("locking", "waits"):
        out = T.sql("EXECUTE dbo.sp_HealthParser %s, @log_to_table = 1, @log_database_name = N'%s', "
                    "@log_table_name_prefix = 'hp_end', @log_retention_days = 3650;"
                    % (DAY.replace("'locking'", "'%s'" % what), DATABASE))
        R.check(G, "the logging run has no errors (%s)" % what, not find_sql_errors(out),
                find_sql_errors(out)[:2])
    for table in ("Blocking", "Deadlocks", "SignificantWaits"):
        rows = T.rows("SELECT query_text = CONVERT(nvarchar(max), x.query_text) "
                      "FROM dbo.hp_end_%s AS x" % table)
        R.check(G, "logged " + table, end_mark_ok(rows), rows)


def nested_text_tests(T, R):
    """The input buffer is the text of the outermost statement only."""
    G = "NestedText"
    batch = "EXECUTE dbo.hp_outer /*hp_nest_batch*/;"
    try:
        T.sql("CREATE DATABASE %s;" % DB_A, "master")
        T.sql("CREATE TABLE dbo.t (i integer NOT NULL); INSERT dbo.t VALUES (1);", DB_A)
        T.sql("CREATE PROCEDURE dbo.hp_inner AS SELECT /*hp_nest_first*/ i = 1; "
              "SELECT /*hp_nest_inner*/ c = COUNT_BIG(*) FROM dbo.t AS t; SELECT /*hp_nest_third*/ i = 3;\nGO\n"
              "CREATE PROCEDURE dbo.hp_outer AS SELECT /*hp_nest_outer*/ c = COUNT_BIG(*) FROM dbo.t AS t; "
              "EXECUTE dbo.hp_inner;", DB_A)
        dbid = T.rows("SELECT a = DB_ID(N'%s')" % DB_A, "master")[0]["a"]
        plain = "0x02" + "1" * 86, 0, -1

        def mine(spid, frames):
            return process(spid, db=DB_A, dbid=dbid, frames=frames, text=batch, resource="KEY: 201:1")

        # Work in another database can empty the plan cache, so cache the plans again then
        for _ in range(8):
            T.sql(batch, DB_A)
            rows = T.rows(
                "SELECT h = CONVERT(varchar(130), qs.sql_handle, 1), s = qs.statement_start_offset, "
                "e = qs.statement_end_offset, x = SUBSTRING(st.text, qs.statement_start_offset / 2 + 1, 40) "
                "FROM sys.dm_exec_query_stats AS qs CROSS APPLY sys.dm_exec_sql_text(qs.sql_handle) AS st "
                "WHERE st.text LIKE N'%hp[_]nest[_]%' AND st.objectid IS NOT NULL", DB_A)
            cached = {m: (r["h"], r["s"], r["e"]) for m in ("inner", "outer") for r in rows
                      if "hp_nest_" + m in r["x"]}
            if len(cached) < 2:
                continue
            inner, outer = cached["inner"], cached["outer"]
            T.events([blocking_event(report(mine(61, [inner, plain]), mine(62, [outer]))),
                      deadlock_event(mine(51, [inner, plain]), mine(52, [outer]))])
            found, out = T.run(DAY)
            if all(len(found.get("available plans for " + k, [])) == 2 for k in ("blocking", "deadlocks")):
                break
        R.check(G, "no errors", not find_sql_errors(out), find_sql_errors(out)[:2])
        for kind in ("blocking", "deadlocks"):
            got = {(r["sql_handle"], r["statement_start_offset"]): r["query_text"]
                   for r in found.get("available plans for " + kind, [])}
            texts = sorted(got.values(), key=str)
            R.check(G, "an inner statement shows its own text only (%s)" % kind,
                    any("hp_nest_inner" in str(t) and "hp_nest_first" not in t and "hp_nest_third" not in t
                        and "hp_nest_batch" not in t for t in texts), texts)
            R.check(G, "the outermost frame keeps the input buffer (%s)" % kind,
                    len(texts) == 2 and sum("hp_nest_batch" in str(t) for t in texts) == 1, texts)
    finally:
        T.sql("DROP DATABASE IF EXISTS %s;" % DB_A, "master")
