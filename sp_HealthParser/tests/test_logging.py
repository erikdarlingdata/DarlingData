"""Log tables that the procedure did not make, or must keep."""

from run_tests import DATABASE, find_sql_errors

LONG_DB = "fix_dd_1276_" + "d" * 98
LONG_SCHEMA = "s" * 124
LONG_PREFIX = "p" * 101


def log(T, prefix, extra="", database=DATABASE, schema="dbo"):
    return T.sql("EXECUTE dbo.sp_HealthParser @what_to_check = 'disk', @log_to_table = 1, "
                 "@log_database_name = N'%s', @log_schema_name = N'%s', "
                 "@log_table_name_prefix = N'%s'%s;" % (database, schema, prefix, extra))


def scheduler_issues_table_tests(T, R):
    G = "SchedulerIssuesTable"
    table = "dbo.HP_SchedulerIssues"

    def state():
        return T.rows("SELECT id = OBJECT_ID(N'%s'), row_count = (SELECT COUNT_BIG(*) FROM %s), "
                      "is_new = SIGN(COL_LENGTH(N'%s', N'sql_cpu_utilization'))"
                      % (table, table, table))[0]

    T.events([])
    log(T, "HP")
    T.sql("ALTER TABLE %s ADD scheduler_id integer NULL;\nGO\n"
          "INSERT %s (scheduler_id) VALUES (1);" % (table, table))
    before = state()
    out = log(T, "HP")
    R.check(G, "a current table with an added scheduler_id column keeps its row",
            state() == before and before["row_count"] == 1 and "Level 11" not in out,
            (before, state(), out[-300:]))

    old = ("DROP TABLE %s;\nCREATE TABLE %s (id bigint IDENTITY, collection_time datetime2(7) NOT NULL "
           "DEFAULT SYSDATETIME(), event_time datetime2(7) NULL, scheduler_id integer NULL, cpu_id integer NULL, "
           "status nvarchar(256) NULL, is_online bit NULL, is_runnable bit NULL, is_running bit NULL, "
           "non_yielding_time_ms bigint NULL, thread_quantum_ms bigint NULL, "
           "PRIMARY KEY CLUSTERED (collection_time, id));" % (table, table))
    T.sql(old)
    out = log(T, "HP")
    R.check(G, "an empty table with the old layout is made again",
            state()["is_new"] == 1 and "Level 11" not in out, (state(), out[-300:]))

    T.sql(old + "\nGO\nINSERT %s (collection_time, scheduler_id) VALUES ('20200101', 1);" % table)
    before = state()
    out = log(T, "HP")
    R.check(G, "a table with the old layout and rows stays, and the run stops",
            state() == before and before["row_count"] == 1 and "Level 11" in out,
            (before, state(), out[-300:]))


def foreign_log_table_tests(T, R):
    G = "ForeignLogTable"
    T.events([])
    T.sql("CREATE TABLE dbo.Orders_Blocking (id integer, note varchar(10), collection_time datetime2);\n"
          "INSERT dbo.Orders_Blocking VALUES (1, 'old', '20200101'), (2, 'new', SYSDATETIME());")
    out = log(T, "Orders")
    state = T.rows("SELECT row_count = COUNT_BIG(*), columns = (SELECT COUNT_BIG(*) FROM sys.columns AS c "
                   "WHERE c.object_id = OBJECT_ID(N'dbo.Orders_Blocking')), tables = (SELECT COUNT_BIG(*) "
                   "FROM sys.tables AS t WHERE t.name LIKE N'Orders[_]%') FROM dbo.Orders_Blocking")[0]
    R.check(G, "a table that is not a log table stops the run with nothing changed",
            state == {"row_count": 2, "columns": 3, "tables": 1} and "Level 11" in out,
            (state, out[-300:]))

    # A table from before event_time_utc and the pending task columns
    log(T, "Old")
    T.sql("ALTER TABLE dbo.Old_CPUTasks DROP COLUMN event_time_utc, pending_user_requests, pending_entry_points;\n"
          "ALTER TABLE dbo.Old_IOIssues DROP COLUMN event_time_utc;")
    out = log(T, "Old")
    state = T.rows("SELECT added = COUNT_BIG(*) FROM sys.columns AS c WHERE c.name IN (N'event_time_utc', "
                   "N'pending_user_requests', N'pending_entry_points') AND c.object_id IN "
                   "(OBJECT_ID(N'dbo.Old_CPUTasks'), OBJECT_ID(N'dbo.Old_IOIssues'))")
    R.check(G, "an older log table gets its new columns",
            state == [{"added": 4}] and not find_sql_errors(out), (state, out[-300:]))


def long_log_name_tests(T, R):
    """The retention batch is longer than 4,000 characters with long names."""
    G = "LongLogNames"
    drop = "IF DB_ID(N'%s') IS NOT NULL DROP DATABASE %s;" % (LONG_DB, LONG_DB)
    T.sql(drop + "\nGO\nCREATE DATABASE %s COLLATE Latin1_General_100_BIN2;" % LONG_DB, "master")
    try:
        T.events([])
        out = log(T, LONG_PREFIX, database=LONG_DB, schema=LONG_SCHEMA)
        table = "%s.%s_Deadlocks" % (LONG_SCHEMA, LONG_PREFIX)
        out += T.sql("INSERT %s (collection_time) VALUES ('20200101'), (DATEADD(DAY, -1, SYSDATETIME()));"
                     % table, LONG_DB)
        out += log(T, LONG_PREFIX, database=LONG_DB, schema=LONG_SCHEMA)
        left = T.rows("SELECT n = COUNT_BIG(*), oldest = MIN(YEAR(d.collection_time)) FROM %s AS d"
                      % table, LONG_DB)
        R.check(G, "retention deletes only the old row of the last table",
                left and left[0]["n"] == 1 and left[0]["oldest"] > 2020 and "Level 1" not in out,
                (left, out[-400:]))
    finally:
        T.sql(drop, "master")
