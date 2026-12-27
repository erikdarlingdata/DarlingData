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

██████╗ ██████╗ ███████╗███████╗███████╗██╗   ██╗██████╗ ███████╗
██╔══██╗██╔══██╗██╔════╝██╔════╝██╔════╝██║   ██║██╔══██╗██╔════╝
██████╔╝██████╔╝█████╗  ███████╗███████╗██║   ██║██████╔╝█████╗
██╔═══╝ ██╔══██╗██╔══╝  ╚════██║╚════██║██║   ██║██╔══██╗██╔══╝
██║     ██║  ██║███████╗███████║███████║╚██████╔╝██║  ██║███████╗
╚═╝     ╚═╝  ╚═╝╚══════╝╚══════╝╚══════╝ ╚═════╝ ╚═╝  ╚═╝╚══════╝

██████╗ ███████╗████████╗███████╗ ██████╗████████╗ ██████╗ ██████╗
██╔══██╗██╔════╝╚══██╔══╝██╔════╝██╔════╝╚══██╔══╝██╔═══██╗██╔══██╗
██║  ██║█████╗     ██║   █████╗  ██║        ██║   ██║   ██║██████╔╝
██║  ██║██╔══╝     ██║   ██╔══╝  ██║        ██║   ██║   ██║██╔══██╗
██████╔╝███████╗   ██║   ███████╗╚██████╗   ██║   ╚██████╔╝██║  ██║
╚═════╝ ╚══════╝   ╚═╝   ╚══════╝ ╚═════╝   ╚═╝    ╚═════╝ ╚═╝  ╚═╝

Copyright 2027 Darling Data, LLC
https://www.erikdarling.com/

For usage and licensing details, run:
EXECUTE sp_PressureDetector
    @help = 1;

For working through errors:
EXECUTE sp_PressureDetector
    @debug = 1;

For support, head over to GitHub:
https://code.erikdarling.com

*/


IF OBJECT_ID(N'dbo.sp_PressureDetector', N'P') IS NULL
    EXECUTE (N'CREATE PROCEDURE dbo.sp_PressureDetector AS RETURN 138;');
GO

ALTER PROCEDURE
    dbo.sp_PressureDetector
(
    @what_to_check varchar(6) = 'all', /*areas to check for pressure*/
    @skip_queries bit = 0, /*if you want to skip looking at running queries*/
    @skip_plan_xml bit = 0, /*if you want to skip getting plan XML*/
    @minimum_disk_latency_ms smallint = 100, /*low bound for reporting disk latency*/
    @cpu_utilization_threshold smallint = 50, /*low bound for reporting high cpu utilization*/
    @skip_waits bit = 0, /*skips waits when you do not need them on every run*/
    @skip_perfmon bit = 0, /*skips perfmon counters when you do not need them on every run*/
    @sample_seconds tinyint = 0, /*take a sample of your server's metrics*/
    @log_to_table bit = 0, /*enable logging to permanent tables*/
    @log_database_name sysname = NULL, /*database to store logging tables*/
    @log_schema_name sysname = NULL, /*schema to store logging tables*/
    @log_table_name_prefix sysname = 'PressureDetector', /*prefix for all logging tables*/
    @log_retention_days integer = 30, /*Number of days to keep logs, 0 = keep indefinitely*/
    @help bit = 0, /*how you got here*/
    @troubleshoot_blocking bit = 0, /*show blocking chains instead of pressure analysis*/
    @debug bit = 0, /*prints dynamic sql, displays parameter and variable values, and table contents*/
    @version varchar(5) = NULL OUTPUT, /*OUTPUT; for support*/
    @version_date datetime = NULL OUTPUT /*OUTPUT; for support*/
)
WITH RECOMPILE
AS
BEGIN
SET STATISTICS XML OFF;
SET NOCOUNT ON;
SET XACT_ABORT ON;
SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;
SET LANGUAGE us_english;
SET ANSI_WARNINGS ON;
SET ANSI_PADDING ON;
SET CONCAT_NULL_YIELDS_NULL ON;
SET ARITHABORT ON;
SET NUMERIC_ROUNDABORT OFF;
SET IMPLICIT_TRANSACTIONS OFF; /*a caller with it on would be left with an open transaction*/

SELECT
    @version = '7.0',
    @version_date = '20270101';


IF @help = 1
BEGIN
    /*
    Introduction
    */
    SELECT
        introduction =
           'hi, i''m sp_PressureDetector!' UNION ALL
    SELECT 'you got me from https://code.erikdarling.com' UNION ALL
    SELECT 'i''m a lightweight tool for monitoring cpu and memory pressure' UNION ALL
    SELECT 'i''ll tell you: ' UNION ALL
    SELECT ' * what''s currently consuming memory on your server' UNION ALL
    SELECT ' * wait stats relevant to cpu, memory, and disk pressure, along with query performance' UNION ALL
    SELECT ' * how many worker threads and how much memory you have available' UNION ALL
    SELECT ' * running queries that are using cpu and memory' UNION ALL
    SELECT 'from https://erikdarling.com';

    /*
    Parameters
    */
    SELECT
        parameter_name =
            ap.name,
        data_type = t.name,
        description =
            CASE
                ap.name
                WHEN N'@what_to_check' THEN N'areas to check for pressure'
                WHEN N'@skip_queries' THEN N'if you want to skip looking at running queries'
                WHEN N'@skip_plan_xml' THEN N'if you want to skip getting plan XML'
                WHEN N'@minimum_disk_latency_ms' THEN N'low bound for reporting disk latency'
                WHEN N'@cpu_utilization_threshold' THEN N'low bound for reporting high cpu utilization'
                WHEN N'@skip_waits' THEN N'skips waits when you do not need them on every run'
                WHEN N'@skip_perfmon' THEN N'skips perfmon counters when you do not need them on every run'
                WHEN N'@sample_seconds' THEN N'take a sample of your server''s metrics'
                WHEN N'@log_to_table' THEN N'enable logging to permanent tables instead of returning results'
                WHEN N'@log_database_name' THEN N'database to store logging tables'
                WHEN N'@log_schema_name' THEN N'schema to store logging tables'
                WHEN N'@log_table_name_prefix' THEN N'prefix for all logging tables'
                WHEN N'@log_retention_days' THEN N'how many days of data to retain'
                WHEN N'@help' THEN N'how you got here'
                WHEN N'@troubleshoot_blocking' THEN N'show blocking chains instead of pressure analysis; @log_to_table, @sample_seconds and @what_to_check are ignored'
                WHEN N'@debug' THEN N'prints dynamic sql, displays parameter and variable values, and table contents'
                WHEN N'@version' THEN N'OUTPUT; for support'
                WHEN N'@version_date' THEN N'OUTPUT; for support'
            END,
        valid_inputs =
            CASE
                ap.name
                WHEN N'@what_to_check' THEN N'"all", "cpu", and "memory"'
                WHEN N'@skip_queries' THEN N'0 or 1'
                WHEN N'@skip_plan_xml' THEN N'0 or 1'
                WHEN N'@minimum_disk_latency_ms' THEN N'a reasonable number of milliseconds for disk latency'
                WHEN N'@cpu_utilization_threshold' THEN N'a reasonable cpu utilization percentage'
                WHEN N'@skip_waits' THEN N'0 or 1'
                WHEN N'@skip_perfmon' THEN N'0 or 1'
                WHEN N'@sample_seconds' THEN N'a valid tinyint: 0-255'
                WHEN N'@log_to_table' THEN N'0 or 1'
                WHEN N'@log_database_name' THEN N'any valid database name'
                WHEN N'@log_schema_name' THEN N'any valid schema name'
                WHEN N'@log_table_name_prefix' THEN N'any valid identifier, 112 characters or fewer'
                WHEN N'@log_retention_days' THEN N'a positive integer, or 0 to keep logs indefinitely; a negative number counts as its positive value'
                WHEN N'@help' THEN N'0 or 1'
                WHEN N'@troubleshoot_blocking' THEN N'0 or 1'
                WHEN N'@debug' THEN N'0 or 1'
                WHEN N'@version' THEN N'none'
                WHEN N'@version_date' THEN N'none'
            END,
        defaults =
            CASE
                ap.name
                WHEN N'@what_to_check' THEN N'all'
                WHEN N'@skip_queries' THEN N'0'
                WHEN N'@skip_plan_xml' THEN N'0'
                WHEN N'@minimum_disk_latency_ms' THEN N'100'
                WHEN N'@cpu_utilization_threshold' THEN N'50'
                WHEN N'@skip_waits' THEN N'0'
                WHEN N'@skip_perfmon' THEN N'0'
                WHEN N'@sample_seconds' THEN N'0'
                WHEN N'@log_to_table' THEN N'0'
                WHEN N'@log_database_name' THEN N'NULL (current database)'
                WHEN N'@log_schema_name' THEN N'NULL (dbo)'
                WHEN N'@log_table_name_prefix' THEN N'PressureDetector'
                WHEN N'@log_retention_days' THEN N'30'
                WHEN N'@help' THEN N'0'
                WHEN N'@troubleshoot_blocking' THEN N'0'
                WHEN N'@debug' THEN N'0'
                WHEN N'@version' THEN N'none; OUTPUT'
                WHEN N'@version_date' THEN N'none; OUTPUT'
            END
    FROM sys.all_parameters AS ap
    JOIN sys.all_objects AS o
      ON ap.object_id = o.object_id
    JOIN sys.types AS t
      ON  ap.system_type_id = t.system_type_id
      AND ap.user_type_id = t.user_type_id
    WHERE o.name = N'sp_PressureDetector'
    ORDER BY
        ap.parameter_id
    OPTION(MAXDOP 1, RECOMPILE);

    SELECT
        mit_license_yo =
           'i am MIT licensed, so like, do whatever'

    UNION ALL

    SELECT
        mit_license_yo =
            'see printed messages for full license';

    RAISERROR('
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
END; /*End help section*/

/*
Half of a surrogate pair (half an emoji), found under a binary collation.
Set before the GOTO: the main path and the blocking path both use these.
*/
DECLARE
    @surrogate_any nvarchar(10) =
        N'%[' + CONVERT(nchar(1), 0x00D8) + N'-' + CONVERT(nchar(1), 0xFFDF) + N']%',
    @surrogate_high_unpaired nvarchar(20) =
        N'%[' + CONVERT(nchar(1), 0x00D8) + N'-' + CONVERT(nchar(1), 0xFFDB) + N']' +
        N'[^' + CONVERT(nchar(1), 0x00DC) + N'-' + CONVERT(nchar(1), 0xFFDF) + N']%',
    @surrogate_low_unpaired nvarchar(20) =
        N'%[^' + CONVERT(nchar(1), 0x00D8) + N'-' + CONVERT(nchar(1), 0xFFDB) + N']' +
        N'[' + CONVERT(nchar(1), 0x00DC) + N'-' + CONVERT(nchar(1), 0xFFDF) + N']%',
    @surrogate_high_at_end nvarchar(10) =
        N'%[' + CONVERT(nchar(1), 0x00D8) + N'-' + CONVERT(nchar(1), 0xFFDB) + N']',
    @surrogate_low_at_start nvarchar(10) =
        N'[' + CONVERT(nchar(1), 0x00DC) + N'-' + CONVERT(nchar(1), 0xFFDF) + N']%';

/*
If @troubleshoot_blocking = 1, skip all other analysis and go directly to blocking analysis
*/
IF @troubleshoot_blocking = 1
BEGIN
    GOTO troubleshoot_blocking;
END;

    /*
    Fix parameters and check the values, etc.
    */
    SELECT
        @what_to_check = ISNULL(@what_to_check, 'all'),
        @skip_queries = ISNULL(@skip_queries, 0),
        @skip_plan_xml = ISNULL(@skip_plan_xml, 0),
        @minimum_disk_latency_ms = ISNULL(@minimum_disk_latency_ms, 100),
        @cpu_utilization_threshold = ISNULL(@cpu_utilization_threshold, 50),
        @skip_waits = ISNULL(@skip_waits, 0),
        @skip_perfmon = ISNULL(@skip_perfmon, 0),
        @sample_seconds = ISNULL(@sample_seconds, 0),
        @log_to_table = ISNULL(@log_to_table, 0),
        /* A negative retention is read as its absolute value, so the cleanup still runs */
        @log_retention_days =
            CASE
                WHEN @log_retention_days < 0
                THEN ABS(@log_retention_days)
                ELSE @log_retention_days
            END,
        @troubleshoot_blocking = ISNULL(@troubleshoot_blocking, 0),
        @help = ISNULL(@help, 0),
        @debug = ISNULL(@debug, 0);

    SELECT
        @what_to_check = LOWER(@what_to_check);

    IF @what_to_check NOT IN ('cpu', 'memory', 'all')
    BEGIN
        RAISERROR('@what_to_check was set to %s, setting to all', 0, 1, @what_to_check) WITH NOWAIT;

        SELECT
            @what_to_check = 'all';
    END;

    IF  @log_to_table = 1
    AND @cpu_utilization_threshold > 0
    BEGIN
        IF @debug = 1
        BEGIN
            RAISERROR('Setting @cpu_utilization_threshold to 0 to capture all CPU utilization data when logging to tables', 0, 1) WITH NOWAIT;
        END;
        SELECT
            @cpu_utilization_threshold = 0;
    END;

    IF  @log_to_table = 1
    AND @sample_seconds <> 0
    BEGIN
        IF @debug = 1
        BEGIN
            RAISERROR('Logging to tables is not compatible with @sample_seconds. Using @sample_seconds = 0', 0, 1) WITH NOWAIT;
        END;
        SELECT
            @sample_seconds = 0;
    END;

    IF   @log_to_table = 1
    AND @what_to_check <> 'all'
    BEGIN
        IF @debug = 1
        BEGIN
            RAISERROR('@what_to_check was set to %s, setting to all when logging to tables', 0, 1, @what_to_check) WITH NOWAIT;
        END;
        SELECT
            @what_to_check = 'all';
    END;

    IF   @log_to_table = 1
    AND
    (
           @skip_queries = 1
        OR @skip_plan_xml = 1
        OR @skip_waits = 1
        OR @skip_perfmon = 1
    )
    BEGIN
        IF @debug = 1
        BEGIN
            RAISERROR('reverting skip options for table logging', 0, 1, @what_to_check) WITH NOWAIT;
        END;
        SELECT
            @skip_queries = 0,
            @skip_plan_xml = 0,
            @skip_waits = 0,
            @skip_perfmon = 0;
    END;

    /*
    Declarations of Variablependence
    */
    IF @debug = 1
    BEGIN
        RAISERROR('Declaring variables and temporary tables', 0, 1) WITH NOWAIT;
    END;

    DECLARE
        @azure bit =
            CASE
                WHEN
                    CONVERT
                    (
                        integer,
                        SERVERPROPERTY('EngineEdition')
                    ) = 5
                THEN CONVERT(bit, 'true')
                ELSE CONVERT(bit, 'false')
            END,
        @pool_sql nvarchar(max) = N'',
        @pages_kb bit =
            CASE
                WHEN
                (
                    SELECT
                        COUNT_BIG(*)
                    FROM sys.all_columns AS ac
                    WHERE ac.object_id = OBJECT_ID(N'sys.dm_os_memory_clerks')
                    AND   ac.name = N'pages_kb'
                ) = 1
                THEN CONVERT(bit, 'true')
                ELSE CONVERT(bit, 'false')
            END,
        @mem_sql nvarchar(max) = N'',
        @helpful_new_columns bit =
            CASE
                WHEN
                (
                    SELECT
                        COUNT_BIG(*)
                    FROM sys.all_columns AS ac
                    WHERE ac.object_id = OBJECT_ID(N'sys.dm_exec_query_memory_grants')
                    AND   ac.name IN
                          (
                              N'reserved_worker_count',
                              N'used_worker_count'
                          )
                ) = 2
                THEN CONVERT(bit, 'true')
                ELSE CONVERT(bit, 'false')
            END,
        @cpu_sql nvarchar(max) = N'',
        @cool_new_columns bit =
            CASE
                WHEN
                (
                    SELECT
                        COUNT_BIG(*)
                    FROM sys.all_columns AS ac
                    WHERE ac.object_id = OBJECT_ID(N'sys.dm_exec_requests')
                    AND ac.name IN
                        (
                            N'dop',
                            N'parallel_worker_count'
                        )
                ) = 2
                THEN CONVERT(bit, 'true')
                ELSE CONVERT(bit, 'false')
            END,
        @reserved_worker_count_out varchar(10) = '0',
        @reserved_worker_count nvarchar(max) = N'
SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

SELECT
    @reserved_worker_count_out =
        SUM(ISNULL(deqmg.reserved_worker_count, 0))
FROM sys.dm_exec_query_memory_grants AS deqmg
OPTION(MAXDOP 1, RECOMPILE);
            ',
        @cpu_details nvarchar(max) = N'',
        @cpu_details_output xml = N'',
        @cpu_details_columns nvarchar(max) = N'',
        @cpu_details_select nvarchar(max) = N'
SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

SELECT
    @cpu_details_output =
        (
            SELECT
                offline_cpus =
                    (SELECT COUNT_BIG(*) FROM sys.dm_os_schedulers dos WHERE dos.is_online = 0),
',
        @cpu_details_from nvarchar(max) = N'
            FROM sys.dm_os_sys_info AS osi
            FOR XML
                PATH(''cpu_details''),
                TYPE
        )
OPTION(MAXDOP 1, RECOMPILE);',
        @database_size_out nvarchar(max) = N'',
        @database_size_out_gb nvarchar(10) = '0',
        @total_physical_memory_gb bigint,
        @cpu_utilization xml = N'',
        /*
        A second, separate CPU signal: the box saturated by processes
        OTHER than SQL Server. The panel already computes it, but only
        ever filtered on SQL's own utilization, so a machine pegged by a
        different instance / AV / backup agent reported "no significant
        CPU usage" while SQL was being scheduled off the CPU. Reported
        alongside the SQL-CPU number, not folded into it.
        */
        @cpu_utilization_external xml = N'',
        @pd_catch_msg nvarchar(2048),
        @pd_catch_number integer,
        @list_sql nvarchar(max) = N'',
        @unread_statements bigint,
        @low_memory xml = N'',
        @health_history bit =
            CASE
                WHEN OBJECT_ID('sys.dm_os_memory_health_history') IS NOT NULL
                THEN CONVERT(bit, 'true')
                ELSE CONVERT(bit, 'false')
            END,
        @health_history_xml xml,
        @disk_check nvarchar(max) = N'',
        @live_plans bit =
            CASE
                WHEN OBJECT_ID('sys.dm_exec_query_statistics_xml') IS NOT NULL
                THEN CONVERT(bit, 'true')
                ELSE CONVERT(bit, 'false')
            END,
        @waitfor varchar(20) =
            CONVERT
            (
                nvarchar(20),
                DATEADD
                (
                    SECOND,
                    @sample_seconds,
                    '19000101'
                 ),
                 114
            ),
        @pass tinyint =
            CASE @sample_seconds
                 WHEN 0
                 THEN 1
                 ELSE 0
            END,
        @prefix sysname =
        ISNULL
        (
            (
                SELECT TOP (1)
                    SUBSTRING
                    (
                        dopc.object_name,
                        1,
                        CHARINDEX(N':', dopc.object_name)
                    )
                FROM sys.dm_os_performance_counters AS dopc
            ) +
            N'%',
            N'%'
        ),
        @memory_grant_cap xml,
        @cache_xml xml,
        @cache_sql nvarchar(max) = N'',
        @resource_semaphores nvarchar(max) = N'',
        @cpu_threads nvarchar(max) = N'',
        /*Log to table stuff*/
        /*
        nvarchar(1024), not sysname: these hold fully-qualified,
        QUOTENAME'd three-part names. sysname is 128 chars, so a
        long-but-legal database/schema/prefix silently truncated the
        name and the CREATE TABLE then failed partway through setup,
        after some of the nine tables already existed.
        */
        @log_table_waits nvarchar(1024),
        @log_table_file_metrics nvarchar(1024),
        @log_table_perfmon nvarchar(1024),
        @log_table_memory nvarchar(1024),
        @log_table_cpu nvarchar(1024),
        @log_table_memory_consumers nvarchar(1024),
        @log_table_memory_queries nvarchar(1024),
        @log_table_cpu_queries nvarchar(1024),
        @log_table_cpu_events nvarchar(1024),
        @cleanup_date datetime2(7),
        @max_sample_time datetime,
        @check_sql nvarchar(max) = N'',
        @create_sql nvarchar(max) = N'',
        @insert_sql nvarchar(max) = N'',
        @delete_sql nvarchar(max) = N'',
        @log_database_schema nvarchar(1024),
        @print_position integer,
        @history_sql nvarchar(max),
        @history_level integer,
        @history_tempdb_level integer,
        @history_note nvarchar(4000),
        @history_rows_xml xml;

    /* Validate logging parameters */
    IF @log_to_table = 1
    BEGIN

        SELECT
            /* Default database name to current database if not specified */
            @log_database_name = ISNULL(@log_database_name, DB_NAME()),
            /* Default schema name to dbo if not specified */
            @log_schema_name = ISNULL(@log_schema_name, N'dbo'),
            /*
            Default the prefix too: it is the one log identifier that
            QUOTENAME touches unguarded, and a NULL prefix (say, an
            automation variable that resolves to NULL) nulls every
            CREATE / INSERT / DELETE command string, which sp_executesql
            runs as a silent no-op. In logging mode every result set is
            suppressed, so nothing would announce that no tables were
            created and nothing was logged.
            */
            @log_table_name_prefix = ISNULL(@log_table_name_prefix, N'PressureDetector');

        /*
        Cap the prefix so prefix + the longest suffix (_MemoryConsumers,
        16 chars) still fits a 128-char identifier. Past that, QUOTENAME
        returns NULL for the long leaves and the run half-creates its
        tables before failing - fail loudly up front instead. DATALENGTH
        so trailing spaces cannot slip past the limit.
        */
        IF DATALENGTH(@log_table_name_prefix) / 2 > 112
        BEGIN
            RAISERROR(N'@log_table_name_prefix is limited to 112 characters so the longest table suffix (_MemoryConsumers) still fits in an identifier. Logging will be disabled.', 11, 1) WITH NOWAIT;
            RETURN;
        END;

        /* Validate database exists */
        IF NOT EXISTS
        (
            SELECT
                1/0
            FROM sys.databases AS d
            WHERE d.name = @log_database_name
        )
        BEGIN
            RAISERROR('The specified logging database %s does not exist. Logging will be disabled.', 11, 1, @log_database_name) WITH NOWAIT;
            RETURN;
        END;

        SELECT
            @log_database_schema =
                QUOTENAME(@log_database_name) +
                N'.' +
                QUOTENAME(@log_schema_name) +
                N'.';

        /* Generate fully qualified table names */
        SELECT
            @log_table_waits =
                @log_database_schema +
                QUOTENAME(@log_table_name_prefix + N'_Waits'),
            @log_table_file_metrics =
                @log_database_schema +
                QUOTENAME(@log_table_name_prefix + N'_FileMetrics'),
            @log_table_perfmon =
                @log_database_schema +
                QUOTENAME(@log_table_name_prefix + N'_Perfmon'),
            @log_table_memory =
                @log_database_schema +
                QUOTENAME(@log_table_name_prefix + N'_Memory'),
            @log_table_cpu =
                @log_database_schema +
                QUOTENAME(@log_table_name_prefix + N'_CPU'),
            @log_table_memory_consumers =
                @log_database_schema +
                QUOTENAME(@log_table_name_prefix + N'_MemoryConsumers'),
            @log_table_memory_queries =
                @log_database_schema +
                QUOTENAME(@log_table_name_prefix + N'_MemoryQueries'),
            @log_table_cpu_queries =
                @log_database_schema +
                QUOTENAME(@log_table_name_prefix + N'_CPUQueries'),
            @log_table_cpu_events =
                @log_database_schema +
                QUOTENAME(@log_table_name_prefix + N'_CPUEvents');

        /*
        A table with the name of a log table can be somebody else's. Check the
        columns of every existing one before the first change, and stop if one
        is not a log table. Columns that a later version added are not in the
        lists: the upgrade steps below add them.
        */
        DECLARE
            @not_a_log_table sysname;

        SET @check_sql = CONVERT(nvarchar(max), N'') + N'
            WITH
                layouts AS
            (
                SELECT
                    l.table_suffix,
                    l.column_list
                FROM
                (
                    VALUES
                        (
                            N''_Waits'',
                            N'',collection_time,wait_type,description,hours_wait_time,avg_ms_per_wait,'' +
                            N''percent_signal_waits,waiting_tasks_count,''
                        ),
                        (
                            N''_FileMetrics'',
                            N'',collection_time,drive,database_name,database_file_details,file_size_gb,'' +
                            N''total_gb_read,total_mb_read,total_read_count,avg_read_stall_ms,total_gb_written,'' +
                            N''total_mb_written,total_write_count,avg_write_stall_ms,io_stall_read_ms,'' +
                            N''io_stall_write_ms,''
                        ),
                        (
                            N''_Perfmon'',
                            N'',collection_time,object_name,counter_name,counter_name_clean,instance_name,'' +
                            N''cntr_value,cntr_type,''
                        ),
                        (
                            N''_Memory'',
                            N'',collection_time,resource_semaphore_id,total_database_size_gb,'' +
                            N''total_physical_memory_gb,max_server_memory_gb,memory_model,target_memory_gb,'' +
                            N''max_target_memory_gb,total_memory_gb,available_memory_gb,granted_memory_gb,'' +
                            N''used_memory_gb,grantee_count,waiter_count,timeout_error_count,forced_grant_count,'' +
                            N''total_reduced_memory_grant_count,pool_id,''
                        ),
                        (
                            N''_CPU'',
                            N'',collection_time,total_threads,used_threads,available_threads,reserved_worker_count,'' +
                            N''threads_waiting_for_cpu,requests_waiting_for_threads,current_workers,'' +
                            N''total_active_request_count,total_queued_request_count,total_blocked_task_count,'' +
                            N''total_active_parallel_thread_count,avg_runnable_tasks_count,high_runnable_percent,''
                        ),
                        (
                            N''_MemoryConsumers'',
                            N'',collection_time,memory_source,memory_consumer,memory_consumed_gb,''
                        ),
                        (
                            N''_MemoryQueries'',
                            N'',collection_time,session_id,database_name,duration,request_time,grant_time,'' +
                            N''wait_time_seconds,requested_memory_gb,granted_memory_gb,used_memory_gb,'' +
                            N''max_used_memory_gb,ideal_memory_gb,required_memory_gb,queue_id,wait_order,'' +
                            N''is_next_candidate,wait_type,wait_duration_seconds,dop,reserved_worker_count,'' +
                            N''used_worker_count,plan_handle,sql_text,query_plan_xml,''
                        ),
                        (
                            N''_CPUQueries'',
                            N'',collection_time,session_id,database_name,duration,status,blocking_session_id,'' +
                            N''wait_type,wait_time_ms,wait_resource,cpu_time_ms,total_elapsed_time_ms,reads,'' +
                            N''writes,logical_reads,granted_query_memory_gb,transaction_isolation_level,dop,'' +
                            N''parallel_worker_count,plan_handle,sql_text,query_plan_xml,''
                        ),
                        (
                            N''_CPUEvents'',
                            N'',collection_time,sample_time,sqlserver_cpu_utilization,other_process_cpu_utilization,'' +
                            N''total_cpu_utilization,''
                        )
                ) AS l (table_suffix, column_list)
            )
            SELECT TOP (1)
                @not_a_log_table = t.name
            FROM ' + QUOTENAME(@log_database_name) + N'.sys.tables AS t
            JOIN ' + QUOTENAME(@log_database_name) + N'.sys.schemas AS s
              ON s.schema_id = t.schema_id
            WHERE s.name = @schema_name
            AND   EXISTS
            (
                SELECT
                    1/0
                FROM layouts AS l
                WHERE t.name = @table_name + l.table_suffix
            )
            AND   NOT EXISTS
            (
                SELECT
                    1/0
                FROM layouts AS l
                WHERE t.name = @table_name + l.table_suffix
                /* every name in the list is a column of the table */
                AND   LEN(l.column_list) - LEN(REPLACE(l.column_list, N'','', N'''')) - 1 =
                (
                    SELECT
                        COUNT_BIG(*)
                    FROM ' + QUOTENAME(@log_database_name) + N'.sys.columns AS c
                    WHERE c.object_id = t.object_id
                    AND   CHARINDEX(N'','' + c.name + N'','', l.column_list) > 0
                )
            )
            ORDER BY
                t.name;';

        EXECUTE sys.sp_executesql
            @check_sql,
          N'@schema_name sysname,
            @table_name sysname,
            @not_a_log_table sysname OUTPUT',
            @log_schema_name,
            @log_table_name_prefix,
            @not_a_log_table OUTPUT;

        IF @not_a_log_table IS NOT NULL
        BEGIN
            RAISERROR(N'%s%s does not have the columns of a sp_PressureDetector log table, so nothing was changed or logged. Rename that table, or use another @log_table_name_prefix or @log_schema_name.', 11, 1, @log_database_schema, @not_a_log_table) WITH NOWAIT;
            RETURN;
        END;

        /* Check if schema exists and create it if needed */
        SET @check_sql = N'
            IF NOT EXISTS
            (
                SELECT
                    1/0
                FROM ' + QUOTENAME(@log_database_name) + N'.sys.schemas AS s
                WHERE s.name = @schema_name
            )
            BEGIN
                DECLARE
                    @create_schema_sql nvarchar(max) = N''CREATE SCHEMA '' + QUOTENAME(@schema_name);

                EXECUTE ' + QUOTENAME(@log_database_name) + N'.sys.sp_executesql @create_schema_sql;
                IF @debug = 1 BEGIN RAISERROR(''Created schema %s in database %s for logging.'', 0, 1, @schema_name, @db_name) WITH NOWAIT; END;
            END';

        EXECUTE sys.sp_executesql
            @check_sql,
          N'@schema_name sysname,
            @db_name sysname,
            @debug bit',
            @log_schema_name,
            @log_database_name,
            @debug;

        SET @create_sql = N'
            IF NOT EXISTS
            (
                SELECT
                    1/0
                FROM ' + QUOTENAME(@log_database_name) + N'.sys.tables AS t
                JOIN ' + QUOTENAME(@log_database_name) + N'.sys.schemas AS s
                  ON t.schema_id = s.schema_id
                WHERE t.name = @table_name + N''_Waits''
                AND   s.name = @schema_name
            )
            BEGIN
                CREATE TABLE ' + @log_table_waits + N'
                (
                    id bigint IDENTITY,
                    collection_time datetime2(7) NOT NULL DEFAULT SYSDATETIME(),
                    server_hours_uptime integer NULL,
                    server_hours_cpu_time decimal(38,2) NULL,
                    wait_type nvarchar(60) NOT NULL,
                    description nvarchar(60) NULL,
                    hours_wait_time decimal(38,2) NULL,
                    avg_ms_per_wait decimal(38,2) NULL,
                    max_wait_time_ms bigint NULL,
                    percent_signal_waits decimal(38,2) NULL,
                    waiting_tasks_count bigint NULL,
                    PRIMARY KEY CLUSTERED (collection_time, id)
                );
                IF @debug = 1 BEGIN RAISERROR(''Created table %s for wait stats logging.'', 0, 1, ''' + REPLACE(@log_table_waits, N'''', N'''''') + N''') WITH NOWAIT; END;
            END';

        EXECUTE sys.sp_executesql
            @create_sql,
          N'@schema_name sysname,
            @table_name sysname,
            @debug bit',
            @log_schema_name,
            @log_table_name_prefix,
            @debug;

        /*
        Upgrade path: _Waits tables created before max_wait_time_ms
        existed need the column added, or the insert below fails
        */
        SET @create_sql = N'
            IF NOT EXISTS
            (
                SELECT
                    1/0
                FROM ' + QUOTENAME(@log_database_name) + N'.sys.columns AS c
                JOIN ' + QUOTENAME(@log_database_name) + N'.sys.tables AS t
                  ON c.object_id = t.object_id
                JOIN ' + QUOTENAME(@log_database_name) + N'.sys.schemas AS s
                  ON t.schema_id = s.schema_id
                WHERE t.name = @table_name + N''_Waits''
                AND   s.name = @schema_name
                AND   c.name = N''max_wait_time_ms''
            )
            BEGIN
                ALTER TABLE ' + @log_table_waits + N' ADD max_wait_time_ms bigint NULL;
                IF @debug = 1 BEGIN RAISERROR(''Added max_wait_time_ms column to %s for wait stats logging.'', 0, 1, ''' + REPLACE(@log_table_waits, N'''', N'''''') + N''') WITH NOWAIT; END;
            END';

        EXECUTE sys.sp_executesql
            @create_sql,
          N'@schema_name sysname,
            @table_name sysname,
            @debug bit',
            @log_schema_name,
            @log_table_name_prefix,
            @debug;

        /*
        Upgrade path: _Waits tables created before the server_hours_uptime and
        server_hours_cpu_time columns (they were hours_uptime and hours_cpu_time)
        need the new columns added, or the insert below fails
        */
        SET @create_sql = CONVERT(nvarchar(max), N'') + N'
            IF NOT EXISTS
            (
                SELECT
                    1/0
                FROM ' + QUOTENAME(@log_database_name) + N'.sys.columns AS c
                JOIN ' + QUOTENAME(@log_database_name) + N'.sys.tables AS t
                  ON c.object_id = t.object_id
                JOIN ' + QUOTENAME(@log_database_name) + N'.sys.schemas AS s
                  ON t.schema_id = s.schema_id
                WHERE t.name = @table_name + N''_Waits''
                AND   s.name = @schema_name
                AND   c.name = N''server_hours_uptime''
            )
            BEGIN
                ALTER TABLE ' + @log_table_waits + N' ADD server_hours_uptime integer NULL;
                IF @debug = 1 BEGIN RAISERROR(''Added server_hours_uptime column to %s for wait stats logging.'', 0, 1, ''' + REPLACE(@log_table_waits, N'''', N'''''') + N''') WITH NOWAIT; END;
            END;
            IF NOT EXISTS
            (
                SELECT
                    1/0
                FROM ' + QUOTENAME(@log_database_name) + N'.sys.columns AS c
                JOIN ' + QUOTENAME(@log_database_name) + N'.sys.tables AS t
                  ON c.object_id = t.object_id
                JOIN ' + QUOTENAME(@log_database_name) + N'.sys.schemas AS s
                  ON t.schema_id = s.schema_id
                WHERE t.name = @table_name + N''_Waits''
                AND   s.name = @schema_name
                AND   c.name = N''server_hours_cpu_time''
            )
            BEGIN
                ALTER TABLE ' + @log_table_waits + N' ADD server_hours_cpu_time decimal(38,2) NULL;
                IF @debug = 1 BEGIN RAISERROR(''Added server_hours_cpu_time column to %s for wait stats logging.'', 0, 1, ''' + REPLACE(@log_table_waits, N'''', N'''''') + N''') WITH NOWAIT; END;
            END;';

        EXECUTE sys.sp_executesql
            @create_sql,
          N'@schema_name sysname,
            @table_name sysname,
            @debug bit',
            @log_schema_name,
            @log_table_name_prefix,
            @debug;

        SET @create_sql = N'
            IF NOT EXISTS
            (
                SELECT
                    1/0
                FROM ' + QUOTENAME(@log_database_name) + N'.sys.tables AS t
                JOIN ' + QUOTENAME(@log_database_name) + N'.sys.schemas AS s
                  ON t.schema_id = s.schema_id
                WHERE t.name = @table_name + N''_FileMetrics''
                AND   s.name = @schema_name
            )
            BEGIN
                CREATE TABLE ' + @log_table_file_metrics + N'
                (
                    id bigint IDENTITY,
                    collection_time datetime2(7) NOT NULL DEFAULT SYSDATETIME(),
                    server_hours_uptime integer NULL,
                    drive nvarchar(255) NOT NULL,
                    database_name nvarchar(128) NOT NULL,
                    database_file_details nvarchar(1000) NULL,
                    file_size_gb decimal(38,2) NULL,
                    total_gb_read decimal(38,2) NULL,
                    total_mb_read decimal(38,2) NULL,
                    total_read_count bigint NULL,
                    avg_read_stall_ms decimal(38,2) NULL,
                    avg_read_kb decimal(38,2) NULL,
                    total_gb_written decimal(38,2) NULL,
                    total_mb_written decimal(38,2) NULL,
                    total_write_count bigint NULL,
                    avg_write_stall_ms decimal(38,2) NULL,
                    avg_write_kb decimal(38,2) NULL,
                    num_of_bytes_read bigint NULL,
                    num_of_bytes_written bigint NULL,
                    io_stall_read_ms bigint NULL,
                    io_stall_write_ms bigint NULL,
                    PRIMARY KEY CLUSTERED (collection_time, id)
                );
                IF @debug = 1 BEGIN RAISERROR(''Created table %s for file metrics logging.'', 0, 1, ''' + REPLACE(@log_table_file_metrics, N'''', N'''''') + N''') WITH NOWAIT; END;
            END';

        EXECUTE sys.sp_executesql
            @create_sql,
          N'@schema_name sysname,
            @table_name sysname,
            @debug bit',
            @log_schema_name,
            @log_table_name_prefix,
            @debug;

        /*
        Upgrade path: _FileMetrics tables created before these columns existed
        need them added, or the insert below fails.
        The statement is longer than 4000 characters, so the concatenation
        starts from nvarchar(max) to keep it from being truncated
        */
        SET @create_sql = CONVERT(nvarchar(max), N'') + N'
            IF NOT EXISTS
            (
                SELECT
                    1/0
                FROM ' + QUOTENAME(@log_database_name) + N'.sys.columns AS c
                JOIN ' + QUOTENAME(@log_database_name) + N'.sys.tables AS t
                  ON c.object_id = t.object_id
                JOIN ' + QUOTENAME(@log_database_name) + N'.sys.schemas AS s
                  ON t.schema_id = s.schema_id
                WHERE t.name = @table_name + N''_FileMetrics''
                AND   s.name = @schema_name
                AND   c.name = N''server_hours_uptime''
            )
            BEGIN
                ALTER TABLE ' + @log_table_file_metrics + N' ADD server_hours_uptime integer NULL;
                IF @debug = 1 BEGIN RAISERROR(''Added server_hours_uptime column to %s for file metrics logging.'', 0, 1, ''' + REPLACE(@log_table_file_metrics, N'''', N'''''') + N''') WITH NOWAIT; END;
            END;
            IF NOT EXISTS
            (
                SELECT
                    1/0
                FROM ' + QUOTENAME(@log_database_name) + N'.sys.columns AS c
                JOIN ' + QUOTENAME(@log_database_name) + N'.sys.tables AS t
                  ON c.object_id = t.object_id
                JOIN ' + QUOTENAME(@log_database_name) + N'.sys.schemas AS s
                  ON t.schema_id = s.schema_id
                WHERE t.name = @table_name + N''_FileMetrics''
                AND   s.name = @schema_name
                AND   c.name = N''avg_read_kb''
            )
            BEGIN
                ALTER TABLE ' + @log_table_file_metrics + N' ADD avg_read_kb decimal(38,2) NULL;
                IF @debug = 1 BEGIN RAISERROR(''Added avg_read_kb column to %s for file metrics logging.'', 0, 1, ''' + REPLACE(@log_table_file_metrics, N'''', N'''''') + N''') WITH NOWAIT; END;
            END;
            IF NOT EXISTS
            (
                SELECT
                    1/0
                FROM ' + QUOTENAME(@log_database_name) + N'.sys.columns AS c
                JOIN ' + QUOTENAME(@log_database_name) + N'.sys.tables AS t
                  ON c.object_id = t.object_id
                JOIN ' + QUOTENAME(@log_database_name) + N'.sys.schemas AS s
                  ON t.schema_id = s.schema_id
                WHERE t.name = @table_name + N''_FileMetrics''
                AND   s.name = @schema_name
                AND   c.name = N''avg_write_kb''
            )
            BEGIN
                ALTER TABLE ' + @log_table_file_metrics + N' ADD avg_write_kb decimal(38,2) NULL;
                IF @debug = 1 BEGIN RAISERROR(''Added avg_write_kb column to %s for file metrics logging.'', 0, 1, ''' + REPLACE(@log_table_file_metrics, N'''', N'''''') + N''') WITH NOWAIT; END;
            END;
            IF NOT EXISTS
            (
                SELECT
                    1/0
                FROM ' + QUOTENAME(@log_database_name) + N'.sys.columns AS c
                JOIN ' + QUOTENAME(@log_database_name) + N'.sys.tables AS t
                  ON c.object_id = t.object_id
                JOIN ' + QUOTENAME(@log_database_name) + N'.sys.schemas AS s
                  ON t.schema_id = s.schema_id
                WHERE t.name = @table_name + N''_FileMetrics''
                AND   s.name = @schema_name
                AND   c.name = N''num_of_bytes_read''
            )
            BEGIN
                ALTER TABLE ' + @log_table_file_metrics + N' ADD num_of_bytes_read bigint NULL;
                IF @debug = 1 BEGIN RAISERROR(''Added num_of_bytes_read column to %s for file metrics logging.'', 0, 1, ''' + REPLACE(@log_table_file_metrics, N'''', N'''''') + N''') WITH NOWAIT; END;
            END;
            IF NOT EXISTS
            (
                SELECT
                    1/0
                FROM ' + QUOTENAME(@log_database_name) + N'.sys.columns AS c
                JOIN ' + QUOTENAME(@log_database_name) + N'.sys.tables AS t
                  ON c.object_id = t.object_id
                JOIN ' + QUOTENAME(@log_database_name) + N'.sys.schemas AS s
                  ON t.schema_id = s.schema_id
                WHERE t.name = @table_name + N''_FileMetrics''
                AND   s.name = @schema_name
                AND   c.name = N''num_of_bytes_written''
            )
            BEGIN
                ALTER TABLE ' + @log_table_file_metrics + N' ADD num_of_bytes_written bigint NULL;
                IF @debug = 1 BEGIN RAISERROR(''Added num_of_bytes_written column to %s for file metrics logging.'', 0, 1, ''' + REPLACE(@log_table_file_metrics, N'''', N'''''') + N''') WITH NOWAIT; END;
            END;';

        EXECUTE sys.sp_executesql
            @create_sql,
          N'@schema_name sysname,
            @table_name sysname,
            @debug bit',
            @log_schema_name,
            @log_table_name_prefix,
            @debug;

        SET @create_sql = N'
            IF NOT EXISTS
            (
                SELECT
                    1/0
                FROM ' + QUOTENAME(@log_database_name) + N'.sys.tables AS t
                JOIN ' + QUOTENAME(@log_database_name) + N'.sys.schemas AS s
                  ON t.schema_id = s.schema_id
                WHERE t.name = @table_name + N''_Perfmon''
                AND   s.name = @schema_name
            )
            BEGIN
                CREATE TABLE ' + @log_table_perfmon + N'
                (
                    id bigint IDENTITY,
                    collection_time datetime2(7) NOT NULL DEFAULT SYSDATETIME(),
                    object_name sysname NOT NULL,
                    counter_name sysname NOT NULL,
                    counter_name_clean sysname NULL,
                    instance_name sysname NOT NULL,
                    cntr_value bigint NULL,
                    cntr_type bigint NULL,
                    PRIMARY KEY CLUSTERED (collection_time, id)
                );
                IF @debug = 1 BEGIN RAISERROR(''Created table %s for perfmon logging.'', 0, 1, ''' + REPLACE(@log_table_perfmon, N'''', N'''''') + N''') WITH NOWAIT; END;
            END';

        EXECUTE sys.sp_executesql
            @create_sql,
          N'@schema_name sysname,
            @table_name sysname,
            @debug bit',
            @log_schema_name,
            @log_table_name_prefix,
            @debug;

        SET @create_sql = CONVERT(nvarchar(max), N'') + N'
            IF NOT EXISTS
            (
                SELECT
                    1/0
                FROM ' + QUOTENAME(@log_database_name) + N'.sys.tables AS t
                JOIN ' + QUOTENAME(@log_database_name) + N'.sys.schemas AS s
                  ON t.schema_id = s.schema_id
                WHERE t.name = @table_name + N''_Memory''
                AND   s.name = @schema_name
            )
            BEGIN
                CREATE TABLE ' + @log_table_memory + N'
                (
                    id bigint IDENTITY,
                    collection_time datetime2(7) NOT NULL DEFAULT SYSDATETIME(),
                    resource_semaphore_id integer NOT NULL,
                    total_database_size_gb varchar(20) NULL,
                    total_physical_memory_gb bigint NULL,
                    max_server_memory_gb decimal(19,2) NULL,
                    max_memory_grant_cap xml NULL,
                    memory_model nvarchar(128) NULL,
                    target_memory_gb decimal(38,2) NULL,
                    max_target_memory_gb decimal(38,2) NULL,
                    total_memory_gb decimal(38,2) NULL,
                    available_memory_gb decimal(38,2) NULL,
                    granted_memory_gb decimal(38,2) NULL,
                    used_memory_gb decimal(38,2) NULL,
                    grantee_count integer NULL,
                    waiter_count integer NULL,
                    timeout_error_count integer NULL,
                    forced_grant_count integer NULL,
                    total_reduced_memory_grant_count bigint NULL,
                    pool_id integer NULL,
                    PRIMARY KEY CLUSTERED (collection_time, id)
                );
                IF @debug = 1 BEGIN RAISERROR(''Created table %s for memory logging.'', 0, 1, ''' + REPLACE(@log_table_memory, N'''', N'''''') + N''') WITH NOWAIT; END;
            END;
            IF EXISTS
            (
                SELECT
                    1/0
                FROM ' + QUOTENAME(@log_database_name) + N'.sys.columns AS c
                JOIN ' + QUOTENAME(@log_database_name) + N'.sys.tables AS t
                  ON c.object_id = t.object_id
                JOIN ' + QUOTENAME(@log_database_name) + N'.sys.schemas AS s
                  ON t.schema_id = s.schema_id
                WHERE t.name = @table_name + N''_Memory''
                AND   s.name = @schema_name
                AND   c.name = N''max_server_memory_gb''
                AND   c.system_type_id = 127 /*bigint*/
            )
            BEGIN
                /*A failed ALTER would doom a caller''s transaction, so none is tried in one*/
                IF  @@TRANCOUNT = 0
                AND HAS_PERMS_BY_NAME(N''' + REPLACE(@log_table_memory, N'''', N'''''') + N''', N''OBJECT'', N''ALTER'') = 1
                AND NOT EXISTS
                    (
                        SELECT
                            1/0
                        FROM ' + QUOTENAME(@log_database_name) + N'.sys.index_columns AS ic
                        JOIN ' + QUOTENAME(@log_database_name) + N'.sys.columns AS c
                          ON  c.object_id = ic.object_id
                          AND c.column_id = ic.column_id
                        JOIN ' + QUOTENAME(@log_database_name) + N'.sys.tables AS t
                          ON c.object_id = t.object_id
                        JOIN ' + QUOTENAME(@log_database_name) + N'.sys.schemas AS s
                          ON t.schema_id = s.schema_id
                        WHERE t.name = @table_name + N''_Memory''
                        AND   s.name = @schema_name
                        AND   c.name = N''max_server_memory_gb''
                    )
                AND NOT EXISTS
                    (
                        SELECT
                            1/0
                        FROM ' + QUOTENAME(@log_database_name) + N'.sys.stats_columns AS sc
                        JOIN ' + QUOTENAME(@log_database_name) + N'.sys.stats AS st
                          ON  st.object_id = sc.object_id
                          AND st.stats_id = sc.stats_id
                        JOIN ' + QUOTENAME(@log_database_name) + N'.sys.columns AS c
                          ON  c.object_id = sc.object_id
                          AND c.column_id = sc.column_id
                        JOIN ' + QUOTENAME(@log_database_name) + N'.sys.tables AS t
                          ON c.object_id = t.object_id
                        JOIN ' + QUOTENAME(@log_database_name) + N'.sys.schemas AS s
                          ON t.schema_id = s.schema_id
                        WHERE t.name = @table_name + N''_Memory''
                        AND   s.name = @schema_name
                        AND   c.name = N''max_server_memory_gb''
                        AND   st.user_created = 1
                    )
                BEGIN
                    BEGIN TRY
                        EXECUTE sys.sp_executesql
                            N''ALTER TABLE ' + REPLACE(@log_table_memory, N'''', N'''''') + N' ALTER COLUMN max_server_memory_gb decimal(19,2) NULL;'';
                        IF @debug = 1 BEGIN RAISERROR(''Changed max_server_memory_gb to decimal in %s for memory logging.'', 0, 1, ''' + REPLACE(@log_table_memory, N'''', N'''''') + N''') WITH NOWAIT; END;
                    END TRY
                    BEGIN CATCH
                        /*The message below says it*/
                    END CATCH;
                END;
            END;
            IF EXISTS
            (
                SELECT
                    1/0
                FROM ' + QUOTENAME(@log_database_name) + N'.sys.columns AS c
                JOIN ' + QUOTENAME(@log_database_name) + N'.sys.tables AS t
                  ON c.object_id = t.object_id
                JOIN ' + QUOTENAME(@log_database_name) + N'.sys.schemas AS s
                  ON t.schema_id = s.schema_id
                WHERE t.name = @table_name + N''_Memory''
                AND   s.name = @schema_name
                AND   c.name = N''max_server_memory_gb''
                AND   c.system_type_id = 127 /*bigint*/
            )
            BEGIN
                RAISERROR(''max_server_memory_gb is still bigint in %s and is logged in whole GB: it needs ALTER on the table, no index or statistics on the column, and no open transaction.'', 10, 1, ''' + REPLACE(@log_table_memory, N'''', N'''''') + N''') WITH NOWAIT;
            END;';

        EXECUTE sys.sp_executesql
            @create_sql,
          N'@schema_name sysname,
            @table_name sysname,
            @debug bit',
            @log_schema_name,
            @log_table_name_prefix,
            @debug;

        SET @create_sql = N'
            IF NOT EXISTS
            (
                SELECT
                    1/0
                FROM ' + QUOTENAME(@log_database_name) + N'.sys.tables AS t
                JOIN ' + QUOTENAME(@log_database_name) + N'.sys.schemas AS s
                  ON t.schema_id = s.schema_id
                WHERE t.name = @table_name + N''_CPU''
                AND   s.name = @schema_name
            )
            BEGIN
                CREATE TABLE ' + @log_table_cpu + N'
                (
                    id bigint IDENTITY,
                    collection_time datetime2(7) NOT NULL DEFAULT SYSDATETIME(),
                    total_threads integer NULL,
                    used_threads integer NULL,
                    available_threads integer NULL,
                    reserved_worker_count varchar(10) NULL,
                    threads_waiting_for_cpu integer NULL,
                    requests_waiting_for_threads integer NULL,
                    current_workers integer NULL,
                    total_active_request_count integer NULL,
                    total_queued_request_count integer NULL,
                    total_blocked_task_count integer NULL,
                    total_active_parallel_thread_count integer NULL,
                    avg_runnable_tasks_count float NULL,
                    high_runnable_percent varchar(100) NULL,
                    PRIMARY KEY CLUSTERED (collection_time, id)
                );
                IF @debug = 1 BEGIN RAISERROR(''Created table %s for CPU logging.'', 0, 1, ''' + REPLACE(@log_table_cpu, N'''', N'''''') + N''') WITH NOWAIT; END;
            END';

        EXECUTE sys.sp_executesql
            @create_sql,
          N'@schema_name sysname,
            @table_name sysname,
            @debug bit',
            @log_schema_name,
            @log_table_name_prefix,
            @debug;

        /* Memory Consumers table */
        SET @create_sql = N'
            IF NOT EXISTS
            (
                SELECT
                    1/0
                FROM ' + QUOTENAME(@log_database_name) + N'.sys.tables AS t
                JOIN ' + QUOTENAME(@log_database_name) + N'.sys.schemas AS s
                  ON t.schema_id = s.schema_id
                WHERE t.name = @table_name + N''_MemoryConsumers''
                AND   s.name = @schema_name
            )
            BEGIN
                CREATE TABLE ' + @log_table_memory_consumers + N'
                (
                    id bigint IDENTITY,
                    collection_time datetime2(7) NOT NULL DEFAULT SYSDATETIME(),
                    memory_source nvarchar(128) NOT NULL,
                    memory_consumer nvarchar(128) NOT NULL,
                    memory_consumed_gb decimal(38,2) NULL,
                    PRIMARY KEY CLUSTERED (collection_time, id)
                );
                IF @debug = 1 BEGIN RAISERROR(''Created table %s for memory consumers logging.'', 0, 1, ''' + REPLACE(@log_database_schema + QUOTENAME(@log_table_name_prefix + N'_MemoryConsumers'), N'''', N'''''') + N''') WITH NOWAIT; END;
            END';

        EXECUTE sys.sp_executesql
            @create_sql,
          N'@schema_name sysname,
            @table_name sysname,
            @debug bit',
            @log_schema_name,
            @log_table_name_prefix,
            @debug;

        /* Memory Query Grants table */
        SET @create_sql = CONVERT(nvarchar(max), N'') + N'
            IF NOT EXISTS
            (
                SELECT
                    1/0
                FROM ' + QUOTENAME(@log_database_name) + N'.sys.tables AS t
                JOIN ' + QUOTENAME(@log_database_name) + N'.sys.schemas AS s
                  ON t.schema_id = s.schema_id
                WHERE t.name = @table_name + N''_MemoryQueries''
                AND   s.name = @schema_name
            )
            BEGIN
                CREATE TABLE ' + @log_table_memory_queries + N'
                (
                    id bigint IDENTITY,
                    collection_time datetime2(7) NOT NULL DEFAULT SYSDATETIME(),
                    session_id integer NOT NULL,
                    database_name nvarchar(128) NULL,
                    duration varchar(30) NULL,
                    request_time datetime NULL,
                    grant_time datetime NULL,
                    wait_time_seconds decimal(38,2) NULL,
                    requested_memory_gb decimal(38,2) NULL,
                    granted_memory_gb decimal(38,2) NULL,
                    used_memory_gb decimal(38,2) NULL,
                    max_used_memory_gb decimal(38,2) NULL,
                    ideal_memory_gb decimal(38,2) NULL,
                    required_memory_gb decimal(38,2) NULL,
                    queue_id integer NULL,
                    wait_order integer NULL,
                    is_next_candidate bit NULL,
                    wait_type nvarchar(60) NULL,
                    wait_duration_seconds decimal(38,2) NULL,
                    dop integer NULL,
                    reserved_worker_count integer NULL,
                    used_worker_count integer NULL,
                    plan_handle varbinary(64) NULL,
                    sql_text xml NULL,
                    query_plan_xml xml NULL,
                    live_query_plan xml NULL,
                    PRIMARY KEY CLUSTERED (collection_time, id)
                );
                IF @debug = 1 BEGIN RAISERROR(''Created table %s for memory queries logging.'', 0, 1, ''' + REPLACE(@log_database_schema + QUOTENAME(@log_table_name_prefix + N'_MemoryQueries'), N'''', N'''''') + N''') WITH NOWAIT; END;
            END';

        EXECUTE sys.sp_executesql
            @create_sql,
          N'@schema_name sysname,
            @table_name sysname,
            @debug bit',
            @log_schema_name,
            @log_table_name_prefix,
            @debug;

        /* CPU Queries table */
        SET @create_sql = CONVERT(nvarchar(max), N'') + N'
            IF NOT EXISTS
            (
                SELECT
                    1/0
                FROM ' + QUOTENAME(@log_database_name) + N'.sys.tables AS t
                JOIN ' + QUOTENAME(@log_database_name) + N'.sys.schemas AS s
                  ON t.schema_id = s.schema_id
                WHERE t.name = @table_name + N''_CPUQueries''
                AND   s.name = @schema_name
            )
            BEGIN
                CREATE TABLE ' + @log_table_cpu_queries + N'
                (
                    id bigint IDENTITY,
                    collection_time datetime2(7) NOT NULL DEFAULT SYSDATETIME(),
                    session_id integer NOT NULL,
                    database_name nvarchar(128) NULL,
                    duration varchar(30) NULL,
                    status nvarchar(30) NULL,
                    blocking_session_id integer NULL,
                    wait_type nvarchar(60) NULL,
                    wait_time_ms bigint NULL,
                    wait_resource nvarchar(512) NULL,
                    cpu_time_ms bigint NULL,
                    total_elapsed_time_ms bigint NULL,
                    reads bigint NULL,
                    writes bigint NULL,
                    logical_reads bigint NULL,
                    granted_query_memory_gb decimal(38,2) NULL,
                    transaction_isolation_level sysname NULL,
                    dop integer NULL,
                    parallel_worker_count integer NULL,
                    plan_handle varbinary(64) NULL,
                    sql_text xml NULL,
                    query_plan_xml xml NULL,
                    live_query_plan xml NULL,
                    statement_start_offset integer NULL,
                    statement_end_offset integer NULL,
                    PRIMARY KEY CLUSTERED (collection_time, id)
                );
                IF @debug = 1 BEGIN RAISERROR(''Created table %s for CPU queries logging.'', 0, 1, ''' + REPLACE(@log_database_schema + QUOTENAME(@log_table_name_prefix + N'_CPUQueries'), N'''', N'''''') + N''') WITH NOWAIT; END;
            END';

        EXECUTE sys.sp_executesql
            @create_sql,
          N'@schema_name sysname,
            @table_name sysname,
            @debug bit',
            @log_schema_name,
            @log_table_name_prefix,
            @debug;


        /* CPU Utilization Events table */
        SET @create_sql = CONVERT(nvarchar(max), N'') + N'
            IF NOT EXISTS
            (
                SELECT
                    1/0
                FROM ' + QUOTENAME(@log_database_name) + N'.sys.tables AS t
                JOIN ' + QUOTENAME(@log_database_name) + N'.sys.schemas AS s
                  ON t.schema_id = s.schema_id
                WHERE t.name = @table_name + N''_CPUEvents''
                AND   s.name = @schema_name
            )
            BEGIN
                CREATE TABLE ' + @log_table_cpu_events + N'
                (
                    id bigint IDENTITY,
                    collection_time datetime2(7) NOT NULL DEFAULT SYSDATETIME(),
                    sample_time datetime NULL,
                    sqlserver_cpu_utilization integer NULL,
                    other_process_cpu_utilization integer NULL,
                    total_cpu_utilization integer NULL,
                    sample_time_utc datetime NULL,
                    PRIMARY KEY CLUSTERED (collection_time, id)
                );
                IF @debug = 1 BEGIN RAISERROR(''Created table %s for CPU utilization events logging.'', 0, 1, ''' + REPLACE(@log_database_schema + QUOTENAME(@log_table_name_prefix + N'_CPUEvents'), N'''', N'''''') + N''') WITH NOWAIT; END;
            END;
            IF COL_LENGTH(N''' + REPLACE(@log_table_cpu_events, N'''', N'''''') + N''', N''sample_time_utc'') IS NULL
            BEGIN
                /*A failed ALTER would doom a caller''s transaction, so none is tried in one*/
                IF  @@TRANCOUNT = 0
                AND HAS_PERMS_BY_NAME(N''' + REPLACE(@log_table_cpu_events, N'''', N'''''') + N''', N''OBJECT'', N''ALTER'') = 1
                BEGIN
                    BEGIN TRY
                        EXECUTE sys.sp_executesql
                            N''SET LOCK_TIMEOUT 1000; ALTER TABLE ' + REPLACE(@log_table_cpu_events, N'''', N'''''') + N' ADD sample_time_utc datetime NULL;'';
                        IF @debug = 1 BEGIN RAISERROR(''Added sample_time_utc to %s for CPU utilization events logging.'', 0, 1, ''' + REPLACE(@log_table_cpu_events, N'''', N'''''') + N''') WITH NOWAIT; END;
                    END TRY
                    BEGIN CATCH
                        /*The message below says it*/
                    END CATCH;
                END;
            END;
            IF COL_LENGTH(N''' + REPLACE(@log_table_cpu_events, N'''', N'''''') + N''', N''sample_time_utc'') IS NULL
            BEGIN
                RAISERROR(''sample_time_utc is missing from %s, so samples can be skipped or logged twice when the clock changes: adding it needs ALTER on the table, no open transaction, and no session that has the table locked.'', 10, 1, ''' + REPLACE(@log_table_cpu_events, N'''', N'''''') + N''') WITH NOWAIT;
            END;';

        EXECUTE sys.sp_executesql
            @create_sql,
          N'@schema_name sysname,
            @table_name sysname,
            @debug bit',
            @log_schema_name,
            @log_table_name_prefix,
            @debug;

        /* Handle log retention if specified */
        IF @log_to_table = 1 AND @log_retention_days > 0
        BEGIN
            IF @debug = 1
            BEGIN
                RAISERROR('Cleaning up log tables older than %i days', 0, 1, @log_retention_days) WITH NOWAIT;
            END;

            /*
            More days than the date range holds means keep everything
            */
            SET @cleanup_date =
                CASE
                    WHEN @log_retention_days >
                         DATEDIFF(DAY, CONVERT(datetime2(7), '00010101'), SYSDATETIME())
                    THEN CONVERT(datetime2(7), '00010101')
                    ELSE
                        DATEADD
                        (
                            DAY,
                            -@log_retention_days,
                            SYSDATETIME()
                        )
                END;

            /*
            Clean up each log table.
            With long names the batch is longer than 4000 characters,
            so the concatenation starts from nvarchar(max)
            */
            SET @delete_sql = CONVERT(nvarchar(max), N'') + N'
            DELETE FROM ' + @log_table_waits + '
            WHERE collection_time < @cleanup_date;

            DELETE FROM ' + @log_table_file_metrics + '
            WHERE collection_time < @cleanup_date;

            DELETE FROM ' + @log_table_perfmon + '
            WHERE collection_time < @cleanup_date;

            DELETE FROM ' + @log_table_memory + '
            WHERE collection_time < @cleanup_date;

            DELETE FROM ' + @log_table_cpu + '
            WHERE collection_time < @cleanup_date;

            DELETE FROM ' + @log_table_memory_consumers + '
            WHERE collection_time < @cleanup_date;

            DELETE FROM ' + @log_table_memory_queries + '
            WHERE collection_time < @cleanup_date;

            DELETE FROM ' + @log_table_cpu_queries + '
            WHERE collection_time < @cleanup_date;

            DELETE FROM ' + @log_table_cpu_events + '
            WHERE collection_time < @cleanup_date;';

            IF @debug = 1
            BEGIN
                SET @print_position = 1;

                WHILE @print_position <= DATALENGTH(@delete_sql) / 2
                BEGIN
                    PRINT SUBSTRING(@delete_sql, @print_position, 4000);
                    SET @print_position += 4000;
                END;
            END;

            EXECUTE sys.sp_executesql
                @delete_sql,
              N'@cleanup_date datetime2(7)',
                @cleanup_date;

            IF @debug = 1
            BEGIN
                RAISERROR('Log cleanup complete', 0, 1) WITH NOWAIT;
            END;
        END;

    END; /*End log to tables validation checks here*/

    DECLARE
        @waits table
    (
        server_hours_uptime integer,
        server_hours_cpu_time decimal(38,2),
        wait_type nvarchar(60),
        description nvarchar(60),
        hours_wait_time decimal(38,2),
        avg_ms_per_wait decimal(38,2),
        max_wait_time_ms bigint,
        percent_signal_waits decimal(38,2),
        /* Raw ms values so the sample-mode JOIN can compute
           window-local percent_signal_waits as a proper delta ratio
           rather than averaging the two cumulative snapshot ratios. */
        signal_wait_time_ms bigint,
        wait_time_ms bigint,
        waiting_tasks_count_n bigint,
        sample_time datetime,
        sorting bigint,
        waiting_tasks_count AS
            FORMAT(waiting_tasks_count_n, 'N0')
    );

    DECLARE
        @file_metrics table
    (
        server_hours_uptime integer,
        drive nvarchar(255),
        database_name nvarchar(128),
        database_file_details nvarchar(1000),
        file_size_gb decimal(38,2),
        total_gb_read decimal(38,2),
        total_mb_read decimal(38,2),
        total_read_count bigint,
        avg_read_stall_ms decimal(38,2),
        avg_read_kb decimal(38,2),
        total_gb_written decimal(38,2),
        total_mb_written decimal(38,2),
        total_write_count bigint,
        avg_write_stall_ms decimal(38,2),
        avg_write_kb decimal(38,2),
        num_of_bytes_read bigint,
        num_of_bytes_written bigint,
        io_stall_read_ms bigint,
        io_stall_write_ms bigint,
        sample_time datetime
    );

    DECLARE
        @dm_os_performance_counters table

    (
        sample_time datetime,
        object_name sysname,
        counter_name sysname,
        counter_name_clean sysname,
        instance_name sysname,
        cntr_value bigint,
        cntr_type bigint
    );

    DECLARE
        @threadpool_waits table
    (
        session_id smallint,
        wait_duration_ms bigint,
        threadpool_waits sysname
    );

    /*
    The text and plan of running statements, read one statement at a time.
    An open transaction that altered a procedure holds a lock that these reads
    wait on. A read gives up after 100 milliseconds, and all of them together
    after 5 seconds. What could not be read stays NULL.
    */
    CREATE TABLE
        #pressure_detector_statements
    (
        id integer IDENTITY PRIMARY KEY CLUSTERED,
        query_handle varbinary(64) NOT NULL,
        plan_handle varbinary(64) NULL,
        statement_start_offset integer NULL,
        statement_end_offset integer NULL,
        text nvarchar(max) COLLATE DATABASE_DEFAULT NULL,
        query_plan nvarchar(max) COLLATE DATABASE_DEFAULT NULL,
        dbid integer NULL,
        is_read bit NOT NULL DEFAULT 0,
        is_locked bit NOT NULL DEFAULT 0
    );

    DECLARE
        @read_statements_sql nvarchar(max) = N'
        SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;
        SET LOCK_TIMEOUT 100;

        DECLARE
            @id integer,
            @query_handle varbinary(64),
            @plan_handle varbinary(64),
            @statement_start_offset integer,
            @statement_end_offset integer,
            @text nvarchar(max),
            @query_plan nvarchar(max),
            @dbid integer,
            @is_read bit,
            @give_up_time datetime2(7) = DATEADD(SECOND, 5, SYSUTCDATETIME());

        WHILE SYSUTCDATETIME() < @give_up_time
        BEGIN
            SELECT
                @id = NULL,
                @text = NULL,
                @query_plan = NULL,
                @dbid = NULL,
                @is_read = 0;

            SELECT TOP (1)
                @id = s.id,
                @query_handle = s.query_handle,
                @plan_handle = s.plan_handle,
                @statement_start_offset = s.statement_start_offset,
                @statement_end_offset = s.statement_end_offset
            FROM #pressure_detector_statements AS s
            WHERE s.is_read = 0
            AND   s.is_locked = 0
            ORDER BY
                s.id;

            IF @id IS NULL
            BEGIN
                BREAK;
            END;

            BEGIN TRY
                SELECT
                    @text = dest.text,
                    @dbid = dest.dbid
                FROM sys.dm_exec_sql_text(@query_handle) AS dest;

                IF @plan_handle IS NOT NULL
                BEGIN
                    SELECT
                        @query_plan = deqp.query_plan,
                        @dbid = ISNULL(deqp.dbid, @dbid)
                    FROM sys.dm_exec_text_query_plan
                    (
                        @plan_handle,
                        @statement_start_offset,
                        @statement_end_offset
                    ) AS deqp;
                END;

                SET @is_read = 1;
            END TRY
            BEGIN CATCH
                /* the same text is not tried again for its other statements */
                UPDATE
                    s
                SET
                    s.is_locked = 1
                FROM #pressure_detector_statements AS s
                WHERE s.is_read = 0
                AND
                (
                     s.id = @id
                  OR
                  (
                      s.query_handle = @query_handle
                  AND @text IS NULL
                  )
                );
            END CATCH;

            UPDATE
                s
            SET
                s.text = @text,
                s.query_plan = @query_plan,
                s.dbid = @dbid,
                s.is_read = @is_read
            FROM #pressure_detector_statements AS s
            WHERE s.id = @id;
        END;
        ',
        @read_text_source nvarchar(max) = N'
        (
            SELECT TOP (1)
                s.text,
                s.dbid
            FROM #pressure_detector_statements AS s
            WHERE s.query_handle = ',
        @read_plan_source nvarchar(max) = N'
        (
            SELECT TOP (1)
                s.query_plan,
                s.dbid
            FROM #pressure_detector_statements AS s
            WHERE s.plan_handle = ';

    /*Use a GOTO to avoid writing all the code again*/
    DO_OVER:;

    /*
    Check to see if the DAC is enabled.
    If it's not, give people some helpful information.
    */
    IF
    (
        @what_to_check = 'all'
    AND @pass = 1
    AND @log_to_table = 0
    )
    BEGIN
        IF @debug = 1
        BEGIN
            RAISERROR('Checking DAC status, etc.', 0, 1) WITH NOWAIT;
        END;

        IF
        (
            SELECT
                c.value_in_use
            FROM sys.configurations AS c
            WHERE c.name = N'remote admin connections'
        ) = 0
        /*Amazon RDS does not let anyone change this setting*/
        AND DB_ID(N'rdsadmin') IS NULL
        BEGIN
            SELECT
                message =
                    'This works a lot better on a troublesome server with the DAC enabled',
                command_to_run =
                    'EXECUTE sp_configure ''remote admin connections'', 1; RECONFIGURE;',
                how_to_use_the_dac =
                    'https://bit.ly/RemoteDAC';
        END;

        /*
        See if someone else is using the DAC.
        Return some helpful information if they are.
        */
        IF @azure = 0
        BEGIN
            IF EXISTS
            (
                SELECT
                    1/0
                FROM sys.endpoints AS ep
                JOIN sys.dm_exec_sessions AS ses
                  ON ep.endpoint_id = ses.endpoint_id
                WHERE ep.name = N'Dedicated Admin Connection'
                AND   ses.session_id <> @@SPID
            )
            BEGIN
                SELECT
                    dac_thief =
                       'who stole the dac?',
                    ses.session_id,
                    ses.login_time,
                    ses.host_name,
                    ses.program_name,
                    ses.login_name,
                    ses.nt_domain,
                    ses.nt_user_name,
                    ses.status,
                    ses.last_request_start_time,
                    ses.last_request_end_time
                FROM sys.endpoints AS ep
                JOIN sys.dm_exec_sessions AS ses
                  ON ep.endpoint_id = ses.endpoint_id
                WHERE ep.name = N'Dedicated Admin Connection'
                AND   ses.session_id <> @@SPID
                OPTION(MAXDOP 1, RECOMPILE);
            END;
        END;
    END; /*End DAC section*/

    /*
    Look at wait stats related to performance only
    */
    IF @skip_waits = 0
    BEGIN
        IF @debug = 1
        BEGIN
            RAISERROR('Checking waits stats', 0, 1) WITH NOWAIT;
        END;

        INSERT
            @waits
        (
            server_hours_uptime,
            server_hours_cpu_time,
            wait_type,
            description,
            hours_wait_time,
            avg_ms_per_wait,
            max_wait_time_ms,
            percent_signal_waits,
            signal_wait_time_ms,
            wait_time_ms,
            waiting_tasks_count_n,
            sample_time,
            sorting
        )
        SELECT
            server_hours_uptime =
                (
                    SELECT
                        DATEDIFF
                        (
                            HOUR,
                            osi.sqlserver_start_time,
                            SYSDATETIME()
                        )
                    FROM sys.dm_os_sys_info AS osi
                ),
            server_hours_cpu_time =
                (
                    SELECT
                        CONVERT
                        (
                            decimal(38, 2),
                            SUM(wg.total_cpu_usage_ms) /
                                CASE
                                    WHEN
                                        @sample_seconds > 0
                                        THEN 1
                                        ELSE (1000. * 60. * 60.)
                                    END
                        )
                    FROM sys.dm_resource_governor_workload_groups AS wg
                ),
            dows.wait_type,
            description =
                CASE
                    WHEN dows.wait_type = N'PAGEIOLATCH_SH'
                    THEN N'Selects reading pages from disk into memory'
                    WHEN dows.wait_type = N'PAGEIOLATCH_EX'
                    THEN N'Modifications reading pages from disk into memory'
                    WHEN dows.wait_type = N'RESOURCE_SEMAPHORE'
                    THEN N'Queries waiting to get memory to run'
                    WHEN dows.wait_type = N'RESOURCE_SEMAPHORE_QUERY_COMPILE'
                    THEN N'Queries waiting to get memory to compile'
                    WHEN dows.wait_type = N'CXPACKET'
                    THEN N'Query parallelism'
                    WHEN dows.wait_type = N'CXCONSUMER'
                    THEN N'Query parallelism'
                    WHEN dows.wait_type = N'CXSYNC_PORT'
                    THEN N'Query parallelism'
                    WHEN dows.wait_type = N'CXSYNC_CONSUMER'
                    THEN N'Query parallelism'
                    WHEN dows.wait_type = N'SOS_SCHEDULER_YIELD'
                    THEN N'Query scheduling'
                    WHEN dows.wait_type = N'THREADPOOL'
                    THEN N'Potential worker thread exhaustion'
                    WHEN dows.wait_type = N'RESOURCE_GOVERNOR_IDLE'
                    THEN N'Potential CPU cap waits'
                    WHEN dows.wait_type = N'CMEMTHREAD'
                    THEN N'Tasks waiting on memory objects'
                    WHEN dows.wait_type = N'PAGELATCH_EX'
                    THEN N'Potential tempdb contention'
                    WHEN dows.wait_type = N'PAGELATCH_SH'
                    THEN N'Potential tempdb contention'
                    WHEN dows.wait_type = N'PAGELATCH_UP'
                    THEN N'Potential tempdb contention'
                    WHEN dows.wait_type = N'LATCH_EX'
                    THEN N'Non-page latches: parallel scans, file and heap growth'
                    WHEN dows.wait_type = N'LATCH_SH'
                    THEN N'Non-page latches: parallel scans, file and heap growth'
                    WHEN dows.wait_type LIKE N'LCK%'
                    THEN N'Queries waiting to acquire locks'
                    WHEN dows.wait_type = N'WRITELOG'
                    THEN N'Transaction Log writes'
                    WHEN dows.wait_type = N'LOGBUFFER'
                    THEN N'Transaction Log buffering'
                    WHEN dows.wait_type = N'LOG_RATE_GOVERNOR'
                    THEN N'Azure Transaction Log throttling'
                    WHEN dows.wait_type = N'POOL_LOG_RATE_GOVERNOR'
                    THEN N'Azure Transaction Log throttling'
                    WHEN dows.wait_type = N'SLEEP_TASK'
                    THEN N'Potential Hash spills'
                    WHEN dows.wait_type = N'BPSORT'
                    THEN N'Potential batch mode sort performance issues'
                    WHEN dows.wait_type = N'EXECSYNC'
                    THEN N'Potential eager index spool creation'
                    WHEN dows.wait_type = N'IO_COMPLETION'
                    THEN N'Potential sort spills'
                    WHEN dows.wait_type = N'ASYNC_NETWORK_IO'
                    THEN N'Potential client issues'
                    WHEN dows.wait_type = N'SLEEP_BPOOL_STEAL'
                    THEN N'Potential buffer pool pressure'
                    WHEN dows.wait_type = N'PWAIT_QRY_BPMEMORY'
                    THEN N'Potential batch mode performance issues'
                    WHEN dows.wait_type = N'HTREPARTITION'
                    THEN N'Potential batch mode performance issues'
                    WHEN dows.wait_type = N'HTBUILD'
                    THEN N'Potential batch mode performance issues'
                    WHEN dows.wait_type = N'HTBUILD_AGG'
                    THEN N'Potential batch mode performance issues'
                    WHEN dows.wait_type = N'HTBUILD_JOIN'
                    THEN N'Potential batch mode performance issues'
                    WHEN dows.wait_type = N'HTMEMO'
                    THEN N'Potential batch mode performance issues'
                    WHEN dows.wait_type = N'HTDELETE'
                    THEN N'Potential batch mode performance issues'
                    WHEN dows.wait_type = N'HTDELETE_AGG'
                    THEN N'Potential batch mode performance issues'
                    WHEN dows.wait_type = N'HTDELETE_JOIN'
                    THEN N'Potential batch mode performance issues'
                    WHEN dows.wait_type = N'HTREINIT'
                    THEN N'Potential batch mode performance issues'
                    WHEN dows.wait_type = N'BTREE_INSERT_FLOW_CONTROL'
                    THEN N'Optimize For Sequential Key'
                    WHEN dows.wait_type = N'HADR_SYNC_COMMIT'
                    THEN N'Potential Availability Group Issues'
                    WHEN dows.wait_type = N'HADR_GROUP_COMMIT'
                    THEN N'Potential Availability Group Issues'
                    WHEN dows.wait_type = N'WAIT_ON_SYNC_STATISTICS_REFRESH'
                    THEN N'Waiting on sync stats updates (compilation)'
                    WHEN dows.wait_type = N'IO_QUEUE_LIMIT'
                    THEN N'Azure SQLDB Throttling'
                    WHEN dows.wait_type = N'IO_RETRY'
                    THEN N'I/O Failures retried'
                    WHEN dows.wait_type = N'RESMGR_THROTTLED'
                    THEN N'Azure SQLDB Throttling'
                END,
            hours_wait_time =
                CASE
                    WHEN @sample_seconds > 0
                    THEN dows.wait_time_ms
                    ELSE
                        CONVERT
                        (
                            decimal(38, 2),
                            dows.wait_time_ms / (1000. * 60. * 60.)
                        )
                END,
            avg_ms_per_wait =
                ISNULL
                (
                   CONVERT
                   (
                       decimal(38, 2),
                       dows.wait_time_ms /
                           NULLIF
                           (
                               1.*
                               dows.waiting_tasks_count,
                               0.
                           )
                    ),
                    0.
                ),
            dows.max_wait_time_ms,
            percent_signal_waits =
                CONVERT
                (
                    decimal(38, 2),
                    ISNULL
                    (
                        100.0 * dows.signal_wait_time_ms
                           / NULLIF(dows.wait_time_ms, 0),
                        0.
                    )
                ),
            dows.signal_wait_time_ms,
            dows.wait_time_ms,
            dows.waiting_tasks_count,
            sample_time =
                SYSDATETIME(),
            sorting =
                ROW_NUMBER() OVER
                (
                    ORDER BY
                        dows.wait_time_ms DESC
                )
        FROM sys.dm_os_wait_stats AS dows
        WHERE
        (
          (
                  dows.waiting_tasks_count > -1
              AND dows.wait_type <> N'SLEEP_TASK'
          )
        OR
          (
                 dows.wait_type = N'SLEEP_TASK'
             AND ISNULL(CONVERT(decimal(38, 2), dows.wait_time_ms /
                   NULLIF(1.* dows.waiting_tasks_count, 0.)), 0.) >=
                     CASE WHEN @sample_seconds > 0 THEN 0. ELSE 1000. END
          )
        )
        AND
        (
            dows.wait_type IN
                 (
                     /*Disk*/
                     N'PAGEIOLATCH_SH',
                     N'PAGEIOLATCH_EX',
                     /*Memory*/
                     N'RESOURCE_SEMAPHORE',
                     N'RESOURCE_SEMAPHORE_QUERY_COMPILE',
                     N'CMEMTHREAD',
                     N'SLEEP_BPOOL_STEAL',
                     /*Parallelism*/
                     N'CXPACKET',
                     N'CXCONSUMER',
                     N'CXSYNC_PORT',
                     N'CXSYNC_CONSUMER',
                     /*CPU*/
                     N'SOS_SCHEDULER_YIELD',
                     N'THREADPOOL',
                     N'RESOURCE_GOVERNOR_IDLE',
                     /*tempdb (potentially)*/
                     N'PAGELATCH_EX',
                     N'PAGELATCH_SH',
                     N'PAGELATCH_UP',
                     /*Latches that are not on data pages*/
                     N'LATCH_EX',
                     N'LATCH_SH',
                     /*Transaction log*/
                     N'WRITELOG',
                     N'LOGBUFFER',
                     N'LOG_RATE_GOVERNOR',
                     N'POOL_LOG_RATE_GOVERNOR',
                     /*Some query performance stuff, spills and spools mostly*/
                     N'ASYNC_NETWORK_IO',
                     N'EXECSYNC',
                     N'IO_COMPLETION',
                     N'SLEEP_TASK',
                     /*Batch Mode*/
                     N'HTBUILD',
                     N'HTBUILD_AGG',
                     N'HTBUILD_JOIN',
                     N'HTDELETE',
                     N'HTDELETE_AGG',
                     N'HTDELETE_JOIN',
                     N'HTMEMO',
                     N'HTREINIT',
                     N'HTREPARTITION',
                     N'PWAIT_QRY_BPMEMORY',
                     N'BPSORT',
                     /*Optimize For Sequential Key*/
                     N'BTREE_INSERT_FLOW_CONTROL',
                     /*Availability Group*/
                     N'HADR_SYNC_COMMIT',
                     N'HADR_GROUP_COMMIT',
                     /*Stats/Compilation*/
                     N'WAIT_ON_SYNC_STATISTICS_REFRESH',
                     /*Throttling*/
                     N'IO_QUEUE_LIMIT',
                     N'IO_RETRY',
                     N'RESMGR_THROTTLED'
                 )
            /*Locking*/
            OR dows.wait_type LIKE N'LCK%'
        )
        ORDER BY
            dows.wait_time_ms DESC,
            dows.waiting_tasks_count DESC
        OPTION(MAXDOP 1, RECOMPILE);

        IF @log_to_table = 0
        BEGIN
            IF @sample_seconds = 0
            BEGIN
                SELECT
                    w.wait_type,
                    w.description,
                    w.server_hours_uptime,
                    w.server_hours_cpu_time,
                    w.hours_wait_time,
                    w.avg_ms_per_wait,
                    max_wait_time_ms =
                        FORMAT(w.max_wait_time_ms, 'N0'),
                    w.percent_signal_waits,
                    waiting_tasks_count =
                        FORMAT(w.waiting_tasks_count_n, 'N0')
                FROM @waits AS w
                WHERE w.waiting_tasks_count_n > 0
                ORDER BY
                    w.sorting
                OPTION(MAXDOP 1, RECOMPILE);
            END;

            IF
            (
                @sample_seconds > 0
            AND @pass = 1
            )
            BEGIN
                /*
                A lower count or wait time in the second sample means the
                wait statistics were cleared, which resets every wait, so
                count all of them from zero.
                */
                UPDATE
                    w
                SET
                    w.hours_wait_time = 0,
                    w.max_wait_time_ms = 0,
                    w.signal_wait_time_ms = 0,
                    w.wait_time_ms = 0,
                    w.waiting_tasks_count_n = 0
                FROM @waits AS w
                WHERE w.sample_time <
                (
                    SELECT
                        MAX(w9.sample_time)
                    FROM @waits AS w9
                )
                AND EXISTS
                (
                    SELECT
                        1/0
                    FROM @waits AS w1
                    JOIN @waits AS w2
                      ON  w2.wait_type = w1.wait_type
                      AND w2.sample_time > w1.sample_time
                    WHERE w2.waiting_tasks_count_n < w1.waiting_tasks_count_n
                    OR    w2.wait_time_ms < w1.wait_time_ms
                )
                OPTION(MAXDOP 1, RECOMPILE);

                IF ROWCOUNT_BIG() > 0
                BEGIN
                    RAISERROR('Wait statistics were cleared during the sample, so the waits since the clear are shown.', 10, 1) WITH NOWAIT;
                END;

                SELECT
                    w.wait_type,
                    w.description,
                    sample_cpu_time_seconds =
                        CONVERT
                        (
                            decimal(38,2),
                            (w2.server_hours_cpu_time - w.server_hours_cpu_time) / 1000.
                        ),
                    wait_time_seconds =
                        CONVERT
                        (
                            decimal(38,2),
                            (w2.hours_wait_time - w.hours_wait_time) / 1000.
                        ),
                    /*
                    NULL when no wait started during the sample: the wait
                    time of a wait that started earlier and ended inside the
                    window has no count delta to average over.
                    */
                    avg_ms_per_wait =
                        CONVERT
                        (
                            decimal(38,1),
                            (w2.hours_wait_time - w.hours_wait_time) /
                                NULLIF
                                (
                                    1. * (w2.waiting_tasks_count_n - w.waiting_tasks_count_n),
                                    0.
                                )
                        ),
                    /*
                    max_wait_time_ms is a cumulative high-water mark, not
                    a rolling counter, so a snapshot delta is meaningless.
                    Only show it when a new max was recorded during the
                    sample window; otherwise the server-lifetime max would
                    masquerade as a window measurement (same reasoning as
                    percent_signal_waits below).
                    */
                    max_wait_time_ms =
                        CASE
                            WHEN w2.max_wait_time_ms > w.max_wait_time_ms
                            THEN FORMAT(w2.max_wait_time_ms, 'N0')
                            ELSE NULL
                        END,
                    /*
                    Window-local percent_signal_waits = 100 * signal_delta / total_delta.
                    Previously this averaged the two snapshots' CUMULATIVE
                    percentages, which for a long-running server
                    approximates the lifetime signal-wait percentage —
                    not what the user asked for by setting @sample_seconds.
                    Stored raw *_wait_time_ms columns on @waits so we can
                    compute the correct ratio on the delta window.

                    Deliberately NOT clamped to 100. sys.dm_os_wait_stats
                    can briefly report signal_wait > wait in short sample
                    windows due to counter update timing, so the raw value
                    can exceed 100%. Showing the raw value lets the operator
                    see that their window is too short / noisy for this
                    metric to be meaningful; hiding it behind a cap would
                    make a DMV jitter read like a confident 100%.
                    */
                    percent_signal_waits =
                        CONVERT
                        (
                            decimal(38,1),
                            ISNULL
                            (
                                100.0 * (w2.signal_wait_time_ms - w.signal_wait_time_ms) /
                                    NULLIF
                                    (
                                        1.0 * (w2.wait_time_ms - w.wait_time_ms),
                                        0.
                                    ),
                                0.
                            )
                        ),
                    waiting_tasks_count =
                        FORMAT((w2.waiting_tasks_count_n - w.waiting_tasks_count_n), 'N0'),
                    sample_seconds =
                        DATEDIFF
                        (
                            SECOND,
                            w.sample_time,
                            w2.sample_time
                        )
                FROM @waits AS w
                JOIN @waits AS w2
                  ON  w.wait_type = w2.wait_type
                  AND w.sample_time < w2.sample_time
                  /*
                  The count goes up when a wait starts and the wait time
                  goes up when it ends, so a long wait that ends inside the
                  sample moves only the time. Keep a wait type when either moved.
                  */
                  AND
                  (
                       (w2.waiting_tasks_count_n - w.waiting_tasks_count_n) > 0
                    OR (w2.wait_time_ms - w.wait_time_ms) > 0
                  )
                /*
                Background tasks sleep all the time in short waits. Show
                SLEEP_TASK only when it averages 1,000 ms or more in the
                sample, the same limit as without a sample.
                */
                WHERE
                (
                     w.wait_type <> N'SLEEP_TASK'
                  OR (w2.wait_time_ms - w.wait_time_ms) >=
                         1000. * (w2.waiting_tasks_count_n - w.waiting_tasks_count_n)
                )
                ORDER BY
                    wait_time_seconds DESC
                OPTION(MAXDOP 1, RECOMPILE);
            END;
        END;

            IF @log_to_table = 1
            BEGIN

                SELECT
                    w.*
                INTO #waits
                FROM @waits AS w
                OPTION(RECOMPILE);

                SET @insert_sql = N'
                    SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;
                    INSERT INTO ' + @log_table_waits + N'
                    (
                        server_hours_uptime,
                        server_hours_cpu_time,
                        wait_type,
                        description,
                        hours_wait_time,
                        avg_ms_per_wait,
                        max_wait_time_ms,
                        percent_signal_waits,
                        waiting_tasks_count
                    )
                    SELECT
                        w.server_hours_uptime,
                        w.server_hours_cpu_time,
                        w.wait_type,
                        w.description,
                        w.hours_wait_time,
                        w.avg_ms_per_wait,
                        w.max_wait_time_ms,
                        w.percent_signal_waits,
                        w.waiting_tasks_count_n
                    FROM #waits AS w;
                    ';

                IF @debug = 1
                BEGIN
                    SET @print_position = 1;

                    WHILE @print_position <= DATALENGTH(@insert_sql) / 2
                    BEGIN
                        PRINT SUBSTRING(@insert_sql, @print_position, 4000);
                        SET @print_position += 4000;
                    END;
                END;

                EXECUTE sys.sp_executesql
                    @insert_sql;

                IF OBJECT_ID(N'tempdb..#waits', N'U') IS NOT NULL
                BEGIN
                    DROP TABLE #waits;
                END;
            END;
    END; /*End wait stats*/
    /*
    This section looks at disk metrics
    */
    IF @what_to_check = 'all'
    BEGIN
        IF @debug = 1
        BEGIN
            RAISERROR('Checking file stats', 0, 1) WITH NOWAIT;
        END;

        SET @disk_check = N'
        SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

        SELECT
            server_hours_uptime =
                (
                    SELECT
                        DATEDIFF
                        (
                            HOUR,
                            osi.sqlserver_start_time,
                            SYSDATETIME()
                        )
                    FROM sys.dm_os_sys_info AS osi
                ),
            drive =
                CASE
                    WHEN f.physical_name IS NULL
                    THEN N''Unknown''
                    WHEN f.physical_name LIKE N''http%''
                    THEN f.physical_name
                    /* Linux paths: use the first directory, not the first two characters */
                    WHEN f.physical_name LIKE N''/%''
                    THEN
                        CASE
                            WHEN CHARINDEX(N''/'', f.physical_name, 2) > 0
                            THEN
                                LEFT
                                (
                                    f.physical_name,
                                    CHARINDEX(N''/'', f.physical_name, 2) - 1
                                )
                            ELSE f.physical_name
                        END
                    ELSE
                        UPPER
                        (
                            LEFT
                            (
                                f.physical_name,
                                2
                            )
                        )
                    END,
            database_name =
                 DB_NAME(vfs.database_id),
            database_file_details =
                CASE
                    WHEN f.file_id IS NULL
                    THEN N''file id '' +
                         CONVERT(nvarchar(11), vfs.file_id) +
                         N'' (file names and sizes need VIEW ANY DEFINITION)''
                    ELSE
                        ISNULL
                        (
                            f.name COLLATE DATABASE_DEFAULT,
                            N''''
                        ) +
                        SPACE(1) +
                        ISNULL
                        (
                            CASE f.type
                                 WHEN 0
                                 THEN N''(data file)''
                                 WHEN 1
                                 THEN N''(transaction log)''
                                 WHEN 2
                                 THEN N''(filestream)''
                                 WHEN 4
                                 THEN N''(full-text)''
                                 ELSE QUOTENAME
                                      (
                                          f.type_desc COLLATE DATABASE_DEFAULT,
                                          N''()''
                                      )
                            END,
                            N''''
                        ) +
                        SPACE(1) +
                        ISNULL
                        (
                            N''('' +
                            f.physical_name COLLATE DATABASE_DEFAULT +
                            N'')'',
                            N''''
                        )
                END,
            file_size_gb =
                CASE
                    WHEN f.file_id IS NOT NULL
                    THEN
                        CONVERT
                        (
                            decimal(38, 2),
                            vfs.size_on_disk_bytes / 1073741824.
                        )
                END,
            total_gb_read =
                CASE
                    WHEN vfs.num_of_bytes_read > 0
                    THEN CONVERT
                         (
                             decimal(38, 2),
                             vfs.num_of_bytes_read / 1073741824.
                         )
                    ELSE 0
                END,
            total_mb_read =
                CASE
                    WHEN vfs.num_of_bytes_read > 0
                    THEN CONVERT
                         (
                             decimal(38, 2),
                             vfs.num_of_bytes_read / 1048576.
                         )
                    ELSE 0
                END,
            total_read_count =
                vfs.num_of_reads,
            avg_read_stall_ms =
                CONVERT
                (
                    decimal(38, 2),
                    ISNULL
                    (
                        vfs.io_stall_read_ms /
                          CONVERT
                          (
                              decimal(38, 2),
                              NULLIF(vfs.num_of_reads, 0.)
                          ),
                        0.
                    )
                ),
            avg_read_kb =
                CONVERT
                (
                    decimal(38, 2),
                    ISNULL
                    (
                        (vfs.num_of_bytes_read / 1024.) /
                          CONVERT
                          (
                              decimal(38, 2),
                              NULLIF(vfs.num_of_reads, 0.)
                          ),
                        0.
                    )
                ),
            total_gb_written =
                CASE
                    WHEN vfs.num_of_bytes_written > 0
                    THEN CONVERT
                         (
                             decimal(38, 2),
                             vfs.num_of_bytes_written / 1073741824.
                         )
                    ELSE 0
                END,
            total_mb_written =
                CASE
                    WHEN vfs.num_of_bytes_written > 0
                    THEN CONVERT
                         (
                             decimal(38, 2),
                             vfs.num_of_bytes_written / 1048576.
                         )
                    ELSE 0
                END,
            total_write_count =
                vfs.num_of_writes,
            avg_write_stall_ms =
                CONVERT
                (
                    decimal(38, 2),
                    ISNULL
                    (
                        vfs.io_stall_write_ms /
                          CONVERT
                          (
                              decimal(38, 2),
                              NULLIF(vfs.num_of_writes, 0.)
                          ),
                        0.
                    )
                ),
            avg_write_kb =
                CONVERT
                (
                    decimal(38, 2),
                    ISNULL
                    (
                        (vfs.num_of_bytes_written / 1024.) /
                          CONVERT
                          (
                              decimal(38, 2),
                              NULLIF(vfs.num_of_writes, 0.)
                          ),
                        0.
                    )
                ),
            num_of_bytes_read =
                vfs.num_of_bytes_read,
            num_of_bytes_written =
                vfs.num_of_bytes_written,
            io_stall_read_ms,
            io_stall_write_ms,
            sample_time =
                SYSDATETIME()
        FROM sys.dm_io_virtual_file_stats
        (' +
        CASE
            WHEN @azure = 1
            THEN N'
            DB_ID()'
            ELSE N'
            NULL'
        END + N',
            NULL
        ) AS vfs
        ' +
        CONVERT
        (
            nvarchar(max),
            CASE
                WHEN @azure = 1
                THEN N'JOIN sys.database_files AS f
          ON  vfs.file_id = f.file_id
          AND vfs.database_id = DB_ID()'
                ELSE N'LEFT JOIN sys.master_files AS f
          ON  vfs.file_id = f.file_id
          AND vfs.database_id = f.database_id'
        END +
        /*
        In sample mode every file is kept in both samples: a file whose
        first I/O happens inside the sample has no row in the first one
        and would drop out of the join. The final select filters on the
        change in I/O.
        */
        /*
        A file with no sys.master_files row is kept only when the login
        sees no row in that view, and never for a database that was just dropped.
        */
        N'
        WHERE DB_NAME(vfs.database_id) IS NOT NULL' +
        CASE
            WHEN @azure = 1
            THEN N''
            ELSE N'
        AND
        (
             f.file_id IS NOT NULL
          OR NOT EXISTS
             (
                 SELECT
                     1/0
                 FROM sys.master_files AS mf
             )
        )'
        END +
        CASE
            WHEN @sample_seconds > 0
            THEN N''
            ELSE N'
        AND
        (
             vfs.num_of_reads  > 0
          OR vfs.num_of_writes > 0
        )'
        END +
        N'
        OPTION(MAXDOP 1, RECOMPILE);'
        );

        IF @debug = 1
        BEGIN
            PRINT SUBSTRING(@disk_check,    1, 4000);
            PRINT SUBSTRING(@disk_check, 4001, 4000);
        END;

        INSERT
            @file_metrics
        (
            server_hours_uptime,
            drive,
            database_name,
            database_file_details,
            file_size_gb,
            total_gb_read,
            total_mb_read,
            total_read_count,
            avg_read_stall_ms,
            avg_read_kb,
            total_gb_written,
            total_mb_written,
            total_write_count,
            avg_write_stall_ms,
            avg_write_kb,
            num_of_bytes_read,
            num_of_bytes_written,
            io_stall_read_ms,
            io_stall_write_ms,
            sample_time
        )
        EXECUTE sys.sp_executesql
            @disk_check;

        IF
        (
            @pass = 1
        AND EXISTS
            (
                SELECT
                    1/0
                FROM @file_metrics AS fm
                WHERE fm.database_file_details LIKE N'file id %(file names and sizes need VIEW ANY DEFINITION)'
            )
        )
        BEGIN
            RAISERROR('This login does not have VIEW ANY DEFINITION, so file names, drives and sizes are missing from the file stats.', 10, 1) WITH NOWAIT;
        END;

        IF @log_to_table = 0
        BEGIN
            IF @sample_seconds = 0
            BEGIN
                WITH
                    file_metrics AS
                (
                    SELECT
                        fm.server_hours_uptime,
                        fm.drive,
                        fm.database_name,
                        fm.database_file_details,
                        fm.file_size_gb,
                        fm.avg_read_stall_ms,
                        fm.avg_write_stall_ms,
                        fm.avg_read_kb,
                        fm.avg_write_kb,
                        fm.total_gb_read,
                        fm.total_gb_written,
                        total_read_count =
                            FORMAT(fm.total_read_count, 'N0'),
                        total_write_count =
                            FORMAT(fm.total_write_count, 'N0'),
                        /*
                        Total stall over total I/O, the same as the sample
                        branch. Adding the two averages weighted a handful of
                        slow writes the same as a million fast reads.
                        */
                        total_avg_stall_ms =
                            CONVERT
                            (
                                decimal(38, 2),
                                ISNULL
                                (
                                    1.0 *
                                    (
                                        fm.io_stall_read_ms +
                                        fm.io_stall_write_ms
                                    ) /
                                    NULLIF
                                    (
                                        fm.total_read_count +
                                        fm.total_write_count,
                                        0
                                    ),
                                    0.
                                )
                            )
                    FROM @file_metrics AS fm
                    WHERE fm.avg_read_stall_ms  > @minimum_disk_latency_ms
                    OR    fm.avg_write_stall_ms > @minimum_disk_latency_ms
                )
                SELECT
                    fm.drive,
                    fm.database_name,
                    fm.database_file_details,
                    fm.server_hours_uptime,
                    fm.file_size_gb,
                    fm.avg_read_stall_ms,
                    fm.avg_write_stall_ms,
                    fm.total_avg_stall_ms,
                    fm.avg_read_kb,
                    fm.avg_write_kb,
                    fm.total_gb_read,
                    fm.total_gb_written,
                    fm.total_read_count,
                    fm.total_write_count
                FROM file_metrics AS fm

                UNION ALL

                SELECT
                    drive = N'Nothing to see here',
                    database_name = N'Only >' + CONVERT(nvarchar(11), @minimum_disk_latency_ms) + N' ms latency is reported',
                    database_file_details = N'Use the @minimum_disk_latency_ms parameter to adjust what you see',
                    server_hours_uptime = 0,
                    file_size_gb = 0,
                    avg_read_stall_ms = 0,
                    avg_write_stall_ms = 0,
                    total_avg_stall_ms = 0,
                    avg_read_kb = 0,
                    avg_write_kb = 0,
                    total_gb_read = 0,
                    total_gb_written = 0,
                    total_read_count = N'0',
                    total_write_count = N'0'
                WHERE NOT EXISTS
                (
                    SELECT
                        1/0
                    FROM file_metrics AS fm
                )
                ORDER BY
                    total_avg_stall_ms DESC
                OPTION(MAXDOP 1, RECOMPILE);
            END;

            IF
            (
                @sample_seconds > 0
            AND @pass = 1
            )
            BEGIN
                WITH
                    f AS
                (
                    SELECT
                        fm.drive,
                        fm.database_name,
                        fm.database_file_details,
                        fm.file_size_gb,
                        avg_read_stall_ms =
                            CASE
                                WHEN (fm2.total_read_count - fm.total_read_count) = 0
                                THEN 0.00
                                ELSE
                                    CONVERT
                                    (
                                        decimal(38, 2),
                                        /* 1.0 * forces decimal division; bigint/bigint truncated every latency to a whole ms (and to 0 on fast disks) */
                                        1.0 * (fm2.io_stall_read_ms - fm.io_stall_read_ms) /
                                        (fm2.total_read_count  - fm.total_read_count)
                                    )
                            END,
                        avg_write_stall_ms =
                            CASE
                                WHEN (fm2.total_write_count - fm.total_write_count) = 0
                                THEN 0.00
                                ELSE
                                    CONVERT
                                    (
                                        decimal(38, 2),
                                        1.0 * (fm2.io_stall_write_ms - fm.io_stall_write_ms) /
                                        (fm2.total_write_count  - fm.total_write_count)
                                    )
                            END,
                        total_avg_stall =
                            CASE
                                WHEN (fm2.total_read_count  - fm.total_read_count) +
                                     (fm2.total_write_count - fm.total_write_count) = 0
                                THEN 0.00
                                ELSE
                                    CONVERT
                                    (
                                        decimal(38,2),
                                        1.0 *
                                        (
                                            (fm2.io_stall_read_ms  - fm.io_stall_read_ms) +
                                            (fm2.io_stall_write_ms - fm.io_stall_write_ms)
                                        ) /
                                        (
                                            (fm2.total_read_count  - fm.total_read_count) +
                                            (fm2.total_write_count - fm.total_write_count)
                                        )
                                    )
                            END,
                        avg_read_kb =
                            CASE
                                WHEN (fm2.total_read_count - fm.total_read_count) = 0
                                THEN 0.00
                                ELSE
                                    CONVERT
                                    (
                                        decimal(38, 2),
                                        ((fm2.num_of_bytes_read - fm.num_of_bytes_read) / 1024.) /
                                        (fm2.total_read_count - fm.total_read_count)
                                    )
                            END,
                        avg_write_kb =
                            CASE
                                WHEN (fm2.total_write_count - fm.total_write_count) = 0
                                THEN 0.00
                                ELSE
                                    CONVERT
                                    (
                                        decimal(38, 2),
                                        ((fm2.num_of_bytes_written - fm.num_of_bytes_written) / 1024.) /
                                        (fm2.total_write_count - fm.total_write_count)
                                    )
                            END,
                        total_mb_read =
                            (fm2.total_mb_read - fm.total_mb_read),
                        total_mb_written =
                            (fm2.total_mb_written - fm.total_mb_written),
                        total_read_count =
                            (fm2.total_read_count - fm.total_read_count),
                        total_write_count =
                            (fm2.total_write_count - fm.total_write_count),
                        sample_time_o =
                            fm.sample_time,
                        sample_time_t =
                            fm2.sample_time
                    FROM @file_metrics AS fm2
                    LEFT JOIN @file_metrics AS fm1
                      ON  fm1.drive = fm2.drive
                      /* Names that differ only in case are different databases */
                      AND fm1.database_name = fm2.database_name COLLATE Latin1_General_100_BIN2
                      AND fm1.database_file_details = fm2.database_file_details
                      AND fm1.sample_time < fm2.sample_time
                    /* A file that is new in the sample starts from zero */
                    CROSS APPLY
                    (
                        SELECT
                            fm2.drive,
                            fm2.database_name,
                            fm2.database_file_details,
                            file_size_gb =
                                CASE
                                    WHEN fm1.sample_time IS NULL
                                    THEN fm2.file_size_gb
                                    ELSE fm1.file_size_gb
                                END,
                            total_mb_read = ISNULL(fm1.total_mb_read, 0),
                            total_mb_written = ISNULL(fm1.total_mb_written, 0),
                            total_read_count = ISNULL(fm1.total_read_count, 0),
                            total_write_count = ISNULL(fm1.total_write_count, 0),
                            num_of_bytes_read = ISNULL(fm1.num_of_bytes_read, 0),
                            num_of_bytes_written = ISNULL(fm1.num_of_bytes_written, 0),
                            io_stall_read_ms = ISNULL(fm1.io_stall_read_ms, 0),
                            io_stall_write_ms = ISNULL(fm1.io_stall_write_ms, 0),
                            sample_time =
                                ISNULL
                                (
                                    fm1.sample_time,
                                    (
                                        SELECT
                                            MIN(fm0.sample_time)
                                        FROM @file_metrics AS fm0
                                    )
                                )
                    ) AS fm
                    WHERE fm2.sample_time =
                    (
                        SELECT
                            MAX(fm9.sample_time)
                        FROM @file_metrics AS fm9
                    )
                )
                SELECT
                    f.drive,
                    f.database_name,
                    f.database_file_details,
                    f.file_size_gb,
                    f.avg_read_stall_ms,
                    f.avg_write_stall_ms,
                    f.total_avg_stall,
                    f.avg_read_kb,
                    f.avg_write_kb,
                    total_mb_read =
                        FORMAT(f.total_mb_read, 'N0'),
                    total_mb_written =
                        FORMAT(f.total_mb_written, 'N0'),
                    total_read_count =
                        FORMAT(f.total_read_count, 'N0'),
                    total_write_count =
                        FORMAT(f.total_write_count, 'N0'),
                    sample_seconds =
                        DATEDIFF
                        (
                            SECOND,
                            f.sample_time_o,
                            f.sample_time_t
                        )
                FROM f
                WHERE
                (
                     f.total_read_count  > 0
                  OR f.total_write_count > 0
                )
                /*
                Same latency floor as the non-sample panel
                */
                AND
                (
                     f.avg_read_stall_ms  > @minimum_disk_latency_ms
                  OR f.avg_write_stall_ms > @minimum_disk_latency_ms
                )

                UNION ALL

                SELECT
                    drive = N'Nothing to see here',
                    database_name = N'Only >' + CONVERT(nvarchar(11), @minimum_disk_latency_ms) + N' ms latency is reported',
                    database_file_details = N'Use the @minimum_disk_latency_ms parameter to adjust what you see',
                    file_size_gb = 0,
                    avg_read_stall_ms = 0,
                    avg_write_stall_ms = 0,
                    total_avg_stall = 0,
                    avg_read_kb = 0,
                    avg_write_kb = 0,
                    total_mb_read = N'0',
                    total_mb_written = N'0',
                    total_read_count = N'0',
                    total_write_count = N'0',
                    sample_seconds = @sample_seconds
                WHERE NOT EXISTS
                (
                    SELECT
                        1/0
                    FROM f
                    WHERE
                    (
                         f.total_read_count  > 0
                      OR f.total_write_count > 0
                    )
                    AND
                    (
                         f.avg_read_stall_ms  > @minimum_disk_latency_ms
                      OR f.avg_write_stall_ms > @minimum_disk_latency_ms
                    )
                )
                ORDER BY
                    total_avg_stall DESC
                OPTION(MAXDOP 1, RECOMPILE);
            END;
        END;

        IF @log_to_table = 1
        BEGIN

           SELECT
               fm.*
           INTO #file_metrics
           FROM @file_metrics AS fm
           OPTION(RECOMPILE);

           SET @insert_sql = N'
               SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;
               INSERT INTO ' + @log_table_file_metrics + N'
               (
                   server_hours_uptime,
                   drive,
                   database_name,
                   database_file_details,
                   file_size_gb,
                   total_gb_read,
                   total_mb_read,
                   total_read_count,
                   avg_read_stall_ms,
                   avg_read_kb,
                   total_gb_written,
                   total_mb_written,
                   total_write_count,
                   avg_write_stall_ms,
                   avg_write_kb,
                   num_of_bytes_read,
                   num_of_bytes_written,
                   io_stall_read_ms,
                   io_stall_write_ms
               )
               SELECT
                   fm.server_hours_uptime,
                   fm.drive,
                   fm.database_name,
                   fm.database_file_details,
                   fm.file_size_gb,
                   fm.total_gb_read,
                   fm.total_mb_read,
                   fm.total_read_count,
                   fm.avg_read_stall_ms,
                   fm.avg_read_kb,
                   fm.total_gb_written,
                   fm.total_mb_written,
                   fm.total_write_count,
                   fm.avg_write_stall_ms,
                   fm.avg_write_kb,
                   fm.num_of_bytes_read,
                   fm.num_of_bytes_written,
                   fm.io_stall_read_ms,
                   fm.io_stall_write_ms
               FROM #file_metrics AS fm;
               ';

           IF @debug = 1
           BEGIN
               SET @print_position = 1;

               WHILE @print_position <= DATALENGTH(@insert_sql) / 2
               BEGIN
                   PRINT SUBSTRING(@insert_sql, @print_position, 4000);
                   SET @print_position += 4000;
               END;
           END;

           EXECUTE sys.sp_executesql
               @insert_sql;

           IF OBJECT_ID(N'tempdb..#file_metrics', N'U') IS NOT NULL
           BEGIN
               DROP TABLE #file_metrics;
           END;
        END;
    END; /*End file stats*/

    /*
    This section looks at perfmon stuff I care about
    */
    IF @skip_perfmon = 0
    BEGIN
        IF @debug = 1
        BEGIN
            RAISERROR('Checking perfmon counters', 0, 1) WITH NOWAIT;
        END;

        WITH
            p AS
        (
            SELECT
                sample_time =
                    CASE
                        WHEN @sample_seconds = 0
                        THEN
                            (
                                SELECT
                                    dosi.sqlserver_start_time
                                FROM sys.dm_os_sys_info AS dosi
                            )
                        ELSE SYSDATETIME()
                    END,
                object_name =
                    RTRIM(LTRIM(dopc.object_name)),
                counter_name =
                    RTRIM(LTRIM(dopc.counter_name)),
                counter_name_clean =
                    REPLACE(RTRIM(LTRIM(dopc.counter_name)),' (ms)', ''),
                instance_name =
                    RTRIM(LTRIM(dopc.instance_name)),
                dopc.cntr_value,
                dopc.cntr_type
            FROM sys.dm_os_performance_counters AS dopc
        )
        INSERT
            @dm_os_performance_counters
        (
            sample_time,
            object_name,
            counter_name,
            counter_name_clean,
            instance_name,
            cntr_value,
            cntr_type
        )
        SELECT
            p.sample_time,
            p.object_name,
            p.counter_name,
            p.counter_name_clean,
            instance_name =
                CASE
                    WHEN LEN(p.instance_name) > 0
                    THEN p.instance_name
                    ELSE N'_Total'
                END,
            p.cntr_value,
            p.cntr_type
        FROM p
        /*
        Sample mode keeps zeros: a counter that is 0 in one snapshot and
        not in the other (Processes blocked 0 -> 1) needs both rows for
        the comparison below to see the change.
        */
        WHERE
        (
             p.cntr_value > 0
          OR @sample_seconds > 0
        )
        AND   p.object_name LIKE @prefix
        AND   p.instance_name NOT IN
        (
            N'internal', N'master', N'model', N'msdb', N'model_msdb',
            N'model_replicatedmaster', N'mssqlsystemresource'
        )
        AND   p.counter_name IN
        (
            N'Forwarded Records/sec', N'Table Lock Escalations/sec', N'Page reads/sec', N'Page writes/sec', N'Checkpoint pages/sec', N'Requests completed/sec',
            N'Transactions/sec', N'Lock Requests/sec', N'Lock Wait Time (ms)', N'Lock Waits/sec', N'Number of Deadlocks/sec', N'Log Flushes/sec', N'Page lookups/sec',
            N'Granted Workspace Memory (KB)', N'Lock Memory (KB)', N'Memory Grants Pending', N'SQL Cache Memory (KB)', N'Background writer pages/sec',
            N'Stolen Server Memory (KB)', N'Target Server Memory (KB)', N'Total Server Memory (KB)', N'Lazy writes/sec', N'Readahead pages/sec',
            N'Batch Requests/sec', N'SQL Compilations/sec', N'SQL Re-Compilations/sec', N'Longest Transaction Running Time', N'Log Bytes Flushed/sec',
            N'Lock waits', N'Log buffer waits', N'Log write waits', N'Memory grant queue waits', N'Network IO waits', N'Log Flush Write Time (ms)',
            N'Non-Page latch waits', N'Page IO latch waits', N'Page latch waits', N'Thread-safe memory objects waits', N'Wait for the worker',
            N'Active parallel threads', N'Active requests', N'Blocked tasks', N'Query optimizations/sec', N'Queued requests', N'Reduced memory grants/sec',
            N'Version Store Size (KB)', N'Free Space in tempdb (KB)', N'Active Temp Tables', N'Processes blocked', N'Full Scans/sec', N'Index Searches/sec',
            N'Page Splits/sec', N'Free list stalls/sec', N'Workfiles Created/sec', N'Worktables Created/sec', N'Temp Tables Creation Rate', N'Version Generation rate (KB/s)',
            N'Version Cleanup rate (KB/s)', N'Lock Timeouts/sec'
        );


        IF @log_to_table = 0
        BEGIN
            IF @sample_seconds = 0
            BEGIN
                WITH
                    p AS
                (
                    SELECT
                        server_hours_uptime =
                            (
                                SELECT
                                    DATEDIFF
                                    (
                                        HOUR,
                                        dopc.sample_time,
                                        SYSDATETIME()
                                    )
                            ),
                        dopc.object_name,
                        dopc.counter_name,
                        dopc.instance_name,
                        dopc.cntr_value,
                        total =
                            FORMAT(dopc.cntr_value, 'N0'),
                        /*
                        A per-second rate only means something for cumulative
                        counters (cntr_type 272696576). Point-in-time gauges
                        (65792) such as Total Server Memory (KB) or Processes
                        blocked get NULL instead of value / uptime.
                        */
                        total_per_second =
                            CASE
                                WHEN dopc.cntr_type = 272696576
                                THEN
                                    FORMAT
                                    (
                                        dopc.cntr_value /
                                        ISNULL
                                        (
                                            NULLIF
                                            (
                                                DATEDIFF
                                                (
                                                    SECOND,
                                                    dopc.sample_time,
                                                    SYSDATETIME()
                                                ),
                                                0
                                            ),
                                            1
                                        ),
                                        'N0'
                                    )
                            END
                    FROM @dm_os_performance_counters AS dopc
                )
                SELECT
                    p.object_name,
                    p.counter_name,
                    p.instance_name,
                    p.server_hours_uptime,
                    p.total,
                    p.total_per_second
                FROM p
                /*
                Filter on the raw counter, not the per-second STRING.
                total_per_second is cntr_value / uptime-in-seconds in
                integer arithmetic, so any counter smaller than the
                server's uptime floors to '0', and the counters that sit
                at single digits (Memory Grants Pending, Processes
                Blocked, deadlocks) are exactly the point-in-time
                pressure gauges. The load step already keeps only
                cntr_value > 0, so this filter matches it.
                */
                WHERE p.cntr_value > 0
                ORDER BY
                    p.object_name,
                    p.counter_name,
                    p.cntr_value DESC
                OPTION(MAXDOP 1, RECOMPILE);
            END;

            IF
            (
                @sample_seconds > 0
            AND @pass = 1
            )
            BEGIN
                WITH
                    p AS
                (
                    SELECT
                        dopc.object_name,
                        dopc.counter_name,
                        dopc.instance_name,
                        dopc.cntr_type,
                        sort_order =
                            ROW_NUMBER() OVER
                                (
                                    ORDER BY
                                        dopc.object_name,
                                        dopc.counter_name,
                                        (dopc2.cntr_value - dopc.cntr_value) DESC
                                ),
                        first_value_i =
                            dopc.cntr_value,
                        second_value_i =
                            dopc2.cntr_value,
                        total_difference_i =
                            (dopc2.cntr_value - dopc.cntr_value),
                        first_sample_time =
                            dopc.sample_time,
                        second_sample_time =
                            dopc2.sample_time
                    FROM @dm_os_performance_counters AS dopc
                    JOIN @dm_os_performance_counters AS dopc2
                      ON  dopc.object_name = dopc2.object_name
                      AND dopc.counter_name = dopc2.counter_name
                      AND dopc.instance_name = dopc2.instance_name
                      AND dopc.sample_time < dopc2.sample_time
                    /*
                    Counters that moved, plus point-in-time gauges
                    (cntr_type 65792) that are not zero. A gauge such as
                    Memory Grants Pending that sits at the same non-zero
                    value for the whole sample is pressure, not "no change".
                    */
                    WHERE
                    (
                         (dopc2.cntr_value - dopc.cntr_value) <> 0
                      OR
                      (
                           dopc2.cntr_type = 65792
                       AND dopc2.cntr_value > 0
                      )
                    )
                )
                /*
                The row number sorts the plain values, so that the memory grant
                does not have to hold the wide FORMAT strings.
                */
                SELECT
                    p.object_name,
                    p.counter_name,
                    p.instance_name,
                    first_cntr_value =
                        FORMAT(p.first_value_i, 'N0'),
                    second_cntr_value =
                        FORMAT(p.second_value_i, 'N0'),
                    total_difference =
                        FORMAT(p.total_difference_i, 'N0'),
                    total_difference_per_second =
                        CASE
                            WHEN p.cntr_type = 272696576
                            THEN
                                FORMAT
                                (
                                    p.total_difference_i * 1000 /
                                    NULLIF
                                    (
                                        DATEDIFF
                                        (
                                            MILLISECOND,
                                            p.first_sample_time,
                                            p.second_sample_time
                                        ),
                                        0
                                    ),
                                    'N0'
                                )
                        END,
                    sample_seconds =
                        DATEDIFF(SECOND, p.first_sample_time, p.second_sample_time)
                FROM p
                ORDER BY
                    p.sort_order
                OPTION(MAXDOP 1, RECOMPILE);
            END;
        END;

       IF @log_to_table = 1
       BEGIN

           SELECT
               dopc.*
           INTO #dm_os_performance_counters
           FROM @dm_os_performance_counters AS dopc
           OPTION(RECOMPILE);

           SET @insert_sql = N'
               SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;
               INSERT INTO ' + @log_table_perfmon + N'
               (
                   object_name,
                   counter_name,
                   counter_name_clean,
                   instance_name,
                   cntr_value,
                   cntr_type
               )
               SELECT
                   dopc.object_name,
                   dopc.counter_name,
                   dopc.counter_name_clean,
                   dopc.instance_name,
                   dopc.cntr_value,
                   dopc.cntr_type
               FROM #dm_os_performance_counters AS dopc;
               ';

           IF @debug = 1
           BEGIN
               SET @print_position = 1;

               WHILE @print_position <= DATALENGTH(@insert_sql) / 2
               BEGIN
                   PRINT SUBSTRING(@insert_sql, @print_position, 4000);
                   SET @print_position += 4000;
               END;
           END;

           EXECUTE sys.sp_executesql
               @insert_sql;


           IF OBJECT_ID(N'tempdb..#dm_os_performance_counters', N'U') IS NOT NULL
           BEGIN
               DROP TABLE #dm_os_performance_counters;
           END;
       END;
    END; /*End Perfmon*/

    /*
    This section looks at tempdb config and usage
    */
    IF
    (
        @azure = 0
    AND @what_to_check = 'all'
    AND @pass = 1
    AND @log_to_table = 0
    )
    BEGIN
        IF @debug = 1
        BEGIN
            RAISERROR('Checking tempdb config and usage', 0, 1) WITH NOWAIT;
        END;

        /*
        Each part of tempdb_info has a statement of its own, which puts it in
        an xml variable. One statement for all of it asks for more than 5 MB,
        and then waits for memory with the queries that are being looked for.
        */
        DECLARE
            @tempdb_configuration xml,
            @tempdb_space_used xml,
            @tempdb_activity_sql nvarchar(max) = N'',
            @tempdb_query_activity xml,
            @version_store_blockers xml;

        /*
        The snapshot transactions are read on their own first, so that the
        joins are compiled for their real number and ask for little memory
        */
        DECLARE
            @snapshot_transactions table
        (
            session_id integer NULL,
            transaction_id bigint NULL,
            transaction_sequence_num bigint NULL,
            is_snapshot bit NULL,
            elapsed_time_seconds bigint NOT NULL,
            max_version_chain_traversed integer NULL
        );

        /* The key gives the order of the blockers, so the wide query text is never sorted */
        DECLARE
            @version_store_blocker_rows table
        (
            elapsed_seconds bigint NOT NULL,
            row_id integer IDENTITY NOT NULL,
            session_id integer NULL,
            database_context sysname NULL,
            login_name nvarchar(128) NULL,
            host_name nvarchar(128) NULL,
            program_name nvarchar(128) NULL,
            session_status nvarchar(30) NULL,
            open_transaction_count integer NULL,
            isolation_level nvarchar(20) NULL,
            is_snapshot_transaction bit NULL,
            transaction_age nvarchar(50) NULL,
            seconds_since_last_request integer NULL,
            transaction_begin_time datetime NULL,
            max_version_chain_traversed integer NULL,
            transaction_sequence_num bigint NULL,
            transaction_name nvarchar(32) NULL,
            sql_handle varbinary(64) NULL,
            query_text nvarchar(max) NULL,
            has_half_pair bit NULL,
            PRIMARY KEY CLUSTERED (elapsed_seconds DESC, row_id)
        );

        SELECT
            @tempdb_configuration =
                (
                    SELECT
                        total_data_files =
                            COUNT_BIG(*),
                        min_size_gb =
                            CONVERT(decimal(19, 2), MIN(mf.size * 8.0) / 1024.0 / 1024.0),
                        max_size_gb =
                            CONVERT(decimal(19, 2), MAX(mf.size * 8.0) / 1024.0 / 1024.0),
                        /* Exclude percent-growth files: their mf.growth is a percentage,
                           not page count, so * 8 math produces meaningless GB numbers.
                           Percent-growth files are legacy/misconfigured in tempdb anyway. */
                        min_growth_increment_gb =
                            CONVERT(decimal(19, 2), MIN(CASE WHEN mf.is_percent_growth = 0 THEN mf.growth * 8.0 END) / 1024.0 / 1024.0),
                        max_growth_increment_gb =
                            CONVERT(decimal(19, 2), MAX(CASE WHEN mf.is_percent_growth = 0 THEN mf.growth * 8.0 END) / 1024.0 / 1024.0),
                        scheduler_total_count =
                            (
                                SELECT
                                    osi.cpu_count
                                FROM sys.dm_os_sys_info AS osi
                            )
                    /*
                    Current sizes. sys.master_files holds the sizes
                    tempdb is created with at startup, not what the
                    files have grown to since.
                    */
                    FROM tempdb.sys.database_files AS mf
                    WHERE mf.type = 0
                    FOR XML
                        PATH('tempdb_configuration'),
                        TYPE
                )
        OPTION(RECOMPILE, MAXDOP 1);

        SELECT
            @tempdb_space_used =
                (
                    SELECT
                        free_space_gb =
                            CONVERT
                            (
                                decimal(38, 2),
                                SUM(d.unallocated_extent_page_count * 8.) / 1024. / 1024.
                            ),
                        user_objects_gb =
                            CONVERT
                            (
                                decimal(38, 2),
                                SUM(d.user_object_reserved_page_count * 8.) / 1024. / 1024.
                            ),
                        version_store_gb =
                            CONVERT
                            (
                                decimal(38, 2),
                                SUM(d.version_store_reserved_page_count * 8.) / 1024. / 1024.
                            ),
                        internal_objects_gb =
                            CONVERT
                            (
                                decimal(38, 2),
                                SUM(d.internal_object_reserved_page_count * 8.) / 1024. / 1024.
                            )
                    FROM tempdb.sys.dm_db_file_space_usage AS d
                    WHERE d.database_id = 2
                    FOR XML
                        PATH('tempdb_space_used'),
                        TYPE
                )
        OPTION(RECOMPILE, MAXDOP 1);

        SET @tempdb_activity_sql += N'
        SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

        SELECT
            @tempdb_query_activity =
                (
                    SELECT
                        t.session_id,
                        tempdb_allocations_gb =
                            CONVERT
                            (
                                decimal(38, 2),
                                SUM(t.tempdb_allocations * 8.) / 1024. / 1024.
                            ),
                        tempdb_current_gb =
                            CONVERT
                            (
                                decimal(38, 2),
                                CASE
                                    WHEN SUM(t.tempdb_current) > 0
                                    THEN SUM(t.tempdb_current * 8.) / 1024. / 1024.
                                    ELSE 0
                                END
                            )
                    FROM
                    (
                        /* The task view has no column for deferred deallocations */
                        SELECT
                            t.session_id,
                            tempdb_allocations =
                                t.user_objects_alloc_page_count +
                                t.internal_objects_alloc_page_count,
                            tempdb_current =
                                t.user_objects_alloc_page_count +
                                t.internal_objects_alloc_page_count -
                                t.user_objects_dealloc_page_count -
                                t.internal_objects_dealloc_page_count
                        FROM sys.dm_db_task_space_usage AS t

                        UNION ALL

                        SELECT
                            s.session_id,
                            tempdb_allocations =
                                s.user_objects_alloc_page_count +
                                s.internal_objects_alloc_page_count,
                            tempdb_current =
                                s.user_objects_alloc_page_count +
                                s.internal_objects_alloc_page_count -
                                s.user_objects_dealloc_page_count -
                                s.internal_objects_dealloc_page_count';

        /*
        The pages of a large dropped temp table are not in the dealloc
        columns, they are counted as deferred. Old builds of 2012 and 2014
        do not have the column.
        */
        IF EXISTS
        (
            SELECT
                1/0
            FROM sys.all_columns AS ac
            WHERE ac.object_id = OBJECT_ID(N'sys.dm_db_session_space_usage')
            AND   ac.name = N'user_objects_deferred_dealloc_page_count'
        )
        BEGIN
            SET @tempdb_activity_sql += N' -
                                s.user_objects_deferred_dealloc_page_count';
        END;

        SET @tempdb_activity_sql += N'
                        FROM sys.dm_db_session_space_usage AS s
                    ) AS t
                    WHERE t.session_id > 50
                    GROUP BY
                        t.session_id
                    HAVING
                        (SUM(t.tempdb_allocations) * 8.) / 1024. > 0.
                    ORDER BY
                        SUM(t.tempdb_allocations) DESC
                    FOR XML
                        PATH(''tempdb_query_activity''),
                        TYPE
                )
        OPTION(RECOMPILE, MAXDOP 1);';

        IF @debug = 1
        BEGIN
            PRINT @tempdb_activity_sql;
        END;

        EXECUTE sys.sp_executesql
            @tempdb_activity_sql,
          N'@tempdb_query_activity xml OUTPUT',
            @tempdb_query_activity OUTPUT;

        /*
        Version store cleanup is gated instance-wide by the
        oldest active transaction touching row-versioned data
        (RCSI or snapshot isolation), in ANY database. A single
        such transaction freezes version store cleanup for the
        whole instance, which is what inflates version_store_gb
        above. These are the transaction(s) holding it open,
        oldest first.
        */
        INSERT
            @snapshot_transactions
        (
            session_id,
            transaction_id,
            transaction_sequence_num,
            is_snapshot,
            elapsed_time_seconds,
            max_version_chain_traversed
        )
        SELECT
            asdt.session_id,
            asdt.transaction_id,
            asdt.transaction_sequence_num,
            asdt.is_snapshot,
            asdt.elapsed_time_seconds,
            asdt.max_version_chain_traversed
        FROM sys.dm_tran_active_snapshot_database_transactions AS asdt
        OPTION(RECOMPILE, MAXDOP 1);

        INSERT
            @version_store_blocker_rows
        (
            elapsed_seconds,
            session_id,
            database_context,
            login_name,
            host_name,
            program_name,
            session_status,
            open_transaction_count,
            isolation_level,
            is_snapshot_transaction,
            transaction_age,
            seconds_since_last_request,
            transaction_begin_time,
            max_version_chain_traversed,
            transaction_sequence_num,
            transaction_name,
            sql_handle
        )
        SELECT
            elapsed_seconds =
                asdt.elapsed_time_seconds,
            asdt.session_id,
            database_context =
                DB_NAME(ses.database_id),
            ses.login_name,
            ses.host_name,
            ses.program_name,
            session_status =
                ses.status,
            open_transaction_count =
                ses.open_transaction_count,
            isolation_level =
                CASE
                    WHEN ses.transaction_isolation_level = 0
                    THEN N'Unspecified'
                    WHEN ses.transaction_isolation_level = 1
                    THEN N'Read Uncommitted'
                    WHEN ses.transaction_isolation_level = 2
                    THEN N'Read Committed'
                    WHEN ses.transaction_isolation_level = 3
                    THEN N'Repeatable Read'
                    WHEN ses.transaction_isolation_level = 4
                    THEN N'Serializable'
                    WHEN ses.transaction_isolation_level = 5
                    THEN N'Snapshot'
                    ELSE N'Unknown'
                END,
            is_snapshot_transaction =
                asdt.is_snapshot,
            transaction_age =
                CONCAT
                (
                    asdt.elapsed_time_seconds / 86400, N'd ',
                    (asdt.elapsed_time_seconds % 86400) / 3600, N'h ',
                    (asdt.elapsed_time_seconds % 3600) / 60, N'm ',
                    asdt.elapsed_time_seconds % 60, N's'
                ),
            seconds_since_last_request =
                DATEDIFF
                (
                    SECOND,
                    ses.last_request_end_time,
                    SYSDATETIME()
                ),
            transaction_begin_time =
                dtat.transaction_begin_time,
            max_version_chain_traversed =
                asdt.max_version_chain_traversed,
            transaction_sequence_num =
                asdt.transaction_sequence_num,
            transaction_name =
                dtat.name,
            sql_handle =
                dconn.most_recent_sql_handle
        FROM @snapshot_transactions AS asdt
        JOIN sys.dm_exec_sessions AS ses
          ON ses.session_id = asdt.session_id
        LEFT JOIN sys.dm_tran_active_transactions AS dtat
          ON dtat.transaction_id = asdt.transaction_id
        OUTER APPLY
        (
            /* A MARS session has more than one connection row: take the one read last */
            SELECT TOP (1)
                ec.most_recent_sql_handle
            FROM sys.dm_exec_connections AS ec
            WHERE ec.session_id = asdt.session_id
            ORDER BY
                ec.last_read DESC
        ) AS dconn
        OPTION(RECOMPILE, MAXDOP 1);

        INSERT
            #pressure_detector_statements
        (
            query_handle
        )
        SELECT DISTINCT
            vsbr.sql_handle
        FROM @version_store_blocker_rows AS vsbr
        WHERE vsbr.sql_handle IS NOT NULL
        OPTION(RECOMPILE, MAXDOP 1);

        /*XACT_ABORT is off so a lock timeout does not doom a caller's transaction*/
        SET XACT_ABORT OFF;

        EXECUTE sys.sp_executesql
            @read_statements_sql;

        SET XACT_ABORT ON;

        SELECT
            @unread_statements = COUNT_BIG(*)
        FROM #pressure_detector_statements AS s
        WHERE s.is_read = 0;

        IF @unread_statements > 0
        BEGIN
            RAISERROR(N'The text of %I64d statement(s) of sessions that hold the version store could not be read in time and is NULL: a transaction that altered a procedure is probably open.', 10, 1, @unread_statements) WITH NOWAIT;
        END;

        UPDATE
            vsbr
        SET
            vsbr.query_text = dest.text,
            vsbr.has_half_pair =
                CASE
                    WHEN PATINDEX(@surrogate_any, t.text) = 0
                    THEN 0
                    WHEN PATINDEX(@surrogate_high_unpaired, t.text) > 0
                    OR   PATINDEX(@surrogate_low_unpaired, t.text) > 0
                    OR   PATINDEX(@surrogate_high_at_end, t.text) > 0
                    OR   PATINDEX(@surrogate_low_at_start, t.text) > 0
                    THEN 1
                    ELSE 0
                END
        FROM @version_store_blocker_rows AS vsbr
        JOIN #pressure_detector_statements AS dest
          ON dest.query_handle = vsbr.sql_handle
        CROSS APPLY
        (
            SELECT
                text =
                    dest.text COLLATE Latin1_General_BIN2
        ) AS t
        OPTION(RECOMPILE, MAXDOP 1);

        /*
        FOR XML fails with error 6841 on half of a surrogate pair (half an
        emoji). Put ? in the place of each one, rebuilding the text once from
        the bytes of its characters in hex.
        */
        IF EXISTS
        (
            SELECT
                1/0
            FROM @version_store_blocker_rows AS vsbr
            WHERE vsbr.has_half_pair = 1
        )
        BEGIN
            UPDATE
                vsbr
            SET
                vsbr.query_text =
                    CONVERT(nvarchar(max), CONVERT(varbinary(max), x.hex, 2))
            FROM @version_store_blocker_rows AS vsbr
            CROSS APPLY
            (
                SELECT
                    text =
                        vsbr.query_text COLLATE Latin1_General_BIN2
            ) AS t
            CROSS APPLY
            (
                SELECT
                    hex =
                    (
                        SELECT
                            CASE
                                /* a high half with no low half after it */
                                WHEN u.this_unit BETWEEN 55296 AND 56319
                                AND  ISNULL(u.next_unit, 0) NOT BETWEEN 56320 AND 57343
                                THEN '3F00'
                                /* a low half with no high half before it */
                                WHEN u.this_unit BETWEEN 56320 AND 57343
                                AND  ISNULL(u.previous_unit, 0) NOT BETWEEN 55296 AND 56319
                                THEN '3F00'
                                ELSE CONVERT(char(4), CONVERT(binary(2), SUBSTRING(t.text, n.n, 1)), 2)
                            END
                        FROM
                        (
                            SELECT TOP (DATALENGTH(t.text) / 2)
                                n =
                                    ROW_NUMBER() OVER
                                    (
                                        ORDER BY
                                            1/0
                                    )
                            FROM sys.all_columns AS ac1
                            CROSS JOIN sys.all_columns AS ac2
                        ) AS n
                        CROSS APPLY
                        (
                            SELECT
                                previous_unit = UNICODE(SUBSTRING(t.text, n.n - 1, 1)),
                                this_unit = UNICODE(SUBSTRING(t.text, n.n, 1)),
                                next_unit = UNICODE(SUBSTRING(t.text, n.n + 1, 1))
                        ) AS u
                        ORDER BY
                            n.n
                        FOR
                            XML
                            PATH(''),
                            TYPE
                    ).value('.', 'varchar(max)')
            ) AS x
            WHERE vsbr.has_half_pair = 1
            OPTION(RECOMPILE, MAXDOP 1);
        END;

        SELECT
            @version_store_blockers =
                (
                    SELECT
                        vsbr.session_id,
                        vsbr.database_context,
                        vsbr.login_name,
                        vsbr.host_name,
                        vsbr.program_name,
                        vsbr.session_status,
                        vsbr.open_transaction_count,
                        vsbr.isolation_level,
                        vsbr.is_snapshot_transaction,
                        vsbr.transaction_age,
                        vsbr.elapsed_seconds,
                        vsbr.seconds_since_last_request,
                        vsbr.transaction_begin_time,
                        vsbr.max_version_chain_traversed,
                        vsbr.transaction_sequence_num,
                        vsbr.transaction_name,
                        last_query =
                            (
                                SELECT
                                    [processing-instruction(query)] =
                                        REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                                        REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                                        REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                                        REPLACE(REPLACE(REPLACE(
                                            vsbr.query_text COLLATE Latin1_General_BIN2,
                                        NCHAR(65535), N'?'), NCHAR(65534), N'?'),
                                        NCHAR(31), N'?'), NCHAR(30), N'?'), NCHAR(29), N'?'), NCHAR(28), N'?'), NCHAR(27), N'?'), NCHAR(26), N'?'), NCHAR(25), N'?'), NCHAR(24), N'?'), NCHAR(23), N'?'), NCHAR(22), N'?'),
                                        NCHAR(21), N'?'), NCHAR(20), N'?'), NCHAR(19), N'?'), NCHAR(18), N'?'), NCHAR(17), N'?'), NCHAR(16), N'?'), NCHAR(15), N'?'), NCHAR(14), N'?'), NCHAR(12), N'?'),
                                        NCHAR(11), N'?'), NCHAR(8), N'?'), NCHAR(7), N'?'), NCHAR(6), N'?'), NCHAR(5), N'?'), NCHAR(4), N'?'), NCHAR(3), N'?'), NCHAR(2), N'?'), NCHAR(1), N'?'), NCHAR(0), N'?'),
                                        N'<?', N'??'), N'?>', N'? >')
                                FOR XML
                                    PATH(''),
                                    TYPE
                            )
                    FROM @version_store_blocker_rows AS vsbr
                    ORDER BY
                        vsbr.elapsed_seconds DESC
                    FOR XML
                        PATH('version_store_blockers'),
                        TYPE
                )
        OPTION(RECOMPILE, MAXDOP 1);

        SELECT
            tempdb_info =
                (
                    SELECT
                        tempdb_configuration =
                            @tempdb_configuration,
                        tempdb_space_used =
                            @tempdb_space_used,
                        tempdb_query_activity =
                            @tempdb_query_activity,
                        version_store_blockers =
                            @version_store_blockers
                    FOR XML
                        PATH('tempdb'),
                        TYPE
                )
        OPTION(RECOMPILE, MAXDOP 1);
    END; /*End tempdb check*/

    /*Memory info, utilization and usage*/
    IF
    (
        @what_to_check IN ('all', 'memory')
    AND @pass = 1
    )
    BEGIN
        IF @debug = 1
        BEGIN
            RAISERROR('Checking memory pressure', 0, 1) WITH NOWAIT;
        END;

        /*
        See buffer pool size, along with stolen memory
        and top non-buffer pool consumers
        */
        /*
        The clerk rows and the stolen memory counter are copied first, with no
        sort or aggregate, so those reads need no memory grant. Read straight
        from the views, the totals have an estimated cost in the thousands on
        2016 to 2019, and the statement then waits for memory with the queries
        that are being looked for.
        */
        CREATE TABLE
            #pressure_detector_memory_clerks
        (
            type nvarchar(60) NULL,
            memory_node_id smallint NULL,
            pages_kb bigint NULL
        );

        CREATE TABLE
            #pressure_detector_stolen_memory
        (
            counter_name nvarchar(128) NULL,
            cntr_value bigint NULL
        );

        INSERT
            #pressure_detector_stolen_memory
        (
            counter_name,
            cntr_value
        )
        SELECT
            dopc.counter_name,
            dopc.cntr_value
        FROM sys.dm_os_performance_counters AS dopc
        WHERE dopc.counter_name LIKE N'Stolen Server%'
        OPTION(MAXDOP 1, RECOMPILE);

        DECLARE
            @clerk_sql nvarchar(max) = N'';

        SET @clerk_sql += N'
        SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

        INSERT
            #pressure_detector_memory_clerks
        (
            type,
            memory_node_id,
            pages_kb
        )
        SELECT
            domc.type,
            domc.memory_node_id,
            ' +
            CASE @pages_kb
                 WHEN 1
                 THEN N'domc.pages_kb'
                 ELSE N'domc.single_pages_kb + domc.multi_pages_kb'
            END + N'
        FROM sys.dm_os_memory_clerks AS domc
        OPTION(MAXDOP 1, RECOMPILE);';

        IF @debug = 1
        BEGIN
            PRINT @clerk_sql;
        END;

        EXECUTE sys.sp_executesql
            @clerk_sql;

        SET @pool_sql += N'
        SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

        SELECT
            memory_source =
                N''Buffer Pool Memory'',
            memory_consumer =
                domc.type COLLATE DATABASE_DEFAULT,
            memory_consumed_gb =
                CONVERT
                (
                    decimal(38, 2),
                    SUM(domc.pages_kb) / 1024. / 1024.
                )
        FROM #pressure_detector_memory_clerks AS domc
        WHERE domc.type = N''MEMORYCLERK_SQLBUFFERPOOL''
        AND   domc.memory_node_id < 64
        GROUP BY
            domc.type

        UNION ALL

        SELECT
            memory_source =
                N''Non-Buffer Pool Memory: Total'',
            memory_consumer =
                RTRIM
                (
                    REPLACE
                    (
                        dopc.counter_name,
                        N'' (KB)'',
                        N''''
                    )
                ),
            memory_consumed_gb =
                CONVERT
                (
                    decimal(38, 2),
                    dopc.cntr_value / 1024. / 1024.
                )
        FROM #pressure_detector_stolen_memory AS dopc

        UNION ALL

        SELECT
            memory_source =
                N''Non-Buffer Pool Memory: Top Five'',
            memory_consumer =
                x.type,
            memory_consumed_gb =
                x.memory_used_gb
        FROM
        (
            SELECT TOP (5)
                domc.type,
                memory_used_gb =
                    CONVERT
                    (
                        decimal(38, 2),
                        SUM(domc.pages_kb) / 1024. / 1024.
                    )
            FROM #pressure_detector_memory_clerks AS domc
            WHERE domc.type <> N''MEMORYCLERK_SQLBUFFERPOOL''
            GROUP BY
                domc.type
            HAVING
                SUM(domc.pages_kb) / 1024. / 1024. > 0.
            ORDER BY
                memory_used_gb DESC
        ) AS x
        OPTION(MAXDOP 1, RECOMPILE);
        ';

        IF @debug = 1
        BEGIN
            PRINT @pool_sql;
        END;

        IF @log_to_table = 0
        BEGIN
            EXECUTE sys.sp_executesql
                @pool_sql;
        END;

        IF @log_to_table = 1
        BEGIN
            SET @insert_sql = N'
                SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;
                INSERT INTO ' + @log_table_memory_consumers + N'
                (
                    memory_source,
                    memory_consumer,
                    memory_consumed_gb
                )
                ' +
                REPLACE
                (
                    @pool_sql,
                    N'SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;',
                    N''
                );

            IF @debug = 1
            BEGIN
                SET @print_position = 1;

                WHILE @print_position <= DATALENGTH(@insert_sql) / 2
                BEGIN
                    PRINT SUBSTRING(@insert_sql, @print_position, 4000);
                    SET @print_position += 4000;
                END;
            END;

            EXECUTE sys.sp_executesql
                @insert_sql;
        END;

        /*Checking total database size*/
        IF @azure = 1
        BEGIN
            SELECT
                @database_size_out = N'
                SELECT
                    @database_size_out_gb =
                        CONVERT
                        (
                            decimal(19, 2),
                            SUM
                            (
                                CONVERT
                                (
                                    bigint,
                                    df.size
                                )
                            ) * 8.0 / 1024.0 / 1024.0
                        )
                FROM sys.database_files AS df
                OPTION(MAXDOP 1, RECOMPILE);';
        END;
        IF @azure = 0
        BEGIN
            SELECT
                @database_size_out = N'
                SELECT
                    @database_size_out_gb =
                        CONVERT
                        (
                            decimal(19, 2),
                            SUM
                            (
                                CONVERT
                                (
                                    bigint,
                                    mf.size
                                )
                            ) * 8.0 / 1024.0 / 1024.0
                        )
                FROM sys.master_files AS mf
                WHERE mf.database_id > 4
                AND   NOT EXISTS
                      (
                          SELECT
                              1/0
                          FROM sys.databases AS d
                          WHERE d.database_id = mf.database_id
                          AND   d.source_database_id IS NOT NULL
                      )
                OPTION(MAXDOP 1, RECOMPILE);';
        END;

        EXECUTE sys.sp_executesql
            @database_size_out,
          N'@database_size_out_gb nvarchar(10) OUTPUT',
            @database_size_out_gb OUTPUT;

        /*Check physical memory in the server*/
        IF @azure = 0
        BEGIN
            SELECT
                @total_physical_memory_gb =
                    CEILING(dosm.total_physical_memory_kb / 1024. / 1024.)
                FROM sys.dm_os_sys_memory AS dosm
                OPTION(MAXDOP 1, RECOMPILE);
        END;
        IF @azure = 1
        BEGIN
            SELECT
                @total_physical_memory_gb =
                    SUM(osi.committed_target_kb / 1024. / 1024.)
            FROM sys.dm_os_sys_info AS osi
            OPTION(MAXDOP 1, RECOMPILE);
        END;

        /*
        Checking for low memory indicators.
        The records are read with no sort and their values put into plain
        columns, then the XML is made from those. One statement that sorts
        the XML itself has a high cost, and its memory grant waits with the
        grants of the queries that are being looked for. The record column is
        xml so that no plan can sort by it, which would take a grant too.
        */
        DECLARE
            @monitor_records table
        (
            record_ms_ticks bigint NOT NULL,
            record xml NULL
        );

        DECLARE
            @low_memory_samples table
        (
            sample_time datetime NULL,
            notification_type varchar(50) NULL,
            indicators_process integer NULL,
            indicators_system integer NULL,
            physical_memory_available_gb decimal(19, 2) NULL,
            virtual_memory_available_gb decimal(19, 2) NULL
        );

        INSERT
            @monitor_records
        (
            record_ms_ticks,
            record
        )
        SELECT
            dorb.timestamp,
            dorb.record
        FROM sys.dm_os_ring_buffers AS dorb
        WHERE dorb.ring_buffer_type = N'RING_BUFFER_RESOURCE_MONITOR'
        OPTION(MAXDOP 1, RECOMPILE);

        INSERT
            @low_memory_samples
        (
            sample_time,
            notification_type,
            indicators_process,
            indicators_system,
            physical_memory_available_gb,
            virtual_memory_available_gb
        )
        SELECT
            sample_time =
                CONVERT
                (
                    datetime,
                    DATEADD
                    (
                        SECOND,
                        (t.record_ms_ticks - osi.ms_ticks) / 1000,
                        SYSDATETIME()
                    )
                ),
            notification_type =
                t.record.value('(/Record/ResourceMonitor/Notification)[1]', 'varchar(50)'),
            indicators_process =
                t.record.value('(/Record/ResourceMonitor/IndicatorsProcess)[1]', 'integer'),
            indicators_system =
                t.record.value('(/Record/ResourceMonitor/IndicatorsSystem)[1]', 'integer'),
            physical_memory_available_gb =
                CONVERT(decimal(19, 2), t.record.value('(/Record/MemoryRecord/AvailablePhysicalMemory)[1]', 'bigint') / 1024.0 / 1024.0),
            virtual_memory_available_gb =
                CONVERT(decimal(19, 2), t.record.value('(/Record/MemoryRecord/AvailableVirtualAddressSpace)[1]', 'bigint') / 1024.0 / 1024.0)
        FROM sys.dm_os_sys_info AS osi
        CROSS JOIN @monitor_records AS t
        OPTION(MAXDOP 1, RECOMPILE);

        SELECT
            @low_memory =
                x.low_memory
        FROM
        (
            SELECT
                lms.sample_time,
                lms.notification_type,
                lms.indicators_process,
                lms.indicators_system,
                lms.physical_memory_available_gb,
                lms.virtual_memory_available_gb
            FROM @low_memory_samples AS lms
            WHERE lms.notification_type IN
                  (
                      'RESOURCE_MEMPHYSICAL_LOW',
                      'RESOURCE_MEMVIRTUAL_LOW'
                  )
            AND
              (
                  lms.indicators_process > 1
               OR lms.indicators_system > 1
              )
            ORDER BY
                lms.sample_time DESC
            FOR XML
                PATH('memory'),
                TYPE
        ) AS x (low_memory)
        OPTION(MAXDOP 1, RECOMPILE);

        IF @low_memory IS NULL
        BEGIN
            SELECT
                @low_memory =
                (
                    SELECT
                        N'No RESOURCE_MEMPHYSICAL_LOW indicators detected'
                    FOR XML
                        PATH(N'memory'),
                        TYPE
                );
        END;

        DECLARE
            @memory_grant_cap_sql nvarchar(max),
            @semaphore_read_sql nvarchar(max),
            @semaphore_sql nvarchar(max);

        SELECT
            @cache_sql += N'
        SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

        SELECT
            @cache_xml =
                x.c
        FROM
        (
            SELECT TOP (20)
                name =
                    CASE
                        WHEN domcc.name LIKE N''%UserStore%''
                        THEN N''UserStore''
                        WHEN domcc.name LIKE N''ObjPerm%''
                        THEN N''ObjPerm''
                        ELSE domcc.name
                    END,
                pages_gb =
                    CONVERT
                    (
                        decimal(38, 2),
                        SUM
                        (' +
                            CASE
                                @pages_kb
                                WHEN 1
                                THEN N'
                            domcc.pages_kb'
                                ELSE N'
                            domcc.single_pages_kb +
                            domcc.multi_pages_kb'
                            END + N'
                        ) / 1024. / 1024.
                    ),
                pages_in_use_gb =
                    ISNULL
                    (
                        CONVERT
                        (
                            decimal(38, 2),
                            SUM
                            (' +
                                CASE
                                    @pages_kb
                                    WHEN 1
                                    THEN N'
                                ISNULL(domcc.pages_in_use_kb, 0)'
                                    ELSE N'
                                ISNULL
                                (
                                    domcc.single_pages_in_use_kb +
                                    domcc.multi_pages_in_use_kb,
                                    0
                                )'
                                END + N'
                            ) / 1024. / 1024.
                        ),
                        N''0.00''
                    ),
                entries_count =
                    FORMAT(SUM(domcc.entries_count), ''N0''),
                entries_in_use_count =
                    FORMAT(SUM(domcc.entries_in_use_count), ''N0'')
            FROM sys.dm_os_memory_cache_counters AS domcc
            WHERE domcc.name NOT IN
            (
                N''msdb'',
                N''model_replicatedmaster'',
                N''model_msdb'',
                N''model'',
                N''master'',
                N''mssqlsystemresource''
            )
            GROUP BY
                    CASE
                        WHEN domcc.name LIKE N''%UserStore%''
                        THEN N''UserStore''
                        WHEN domcc.name LIKE N''ObjPerm%''
                        THEN N''ObjPerm''
                        ELSE domcc.name
                    END
            HAVING
                SUM
                (' +
                    CASE
                        @pages_kb
                        WHEN 1
                        THEN N'
                    domcc.pages_kb'
                        ELSE N'
                    domcc.single_pages_kb +
                    domcc.multi_pages_kb'
                    END + N'
                ) / 1024. / 1024. >= 0.005
            ORDER BY
                SUM
                (' +
                    CASE
                        @pages_kb
                        WHEN 1
                        THEN N'
                    domcc.pages_kb'
                        ELSE N'
                    domcc.single_pages_kb +
                    domcc.multi_pages_kb'
                    END + N'
                ) DESC
            FOR XML
                PATH(''cache''),
                TYPE
        ) AS x (c)
        OPTION(MAXDOP 1, RECOMPILE);
        ';

        IF @debug = 1
        BEGIN
            PRINT @cache_sql;
        END;

        IF @log_to_table = 0
        BEGIN
        EXECUTE sys.sp_executesql
            @cache_sql,
          N'@cache_xml xml OUTPUT',
            @cache_xml OUTPUT;
        END;

        IF @cache_xml IS NULL
        BEGIN
            SELECT
                @cache_xml =
                (
                    SELECT
                        N'No significant caches detected'
                    FOR XML
                        PATH(N'cache'),
                        TYPE
                );
        END;

        IF @health_history = 1
        BEGIN
            /*
            OPENJSON needs compatibility level 130, and a statement compiles
            at the level of the database it runs in. Below 130 the query runs
            through tempdb, which is normally at the engine's own level.
            */
            SELECT
                @history_level =
                    MAX(CASE WHEN d.name = DB_NAME() THEN d.compatibility_level ELSE 0 END),
                @history_tempdb_level =
                    MAX(CASE WHEN d.name = N'tempdb' THEN d.compatibility_level ELSE 0 END)
            FROM sys.databases AS d
            WHERE d.name IN (DB_NAME(), N'tempdb')
            OPTION(MAXDOP 1, RECOMPILE);

            SET @history_sql = N'
                SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

                SELECT
                    @health_history_xml =
                    (
                        SELECT TOP (9223372036854775807)
                            hh.snapshot_time,
                            hh.severity_level,
                            hh.allocation_potential_memory_mb,
                            hh.reclaimable_cache_memory_mb,
                            oj.clerk_type,
                            oj.pages_allocated_kb
                        FROM sys.dm_os_memory_health_history AS hh
                        CROSS APPLY
                            OPENJSON
                                (hh.top_memory_clerks)
                            WITH
                            (
                                clerk_type sysname N''$.clerk_type'',
                                pages_allocated_kb bigint N''$.pages_allocated_kb''
                            ) AS oj
                        WHERE hh.severity_level > 1
                        ORDER BY
                            hh.snapshot_time DESC,
                            oj.pages_allocated_kb DESC
                        FOR XML
                            PATH(''health_history''),
                            TYPE
                    );
                ';

            /*
            A failure here never ends the run
            */
            BEGIN TRY
                IF @history_level >= 130
                BEGIN
                    EXECUTE sys.sp_executesql
                        @history_sql,
                      N'@health_history_xml xml OUTPUT',
                        @health_history_xml OUTPUT;
                END;
                ELSE IF @history_tempdb_level >= 130
                BEGIN
                    EXECUTE tempdb.sys.sp_executesql
                        @history_sql,
                      N'@health_history_xml xml OUTPUT',
                        @health_history_xml OUTPUT;
                END;
                ELSE
                BEGIN
                    SET @history_note =
                        N'Memory clerks are not shown: OPENJSON needs compatibility level 130, and neither this database nor tempdb is known to be there.';
                END;
            END TRY
            BEGIN CATCH
                SET @history_note =
                    N'Memory clerks are not shown: ' + ERROR_MESSAGE();
            END CATCH;

            /*
            The history without the memory clerks, and a line that says why
            */
            IF @history_note IS NOT NULL
            BEGIN
                SET @history_sql = N'
                SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

                SELECT
                    @health_history_xml =
                    (
                        SELECT TOP (9223372036854775807)
                            hh.snapshot_time,
                            hh.severity_level,
                            hh.allocation_potential_memory_mb,
                            hh.reclaimable_cache_memory_mb
                        FROM sys.dm_os_memory_health_history AS hh
                        WHERE hh.severity_level > 1
                        ORDER BY
                            hh.snapshot_time DESC
                        FOR XML
                            PATH(''health_history''),
                            TYPE
                    );
                ';

                BEGIN TRY
                    EXECUTE sys.sp_executesql
                        @history_sql,
                      N'@health_history_xml xml OUTPUT',
                        @history_rows_xml OUTPUT;
                END TRY
                BEGIN CATCH
                    SET @history_note =
                        N'Memory health history could not be read: ' + ERROR_MESSAGE();
                END CATCH;

                SELECT
                    @health_history_xml =
                    (
                        SELECT
                            (
                                SELECT
                                    note = @history_note
                                FOR XML
                                    PATH(N'health_history'),
                                    TYPE
                            ),
                            @history_rows_xml
                        FOR XML
                            PATH(N''),
                            TYPE
                    );
            END;
        END;

        /*
        A history with rows but none over severity 1 is a healthy one
        */
        IF  @health_history_xml IS NULL
        AND @health_history = 1
        BEGIN
            EXECUTE sys.sp_executesql
                N'
                SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

                IF  EXISTS (SELECT 1/0 FROM sys.dm_os_memory_health_history AS hh)
                AND NOT EXISTS (SELECT 1/0 FROM sys.dm_os_memory_health_history AS hh WHERE hh.severity_level > 1)
                BEGIN
                    SELECT
                        @health_history_xml =
                        (
                            SELECT
                                N''No medium or high severity memory health history''
                            FOR XML
                                PATH(N''history''),
                                TYPE
                        );
                END;',
              N'@health_history_xml xml OUTPUT',
                @health_history_xml OUTPUT;
        END;

        IF @health_history_xml IS NULL
        BEGIN
            SELECT
                @health_history_xml =
                (
                    SELECT
                        N'No memory health history available'
                    FOR XML
                        PATH(N'history'),
                        TYPE
                );
        END;

        IF @log_to_table = 0
        BEGIN
            SELECT
                low_memory =
                    @low_memory,
                cache_memory =
                    @cache_xml,
                memory_health_history =
                    @health_history_xml;
        END;

        /*
        The _numeric column (2019+) keeps the fraction of a cap
        */
        SET @memory_grant_cap_sql = N'
        SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

        SELECT
            @memory_grant_cap =
            (
                SELECT
                    group_name =
                        drgwg.name,
                    max_grant_percent =
                        ' +
            CASE
                WHEN EXISTS
                     (
                         SELECT
                             1/0
                         FROM sys.all_columns AS ac
                         WHERE ac.object_id = OBJECT_ID(N'sys.dm_resource_governor_workload_groups')
                         AND   ac.name = N'request_max_memory_grant_percent_numeric'
                     )
                THEN N'FORMAT(drgwg.request_max_memory_grant_percent_numeric, ''0.######'')'
                ELSE N'drgwg.request_max_memory_grant_percent'
            END + N'
                FROM sys.dm_resource_governor_workload_groups AS drgwg
                FOR XML
                    PATH(''''),
                    TYPE
            )
        OPTION(MAXDOP 1, RECOMPILE);';

        EXECUTE sys.sp_executesql
            @memory_grant_cap_sql,
          N'@memory_grant_cap xml OUTPUT',
            @memory_grant_cap OUTPUT;

        IF @memory_grant_cap IS NULL
        BEGIN
            SELECT
                @memory_grant_cap =
                (

                    SELECT
                        x.*
                    FROM
                    (
                        SELECT
                            group_name =
                                N'internal',
                            max_grant_percent =
                                25

                        UNION ALL

                        SELECT
                            group_name =
                                N'default',
                            max_grant_percent =
                                25
                    ) AS x
                    FOR XML
                        PATH(''),
                        TYPE
                );
        END;

        /*
        Read first, with no sort or hash: a grant of its own would be counted
        */
        SET @semaphore_read_sql = N'
        SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

        DECLARE
            @semaphores table
        (
            resource_semaphore_id smallint,
            target_memory_kb bigint,
            max_target_memory_kb bigint,
            total_memory_kb bigint,
            available_memory_kb bigint,
            granted_memory_kb bigint,
            used_memory_kb bigint,
            grantee_count integer,
            waiter_count integer,
            timeout_error_count bigint,
            forced_grant_count bigint,
            pool_id integer
        );

        INSERT
            @semaphores
        (
            resource_semaphore_id,
            target_memory_kb,
            max_target_memory_kb,
            total_memory_kb,
            available_memory_kb,
            granted_memory_kb,
            used_memory_kb,
            grantee_count,
            waiter_count,
            timeout_error_count,
            forced_grant_count,
            pool_id
        )
        SELECT
            deqrs.resource_semaphore_id,
            deqrs.target_memory_kb,
            deqrs.max_target_memory_kb,
            deqrs.total_memory_kb,
            deqrs.available_memory_kb,
            deqrs.granted_memory_kb,
            deqrs.used_memory_kb,
            deqrs.grantee_count,
            deqrs.waiter_count,
            deqrs.timeout_error_count,
            deqrs.forced_grant_count,
            deqrs.pool_id
        FROM sys.dm_exec_query_resource_semaphores AS deqrs
        OPTION(MAXDOP 1, RECOMPILE);
        ';

        SELECT
            @resource_semaphores += N'
        SELECT
            deqrs.resource_semaphore_id,
            total_database_size_gb =
                @database_size_out_gb,
            total_physical_memory_gb =
                @total_physical_memory_gb,
            max_server_memory_gb =
                (
                    SELECT
                        CONVERT
                        (
                            decimal(19, 2),
                            CONVERT(bigint, c.value_in_use) / 1024.0
                        )
                    FROM sys.configurations AS c
                    WHERE c.name = N''max server memory (MB)''
                ),
            max_memory_grant_cap =
                @memory_grant_cap,
            memory_model =
                (
                    SELECT
                        osi.sql_memory_model_desc
                    FROM sys.dm_os_sys_info AS osi
                ),
            target_memory_gb =
                CONVERT
                (
                    decimal(38, 2),
                    (deqrs.target_memory_kb / 1024. / 1024.)
                ),
            max_target_memory_gb =
                CONVERT(
                    decimal(38, 2),
                    (deqrs.max_target_memory_kb / 1024. / 1024.)
                ),
            total_memory_gb =
                CONVERT
                (
                    decimal(38, 2),
                    (deqrs.total_memory_kb / 1024. / 1024.)
                ),
            available_memory_gb =
                CONVERT
                (
                    decimal(38, 2),
                    (deqrs.available_memory_kb / 1024. / 1024.)
                ),
            granted_memory_gb =
                CONVERT
                (
                    decimal(38, 2),
                    (deqrs.granted_memory_kb / 1024. / 1024.)
                ),
            used_memory_gb =
                CONVERT
                (
                    decimal(38, 2),
                    (deqrs.used_memory_kb / 1024. / 1024.)
                ),
            deqrs.grantee_count,
            deqrs.waiter_count,
            deqrs.timeout_error_count,
            deqrs.forced_grant_count,
            wg.total_reduced_memory_grant_count,
            deqrs.pool_id
        FROM @semaphores AS deqrs
        CROSS APPLY
        (
            SELECT
                total_reduced_memory_grant_count =
                    SUM(wg.total_reduced_memgrant_count)
            FROM sys.dm_resource_governor_workload_groups AS wg
            WHERE wg.pool_id = deqrs.pool_id
        ) AS wg
        WHERE deqrs.max_target_memory_kb IS NOT NULL
        OR    /*the small query semaphore, only when something is on it*/
              (
                  deqrs.resource_semaphore_id = 1
              AND (
                      deqrs.grantee_count > 0
                   OR deqrs.waiter_count > 0
                   OR deqrs.timeout_error_count > 0
                  )
              )
        ORDER BY
            deqrs.pool_id,
            deqrs.resource_semaphore_id
        OPTION(MAXDOP 1, RECOMPILE);
        ';

        IF @log_to_table = 0
        BEGIN
            SET @semaphore_sql = @semaphore_read_sql + @resource_semaphores;

            EXECUTE sys.sp_executesql
                @semaphore_sql,
              N'@database_size_out_gb nvarchar(10),
                @total_physical_memory_gb bigint,
                @memory_grant_cap xml',
                @database_size_out_gb,
                @total_physical_memory_gb,
                @memory_grant_cap;
        END

        IF @log_to_table = 1
        BEGIN
            SET @insert_sql = @semaphore_read_sql + N'
                INSERT INTO ' + @log_table_memory + N'
                (
                    resource_semaphore_id,
                    total_database_size_gb,
                    total_physical_memory_gb,
                    max_server_memory_gb,
                    max_memory_grant_cap,
                    memory_model,
                    target_memory_gb,
                    max_target_memory_gb,
                    total_memory_gb,
                    available_memory_gb,
                    granted_memory_gb,
                    used_memory_gb,
                    grantee_count,
                    waiter_count,
                    timeout_error_count,
                    forced_grant_count,
                    total_reduced_memory_grant_count,
                    pool_id
                )' +
                @resource_semaphores;

            IF @debug = 1
            BEGIN
                SET @print_position = 1;

                WHILE @print_position <= DATALENGTH(@insert_sql) / 2
                BEGIN
                    PRINT SUBSTRING(@insert_sql, @print_position, 4000);
                    SET @print_position += 4000;
                END;
            END;

            EXECUTE sys.sp_executesql
                @insert_sql,
              N'@database_size_out_gb nvarchar(10),
                @total_physical_memory_gb bigint,
                @memory_grant_cap xml',
                @database_size_out_gb,
                @total_physical_memory_gb,
                @memory_grant_cap;
        END;
    END; /*End memory checks*/

    /*
    The query_text column of both lists of running queries.
    The statement is cut out first, so a huge batch costs nothing.
    Half of a surrogate pair makes FOR XML fail with error 6841, so a text
    that has one is rebuilt from the hex of its characters, with ? for the half.
    */
    DECLARE
        @query_text_sql nvarchar(max) =
            CONVERT
            (
                nvarchar(max),
                N'
            query_text =
                (
                    SELECT
                        [processing-instruction(query)] =
                            CASE
                                WHEN t.query_text NOT LIKE N''%['' + NCHAR(55296) + N''-'' + NCHAR(57343) + N'']%''
                                THEN t.query_text
                                WHEN t.query_text LIKE N''%['' + NCHAR(55296) + N''-'' + NCHAR(56319) + N''][^'' + NCHAR(56320) + N''-'' + NCHAR(57343) + N'']%''
                                OR   t.query_text LIKE N''%[^'' + NCHAR(55296) + N''-'' + NCHAR(56319) + N'']['' + NCHAR(56320) + N''-'' + NCHAR(57343) + N'']%''
                                OR   t.query_text LIKE N''%['' + NCHAR(55296) + N''-'' + NCHAR(56319) + N'']''
                                OR   t.query_text LIKE N''['' + NCHAR(56320) + N''-'' + NCHAR(57343) + N'']%''
                                THEN
                                    CONVERT
                                    (
                                        nvarchar(max),
                                        CONVERT
                                        (
                                            varbinary(max),
                                            (
                                                SELECT
                                                    CASE
                                                        WHEN u.this_unit BETWEEN 55296 AND 56319
                                                        AND  ISNULL(u.next_unit, 0) NOT BETWEEN 56320 AND 57343
                                                        THEN ''3F00''
                                                        WHEN u.this_unit BETWEEN 56320 AND 57343
                                                        AND  ISNULL(u.previous_unit, 0) NOT BETWEEN 55296 AND 56319
                                                        THEN ''3F00''
                                                        ELSE CONVERT(char(4), CONVERT(binary(2), SUBSTRING(t.query_text, n.n, 1)), 2)
                                                    END
                                                FROM
                                                (
                                                    SELECT TOP (DATALENGTH(t.query_text) / 2)
                                                        n =
                                                            ROW_NUMBER() OVER
                                                            (
                                                                ORDER BY
                                                                    1/0
                                                            )
                                                    /* 16 to the 6th power rows, more than any statement has characters here */
                                                    FROM (VALUES (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0)) AS v1 (x)
                                                    CROSS JOIN (VALUES (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0)) AS v2 (x)
                                                    CROSS JOIN (VALUES (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0)) AS v3 (x)
                                                    CROSS JOIN (VALUES (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0)) AS v4 (x)
                                                    CROSS JOIN (VALUES (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0)) AS v5 (x)
                                                    CROSS JOIN (VALUES (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0)) AS v6 (x)
                                                ) AS n
                                                CROSS APPLY
                                                (
                                                    SELECT
                                                        previous_unit = UNICODE(SUBSTRING(t.query_text, n.n - 1, 1)),
                                                        this_unit = UNICODE(SUBSTRING(t.query_text, n.n, 1)),
                                                        next_unit = UNICODE(SUBSTRING(t.query_text, n.n + 1, 1))
                                                ) AS u
                                                ORDER BY
                                                    n.n
                                                FOR
                                                    XML
                                                    PATH('''')
                                            ),
                                            2
                                        )
                                    )
                                ELSE t.query_text
                            END
                    FROM
                    (
                        /* the aggregate makes the text be computed once, not at every use */
                        SELECT
                            query_text =
                                MAX(z.q)
                        FROM
                        (
                            SELECT
                                q =
                                    REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                                    REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                                    REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                                    REPLACE(
                                        SUBSTRING
                                        (
                                            dest.text COLLATE Latin1_General_BIN2,
                                            (der.statement_start_offset / 2) + 1,
                                            (
                                                (
                                                    CASE
                                                        der.statement_end_offset
                                                        WHEN -1
                                                        THEN DATALENGTH(dest.text)
                                                        ELSE der.statement_end_offset
                                                    END
                                                    - der.statement_start_offset
                                                ) / 2
                                            ) + 1
                                        ),
                                    NCHAR(65535),N''?''),NCHAR(65534),N''?''),
                                    NCHAR(31),N''?''),NCHAR(30),N''?''),NCHAR(29),N''?''),NCHAR(28),N''?''),NCHAR(27),N''?''),NCHAR(26),N''?''),NCHAR(25),N''?''),NCHAR(24),N''?''),NCHAR(23),N''?''),NCHAR(22),N''?''),
                                    NCHAR(21),N''?''),NCHAR(20),N''?''),NCHAR(19),N''?''),NCHAR(18),N''?''),NCHAR(17),N''?''),NCHAR(16),N''?''),NCHAR(15),N''?''),NCHAR(14),N''?''),NCHAR(12),N''?''),NCHAR(11),N''?''),
                                    NCHAR(8),N''?''),NCHAR(7),N''?''),NCHAR(6),N''?''),NCHAR(5),N''?''),NCHAR(4),N''?''),NCHAR(3),N''?''),NCHAR(2),N''?''),NCHAR(1),N''?''),NCHAR(0),N''?''),
                                    N''<?'', N''??''), N''?>'', N''? >'')
                            /* no row for a request with no text, so MAX does not warn about a NULL */
                            WHERE dest.text IS NOT NULL
                            AND   der.statement_start_offset IS NOT NULL
                            AND   der.statement_end_offset IS NOT NULL
                        ) AS z
                    ) AS t
                    FOR XML
                        PATH(''''),
                        TYPE
                ),'
            );

    /*
    Track down queries currently asking for memory grants
    */
    IF
    (
        @skip_queries = 0
    AND @what_to_check IN ('all', 'memory')
    AND @pass = 1
    )
    BEGIN
        IF @debug = 1
        BEGIN
            RAISERROR('Checking queries with memory grants', 0, 1) WITH NOWAIT;
        END;

        SET @mem_sql += N'
        SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;
        SET LOCK_TIMEOUT 1000;

        SELECT
            deqmg.session_id,
            database_name =
                DB_NAME(ISNULL(der.database_id, ' +
              CASE
                  WHEN @skip_plan_xml = 0
                  THEN N'deqp.dbid'
                  ELSE N'dest.dbid'
              END + N')),
            [dd hh:mm:ss.mss] =
                CASE
                    WHEN e.is_seconds = 1
                    THEN CASE WHEN e.elapsed_time_ms / 86400 < 10 THEN ''0'' ELSE '''' END +
                         CONVERT(varchar(10), e.elapsed_time_ms / 86400) +
                         '' '' +
                         RIGHT(CONVERT(varchar(30), DATEADD(second, e.elapsed_time_ms, 0), 120), 8) +
                         ''.000''
                    ELSE CASE WHEN e.elapsed_time_ms / 86400000 < 10 THEN ''0'' ELSE '''' END +
                         CONVERT(varchar(10), e.elapsed_time_ms / 86400000) +
                         '' '' +
                         RIGHT(CONVERT(varchar(30), DATEADD(second, e.elapsed_time_ms / 1000, 0), 120), 8) +
                         ''.'' +
                         RIGHT(''000'' + CONVERT(varchar(3), e.elapsed_time_ms % 1000), 3)
                END,
'
            + @query_text_sql
            /*
            The pieces below add up to more than 4000 characters, so the
            concatenation starts from nvarchar(max)
            */
            + CONVERT(nvarchar(max), N'') +
              CASE
                  WHEN @skip_plan_xml = 0
                  THEN N'
            query_plan =
                 CASE
                     WHEN TRY_CAST(deqp.query_plan AS xml) IS NOT NULL
                     THEN TRY_CAST(deqp.query_plan AS xml)
                     WHEN TRY_CAST(deqp.query_plan AS xml) IS NULL
                     THEN
                         (
                             SELECT
                                 [processing-instruction(query_plan)] =
                                     N''-- '' + NCHAR(13) + NCHAR(10) +
                                     N''-- This is a huge query plan.'' + NCHAR(13) + NCHAR(10) +
                                     N''-- Remove the headers and footers, save it as a .sqlplan file, and re-open it.'' + NCHAR(13) + NCHAR(10) +
                                     NCHAR(13) + NCHAR(10) +
                                     REPLACE(deqp.query_plan, N''<RelOp'', NCHAR(13) + NCHAR(10) + N''<RelOp'') +
                                     NCHAR(13) + NCHAR(10) COLLATE Latin1_General_Bin2
                             FOR XML PATH(N''''),
                                     TYPE
                         )
                 END,' +
                  CASE
                      WHEN @live_plans = 1
                      THEN N'
            live_query_plan =
                deqs.query_plan,'
                      ELSE N''
                  END
                  /*
                  This ELSE is load-bearing: without it, @skip_plan_xml
                  = 1 makes the outer CASE return NULL, CONVERT of NULL
                  is NULL, and the whole @mem_sql string collapses to
                  NULL, silently discarding the entire "queries with
                  memory grants" result set. The CPU builder carries the
                  same ELSE for the same reason.
                  */
                  ELSE N''
              END +
                      N'
            deqmg.request_time,
            deqmg.grant_time,
            wait_time_seconds =
                (deqmg.wait_time_ms / 1000.),
            requested_memory_gb =
                CONVERT(decimal(38, 2), (deqmg.requested_memory_kb / 1024. / 1024.)),
            granted_memory_gb =
                CONVERT(decimal(38, 2), (deqmg.granted_memory_kb / 1024. / 1024.)),
            used_memory_gb =
                CONVERT(decimal(38, 2), (deqmg.used_memory_kb / 1024. / 1024.)),
            max_used_memory_gb =
                CONVERT(decimal(38, 2), (deqmg.max_used_memory_kb / 1024. / 1024.)),
            ideal_memory_gb =
                CONVERT(decimal(38, 2), (deqmg.ideal_memory_kb / 1024. / 1024.)),
            required_memory_gb =
                CONVERT(decimal(38, 2), (deqmg.required_memory_kb / 1024. / 1024.)),
            deqmg.queue_id,
            deqmg.wait_order,
            deqmg.is_next_candidate,
            waits.wait_type,
            wait_duration_seconds =
                (waits.wait_duration_ms / 1000.),
            deqmg.dop,' +
                CASE
                    WHEN @helpful_new_columns = 1
                    THEN N'
            deqmg.reserved_worker_count,
            deqmg.used_worker_count,'
                    ELSE N''
                END + N'
            deqmg.plan_handle
        FROM sys.dm_exec_query_memory_grants AS deqmg
        LEFT JOIN sys.dm_exec_requests AS der
          ON  der.session_id = deqmg.session_id
          AND der.request_id = deqmg.request_id
        OUTER APPLY
        (
            SELECT
                elapsed_time_ms =
                    CASE
                        WHEN DATEDIFF(HOUR, der.start_time, SYSDATETIME()) > 576
                        THEN DATEDIFF(SECOND, der.start_time, SYSDATETIME())
                        /* a request that started after SYSDATETIME() was read */
                        WHEN der.start_time > SYSDATETIME()
                        THEN 0
                        ELSE DATEDIFF(MILLISECOND, der.start_time, SYSDATETIME())
                    END,
                is_seconds =
                    CASE
                        WHEN DATEDIFF(HOUR, der.start_time, SYSDATETIME()) > 576
                        THEN 1
                        ELSE 0
                    END
        ) AS e
        OUTER APPLY
        (
            SELECT TOP (1)
                dowt.*
            FROM sys.dm_os_waiting_tasks AS dowt
            WHERE dowt.session_id = deqmg.session_id
            AND   EXISTS
                  (
                      SELECT
                          1/0
                      FROM sys.dm_os_tasks AS dot
                      WHERE dot.task_address = dowt.waiting_task_address
                      AND   dot.request_id = deqmg.request_id
                  )
            ORDER BY
                dowt.wait_duration_ms DESC
        ) AS waits
        OUTER APPLY sys.dm_exec_sql_text(COALESCE(deqmg.sql_handle, deqmg.plan_handle)) AS dest' +
            CASE
                WHEN @skip_plan_xml = 0
                THEN N'
        OUTER APPLY sys.dm_exec_text_query_plan(deqmg.plan_handle, der.statement_start_offset, der.statement_end_offset) AS deqp'
                ELSE N''
            END +
            CASE
                WHEN @live_plans = 1
                AND  @skip_plan_xml = 0
                THEN N'
        OUTER APPLY
        (
            SELECT
                qsx.query_plan
            FROM sys.dm_exec_query_statistics_xml(deqmg.session_id) AS qsx
            WHERE qsx.request_id = deqmg.request_id
        ) AS deqs'
                ELSE N''
            END +
       N'
        WHERE deqmg.session_id <> @@SPID
        ORDER BY
            requested_memory_gb DESC,
            deqmg.request_time
        OPTION(MAXDOP 1, RECOMPILE);

        SET LOCK_TIMEOUT -1;
        ';

        IF @debug = 1
        BEGIN
            SET @print_position = 1;

            WHILE @print_position <= DATALENGTH(@mem_sql) / 2
            BEGIN
                PRINT SUBSTRING(@mem_sql, @print_position, 4000);
                SET @print_position += 4000;
            END;
        END;

        IF @log_to_table = 1
        BEGIN
            SET @insert_sql = N'
                SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;
                SET LOCK_TIMEOUT 1000;
                INSERT INTO ' + @log_table_memory_queries + N'
                (
                    session_id,
                    database_name,
                    duration,
                    sql_text,
                    query_plan_xml' +
                    CASE
                        WHEN @live_plans = 1
                        THEN N',
                    live_query_plan'
                        ELSE N''
                    END + N',
                    request_time,
                    grant_time,
                    wait_time_seconds,
                    requested_memory_gb,
                    granted_memory_gb,
                    used_memory_gb,
                    max_used_memory_gb,
                    ideal_memory_gb,
                    required_memory_gb,
                    queue_id,
                    wait_order,
                    is_next_candidate,
                    wait_type,
                    wait_duration_seconds,
                    dop' +
                    CASE
                        WHEN @helpful_new_columns = 1
                        THEN N',
                    reserved_worker_count,
                    used_worker_count'
                        ELSE N''
                    END + N',
                    plan_handle
                ) ' +
                REPLACE
                (
                    REPLACE
                    (
                        REPLACE
                        (
                            @mem_sql,
                            N'SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;',
                            N''
                        ),
                        N'SET LOCK_TIMEOUT 1000;',
                        N''
                    ),
                    N'SET LOCK_TIMEOUT -1;',
                    N''
                );

            IF @debug = 1
            BEGIN
                SET @print_position = 1;

                WHILE @print_position <= DATALENGTH(@insert_sql) / 2
                BEGIN
                    PRINT SUBSTRING(@insert_sql, @print_position, 4000);
                    SET @print_position += 4000;
                END;
            END;
        END;

        /*
        The list is run once for the caller or for the log table, with a lock
        timeout of 1 second. If the text or plan of a statement waits on a lock
        for longer (error 1222), the texts and plans are read one at a time and the
        list is run again with those, so no request is missing from it.

        XACT_ABORT is off so a lock timeout does not doom a caller's transaction.

        Any other failure is a severity 10 note for a human reading the results.
        Nobody watches an Agent job, so when logging it is severity 11: the job
        step fails and somebody finds out. The rest of the collection still runs.
        */
        SELECT
            @list_sql =
                CASE @log_to_table
                     WHEN 1
                     THEN @insert_sql
                     ELSE @mem_sql
                END,
            @pd_catch_msg = NULL,
            @pd_catch_number = NULL;

        SET XACT_ABORT OFF;

        BEGIN TRY
            EXECUTE sys.sp_executesql
                @list_sql;
        END TRY
        BEGIN CATCH
            SELECT
                @pd_catch_msg = ERROR_MESSAGE(),
                @pd_catch_number = ERROR_NUMBER();
        END CATCH;

        IF @pd_catch_number = 1222
        BEGIN
            BEGIN TRY
                TRUNCATE TABLE
                    #pressure_detector_statements;

                INSERT
                    #pressure_detector_statements
                (
                    query_handle,
                    plan_handle,
                    statement_start_offset,
                    statement_end_offset
                )
                SELECT DISTINCT
                    COALESCE(deqmg.sql_handle, deqmg.plan_handle),
                    CASE
                        WHEN @skip_plan_xml = 0
                        THEN deqmg.plan_handle
                    END,
                    der.statement_start_offset,
                    der.statement_end_offset
                FROM sys.dm_exec_query_memory_grants AS deqmg
                LEFT JOIN sys.dm_exec_requests AS der
                  ON  der.session_id = deqmg.session_id
                  AND der.request_id = deqmg.request_id
                WHERE deqmg.session_id <> @@SPID
                AND   COALESCE(deqmg.sql_handle, deqmg.plan_handle) IS NOT NULL
                OPTION(MAXDOP 1, RECOMPILE);

                EXECUTE sys.sp_executesql
                    @read_statements_sql;

                SELECT
                    @unread_statements = COUNT_BIG(*)
                FROM #pressure_detector_statements AS s
                WHERE s.is_read = 0;

                SET @list_sql =
                    REPLACE
                    (
                        REPLACE
                        (
                            @list_sql,
                            N'sys.dm_exec_sql_text(COALESCE(deqmg.sql_handle, deqmg.plan_handle))',
                            @read_text_source + N'COALESCE(deqmg.sql_handle, deqmg.plan_handle)
                    ORDER BY
                        s.is_read DESC,
                        s.id
                )'
                        ),
                        N'sys.dm_exec_text_query_plan(deqmg.plan_handle, der.statement_start_offset, der.statement_end_offset)',
                        @read_plan_source + N'deqmg.plan_handle
                    AND   ISNULL(s.statement_start_offset, -2) = ISNULL(der.statement_start_offset, -2)
                    AND   ISNULL(s.statement_end_offset, -2) = ISNULL(der.statement_end_offset, -2)
                )'
                    );

                /*Only the log table can make this wait now, and that wait is the caller's to limit*/
                IF @log_to_table = 1
                BEGIN
                    SET @list_sql =
                        REPLACE
                        (
                            @list_sql,
                            N'SET LOCK_TIMEOUT 1000;',
                            N''
                        );
                END;

                EXECUTE sys.sp_executesql
                    @list_sql;

                SET @pd_catch_msg = NULL;

                IF @unread_statements > 0
                BEGIN
                    RAISERROR(N'Memory-grant queries: the text or plan of %I64d statement(s) could not be read in time and is NULL: a transaction that altered a procedure is probably open.', 10, 1, @unread_statements) WITH NOWAIT;
                END;
            END TRY
            BEGIN CATCH
                SET @pd_catch_msg = ERROR_MESSAGE();
            END CATCH;
        END;

        SET XACT_ABORT ON;

        IF  @pd_catch_msg IS NOT NULL
        AND @log_to_table = 0
        BEGIN
            RAISERROR(N'Memory-grant queries skipped: %s', 10, 1, @pd_catch_msg) WITH NOWAIT;
        END;

        IF  @pd_catch_msg IS NOT NULL
        AND @log_to_table = 1
        BEGIN
            RAISERROR(N'Memory-grant query logging skipped: %s', 11, 1, @pd_catch_msg) WITH NOWAIT;
        END;
    END;

    /*
    Looking at CPU config and indicators
    */
    IF
    (
        @what_to_check IN ('all', 'cpu')
    AND @pass = 1
    )
    BEGIN
        IF @debug = 1
        BEGIN
            RAISERROR('Checking CPU config', 0, 1) WITH NOWAIT;
        END;

        IF @helpful_new_columns = 1
        BEGIN
            IF @debug = 1
            BEGIN
                PRINT @reserved_worker_count;
            END;

            EXECUTE sys.sp_executesql
                @reserved_worker_count,
              N'@reserved_worker_count_out varchar(10) OUTPUT',
                @reserved_worker_count_out OUTPUT;
        END;

        SELECT
            @cpu_details_columns += N'' +
                CASE
                    WHEN ac.name = N'socket_count'
                    THEN N'                osi.socket_count, ' + NCHAR(10)
                    WHEN ac.name = N'numa_node_count'
                    THEN N'                osi.numa_node_count, ' + NCHAR(10)
                    WHEN ac.name = N'cpu_count'
                    THEN N'                osi.cpu_count, ' + NCHAR(10)
                    WHEN ac.name = N'cores_per_socket'
                    THEN N'                osi.cores_per_socket, ' + NCHAR(10)
                    WHEN ac.name = N'hyperthread_ratio'
                    THEN N'                osi.hyperthread_ratio, ' + NCHAR(10)
                    WHEN ac.name = N'softnuma_configuration_desc'
                    THEN N'                osi.softnuma_configuration_desc, ' + NCHAR(10)
                    WHEN ac.name = N'scheduler_total_count'
                    THEN N'                osi.scheduler_total_count, ' + NCHAR(10)
                    WHEN ac.name = N'scheduler_count'
                    THEN N'                osi.scheduler_count, ' + NCHAR(10)
                    ELSE N''
                END
        FROM
        (
            SELECT
                ac.name
            FROM sys.all_columns AS ac
            WHERE ac.object_id = OBJECT_ID(N'sys.dm_os_sys_info')
            AND   ac.name IN
                  (
                      N'socket_count',
                      N'numa_node_count',
                      N'cpu_count',
                      N'cores_per_socket',
                      N'hyperthread_ratio',
                      N'softnuma_configuration_desc',
                      N'scheduler_total_count',
                      N'scheduler_count'
                  )
        ) AS ac
        OPTION(MAXDOP 1, RECOMPILE);

        SELECT
            @cpu_details =
                @cpu_details_select +
                SUBSTRING
                (
                    @cpu_details_columns,
                    1,
                    LEN(@cpu_details_columns) -3
                ) +
                @cpu_details_from;

        IF @debug = 1
        BEGIN
            PRINT @cpu_details;
        END;

        EXECUTE sys.sp_executesql
            @cpu_details,
          N'@cpu_details_output xml OUTPUT',
            @cpu_details_output OUTPUT;

        /*
        Checking for high CPU utilization periods.
        The ring buffer records are read once, with no sort, and their values
        put into plain columns. Both CPU documents are made from those, so
        their sample_times are identical. A statement that sorts the XML
        itself has a cost over 100, and its memory grant waits with the
        grants of the queries that are being looked for.
        */
        DECLARE
            @utilization_now datetimeoffset(7) = SYSDATETIMEOFFSET(),
            @utilization_ms_ticks bigint,
            @idle_not_reported bit = 'false',
            @utc_offset_minutes integer,
            @events_have_utc bit;

        SELECT
            @utc_offset_minutes = DATEPART(TZOFFSET, @utilization_now);

        DECLARE
            @scheduler_records table
        (
            record_ms_ticks bigint NOT NULL,
            record xml NULL
        );

        DECLARE
            @scheduler_samples table
        (
            sample_time datetime NULL,
            sqlserver_cpu_utilization integer NULL,
            other_process_cpu_utilization integer NULL,
            total_cpu_utilization integer NULL,
            sample_time_utc datetime NULL
        );

        SELECT
            @utilization_ms_ticks = osi.ms_ticks
        FROM sys.dm_os_sys_info AS osi;

        INSERT
            @scheduler_records
        (
            record_ms_ticks,
            record
        )
        SELECT
            dorb.timestamp,
            dorb.record
        FROM sys.dm_os_ring_buffers AS dorb
        WHERE dorb.ring_buffer_type = N'RING_BUFFER_SCHEDULER_MONITOR'
        OPTION(MAXDOP 1, RECOMPILE);

        INSERT
            @scheduler_samples
        (
            sample_time,
            sqlserver_cpu_utilization,
            other_process_cpu_utilization,
            total_cpu_utilization,
            sample_time_utc
        )
        SELECT
            sample_time =
                CONVERT
                (
                    datetime,
                    DATEADD
                    (
                        SECOND,
                        (sr.record_ms_ticks - @utilization_ms_ticks) / 1000,
                        CONVERT(datetime2(7), @utilization_now)
                    )
                ),
            sqlserver_cpu_utilization =
                v.process_utilization,
            other_process_cpu_utilization =
                100 - v.process_utilization - v.system_idle,
            total_cpu_utilization =
                100 - v.system_idle,
            sample_time_utc =
                CONVERT
                (
                    datetime,
                    DATEADD
                    (
                        SECOND,
                        (sr.record_ms_ticks - @utilization_ms_ticks) / 1000,
                        CONVERT(datetime2(7), SWITCHOFFSET(@utilization_now, 0))
                    )
                )
        FROM @scheduler_records AS sr
        CROSS APPLY
        (
            SELECT
                process_utilization =
                    sr.record.value('(Record/SchedulerMonitorEvent/SystemHealth/ProcessUtilization)[1]', 'integer'),
                system_idle =
                    sr.record.value('(Record/SchedulerMonitorEvent/SystemHealth/SystemIdle)[1]', 'integer')
        ) AS v
        OPTION(MAXDOP 1, RECOMPILE);

        /*
        SQL Server on Linux always writes SystemIdle = 0, so other process
        and total CPU cannot be worked out there. They are left empty.
        */
        IF
        (
            @@VERSION LIKE N'%Linux%'
        AND NOT EXISTS
            (
                SELECT
                    1/0
                FROM @scheduler_samples AS ss
                WHERE ss.total_cpu_utilization < 100
            )
        )
        BEGIN
            SET @idle_not_reported = 'true';

            UPDATE
                ss
            SET
                ss.other_process_cpu_utilization = NULL,
                ss.total_cpu_utilization = NULL
            FROM @scheduler_samples AS ss
            OPTION(MAXDOP 1, RECOMPILE);
        END;

        SELECT
            @cpu_utilization =
                x.cpu_utilization
        FROM
        (
            SELECT
                ss.sample_time,
                ss.sqlserver_cpu_utilization,
                ss.other_process_cpu_utilization,
                ss.total_cpu_utilization
            FROM @scheduler_samples AS ss
            WHERE ss.sqlserver_cpu_utilization >= @cpu_utilization_threshold
            ORDER BY
                ss.sample_time DESC
            FOR XML
                PATH('cpu_utilization'),
                TYPE
        ) AS x (cpu_utilization)
        OPTION(MAXDOP 1, RECOMPILE);

        IF @cpu_utilization IS NULL
        BEGIN
            SELECT
                @cpu_utilization =
                (
                    SELECT
                        N'No significant CPU usage data available.'
                    FOR XML
                        PATH(N'cpu_utilization'),
                        TYPE
                );
        END;

        /*
        The same panel again, but keyed on OTHER-process CPU rather than
        SQL Server's own. Separate variable, separate result column: a
        DBA can see "SQL is hot" and "something else on the box is hot"
        as two distinct answers instead of one masking the other.
        */
        SELECT
            @cpu_utilization_external =
                x.cpu_utilization
        FROM
        (
            SELECT
                ss.sample_time,
                ss.sqlserver_cpu_utilization,
                ss.other_process_cpu_utilization,
                ss.total_cpu_utilization
            FROM @scheduler_samples AS ss
            WHERE ss.other_process_cpu_utilization >= @cpu_utilization_threshold
            ORDER BY
                ss.sample_time DESC
            FOR XML
                PATH('cpu_utilization'),
                TYPE
        ) AS x (cpu_utilization)
        OPTION(MAXDOP 1, RECOMPILE);

        IF @cpu_utilization_external IS NULL
        BEGIN
            SELECT
                @cpu_utilization_external =
                (
                    SELECT
                        CASE
                            WHEN @idle_not_reported = 'true'
                            THEN N'Not available: SQL Server on Linux does not report system idle time.'
                            ELSE N'No significant non-SQL Server CPU usage data available.'
                        END
                    FOR XML
                        PATH(N'cpu_utilization'),
                        TYPE
                );
        END;

        IF @log_to_table = 0
        BEGIN
            SELECT
                cpu_details_output =
                    @cpu_details_output,
                cpu_utilization_over_threshold =
                    @cpu_utilization,
                external_cpu_utilization_over_threshold =
                    @cpu_utilization_external;
        END;
        IF @log_to_table = 1
        BEGIN
            /*
            Get the cutoff for new samples from the CPU events table: the
            newest logged sample_time_utc plus a 2 second margin. UTC does not
            move when the local clock changes. Rows from before the table had
            that column count, at the current offset, until there is one with it.

            A sample time is the time of the run plus a whole-second offset
            from the ring buffer, so the same ring buffer record gets a time
            that differs by up to a second from one run to the next. Without
            the margin, the newest record looks newer than the logged copy of
            itself and is logged again on every run. Ring buffer records are
            about 60 seconds apart, so the margin never hides a new record.
            */
            SELECT
                @events_have_utc =
                    CASE
                        WHEN COL_LENGTH(@log_table_cpu_events, N'sample_time_utc') IS NOT NULL
                        THEN 1
                        ELSE 0
                    END;

            SET @insert_sql = N'
                SELECT
                    @max_sample_time_out =
                        ISNULL
                        (
                            DATEADD
                            (
                                SECOND,
                                2,
                                ' +
                CASE
                    WHEN @events_have_utc = 1
                    THEN N'ISNULL
                                (
                                    MAX(ce.sample_time_utc),
                                    DATEADD(MINUTE, -@utc_offset_minutes, MAX(ce.sample_time))
                                )'
                    ELSE N'DATEADD(MINUTE, -@utc_offset_minutes, MAX(ce.sample_time))'
                END + N'
                            ),
                            ''19000101''
                        )
                FROM ' + @log_table_cpu_events + N' AS ce
                OPTION(RECOMPILE);';

            IF @debug = 1
            BEGIN
                SET @print_position = 1;

                WHILE @print_position <= DATALENGTH(@insert_sql) / 2
                BEGIN
                    PRINT SUBSTRING(@insert_sql, @print_position, 4000);
                    SET @print_position += 4000;
                END;
            END;

            EXECUTE sys.sp_executesql
                @insert_sql,
                N'@utc_offset_minutes integer,
                  @max_sample_time_out datetime OUTPUT',
                @utc_offset_minutes,
                @max_sample_time OUTPUT;

            /*
            Log a sample when SQL Server or the other processes reached the
            threshold, so a sample where an external process pegs the box
            while SQL Server sits idle is kept too. The rows come from the
            samples and not from the two XML documents: reading those back
            has a high cost and a memory grant, which waits with the grants
            of the queries that are being looked for.
            */
            CREATE TABLE
                #pressure_detector_cpu_samples
            (
                sample_time datetime NULL,
                sqlserver_cpu_utilization integer NULL,
                other_process_cpu_utilization integer NULL,
                total_cpu_utilization integer NULL,
                sample_time_utc datetime NULL
            );

            INSERT
                #pressure_detector_cpu_samples
            (
                sample_time,
                sqlserver_cpu_utilization,
                other_process_cpu_utilization,
                total_cpu_utilization,
                sample_time_utc
            )
            SELECT
                ss.sample_time,
                ss.sqlserver_cpu_utilization,
                ss.other_process_cpu_utilization,
                ss.total_cpu_utilization,
                ss.sample_time_utc
            FROM @scheduler_samples AS ss
            WHERE ss.sample_time_utc > @max_sample_time
            AND
            (
                 ss.sqlserver_cpu_utilization >= @cpu_utilization_threshold
              OR ss.other_process_cpu_utilization >= @cpu_utilization_threshold
            )
            OPTION(MAXDOP 1, RECOMPILE);

            SET @insert_sql = N'
                SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;
                INSERT INTO ' + @log_table_cpu_events + N'
                (
                    sample_time,
                    sqlserver_cpu_utilization,
                    other_process_cpu_utilization,
                    total_cpu_utilization' +
                    CASE
                        WHEN @events_have_utc = 1
                        THEN N',
                    sample_time_utc'
                        ELSE N''
                    END + N'
                )
                SELECT
                    cs.sample_time,
                    cs.sqlserver_cpu_utilization,
                    cs.other_process_cpu_utilization,
                    cs.total_cpu_utilization' +
                    CASE
                        WHEN @events_have_utc = 1
                        THEN N',
                    cs.sample_time_utc'
                        ELSE N''
                    END + N'
                FROM #pressure_detector_cpu_samples AS cs
                OPTION(MAXDOP 1, RECOMPILE);';

            IF @debug = 1
            BEGIN
                SET @print_position = 1;

                WHILE @print_position <= DATALENGTH(@insert_sql) / 2
                BEGIN
                    PRINT SUBSTRING(@insert_sql, @print_position, 4000);
                    SET @print_position += 4000;
                END;
            END;

            EXECUTE sys.sp_executesql
                @insert_sql;
        END;

        /*Thread usage*/
        SELECT
            @cpu_threads += CONVERT(nvarchar(max), N'') + N'
        SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;
        SELECT
            total_threads =
                MAX(osi.max_workers_count),
            used_threads =
                MAX(ut.used_threads),
            available_threads =
                CASE
                    WHEN MAX(osi.max_workers_count) > MAX(ut.used_threads)
                    THEN MAX(osi.max_workers_count) - MAX(ut.used_threads)
                    ELSE 0
                END,
            reserved_worker_count = ' +
                CASE @helpful_new_columns
                     WHEN 1
                     THEN ISNULL
                          (
                              @reserved_worker_count_out,
                              N'0'
                          )
                     ELSE N'''N/A'''
                END + N',
            threads_waiting_for_cpu =
                SUM(dos.runnable_tasks_count),
            requests_waiting_for_threads =
                SUM(dos.work_queue_count),
            current_workers =
                SUM(dos.current_workers_count),
            total_active_request_count =
                MAX(wg.active_request_count),
            total_queued_request_count =
                MAX(wg.queued_request_count),
            total_blocked_task_count =
                MAX(wg.blocked_task_count),
            total_active_parallel_thread_count =
                MAX(wg.active_parallel_thread_count),
            avg_runnable_tasks_count =
                AVG(1. * dos.runnable_tasks_count),
            high_runnable_percent =
                MAX(ISNULL(r.high_runnable_percent, 0))
        FROM sys.dm_os_schedulers AS dos
        CROSS JOIN sys.dm_os_sys_info AS osi
        CROSS JOIN
        (
            /*
            Tasks of user sessions that hold a worker.
            System workers come on top of max worker threads.
            */
            SELECT
                used_threads =
                    COUNT(*)
            FROM sys.dm_os_tasks AS dot
            JOIN sys.dm_exec_sessions AS ses
              ON ses.session_id = dot.session_id
            WHERE dot.worker_address IS NOT NULL
            AND   ses.is_user_process = 1
        ) AS ut
        CROSS JOIN
        (
            SELECT
                active_request_count =
                    SUM(wg.active_request_count),
                queued_request_count =
                    SUM(wg.queued_request_count),
                blocked_task_count =
                    SUM(wg.blocked_task_count),
                active_parallel_thread_count =
                    SUM(wg.active_parallel_thread_count)
            FROM sys.dm_resource_governor_workload_groups AS wg
        ) AS wg
        OUTER APPLY
        (
            SELECT
                high_runnable_percent =
                    '''' +
                    RTRIM(y.runnable_pct) +
                    ''% of '' +
                    RTRIM(y.total) +
                    '' queries are waiting to get on a CPU.''
            FROM
            (
                SELECT
                    x.total,
                    x.runnable,
                    runnable_pct =
                        CONVERT
                        (
                            decimal(38,2),
                            (
                                x.runnable /
                                (1. * NULLIF(x.total, 0))
                            ) * 100.
                        )
                FROM
                (
                    SELECT
                        total = COUNT_BIG(*),
                        runnable =
                            SUM
                            (
                                CASE
                                    WHEN der.status = N''runnable''
                                    THEN 1
                                    ELSE 0
                                END
                            )
                    FROM sys.dm_exec_requests AS der
                    WHERE der.session_id > 50
                    AND   der.session_id <> @@SPID
                    AND   der.status NOT IN (N''background'', N''sleeping'')
                ) AS x
            ) AS y
            WHERE y.runnable_pct >= 10
            AND   y.total >= 4
        ) AS r
        WHERE dos.status = N''VISIBLE ONLINE''
        OPTION(MAXDOP 1, RECOMPILE);
        ';

        IF @log_to_table = 0
        BEGIN
            IF @debug = 1
            BEGIN
                SET @print_position = 1;

                WHILE @print_position <= DATALENGTH(@cpu_threads) / 2
                BEGIN
                    PRINT SUBSTRING(@cpu_threads, @print_position, 4000);
                    SET @print_position += 4000;
                END;
            END;

            EXECUTE sys.sp_executesql
                @cpu_threads;
        END;

        IF @log_to_table = 1
        BEGIN
            SET @insert_sql = N'
                SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;
                INSERT INTO ' + @log_table_cpu + N'
                (
                    total_threads,
                    used_threads,
                    available_threads,
                    reserved_worker_count,
                    threads_waiting_for_cpu,
                    requests_waiting_for_threads,
                    current_workers,
                    total_active_request_count,
                    total_queued_request_count,
                    total_blocked_task_count,
                    total_active_parallel_thread_count,
                    avg_runnable_tasks_count,
                    high_runnable_percent
                )' +
                REPLACE
                (
                    @cpu_threads,
                    N'SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;',
                    N''
                );

            IF @debug = 1
            BEGIN
                SET @print_position = 1;

                WHILE @print_position <= DATALENGTH(@insert_sql) / 2
                BEGIN
                    PRINT SUBSTRING(@insert_sql, @print_position, 4000);
                    SET @print_position += 4000;
                END;
            END;

            EXECUTE sys.sp_executesql
                @insert_sql;
        END;


        /*
        Any current threadpool waits?
        */
        IF @log_to_table = 0
        BEGIN
            INSERT
                @threadpool_waits
            (
                session_id,
                wait_duration_ms,
                threadpool_waits
            )
            SELECT
                dowt.session_id,
                dowt.wait_duration_ms,
                threadpool_waits =
                    dowt.wait_type
            FROM sys.dm_os_waiting_tasks AS dowt
            WHERE dowt.wait_type = N'THREADPOOL'
            ORDER BY
                dowt.wait_duration_ms DESC
            OPTION(MAXDOP 1, RECOMPILE);

            IF ROWCOUNT_BIG() = 0
            BEGIN
                SELECT
                    THREADPOOL = N'No current THREADPOOL waits';
            END;
            ELSE
            BEGIN
                SELECT
                    dowt.session_id,
                    dowt.wait_duration_ms,
                    threadpool_waits =
                        dowt.wait_type
                FROM sys.dm_os_waiting_tasks AS dowt
                WHERE dowt.wait_type = N'THREADPOOL'
                ORDER BY
                    dowt.wait_duration_ms DESC
                OPTION(MAXDOP 1, RECOMPILE);
            END;
        END;


        /*
        Figure out who's using a lot of CPU
        */
        IF
        (
            @skip_queries = 0
        AND @what_to_check IN ('all', 'cpu')
        )
        BEGIN
            IF @debug = 1
            BEGIN
                RAISERROR('Checking CPU queries', 0, 1) WITH NOWAIT;
            END;

            SET @cpu_sql += N'
            SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;
            SET LOCK_TIMEOUT 1000;

            SELECT
                der.session_id,
                database_name =
                    DB_NAME(der.database_id),
                [dd hh:mm:ss.mss] =
                    CASE
                        WHEN e.is_seconds = 1
                        THEN CASE WHEN e.elapsed_time_ms / 86400 < 10 THEN ''0'' ELSE '''' END +
                             CONVERT(varchar(10), e.elapsed_time_ms / 86400) +
                             '' '' +
                             RIGHT(CONVERT(varchar(30), DATEADD(second, e.elapsed_time_ms, 0), 120), 8) +
                             ''.000''
                        ELSE CASE WHEN e.elapsed_time_ms / 86400000 < 10 THEN ''0'' ELSE '''' END +
                             CONVERT(varchar(10), e.elapsed_time_ms / 86400000) +
                             '' '' +
                             RIGHT(CONVERT(varchar(30), DATEADD(second, e.elapsed_time_ms / 1000, 0), 120), 8) +
                             ''.'' +
                             RIGHT(''000'' + CONVERT(varchar(3), e.elapsed_time_ms % 1000), 3)
                    END,
'
                + @query_text_sql
                +
                CONVERT
                (
                    nvarchar(max),
                CASE
                      WHEN @skip_plan_xml = 0
                      THEN N'
                query_plan =
                     CASE
                         WHEN TRY_CAST(deqp.query_plan AS xml) IS NOT NULL
                         THEN TRY_CAST(deqp.query_plan AS xml)
                         WHEN TRY_CAST(deqp.query_plan AS xml) IS NULL
                         THEN
                             (
                                 SELECT
                                     [processing-instruction(query_plan)] =
                                         N''-- '' + NCHAR(13) + NCHAR(10) +
                                         N''-- This is a huge query plan.'' + NCHAR(13) + NCHAR(10) +
                                         N''-- Remove the headers and footers, save it as a .sqlplan file, and re-open it.'' + NCHAR(13) + NCHAR(10) +
                                         NCHAR(13) + NCHAR(10) +
                                         REPLACE(deqp.query_plan, N''<RelOp'', NCHAR(13) + NCHAR(10) + N''<RelOp'') +
                                         NCHAR(13) + NCHAR(10) COLLATE Latin1_General_Bin2
                                 FOR XML PATH(N''''),
                                         TYPE
                             )
                     END,' +
                          CASE
                              WHEN @live_plans = 1
                              THEN
                           N'
                live_query_plan =
                    deqs.query_plan,'
                              ELSE N''
                          END
                      ELSE N''
                  END
                )
                + CONVERT
                  (
                      nvarchar(max),
                      N'
                statement_start_offset =
                    (der.statement_start_offset / 2) + 1,
                statement_end_offset =
                    CASE der.statement_end_offset
                         WHEN -1
                         THEN DATALENGTH(dest.text) / 2
                         ELSE (der.statement_end_offset / 2) + 1
                    END,
                der.plan_handle,
                der.status,
                der.blocking_session_id,
                der.wait_type,
                wait_time_ms = der.wait_time,
                der.wait_resource,
                cpu_time_ms = der.cpu_time,
                total_elapsed_time_ms = der.total_elapsed_time,
                der.reads,
                der.writes,
                der.logical_reads,
                granted_query_memory_gb =
                    CONVERT(decimal(38, 2), (der.granted_query_memory / 128. / 1024.)),
                transaction_isolation_level =
                    CASE
                        WHEN der.transaction_isolation_level = 0
                        THEN ''Unspecified''
                        WHEN der.transaction_isolation_level = 1
                        THEN ''Read Uncommitted''
                        WHEN der.transaction_isolation_level = 2
                        AND  EXISTS
                             (
                                 SELECT
                                     1/0
                                 FROM sys.databases AS d
                                 WHERE d.database_id = der.database_id
                                 AND   d.is_read_committed_snapshot_on = 1
                             )
                        THEN ''Read Committed Snapshot Isolation''
                        WHEN der.transaction_isolation_level = 2
                        THEN ''Read Committed''
                        WHEN der.transaction_isolation_level = 3
                        THEN ''Repeatable Read''
                        WHEN der.transaction_isolation_level = 4
                        THEN ''Serializable''
                        WHEN der.transaction_isolation_level = 5
                        THEN ''Snapshot''
                        ELSE ''???''
                    END'
                  )
                + CASE
                      WHEN @cool_new_columns = 1
                      THEN CONVERT
                           (
                               nvarchar(max),
                               N',
                der.dop,
                der.parallel_worker_count'
                           )
                      ELSE N''
                  END
                + CONVERT
                  (
                      nvarchar(max),
                      N'
            FROM sys.dm_exec_requests AS der
            OUTER APPLY
            (
                SELECT
                    elapsed_time_ms =
                        CASE
                            WHEN DATEDIFF(HOUR, der.start_time, SYSDATETIME()) > 576
                            THEN DATEDIFF(SECOND, der.start_time, SYSDATETIME())
                            /* a request that started after SYSDATETIME() was read */
                            WHEN der.start_time > SYSDATETIME()
                            THEN 0
                            ELSE DATEDIFF(MILLISECOND, der.start_time, SYSDATETIME())
                        END,
                    is_seconds =
                        CASE
                            WHEN DATEDIFF(HOUR, der.start_time, SYSDATETIME()) > 576
                            THEN 1
                            ELSE 0
                        END
            ) AS e
            OUTER APPLY sys.dm_exec_sql_text(COALESCE(der.sql_handle, der.plan_handle)) AS dest' +
                CASE
                    WHEN @skip_plan_xml = 0
                    THEN N'
            OUTER APPLY sys.dm_exec_text_query_plan(der.plan_handle, der.statement_start_offset, der.statement_end_offset) AS deqp'
                    ELSE N''
                END +
                CASE
                    WHEN @live_plans = 1
                    AND  @skip_plan_xml = 0
                    THEN N'
            OUTER APPLY
            (
                SELECT
                    qsx.query_plan
                FROM sys.dm_exec_query_statistics_xml(der.session_id) AS qsx
                WHERE qsx.request_id = der.request_id
            ) AS deqs'
                    ELSE N''
                END +
            N'
            WHERE der.session_id <> @@SPID
            AND   der.session_id >= 50
            AND
            (
                 dest.text LIKE N''_%''
              /* no text to see, such as an encrypted module; system requests have no handle */
              OR
              (
                  dest.text IS NULL
              AND COALESCE(der.sql_handle, der.plan_handle) IS NOT NULL
              )
            )
            ORDER BY '
            + CASE
                  WHEN @cool_new_columns = 1
                  THEN N'
                der.cpu_time DESC,
                der.parallel_worker_count DESC
            OPTION(MAXDOP 1, RECOMPILE);

            SET LOCK_TIMEOUT -1;
            '
                  ELSE N'
                der.cpu_time DESC
            OPTION(MAXDOP 1, RECOMPILE);

            SET LOCK_TIMEOUT -1;
            '
              END
                  );

            IF @debug = 1
            BEGIN
                SET @print_position = 1;

                WHILE @print_position <= DATALENGTH(@cpu_sql) / 2
                BEGIN
                    PRINT SUBSTRING(@cpu_sql, @print_position, 4000);
                    SET @print_position += 4000;
                END;
            END;

            IF @log_to_table = 1
            BEGIN
                SET @insert_sql = N'
                    SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;
                    SET LOCK_TIMEOUT 1000;
                    INSERT INTO ' + @log_table_cpu_queries + N'
                    (
                        session_id,
                        database_name,
                        duration,
                        sql_text,
                        query_plan_xml' +
                        CASE
                            WHEN @live_plans = 1
                            THEN N',
                        live_query_plan'
                            ELSE N''
                        END + N',
                        statement_start_offset,
                        statement_end_offset,
                        plan_handle,
                        status,
                        blocking_session_id,
                        wait_type,
                        wait_time_ms,
                        wait_resource,
                        cpu_time_ms,
                        total_elapsed_time_ms,
                        reads,
                        writes,
                        logical_reads,
                        granted_query_memory_gb,
                        transaction_isolation_level' +
                        CASE
                            WHEN @cool_new_columns = 1
                            THEN N',
                        dop,
                        parallel_worker_count'
                            ELSE N''
                        END + N'
                    )' +
                    REPLACE
                    (
                        REPLACE
                        (
                            REPLACE
                            (
                                @cpu_sql,
                                N'SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;',
                                N''
                            ),
                            N'SET LOCK_TIMEOUT 1000;',
                            N''
                        ),
                        N'SET LOCK_TIMEOUT -1;',
                        N''
                    );

                IF @debug = 1
                BEGIN
                    SET @print_position = 1;

                    WHILE @print_position <= DATALENGTH(@insert_sql) / 2
                    BEGIN
                        PRINT SUBSTRING(@insert_sql, @print_position, 4000);
                        SET @print_position += 4000;
                    END;
                END;
            END;

            /*
            The list is run once for the caller or for the log table, with a lock
            timeout of 1 second. If the text or plan of a statement waits on a lock
            for longer (error 1222), the texts and plans are read one at a time and the
            list is run again with those, so no request is missing from it.

            XACT_ABORT is off so a lock timeout does not doom a caller's transaction.

            Any other failure is a severity 10 note for a human reading the results.
            Nobody watches an Agent job, so when logging it is severity 11: the job
            step fails and somebody finds out. The rest of the collection still runs.
            */
            SELECT
                @list_sql =
                    CASE @log_to_table
                         WHEN 1
                         THEN @insert_sql
                         ELSE @cpu_sql
                    END,
                @pd_catch_msg = NULL,
                @pd_catch_number = NULL;

            SET XACT_ABORT OFF;

            BEGIN TRY
                EXECUTE sys.sp_executesql
                    @list_sql;
            END TRY
            BEGIN CATCH
                SELECT
                    @pd_catch_msg = ERROR_MESSAGE(),
                    @pd_catch_number = ERROR_NUMBER();
            END CATCH;

            IF @pd_catch_number = 1222
            BEGIN
                BEGIN TRY
                    TRUNCATE TABLE
                        #pressure_detector_statements;

                    INSERT
                        #pressure_detector_statements
                    (
                        query_handle,
                        plan_handle,
                        statement_start_offset,
                        statement_end_offset
                    )
                    SELECT DISTINCT
                        COALESCE(der.sql_handle, der.plan_handle),
                        CASE
                            WHEN @skip_plan_xml = 0
                            THEN der.plan_handle
                        END,
                        der.statement_start_offset,
                        der.statement_end_offset
                    FROM sys.dm_exec_requests AS der
                    WHERE der.session_id <> @@SPID
                    AND   der.session_id >= 50
                    AND   COALESCE(der.sql_handle, der.plan_handle) IS NOT NULL
                    OPTION(MAXDOP 1, RECOMPILE);

                    EXECUTE sys.sp_executesql
                        @read_statements_sql;

                    SELECT
                        @unread_statements = COUNT_BIG(*)
                    FROM #pressure_detector_statements AS s
                    WHERE s.is_read = 0;

                    SET @list_sql =
                        REPLACE
                        (
                            REPLACE
                            (
                                @list_sql,
                                N'sys.dm_exec_sql_text(COALESCE(der.sql_handle, der.plan_handle))',
                                @read_text_source + N'COALESCE(der.sql_handle, der.plan_handle)
                        ORDER BY
                            s.is_read DESC,
                            s.id
                    )'
                            ),
                            N'sys.dm_exec_text_query_plan(der.plan_handle, der.statement_start_offset, der.statement_end_offset)',
                            @read_plan_source + N'der.plan_handle
                        AND   ISNULL(s.statement_start_offset, -2) = ISNULL(der.statement_start_offset, -2)
                        AND   ISNULL(s.statement_end_offset, -2) = ISNULL(der.statement_end_offset, -2)
                    )'
                        );

                    /*Only the log table can make this wait now, and that wait is the caller's to limit*/
                    IF @log_to_table = 1
                    BEGIN
                        SET @list_sql =
                            REPLACE
                            (
                                @list_sql,
                                N'SET LOCK_TIMEOUT 1000;',
                                N''
                            );
                    END;

                    EXECUTE sys.sp_executesql
                        @list_sql;

                    SET @pd_catch_msg = NULL;

                    IF @unread_statements > 0
                    BEGIN
                        RAISERROR(N'CPU queries: the text or plan of %I64d statement(s) could not be read in time and is NULL: a transaction that altered a procedure is probably open.', 10, 1, @unread_statements) WITH NOWAIT;
                    END;
                END TRY
                BEGIN CATCH
                    SET @pd_catch_msg = ERROR_MESSAGE();
                END CATCH;
            END;

            SET XACT_ABORT ON;

            IF  @pd_catch_msg IS NOT NULL
            AND @log_to_table = 0
            BEGIN
                RAISERROR(N'CPU queries skipped: %s', 10, 1, @pd_catch_msg) WITH NOWAIT;
            END;

            IF  @pd_catch_msg IS NOT NULL
            AND @log_to_table = 1
            BEGIN
                RAISERROR(N'CPU query logging skipped: %s', 11, 1, @pd_catch_msg) WITH NOWAIT;
            END;
        END; /*End not skipping queries*/
    END; /*End CPU checks*/

    IF
    (
        @sample_seconds > 0
    AND @pass = 0
    )
    BEGIN
        SELECT
            @pass = 1;

        WAITFOR DELAY @waitfor;
        GOTO DO_OVER;
    END;

    troubleshoot_blocking:
    IF @troubleshoot_blocking = 1
    BEGIN
        /*
        Blocking chain analysis - mimics sp_WhoIsActive @find_block_leaders = 1
        Uses sys.sysprocesses to find both active and idle blockers,
        and sys.dm_os_waiting_tasks for sessions that wait on more than one
        */
        DECLARE
            @blocking_level integer = 0,
            @rows bigint = 0,
            @distance integer = 1,
            @handle varbinary(64),
            @session_id smallint,
            @unread_sessions bigint = 0,
            @unread_reason nvarchar(2048),
            @snapshot_start datetime2(7),
            @minimum_wait bigint = 1000,
            @ignored_parameters nvarchar(200);

        SELECT
            @skip_plan_xml = ISNULL(@skip_plan_xml, 0),
            @ignored_parameters =
                STUFF
                (
                    CASE
                        WHEN @log_to_table = 1
                        THEN N', @log_to_table'
                        ELSE N''
                    END +
                    CASE
                        WHEN @sample_seconds > 0
                        THEN N', @sample_seconds'
                        ELSE N''
                    END +
                    CASE
                        WHEN @what_to_check <> 'all'
                        THEN N', @what_to_check'
                        ELSE N''
                    END,
                    1,
                    2,
                    N''
                );

        IF @ignored_parameters IS NOT NULL
        BEGIN
            RAISERROR(N'@troubleshoot_blocking = 1 ignores these parameters: %s', 10, 1, @ignored_parameters) WITH NOWAIT;
        END;

        /*
        One snapshot of sysprocesses, so every step sees the same sessions.
        Its text columns are nchar, padded with spaces.
        */
        SELECT
            @snapshot_start = SYSDATETIME();

        SELECT
            sp.spid,
            sp.ecid,
            sp.request_id,
            sp.blocked,
            sp.waittime,
            lastwaittype = RTRIM(sp.lastwaittype),
            waitresource = RTRIM(sp.waitresource),
            sp.dbid,
            sp.cpu,
            sp.physical_io,
            sp.memusage,
            sp.open_tran,
            status = RTRIM(sp.status),
            cmd = RTRIM(sp.cmd),
            sp.sql_handle,
            sp.stmt_start,
            sp.stmt_end,
            loginame = RTRIM(sp.loginame),
            hostname = RTRIM(sp.hostname),
            program_name = RTRIM(sp.program_name),
            sp.login_time,
            sp.last_batch
        INTO #blocking_processes
        FROM sys.sysprocesses AS sp;

        CREATE CLUSTERED INDEX
            c
        ON #blocking_processes
            (spid, ecid);

        /*
        Who blocks whom, one row per session pair. sysprocesses has one row per
        thread with one blocker; dm_os_waiting_tasks has every blocker of a task.
        Negative blocked values are not sessions, and are handled below.
        */
        DECLARE
            @blocking_edges table
        (
            session_id smallint NOT NULL,
            blocking_session_id smallint NOT NULL,
            wait_time bigint NOT NULL,
            in_sysprocesses integer NOT NULL,
            PRIMARY KEY
                (blocking_session_id, session_id)
        );

        INSERT
            @blocking_edges
        (
            session_id,
            blocking_session_id,
            wait_time,
            in_sysprocesses
        )
        SELECT
            e.session_id,
            e.blocking_session_id,
            wait_time = MAX(e.wait_time),
            in_sysprocesses = MAX(e.in_sysprocesses)
        FROM
        (
            SELECT
                session_id = bp.spid,
                blocking_session_id = bp.blocked,
                wait_time = CONVERT(bigint, bp.waittime),
                in_sysprocesses = 1
            FROM #blocking_processes AS bp
            WHERE bp.blocked > 0
            AND   bp.blocked <> bp.spid

            UNION ALL

            SELECT
                session_id = wt.session_id,
                blocking_session_id = wt.blocking_session_id,
                wait_time = wt.wait_duration_ms,
                in_sysprocesses = 0
            FROM sys.dm_os_waiting_tasks AS wt
            WHERE wt.blocking_session_id > 0
            AND   wt.blocking_session_id <> wt.session_id
            /*
            Only waits that had begun when the snapshot did: edges of
            two different moments can make a cycle that never existed
            */
            AND   wt.wait_duration_ms >= DATEDIFF(MILLISECOND, @snapshot_start, SYSDATETIME())
            /*
            Both sessions must be in the snapshot
            */
            AND   EXISTS
                  (
                      SELECT
                          1/0
                      FROM #blocking_processes AS bp
                      WHERE bp.spid = wt.session_id
                  )
            AND   EXISTS
                  (
                      SELECT
                          1/0
                      FROM #blocking_processes AS bp
                      WHERE bp.spid = wt.blocking_session_id
                  )
        ) AS e
        GROUP BY
            e.session_id,
            e.blocking_session_id;

        /*
        The chain: each session once, with the parent, lead and level
        it has the first time that it is reached
        */
        DECLARE
            @blocking_chain table
        (
            session_id smallint NOT NULL
                PRIMARY KEY,
            blocking_session_id smallint NOT NULL,
            blocking_level integer NOT NULL,
            top_level_blocker smallint NOT NULL,
            blocking_chain nvarchar(4000) NOT NULL,
            blocked_session_count bigint NOT NULL
                DEFAULT 0,
            UNIQUE
                (blocking_level, session_id)
        );

        /*
        Lead blockers: sessions that block others and have no blocker in the
        edge list. Their own blocked value can be negative or their own id,
        and is kept so the output shows why they wait.
        */
        INSERT
            @blocking_chain
        (
            session_id,
            blocking_session_id,
            blocking_level,
            top_level_blocker,
            blocking_chain
        )
        SELECT
            session_id = bp.spid,
            blocking_session_id =
                CASE
                    WHEN MIN(bp.blocked) < 0
                    THEN MIN(bp.blocked)
                    ELSE MAX(bp.blocked)
                END,
            blocking_level = 0,
            top_level_blocker = bp.spid,
            blocking_chain = CONVERT(nvarchar(20), bp.spid) + N' lead blocker'
        FROM #blocking_processes AS bp
        WHERE EXISTS
              (
                  SELECT
                      1/0
                  FROM @blocking_edges AS be
                  WHERE be.blocking_session_id = bp.spid
              )
        AND   NOT EXISTS
              (
                  SELECT
                      1/0
                  FROM @blocking_edges AS be
                  WHERE be.session_id = bp.spid
              )
        GROUP BY
            bp.spid;

        /*
        Walk down one level at a time
        */
        WHILE 1 = 1
        BEGIN
            INSERT
                @blocking_chain
            (
                session_id,
                blocking_session_id,
                blocking_level,
                top_level_blocker,
                blocking_chain
            )
            SELECT
                x.session_id,
                x.blocking_session_id,
                blocking_level = @blocking_level + 1,
                x.top_level_blocker,
                blocking_chain =
                    REPLICATE(N' > ', @blocking_level + 1) +
                    CONVERT(nvarchar(20), x.blocking_session_id) +
                    N' blocking ' +
                    CONVERT(nvarchar(20), x.session_id)
            FROM
            (
                SELECT
                    be.session_id,
                    be.blocking_session_id,
                    bc.top_level_blocker,
                    /*
                    With several parents: the one in sysprocesses, longest wait, lowest blocker
                    */
                    n =
                        ROW_NUMBER() OVER
                        (
                            PARTITION BY
                                be.session_id
                            ORDER BY
                                be.in_sysprocesses DESC,
                                be.wait_time DESC,
                                be.blocking_session_id
                        )
                FROM @blocking_chain AS bc
                JOIN @blocking_edges AS be
                  ON be.blocking_session_id = bc.session_id
                WHERE bc.blocking_level = @blocking_level
                AND   NOT EXISTS
                      (
                          SELECT
                              1/0
                          FROM @blocking_chain AS bc2
                          WHERE bc2.session_id = be.session_id
                      )
            ) AS x
            WHERE x.n = 1;

            SELECT
                @rows = ROWCOUNT_BIG();

            IF @rows > 0
            BEGIN
                SELECT
                    @blocking_level += 1;

                CONTINUE;
            END;

            /*
            What is blocked and not reached is in a cycle, or behind one.
            Drop the sessions that block none of the others, then start
            again from the lowest session_id that is left. A cycle is a
            deadlock only if each wait in it has lasted @minimum_wait;
            after those, the rest get a plain lead blocker.
            */
            DECLARE
                @cycle table
            (
                session_id smallint NOT NULL
                    PRIMARY KEY
            );

            DELETE
                c
            FROM @cycle AS c;

            INSERT
                @cycle
            (
                session_id
            )
            SELECT DISTINCT
                be.session_id
            FROM @blocking_edges AS be
            WHERE be.wait_time >= @minimum_wait
            AND   NOT EXISTS
                  (
                      SELECT
                          1/0
                      FROM @blocking_chain AS bc
                      WHERE bc.session_id = be.session_id
                  );

            SELECT
                @rows = ROWCOUNT_BIG();

            WHILE @rows > 0
            BEGIN
                DELETE
                    c
                FROM @cycle AS c
                WHERE NOT EXISTS
                      (
                          SELECT
                              1/0
                          FROM @blocking_edges AS be
                          JOIN @cycle AS c2
                            ON c2.session_id = be.session_id
                          WHERE be.blocking_session_id = c.session_id
                          AND   be.wait_time >= @minimum_wait
                      );

                SELECT
                    @rows = ROWCOUNT_BIG();
            END;

            SELECT
                @session_id = MIN(c.session_id),
                @blocking_level = 0
            FROM @cycle AS c
            WHERE EXISTS
                  (
                      SELECT
                          1/0
                      FROM #blocking_processes AS bp
                      WHERE bp.spid = c.session_id
                  );

            IF @session_id IS NULL
            BEGIN
                IF @minimum_wait > 0
                BEGIN
                    SELECT
                        @minimum_wait = 0;

                    CONTINUE;
                END;

                BREAK;
            END;

            INSERT
                @blocking_chain
            (
                session_id,
                blocking_session_id,
                blocking_level,
                top_level_blocker,
                blocking_chain
            )
            SELECT
                session_id = @session_id,
                blocking_session_id =
                    CASE
                        WHEN MIN(bp.blocked) < 0
                        THEN MIN(bp.blocked)
                        ELSE MAX(bp.blocked)
                    END,
                blocking_level = 0,
                top_level_blocker = @session_id,
                blocking_chain =
                    CONVERT(nvarchar(20), @session_id) +
                    CASE
                        WHEN @minimum_wait > 0
                        THEN N' blocking cycle (deadlock)'
                        ELSE N' lead blocker'
                    END
            FROM #blocking_processes AS bp
            WHERE bp.spid = @session_id;

            SELECT
                @minimum_wait = 1000;
        END;

        /*
        Sessions that block nobody and wait on something that is not a session
        */
        INSERT
            @blocking_chain
        (
            session_id,
            blocking_session_id,
            blocking_level,
            top_level_blocker,
            blocking_chain
        )
        SELECT
            session_id = bp.spid,
            blocking_session_id = MIN(bp.blocked),
            blocking_level = 0,
            top_level_blocker = bp.spid,
            blocking_chain =
                CONVERT(nvarchar(20), bp.spid) +
                CASE MIN(bp.blocked)
                    WHEN -2
                    THEN N' blocked by an orphaned distributed transaction'
                    WHEN -3
                    THEN N' blocked by deferred recovery'
                    ELSE N' blocked by an unknown latch owner'
                END
        FROM #blocking_processes AS bp
        WHERE bp.blocked IN (-2, -3, -4, -5)
        AND   NOT EXISTS
              (
                  SELECT
                      1/0
                  FROM @blocking_chain AS bc
                  WHERE bc.session_id = bp.spid
              )
        GROUP BY
            bp.spid;

        /*
        Every session under each session, through any edge, each once
        */
        DECLARE
            @blocked_under table
        (
            session_id smallint NOT NULL,
            under_session_id smallint NOT NULL,
            distance integer NOT NULL,
            PRIMARY KEY
                (distance, session_id, under_session_id),
            UNIQUE
                (session_id, under_session_id)
        );

        INSERT
            @blocked_under
        (
            session_id,
            under_session_id,
            distance
        )
        SELECT
            session_id = be.blocking_session_id,
            under_session_id = be.session_id,
            distance = @distance
        FROM @blocking_edges AS be;

        SELECT
            @rows = ROWCOUNT_BIG();

        WHILE @rows > 0
        BEGIN
            INSERT
                @blocked_under
            (
                session_id,
                under_session_id,
                distance
            )
            SELECT DISTINCT
                bu.session_id,
                be.session_id,
                @distance + 1
            FROM @blocked_under AS bu
            JOIN @blocking_edges AS be
              ON be.blocking_session_id = bu.under_session_id
            WHERE bu.distance = @distance
            AND   NOT EXISTS
                  (
                      SELECT
                          1/0
                      FROM @blocked_under AS bu2
                      WHERE bu2.session_id = bu.session_id
                      AND   bu2.under_session_id = be.session_id
                  )
            OPTION(LOOP JOIN, FORCE ORDER);

            SELECT
                @rows = ROWCOUNT_BIG(),
                @distance += 1;
        END;

        UPDATE
            bc
        SET
            bc.blocked_session_count = c.blocked_session_count
        FROM @blocking_chain AS bc
        JOIN
        (
            SELECT
                bu.session_id,
                blocked_session_count = COUNT_BIG(*)
            FROM @blocked_under AS bu
            WHERE bu.under_session_id <> bu.session_id
            GROUP BY
                bu.session_id
        ) AS c
          ON c.session_id = bc.session_id;

        IF @debug = 1
        BEGIN
            SELECT
                table_name = '@blocking_edges',
                be.*
            FROM @blocking_edges AS be
            ORDER BY
                be.blocking_session_id,
                be.session_id;

            SELECT
                table_name = '@blocking_chain',
                bc.*
            FROM @blocking_chain AS bc
            ORDER BY
                bc.top_level_blocker,
                bc.blocking_level,
                bc.session_id;
        END;

        /*
        Session details, without the text and plans: those can wait on a lock
        */
        SELECT
            bc.session_id,
            bc.blocking_session_id,
            bc.blocking_level,
            bc.top_level_blocker,
            bc.blocking_chain,
            bc.blocked_session_count,
            sp.last_batch,
            sp.status,
            wait_type = ISNULL(w.lastwaittype, sp.lastwaittype),
            wait_time = ISNULL(w.waittime, sp.waittime),
            wait_resource = ISNULL(w.waitresource, sp.waitresource),
            cpu_time = ISNULL(der.cpu_time, sp.cpu),
            used_memory = ISNULL(der.granted_query_memory, sp.memusage),
            /*
            With no active request these are the session's totals
            */
            reads = ISNULL(der.reads, ISNULL(ses.reads, 0)),
            writes = ISNULL(der.writes, ISNULL(ses.writes, 0)),
            logical_reads = ISNULL(der.logical_reads, ISNULL(ses.logical_reads, 0)),
            open_transaction_count = sp.open_tran,
            database_name = DB_NAME(sp.dbid),
            sp.sql_handle,
            statement_start_offset = sp.stmt_start,
            statement_end_offset = sp.stmt_end,
            der.plan_handle,
            plan_start_offset = der.statement_start_offset,
            plan_end_offset = der.statement_end_offset,
            login_name = sp.loginame,
            host_name = sp.hostname,
            program_name = sp.program_name,
            sp.login_time,
            elapsed_time_ms =
                CASE
                    WHEN DATEDIFF(HOUR, ISNULL(der.start_time, sp.last_batch), SYSDATETIME()) > 576
                    THEN DATEDIFF(SECOND, ISNULL(der.start_time, sp.last_batch), SYSDATETIME())
                    /* a request that started after SYSDATETIME() was read */
                    WHEN ISNULL(der.start_time, sp.last_batch) > SYSDATETIME()
                    THEN 0
                    ELSE DATEDIFF(MILLISECOND, ISNULL(der.start_time, sp.last_batch), SYSDATETIME())
                END,
            is_seconds =
                CASE
                    WHEN DATEDIFF(HOUR, ISNULL(der.start_time, sp.last_batch), SYSDATETIME()) > 576
                    THEN 1
                    ELSE 0
                END,
            text_unread = CONVERT(bit, 0),
            query_text = CONVERT(nvarchar(max), NULL) COLLATE Latin1_General_BIN2,
            query_plan = CONVERT(nvarchar(max), NULL)
        INTO #blocking_report
        FROM @blocking_chain AS bc
        /*
        Session details come from the main thread (ecid 0), which is the
        only one with the sql_handle and statement offsets. The wait
        details come from the thread that is blocked by blocking_session_id,
        which for a parallel query is a worker thread, not ecid 0.
        A session with several active requests (MARS) has a main thread
        for each one: take one request, the blocked one if there is one
        */
        CROSS APPLY
        (
            SELECT TOP (1)
                spm.*
            FROM #blocking_processes AS spm
            WHERE spm.spid = bc.session_id
            AND   spm.ecid = 0
            ORDER BY
                CASE
                    WHEN EXISTS
                         (
                             SELECT
                                 1/0
                             FROM #blocking_processes AS spb
                             WHERE spb.spid = spm.spid
                             AND   spb.request_id = spm.request_id
                             AND
                             (
                                  spb.blocked = bc.blocking_session_id
                               OR spb.lastwaittype LIKE N'LCK[_]%'
                             )
                         )
                    THEN 0
                    ELSE 1
                END,
                spm.waittime DESC,
                spm.request_id
        ) AS sp
        OUTER APPLY
        (
            SELECT TOP (1)
                spw.lastwaittype,
                spw.waittime,
                spw.waitresource
            FROM #blocking_processes AS spw
            WHERE spw.spid = bc.session_id
            AND   spw.request_id = sp.request_id
            AND
            (
                 spw.blocked = bc.blocking_session_id
              OR spw.lastwaittype LIKE N'LCK[_]%'
            )
            /*
            A lock wait says more than a parallelism wait
            */
            ORDER BY
                CASE
                    WHEN spw.lastwaittype LIKE N'LCK[_]%'
                    THEN 0
                    ELSE 1
                END,
                CASE
                    WHEN spw.blocked = bc.blocking_session_id
                    THEN 0
                    ELSE 1
                END,
                spw.ecid
        ) AS w
        LEFT JOIN sys.dm_exec_requests AS der
          ON  der.session_id = bc.session_id
          AND der.request_id = sp.request_id
        LEFT JOIN sys.dm_exec_sessions AS ses
          ON ses.session_id = bc.session_id;

        CREATE CLUSTERED INDEX
            c
        ON #blocking_report
            (top_level_blocker, blocking_level, session_id);

        /*
        Text and plans, all at once. A lead blocker that altered a procedure
        holds a lock that this waits on, so give up and go one at a time.
        XACT_ABORT is off so a lock timeout does not doom a caller's transaction.
        */
        SET XACT_ABORT OFF;
        SET LOCK_TIMEOUT 1000;

        BEGIN TRY
            UPDATE
                br
            SET
                br.query_text =
                    SUBSTRING
                    (
                        dest.text COLLATE Latin1_General_BIN2,
                        (br.statement_start_offset / 2) + 1,
                        (
                            (
                                CASE br.statement_end_offset
                                    WHEN -1
                                    THEN DATALENGTH(dest.text)
                                    ELSE br.statement_end_offset
                                END - br.statement_start_offset
                            ) / 2
                        ) + 1
                    )
            FROM #blocking_report AS br
            CROSS APPLY sys.dm_exec_sql_text(br.sql_handle) AS dest;

            IF @skip_plan_xml = 0
            BEGIN
                UPDATE
                    br
                SET
                    br.query_plan = deqp.query_plan
                FROM #blocking_report AS br
                CROSS APPLY sys.dm_exec_text_query_plan
                (
                    br.plan_handle,
                    br.plan_start_offset,
                    br.plan_end_offset
                ) AS deqp;
            END;
        END TRY
        BEGIN CATCH
            IF ERROR_NUMBER() <> 1222
            BEGIN
                SET XACT_ABORT ON;
                THROW;
            END;

            SET LOCK_TIMEOUT 100;

            /*
            Text, one statement per sql_handle
            */
            DECLARE
                @text_handles table
            (
                sql_handle varbinary(64) NOT NULL
                    PRIMARY KEY
            );

            INSERT
                @text_handles
            (
                sql_handle
            )
            SELECT DISTINCT
                br.sql_handle
            FROM #blocking_report AS br
            WHERE br.sql_handle IS NOT NULL;

            WHILE 1 = 1
            BEGIN
                SELECT
                    @handle = NULL;

                SELECT TOP (1)
                    @handle = th.sql_handle
                FROM @text_handles AS th
                ORDER BY
                    th.sql_handle;

                IF @handle IS NULL
                BEGIN
                    BREAK;
                END;

                BEGIN TRY
                    UPDATE
                        br
                    SET
                        br.query_text =
                            SUBSTRING
                            (
                                dest.text COLLATE Latin1_General_BIN2,
                                (br.statement_start_offset / 2) + 1,
                                (
                                    (
                                        CASE br.statement_end_offset
                                            WHEN -1
                                            THEN DATALENGTH(dest.text)
                                            ELSE br.statement_end_offset
                                        END - br.statement_start_offset
                                    ) / 2
                                ) + 1
                            )
                    FROM #blocking_report AS br
                    CROSS APPLY sys.dm_exec_sql_text(@handle) AS dest
                    WHERE br.sql_handle = @handle;
                END TRY
                BEGIN CATCH
                    SELECT
                        @unread_reason = ERROR_MESSAGE();

                    UPDATE
                        br
                    SET
                        br.text_unread = 1
                    FROM #blocking_report AS br
                    WHERE br.sql_handle = @handle;

                    SELECT
                        @unread_sessions += ROWCOUNT_BIG();
                END CATCH;

                DELETE
                    th
                FROM @text_handles AS th
                WHERE th.sql_handle = @handle;
            END;

            /*
            Plans, one statement per session
            */
            SELECT
                @session_id = MIN(br.session_id)
            FROM #blocking_report AS br
            WHERE br.plan_handle IS NOT NULL
            AND   br.text_unread = 0
            AND   @skip_plan_xml = 0;

            WHILE @session_id IS NOT NULL
            BEGIN
                BEGIN TRY
                    UPDATE
                        br
                    SET
                        br.query_plan = deqp.query_plan
                    FROM #blocking_report AS br
                    CROSS APPLY sys.dm_exec_text_query_plan
                    (
                        br.plan_handle,
                        br.plan_start_offset,
                        br.plan_end_offset
                    ) AS deqp
                    WHERE br.session_id = @session_id;
                END TRY
                BEGIN CATCH
                    /* the plan stays NULL */
                END CATCH;

                SELECT
                    @session_id = MIN(br.session_id)
                FROM #blocking_report AS br
                WHERE br.plan_handle IS NOT NULL
                AND   br.text_unread = 0
                AND   br.session_id > @session_id;
            END;
        END CATCH;

        /*
        The caller's LOCK_TIMEOUT comes back when the procedure returns
        */
        SET XACT_ABORT ON;

        IF @unread_sessions > 0
        BEGIN
            RAISERROR(N'The query text of %I64d blocking session(s) could not be read: %s', 10, 1, @unread_sessions, @unread_reason) WITH NOWAIT;
        END;

        /*
        Half of a surrogate pair (half an emoji) makes FOR XML fail with error 6841.
        Replace a half with ?, rebuilding the text from the hex of its characters.
        */
        UPDATE
            br
        SET
            br.query_text =
                CONVERT(nvarchar(max), CONVERT(varbinary(max), x.hex, 2))
        FROM #blocking_report AS br
        CROSS APPLY
        (
            SELECT
                hex =
                (
                    SELECT
                        CASE
                            /* a high half with no low half after it */
                            WHEN u.this_unit BETWEEN 55296 AND 56319
                            AND  ISNULL(u.next_unit, 0) NOT BETWEEN 56320 AND 57343
                            THEN '3F00'
                            /* a low half with no high half before it */
                            WHEN u.this_unit BETWEEN 56320 AND 57343
                            AND  ISNULL(u.previous_unit, 0) NOT BETWEEN 55296 AND 56319
                            THEN '3F00'
                            ELSE CONVERT(char(4), CONVERT(binary(2), SUBSTRING(br.query_text, n.n, 1)), 2)
                        END
                    FROM
                    (
                        SELECT TOP (DATALENGTH(br.query_text) / 2)
                            n =
                                ROW_NUMBER() OVER
                                (
                                    ORDER BY
                                        1/0
                                )
                        FROM sys.all_columns AS ac1
                        CROSS JOIN sys.all_columns AS ac2
                    ) AS n
                    CROSS APPLY
                    (
                        SELECT
                            previous_unit = UNICODE(SUBSTRING(br.query_text, n.n - 1, 1)),
                            this_unit = UNICODE(SUBSTRING(br.query_text, n.n, 1)),
                            next_unit = UNICODE(SUBSTRING(br.query_text, n.n + 1, 1))
                    ) AS u
                    ORDER BY
                        n.n
                    FOR
                        XML
                        PATH(''),
                        TYPE
                ).value('.', 'varchar(max)')
        ) AS x
        WHERE CASE
                  WHEN PATINDEX(@surrogate_any, br.query_text) = 0
                  THEN 0
                  WHEN PATINDEX(@surrogate_high_unpaired, br.query_text) > 0
                  OR   PATINDEX(@surrogate_low_unpaired, br.query_text) > 0
                  OR   PATINDEX(@surrogate_high_at_end, br.query_text) > 0
                  OR   PATINDEX(@surrogate_low_at_start, br.query_text) > 0
                  THEN 1
                  ELSE 0
              END = 1
        OPTION(RECOMPILE);

        /*
        Final SELECT
        Column order matches sp_WhoIsActive where possible
        */
        SELECT
            [dd hh:mm:ss.mss] =
                CASE
                    WHEN br.is_seconds = 1
                    THEN CASE WHEN br.elapsed_time_ms / 86400 < 10 THEN '0' ELSE '' END +
                         CONVERT(varchar(10), br.elapsed_time_ms / 86400) +
                         ' ' +
                         RIGHT(CONVERT(varchar(30), DATEADD(SECOND, br.elapsed_time_ms, 0), 120), 8) +
                         '.000'
                    ELSE CASE WHEN br.elapsed_time_ms / 86400000 < 10 THEN '0' ELSE '' END +
                         CONVERT(varchar(10), br.elapsed_time_ms / 86400000) +
                         ' ' +
                         RIGHT(CONVERT(varchar(30), DATEADD(SECOND, br.elapsed_time_ms / 1000, 0), 120), 8) +
                         '.' +
                         RIGHT('000' + CONVERT(varchar(3), br.elapsed_time_ms % 1000), 3)
                END,
            br.session_id,
            blocking_session_id = NULLIF(br.blocking_session_id, 0),
            br.blocking_level,
            br.top_level_blocker,
            br.blocking_chain,
            br.blocked_session_count,
            query_text =
            (
                SELECT
                    [processing-instruction(query)] =
                        REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                        REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                        REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                        REPLACE(REPLACE(REPLACE(
                            br.query_text,
                        NCHAR(65535), N'?'), NCHAR(65534), N'?'),
                        NCHAR(31), N'?'), NCHAR(30), N'?'), NCHAR(29), N'?'), NCHAR(28), N'?'), NCHAR(27), N'?'), NCHAR(26), N'?'), NCHAR(25), N'?'), NCHAR(24), N'?'), NCHAR(23), N'?'), NCHAR(22), N'?'),
                        NCHAR(21), N'?'), NCHAR(20), N'?'), NCHAR(19), N'?'), NCHAR(18), N'?'), NCHAR(17), N'?'), NCHAR(16), N'?'), NCHAR(15), N'?'), NCHAR(14), N'?'), NCHAR(12), N'?'),
                        NCHAR(11), N'?'), NCHAR(8), N'?'), NCHAR(7), N'?'), NCHAR(6), N'?'), NCHAR(5), N'?'), NCHAR(4), N'?'), NCHAR(3), N'?'), NCHAR(2), N'?'), NCHAR(1), N'?'), NCHAR(0), N'?'),
                        N'<?', N'??'), N'?>', N'? >')
                WHERE br.query_text IS NOT NULL
                FOR XML PATH(''),
                    TYPE
            ),
            query_plan =
                CASE
                    WHEN br.query_plan IS NULL
                    THEN NULL
                    WHEN TRY_CAST(br.query_plan AS xml) IS NOT NULL
                    THEN TRY_CAST(br.query_plan AS xml)
                    WHEN TRY_CAST(br.query_plan AS xml) IS NULL
                    THEN
                    (
                        SELECT
                            [processing-instruction(query_plan)] =
                                N'-- ' + NCHAR(13) + NCHAR(10) +
                                N'-- This is a huge query plan.' + NCHAR(13) + NCHAR(10) +
                                N'-- Remove the headers and footers, save it as a .sqlplan file, and re-open it.' + NCHAR(13) + NCHAR(10) +
                                NCHAR(13) + NCHAR(10) +
                                REPLACE(br.query_plan, N'<RelOp', NCHAR(13) + NCHAR(10) + N'<RelOp') +
                                NCHAR(13) + NCHAR(10) COLLATE Latin1_General_Bin2
                        FOR XML PATH(N''),
                            TYPE
                    )
                END,
            br.login_name,
            wait_time_ms = br.wait_time,
            wait_type = NULLIF(br.wait_type, N'MISCELLANEOUS'),
            br.wait_resource,
            br.reads,
            br.writes,
            br.logical_reads,
            br.cpu_time,
            br.used_memory,
            br.status,
            br.open_transaction_count,
            br.host_name,
            br.database_name,
            br.program_name,
            br.last_batch,
            br.login_time
        FROM #blocking_report AS br
        ORDER BY
            br.top_level_blocker,
            br.blocking_level,
            br.session_id;

        RETURN;
    END; /*End troubleshoot_blocking*/

    IF @debug = 1
    BEGIN
        SELECT
            table_name = '@waits',
            x.*
        FROM @waits AS x
        ORDER BY
            x.wait_type
        OPTION(RECOMPILE);

        SELECT
            table_name = '@file_metrics',
            x.*
        FROM @file_metrics AS x
        ORDER BY
            x.database_name,
            x.sample_time
        OPTION(RECOMPILE);

        SELECT
            table_name = '@dm_os_performance_counters',
            x.*
        FROM @dm_os_performance_counters AS x
        ORDER BY
            x.counter_name
        OPTION(RECOMPILE);

        SELECT
            table_name = '@threadpool_waits',
            x.*
        FROM @threadpool_waits AS x
        ORDER BY
            x.wait_duration_ms DESC
        OPTION(RECOMPILE);

        SELECT
            pattern =
                'parameters',
            what_to_check =
                @what_to_check,
            skip_queries =
                @skip_queries,
            skip_plan_xml =
                @skip_plan_xml,
            minimum_disk_latency_ms =
                @minimum_disk_latency_ms,
            cpu_utilization_threshold =
                @cpu_utilization_threshold,
            skip_waits =
                @skip_waits,
            skip_perfmon =
                @skip_perfmon,
            sample_seconds =
                @sample_seconds,
            help =
                @help,
            debug =
                @debug,
            version =
                @version,
            version_date =
                @version_date;

        SELECT
            pattern =
                'variables',
            azure =
                @azure,
            pool_sql =
                @pool_sql,
            pages_kb =
                @pages_kb,
            mem_sql =
                @mem_sql,
            helpful_new_columns =
                @helpful_new_columns,
            cpu_sql =
                @cpu_sql,
            cool_new_columns =
                @cool_new_columns,
            reserved_worker_count_out =
                @reserved_worker_count_out,
            reserved_worker_count =
                @reserved_worker_count,
            cpu_details =
                @cpu_details,
            cpu_details_output =
                @cpu_details_output,
            cpu_details_columns =
                @cpu_details_columns,
            cpu_details_select =
                @cpu_details_select,
            cpu_details_from =
                @cpu_details_from,
            database_size_out =
                @database_size_out,
            database_size_out_gb =
                @database_size_out_gb,
            total_physical_memory_gb =
                @total_physical_memory_gb,
            cpu_utilization =
                @cpu_utilization,
            low_memory =
                @low_memory,
            disk_check =
                @disk_check,
            live_plans =
                @live_plans,
            pass =
                @pass,
            [waitfor] =
                @waitfor,
            prefix =
                @prefix,
            memory_grant_cap =
                @memory_grant_cap;

        SELECT
            pattern =
                'logging parameters',
            log_to_table =
                @log_to_table,
            log_database_name =
                @log_database_name,
            log_schema_name =
                @log_schema_name,
            log_table_name_prefix =
                @log_table_name_prefix,
            log_database_schema =
                @log_database_schema,
            log_table_waits =
                @log_table_waits,
            log_table_file_metrics =
                @log_table_file_metrics,
            log_table_perfmon =
                @log_table_perfmon,
            log_table_memory =
                @log_table_memory,
            log_table_cpu =
                @log_table_cpu,
            log_table_memory_consumers =
                @log_table_memory_consumers,
            log_table_memory_queries =
                @log_table_memory_queries,
            log_table_cpu_queries =
                @log_table_cpu_queries,
            log_table_cpu_events =
                @log_table_cpu_events;

    END; /*End Debug*/
END; /*Final End*/
GO
