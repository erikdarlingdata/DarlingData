SET ANSI_NULLS ON;
SET ANSI_PADDING ON;
SET ANSI_WARNINGS ON;
SET ARITHABORT ON;
SET CONCAT_NULL_YIELDS_NULL ON;
SET QUOTED_IDENTIFIER ON;
SET NUMERIC_ROUNDABORT OFF;
SET IMPLICIT_TRANSACTIONS OFF;
SET STATISTICS TIME, IO OFF;
GO

/*
██╗  ██╗██╗   ██╗███╗   ███╗ █████╗ ███╗   ██╗
██║  ██║██║   ██║████╗ ████║██╔══██╗████╗  ██║
███████║██║   ██║██╔████╔██║███████║██╔██╗ ██║
██╔══██║██║   ██║██║╚██╔╝██║██╔══██║██║╚██╗██║
██║  ██║╚██████╔╝██║ ╚═╝ ██║██║  ██║██║ ╚████║
╚═╝  ╚═╝ ╚═════╝ ╚═╝     ╚═╝╚═╝  ╚═╝╚═╝  ╚═══╝

███████╗██╗   ██╗███████╗███╗   ██╗████████╗███████╗
██╔════╝██║   ██║██╔════╝████╗  ██║╚══██╔══╝██╔════╝
█████╗  ██║   ██║█████╗  ██╔██╗ ██║   ██║   ███████╗
██╔══╝  ╚██╗ ██╔╝██╔══╝  ██║╚██╗██║   ██║   ╚════██║
███████╗ ╚████╔╝ ███████╗██║ ╚████║   ██║   ███████║
╚══════╝  ╚═══╝  ╚══════╝╚═╝  ╚═══╝   ╚═╝   ╚══════╝

Copyright 2027 Darling Data, LLC
https://www.erikdarling.com/

For usage and licensing details, run:
EXECUTE sp_HumanEvents
    @help = 1;

For working through errors:
EXECUTE sp_HumanEvents
    @debug = 1;

For support, head over to GitHub:
https://code.erikdarling.com

*/

IF OBJECT_ID(N'dbo.sp_HumanEvents', N'P') IS NULL
   BEGIN
       EXECUTE (N'CREATE PROCEDURE dbo.sp_HumanEvents AS RETURN 138;');
   END;
GO

ALTER PROCEDURE
    dbo.sp_HumanEvents
(
    @event_type sysname = N'query',
    @query_duration_ms decimal(18,3) = 500,
    @query_sort_order nvarchar(20) = N'cpu',
    @skip_plans bit = 0,
    @keep_prepare_rpc bit = 0, /*adds a result set of the prepared-statement RPC calls (sp_prepare, sp_prepexec, sp_execute, sp_unprepare, sp_cursor, sp_describe_undeclared_parameters) the query_hash filter hides; helps diagnose driver batching like pyodbc fast_executemany. these RPCs run sub-millisecond, so seeing anything requires lowering @query_duration_ms to 0 or a fractional value; at the default of 500 the session filter drops them all*/
    @blocking_duration_ms integer = 500,
    @wait_type nvarchar(4000) = N'ALL',
    @wait_duration_ms integer = 10,
    @client_app_name sysname = N'',
    @client_hostname sysname = N'',
    @database_name sysname = N'',
    @session_id nvarchar(7) = N'',
    @sample_divisor integer = 5,
    @username sysname = N'',
    @object_name sysname = N'',
    @object_schema sysname = N'dbo',
    @requested_memory_mb integer = 0,
    @seconds_sample tinyint = 10,
    @gimme_danger bit = 0,
    @keep_alive bit = 0,
    @custom_name sysname = N'',
    @output_database_name sysname = N'',
    @output_schema_name sysname = N'dbo',
    @delete_retention_days integer = 3,
    @cleanup bit = 0,
    @max_memory_kb bigint = 102400,
    @target_output sysname = N'ring_buffer', /*output target for extended events: ring_buffer or event_file*/
    @version varchar(30) = NULL OUTPUT,
    @version_date datetime = NULL OUTPUT,
    @debug bit = 0,
    @help bit = 0
)
AS
BEGIN
SET STATISTICS XML OFF;
SET NOCOUNT ON;
SET XACT_ABORT ON;
/* with it on, the logging run never commits what it creates and inserts */
SET IMPLICIT_TRANSACTIONS OFF;
SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;
SET ROWCOUNT 0; /*a caller's SET ROWCOUNT would cut results without a message*/

SELECT
    @version = '8.0',
    @version_date = '20270101';

IF @help = 1
BEGIN
    /*Warnings, I guess*/
    SELECT [WARNING WARNING WARNING] =
        N'warning! achtung! peligro! chardonnay!' UNION ALL
    SELECT N'misuse of this procedure can harm performance' UNION ALL
    SELECT N'be very careful about introducing observer overhead, especially when gathering query plans' UNION ALL
    SELECT N'be even more careful when setting up permanent sessions!' UNION ALL
    SELECT N'for additional support: https://code.erikdarling.com' UNION ALL
    SELECT N'from your loving sql server consultant, erik darling: https://erikdarling.com';


    /*Introduction*/
    SELECT
        introduction = N'allow me to reintroduce myself' UNION ALL
    SELECT N'this can be used to start a time-limited extended event session to capture various things:' UNION ALL
    SELECT N'  * blocking' UNION ALL
    SELECT N'  * query performance and plans' UNION ALL
    SELECT N'  * compilations' UNION ALL
    SELECT N'  * recompilations' UNION ALL
    SELECT N'  * wait stats';


    /*Limitations*/
    SELECT
        limitations = N'frigid shortcomings' UNION ALL
    SELECT N'you need to be on at least SQL Server 2012 SP4 or higher to run this' UNION ALL
    SELECT REPLICATE(N'-', 100) UNION ALL
    SELECT N'if your version isn''t patched to where query_hash_signed is an available xe action, this won''t run' UNION ALL
    SELECT N'sp_HumanEvents is designed to make getting information from common extended events easier. with that in mind,' UNION ALL
    SELECT N'some of the customization is limited, and right now you can''t just choose your own adventure.' UNION ALL
    SELECT REPLICATE(N'-', 100) UNION ALL
    SELECT N'because i don''t want to create files, i''m using the ring buffer, which also has some pesky limitations.' UNION ALL
    SELECT N'https://techcommunity.microsoft.com/t5/sql-server-support/you-may-not-see-the-data-you-expect-in-extended-event-ring/ba-p/315838' UNION ALL
    SELECT REPLICATE(N'-', 100) UNION ALL
    SELECT N'in order to use the "blocking" session, you must enable the blocked process report' UNION ALL
    SELECT N'https://docs.microsoft.com/en-us/sql/database-engine/configure-windows/blocked-process-threshold-server-configuration-option';


    /*Usage*/
    SELECT
        parameter =
            ap.name,
        t.name,
        description =
            CASE ap.name
                WHEN N'@event_type' THEN N'used to pick which session you want to run. statements that compile on every run because of OPTION (RECOMPILE) are in "recompiles", not in "compiles"'
                WHEN N'@query_duration_ms' THEN N'(>=) used to set a minimum query duration (milliseconds) to collect data for; 0 removes the floor and collects every duration'
                WHEN N'@query_sort_order' THEN 'when you use the "query" event, lets you choose which metrics to sort results by. "memory" needs actual plans, so with @skip_plans = 1 the results are sorted by cpu. an unknown value sorts by cpu'
                WHEN N'@skip_plans' THEN 'when you use the "query" event, lets you skip collecting actual execution plans'
                WHEN N'@keep_prepare_rpc' THEN N'when you use the "query" event, adds a result set of the prepared-statement RPC calls (sp_prepare, sp_prepexec, sp_execute, sp_unprepare, the sp_cursor procedures, and sp_describe_undeclared_parameters) that are normally filtered out; the only reliable way to tell whether a client driver is preparing and reusing statements, e.g. pyodbc''s fast_executemany. these calls almost always finish in well under a millisecond, so you have to lower @query_duration_ms (to 0, or a fractional value like 0.1) to get any rows back; at the default of 500 the event session filters them out before they are ever collected'
                WHEN N'@blocking_duration_ms' THEN N'(>=) used to set a minimum blocking duration to collect data for'
                WHEN N'@wait_type' THEN N'(inclusive) filter to only specific wait types. THREADPOOL, ASYNC_NETWORK_IO, and the HT hash waits are also taken under those names'
                WHEN N'@wait_duration_ms' THEN N'(>=) used to set a minimum time per wait to collect data for'
                WHEN N'@client_app_name' THEN N'(inclusive) filter to only specific app names'
                WHEN N'@client_hostname' THEN N'(inclusive) filter to only specific host names'
                WHEN N'@database_name' THEN N'(inclusive) filter to only specific databases'
                WHEN N'@session_id' THEN N'(inclusive) filter to only a specific session id, or a sample of session ids'
                WHEN N'@sample_divisor' THEN N'the divisor for session ids when sampling a workload, e.g. SPID % 5'
                WHEN N'@username' THEN N'(inclusive) filter to only a specific user'
                WHEN N'@object_name' THEN N'(inclusive) to only filter to a specific object name. With the query event, only statements inside that procedure or trigger are returned. Brackets are fine. A schema in the name is only used with blocking events. It does not apply to waits'
                WHEN N'@object_schema' THEN N'(inclusive) the schema of the object you want to filter to; only needed with blocking events'
                WHEN N'@requested_memory_mb' THEN N'(>=) the memory grant a query must ask for to have data collected. a sample counts only the executions that asked for it. the logging views show the plans that asked for it, with the totals of all logged executions of those queries. has no effect when @skip_plans = 1, and a warning says so'
                WHEN N'@seconds_sample' THEN N'the duration in seconds to run the event session for'
                WHEN N'@gimme_danger' THEN N'keeps wait events with a duration of zero, which are dropped otherwise. it does not lower the @wait_duration_ms minimum, so also pass @wait_duration_ms = 0 to collect them. for logging, pass both when you create the session. it can add a lot of observer overhead on your system, so only use it for testing or if you accept that overhead.'
                WHEN N'@debug' THEN N'use to print out dynamic SQL'
                WHEN N'@keep_alive' THEN N'creates a permanent session, either to watch live or log to a table from'
                WHEN N'@custom_name' THEN N'if you want to custom name a permanent session'
                WHEN N'@output_database_name' THEN N'the database you want to log data to'
                WHEN N'@output_schema_name' THEN N'the schema you want to log data to'
                WHEN N'@delete_retention_days' THEN N'how many days of logged data you want to keep'
                WHEN N'@cleanup' THEN N'deletes all sessions, tables, and views that sp_HumanEvents made. requires output database and schema.'
                WHEN N'@max_memory_kb' THEN N'set a max ring buffer size to log data to. on Amazon RDS, at most 4096'
                WHEN N'@target_output' THEN N'choose between ring_buffer or event_file (not available for Azure SQL DB or Managed Instance) for the session being created; a logging run reads each session from its own target'
                WHEN N'@help' THEN N'well you''re here so you figured this one out'
                WHEN N'@version' THEN N'to make sure you have the most recent bits'
                WHEN N'@version_date' THEN N'to make sure you have the most recent bits'
                ELSE N'????'
            END,
        valid_inputs =
           CASE ap.name
               WHEN N'@event_type' THEN N'"blocking", "query", "waits", "recompiles", "compiles" and certain variations on those words'
               WHEN N'@query_duration_ms' THEN N'a decimal; fractional milliseconds allowed (e.g. 0.5 = 500 microseconds), 0 captures all durations'
               WHEN N'@query_sort_order' THEN '"cpu", "reads", "writes", "duration", "memory", or "spills" (any of which you can prefix with "avg" to sort by averages, e.g. "avg cpu"), or "event_time"'
               WHEN N'@skip_plans' THEN '1 or 0'
               WHEN N'@keep_prepare_rpc' THEN N'1 or 0'
               WHEN N'@blocking_duration_ms' THEN N'an integer'
               WHEN N'@wait_type' THEN N'a single wait type, or a CSV list of wait types'
               WHEN N'@wait_duration_ms' THEN N'an integer'
               WHEN N'@client_app_name' THEN N'a stringy thing'
               WHEN N'@client_hostname' THEN N'a stringy thing'
               WHEN N'@database_name' THEN N'a stringy thing'
               WHEN N'@session_id' THEN N'an integer, or "sample" to sample a workload'
               WHEN N'@sample_divisor' THEN N'an integer'
               WHEN N'@username' THEN N'a stringy thing'
               WHEN N'@object_name' THEN N'a stringy thing'
               WHEN N'@object_schema' THEN N'a stringy thing'
               WHEN N'@requested_memory_mb' THEN N'an integer'
               WHEN N'@seconds_sample' THEN N'a tiny integer'
               WHEN N'@gimme_danger' THEN N'1 or 0'
               WHEN N'@debug' THEN N'1 or 0'
               WHEN N'@keep_alive' THEN N'1 or 0'
               WHEN N'@custom_name' THEN N'a stringy thing'
               WHEN N'@output_database_name' THEN N'a valid database name'
               WHEN N'@output_schema_name' THEN N'a valid schema'
               WHEN N'@delete_retention_days' THEN N'a POSITIVE integer'
               WHEN N'@cleanup' THEN N'1 or 0'
               WHEN N'@max_memory_kb' THEN N'an integer'
               WHEN N'@target_output' THEN N'ring_buffer, event_file'
               WHEN N'@help' THEN N'1 or 0'
               WHEN N'@version' THEN N'none, output'
               WHEN N'@version_date' THEN N'none, output'
               ELSE N'????'
           END,
        defaults =
           CASE ap.name
               WHEN N'@event_type' THEN N'"query"'
               WHEN N'@query_duration_ms' THEN N'500 (ms)'
               WHEN N'@query_sort_order' THEN N'"cpu"'
               WHEN N'@skip_plans' THEN '0'
               WHEN N'@keep_prepare_rpc' THEN N'0'
               WHEN N'@blocking_duration_ms' THEN N'500 (ms)'
               WHEN N'@wait_type' THEN N'"all", which uses a list of "interesting" waits'
               WHEN N'@wait_duration_ms' THEN N'10 (ms)'
               WHEN N'@client_app_name' THEN N'intentionally left blank'
               WHEN N'@client_hostname' THEN N'intentionally left blank'
               WHEN N'@database_name' THEN N'intentionally left blank'
               WHEN N'@session_id' THEN N'intentionally left blank'
               WHEN N'@sample_divisor' THEN N'5'
               WHEN N'@username' THEN N'intentionally left blank'
               WHEN N'@object_name' THEN N'intentionally left blank'
               WHEN N'@object_schema' THEN N'dbo'
               WHEN N'@requested_memory_mb' THEN N'0'
               WHEN N'@seconds_sample' THEN N'10'
               WHEN N'@gimme_danger' THEN N'0'
               WHEN N'@keep_alive' THEN N'0'
               WHEN N'@custom_name' THEN N'intentionally left blank'
               WHEN N'@output_database_name' THEN N'intentionally left blank'
               WHEN N'@output_schema_name' THEN N'dbo'
               WHEN N'@delete_retention_days' THEN N'3 (days)'
               WHEN N'@debug' THEN N'0'
               WHEN N'@cleanup' THEN N'0'
               WHEN N'@max_memory_kb' THEN N'102400'
               WHEN N'@target_output' THEN N'ring_buffer'
               WHEN N'@help' THEN N'0'
               WHEN N'@version' THEN N'none, output'
               WHEN N'@version_date' THEN N'none, output'
               ELSE N'????'
           END
    FROM sys.all_parameters AS ap
    JOIN sys.all_objects AS o
      ON ap.object_id = o.object_id
    JOIN sys.types AS t
      ON  ap.system_type_id = t.system_type_id
      AND ap.user_type_id = t.user_type_id
    /* this procedure, not one with the same name in another schema */
    WHERE o.object_id = @@PROCID
    ORDER BY
        ap.parameter_id
    OPTION(RECOMPILE);


    /*Example calls*/
    SELECT
        example_calls = N'EXAMPLE CALLS' UNION ALL
    SELECT N'note that not all filters are compatible with all sessions' UNION ALL
    SELECT N'this is handled dynamically, but please don''t think you''re crazy if one "doesn''t work"' UNION ALL
    SELECT N'to capture all types of "completed" queries that have run for at least one second for 20 seconds from a specific database' UNION ALL
    SELECT REPLICATE(N'-', 100) UNION ALL
    SELECT N'EXECUTE dbo.sp_HumanEvents @event_type = ''query'', @query_duration_ms = 1000, @seconds_sample = 20, @database_name = ''YourMom'';' UNION ALL
    SELECT REPLICATE(N'-', 100) UNION ALL
    SELECT N'or that have asked for 1gb of memory' UNION ALL
    SELECT REPLICATE(N'-', 100) UNION ALL
    SELECT N'EXECUTE dbo.sp_HumanEvents @event_type = ''query'', @query_duration_ms = 1000, @seconds_sample = 20, @requested_memory_mb = 1024;' UNION ALL
    SELECT REPLICATE(N'-', 100) UNION ALL
    SELECT N'maybe you want to find unparameterized queries from a poorly written app' UNION ALL
    SELECT N'newer versions will use sql_statement_post_compile, older versions will use uncached_sql_batch_statistics and sql_statement_recompile' UNION ALL
    SELECT REPLICATE(N'-', 100) UNION ALL
    SELECT N'EXECUTE dbo.sp_HumanEvents @event_type = ''compilations'', @client_app_name = N''GL00SNIFЯ'', @session_id = ''sample'', @sample_divisor = 3;' UNION ALL
    SELECT REPLICATE(N'-', 100) UNION ALL
    SELECT N'perhaps you think queries recompiling are the cause of your problems!' UNION ALL
    SELECT REPLICATE(N'-', 100) UNION ALL
    SELECT N'EXECUTE dbo.sp_HumanEvents @event_type = ''recompilations'', @seconds_sample = 30;' UNION ALL
    SELECT REPLICATE(N'-', 100) UNION ALL
    SELECT N'look, blocking is annoying. just turn on RCSI, you goblin.' UNION ALL
    SELECT REPLICATE(N'-', 100) UNION ALL
    SELECT N'EXECUTE dbo.sp_HumanEvents @event_type = ''blocking'', @seconds_sample = 60, @blocking_duration_ms = 5000;' UNION ALL
    SELECT REPLICATE(N'-', 100) UNION ALL
    SELECT N'i mean wait stats are probably a meme but whatever' UNION ALL
    SELECT REPLICATE(N'-', 100) UNION ALL
    SELECT N'EXECUTE dbo.sp_HumanEvents @event_type = ''waits'', @wait_duration_ms = 10, @seconds_sample = 100, @wait_type = N''all'';' UNION ALL
    SELECT REPLICATE(N'-', 100) UNION ALL
    SELECT N'note that xe-land has its own names for some waits, and @wait_type takes either name:' UNION ALL
    SELECT N'THREADPOOL is SOS_WORKER, ASYNC_NETWORK_IO is NETWORK_IO, and HTBUILD and the other HT waits are HASH_TABLE_BUILD and so on.' UNION ALL
    SELECT REPLICATE(N'-', 100) UNION ALL
    SELECT N'EXECUTE dbo.sp_HumanEvents @event_type = ''waits'', @wait_duration_ms = 10, @seconds_sample = 100, @wait_type = N''SOS_WORKER,RESOURCE_SEMAPHORE,YOUR_MOM'';' UNION ALL
    SELECT REPLICATE(N'-', 100) UNION ALL
    SELECT N'to set up a permanent session for compiles, but you can specify any of the session types here' UNION ALL
    SELECT REPLICATE(N'-', 100) UNION ALL
    SELECT N'EXECUTE sp_HumanEvents @event_type = N''compiles'', @debug = 1, @keep_alive = 1;' UNION ALL
    SELECT REPLICATE(N'-', 100) UNION ALL
    SELECT N'to log to a database named whatever, and a schema called dbo' UNION ALL
    SELECT REPLICATE(N'-', 100) UNION ALL
    SELECT N'EXECUTE sp_HumanEvents @debug = 1, @output_database_name = N''whatever'', @output_schema_name = N''dbo'';' UNION ALL
    SELECT REPLICATE(N'-', 100);


    /*Views*/
    SELECT
        views_and_stuff = N'views that get created when you log to tables' UNION ALL
    SELECT N'these will get created in the same database that your output tables get created in for simplicity' UNION ALL
    SELECT REPLICATE(N'-', 100) UNION ALL
    SELECT N'HumanEvents_Queries: View to look at data pulled from logged queries' UNION ALL
    SELECT N'HumanEvents_Queries_np: same as HumanEvents_Queries, minus plan-derived columns, for keeper sessions created with @skip_plans = 1' UNION ALL
    SELECT N'the logical_reads and physical_reads columns of the queries table and of both queries views are megabytes, not pages. writes are megabytes too' UNION ALL
    SELECT N'there is one set of views. with more than one session of an event type, they read the session without a @custom_name, otherwise the first by name' UNION ALL
    SELECT N'a view keeps the table it reads while that table exists. to choose again, drop the view and restart logging' UNION ALL
    SELECT REPLICATE(N'-', 100) UNION ALL
    SELECT N'HumanEvents_WaitsByQueryAndDatabase: waits generated grouped by query and database. this is best effort, as the query grouping relies on them being present in the plan cache' UNION ALL
    SELECT N'HumanEvents_WaitsByDatabase: waits generated grouped by database' UNION ALL
    SELECT N'HumanEvents_WaitsTotal: total waits' UNION ALL
    SELECT REPLICATE(N'-', 100) UNION ALL
    SELECT N'HumanEvents_Blocking: view to assemble blocking chains' UNION ALL
    SELECT REPLICATE(N'-', 100) UNION ALL
    SELECT N'HumanEvents_CompilesByDatabaseAndObject: compiles by database and object' UNION ALL
    SELECT N'HumanEvents_CompilesByQuery: compiles by query' UNION ALL
    SELECT N'HumanEvents_CompilesByDuration: compiles by duration length' UNION ALL
    SELECT N'HumanEvents_Compiles_Legacy: compiles on older versions that don''t support new events' UNION ALL
    SELECT REPLICATE(N'-', 100) UNION ALL
    SELECT N'HumanEvents_Parameterization: data collected from the parameterization event' UNION ALL
    SELECT REPLICATE(N'-', 100) UNION ALL
    SELECT N'HumanEvents_RecompilesByDatabaseAndObject: recompiles by database and object' UNION ALL
    SELECT N'HumanEvents_RecompilesByQuery: recompiles by query' UNION ALL
    SELECT N'HumanEvents_RecompilesByDuration: recompiles by long duration' UNION ALL
    SELECT N'HumanEvents_Recompiles_Legacy: recompiles on older versions that don''t support new events' UNION ALL
    SELECT REPLICATE(N'-', 100);


    /*License to F5*/
    SELECT
        mit_license_yo = N'i am MIT licensed, so like, do whatever' UNION ALL
    SELECT N'see printed messages for full license';
    RAISERROR(N'
MIT License

Copyright 2027 Darling Data, LLC

https://www.erikdarling.com/

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"),
to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute,
sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the
following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE
FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION
WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
', 0, 1) WITH NOWAIT;
    RETURN;
END;

/*
A logging run never ends, so inside a transaction it would never commit.
Checked before TRY: an error from in there would roll the caller back.
*/
IF  @@TRANCOUNT > 0
AND ISNULL(@output_database_name, N'') <> N''
AND ISNULL(@output_schema_name, N'') <> N''
AND ISNULL(@cleanup, 0) = 0
BEGIN
    RAISERROR(N'sp_HumanEvents can''t log to tables inside a transaction: nothing would commit, and the log tables would stay locked. Commit or roll back first.', 11, 1) WITH NOWAIT;
    RETURN;
END;

BEGIN TRY
CREATE TABLE
    #x
(
    x xml,
    file_name nvarchar(260) NULL /*the .xel file that an event came from*/
);

CREATE TABLE
    #drop_commands
(
    id integer IDENTITY PRIMARY KEY,
    drop_command nvarchar(1000)
);

CREATE TABLE
    #old_sessions
(
    session_name sysname NOT NULL,
    owner_spid integer NULL, /*from the end of the name, NULL for an older version's session*/
    create_time datetime NULL /*when the session started, NULL when it is stopped*/
);

/*
The names that this procedure makes, in lower case. BIN2, because a range
like [a-f] takes in accented letters in some collations.
*/
CREATE TABLE
    #own_names
(
    name_type varchar(10) NOT NULL, /*sample, keeper (sessions and tables), or view*/
    name_pattern nvarchar(400) COLLATE Latin1_General_BIN2 NOT NULL
);

CREATE TABLE
    #user_waits
(
    wait_type nvarchar(60)
);

CREATE TABLE
    #papers_please
(
    ahem sysname
);

CREATE TABLE
    #human_events_xml_internal
(
    id bigint IDENTITY NOT NULL, /*a per-report key, the last tie-breaker when the blocking logger keeps one report per episode*/
    human_events_xml xml
);

CREATE TABLE
    #human_events_xml
(
    human_events_xml xml,
    showplan_xml xml /*only for query samples: the actual plan, which is then not in human_events_xml*/
);

CREATE TABLE
    #wait
(
    wait_type sysname
);

CREATE TABLE
    #human_events_worker
(
    id integer NOT NULL PRIMARY KEY IDENTITY,
    event_type sysname NOT NULL,
    event_type_short sysname NOT NULL,
    is_table_created bit NOT NULL DEFAULT 0,
    is_view_created bit NOT NULL DEFAULT 0,
    last_checked datetime2(7) NOT NULL DEFAULT '19000101',
    last_updated datetime2(7) NOT NULL DEFAULT '19000101',
    last_event_time datetime2(7) NOT NULL DEFAULT '19000101', /*UTC time of the newest event logged: the next pass reads events after it*/
    last_param_event_time datetime2(7) NOT NULL DEFAULT '19000101', /*the same for the _parameterization table of a compiles session*/
    is_truncation_warned bit NOT NULL DEFAULT 0,
    is_loss_warned bit NOT NULL DEFAULT 0,
    last_seen_event_time datetime2(7) NULL, /*UTC time of the newest event the ring buffer held on the last pass*/
    is_target_warned bit NOT NULL DEFAULT 0,
    is_skip_warned bit NOT NULL DEFAULT 0,
    output_database sysname NOT NULL,
    output_schema sysname NOT NULL,
    output_table nvarchar(400) NOT NULL,
    session_has_plans bit NULL, /*from the session's definition, NULL when there is no session*/
    session_has_memory_filter bit NULL, /*made with @requested_memory_mb, which only the plan events can be filtered on*/
    session_started datetime NULL /*when the running session started: another time means it was made again*/
);

CREATE UNIQUE NONCLUSTERED INDEX
    no_dupes
ON #human_events_worker
    (output_table)
WITH
    (IGNORE_DUP_KEY = ON);

/*The keeper sessions that exist, running or stopped, when the retention delete runs*/
CREATE TABLE
    #existing_keepers
(
    session_name sysname NOT NULL
);

/*
Names of objects from the ids in the events. @object_names_sql fills them in.
*/
CREATE TABLE
    #object_names
(
    id integer NOT NULL PRIMARY KEY IDENTITY,
    database_id integer NOT NULL,
    object_id integer NOT NULL,
    schema_name sysname COLLATE DATABASE_DEFAULT NULL,
    object_name sysname COLLATE DATABASE_DEFAULT NULL,
    is_read bit NOT NULL DEFAULT 0
);

CREATE TABLE
    #view_check
(
    id integer PRIMARY KEY IDENTITY,
    view_name sysname NOT NULL,
    view_definition varbinary(max) NOT NULL,
    output_database sysname NOT NULL DEFAULT N'',
    output_schema sysname NOT NULL DEFAULT N'',
    output_table sysname NOT NULL DEFAULT N'',
    view_converted AS
        CONVERT
        (
            nvarchar(max),
            view_definition
        ),
    view_converted_length AS
        DATALENGTH
        (
            CONVERT
            (
                nvarchar(max),
                view_definition
            )
        )
);


/*
I mean really stop it with the unsupported versions
*/
DECLARE
    @v decimal(5,0) =
        PARSENAME
        (
            CONVERT
            (
                nvarchar(128),
                SERVERPROPERTY('ProductVersion')
            ),
            4
        ),
    @mv integer =
        PARSENAME
        (
            CONVERT
            (
                nvarchar(128),
                SERVERPROPERTY('ProductVersion')
            ),
            2
        ),
    @azure bit =
        CASE
            WHEN CONVERT
                 (
                     integer,
                     SERVERPROPERTY('EngineEdition')
                 ) = 5
            THEN 1
            ELSE 0
        END,
    @rds bit =
        CASE
            WHEN DB_ID(N'rdsadmin') IS NOT NULL
            THEN 1
            ELSE 0
        END,
    @drop_old_sql nvarchar(1000) = N'',
    @waitfor nvarchar(20) = N'',
    @session_name nvarchar(512) = N'',
    @session_with nvarchar(max) = N'',
    @session_sql nvarchar(max) = N'',
    @start_sql nvarchar(max) = N'',
    @stop_sql  nvarchar(max) = N'',
    @drop_sql  nvarchar(max) = N'',
    @session_filter nvarchar(max) = N'',
    @session_filter_query_plans nvarchar(max) = N'',
    @session_filter_waits nvarchar(max) = N'',
    @session_filter_recompile nvarchar(max)= N'',
    @session_filter_statement_completed nvarchar(max) = N'',
    @session_filter_blocking nvarchar(max) = N'',
    @session_filter_parameterization nvarchar(max) = N'',
    @query_duration_filter nvarchar(max) = N'',
    @blocking_duration_ms_filter nvarchar(max) = N'',
    @wait_type_filter nvarchar(max) = N'',
    @wait_duration_filter nvarchar(max) = N'',
    @client_app_name_filter nvarchar(max) = N'',
    @client_hostname_filter nvarchar(max) = N'',
    @database_name_filter nvarchar(max) = N'',
    @session_id_filter nvarchar(max) = N'',
    @username_filter nvarchar(max) = N'',
    @object_name_filter nvarchar(max) = N'',
    @requested_memory_mb_filter nvarchar(max) = N'',
    @compile_events bit = 0,
    @keep_zero_waits bit = 0,
    @parameterization_events bit = 0,
    @session_exists bit = 0,
    @session_created bit = 0, /*1 once this call's own CREATE EVENT SESSION has succeeded*/
    @applock_resource nvarchar(255),
    @applock_result integer = 0,
    @applock_held bit = 0,
    @applock_sql nvarchar(max) = N'',
    @applock_executer nvarchar(300),
    @trial_name nvarchar(512) = N'',
    @trial_sql nvarchar(max) = N'',
    @errorlog nvarchar(4000),
    @xel_pattern nvarchar(4000), /*the files of this call's one-shot event_file session*/
    @first_event_file nvarchar(260) = N'', /*the .xel file that a one-shot event_file session starts with*/
    @match_actions nvarchar(200) = N'',
    @compile_actions nvarchar(200) = N'',
    @wait_actions nvarchar(200) = N'',
    @match_grants bit = 0, /*1 when a one-shot sample counts only the executions whose plan event met @requested_memory_mb*/
    @rds_log_folder nvarchar(4000) = N'', /*where event_file files go on Amazon RDS, empty elsewhere*/
    @rds_requested_memory_kb bigint, /*@max_memory_kb before the Amazon RDS cap, NULL when it was not lowered*/
    @rds_file_note nvarchar(200) = N'',
    @rds_ring_note nvarchar(200) = N'',
    @fully_formed_babby nvarchar(1000) = N'',
    @object_name_schema sysname, /*the schema and database written in @object_name, if any*/
    @object_name_database sysname,
    @s_out integer,
    @s_sql nvarchar(max) = N'',
    @s_params nvarchar(max) = N'',
    @object_id sysname = N'',
    @requested_memory_kb nvarchar(20) = N'',
    @the_sleeper_must_awaken nvarchar(max) = N'',
    @start_template nvarchar(max) = N'', /*starts one stopped keeper session*/
    @start_warned nvarchar(max) = N'', /*the stopped sessions this run has warned about*/
    @table_warned nvarchar(max) = N'', /*the log tables replaced by another object that this run has warned about*/
    @min_id integer,
    @max_id integer,
    @event_type_check sysname,
    @object_name_check nvarchar(1000) = N'',
    /*
    The parameterization table's fully-quoted name. Built separately
    because the _parameterization suffix has to land INSIDE the leaf
    QUOTENAME — appending it after @object_name_check produced
    [db].[schema].[table]_parameterization, which is not a valid name,
    and broke every compiles-to-table run on SQL Server 2017+ with a
    syntax error.
    */
    @param_table_check nvarchar(1000) = N'',
    @table_sql nvarchar(max) = N'',
    @target_data nvarchar(max) = N'',
    @ring_buffer_sql nvarchar(max),
    @skipped_events bigint = 0,
    @no_hash_events bigint = 0,
    @no_hash_duration_ms nvarchar(30) = N'',
    @dropped_events bigint = 0,
    @dropped_too_big bit = 0,
    @largest_dropped_bytes bigint = 0,
    @dropped_incomplete nvarchar(100) = N'',
    @dropped_advice nvarchar(200) = N'',
    @events_lost bit = 0,
    @view_tracker bit,
    @spe nvarchar(max) = N'.sys.sp_executesql ',
    @view_sql nvarchar(max) = N'',
    @view_database sysname = N'',
    @view_table_sql nvarchar(max) = N'',
    @view_type sysname,
    @view_message nvarchar(2048),
    @date_filter datetime2(7),
    @max_event_time datetime2(7),
    @param_date_filter datetime2(7),
    @read_filter datetime2(7),
    @read_limit datetime2(7),
    @session_target sysname,
    @session_defined bit,
    @xel_name nvarchar(4000),
    @xel_name_like nvarchar(4000),
    @xel_read_pattern nvarchar(4000),
    @is_log_session bit,
    @mark_sql nvarchar(max),
    @mark datetime2(7),
    @param_mark datetime2(7),
    @retention_floor datetime2(7),
    @Time time,
    @delete_tracker integer,
    @the_deleter_must_awaken nvarchar(max) = N'',
    @executer nvarchar(max),
    @cleanup_sessions nvarchar(max) = N'',
    @cleanup_tables nvarchar(max) = N'',
    @drop_holder nvarchar(max) = N'',
    @cleanup_views nvarchar(max) = N'',
    @nc10 nvarchar(2) = NCHAR(10),
    @inputbuf_bom nvarchar(1) = CONVERT(nvarchar(1), 0x0a00, 0),
    /*
    Reads the names in #object_names one at a time. An open transaction that
    changed an object can hold a lock that this waits on, so a read gives up
    after 100 milliseconds, and all of them together after 5 seconds.
    The lock timeout ends with the dynamic batch.
    */
    @object_names_sql nvarchar(max) = N'
SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;
SET LOCK_TIMEOUT 100;

DECLARE
    @id integer = 0,
    @database_name sysname,
    @object_id integer,
    @schema_name sysname,
    @object_name sysname,
    @sql nvarchar(max),
    @unread bigint,
    @give_up_time datetime2(7) = DATEADD(SECOND, 5, SYSUTCDATETIME());

WHILE SYSUTCDATETIME() < @give_up_time
BEGIN
    SELECT
        @id = MIN(obn.id)
    FROM #object_names AS obn
    WHERE obn.id > @id;

    IF @id IS NULL
    BEGIN
        BREAK;
    END;

    BEGIN TRY
        SELECT
            @database_name = DB_NAME(obn.database_id),
            @object_id = obn.object_id,
            @schema_name = NULL,
            @object_name = NULL
        FROM #object_names AS obn
        WHERE obn.id = @id;

        IF HAS_DBACCESS(@database_name) = 1
        BEGIN
            SET @sql = N''
            SELECT
                @schema_name = s.name,
                @object_name = o.name
            FROM '' + QUOTENAME(@database_name) + N''.sys.all_objects AS o
            JOIN '' + QUOTENAME(@database_name) + N''.sys.schemas AS s
              ON s.schema_id = o.schema_id
            WHERE o.object_id = @object_id;'';

            EXECUTE sys.sp_executesql
                @sql,
              N''@object_id integer,
                @schema_name sysname OUTPUT,
                @object_name sysname OUTPUT'',
                @object_id,
                @schema_name OUTPUT,
                @object_name OUTPUT;
        END;

        UPDATE
            obn
        SET
            obn.schema_name = @schema_name,
            obn.object_name = @object_name,
            obn.is_read = 1
        FROM #object_names AS obn
        WHERE obn.id = @id;
    END TRY
    BEGIN CATCH
        /* is_read stays 0, and the message below counts it */
    END CATCH;
END;

SELECT
    @unread = COUNT_BIG(*)
FROM #object_names AS obn
WHERE obn.is_read = 0;

IF @unread > 0
BEGIN
    RAISERROR(N''The names of %I64d object(s) could not be read, so the results show only what the events have for them. An open transaction that changed the objects can cause this: end it, or look the ids up later.'', 10, 1, @unread) WITH NOWAIT;
END;';

/*check to make sure we're on a usable version*/
IF
(
    @v < 11
    OR
    (
          @v = 11
      AND @mv < 7001
    )
)
    BEGIN
        RAISERROR(N'This darn thing doesn''t seem to work on versions older than 2012 SP4.', 11, 1) WITH NOWAIT;
        RETURN;
    END;

/*one more check here for old versions. loiterers should arrested.*/
IF NOT EXISTS
(
    SELECT
        1/0
    FROM sys.dm_xe_packages AS xp
    JOIN sys.dm_xe_objects AS xo
      ON xp.guid = xo.package_guid
    WHERE (xo.capabilities IS NULL
             OR xo.capabilities & 1 = 0)
    AND   (xp.capabilities IS NULL
             OR xp.capabilities & 1 = 0)
    AND   xo.object_type = N'action'
    AND   xo.name = N'query_hash_signed'
)
    BEGIN
        RAISERROR(N'This server hasn''t been patched up to a supported version that has the query_hash_signed action.', 11, 1) WITH NOWAIT;
        RETURN;
    END;

/*
A NULL gets the declared default, before anything uses the value.
@event_type is trimmed here because it goes into the session name.
*/
SELECT
    @event_type = LTRIM(RTRIM(@event_type)),
    @seconds_sample = ISNULL(@seconds_sample, 10),
    @sample_divisor = ISNULL(@sample_divisor, 5),
    @target_output = ISNULL(@target_output, N'ring_buffer'),
    @max_memory_kb = ISNULL(@max_memory_kb, 102400),
    @keep_alive = ISNULL(@keep_alive, 0);

/*
The names that belong to this procedure. Other names that start with
HumanEvents_ or keeper_HumanEvents_ are somebody else's and are never dropped.
    sample: HumanEvents_<event_type>_<guid>_<spid>, the guid without dashes.
            Older versions have no spid. trial is the short-lived session
            that tests a keeper definition.
    keeper: keeper_HumanEvents_<event_type>[_<custom_name>]
*/
INSERT
    #own_names WITH(TABLOCK)
(
    name_type,
    name_pattern
)
SELECT
    'sample',
    N'humanevents[_]' +
    et.event_type +
    N'[_]' +
    REPLICATE(N'[0-9a-f]', 32) +
    ISNULL(N'[_]' + REPLICATE(N'[0-9]', d.digits), N'')
FROM
(
    VALUES
        (N'wait'), (N'waits'), (N'block'), (N'blocks'),
        (N'blocking'), (N'lock'), (N'locks'), (N'locking'),
        (N'query'), (N'queries'), (N'compile'), (N'compiles'),
        (N'compilation'), (N'compilations'), (N'recompile'), (N'recompiles'),
        (N'recompilation'), (N'recompilations'), (N'trial')
) AS et (event_type)
CROSS JOIN
(
    VALUES
        (NULL), (1), (2), (3), (4), (5), (6), (7), (8), (9), (10)
) AS d (digits)

UNION ALL

SELECT
    'keeper',
    N'keeper[_]humanevents[_]' +
    et.event_type +
    cn.custom_name
FROM
(
    VALUES
        (N'wait'), (N'waits'), (N'block'), (N'blocks'),
        (N'blocking'), (N'lock'), (N'locks'), (N'locking'),
        (N'query'), (N'queries'), (N'compile'), (N'compiles'),
        (N'compilation'), (N'compilations'), (N'recompile'), (N'recompiles'),
        (N'recompilation'), (N'recompilations')
) AS et (event_type)
CROSS JOIN
(
    VALUES
        (N''), (N'[_]%')
) AS cn (custom_name)

UNION ALL

SELECT
    'view',
    REPLACE(v.view_name, N'_', N'[_]')
FROM
(
    VALUES
        (N'humanevents_blocking'),
        (N'humanevents_compilesbydatabaseandobject'),
        (N'humanevents_compilesbyduration'),
        (N'humanevents_compilesbyquery'),
        (N'humanevents_compiles_legacy'),
        (N'humanevents_parameterization'),
        (N'humanevents_queries'),
        (N'humanevents_queries_np'),
        (N'humanevents_recompilesbydatabaseandobject'),
        (N'humanevents_recompilesbyduration'),
        (N'humanevents_recompilesbyquery'),
        (N'humanevents_recompiles_legacy'),
        (N'humanevents_waitsbydatabase'),
        (N'humanevents_waitsbyqueryanddatabase'),
        (N'humanevents_waitstotal')
) AS v (view_name);

/*
Clean up any old/dormant sessions.

Only the one-shot HumanEvents_<event_type>_<guid>_<spid> sessions belong
here, and #own_names holds that form. keeper_HumanEvents_ sessions are left
out: they exist to survive between runs, and @cleanup = 1 drops them.

The spid at the end of the name is the run that created the session. The
session is kept while that spid has an active request, and a running session
only when the request started before the session did: a later request on the
same spid is someone else's. This run's own spid is always an orphan. A
session from an older version has no spid: it is dropped when stopped, or
after 10 minutes.

The request and session times of a live run can be milliseconds apart in
either order, so the compare has a second of slack.

The sessions are read first and the requests after them, so a run that
creates its session in between is not mistaken for an orphan.
*/
IF @azure = 0
BEGIN
    INSERT
        #old_sessions WITH(TABLOCK)
    (
        session_name,
        owner_spid,
        create_time
    )
    SELECT
        ses.name,
        TRY_CONVERT
        (
            integer,
            RIGHT(ses.name, NULLIF(CHARINDEX(N'_', REVERSE(ses.name)), 0) - 1)
        ),
        dxe.create_time
    FROM sys.server_event_sessions AS ses
    LEFT JOIN sys.dm_xe_sessions AS dxe
      ON dxe.name = ses.name
    WHERE EXISTS
    (
        SELECT
            1/0
        FROM #own_names AS onn
        WHERE onn.name_type = 'sample'
        AND   LOWER(ses.name COLLATE Latin1_General_BIN2) LIKE onn.name_pattern
    );
END;

IF @azure = 1
BEGIN
    INSERT
        #old_sessions WITH(TABLOCK)
    (
        session_name,
        owner_spid,
        create_time
    )
    SELECT
        ses.name,
        TRY_CONVERT
        (
            integer,
            RIGHT(ses.name, NULLIF(CHARINDEX(N'_', REVERSE(ses.name)), 0) - 1)
        ),
        dxe.create_time
    FROM sys.database_event_sessions AS ses
    LEFT JOIN sys.dm_xe_database_sessions AS dxe
      ON dxe.name = ses.name
    WHERE EXISTS
    (
        SELECT
            1/0
        FROM #own_names AS onn
        WHERE onn.name_type = 'sample'
        AND   LOWER(ses.name COLLATE Latin1_General_BIN2) LIKE onn.name_pattern
    );
END;

INSERT
    #drop_commands WITH(TABLOCK)
(
    drop_command
)
SELECT
    N'DROP EVENT SESSION ' +
    QUOTENAME(os.session_name) +
    CASE
        WHEN @azure = 1
        THEN N' ON DATABASE;'
        ELSE N' ON SERVER;'
    END
FROM #old_sessions AS os
WHERE
(
      os.owner_spid IS NULL
  AND (os.create_time IS NULL OR os.create_time < DATEADD(MINUTE, -10, SYSDATETIME()))
)
OR os.owner_spid = @@SPID
OR
(
      os.owner_spid IS NOT NULL
  AND NOT EXISTS
      (
          SELECT
              1/0
          FROM sys.dm_exec_requests AS r
          WHERE r.session_id = os.owner_spid
          AND   (os.create_time IS NULL OR r.start_time <= DATEADD(SECOND, 1, os.create_time))
      )
)
OPTION(RECOMPILE);

IF EXISTS
(
    SELECT
        1/0
    FROM #drop_commands AS dc
)
BEGIN
    RAISERROR(N'Found old sessions, dropping those.', 0, 1) WITH NOWAIT;

    DECLARE
        @drop_cursor CURSOR;

    SET
        @drop_cursor =
        CURSOR
        LOCAL
        SCROLL
        DYNAMIC
        READ_ONLY
    FOR
    SELECT
        drop_command
    FROM #drop_commands;

    OPEN @drop_cursor;

    FETCH NEXT
    FROM @drop_cursor
    INTO @drop_old_sql;

    WHILE @@FETCH_STATUS = 0
    BEGIN
        PRINT @drop_old_sql;

        /* 15151: another run dropped it first */
        BEGIN TRY
            EXECUTE (@drop_old_sql);
        END TRY
        BEGIN CATCH
            IF ERROR_NUMBER() <> 15151
            BEGIN
                THROW;
            END;
        END CATCH;

        FETCH NEXT
        FROM @drop_cursor
        INTO @drop_old_sql;
    END;
END;

IF @debug = 1 BEGIN RAISERROR(N'Setting up some variables', 0, 1) WITH NOWAIT; END;

/*
Give sessions super unique names in case more than one person uses it at a time.
The name ends with the spid of the run that created it, so the startup cleanup
can tell a live run's session from an orphan.
*/
IF @keep_alive = 0
BEGIN
    SET @session_name +=
            REPLACE
            (
                N'HumanEvents_' +
                @event_type +
                N'_' +
                CONVERT
                (
                    nvarchar(36),
                    NEWID()
                ) +
                N'_' +
                CONVERT(nvarchar(11), @@SPID),
                N'-',
                N''
            );
END;

/*
The collector matches keeper session names with patterns that are
case-sensitive on a case-sensitive server, and it names the logging table
after the session. @event_type is lower-cased further down, after this
name is built, so lower-case it here: keeper_HumanEvents_Query would match
no pattern, and no table would ever be made for it.
*/
IF @keep_alive = 1
BEGIN
    SET @session_name +=
            N'keeper_HumanEvents_'  +
            LOWER(@event_type) +
            CASE
                WHEN @custom_name <> N''
                THEN N'_' + @custom_name
                ELSE N''
            END;
END;


/* set a lower max memory setting for azure */
IF @azure = 1
BEGIN
    SELECT TOP (1)
        @max_memory_kb =
            CASE
                WHEN CONVERT(bigint, (rg.max_memory * .10) * 1024) < @max_memory_kb
                THEN CONVERT(bigint, (rg.max_memory * .10) * 1024)
                ELSE @max_memory_kb
            END
    FROM sys.dm_user_db_resource_governance AS rg
    WHERE UPPER(rg.database_name) = UPPER(@database_name)
    OR    @database_name = ''
    ORDER BY
        max_memory DESC;

    IF @debug = 1 BEGIN RAISERROR(N'Ring buffer max memory on Azure is %I64d kb',  0, 1, @max_memory_kb) WITH NOWAIT; END;
END;

/*
Amazon RDS refuses a CREATE EVENT SESSION with more than 4 MB of memory
(the floor of its settings, so every instance takes it), with a file size
over 100 MB, or with event files outside the folder of the error log.
*/
IF @rds = 1
BEGIN
    SET @errorlog = CONVERT(nvarchar(4000), SERVERPROPERTY('ErrorLogFileName'));
    SELECT
        @rds_log_folder =
            LEFT(@errorlog, LEN(@errorlog) - CHARINDEX(N'\', REPLACE(REVERSE(@errorlog), N'/', N'\')) + 1),
        @rds_file_note = N' Amazon RDS removes them after a few days (xe_file_retention, at most 7).';

    IF LOWER(@target_output) = N'ring_buffer'
    BEGIN
        SET @rds_ring_note = N' Amazon RDS limits the ring buffer to 4 MB, so it fills up fast.';
    END;

    IF @max_memory_kb > 4096
    BEGIN
        SELECT
            @rds_requested_memory_kb = @max_memory_kb,
            @max_memory_kb = 4096;
    END;
END;

/*
session create options

The ring buffer keeps 1,000 events unless it is told otherwise, so a busy
sample was cut down to its last 1,000. A one-shot session takes that limit
off and only max_memory counts. A keeper session keeps the limit: SQL Server
returns about 4 MB of the XML, oldest events first, so a large buffer would
leave the logging loop far behind the newest events.
*/
SET @session_with = N'
ADD TARGET ' +
    CASE
        WHEN LOWER(@target_output) = N'ring_buffer'
        THEN N'package0.ring_buffer
        ( SET max_memory = ' + RTRIM(@max_memory_kb) +
        CASE
            WHEN @keep_alive = 0
            THEN N', max_events_limit = 0'
            ELSE N''
        END + N' )'
        WHEN LOWER(@target_output) = N'event_file'
        THEN N'package0.event_file
        ( SET filename = N''' + @rds_log_folder + @session_name + N'.xel'', max_file_size = ' +
            CASE
                WHEN @rds = 1
                THEN N'100'
                ELSE N'1024'
            END + N', max_rollover_files = 5 )'
    END + N'
WITH
        (
            MAX_MEMORY = ' + RTRIM(@max_memory_kb) + N'KB,
            EVENT_RETENTION_MODE = ALLOW_SINGLE_EVENT_LOSS,
            MAX_DISPATCH_LATENCY = 5 SECONDS,
            MAX_EVENT_SIZE = ' +
    /* on RDS, lets a plan of up to about 2 MB into the 4 MB session */
    CASE
        WHEN @rds = 1
        THEN N'4096'
        ELSE N'0'
    END + N'KB,
            MEMORY_PARTITION_MODE = ' +
    CASE
        WHEN @rds = 1
        THEN N'NONE'
        ELSE N'PER_CPU'
    END + N',
            TRACK_CAUSALITY = OFF,
            STARTUP_STATE = OFF
        );' + @nc10;

/* azure can't create on server, just database */
SET @session_sql =
    N'
CREATE EVENT SESSION ' +
@session_name +
    CASE
        WHEN @azure = 0
        THEN N'
ON SERVER '
        ELSE N'
ON DATABASE '
    END;

/* STOP. DROP. SHUT'EM DOWN OPEN UP SHOP. */
SET @start_sql =
    N'ALTER EVENT SESSION ' +
    @session_name +
N' ON ' +
    CASE
        WHEN @azure = 1
        THEN 'DATABASE'
        ELSE 'SERVER'
    END +
' STATE = START;' +
@nc10;

SET @stop_sql  =
    N'ALTER EVENT SESSION ' +
    @session_name +
N' ON ' +
    CASE
        WHEN @azure = 1
        THEN N'DATABASE'
        ELSE N'SERVER'
    END +
N' STATE = STOP;' +
@nc10;

SET @drop_sql  =
    N'DROP EVENT SESSION '  +
    @session_name +
N' ON ' +
    CASE
        WHEN @azure = 1
        THEN N'DATABASE'
        ELSE N'SERVER'
    END +
N';' +
@nc10;


/*Some sessions can use all general filters*/
SET @session_filter = @nc10 + N'            sqlserver.is_system = 0 ' + @nc10;
/*query plans can filter on requested memory, too, along with the limited filters*/
SET @session_filter_query_plans = @nc10 + N'            sqlserver.is_system = 0 ' + @nc10;
/*only wait stats can filter on wait types, but can filter on everything else*/
SET @session_filter_waits = @nc10 + N'            sqlserver.is_system = 0 ' + @nc10;
/*only wait stats can filter on wait types, but can filter on everything else*/
SET @session_filter_recompile = @nc10 + N'            sqlserver.is_system = 0 ' + @nc10;
/*sql_statement_completed can do everything except object name*/
SET @session_filter_statement_completed = @nc10 + N'            sqlserver.is_system = 0 ' + @nc10;
/*for blocking because blah blah*/
SET @session_filter_blocking = @nc10 + N'         sqlserver.is_system = 1 ' + @nc10;
/*for parameterization because blah blah*/
SET @session_filter_parameterization = @nc10 + N'            sqlserver.is_system = 0 ' + @nc10;


IF @debug = 1 BEGIN RAISERROR(N'Checking for some event existence', 0, 1) WITH NOWAIT; END;
/* Determines if we use the new event or the old event(s) to track compiles */
IF EXISTS
(
    SELECT
        1/0
    FROM sys.dm_xe_objects AS dxo
    WHERE dxo.name = N'sql_statement_post_compile'
)
BEGIN
    SET @compile_events = 1;
END;


/* Or if we use this event at all! */
IF EXISTS
(
    SELECT
        1/0
    FROM sys.dm_xe_objects AS dxo
    WHERE dxo.name = N'query_parameterization_data'
)
BEGIN
    SET @parameterization_events = 1;
END;


/* You know what I don't wanna deal with? NULLs. */
IF @debug = 1 BEGIN RAISERROR(N'Nixing NULLs', 0, 1) WITH NOWAIT; END;
SET @event_type            = ISNULL(@event_type, N'');
SET @client_app_name       = ISNULL(@client_app_name, N'');
SET @client_hostname       = ISNULL(@client_hostname, N'');
SET @database_name         = ISNULL(@database_name, N'');
SET @session_id            = ISNULL(@session_id, N'');
SET @username              = ISNULL(@username, N'');
SET @object_name           = ISNULL(@object_name, N'');
SET @object_schema         = ISNULL(@object_schema, N'');
SET @custom_name           = ISNULL(@custom_name, N'');
SET @wait_type             = ISNULL(@wait_type, N'ALL');
SET @output_database_name  = ISNULL(@output_database_name, N'');
SET @output_schema_name    = ISNULL(@output_schema_name, N'');

/*I'm also very forgiving of some white space*/
SET @database_name = RTRIM(LTRIM(@database_name));
SET @query_sort_order = LOWER(@query_sort_order);
SET @event_type = LOWER(@event_type);

/*Assemble the full object name for easier wrangling*/
SET @fully_formed_babby =
        QUOTENAME(@database_name) +
        N'.' +
        QUOTENAME(@object_schema) +
        N'.' +
        QUOTENAME(@object_name);

/*
Events have the bare object name, so take brackets and a schema or database off.
PARSENAME gives NULL for text it can't split, which then stays as it is. So
does the name of an object that really has a dot or a bracket in it, which
takes @database_name to know. For a blocking filter, a schema or database in
the name says where to look.
*/
IF  @object_name LIKE N'%[[."]%'
AND PARSENAME(LTRIM(RTRIM(@object_name)), 1) IS NOT NULL
AND OBJECT_ID(@fully_formed_babby) IS NULL
AND
(
     @event_type NOT LIKE N'%lock%'
  OR PARSENAME(LTRIM(RTRIM(@object_name)), 4) IS NULL
)
BEGIN
    SET @object_name_schema = PARSENAME(LTRIM(RTRIM(@object_name)), 2);
    SET @object_name_database = PARSENAME(LTRIM(RTRIM(@object_name)), 3);
    SET @object_name = PARSENAME(LTRIM(RTRIM(@object_name)), 1);

    IF @event_type LIKE N'%lock%'
    BEGIN
        IF  @database_name <> N''
        AND @object_name_database IS NOT NULL
        AND ISNULL(DB_ID(@object_name_database), -1) <> ISNULL(DB_ID(@database_name), -2)
        BEGIN
            RAISERROR(N'@object_name is in database %s, but @database_name is %s. Use the same database in both.', 11, 1, @object_name_database, @database_name) WITH NOWAIT;
            RETURN;
        END;

        SET @object_schema = ISNULL(@object_name_schema, @object_schema);
        SET @database_name = ISNULL(@object_name_database, @database_name);

        SET @fully_formed_babby =
                QUOTENAME(@database_name) +
                N'.' +
                QUOTENAME(@object_schema) +
                N'.' +
                QUOTENAME(@object_name);
    END;
END;

/*Some sanity checking*/
IF @debug = 1 BEGIN RAISERROR(N'Sanity checking event types', 0, 1) WITH NOWAIT; END;
/* You can only do this right now. */
IF LOWER(@event_type) NOT IN
        (
            N'waits',
            N'blocking',
            N'locking',
            N'queries',
            N'compiles',
            N'recompiles',
            N'wait',
            N'block',
            N'blocks',
            N'lock',
            N'locks',
            N'query',
            N'compile',
            N'recompile',
            N'compilation',
            N'recompilation',
            N'compilations',
            N'recompilations'
        )
BEGIN
    RAISERROR(N'
You have chosen a value for @event_type... poorly. use @help = 1 to see valid arguments.
What on earth is %s?', 11, 1, @event_type) WITH NOWAIT;
    RETURN;
END;


IF @debug = 1 BEGIN RAISERROR(N'Checking target_output parameter', 0, 1) WITH NOWAIT; END;
IF LOWER(@target_output) NOT IN
(
    N'ring_buffer',
    N'event_file'
)
BEGIN
    RAISERROR(N'You have chosen an invalid value for @target_output: %s. Valid options are ring_buffer or event_file.', 11, 1, @target_output) WITH NOWAIT;
    RETURN;
END;

/*
@azure is only set for Azure SQL Database (EngineEdition 5). Managed Instance
(EngineEdition 8) must keep taking the server-scoped path, so it is named here
instead of widening @azure.
*/
IF LOWER(@target_output) = N'event_file'
AND
(
     @azure = 1
  OR CONVERT(integer, SERVERPROPERTY('EngineEdition')) = 8
)
BEGIN
    RAISERROR(N'The event_file target is not supported for Azure SQL Database or Azure SQL Managed Instance because additional setup is required that this procedure cannot complete. Please use ring_buffer instead.', 11, 1) WITH NOWAIT;
    RETURN;
END;

/*
@seconds_sample drives the WAITFOR DELAY that controls how long the XE session
samples before we shred results. 0 would leave @waitfor empty and raise a
syntax error, so it becomes 1 second, with a warning.
*/
IF @debug = 1 BEGIN RAISERROR(N'Checking seconds_sample parameter', 0, 1) WITH NOWAIT; END;
IF @seconds_sample = 0
BEGIN
    RAISERROR(N'@seconds_sample = 0 is not meaningful (nothing would be sampled). Using 1 second instead. Pass a larger value for real sampling.', 0, 1) WITH NOWAIT;
    SET @seconds_sample = 1;
END;


IF @debug = 1 BEGIN RAISERROR(N'Checking query sort order', 0, 1) WITH NOWAIT; END;
IF @query_sort_order NOT IN
(
    N'cpu',
    N'reads',
    N'writes',
    N'duration',
    N'memory',
    N'spills',
    N'avg cpu',
    N'avg reads',
    N'avg writes',
    N'avg duration',
    N'avg memory',
    N'avg spills',
    N'event_time'
)
BEGIN
   RAISERROR(N'That sort order (%s) you chose is so out of this world that i''m ignoring it. Sorting by cpu.', 0, 1, @query_sort_order) WITH NOWAIT;
   SET @query_sort_order = N'cpu';
END;

/* The memory grant comes from the actual plan event, which @skip_plans = 1 turns off */
IF  @skip_plans = 1
AND @query_sort_order IN (N'memory', N'avg memory')
AND @event_type LIKE N'%quer%'
BEGIN
    RAISERROR(N'Warning: @query_sort_order = %s needs actual plans, and @skip_plans = 1 turns them off. Sorting by cpu.', 10, 1, @query_sort_order) WITH NOWAIT;

    SET @query_sort_order =
        CASE @query_sort_order
             WHEN N'memory' THEN N'cpu'
             ELSE N'avg cpu'
        END;
END;


IF @debug = 1 BEGIN RAISERROR(N'Parsing any supplied waits', 0, 1) WITH NOWAIT; END;
SET @wait_type = UPPER(@wait_type);

/* This will hold the CSV list of wait types someone passes in */

INSERT
    #user_waits WITH(TABLOCK)
SELECT
    wait_type =
        LTRIM
        (
            RTRIM
            (
                waits.wait_type
            )
        )
FROM
(
    SELECT
        wait_type =
            x.x.value
                (
                    '(./text())[1]',
                    'nvarchar(60)'
                )
    FROM
    (
      SELECT
          wait_type =
              CONVERT
              (
                  xml,
                  N'<x>' +
                  REPLACE
                  (
                      REPLACE
                      (
                          @wait_type,
                          N',',
                          N'</x><x>'
                      ),
                      N' ',
                      N''
                  ) +
                  N'</x>'
              ).query(N'.')
    ) AS w
    CROSS APPLY wait_type.nodes(N'x') AS x(x)
) AS waits
WHERE @wait_type <> N'ALL';


/*
Extended Events has its own name for some waits. Whole names only,
and a name that Extended Events knows is left as it is. SQL Server
2025 has two names each for HTBUILD and HTDELETE, so one wait can
become two rows.
*/
SELECT
    x.wait_type,
    x.xe_wait_type
INTO #wait_names
FROM
(
    VALUES
        (N'ASYNC_NETWORK_IO', N'NETWORK_IO'),
        (N'THREADPOOL', N'SOS_WORKER'),
        (N'HTBUILD', N'HASH_TABLE_BUILD'),
        (N'HTBUILD', N'HASH_TABLE_BUILD_AGG'),
        (N'HTBUILD', N'HASH_TABLE_BUILD_JOIN'),
        (N'HTDELETE', N'HASH_TABLE_DELETE'),
        (N'HTDELETE', N'HASH_TABLE_DELETE_AGG'),
        (N'HTDELETE', N'HASH_TABLE_DELETE_JOIN'),
        (N'HTMEMO', N'HASH_TABLE_MEMO'),
        (N'HTREINIT', N'HASH_TABLE_REINIT'),
        (N'HTREPARTITION', N'HASH_TABLE_REPARTITION')
) AS x (wait_type, xe_wait_type)
WHERE EXISTS
(
    SELECT
        1/0
    FROM #user_waits AS uw
    WHERE uw.wait_type COLLATE Latin1_General_BIN2 = x.wait_type COLLATE Latin1_General_BIN2
)
AND   EXISTS
(
    SELECT
        1/0
    FROM sys.dm_xe_map_values AS dxmv
    WHERE dxmv.name = N'wait_types'
    AND   UPPER(dxmv.map_value) COLLATE Latin1_General_BIN2 = x.xe_wait_type COLLATE Latin1_General_BIN2
)
AND   NOT EXISTS
(
    SELECT
        1/0
    FROM sys.dm_xe_map_values AS dxmv
    WHERE dxmv.name = N'wait_types'
    AND   UPPER(dxmv.map_value) COLLATE Latin1_General_BIN2 = x.wait_type COLLATE Latin1_General_BIN2
);

DELETE
    uw
FROM #user_waits AS uw
WHERE EXISTS
(
    SELECT
        1/0
    FROM #wait_names AS wn
    WHERE wn.wait_type COLLATE Latin1_General_BIN2 = uw.wait_type COLLATE Latin1_General_BIN2
);

INSERT
    #user_waits WITH(TABLOCK)
(
    wait_type
)
SELECT
    wn.xe_wait_type
FROM #wait_names AS wn;


/*
If someone is passing in specific waits, let's make sure that
they're valid waits by checking them against what's available.
*/
IF @wait_type <> N'ALL'
BEGIN
    IF @debug = 1 BEGIN RAISERROR(N'Checking wait validity', 0, 1) WITH NOWAIT; END;

    SELECT DISTINCT
        invalid_waits =
             uw.wait_type
    INTO #invalid_waits
    FROM #user_waits AS uw
    WHERE NOT EXISTS
          (
              SELECT
                  1/0
              FROM sys.dm_xe_map_values AS dxmv
              WHERE UPPER(dxmv.map_value) COLLATE Latin1_General_BIN2 = UPPER(uw.wait_type) COLLATE Latin1_General_BIN2
              AND   dxmv.name = N'wait_types'
          );

    /* If we find any invalid waits, let people know */
    IF ROWCOUNT_BIG() > 0
    BEGIN
        SELECT
            invalid_waits =
                N'You have chosen some invalid wait types'

        UNION ALL

        SELECT
            iw.invalid_waits
        FROM #invalid_waits AS iw;

        RAISERROR(N'Waidaminnithataintawait', 11, 1) WITH NOWAIT;
        RETURN;
    END;
END;


/* I just don't want anyone to be disappointed */
IF @debug = 1 BEGIN RAISERROR(N'Avoiding disappointment', 0, 1) WITH NOWAIT; END;
IF
(
        @wait_type <> N''
    AND @wait_type <> N'ALL'
    AND LOWER(@event_type) NOT LIKE N'%wait%'
)
BEGIN
    RAISERROR(N'You can''t filter on wait stats unless you use the wait stats event.', 11, 1) WITH NOWAIT;
    RETURN;
END;


/* This is probably important, huh? */
IF @debug = 1 BEGIN RAISERROR(N'Are we trying to filter for a blocking session?', 0, 1) WITH NOWAIT; END;

/* blocking events need a database name to resolve objects */
IF
(
        LOWER(@event_type) LIKE N'%lock%'
    AND DB_ID(@database_name) IS NULL
    AND @object_name <> N''
)
BEGIN
    RAISERROR(N'The blocking event can only filter on an object_id, and we need a valid @database_name to resolve it correctly.', 11, 1) WITH NOWAIT;
    RETURN;
END;

/* but could we resolve the object name? */
IF
(
        LOWER(@event_type) LIKE N'%lock%'
    AND @object_name <> N''
    AND OBJECT_ID(@fully_formed_babby) IS NULL
)
BEGIN
    RAISERROR(N'We couldn''t find the object you''re trying to find: %s', 11, 1, @fully_formed_babby) WITH NOWAIT;
    RETURN;
END;

/* no blocked process report, no love */
IF @debug = 1 BEGIN RAISERROR(N'Validating if the Blocked Process Report is on, if the session is for blocking', 0, 1) WITH NOWAIT; END;
IF @event_type LIKE N'%lock%'
AND EXISTS
(
    SELECT
        1/0
    FROM sys.configurations AS c
    WHERE c.name = N'blocked process threshold (s)'
    AND   CONVERT(integer, c.value_in_use) = 0
)
BEGIN
    IF @rds = 1
    BEGIN
        RAISERROR(N'You need to set up the blocked process report in order to use this.
On Amazon RDS, set blocked process threshold (s) to 5 in the DB parameter group. sp_configure is not allowed there.',
        11, 0) WITH NOWAIT;
    END;
    ELSE
    BEGIN
        RAISERROR(N'You need to set up the blocked process report in order to use this:
    EXECUTE sys.sp_configure ''show advanced options'', 1;
    EXECUTE sys.sp_configure ''blocked process threshold'', 5; /* Seconds of blocking before a report is generated */
    RECONFIGURE;',
        11, 0) WITH NOWAIT;
    END;
    RETURN;
END;

/*
A background task raises the blocked process report, not the blocked
or blocking session, so a session_id, username, app name or host name
filter would drop every report. The blocking session leaves those
filters off, so say so.
*/
IF  @event_type LIKE N'%lock%'
AND
(
       @session_id <> N''
    OR @username <> N''
    OR @client_app_name <> N''
    OR @client_hostname <> N''
)
BEGIN
    RAISERROR(N'@session_id, @username, @client_app_name and @client_hostname do not apply to blocking, because a background task raises the blocked process report. sp_HumanEvents collects blocking from every session, user, app and host.', 0, 1) WITH NOWAIT;
END;

IF  @event_type LIKE N'%wait%'
AND @object_name <> N''
BEGIN
    RAISERROR(N'@object_name does not apply to waits, because wait events have no object name. sp_HumanEvents collects waits for every object.', 0, 1) WITH NOWAIT;
END;

/*
The parameterization event has no object name. A one-shot sample finds the
object through the compile events; a permanent session can't.
*/
IF  LOWER(@event_type) LIKE N'%comp%'
AND LOWER(@event_type) NOT LIKE N'%re%'
AND @object_name <> N''
AND @parameterization_events = 1
AND (@keep_alive = 1 OR @compile_events = 0)
BEGIN
    RAISERROR(N'@object_name does not apply to the parameterization data, because its event has no object name. sp_HumanEvents collects it for every object.', 0, 1) WITH NOWAIT;
END;

IF  @event_type NOT LIKE N'%lock%'
AND @event_type NOT LIKE N'%wait%'
BEGIN
    IF @object_name_schema IS NOT NULL
    BEGIN
        RAISERROR(N'The schema in @object_name is not used, because the events are filtered on the name alone. Objects named %s in other schemas are collected too. If the name itself has a dot, put it in brackets.', 0, 1, @object_name) WITH NOWAIT;
    END;

    IF  @object_name_database IS NOT NULL
    AND
    (
         DB_ID(@object_name_database) IS NULL
      OR DB_ID(@database_name) IS NULL
      OR DB_ID(@object_name_database) <> DB_ID(@database_name)
    )
    BEGIN
        RAISERROR(N'The database in @object_name (%s) is not used. To filter on a database, use @database_name.', 0, 1, @object_name_database) WITH NOWAIT;
    END;
END;

/*
The report's object_id is the table's object_id only for OBJECT
(table-level) lock waits. A sample collects every report and matches
@object_name after it resolves the lock. A logging session can only
filter on the report's object_id, so it collects OBJECT waits alone.
*/
IF  @event_type LIKE N'%lock%'
AND @object_name <> N''
BEGIN
    IF @keep_alive = 1
    BEGIN
        RAISERROR(N'Warning: with @object_name, blocking is only captured for table-level (OBJECT) lock waits on %s. Reports for key, page and row lock waits do not carry the table''s object_id, so they are not collected. To see that blocking, leave @object_name empty and look at wait_resource.', 10, 1, @fully_formed_babby) WITH NOWAIT;
    END;
    ELSE
    BEGIN
        RAISERROR(N'With @object_name, blocking on %s is matched for table, key, page, and row id (heap) lock waits. Waits whose table can''t be looked up stay in the results, marked Unresolved. Before SQL Server 2019, that is every page and row id lock wait.', 10, 1, @fully_formed_babby) WITH NOWAIT;
    END;
END;

/* validatabase name */
IF @debug = 1 BEGIN RAISERROR(N'If there''s a database filter, is the name valid?', 0, 1) WITH NOWAIT; END;
IF @database_name <> N''
BEGIN
    IF DB_ID(@database_name) IS NULL
    BEGIN
        RAISERROR(N'It looks like you''re looking for a database that doesn''t wanna be looked for (%s); check that spelling!', 11, 1, @database_name) WITH NOWAIT;
        RETURN;
    END;
END;


/* session id has be be "sampled" or a number. */
IF @debug = 1 BEGIN RAISERROR(N'If there''s a session id filter, is it valid?', 0, 1) WITH NOWAIT; END;
IF
(
        LOWER(@session_id) NOT LIKE N'%sample%'
    AND @session_id LIKE N'%[^0-9]%'
    AND LOWER(@session_id) <> N''
)
BEGIN
   RAISERROR(N'That @session_id doesn''t look proper (%s). double check it for me.', 11, 1, @session_id) WITH NOWAIT;
   RETURN;
END;


/* some numbers won't be effective as sample divisors */
IF @debug = 1 BEGIN RAISERROR(N'No dividing by zero', 0, 1) WITH NOWAIT; END;
IF
(
        @sample_divisor < 2
    AND LOWER(@session_id) LIKE N'%sample%'
)
BEGIN
    RAISERROR(N'
@sample_divisor is used to divide @session_id when taking a sample of a workload.
we can''t really divide by zero, and dividing by 1 would be useless.', 11, 1) WITH NOWAIT;
    RETURN;
END;


/* CH-CH-CH-CHECK-IT-OUT */

/* check that the output database exists */
IF @debug = 1 BEGIN RAISERROR(N'Does the output database exist?', 0, 1) WITH NOWAIT; END;
IF @output_database_name <> N''
BEGIN
    IF DB_ID(@output_database_name) IS NULL
    BEGIN
        RAISERROR(N'It looks like you''re looking for a database (%s) that doesn''t wanna be looked for; check that spelling!', 11, 1, @output_database_name) WITH NOWAIT;
        RETURN;
    END;

    /*
    Logging has to be able to write there. Find out now, before a keeper
    session with the same name is dropped and made again.
    */
    IF @cleanup = 0
    BEGIN
        IF CONVERT(sysname, DATABASEPROPERTYEX(@output_database_name, N'Status')) <> N'ONLINE'
        BEGIN
            RAISERROR(N'The output database %s is not online, so nothing can be logged there. Bring it online or use another @output_database_name. No session was changed.', 11, 1, @output_database_name) WITH NOWAIT;
            RETURN;
        END;

        IF ISNULL(HAS_DBACCESS(@output_database_name), 0) = 0
        BEGIN
            RAISERROR(N'This login can''t get into the output database %s, so nothing can be logged there. Give the login a user in it, check that the database is not in single user mode, or use another @output_database_name. No session was changed.', 11, 1, @output_database_name) WITH NOWAIT;
            RETURN;
        END;

        IF CONVERT(sysname, DATABASEPROPERTYEX(@output_database_name, N'Updateability')) = N'READ_ONLY'
        BEGIN
            RAISERROR(N'The output database %s is read-only, so nothing can be logged there. Make it writable or use another @output_database_name. No session was changed.', 11, 1, @output_database_name) WITH NOWAIT;
            RETURN;
        END;
    END;
END;


/* check that the output schema exists */
IF @debug = 1 BEGIN RAISERROR(N'Does the output schema exist?', 0, 1) WITH NOWAIT; END;
IF  @output_schema_name NOT IN (N'dbo', N'')
AND @output_database_name <> N'' /*without one, the next check raises*/
BEGIN
    SELECT
        @s_sql = N'
    SELECT
        @is_out =
            COUNT_BIG(*)
    FROM ' + QUOTENAME(@output_database_name) + N'.sys.schemas AS s
    WHERE s.name = N' + QUOTENAME(@output_schema_name, N'''') + N';',
        @s_params  =
            N'@is_out integer OUTPUT';

    EXECUTE sys.sp_executesql
        @s_sql,
        @s_params,
        @is_out = @s_out OUTPUT;

    IF @s_out = 0
    BEGIN
        RAISERROR(N'It looks like the schema %s doesn''t exist in the database %s', 11, 1, @output_schema_name, @output_database_name);
        RETURN;
    END;
END;


/* we need an output schema and database */
IF @debug = 1 BEGIN RAISERROR(N'Is output database OR schema filled in?', 0, 1) WITH NOWAIT; END;
IF
(
     LEN(@output_database_name + @output_schema_name) > 0
    AND  @output_schema_name <> N'dbo'
    AND (@output_database_name  = N''
    OR   @output_schema_name = N'')
)
BEGIN
    IF @output_database_name = N''
        BEGIN
            RAISERROR(N'@output_database_name can''t blank when outputting to tables or cleaning up', 11, 1) WITH NOWAIT;
            RETURN;
        END;

    IF @output_schema_name = N''
        BEGIN
            RAISERROR(N'@output_schema_name can''t blank when outputting to tables or cleaning up', 11, 1) WITH NOWAIT;
            RETURN;
        END;
END;

/*
Cleanup has to know where the tables and views are. Without an output
database the run used to skip the cleanup label and start a capture.
*/
IF  @cleanup = 1
AND
(
     @output_database_name = N''
  OR @output_schema_name = N''
)
BEGIN
    RAISERROR(N'@cleanup = 1 needs @output_database_name and @output_schema_name to find the tables and views to drop. Nothing was cleaned up.', 11, 1) WITH NOWAIT;
    RETURN;
END;


/* no goofballing in custom names */
IF @debug = 1 BEGIN RAISERROR(N'Is custom name something stupid?', 0, 1) WITH NOWAIT; END;
IF
(
    PATINDEX(N'%[^a-zA-Z0-9]%', @custom_name) > 0
      OR @custom_name LIKE N'[0-9]%'
)
BEGIN
    RAISERROR(N'
Dunno if I like the looks of @custom_name: %s
You can''t use special characters, or leading numbers.', 11, 1, @custom_name) WITH NOWAIT;
    RETURN;
END;

/* a session with this name would take the second table of a compiles session */
IF LOWER(@custom_name) = N'parameterization'
BEGIN
    RAISERROR(N'@custom_name can''t be parameterization: the table with that suffix holds the parameterization events of a compiles session.', 11, 1) WITH NOWAIT;
    RETURN;
END;


/* I'M LOOKING AT YOU */
IF @debug = 1 BEGIN RAISERROR(N'Someone is going to try it.', 0, 1) WITH NOWAIT; END;
IF @delete_retention_days < 1
BEGIN
    SET @delete_retention_days = CASE WHEN @delete_retention_days < 0 THEN @delete_retention_days * -1 ELSE 1 END;
    IF @debug = 1 BEGIN RAISERROR(N'Stay positive', 0, 1) WITH NOWAIT; END;
END;

/* 1,000 years: much more takes DATEADD past the first date it can hold */
IF @delete_retention_days > 365000
BEGIN
    SET @delete_retention_days = 365000;
END;

/*
We need to do some seconds math here, because WAITFOR is very stupid
*/
IF @debug = 1 BEGIN RAISERROR(N'Wait For It! Wait For it!', 0, 1) WITH NOWAIT; END;
IF @seconds_sample > 0
BEGIN
    SELECT
        @waitfor =
            CONVERT
            (
                nvarchar(20),
                DATEADD
                (
                    SECOND,
                    @seconds_sample,
                    '19000101'
                 ),
                 114
            );
END;


/* Start setting up individual filters */
IF @debug = 1 BEGIN RAISERROR(N'Setting up individual filters', 0, 1) WITH NOWAIT; END;
IF @query_duration_ms > 0
BEGIN
    IF LOWER(@event_type) NOT LIKE N'%comp%' /* compile and recompile durations are tiny */
    BEGIN
        SET @query_duration_filter += N'     AND duration >= ' + CONVERT(nvarchar(20), CONVERT(bigint, @query_duration_ms * 1000)) + @nc10;
    END;
END;

IF @blocking_duration_ms > 0
BEGIN
    /*
    The bigint CONVERT must happen BEFORE the multiplication:
    @blocking_duration_ms is an integer, and int * 1000 is evaluated in
    int arithmetic, so anything over 2,147,483 ms (~36 minutes)
    overflowed and killed the procedure with an arithmetic error. The
    query duration filter above never had this problem — its parameter
    is decimal(18,3), so its multiplication is decimal arithmetic.
    */
    SET @blocking_duration_ms_filter += N'     AND duration >= ' + CONVERT(nvarchar(20), CONVERT(bigint, @blocking_duration_ms) * 1000) + @nc10;
END;

IF @wait_duration_ms > 0
BEGIN
    SET @wait_duration_filter += N'     AND duration >= ' + CONVERT(nvarchar(20), (@wait_duration_ms)) + @nc10;
END;
/*
A permanent session keeps its @gimme_danger setting in its own definition,
because the logging run that reads it is another call.
*/
ELSE IF @keep_alive = 1
BEGIN
    SET @wait_duration_filter +=
        CASE
            WHEN @gimme_danger = 1
            THEN N'     AND duration >= 0' + @nc10
            ELSE N'     AND duration > 0' + @nc10
        END;
END;

IF @client_app_name <> N''
BEGIN
    SET @client_app_name_filter += N'     AND sqlserver.client_app_name = N' + QUOTENAME(@client_app_name, N'''') + @nc10;
END;

IF @client_hostname <> N''
BEGIN
    SET @client_hostname_filter += N'     AND sqlserver.client_hostname = N' + QUOTENAME(@client_hostname, N'''') + @nc10;
END;

IF @database_name <> N''
BEGIN
    IF LOWER(@event_type) NOT LIKE N'%lock%'
    BEGIN
        SET @database_name_filter += N'     AND sqlserver.database_name = N' + QUOTENAME(@database_name, N'''') + @nc10;
    END;
    IF LOWER(@event_type) LIKE N'%lock%'
    BEGIN
        SET @database_name_filter += N'     AND database_name = N' + QUOTENAME(@database_name, N'''') + @nc10;
    END;
END;

IF @session_id <> N''
BEGIN
    IF LOWER(@session_id) NOT LIKE N'%sample%'
    BEGIN
        SET @session_id_filter += N'     AND sqlserver.session_id = ' + CONVERT(nvarchar(11), @session_id) + @nc10;
    END;
    IF LOWER(@session_id) LIKE N'%sample%'
    BEGIN
        SET @session_id_filter += N'     AND package0.divides_by_uint64(sqlserver.session_id, ' + CONVERT(nvarchar(11), @sample_divisor) + N') ' + @nc10;
    END;
END;

IF @username <> N''
BEGIN
    SET @username_filter += N'     AND sqlserver.username = N' + QUOTENAME(@username, '''') + @nc10;
END;

IF @object_name <> N''
BEGIN
    IF @event_type LIKE N'%lock%'
    BEGIN
        SET @object_id = OBJECT_ID(@fully_formed_babby);
        SET @object_name_filter += N'     AND object_id = ' + @object_id + @nc10;
    END;
    IF @event_type NOT LIKE N'%lock%'
    BEGIN
        SET @object_name_filter += N'     AND object_name = N' + QUOTENAME(@object_name, N'''') + @nc10;
    END;
END;

IF @requested_memory_mb > 0
BEGIN
    IF  @skip_plans = 1
    AND LOWER(@event_type) LIKE N'%quer%'
    BEGIN
        RAISERROR(N'Warning: @requested_memory_mb is ignored when @skip_plans = 1, because the memory grant is read from the actual execution plan event that @skip_plans = 1 turns off.', 10, 1) WITH NOWAIT;
    END;

    IF  @skip_plans = 0
    AND LOWER(@event_type) LIKE N'%quer%'
    BEGIN
        IF @keep_alive = 0
        BEGIN
            SET @match_grants = 1;
        END;
        ELSE
        BEGIN
            RAISERROR(N'@requested_memory_mb only limits the plans that this session logs. The counts and totals in the logging views include every logged execution of those queries. A sample (@keep_alive = 0) counts only the executions that asked for that much memory.', 0, 1) WITH NOWAIT;
        END;
    END;

    SET @requested_memory_kb = CONVERT(nvarchar(20), CONVERT(bigint, @requested_memory_mb) * 1024);
    SET @requested_memory_mb_filter += N'     AND requested_memory_kb >= ' + @requested_memory_kb + @nc10;
END;


/* At this point we'll either put my list of interesting waits in a temp table,
   or a list of user defined waits */
IF LOWER(@event_type) LIKE N'%wait%'
BEGIN
    INSERT
        #wait WITH(TABLOCK)
    (
        wait_type
    )
    SELECT
        x.wait_type
    FROM
    (
        VALUES
            (N'LCK_M_SCH_S'),
            (N'LCK_M_SCH_M'),
            (N'LCK_M_S'),
            (N'LCK_M_U'),
            (N'LCK_M_X'),
            (N'LCK_M_IS'),
            (N'LCK_M_IU'),
            (N'LCK_M_IX'),
            (N'LCK_M_SIU'),
            (N'LCK_M_SIX'),
            (N'LCK_M_UIX'),
            (N'LCK_M_BU'),
            (N'LCK_M_RS_S'),
            (N'LCK_M_RS_U'),
            (N'LCK_M_RIn_NL'),
            (N'LCK_M_RIn_S'),
            (N'LCK_M_RIn_U'),
            (N'LCK_M_RIn_X'),
            (N'LCK_M_RX_S'),
            (N'LCK_M_RX_U'),
            (N'LCK_M_RX_X'),
            (N'LATCH_NL'),
            (N'LATCH_KP'),
            (N'LATCH_SH'),
            (N'LATCH_UP'),
            (N'LATCH_EX'),
            (N'LATCH_DT'),
            (N'PAGELATCH_NL'),
            (N'PAGELATCH_KP'),
            (N'PAGELATCH_SH'),
            (N'PAGELATCH_UP'),
            (N'PAGELATCH_EX'),
            (N'PAGELATCH_DT'),
            (N'PAGEIOLATCH_NL'),
            (N'PAGEIOLATCH_KP'),
            (N'PAGEIOLATCH_SH'),
            (N'PAGEIOLATCH_UP'),
            (N'PAGEIOLATCH_EX'),
            (N'PAGEIOLATCH_DT'),
            (N'IO_COMPLETION'),
            (N'ASYNC_IO_COMPLETION'),
            (N'NETWORK_IO'),
            (N'WRITE_COMPLETION'),
            (N'RESOURCE_SEMAPHORE'),
            (N'RESOURCE_SEMAPHORE_QUERY_COMPILE'),
            (N'RESOURCE_SEMAPHORE_MUTEX'),
            (N'CMEMTHREAD'),
            (N'CXCONSUMER'),
            (N'CXPACKET'),
            (N'EXECSYNC'),
            (N'SOS_WORKER'),
            (N'SOS_SCHEDULER_YIELD'),
            (N'LOGBUFFER'),
            (N'WRITELOG')
    ) AS x (wait_type)
    WHERE @wait_type = N'ALL'

    UNION ALL

    SELECT
        uw.wait_type
    FROM #user_waits AS uw
    WHERE @wait_type <> N'ALL';

    /* This section creates a dynamic WHERE clause based on wait types
       The problem is that wait type IDs change frequently, which sucks. */
    WITH maps AS
    (
        SELECT
            dxmv.map_key,
            dxmv.map_value,
            rn =
                dxmv.map_key -
                ROW_NUMBER()
                OVER
                (
                    ORDER BY
                        dxmv.map_key
                )
        FROM sys.dm_xe_map_values AS dxmv
        WHERE dxmv.name = N'wait_types'
        AND   EXISTS
              (
                  SELECT
                      1/0
                  FROM #wait AS w
                  WHERE UPPER(w.wait_type) COLLATE Latin1_General_BIN2 =
                        UPPER(dxmv.map_value) COLLATE Latin1_General_BIN2
              )
    ),
         grps AS
    (
        SELECT
            minkey =
                MIN(maps.map_key),
            maxkey =
                MAX(maps.map_key)
            FROM maps AS maps
            GROUP BY
                maps.rn
    )
    /*
    Build the wait_type filter as the full nvarchar(max) FOR XML
    concatenation. Previously wrapped in SUBSTRING(..., 0, 8000), which
    has two problems:
      - SUBSTRING(x, 0, N) returns N-1 chars (the 0-start offset eats
        one position). The cap was actually 7,999 chars, not 8,000.
      - @wait_type_filter is nvarchar(max); capping at ~8k bytes is
        arbitrary. With @wait_type = 'all' the predicate can grow past
        that and the trailing closing paren appended below was being
        tacked onto a mid-expression truncation — producing an invalid
        XE session filter.
    No cap needed; let the full predicate through.
    */
    SELECT
        @wait_type_filter +=
            (
                SELECT
                    N'      AND  ((' +
                    STUFF
                    (
                        (
                            SELECT
                                N'         OR ' +
                                CASE
                                    WHEN grps.minkey < grps.maxkey
                                    THEN +
                                    N'(wait_type >= ' +
                                    CONVERT
                                    (
                                        nvarchar(11),
                                        grps.minkey
                                    ) +
                                    N' AND wait_type <= ' +
                                    CONVERT
                                    (
                                        nvarchar(11),
                                        grps.maxkey
                                    ) +
                                    N')' +
                                    @nc10
                                    ELSE N'(wait_type = ' +
                                    CONVERT
                                    (
                                        nvarchar(11),
                                        grps.minkey
                                    ) +
                                    N')' +
                                    @nc10
                                END
                            FROM grps FOR XML PATH(N''), TYPE
                        ).value('./text()[1]', 'nvarchar(max)')
                        ,
                        1,
                        13,
                        N''
                    )
            ) +
            N')';
END;

/* End individual filters */

/* This section sets event-dependent filters */

IF @debug = 1 BEGIN RAISERROR(N'Combining session filters', 0, 1) WITH NOWAIT; END;
/* For full filter-able sessions */
SET @session_filter +=
    (
        ISNULL(@query_duration_filter, N'') +
        ISNULL(@client_app_name_filter, N'') +
        ISNULL(@client_hostname_filter, N'') +
        ISNULL(@database_name_filter, N'') +
        ISNULL(@session_id_filter, N'') +
        ISNULL(@username_filter, N'') +
        ISNULL(@object_name_filter, N'')
    );

/* For waits specifically, because they also need to filter on wait type and wait duration */
SET @session_filter_waits +=
    (
        ISNULL(@wait_duration_filter, N'') +
        ISNULL(@wait_type_filter, N'') +
        ISNULL(@client_app_name_filter, N'') +
        ISNULL(@client_hostname_filter, N'') +
        ISNULL(@database_name_filter, N'') +
        ISNULL(@session_id_filter, N'') +
        ISNULL(@username_filter, N'')
    );

/*
A one-shot sample leaves out the waits of this session, its own WAITFOR
included. A permanent session does not, because its spid gets reused.
*/
IF @keep_alive = 0
BEGIN
    SET @session_filter_waits += N'     AND sqlserver.session_id <> ' + CONVERT(nvarchar(11), @@SPID) + @nc10;
END;

/*
For query plans, which can also filter on memory required.
The app and host filters belong here too: without them, actual plans
were collected for every application, and their grants were added to
the totals of the queries the filters did keep.
*/
SET @session_filter_query_plans +=
    (
        ISNULL(@query_duration_filter, N'') +
        ISNULL(@client_app_name_filter, N'') +
        ISNULL(@client_hostname_filter, N'') +
        ISNULL(@database_name_filter, N'') +
        ISNULL(@session_id_filter, N'') +
        ISNULL(@username_filter, N'') +
        ISNULL(@object_name_filter, N'') +
        ISNULL(@requested_memory_mb_filter, N'')
    );

/* Recompile can have almost everything except... duration */
SET @session_filter_recompile +=
    (
        ISNULL(@client_app_name_filter, N'') +
        ISNULL(@client_hostname_filter, N'') +
        ISNULL(@database_name_filter, N'') +
        ISNULL(@session_id_filter, N'') +
        ISNULL(@object_name_filter, N'') +
        ISNULL(@username_filter, N'')
    );

/* Apparently statement completed can't filter on an object name so that's fun */
SET @session_filter_statement_completed +=
    (
        ISNULL(@query_duration_filter, N'') +
        ISNULL(@client_app_name_filter, N'') +
        ISNULL(@client_hostname_filter, N'') +
        ISNULL(@database_name_filter, N'') +
        ISNULL(@session_id_filter, N'') +
        ISNULL(@username_filter, N'')
    );

/* Blocking woighoiughuohaeripugbapiouergb */
SET @session_filter_blocking +=
    (
        ISNULL(@blocking_duration_ms_filter, N'') +
        ISNULL(@database_name_filter, N'') +
        CASE
            WHEN @keep_alive = 1
            THEN ISNULL(@object_name_filter, N'')
            ELSE N''
        END
    );

/* The parameterization event is pretty limited in weird ways */
SET @session_filter_parameterization +=
    (
        ISNULL(@client_app_name_filter, N'') +
        ISNULL(@client_hostname_filter, N'') +
        ISNULL(@database_name_filter, N'') +
        ISNULL(@session_id_filter, N'') +
        ISNULL(@username_filter, N'')
    );


/*
Statement events have no memory grant, but the plan event of an execution
comes right before its statement event. These put the two back together.
*/
IF @match_grants = 1
BEGIN
    SET @match_actions = N', sqlserver.session_id, sqlserver.request_id, package0.event_sequence';
END;

/*
The plan handle tells two modules with one name apart, and which object a
parameterization event is from. The logging tables don't store it, so a
permanent session doesn't collect it.
*/
IF  @keep_alive = 0
AND @compile_events = 1
BEGIN
    SET @compile_actions = N', sqlserver.plan_handle';
END;

/*
The frame has the offsets of the statement that waited. The logging tables
don't store it, so a permanent session doesn't collect it.
*/
IF @keep_alive = 0
BEGIN
    SET @wait_actions = N', sqlserver.tsql_frame';
END;

/* This section sets up the event session definition */
IF @debug = 1 BEGIN RAISERROR(N'Setting up the event session', 0, 1) WITH NOWAIT; END;
SET @session_sql +=
        CASE
            WHEN LOWER(@event_type) LIKE N'%lock%'
            THEN N'
      ADD EVENT sqlserver.blocked_process_report
        (WHERE ( ' + @session_filter_blocking + N' ))'
            WHEN LOWER(@event_type) LIKE N'%quer%'
            THEN N'
      ADD EVENT sqlserver.module_end
        (SET collect_statement = 1
         ACTION (sqlserver.database_name, sqlserver.sql_text, sqlserver.plan_handle, sqlserver.query_hash_signed, sqlserver.query_plan_hash_signed' + @match_actions + N')
         WHERE ( ' + @session_filter + N' )),
      ADD EVENT sqlserver.rpc_completed
        (SET collect_statement = 1
         ACTION(sqlserver.database_name, sqlserver.sql_text, sqlserver.plan_handle, sqlserver.query_hash_signed, sqlserver.query_plan_hash_signed' + @match_actions + N')
         WHERE ( ' + @session_filter + N' )),
      ADD EVENT sqlserver.sp_statement_completed
        (SET collect_object_name = 1, collect_statement = 1
         ACTION(sqlserver.database_name, sqlserver.sql_text, sqlserver.plan_handle, sqlserver.query_hash_signed, sqlserver.query_plan_hash_signed' + @match_actions + N')
         WHERE ( ' + @session_filter + N' ))'
                   /*
                   sql_statement_completed has no object name to filter on. A
                   statement in a module raises sp_statement_completed.
                   */
                   + CASE
                         WHEN @object_name = N''
                         THEN N',
      ADD EVENT sqlserver.sql_statement_completed
        (SET collect_statement = 1
         ACTION(sqlserver.database_name, sqlserver.sql_text, sqlserver.plan_handle, sqlserver.query_hash_signed, sqlserver.query_plan_hash_signed' + @match_actions + N')
         WHERE ( ' + @session_filter_statement_completed + N' ))'
                         ELSE N''
                     END
                   + CASE
                         WHEN @skip_plans = 0
                         THEN N',
      ADD EVENT sqlserver.query_post_execution_showplan
        (
         ACTION(sqlserver.database_name, sqlserver.sql_text, sqlserver.plan_handle, sqlserver.query_hash_signed, sqlserver.query_plan_hash_signed' + @match_actions + N')
         WHERE ( ' + @session_filter_query_plans + N' ))'
                         ELSE N''
                     END
            WHEN LOWER(@event_type) LIKE N'%wait%'
            AND  @v > 11
            THEN N'
      ADD EVENT sqlos.wait_completed
        (SET collect_wait_resource = 1
         ACTION (sqlserver.database_name, sqlserver.plan_handle, sqlserver.query_hash_signed, sqlserver.query_plan_hash_signed' + @wait_actions + N')
         WHERE ( ' + @session_filter_waits + N' ))'
            WHEN LOWER(@event_type) LIKE N'%wait%'
            AND  @v = 11
            THEN N'
      ADD EVENT sqlos.wait_info
        (
         ACTION (sqlserver.database_name, sqlserver.plan_handle, sqlserver.query_hash_signed, sqlserver.query_plan_hash_signed' + @wait_actions + N')
         WHERE ( ' + @session_filter_waits + N'            AND opcode = 1 ))'
            WHEN LOWER(@event_type) LIKE N'%recomp%'
            THEN CASE
                     WHEN @compile_events = 1
                     THEN N'
      ADD EVENT sqlserver.sql_statement_post_compile
        (SET collect_object_name = 1, collect_statement = 1
         ACTION(sqlserver.database_name' + @compile_actions + N')
         WHERE ( ' + @session_filter + N' ))'
                     ELSE N'
      ADD EVENT sqlserver.sql_statement_recompile
        (SET collect_object_name = 1, collect_statement = 1
         ACTION(sqlserver.database_name)
         WHERE ( ' + @session_filter_recompile + N' ))'
                 END
            WHEN (LOWER(@event_type) LIKE N'%comp%'
            AND   LOWER(@event_type) NOT LIKE N'%re%')
            THEN CASE
                     WHEN @compile_events = 1
                     THEN N'
      ADD EVENT sqlserver.sql_statement_post_compile
        (SET collect_object_name = 1, collect_statement = 1
         ACTION(sqlserver.database_name' + @compile_actions + N')
         WHERE ( ' + @session_filter + N' ))'
                     ELSE
                     /* this event has no object_name, so @object_name leaves it out */
                     CASE
                         WHEN @object_name = N''
                         THEN N'
      ADD EVENT sqlserver.uncached_sql_batch_statistics
        (
         ACTION(sqlserver.database_name)
         WHERE ( ' + @session_filter_recompile + N' )),'
                         ELSE N''
                     END + N'
      ADD EVENT sqlserver.sql_statement_recompile
        (SET collect_object_name = 1, collect_statement = 1
         ACTION(sqlserver.database_name)
         WHERE ( ' + @session_filter_recompile + N' ))'
                 END
                + CASE
                      WHEN @parameterization_events = 1
                      THEN N',
      ADD EVENT sqlserver.query_parameterization_data
        (
         ACTION (sqlserver.database_name, sqlserver.plan_handle, sqlserver.sql_text)
         WHERE ( ' + @session_filter_parameterization + N' ))'
                      ELSE N''
                 END
            ELSE N'i have no idea what i''m doing.'
        END;
/* End event session definition */


/* This creates the event session */
SET @session_sql += @session_with;

/*
A pure collector run — output database and schema set, @keep_alive = 0,
not cleaning up — GOTOs straight to the harvesting loop, which only
reads keeper_HumanEvents_ sessions. The throwaway GUID session this
would create is never read by that loop and never dropped by this
invocation (the teardown sits above the GOTO label), so it just ran
uselessly until a later invocation's startup cleanup reaped it.
@keep_alive = 1 with an output database still creates its session here:
that is the single-call create-and-collect path.
*/
IF
(
       @output_database_name <> N''
   AND @output_schema_name <> N''
   AND
   (
       (@cleanup = 0 AND @keep_alive = 0)
    OR @cleanup = 1
   )
)
BEGIN
    IF @debug = 1 BEGIN RAISERROR(N'Collector run: skipping throwaway session creation', 0, 1) WITH NOWAIT; END;
END;
ELSE
BEGIN
    IF @debug = 1
    BEGIN
        /*
        RAISERROR cuts messages at 2,047 characters, which lost the
        target and WITH clause of longer sessions, and PRINT cuts at
        4,000. Print the DDL in tiles of at most 4,000 characters, each
        ending at the last line break before the boundary so a tile
        never splits a token, however long the session gets.
        */
        DECLARE
            @print_pos integer = 1,
            @print_len integer = LEN(@session_sql),
            @print_take integer = 0,
            @print_break integer = 0;

        WHILE @print_pos <= @print_len
        BEGIN
            SELECT
                @print_take = 4000,
                @print_break = 0;

            IF @print_pos + 3999 < @print_len
            BEGIN
                /* Position of the last line break inside this tile, counted from the end */
                SELECT
                    @print_break =
                        CHARINDEX
                        (
                            NCHAR(10),
                            REVERSE(SUBSTRING(@session_sql, @print_pos, 4000))
                        );
            END;

            /* No line break in the tile means a hard split at 4,000 */
            IF @print_break > 0
            BEGIN
                SELECT
                    @print_take = 4000 - @print_break;
            END;

            PRINT SUBSTRING(@session_sql, @print_pos, @print_take);

            /* A tile that ended at a line break skips the break itself */
            SELECT
                @print_pos += @print_take + CASE WHEN @print_break > 0 THEN 1 ELSE 0 END;
        END;
    END;
    IF @rds_requested_memory_kb = 102400
    BEGIN
        RAISERROR(N'Amazon RDS allows 4 MB of session memory.', 0, 1) WITH NOWAIT;
    END;
    ELSE IF @rds_requested_memory_kb IS NOT NULL
    BEGIN
        RAISERROR(N'Amazon RDS allows 4 MB of session memory, so @max_memory_kb was lowered from %I64d to 4096.', 10, 1, @rds_requested_memory_kb) WITH NOWAIT;
    END;

    /*
    An existing session with the same name is dropped here, right before
    this run creates its replacement, and not during the checks above.
    A call that a later check rejects (a mistyped @output_schema_name with
    @keep_alive = 1, for example) used to drop the running keeper session
    and its collected events first, and then raise.
    */
    IF @debug = 1 BEGIN RAISERROR(N'Make sure the session doesn''t exist already', 0, 1) WITH NOWAIT; END;

    /*
    CREATE EVENT SESSION can refuse a definition, for a tiny @max_memory_kb for
    one. Create a keeper definition under a throwaway name first, so a refusal
    leaves the old session and its events in place.
    */
    IF @keep_alive = 1
    BEGIN
        SET @trial_name = N'HumanEvents_trial_' + REPLACE(CONVERT(nvarchar(36), NEWID()), N'-', N'') + N'_' + CONVERT(nvarchar(11), @@SPID);
        SET @trial_sql = REPLACE(@session_sql, N'CREATE EVENT SESSION ' + @session_name, N'CREATE EVENT SESSION ' + @trial_name);
        EXECUTE (@trial_sql);

        SET @trial_sql = REPLACE(@drop_sql, @session_name, @trial_name);
        EXECUTE (@trial_sql);
    END;

    IF @azure = 0
    BEGIN
        IF EXISTS
        (
            SELECT
                1/0
            FROM sys.server_event_sessions AS ses
            LEFT JOIN sys.dm_xe_sessions AS dxs
              ON dxs.name = ses.name
            WHERE ses.name = @session_name
        )
        BEGIN
            RAISERROR(N'A session with the name %s already exists. dropping.', 0, 1, @session_name) WITH NOWAIT;

            EXECUTE sys.sp_executesql
                @drop_sql;
        END;
    END;
    ELSE
    BEGIN
        IF EXISTS
        (
            SELECT
                1/0
            FROM sys.database_event_sessions AS ses
            LEFT JOIN sys.dm_xe_database_sessions AS dxs
              ON dxs.name = ses.name
            WHERE ses.name = @session_name
        )
        BEGIN
            IF @debug = 1 BEGIN RAISERROR(N'A session with the name %s already exists. dropping.', 0, 1, @session_name) WITH NOWAIT; END;

            EXECUTE sys.sp_executesql
                @drop_sql;
        END;
    END;

    EXECUTE (@session_sql);

    /*
    The session is this call's own from here, so the error handler may
    remove it, a failed start included.
    */
    SET @session_created = 1;

    /*
    The folder of the error log is where a file name without a path goes.
    The separator is a backslash on Windows and a slash on Linux.
    */
    IF  @keep_alive = 0
    AND @azure = 0
    AND LOWER(@target_output) = N'event_file'
    BEGIN
        SET @errorlog = CONVERT(nvarchar(4000), SERVERPROPERTY('ErrorLogFileName'));
        SET @xel_pattern =
            LEFT(@errorlog, LEN(@errorlog) - CHARINDEX(N'\', REPLACE(REVERSE(@errorlog), N'/', N'\')) + 1) +
            @session_name +
            N'_0_*.xel';
    END;

    /* This starts the event session */
    IF @debug = 1 BEGIN RAISERROR(@start_sql, 0, 1) WITH NOWAIT; END;
    BEGIN TRY
        EXECUTE (@start_sql);
    END TRY
    BEGIN CATCH
        /* 25705: a logging run saw the new session and started it first */
        IF ERROR_NUMBER() <> 25705
        BEGIN
            THROW;
        END;
    END CATCH;

    /* The first file is gone at the end if the session rolled over all of its files */
    IF  @keep_alive = 0
    AND @azure = 0
    AND LOWER(@target_output) = N'event_file'
    BEGIN
        SELECT
            @first_event_file =
                CONVERT
                (
                    xml,
                    t.target_data
                ).value('(/EventFileTarget/File/@name)[1]', 'nvarchar(260)')
        FROM sys.dm_xe_session_targets AS t
        JOIN sys.dm_xe_sessions AS s
          ON s.address = t.event_session_address
        WHERE s.name = @session_name
        AND   t.target_name = N'event_file';
    END;
END;

/* bail out here if we want to keep the session and not log to tables*/
IF  @keep_alive = 1
AND @output_database_name = N''
AND @output_schema_name IN (N'', N'dbo')
BEGIN
    IF @debug = 1
    BEGIN
        RAISERROR(N'Session %s created, exiting.', 0, 1, @session_name) WITH NOWAIT;
        RAISERROR(N'To collect data from it, run this proc from an agent job with an output database and schema name', 0, 1) WITH NOWAIT;
        RAISERROR(N'Alternately, you can watch live data stream in by accessing the GUI', 0, 1) WITH NOWAIT;
        RAISERROR(N'Just don''t forget to stop it when you''re done with it!', 0, 1) WITH NOWAIT;
    END;
    RETURN;
END;

/*
xml holds 128 levels of nesting, and one deep actual plan is enough to stop the
whole ring buffer document from converting. This takes out the events that don't
convert and converts the rest. The logging loop below uses it too.
*/
SET @ring_buffer_sql = N'
DECLARE
    @event_start bigint,
    @event_end bigint,
    @copy_from bigint = 1,
    @events nvarchar(max) = N'''';

SET @skipped_events = 0;
SET @event_start = CHARINDEX(N''<event '' COLLATE Latin1_General_BIN2, @target_data);

WHILE @event_start > 0
BEGIN
    SET @event_end = CHARINDEX(N''</event>'' COLLATE Latin1_General_BIN2, @target_data, @event_start) + 8;

    /* the wrapper keeps the event as deep as it is in the whole document */
    IF TRY_CONVERT(xml, N''<RingBufferTarget>'' + SUBSTRING(@target_data, @event_start, @event_end - @event_start) + N''</RingBufferTarget>'') IS NULL
    BEGIN
        SELECT
            @events += SUBSTRING(@target_data, @copy_from, @event_start - @copy_from),
            @copy_from = @event_end,
            @skipped_events += 1;
    END;

    SET @event_start = CHARINDEX(N''<event '' COLLATE Latin1_General_BIN2, @target_data, @event_end);
END;

SET @events += SUBSTRING(@target_data, @copy_from, DATALENGTH(@target_data) / 2);

/* CONVERT, so a document that is broken in some other way still raises its error */
UPDATE
    x
SET
    x.x = CONVERT(xml, @events)
FROM #x AS x;';

/*
If we're writing to a table, we don't want to do anything else
Or anything else after this, really
We want the session to get set up
*/
IF @debug = 1 BEGIN RAISERROR(N'Do we skip to the GOTO and log tables?', 0, 1) WITH NOWAIT; END;
IF
(
        @output_database_name <> N''
    AND @output_schema_name <> N''
    AND @cleanup = 0
)
BEGIN
    IF @debug = 1 BEGIN RAISERROR(N'Skipping all the other stuff and going to data logging', 0, 1) WITH NOWAIT; END;
    GOTO output_results;
    RETURN;
END;


/* just finishing up the second coat now */
IF @debug = 1 BEGIN RAISERROR(N'Do we skip to the GOTO and cleanup?', 0, 1) WITH NOWAIT; END;
IF
(
        @output_database_name <> N''
    AND @output_schema_name <> N''
    AND @cleanup = 1
)
BEGIN
    IF @debug = 1 BEGIN RAISERROR(N'Skipping all the other stuff and going to cleanup', 0, 1) WITH NOWAIT; END;
    GOTO cleanup;
    RETURN;
END;

/* NOW WE WAIT, MR. BOND */
WAITFOR DELAY @waitfor;


/* Dump whatever we got into a temp table */
IF LOWER(@target_output) = N'ring_buffer'
BEGIN
    SET @target_data = NULL;

    IF @azure = 0
    BEGIN
        SELECT
            @target_data =
                CONVERT
                (
                    nvarchar(max),
                    t.target_data
                )
        FROM sys.dm_xe_session_targets AS t
        JOIN sys.dm_xe_sessions AS s
          ON s.address = t.event_session_address
        WHERE s.name = @session_name
        AND   t.target_name = N'ring_buffer';
    END;
    ELSE
    BEGIN
        SELECT
            @target_data =
                CONVERT
                (
                    nvarchar(max),
                    t.target_data
                )
        FROM sys.dm_xe_database_session_targets AS t
        JOIN sys.dm_xe_database_sessions AS s
          ON s.address = t.event_session_address
        WHERE s.name = @session_name
        AND   t.target_name = N'ring_buffer';
    END;

    INSERT
        #x WITH(TABLOCK)
    (
        x
    )
    SELECT
        x =
            TRY_CONVERT
            (
                xml,
                @target_data
            )
    WHERE @target_data IS NOT NULL;

    IF EXISTS
    (
        SELECT
            1/0
        FROM #x AS x
        WHERE x.x IS NULL
    )
    BEGIN
        EXECUTE sys.sp_executesql
            @ring_buffer_sql,
          N'@target_data nvarchar(max), @skipped_events bigint OUTPUT',
            @target_data,
            @skipped_events OUTPUT;
    END;
END;
ELSE IF LOWER(@target_output) = N'event_file'
BEGIN
    /*
    Read from event file target
    Azure SQL Database and Managed Instance are not supported for event_file

    The newest events can still be in the buffers of the session. Reading its
    targets flushes them to the file, so do that before reading the file.
    */
    SELECT
        @target_data =
            CONVERT
            (
                nvarchar(max),
                t.target_data
            )
    FROM sys.dm_xe_session_targets AS t
    JOIN sys.dm_xe_sessions AS s
      ON s.address = t.event_session_address
    WHERE s.name = @session_name
    AND   t.target_name = N'event_file';

    INSERT
        #x WITH(TABLOCK)
    (
        x,
        file_name
    )
    SELECT
        x =
            TRY_CONVERT
            (
                xml,
                f.event_data
            ),
        f.file_name
    FROM sys.fn_xe_file_target_read_file
    (
        @rds_log_folder + @session_name + N'_0_*.xel',
        NULL,
        NULL,
        NULL
    ) AS f;

    /* A session has at most 5 files, and removes the oldest one to start another */
    IF  @first_event_file <> N''
    AND EXISTS
    (
        SELECT
            1/0
        FROM #x AS x
    )
    AND NOT EXISTS
    (
        SELECT
            1/0
        FROM #x AS x
        WHERE x.file_name = @first_event_file
    )
    BEGIN
        RAISERROR(N'Warning: session %s filled its 5 event files, so SQL Server removed the oldest ones. The earliest events are missing, and counts and totals are not complete. Use a shorter @seconds_sample, tighter filters, or, for queries, @skip_plans = 1.', 10, 1, @session_name) WITH NOWAIT;
    END;

    /* NULL is an event that xml can't hold, usually a deeply nested plan */
    DELETE
        x
    FROM #x AS x
    WHERE x.x IS NULL;

    SET @skipped_events = ROWCOUNT_BIG();
END;

IF @skipped_events > 0
BEGIN
    RAISERROR(N'Warning: skipped %I64d events that can''t be converted to xml, usually an actual plan nested deeper than xml allows (128 levels). Use @skip_plans = 1 to not collect plans.', 10, 1, @skipped_events) WITH NOWAIT;
END;


/*
sys.dm_xe_session_targets returns about 4 MB of ring buffer XML at
most, and it returns the oldest events. Past that it marks the XML
truncated="1" and the newest events are missing, so say so rather than
return incomplete results that look complete.
*/
IF  LOWER(@target_output) = N'ring_buffer'
AND EXISTS
(
    SELECT
        1/0
    FROM #x AS x
    WHERE x.x.exist('/RingBufferTarget[@truncated = "1"]') = 1
)
BEGIN
    RAISERROR(N'Warning: the ring buffer XML for session %s was truncated, so the newest events are missing and counts and totals are not complete. Use @target_output = N''event_file'' (not on Azure SQL Database or Managed Instance), a shorter @seconds_sample, tighter filters, or @skip_plans = 1.%s', 10, 1, @session_name, @rds_ring_note) WITH NOWAIT;
END;

/*
Events can also be lost before they are read: the session drops them when its
buffers are full, and the ring buffer removes the oldest ones when it is full.
*/
IF @azure = 0
BEGIN
    SELECT
        @dropped_events = s.dropped_event_count,
        @largest_dropped_bytes = s.largest_event_dropped_size,
        @dropped_too_big =
            CASE
                WHEN s.largest_event_dropped_size > s.regular_buffer_size
                AND  s.largest_event_dropped_size > s.large_buffer_size
                THEN 1
                ELSE 0
            END
    FROM sys.dm_xe_sessions AS s
    WHERE s.name = @session_name;
END;
ELSE
BEGIN
    SELECT
        @dropped_events = s.dropped_event_count,
        @largest_dropped_bytes = s.largest_event_dropped_size,
        @dropped_too_big =
            CASE
                WHEN s.largest_event_dropped_size > s.regular_buffer_size
                AND  s.largest_event_dropped_size > s.large_buffer_size
                THEN 1
                ELSE 0
            END
    FROM sys.dm_xe_database_sessions AS s
    WHERE s.name = @session_name;
END;

/*
An event bigger than every buffer never fits, so event_file can't help. In a
sample with plans that is nearly always a plan event, which no count uses.
*/
IF  @dropped_events > 0
AND @dropped_too_big = 1
AND @skip_plans = 0
AND LOWER(@event_type) LIKE N'%quer%'
BEGIN
    SELECT
        @dropped_advice =
            CASE
                WHEN @rds = 1
                THEN N'Use @skip_plans = 1 if you don''t need plans.'
                ELSE N'Use a larger @max_memory_kb, or @skip_plans = 1 if you don''t need plans.'
            END,
        @dropped_incomplete =
            CASE
                WHEN @match_grants = 1
                THEN N'plans and memory grants, and with @requested_memory_mb their executions too'
                ELSE N'plans and memory grants, not executions'
            END;

    RAISERROR(N'Warning: session %s dropped %I64d events. The largest was %I64d bytes, too big for the session, so it was most likely an actual plan. Lost plan events leave out %s. If other events were lost too, counts and totals are too low. %s', 10, 1, @session_name, @dropped_events, @largest_dropped_bytes, @dropped_incomplete, @dropped_advice) WITH NOWAIT;

    /* said already, so the next check is only about the ring buffer */
    SET @dropped_events = 0;
END;

IF  @dropped_events > 0
OR  EXISTS
(
    SELECT
        1/0
    FROM #x AS x
    WHERE x.x.exist('/RingBufferTarget[@droppedCount > 0]') = 1
    /* a full ring buffer removes old events without counting them as dropped */
    OR    x.x.value('(/RingBufferTarget/@totalEventsProcessed)[1]', 'bigint') >
          x.x.value('(/RingBufferTarget/@eventCount)[1]', 'bigint')
)
BEGIN
    SELECT
        /* with plans on, the lost events can all be plan events */
        @dropped_incomplete =
            CASE
                WHEN @skip_plans = 0
                AND  LOWER(@event_type) LIKE N'%quer%'
                THEN N'counts, totals or plans are not complete'
                ELSE N'counts and totals are not complete'
            END,
        @dropped_advice =
            CASE
                WHEN LOWER(@target_output) = N'ring_buffer'
                THEN N'@target_output = N''event_file'' (not on Azure SQL Database or Managed Instance), '
                ELSE N''
            END;

    RAISERROR(N'Warning: session %s dropped events, so %s. Use %sa shorter @seconds_sample, or tighter filters.%s', 10, 1, @session_name, @dropped_incomplete, @dropped_advice, @rds_ring_note) WITH NOWAIT;
END;


/*
Parse XML events based on target output type
ring_buffer wraps events in RingBufferTarget node, event_file does not

Every .value() call reads its whole xml document again, so a query sample
keeps the actual plan apart from the rest of the event.
*/
IF LOWER(@target_output) = N'ring_buffer'
BEGIN
    INSERT
        #human_events_xml WITH(TABLOCK)
    (
        human_events_xml,
        showplan_xml
    )
    SELECT
        human_events_xml =
            CASE
                WHEN @skip_plans = 0
                AND  LOWER(@event_type) LIKE N'%quer%'
                THEN e.x.query('<event>{@*, *[not(@name = "showplan_xml")]}</event>')
                ELSE e.x.query('.')
            END,
        showplan_xml =
            CASE
                WHEN @skip_plans = 0
                AND  LOWER(@event_type) LIKE N'%quer%'
                THEN e.x.query('(data[@name = "showplan_xml"]/value/*)[1]')
            END
    FROM #x AS x
    CROSS APPLY x.x.nodes('/RingBufferTarget/event') AS e(x);
END;
ELSE IF LOWER(@target_output) = N'event_file'
BEGIN
    INSERT
        #human_events_xml WITH(TABLOCK)
    (
        human_events_xml,
        showplan_xml
    )
    SELECT
        human_events_xml =
            CASE
                WHEN @skip_plans = 0
                AND  LOWER(@event_type) LIKE N'%quer%'
                THEN e.x.query('<event>{@*, *[not(@name = "showplan_xml")]}</event>')
                ELSE e.x.query('.')
            END,
        showplan_xml =
            CASE
                WHEN @skip_plans = 0
                AND  LOWER(@event_type) LIKE N'%quer%'
                THEN e.x.query('(data[@name = "showplan_xml"]/value/*)[1]')
            END
    FROM #x AS x
    CROSS APPLY x.x.nodes('/event') AS e(x);
END;


IF @debug = 1
BEGIN
    SELECT N'#human_events_xml' AS table_name, hex.* FROM #human_events_xml AS hex;
END;


/*
This is where magic will happen
*/
IF LOWER(@event_type) LIKE N'%quer%'
BEGIN
    WITH
        queries AS
    (
        SELECT
            event_time =
                DATEADD
                (
                    MINUTE,
                    DATEDIFF
                    (
                        MINUTE,
                        GETUTCDATE(),
                        SYSDATETIME()
                    ),
                    oa.c.value('@timestamp', 'datetime2')
                ),
            event_type = oa.c.value('@name', 'sysname'),
            database_name = oa.c.value('(action[@name="database_name"]/value/text())[1]', 'sysname'),
            /*
            Plan events say "Dynamic SQL" for every statement outside a module.
            Statement events say it for EXECUTE (N'...') but not for sp_executesql.
            Neither tells dynamic SQL from an ad hoc batch, so it isn't shown.
            */
            object_name =
                NULLIF
                (
                    oa.c.value('(data[@name="object_name"]/value/text())[1]', 'sysname'),
                    N'Dynamic SQL'
                ),
            object_id = oa.c.value('(data[@name="object_id"]/value/text())[1]', 'bigint'),
            sql_text = oa.c.value('(action[@name="sql_text"]/value/text())[1]', 'nvarchar(max)'),
            statement = oa.c.value('(data[@name="statement"]/value/text())[1]', 'nvarchar(max)'),
            showplan_xml = CASE WHEN @skip_plans = 0 THEN xet.showplan_xml ELSE N'<skip>Skipped Plans</skip>' END,
            cpu_ms = oa.c.value('(data[@name="cpu_time"]/value/text())[1]', 'bigint') / 1000.,
            logical_reads = (oa.c.value('(data[@name="logical_reads"]/value/text())[1]', 'bigint') * 8) / 1024.,
            physical_reads = (oa.c.value('(data[@name="physical_reads"]/value/text())[1]', 'bigint') * 8) / 1024.,
            duration_ms = oa.c.value('(data[@name="duration"]/value/text())[1]', 'bigint') / 1000.,
            writes = (oa.c.value('(data[@name="writes"]/value/text())[1]', 'bigint') * 8) / 1024.,
            spills_mb = (oa.c.value('(data[@name="spills"]/value/text())[1]', 'bigint') * 8) / 1024.,
            row_count = oa.c.value('(data[@name="row_count"]/value/text())[1]', 'bigint'),
            estimated_rows = oa.c.value('(data[@name="estimated_rows"]/value/text())[1]', 'bigint'),
            dop = oa.c.value('(data[@name="dop"]/value/text())[1]', 'integer'),
            serial_ideal_memory_mb = oa.c.value('(data[@name="serial_ideal_memory_kb"]/value/text())[1]', 'bigint') / 1024.,
            requested_memory_mb = oa.c.value('(data[@name="requested_memory_kb"]/value/text())[1]', 'bigint') / 1024.,
            used_memory_mb = oa.c.value('(data[@name="used_memory_kb"]/value/text())[1]', 'bigint') / 1024.,
            ideal_memory_mb = oa.c.value('(data[@name="ideal_memory_kb"]/value/text())[1]', 'bigint') / 1024.,
            granted_memory_mb = oa.c.value('(data[@name="granted_memory_kb"]/value/text())[1]', 'bigint') / 1024.,
            query_plan_hash_signed =
                CONVERT
                (
                    binary(8),
                    oa.c.value('(action[@name="query_plan_hash_signed"]/value/text())[1]', 'bigint')
                ),
            query_hash_signed =
                CONVERT
                (
                    binary(8),
                    oa.c.value('(action[@name="query_hash_signed"]/value/text())[1]', 'bigint')
                ),
            plan_handle = oa.c.value('xs:hexBinary((action[@name="plan_handle"]/value/text())[1])', 'varbinary(64)'),
            session_id = CASE WHEN @match_grants = 1 THEN oa.c.value('(action[@name="session_id"]/value/text())[1]', 'integer') END,
            request_id = CASE WHEN @match_grants = 1 THEN oa.c.value('(action[@name="request_id"]/value/text())[1]', 'integer') END,
            event_sequence = CASE WHEN @match_grants = 1 THEN oa.c.value('(action[@name="event_sequence"]/value/text())[1]', 'decimal(20,0)') END
        FROM #human_events_xml AS xet
        OUTER APPLY xet.human_events_xml.nodes('//event') AS oa(c)
        WHERE oa.c.exist('(action[@name="query_hash_signed"]/value[. != 0])') = 1
    )
    SELECT
        q.*,
        /*
        The group key, next to the hashes. Ad hoc statements have no object
        name. An object id tells same-named modules of two schemas apart; for ad
        hoc text it differs from one text to the next, so it isn't used there.
        */
        group_database =
            ISNULL(q.database_name, N''),
        group_object =
            ISNULL(q.object_name, N''),
        group_object_id =
            CASE
                WHEN ISNULL(q.object_name, N'') = N''
                THEN 0
                ELSE ISNULL(q.object_id, 0)
            END
    INTO #queries
    FROM queries AS q;

    IF @debug = 1 BEGIN SELECT N'#queries' AS table_name, q.* FROM #queries AS q; END;

    /*
    The plan events are filtered on @requested_memory_mb, the statement events
    can't be. Keep the executions that have their own plan event: the last event
    of the same query in the same request, before the statement event.
    */
    IF @match_grants = 1
    BEGIN
        WITH
            executions AS
        (
            SELECT
                q.event_type,
                previous_event_type =
                    LAG(q.event_type) OVER
                    (
                        PARTITION BY
                            q.session_id,
                            q.request_id,
                            q.query_hash_signed,
                            q.query_plan_hash_signed
                        ORDER BY
                            q.event_sequence
                    )
            FROM #queries AS q
        )
        DELETE
            e
        FROM executions AS e
        WHERE e.event_type <> N'query_post_execution_showplan'
        AND   ISNULL(e.previous_event_type, N'') <> N'query_post_execution_showplan';
    END;

    /*
    Events without a query hash can't be grouped, so say how many there were.
    Plan events and module_end only repeat a statement or call that is counted.
    EXECUTE and an RPC call that finished never have a hash either, but the
    statements in them do, so counting them would say that work is missing.
    SET, DECLARE and IF have no hash and take microseconds, hence the 1 ms.
    */
    SELECT
        @no_hash_events = COUNT_BIG(*),
        @no_hash_duration_ms =
            CONVERT
            (
                nvarchar(30),
                CONVERT
                (
                    decimal(19,0),
                    SUM(oa.c.value('(data[@name="duration"]/value/text())[1]', 'bigint')) / 1000.
                )
            )
    FROM #human_events_xml AS xet
    CROSS APPLY xet.human_events_xml.nodes('//event') AS oa(c)
    WHERE
    (
          oa.c.exist('@name[. = ("sp_statement_completed", "sql_statement_completed")]') = 1
      AND UPPER(LEFT(LTRIM(ISNULL(oa.c.value('(data[@name="statement"]/value/text())[1]', 'nvarchar(max)'), N'')), 4)) <> N'EXEC'
      OR  oa.c.exist('@name[. = "rpc_completed"]') = 1
      AND oa.c.exist('(data[@name="result"]/text[. = "OK"])') = 0
    )
    AND   oa.c.exist('(action[@name="query_hash_signed"]/value[. != 0])') = 0
    AND   oa.c.value('(data[@name="duration"]/value/text())[1]', 'bigint') >= 1000
    AND   oa.c.exist('(data[@name="object_name"]/value[. = "sp_HumanEvents"])') = 0;

    IF @no_hash_events > 0
    BEGIN
        RAISERROR(N'%I64d statements and RPC calls of 1 ms or longer had no query hash and are not in the results (%s ms in total). These can be cursor OPEN and FETCH, CREATE INDEX, WAITFOR, or RPC calls that timed out.', 10, 1, @no_hash_events, @no_hash_duration_ms) WITH NOWAIT;
    END;

    /*
    The text of a plan comes from an execution of that same plan handle. Another
    handle of the hash pair can have other literals, so it is only a fallback.

    Add attribute StatementId to query plan if it is missing (versions before 2019)
    */
    IF @skip_plans = 0
    BEGIN
        WITH
            XMLNAMESPACES(DEFAULT 'http://schemas.microsoft.com/sqlserver/2004/07/showplan')
        UPDATE
            q1
        SET
            showplan_xml.modify('insert attribute StatementId {"1"}
                                 into (/ShowPlanXML/BatchSequence/Batch/Statements/StmtSimple)[1]')
        FROM #queries AS q1
        CROSS APPLY
        (
            SELECT TOP (1)
                statement_text = q2.statement
            FROM #queries AS q2
            WHERE q1.query_hash_signed = q2.query_hash_signed
            AND   q1.query_plan_hash_signed = q2.query_plan_hash_signed
            AND   q1.group_database = q2.group_database
            AND   q1.group_object = q2.group_object
            AND   q1.group_object_id = q2.group_object_id
            AND   q2.statement IS NOT NULL
            ORDER BY
                CASE
                    WHEN q2.plan_handle = q1.plan_handle
                    THEN 0
                    ELSE 1
                END,
                q2.event_time DESC
        ) AS q2
        WHERE q1.showplan_xml IS NOT NULL
        AND   q1.showplan_xml.exist('/ShowPlanXML/BatchSequence/Batch/Statements/StmtSimple/@StatementId') = 0;

        /* Add attribute StatementText to query plan if it is missing (all versions) */
        WITH
            XMLNAMESPACES(DEFAULT 'http://schemas.microsoft.com/sqlserver/2004/07/showplan')
        UPDATE
            q1
        SET showplan_xml.modify('insert attribute StatementText {sql:column("q2.statement_text")}
                                 into (/ShowPlanXML/BatchSequence/Batch/Statements/StmtSimple)[1]')
        FROM #queries AS q1
        CROSS APPLY
        (
            SELECT TOP (1)
                statement_text = q2.statement
            FROM #queries AS q2
            WHERE q1.query_hash_signed = q2.query_hash_signed
            AND   q1.query_plan_hash_signed = q2.query_plan_hash_signed
            AND   q1.group_database = q2.group_database
            AND   q1.group_object = q2.group_object
            AND   q1.group_object_id = q2.group_object_id
            AND   q2.statement IS NOT NULL
            ORDER BY
                CASE
                    WHEN q2.plan_handle = q1.plan_handle
                    THEN 0
                    ELSE 1
                END,
                q2.event_time DESC
        ) AS q2
        WHERE q1.showplan_xml IS NOT NULL
        AND   q1.showplan_xml.exist('/ShowPlanXML/BatchSequence/Batch/Statements/StmtSimple/@StatementText') = 0;
    END;

    /*
    Statement events have the executions and their metrics, plan events have
    the plans and memory grants. Each kind has its own aggregate: counting both
    doubles the executions, and one aggregate over both reads the NULLs of
    metrics that the other kind has, which raises a warning on every sample.
    */
    WITH
        executions AS
    (
        SELECT
            q.query_plan_hash_signed,
            q.query_hash_signed,
            q.group_database,
            q.group_object,
            q.group_object_id,
            /* NULL sorts lowest here too, without a NULL in the aggregate */
            plan_handle = NULLIF(MAX(ISNULL(q.plan_handle, 0x)), 0x),
            total_cpu_ms = SUM(ISNULL(q.cpu_ms, 0.)),
            total_logical_reads_mb = SUM(ISNULL(q.logical_reads, 0.)),
            total_physical_reads_mb = SUM(ISNULL(q.physical_reads, 0.)),
            total_duration_ms = SUM(ISNULL(q.duration_ms, 0.)),
            total_writes_mb = SUM(ISNULL(q.writes, 0.)),
            total_spills_mb = SUM(ISNULL(q.spills_mb, 0.)),
            total_rows = SUM(ISNULL(q.row_count, 0.)),
            avg_cpu_ms = AVG(ISNULL(q.cpu_ms, 0.)),
            avg_logical_reads_mb = AVG(ISNULL(q.logical_reads, 0.)),
            avg_physical_reads_mb = AVG(ISNULL(q.physical_reads, 0.)),
            avg_duration_ms = AVG(ISNULL(q.duration_ms, 0.)),
            avg_writes_mb = AVG(ISNULL(q.writes, 0.)),
            avg_spills_mb = AVG(ISNULL(q.spills_mb, 0.)),
            avg_rows = AVG(CONVERT(decimal(19,0), ISNULL(q.row_count, 0))),
            executions =
                SUM
                (
                    CONVERT
                    (
                        bigint,
                        CASE
                            WHEN q.plan_handle IS NOT NULL
                            THEN 1
                            ELSE 0
                        END
                    )
                )
        FROM #queries AS q
        WHERE q.event_type <> N'query_post_execution_showplan'
        GROUP BY
            q.query_plan_hash_signed,
            q.query_hash_signed,
            q.group_database,
            q.group_object,
            q.group_object_id
    ),
        plans AS
    (
        SELECT
            p.query_plan_hash_signed,
            p.query_hash_signed,
            p.group_database,
            p.group_object,
            p.group_object_id,
            has_plan = MAX(p.has_plan),
            plan_handle = NULLIF(MAX(ISNULL(p.plan_handle, 0x)), 0x),
            captured_plan_handle =
                NULLIF
                (
                    MAX
                    (
                        CASE
                            WHEN p.has_plan = 1
                            THEN ISNULL(p.plan_handle, 0x)
                            ELSE 0x
                        END
                    ),
                    0x
                ),
            total_used_memory_mb = SUM(ISNULL(p.used_memory_mb, 0.)),
            total_granted_memory_mb = SUM(ISNULL(p.granted_memory_mb, 0.)),
            avg_used_memory_mb = AVG(ISNULL(p.used_memory_mb, 0.)),
            avg_granted_memory_mb = AVG(ISNULL(p.granted_memory_mb, 0.))
        FROM
        (
            SELECT
                q.query_plan_hash_signed,
                q.query_hash_signed,
                q.group_database,
                q.group_object,
                q.group_object_id,
                q.plan_handle,
                q.used_memory_mb,
                q.granted_memory_mb,
                has_plan =
                    CASE
                        WHEN q.showplan_xml.exist('*') = 1
                        THEN 1
                        ELSE 0
                    END
            FROM #queries AS q
            WHERE q.event_type = N'query_post_execution_showplan'
        ) AS p
        GROUP BY
            p.query_plan_hash_signed,
            p.query_hash_signed,
            p.group_database,
            p.group_object,
            p.group_object_id
    )
    SELECT
        query_plan_hash_signed = ISNULL(e.query_plan_hash_signed, p.query_plan_hash_signed),
        query_hash_signed = ISNULL(e.query_hash_signed, p.query_hash_signed),
        group_database = ISNULL(e.group_database, p.group_database),
        group_object = ISNULL(e.group_object, p.group_object),
        group_object_id = ISNULL(e.group_object_id, p.group_object_id),
        has_plan = ISNULL(p.has_plan, 0),
        /*
        One hash pair can have several plan handles, and only some of them
        have a captured plan (@requested_memory_mb filters the plan events).
        The join below keeps one handle, so take one that has a plan.
        */
        plan_handle =
            CASE
                WHEN p.captured_plan_handle IS NOT NULL
                THEN p.captured_plan_handle
                WHEN e.plan_handle > p.plan_handle
                OR   p.plan_handle IS NULL
                THEN e.plan_handle
                ELSE p.plan_handle
            END,
        e.total_cpu_ms,
        e.total_logical_reads_mb,
        e.total_physical_reads_mb,
        e.total_duration_ms,
        e.total_writes_mb,
        e.total_spills_mb,
        p.total_used_memory_mb,
        p.total_granted_memory_mb,
        e.total_rows,
        e.avg_cpu_ms,
        e.avg_logical_reads_mb,
        e.avg_physical_reads_mb,
        e.avg_duration_ms,
        e.avg_writes_mb,
        e.avg_spills_mb,
        p.avg_used_memory_mb,
        p.avg_granted_memory_mb,
        e.avg_rows,
        executions = ISNULL(e.executions, 0)
    INTO #totals
    FROM executions AS e
    FULL JOIN plans AS p
      ON  p.query_plan_hash_signed = e.query_plan_hash_signed
      AND p.query_hash_signed = e.query_hash_signed
      AND p.group_database = e.group_database
      AND p.group_object = e.group_object
      AND p.group_object_id = e.group_object_id;

    IF @debug = 1 BEGIN SELECT N'#totals' AS table_name, * FROM #totals AS t; END;

    WITH
        query_results AS
    (
        SELECT
            q.event_time,
            q.database_name,
            q.object_name,
            q2.statement_text,
            q.sql_text,
            showplan_xml =
                CASE
                    WHEN @skip_plans = 1
                    OR   q.showplan_xml.exist('*') = 1
                    THEN q.showplan_xml
                END,
            t.executions,
            t.total_cpu_ms,
            t.avg_cpu_ms,
            t.total_logical_reads_mb,
            t.avg_logical_reads_mb,
            t.total_physical_reads_mb,
            t.avg_physical_reads_mb,
            t.total_duration_ms,
            t.avg_duration_ms,
            t.total_writes_mb,
            t.avg_writes_mb,
            t.total_spills_mb,
            t.avg_spills_mb,
            t.total_used_memory_mb,
            t.avg_used_memory_mb,
            t.total_granted_memory_mb,
            t.avg_granted_memory_mb,
            t.total_rows,
            t.avg_rows,
            q.serial_ideal_memory_mb,
            q.requested_memory_mb,
            q.ideal_memory_mb,
            q.estimated_rows,
            q.dop,
            q.query_plan_hash_signed,
            q.query_hash_signed,
            q.plan_handle,
            /*
            #totals is one row per group. With @skip_plans = 1 the join
            lets every plan handle of that group through, so the plan
            handle stays out of the partition there; otherwise each plan
            handle came back as its own row carrying the whole group's
            totals.
            */
            n =
                ROW_NUMBER() OVER
                (
                    PARTITION BY
                        q.query_plan_hash_signed,
                        q.query_hash_signed,
                        q.group_database,
                        q.group_object,
                        q.group_object_id,
                        CASE
                            WHEN @skip_plans = 0
                            THEN q.plan_handle
                        END
                    ORDER BY
                        q.event_time DESC
                )
        FROM #queries AS q
        JOIN #totals AS t
          ON  q.query_hash_signed = t.query_hash_signed
          AND q.query_plan_hash_signed = t.query_plan_hash_signed
          AND q.group_database = t.group_database
          AND q.group_object = t.group_object
          AND q.group_object_id = t.group_object_id
          AND (q.plan_handle = t.plan_handle OR @skip_plans = 1)
        CROSS APPLY
        (
            SELECT TOP (1)
                statement_text =
                    q2.statement
            FROM #queries AS q2
            WHERE q.query_hash_signed = q2.query_hash_signed
            AND   q.query_plan_hash_signed = q2.query_plan_hash_signed
            AND   q.group_database = q2.group_database
            AND   q.group_object = q2.group_object
            AND   q.group_object_id = q2.group_object_id
            AND   q2.statement IS NOT NULL
            ORDER BY
                CASE
                    WHEN q2.plan_handle = q.plan_handle
                    THEN 0
                    ELSE 1
                END,
                q2.event_time DESC
        ) AS q2
        /*
        A group can have no plan at all: the plan event leaves out time in
        triggers, so it can be under @query_duration_ms when the statement
        isn't. @requested_memory_mb needs the plan to tell the grant.
        */
        WHERE q.showplan_xml.exist('*') = 1
        OR    @skip_plans = 1
        OR
        (
              t.has_plan = 0
          AND ISNULL(@requested_memory_mb, 0) = 0
        )
    )
    SELECT
        q.event_time,
        q.database_name,
        q.object_name,
        statement_text =
            (
                SELECT
                    [processing-instruction(statement_text)] =
                        REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                        REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                        REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                            q.statement_text COLLATE Latin1_General_BIN2,
                        NCHAR(31),N'?'),NCHAR(30),N'?'),NCHAR(29),N'?'),NCHAR(28),N'?'),NCHAR(27),N'?'),NCHAR(26),N'?'),NCHAR(25),N'?'),NCHAR(24),N'?'),NCHAR(23),N'?'),NCHAR(22),N'?'),
                        NCHAR(21),N'?'),NCHAR(20),N'?'),NCHAR(19),N'?'),NCHAR(18),N'?'),NCHAR(17),N'?'),NCHAR(16),N'?'),NCHAR(15),N'?'),NCHAR(14),N'?'),NCHAR(12),N'?'),
                        NCHAR(11),N'?'),NCHAR(8),N'?'),NCHAR(7),N'?'),NCHAR(6),N'?'),NCHAR(5),N'?'),NCHAR(4),N'?'),NCHAR(3),N'?'),NCHAR(2),N'?'),NCHAR(1),N'?'),NCHAR(0),N'?'), N'?>', N'? >')
                FOR XML
                    PATH(N''),
                    TYPE
            ),
        sql_text =
            (
                SELECT
                    [processing-instruction(sql_text)] =
                        REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                        REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                        REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                            q.sql_text COLLATE Latin1_General_BIN2,
                        NCHAR(31),N'?'),NCHAR(30),N'?'),NCHAR(29),N'?'),NCHAR(28),N'?'),NCHAR(27),N'?'),NCHAR(26),N'?'),NCHAR(25),N'?'),NCHAR(24),N'?'),NCHAR(23),N'?'),NCHAR(22),N'?'),
                        NCHAR(21),N'?'),NCHAR(20),N'?'),NCHAR(19),N'?'),NCHAR(18),N'?'),NCHAR(17),N'?'),NCHAR(16),N'?'),NCHAR(15),N'?'),NCHAR(14),N'?'),NCHAR(12),N'?'),
                        NCHAR(11),N'?'),NCHAR(8),N'?'),NCHAR(7),N'?'),NCHAR(6),N'?'),NCHAR(5),N'?'),NCHAR(4),N'?'),NCHAR(3),N'?'),NCHAR(2),N'?'),NCHAR(1),N'?'),NCHAR(0),N'?'), N'?>', N'? >')
                FOR XML
                    PATH(N''),
                    TYPE
            ),
        q.showplan_xml,
        q.executions,
        q.total_cpu_ms,
        q.avg_cpu_ms,
        q.total_logical_reads_mb,
        q.avg_logical_reads_mb,
        q.total_physical_reads_mb,
        q.avg_physical_reads_mb,
        q.total_duration_ms,
        q.avg_duration_ms,
        q.total_writes_mb,
        q.avg_writes_mb,
        q.total_spills_mb,
        q.avg_spills_mb,
        q.total_used_memory_mb,
        q.avg_used_memory_mb,
        q.total_granted_memory_mb,
        q.avg_granted_memory_mb,
        q.total_rows,
        q.avg_rows,
        q.serial_ideal_memory_mb,
        q.requested_memory_mb,
        q.ideal_memory_mb,
        q.estimated_rows,
        q.dop,
        q.query_plan_hash_signed,
        q.query_hash_signed,
        q.plan_handle
    FROM query_results AS q
    WHERE q.n = 1
    ORDER BY
         /*
         event_time gets its own sort key because it is a datetime2 and the
         CASE below is numeric. Converting it with DATEDIFF_BIG broke installs
         on SQL Server 2012 and 2014, which do not have that function (#967).
         */
         CASE
             WHEN @query_sort_order = N'event_time'
             THEN q.event_time
         END DESC,
         CASE @query_sort_order
              WHEN N'cpu' THEN q.total_cpu_ms
              WHEN N'reads' THEN q.total_logical_reads_mb + q.total_physical_reads_mb
              WHEN N'writes' THEN q.total_writes_mb
              WHEN N'duration' THEN q.total_duration_ms
              WHEN N'spills' THEN q.total_spills_mb
              WHEN N'memory' THEN q.total_granted_memory_mb
              WHEN N'avg cpu' THEN q.avg_cpu_ms
              WHEN N'avg reads' THEN q.avg_logical_reads_mb + q.avg_physical_reads_mb
              WHEN N'avg writes' THEN q.avg_writes_mb
              WHEN N'avg duration' THEN q.avg_duration_ms
              WHEN N'avg spills' THEN q.avg_spills_mb
              WHEN N'avg memory' THEN q.avg_granted_memory_mb
              ELSE q.total_cpu_ms
         END DESC
     OPTION(RECOMPILE);

    /*
    Optional: surface the prepared-statement RPC plumbing that the query_hash_signed
    filter above intentionally hides. sp_prepare, sp_prepexec, sp_execute, and sp_unprepare
    all arrive with a zero query hash, so they never appear in the query results above.
    Seeing them is the only reliable way to tell whether a client driver is preparing and
    reusing statements. For example, pyodbc's fast_executemany switches an insert workload
    from sp_prepexec-per-row (prepare and execute every time) to a single sp_prepare followed
    by sp_execute-per-row (handle reuse); without this result set both look identical.
    */
    IF @keep_prepare_rpc = 1
    BEGIN
        WITH
            prepare_rpc AS
        (
            SELECT
                event_time =
                    DATEADD
                    (
                        MINUTE,
                        DATEDIFF
                        (
                            MINUTE,
                            GETUTCDATE(),
                            SYSDATETIME()
                        ),
                        oa.c.value('@timestamp', 'datetime2')
                    ),
                event_type = oa.c.value('@name', 'sysname'),
                database_name = oa.c.value('(action[@name="database_name"]/value/text())[1]', 'sysname'),
                object_name = oa.c.value('(data[@name="object_name"]/value/text())[1]', 'sysname'),
                statement = oa.c.value('(data[@name="statement"]/value/text())[1]', 'nvarchar(max)'),
                sql_text = oa.c.value('(action[@name="sql_text"]/value/text())[1]', 'nvarchar(max)'),
                duration_ms = oa.c.value('(data[@name="duration"]/value/text())[1]', 'bigint') / 1000.,
                cpu_ms = oa.c.value('(data[@name="cpu_time"]/value/text())[1]', 'bigint') / 1000.,
                logical_reads_mb = (oa.c.value('(data[@name="logical_reads"]/value/text())[1]', 'bigint') * 8) / 1024.,
                physical_reads_mb = (oa.c.value('(data[@name="physical_reads"]/value/text())[1]', 'bigint') * 8) / 1024.,
                writes_mb = (oa.c.value('(data[@name="writes"]/value/text())[1]', 'bigint') * 8) / 1024.,
                row_count = oa.c.value('(data[@name="row_count"]/value/text())[1]', 'bigint')
            FROM #human_events_xml AS xet
            OUTER APPLY xet.human_events_xml.nodes('//event') AS oa(c)
            WHERE oa.c.value('@name', 'sysname') = N'rpc_completed'
        )
        SELECT
            pr.event_time,
            pr.event_type,
            pr.database_name,
            pr.object_name,
            statement =
                (
                    SELECT
                        [processing-instruction(statement)] =
                        REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                        REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                        REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                            pr.statement COLLATE Latin1_General_BIN2,
                        NCHAR(31),N'?'),NCHAR(30),N'?'),NCHAR(29),N'?'),NCHAR(28),N'?'),NCHAR(27),N'?'),NCHAR(26),N'?'),NCHAR(25),N'?'),NCHAR(24),N'?'),NCHAR(23),N'?'),NCHAR(22),N'?'),
                        NCHAR(21),N'?'),NCHAR(20),N'?'),NCHAR(19),N'?'),NCHAR(18),N'?'),NCHAR(17),N'?'),NCHAR(16),N'?'),NCHAR(15),N'?'),NCHAR(14),N'?'),NCHAR(12),N'?'),
                        NCHAR(11),N'?'),NCHAR(8),N'?'),NCHAR(7),N'?'),NCHAR(6),N'?'),NCHAR(5),N'?'),NCHAR(4),N'?'),NCHAR(3),N'?'),NCHAR(2),N'?'),NCHAR(1),N'?'),NCHAR(0),N'?'), N'?>', N'? >')
                    FOR XML
                        PATH(N''),
                        TYPE
                ),
            sql_text =
                (
                    SELECT
                        [processing-instruction(sql_text)] =
                        REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                        REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                        REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                            pr.sql_text COLLATE Latin1_General_BIN2,
                        NCHAR(31),N'?'),NCHAR(30),N'?'),NCHAR(29),N'?'),NCHAR(28),N'?'),NCHAR(27),N'?'),NCHAR(26),N'?'),NCHAR(25),N'?'),NCHAR(24),N'?'),NCHAR(23),N'?'),NCHAR(22),N'?'),
                        NCHAR(21),N'?'),NCHAR(20),N'?'),NCHAR(19),N'?'),NCHAR(18),N'?'),NCHAR(17),N'?'),NCHAR(16),N'?'),NCHAR(15),N'?'),NCHAR(14),N'?'),NCHAR(12),N'?'),
                        NCHAR(11),N'?'),NCHAR(8),N'?'),NCHAR(7),N'?'),NCHAR(6),N'?'),NCHAR(5),N'?'),NCHAR(4),N'?'),NCHAR(3),N'?'),NCHAR(2),N'?'),NCHAR(1),N'?'),NCHAR(0),N'?'), N'?>', N'? >')
                    FOR XML
                        PATH(N''),
                        TYPE
                ),
            pr.duration_ms,
            pr.cpu_ms,
            pr.logical_reads_mb,
            pr.physical_reads_mb,
            pr.writes_mb,
            pr.row_count
        FROM prepare_rpc AS pr
        /* object_name is the procedure the RPC called; the statement text can mention anything */
        WHERE pr.object_name IN
        (
            N'sp_prepare', N'sp_prepexec', N'sp_prepexecrpc', N'sp_execute', N'sp_unprepare',
            N'sp_cursor', N'sp_cursoropen', N'sp_cursorfetch', N'sp_cursoroption', N'sp_cursorclose',
            N'sp_cursorprepare', N'sp_cursorexecute', N'sp_cursorprepexec', N'sp_cursorunprepare',
            N'sp_describe_undeclared_parameters'
        )
        ORDER BY
            pr.event_time
        OPTION(RECOMPILE);
    END;
END;


IF LOWER(@event_type) LIKE N'%comp%' AND LOWER(@event_type) NOT LIKE N'%re%'
BEGIN
    IF @compile_events = 1
    BEGIN
        SELECT
            event_time =
                DATEADD
                (
                    MINUTE,
                    DATEDIFF
                    (
                        MINUTE,
                        GETUTCDATE(),
                        SYSDATETIME()
                    ),
                    oa.c.value('@timestamp', 'datetime2')
                ),
            event_type = oa.c.value('@name', 'sysname'),
            database_name = oa.c.value('(action[@name="database_name"]/value/text())[1]', 'sysname'),
            object_name = oa.c.value('(data[@name="object_name"]/value/text())[1]', 'sysname'),
            statement_text = oa.c.value('(data[@name="statement"]/value/text())[1]', 'nvarchar(max)'),
            compile_cpu_ms = oa.c.value('(data[@name="cpu_time"]/value/text())[1]', 'bigint'),
            compile_duration_ms = oa.c.value('(data[@name="duration"]/value/text())[1]', 'bigint'),
            m.module_database_id,
            m.module_object_id
        INTO #compiles_1
        FROM #human_events_xml AS xet
        OUTER APPLY xet.human_events_xml.nodes('//event') AS oa(c)
        CROSS APPLY
        (
            SELECT
                plan_handle = oa.c.value('xs:hexBinary((action[@name="plan_handle"]/value/text())[1])', 'varbinary(64)')
        ) AS p
        /*
        The event has no object id. The plan handle of a module starts with
        0x05 and has the database id and the object id in it, low byte first.
        */
        CROSS APPLY
        (
            SELECT
                module_database_id =
                    CASE
                        WHEN SUBSTRING(p.plan_handle, 1, 1) = 0x05
                        THEN CONVERT(integer, SUBSTRING(p.plan_handle, 4, 1) + SUBSTRING(p.plan_handle, 3, 1))
                    END,
                module_object_id =
                    CASE
                        WHEN SUBSTRING(p.plan_handle, 1, 1) = 0x05
                        THEN CONVERT
                             (
                                 integer,
                                 SUBSTRING(p.plan_handle, 8, 1) + SUBSTRING(p.plan_handle, 7, 1) +
                                 SUBSTRING(p.plan_handle, 6, 1) + SUBSTRING(p.plan_handle, 5, 1)
                             )
                    END
        ) AS m
        WHERE oa.c.exist('(data[@name="is_recompile"]/value[. = "false"])') = 1
        AND   oa.c.exist('@name[.= "sql_statement_post_compile"]') = 1
        ORDER BY
            event_time;

        IF @debug = 1 BEGIN SELECT N'#compiles_1' AS table_name, c.* FROM #compiles_1 AS c; END;

        INSERT
            #object_names WITH(TABLOCK)
        (
            database_id,
            object_id
        )
        SELECT DISTINCT
            c.module_database_id,
            c.module_object_id
        FROM #compiles_1 AS c
        WHERE c.module_object_id IS NOT NULL;

        EXECUTE sys.sp_executesql
            @object_names_sql;

        /*
        One row per database, module, object name and statement text. The text is compared
        as it is: a checksum of it repeats for texts that differ in small literals.
        */
        WITH
            cbq AS
        (
            SELECT
                c.database_name,
                object_name = c.object_name COLLATE Latin1_General_BIN2,
                c.module_database_id,
                c.module_object_id,
                statement_text = c.statement_text COLLATE Latin1_General_BIN2,
                total_compiles = COUNT_BIG(*),
                total_compile_cpu_ms = SUM(c.compile_cpu_ms),
                avg_compile_cpu_ms = CONVERT(decimal(38,2), AVG(c.compile_cpu_ms * 1.0)),
                max_compile_cpu_ms = MAX(c.compile_cpu_ms),
                total_compile_duration_ms = SUM(c.compile_duration_ms),
                avg_compile_duration_ms = CONVERT(decimal(38,2), AVG(c.compile_duration_ms * 1.0)),
                max_compile_duration_ms = MAX(c.compile_duration_ms)
            FROM #compiles_1 AS c
            GROUP BY
                c.database_name,
                c.object_name COLLATE Latin1_General_BIN2,
                c.module_database_id,
                c.module_object_id,
                c.statement_text COLLATE Latin1_General_BIN2
        )
        SELECT
            pattern = N'total compiles',
            c.database_name,
            object_name = ISNULL(obn.schema_name + N'.', N'') + c.object_name,
            statement_text =
                (
                    SELECT
                        [processing-instruction(statement_text)] =
                            REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                            REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                            REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                                c.statement_text,
                            NCHAR(31),N'?'),NCHAR(30),N'?'),NCHAR(29),N'?'),NCHAR(28),N'?'),NCHAR(27),N'?'),NCHAR(26),N'?'),NCHAR(25),N'?'),NCHAR(24),N'?'),NCHAR(23),N'?'),NCHAR(22),N'?'),
                            NCHAR(21),N'?'),NCHAR(20),N'?'),NCHAR(19),N'?'),NCHAR(18),N'?'),NCHAR(17),N'?'),NCHAR(16),N'?'),NCHAR(15),N'?'),NCHAR(14),N'?'),NCHAR(12),N'?'),
                            NCHAR(11),N'?'),NCHAR(8),N'?'),NCHAR(7),N'?'),NCHAR(6),N'?'),NCHAR(5),N'?'),NCHAR(4),N'?'),NCHAR(3),N'?'),NCHAR(2),N'?'),NCHAR(1),N'?'),NCHAR(0),N'?'), N'?>', N'? >')
                    FOR XML
                        PATH(N''),
                        TYPE
                ),
            c.total_compiles,
            c.total_compile_cpu_ms,
            c.avg_compile_cpu_ms,
            c.max_compile_cpu_ms,
            c.total_compile_duration_ms,
            c.avg_compile_duration_ms,
            c.max_compile_duration_ms
        FROM cbq AS c
        LEFT JOIN #object_names AS obn
          ON  obn.database_id = c.module_database_id
          AND obn.object_id = c.module_object_id
        ORDER BY
            c.total_compiles DESC;

    END;
    IF @compile_events = 0
    BEGIN
        SELECT
            event_time =
                DATEADD
                (
                    MINUTE,
                    DATEDIFF
                    (
                        MINUTE,
                        GETUTCDATE(),
                        SYSDATETIME()
                    ),
                    oa.c.value('@timestamp', 'datetime2')
                ),
            event_type = oa.c.value('@name', 'sysname'),
            database_name = oa.c.value('(action[@name="database_name"]/value/text())[1]', 'sysname'),
            object_name = oa.c.value('(data[@name="object_name"]/value/text())[1]', 'sysname'),
            statement_text = oa.c.value('(data[@name="statement"]/value/text())[1]', 'nvarchar(max)')
        INTO #compiles_0
        FROM #human_events_xml AS xet
        OUTER APPLY xet.human_events_xml.nodes('//event') AS oa(c)
        ORDER BY
            event_time;

        IF @debug = 1 BEGIN SELECT N'#compiles_0' AS table_name, * FROM #compiles_0 AS c; END;

        SELECT
            c.event_time,
            c.event_type,
            c.database_name,
            c.object_name,
            statement_text =
                (
                    SELECT
                        [processing-instruction(statement_text)] =
                            REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                            REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                            REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                                c.statement_text COLLATE Latin1_General_BIN2,
                            NCHAR(31),N'?'),NCHAR(30),N'?'),NCHAR(29),N'?'),NCHAR(28),N'?'),NCHAR(27),N'?'),NCHAR(26),N'?'),NCHAR(25),N'?'),NCHAR(24),N'?'),NCHAR(23),N'?'),NCHAR(22),N'?'),
                            NCHAR(21),N'?'),NCHAR(20),N'?'),NCHAR(19),N'?'),NCHAR(18),N'?'),NCHAR(17),N'?'),NCHAR(16),N'?'),NCHAR(15),N'?'),NCHAR(14),N'?'),NCHAR(12),N'?'),
                            NCHAR(11),N'?'),NCHAR(8),N'?'),NCHAR(7),N'?'),NCHAR(6),N'?'),NCHAR(5),N'?'),NCHAR(4),N'?'),NCHAR(3),N'?'),NCHAR(2),N'?'),NCHAR(1),N'?'),NCHAR(0),N'?'), N'?>', N'? >')
                    FOR XML
                        PATH(N''),
                        TYPE
                )
        FROM #compiles_0 AS c
        ORDER BY
            c.event_time;

    END;

    IF @parameterization_events  = 1
    BEGIN
        SELECT
            event_time =
                DATEADD
                (
                    MINUTE,
                    DATEDIFF
                    (
                        MINUTE,
                        GETUTCDATE(),
                        SYSDATETIME()
                    ),
                    oa.c.value('@timestamp', 'datetime2')
                ),
            event_type = oa.c.value('@name', 'sysname'),
            database_name = oa.c.value('(action[@name="database_name"]/value/text())[1]', 'sysname'),
            sql_text = oa.c.value('(action[@name="sql_text"]/value/text())[1]', 'nvarchar(max)'),
            compile_cpu_time_ms = oa.c.value('(data[@name="compile_cpu_time"]/value/text())[1]', 'bigint') / 1000.,
            compile_duration_ms = oa.c.value('(data[@name="compile_duration"]/value/text())[1]', 'bigint') / 1000.,
            query_param_type = oa.c.value('(data[@name="query_param_type"]/value/text())[1]', 'integer'),
            is_cached = oa.c.value('(data[@name="is_cached"]/value/text())[1]', 'bit'),
            is_recompiled = oa.c.value('(data[@name="is_recompiled"]/value/text())[1]', 'bit'),
            compile_code = oa.c.value('(data[@name="compile_code"]/text)[1]', 'sysname'),
            has_literals = oa.c.value('(data[@name="has_literals"]/value/text())[1]', 'bit'),
            is_parameterizable = oa.c.value('(data[@name="is_parameterizable"]/value/text())[1]', 'bit'),
            parameterized_values_count = oa.c.value('(data[@name="parameterized_values_count"]/value/text())[1]', 'bigint'),
            query_plan_hash = oa.c.value('xs:hexBinary((data[@name="query_plan_hash"]/value/text())[1])', 'binary(8)'),
            query_hash = oa.c.value('xs:hexBinary((data[@name="query_hash"]/value/text())[1])', 'binary(8)'),
            plan_handle = oa.c.value('xs:hexBinary((action[@name="plan_handle"]/value/text())[1])', 'varbinary(64)'),
            statement_sql_hash = oa.c.value('xs:hexBinary((data[@name="statement_sql_hash"]/value/text())[1])', 'varbinary(64)')
        INTO #parameterization
        FROM #human_events_xml AS xet
        OUTER APPLY xet.human_events_xml.nodes('//event') AS oa(c)
        WHERE oa.c.exist('@name[. = "query_parameterization_data"]') = 1
        AND   oa.c.exist('(data[@name="is_recompiled"]/value[. = "false"])') = 1
        ORDER BY
            event_time;

        /*
        This event has no object name. The compile events are filtered on it,
        and a procedure's statements share its plan handle in both events.
        */
        IF  @object_name <> N''
        AND @compile_events = 1
        BEGIN
            SELECT DISTINCT
                plan_handle = oa.c.value('xs:hexBinary((action[@name="plan_handle"]/value/text())[1])', 'varbinary(64)')
            INTO #compile_handles
            FROM #human_events_xml AS xet
            CROSS APPLY xet.human_events_xml.nodes('//event') AS oa(c)
            WHERE oa.c.exist('@name[. = "sql_statement_post_compile"]') = 1;

            DELETE
                p
            FROM #parameterization AS p
            WHERE NOT EXISTS
            (
                SELECT
                    1/0
                FROM #compile_handles AS ch
                WHERE ch.plan_handle = p.plan_handle
            );
        END;

        IF @debug = 1 BEGIN SELECT N'#parameterization' AS table_name, p.* FROM #parameterization AS p; END;

        WITH
            cpq AS
        (
            SELECT
                database_name,
                query_hash,
                total_compiles = COUNT_BIG(*),
                plan_count = COUNT_BIG(DISTINCT p.query_plan_hash),
                total_compile_cpu_ms = SUM(p.compile_cpu_time_ms),
                avg_compile_cpu_ms = AVG(p.compile_cpu_time_ms),
                max_compile_cpu_ms = MAX(p.compile_cpu_time_ms),
                total_compile_duration_ms = SUM(p.compile_duration_ms),
                avg_compile_duration_ms = AVG(p.compile_duration_ms),
                max_compile_duration_ms = MAX(p.compile_duration_ms)
            FROM #parameterization AS p
            GROUP BY
                p.database_name,
                p.query_hash
           )
           SELECT
               pattern = N'parameterization opportunities',
               c.database_name,
               sql_text =
                   (
                       SELECT
                           [processing-instruction(sql_text)] =
                               REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                               REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                               REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                                   k.sql_text COLLATE Latin1_General_BIN2,
                               NCHAR(31),N'?'),NCHAR(30),N'?'),NCHAR(29),N'?'),NCHAR(28),N'?'),NCHAR(27),N'?'),NCHAR(26),N'?'),NCHAR(25),N'?'),NCHAR(24),N'?'),NCHAR(23),N'?'),NCHAR(22),N'?'),
                               NCHAR(21),N'?'),NCHAR(20),N'?'),NCHAR(19),N'?'),NCHAR(18),N'?'),NCHAR(17),N'?'),NCHAR(16),N'?'),NCHAR(15),N'?'),NCHAR(14),N'?'),NCHAR(12),N'?'),
                               NCHAR(11),N'?'),NCHAR(8),N'?'),NCHAR(7),N'?'),NCHAR(6),N'?'),NCHAR(5),N'?'),NCHAR(4),N'?'),NCHAR(3),N'?'),NCHAR(2),N'?'),NCHAR(1),N'?'),NCHAR(0),N'?'), N'?>', N'? >')
                       FOR XML
                           PATH(N''),
                           TYPE
                   ),
               k.is_parameterizable,
               c.total_compiles,
               c.plan_count,
               c.total_compile_cpu_ms,
               c.avg_compile_cpu_ms,
               c.max_compile_cpu_ms,
               c.total_compile_duration_ms,
               c.avg_compile_duration_ms,
               c.max_compile_duration_ms,
               k.query_param_type,
               k.is_cached,
               k.is_recompiled,
               k.compile_code,
               k.has_literals,
               k.parameterized_values_count
           FROM cpq AS c
           CROSS APPLY
           (
               SELECT TOP (1)
                   k.*
               FROM #parameterization AS k
               WHERE k.query_hash = c.query_hash
               AND
               (
                     k.database_name = c.database_name
                 OR  (k.database_name IS NULL AND c.database_name IS NULL)
               )
               ORDER BY
                   k.event_time DESC
           ) AS k
        ORDER BY
            c.total_compiles DESC;
    END;
END;

IF LOWER(@event_type) LIKE N'%recomp%'
BEGIN
IF @compile_events = 1
    BEGIN
        SELECT
            event_time =
                DATEADD
                (
                    MINUTE,
                    DATEDIFF
                    (
                        MINUTE,
                        GETUTCDATE(),
                        SYSDATETIME()
                    ),
                    oa.c.value('@timestamp', 'datetime2')
                ),
            event_type = oa.c.value('@name', 'sysname'),
            database_name = oa.c.value('(action[@name="database_name"]/value/text())[1]', 'sysname'),
            object_name = oa.c.value('(data[@name="object_name"]/value/text())[1]', 'sysname'),
            recompile_cause = oa.c.value('(data[@name="recompile_cause"]/text)[1]', 'sysname'),
            statement_text = oa.c.value('(data[@name="statement"]/value/text())[1]', 'nvarchar(max)'),
            recompile_cpu_ms = oa.c.value('(data[@name="cpu_time"]/value/text())[1]', 'bigint'),
            recompile_duration_ms = oa.c.value('(data[@name="duration"]/value/text())[1]', 'bigint'),
            m.module_database_id,
            m.module_object_id
        INTO #recompiles_1
        FROM #human_events_xml AS xet
        OUTER APPLY xet.human_events_xml.nodes('//event') AS oa(c)
        CROSS APPLY
        (
            SELECT
                plan_handle = oa.c.value('xs:hexBinary((action[@name="plan_handle"]/value/text())[1])', 'varbinary(64)')
        ) AS p
        /*
        The event has no object id. The plan handle of a module starts with
        0x05 and has the database id and the object id in it, low byte first.
        */
        CROSS APPLY
        (
            SELECT
                module_database_id =
                    CASE
                        WHEN SUBSTRING(p.plan_handle, 1, 1) = 0x05
                        THEN CONVERT(integer, SUBSTRING(p.plan_handle, 4, 1) + SUBSTRING(p.plan_handle, 3, 1))
                    END,
                module_object_id =
                    CASE
                        WHEN SUBSTRING(p.plan_handle, 1, 1) = 0x05
                        THEN CONVERT
                             (
                                 integer,
                                 SUBSTRING(p.plan_handle, 8, 1) + SUBSTRING(p.plan_handle, 7, 1) +
                                 SUBSTRING(p.plan_handle, 6, 1) + SUBSTRING(p.plan_handle, 5, 1)
                             )
                    END
        ) AS m
        WHERE oa.c.exist('(data[@name="is_recompile"]/value[. = "false"])') = 0
        ORDER BY
            event_time;

        IF @debug = 1 BEGIN SELECT N'#recompiles_1' AS table_name, r.* FROM #recompiles_1 AS r ORDER BY r.event_time; END;

        INSERT
            #object_names WITH(TABLOCK)
        (
            database_id,
            object_id
        )
        SELECT DISTINCT
            r.module_database_id,
            r.module_object_id
        FROM #recompiles_1 AS r
        WHERE r.module_object_id IS NOT NULL;

        EXECUTE sys.sp_executesql
            @object_names_sql;

        WITH
            cbq AS
        (
            SELECT
                r.recompile_cause,
                r.database_name,
                object_name = r.object_name COLLATE Latin1_General_BIN2,
                r.module_database_id,
                r.module_object_id,
                statement_text = r.statement_text COLLATE Latin1_General_BIN2,
                total_recompiles = COUNT_BIG(*),
                total_recompile_cpu_ms = SUM(r.recompile_cpu_ms),
                avg_recompile_cpu_ms = CONVERT(decimal(38,2), AVG(r.recompile_cpu_ms * 1.0)),
                max_recompile_cpu_ms = MAX(r.recompile_cpu_ms),
                total_recompile_duration_ms = SUM(r.recompile_duration_ms),
                avg_recompile_duration_ms = CONVERT(decimal(38,2), AVG(r.recompile_duration_ms * 1.0)),
                max_recompile_duration_ms = MAX(r.recompile_duration_ms)
            FROM #recompiles_1 AS r
            GROUP BY
                r.recompile_cause,
                r.database_name,
                r.object_name COLLATE Latin1_General_BIN2,
                r.module_database_id,
                r.module_object_id,
                r.statement_text COLLATE Latin1_General_BIN2
        )
        SELECT
            pattern = N'total recompiles',
            c.recompile_cause,
            c.database_name,
            object_name = ISNULL(obn.schema_name + N'.', N'') + c.object_name,
            statement_text =
                (
                    SELECT
                        [processing-instruction(statement_text)] =
                            REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                            REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                            REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                                c.statement_text,
                            NCHAR(31),N'?'),NCHAR(30),N'?'),NCHAR(29),N'?'),NCHAR(28),N'?'),NCHAR(27),N'?'),NCHAR(26),N'?'),NCHAR(25),N'?'),NCHAR(24),N'?'),NCHAR(23),N'?'),NCHAR(22),N'?'),
                            NCHAR(21),N'?'),NCHAR(20),N'?'),NCHAR(19),N'?'),NCHAR(18),N'?'),NCHAR(17),N'?'),NCHAR(16),N'?'),NCHAR(15),N'?'),NCHAR(14),N'?'),NCHAR(12),N'?'),
                            NCHAR(11),N'?'),NCHAR(8),N'?'),NCHAR(7),N'?'),NCHAR(6),N'?'),NCHAR(5),N'?'),NCHAR(4),N'?'),NCHAR(3),N'?'),NCHAR(2),N'?'),NCHAR(1),N'?'),NCHAR(0),N'?'), N'?>', N'? >')
                    FOR XML
                        PATH(N''),
                        TYPE
                ),
            c.total_recompiles,
            c.total_recompile_cpu_ms,
            c.avg_recompile_cpu_ms,
            c.max_recompile_cpu_ms,
            c.total_recompile_duration_ms,
            c.avg_recompile_duration_ms,
            c.max_recompile_duration_ms
        FROM cbq AS c
        LEFT JOIN #object_names AS obn
          ON  obn.database_id = c.module_database_id
          AND obn.object_id = c.module_object_id
        ORDER BY
            c.total_recompiles DESC;

    END;
    IF @compile_events = 0
    BEGIN
        SELECT
            event_time =
                DATEADD
                (
                    MINUTE,
                    DATEDIFF
                    (
                        MINUTE,
                        GETUTCDATE(),
                        SYSDATETIME()
                    ),
                    oa.c.value('@timestamp', 'datetime2')
                ),
            event_type = oa.c.value('@name', 'sysname'),
            database_name = oa.c.value('(action[@name="database_name"]/value/text())[1]', 'sysname'),
            object_name = oa.c.value('(data[@name="object_name"]/value/text())[1]', 'sysname'),
            recompile_cause = oa.c.value('(data[@name="recompile_cause"]/text)[1]', 'sysname'),
            statement_text = oa.c.value('(data[@name="statement"]/value/text())[1]', 'nvarchar(max)')
        INTO #recompiles_0
        FROM #human_events_xml AS xet
        OUTER APPLY xet.human_events_xml.nodes('//event') AS oa(c)
        ORDER BY
            event_time;

        IF @debug = 1 BEGIN SELECT N'#recompiles_0' AS table_name, * FROM #recompiles_0 AS r; END;

        SELECT
            r.event_time,
            r.event_type,
            r.database_name,
            r.object_name,
            r.recompile_cause,
            statement_text =
                (
                    SELECT
                        [processing-instruction(statement_text)] =
                            REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                            REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                            REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                                r.statement_text COLLATE Latin1_General_BIN2,
                            NCHAR(31),N'?'),NCHAR(30),N'?'),NCHAR(29),N'?'),NCHAR(28),N'?'),NCHAR(27),N'?'),NCHAR(26),N'?'),NCHAR(25),N'?'),NCHAR(24),N'?'),NCHAR(23),N'?'),NCHAR(22),N'?'),
                            NCHAR(21),N'?'),NCHAR(20),N'?'),NCHAR(19),N'?'),NCHAR(18),N'?'),NCHAR(17),N'?'),NCHAR(16),N'?'),NCHAR(15),N'?'),NCHAR(14),N'?'),NCHAR(12),N'?'),
                            NCHAR(11),N'?'),NCHAR(8),N'?'),NCHAR(7),N'?'),NCHAR(6),N'?'),NCHAR(5),N'?'),NCHAR(4),N'?'),NCHAR(3),N'?'),NCHAR(2),N'?'),NCHAR(1),N'?'),NCHAR(0),N'?'), N'?>', N'? >')
                    FOR XML
                        PATH(N''),
                        TYPE
                )
        FROM #recompiles_0 AS r
        ORDER BY
            r.event_time;
    END;
END;


IF LOWER(@event_type) LIKE N'%wait%'
BEGIN
    WITH
        waits AS
    (
        SELECT
            event_time =
                DATEADD
                (
                    MINUTE,
                    DATEDIFF
                    (
                        MINUTE,
                        GETUTCDATE(),
                        SYSDATETIME()
                    ),
                    oa.c.value('@timestamp', 'datetime2')
                ),
            event_type = oa.c.value('@name', 'sysname'),
            database_name = oa.c.value('(action[@name="database_name"]/value/text())[1]', 'sysname'),
            wait_type = oa.c.value('(data[@name="wait_type"]/text)[1]', 'nvarchar(60)'),
            duration_ms = oa.c.value('(data[@name="duration"]/value/text())[1]', 'bigint') ,
            signal_duration_ms = oa.c.value('(data[@name="signal_duration"]/value/text())[1]', 'bigint'),
            wait_resource =
                CASE
                    WHEN @v = 11
                    THEN N'Not Available < 2014'
                    ELSE oa.c.value('(data[@name="wait_resource"]/value/text())[1]', 'sysname')
                END,
           query_plan_hash_signed =
               CONVERT
               (
                   binary(8),
                   oa.c.value('(action[@name="query_plan_hash_signed"]/value/text())[1]', 'bigint')
               ),
            query_hash_signed =
                CONVERT
                (
                    binary(8),
                    oa.c.value('(action[@name="query_hash_signed"]/value/text())[1]', 'bigint')
                ),
            plan_handle = oa.c.value('xs:hexBinary((action[@name="plan_handle"]/value/text())[1])', 'varbinary(64)'),
            sql_handle = CONVERT(varbinary(64), oa.c.value('(action[@name="tsql_frame"]/value/frame/@handle)[1]', 'varchar(130)'), 1),
            line_number = oa.c.value('(action[@name="tsql_frame"]/value/frame/@line)[1]', 'integer'),
            statement_start = oa.c.value('(action[@name="tsql_frame"]/value/frame/@offsetStart)[1]', 'integer'),
            statement_end = oa.c.value('(action[@name="tsql_frame"]/value/frame/@offsetEnd)[1]', 'integer')
        FROM
        (
            SELECT TOP (2147483647)
                xet.human_events_xml
            FROM #human_events_xml AS xet
            WHERE (xet.human_events_xml.exist('(//event/data[@name="duration"]/value[. > 0])') = 1
              OR   @gimme_danger = 1)
        ) AS c
        OUTER APPLY c.human_events_xml.nodes('//event') AS oa(c)
    )
    SELECT
        w.*
    INTO #waits_agg
    FROM waits AS w;

    IF @debug = 1 BEGIN SELECT N'#waits_agg' AS table_name, * FROM #waits_agg AS wa; END;

    SELECT
        wait_pattern = N'total waits',
        min_event_time = MIN(wa.event_time),
        max_event_time = MAX(wa.event_time),
        wa.wait_type,
        total_waits = COUNT_BIG(*),
        sum_duration_ms = SUM(wa.duration_ms),
        sum_signal_duration_ms = SUM(wa.signal_duration_ms),
        /* * 1.0 forces decimal division; bigint / bigint truncates */
        avg_ms_per_wait = CONVERT(decimal(38,2), SUM(wa.duration_ms) * 1.0 / COUNT_BIG(*))
    FROM #waits_agg AS wa
    GROUP BY
        wa.wait_type
    ORDER BY
        sum_duration_ms DESC;

    SELECT
        wait_pattern = N'total waits by database',
        min_event_time = MIN(wa.event_time),
        max_event_time = MAX(wa.event_time),
        wa.database_name,
        wa.wait_type,
        total_waits = COUNT_BIG(*),
        sum_duration_ms = SUM(wa.duration_ms),
        sum_signal_duration_ms = SUM(wa.signal_duration_ms),
        /* * 1.0 forces decimal division; bigint / bigint truncates */
        avg_ms_per_wait = CONVERT(decimal(38,2), SUM(wa.duration_ms) * 1.0 / COUNT_BIG(*))
    FROM #waits_agg AS wa
    GROUP BY
        wa.database_name,
        wa.wait_type
    ORDER BY
        sum_duration_ms DESC;

    CREATE TABLE
        #wait_plans
    (
        plan_handle varbinary(64) NOT NULL PRIMARY KEY CLUSTERED,
        query_plan xml NULL
    );

    INSERT INTO
        #wait_plans
    WITH
        (TABLOCK)
    (
        plan_handle
    )
    SELECT DISTINCT
        wa.plan_handle
    FROM #waits_agg AS wa
    WHERE wa.plan_handle IS NOT NULL
    OPTION(RECOMPILE);

    /*
    Reading a plan waits behind a schema modification lock on a table in it. So
    read the plans one at a time, and lose only the locked ones. The time-outs
    are the ones of the blocking sample below.
    */
    DECLARE
        @wait_plan_sql nvarchar(max) = N'
DECLARE
    @plan_handle varbinary(64),
    @time_outs integer = 0,
    @plan_cursor CURSOR;

/* a shorter time-out of the caller stays */
IF @@LOCK_TIMEOUT NOT BETWEEN 0 AND 1000
BEGIN
    SET LOCK_TIMEOUT 1000;
END;

SET
    @plan_cursor =
    CURSOR
    LOCAL
    STATIC
    READ_ONLY
FOR
SELECT
    wp.plan_handle
FROM #wait_plans AS wp;

OPEN @plan_cursor;

FETCH NEXT
FROM @plan_cursor
INTO @plan_handle;

WHILE @@FETCH_STATUS = 0
BEGIN
    BEGIN TRY
        UPDATE
            wp
        SET
            wp.query_plan = deqp.query_plan
        FROM #wait_plans AS wp
        CROSS APPLY sys.dm_exec_query_plan(@plan_handle) AS deqp
        WHERE wp.plan_handle = @plan_handle;
    END TRY
    BEGIN CATCH
        IF ERROR_NUMBER() <> 1222
        BEGIN
            THROW;
        END;

        SET @time_outs += 1;

        IF  @time_outs = 1
        AND @@LOCK_TIMEOUT > 100
        BEGIN
            SET LOCK_TIMEOUT 100;
        END;

        IF @time_outs = 20
        BEGIN
            SET LOCK_TIMEOUT 0;
        END;
    END CATCH;

    FETCH NEXT
    FROM @plan_cursor
    INTO @plan_handle;
END;

IF @time_outs > 0
BEGIN
    RAISERROR(''Some execution plans were left out (%d), because a schema change has a lock on a table they use. Run again when it has finished.'', 10, 1, @time_outs) WITH NOWAIT;
END;';

    EXECUTE sys.sp_executesql
        @wait_plan_sql;

    WITH
        plan_waits AS
    (
        SELECT
            wait_pattern =
                N'total waits by query and database',
            min_event_time =
                MIN(wa.event_time),
            max_event_time =
                MAX(wa.event_time),
            wa.database_name,
            wa.wait_type,
            total_waits =
                COUNT_BIG(*),
            wa.plan_handle,
            wa.query_hash_signed,
            wa.line_number,
            wa.statement_start,
            wa.statement_end,
            sql_handle = MAX(wa.sql_handle),
            sum_duration_ms =
                SUM(wa.duration_ms),
            sum_signal_duration_ms =
                SUM(wa.signal_duration_ms),
            /* * 1.0 forces decimal division; bigint / bigint truncates */
            avg_ms_per_wait =
                CONVERT(decimal(38,2), SUM(wa.duration_ms) * 1.0 / COUNT_BIG(*))
        FROM #waits_agg AS wa
        GROUP BY
            wa.database_name,
            wa.wait_type,
            wa.plan_handle,
            /* a plan handle covers a whole procedure or batch */
            wa.query_hash_signed,
            wa.line_number,
            wa.statement_start,
            wa.statement_end
    )
    SELECT
        pw.wait_pattern,
        pw.min_event_time,
        pw.max_event_time,
        pw.database_name,
        pw.wait_type,
        pw.total_waits,
        pw.sum_duration_ms,
        pw.sum_signal_duration_ms,
        pw.avg_ms_per_wait,
        statement_text =
            (
                SELECT
                    [processing-instruction(statement_text)] =
                        REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                        REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                        REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                            ISNULL(ws.statement_text, st.text) COLLATE Latin1_General_BIN2,
                        NCHAR(31),N'?'),NCHAR(30),N'?'),NCHAR(29),N'?'),NCHAR(28),N'?'),NCHAR(27),N'?'),NCHAR(26),N'?'),NCHAR(25),N'?'),NCHAR(24),N'?'),NCHAR(23),N'?'),NCHAR(22),N'?'),
                        NCHAR(21),N'?'),NCHAR(20),N'?'),NCHAR(19),N'?'),NCHAR(18),N'?'),NCHAR(17),N'?'),NCHAR(16),N'?'),NCHAR(15),N'?'),NCHAR(14),N'?'),NCHAR(12),N'?'),
                        NCHAR(11),N'?'),NCHAR(8),N'?'),NCHAR(7),N'?'),NCHAR(6),N'?'),NCHAR(5),N'?'),NCHAR(4),N'?'),NCHAR(3),N'?'),NCHAR(2),N'?'),NCHAR(1),N'?'),NCHAR(0),N'?'), N'?>', N'? >')
                FOR XML
                    PATH(N''),
                    TYPE
            ),
        wp.query_plan,
        pw.query_hash_signed,
        pw.line_number
    FROM plan_waits AS pw
    LEFT JOIN #wait_plans AS wp
      ON wp.plan_handle = pw.plan_handle
    OUTER APPLY sys.dm_exec_sql_text(pw.plan_handle) AS pt
    /* The text of a procedure can still be there when its plan has left the cache */
    OUTER APPLY sys.dm_exec_sql_text(CASE WHEN pt.text IS NULL THEN pw.sql_handle END) AS ht
    CROSS APPLY
    (
        SELECT
            text = ISNULL(pt.text, ht.text)
    ) AS st
    OUTER APPLY
    (
        /*
        Offsets are in bytes, and an end of -1 is the end of the text. A wait
        with no statement yet, while compiling, has a start of -1.
        */
        SELECT
            statement_text =
                NULLIF
                (
                    SUBSTRING
                    (
                        st.text,
                        pw.statement_start / 2 + 1,
                        CASE
                            WHEN pw.statement_end >= pw.statement_start
                            THEN (pw.statement_end - pw.statement_start) / 2 + 1
                            ELSE LEN(st.text)
                        END
                    ),
                    N''
                )
        WHERE pw.statement_start >= 0
    ) AS ws
    ORDER BY
        pw.sum_duration_ms DESC;
END;


IF LOWER(@event_type) LIKE N'%lock%'
BEGIN
    SELECT
        event_time =
            DATEADD
            (
                MINUTE,
                DATEDIFF
                (
                    MINUTE,
                    GETUTCDATE(),
                    SYSDATETIME()
                ),
                oa.c.value('@timestamp', 'datetime2')
            ),
        /*
        DB_NAME(0) returns the current database, so a report with
        database_id 0 (parallel workers waiting on each other) was
        labeled with the caller's database. The name the event carries
        comes first, so a reused database_id still shows the name the
        event was recorded with; DB_NAME is the fallback.
        */
        database_name =
            COALESCE
            (
                NULLIF(pd.database_name, N''),
                DB_NAME(NULLIF(pd.database_id, 0))
            ),
        database_id = pd.database_id,
        object_id = pd.object_id,
        transaction_id = pd.transaction_id,
        process_transaction_id = pd.transaction_id,
        resource_owner_type = pd.resource_owner_type,
        monitor_loop = oa.c.value('(//@monitorLoop)[1]', 'integer'),
        blocking_spid = bg.value('(process/@spid)[1]', 'integer'),
        blocking_ecid = bg.value('(process/@ecid)[1]', 'integer'),
        blocked_spid = pa.blocked_spid,
        blocked_ecid = pa.blocked_ecid,
        query_text_pre = bd.value('(process/inputbuf/text())[1]', 'nvarchar(max)'),
        wait_time = pa.wait_time,
        transaction_name = pa.transaction_name,
        last_transaction_started = pa.last_transaction_started,
        last_transaction_completed = CONVERT(datetime2, NULL),
        last_batch_started = pa.last_batch_started,
        last_batch_completed = pa.last_batch_completed,
        wait_resource = pa.wait_resource,
        lock_resource = bd.value('(process/@waitresource)[1]', 'nvarchar(1024)'),
        lock_mode = pa.lock_mode,
        status = pa.status,
        priority = pa.priority,
        transaction_count = pa.transaction_count,
        client_app = pa.client_app,
        host_name = pa.host_name,
        login_name = pa.login_name,
        isolation_level = pa.isolation_level,
        log_used = pa.log_used,
        clientoption1 = pa.clientoption1,
        clientoption2 = pa.clientoption2,
        currentdbname = pa.currentdbname,
        currentdbid = pa.currentdbid,
        blocking_level = 0,
        sort_order = CONVERT(varchar(max), ''),
        activity = CASE WHEN oa.c.exist('//blocked-process-report/blocked-process') = 1 THEN 'blocked' END,
        blocked_process_report = oa.c.query('.')
    INTO #blocked
    FROM #human_events_xml AS bx
    OUTER APPLY bx.human_events_xml.nodes('/event') AS oa(c)
    OUTER APPLY
    (
        /*
        One pass over the data elements of the event, PIVOTed by name. Each
        data[@name=...] lookup read all of them again and sorted the
        matches. blocked_process is left out: it is the report itself.
        */
        SELECT
            database_name = CONVERT(sysname, p.database_name),
            database_id = CONVERT(integer, p.database_id),
            object_id = CONVERT(integer, p.object_id),
            transaction_id = CONVERT(bigint, p.transaction_id),
            resource_owner_type = CONVERT(sysname, p.resource_owner_type)
        FROM
        (
            SELECT
                name = d.d.value('@name', 'sysname') COLLATE Latin1_General_BIN2,
                value =
                    CASE
                        WHEN d.d.value('@name', 'sysname') IN (N'resource_owner_type')
                        THEN d.d.value('(text)[1]', 'nvarchar(256)')
                        ELSE d.d.value('(value/text())[1]', 'nvarchar(256)')
                    END
            FROM oa.c.nodes('data[@name != "blocked_process"]') AS d(d)
        ) AS a
        PIVOT
        (
            MAX(a.value)
            FOR a.name IN
            (
                database_name,
                database_id,
                object_id,
                transaction_id,
                resource_owner_type
            )
        ) AS p
    ) AS pd
    OUTER APPLY oa.c.nodes('//blocked-process-report/blocked-process') AS bd(bd)
    OUTER APPLY
    (
        /*
        One pass over the blocked process attributes, PIVOTed by name.
        It measures about the same as the 19 separate value() calls it
        replaced: these attributes open the report, so each call was
        cheap. It stays a PIVOT so the blocked and blocking statements
        read the same way. The names compare in Latin1_General_BIN2, so
        they stay case-sensitive the way the XPath was.
        */
        SELECT
            blocked_spid = CONVERT(integer, p.spid),
            blocked_ecid = CONVERT(integer, p.ecid),
            wait_time = CONVERT(bigint, p.waittime),
            transaction_name = CONVERT(sysname, p.transactionname),
            last_transaction_started = CONVERT(datetime2, p.lasttranstarted),
            last_batch_started = CONVERT(datetime2, p.lastbatchstarted),
            last_batch_completed = CONVERT(datetime2, p.lastbatchcompleted),
            wait_resource = CONVERT(nvarchar(100), p.waitresource),
            lock_mode = CONVERT(nvarchar(10), p.lockMode),
            status = CONVERT(nvarchar(10), p.status),
            priority = CONVERT(integer, p.priority),
            transaction_count = CONVERT(integer, p.trancount),
            client_app = CONVERT(sysname, p.clientapp),
            host_name = CONVERT(sysname, p.hostname),
            login_name = CONVERT(sysname, p.loginname),
            isolation_level = CONVERT(nvarchar(50), p.isolationlevel),
            log_used = CONVERT(bigint, p.logused),
            clientoption1 = CONVERT(bigint, p.clientoption1),
            clientoption2 = CONVERT(bigint, p.clientoption2),
            currentdbname = CONVERT(sysname, p.currentdbname),
            currentdbid = CONVERT(integer, p.currentdb)
        FROM
        (
            SELECT
                name = pat.a.value('local-name(.)', 'sysname') COLLATE Latin1_General_BIN2,
                value = pat.a.value('.', 'nvarchar(1024)')
            FROM bd.bd.nodes('process[1]/@*') AS pat(a)
        ) AS a
        PIVOT
        (
            MAX(a.value)
            FOR a.name IN
            (
                spid,
                ecid,
                waittime,
                transactionname,
                lasttranstarted,
                lastbatchstarted,
                lastbatchcompleted,
                waitresource,
                lockMode,
                status,
                priority,
                trancount,
                clientapp,
                hostname,
                loginname,
                isolationlevel,
                logused,
                clientoption1,
                clientoption2,
                currentdbname,
                currentdb
            )
        ) AS p
    ) AS pa
    OUTER APPLY oa.c.nodes('//blocked-process-report/blocking-process') AS bg(bg)
    OPTION(RECOMPILE);

    ALTER TABLE #blocked
    ADD query_text AS
       REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
       REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
       REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
           query_text_pre COLLATE Latin1_General_BIN2,
       NCHAR(31),N'?'),NCHAR(30),N'?'),NCHAR(29),N'?'),NCHAR(28),N'?'),NCHAR(27),N'?'),NCHAR(26),N'?'),NCHAR(25),N'?'),NCHAR(24),N'?'),NCHAR(23),N'?'),NCHAR(22),N'?'),
       NCHAR(21),N'?'),NCHAR(20),N'?'),NCHAR(19),N'?'),NCHAR(18),N'?'),NCHAR(17),N'?'),NCHAR(16),N'?'),NCHAR(15),N'?'),NCHAR(14),N'?'),NCHAR(12),N'?'),
       NCHAR(11),N'?'),NCHAR(8),N'?'),NCHAR(7),N'?'),NCHAR(6),N'?'),NCHAR(5),N'?'),NCHAR(4),N'?'),NCHAR(3),N'?'),NCHAR(2),N'?'),NCHAR(1),N'?'),NCHAR(0),N'?')
    PERSISTED;

    ALTER TABLE
        #blocked
    ADD blocking_desc AS
            ISNULL
            (
                '(' +
                CONVERT(varchar(10), blocking_spid) +
                ':' +
                CONVERT(varchar(10), blocking_ecid) +
                ')',
                'unresolved process'
            ) PERSISTED,
        blocked_desc AS
            '(' +
            CONVERT(varchar(10), blocked_spid) +
            ':' +
            CONVERT(varchar(10), blocked_ecid) +
            ')' PERSISTED;

    CREATE CLUSTERED INDEX
        blocking
    ON #blocked
        (monitor_loop, blocking_desc);

    CREATE INDEX
        blocked
    ON #blocked
        (monitor_loop, blocked_desc);

    IF @debug = 1 BEGIN SELECT '#blocked' AS table_name, * FROM #blocked AS wa; END;

    SELECT
        event_time =
            DATEADD
            (
                MINUTE,
                DATEDIFF
                (
                    MINUTE,
                    GETUTCDATE(),
                    SYSDATETIME()
                ),
                oa.c.value('@timestamp', 'datetime2')
            ),
        /*
        DB_NAME(0) returns the current database, so a report with
        database_id 0 (parallel workers waiting on each other) was
        labeled with the caller's database. The name the event carries
        comes first, so a reused database_id still shows the name the
        event was recorded with; DB_NAME is the fallback.
        */
        database_name =
            COALESCE
            (
                NULLIF(pd.database_name, N''),
                DB_NAME(NULLIF(pd.database_id, 0))
            ),
        database_id = pd.database_id,
        object_id = pd.object_id,
        /* the event has the transaction of the blocked process: a key here, not in the results */
        transaction_id = pd.transaction_id,
        process_transaction_id = pa.transaction_id,
        resource_owner_type = pd.resource_owner_type,
        monitor_loop = oa.c.value('(//@monitorLoop)[1]', 'integer'),
        blocking_spid = pa.blocking_spid,
        blocking_ecid = pa.blocking_ecid,
        blocked_spid = bd.value('(process/@spid)[1]', 'integer'),
        blocked_ecid = bd.value('(process/@ecid)[1]', 'integer'),
        query_text_pre = bg.value('(process/inputbuf/text())[1]', 'nvarchar(max)'),
        wait_time = pa.wait_time,
        transaction_name = pa.transaction_name,
        /* the report has no transaction times for the blocking process */
        last_transaction_started = CONVERT(datetime2, NULL),
        last_transaction_completed = CONVERT(datetime2, NULL),
        last_batch_started = pa.last_batch_started,
        last_batch_completed = pa.last_batch_completed,
        wait_resource = pa.wait_resource,
        lock_resource = bd.value('(process/@waitresource)[1]', 'nvarchar(1024)'),
        lock_mode = pa.lock_mode,
        status = pa.status,
        priority = pa.priority,
        transaction_count = pa.transaction_count,
        client_app = pa.client_app,
        host_name = pa.host_name,
        login_name = pa.login_name,
        isolation_level = pa.isolation_level,
        log_used = pa.log_used,
        clientoption1 = pa.clientoption1,
        clientoption2 = pa.clientoption2,
        currentdbname = pa.currentdbname,
        currentdbid = pa.currentdbid,
        blocking_level = 0,
        sort_order = CONVERT(varchar(max), ''),
        activity = CASE WHEN oa.c.exist('//blocked-process-report/blocking-process') = 1 THEN 'blocking' END,
        blocked_process_report = oa.c.query('.')
    INTO #blocking
    FROM #human_events_xml AS bx
    OUTER APPLY bx.human_events_xml.nodes('/event') AS oa(c)
    OUTER APPLY
    (
        /*
        One pass over the data elements of the event, PIVOTed by name. Each
        data[@name=...] lookup read all of them again and sorted the
        matches. blocked_process is left out: it is the report itself.
        */
        SELECT
            database_name = CONVERT(sysname, p.database_name),
            database_id = CONVERT(integer, p.database_id),
            object_id = CONVERT(integer, p.object_id),
            transaction_id = CONVERT(bigint, p.transaction_id),
            resource_owner_type = CONVERT(sysname, p.resource_owner_type)
        FROM
        (
            SELECT
                name = d.d.value('@name', 'sysname') COLLATE Latin1_General_BIN2,
                value =
                    CASE
                        WHEN d.d.value('@name', 'sysname') IN (N'resource_owner_type')
                        THEN d.d.value('(text)[1]', 'nvarchar(256)')
                        ELSE d.d.value('(value/text())[1]', 'nvarchar(256)')
                    END
            FROM oa.c.nodes('data[@name != "blocked_process"]') AS d(d)
        ) AS a
        PIVOT
        (
            MAX(a.value)
            FOR a.name IN
            (
                database_name,
                database_id,
                object_id,
                transaction_id,
                resource_owner_type
            )
        ) AS p
    ) AS pd
    OUTER APPLY oa.c.nodes('//blocked-process-report/blocking-process') AS bg(bg)
    OUTER APPLY
    (
        /*
        One pass over the blocking process attributes, PIVOTed by name.
        blocking-process comes after the blocked process and its stack
        frames, and each of the 20 separate value() calls read past all
        of that again, so this is where the one pass saves time. The
        names compare in Latin1_General_BIN2, so they stay case-sensitive
        the way the XPath was.
        */
        SELECT
            blocking_spid = CONVERT(integer, p.spid),
            blocking_ecid = CONVERT(integer, p.ecid),
            wait_time = CONVERT(bigint, p.waittime),
            transaction_name = CONVERT(sysname, p.transactionname),
            last_batch_started = CONVERT(datetime2, p.lastbatchstarted),
            last_batch_completed = CONVERT(datetime2, p.lastbatchcompleted),
            wait_resource = CONVERT(nvarchar(100), p.waitresource),
            lock_mode = CONVERT(nvarchar(10), p.lockMode),
            status = CONVERT(nvarchar(10), p.status),
            priority = CONVERT(integer, p.priority),
            transaction_count = CONVERT(integer, p.trancount),
            client_app = CONVERT(sysname, p.clientapp),
            host_name = CONVERT(sysname, p.hostname),
            login_name = CONVERT(sysname, p.loginname),
            isolation_level = CONVERT(nvarchar(50), p.isolationlevel),
            log_used = CONVERT(bigint, p.logused),
            clientoption1 = CONVERT(bigint, p.clientoption1),
            clientoption2 = CONVERT(bigint, p.clientoption2),
            currentdbname = CONVERT(sysname, p.currentdbname),
            currentdbid = CONVERT(integer, p.currentdb),
            transaction_id = CONVERT(bigint, p.xactid)
        FROM
        (
            SELECT
                name = pat.a.value('local-name(.)', 'sysname') COLLATE Latin1_General_BIN2,
                value = pat.a.value('.', 'nvarchar(1024)')
            FROM bg.bg.nodes('process[1]/@*') AS pat(a)
        ) AS a
        PIVOT
        (
            MAX(a.value)
            FOR a.name IN
            (
                spid,
                ecid,
                waittime,
                transactionname,
                lastbatchstarted,
                lastbatchcompleted,
                waitresource,
                lockMode,
                status,
                priority,
                trancount,
                clientapp,
                hostname,
                loginname,
                isolationlevel,
                logused,
                clientoption1,
                clientoption2,
                currentdbname,
                currentdb,
                xactid
            )
        ) AS p
    ) AS pa
    OUTER APPLY oa.c.nodes('//blocked-process-report/blocked-process') AS bd(bd)
    OPTION(RECOMPILE);

    ALTER TABLE #blocking
    ADD query_text AS
       REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
       REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
       REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
           query_text_pre COLLATE Latin1_General_BIN2,
       NCHAR(31),N'?'),NCHAR(30),N'?'),NCHAR(29),N'?'),NCHAR(28),N'?'),NCHAR(27),N'?'),NCHAR(26),N'?'),NCHAR(25),N'?'),NCHAR(24),N'?'),NCHAR(23),N'?'),NCHAR(22),N'?'),
       NCHAR(21),N'?'),NCHAR(20),N'?'),NCHAR(19),N'?'),NCHAR(18),N'?'),NCHAR(17),N'?'),NCHAR(16),N'?'),NCHAR(15),N'?'),NCHAR(14),N'?'),NCHAR(12),N'?'),
       NCHAR(11),N'?'),NCHAR(8),N'?'),NCHAR(7),N'?'),NCHAR(6),N'?'),NCHAR(5),N'?'),NCHAR(4),N'?'),NCHAR(3),N'?'),NCHAR(2),N'?'),NCHAR(1),N'?'),NCHAR(0),N'?')
    PERSISTED;

    ALTER TABLE
        #blocking
    ADD blocking_desc AS
            ISNULL
            (
                '(' +
                CONVERT(varchar(10), blocking_spid) +
                ':' +
                CONVERT(varchar(10), blocking_ecid) +
                ')',
                'unresolved process'
            ) PERSISTED,
        blocked_desc AS
            '(' +
            CONVERT(varchar(10), blocked_spid) +
            ':' +
            CONVERT(varchar(10), blocked_ecid) +
            ')' PERSISTED;

    CREATE CLUSTERED INDEX
        blocking
    ON #blocking
        (monitor_loop, blocking_desc);

    CREATE INDEX
        blocked
    ON #blocking
        (monitor_loop, blocked_desc);

    IF @debug = 1 BEGIN SELECT '#blocking' AS table_name, b.* FROM #blocking AS b; END;

    WITH
        hierarchy AS
    (
        SELECT
            b.monitor_loop,
            b.blocking_desc,
            b.blocked_desc,
            level = 0,
            sort_order =
                CONVERT
                (
                    varchar(max),
                    b.blocking_desc +
                    ' <-- ' +
                    b.blocked_desc
                )
        FROM #blocking AS b
        WHERE NOT EXISTS
        (
            SELECT
                1/0
            FROM #blocking AS b2
            WHERE b2.monitor_loop = b.monitor_loop
            AND   b2.blocked_desc = b.blocking_desc
        )

        UNION ALL

        SELECT
            bg.monitor_loop,
            bg.blocking_desc,
            bg.blocked_desc,
            h.level + 1,
            sort_order =
                CONVERT
                (
                    varchar(max),
                    h.sort_order +
                    ' ' +
                    bg.blocking_desc +
                    ' <-- ' +
                    bg.blocked_desc
                )
        FROM hierarchy AS h
        JOIN #blocking AS bg
          ON  bg.monitor_loop = h.monitor_loop
          AND bg.blocking_desc = h.blocked_desc
        /*
        Cycle guard: skip a row whose blocked_desc already appears in the
        accumulated sort_order. Two sessions can briefly appear to block each
        other in the same monitor_loop (before the deadlock monitor fires),
        and without a guard the recursion never ends on its own: it hits the
        recursion limit and the statement fails with Msg 530. The sort_order string
        contains every (SPID:ECID) we've visited on this branch; checking for
        the candidate blocked_desc before we follow it prevents the cycle.
        */
        WHERE h.sort_order NOT LIKE '%' + bg.blocked_desc + '%'
    )
    UPDATE
        #blocked
    SET
        blocking_level = h.level,
        sort_order = h.sort_order
    FROM #blocked AS b
    JOIN hierarchy AS h
      ON  h.monitor_loop = b.monitor_loop
      AND h.blocking_desc = b.blocking_desc
      AND h.blocked_desc = b.blocked_desc
    /*
    MAXRECURSION 100 is the default, spelled out to match
    sp_HumanEventsBlockViewer. It is plenty for real blocking chains and
    still acts as a backstop if the cycle guard above is ever bypassed by
    a blocked_desc that doesn't format the same way as expected.
    */
    OPTION(RECOMPILE, MAXRECURSION 100);

    UPDATE
        #blocking
    SET
        blocking_level = bd.blocking_level,
        sort_order = bd.sort_order
    FROM #blocking AS bg
    JOIN #blocked AS bd
      ON  bd.monitor_loop = bg.monitor_loop
      AND bd.blocking_desc = bg.blocking_desc
      AND bd.blocked_desc = bg.blocked_desc
    OPTION(RECOMPILE);

    /*
    The report's object_id is the object only for OBJECT: waits. A KEY:
    wait carries a hobt id in its resource, which sys.partitions of that
    database maps to the object. PAGE: and RID: waits carry a file and page
    id, which sys.dm_db_page_info maps to the object (SQL Server 2019+).
    With optimized locking, the resource is 'XACT: ' and the transaction,
    then one of these. Both rows of a pair use the blocked process's resource.
    */
    SELECT
        lr.lock_resource,
        database_id =
            TRY_CONVERT
            (
                integer,
                LEFT(i.ids, CHARINDEX(N':', i.ids + N':') - 1)
            ),
        hobt_id =
            CASE
                WHEN lr.lock_type = 'KEY'
                THEN TRY_CONVERT(bigint, LEFT(n.id, CHARINDEX(N' ', n.id + N' ') - 1))
            END,
        object_id =
            CASE
                WHEN lr.lock_type = 'OBJECT'
                THEN TRY_CONVERT(integer, LEFT(n.id, CHARINDEX(N':', n.id + N':') - 1))
            END,
        file_id =
            CASE
                WHEN lr.lock_type IN ('RID', 'PAGE')
                THEN TRY_CONVERT(integer, LEFT(n.id, CHARINDEX(N':', n.id + N':') - 1))
            END,
        page_id =
            CASE
                WHEN lr.lock_type IN ('RID', 'PAGE')
                THEN TRY_CONVERT(bigint, LEFT(pg.id, PATINDEX(N'%[ :]%', pg.id + N' ') - 1))
            END,
        contentious_object = CONVERT(sysname, NULL)
    INTO #lock_objects
    FROM
    (
        SELECT DISTINCT
            b.lock_resource,
            lock_type =
                CASE
                    WHEN b.lock_resource LIKE N'KEY: %'
                    OR   b.lock_resource LIKE N'XACT: %KEY: %'
                    THEN 'KEY'
                    WHEN b.lock_resource LIKE N'RID: %'
                    OR   b.lock_resource LIKE N'XACT: %RID: %'
                    THEN 'RID'
                    WHEN b.lock_resource LIKE N'PAGE: %'
                    OR   b.lock_resource LIKE N'XACT: %PAGE: %'
                    THEN 'PAGE'
                    ELSE 'OBJECT'
                END
        FROM #blocked AS b
        WHERE b.lock_resource LIKE N'KEY: %'
        OR    b.lock_resource LIKE N'OBJECT: %'
        OR    b.lock_resource LIKE N'RID: %'
        OR    b.lock_resource LIKE N'PAGE: %'
        OR    b.lock_resource LIKE N'XACT: %KEY: %'
        OR    b.lock_resource LIKE N'XACT: %RID: %'
        OR    b.lock_resource LIKE N'XACT: %PAGE: %'
        OR    b.lock_resource LIKE N'XACT: %OBJECT: %'
    ) AS lr
    CROSS APPLY
    (
        /* what follows 'KEY: ', 'RID: ', 'PAGE: ', or 'OBJECT: ' */
        SELECT
            ids =
                SUBSTRING
                (
                    lr.lock_resource,
                    CHARINDEX(lr.lock_type + N': ', lr.lock_resource) + LEN(lr.lock_type) + 2,
                    1024
                )
    ) AS i
    CROSS APPLY
    (
        SELECT
            id = SUBSTRING(i.ids, CHARINDEX(N':', i.ids) + 1, 1024)
    ) AS n
    CROSS APPLY
    (
        SELECT
            id = SUBSTRING(n.id, CHARINDEX(N':', n.id) + 1, 1024)
    ) AS pg
    OPTION(RECOMPILE);

    DECLARE
        @lock_database_id integer,
        @lock_sql nvarchar(max),
        @lock_message nvarchar(2048),
        @lock_database_name sysname,
        @lock_unknown bigint,
        @lock_file_id integer,
        @lock_page_id bigint,
        @lock_cursor CURSOR,
        @lock_page_cursor CURSOR;

    SET
        @lock_cursor =
        CURSOR
        LOCAL
        FAST_FORWARD
    FOR
    SELECT DISTINCT
        lo.database_id
    FROM #lock_objects AS lo
    WHERE lo.hobt_id IS NOT NULL
    AND   DB_NAME(lo.database_id) IS NOT NULL;

    OPEN @lock_cursor;

    FETCH NEXT
    FROM @lock_cursor
    INTO @lock_database_id;

    WHILE @@FETCH_STATUS = 0
    BEGIN
        /* the lock timeout ends with the dynamic batch */
        SET @lock_sql = N'
    SET LOCK_TIMEOUT 1000;

    UPDATE
        lo
    SET
        lo.object_id = p.object_id
    FROM #lock_objects AS lo
    JOIN ' + QUOTENAME(DB_NAME(@lock_database_id)) + N'.sys.partitions AS p
      ON p.hobt_id = lo.hobt_id
    WHERE lo.database_id = @database_id;';

        BEGIN TRY
            EXECUTE sys.sp_executesql
                @lock_sql,
              N'@database_id integer',
                @lock_database_id;
        END TRY
        BEGIN CATCH
            /* those key locks stay unresolved */
            SELECT
                @lock_message = ERROR_MESSAGE(),
                @lock_database_name = DB_NAME(@lock_database_id);

            RAISERROR(N'The tables of the key lock waits in database %s could not be looked up, so they show as Unresolved: %s', 10, 1, @lock_database_name, @lock_message) WITH NOWAIT;
        END CATCH;

        FETCH NEXT
        FROM @lock_cursor
        INTO @lock_database_id;
    END;

    /*
    One call for each page: sys.dm_db_page_info raises an error for a page
    that is gone, and then only that page stays unresolved. The function
    isn't there before SQL Server 2019. Azure SQL Database has it, and
    reports version 12.
    */
    IF @v >= 15
    OR @azure = 1
    BEGIN
        SET @lock_sql = N'
    SET LOCK_TIMEOUT 1000;

    UPDATE
        lo
    SET
        lo.object_id = pi.object_id
    FROM #lock_objects AS lo
    CROSS JOIN sys.dm_db_page_info(@database_id, @file_id, @page_id, ''LIMITED'') AS pi
    WHERE lo.database_id = @database_id
    AND   lo.file_id = @file_id
    AND   lo.page_id = @page_id
    AND   pi.object_id > 0;';

        SET
            @lock_page_cursor =
            CURSOR
            LOCAL
            STATIC
        FOR
        SELECT DISTINCT
            lo.database_id,
            lo.file_id,
            lo.page_id
        FROM #lock_objects AS lo
        WHERE lo.file_id IS NOT NULL
        AND   lo.page_id IS NOT NULL
        AND   DB_NAME(lo.database_id) IS NOT NULL;

        OPEN @lock_page_cursor;

        FETCH NEXT
        FROM @lock_page_cursor
        INTO
            @lock_database_id,
            @lock_file_id,
            @lock_page_id;

        WHILE @@FETCH_STATUS = 0
        BEGIN
            BEGIN TRY
                EXECUTE sys.sp_executesql
                    @lock_sql,
                  N'@database_id integer,
                    @file_id integer,
                    @page_id bigint',
                    @lock_database_id,
                    @lock_file_id,
                    @lock_page_id;
            END TRY
            BEGIN CATCH
                /* this page stays unresolved */
                SET @lock_message = ERROR_MESSAGE();

                IF @debug = 1 BEGIN RAISERROR(N'The table of page %d:%d:%I64d could not be looked up: %s', 0, 1, @lock_database_id, @lock_file_id, @lock_page_id, @lock_message) WITH NOWAIT; END;
            END CATCH;

            FETCH NEXT
            FROM @lock_page_cursor
            INTO
                @lock_database_id,
                @lock_file_id,
                @lock_page_id;
        END;
    END;

    /*
    With @object_name, a key, page, or row lock wait whose table is unknown can
    be on that table, so it stays in the results and is marked Unresolved.
    */
    SELECT
        @lock_unknown = COUNT_BIG(*)
    FROM #lock_objects AS lo
    WHERE (lo.hobt_id IS NOT NULL
           OR lo.page_id IS NOT NULL)
    AND   lo.object_id IS NULL
    AND   lo.database_id = DB_ID(@database_name)
    AND   @object_name <> N'';

    IF @lock_unknown > 0
    BEGIN
        RAISERROR(N'The table is unknown for %I64d key, page, or row lock(s), so waits on them are in the results even with @object_name, marked Unresolved. Check wait_resource to see if they are on that table.', 10, 1, @lock_unknown) WITH NOWAIT;
    END;

    /*
    An RPC's input buffer has the ids of the procedure and not its name:
    Proc [Database Id = 5 Object Id = 12345]
    */
    SELECT
        b.query_text,
        database_id = TRY_CONVERT(integer, LEFT(i.database_text, CHARINDEX(N' ', i.database_text + N' ') - 1)),
        object_id = TRY_CONVERT(integer, LEFT(i.object_text, CHARINDEX(N']', i.object_text + N']') - 1))
    INTO #rpc_buffers
    FROM
    (
        SELECT
            bg.query_text
        FROM #blocking AS bg

        UNION

        SELECT
            bd.query_text
        FROM #blocked AS bd
    ) AS b
    CROSS APPLY
    (
        SELECT
            database_text = SUBSTRING(b.query_text, CHARINDEX(N'Database Id = ', b.query_text) + 14, 20),
            object_text = SUBSTRING(b.query_text, CHARINDEX(N'Object Id = ', b.query_text) + 12, 20)
    ) AS i
    WHERE b.query_text LIKE @inputbuf_bom + N'Proc |[Database Id = %' ESCAPE N'|'
    OPTION(RECOMPILE);

    INSERT
        #object_names WITH(TABLOCK)
    (
        database_id,
        object_id
    )
    SELECT
        lo.database_id,
        lo.object_id
    FROM #lock_objects AS lo
    WHERE lo.database_id IS NOT NULL
    AND   lo.object_id IS NOT NULL

    UNION

    SELECT
        rb.database_id,
        rb.object_id
    FROM #rpc_buffers AS rb
    WHERE rb.database_id IS NOT NULL
    AND   rb.object_id IS NOT NULL;

    EXECUTE sys.sp_executesql
        @object_names_sql;

    UPDATE
        lo
    SET
        lo.contentious_object = obn.object_name
    FROM #lock_objects AS lo
    JOIN #object_names AS obn
      ON  obn.database_id = lo.database_id
      AND obn.object_id = lo.object_id;

    SELECT
        kheb.event_time,
        kheb.database_name,
        contentious_object =
            ISNULL
            (
                kheb.contentious_object,
                N'Unresolved: ' +
                N'database: ' +
                ISNULL(kheb.database_name, N'unknown') +
                N' object_id: ' +
                RTRIM(kheb.object_id)
            ),
        kheb.activity,
        blocking_tree =
            REPLICATE(' > ', kheb.blocking_level) +
            CASE kheb.activity
                 WHEN 'blocking'
                 THEN '(' + kheb.blocking_desc + ') is blocking (' + kheb.blocked_desc + ')'
                 ELSE ' > (' + kheb.blocked_desc + ') is blocked by (' + kheb.blocking_desc + ')'
            END,
        spid =
            CASE kheb.activity
                 WHEN 'blocking'
                 THEN kheb.blocking_spid
                 ELSE kheb.blocked_spid
            END,
        ecid =
            CASE kheb.activity
                 WHEN 'blocking'
                 THEN kheb.blocking_ecid
                 ELSE kheb.blocked_ecid
            END,
        query_text =
            CASE
                WHEN kheb.query_text
                     LIKE @inputbuf_bom + N'Proc |[Database Id = %' ESCAPE N'|'
                THEN
                    (
                        SELECT
                            [processing-instruction(query)] =
                                /* no name for a dropped procedure or database, or one that could not be read */
                                REPLACE(COALESCE
                                (
                                    (
                                        SELECT TOP (1)
                                            obn.schema_name + N'.' + obn.object_name
                                        FROM #rpc_buffers AS rb
                                        JOIN #object_names AS obn
                                          ON  obn.database_id = rb.database_id
                                          AND obn.object_id = rb.object_id
                                        WHERE rb.query_text = kheb.query_text
                                    ),
                                    kheb.query_text
                                ) COLLATE Latin1_General_BIN2, N'?>', N'? >')
                        FOR XML
                            PATH(N''),
                            TYPE
                    )
                ELSE
                    (
                        SELECT
                            [processing-instruction(query)] =
                                REPLACE(kheb.query_text, N'?>', N'? >')
                        FOR XML
                            PATH(N''),
                            TYPE
                    )
            END,
        wait_time_ms =
            kheb.wait_time,
        kheb.status,
        kheb.isolation_level,
        kheb.lock_mode,
        kheb.resource_owner_type,
        kheb.transaction_count,
        kheb.transaction_name,
        kheb.last_transaction_started,
        kheb.last_transaction_completed,
        kheb.last_batch_started,
        kheb.last_batch_completed,
        client_option_1 =
            SUBSTRING
            (
                CASE WHEN kheb.clientoption1 & 16 = 16 THEN ', ARITHIGNORE' ELSE '' END +
                CASE WHEN kheb.clientoption1 & 64 = 64 THEN ', ARITHABORT' ELSE '' END +
                CASE WHEN kheb.clientoption1 & 32768 = 32768 THEN ', NUMERIC_ROUNDABORT' ELSE '' END +
                CASE WHEN kheb.clientoption1 & 131072 = 131072 THEN ', XACT_ABORT' ELSE '' END +
                CASE WHEN kheb.clientoption1 & 2097152 = 2097152 THEN ', NOCOUNT' ELSE '' END +
                CASE WHEN kheb.clientoption1 & 134217728 = 134217728 THEN ', QUOTED_IDENTIFIER' ELSE '' END +
                CASE WHEN kheb.clientoption1 & 536870912 = 536870912 THEN ', ANSI_NULL_DFLT_ON' ELSE '' END +
                CASE WHEN kheb.clientoption1 & 1073741824 = 1073741824 THEN ', ANSI_NULL_DFLT_OFF' ELSE '' END,
                3,
                8000
            ),
        client_option_2 =
            SUBSTRING
            (
                CASE WHEN kheb.clientoption2 & 2 = 2 THEN ', IMPLICIT_TRANSACTIONS' ELSE '' END +
                CASE WHEN kheb.clientoption2 & 4 = 4 THEN ', CURSOR_CLOSE_ON_COMMIT' ELSE '' END +
                CASE WHEN kheb.clientoption2 & 8 = 8 THEN ', ANSI_WARNINGS' ELSE '' END +
                CASE WHEN kheb.clientoption2 & 16 = 16 THEN ', ANSI_PADDING' ELSE '' END +
                CASE WHEN kheb.clientoption2 & 32 = 32 THEN ', ANSI_NULLS' ELSE '' END +
                CASE WHEN kheb.clientoption2 & 8192 = 8192 THEN ', CONCAT_NULL_YIELDS_NULL' ELSE '' END,
                3,
                8000
            ),
        kheb.wait_resource,
        kheb.priority,
        kheb.log_used,
        kheb.client_app,
        kheb.host_name,
        kheb.login_name,
        kheb.transaction_id,
        kheb.process_transaction_id,
        kheb.database_id,
        kheb.currentdbname,
        kheb.currentdbid,
        kheb.blocked_process_report,
        kheb.sort_order,
        kheb.blocking_spid,
        kheb.blocking_ecid,
        kheb.blocked_spid,
        kheb.blocked_ecid,
        kheb.lock_resource,
        kheb.contentious_object_id,
        kheb.is_unknown_lock
    INTO #blocks
    FROM
    (
        SELECT
            bg.*,
            lo.contentious_object,
            contentious_object_id = lo.object_id,
            is_unknown_lock =
                CASE
                    WHEN (lo.hobt_id IS NOT NULL
                          OR lo.page_id IS NOT NULL)
                    AND  lo.object_id IS NULL
                    AND  lo.database_id = DB_ID(@database_name)
                    THEN 1
                    ELSE 0
                END
        FROM #blocking AS bg
        LEFT JOIN #lock_objects AS lo
          ON lo.lock_resource = bg.lock_resource
        WHERE (bg.database_name = @database_name
               OR @database_name = N'')

        UNION ALL

        SELECT
            bd.*,
            lo.contentious_object,
            contentious_object_id = lo.object_id,
            is_unknown_lock =
                CASE
                    WHEN (lo.hobt_id IS NOT NULL
                          OR lo.page_id IS NOT NULL)
                    AND  lo.object_id IS NULL
                    AND  lo.database_id = DB_ID(@database_name)
                    THEN 1
                    ELSE 0
                END
        FROM #blocked AS bd
        LEFT JOIN #lock_objects AS lo
          ON lo.lock_resource = bd.lock_resource
        WHERE (bd.database_name = @database_name
               OR @database_name = N'')
    ) AS kheb
    OPTION(RECOMPILE);

    SELECT
        blocked_process_report =
            'blocked_process_report',
        b.event_time,
        b.database_name,
        b.currentdbname,
        b.contentious_object,
        b.activity,
        b.blocking_tree,
        b.spid,
        b.ecid,
        b.query_text,
        b.wait_time_ms,
        b.status,
        b.isolation_level,
        b.lock_mode,
        b.resource_owner_type,
        b.transaction_count,
        b.transaction_name,
        b.last_transaction_started,
        b.last_transaction_completed,
        b.last_batch_started,
        b.last_batch_completed,
        b.client_option_1,
        b.client_option_2,
        b.wait_resource,
        b.priority,
        b.log_used,
        b.client_app,
        b.host_name,
        b.login_name,
        transaction_id = b.process_transaction_id,
        blocked_process_report_xml =
            b.blocked_process_report
    FROM
    (
        SELECT
            b.*,
            n =
                ROW_NUMBER() OVER
                (
                    PARTITION BY
                        b.transaction_id,
                        b.activity,
                        b.blocking_spid,
                        b.blocking_ecid,
                        b.blocked_spid,
                        b.blocked_ecid,
                        b.lock_resource
                    ORDER BY
                        b.event_time DESC
                )
        FROM #blocks AS b
    ) AS b
    WHERE b.n = 1
    AND   (b.contentious_object_id = CONVERT(integer, @object_id)
           OR b.is_unknown_lock = 1
           OR @object_name = N'')
    /*
    spids are reused, so one blocking pair can show up again later
    with the same sort_order. event_time puts those in order, and the
    rest of the n = 1 key above ends the ties.
    */
    ORDER BY
        b.sort_order,
        CASE
            WHEN b.activity = 'blocking'
            THEN -1
            ELSE +1
        END,
        b.spid,
        b.ecid,
        b.event_time,
        b.transaction_id,
        b.lock_resource,
        b.blocking_spid,
        b.blocking_ecid,
        b.blocked_spid,
        b.blocked_ecid
    OPTION(RECOMPILE);

    SELECT DISTINCT
        b.*
    INTO #available_plans
    FROM
    (
        SELECT
            available_plans =
                'available_plans',
            b.database_name,
            b.database_id,
            b.currentdbname,
            b.currentdbid,
            b.contentious_object,
            query_text =
                TRY_CAST(b.query_text AS nvarchar(max)),
            sql_handle =
                CONVERT(varbinary(64), n.c.value('@sqlhandle', 'varchar(130)'), 1),
            stmtstart =
                ISNULL(n.c.value('@stmtstart', 'integer'), 0),
            stmtend =
                ISNULL(n.c.value('@stmtend', 'integer'), -1)
        FROM #blocks AS b
        CROSS APPLY b.blocked_process_report.nodes('/event/data/value/blocked-process-report/blocking-process/process[@spid = sql:column("b.spid") and @ecid = sql:column("b.ecid")]/executionStack/frame[not(@sqlhandle = "0x0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000")]') AS n(c)
        /*
        Every #blocks row holds the whole report, so each branch reads
        only the frames of the process the row describes. Without this,
        the blocked row's text was paired with the blocker's frames and
        the blocking row's text with the victim's frames.
        */
        WHERE b.activity = 'blocking'
        AND  (b.database_name = @database_name
                OR @database_name = N'')
        AND  (b.contentious_object_id = CONVERT(integer, @object_id)
                OR b.is_unknown_lock = 1
                OR @object_name = N'')

        UNION ALL

        SELECT
            available_plans =
                'available_plans',
            b.database_name,
            b.database_id,
            b.currentdbname,
            b.currentdbid,
            b.contentious_object,
            query_text =
                TRY_CAST(b.query_text AS nvarchar(max)),
            sql_handle =
                CONVERT(varbinary(64), n.c.value('@sqlhandle', 'varchar(130)'), 1),
            stmtstart =
                ISNULL(n.c.value('@stmtstart', 'integer'), 0),
            stmtend =
                ISNULL(n.c.value('@stmtend', 'integer'), -1)
        FROM #blocks AS b
        CROSS APPLY b.blocked_process_report.nodes('/event/data/value/blocked-process-report/blocked-process/process/executionStack/frame[not(@sqlhandle = "0x0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000")]') AS n(c)
        WHERE b.activity = 'blocked'
        AND  (b.database_name = @database_name
                OR @database_name = N'')
        AND  (b.contentious_object_id = CONVERT(integer, @object_id)
                OR b.is_unknown_lock = 1
                OR @object_name = N'')
    ) AS b
    OPTION(RECOMPILE);

    IF @debug = 1 BEGIN SELECT '#available_plans' AS table_name, * FROM #available_plans AS wa OPTION(RECOMPILE); END;

    SELECT
        deqs.sql_handle,
        deqs.plan_handle,
        deqs.statement_start_offset,
        deqs.statement_end_offset,
        deqs.creation_time,
        deqs.last_execution_time,
        deqs.execution_count,
        total_worker_time_ms =
            deqs.total_worker_time / 1000.,
        avg_worker_time_ms =
            CONVERT(decimal(38, 6), deqs.total_worker_time / 1000. / NULLIF(deqs.execution_count, 0)),
        total_elapsed_time_ms =
            deqs.total_elapsed_time / 1000.,
        avg_elapsed_time =
            CONVERT(decimal(38, 6), deqs.total_elapsed_time / 1000. / NULLIF(deqs.execution_count, 0)),
        /* * 1.0 forces decimal division; bigint / integer truncates */
        executions_per_second =
            ISNULL
            (
                CONVERT
                (
                    decimal(38,2),
                    deqs.execution_count * 1.0 /
                        NULLIF
                        (
                            DATEDIFF
                            (
                                SECOND,
                                deqs.creation_time,
                                NULLIF(deqs.last_execution_time, '1900-01-01 00:00:00.000')
                            ),
                            0
                        )
                ),
                0
            ),
        total_physical_reads_mb =
            deqs.total_physical_reads * 8. / 1024.,
        total_logical_writes_mb =
            deqs.total_logical_writes * 8. / 1024.,
        total_logical_reads_mb =
            deqs.total_logical_reads * 8. / 1024.,
        /* grant columns are already KB, not 8 KB pages */
        min_grant_mb =
            deqs.min_grant_kb / 1024.,
        max_grant_mb =
            deqs.max_grant_kb / 1024.,
        min_used_grant_mb =
            deqs.min_used_grant_kb / 1024.,
        max_used_grant_mb =
            deqs.max_used_grant_kb / 1024.,
        deqs.min_reserved_threads,
        deqs.max_reserved_threads,
        deqs.min_used_threads,
        deqs.max_used_threads,
        deqs.total_rows
    INTO #dm_exec_query_stats
    FROM sys.dm_exec_query_stats AS deqs
    WHERE EXISTS
    (
        SELECT
            1/0
        FROM #available_plans AS ap
        WHERE ap.sql_handle = deqs.sql_handle
    )
    AND deqs.query_hash IS NOT NULL;

    CREATE CLUSTERED INDEX
        deqs
    ON #dm_exec_query_stats
    (
        sql_handle,
        plan_handle
    );

    CREATE TABLE
        #query_plans
    (
        plan_handle varbinary(64) NOT NULL,
        statement_start_offset integer NOT NULL,
        statement_end_offset integer NOT NULL,
        dbid integer NULL,
        query_plan xml NULL,
        has_plan_text integer NOT NULL DEFAULT 0,
        PRIMARY KEY CLUSTERED (plan_handle, statement_start_offset, statement_end_offset)
    );

    INSERT INTO
        #query_plans
    WITH
        (TABLOCK)
    (
        plan_handle,
        statement_start_offset,
        statement_end_offset
    )
    SELECT DISTINCT
        deqs.plan_handle,
        deqs.statement_start_offset,
        deqs.statement_end_offset
    FROM #dm_exec_query_stats AS deqs
    WHERE EXISTS
    (
        SELECT
            1/0
        FROM #available_plans AS ap
        WHERE ap.sql_handle = deqs.sql_handle
        AND   ap.stmtstart = deqs.statement_start_offset
        AND   ap.stmtend = deqs.statement_end_offset
    )
    OPTION(RECOMPILE);

    /*
    Reading a plan waits behind a schema modification lock on a table in it. So
    read the plans one at a time, each one once, and lose only the locked ones.
    The first time-out takes one second, the next ones 0.1 seconds, and after 20
    a locked plan is skipped at once: about three seconds in total. The lock
    time-out ends with the dynamic batch, so the caller's comes back.
    */
    DECLARE
        @plan_sql nvarchar(max) = N'
DECLARE
    @plan_handle varbinary(64),
    @start_offset integer,
    @end_offset integer,
    @time_outs integer = 0,
    @plan_cursor CURSOR;

/* a shorter time-out of the caller stays */
IF @@LOCK_TIMEOUT NOT BETWEEN 0 AND 1000
BEGIN
    SET LOCK_TIMEOUT 1000;
END;

SET
    @plan_cursor =
    CURSOR
    LOCAL
    STATIC
    READ_ONLY
FOR
SELECT
    qp.plan_handle,
    qp.statement_start_offset,
    qp.statement_end_offset
FROM #query_plans AS qp;

OPEN @plan_cursor;

FETCH NEXT
FROM @plan_cursor
INTO @plan_handle, @start_offset, @end_offset;

WHILE @@FETCH_STATUS = 0
BEGIN
    BEGIN TRY
        UPDATE
            qp
        SET
            qp.dbid = deps.dbid,
            qp.query_plan = TRY_CAST(deps.query_plan AS xml),
            qp.has_plan_text = CASE WHEN deps.query_plan IS NOT NULL THEN 1 ELSE 0 END
        FROM #query_plans AS qp
        CROSS APPLY sys.dm_exec_text_query_plan
        (
            @plan_handle,
            @start_offset,
            @end_offset
        ) AS deps
        WHERE qp.plan_handle = @plan_handle
        AND   qp.statement_start_offset = @start_offset
        AND   qp.statement_end_offset = @end_offset;
    END TRY
    BEGIN CATCH
        IF ERROR_NUMBER() <> 1222
        BEGIN
            THROW;
        END;

        SET @time_outs += 1;

        IF  @time_outs = 1
        AND @@LOCK_TIMEOUT > 100
        BEGIN
            SET LOCK_TIMEOUT 100;
        END;

        IF @time_outs = 20
        BEGIN
            SET LOCK_TIMEOUT 0;
        END;
    END CATCH;

    FETCH NEXT
    FROM @plan_cursor
    INTO @plan_handle, @start_offset, @end_offset;
END;

IF @time_outs > 0
BEGIN
    RAISERROR(''Some execution plans were left out (%d), because a schema change has a lock on a table they use. Run again when it has finished.'', 10, 1, @time_outs) WITH NOWAIT;
END;';

    EXECUTE sys.sp_executesql
        @plan_sql;

    SELECT
        ap.available_plans,
        ap.database_name,
        ap.currentdbname,
        query_text =
            TRY_CAST(ap.query_text AS xml),
        ap.query_plan,
        ap.creation_time,
        ap.last_execution_time,
        ap.execution_count,
        ap.executions_per_second,
        ap.total_worker_time_ms,
        ap.avg_worker_time_ms,
        ap.total_elapsed_time_ms,
        ap.avg_elapsed_time,
        ap.total_logical_reads_mb,
        ap.total_physical_reads_mb,
        ap.total_logical_writes_mb,
        ap.min_grant_mb,
        ap.max_grant_mb,
        ap.min_used_grant_mb,
        ap.max_used_grant_mb,
        ap.min_reserved_threads,
        ap.max_reserved_threads,
        ap.min_used_threads,
        ap.max_used_threads,
        ap.total_rows,
        ap.sql_handle,
        ap.statement_start_offset,
        ap.statement_end_offset
    FROM
    (

        SELECT
            ap.*,
            c.statement_start_offset,
            c.statement_end_offset,
            c.plan_handle,
            c.creation_time,
            c.last_execution_time,
            c.execution_count,
            c.total_worker_time_ms,
            c.avg_worker_time_ms,
            c.total_elapsed_time_ms,
            c.avg_elapsed_time,
            c.executions_per_second,
            c.total_physical_reads_mb,
            c.total_logical_writes_mb,
            c.total_logical_reads_mb,
            c.min_grant_mb,
            c.max_grant_mb,
            c.min_used_grant_mb,
            c.max_used_grant_mb,
            c.min_reserved_threads,
            c.max_reserved_threads,
            c.min_used_threads,
            c.max_used_threads,
            c.total_rows,
            c.query_plan
        FROM #available_plans AS ap
        OUTER APPLY
        (
            SELECT
                deqs.*,
                deps.query_plan
            FROM #dm_exec_query_stats AS deqs
            JOIN #query_plans AS deps
              ON  deps.plan_handle = deqs.plan_handle
              AND deps.statement_start_offset = deqs.statement_start_offset
              AND deps.statement_end_offset = deqs.statement_end_offset
            WHERE deqs.sql_handle = ap.sql_handle
            AND   deqs.statement_start_offset = ap.stmtstart
            AND   deqs.statement_end_offset = ap.stmtend
            AND   deps.dbid IN (ap.database_id, ap.currentdbid)
        ) AS c
    ) AS ap
    WHERE ap.query_plan IS NOT NULL
    /*
    Plans with the same average CPU tie, so the rest of the plan key
    follows: the statement, its plan, and the report row it came from.
    */
    ORDER BY
        ap.avg_worker_time_ms DESC,
        ap.sql_handle,
        ap.statement_start_offset,
        ap.statement_end_offset,
        ap.plan_handle,
        ap.database_name,
        ap.database_id,
        ap.currentdbname,
        ap.currentdbid,
        ap.contentious_object,
        ap.query_text
    OPTION(RECOMPILE, LOOP JOIN, HASH JOIN);
END;

/* End magic happening */

IF @keep_alive = 0
BEGIN
    IF @debug = 1
    BEGIN
        RAISERROR(@stop_sql, 0, 1) WITH NOWAIT;
        RAISERROR(N'all done, stopping session', 0, 1) WITH NOWAIT;
    END;
    EXECUTE (@stop_sql);

    IF @debug = 1
    BEGIN
        RAISERROR(@drop_sql, 0, 1) WITH NOWAIT;
        RAISERROR(N'and dropping session', 0, 1) WITH NOWAIT;
    END;
    EXECUTE (@drop_sql);

    /*
    DROP EVENT SESSION removes only metadata — the event_file target's
    .xel files stay on disk, and because every throwaway run uses a
    fresh GUID in the filename, max_rollover_files never prunes across
    runs: one orphaned file per run, forever. The file has served its
    whole purpose by now (it was read into the temp tables above), so
    delete it where we can. sys.xp_delete_files is checked by existence
    rather than version on purpose — it is present on 2017 and 2019 as
    well as 2022+ (verified live), just not documented until 2022 — and
    it wants one absolute path pattern. Where it does not exist, say
    where the file was left rather than leaving it silently.
    */
    IF @xel_pattern IS NOT NULL
    BEGIN
        IF ISNULL(IS_SRVROLEMEMBER(N'sysadmin'), 0) = 0
        BEGIN
            RAISERROR(N'Only sysadmin can delete files from T-SQL; session files matching %s were left behind.%s', 10, 1, @xel_pattern, @rds_file_note) WITH NOWAIT;
        END;
        ELSE IF EXISTS
        (
            SELECT
                1/0
            FROM sys.all_objects AS ao
            WHERE ao.name = N'xp_delete_files'
        )
        BEGIN
            BEGIN TRY
                EXECUTE sys.xp_delete_files
                    @xel_pattern;

                IF @debug = 1 BEGIN RAISERROR(N'Deleted session files: %s', 0, 1, @xel_pattern) WITH NOWAIT; END;
            END TRY
            BEGIN CATCH
                RAISERROR(N'Could not delete session files matching %s; clean them up manually.', 10, 1, @xel_pattern) WITH NOWAIT;
            END CATCH;
        END;
        ELSE
        BEGIN
            RAISERROR(N'This SQL Server version cannot delete files from T-SQL; session files matching %s were left behind.', 10, 1, @xel_pattern) WITH NOWAIT;
        END;
    END;
END;
RETURN;


/*This section handles outputting data to tables*/
output_results:
IF @debug = 1 BEGIN RAISERROR(N'Starting data collection.', 0, 1) WITH NOWAIT; END;

/*
One logging run per output database and schema: each run logs every keeper
session, so a second one would log every event again. The lock is taken in
the output database, which all callers share. A run that was cancelled leaves
it with its connection, which may take it again.
*/
SELECT
    @applock_executer = QUOTENAME(@output_database_name) + N'.sys.sp_executesql',
    @applock_sql = N'
SELECT
    @resource = N''HumanEvents logging '' + CONVERT(nvarchar(11), SCHEMA_ID(@schema_name));

IF APPLOCK_MODE(N''public'', @resource, N''Session'') = N''NoLock''
BEGIN
    EXECUTE @result = sys.sp_getapplock
        @Resource = @resource,
        @LockMode = N''Exclusive'',
        @LockOwner = N''Session'',
        @LockTimeout = 0;
END;';

EXECUTE @applock_executer
    @applock_sql,
  N'@schema_name sysname, @resource nvarchar(255) OUTPUT, @result integer OUTPUT',
    @output_schema_name,
    @applock_resource OUTPUT,
    @applock_result OUTPUT;

IF @applock_result < 0
BEGIN
    RAISERROR(N'Another run of sp_HumanEvents already logs to %s.%s. It picks up new keeper sessions, so this run stops here. A run that was cancelled keeps its lock until its connection closes.', 10, 1, @output_database_name, @output_schema_name) WITH NOWAIT;
    RETURN;
END;

SET @applock_held = 1;

/*
Starts one stopped keeper session. Another call may have started it (25705)
or dropped it (15151) since the check, and the next pass looks again. 15151
is also the error for a missing permission: then the session is still there.
*/
SET @start_template = N'
BEGIN TRY
    ALTER EVENT SESSION {name} ON SERVER STATE = START;
END TRY
BEGIN CATCH
    IF ERROR_NUMBER() NOT IN (15151, 25705)
    BEGIN
        THROW;
    END;

    IF  ERROR_NUMBER() = 15151
    AND CHARINDEX({literal}, @start_warned) = 0
    AND EXISTS
    (
        SELECT
            1/0
        FROM sys.server_event_sessions AS ses
        WHERE QUOTENAME(ses.name) = {literal}
    )
    BEGIN
        SET @start_warned += {literal};
        RAISERROR(N''Warning: session %s is stopped and this login is not allowed to start it, so nothing is logged from it. The login needs the ALTER ANY EVENT SESSION permission. On SQL Server 2022 and later, ALTER ANY EVENT SESSION ENABLE is enough.'', 10, 1, {literal}) WITH NOWAIT;
    END;
END CATCH;
';

IF @azure = 1
BEGIN
    SET @start_template =
        REPLACE
        (
            REPLACE
            (
                REPLACE
                (
                    @start_template,
                    N'ON SERVER',
                    N'ON DATABASE'
                ),
                N'sys.server_event_sessions',
                N'sys.database_event_sessions'
            ),
            N'The login needs the ALTER ANY EVENT SESSION permission. On SQL Server 2022 and later, ALTER ANY EVENT SESSION ENABLE is enough.',
            N'The login needs the ALTER ANY DATABASE EVENT SESSION or ALTER ANY DATABASE EVENT SESSION ENABLE permission.'
        );
END;

WHILE 1 = 1
BEGIN
    SET @the_sleeper_must_awaken = N'';
    IF @azure = 0
    BEGIN
        IF NOT EXISTS
        (
            /*If we don't find any sessions to poll from, wait 5 seconds and restart loop*/
            SELECT
                1/0
            FROM sys.server_event_sessions AS ses
            LEFT JOIN sys.dm_xe_sessions AS dxs
              ON dxs.name = ses.name
            WHERE ses.name LIKE N'keeper[_]HumanEvents[_]%'
            AND   dxs.create_time IS NOT NULL
        )
        BEGIN
            IF @debug = 1 BEGIN RAISERROR(N'No matching active session names found starting with keeper_HumanEvents', 0, 1) WITH NOWAIT; END;
        END;

        /*If we find any stopped sessions, turn them back on*/
        SELECT
            @the_sleeper_must_awaken +=
                REPLACE
                (
                    REPLACE
                    (
                        @start_template,
                        N'{literal}',
                        N'N''' + REPLACE(QUOTENAME(ses.name), N'''', N'''''') + N''''
                    ),
                    N'{name}',
                    QUOTENAME(ses.name)
                )
        FROM sys.server_event_sessions AS ses
        LEFT JOIN sys.dm_xe_sessions AS dxs
          ON dxs.name = ses.name
        WHERE ses.name LIKE N'keeper[_]HumanEvents[_]%'
        AND   dxs.create_time IS NULL;
    END;
    ELSE
    BEGIN
        /*If we don't find any sessions to poll from, wait 5 seconds and restart loop*/
        IF NOT EXISTS
        (
            SELECT
                1/0
            FROM sys.database_event_sessions AS ses
            JOIN sys.dm_xe_database_sessions AS dxs
              ON dxs.name = ses.name
            WHERE ses.name LIKE N'keeper[_]HumanEvents[_]%'
        )
        BEGIN
            IF @debug = 1 BEGIN RAISERROR(N'No matching active session names found starting with keeper_HumanEvents', 0, 1) WITH NOWAIT; END;
        END;

        /*If we find any stopped sessions, turn them back on*/
        SELECT
            @the_sleeper_must_awaken +=
                REPLACE
                (
                    REPLACE
                    (
                        @start_template,
                        N'{literal}',
                        N'N''' + REPLACE(QUOTENAME(ses.name), N'''', N'''''') + N''''
                    ),
                    N'{name}',
                    QUOTENAME(ses.name)
                )
        FROM sys.database_event_sessions AS ses
        LEFT JOIN sys.dm_xe_database_sessions AS dxs
          ON dxs.name = ses.name
        WHERE ses.name LIKE N'keeper[_]HumanEvents[_]%'
        AND   dxs.create_time IS NULL;
    END;

    IF LEN(@the_sleeper_must_awaken) > 0
    BEGIN
        IF @debug = 1
        BEGIN
           RAISERROR(N'%s', 0, 1, @the_sleeper_must_awaken) WITH NOWAIT;
           RAISERROR(N'Starting keeper_HumanEvents... inactive sessions', 0, 1) WITH NOWAIT;
        END;

        EXECUTE sys.sp_executesql
            @the_sleeper_must_awaken,
          N'@start_warned nvarchar(max) OUTPUT',
            @start_warned OUTPUT;
    END;

    /*
    Look for keeper sessions on every pass, not only while the worker table
    is empty: a keeper session created after the collector started would
    otherwise never be logged. Sessions already in the worker table are
    skipped, so only new ones are added.
    */
    /*Insert any sessions we find*/
    IF @azure = 0
    BEGIN
        /*
        A session that was made again (after @cleanup = 1, or with other
        settings) is new: forget it, so it is added again below and its table
        and views are checked.
        */
        DELETE
            hew
        FROM #human_events_worker AS hew
        JOIN sys.dm_xe_sessions AS r
          ON r.name = REPLACE(hew.output_table, N'_parameterization', N'') COLLATE DATABASE_DEFAULT
        /* the DMV moves create_time by milliseconds between reads */
        WHERE r.create_time > DATEADD(MILLISECOND, 500, hew.session_started)
        OR    r.create_time < DATEADD(MILLISECOND, -500, hew.session_started);

        INSERT
            #human_events_worker
        WITH
            (TABLOCK)
        (
            event_type,
            event_type_short,
            is_table_created,
            is_view_created,
            last_checked,
            last_updated,
            output_database,
            output_schema,
            output_table,
            session_started
        )
        SELECT
            s.name,
            N'',
            0,
            0,
            '19000101',
            '19000101',
            @output_database_name,
            @output_schema_name,
            s.name,
            r.create_time
        FROM sys.server_event_sessions AS s
        JOIN sys.dm_xe_sessions AS r
          ON r.name = s.name
        WHERE s.name LIKE N'keeper[_]HumanEvents[_]%'
        AND   NOT EXISTS
        (
            SELECT
                1/0
            FROM #human_events_worker AS hew
            WHERE hew.output_table = s.name
        );
    END;
    ELSE
    BEGIN
        /*
        A session that was made again (after @cleanup = 1, or with other
        settings) is new: forget it, so it is added again below and its table
        and views are checked.
        */
        DELETE
            hew
        FROM #human_events_worker AS hew
        JOIN sys.dm_xe_database_sessions AS r
          ON r.name = REPLACE(hew.output_table, N'_parameterization', N'') COLLATE DATABASE_DEFAULT
        /* the DMV moves create_time by milliseconds between reads */
        WHERE r.create_time > DATEADD(MILLISECOND, 500, hew.session_started)
        OR    r.create_time < DATEADD(MILLISECOND, -500, hew.session_started);

        INSERT
            #human_events_worker
        WITH
            (TABLOCK)
        (
            event_type,
            event_type_short,
            is_table_created,
            is_view_created,
            last_checked,
            last_updated,
            output_database,
            output_schema,
            output_table,
            session_started
        )
        SELECT
            s.name,
            N'',
            0,
            0,
            '19000101',
            '19000101',
            @output_database_name,
            @output_schema_name,
            s.name,
            r.create_time
        FROM sys.database_event_sessions AS s
        JOIN sys.dm_xe_database_sessions AS r
          ON r.name = s.name
        WHERE s.name LIKE N'keeper[_]HumanEvents[_]%'
        AND   NOT EXISTS
        (
            SELECT
                1/0
            FROM #human_events_worker AS hew
            WHERE hew.output_table = s.name
        );
    END;

    /*If we're getting compiles, and the parameterization event is available*/
    /*Add a row to the table so we account for it*/
    IF @parameterization_events = 1
       AND EXISTS
       (
           SELECT
               1/0
           FROM #human_events_worker AS hew
           WHERE hew.event_type LIKE N'keeper[_]HumanEvents[_]comp%'
           AND   hew.event_type NOT LIKE N'%[_]parameterization'
           AND   NOT EXISTS
           (
               SELECT
                   1/0
               FROM #human_events_worker AS hp
               WHERE hp.output_table = hew.output_table + N'_parameterization'
           )
       )
    BEGIN
        INSERT
            #human_events_worker
        WITH
            (TABLOCK)
        (
            event_type,
            event_type_short,
            is_table_created,
            is_view_created,
            last_checked,
            last_updated,
            last_event_time,
            output_database,
            output_schema,
            output_table,
            session_started
        )
        SELECT
            hew.event_type +
            N'_parameterization',
            N'',
            1,
            0,
            hew.last_checked,
            hew.last_updated,
            hew.last_event_time,
            hew.output_database,
            hew.output_schema,
            hew.output_table + N'_parameterization',
            hew.session_started
        FROM #human_events_worker AS hew
        WHERE hew.event_type LIKE N'keeper[_]HumanEvents[_]comp%'
        AND   hew.event_type NOT LIKE N'%[_]parameterization'
        AND   NOT EXISTS
        (
            SELECT
                1/0
            FROM #human_events_worker AS hp
            WHERE hp.output_table = hew.output_table + N'_parameterization'
        );
    END;

    /*Update this column for when we see if we need to create views.*/
    UPDATE
        hew
    SET
        hew.event_type_short =
            CASE
                /*
                Every pattern here is anchored to the event-type
                segment of the session name —
                keeper_HumanEvents_<event_type>[_<custom_name>] —
                never floated over the whole string. A floating
                match lets @custom_name contaminate the routing: a
                waits session named with @custom_name = 'deadlock'
                contains 'lock', and a floating %lock% classified
                it as Blocking while the table-creation logic
                (correctly) built it a waits table, so the Blocking
                view was pointed at a waits table and the CREATE
                VIEW error killed the entire harvest.

                Anchored, the aliases still all land: block, blocks,
                blocking, lock, locks, and locking are covered by
                the two blocking prefixes, and the compiles branch
                needs no recompile exclusion because 'recomp...'
                cannot start with 'comp'.
                */
                WHEN hew.event_type LIKE N'keeper[_]HumanEvents[_]block%'
                OR   hew.event_type LIKE N'keeper[_]HumanEvents[_]lock%'
                THEN N'[_]Blocking'
                WHEN hew.event_type LIKE N'keeper[_]HumanEvents[_]comp%'
                THEN N'[_]Compiles'
                WHEN hew.event_type LIKE N'keeper[_]HumanEvents[_]quer%'
                THEN N'[_]Queries'
                WHEN hew.event_type LIKE N'keeper[_]HumanEvents[_]recomp%'
                THEN N'[_]Recompiles'
                WHEN hew.event_type LIKE N'keeper[_]HumanEvents[_]wait%'
                THEN N'[_]Waits'
                ELSE N'?'
            END
    FROM #human_events_worker AS hew
    WHERE hew.event_type_short = N'';

    IF @debug = 1 BEGIN SELECT N'#human_events_worker' AS table_name, hew.* FROM #human_events_worker AS hew; END;

    /*
    A log table dropped by hand while its session is still there is made again
    below, as a new run would do. A compiles session has two tables, and its
    _parameterization row is not a session of its own. The tables are looked at
    before the session: @cleanup = 1 drops the session first.
    */
    SET @min_id = 0;

    WHILE 1 = 1
    BEGIN
        SELECT
            @object_name_check = NULL,
            @param_table_check = NULL,
            @event_type_check = NULL,
            @session_defined = 0;

        SELECT TOP (1)
            @min_id = hew.id,
            @event_type_check = hew.event_type,
            @object_name_check = ca.table_name,
            @param_table_check = ca.param_table_name
        FROM #human_events_worker AS hew
        CROSS APPLY
        (
            SELECT
                table_name =
                    QUOTENAME(hew.output_database) +
                    N'.' +
                    QUOTENAME(hew.output_schema) +
                    N'.' +
                    QUOTENAME(hew.output_table),
                param_table_name =
                    CASE
                        WHEN @parameterization_events = 1
                        AND  hew.event_type_short = N'[_]Compiles'
                        THEN QUOTENAME(hew.output_database) +
                             N'.' +
                             QUOTENAME(hew.output_schema) +
                             N'.' +
                             QUOTENAME(hew.output_table + N'_parameterization')
                    END
        ) AS ca
        WHERE hew.id > @min_id
        AND   hew.is_table_created = 1
        AND   hew.event_type_short <> N'?'
        AND   NOT
        (
              hew.event_type_short = N'[_]Compiles'
          AND hew.output_table LIKE N'%[_]parameterization'
        )
        AND
        (
             OBJECT_ID(ca.table_name, N'U') IS NULL
          OR
          (
                ca.param_table_name IS NOT NULL
            AND OBJECT_ID(ca.param_table_name, N'U') IS NULL
          )
        )
        ORDER BY
            hew.id;

        IF @event_type_check IS NULL BREAK;

        IF @azure = 0
        BEGIN
            SELECT
                @session_defined = 1
            FROM sys.server_event_sessions AS ses
            WHERE ses.name = @event_type_check;
        END;
        ELSE
        BEGIN
            SELECT
                @session_defined = 1
            FROM sys.database_event_sessions AS ses
            WHERE ses.name = @event_type_check;
        END;

        IF @session_defined = 0 CONTINUE;

        /* name the table that is missing, or the object that took its name */
        IF OBJECT_ID(@object_name_check, N'U') IS NOT NULL
        OR
        (
              OBJECT_ID(@object_name_check) IS NULL
          AND OBJECT_ID(@param_table_check) IS NOT NULL
          AND OBJECT_ID(@param_table_check, N'U') IS NULL
        )
        BEGIN
            SET @object_name_check = @param_table_check;
        END;

        /* something else took the name: never make a table over it */
        IF OBJECT_ID(@object_name_check) IS NOT NULL
        BEGIN
            IF CHARINDEX(@object_name_check, @table_warned) = 0
            BEGIN
                SET @table_warned += @object_name_check;
                RAISERROR(N'Warning: %s is not a table any more, so nothing is logged for session %s. Drop or rename that object, and the log table is made again.', 10, 1, @object_name_check, @event_type_check) WITH NOWAIT;
            END;

            CONTINUE;
        END;

        RAISERROR(N'The log table %s is gone, but session %s is still there, so the table is made again. The rows that it held are lost, except for events that the session still has. To stop logging a session, drop the session too.', 10, 1, @object_name_check, @event_type_check) WITH NOWAIT;

        UPDATE
            hew
        SET
            hew.is_table_created = 0,
            hew.is_view_created = 0
        FROM #human_events_worker AS hew
        WHERE hew.id = @min_id;
    END;

    /*This section is where tables that need tables get created*/
    IF EXISTS
    (
        SELECT
            1/0
        FROM #human_events_worker AS hew
        WHERE hew.is_table_created = 0
    )
    BEGIN
        IF @debug = 1 BEGIN RAISERROR(N'Sessions without tables found, starting loop.', 0, 1) WITH NOWAIT; END;

        SELECT
            @min_id =
                MIN(hew.id),
            @max_id =
                MAX(hew.id)
        FROM #human_events_worker AS hew
        WHERE hew.is_table_created = 0;

        IF @debug = 1 BEGIN RAISERROR(N'While, while, while...', 0, 1) WITH NOWAIT; END;
        WHILE @min_id <= @max_id
        BEGIN
            /*
            The logging loop builds its inserts in @table_sql. Without this,
            a session whose table already exists ran the last insert again,
            without its parameters.
            */
            SET @table_sql = N'';

            SELECT
                @event_type_check  =
                    hew.event_type,
                @object_name_check =
                    QUOTENAME(hew.output_database) +
                    N'.' +
                    QUOTENAME(hew.output_schema) +
                    N'.' +
                    QUOTENAME(hew.output_table),
                /*
                REPLACE on the RAW table name before quoting, so the
                companion _parameterization worker row and the base
                compiles row both resolve to the same, valid
                [db].[schema].[base_parameterization] name.
                */
                @param_table_check =
                    QUOTENAME(hew.output_database) +
                    N'.' +
                    QUOTENAME(hew.output_schema) +
                    N'.' +
                    QUOTENAME(REPLACE(hew.output_table, N'_parameterization', N'') + N'_parameterization'),
                @is_log_session =
                    CASE
                        WHEN hew.event_type_short = N'?'
                        THEN 0
                        ELSE 1
                    END
            FROM #human_events_worker AS hew
            WHERE hew.id = @min_id
            AND   hew.is_table_created = 0;

            /*
            An existing object with this name has to be a table. OBJECT_ID
            without a type also finds a view or a synonym, and the inserts
            and the retention delete would then run through it against
            whatever it points at. Stop with a clear message instead.
            */
            IF  OBJECT_ID(@object_name_check) IS NOT NULL
            AND OBJECT_ID(@object_name_check, N'U') IS NULL
            BEGIN
                RAISERROR(N'%s exists but is not a table. sp_HumanEvents will not log through a view or synonym. Drop or rename it so the procedure can create its own table.', 11, 1, @object_name_check) WITH NOWAIT;
                RETURN;
            END;

            /*
            A table with this name can be somebody else's. It has to have the
            columns that the insert below needs, or the retention delete
            would remove rows that are not ours. event_time_utc is not in the
            list: tables made by an older version get it below.
            */
            IF  OBJECT_ID(@object_name_check, N'U') IS NOT NULL
            AND EXISTS
            (
                SELECT
                    1/0
                FROM
                (
                    VALUES
                        (N'keeper[_]HumanEvents[_]wait%', N'server_name'),
                        (N'keeper[_]HumanEvents[_]wait%', N'event_time'),
                        (N'keeper[_]HumanEvents[_]wait%', N'event_type'),
                        (N'keeper[_]HumanEvents[_]wait%', N'database_name'),
                        (N'keeper[_]HumanEvents[_]wait%', N'wait_type'),
                        (N'keeper[_]HumanEvents[_]wait%', N'duration_ms'),
                        (N'keeper[_]HumanEvents[_]wait%', N'signal_duration_ms'),
                        (N'keeper[_]HumanEvents[_]wait%', N'wait_resource'),
                        (N'keeper[_]HumanEvents[_]wait%', N'query_plan_hash_signed'),
                        (N'keeper[_]HumanEvents[_]wait%', N'query_hash_signed'),
                        (N'keeper[_]HumanEvents[_]wait%', N'plan_handle'),
                        (N'keeper[_]HumanEvents[_]block%', N'server_name'),
                        (N'keeper[_]HumanEvents[_]block%', N'event_time'),
                        (N'keeper[_]HumanEvents[_]block%', N'activity'),
                        (N'keeper[_]HumanEvents[_]block%', N'database_name'),
                        (N'keeper[_]HumanEvents[_]block%', N'database_id'),
                        (N'keeper[_]HumanEvents[_]block%', N'object_id'),
                        (N'keeper[_]HumanEvents[_]block%', N'transaction_id'),
                        (N'keeper[_]HumanEvents[_]block%', N'resource_owner_type'),
                        (N'keeper[_]HumanEvents[_]block%', N'monitor_loop'),
                        (N'keeper[_]HumanEvents[_]block%', N'spid'),
                        (N'keeper[_]HumanEvents[_]block%', N'ecid'),
                        (N'keeper[_]HumanEvents[_]block%', N'query_text'),
                        (N'keeper[_]HumanEvents[_]block%', N'wait_time'),
                        (N'keeper[_]HumanEvents[_]block%', N'transaction_name'),
                        (N'keeper[_]HumanEvents[_]block%', N'last_transaction_started'),
                        (N'keeper[_]HumanEvents[_]block%', N'wait_resource'),
                        (N'keeper[_]HumanEvents[_]block%', N'lock_mode'),
                        (N'keeper[_]HumanEvents[_]block%', N'status'),
                        (N'keeper[_]HumanEvents[_]block%', N'priority'),
                        (N'keeper[_]HumanEvents[_]block%', N'transaction_count'),
                        (N'keeper[_]HumanEvents[_]block%', N'client_app'),
                        (N'keeper[_]HumanEvents[_]block%', N'host_name'),
                        (N'keeper[_]HumanEvents[_]block%', N'login_name'),
                        (N'keeper[_]HumanEvents[_]block%', N'isolation_level'),
                        (N'keeper[_]HumanEvents[_]block%', N'sql_handle'),
                        (N'keeper[_]HumanEvents[_]block%', N'blocked_process_report'),
                        (N'keeper[_]HumanEvents[_]lock%', N'server_name'),
                        (N'keeper[_]HumanEvents[_]lock%', N'event_time'),
                        (N'keeper[_]HumanEvents[_]lock%', N'activity'),
                        (N'keeper[_]HumanEvents[_]lock%', N'database_name'),
                        (N'keeper[_]HumanEvents[_]lock%', N'database_id'),
                        (N'keeper[_]HumanEvents[_]lock%', N'object_id'),
                        (N'keeper[_]HumanEvents[_]lock%', N'transaction_id'),
                        (N'keeper[_]HumanEvents[_]lock%', N'resource_owner_type'),
                        (N'keeper[_]HumanEvents[_]lock%', N'monitor_loop'),
                        (N'keeper[_]HumanEvents[_]lock%', N'spid'),
                        (N'keeper[_]HumanEvents[_]lock%', N'ecid'),
                        (N'keeper[_]HumanEvents[_]lock%', N'query_text'),
                        (N'keeper[_]HumanEvents[_]lock%', N'wait_time'),
                        (N'keeper[_]HumanEvents[_]lock%', N'transaction_name'),
                        (N'keeper[_]HumanEvents[_]lock%', N'last_transaction_started'),
                        (N'keeper[_]HumanEvents[_]lock%', N'wait_resource'),
                        (N'keeper[_]HumanEvents[_]lock%', N'lock_mode'),
                        (N'keeper[_]HumanEvents[_]lock%', N'status'),
                        (N'keeper[_]HumanEvents[_]lock%', N'priority'),
                        (N'keeper[_]HumanEvents[_]lock%', N'transaction_count'),
                        (N'keeper[_]HumanEvents[_]lock%', N'client_app'),
                        (N'keeper[_]HumanEvents[_]lock%', N'host_name'),
                        (N'keeper[_]HumanEvents[_]lock%', N'login_name'),
                        (N'keeper[_]HumanEvents[_]lock%', N'isolation_level'),
                        (N'keeper[_]HumanEvents[_]lock%', N'sql_handle'),
                        (N'keeper[_]HumanEvents[_]lock%', N'blocked_process_report'),
                        (N'keeper[_]HumanEvents[_]quer%', N'server_name'),
                        (N'keeper[_]HumanEvents[_]quer%', N'event_time'),
                        (N'keeper[_]HumanEvents[_]quer%', N'event_type'),
                        (N'keeper[_]HumanEvents[_]quer%', N'database_name'),
                        (N'keeper[_]HumanEvents[_]quer%', N'object_name'),
                        (N'keeper[_]HumanEvents[_]quer%', N'sql_text'),
                        (N'keeper[_]HumanEvents[_]quer%', N'statement'),
                        (N'keeper[_]HumanEvents[_]quer%', N'showplan_xml'),
                        (N'keeper[_]HumanEvents[_]quer%', N'cpu_ms'),
                        (N'keeper[_]HumanEvents[_]quer%', N'logical_reads'),
                        (N'keeper[_]HumanEvents[_]quer%', N'physical_reads'),
                        (N'keeper[_]HumanEvents[_]quer%', N'duration_ms'),
                        (N'keeper[_]HumanEvents[_]quer%', N'writes_mb'),
                        (N'keeper[_]HumanEvents[_]quer%', N'spills_mb'),
                        (N'keeper[_]HumanEvents[_]quer%', N'row_count'),
                        (N'keeper[_]HumanEvents[_]quer%', N'estimated_rows'),
                        (N'keeper[_]HumanEvents[_]quer%', N'dop'),
                        (N'keeper[_]HumanEvents[_]quer%', N'serial_ideal_memory_mb'),
                        (N'keeper[_]HumanEvents[_]quer%', N'requested_memory_mb'),
                        (N'keeper[_]HumanEvents[_]quer%', N'used_memory_mb'),
                        (N'keeper[_]HumanEvents[_]quer%', N'ideal_memory_mb'),
                        (N'keeper[_]HumanEvents[_]quer%', N'granted_memory_mb'),
                        (N'keeper[_]HumanEvents[_]quer%', N'query_plan_hash_signed'),
                        (N'keeper[_]HumanEvents[_]quer%', N'query_hash_signed'),
                        (N'keeper[_]HumanEvents[_]quer%', N'plan_handle'),
                        (N'keeper[_]HumanEvents[_]recomp%', N'server_name'),
                        (N'keeper[_]HumanEvents[_]recomp%', N'event_time'),
                        (N'keeper[_]HumanEvents[_]recomp%', N'event_type'),
                        (N'keeper[_]HumanEvents[_]recomp%', N'database_name'),
                        (N'keeper[_]HumanEvents[_]recomp%', N'object_name'),
                        (N'keeper[_]HumanEvents[_]recomp%', N'recompile_cause'),
                        (N'keeper[_]HumanEvents[_]recomp%', N'statement_text'),
                        (N'keeper[_]HumanEvents[_]comp%', N'server_name'),
                        (N'keeper[_]HumanEvents[_]comp%', N'event_time'),
                        (N'keeper[_]HumanEvents[_]comp%', N'event_type'),
                        (N'keeper[_]HumanEvents[_]comp%', N'database_name'),
                        (N'keeper[_]HumanEvents[_]comp%', N'object_name'),
                        (N'keeper[_]HumanEvents[_]comp%', N'statement_text')
                ) AS v (session_pattern, column_name)
                WHERE @event_type_check LIKE v.session_pattern
                AND   COL_LENGTH(@object_name_check, v.column_name) IS NULL
            )
            BEGIN
                RAISERROR(N'%s does not have the columns of a sp_HumanEvents log table, so it was not changed. Rename that table, or use another @output_schema_name.', 11, 1, @object_name_check) WITH NOWAIT;
                RETURN;
            END;

            IF OBJECT_ID(@object_name_check, N'U') IS NULL
            BEGIN
                IF @debug = 1 BEGIN RAISERROR(N'Generating create table statement for %s', 0, 1, @event_type_check) WITH NOWAIT; END;
                SELECT
                    @table_sql =
                        CASE
                            WHEN @event_type_check LIKE N'keeper[_]HumanEvents[_]wait%'
                            THEN N'CREATE TABLE ' + @object_name_check + @nc10 +
                                 N'( id bigint PRIMARY KEY IDENTITY, server_name sysname NULL, event_time datetime2 NULL, event_type sysname NULL,  ' + @nc10 +
                                 N'  database_name sysname NULL, wait_type nvarchar(60) NULL, duration_ms bigint NULL, signal_duration_ms bigint NULL, ' + @nc10 +
                                 N'  wait_resource sysname NULL, query_plan_hash_signed binary(8) NULL, query_hash_signed binary(8) NULL, plan_handle varbinary(64) NULL, event_time_utc datetime2(7) NULL );'
                            WHEN @event_type_check LIKE N'keeper[_]HumanEvents[_]block%'
                            OR   @event_type_check LIKE N'keeper[_]HumanEvents[_]lock%'
                            THEN N'CREATE TABLE ' + @object_name_check + @nc10 +
                                 N'( id bigint PRIMARY KEY IDENTITY, server_name sysname NULL, event_time datetime2 NULL, ' + @nc10 +
                                 N'  activity nvarchar(20) NULL, database_name sysname NULL, database_id integer NULL, object_id bigint NULL, contentious_object AS OBJECT_NAME(object_id, database_id), ' + @nc10 +
                                 N'  transaction_id bigint NULL, resource_owner_type sysname NULL, monitor_loop integer NULL, spid integer NULL, ecid integer NULL, query_text nvarchar(max) NULL, ' +
                                 N'  wait_time bigint NULL, transaction_name sysname NULL, last_transaction_started nvarchar(30) NULL, wait_resource nvarchar(100) NULL, ' + @nc10 +
                                 N'  lock_mode nvarchar(10) NULL, status nvarchar(10) NULL, priority integer NULL, transaction_count integer NULL, ' + @nc10 +
                                 N'  client_app sysname NULL, host_name sysname NULL, login_name sysname NULL, isolation_level nvarchar(30) NULL, sql_handle varbinary(64) NULL, blocked_process_report XML NULL, event_time_utc datetime2(7) NULL );'
                            WHEN @event_type_check LIKE N'keeper[_]HumanEvents[_]quer%'
                            THEN N'CREATE TABLE ' + @object_name_check + @nc10 +
                                 N'( id bigint PRIMARY KEY IDENTITY, server_name sysname NULL, event_time datetime2 NULL, event_type sysname NULL, ' + @nc10 +
                                 N'  database_name sysname NULL, object_name nvarchar(512) NULL, sql_text nvarchar(max) NULL, statement nvarchar(max) NULL, ' + @nc10 +
                                 N'  showplan_xml XML NULL, cpu_ms decimal(18,2) NULL, logical_reads decimal(18,2) NULL, ' + @nc10 +
                                 N'  physical_reads decimal(18,2) NULL, duration_ms decimal(18,2) NULL, writes_mb decimal(18,2) NULL,' + @nc10 +
                                 N'  spills_mb decimal(18,2) NULL, row_count decimal(18,2) NULL, estimated_rows decimal(18,2) NULL, dop integer NULL,  ' + @nc10 +
                                 N'  serial_ideal_memory_mb decimal(18,2) NULL, requested_memory_mb decimal(18,2) NULL, used_memory_mb decimal(18,2) NULL, ideal_memory_mb decimal(18,2) NULL, ' + @nc10 +
                                 N'  granted_memory_mb decimal(18,2) NULL, query_plan_hash_signed binary(8) NULL, query_hash_signed binary(8) NULL, plan_handle varbinary(64) NULL, event_time_utc datetime2(7) NULL );'
                            WHEN @event_type_check LIKE N'keeper[_]HumanEvents[_]recomp%'
                            THEN N'CREATE TABLE ' + @object_name_check + @nc10 +
                                 N'( id bigint PRIMARY KEY IDENTITY, server_name sysname NULL, event_time datetime2 NULL, event_type sysname NULL,  ' + @nc10 +
                                 N'  database_name sysname NULL, object_name nvarchar(512) NULL, recompile_cause sysname NULL, statement_text nvarchar(max) NULL, statement_text_checksum AS CHECKSUM(database_name + statement_text) PERSISTED '
                                 + CASE WHEN @compile_events = 1 THEN N', compile_cpu_ms bigint NULL, compile_duration_ms bigint NULL' ELSE N'' END + N', event_time_utc datetime2(7) NULL );'
                            WHEN @event_type_check LIKE N'keeper[_]HumanEvents[_]comp%'
                            THEN N'CREATE TABLE ' + @object_name_check + @nc10 +
                                 N'( id bigint PRIMARY KEY IDENTITY, server_name sysname NULL, event_time datetime2 NULL, event_type sysname NULL,  ' + @nc10 +
                                 N'  database_name sysname NULL, object_name nvarchar(512) NULL, statement_text nvarchar(max) NULL, statement_text_checksum AS CHECKSUM(database_name + statement_text) PERSISTED '
                                 + CASE WHEN @compile_events = 1 THEN N', compile_cpu_ms bigint NULL, compile_duration_ms bigint NULL' ELSE N'' END + N', event_time_utc datetime2(7) NULL );'
                            ELSE N''
                      END;
            END;

            /*
            Guarded because @table_sql is only assigned inside the
            IF OBJECT_ID(...) IS NULL block above. When a later worker
            row's table already exists, the variable still holds the
            PREVIOUS iteration's CREATE TABLE, and re-executing it threw
            "There is already an object named..." and killed the loop.
            */
            IF @table_sql <> N''
            BEGIN
                IF @debug = 1 BEGIN RAISERROR(@table_sql, 0, 1) WITH NOWAIT; END;
                EXECUTE sys.sp_executesql
                    @table_sql;

                SET @table_sql = N'';
            END;

            /*
            A compiles session has a second table for parameterization events.
            It is checked and created on its own: either of the two can exist
            without the other, after an upgrade from 2016 or a manual drop.
            */
            IF  @parameterization_events = 1
            AND @event_type_check LIKE N'keeper[_]HumanEvents[_]comp%'
            BEGIN
                IF  OBJECT_ID(@param_table_check) IS NOT NULL
                AND OBJECT_ID(@param_table_check, N'U') IS NULL
                BEGIN
                    RAISERROR(N'%s exists but is not a table. sp_HumanEvents will not log through a view or synonym. Drop or rename it so the procedure can create its own table.', 11, 1, @param_table_check) WITH NOWAIT;
                    RETURN;
                END;

                /* The same check as for the first table */
                IF  OBJECT_ID(@param_table_check, N'U') IS NOT NULL
                AND EXISTS
                (
                    SELECT
                        1/0
                    FROM
                    (
                        VALUES
                            (N'server_name'),
                            (N'event_time'),
                            (N'event_type'),
                            (N'database_name'),
                            (N'sql_text'),
                            (N'compile_cpu_time_ms'),
                            (N'compile_duration_ms'),
                            (N'query_param_type'),
                            (N'is_cached'),
                            (N'is_recompiled'),
                            (N'compile_code'),
                            (N'has_literals'),
                            (N'is_parameterizable'),
                            (N'parameterized_values_count'),
                            (N'query_plan_hash'),
                            (N'query_hash'),
                            (N'plan_handle'),
                            (N'statement_sql_hash')
                    ) AS v (column_name)
                    WHERE COL_LENGTH(@param_table_check, v.column_name) IS NULL
                )
                BEGIN
                    RAISERROR(N'%s does not have the columns of a sp_HumanEvents log table, so it was not changed. Rename that table, or use another @output_schema_name.', 11, 1, @param_table_check) WITH NOWAIT;
                    RETURN;
                END;

                IF OBJECT_ID(@param_table_check, N'U') IS NULL
                BEGIN
                    SET @table_sql =
                        N'CREATE TABLE ' + @param_table_check + @nc10 +
                        N'( id bigint PRIMARY KEY IDENTITY, server_name sysname NULL, event_time datetime2 NULL,  event_type sysname NULL,  ' + @nc10 +
                        N'  database_name sysname NULL, sql_text nvarchar(max) NULL, compile_cpu_time_ms decimal(18,3) NULL, compile_duration_ms decimal(18,3) NULL, query_param_type integer NULL,  ' + @nc10 +
                        N'  is_cached bit NULL, is_recompiled bit NULL, compile_code sysname NULL, has_literals bit NULL, is_parameterizable bit NULL, parameterized_values_count bigint NULL, ' + @nc10 +
                        N'  query_plan_hash binary(8) NULL, query_hash binary(8) NULL, plan_handle varbinary(64) NULL, statement_sql_hash varbinary(64) NULL, event_time_utc datetime2(7) NULL );';

                    IF @debug = 1 BEGIN RAISERROR(@table_sql, 0, 1) WITH NOWAIT; END;
                    EXECUTE sys.sp_executesql
                        @table_sql;

                    SET @table_sql = N'';
                END;

                /*
                Tables made by an older version hold the compile times in bigint
                columns, which drop everything under 1 ms. Change them once.
                */
                SET @mark_sql = N'
IF EXISTS
(
    SELECT
        1/0
    FROM ' + QUOTENAME(PARSENAME(@param_table_check, 3)) + N'.sys.columns AS c
    WHERE c.object_id = OBJECT_ID(@table_name)
    AND   c.name = N''compile_cpu_time_ms''
    AND   c.system_type_id = 127 /*bigint*/
)
BEGIN
    ALTER TABLE ' + @param_table_check + N' ALTER COLUMN compile_cpu_time_ms decimal(18,3) NULL;
END;

IF EXISTS
(
    SELECT
        1/0
    FROM ' + QUOTENAME(PARSENAME(@param_table_check, 3)) + N'.sys.columns AS c
    WHERE c.object_id = OBJECT_ID(@table_name)
    AND   c.name = N''compile_duration_ms''
    AND   c.system_type_id = 127 /*bigint*/
)
BEGIN
    ALTER TABLE ' + @param_table_check + N' ALTER COLUMN compile_duration_ms decimal(18,3) NULL;
END;';

                IF @debug = 1 BEGIN RAISERROR(N'%s', 0, 1, @mark_sql) WITH NOWAIT; END;
                EXECUTE sys.sp_executesql
                    @mark_sql,
                  N'@table_name nvarchar(1000)',
                    @param_table_check;
            END;

            /*
            Where logging of this session starts. A restarted collector finds
            the events it already logged still in the target, so it starts
            after the newest one in the table. It never starts before the
            retention cutoff, so deleted rows do not come back. A compiles
            session fills two tables, and each has its own start point.
            */
            SELECT
                @mark = NULL,
                @param_mark = NULL,
                @retention_floor =
                    ISNULL
                    (
                        DATEADD(DAY, (-1 * @delete_retention_days), SYSUTCDATETIME()),
                        '19000101'
                    );

            IF  @is_log_session = 1
            AND COL_LENGTH(@object_name_check, N'event_time') IS NOT NULL
            BEGIN
                /* Tables made by an older version get the column here; their rows keep it NULL */
                IF COL_LENGTH(@object_name_check, N'event_time_utc') IS NULL
                BEGIN
                    SET @mark_sql = N'ALTER TABLE ' + @object_name_check + N' ADD event_time_utc datetime2(7) NULL;';

                    IF @debug = 1 BEGIN RAISERROR(N'%s', 0, 1, @mark_sql) WITH NOWAIT; END;
                    EXECUTE sys.sp_executesql
                        @mark_sql;
                END;

                /* A table made on a build without sql_statement_post_compile gets the columns of that event */
                IF  @compile_events = 1
                AND
                (
                     @event_type_check LIKE N'keeper[_]HumanEvents[_]comp%'
                  OR @event_type_check LIKE N'keeper[_]HumanEvents[_]recomp%'
                )
                AND COL_LENGTH(@object_name_check, N'compile_cpu_ms') IS NULL
                BEGIN
                    SET @mark_sql = N'ALTER TABLE ' + @object_name_check + N' ADD compile_cpu_ms bigint NULL, compile_duration_ms bigint NULL;';

                    IF @debug = 1 BEGIN RAISERROR(N'%s', 0, 1, @mark_sql) WITH NOWAIT; END;
                    EXECUTE sys.sp_executesql
                        @mark_sql;
                END;

                /* Rows with no UTC time have their local time converted with the current offset */
                SET @mark_sql = N'
SELECT
    @mark =
        ISNULL
        (
            MAX(t.event_time_utc),
            DATEADD
            (
                MINUTE,
                DATEDIFF(MINUTE, SYSDATETIME(), GETUTCDATE()),
                MAX(t.event_time)
            )
        )
FROM ' + @object_name_check + N' AS t;';

                EXECUTE sys.sp_executesql
                    @mark_sql,
                  N'@mark datetime2(7) OUTPUT',
                    @mark OUTPUT;

                SET @param_mark = @mark;

                IF  @event_type_check LIKE N'keeper[_]HumanEvents[_]comp%'
                AND OBJECT_ID(@param_table_check, N'U') IS NOT NULL
                BEGIN
                    IF COL_LENGTH(@param_table_check, N'event_time_utc') IS NULL
                    BEGIN
                        SET @mark_sql = N'ALTER TABLE ' + @param_table_check + N' ADD event_time_utc datetime2(7) NULL;';

                        IF @debug = 1 BEGIN RAISERROR(N'%s', 0, 1, @mark_sql) WITH NOWAIT; END;
                        EXECUTE sys.sp_executesql
                            @mark_sql;
                    END;

                    SET @mark_sql = N'
SELECT
    @mark =
        ISNULL
        (
            MAX(t.event_time_utc),
            DATEADD
            (
                MINUTE,
                DATEDIFF(MINUTE, SYSDATETIME(), GETUTCDATE()),
                MAX(t.event_time)
            )
        )
FROM ' + @param_table_check + N' AS t;';

                    EXECUTE sys.sp_executesql
                        @mark_sql,
                      N'@mark datetime2(7) OUTPUT',
                        @param_mark OUTPUT;
                END;
            END;

            UPDATE
                #human_events_worker
            SET
                last_event_time =
                    CASE
                        WHEN @mark > @retention_floor
                        THEN @mark
                        ELSE @retention_floor
                    END,
                last_param_event_time =
                    CASE
                        WHEN @param_mark > @retention_floor
                        THEN @param_mark
                        ELSE @retention_floor
                    END,
                /* NULL for empty tables: nothing has been logged, so nothing is missing yet */
                last_seen_event_time =
                    CASE
                        WHEN @param_mark > @mark
                        THEN @param_mark
                        ELSE @mark
                    END
            WHERE id = @min_id;

            IF @debug = 1 BEGIN RAISERROR(N'Updating #human_events_worker to set is_table_created for %s', 0, 1, @event_type_check) WITH NOWAIT; END;
            UPDATE
                #human_events_worker
            SET
                is_table_created = 1
            WHERE id = @min_id
            AND   is_table_created = 0;

            IF @debug = 1 BEGIN RAISERROR(N'@min_id: %i', 0, 1, @min_id) WITH NOWAIT; END;

            IF @debug = 1 BEGIN RAISERROR(N'Setting next id after %i out of %i total', 0, 1, @min_id, @max_id) WITH NOWAIT; END ;
            SET @min_id =
            (
                SELECT TOP (1)
                    hew.id
                FROM #human_events_worker AS hew
                WHERE hew.id > @min_id
                AND   hew.is_table_created = 0
                ORDER BY
                    hew.id
            );

            IF @debug = 1 BEGIN RAISERROR(N'new @min_id: %i', 0, 1, @min_id) WITH NOWAIT; END;
            IF @min_id IS NULL BREAK;
        END;
    END;

/*This section handles creating or altering views*/
IF EXISTS
(   /* Any views not created */
    SELECT
        1/0
    FROM #human_events_worker AS hew
    WHERE hew.is_table_created = 1
    AND   hew.is_view_created = 0
)
OR
(   /* If the proc has been modified, maybe views have been added or changed?
       "Recently modified" means modify_date is AFTER (later than) an hour
       ago — the original used < which is "more than an hour ago," i.e.,
       true for every install older than one hour, so the guard fired on
       every 5-second loop iteration forever. @view_tracker short-circuits
       the actual view-creation work but the scan of #human_events_worker
       and sys.all_objects still ran every cycle. */
    SELECT
        o.modify_date
    FROM sys.all_objects AS o
    /* this procedure, not one with the same name in another schema */
    WHERE o.object_id = @@PROCID
) > DATEADD(HOUR, -1, SYSDATETIME())
BEGIN
    IF @debug = 1 BEGIN RAISERROR(N'Found views to create, beginning!', 0, 1) WITH NOWAIT; END;

    /*
    A table with no view yet means a session was added after the views
    were first built: clear the tracker so the view loop runs again for it.
    */
    IF EXISTS
    (
        SELECT
            1/0
        FROM #human_events_worker AS hew
        WHERE hew.is_table_created = 1
        AND   hew.is_view_created = 0
    )
    BEGIN
        SET @view_tracker = 0;
    END;

    IF
    (
        SELECT
            COUNT_BIG(*)
        FROM #view_check AS vc
    ) = 0
    BEGIN
        IF @debug = 1 BEGIN RAISERROR(N'#view_check was empty, creating and populating', 0, 1) WITH NOWAIT; END;

        /* These binary values are the view definitions. If I didn't do this, I would have been adding >50k lines of code in here. */
        INSERT #view_check (view_name, view_definition)
        SELECT N'HumanEvents_Blocking', 0x430052004500410054004500200056004900450057002000640062006F002E00480075006D0061006E004500760065006E00740073005F0042006C006F0063006B0069006E0067000D000A00410053000D000A00530045004C00450043005400200054004F00500020002800320031003400370034003800330036003400370029000D000A0020002000200020006B006800650062002E006500760065006E0074005F00740069006D0065002C000D000A0020002000200020006B006800650062002E00640061007400610062006100730065005F006E0061006D0065002C000D000A0020002000200020002F002A000D000A00200020002000200054006800650020007400610062006C00650027007300200063006F006D0070007500740065006400200063006F006C0075006D006E0020006900730020007200690067006800740020006F006E006C007900200066006F00720020004F0042004A004500430054003A002000770061006900740073002E00200042006F0074006800200072006F00770073000D000A0020002000200020006F0066002000610020007200650070006F00720074002000740061006B0065002000740068006500200062006C006F0063006B0065006400200072006F00770027007300200077006100690074005F007200650073006F0075007200630065002E000D000A0020002000200020002A002F000D000A00200020002000200063006F006E00740065006E00740069006F00750073005F006F0062006A0065006300740020003D000D000A002000200020002000200020002000200043004100530045000D000A002000200020002000200020002000200020002000200020005700480045004E0020004D00410058002800430041005300450020005700480045004E0020006B006800650062002E006100630074006900760069007400790020003D002000270062006C006F0063006B0065006400270020005400480045004E002000490053004E0055004C004C0028006B006800650062002E0077006100690074005F007200650073006F0075007200630065002C0020004E00270027002900200045004C005300450020004E0027002700200045004E004400290020004F005600450052000D000A002000200020002000200020002000200020002000200020002000200020002000200028000D000A0020002000200020002000200020002000200020002000200020002000200020002000200020002000200050004100520054004900540049004F004E002000420059000D000A0020002000200020002000200020002000200020002000200020002000200020002000200020002000200020002000200020006B006800650062002E006500760065006E0074005F00740069006D0065002C000D000A0020002000200020002000200020002000200020002000200020002000200020002000200020002000200020002000200020006B006800650062002E006D006F006E00690074006F0072005F006C006F006F0070002C000D000A0020002000200020002000200020002000200020002000200020002000200020002000200020002000200020002000200020006B006800650062002E007400720061006E00730061006300740069006F006E005F00690064002C000D000A0020002000200020002000200020002000200020002000200020002000200020002000200020002000200020002000200020006B006800650062002E00640061007400610062006100730065005F00690064002C000D000A0020002000200020002000200020002000200020002000200020002000200020002000200020002000200020002000200020006B006800650062002E006F0062006A006500630074005F00690064000D000A0020002000200020002000200020002000200020002000200020002000200020002000290020004C0049004B00450020004E0027004F0042004A004500430054003A002000250027000D000A002000200020002000200020002000200020002000200020005400480045004E0020006B006800650062002E0063006F006E00740065006E00740069006F00750073005F006F0062006A006500630074000D000A0020002000200020002000200020002000200020002000200045004C005300450020004E00270055006E007200650073006F006C007600650064003A002000640061007400610062006100730065003A002000270020002B000D000A0020002000200020002000200020002000200020002000200020002000200020002000490053004E0055004C004C0028006B006800650062002E00640061007400610062006100730065005F006E0061006D0065002C0020004E00270075006E006B006E006F0077006E002700290020002B000D000A00200020002000200020002000200020002000200020002000200020002000200020004E00270020006F0062006A006500630074005F00690064003A002000270020002B000D000A0020002000200020002000200020002000200020002000200020002000200020002000490053004E0055004C004C00280043004F004E00560045005200540028006E00760061007200630068006100720028003200300029002C0020006B006800650062002E006F0062006A006500630074005F006900640029002C0020004E00270075006E006B006E006F0077006E00270029000D000A002000200020002000200020002000200045004E0044002C000D000A0020002000200020006B006800650062002E00610063007400690076006900740079002C000D000A0020002000200020006B006800650062002E0073007000690064002C000D000A0020002000200020006B006800650062002E00710075006500720079005F0074006500780074002C000D000A0020002000200020006B006800650062002E0077006100690074005F00740069006D0065002C000D000A0020002000200020006B006800650062002E007300740061007400750073002C000D000A0020002000200020006B006800650062002E00690073006F006C006100740069006F006E005F006C006500760065006C002C000D000A0020002000200020006B006800650062002E006C006100730074005F007400720061006E00730061006300740069006F006E005F0073007400610072007400650064002C000D000A0020002000200020006B006800650062002E007400720061006E00730061006300740069006F006E005F006E0061006D0065002C000D000A0020002000200020006B006800650062002E006C006F0063006B005F006D006F00640065002C000D000A0020002000200020006B006800650062002E007000720069006F0072006900740079002C000D000A0020002000200020006B006800650062002E007400720061006E00730061006300740069006F006E005F0063006F0075006E0074002C000D000A0020002000200020006B006800650062002E0063006C00690065006E0074005F006100700070002C000D000A0020002000200020006B006800650062002E0068006F00730074005F006E0061006D0065002C000D000A0020002000200020006B006800650062002E006C006F00670069006E005F006E0061006D0065002C000D000A0020002000200020006B006800650062002E0062006C006F0063006B00650064005F00700072006F0063006500730073005F007200650070006F00720074000D000A00460052004F004D0020005B007200650070006C006100630065005F006D0065005D0020004100530020006B006800650062000D000A004F0052004400450052002000420059000D000A0020002000200020006B006800650062002E006500760065006E0074005F00740069006D0065002C000D000A00200020002000200043004100530045000D000A00200020002000200020002000200020005700480045004E0020006B006800650062002E006100630074006900760069007400790020003D002000270062006C006F0063006B0069006E00670027000D000A00200020002000200020002000200020005400480045004E00200031000D000A002000200020002000200020002000200045004C005300450020003900390039000D000A00200020002000200045004E0044003B00;
        INSERT #view_check (view_name, view_definition)
        SELECT N'HumanEvents_CompilesByDatabaseAndObject', 0x430052004500410054004500200056004900450057002000640062006F002E00480075006D0061006E004500760065006E00740073005F0043006F006D00700069006C0065007300420079004400610074006100620061007300650041006E0064004F0062006A006500630074000D000A00410053000D000A00530045004C00450043005400200054004F00500020002800320031003400370034003800330036003400380029000D000A0020002000200020006D0069006E005F006500760065006E0074005F00740069006D00650020003D0020004D0049004E0028006500760065006E0074005F00740069006D00650029002C000D000A0020002000200020006D00610078005F006500760065006E0074005F00740069006D00650020003D0020004D004100580028006500760065006E0074005F00740069006D00650029002C000D000A002000200020002000640061007400610062006100730065005F006E0061006D0065002C000D000A0020002000200020006F0062006A006500630074005F006E0061006D00650020003D0020000D000A002000200020002000200020002000200043004100530045000D000A002000200020002000200020002000200020002000200020005700480045004E0020006F0062006A006500630074005F006E0061006D00650020003D0020004E00270027000D000A002000200020002000200020002000200020002000200020005400480045004E0020004E0027004E002F00410027000D000A0020002000200020002000200020002000200020002000200045004C005300450020006F0062006A006500630074005F006E0061006D0065000D000A002000200020002000200020002000200045004E0044002C000D000A00200020002000200074006F00740061006C005F0063006F006D00700069006C006500730020003D00200043004F0055004E0054005F0042004900470028002A0029002C000D000A00200020002000200074006F00740061006C005F0063006F006D00700069006C0065005F0063007000750020003D002000530055004D00280063006F006D00700069006C0065005F006300700075005F006D00730029002C000D000A0020002000200020006100760067005F0063006F006D00700069006C0065005F0063007000750020003D00200043004F004E005600450052005400280064006500630069006D0061006C002800330038002C00320029002C002000410056004700280063006F006D00700069006C0065005F006300700075005F006D00730020002A00200031002E003000290029002C000D000A0020002000200020006D00610078005F0063006F006D00700069006C0065005F0063007000750020003D0020004D0041005800280063006F006D00700069006C0065005F006300700075005F006D00730029002C000D000A00200020002000200074006F00740061006C005F0063006F006D00700069006C0065005F006400750072006100740069006F006E0020003D002000530055004D00280063006F006D00700069006C0065005F006400750072006100740069006F006E005F006D00730029002C000D000A0020002000200020006100760067005F0063006F006D00700069006C0065005F006400750072006100740069006F006E0020003D00200043004F004E005600450052005400280064006500630069006D0061006C002800330038002C00320029002C002000410056004700280063006F006D00700069006C0065005F006400750072006100740069006F006E005F006D00730020002A00200031002E003000290029002C000D000A0020002000200020006D00610078005F0063006F006D00700069006C0065005F006400750072006100740069006F006E0020003D0020004D0041005800280063006F006D00700069006C0065005F006400750072006100740069006F006E005F006D00730029000D000A00460052004F004D0020005B007200650070006C006100630065005F006D0065005D000D000A00470052004F00550050002000420059000D000A002000200020002000640061007400610062006100730065005F006E0061006D0065002C000D000A0020002000200020006F0062006A006500630074005F006E0061006D0065000D000A004F00520044004500520020004200590020000D000A00200020002000200074006F00740061006C005F0063006F006D00700069006C0065007300200044004500530043003B00
        WHERE @compile_events = 1;
        INSERT #view_check (view_name, view_definition)
        SELECT N'HumanEvents_CompilesByDuration', 0x430052004500410054004500200056004900450057002000640062006F002E00480075006D0061006E004500760065006E00740073005F0043006F006D00700069006C0065007300420079004400750072006100740069006F006E000D000A00410053000D000A0057004900540048000D000A0020002000200020006300620071002000410053000D000A0028000D000A002000200020002000530045004C004500430054000D000A00200020002000200020002000200020006900640020003D0020004D004100580028006900640029002C000D000A002000200020002000200020002000200074006F00740061006C005F0063006F006D00700069006C006500730020003D00200043004F0055004E0054005F0042004900470028002A0029002C000D000A002000200020002000200020002000200074006F00740061006C005F0063006F006D00700069006C0065005F0063007000750020003D002000530055004D00280063006F006D00700069006C0065005F006300700075005F006D00730029002C000D000A00200020002000200020002000200020006100760067005F0063006F006D00700069006C0065005F0063007000750020003D00200043004F004E005600450052005400280064006500630069006D0061006C002800330038002C00320029002C002000410056004700280063006F006D00700069006C0065005F006300700075005F006D00730020002A00200031002E003000290029002C000D000A00200020002000200020002000200020006D00610078005F0063006F006D00700069006C0065005F0063007000750020003D0020004D0041005800280063006F006D00700069006C0065005F006300700075005F006D00730029002C000D000A002000200020002000200020002000200074006F00740061006C005F0063006F006D00700069006C0065005F006400750072006100740069006F006E0020003D002000530055004D00280063006F006D00700069006C0065005F006400750072006100740069006F006E005F006D00730029002C000D000A00200020002000200020002000200020006100760067005F0063006F006D00700069006C0065005F006400750072006100740069006F006E0020003D00200043004F004E005600450052005400280064006500630069006D0061006C002800330038002C00320029002C002000410056004700280063006F006D00700069006C0065005F006400750072006100740069006F006E005F006D00730020002A00200031002E003000290029002C000D000A00200020002000200020002000200020006D00610078005F0063006F006D00700069006C0065005F006400750072006100740069006F006E0020003D0020004D0041005800280063006F006D00700069006C0065005F006400750072006100740069006F006E005F006D00730029000D000A002000200020002000460052004F004D0020005B007200650070006C006100630065005F006D0065005D000D000A002000200020002000470052004F00550050002000420059000D000A0020002000200020002000200020002000640061007400610062006100730065005F006E0061006D0065002C000D000A00200020002000200020002000200020006F0062006A006500630074005F006E0061006D006500200043004F004C004C0041005400450020004C006100740069006E0031005F00470065006E006500720061006C005F00420049004E0032002C000D000A0020002000200020002000200020002000730074006100740065006D0065006E0074005F007400650078007400200043004F004C004C0041005400450020004C006100740069006E0031005F00470065006E006500720061006C005F00420049004E0032000D000A00200020002000200048004100560049004E00470020000D000A0020002000200020002000200020002000410056004700280063006F006D00700069006C0065005F006400750072006100740069006F006E005F006D007300290020003E00200031003000300030000D000A0029000D000A00530045004C00450043005400200054004F00500020002800320031003400370034003800330036003400380029000D000A0020002000200020006B002E006F0062006A006500630074005F006E0061006D0065002C000D000A0020002000200020006B002E00730074006100740065006D0065006E0074005F0074006500780074002C000D000A00200020002000200063002E0074006F00740061006C005F0063006F006D00700069006C00650073002C000D000A00200020002000200063002E0074006F00740061006C005F0063006F006D00700069006C0065005F006300700075002C000D000A00200020002000200063002E006100760067005F0063006F006D00700069006C0065005F006300700075002C000D000A00200020002000200063002E006D00610078005F0063006F006D00700069006C0065005F006300700075002C000D000A00200020002000200063002E0074006F00740061006C005F0063006F006D00700069006C0065005F006400750072006100740069006F006E002C000D000A00200020002000200063002E006100760067005F0063006F006D00700069006C0065005F006400750072006100740069006F006E002C000D000A00200020002000200063002E006D00610078005F0063006F006D00700069006C0065005F006400750072006100740069006F006E000D000A00460052004F004D002000630062007100200041005300200063000D000A004A004F0049004E0020005B007200650070006C006100630065005F006D0065005D0020004100530020006B000D000A00200020004F004E0020006B002E006900640020003D00200063002E00690064000D000A004F00520044004500520020004200590020000D000A00200020002000200063002E006100760067005F0063006F006D00700069006C0065005F006400750072006100740069006F006E00200044004500530043003B00
        WHERE @compile_events = 1;
        INSERT #view_check (view_name, view_definition)
        SELECT N'HumanEvents_CompilesByQuery', 0x430052004500410054004500200056004900450057002000640062006F002E00480075006D0061006E004500760065006E00740073005F0043006F006D00700069006C006500730042007900510075006500720079000D000A00410053000D000A0057004900540048000D000A0020002000200020006300620071002000410053000D000A0028000D000A002000200020002000530045004C004500430054000D000A00200020002000200020002000200020006900640020003D0020004D004100580028006900640029002C000D000A002000200020002000200020002000200074006F00740061006C005F0063006F006D00700069006C006500730020003D00200043004F0055004E0054005F0042004900470028002A0029002C000D000A002000200020002000200020002000200074006F00740061006C005F0063006F006D00700069006C0065005F0063007000750020003D002000530055004D00280063006F006D00700069006C0065005F006300700075005F006D00730029002C000D000A00200020002000200020002000200020006100760067005F0063006F006D00700069006C0065005F0063007000750020003D00200043004F004E005600450052005400280064006500630069006D0061006C002800330038002C00320029002C002000410056004700280063006F006D00700069006C0065005F006300700075005F006D00730020002A00200031002E003000290029002C000D000A00200020002000200020002000200020006D00610078005F0063006F006D00700069006C0065005F0063007000750020003D0020004D0041005800280063006F006D00700069006C0065005F006300700075005F006D00730029002C000D000A002000200020002000200020002000200074006F00740061006C005F0063006F006D00700069006C0065005F006400750072006100740069006F006E0020003D002000530055004D00280063006F006D00700069006C0065005F006400750072006100740069006F006E005F006D00730029002C000D000A00200020002000200020002000200020006100760067005F0063006F006D00700069006C0065005F006400750072006100740069006F006E0020003D00200043004F004E005600450052005400280064006500630069006D0061006C002800330038002C00320029002C002000410056004700280063006F006D00700069006C0065005F006400750072006100740069006F006E005F006D00730020002A00200031002E003000290029002C000D000A00200020002000200020002000200020006D00610078005F0063006F006D00700069006C0065005F006400750072006100740069006F006E0020003D0020004D0041005800280063006F006D00700069006C0065005F006400750072006100740069006F006E005F006D00730029000D000A002000200020002000460052004F004D0020005B007200650070006C006100630065005F006D0065005D000D000A002000200020002000470052004F00550050002000420059000D000A0020002000200020002000200020002000640061007400610062006100730065005F006E0061006D0065002C000D000A00200020002000200020002000200020006F0062006A006500630074005F006E0061006D006500200043004F004C004C0041005400450020004C006100740069006E0031005F00470065006E006500720061006C005F00420049004E0032002C000D000A0020002000200020002000200020002000730074006100740065006D0065006E0074005F007400650078007400200043004F004C004C0041005400450020004C006100740069006E0031005F00470065006E006500720061006C005F00420049004E0032000D000A00200020002000200048004100560049004E00470020000D000A002000200020002000200020002000200043004F0055004E0054005F0042004900470028002A00290020003E003D002000310030000D000A0029000D000A00530045004C00450043005400200054004F00500020002800320031003400370034003800330036003400380029000D000A0020002000200020006B002E006F0062006A006500630074005F006E0061006D0065002C000D000A0020002000200020006B002E00730074006100740065006D0065006E0074005F0074006500780074002C000D000A00200020002000200063002E0074006F00740061006C005F0063006F006D00700069006C00650073002C000D000A00200020002000200063002E0074006F00740061006C005F0063006F006D00700069006C0065005F006300700075002C000D000A00200020002000200063002E006100760067005F0063006F006D00700069006C0065005F006300700075002C000D000A00200020002000200063002E006D00610078005F0063006F006D00700069006C0065005F006300700075002C000D000A00200020002000200063002E0074006F00740061006C005F0063006F006D00700069006C0065005F006400750072006100740069006F006E002C000D000A00200020002000200063002E006100760067005F0063006F006D00700069006C0065005F006400750072006100740069006F006E002C000D000A00200020002000200063002E006D00610078005F0063006F006D00700069006C0065005F006400750072006100740069006F006E000D000A00460052004F004D002000630062007100200041005300200063000D000A004A004F0049004E0020005B007200650070006C006100630065005F006D0065005D0020004100530020006B000D000A00200020004F004E0020006B002E006900640020003D00200063002E00690064000D000A004F00520044004500520020004200590020000D000A00200020002000200063002E0074006F00740061006C005F0063006F006D00700069006C0065007300200044004500530043003B00
        WHERE @compile_events = 1;
        INSERT #view_check (view_name, view_definition)
        SELECT N'HumanEvents_Parameterization', 0x430052004500410054004500200056004900450057002000640062006F002E00480075006D0061006E004500760065006E00740073005F0050006100720061006D00650074006500720069007A006100740069006F006E000D000A00410053000D000A0057004900540048000D000A0020002000200020006300700071002000410053000D000A0028000D000A002000200020002000530045004C004500430054000D000A0020002000200020002000200020002000640061007400610062006100730065005F006E0061006D0065002C000D000A0020002000200020002000200020002000710075006500720079005F0068006100730068002C000D000A002000200020002000200020002000200074006F00740061006C005F0063006F006D00700069006C006500730020003D00200043004F0055004E0054005F0042004900470028002A0029002C000D000A002000200020002000200020002000200070006C0061006E005F0063006F0075006E00740020003D00200043004F0055004E0054002800440049005300540049004E00430054002000710075006500720079005F0070006C0061006E005F00680061007300680029002C000D000A002000200020002000200020002000200074006F00740061006C005F0063006F006D00700069006C0065005F0063007000750020003D002000530055004D00280063006F006D00700069006C0065005F006300700075005F00740069006D0065005F006D00730029002C000D000A00200020002000200020002000200020006100760067005F0063006F006D00700069006C0065005F0063007000750020003D002000410056004700280063006F006D00700069006C0065005F006300700075005F00740069006D0065005F006D00730029002C000D000A00200020002000200020002000200020006D00610078005F0063006F006D00700069006C0065005F0063007000750020003D0020004D0041005800280063006F006D00700069006C0065005F006300700075005F00740069006D0065005F006D00730029002C000D000A002000200020002000200020002000200074006F00740061006C005F0063006F006D00700069006C0065005F006400750072006100740069006F006E0020003D002000530055004D00280063006F006D00700069006C0065005F006400750072006100740069006F006E005F006D00730029002C000D000A00200020002000200020002000200020006100760067005F0063006F006D00700069006C0065005F006400750072006100740069006F006E0020003D002000410056004700280063006F006D00700069006C0065005F006400750072006100740069006F006E005F006D00730029002C000D000A00200020002000200020002000200020006D00610078005F0063006F006D00700069006C0065005F006400750072006100740069006F006E0020003D0020004D0041005800280063006F006D00700069006C0065005F006400750072006100740069006F006E005F006D00730029000D000A002000200020002000460052004F004D0020005B007200650070006C006100630065005F006D0065005D000D000A002000200020002000470052004F00550050002000420059000D000A0020002000200020002000200020002000640061007400610062006100730065005F006E0061006D0065002C000D000A0020002000200020002000200020002000710075006500720079005F0068006100730068000D000A0029000D000A00530045004C00450043005400200054004F00500020002800320031003400370034003800330036003400380029000D000A00200020002000200063002E00640061007400610062006100730065005F006E0061006D0065002C000D000A0020002000200020006B002E00730071006C005F0074006500780074002C000D000A0020002000200020006B002E00690073005F0070006100720061006D00650074006500720069007A00610062006C0065002C000D000A00200020002000200063002E0074006F00740061006C005F0063006F006D00700069006C00650073002C000D000A00200020002000200063002E0070006C0061006E005F0063006F0075006E0074002C000D000A00200020002000200063002E0074006F00740061006C005F0063006F006D00700069006C0065005F006300700075002C000D000A00200020002000200063002E006100760067005F0063006F006D00700069006C0065005F006300700075002C000D000A00200020002000200063002E006D00610078005F0063006F006D00700069006C0065005F006300700075002C000D000A00200020002000200063002E0074006F00740061006C005F0063006F006D00700069006C0065005F006400750072006100740069006F006E002C000D000A00200020002000200063002E006100760067005F0063006F006D00700069006C0065005F006400750072006100740069006F006E002C000D000A00200020002000200063002E006D00610078005F0063006F006D00700069006C0065005F006400750072006100740069006F006E002C000D000A0020002000200020006B002E00710075006500720079005F0070006100720061006D005F0074007900700065002C000D000A0020002000200020006B002E00690073005F006300610063006800650064002C000D000A0020002000200020006B002E00690073005F007200650063006F006D00700069006C00650064002C000D000A0020002000200020006B002E0063006F006D00700069006C0065005F0063006F00640065002C000D000A0020002000200020006B002E006800610073005F006C00690074006500720061006C0073002C000D000A0020002000200020006B002E0070006100720061006D00650074006500720069007A00650064005F00760061006C007500650073005F0063006F0075006E0074000D000A00460052004F004D002000630070007100200041005300200063000D000A00430052004F005300530020004100500050004C0059000D000A0028000D000A002000200020002000530045004C00450043005400200054004F00500020002800310029000D000A00200020002000200020002000200020006B002E002A000D000A002000200020002000460052004F004D0020005B007200650070006C006100630065005F006D0065005D0020004100530020006B000D000A0020002000200020005700480045005200450020006B002E00710075006500720079005F00680061007300680020003D00200063002E00710075006500720079005F0068006100730068000D000A00200020002000200041004E0044000D000A00200020002000200028000D000A0020002000200020002000200020002000200020006B002E00640061007400610062006100730065005F006E0061006D00650020003D00200063002E00640061007400610062006100730065005F006E0061006D0065000D000A002000200020002000200020004F0052002000200028006B002E00640061007400610062006100730065005F006E0061006D00650020004900530020004E0055004C004C00200041004E004400200063002E00640061007400610062006100730065005F006E0061006D00650020004900530020004E0055004C004C0029000D000A00200020002000200029000D000A0020002000200020004F00520044004500520020004200590020006B002E0069006400200044004500530043000D000A00290020004100530020006B000D000A004F00520044004500520020004200590020000D000A00200020002000200063002E0074006F00740061006C005F0063006F006D00700069006C0065007300200044004500530043003B00
        WHERE @parameterization_events = 1;
        INSERT #view_check (view_name, view_definition)
        SELECT N'HumanEvents_Queries', 0x430052004500410054004500200056004900450057002000640062006F002E00480075006D0061006E004500760065006E00740073005F0051007500650072006900650073000D000A00410053000D000A0057004900540048000D000A002000200020002000710075006500720079005F006100670067002000410053000D000A0028000D000A002000200020002000530045004C004500430054000D000A002000200020002000200020002000200071002E00710075006500720079005F0070006C0061006E005F0068006100730068005F007300690067006E00650064002C000D000A002000200020002000200020002000200071002E00710075006500720079005F0068006100730068005F007300690067006E00650064002C000D000A002000200020002000200020002000200071002E0070006C0061006E005F00680061006E0064006C0065002C000D000A0020002000200020002000200020002000690073005F0065007800650063007500740069006F006E0020003D00200031002C000D000A002000200020002000200020002000200074006F00740061006C005F006300700075005F006D00730020003D002000490053004E0055004C004C00280071002E006300700075005F006D0073002C00200030002E0029002C000D000A002000200020002000200020002000200074006F00740061006C005F006C006F0067006900630061006C005F007200650061006400730020003D002000490053004E0055004C004C00280071002E006C006F0067006900630061006C005F00720065006100640073002C00200030002E0029002C000D000A002000200020002000200020002000200074006F00740061006C005F0070006800790073006900630061006C005F007200650061006400730020003D002000490053004E0055004C004C00280071002E0070006800790073006900630061006C005F00720065006100640073002C00200030002E0029002C000D000A002000200020002000200020002000200074006F00740061006C005F006400750072006100740069006F006E005F006D00730020003D002000490053004E0055004C004C00280071002E006400750072006100740069006F006E005F006D0073002C00200030002E0029002C000D000A002000200020002000200020002000200074006F00740061006C005F007700720069007400650073005F006D00620020003D002000490053004E0055004C004C00280071002E007700720069007400650073005F006D0062002C00200030002E0029002C000D000A002000200020002000200020002000200074006F00740061006C005F007300700069006C006C0073005F006D00620020003D002000490053004E0055004C004C00280071002E007300700069006C006C0073005F006D0062002C00200030002E0029002C000D000A002000200020002000200020002000200074006F00740061006C005F0075007300650064005F006D0065006D006F00720079005F006D00620020003D0020004E0055004C004C002C000D000A002000200020002000200020002000200074006F00740061006C005F006700720061006E007400650064005F006D0065006D006F00720079005F006D00620020003D0020004E0055004C004C002C000D000A002000200020002000200020002000200074006F00740061006C005F0072006F007700730020003D002000490053004E0055004C004C00280071002E0072006F0077005F0063006F0075006E0074002C00200030002E0029002C000D000A00200020002000200020002000200020006100760067005F006300700075005F006D00730020003D002000490053004E0055004C004C00280071002E006300700075005F006D0073002C00200030002E0029002C000D000A00200020002000200020002000200020006100760067005F006C006F0067006900630061006C005F007200650061006400730020003D002000490053004E0055004C004C00280071002E006C006F0067006900630061006C005F00720065006100640073002C00200030002E0029002C000D000A00200020002000200020002000200020006100760067005F0070006800790073006900630061006C005F007200650061006400730020003D002000490053004E0055004C004C00280071002E0070006800790073006900630061006C005F00720065006100640073002C00200030002E0029002C000D000A00200020002000200020002000200020006100760067005F006400750072006100740069006F006E005F006D00730020003D002000490053004E0055004C004C00280071002E006400750072006100740069006F006E005F006D0073002C00200030002E0029002C000D000A00200020002000200020002000200020006100760067005F007700720069007400650073005F006D00620020003D002000490053004E0055004C004C00280071002E007700720069007400650073005F006D0062002C00200030002E0029002C000D000A00200020002000200020002000200020006100760067005F007300700069006C006C0073005F006D00620020003D002000490053004E0055004C004C00280071002E007300700069006C006C0073005F006D0062002C00200030002E0029002C000D000A00200020002000200020002000200020006100760067005F0075007300650064005F006D0065006D006F00720079005F006D00620020003D0020004E0055004C004C002C000D000A00200020002000200020002000200020006100760067005F006700720061006E007400650064005F006D0065006D006F00720079005F006D00620020003D0020004E0055004C004C002C000D000A00200020002000200020002000200020006100760067005F0072006F007700730020003D002000490053004E0055004C004C00280071002E0072006F0077005F0063006F0075006E0074002C002000300029000D000A002000200020002000460052004F004D0020005B007200650070006C006100630065005F006D0065005D00200041005300200071000D000A00200020002000200057004800450052004500200071002E006500760065006E0074005F00740079007000650020003C003E0020004E002700710075006500720079005F0070006F00730074005F0065007800650063007500740069006F006E005F00730068006F00770070006C0061006E0027000D000A0020002000200020000D000A00200020002000200055004E0049004F004E00200041004C004C000D000A0020002000200020000D000A002000200020002000530045004C004500430054000D000A002000200020002000200020002000200071002E00710075006500720079005F0070006C0061006E005F0068006100730068005F007300690067006E00650064002C000D000A002000200020002000200020002000200071002E00710075006500720079005F0068006100730068005F007300690067006E00650064002C000D000A002000200020002000200020002000200071002E0070006C0061006E005F00680061006E0064006C0065002C000D000A0020002000200020002000200020002000690073005F0065007800650063007500740069006F006E0020003D00200030002C000D000A00200020002000200020002000200020002F002A0074006F00740061006C0073002A002F000D000A002000200020002000200020002000200074006F00740061006C005F006300700075005F006D00730020003D0020004E0055004C004C002C000D000A002000200020002000200020002000200074006F00740061006C005F006C006F0067006900630061006C005F007200650061006400730020003D0020004E0055004C004C002C000D000A002000200020002000200020002000200074006F00740061006C005F0070006800790073006900630061006C005F007200650061006400730020003D0020004E0055004C004C002C000D000A002000200020002000200020002000200074006F00740061006C005F006400750072006100740069006F006E005F006D00730020003D0020004E0055004C004C002C000D000A002000200020002000200020002000200074006F00740061006C005F0077007200690074006500730020003D0020004E0055004C004C002C000D000A002000200020002000200020002000200074006F00740061006C005F007300700069006C006C0073005F006D00620020003D0020004E0055004C004C002C000D000A002000200020002000200020002000200074006F00740061006C005F0075007300650064005F006D0065006D006F00720079005F006D00620020003D002000490053004E0055004C004C00280071002E0075007300650064005F006D0065006D006F00720079005F006D0062002C00200030002E0029002C000D000A002000200020002000200020002000200074006F00740061006C005F006700720061006E007400650064005F006D0065006D006F00720079005F006D00620020003D002000490053004E0055004C004C00280071002E006700720061006E007400650064005F006D0065006D006F00720079005F006D0062002C00200030002E0029002C000D000A002000200020002000200020002000200074006F00740061006C005F0072006F007700730020003D0020004E0055004C004C002C000D000A00200020002000200020002000200020002F002A00610076006500720061006700650073002A002F000D000A00200020002000200020002000200020006100760067005F006300700075005F006D00730020003D0020004E0055004C004C002C000D000A00200020002000200020002000200020006100760067005F006C006F0067006900630061006C005F007200650061006400730020003D0020004E0055004C004C002C000D000A00200020002000200020002000200020006100760067005F0070006800790073006900630061006C005F007200650061006400730020003D0020004E0055004C004C002C000D000A00200020002000200020002000200020006100760067005F006400750072006100740069006F006E005F006D00730020003D0020004E0055004C004C002C000D000A00200020002000200020002000200020006100760067005F007700720069007400650073005F006D00620020003D0020004E0055004C004C002C000D000A00200020002000200020002000200020006100760067005F007300700069006C006C0073005F006D00620020003D0020004E0055004C004C002C000D000A00200020002000200020002000200020006100760067005F0075007300650064005F006D0065006D006F00720079005F006D00620020003D002000490053004E0055004C004C00280071002E0075007300650064005F006D0065006D006F00720079005F006D0062002C00200030002E0029002C000D000A00200020002000200020002000200020006100760067005F006700720061006E007400650064005F006D0065006D006F00720079005F006D00620020003D002000490053004E0055004C004C00280071002E006700720061006E007400650064005F006D0065006D006F00720079005F006D0062002C00200030002E0029002C000D000A00200020002000200020002000200020006100760067005F0072006F007700730020003D0020004E0055004C004C000D000A002000200020002000460052004F004D0020005B007200650070006C006100630065005F006D0065005D00200041005300200071000D000A00200020002000200057004800450052004500200071002E006500760065006E0074005F00740079007000650020003D0020004E002700710075006500720079005F0070006F00730074005F0065007800650063007500740069006F006E005F00730068006F00770070006C0061006E0027000D000A0029002C000D000A00200020002000200074006F00740061006C0073002000410053000D000A0028000D000A002000200020002000530045004C00450043005400200054004F00500020002800320031003400370034003800330036003400380029000D000A002000200020002000200020002000200071002E00710075006500720079005F0070006C0061006E005F0068006100730068005F007300690067006E00650064002C000D000A002000200020002000200020002000200071002E00710075006500720079005F0068006100730068005F007300690067006E00650064002C000D000A002000200020002000200020002000200071002E0070006C0061006E005F00680061006E0064006C0065002C000D000A002000200020002000200020002000200065007800650063007500740069006F006E00730020003D0020000D000A00200020002000200020002000200020002000200020002000530055004D00280043004F004E005600450052005400280062006900670069006E0074002C00200071002E00690073005F0065007800650063007500740069006F006E00290029002C000D000A00200020002000200020002000200020006800610073005F0070006C0061006E0020003D0020004D00410058002800430041005300450020005700480045004E00200071002E00690073005F0065007800650063007500740069006F006E0020003D002000300020005400480045004E0020003100200045004C005300450020003000200045004E00440029002C000D000A00200020002000200020002000200020002F002A0074006F00740061006C0073002A002F000D000A002000200020002000200020002000200074006F00740061006C005F006300700075005F006D00730020003D002000530055004D002800490053004E0055004C004C00280071002E0074006F00740061006C005F006300700075005F006D0073002C00200030002E00290029002C000D000A002000200020002000200020002000200074006F00740061006C005F006C006F0067006900630061006C005F007200650061006400730020003D002000530055004D002800490053004E0055004C004C00280071002E0074006F00740061006C005F006C006F0067006900630061006C005F00720065006100640073002C00200030002E00290029002C000D000A002000200020002000200020002000200074006F00740061006C005F0070006800790073006900630061006C005F007200650061006400730020003D002000530055004D002800490053004E0055004C004C00280071002E0074006F00740061006C005F0070006800790073006900630061006C005F00720065006100640073002C00200030002E00290029002C000D000A002000200020002000200020002000200074006F00740061006C005F006400750072006100740069006F006E005F006D00730020003D002000530055004D002800490053004E0055004C004C00280071002E0074006F00740061006C005F006400750072006100740069006F006E005F006D0073002C00200030002E00290029002C000D000A002000200020002000200020002000200074006F00740061006C005F0077007200690074006500730020003D002000530055004D002800490053004E0055004C004C00280071002E0074006F00740061006C005F007700720069007400650073005F006D0062002C00200030002E00290029002C000D000A002000200020002000200020002000200074006F00740061006C005F007300700069006C006C0073005F006D00620020003D002000530055004D002800490053004E0055004C004C00280071002E0074006F00740061006C005F007300700069006C006C0073005F006D0062002C00200030002E00290029002C000D000A002000200020002000200020002000200074006F00740061006C005F0075007300650064005F006D0065006D006F00720079005F006D00620020003D002000530055004D002800490053004E0055004C004C00280071002E0074006F00740061006C005F0075007300650064005F006D0065006D006F00720079005F006D0062002C00200030002E00290029002C000D000A002000200020002000200020002000200074006F00740061006C005F006700720061006E007400650064005F006D0065006D006F00720079005F006D00620020003D002000530055004D002800490053004E0055004C004C00280071002E0074006F00740061006C005F006700720061006E007400650064005F006D0065006D006F00720079005F006D0062002C00200030002E00290029002C000D000A002000200020002000200020002000200074006F00740061006C005F0072006F007700730020003D002000530055004D002800490053004E0055004C004C00280071002E0074006F00740061006C005F0072006F00770073002C00200030002E00290029002C000D000A00200020002000200020002000200020002F002A00610076006500720061006700650073002A002F000D000A00200020002000200020002000200020006100760067005F006300700075005F006D00730020003D002000410056004700280071002E006100760067005F006300700075005F006D00730029002C000D000A00200020002000200020002000200020006100760067005F006C006F0067006900630061006C005F007200650061006400730020003D002000410056004700280071002E006100760067005F006C006F0067006900630061006C005F007200650061006400730029002C000D000A00200020002000200020002000200020006100760067005F0070006800790073006900630061006C005F007200650061006400730020003D002000410056004700280071002E006100760067005F0070006800790073006900630061006C005F007200650061006400730029002C000D000A00200020002000200020002000200020006100760067005F006400750072006100740069006F006E005F006D00730020003D002000410056004700280071002E006100760067005F006400750072006100740069006F006E005F006D00730029002C000D000A00200020002000200020002000200020006100760067005F0077007200690074006500730020003D002000410056004700280071002E006100760067005F007700720069007400650073005F006D00620029002C000D000A00200020002000200020002000200020006100760067005F007300700069006C006C0073005F006D00620020003D002000410056004700280071002E006100760067005F007300700069006C006C0073005F006D00620029002C000D000A00200020002000200020002000200020006100760067005F0075007300650064005F006D0065006D006F00720079005F006D00620020003D002000410056004700280071002E006100760067005F0075007300650064005F006D0065006D006F00720079005F006D00620029002C000D000A00200020002000200020002000200020006100760067005F006700720061006E007400650064005F006D0065006D006F00720079005F006D00620020003D002000410056004700280071002E006100760067005F006700720061006E007400650064005F006D0065006D006F00720079005F006D00620029002C000D000A00200020002000200020002000200020006100760067005F0072006F007700730020003D002000410056004700280071002E006100760067005F0072006F007700730029000D000A002000200020002000460052004F004D002000710075006500720079005F00610067006700200041005300200071000D000A002000200020002000470052004F00550050002000420059000D000A002000200020002000200020002000200071002E00710075006500720079005F0070006C0061006E005F0068006100730068005F007300690067006E00650064002C000D000A002000200020002000200020002000200071002E00710075006500720079005F0068006100730068005F007300690067006E00650064002C000D000A002000200020002000200020002000200071002E0070006C0061006E005F00680061006E0064006C0065000D000A0029002C000D000A002000200020002000710075006500720079005F0072006500730075006C00740073002000410053000D000A0028000D000A002000200020002000530045004C00450043005400200054004F00500020002800320031003400370034003800330036003400380029000D000A002000200020002000200020002000200071002E006500760065006E0074005F00740069006D0065002C000D000A002000200020002000200020002000200071002E00640061007400610062006100730065005F006E0061006D0065002C000D000A002000200020002000200020002000200071002E006F0062006A006500630074005F006E0061006D0065002C000D000A0020002000200020002000200020002000710032002E00730074006100740065006D0065006E0074005F0074006500780074002C000D000A002000200020002000200020002000200071002E00730071006C005F0074006500780074002C000D000A002000200020002000200020002000200071002E00730068006F00770070006C0061006E005F0078006D006C002C000D000A002000200020002000200020002000200074002E0065007800650063007500740069006F006E0073002C000D000A002000200020002000200020002000200074002E0074006F00740061006C005F006300700075005F006D0073002C000D000A002000200020002000200020002000200074002E006100760067005F006300700075005F006D0073002C000D000A002000200020002000200020002000200074002E0074006F00740061006C005F006C006F0067006900630061006C005F00720065006100640073002C000D000A002000200020002000200020002000200074002E006100760067005F006C006F0067006900630061006C005F00720065006100640073002C000D000A002000200020002000200020002000200074002E0074006F00740061006C005F0070006800790073006900630061006C005F00720065006100640073002C000D000A002000200020002000200020002000200074002E006100760067005F0070006800790073006900630061006C005F00720065006100640073002C000D000A002000200020002000200020002000200074002E0074006F00740061006C005F006400750072006100740069006F006E005F006D0073002C000D000A002000200020002000200020002000200074002E006100760067005F006400750072006100740069006F006E005F006D0073002C000D000A002000200020002000200020002000200074002E0074006F00740061006C005F007700720069007400650073002C000D000A002000200020002000200020002000200074002E006100760067005F007700720069007400650073002C000D000A002000200020002000200020002000200074002E0074006F00740061006C005F007300700069006C006C0073005F006D0062002C000D000A002000200020002000200020002000200074002E006100760067005F007300700069006C006C0073005F006D0062002C000D000A002000200020002000200020002000200074002E0074006F00740061006C005F0075007300650064005F006D0065006D006F00720079005F006D0062002C000D000A002000200020002000200020002000200074002E006100760067005F0075007300650064005F006D0065006D006F00720079005F006D0062002C000D000A002000200020002000200020002000200074002E0074006F00740061006C005F006700720061006E007400650064005F006D0065006D006F00720079005F006D0062002C000D000A002000200020002000200020002000200074002E006100760067005F006700720061006E007400650064005F006D0065006D006F00720079005F006D0062002C000D000A002000200020002000200020002000200074002E0074006F00740061006C005F0072006F00770073002C000D000A002000200020002000200020002000200074002E006100760067005F0072006F00770073002C000D000A002000200020002000200020002000200071002E00730065007200690061006C005F0069006400650061006C005F006D0065006D006F00720079005F006D0062002C000D000A002000200020002000200020002000200071002E007200650071007500650073007400650064005F006D0065006D006F00720079005F006D0062002C000D000A002000200020002000200020002000200071002E0069006400650061006C005F006D0065006D006F00720079005F006D0062002C000D000A002000200020002000200020002000200071002E0065007300740069006D0061007400650064005F0072006F00770073002C000D000A002000200020002000200020002000200071002E0064006F0070002C000D000A002000200020002000200020002000200071002E00710075006500720079005F0070006C0061006E005F0068006100730068005F007300690067006E00650064002C000D000A002000200020002000200020002000200071002E00710075006500720079005F0068006100730068005F007300690067006E00650064002C000D000A002000200020002000200020002000200071002E0070006C0061006E005F00680061006E0064006C0065002C000D000A00200020002000200020002000200020006E0020003D00200052004F0057005F004E0055004D004200450052002800290020004F0056004500520020000D000A0020002000200020002000200020002000200020002000200028000D000A00200020002000200020002000200020002000200020002000200020002000200050004100520054004900540049004F004E002000420059000D000A002000200020002000200020002000200020002000200020002000200020002000200020002000200071002E00710075006500720079005F0070006C0061006E005F0068006100730068005F007300690067006E00650064002C000D000A002000200020002000200020002000200020002000200020002000200020002000200020002000200071002E00710075006500720079005F0068006100730068005F007300690067006E00650064002C000D000A002000200020002000200020002000200020002000200020002000200020002000200020002000200071002E0070006C0061006E005F00680061006E0064006C0065000D000A0020002000200020002000200020002000200020002000200020002000200020004F0052004400450052002000420059000D000A002000200020002000200020002000200020002000200020002000200020002000200020002000200071002E00710075006500720079005F0070006C0061006E005F0068006100730068005F007300690067006E00650064002C000D000A002000200020002000200020002000200020002000200020002000200020002000200020002000200071002E00710075006500720079005F0068006100730068005F007300690067006E00650064002C000D000A002000200020002000200020002000200020002000200020002000200020002000200020002000200071002E0070006C0061006E005F00680061006E0064006C0065000D000A0020002000200020002000200020002000200020002000200029000D000A002000200020002000460052004F004D0020005B007200650070006C006100630065005F006D0065005D00200041005300200071000D000A0020002000200020004A004F0049004E00200074006F00740061006C007300200041005300200074000D000A00200020002000200020002000200020004F004E002000200071002E00710075006500720079005F0068006100730068005F007300690067006E006500640020003D00200074002E00710075006500720079005F0068006100730068005F007300690067006E00650064000D000A002000200020002000200020002000200041004E004400200071002E00710075006500720079005F0070006C0061006E005F0068006100730068005F007300690067006E006500640020003D00200074002E00710075006500720079005F0070006C0061006E005F0068006100730068005F007300690067006E00650064000D000A002000200020002000200020002000200041004E004400200071002E0070006C0061006E005F00680061006E0064006C00650020003D00200074002E0070006C0061006E005F00680061006E0064006C0065000D000A002000200020002000430052004F005300530020004100500050004C0059000D000A00200020002000200028000D000A0020002000200020002000200020002000530045004C00450043005400200054004F00500020002800310029000D000A00200020002000200020002000200020002000200020002000730074006100740065006D0065006E0074005F00740065007800740020003D002000710032002E00730074006100740065006D0065006E0074000D000A0020002000200020002000200020002000460052004F004D0020005B007200650070006C006100630065005F006D0065005D002000410053002000710032000D000A002000200020002000200020002000200057004800450052004500200071002E00710075006500720079005F0068006100730068005F007300690067006E006500640020003D002000710032002E00710075006500720079005F0068006100730068005F007300690067006E00650064000D000A002000200020002000200020002000200041004E00440020002000200071002E00710075006500720079005F0070006C0061006E005F0068006100730068005F007300690067006E006500640020003D002000710032002E00710075006500720079005F0070006C0061006E005F0068006100730068005F007300690067006E00650064000D000A002000200020002000200020002000200041004E00440020002000200071002E0070006C0061006E005F00680061006E0064006C00650020003D002000710032002E0070006C0061006E005F00680061006E0064006C0065000D000A002000200020002000200020002000200041004E004400200020002000710032002E00730074006100740065006D0065006E00740020004900530020004E004F00540020004E0055004C004C000D000A00200020002000200020002000200020004F00520044004500520020004200590020000D000A00200020002000200020002000200020002000200020002000710032002E006500760065006E0074005F00740069006D006500200044004500530043000D000A00200020002000200029002000410053002000710032000D000A00200020002000200057004800450052004500200071002E00730068006F00770070006C0061006E005F0078006D006C002E0065007800690073007400280027002A002700290020003D00200031000D000A0020002000200020004F005200200020002000200074002E006800610073005F0070006C0061006E0020003D00200030000D000A0029000D000A00530045004C00450043005400200054004F00500020002800320031003400370034003800330036003400380029000D000A00200020002000200071002E006500760065006E0074005F00740069006D0065002C000D000A00200020002000200071002E00640061007400610062006100730065005F006E0061006D0065002C000D000A00200020002000200071002E006F0062006A006500630074005F006E0061006D0065002C000D000A002000200020002000730074006100740065006D0065006E0074005F00740065007800740020003D000D000A002000200020002000200020002000200028000D000A00200020002000200020002000200020002000200020002000530045004C004500430054000D000A0020002000200020002000200020002000200020002000200020002000200020005B00700072006F00630065007300730069006E0067002D0069006E0073007400720075006300740069006F006E002800730074006100740065006D0065006E0074005F00740065007800740029005D0020003D000D000A00200020002000200020002000200020002000200020002000200020002000200020002000200020005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028000D000A00200020002000200020002000200020002000200020002000200020002000200020002000200020005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028000D000A00200020002000200020002000200020002000200020002000200020002000200020002000200020005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028000D000A0020002000200020002000200020002000200020002000200020002000200020002000200020002000200020002000200071002E00730074006100740065006D0065006E0074005F007400650078007400200043004F004C004C0041005400450020004C006100740069006E0031005F00470065006E006500720061006C005F00420049004E0032002C000D000A00200020002000200020002000200020002000200020002000200020002000200020002000200020004E00430048004100520028003300310029002C004E0027003F00270029002C004E00430048004100520028003300300029002C004E0027003F00270029002C004E00430048004100520028003200390029002C004E0027003F00270029002C004E00430048004100520028003200380029002C004E0027003F00270029002C004E00430048004100520028003200370029002C004E0027003F00270029002C004E00430048004100520028003200360029002C004E0027003F00270029002C004E00430048004100520028003200350029002C004E0027003F00270029002C004E00430048004100520028003200340029002C004E0027003F00270029002C004E00430048004100520028003200330029002C004E0027003F00270029002C004E00430048004100520028003200320029002C004E0027003F00270029002C000D000A00200020002000200020002000200020002000200020002000200020002000200020002000200020004E00430048004100520028003200310029002C004E0027003F00270029002C004E00430048004100520028003200300029002C004E0027003F00270029002C004E00430048004100520028003100390029002C004E0027003F00270029002C004E00430048004100520028003100380029002C004E0027003F00270029002C004E00430048004100520028003100370029002C004E0027003F00270029002C004E00430048004100520028003100360029002C004E0027003F00270029002C004E00430048004100520028003100350029002C004E0027003F00270029002C004E00430048004100520028003100340029002C004E0027003F00270029002C004E00430048004100520028003100320029002C004E0027003F00270029002C000D000A00200020002000200020002000200020002000200020002000200020002000200020002000200020004E00430048004100520028003100310029002C004E0027003F00270029002C004E0043004800410052002800380029002C004E0027003F00270029002C004E0043004800410052002800370029002C004E0027003F00270029002C004E0043004800410052002800360029002C004E0027003F00270029002C004E0043004800410052002800350029002C004E0027003F00270029002C004E0043004800410052002800340029002C004E0027003F00270029002C004E0043004800410052002800330029002C004E0027003F00270029002C004E0043004800410052002800320029002C004E0027003F00270029002C004E0043004800410052002800310029002C004E0027003F00270029002C004E0043004800410052002800300029002C004E0027003F00270029002C0020004E0027003F003E0027002C0020004E0027003F0020003E00270029000D000A0020002000200020002000200020002000200020002000200046004F005200200058004D004C000D000A002000200020002000200020002000200020002000200020002000200020002000500041005400480028004E002700270029002C000D000A00200020002000200020002000200020002000200020002000200020002000200054005900500045000D000A002000200020002000200020002000200029002C000D000A002000200020002000730071006C005F00740065007800740020003D000D000A002000200020002000200020002000200028000D000A00200020002000200020002000200020002000200020002000530045004C004500430054000D000A0020002000200020002000200020002000200020002000200020002000200020005B00700072006F00630065007300730069006E0067002D0069006E0073007400720075006300740069006F006E002800730071006C005F00740065007800740029005D0020003D000D000A00200020002000200020002000200020002000200020002000200020002000200020002000200020005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028000D000A00200020002000200020002000200020002000200020002000200020002000200020002000200020005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028000D000A00200020002000200020002000200020002000200020002000200020002000200020002000200020005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028000D000A0020002000200020002000200020002000200020002000200020002000200020002000200020002000200020002000200071002E00730071006C005F007400650078007400200043004F004C004C0041005400450020004C006100740069006E0031005F00470065006E006500720061006C005F00420049004E0032002C000D000A00200020002000200020002000200020002000200020002000200020002000200020002000200020004E00430048004100520028003300310029002C004E0027003F00270029002C004E00430048004100520028003300300029002C004E0027003F00270029002C004E00430048004100520028003200390029002C004E0027003F00270029002C004E00430048004100520028003200380029002C004E0027003F00270029002C004E00430048004100520028003200370029002C004E0027003F00270029002C004E00430048004100520028003200360029002C004E0027003F00270029002C004E00430048004100520028003200350029002C004E0027003F00270029002C004E00430048004100520028003200340029002C004E0027003F00270029002C004E00430048004100520028003200330029002C004E0027003F00270029002C004E00430048004100520028003200320029002C004E0027003F00270029002C000D000A00200020002000200020002000200020002000200020002000200020002000200020002000200020004E00430048004100520028003200310029002C004E0027003F00270029002C004E00430048004100520028003200300029002C004E0027003F00270029002C004E00430048004100520028003100390029002C004E0027003F00270029002C004E00430048004100520028003100380029002C004E0027003F00270029002C004E00430048004100520028003100370029002C004E0027003F00270029002C004E00430048004100520028003100360029002C004E0027003F00270029002C004E00430048004100520028003100350029002C004E0027003F00270029002C004E00430048004100520028003100340029002C004E0027003F00270029002C004E00430048004100520028003100320029002C004E0027003F00270029002C000D000A00200020002000200020002000200020002000200020002000200020002000200020002000200020004E00430048004100520028003100310029002C004E0027003F00270029002C004E0043004800410052002800380029002C004E0027003F00270029002C004E0043004800410052002800370029002C004E0027003F00270029002C004E0043004800410052002800360029002C004E0027003F00270029002C004E0043004800410052002800350029002C004E0027003F00270029002C004E0043004800410052002800340029002C004E0027003F00270029002C004E0043004800410052002800330029002C004E0027003F00270029002C004E0043004800410052002800320029002C004E0027003F00270029002C004E0043004800410052002800310029002C004E0027003F00270029002C004E0043004800410052002800300029002C004E0027003F00270029002C0020004E0027003F003E0027002C0020004E0027003F0020003E00270029000D000A0020002000200020002000200020002000200020002000200046004F005200200058004D004C000D000A002000200020002000200020002000200020002000200020002000200020002000500041005400480028004E002700270029002C000D000A00200020002000200020002000200020002000200020002000200020002000200054005900500045000D000A002000200020002000200020002000200029002C000D000A00200020002000200071002E00730068006F00770070006C0061006E005F0078006D006C002C000D000A00200020002000200071002E0065007800650063007500740069006F006E0073002C000D000A00200020002000200071002E0074006F00740061006C005F006300700075005F006D0073002C000D000A00200020002000200071002E006100760067005F006300700075005F006D0073002C000D000A00200020002000200071002E0074006F00740061006C005F006C006F0067006900630061006C005F00720065006100640073002C000D000A00200020002000200071002E006100760067005F006C006F0067006900630061006C005F00720065006100640073002C000D000A00200020002000200071002E0074006F00740061006C005F0070006800790073006900630061006C005F00720065006100640073002C000D000A00200020002000200071002E006100760067005F0070006800790073006900630061006C005F00720065006100640073002C000D000A00200020002000200071002E0074006F00740061006C005F006400750072006100740069006F006E005F006D0073002C000D000A00200020002000200071002E006100760067005F006400750072006100740069006F006E005F006D0073002C000D000A00200020002000200071002E0074006F00740061006C005F007700720069007400650073002C000D000A00200020002000200071002E006100760067005F007700720069007400650073002C000D000A00200020002000200071002E0074006F00740061006C005F007300700069006C006C0073005F006D0062002C000D000A00200020002000200071002E006100760067005F007300700069006C006C0073005F006D0062002C000D000A00200020002000200071002E0074006F00740061006C005F0075007300650064005F006D0065006D006F00720079005F006D0062002C000D000A00200020002000200071002E006100760067005F0075007300650064005F006D0065006D006F00720079005F006D0062002C000D000A00200020002000200071002E0074006F00740061006C005F006700720061006E007400650064005F006D0065006D006F00720079005F006D0062002C000D000A00200020002000200071002E006100760067005F006700720061006E007400650064005F006D0065006D006F00720079005F006D0062002C000D000A00200020002000200071002E0074006F00740061006C005F0072006F00770073002C000D000A00200020002000200071002E006100760067005F0072006F00770073002C000D000A00200020002000200071002E00730065007200690061006C005F0069006400650061006C005F006D0065006D006F00720079005F006D0062002C000D000A00200020002000200071002E007200650071007500650073007400650064005F006D0065006D006F00720079005F006D0062002C000D000A00200020002000200071002E0069006400650061006C005F006D0065006D006F00720079005F006D0062002C000D000A00200020002000200071002E0065007300740069006D0061007400650064005F0072006F00770073002C000D000A00200020002000200071002E0064006F0070002C000D000A00200020002000200071002E00710075006500720079005F0070006C0061006E005F0068006100730068005F007300690067006E00650064002C000D000A00200020002000200071002E00710075006500720079005F0068006100730068005F007300690067006E00650064002C000D000A00200020002000200071002E0070006C0061006E005F00680061006E0064006C0065000D000A00460052004F004D002000710075006500720079005F0072006500730075006C0074007300200041005300200071000D000A0057004800450052004500200071002E006E0020003D00200031003B00;
        INSERT #view_check (view_name, view_definition)
        SELECT N'HumanEvents_Queries_np', 0x430052004500410054004500200056004900450057002000640062006F002E00480075006D0061006E004500760065006E00740073005F0051007500650072006900650073005F006E0070000D000A00410053000D000A0057004900540048000D000A002000200020002000710075006500720079005F006100670067002000410053000D000A0028000D000A002000200020002000530045004C004500430054000D000A002000200020002000200020002000200071002E00710075006500720079005F0070006C0061006E005F0068006100730068005F007300690067006E00650064002C000D000A002000200020002000200020002000200071002E00710075006500720079005F0068006100730068005F007300690067006E00650064002C000D000A0020002000200020002000200020002000690073005F0065007800650063007500740069006F006E0020003D00200031002C000D000A002000200020002000200020002000200074006F00740061006C005F006300700075005F006D00730020003D002000490053004E0055004C004C00280071002E006300700075005F006D0073002C00200030002E0029002C000D000A002000200020002000200020002000200074006F00740061006C005F006C006F0067006900630061006C005F007200650061006400730020003D002000490053004E0055004C004C00280071002E006C006F0067006900630061006C005F00720065006100640073002C00200030002E0029002C000D000A002000200020002000200020002000200074006F00740061006C005F0070006800790073006900630061006C005F007200650061006400730020003D002000490053004E0055004C004C00280071002E0070006800790073006900630061006C005F00720065006100640073002C00200030002E0029002C000D000A002000200020002000200020002000200074006F00740061006C005F006400750072006100740069006F006E005F006D00730020003D002000490053004E0055004C004C00280071002E006400750072006100740069006F006E005F006D0073002C00200030002E0029002C000D000A002000200020002000200020002000200074006F00740061006C005F007700720069007400650073005F006D00620020003D002000490053004E0055004C004C00280071002E007700720069007400650073005F006D0062002C00200030002E0029002C000D000A002000200020002000200020002000200074006F00740061006C005F007300700069006C006C0073005F006D00620020003D002000490053004E0055004C004C00280071002E007300700069006C006C0073005F006D0062002C00200030002E0029002C000D000A002000200020002000200020002000200074006F00740061006C005F0075007300650064005F006D0065006D006F00720079005F006D00620020003D0020004E0055004C004C002C000D000A002000200020002000200020002000200074006F00740061006C005F006700720061006E007400650064005F006D0065006D006F00720079005F006D00620020003D0020004E0055004C004C002C000D000A002000200020002000200020002000200074006F00740061006C005F0072006F007700730020003D002000490053004E0055004C004C00280071002E0072006F0077005F0063006F0075006E0074002C00200030002E0029002C000D000A00200020002000200020002000200020006100760067005F006300700075005F006D00730020003D002000490053004E0055004C004C00280071002E006300700075005F006D0073002C00200030002E0029002C000D000A00200020002000200020002000200020006100760067005F006C006F0067006900630061006C005F007200650061006400730020003D002000490053004E0055004C004C00280071002E006C006F0067006900630061006C005F00720065006100640073002C00200030002E0029002C000D000A00200020002000200020002000200020006100760067005F0070006800790073006900630061006C005F007200650061006400730020003D002000490053004E0055004C004C00280071002E0070006800790073006900630061006C005F00720065006100640073002C00200030002E0029002C000D000A00200020002000200020002000200020006100760067005F006400750072006100740069006F006E005F006D00730020003D002000490053004E0055004C004C00280071002E006400750072006100740069006F006E005F006D0073002C00200030002E0029002C000D000A00200020002000200020002000200020006100760067005F007700720069007400650073005F006D00620020003D002000490053004E0055004C004C00280071002E007700720069007400650073005F006D0062002C00200030002E0029002C000D000A00200020002000200020002000200020006100760067005F007300700069006C006C0073005F006D00620020003D002000490053004E0055004C004C00280071002E007300700069006C006C0073005F006D0062002C00200030002E0029002C000D000A00200020002000200020002000200020006100760067005F0075007300650064005F006D0065006D006F00720079005F006D00620020003D0020004E0055004C004C002C000D000A00200020002000200020002000200020006100760067005F006700720061006E007400650064005F006D0065006D006F00720079005F006D00620020003D0020004E0055004C004C002C000D000A00200020002000200020002000200020006100760067005F0072006F007700730020003D002000490053004E0055004C004C00280071002E0072006F0077005F0063006F0075006E0074002C002000300029000D000A002000200020002000460052004F004D0020005B007200650070006C006100630065005F006D0065005D00200041005300200071000D000A00200020002000200057004800450052004500200071002E006500760065006E0074005F00740079007000650020003C003E0020004E002700710075006500720079005F0070006F00730074005F0065007800650063007500740069006F006E005F00730068006F00770070006C0061006E0027000D000A0029002C000D000A00200020002000200074006F00740061006C0073002000410053000D000A0028000D000A002000200020002000530045004C00450043005400200054004F00500020002800320031003400370034003800330036003400380029000D000A002000200020002000200020002000200071002E00710075006500720079005F0070006C0061006E005F0068006100730068005F007300690067006E00650064002C000D000A002000200020002000200020002000200071002E00710075006500720079005F0068006100730068005F007300690067006E00650064002C000D000A002000200020002000200020002000200065007800650063007500740069006F006E00730020003D0020000D000A00200020002000200020002000200020002000200020002000530055004D00280043004F004E005600450052005400280062006900670069006E0074002C00200071002E00690073005F0065007800650063007500740069006F006E00290029002C000D000A00200020002000200020002000200020002F002A0074006F00740061006C0073002A002F000D000A002000200020002000200020002000200074006F00740061006C005F006300700075005F006D00730020003D002000530055004D002800490053004E0055004C004C00280071002E0074006F00740061006C005F006300700075005F006D0073002C00200030002E00290029002C000D000A002000200020002000200020002000200074006F00740061006C005F006C006F0067006900630061006C005F007200650061006400730020003D002000530055004D002800490053004E0055004C004C00280071002E0074006F00740061006C005F006C006F0067006900630061006C005F00720065006100640073002C00200030002E00290029002C000D000A002000200020002000200020002000200074006F00740061006C005F0070006800790073006900630061006C005F007200650061006400730020003D002000530055004D002800490053004E0055004C004C00280071002E0074006F00740061006C005F0070006800790073006900630061006C005F00720065006100640073002C00200030002E00290029002C000D000A002000200020002000200020002000200074006F00740061006C005F006400750072006100740069006F006E005F006D00730020003D002000530055004D002800490053004E0055004C004C00280071002E0074006F00740061006C005F006400750072006100740069006F006E005F006D0073002C00200030002E00290029002C000D000A002000200020002000200020002000200074006F00740061006C005F0077007200690074006500730020003D002000530055004D002800490053004E0055004C004C00280071002E0074006F00740061006C005F007700720069007400650073005F006D0062002C00200030002E00290029002C000D000A002000200020002000200020002000200074006F00740061006C005F007300700069006C006C0073005F006D00620020003D002000530055004D002800490053004E0055004C004C00280071002E0074006F00740061006C005F007300700069006C006C0073005F006D0062002C00200030002E00290029002C000D000A002000200020002000200020002000200074006F00740061006C005F0075007300650064005F006D0065006D006F00720079005F006D00620020003D002000530055004D002800490053004E0055004C004C00280071002E0074006F00740061006C005F0075007300650064005F006D0065006D006F00720079005F006D0062002C00200030002E00290029002C000D000A002000200020002000200020002000200074006F00740061006C005F006700720061006E007400650064005F006D0065006D006F00720079005F006D00620020003D002000530055004D002800490053004E0055004C004C00280071002E0074006F00740061006C005F006700720061006E007400650064005F006D0065006D006F00720079005F006D0062002C00200030002E00290029002C000D000A002000200020002000200020002000200074006F00740061006C005F0072006F007700730020003D002000530055004D002800490053004E0055004C004C00280071002E0074006F00740061006C005F0072006F00770073002C00200030002E00290029002C000D000A00200020002000200020002000200020002F002A00610076006500720061006700650073002A002F000D000A00200020002000200020002000200020006100760067005F006300700075005F006D00730020003D0020004100560047002800490053004E0055004C004C00280071002E006100760067005F006300700075005F006D0073002C00200030002E00290029002C000D000A00200020002000200020002000200020006100760067005F006C006F0067006900630061006C005F007200650061006400730020003D0020004100560047002800490053004E0055004C004C00280071002E006100760067005F006C006F0067006900630061006C005F00720065006100640073002C00200030002E00290029002C000D000A00200020002000200020002000200020006100760067005F0070006800790073006900630061006C005F007200650061006400730020003D0020004100560047002800490053004E0055004C004C00280071002E006100760067005F0070006800790073006900630061006C005F00720065006100640073002C00200030002E00290029002C000D000A00200020002000200020002000200020006100760067005F006400750072006100740069006F006E005F006D00730020003D0020004100560047002800490053004E0055004C004C00280071002E006100760067005F006400750072006100740069006F006E005F006D0073002C00200030002E00290029002C000D000A00200020002000200020002000200020006100760067005F0077007200690074006500730020003D0020004100560047002800490053004E0055004C004C00280071002E006100760067005F007700720069007400650073005F006D0062002C00200030002E00290029002C000D000A00200020002000200020002000200020006100760067005F007300700069006C006C0073005F006D00620020003D0020004100560047002800490053004E0055004C004C00280071002E006100760067005F007300700069006C006C0073005F006D0062002C00200030002E00290029002C000D000A00200020002000200020002000200020006100760067005F0075007300650064005F006D0065006D006F00720079005F006D00620020003D0020004100560047002800490053004E0055004C004C00280071002E006100760067005F0075007300650064005F006D0065006D006F00720079005F006D0062002C00200030002E00290029002C000D000A00200020002000200020002000200020006100760067005F006700720061006E007400650064005F006D0065006D006F00720079005F006D00620020003D0020004100560047002800490053004E0055004C004C00280071002E006100760067005F006700720061006E007400650064005F006D0065006D006F00720079005F006D0062002C00200030002E00290029002C000D000A00200020002000200020002000200020006100760067005F0072006F007700730020003D0020004100560047002800490053004E0055004C004C00280071002E006100760067005F0072006F00770073002C0020003000290029000D000A002000200020002000460052004F004D002000710075006500720079005F00610067006700200041005300200071000D000A002000200020002000470052004F00550050002000420059000D000A002000200020002000200020002000200071002E00710075006500720079005F0070006C0061006E005F0068006100730068005F007300690067006E00650064002C000D000A002000200020002000200020002000200071002E00710075006500720079005F0068006100730068005F007300690067006E00650064000D000A0029002C000D000A002000200020002000710075006500720079005F0072006500730075006C00740073002000410053000D000A0028000D000A002000200020002000530045004C00450043005400200054004F00500020002800320031003400370034003800330036003400380029000D000A002000200020002000200020002000200071002E006500760065006E0074005F00740069006D0065002C000D000A002000200020002000200020002000200071002E00640061007400610062006100730065005F006E0061006D0065002C000D000A002000200020002000200020002000200071002E006F0062006A006500630074005F006E0061006D0065002C000D000A0020002000200020002000200020002000710032002E00730074006100740065006D0065006E0074005F0074006500780074002C000D000A002000200020002000200020002000200071002E00730071006C005F0074006500780074002C000D000A002000200020002000200020002000200071002E00730068006F00770070006C0061006E005F0078006D006C002C000D000A002000200020002000200020002000200074002E0065007800650063007500740069006F006E0073002C000D000A002000200020002000200020002000200074002E0074006F00740061006C005F006300700075005F006D0073002C000D000A002000200020002000200020002000200074002E006100760067005F006300700075005F006D0073002C000D000A002000200020002000200020002000200074002E0074006F00740061006C005F006C006F0067006900630061006C005F00720065006100640073002C000D000A002000200020002000200020002000200074002E006100760067005F006C006F0067006900630061006C005F00720065006100640073002C000D000A002000200020002000200020002000200074002E0074006F00740061006C005F0070006800790073006900630061006C005F00720065006100640073002C000D000A002000200020002000200020002000200074002E006100760067005F0070006800790073006900630061006C005F00720065006100640073002C000D000A002000200020002000200020002000200074002E0074006F00740061006C005F006400750072006100740069006F006E005F006D0073002C000D000A002000200020002000200020002000200074002E006100760067005F006400750072006100740069006F006E005F006D0073002C000D000A002000200020002000200020002000200074002E0074006F00740061006C005F007700720069007400650073002C000D000A002000200020002000200020002000200074002E006100760067005F007700720069007400650073002C000D000A002000200020002000200020002000200074002E0074006F00740061006C005F007300700069006C006C0073005F006D0062002C000D000A002000200020002000200020002000200074002E006100760067005F007300700069006C006C0073005F006D0062002C000D000A002000200020002000200020002000200074002E0074006F00740061006C005F0075007300650064005F006D0065006D006F00720079005F006D0062002C000D000A002000200020002000200020002000200074002E006100760067005F0075007300650064005F006D0065006D006F00720079005F006D0062002C000D000A002000200020002000200020002000200074002E0074006F00740061006C005F006700720061006E007400650064005F006D0065006D006F00720079005F006D0062002C000D000A002000200020002000200020002000200074002E006100760067005F006700720061006E007400650064005F006D0065006D006F00720079005F006D0062002C000D000A002000200020002000200020002000200074002E0074006F00740061006C005F0072006F00770073002C000D000A002000200020002000200020002000200074002E006100760067005F0072006F00770073002C000D000A002000200020002000200020002000200071002E00730065007200690061006C005F0069006400650061006C005F006D0065006D006F00720079005F006D0062002C000D000A002000200020002000200020002000200071002E007200650071007500650073007400650064005F006D0065006D006F00720079005F006D0062002C000D000A002000200020002000200020002000200071002E0069006400650061006C005F006D0065006D006F00720079005F006D0062002C000D000A002000200020002000200020002000200071002E0065007300740069006D0061007400650064005F0072006F00770073002C000D000A002000200020002000200020002000200071002E0064006F0070002C000D000A002000200020002000200020002000200071002E00710075006500720079005F0070006C0061006E005F0068006100730068005F007300690067006E00650064002C000D000A002000200020002000200020002000200071002E00710075006500720079005F0068006100730068005F007300690067006E00650064002C000D000A002000200020002000200020002000200071002E0070006C0061006E005F00680061006E0064006C0065002C000D000A00200020002000200020002000200020006E0020003D00200052004F0057005F004E0055004D004200450052002800290020004F0056004500520020000D000A0020002000200020002000200020002000200020002000200028000D000A00200020002000200020002000200020002000200020002000200020002000200050004100520054004900540049004F004E002000420059000D000A002000200020002000200020002000200020002000200020002000200020002000200020002000200071002E00710075006500720079005F0070006C0061006E005F0068006100730068005F007300690067006E00650064002C000D000A002000200020002000200020002000200020002000200020002000200020002000200020002000200071002E00710075006500720079005F0068006100730068005F007300690067006E00650064000D000A0020002000200020002000200020002000200020002000200020002000200020004F0052004400450052002000420059000D000A002000200020002000200020002000200020002000200020002000200020002000200020002000200071002E006500760065006E0074005F00740069006D006500200044004500530043000D000A0020002000200020002000200020002000200020002000200029000D000A002000200020002000460052004F004D0020005B007200650070006C006100630065005F006D0065005D00200041005300200071000D000A0020002000200020004A004F0049004E00200074006F00740061006C007300200041005300200074000D000A002000200020002000200020004F004E002000200071002E00710075006500720079005F0068006100730068005F007300690067006E006500640020003D00200074002E00710075006500720079005F0068006100730068005F007300690067006E00650064000D000A0020002000200020002000200041004E004400200071002E00710075006500720079005F0070006C0061006E005F0068006100730068005F007300690067006E006500640020003D00200074002E00710075006500720079005F0070006C0061006E005F0068006100730068005F007300690067006E00650064000D000A0020002000200020004F00550054004500520020004100500050004C0059000D000A00200020002000200028000D000A0020002000200020002000200020002000530045004C00450043005400200054004F00500020002800310029000D000A00200020002000200020002000200020002000200020002000730074006100740065006D0065006E0074005F00740065007800740020003D002000710032002E00730074006100740065006D0065006E0074000D000A0020002000200020002000200020002000460052004F004D0020005B007200650070006C006100630065005F006D0065005D002000410053002000710032000D000A002000200020002000200020002000200057004800450052004500200071002E00710075006500720079005F0068006100730068005F007300690067006E006500640020003D002000710032002E00710075006500720079005F0068006100730068005F007300690067006E00650064000D000A002000200020002000200020002000200041004E00440020002000200071002E00710075006500720079005F0070006C0061006E005F0068006100730068005F007300690067006E006500640020003D002000710032002E00710075006500720079005F0070006C0061006E005F0068006100730068005F007300690067006E00650064000D000A002000200020002000200020002000200041004E004400200020002000710032002E00730074006100740065006D0065006E00740020004900530020004E004F00540020004E0055004C004C000D000A00200020002000200020002000200020004F00520044004500520020004200590020000D000A00200020002000200020002000200020002000200020002000710032002E006500760065006E0074005F00740069006D006500200044004500530043000D000A00200020002000200029002000410053002000710032000D000A0029000D000A00530045004C00450043005400200054004F00500020002800320031003400370034003800330036003400380029000D000A00200020002000200071002E006500760065006E0074005F00740069006D0065002C000D000A00200020002000200071002E00640061007400610062006100730065005F006E0061006D0065002C000D000A002000200020002000730074006100740065006D0065006E0074005F00740065007800740020003D000D000A002000200020002000200020002000200028000D000A00200020002000200020002000200020002000200020002000530045004C004500430054000D000A0020002000200020002000200020002000200020002000200020002000200020005B00700072006F00630065007300730069006E0067002D0069006E0073007400720075006300740069006F006E002800730074006100740065006D0065006E0074005F00740065007800740029005D0020003D000D000A00200020002000200020002000200020002000200020002000200020002000200020002000200020005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028000D000A00200020002000200020002000200020002000200020002000200020002000200020002000200020005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028000D000A00200020002000200020002000200020002000200020002000200020002000200020002000200020005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028000D000A0020002000200020002000200020002000200020002000200020002000200020002000200020002000200020002000200071002E00730074006100740065006D0065006E0074005F007400650078007400200043004F004C004C0041005400450020004C006100740069006E0031005F00470065006E006500720061006C005F00420049004E0032002C000D000A00200020002000200020002000200020002000200020002000200020002000200020002000200020004E00430048004100520028003300310029002C004E0027003F00270029002C004E00430048004100520028003300300029002C004E0027003F00270029002C004E00430048004100520028003200390029002C004E0027003F00270029002C004E00430048004100520028003200380029002C004E0027003F00270029002C004E00430048004100520028003200370029002C004E0027003F00270029002C004E00430048004100520028003200360029002C004E0027003F00270029002C004E00430048004100520028003200350029002C004E0027003F00270029002C004E00430048004100520028003200340029002C004E0027003F00270029002C004E00430048004100520028003200330029002C004E0027003F00270029002C004E00430048004100520028003200320029002C004E0027003F00270029002C000D000A00200020002000200020002000200020002000200020002000200020002000200020002000200020004E00430048004100520028003200310029002C004E0027003F00270029002C004E00430048004100520028003200300029002C004E0027003F00270029002C004E00430048004100520028003100390029002C004E0027003F00270029002C004E00430048004100520028003100380029002C004E0027003F00270029002C004E00430048004100520028003100370029002C004E0027003F00270029002C004E00430048004100520028003100360029002C004E0027003F00270029002C004E00430048004100520028003100350029002C004E0027003F00270029002C004E00430048004100520028003100340029002C004E0027003F00270029002C004E00430048004100520028003100320029002C004E0027003F00270029002C000D000A00200020002000200020002000200020002000200020002000200020002000200020002000200020004E00430048004100520028003100310029002C004E0027003F00270029002C004E0043004800410052002800380029002C004E0027003F00270029002C004E0043004800410052002800370029002C004E0027003F00270029002C004E0043004800410052002800360029002C004E0027003F00270029002C004E0043004800410052002800350029002C004E0027003F00270029002C004E0043004800410052002800340029002C004E0027003F00270029002C004E0043004800410052002800330029002C004E0027003F00270029002C004E0043004800410052002800320029002C004E0027003F00270029002C004E0043004800410052002800310029002C004E0027003F00270029002C004E0043004800410052002800300029002C004E0027003F00270029002C0020004E0027003F003E0027002C0020004E0027003F0020003E00270029000D000A0020002000200020002000200020002000200020002000200046004F005200200058004D004C000D000A002000200020002000200020002000200020002000200020002000200020002000500041005400480028004E002700270029002C000D000A00200020002000200020002000200020002000200020002000200020002000200054005900500045000D000A002000200020002000200020002000200029002C000D000A002000200020002000730071006C005F00740065007800740020003D000D000A002000200020002000200020002000200028000D000A00200020002000200020002000200020002000200020002000530045004C004500430054000D000A0020002000200020002000200020002000200020002000200020002000200020005B00700072006F00630065007300730069006E0067002D0069006E0073007400720075006300740069006F006E002800730071006C005F00740065007800740029005D0020003D000D000A00200020002000200020002000200020002000200020002000200020002000200020002000200020005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028000D000A00200020002000200020002000200020002000200020002000200020002000200020002000200020005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028000D000A00200020002000200020002000200020002000200020002000200020002000200020002000200020005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028005200450050004C0041004300450028000D000A0020002000200020002000200020002000200020002000200020002000200020002000200020002000200020002000200071002E00730071006C005F007400650078007400200043004F004C004C0041005400450020004C006100740069006E0031005F00470065006E006500720061006C005F00420049004E0032002C000D000A00200020002000200020002000200020002000200020002000200020002000200020002000200020004E00430048004100520028003300310029002C004E0027003F00270029002C004E00430048004100520028003300300029002C004E0027003F00270029002C004E00430048004100520028003200390029002C004E0027003F00270029002C004E00430048004100520028003200380029002C004E0027003F00270029002C004E00430048004100520028003200370029002C004E0027003F00270029002C004E00430048004100520028003200360029002C004E0027003F00270029002C004E00430048004100520028003200350029002C004E0027003F00270029002C004E00430048004100520028003200340029002C004E0027003F00270029002C004E00430048004100520028003200330029002C004E0027003F00270029002C004E00430048004100520028003200320029002C004E0027003F00270029002C000D000A00200020002000200020002000200020002000200020002000200020002000200020002000200020004E00430048004100520028003200310029002C004E0027003F00270029002C004E00430048004100520028003200300029002C004E0027003F00270029002C004E00430048004100520028003100390029002C004E0027003F00270029002C004E00430048004100520028003100380029002C004E0027003F00270029002C004E00430048004100520028003100370029002C004E0027003F00270029002C004E00430048004100520028003100360029002C004E0027003F00270029002C004E00430048004100520028003100350029002C004E0027003F00270029002C004E00430048004100520028003100340029002C004E0027003F00270029002C004E00430048004100520028003100320029002C004E0027003F00270029002C000D000A00200020002000200020002000200020002000200020002000200020002000200020002000200020004E00430048004100520028003100310029002C004E0027003F00270029002C004E0043004800410052002800380029002C004E0027003F00270029002C004E0043004800410052002800370029002C004E0027003F00270029002C004E0043004800410052002800360029002C004E0027003F00270029002C004E0043004800410052002800350029002C004E0027003F00270029002C004E0043004800410052002800340029002C004E0027003F00270029002C004E0043004800410052002800330029002C004E0027003F00270029002C004E0043004800410052002800320029002C004E0027003F00270029002C004E0043004800410052002800310029002C004E0027003F00270029002C004E0043004800410052002800300029002C004E0027003F00270029002C0020004E0027003F003E0027002C0020004E0027003F0020003E00270029000D000A0020002000200020002000200020002000200020002000200046004F005200200058004D004C000D000A002000200020002000200020002000200020002000200020002000200020002000500041005400480028004E002700270029002C000D000A00200020002000200020002000200020002000200020002000200020002000200054005900500045000D000A002000200020002000200020002000200029002C000D000A00200020002000200071002E0065007800650063007500740069006F006E0073002C000D000A00200020002000200071002E0074006F00740061006C005F006300700075005F006D0073002C000D000A00200020002000200071002E006100760067005F006300700075005F006D0073002C000D000A00200020002000200071002E0074006F00740061006C005F006C006F0067006900630061006C005F00720065006100640073002C000D000A00200020002000200071002E006100760067005F006C006F0067006900630061006C005F00720065006100640073002C000D000A00200020002000200071002E0074006F00740061006C005F0070006800790073006900630061006C005F00720065006100640073002C000D000A00200020002000200071002E006100760067005F0070006800790073006900630061006C005F00720065006100640073002C000D000A00200020002000200071002E0074006F00740061006C005F006400750072006100740069006F006E005F006D0073002C000D000A00200020002000200071002E006100760067005F006400750072006100740069006F006E005F006D0073002C000D000A00200020002000200071002E0074006F00740061006C005F007700720069007400650073002C000D000A00200020002000200071002E006100760067005F007700720069007400650073002C000D000A00200020002000200071002E0074006F00740061006C005F007300700069006C006C0073005F006D0062002C000D000A00200020002000200071002E006100760067005F007300700069006C006C0073005F006D0062002C000D000A00200020002000200071002E0074006F00740061006C005F0075007300650064005F006D0065006D006F00720079005F006D0062002C000D000A00200020002000200071002E006100760067005F0075007300650064005F006D0065006D006F00720079005F006D0062002C000D000A00200020002000200071002E0074006F00740061006C005F006700720061006E007400650064005F006D0065006D006F00720079005F006D0062002C000D000A00200020002000200071002E006100760067005F006700720061006E007400650064005F006D0065006D006F00720079005F006D0062002C000D000A00200020002000200071002E0074006F00740061006C005F0072006F00770073002C000D000A00200020002000200071002E006100760067005F0072006F00770073002C000D000A00200020002000200071002E00710075006500720079005F0070006C0061006E005F0068006100730068005F007300690067006E00650064002C000D000A00200020002000200071002E00710075006500720079005F0068006100730068005F007300690067006E00650064002C000D000A00200020002000200071002E0070006C0061006E005F00680061006E0064006C0065000D000A00460052004F004D002000710075006500720079005F0072006500730075006C0074007300200041005300200071000D000A0057004800450052004500200071002E006E0020003D00200031003B00;
        INSERT #view_check (view_name, view_definition)
        SELECT N'HumanEvents_RecompilesByDatabaseAndObject', 0x430052004500410054004500200056004900450057002000640062006F002E00480075006D0061006E004500760065006E00740073005F005200650063006F006D00700069006C0065007300420079004400610074006100620061007300650041006E0064004F0062006A006500630074000D000A00410053000D000A00530045004C00450043005400200054004F00500020002800320031003400370034003800330036003400380029000D000A0020002000200020006D0069006E005F006500760065006E0074005F00740069006D00650020003D0020004D0049004E0028006500760065006E0074005F00740069006D00650029002C000D000A0020002000200020006D00610078005F006500760065006E0074005F00740069006D00650020003D0020004D004100580028006500760065006E0074005F00740069006D00650029002C000D000A002000200020002000640061007400610062006100730065005F006E0061006D0065002C000D000A0020002000200020006F0062006A006500630074005F006E0061006D00650020003D0020000D000A002000200020002000200020002000200043004100530045000D000A002000200020002000200020002000200020002000200020005700480045004E0020006F0062006A006500630074005F006E0061006D00650020003D0020004E00270027000D000A002000200020002000200020002000200020002000200020005400480045004E0020004E0027004E002F00410027000D000A0020002000200020002000200020002000200020002000200045004C005300450020006F0062006A006500630074005F006E0061006D0065000D000A002000200020002000200020002000200045004E0044002C000D000A00200020002000200074006F00740061006C005F0063006F006D00700069006C006500730020003D00200043004F0055004E0054005F0042004900470028002A0029002C000D000A00200020002000200074006F00740061006C005F0063006F006D00700069006C0065005F0063007000750020003D002000530055004D00280063006F006D00700069006C0065005F006300700075005F006D00730029002C000D000A0020002000200020006100760067005F0063006F006D00700069006C0065005F0063007000750020003D00200043004F004E005600450052005400280064006500630069006D0061006C002800330038002C00320029002C002000410056004700280063006F006D00700069006C0065005F006300700075005F006D00730020002A00200031002E003000290029002C000D000A0020002000200020006D00610078005F0063006F006D00700069006C0065005F0063007000750020003D0020004D0041005800280063006F006D00700069006C0065005F006300700075005F006D00730029002C000D000A00200020002000200074006F00740061006C005F0063006F006D00700069006C0065005F006400750072006100740069006F006E0020003D002000530055004D00280063006F006D00700069006C0065005F006400750072006100740069006F006E005F006D00730029002C000D000A0020002000200020006100760067005F0063006F006D00700069006C0065005F006400750072006100740069006F006E0020003D00200043004F004E005600450052005400280064006500630069006D0061006C002800330038002C00320029002C002000410056004700280063006F006D00700069006C0065005F006400750072006100740069006F006E005F006D00730020002A00200031002E003000290029002C000D000A0020002000200020006D00610078005F0063006F006D00700069006C0065005F006400750072006100740069006F006E0020003D0020004D0041005800280063006F006D00700069006C0065005F006400750072006100740069006F006E005F006D00730029000D000A00460052004F004D0020005B007200650070006C006100630065005F006D0065005D000D000A00470052004F00550050002000420059000D000A002000200020002000640061007400610062006100730065005F006E0061006D0065002C000D000A0020002000200020006F0062006A006500630074005F006E0061006D0065000D000A004F005200440045005200200042005900200074006F00740061006C005F0063006F006D00700069006C0065007300200044004500530043003B00
        WHERE @compile_events = 1;
        INSERT #view_check (view_name, view_definition)
        SELECT N'HumanEvents_RecompilesByDuration', 0x430052004500410054004500200056004900450057002000640062006F002E00480075006D0061006E004500760065006E00740073005F005200650063006F006D00700069006C0065007300420079004400750072006100740069006F006E000D000A00410053000D000A0057004900540048000D000A0020002000200020006300620071002000410053000D000A0028000D000A002000200020002000530045004C004500430054000D000A00200020002000200020002000200020006900640020003D0020004D004100580028006900640029002C000D000A002000200020002000200020002000200074006F00740061006C005F0063006F006D00700069006C006500730020003D00200043004F0055004E0054005F0042004900470028002A0029002C000D000A002000200020002000200020002000200074006F00740061006C005F0063006F006D00700069006C0065005F0063007000750020003D002000530055004D00280063006F006D00700069006C0065005F006300700075005F006D00730029002C000D000A00200020002000200020002000200020006100760067005F0063006F006D00700069006C0065005F0063007000750020003D00200043004F004E005600450052005400280064006500630069006D0061006C002800330038002C00320029002C002000410056004700280063006F006D00700069006C0065005F006300700075005F006D00730020002A00200031002E003000290029002C000D000A00200020002000200020002000200020006D00610078005F0063006F006D00700069006C0065005F0063007000750020003D0020004D0041005800280063006F006D00700069006C0065005F006300700075005F006D00730029002C000D000A002000200020002000200020002000200074006F00740061006C005F0063006F006D00700069006C0065005F006400750072006100740069006F006E0020003D002000530055004D00280063006F006D00700069006C0065005F006400750072006100740069006F006E005F006D00730029002C000D000A00200020002000200020002000200020006100760067005F0063006F006D00700069006C0065005F006400750072006100740069006F006E0020003D00200043004F004E005600450052005400280064006500630069006D0061006C002800330038002C00320029002C002000410056004700280063006F006D00700069006C0065005F006400750072006100740069006F006E005F006D00730020002A00200031002E003000290029002C000D000A00200020002000200020002000200020006D00610078005F0063006F006D00700069006C0065005F006400750072006100740069006F006E0020003D0020004D0041005800280063006F006D00700069006C0065005F006400750072006100740069006F006E005F006D00730029000D000A002000200020002000460052004F004D0020005B007200650070006C006100630065005F006D0065005D000D000A002000200020002000470052004F00550050002000420059000D000A0020002000200020002000200020002000640061007400610062006100730065005F006E0061006D0065002C000D000A00200020002000200020002000200020006F0062006A006500630074005F006E0061006D006500200043004F004C004C0041005400450020004C006100740069006E0031005F00470065006E006500720061006C005F00420049004E0032002C000D000A0020002000200020002000200020002000730074006100740065006D0065006E0074005F007400650078007400200043004F004C004C0041005400450020004C006100740069006E0031005F00470065006E006500720061006C005F00420049004E0032000D000A00200020002000200048004100560049004E00470020000D000A0020002000200020002000200020002000410056004700280063006F006D00700069006C0065005F006400750072006100740069006F006E005F006D007300290020003E00200031003000300030000D000A0029000D000A00530045004C00450043005400200054004F00500020002800320031003400370034003800330036003400380029000D000A0020002000200020006B002E006F0062006A006500630074005F006E0061006D0065002C000D000A0020002000200020006B002E00730074006100740065006D0065006E0074005F0074006500780074002C000D000A00200020002000200063002E0074006F00740061006C005F0063006F006D00700069006C00650073002C000D000A00200020002000200063002E0074006F00740061006C005F0063006F006D00700069006C0065005F006300700075002C000D000A00200020002000200063002E006100760067005F0063006F006D00700069006C0065005F006300700075002C000D000A00200020002000200063002E006D00610078005F0063006F006D00700069006C0065005F006300700075002C000D000A00200020002000200063002E0074006F00740061006C005F0063006F006D00700069006C0065005F006400750072006100740069006F006E002C000D000A00200020002000200063002E006100760067005F0063006F006D00700069006C0065005F006400750072006100740069006F006E002C000D000A00200020002000200063002E006D00610078005F0063006F006D00700069006C0065005F006400750072006100740069006F006E000D000A00460052004F004D002000630062007100200041005300200063000D000A004A004F0049004E0020005B007200650070006C006100630065005F006D0065005D0020004100530020006B000D000A00200020004F004E0020006B002E006900640020003D00200063002E00690064000D000A004F00520044004500520020004200590020000D000A00200020002000200063002E006100760067005F0063006F006D00700069006C0065005F006400750072006100740069006F006E00200044004500530043003B00
        WHERE @compile_events = 1;
        INSERT #view_check (view_name, view_definition)
        SELECT N'HumanEvents_RecompilesByQuery', 0x430052004500410054004500200056004900450057002000640062006F002E00480075006D0061006E004500760065006E00740073005F005200650063006F006D00700069006C006500730042007900510075006500720079000D000A00410053000D000A0057004900540048000D000A0020002000200020006300620071002000410053000D000A0028000D000A002000200020002000530045004C004500430054000D000A00200020002000200020002000200020006900640020003D0020004D004100580028006900640029002C000D000A002000200020002000200020002000200074006F00740061006C005F007200650063006F006D00700069006C006500730020003D00200043004F0055004E0054005F0042004900470028002A0029002C000D000A002000200020002000200020002000200074006F00740061006C005F0063006F006D00700069006C0065005F0063007000750020003D002000530055004D00280063006F006D00700069006C0065005F006300700075005F006D00730029002C000D000A00200020002000200020002000200020006100760067005F0063006F006D00700069006C0065005F0063007000750020003D00200043004F004E005600450052005400280064006500630069006D0061006C002800330038002C00320029002C002000410056004700280063006F006D00700069006C0065005F006300700075005F006D00730020002A00200031002E003000290029002C000D000A00200020002000200020002000200020006D00610078005F0063006F006D00700069006C0065005F0063007000750020003D0020004D0041005800280063006F006D00700069006C0065005F006300700075005F006D00730029002C000D000A002000200020002000200020002000200074006F00740061006C005F0063006F006D00700069006C0065005F006400750072006100740069006F006E0020003D002000530055004D00280063006F006D00700069006C0065005F006400750072006100740069006F006E005F006D00730029002C000D000A00200020002000200020002000200020006100760067005F0063006F006D00700069006C0065005F006400750072006100740069006F006E0020003D00200043004F004E005600450052005400280064006500630069006D0061006C002800330038002C00320029002C002000410056004700280063006F006D00700069006C0065005F006400750072006100740069006F006E005F006D00730020002A00200031002E003000290029002C000D000A00200020002000200020002000200020006D00610078005F0063006F006D00700069006C0065005F006400750072006100740069006F006E0020003D0020004D0041005800280063006F006D00700069006C0065005F006400750072006100740069006F006E005F006D00730029000D000A002000200020002000460052004F004D0020005B007200650070006C006100630065005F006D0065005D000D000A002000200020002000470052004F00550050002000420059000D000A0020002000200020002000200020002000640061007400610062006100730065005F006E0061006D0065002C000D000A00200020002000200020002000200020006F0062006A006500630074005F006E0061006D006500200043004F004C004C0041005400450020004C006100740069006E0031005F00470065006E006500720061006C005F00420049004E0032002C000D000A0020002000200020002000200020002000730074006100740065006D0065006E0074005F007400650078007400200043004F004C004C0041005400450020004C006100740069006E0031005F00470065006E006500720061006C005F00420049004E0032000D000A00200020002000200048004100560049004E00470020000D000A002000200020002000200020002000200043004F0055004E0054005F0042004900470028002A00290020003E003D002000310030000D000A0029000D000A00530045004C00450043005400200054004F00500020002800320031003400370034003800330036003400380029000D000A0020002000200020006B002E006F0062006A006500630074005F006E0061006D0065002C000D000A0020002000200020006B002E00730074006100740065006D0065006E0074005F0074006500780074002C000D000A00200020002000200063002E0074006F00740061006C005F007200650063006F006D00700069006C00650073002C000D000A00200020002000200063002E0074006F00740061006C005F0063006F006D00700069006C0065005F006300700075002C000D000A00200020002000200063002E006100760067005F0063006F006D00700069006C0065005F006300700075002C000D000A00200020002000200063002E006D00610078005F0063006F006D00700069006C0065005F006300700075002C000D000A00200020002000200063002E0074006F00740061006C005F0063006F006D00700069006C0065005F006400750072006100740069006F006E002C000D000A00200020002000200063002E006100760067005F0063006F006D00700069006C0065005F006400750072006100740069006F006E002C000D000A00200020002000200063002E006D00610078005F0063006F006D00700069006C0065005F006400750072006100740069006F006E000D000A00460052004F004D002000630062007100200041005300200063000D000A004A004F0049004E0020005B007200650070006C006100630065005F006D0065005D0020004100530020006B000D000A00200020004F004E0020006B002E006900640020003D00200063002E00690064000D000A004F005200440045005200200042005900200063002E0074006F00740061006C005F007200650063006F006D00700069006C0065007300200044004500530043003B000D000A00
        WHERE @compile_events = 1;
        INSERT #view_check (view_name, view_definition)
        SELECT N'HumanEvents_WaitsByDatabase', 0x430052004500410054004500200056004900450057002000640062006F002E00480075006D0061006E004500760065006E00740073005F005700610069007400730042007900440061007400610062006100730065000D000A00410053000D000A0057004900540048000D000A002000200020002000770061006900740073002000410053000D000A0028000D000A002000200020002000530045004C004500430054000D000A002000200020002000200020002000200077006100690074005F007000610074007400650072006E0020003D0020004E00270074006F00740061006C0020007700610069007400730020006200790020006400610074006100620061007300650027002C000D000A00200020002000200020002000200020006D0069006E005F006500760065006E0074005F00740069006D00650020003D0020004D0049004E002800770061002E006500760065006E0074005F00740069006D00650029002C000D000A00200020002000200020002000200020006D00610078005F006500760065006E0074005F00740069006D00650020003D0020004D00410058002800770061002E006500760065006E0074005F00740069006D00650029002C000D000A0020002000200020002000200020002000770061002E00640061007400610062006100730065005F006E0061006D0065002C000D000A0020002000200020002000200020002000770061002E0077006100690074005F0074007900700065002C000D000A002000200020002000200020002000200074006F00740061006C005F007700610069007400730020003D00200043004F0055004E0054005F0042004900470028002A0029002C000D000A0020002000200020002000200020002000730075006D005F006400750072006100740069006F006E005F006D00730020003D002000530055004D002800770061002E006400750072006100740069006F006E005F006D00730029002C000D000A0020002000200020002000200020002000730075006D005F007300690067006E0061006C005F006400750072006100740069006F006E005F006D00730020003D002000530055004D002800770061002E007300690067006E0061006C005F006400750072006100740069006F006E005F006D00730029002C000D000A00200020002000200020002000200020006100760067005F006D0073005F007000650072005F00770061006900740020003D00200043004F004E005600450052005400280064006500630069006D0061006C002800330038002C00320029002C002000530055004D002800770061002E006400750072006100740069006F006E005F006D007300290020002A00200031002E00300020002F00200043004F0055004E0054005F0042004900470028002A00290029000D000A002000200020002000460052004F004D0020005B007200650070006C006100630065005F006D0065005D002000410053002000770061000D000A002000200020002000470052004F00550050002000420059000D000A0020002000200020002000200020002000770061002E00640061007400610062006100730065005F006E0061006D0065002C000D000A0020002000200020002000200020002000770061002E0077006100690074005F0074007900700065000D000A0029000D000A00530045004C00450043005400200054004F00500020002800320031003400370034003800330036003400380029000D000A002000200020002000770061006900740073002E0077006100690074005F007000610074007400650072006E002C000D000A002000200020002000770061006900740073002E006D0069006E005F006500760065006E0074005F00740069006D0065002C000D000A002000200020002000770061006900740073002E006D00610078005F006500760065006E0074005F00740069006D0065002C000D000A002000200020002000770061006900740073002E00640061007400610062006100730065005F006E0061006D0065002C000D000A002000200020002000770061006900740073002E0077006100690074005F0074007900700065002C000D000A002000200020002000770061006900740073002E0074006F00740061006C005F00770061006900740073002C000D000A002000200020002000770061006900740073002E00730075006D005F006400750072006100740069006F006E005F006D0073002C000D000A002000200020002000770061006900740073002E00730075006D005F007300690067006E0061006C005F006400750072006100740069006F006E005F006D0073002C000D000A002000200020002000770061006900740073002E006100760067005F006D0073005F007000650072005F0077006100690074002C000D000A002000200020002000770061006900740073005F007000650072005F007300650063006F006E00640020003D0020000D000A0020002000200020002000200020002000490053004E0055004C004C00280043004F004E005600450052005400280064006500630069006D0061006C002800330038002C00320029002C002000770061006900740073002E0074006F00740061006C005F007700610069007400730020002A00200031002E00300020002F0020004E0055004C004C004900460028004400410054004500440049004600460028005300450043004F004E0044002C002000770061006900740073002E006D0069006E005F006500760065006E0074005F00740069006D0065002C002000770061006900740073002E006D00610078005F006500760065006E0074005F00740069006D00650029002C0020003000290029002C002000300029002C000D000A002000200020002000770061006900740073005F007000650072005F0068006F007500720020003D0020000D000A0020002000200020002000200020002000490053004E0055004C004C00280043004F004E005600450052005400280064006500630069006D0061006C002800330038002C00320029002C002000770061006900740073002E0074006F00740061006C005F007700610069007400730020002A00200033003600300030002E00300020002F0020004E0055004C004C004900460028004400410054004500440049004600460028005300450043004F004E0044002C002000770061006900740073002E006D0069006E005F006500760065006E0074005F00740069006D0065002C002000770061006900740073002E006D00610078005F006500760065006E0074005F00740069006D00650029002C0020003000290029002C002000300029002C000D000A002000200020002000770061006900740073005F007000650072005F0064006100790020003D0020000D000A0020002000200020002000200020002000490053004E0055004C004C00280043004F004E005600450052005400280064006500630069006D0061006C002800330038002C00320029002C002000770061006900740073002E0074006F00740061006C005F007700610069007400730020002A002000380036003400300030002E00300020002F0020004E0055004C004C004900460028004400410054004500440049004600460028005300450043004F004E0044002C002000770061006900740073002E006D0069006E005F006500760065006E0074005F00740069006D0065002C002000770061006900740073002E006D00610078005F006500760065006E0074005F00740069006D00650029002C0020003000290029002C002000300029000D000A00460052004F004D002000770061006900740073000D000A00470052004F00550050002000420059000D000A002000200020002000770061006900740073002E0077006100690074005F007000610074007400650072006E002C000D000A002000200020002000770061006900740073002E006D0069006E005F006500760065006E0074005F00740069006D0065002C000D000A002000200020002000770061006900740073002E006D00610078005F006500760065006E0074005F00740069006D0065002C000D000A002000200020002000770061006900740073002E00640061007400610062006100730065005F006E0061006D0065002C000D000A002000200020002000770061006900740073002E0077006100690074005F0074007900700065002C000D000A002000200020002000770061006900740073002E0074006F00740061006C005F00770061006900740073002C000D000A002000200020002000770061006900740073002E00730075006D005F006400750072006100740069006F006E005F006D0073002C000D000A002000200020002000770061006900740073002E00730075006D005F007300690067006E0061006C005F006400750072006100740069006F006E005F006D0073002C000D000A002000200020002000770061006900740073002E006100760067005F006D0073005F007000650072005F0077006100690074000D000A004F00520044004500520020004200590020000D000A002000200020002000770061006900740073002E00730075006D005F006400750072006100740069006F006E005F006D007300200044004500530043003B00;
        INSERT #view_check (view_name, view_definition)
        SELECT N'HumanEvents_WaitsByQueryAndDatabase', 0x430052004500410054004500200056004900450057002000640062006F002E00480075006D0061006E004500760065006E00740073005F0057006100690074007300420079005100750065007200790041006E006400440061007400610062006100730065000D000A00410053000D000A0057004900540048000D000A00200020002000200070006C0061006E005F00770061006900740073002000410053000D000A0028000D000A002000200020002000530045004C004500430054000D000A002000200020002000200020002000200077006100690074005F007000610074007400650072006E0020003D0020004E00270077006100690074007300200062007900200071007500650072007900200061006E00640020006400610074006100620061007300650027002C000D000A00200020002000200020002000200020006D0069006E005F006500760065006E0074005F00740069006D00650020003D0020004D0049004E002800770061002E006500760065006E0074005F00740069006D00650029002C000D000A00200020002000200020002000200020006D00610078005F006500760065006E0074005F00740069006D00650020003D0020004D00410058002800770061002E006500760065006E0074005F00740069006D00650029002C000D000A0020002000200020002000200020002000770061002E00640061007400610062006100730065005F006E0061006D0065002C000D000A0020002000200020002000200020002000770061002E0077006100690074005F0074007900700065002C000D000A002000200020002000200020002000200074006F00740061006C005F007700610069007400730020003D00200043004F0055004E0054005F0042004900470028002A0029002C000D000A0020002000200020002000200020002000770061002E0070006C0061006E005F00680061006E0064006C0065002C000D000A0020002000200020002000200020002000770061002E00710075006500720079005F0070006C0061006E005F0068006100730068005F007300690067006E00650064002C000D000A0020002000200020002000200020002000770061002E00710075006500720079005F0068006100730068005F007300690067006E00650064002C000D000A0020002000200020002000200020002000730075006D005F006400750072006100740069006F006E005F006D00730020003D002000530055004D002800770061002E006400750072006100740069006F006E005F006D00730029002C000D000A0020002000200020002000200020002000730075006D005F007300690067006E0061006C005F006400750072006100740069006F006E005F006D00730020003D002000530055004D002800770061002E007300690067006E0061006C005F006400750072006100740069006F006E005F006D00730029002C000D000A00200020002000200020002000200020006100760067005F006D0073005F007000650072005F00770061006900740020003D00200043004F004E005600450052005400280064006500630069006D0061006C002800330038002C00320029002C002000530055004D002800770061002E006400750072006100740069006F006E005F006D007300290020002A00200031002E00300020002F00200043004F0055004E0054005F0042004900470028002A00290029000D000A002000200020002000460052004F004D0020005B007200650070006C006100630065005F006D0065005D002000410053002000770061000D000A002000200020002000470052004F00550050002000420059000D000A0020002000200020002000200020002000770061002E00640061007400610062006100730065005F006E0061006D0065002C000D000A0020002000200020002000200020002000770061002E0077006100690074005F0074007900700065002C000D000A0020002000200020002000200020002000770061002E00710075006500720079005F0068006100730068005F007300690067006E00650064002C000D000A0020002000200020002000200020002000770061002E00710075006500720079005F0070006C0061006E005F0068006100730068005F007300690067006E00650064002C000D000A0020002000200020002000200020002000770061002E0070006C0061006E005F00680061006E0064006C0065000D000A0029000D000A00530045004C00450043005400200054004F00500020002800320031003400370034003800330036003400380029000D000A002000200020002000700077002E0077006100690074005F007000610074007400650072006E002C000D000A002000200020002000700077002E006D0069006E005F006500760065006E0074005F00740069006D0065002C000D000A002000200020002000700077002E006D00610078005F006500760065006E0074005F00740069006D0065002C000D000A002000200020002000700077002E00640061007400610062006100730065005F006E0061006D0065002C000D000A002000200020002000700077002E0077006100690074005F0074007900700065002C000D000A002000200020002000700077002E0074006F00740061006C005F00770061006900740073002C000D000A002000200020002000700077002E00730075006D005F006400750072006100740069006F006E005F006D0073002C000D000A002000200020002000700077002E00730075006D005F007300690067006E0061006C005F006400750072006100740069006F006E005F006D0073002C000D000A002000200020002000700077002E006100760067005F006D0073005F007000650072005F0077006100690074002C000D000A002000200020002000730074002E0074006500780074002C000D000A002000200020002000710070002E00710075006500720079005F0070006C0061006E000D000A00460052004F004D00200070006C0061006E005F00770061006900740073002000410053002000700077000D000A004F00550054004500520020004100500050004C00590020007300790073002E0064006D005F0065007800650063005F00710075006500720079005F0070006C0061006E002800700077002E0070006C0061006E005F00680061006E0064006C00650029002000410053002000710070000D000A004F00550054004500520020004100500050004C00590020007300790073002E0064006D005F0065007800650063005F00730071006C005F0074006500780074002800700077002E0070006C0061006E005F00680061006E0064006C00650029002000410053002000730074000D000A004F00520044004500520020004200590020000D000A002000200020002000700077002E00730075006D005F006400750072006100740069006F006E005F006D007300200044004500530043003B00;
        INSERT #view_check (view_name, view_definition)
        SELECT N'HumanEvents_WaitsTotal', 0x430052004500410054004500200056004900450057002000640062006F002E00480075006D0061006E004500760065006E00740073005F005700610069007400730054006F00740061006C000D000A00410053000D000A00530045004C00450043005400200054004F00500020002800320031003400370034003800330036003400380029000D000A00200020002000200077006100690074005F007000610074007400650072006E0020003D0020004E00270074006F00740061006C0020007700610069007400730027002C000D000A0020002000200020006D0069006E005F006500760065006E0074005F00740069006D00650020003D0020004D0049004E002800770061002E006500760065006E0074005F00740069006D00650029002C000D000A0020002000200020006D00610078005F006500760065006E0074005F00740069006D00650020003D0020004D00410058002800770061002E006500760065006E0074005F00740069006D00650029002C000D000A002000200020002000770061002E0077006100690074005F0074007900700065002C000D000A00200020002000200074006F00740061006C005F007700610069007400730020003D00200043004F0055004E0054005F0042004900470028002A0029002C000D000A002000200020002000730075006D005F006400750072006100740069006F006E005F006D00730020003D002000530055004D002800770061002E006400750072006100740069006F006E005F006D00730029002C000D000A002000200020002000730075006D005F007300690067006E0061006C005F006400750072006100740069006F006E005F006D00730020003D002000530055004D002800770061002E007300690067006E0061006C005F006400750072006100740069006F006E005F006D00730029002C000D000A0020002000200020006100760067005F006D0073005F007000650072005F00770061006900740020003D00200043004F004E005600450052005400280064006500630069006D0061006C002800330038002C00320029002C002000530055004D002800770061002E006400750072006100740069006F006E005F006D007300290020002A00200031002E00300020002F00200043004F0055004E0054005F0042004900470028002A00290029000D000A00460052004F004D0020005B007200650070006C006100630065005F006D0065005D002000410053002000770061000D000A00470052004F005500500020004200590020000D000A002000200020002000770061002E0077006100690074005F0074007900700065000D000A004F00520044004500520020004200590020000D000A002000200020002000730075006D005F006400750072006100740069006F006E005F006D007300200044004500530043003B00;
        INSERT #view_check (view_name, view_definition)
        SELECT N'HumanEvents_Compiles_Legacy', 0x430052004500410054004500200056004900450057002000640062006F002E00480075006D0061006E004500760065006E00740073005F0043006F006D00700069006C00650073005F004C00650067006100630079000D000A00410053000D000A00530045004C00450043005400200054004F00500020002800320031003400370034003800330036003400380029000D000A0020002000200020006500760065006E0074005F00740069006D0065002C000D000A0020002000200020006500760065006E0074005F0074007900700065002C000D000A002000200020002000640061007400610062006100730065005F006E0061006D0065002C000D000A0020002000200020006F0062006A006500630074005F006E0061006D0065002C000D000A002000200020002000730074006100740065006D0065006E0074005F0074006500780074000D000A00460052004F004D0020005B007200650070006C006100630065005F006D0065005D000D000A004F00520044004500520020004200590020000D000A0020002000200020006500760065006E0074005F00740069006D0065003B00
        WHERE @compile_events = 0;
        INSERT #view_check (view_name, view_definition)
        SELECT N'HumanEvents_Recompiles_Legacy', 0x430052004500410054004500200056004900450057002000640062006F002E00480075006D0061006E004500760065006E00740073005F005200650063006F006D00700069006C00650073005F004C00650067006100630079000D000A00410053000D000A00530045004C00450043005400200054004F00500020002800320031003400370034003800330036003400380029000D000A0020002000200020006500760065006E0074005F00740069006D0065002C000D000A0020002000200020006500760065006E0074005F0074007900700065002C000D000A002000200020002000640061007400610062006100730065005F006E0061006D0065002C000D000A0020002000200020006F0062006A006500630074005F006E0061006D0065002C000D000A0020002000200020007200650063006F006D00700069006C0065005F00630061007500730065002C000D000A002000200020002000730074006100740065006D0065006E0074005F0074006500780074000D000A00460052004F004D0020005B007200650070006C006100630065005F006D0065005D000D000A004F00520044004500520020004200590020000D000A0020002000200020006500760065006E0074005F00740069006D0065003B00
        WHERE @compile_events = 0;

        IF @debug = 1 BEGIN RAISERROR(N'Updating #view_check with output database (%s) and schema (%s)', 0, 1, @output_database_name, @output_schema_name) WITH NOWAIT; END;
        UPDATE
            #view_check
        SET
            output_database = @output_database_name,
            output_schema = @output_schema_name;
    END;

    IF
    (
           @view_tracker IS NULL
        OR @view_tracker = 0
    )
    BEGIN
        IF @debug = 1 BEGIN RAISERROR(N'Starting view creation loop', 0, 1) WITH NOWAIT; END;

        /*
        A session's own definition says whether it collects plans, not this
        call's @skip_plans.
        */
        IF @azure = 0
        BEGIN
            UPDATE
                hew
            SET
                hew.session_has_plans =
                (
                    SELECT
                        MAX
                        (
                            CASE
                                WHEN see.name = N'query_post_execution_showplan'
                                THEN 1
                                ELSE 0
                            END
                        )
                    FROM sys.server_event_sessions AS ses
                    JOIN sys.server_event_session_events AS see
                      ON see.event_session_id = ses.event_session_id
                    WHERE ses.name COLLATE DATABASE_DEFAULT = REPLACE(hew.output_table, N'_parameterization', N'')
                ),
                hew.session_has_memory_filter =
                (
                    SELECT
                        MAX
                        (
                            CASE
                                WHEN see.predicate LIKE N'%requested_memory_kb%'
                                THEN 1
                                ELSE 0
                            END
                        )
                    FROM sys.server_event_sessions AS ses
                    JOIN sys.server_event_session_events AS see
                      ON see.event_session_id = ses.event_session_id
                    WHERE ses.name COLLATE DATABASE_DEFAULT = REPLACE(hew.output_table, N'_parameterization', N'')
                )
            FROM #human_events_worker AS hew;
        END;
        ELSE
        BEGIN
            UPDATE
                hew
            SET
                hew.session_has_plans =
                (
                    SELECT
                        MAX
                        (
                            CASE
                                WHEN see.name = N'query_post_execution_showplan'
                                THEN 1
                                ELSE 0
                            END
                        )
                    FROM sys.database_event_sessions AS ses
                    JOIN sys.database_event_session_events AS see
                      ON see.event_session_id = ses.event_session_id
                    WHERE ses.name COLLATE DATABASE_DEFAULT = REPLACE(hew.output_table, N'_parameterization', N'')
                ),
                hew.session_has_memory_filter =
                (
                    SELECT
                        MAX
                        (
                            CASE
                                WHEN see.predicate LIKE N'%requested_memory_kb%'
                                THEN 1
                                ELSE 0
                            END
                        )
                    FROM sys.database_event_sessions AS ses
                    JOIN sys.database_event_session_events AS see
                      ON see.event_session_id = ses.event_session_id
                    WHERE ses.name COLLATE DATABASE_DEFAULT = REPLACE(hew.output_table, N'_parameterization', N'')
                )
            FROM #human_events_worker AS hew;
        END;

        /*
        There is one set of views, so each view reads one table. In order:
        1. the table it already reads, while that table exists
        2. the table of the session without a @custom_name
        3. the table of the first session by name
        HumanEvents_Queries only takes sessions that collect plans, and
        HumanEvents_Queries_np only ones that do not. A view on a table of the
        other kind stays there only when there is nothing else to take.
        This runs in the output database, to read the view definitions.
        */
        SET @view_table_sql = N'
UPDATE
    vc
SET
    vc.output_table = ISNULL(p.table_name, N'''')
FROM #view_check AS vc
OUTER APPLY
(
    SELECT TOP (1)
        table_name = t.name
    FROM sys.schemas AS s
    JOIN sys.tables AS t
      ON t.schema_id = s.schema_id
    LEFT JOIN #human_events_worker AS hew
      ON hew.output_table COLLATE DATABASE_DEFAULT = t.name
    CROSS APPLY
    (
        SELECT
            is_read =
                CASE
                    WHEN EXISTS
                         (
                             SELECT
                                 1/0
                             FROM sys.views AS v
                             JOIN sys.sql_modules AS m
                               ON m.object_id = v.object_id
                             CROSS APPLY
                             (
                                 /* older versions wrote the table name without brackets */
                                 VALUES
                                     (QUOTENAME(t.name)),
                                     (t.name + N'' ''),
                                     (t.name + NCHAR(13)),
                                     (t.name + NCHAR(10)),
                                     (t.name + N'';'')
                             ) AS n (table_text)
                             WHERE v.schema_id = s.schema_id
                             AND   v.name = vc.view_name COLLATE DATABASE_DEFAULT
                             AND   CHARINDEX(N''FROM '' + QUOTENAME(s.name) + N''.'' + n.table_text, m.definition + N'' '') > 0
                         )
                    THEN 1
                    ELSE 0
                END,
            is_session =
                CASE
                    WHEN hew.session_has_plans IS NOT NULL
                    AND
                    (
                           vc.view_name LIKE N''%'' + hew.event_type_short + N''%''
                        OR
                        (
                            vc.view_name = N''HumanEvents_Parameterization''
                        AND hew.event_type_short = N''[_]Compiles''
                        )
                    )
                    THEN 1
                    ELSE 0
                END,
            is_other_kind =
                CASE
                    WHEN vc.view_name = N''HumanEvents_Queries''
                    AND  hew.session_has_plans = 0
                    THEN 1
                    WHEN vc.view_name = N''HumanEvents_Queries_np''
                    AND  hew.session_has_plans = 1
                    THEN 1
                    ELSE 0
                END,
            session_name = REPLACE(t.name, N''_parameterization'', N'''')
    ) AS x
    WHERE s.name = vc.output_schema COLLATE DATABASE_DEFAULT
    AND   t.name LIKE N''keeper[_]HumanEvents[_]%''
    /* only the parameterization view reads a parameterization table */
    AND   CASE WHEN t.name LIKE N''%[_]parameterization'' THEN 1 ELSE 0 END =
          CASE WHEN vc.view_name = N''HumanEvents_Parameterization'' THEN 1 ELSE 0 END
    AND  (x.is_read = 1 OR (x.is_session = 1 AND x.is_other_kind = 0))
    ORDER BY
        CASE
            WHEN x.is_read = 1
            AND  x.is_other_kind = 0
            THEN 1
            WHEN x.is_session = 1
            AND  x.is_other_kind = 0
            AND  x.session_name NOT LIKE N''keeper[_]HumanEvents[_]%[_]%''
            THEN 2
            WHEN x.is_session = 1
            AND  x.is_other_kind = 0
            THEN 3
            ELSE 4
        END,
        x.session_name
) AS p
/* leave the views of an event type with no session alone */
WHERE EXISTS
(
    SELECT
        1/0
    FROM #human_events_worker AS hew
    WHERE vc.view_name LIKE N''%'' + hew.event_type_short + N''%''
    OR
    (
        vc.view_name = N''HumanEvents_Parameterization''
    AND hew.event_type_short = N''[_]Compiles''
    )
);';

        SET @spe = QUOTENAME(@output_database_name) + N'.sys.sp_executesql';

        IF @debug = 1
        BEGIN
            PRINT SUBSTRING(@view_table_sql,    1, 4000);
            PRINT SUBSTRING(@view_table_sql, 4001, 4000);
        END;

        EXECUTE @spe @view_table_sql;

        IF @debug = 1 BEGIN SELECT N'#view_check' AS table_name, * FROM #view_check AS vc; END;

        /*
        With more than one session of an event type, say which table the views
        read. Only for the types whose views are being made now.
        */
        SET @view_type =
        (
            SELECT
                MIN(hew.event_type_short)
            FROM #human_events_worker AS hew
            WHERE hew.is_view_created = 0
            AND   hew.event_type_short <> N'?'
        );

        WHILE @view_type IS NOT NULL
        BEGIN
            IF
            (
                SELECT
                    COUNT_BIG(*)
                FROM #human_events_worker AS hew
                WHERE hew.event_type_short = @view_type
                AND   hew.output_table NOT LIKE N'%[_]parameterization'
                AND   hew.session_has_plans IS NOT NULL
            ) > 1
            BEGIN
                SET @view_message =
                    N'There is more than one ' +
                    LOWER(REPLACE(@view_type, N'[_]', N'')) +
                    N' session and one set of views.' +
                    (
                        SELECT DISTINCT
                            [text()] =
                                N' ' +
                                CASE
                                    WHEN @view_type = N'[_]Queries'
                                    THEN vc.view_name + N' reads '
                                    ELSE N'The views read '
                                END +
                                QUOTENAME(vc.output_schema) +
                                N'.' +
                                QUOTENAME(vc.output_table) +
                                N'.'
                        FROM #view_check AS vc
                        WHERE vc.view_name LIKE N'%' + @view_type + N'%'
                        AND   vc.output_table <> N''
                        FOR XML
                            PATH(N''),
                            TYPE
                    ).value(N'./text()[1]', N'nvarchar(2000)');

                RAISERROR(N'%s', 10, 1, @view_message) WITH NOWAIT;
            END;

            SET @view_type =
            (
                SELECT
                    MIN(hew.event_type_short)
                FROM #human_events_worker AS hew
                WHERE hew.is_view_created = 0
                AND   hew.event_type_short <> N'?'
                AND   hew.event_type_short > @view_type
            );
        END;

        SELECT
           @min_id = MIN(vc.id),
           @max_id = MAX(vc.id)
        FROM #view_check AS vc
        WHERE vc.output_table <> N''
        AND   EXISTS
        (
            SELECT
                1/0
            FROM #human_events_worker AS hew
            WHERE
            (
                   vc.view_name LIKE N'%' + hew.event_type_short + N'%'
                /* the parameterization view name holds no session type, so match it to the compiles session */
                OR
                (
                    vc.view_name = N'HumanEvents_Parameterization'
                    AND hew.event_type_short = N'[_]Compiles'
                )
            )
            AND   hew.is_table_created = 1
            AND   hew.is_view_created = 0
        );

        /* The loop below leaves @spe prefixed with the database after its last pass: start from the plain form */
        SET @spe = N'.sys.sp_executesql ';

        WHILE @min_id <= @max_id
        BEGIN
            SELECT
                @event_type_check  =
                    LOWER(vc.view_name),
                @object_name_check =
                    QUOTENAME(vc.output_database) +
                    N'.' +
                    QUOTENAME(vc.output_schema) +
                    N'.' +
                    QUOTENAME(vc.view_name),
                @view_database =
                    QUOTENAME(vc.output_database),
                @view_sql =
                    REPLACE
                    (
                        REPLACE
                        (
                            REPLACE
                            (
                                vc.view_converted,
                                N'[replace_me]',
                                QUOTENAME(vc.output_schema)  +
                                N'.'  +
                                QUOTENAME(vc.output_table)
                            ),
                            /* view bodies are stored unbracketed as
                               "dbo.<view_name>" — match that form, not
                               "[dbo].[<view_name>]", or the swap to the
                               user's @output_schema_name silently no-ops */
                            N'dbo.' +
                            vc.view_name,
                            QUOTENAME(vc.output_schema) +
                            '.' +
                            QUOTENAME(vc.view_name)
                        ),
                        N'',
                        N''''
                    )
            FROM #view_check AS vc
            WHERE vc.id = @min_id
            AND   vc.output_table <> N'';

            /*
            A session made with @requested_memory_mb logs statements under it
            too, without a plan to tell the grant: the view leaves those out.
            */
            IF EXISTS
            (
                SELECT
                    1/0
                FROM #view_check AS vc
                JOIN #human_events_worker AS hew
                  ON hew.output_table = vc.output_table
                WHERE vc.id = @min_id
                AND   vc.view_name = N'HumanEvents_Queries'
                AND   hew.session_has_memory_filter = 1
            )
            BEGIN
                SET @view_sql =
                    REPLACE
                    (
                        @view_sql,
                        N'OR    t.has_plan = 0',
                        N''
                    );
            END;

            IF OBJECT_ID(@object_name_check) IS NOT NULL
            BEGIN
              IF @debug = 1 BEGIN RAISERROR(N'Uh oh, found a view', 0, 1) WITH NOWAIT; END;
              SET
                  @view_sql =
                      REPLACE
                      (
                          @view_sql,
                          N'CREATE VIEW',
                          N'ALTER VIEW'
                      );
            END;

            SELECT
                @spe =
                    @view_database +
                    @spe;

            IF @debug = 1 BEGIN RAISERROR(@spe, 0, 1) WITH NOWAIT; END;

            IF @debug = 1
            BEGIN
                /* SUBSTRING third arg is length, not end-position. See
                   the @table_sql block below for the same fix. */
                PRINT SUBSTRING(@view_sql,     1, 4000);
                PRINT SUBSTRING(@view_sql,  4001, 4000);
                PRINT SUBSTRING(@view_sql,  8001, 4000);
                PRINT SUBSTRING(@view_sql, 12001, 4000);
                PRINT SUBSTRING(@view_sql, 16001, 4000);
                PRINT SUBSTRING(@view_sql, 20001, 4000);
                PRINT SUBSTRING(@view_sql, 24001, 4000);
                PRINT SUBSTRING(@view_sql, 28001, 4000);
                PRINT SUBSTRING(@view_sql, 32001, 4000);
                PRINT SUBSTRING(@view_sql, 36001, 4000);
            END;

            IF @debug = 1 BEGIN RAISERROR(N'creating view %s', 0, 1, @event_type_check) WITH NOWAIT; END;
            EXECUTE @spe @view_sql;

            IF @debug = 1
            BEGIN
                RAISERROR(N'@min_id: %i', 0, 1, @min_id) WITH NOWAIT;
                RAISERROR(N'Setting next id after %i out of %i total', 0, 1, @min_id, @max_id) WITH NOWAIT;
            END;

            SET @min_id =
            (
                SELECT TOP (1)
                    vc.id
                FROM #view_check AS vc
                WHERE vc.id > @min_id
                AND   vc.output_table <> N''
                ORDER BY
                    vc.id
            );

            IF @debug = 1 BEGIN RAISERROR(N'new @min_id: %i', 0, 1, @min_id) WITH NOWAIT; END;

            IF @min_id IS NULL BREAK;

            SET @spe = N'.sys.sp_executesql ';
        END;

        UPDATE
            #human_events_worker
        SET
            is_view_created = 1;

        SET @view_tracker = 1;
    END;
END;

    /*This section handles inserting data into tables*/
    IF EXISTS
    (
        SELECT
            1/0
        FROM #human_events_worker AS hew
        WHERE hew.is_table_created = 1
        AND   hew.last_checked < DATEADD(SECOND, -5, SYSDATETIME())
    )
    BEGIN
        IF @debug = 1 BEGIN RAISERROR(N'Sessions that need data found, starting loop.', 0, 1) WITH NOWAIT; END;

        SELECT
            @min_id = MIN(hew.id),
            @max_id = MAX(hew.id)
        FROM #human_events_worker AS hew
        WHERE hew.is_table_created = 1;

        WHILE @min_id <= @max_id
        BEGIN
            SELECT
                @event_type_check  =
                    hew.event_type,
                @object_name_check =
                    QUOTENAME(hew.output_database) +
                    N'.' +
                    QUOTENAME(hew.output_schema) +
                    N'.' +
                    QUOTENAME(hew.output_table),
                /* Same construction as the create-table loop above. */
                @param_table_check =
                    QUOTENAME(hew.output_database) +
                    N'.' +
                    QUOTENAME(hew.output_schema) +
                    N'.' +
                    QUOTENAME(REPLACE(hew.output_table, N'_parameterization', N'') + N'_parameterization'),
                /*
                The newest event time the last pass read, already UTC like the
                event timestamps. It is not the time the last pass finished:
                an event fired between reading the target and finishing the
                pass would fall below that time and never be logged.
                */
                @date_filter =
                    hew.last_event_time,
                @param_date_filter =
                    hew.last_param_event_time,
                @read_filter =
                    CASE
                        WHEN hew.last_param_event_time < hew.last_event_time
                        THEN hew.last_param_event_time
                        ELSE hew.last_event_time
                    END
            FROM #human_events_worker AS hew
            WHERE hew.id = @min_id
            AND   hew.is_table_created = 1;

            /*
            Typed check: a view or synonym with this name is not a logging table.
            The insert for compiles writes to two tables, so it needs both.
            */
            IF  OBJECT_ID(@object_name_check, N'U') IS NOT NULL
            AND
            (
                 @parameterization_events = 0
              OR @event_type_check NOT LIKE N'keeper[_]HumanEvents[_]comp%'
              OR
              (
                    OBJECT_ID(REPLACE(@object_name_check, N'_parameterization', N''), N'U') IS NOT NULL
                AND OBJECT_ID(@param_table_check, N'U') IS NOT NULL
              )
            )
            BEGIN
                IF @debug = 1 BEGIN RAISERROR(N'Generating insert table statement for %s', 0, 1, @event_type_check) WITH NOWAIT; END;
                SELECT
                    @table_sql = CONVERT
                                 (
                                     nvarchar(max),
                        CASE
                        WHEN @event_type_check LIKE N'keeper[_]HumanEvents[_]wait%' /*Wait stats!*/
                        THEN CONVERT
                             (
                                 nvarchar(max),
                             N'INSERT INTO ' + @object_name_check + N' WITH(TABLOCK) ' + @nc10 +
                             N'( server_name, event_time, event_type, database_name, wait_type, duration_ms, ' + @nc10 +
                             N'  signal_duration_ms, wait_resource,  query_plan_hash_signed, query_hash_signed, plan_handle, event_time_utc )' + @nc10 +
                             N'SELECT
        server_name = @@SERVERNAME,
        event_time =
            DATEADD
            (
                MINUTE,
                DATEDIFF
                (
                     MINUTE,
                     GETUTCDATE(),
                     SYSDATETIME()
                 ),
                 c.value(''@timestamp'', ''datetime2'')
            ),
        event_type = c.value(''@name'', ''sysname''),
        database_name = c.value(''(action[@name="database_name"]/value/text())[1]'', ''sysname''),
        wait_type = c.value(''(data[@name="wait_type"]/text)[1]'', ''nvarchar(60)''),
        duration_ms = c.value(''(data[@name="duration"]/value/text())[1]'', ''bigint''),
        signal_duration_ms = c.value(''(data[@name="signal_duration"]/value/text())[1]'', ''bigint''),' + @nc10 +
CONVERT
(
    nvarchar(max),
CASE
    WHEN @v = 11 /*We can't get the wait resource on older versions of SQL Server*/
    THEN N'        ''Not Available < 2014'', ' + @nc10
    ELSE N'        wait_resource = c.value(''(data[@name="wait_resource"]/value/text())[1]'', ''sysname''), ' + @nc10
END
) + CONVERT(nvarchar(max), N'        query_plan_hash_signed =
                CONVERT
                (
                    binary(8),
                    c.value(''(action[@name="query_plan_hash_signed"]/value/text())[1]'', ''bigint'')
                ),
        query_hash_signed =
            CONVERT
            (
                binary(8),
                c.value(''(action[@name="query_hash_signed"]/value/text())[1]'', ''bigint'')
            ),
        plan_handle = c.value(''xs:hexBinary((action[@name="plan_handle"]/value/text())[1])'', ''varbinary(64)''),
        event_time_utc = c.value(''@timestamp'', ''datetime2'')
FROM #human_events_xml_internal AS xet
OUTER APPLY xet.human_events_xml.nodes(''//event'') AS oa(c)
/* zero-duration waits only for a session that was made to keep them */
WHERE (c.exist(''(data[@name="duration"]/value/text()[. > 0])'') = 1
    OR @keep_zero_waits = 1)
AND   c.exist(''@timestamp[. > sql:variable("@date_filter")]'') = 1;')
                             )
                        WHEN @event_type_check LIKE N'keeper[_]HumanEvents[_]block%'
                        OR   @event_type_check LIKE N'keeper[_]HumanEvents[_]lock%' /*Blocking!*/
                                                              /*To cut down on nonsense, I'm only inserting new blocking scenarios*/
                                                              /*Any existing blocking scenarios will update the blocking duration*/
                        THEN CONVERT
                             (
                                 nvarchar(max),
                             CONVERT(nvarchar(max), N'/*
Parse every report once into a temp table. Sorted for the ROW_NUMBER straight
from the XML readers, the estimate ran to millions of rows and the insert asked
for a memory grant of many gigabytes on each fresh compile. The same estimate
makes this parse go parallel, and serial costs less CPU.
*/
SELECT
    x.*
INTO #blocking_staging
FROM
(
    SELECT
        server_name = @@SERVERNAME,
        report_id = xet.id,
        event_time =
            DATEADD
            (
                MINUTE,
                DATEDIFF
                (
                    MINUTE,
                    GETUTCDATE(),
                    SYSDATETIME()
                ), oa.c.value(''@timestamp'', ''datetime2'')
            ),
        event_time_utc = oa.c.value(''@timestamp'', ''datetime2''),
        activity = ''blocked'',
        database_name =
            COALESCE
            (
                NULLIF(pd.database_name, N''''),
                DB_NAME(NULLIF(pd.database_id, 0))
            ),
        database_id = pd.database_id,
        object_id = pd.object_id,
        transaction_id = pd.transaction_id,
        resource_owner_type = pd.resource_owner_type,
        monitor_loop = oa.c.value(''(//@monitorLoop)[1]'', ''integer''),
        spid = pa.spid,
        ecid = pa.ecid,
        text = bd.value(''(process/inputbuf/text())[1]'', ''nvarchar(max)''),
        waittime = pa.waittime,
        transactionname = pa.transactionname,
        lasttranstarted = pa.lasttranstarted,
        wait_resource = pa.wait_resource,
        lock_resource = pa.wait_resource,
        lockmode = pa.lockmode,
        status = pa.status,
        priority = pa.priority,
        trancount = pa.trancount,
        clientapp = pa.clientapp,
        hostname = pa.hostname,
        loginname = pa.loginname,
        isolationlevel = pa.isolationlevel,
        sqlhandle =
            CONVERT
            (
                varbinary(64),
                bd.value(''(process/executionStack/frame/@sqlhandle)[1]'', ''nvarchar(260)''),
                1
            ),
        /* each #human_events_xml_internal row is this one event already, so no second copy */
        process_report = xet.human_events_xml
    FROM #human_events_xml_internal AS xet
    OUTER APPLY xet.human_events_xml.nodes(''//event'') AS oa(c)
    OUTER APPLY
    (
        /*
        One pass over the data elements of the event, PIVOTed by name. Each
        data[@name=...] lookup read all of them again and sorted the
        matches. blocked_process is left out: it is the report itself.
        */
        SELECT
            database_name = CONVERT(sysname, p.database_name),
            database_id = CONVERT(integer, p.database_id),
            object_id = CONVERT(integer, p.object_id),
            transaction_id = CONVERT(bigint, p.transaction_id),
            resource_owner_type = CONVERT(sysname, p.resource_owner_type)
        FROM
        (
            SELECT
                name = d.d.value(''@name'', ''sysname'') COLLATE Latin1_General_BIN2,
                value =
                    CASE
                        WHEN d.d.value(''@name'', ''sysname'') IN (N''resource_owner_type'')
                        THEN d.d.value(''(text)[1]'', ''nvarchar(256)'')
                        ELSE d.d.value(''(value/text())[1]'', ''nvarchar(256)'')
                    END
            FROM oa.c.nodes(''data[@name != "blocked_process"]'') AS d(d)
        ) AS a
        PIVOT
        (
            MAX(a.value)
            FOR a.name IN
            (
                database_name,
                database_id,
                object_id,
                transaction_id,
                resource_owner_type
            )
        ) AS p
    ) AS pd
    OUTER APPLY oa.c.nodes(''//blocked-process-report/blocked-process'') AS bd(bd)
    OUTER APPLY
    (
        /*
        One pass over the blocked process attributes, PIVOTed by name.
        It measures about the same as the 14 separate value() calls it
        replaced: these attributes open the report, so each call was
        cheap. It stays a PIVOT so the blocked and blocking statements
        read the same way. The names compare in Latin1_General_BIN2, so
        they stay case-sensitive the way the XPath was.
        */
        SELECT
            spid = CONVERT(integer, p.spid),
            ecid = CONVERT(integer, p.ecid),
            waittime = CONVERT(bigint, p.waittime),
            transactionname = CONVERT(sysname, p.transactionname),
            lasttranstarted = CONVERT(datetime2, p.lasttranstarted),
            wait_resource = CONVERT(nvarchar(100), p.waitresource),
            lockmode = CONVERT(nvarchar(10), p.lockMode),
            status = CONVERT(nvarchar(10), p.status),
            priority = CONVERT(integer, p.priority),
            trancount = CONVERT(integer, p.trancount),
            clientapp = CONVERT(sysname, p.clientapp),
            hostname = CONVERT(sysname, p.hostname),
            loginname = CONVERT(sysname, p.loginname),
            isolationlevel = CONVERT(nvarchar(50), p.isolationlevel)
        FROM
        (
            SELECT
                name = pat.a.value(''local-name(.)'', ''sysname'') COLLATE Latin1_General_BIN2,
                value = pat.a.value(''.'', ''nvarchar(1024)'')
            FROM bd.bd.nodes(''process[1]/@*'') AS pat(a)
        ) AS a
        PIVOT
        (
            MAX(a.value)
            FOR a.name IN
            (
                spid,
                ecid,
                waittime,
                transactionname,
                lasttranstarted,
                waitresource,
                lockMode,
                status,
                priority,
                trancount,
                clientapp,
                hostname,
                loginname,
                isolationlevel
            )
        ) AS p
    ) AS pa
    WHERE oa.c.exist(''@timestamp[. > sql:variable("@date_filter")]'') = 1

    UNION ALL

    SELECT
        server_name = @@SERVERNAME,
        report_id = xet.id,
        event_time =
            DATEADD
            (
                MINUTE,
                DATEDIFF
                (
                    MINUTE,
                    GETUTCDATE(),
                    SYSDATETIME()
                ),
                oa.c.value(''@timestamp'', ''datetime2'')
            ),
        event_time_utc = oa.c.value(''@timestamp'', ''datetime2''),
        activity = ''blocking'',
        database_name =
            COALESCE
            (
                NULLIF(pd.database_name, N''''),
                DB_NAME(NULLIF(pd.database_id, 0))
            ),
        database_id = pd.database_id,
        object_id = pd.object_id,
        transaction_id = pd.transaction_id,
        resource_owner_type = pd.resource_owner_type,
        monitor_loop = oa.c.value(''(//@monitorLoop)[1]'', ''integer''),
        spid = pa.spid,
        ecid = pa.ecid,
        text = bg.value(''(process/inputbuf/text())[1]'', ''nvarchar(max)''),
        waittime = NULL,
        transactionname = NULL,
        lasttranstarted = NULL,
        wait_resource = NULL,
        /* what the blocked process waits on: it tells two waits on one blocker apart */
        lock_resource = oa.c.value(''(data[@name="blocked_process"]/value/blocked-process-report/blocked-process/process/@waitresource)[1]'', ''nvarchar(100)''),
        lockmode = NULL,
        status = pa.status,
        priority = pa.priority,
        trancount = pa.trancount,
        clientapp = pa.clientapp,
        hostname = pa.hostname,
        loginname = pa.loginname,
        isolationlevel = pa.isolationlevel,
        sqlhandle = NULL,
        /* each #human_events_xml_internal row is this one event already, so no second copy */
        process_report = xet.human_events_xml
    FROM #human_events_xml_internal AS xet
    OUTER APPLY xet.human_events_xml.nodes(''//event'') AS oa(c)
    OUTER APPLY
    (
        /*
        One pass over the data elements of the event, PIVOTed by name. Each
        data[@name=...] lookup read all of them again and sorted the
        matches. blocked_process is left out: it is the report itself.
        */
        SELECT
            database_name = CONVERT(sysname, p.database_name),
            database_id = CONVERT(integer, p.database_id),
            object_id = CONVERT(integer, p.object_id),
            transaction_id = CONVERT(bigint, p.transaction_id),
            resource_owner_type = CONVERT(sysname, p.resource_owner_type)
        FROM
        (
            SELECT
                name = d.d.value(''@name'', ''sysname'') COLLATE Latin1_General_BIN2,
                value =
                    CASE
                        WHEN d.d.value(''@name'', ''sysname'') IN (N''resource_owner_type'')
                        THEN d.d.value(''(text)[1]'', ''nvarchar(256)'')
                        ELSE d.d.value(''(value/text())[1]'', ''nvarchar(256)'')
                    END
            FROM oa.c.nodes(''data[@name != "blocked_process"]'') AS d(d)
        ) AS a
        PIVOT
        (
            MAX(a.value)
            FOR a.name IN
            (
                database_name,
                database_id,
                object_id,
                transaction_id,
                resource_owner_type
            )
        ) AS p
    ) AS pd
    OUTER APPLY oa.c.nodes(''//blocked-process-report/blocking-process'') AS bg(bg)
    OUTER APPLY
    (
        /*
        One pass over the blocking process attributes, PIVOTed by name.
        blocking-process comes after the blocked process and its stack
        frames, and each of the 9 separate value() calls read past all
        of that again, so this is where the one pass saves time. The
        names compare in Latin1_General_BIN2, so they stay case-sensitive
        the way the XPath was.
        */
        SELECT
            spid = CONVERT(integer, p.spid),
            ecid = CONVERT(integer, p.ecid),
            status = CONVERT(nvarchar(10), p.status),
            priority = CONVERT(integer, p.priority),
            trancount = CONVERT(integer, p.trancount),
            clientapp = CONVERT(sysname, p.clientapp),
            hostname = CONVERT(sysname, p.hostname),
            loginname = CONVERT(sysname, p.loginname),
            isolationlevel = CONVERT(nvarchar(50), p.isolationlevel)
        FROM
        (
            SELECT
                name = pat.a.value(''local-name(.)'', ''sysname'') COLLATE Latin1_General_BIN2,
                value = pat.a.value(''.'', ''nvarchar(1024)'')
            FROM bg.bg.nodes(''process[1]/@*'') AS pat(a)
        ) AS a
        PIVOT
        (
            MAX(a.value)
            FOR a.name IN
            (
                spid,
                ecid,
                status,
                priority,
                trancount,
                clientapp,
                hostname,
                loginname,
                isolationlevel
            )
        ) AS p
    ) AS pa
    WHERE oa.c.exist(''@timestamp[. > sql:variable("@date_filter")]'') = 1
) AS x
OPTION(MAXDOP 1);

/*
The logged blocking rows of the same transactions. A blocking row has no
wait_resource, so the lock comes from its report. Only these few rows have
their report parsed, not the whole table.
*/
SELECT
    x2.database_id,
    x2.object_id,
    x2.transaction_id,
    x2.spid,
    x2.ecid,
    x2.client_app,
    x2.host_name,
    x2.login_name,
    x2.blocked_process_report,
    lock_resource = CONVERT(nvarchar(100), NULL)
INTO #blocking_logged
FROM ') + @object_name_check + CONVERT(nvarchar(max), N' AS x2
WHERE x2.activity = N''blocking''
AND   EXISTS
(
    SELECT
        1/0
    FROM #blocking_staging AS x
    WHERE x.transaction_id = x2.transaction_id
    AND   x.spid = x2.spid
    AND   x.ecid = x2.ecid
    AND   x.activity = ''blocking''
);

UPDATE
    bl
SET
    bl.lock_resource =
        bl.blocked_process_report.value(''(/event/data[@name="blocked_process"]/value/blocked-process-report/blocked-process/process/@waitresource)[1]'', ''nvarchar(100)'')
FROM #blocking_logged AS bl;

') +
                             N'INSERT INTO ' + @object_name_check + N' WITH(TABLOCK) ' + @nc10 +
                             N'( server_name, event_time, activity, database_name, database_id, object_id, ' + @nc10 +
                             N'  transaction_id, resource_owner_type, monitor_loop, spid, ecid, query_text, wait_time, ' + @nc10 +
                             N'  transaction_name,  last_transaction_started, wait_resource, lock_mode, status, priority, ' + @nc10 +
                             N'  transaction_count, client_app, host_name, login_name, isolation_level, sql_handle, blocked_process_report, event_time_utc )' + @nc10 +
CONVERT(nvarchar(max), N'
SELECT server_name, event_time, activity, database_name, database_id, object_id,
       transaction_id, resource_owner_type, monitor_loop, spid, ecid, text, waittime,
       transactionname,  lasttranstarted, wait_resource, lockmode, status, priority,
       trancount, clientapp, hostname, loginname, isolationlevel, sqlhandle, process_report, event_time_utc
FROM
(
    /*
    Keep the first report of each episode. ORDER BY the partition
    columns themselves kept an arbitrary one; event_time, then the
    staging row id, picks the same row every time. The partition
    includes the database and object, the same key as the NOT EXISTS
    below, so a transaction blocked on two objects in one pass logs both.
    */
    SELECT
        x.*,
        x =
            ROW_NUMBER()
                OVER
                (
                    PARTITION BY
                        x.database_id,
                        x.object_id,
                        x.spid,
                        x.ecid,
                        x.transaction_id,
                        x.activity,
                        x.lock_resource
                    ORDER BY
                        x.event_time,
                        x.report_id
                )
    FROM #blocking_staging AS x
) AS x
WHERE NOT EXISTS
(
    SELECT
        1/0
    FROM ') + @object_name_check + N' AS x2
    WHERE x.activity = ''blocked''
    AND   x.database_id = x2.database_id
    AND   x.object_id = x2.object_id
    AND   x.transaction_id = x2.transaction_id
    AND   x.spid = x2.spid
    AND   x.ecid = x2.ecid
    /*
    NULL-safe: parallel workers (ecid > 0) carry no loginname, so =
    never matched them, and every later report of the same worker
    was inserted again as a new row.
    The staged names take the collation of this database, so they get
    COLLATE DATABASE_DEFAULT: without it, an output database with a
    different collation fails here with Msg 468.
    */
    AND   (x.clientapp COLLATE DATABASE_DEFAULT = x2.client_app OR (x.clientapp IS NULL AND x2.client_app IS NULL))
    AND   (x.hostname COLLATE DATABASE_DEFAULT = x2.host_name OR (x.hostname IS NULL AND x2.host_name IS NULL))
    AND   (x.loginname COLLATE DATABASE_DEFAULT = x2.login_name OR (x.loginname IS NULL AND x2.login_name IS NULL))
    /* object_id is 0 for row and page waits: the resource tells them apart */
    AND   (x.wait_resource COLLATE DATABASE_DEFAULT = x2.wait_resource OR (x.wait_resource IS NULL AND x2.wait_resource IS NULL))
)
AND NOT EXISTS
(
    SELECT
        1/0
    FROM #blocking_logged AS bl
    WHERE x.activity = ''blocking''
    AND   x.database_id = bl.database_id
    AND   x.object_id = bl.object_id
    AND   x.transaction_id = bl.transaction_id
    AND   x.spid = bl.spid
    AND   x.ecid = bl.ecid
    AND   (x.clientapp COLLATE DATABASE_DEFAULT = bl.client_app OR (x.clientapp IS NULL AND bl.client_app IS NULL))
    AND   (x.hostname COLLATE DATABASE_DEFAULT = bl.host_name OR (x.hostname IS NULL AND bl.host_name IS NULL))
    AND   (x.loginname COLLATE DATABASE_DEFAULT = bl.login_name OR (x.loginname IS NULL AND bl.login_name IS NULL))
    AND   (x.lock_resource = bl.lock_resource OR (x.lock_resource IS NULL AND bl.lock_resource IS NULL))
)
AND x.x = 1;

/*
One row per episode with its largest wait, so a join that matched
several reports no longer set wait_time from whichever came last.
The same NULL-safe compare as the insert, and wait_time only grows.
The blocked rows come from the staging table, so the reports are not
parsed a second time.
*/
UPDATE x2
    SET
        x2.wait_time = x.waittime
FROM ' + @object_name_check + N' AS x2
JOIN
(
    SELECT
        b.database_id,
        b.object_id,
        b.transaction_id,
        b.spid,
        b.ecid,
        b.clientapp,
        b.hostname,
        b.loginname,
        b.wait_resource,
        waittime = MAX(b.waittime)
    FROM #blocking_staging AS b
    WHERE b.activity = N''blocked''
    GROUP BY
        b.database_id,
        b.object_id,
        b.transaction_id,
        b.spid,
        b.ecid,
        b.clientapp,
        b.hostname,
        b.loginname,
        b.wait_resource
) AS x
    ON    x.database_id = x2.database_id
    AND   x.object_id = x2.object_id
    AND   x.transaction_id = x2.transaction_id
    AND   x.spid = x2.spid
    AND   x.ecid = x2.ecid
    AND   (x.clientapp COLLATE DATABASE_DEFAULT = x2.client_app OR (x.clientapp IS NULL AND x2.client_app IS NULL))
    AND   (x.hostname COLLATE DATABASE_DEFAULT = x2.host_name OR (x.hostname IS NULL AND x2.host_name IS NULL))
    AND   (x.loginname COLLATE DATABASE_DEFAULT = x2.login_name OR (x.loginname IS NULL AND x2.login_name IS NULL))
    AND   (x.wait_resource COLLATE DATABASE_DEFAULT = x2.wait_resource OR (x.wait_resource IS NULL AND x2.wait_resource IS NULL))
WHERE x.waittime > x2.wait_time
OR    (x.waittime IS NOT NULL AND x2.wait_time IS NULL);
'                                )
                       WHEN @event_type_check LIKE N'keeper[_]HumanEvents[_]quer%' /*Queries!*/
                       THEN
                            CONVERT
                            (
                                nvarchar(max),
                            N'INSERT INTO ' + @object_name_check + N' WITH(TABLOCK) ' + @nc10 +
                            N'( server_name, event_time, event_type, database_name, object_name, sql_text, statement, ' + @nc10 +
                            N'  showplan_xml, cpu_ms, logical_reads, physical_reads, duration_ms, writes_mb, ' + @nc10 +
                            N'  spills_mb, row_count, estimated_rows, dop,  serial_ideal_memory_mb, ' + @nc10 +
                            N'  requested_memory_mb, used_memory_mb, ideal_memory_mb, granted_memory_mb, ' + @nc10 +
                            N'  query_plan_hash_signed, query_hash_signed, plan_handle, event_time_utc )' + @nc10 +
                            CONVERT(nvarchar(max), N'SELECT
    server_name = @@SERVERNAME,
    event_time =
        DATEADD
        (
            MINUTE,
            DATEDIFF
            (
                MINUTE,
                GETUTCDATE(),
                SYSDATETIME()
            ),
            oa.c.value(''@timestamp'', ''datetime2'')
        ),
    event_type = oa.c.value(''@name'', ''sysname''),
    database_name = oa.c.value(''(action[@name="database_name"]/value/text())[1]'', ''sysname''),
    [object_name] = NULLIF(oa.c.value(''(data[@name="object_name"]/value/text())[1]'', ''sysname''), N''Dynamic SQL''),
    sql_text = oa.c.value(''(action[@name="sql_text"]/value/text())[1]'', ''nvarchar(max)''),
    statement = oa.c.value(''(data[@name="statement"]/value/text())[1]'', ''nvarchar(max)''),
    [showplan_xml] = oa.c.query(''(data[@name="showplan_xml"]/value/*)[1]''),
    cpu_ms = oa.c.value(''(data[@name="cpu_time"]/value/text())[1]'', ''bigint'') / 1000.,
    logical_reads = (oa.c.value(''(data[@name="logical_reads"]/value/text())[1]'', ''bigint'') * 8) / 1024.,
    physical_reads = (oa.c.value(''(data[@name="physical_reads"]/value/text())[1]'', ''bigint'') * 8) / 1024.,
    duration_ms = oa.c.value(''(data[@name="duration"]/value/text())[1]'', ''bigint'') / 1000.,
    writes_mb = (oa.c.value(''(data[@name="writes"]/value/text())[1]'', ''bigint'') * 8) / 1024.,
    spills_mb = (oa.c.value(''(data[@name="spills"]/value/text())[1]'', ''bigint'') * 8) / 1024.,
    row_count = oa.c.value(''(data[@name="row_count"]/value/text())[1]'', ''bigint''),
    estimated_rows = oa.c.value(''(data[@name="estimated_rows"]/value/text())[1]'', ''bigint''),
    dop = oa.c.value(''(data[@name="dop"]/value/text())[1]'', ''integer''),
    serial_ideal_memory_mb = oa.c.value(''(data[@name="serial_ideal_memory_kb"]/value/text())[1]'', ''bigint'') / 1024.,
    requested_memory_mb = oa.c.value(''(data[@name="requested_memory_kb"]/value/text())[1]'', ''bigint'') / 1024.,
    used_memory_mb = oa.c.value(''(data[@name="used_memory_kb"]/value/text())[1]'', ''bigint'') / 1024.,
    ideal_memory_mb = oa.c.value(''(data[@name="ideal_memory_kb"]/value/text())[1]'', ''bigint'') / 1024.,
    granted_memory_mb = oa.c.value(''(data[@name="granted_memory_kb"]/value/text())[1]'', ''bigint'') / 1024.,
    query_plan_hash_signed =
        CONVERT
        (
            binary(8),
            oa.c.value(''(action[@name="query_plan_hash_signed"]/value/text())[1]'', ''bigint'')
        ),
    query_hash_signed =
        CONVERT
        (
            binary(8),
            oa.c.value(''(action[@name="query_hash_signed"]/value/text())[1]'', ''bigint'')
        ),
    plan_handle = oa.c.value(''xs:hexBinary((action[@name="plan_handle"]/value/text())[1])'', ''varbinary(64)''),
    event_time_utc = oa.c.value(''@timestamp'', ''datetime2'')
FROM #human_events_xml_internal AS xet
OUTER APPLY xet.human_events_xml.nodes(''//event'') AS oa(c)
WHERE oa.c.exist(''@timestamp[. > sql:variable("@date_filter")]'') = 1
AND   oa.c.exist(''(action[@name="query_hash_signed"]/value[. != 0])'') = 1; '
                            ))
                       WHEN @event_type_check LIKE N'keeper[_]HumanEvents[_]recomp%' /*Recompiles!*/
                       THEN
                            CONVERT
                            (
                                nvarchar(max),
                            N'INSERT INTO ' + @object_name_check + N' WITH(TABLOCK) ' + @nc10 +
                            N'( server_name, event_time,  event_type,  ' + @nc10 +
                            N'  database_name, object_name, recompile_cause, statement_text '
                            + CONVERT(nvarchar(max), CASE WHEN @compile_events = 1 THEN N', compile_cpu_ms, compile_duration_ms, event_time_utc )' ELSE N', event_time_utc )' END) + @nc10 +
                            CONVERT(nvarchar(max), N'SELECT
    server = @@SERVERNAME,
    event_time =
        DATEADD
        (
            MINUTE,
            DATEDIFF
            (
                MINUTE,
                GETUTCDATE(),
                SYSDATETIME()
            ), oa.c.value(''@timestamp'', ''datetime2'')
        ),
    event_type = oa.c.value(''@name'', ''sysname''),
    database_name = oa.c.value(''(action[@name="database_name"]/value/text())[1]'', ''sysname''),
    [object_name] = oa.c.value(''(data[@name="object_name"]/value/text())[1]'', ''sysname''),
    recompile_cause = oa.c.value(''(data[@name="recompile_cause"]/text)[1]'', ''sysname''),
    statement_text = oa.c.value(''(data[@name="statement"]/value/text())[1]'', ''nvarchar(max)'')'
   + CONVERT(nvarchar(max), CASE WHEN @compile_events = 1 /*Only get these columns if we're using the newer XE: sql_statement_post_compile*/
          THEN
   N'  ,
    compile_cpu_ms = oa.c.value(''(data[@name="cpu_time"]/value/text())[1]'', ''bigint''),
    compile_duration_ms = oa.c.value(''(data[@name="duration"]/value/text())[1]'', ''bigint'')'
          ELSE N''
     END) + N',
    event_time_utc = oa.c.value(''@timestamp'', ''datetime2'')
FROM #human_events_xml_internal AS xet
OUTER APPLY xet.human_events_xml.nodes(''//event'') AS oa(c)
WHERE 1 = 1 '
      + CONVERT(nvarchar(max), CASE WHEN @compile_events = 1 /*Same here, where we need to filter data*/
             THEN
N'
AND oa.c.exist(''(data[@name="is_recompile"]/value[. = "false"])'') = 0 '
             ELSE N''
        END) + CONVERT(nvarchar(max), N'
AND oa.c.exist(''@timestamp[. > sql:variable("@date_filter")]'') = 1;'
                            )))
                       WHEN @event_type_check LIKE N'keeper[_]HumanEvents[_]comp%' /*Compiles!*/
                       THEN
                            CONVERT
                            (
                                nvarchar(max),
                            N'INSERT INTO ' + REPLACE(@object_name_check, N'_parameterization', N'') + N' WITH(TABLOCK) ' + @nc10 +
                            N'( server_name, event_time,  event_type,  ' + @nc10 +
                            N'  database_name, object_name, statement_text '
                            + CONVERT(nvarchar(max), CASE WHEN @compile_events = 1 THEN N', compile_cpu_ms, compile_duration_ms, event_time_utc )' ELSE N', event_time_utc )' END) + @nc10 +
                            CONVERT(nvarchar(max), N'SELECT
    server_name = @@SERVERNAME,
    event_time =
        DATEADD
        (
            MINUTE,
            DATEDIFF
            (
                MINUTE,
                GETUTCDATE(),
                SYSDATETIME()
            ),
            oa.c.value(''@timestamp'', ''datetime2'')
        ),
    event_type = oa.c.value(''@name'', ''sysname''),
    database_name = oa.c.value(''(action[@name="database_name"]/value/text())[1]'', ''sysname''),
    [object_name] = oa.c.value(''(data[@name="object_name"]/value/text())[1]'', ''sysname''),
    statement_text = oa.c.value(''(data[@name="statement"]/value/text())[1]'', ''nvarchar(max)'')'
   + CONVERT(nvarchar(max), CASE WHEN @compile_events = 1 /*Only get these columns if we're using the newer XE: sql_statement_post_compile*/
          THEN
   N'  ,
    compile_cpu_ms = oa.c.value(''(data[@name="cpu_time"]/value/text())[1]'', ''bigint''),
    compile_duration_ms = oa.c.value(''(data[@name="duration"]/value/text())[1]'', ''bigint'')'
          ELSE N''
     END) + N',
    event_time_utc = oa.c.value(''@timestamp'', ''datetime2'')
FROM #human_events_xml_internal AS xet
OUTER APPLY xet.human_events_xml.nodes(''//event'') AS oa(c)
WHERE 1 = 1 '
      + CONVERT(nvarchar(max), CASE WHEN @compile_events = 1 /*Just like above*/
             THEN
N'
AND oa.c.exist(''(data[@name="is_recompile"]/value[. = "false"])'') = 1
AND oa.c.exist(''@name[.= "sql_statement_post_compile"]'') = 1 '
             /* the two events of a session on a build without sql_statement_post_compile */
             ELSE
N'
AND oa.c.exist(''@name[. = "uncached_sql_batch_statistics" or . = "sql_statement_recompile"]'') = 1 '
        END) + CONVERT(nvarchar(max), N'
AND   oa.c.exist(''@timestamp[. > sql:variable("@date_filter")]'') = 1;' + @nc10
        )))
                            + CASE WHEN @parameterization_events = 1 /*The query_parameterization_data XE is only 2017+*/
                                   THEN
                            @nc10 +
                                CONVERT
                                (
                                    nvarchar(max),
                            N'INSERT INTO ' + @param_table_check + N' WITH(TABLOCK) ' + @nc10 +
                            N'( server_name, event_time,  event_type, database_name, sql_text, compile_cpu_time_ms, ' + @nc10 +
                            N'  compile_duration_ms, query_param_type, is_cached, is_recompiled, compile_code, has_literals, ' + @nc10 +
                            N'  is_parameterizable, parameterized_values_count, query_plan_hash, query_hash, plan_handle, statement_sql_hash, event_time_utc ) ' + @nc10 +
                            CONVERT(nvarchar(max), N'SELECT
    server_name = @@SERVERNAME,
    event_time =
        DATEADD
        (
            MINUTE,
            DATEDIFF
            (
                MINUTE,
                GETUTCDATE(),
                SYSDATETIME()
            ),
            oa.c.value(''@timestamp'', ''datetime2'')
        ),
    event_type = oa.c.value(''@name'', ''sysname''),
    database_name = oa.c.value(''(action[@name="database_name"]/value/text())[1]'', ''sysname''),
    sql_text = oa.c.value(''(action[@name="sql_text"]/value/text())[1]'', ''nvarchar(max)''),
    compile_cpu_time_ms = oa.c.value(''(data[@name="compile_cpu_time"]/value/text())[1]'', ''bigint'') / 1000.,
    compile_duration_ms = oa.c.value(''(data[@name="compile_duration"]/value/text())[1]'', ''bigint'') / 1000.,
    query_param_type = oa.c.value(''(data[@name="query_param_type"]/value/text())[1]'', ''integer''),
    is_cached = oa.c.value(''(data[@name="is_cached"]/value/text())[1]'', ''bit''),
    is_recompiled = oa.c.value(''(data[@name="is_recompiled"]/value/text())[1]'', ''bit''),
    compile_code = oa.c.value(''(data[@name="compile_code"]/text)[1]'', ''sysname''),
    has_literals = oa.c.value(''(data[@name="has_literals"]/value/text())[1]'', ''bit''),
    is_parameterizable = oa.c.value(''(data[@name="is_parameterizable"]/value/text())[1]'', ''bit''),
    parameterized_values_count = oa.c.value(''(data[@name="parameterized_values_count"]/value/text())[1]'', ''bigint''),
    query_plan_hash = oa.c.value(''xs:hexBinary((data[@name="query_plan_hash"]/value/text())[1])'', ''binary(8)''),
    query_hash = oa.c.value(''xs:hexBinary((data[@name="query_hash"]/value/text())[1])'', ''binary(8)''),
    plan_handle = oa.c.value(''xs:hexBinary((action[@name="plan_handle"]/value/text())[1])'', ''varbinary(64)''),
    statement_sql_hash = oa.c.value(''xs:hexBinary((data[@name="statement_sql_hash"]/value/text())[1])'', ''varbinary(64)''),
    event_time_utc = oa.c.value(''@timestamp'', ''datetime2'')
FROM #human_events_xml_internal AS xet
OUTER APPLY xet.human_events_xml.nodes(''//event'') AS oa(c)
WHERE oa.c.exist(''@name[.= "query_parameterization_data"]'') = 1
AND   oa.c.exist(''(data[@name="is_recompiled"]/value[. = "false"])'') = 1
AND   oa.c.exist(''@timestamp[. > sql:variable("@param_date_filter")]'') = 1;'))
                                   ELSE N''
                              END
                       ELSE N''
                  END
                  );

            /*
            Read each session from the target it really has, whatever
            @target_output this run was given. @target_output only picks the
            target of a session being created. A session with both is read
            from the one @target_output names. Azure SQL Database can only be
            read from a ring_buffer here.
            */
            SELECT
                @session_target = NULL,
                @session_defined = 0,
                @xel_name = NULL,
                @read_limit = NULL,
                @keep_zero_waits = @gimme_danger;

            IF @azure = 0
            BEGIN
                SELECT TOP (1)
                    @session_defined = 1,
                    @session_target = t.name,
                    @xel_name = CONVERT(nvarchar(4000), f.value)
                FROM sys.server_event_sessions AS ses
                LEFT JOIN sys.server_event_session_targets AS t
                  ON  t.event_session_id = ses.event_session_id
                  AND t.name IN (N'ring_buffer', N'event_file')
                LEFT JOIN sys.server_event_session_fields AS f
                  ON  f.event_session_id = t.event_session_id
                  AND f.object_id = t.target_id
                  AND f.name = N'filename'
                WHERE ses.name = @event_type_check
                ORDER BY
                    CASE
                        WHEN t.name = LOWER(@target_output)
                        THEN 0
                        ELSE 1
                    END,
                    t.name DESC;

                /* a session with no filter on the duration is from an older version: the setting of this call decides */
                IF EXISTS
                (
                    SELECT
                        1/0
                    FROM sys.server_event_sessions AS ses
                    JOIN sys.server_event_session_events AS sese
                      ON sese.event_session_id = ses.event_session_id
                    WHERE ses.name = @event_type_check
                    AND   sese.predicate LIKE N'%[[]duration]>=(0)%'
                )
                BEGIN
                    SET @keep_zero_waits = 1;
                END;
            END;
            ELSE
            BEGIN
                SELECT TOP (1)
                    @session_defined = 1,
                    @session_target = t.name
                FROM sys.database_event_sessions AS ses
                LEFT JOIN sys.database_event_session_targets AS t
                  ON  t.event_session_id = ses.event_session_id
                  AND t.name = N'ring_buffer'
                WHERE ses.name = @event_type_check;

                /* a session with no filter on the duration is from an older version: the setting of this call decides */
                IF EXISTS
                (
                    SELECT
                        1/0
                    FROM sys.database_event_sessions AS ses
                    JOIN sys.database_event_session_events AS sese
                      ON sese.event_session_id = ses.event_session_id
                    WHERE ses.name = @event_type_check
                    AND   sese.predicate LIKE N'%[[]duration]>=(0)%'
                )
                BEGIN
                    SET @keep_zero_waits = 1;
                END;
            END;

            /*
            A _parameterization worker row is not a session of its own, so it
            is not defined here and gets no warning.
            */
            IF  @session_defined = 1
            AND @session_target IS NULL
            AND EXISTS
            (
                SELECT
                    1/0
                FROM #human_events_worker AS hew
                WHERE hew.id = @min_id
                AND   hew.is_target_warned = 0
            )
            BEGIN
                RAISERROR(N'Warning: session %s has no target this procedure can read (ring_buffer, or event_file outside Azure SQL Database), so nothing is logged from it.', 10, 1, @event_type_check) WITH NOWAIT;

                UPDATE
                    hew
                SET
                    hew.is_target_warned = 1
                FROM #human_events_worker AS hew
                WHERE hew.id = @min_id;
            END;

            /* this table is only used for the inserts, hence the "internal" in the name */
            SET @skipped_events = 0;

            IF @session_target = N'ring_buffer'
            BEGIN
                SET @target_data = NULL;

                IF @azure = 0
                BEGIN
                    SELECT
                        @target_data =
                            CONVERT
                            (
                                nvarchar(max),
                                t.target_data
                            )
                    FROM sys.dm_xe_session_targets AS t
                    JOIN sys.dm_xe_sessions AS s
                      ON s.address = t.event_session_address
                    WHERE s.name = @event_type_check
                    AND   t.target_name = N'ring_buffer';
                END;
                ELSE
                BEGIN
                    SELECT
                        @target_data =
                            CONVERT
                            (
                                nvarchar(max),
                                t.target_data
                            )
                    FROM sys.dm_xe_database_session_targets AS t
                    JOIN sys.dm_xe_database_sessions AS s
                      ON s.address = t.event_session_address
                    WHERE s.name = @event_type_check
                    AND   t.target_name = N'ring_buffer';
                END;

                INSERT
                    #x WITH(TABLOCK)
                (
                    x
                )
                SELECT
                    x =
                        TRY_CONVERT
                        (
                            xml,
                            @target_data
                        )
                WHERE @target_data IS NOT NULL;

                IF EXISTS
                (
                    SELECT
                        1/0
                    FROM #x AS x
                    WHERE x.x IS NULL
                )
                BEGIN
                    EXECUTE sys.sp_executesql
                        @ring_buffer_sql,
                      N'@target_data nvarchar(max), @skipped_events bigint OUTPUT',
                        @target_data,
                        @skipped_events OUTPUT;
                END;
            END;
            ELSE IF @session_target = N'event_file'
            BEGIN
                /*
                Read from event file target
                Azure SQL Database and Managed Instance are not supported for event_file

                Each CPU has its own buffer, so a newer event can reach the
                file before an older one. Only events older than this limit
                are taken, and the newer ones wait for a later pass: the mark
                never passes an event that is not written yet. The sessions
                this procedure creates dispatch within 5 seconds.
                */
                SET @read_limit = DATEADD(SECOND, -10, SYSUTCDATETIME());

                /*
                Extended Events adds _0_<number>.xel to the file name in the
                target definition. Matching on that keeps a session from
                reading the files of one whose name merely starts the same.
                The NOT LIKE below drops a name that itself starts with _0_,
                which the wildcard would still match.
                */
                IF @xel_name LIKE N'%.xel'
                BEGIN
                    SET @xel_name = LEFT(@xel_name, LEN(@xel_name) - 4);
                END;

                SELECT
                    @xel_read_pattern = @xel_name + N'_0_*.xel',
                    @xel_name_like =
                        RIGHT
                        (
                            @xel_name,
                            CHARINDEX(N'\', REVERSE(REPLACE(@xel_name, N'/', N'\')) + N'\') - 1
                        );

                SET @xel_name_like =
                    REPLACE(REPLACE(REPLACE(@xel_name_like, N'[', N'[[]'), N'%', N'[%]'), N'_', N'[_]');

                INSERT
                    #x WITH(TABLOCK)
                (
                    x
                )
                SELECT
                    x =
                        TRY_CONVERT
                        (
                            xml,
                            f.event_data
                        )
                FROM sys.fn_xe_file_target_read_file
                (
                    @xel_read_pattern,
                    NULL,
                    NULL,
                    NULL
                ) AS f
                WHERE f.file_name NOT LIKE N'%' + @xel_name_like + N'[_]0[_]%[^0-9]%.xel';

                DELETE
                    x
                FROM #x AS x
                WHERE x.x IS NULL;

                SET @skipped_events = ROWCOUNT_BIG();
            END;

            /* once per session: a skipped event is read again on later passes */
            IF  @skipped_events > 0
            AND EXISTS
            (
                SELECT
                    1/0
                FROM #human_events_worker AS hew
                WHERE hew.id = @min_id
                AND   hew.is_skip_warned = 0
            )
            BEGIN
                RAISERROR(N'Warning: session %s has events that can''t be converted to xml, usually an actual plan nested deeper than xml allows (128 levels). They are not logged. Recreate the session with @skip_plans = 1 to not collect plans.', 10, 1, @event_type_check) WITH NOWAIT;

                UPDATE
                    hew
                SET
                    hew.is_skip_warned = 1
                FROM #human_events_worker AS hew
                WHERE hew.id = @min_id;
            END;

            /*
            The same ring buffer cap as the one-shot path, and worse
            here: truncated XML holds only the oldest events, so once
            those are logged the @date_filter watermark rejects
            everything SQL Server returns, and nothing newer from this
            session is ever logged. Warn once per session.
            */
            IF  @session_target = N'ring_buffer'
            AND EXISTS
            (
                SELECT
                    1/0
                FROM #x AS x
                WHERE x.x.exist('/RingBufferTarget[@truncated = "1"]') = 1
            )
            AND EXISTS
            (
                SELECT
                    1/0
                FROM #human_events_worker AS hew
                WHERE hew.id = @min_id
                AND   hew.is_truncation_warned = 0
            )
            BEGIN
                RAISERROR(N'Warning: the ring buffer XML for session %s is truncated. SQL Server returns only the oldest events, so newer events from this session are not logged. Recreate the session with @target_output = N''event_file'', or use @skip_plans = 1 or tighter filters.', 10, 1, @event_type_check) WITH NOWAIT;

                UPDATE
                    hew
                SET
                    hew.is_truncation_warned = 1
                FROM #human_events_worker AS hew
                WHERE hew.id = @min_id;
            END;

            /*
            Say once per session that events were lost before they could be
            logged: the session dropped them, or the ring buffer removed them
            between two passes. A ring buffer that only removes events that
            were already logged is working normally: its oldest event is then
            older than the newest one of the last pass.
            */
            SELECT
                @events_lost = 0,
                @dropped_events = 0;

            IF @azure = 0
            BEGIN
                SELECT
                    @dropped_events = s.dropped_event_count
                FROM sys.dm_xe_sessions AS s
                WHERE s.name = @event_type_check;
            END;
            ELSE
            BEGIN
                SELECT
                    @dropped_events = s.dropped_event_count
                FROM sys.dm_xe_database_sessions AS s
                WHERE s.name = @event_type_check;
            END;

            IF @dropped_events > 0
            BEGIN
                SET @events_lost = 1;
            END;

            IF  @session_target = N'ring_buffer'
            AND EXISTS
            (
                SELECT
                    1/0
                FROM #human_events_worker AS hew
                CROSS JOIN #x AS x
                WHERE hew.id = @min_id
                /* the ring buffer has removed events: a full one does not count them as dropped */
                AND   x.x.value('(/RingBufferTarget/@totalEventsProcessed)[1]', 'bigint') >
                      x.x.value('(/RingBufferTarget/@eventCount)[1]', 'bigint')
                /* NULL: nothing was logged yet, so what is gone was never logged */
                AND
                (
                     hew.last_seen_event_time IS NULL
                  OR x.x.value('(/RingBufferTarget/event/@timestamp)[1]', 'datetime2(7)') > hew.last_seen_event_time
                )
            )
            BEGIN
                SET @events_lost = 1;
            END;

            IF  @events_lost = 1
            AND EXISTS
            (
                SELECT
                    1/0
                FROM #human_events_worker AS hew
                WHERE hew.id = @min_id
                AND   hew.is_loss_warned = 0
            )
            BEGIN
                RAISERROR(N'Warning: session %s lost events before they could be logged, so its log table is not complete. Use tighter filters, or for a ring_buffer session, recreate it with @target_output = N''event_file''.', 10, 1, @event_type_check) WITH NOWAIT;

                UPDATE
                    hew
                SET
                    hew.is_loss_warned = 1
                FROM #human_events_worker AS hew
                WHERE hew.id = @min_id;
            END;

            IF @session_target = N'ring_buffer'
            BEGIN
                UPDATE
                    hew
                SET
                    hew.last_seen_event_time =
                        ISNULL
                        (
                            x.x.value('(/RingBufferTarget/event[last()]/@timestamp)[1]', 'datetime2(7)'),
                            hew.last_seen_event_time
                        )
                FROM #human_events_worker AS hew
                CROSS JOIN #x AS x
                WHERE hew.id = @min_id;
            END;

            /*
            Parse XML events based on target output type
            ring_buffer wraps events in RingBufferTarget node, event_file does not
            */
            IF @session_target = N'ring_buffer'
            BEGIN
                INSERT
                    #human_events_xml_internal WITH(TABLOCK)
                (
                    human_events_xml
                )
                SELECT
                    human_events_xml =
                        e.x.query('.')
                    FROM #x AS x
                CROSS APPLY x.x.nodes('/RingBufferTarget/event') AS e(x)
                WHERE e.x.exist('@timestamp[. > sql:variable("@read_filter")]') = 1;
            END;
            ELSE IF @session_target = N'event_file'
            BEGIN
                INSERT
                    #human_events_xml_internal WITH(TABLOCK)
                (
                    human_events_xml
                )
                SELECT
                    human_events_xml =
                        e.x.query('.')
                    FROM #x AS x
                CROSS APPLY x.x.nodes('/event') AS e(x)
                WHERE e.x.exist('@timestamp[. > sql:variable("@read_filter")]') = 1
                AND   e.x.exist('@timestamp[. <= sql:variable("@read_limit")]') = 1;
            END;

            /*
            The newest event this pass read, in UTC. It becomes the mark for
            the next pass. NULL when there was nothing new: the mark stays.
            */
            SET @max_event_time =
            (
                SELECT
                    MAX(xet.human_events_xml.value('(/event/@timestamp)[1]', 'datetime2(7)'))
                FROM #human_events_xml_internal AS xet
            );

            IF @debug = 1
            BEGIN
                /* SUBSTRING third arg is length, not end-position.
                   Previous values (4001, 8000), (8001, 12000), etc. took
                   8000 / 12000 / 16000 chars starting at each offset, so
                   chunks massively overlapped instead of tiling. First
                   call with start=0 also returned 3,999 chars (0-start
                   eats one position). Normalized to 4000-char tiles
                   starting at 1, 4001, 8001, ... */
                PRINT SUBSTRING(@table_sql,     1, 4000);
                PRINT SUBSTRING(@table_sql,  4001, 4000);
                PRINT SUBSTRING(@table_sql,  8001, 4000);
                PRINT SUBSTRING(@table_sql, 12001, 4000);
                PRINT SUBSTRING(@table_sql, 16001, 4000);
                PRINT SUBSTRING(@table_sql, 20001, 4000);
                PRINT SUBSTRING(@table_sql, 24001, 4000);
                PRINT SUBSTRING(@table_sql, 28001, 4000);
                PRINT SUBSTRING(@table_sql, 32001, 4000);
                PRINT SUBSTRING(@table_sql, 36001, 4000);
            END;

            /* this executes the insert */
            EXECUTE sys.sp_executesql
                @table_sql,
              N'@date_filter datetime2(7), @param_date_filter datetime2(7), @keep_zero_waits bit',
                @date_filter,
                @param_date_filter,
                @keep_zero_waits;

            /*Update the worker table's last checked, and conditionally, updated dates*/
            UPDATE
                hew
            SET
                hew.last_checked =
                    SYSDATETIME(),
                hew.last_updated =
                    CASE
                        WHEN ROWCOUNT_BIG() > 0
                        THEN SYSDATETIME()
                        ELSE hew.last_updated
                    END,
                /* A mark only moves forward */
                hew.last_event_time =
                    CASE
                        WHEN @max_event_time > hew.last_event_time
                        THEN @max_event_time
                        ELSE hew.last_event_time
                    END,
                hew.last_param_event_time =
                    CASE
                        WHEN @max_event_time > hew.last_param_event_time
                        THEN @max_event_time
                        ELSE hew.last_param_event_time
                    END
            FROM #human_events_worker AS hew
            WHERE hew.id = @min_id;

            IF @debug = 1
            BEGIN
                SELECT N'#human_events_worker' AS table_name, hew.* FROM #human_events_worker AS hew;
                SELECT N'#human_events_xml_internal' AS table_name, hew.* FROM #human_events_xml_internal AS hew;
            END;

            /*Clear the table out between runs*/
            TRUNCATE TABLE #human_events_xml_internal;
            TRUNCATE TABLE #x;
            END;
            ELSE
            BEGIN
                IF @debug = 1 BEGIN RAISERROR(N'No table found for %s, skipping it this pass', 0, 1, @event_type_check) WITH NOWAIT; END;
            END;

            /*
            Move on to the next session whether or not its table exists. A
            table dropped while the collector runs, or a session whose name
            matched no table pattern, would otherwise leave @min_id where
            it is and the loop would spin without a wait. The 5 second wait
            below then covers the pass.
            */
            IF @debug = 1
            BEGIN
                RAISERROR(N'@min_id: %i', 0, 1, @min_id) WITH NOWAIT;
                RAISERROR(N'Setting next id after %i out of %i total', 0, 1, @min_id, @max_id) WITH NOWAIT;
            END;

            SET @min_id =
            (
                SELECT TOP (1)
                    hew.id
                FROM #human_events_worker AS hew
                WHERE hew.id > @min_id
                AND   hew.is_table_created = 1
                ORDER BY
                    hew.id
            );

            IF @debug = 1 BEGIN RAISERROR(N'new @min_id: %i', 0, 1, @min_id) WITH NOWAIT; END;

            IF @min_id IS NULL BREAK;
        END;
    END;


/*This section handles deleting data from tables older than the retention period*/
/*The idea is to only check once an hour so we're not constantly purging*/
SET @Time = SYSDATETIME();
IF
(
    DATEPART
    (
        MINUTE,
        @Time
    ) <= 5
)
BEGIN
    IF
    (
           @delete_tracker IS NULL
        OR @delete_tracker <> DATEPART(HOUR, @Time)
    )
    BEGIN
        /* The table of a dropped session keeps its rows, so look which sessions exist now */
        TRUNCATE TABLE #existing_keepers;

        IF @azure = 0
        BEGIN
            INSERT
                #existing_keepers
            (
                session_name
            )
            SELECT
                ses.name
            FROM sys.server_event_sessions AS ses
            WHERE ses.name LIKE N'keeper[_]HumanEvents[_]%';
        END;
        ELSE
        BEGIN
            INSERT
                #existing_keepers
            (
                session_name
            )
            SELECT
                ses.name
            FROM sys.database_event_sessions AS ses
            WHERE ses.name LIKE N'keeper[_]HumanEvents[_]%';
        END;

        SET @the_deleter_must_awaken = N'';
        SELECT
            @the_deleter_must_awaken +=
                N' DELETE FROM ' +
                QUOTENAME(hew.output_database) +
                N'.' +
                QUOTENAME(hew.output_schema) +
                N'.' +
                QUOTENAME(hew.event_type) +
                N' WHERE event_time < DATEADD
                                      (
                                          DAY,
                                          (-1 * @delete_retention_days),
                                          SYSDATETIME()
                                      ); ' + @nc10
        FROM #human_events_worker AS hew
        /* Only delete from a real table, never through a view or synonym that took the name */
        WHERE OBJECT_ID
              (
                  QUOTENAME(hew.output_database) +
                  N'.' +
                  QUOTENAME(hew.output_schema) +
                  N'.' +
                  QUOTENAME(hew.event_type),
                  N'U'
              ) IS NOT NULL
        /* Nothing is logged for a session of an unknown type, so its table is not ours */
        AND   hew.event_type_short <> N'?'
        AND   EXISTS
        (
            SELECT
                1/0
            FROM #existing_keepers AS ek
            WHERE ek.session_name = hew.event_type
            OR
            (
                  hew.event_type_short = N'[_]Compiles'
              AND ek.session_name + N'_parameterization' = hew.event_type
            )
        );

        IF @debug = 1 BEGIN RAISERROR(N'%s', 0, 1, @the_deleter_must_awaken) WITH NOWAIT; END;

        /* execute the delete */
        EXECUTE sys.sp_executesql
            @the_deleter_must_awaken,
          N'@delete_retention_days integer',
            @delete_retention_days;

        /* set this to the hour it was last checked */
        SET @delete_tracker = DATEPART(HOUR, SYSDATETIME());
    END;
END;

/*Wait 5 seconds, then start the output loop again*/
WAITFOR DELAY '00:00:05.000';
END;

/*This section handles cleaning up stuff.*/
cleanup:
BEGIN
    IF @debug = 1 BEGIN RAISERROR(N'CLEAN UP PARTY TONIGHT', 0, 1) WITH NOWAIT; END;

    SET @executer = QUOTENAME(@output_database_name) + N'.sys.sp_executesql ';

    /*
    Clean up sessions. Match only the names that sp_HumanEvents itself
    makes, which are in #own_names:
      HumanEvents_<event_type>_<guid>[_<spid>]        (one-shot, @keep_alive = 0)
      keeper_HumanEvents_<event_type>[_<custom_name>]  (@keep_alive = 1)
    */
    IF @azure = 0
    BEGIN
        SELECT
            @cleanup_sessions +=
                N'DROP EVENT SESSION ' +
                QUOTENAME(ses.name) +
                N' ON SERVER;' +
                @nc10
        FROM sys.server_event_sessions AS ses
        LEFT JOIN sys.dm_xe_sessions AS dxs
          ON dxs.name = ses.name
        WHERE EXISTS
        (
            SELECT
                1/0
            FROM #own_names AS onn
            WHERE onn.name_type IN ('sample', 'keeper')
            AND   LOWER(ses.name COLLATE Latin1_General_BIN2) LIKE onn.name_pattern
        );
    END;
    ELSE
    BEGIN
        SELECT
            @cleanup_sessions +=
                N'DROP EVENT SESSION ' +
                QUOTENAME(ses.name) +
                N' ON DATABASE;' +
                @nc10
        FROM sys.database_event_sessions AS ses
        LEFT JOIN sys.dm_xe_database_sessions AS dxs
          ON dxs.name = ses.name
        WHERE EXISTS
        (
            SELECT
                1/0
            FROM #own_names AS onn
            WHERE onn.name_type IN ('sample', 'keeper')
            AND   LOWER(ses.name COLLATE Latin1_General_BIN2) LIKE onn.name_pattern
        );
    END;

    EXECUTE sys.sp_executesql
        @cleanup_sessions;

    IF @debug = 1 BEGIN RAISERROR(N'%s', 0, 1, @cleanup_sessions) WITH NOWAIT; END;


    /*Clean up tables*/
    IF @debug = 1 BEGIN RAISERROR(N'CLEAN UP PARTY TONIGHT', 0, 1) WITH NOWAIT; END;

    /*
    Three deliberate things here, all learned the hard way:

    The tool's own tables have the names of its keeper sessions, some with
    _parameterization at the end, so that is all this may match.

    The schema is resolved by joining the OUTPUT database's sys.schemas,
    not with SCHEMA_NAME(), which runs in the calling database's context
    — for a cross-database schema_id it returns NULL, and one NULL turns
    the whole += accumulation NULL, silently cleaning up nothing.

    And it only touches @output_schema_name, where the tool created its
    objects in the first place.
    */
    SET @drop_holder = N'';

    SELECT
        @cleanup_tables += N'
            SELECT
                @i_cleanup_tables +=
                    N''DROP TABLE '' +
                    QUOTENAME(sch.name) +
                    N''.'' +
                    QUOTENAME(s.name) +
                    ''; '' +
                    NCHAR(10)
            FROM ' + QUOTENAME(@output_database_name) + N'.sys.tables AS s
            JOIN ' + QUOTENAME(@output_database_name) + N'.sys.schemas AS sch
              ON sch.schema_id = s.schema_id
            WHERE EXISTS
            (
                SELECT
                    1/0
                FROM #own_names AS onn
                WHERE onn.name_type = ''keeper''
                AND   LOWER(s.name COLLATE Latin1_General_BIN2) LIKE onn.name_pattern
            )
            AND   sch.name = @sch;';

    EXECUTE sys.sp_executesql
        @cleanup_tables,
      N'@i_cleanup_tables nvarchar(max) OUTPUT,
        @sch sysname',
        @i_cleanup_tables = @drop_holder OUTPUT,
        @sch = @output_schema_name;

    IF @debug = 1
    BEGIN
        RAISERROR(N'%s', 0, 1, @executer) WITH NOWAIT;
        RAISERROR(N'%s', 0, 1, @drop_holder) WITH NOWAIT;
    END;

    EXECUTE @executer @drop_holder;

    /*Cleanup views*/
    IF @debug = 1 BEGIN RAISERROR(N'CLEAN UP PARTY TONIGHT', 0, 1) WITH NOWAIT; END;

    SET @drop_holder = N'';

    /*
    Same anchoring, schema join, and schema scope as the table cleanup.
    The tool's views have fixed names, HumanEvents_... with no keeper prefix.
    */
    SELECT
        @cleanup_views += N'
            SELECT
                @i_cleanup_views +=
                    N''DROP VIEW '' +
                    QUOTENAME(sch.name) +
                    N''.'' +
                    QUOTENAME(v.name) +
                    ''; '' +
                    NCHAR(10)
            FROM ' + QUOTENAME(@output_database_name) + N'.sys.views AS v
            JOIN ' + QUOTENAME(@output_database_name) + N'.sys.schemas AS sch
              ON sch.schema_id = v.schema_id
            WHERE EXISTS
            (
                SELECT
                    1/0
                FROM #own_names AS onn
                WHERE onn.name_type = ''view''
                AND   LOWER(v.name COLLATE Latin1_General_BIN2) LIKE onn.name_pattern
            )
            AND   sch.name = @sch;';

    EXECUTE sys.sp_executesql
        @cleanup_views,
      N'@i_cleanup_views nvarchar(max) OUTPUT,
        @sch sysname',
        @i_cleanup_views = @drop_holder OUTPUT,
        @sch = @output_schema_name;

    IF @debug = 1
    BEGIN
        RAISERROR(N'%s', 0, 1, @executer) WITH NOWAIT;
        RAISERROR(N'%s', 0, 1, @drop_holder) WITH NOWAIT;
    END;

    EXECUTE @executer @drop_holder;

    RETURN;
END;
END TRY

/*Very professional error handling*/
BEGIN CATCH
    BEGIN
            /*
            No ROLLBACK. This procedure manages Extended Events sessions via DDL,
            which autocommits, and opens no transaction of its own - so a ROLLBACK
            here could only unwind the CALLER's transaction on an internal error.
            The session cleanup below is the error handling that actually matters.
            */
            /* the connection may stay open, so a logging run lets go of its lock */
            IF @applock_held = 1
            BEGIN
                BEGIN TRY
                    EXECUTE @applock_executer
                        N'EXECUTE sys.sp_releaseapplock @Resource = @resource, @LockOwner = N''Session'';',
                        N'@resource nvarchar(255)',
                        @applock_resource;
                END TRY
                BEGIN CATCH
                    RAISERROR(N'Could not release the logging lock. The original error follows.', 0, 1) WITH NOWAIT;
                END CATCH;
            END;

            /* a logging call keeps the session it made, so say which one is left */
            IF  @session_created = 1
            AND @output_database_name <> N''
            BEGIN
                RAISERROR(N'Session %s was created by this call and is left on the server. Drop it if you don''t want it.', 10, 1, @session_name) WITH NOWAIT;
            END;

            /*Only try to drop a session if we're not outputting*/
            IF (@output_database_name = N''
                  AND @output_schema_name IN (N'', N'dbo'))
            BEGIN
                /*
                Only stop and drop the session if this call actually created it.
                A session of the same name that was already there, a keeper
                session with collected events for one, is left alone when the
                call is rejected.
                If setup failed before the session existed (for example, when
                @event_type = 'blocking' but the blocked process report isn't
                configured), trying to stop a session that was never created
                raises its own error (Msg 15151) that masks the real problem.

                This existence check runs inside the CATCH, so it gets its own
                TRY/CATCH: if the check itself fails (for example, missing
                permission on the catalog views), default to leaving the
                session alone so the original error still surfaces via THROW.
                Azure SQL DB uses database-scoped sessions, so the catalog
                view differs; that's the only reason for the @azure branch.

                The stop and the drop get the same treatment for the same
                reason. Both are cleanup running inside the CATCH, so a
                failure in either one is noise, and letting it escape would
                replace the original error before THROW ever runs.
                */
                BEGIN TRY
                    IF @azure = 0
                    BEGIN
                        SELECT
                            @session_exists =
                                CASE
                                    WHEN EXISTS
                                         (
                                             SELECT
                                                 1/0
                                             FROM sys.server_event_sessions AS ses
                                             WHERE ses.name = @session_name
                                         )
                                    THEN 1
                                    ELSE 0
                                END;
                    END;
                    ELSE
                    BEGIN
                        SELECT
                            @session_exists =
                                CASE
                                    WHEN EXISTS
                                         (
                                             SELECT
                                                 1/0
                                             FROM sys.database_event_sessions AS ses
                                             WHERE ses.name = @session_name
                                         )
                                    THEN 1
                                    ELSE 0
                                END;
                    END;
                END TRY
                BEGIN CATCH
                    SET @session_exists = 0;
                END CATCH;

                IF  @session_exists = 1
                AND @session_created = 1
                BEGIN
                    IF @debug = 1
                    BEGIN
                        RAISERROR(@stop_sql, 0, 1) WITH NOWAIT;
                        RAISERROR(N'all done, stopping session', 0, 1) WITH NOWAIT;
                    END;

                    BEGIN TRY
                        EXECUTE (@stop_sql);
                    END TRY
                    BEGIN CATCH
                        RAISERROR(N'Could not stop the event session while cleaning up. The original error follows.', 0, 1) WITH NOWAIT;
                    END CATCH;

                    IF @debug = 1
                    BEGIN
                        RAISERROR(@drop_sql, 0, 1) WITH NOWAIT;
                        RAISERROR(N'and dropping session', 0, 1) WITH NOWAIT;
                    END;

                    BEGIN TRY
                        EXECUTE (@drop_sql);
                    END TRY
                    BEGIN CATCH
                        RAISERROR(N'Could not drop the event session while cleaning up. The original error follows.', 0, 1) WITH NOWAIT;
                    END CATCH;
                END;
            END;

            /*An error must not leave the one-shot session's files behind*/
            IF @xel_pattern IS NOT NULL
            BEGIN
                BEGIN TRY
                    IF IS_SRVROLEMEMBER(N'sysadmin') = 1
                    BEGIN
                        EXECUTE sys.xp_delete_files
                            @xel_pattern;
                    END;
                    ELSE
                    BEGIN
                        RAISERROR(N'Only sysadmin can delete files from T-SQL; session files matching %s were left behind.%s', 10, 1, @xel_pattern, @rds_file_note) WITH NOWAIT;
                    END;
                END TRY
                BEGIN CATCH
                    RAISERROR(N'Could not delete session files matching %s; clean them up manually.', 10, 1, @xel_pattern) WITH NOWAIT;
                END CATCH;
            END;

            THROW;

    END;
END CATCH;
END;
GO
