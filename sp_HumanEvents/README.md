<img src="https://erikdarling.com/wp-content/uploads/2025/08/darling-data-logo_RGB.jpg" width="300px" />

# Human Events Toolkit

This directory contains two stored procedures for managing and analyzing Extended Events in SQL Server:

- **[sp_HumanEvents](#sp_humanevents)**: Makes extended events easy to use for common scenarios
- **[sp_HumanEventsBlockViewer](#sp_humaneventsblockviewer)**: Analyzes blocked process reports

## Table of Contents

- [sp_HumanEvents](#sp_humanevents)
  - [Overview](#overview)
  - [Warning](#warning)
  - [Install with sqlcmd](#install-with-sqlcmd)
  - [Parameters](#parameters)
  - [Usage Examples](#usage-examples)
  - [Resources](#resources)
- [sp_HumanEventsBlockViewer](#sp_humaneventsblockviewer)
  - [Overview](#overview-1)
  - [Setup](#setup)
  - [Parameters](#parameters-1)
  - [Usage Examples](#usage-examples-1)

---

## sp_HumanEvents

### Overview

Extended Events are hard. You don't know which ones to use, when to use them, or how to get useful information out of them.

This procedure is designed to make them easier for you, by creating event sessions to help you troubleshoot common scenarios:
* Blocking: blocked process report
* Query performance: query execution metrics and actual execution plans
* Compiles: catch query compilations
* Recompiles: catch query recompilations
* Wait Stats: server wait stats, broken down by query and database

The default behavior is to run a session for a set period of time to capture information, but you can also set sessions up to log data to permanent tables.

Requires SQL Server 2012 SP4 or newer (the query_hash_signed action must exist). The blocking event needs the blocked process threshold option set.

### Warning

Misuse of this procedure can harm performance. Be very careful about introducing observer overhead, especially when gathering query plans. Be even more careful when setting up permanent sessions!

### Install with sqlcmd

You can install both procedures (sp_HumanEvents and sp_HumanEventsBlockViewer) with sqlcmd instead of opening the .sql files. The target database must already exist. Run this from this folder:

```
sqlcmd -S {sql-server} -i install-human-events.sql -v TargetDB="{target-database}" -C
```

Add your own login options, such as -E for Windows authentication. The -C option trusts the server certificate.

### Parameters

|       parameter        |   data_type    |                                         description                                          |                                                    valid_inputs                                                     |                    defaults                     |
|------------------------|----------------|----------------------------------------------------------------------------------------------|---------------------------------------------------------------------------------------------------------------------|-------------------------------------------------|
| @event_type            | sysname        | used to pick which session you want to run. Statements that compile on every run because of OPTION (RECOMPILE) are in "recompiles", not in "compiles"                                                   | "blocking", "query", "waits", "recompiles", "compiles" and certain variations on those words                        | "query"                                         |
| @query_duration_ms     | decimal        | (>=) used to set a minimum query duration (milliseconds) to collect data for; 0 removes the floor and collects every duration | a decimal; fractional milliseconds allowed (e.g. 0.5 = 500 microseconds), 0 captures all durations | 500 (ms)                                        |
| @query_sort_order      | nvarchar       | when you use the "query" event, lets you choose which metrics to sort results by. "memory" needs actual plans, so with @skip_plans = 1 the results are sorted by cpu. An unknown value sorts by cpu | "cpu", "reads", "writes", "duration", "memory", or "spills" (any of which you can prefix with "avg" to sort by averages, e.g. "avg cpu"), or "event_time" | "cpu"                                           |
| @skip_plans            | bit            | when you use the "query" event, lets you skip collecting actual execution plans              |1 or 0                                                                                                               | 0                                               |
| @keep_prepare_rpc      | bit            | when you use the "query" event, adds a result set of the prepared-statement RPC calls (sp_prepare, sp_prepexec, sp_execute, sp_unprepare, the sp_cursor procedures, and sp_describe_undeclared_parameters) that are normally filtered out. Lower @query_duration_ms (to 0 or a fractional value) to get rows back. Shows whether a driver is preparing and reusing statements, e.g. pyodbc's fast_executemany | 1 or 0 | 0                                               |
| @blocking_duration_ms  | integer        | (>=) used to set a minimum blocking duration to collect data for                             | an integer                                                                                                          | 500 (ms)                                        |
| @wait_type             | nvarchar       | (inclusive) filter to only specific wait types. THREADPOOL, ASYNC_NETWORK_IO, and the HT hash waits are also taken under those names                                               | a single wait type, or a CSV list of wait types                                                                     | "all", which uses a list of "interesting" waits |
| @wait_duration_ms      | integer        | (>=) used to set a minimum time per wait to collect data for                                 | an integer                                                                                                          | 10 (ms)                                         |
| @client_app_name       | sysname        | (inclusive) filter to only specific app names                                                | a stringy thing                                                                                                     | intentionally left blank                        |
| @client_hostname       | sysname        | (inclusive) filter to only specific host names                                               | a stringy thing                                                                                                     | intentionally left blank                        |
| @database_name         | sysname        | (inclusive) filter to only specific databases                                                | a stringy thing                                                                                                     | intentionally left blank                        |
| @session_id            | nvarchar       | (inclusive) filter to only a specific session id, or a sample of session ids                 | an integer, or "sample" to sample a workload                                                                        | intentionally left blank                        |
| @sample_divisor        | integer        | the divisor for session ids when sampling a workload, e.g. SPID % 5                          | an integer                                                                                                          | 5                                               |
| @username              | sysname        | (inclusive) filter to only a specific user                                                   | a stringy thing                                                                                                     | intentionally left blank                        |
| @object_name           | sysname        | (inclusive) to only filter to a specific object name. With the query event, only statements inside that procedure or trigger are returned. With compiles, a sample keeps only that object's parameterization rows; a logging session logs those of every object. Brackets are fine, and a name that has a dot in it needs them. A schema in the name is only used with blocking events. With the blocking event, also pass @database_name. A blocking sample matches table, key, page and row lock waits; a logging session collects table-level (OBJECT) lock waits only. It does not apply to waits | a stringy thing                                                                                                     | intentionally left blank                        |
| @object_schema         | sysname        | (inclusive) the schema of the object you want to filter to; only needed with blocking events | a stringy thing                                                                                                     | dbo                                             |
| @requested_memory_mb   | integer        | (>=) the memory grant a query must ask for to have data collected. A sample counts only the executions that asked for it. The logging views show the plans that asked for it, with the totals of all logged executions of those queries. It has no effect when @skip_plans = 1, and a warning says so                            | an integer                                                                                                          | 0                                               |
| @seconds_sample        | tinyint        | the duration in seconds to run the event session for                                         | an integer                                                                                                          | 10                                              |
| @gimme_danger          | bit            | keeps wait events with a duration of zero, which are dropped otherwise. It does not lower the @wait_duration_ms minimum, so also pass @wait_duration_ms = 0 to collect them. For logging, pass both when you create the session. It can add a lot of observer overhead on your system, so only use it for testing or if you accept that overhead. | 1 or 0                                                                                                              | 0                                               |
| @target_output         | sysname        | output target of the session being created; a logging run reads each session from its own target | "ring_buffer" or "event_file" (event_file not available for Azure SQL DB or Managed Instance)                       | "ring_buffer"                                   |
| @keep_alive            | bit            | creates a permanent session, either to watch live or log to a table from                     | 1 or 0                                                                                                              | 0                                               |
| @custom_name           | sysname        | if you want to custom name a permanent session                                               | a stringy thing                                                                                                     | intentionally left blank                        |
| @output_database_name  | sysname        | the database you want to log data to                                                         | a valid database name                                                                                               | intentionally left blank                        |
| @output_schema_name    | sysname        | the schema you want to log data to                                                           | a valid schema                                                                                                      | dbo                                             |
| @delete_retention_days | integer        | how many days of logged data you want to keep                                                | a POSITIVE integer                                                                                                  | 3 (days)                                        |
| @cleanup               | bit            | deletes all sessions, tables, and views that sp_HumanEvents made. requires output database and schema.                | 1 or 0                                                                                                              | 0                                               |
| @max_memory_kb         | bigint         | set a max ring buffer size to log data to. on Amazon RDS, at most 4096                       | an integer                                                                                                          | 102400                                          |
| @version               | varchar        | to make sure you have the most recent bits                                                   | none, output                                                                                                        | none, output                                    |
| @version_date          | datetime       | to make sure you have the most recent bits                                                   | none, output                                                                                                        | none, output                                    |
| @debug                 | bit            | use to print out dynamic SQL                                                                 | 1 or 0                                                                                                              | 0                                               |
| @help                  | bit            | well you're here so you figured this one out                                                 | 1 or 0                                                                                                              | 0                                               |

### Usage Examples

If you set up sessions to capture long term data, you'll need an agent job set up to poll them. You can find an example of that here: [sp_Human Events Agent Job Example.sql](sp_Human%20Events%20Agent%20Job%20Example.sql)

Here are some basic usage examples:

```sql
-- Basic execution to capture queries
EXECUTE dbo.sp_HumanEvents;

-- Capture blocking events for at least 1 second
EXECUTE dbo.sp_HumanEvents
    @event_type = 'blocking',
    @blocking_duration_ms = 1000;

-- Capture waits in a specific database
EXECUTE dbo.sp_HumanEvents
    @event_type = 'waits',
    @database_name = 'YourDatabase';

-- Diagnose whether a client driver is preparing and reusing statements
-- (e.g. pyodbc's fast_executemany). Adds a result set of the raw
-- sp_prepare/sp_prepexec/sp_execute RPC calls that are normally hidden.
EXECUTE dbo.sp_HumanEvents
    @event_type = 'query',
    @keep_prepare_rpc = 1,
    @query_duration_ms = 0;

-- Set up a permanent session for logging
EXECUTE dbo.sp_HumanEvents
    @event_type = 'query',
    @keep_alive = 1,
    @output_database_name = 'DBA',
    @output_schema_name = 'dbo';

-- Clean up all sessions and tables
EXECUTE dbo.sp_HumanEvents
    @cleanup = 1,
    @output_database_name = 'DBA',
    @output_schema_name = 'dbo';
```

One logging run per output database and schema is enough: it logs every `keeper_HumanEvents` session on the server, whatever its own `@event_type`, including sessions created after it started. A second run for the same database and schema creates its session if it was asked to, says that another run already logs there, and returns. The first run holds an application lock in the output database to do this. A run that was stopped by an Agent job or `KILL` has let go of it. A run that was cancelled in a client such as SSMS keeps it until that window is closed, although the same window can start the run again.

A logging run never ends, so it refuses to start inside a transaction.

A call that names an output database stops with an error, before it changes any session, when that database is not online, when it is read-only, or when the login can't get into it. `@cleanup = 1` does not check this.

A logging run starts keeper sessions that are stopped, for example after a restart of SQL Server. That needs `ALTER ANY EVENT SESSION`, or `ALTER ANY EVENT SESSION ENABLE` on SQL Server 2022 and later (in Azure SQL Database, `ALTER ANY DATABASE EVENT SESSION`). Without it, the run says once for each stopped session that nothing is logged from it.

If you drop a log table while its session is still there, a logging run says so and makes the table again. To stop logging a session, drop the session first. If you drop the table at the moment that the run writes to it, the run ends with error 208. If a view or another object takes the name of the table, the run says so once, leaves that object alone and logs the other sessions.

`sp_HumanEvents` only drops sessions, tables and views whose names have a form that it makes: `HumanEvents_<event type>_<guid>_<session id>`, `keeper_HumanEvents_<event type>` with or without `_<custom name>`, and the fixed names of its views. A session of yours such as `HumanEvents_Audit` stays, also with `@cleanup = 1`. A logging run stops with an error, and leaves the table alone, if a table with the name of a log table does not have the columns of one.

`@delete_retention_days` only reaches the tables of sessions that exist. The table of a dropped session keeps its rows. `@cleanup = 1` leaves the .xel files of `event_file` sessions on disk, and a new session with the same name logs their events again. If a run is writing to a table at the moment that `@cleanup = 1` drops it, the run ends with error 208. Start it again. `@custom_name` can't be `parameterization`.

In a sample of compiles or recompiles, totals are for one module and one statement text. `object_name` has the schema too, such as `dbo.Refresh`, so two procedures with one name in different schemas have their own rows. The log tables and views of compiles have the name without the schema. So does a sample on a build without the `sql_statement_post_compile` event.

A blocking sample returns one row for each transaction, blocking pair, side (blocked or blocking) and lock resource, with the newest report of that wait.

* `contentious_object` has the name of the table for table (OBJECT) and key lock waits. On SQL Server 2019 and later, it also has the name for page and heap row (RID) lock waits. Other waits show "Unresolved".
* With optimized locking (SQL Server 2025 and Azure SQL Database), `wait_resource` starts with `XACT:` and has the key or row after it. Blocked updates and deletes wait for an `S` lock on the transaction, so `lock_mode` shows `S` for them. That is what SQL Server reports.
* With `@object_name`, a key, page or row lock wait whose table can't be looked up stays in the result, marked "Unresolved", because it can be on that table. A message says so.
* For a remote procedure call, `query_text` is the name of the procedure. When the name can't be read, because of an open transaction that changed the procedure for example, it is the text of the input buffer with the ids, and a message counts the names that are missing.
* `client_option_1` and `client_option_2` list the SET options that are on.
* `last_transaction_started` and `last_transaction_completed` are NULL on blocking rows, because the report has no transaction times for the blocking process. `last_batch_started` and `last_batch_completed` are on both kinds of row.
* On a blocking row, `transaction_id` is the blocking process's own transaction, and NULL if the report does not have it.
* On a blocking row, `wait_resource`, `wait_time_ms` and `status` describe the blocking process itself. In a chain (A blocks B, B blocks C), the row for B blocking C shows what B waits on, not the lock that B holds. The lock that C waits for is on C's blocked row.
* The cached plan result can list one plan more than once, with the same totals, when statements that differ only in a literal share an auto-parameterized plan. Each row has its own query text. Do not add up the totals of rows with the same `sql_handle` and offsets.
* `@session_id`, `@username`, `@client_app_name` and `@client_hostname` do not apply to blocking, because a background task raises the blocked process report.

When logging blocking to a table, each blocking episode gets one row per process: the same spid, ecid, transaction, locked object, wait resource and side (blocked or blocking). The row holds the first report of the episode, and later reports raise its wait_time to the longest wait seen. If one transaction waits on two locks of one blocking process, the blocking process gets a row for each. `wait_resource` is NULL on both, so look in `blocked_process_report` to see which lock a row is about. On a blocking row in the log table, `transaction_id` is the transaction of the blocked process, not of the blocking one: later reports are matched on it.

When logging waits, the keeper session decides about waits with a duration of zero, not the logging call. A session made with `@wait_duration_ms = 0` and `@gimme_danger = 1` has them logged. One made with `@gimme_danger = 0` does not collect them. A session made with `@wait_duration_ms = 0` by an older version does not have this setting, so there `@gimme_danger` of the logging call decides. Create the session again to change that.

A log table of compiles or recompiles that was made on a build without the `sql_statement_post_compile` event gets the columns `compile_cpu_ms` and `compile_duration_ms` when logging runs on a build that has the event. Its older rows have NULL in them. Create a compiles session that was made on the old build again: it collects the old events, which are not logged on the new build.

Each logged row also has an event_time_utc column. The next logging run starts after the newest event_time_utc already in the table. This keeps the start point right when the clocks change for daylight saving time. A log table made by an older version gets the column on the next run. Rows logged before that have NULL in it, and the run starts after their newest event_time, converted to UTC with the current offset. A run never starts before the @delete_retention_days cutoff, so deleted rows are not logged again.

A logging run reads each keeper session from the target it has, so ring_buffer and event_file sessions can be logged by the same run. Events in an event_file session are logged once they are 10 seconds old.

A ring_buffer keeper session keeps at most 1,000 events, so it can lose events under load before the collector reads them. The collector says so once per session. For busy logging, create the session with `@target_output = 'event_file'`.

A one-shot sample with the ring_buffer target is limited by `@max_memory_kb`, not by a number of events. SQL Server returns about 4 MB of the buffer as XML, oldest events first, and the procedure warns when events are missing from the results. Use `@target_output = 'event_file'` or a shorter sample then.

A session drops an event that is bigger than one of its buffers, with either target. In a `query` sample that is usually an actual plan. The size is counted in bytes of memory, 2 for each character, so a plan of 1 million characters needs about 2 MB. SQL Server splits `@max_memory_kb` into buffers, more of them on servers with more CPUs: the default of 102400 gave buffers of 2.6 MB to 10 MB on our test servers. The procedure says so when an event was too big. The plans and memory grants of those events are missing, but the executions are still counted. Use a larger `@max_memory_kb` to get them.

In a `waits` sample, "total waits by query and database" has one row for each statement that waited, with its text. `line_number` and `query_hash_signed` tell the rows of one procedure apart when SQL Server no longer has the text.

A one-shot sample with the event_file target keeps at most 5 files of 1 GB (100 MB on Amazon RDS). When they are full, SQL Server removes the oldest file, and the procedure warns that the earliest events are missing.

A one-shot sample with the event_file target deletes its .xel files when it is done. Deleting them needs sysadmin, so for other logins the procedure says which files it left.

#### Amazon RDS for SQL Server

The procedure knows that it is on RDS when the server has an `rdsadmin` database.

* RDS limits memory. The ring buffer and the session use at most 4096 KB, even when `@max_memory_kb` is larger. A smaller value still counts.
* The session uses `MEMORY_PARTITION_MODE = NONE`, the only mode that RDS allows. An event can be at most 4 MB, and the buffer it has to fit in can be smaller. Sizes are bytes in memory, 2 for each character, so plans of about 1 million characters (2 MB) and up can be lost, and a larger `@max_memory_kb` does not help.
* A 4 MB ring buffer fills up fast. Use `@target_output = 'event_file'` on busy servers.
* event_file files go in the folder of the error log, 100 MB each, five at most per session. A one-shot sample that fills them warns that it lost its earliest events.
* No login on RDS can delete them. RDS removes them after a few days (`xe_file_retention`, at most 7).
* The login needs `ALTER ANY EVENT SESSION` and `VIEW SERVER STATE`.
* Extended Events on RDS need Enterprise, Standard or Developer edition.
* After a Multi-AZ failover, create or start your keeper sessions again by hand.

#### Query results

* One row is one query hash and plan hash in one database and one procedure or trigger.
* A statement can have a NULL plan: its plan is nested too deep for `xml` (a warning counts these), or it is slow only because of a trigger.
* A message counts the work of 1 ms or longer that had no query hash: cursor `OPEN` and `FETCH`, `CREATE INDEX`, `WAITFOR`, and RPC calls that timed out. It is not in the results.

#### Logging views

Logging also creates views over the log tables, in the output database and schema. Each keeper session has its own table, but there is one set of views, so each view reads one table:

* A view that already reads a table stays on that table while the table exists, also after a restart.
* Otherwise it reads the session without a `@custom_name` if there is one, and the first session by name if not.
* `HumanEvents_Queries` reads a session that collects plans, and `HumanEvents_Queries_np` one that does not (created with `@skip_plans = 1`). The two rules above apply to each of these two groups.
* `HumanEvents_Queries` shows statements that have no plan in the log too, with a NULL plan. If the session was made with `@requested_memory_mb`, it leaves them out: without the plan, the memory grant is unknown.

When an event type has more than one session, the collector prints which table the views read as it makes them. To move the views to another session, drop them and restart logging. Query the other sessions' tables directly.

The `logical_reads` and `physical_reads` columns of the queries log table, and the reads columns of both queries views (`total_logical_reads`, `avg_logical_reads`, `total_physical_reads`, `avg_physical_reads`), are megabytes, not pages. The writes columns are megabytes too.

### Resources
* [YouTube playlist](https://www.youtube.com/playlist?list=PLt4QZ-7lfQifgpvqsa21WLt-u2tZlyoC_)
* [Blog post](https://www.erikdarling.com/sp_humanevents/)

---

## sp_HumanEventsBlockViewer

### Overview

This was originally a companion script to analyze the blocked process report Extended Event created by sp_HumanEvents, but has since turned into its own monster.

It will work on any Extended Event that captures the blocked process report. If you need to set that up, run the next two pieces of code.

The system_health Extended Event works, but its blocked process report is much less comprehensive than the real thing. I do not allow logging to a table from system_health, because the set of columns and available data is too incomplete, and I don't want to juggle multiple table definitions. With system_health, only reports with another session as the blocker, or with no blocker and a lock wait, are returned, and a message says how many were left out. Its reports have no transaction times, so `last_transaction_started` and `last_transaction_completed` are NULL. For ad hoc text, only plans that were compiled in the database of the report are listed, because other databases can have the same text.

With a full blocked process report, `last_transaction_started` is NULL on blocking rows and `last_transaction_completed` is NULL on all rows, because the report has only batch times there.

A page or row (RID) lock has only a page number in the report, and the page can belong to another table by the time you run the procedure. The name of the table is used when the blocked statement has that name in it. If not, `contentious_object` looks like `Unresolved: page lock, owner at the time of the run: dbo.t, database: d`, and `@object_name` does not filter the row out. A message says so.

With other sources, the list of blocking has two rows, one for each side, from the newest report of each wait and blocker. A wait that has several blockers in turn has a pair of rows for each. On a blocking row, `transaction_id` is the blocker's own transaction, and NULL if the report does not have it.

Reading a session needs VIEW SERVER STATE (VIEW SERVER PERFORMANCE STATE is enough on SQL Server 2022 and later), or VIEW DATABASE STATE on Azure SQL Database. SQL Server returns about 4 MB of a ring buffer, oldest events first; the procedure warns when the newest events are missing, and an event_file target avoids that.

A full ring buffer removes its oldest events. The procedure warns when the time window starts before the oldest event that is left, or, for a logging run, when events may have been removed before they were logged. It also warns when the ring buffer dropped events. An event that can't be converted to XML, such as a query plan with more than 128 levels, is skipped, and a message says how many were.

If you leave @target_type NULL, the event_file target is read if the session has one, and the ring_buffer target if not. This is also true for system_health. Event files in Azure Blob Storage are found by the start of their name: a session with the file name `https://.../blocking.xel` reads every blob that starts with `https://.../blocking_0_`. The credential for the container has to exist.

Reading a table with `@target_type = 'table'` needs only SELECT on it, and two parts of the results need more:

* The execution plans need VIEW SERVER STATE (VIEW SERVER PERFORMANCE STATE on SQL Server 2022 and later). On Azure SQL Database they need VIEW DATABASE STATE, or the `##MS_ServerStateReader##` server role on Basic, S0, S1 and elastic pools. Without it, a message says that the plans were left out, and the findings are still returned.
* Object names, and so `@object_name`, need metadata access in the databases with the blocking: a user with VIEW DEFINITION in each one, or CONNECT ANY DATABASE and VIEW ANY DEFINITION. When `@object_name` leaves rows out because a name could not be read, a message says how many rows and in which databases. This is the same when you read a session. Names for page and row locks (SQL Server 2019 and later) also need VIEW DATABASE STATE.

### Setup

Enable the blocked process report:
```sql
EXECUTE sys.sp_configure
    N'show advanced options',
    1;
RECONFIGURE;
GO

EXECUTE sys.sp_configure
    N'blocked process threshold',
    5; --Seconds
RECONFIGURE;
GO
```

On Amazon RDS, `sp_configure` is not allowed. Set `blocked process threshold (s)` in the DB parameter group instead.

While the threshold is 0, no new reports are made, but a session can still have older ones. They are shown, with a message about the threshold. If there are none in the time range, or with `@log_to_table = 1`, the run stops with an error that has the setup commands.

Set up the Extended Event:
```sql
CREATE EVENT SESSION 
    blocked_process_report
ON SERVER
    ADD EVENT 
        sqlserver.blocked_process_report
    ADD TARGET 
        package0.event_file
    (
        SET filename = N'bpr'
    )
WITH
(
    MAX_MEMORY = 4096KB,
    EVENT_RETENTION_MODE = ALLOW_SINGLE_EVENT_LOSS,
    MAX_DISPATCH_LATENCY = 5 SECONDS,
    MAX_EVENT_SIZE = 0KB,
    MEMORY_PARTITION_MODE = NONE,
    TRACK_CAUSALITY = OFF,
    STARTUP_STATE = ON
);

ALTER EVENT SESSION
    blocked_process_report
ON SERVER 
    STATE = START;
```

The setup session above does not work in Azure SQL Database as written. There, create it ON DATABASE instead of ON SERVER, with a ring_buffer target.

### Parameters

| parameter_name        | data_type |                   description                      |                              valid_inputs                                                        |              defaults              |
|-----------------------|-----------|----------------------------------------------------|--------------------------------------------------------------------------------------------------|------------------------------------|
| @session_name         | sysname   | name of the extended event session to pull from    | extended event session name capturing sqlserver.blocked_process_report, system_health also works | keeper_HumanEvents_blocking        |
| @target_type          | sysname   | target type of the extended event session (ring_buffer, event_file) or 'table' to read from a table. NULL detects it from the session | event_file or ring_buffer or table                                                               | NULL                               |
| @start_date           | datetime2 | filter by date, in server local time               | a reasonable date                                                                                | NULL; will shortcut to last 7 days |
| @end_date             | datetime2 | filter by date, in server local time; alone, the 7 days before it | a reasonable date                                                                                | NULL                               |
| @database_name        | sysname   | filter by database name                            | a database name. A name not on this server gives a warning and matches only reports recorded under that name                                                            | NULL                               |
| @object_name          | sysname   | filter by schema.table (ignored for system_health; keeps page and row locks whose table is not sure). Needs metadata access (VIEW DEFINITION) in the databases with the blocking | a schema-prefixed table name                                                                     | NULL                               |
| @target_database      | sysname   | database containing the table with BPR data        | a valid database name                                                                            | NULL                               |
| @target_schema        | sysname   | schema of the table containing blocked process report data                                | a schema in the target database                                                                              | NULL                               |
| @target_table         | sysname   | table containing blocked process report data                                         | a table in the target schema                                                                               | NULL                               |
| @target_column        | sysname   | column containing blocked process report XML                         | an XML column containing blocked process report data                                             | NULL                               |
| @timestamp_column     | sysname   | column containing UTC timestamp for filtering (optional). MUST be stored in UTC — @start_date and @end_date are shifted to UTC internally to match the XML @timestamp attribute, and the same UTC-shifted values are used for this column filter. A column in local time will be filtered against the wrong window. | a datetime / datetime2 / datetimeoffset column storing UTC timestamps                            | NULL                               |
| @log_to_table         | bit       | enable logging to permanent tables instead of returning results | 0 or 1                                                                                           | 0                                  |
| @log_database_name    | sysname   | database to store logging tables                   | a valid database name                                                                            | NULL (current database)            |
| @log_schema_name      | sysname   | schema to store logging tables                     | a valid schema name                                                                              | NULL (dbo)                         |
| @log_table_name_prefix| sysname   | prefix for all logging tables                      | a valid table name prefix                                                                        | 'HumanEventsBlockViewer'           |
| @log_retention_days   | integer   | Number of days to keep logs, 0 = keep indefinitely | a positive integer, or 0 to keep logs indefinitely                                                                              | 30                                 |
| @max_blocking_events  | integer   | maximum blocking events to analyze, 0 = unlimited  | 0 to 2147483647 (0 = unlimited)                                                                  | 5000                               |
| @skip_execution_plans | bit       | skip gathering and returning the execution plans result set and jump straight to the findings rollup | 0 or 1                                                                                           | 0                                  |
| @help                 | bit       | how you got here                                   | 0 or 1                                                                                           | 0                                  |
| @debug                | bit       | dumps raw temp table contents                      | 0 or 1                                                                                           | 0                                  |
| @version              | varchar   | OUTPUT; for support                                | none; OUTPUT                                                                                     | none; OUTPUT                       |
| @version_date         | datetime  | OUTPUT; for support                                | none; OUTPUT                                                                                     | none; OUTPUT                       |

On SQL Server 2022 and later and Azure `@start_date`, `@end_date` and the times in the results get the UTC offset in effect on that date. Older versions do the same when they can read the time zone name from the Windows registry with `xp_regread`. With daylight saving turned off in Windows, today's offset is right for every date, and they use it. On Linux, or without permission for `xp_regread`, they use today's offset too, so a time on the other side of a daylight saving change can be an hour off. When that can matter for the dates you give, a message says so. These parameters take no UTC offset, so start an hour earlier and end an hour later to miss nothing.

When logging with @log_retention_days above 0, a run never reads blocking older than the retention period, so rows that the cleanup deleted are not logged again.

If a table with the name of a log table already exists and does not have the columns of one, the run stops with an error and changes nothing. Rename that table, or use another @log_table_name_prefix or @log_schema_name.

With `@log_to_table = 1`, a run only logs reports newer than the newest one in the table. To log more than one time window, log the oldest one first.

### Usage Examples

```sql
-- Basic usage: reads the default session, keeper_HumanEvents_blocking (sp_HumanEvents creates it with @event_type = 'blocking' and @keep_alive = 1)
EXECUTE dbo.sp_HumanEventsBlockViewer;

-- Read a different session, such as the blocked_process_report session from the Setup section above
EXECUTE dbo.sp_HumanEventsBlockViewer
    @session_name = N'blocked_process_report';

-- Filter by a specific database
EXECUTE dbo.sp_HumanEventsBlockViewer
    @database_name = 'YourDatabase';

-- Analyze blocking events for a specific time period
EXECUTE dbo.sp_HumanEventsBlockViewer
    @start_date = '2025-01-01 08:00',
    @end_date = '2025-01-01 17:00';

-- Log results to permanent tables
EXECUTE dbo.sp_HumanEventsBlockViewer
    @log_to_table = 1,
    @log_database_name = 'DBA',
    @log_schema_name = 'dbo';
```
