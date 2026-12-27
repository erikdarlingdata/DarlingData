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
██████╗ ███████╗██████╗ ███████╗
██╔══██╗██╔════╝██╔══██╗██╔════╝
██████╔╝█████╗  ██████╔╝█████╗
██╔═══╝ ██╔══╝  ██╔══██╗██╔══╝
██║     ███████╗██║  ██║██║
╚═╝     ╚══════╝╚═╝  ╚═╝╚═╝

 ██████╗██╗  ██╗███████╗ ██████╗██╗  ██╗
██╔════╝██║  ██║██╔════╝██╔════╝██║ ██╔╝
██║     ███████║█████╗  ██║     █████╔╝
██║     ██╔══██║██╔══╝  ██║     ██╔═██╗
╚██████╗██║  ██║███████╗╚██████╗██║  ██╗
 ╚═════╝╚═╝  ╚═╝╚══════╝ ╚═════╝╚═╝  ╚═╝

Copyright 2027 Darling Data, LLC
https://www.erikdarling.com/

For usage and licensing details, run:
EXECUTE sp_PerfCheck
    @help = 1;

For working through errors:
EXECUTE sp_PerfCheck
    @debug = 1;

For support, head over to GitHub:
https://code.erikdarling.com

*/

IF OBJECT_ID(N'dbo.sp_PerfCheck', N'P') IS NULL
BEGIN
    EXECUTE(N'CREATE PROCEDURE dbo.sp_PerfCheck AS RETURN 138;');
END;
GO

ALTER PROCEDURE
    dbo.sp_PerfCheck
(
    @database_name sysname = NULL, /* Database to check, NULL for all user databases */
    @slow_read_ms decimal(10, 2) = 20.0, /* Flag data-file reads slower than this (ms); High at 5x */
    @slow_write_ms decimal(10, 2) = 20.0, /* Flag data-file writes slower than this (ms); High at 5x */
    /*
    decimal(38, 2), not decimal(5, 2). These compare against
    #wait_stats.wait_time_percent_of_uptime, which is decimal(38, 2) because
    cumulative wait time across all schedulers routinely runs to several
    hundred or several thousand percent of wall-clock uptime on a many-core
    server. decimal(5, 2) caps an override at 999.99, which cannot express a
    threshold in the range the column actually reports.
    */
    @significant_wait_threshold_pct decimal(38, 2) = 10.0, /* Minimum % of uptime for a wait to be reported */
    @wait_high_pct decimal(38, 2) = 50.0, /* Resource wait at/above this % of uptime is High */
    @wait_medium_pct decimal(38, 2) = 20.0, /* Resource wait at/above this % of uptime is Medium */
    @memory_grant_warning integer = 100, /* Forced grants at/above this count are Medium */
    @memory_grant_critical integer = 10000, /* Forced grants at/above this count are High */
    @memory_grant_timeout_warning decimal(38, 2) = 10.0, /* Grant timeouts above this count are Medium */
    @memory_grant_timeout_critical decimal(38, 2) = 100.0, /* Grant timeouts above this count are High */
    @help bit = 0, /*For helpfulness*/
    @debug bit = 0, /* Print diagnostic messages */
    @version varchar(30) = NULL OUTPUT, /* Returns version */
    @version_date datetime = NULL OUTPUT /* Returns version date */
)
WITH RECOMPILE
AS
BEGIN
    SET NOCOUNT ON;
    SET ROWCOUNT 0; /* A caller's limit would cut the results short */
    SET NUMERIC_ROUNDABORT OFF; /* A caller's ON would end the run with error 8115 */
    SET IMPLICIT_TRANSACTIONS OFF; /* A caller's ON would leave a transaction open */
    SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

    BEGIN TRY
        /*
        Set version information
        */
    SELECT
        @version = N'3.0',
        @version_date = N'20270101';

    /*
    Help section, for help.
    Will become more helpful when out of beta.
    */
    IF @help = 1
    BEGIN
        SELECT
            help = N'hello, i am sp_PerfCheck'
          UNION ALL
        SELECT
            help = N'i look at important performance settings and metrics'
          UNION ALL
        SELECT
            help = N'don''t hate me because i''m beautiful.'
          UNION ALL
        SELECT
            help = N'brought to you by erikdarling.com / code.erikdarling.com';

        /*
        Parameters
        */
        SELECT
            parameter_name =
                ap.name,
            data_type =
                t.name,
            description =
                CASE
                    ap.name
                    WHEN N'@database_name' THEN 'the name of the database you wish to analyze; on Azure SQL Database, only the database you are connected to'
                    WHEN N'@help' THEN 'displays this help information'
                    WHEN N'@debug' THEN 'prints debug information during execution'
                    WHEN N'@version' THEN 'returns the version number of the procedure'
                    WHEN N'@version_date' THEN 'returns the date this version was released'
                    WHEN N'@slow_read_ms' THEN 'flag data-file reads slower than this many ms (High at 5x)'
                    WHEN N'@slow_write_ms' THEN 'flag data-file writes slower than this many ms (High at 5x)'
                    WHEN N'@significant_wait_threshold_pct' THEN 'minimum percent of uptime for a wait to be reported'
                    WHEN N'@wait_high_pct' THEN 'a resource wait at or above this percent of uptime is High priority'
                    WHEN N'@wait_medium_pct' THEN 'a resource wait at or above this percent of uptime is Medium priority'
                    WHEN N'@memory_grant_warning' THEN 'forced memory grants at or above this cumulative count are Medium'
                    WHEN N'@memory_grant_critical' THEN 'forced memory grants at or above this cumulative count are High'
                    WHEN N'@memory_grant_timeout_warning' THEN 'memory grant timeouts above this cumulative count are Medium'
                    WHEN N'@memory_grant_timeout_critical' THEN 'memory grant timeouts above this cumulative count are High'
                    ELSE NULL
                END,
            valid_inputs =
                CASE
                    ap.name
                    WHEN N'@database_name' THEN 'the name of a database you wish to check'
                    WHEN N'@help' THEN '0 or 1'
                    WHEN N'@debug' THEN '0 or 1'
                    WHEN N'@version' THEN 'OUTPUT parameter'
                    WHEN N'@version_date' THEN 'OUTPUT parameter'
                    WHEN N'@slow_read_ms' THEN '0 or any positive number of milliseconds'
                    WHEN N'@slow_write_ms' THEN '0 or any positive number of milliseconds'
                    WHEN N'@significant_wait_threshold_pct' THEN '0 or any positive percentage'
                    WHEN N'@wait_high_pct' THEN '0 or any positive percentage'
                    WHEN N'@wait_medium_pct' THEN '0 or any positive percentage'
                    WHEN N'@memory_grant_warning' THEN '0 or any positive integer'
                    WHEN N'@memory_grant_critical' THEN '0 or any positive integer'
                    WHEN N'@memory_grant_timeout_warning' THEN '0 or any positive number'
                    WHEN N'@memory_grant_timeout_critical' THEN '0 or any positive number'
                    ELSE NULL
                END,
            defaults =
                CASE
                    ap.name
                    WHEN N'@database_name' THEN 'NULL'
                    WHEN N'@help' THEN 'false'
                    WHEN N'@debug' THEN 'false'
                    WHEN N'@version' THEN 'NULL'
                    WHEN N'@version_date' THEN 'NULL'
                    WHEN N'@slow_read_ms' THEN '20.0'
                    WHEN N'@slow_write_ms' THEN '20.0'
                    WHEN N'@significant_wait_threshold_pct' THEN '10.0'
                    WHEN N'@wait_high_pct' THEN '50.0'
                    WHEN N'@wait_medium_pct' THEN '20.0'
                    WHEN N'@memory_grant_warning' THEN '100'
                    WHEN N'@memory_grant_critical' THEN '10000'
                    WHEN N'@memory_grant_timeout_warning' THEN '10.0'
                    WHEN N'@memory_grant_timeout_critical' THEN '100.0'
                    ELSE NULL
                END
        FROM sys.all_parameters AS ap
        JOIN sys.all_objects AS o
          ON ap.object_id = o.object_id
        JOIN sys.types AS t
          ON  ap.system_type_id = t.system_type_id
          AND ap.user_type_id = t.user_type_id
        WHERE o.name = N'sp_PerfCheck'
        ORDER BY
            ap.parameter_id
        OPTION(MAXDOP 1, RECOMPILE);

        SELECT
            mit_license_yo = 'i am MIT licensed, so like, do whatever'

        UNION ALL

        SELECT
            mit_license_yo = 'see printed messages for full license';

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
    END;

    /*
    Default any tuning threshold left NULL or negative back to its documented
    value, so a caller can override only the ones they care about. A CASE on
    ">= 0" catches both NULL (UNKNOWN) and negative in one shot.
    */
    SELECT
        @slow_read_ms =
            CASE
                WHEN @slow_read_ms >= 0
                THEN @slow_read_ms
                ELSE 20.0
            END,
        @slow_write_ms =
            CASE
                WHEN @slow_write_ms >= 0
                THEN @slow_write_ms
                ELSE 20.0
            END,
        @significant_wait_threshold_pct =
            CASE
                WHEN @significant_wait_threshold_pct >= 0
                THEN @significant_wait_threshold_pct
                ELSE 10.0
            END,
        @wait_high_pct =
            CASE
                WHEN @wait_high_pct >= 0
                THEN @wait_high_pct
                ELSE 50.0
            END,
        @wait_medium_pct =
            CASE
                WHEN @wait_medium_pct >= 0
                THEN @wait_medium_pct
                ELSE 20.0
            END,
        @memory_grant_warning =
            CASE
                WHEN @memory_grant_warning >= 0
                THEN @memory_grant_warning
                ELSE 100
            END,
        @memory_grant_critical =
            CASE
                WHEN @memory_grant_critical >= 0
                THEN @memory_grant_critical
                ELSE 10000
            END,
        @memory_grant_timeout_warning =
            CASE
                WHEN @memory_grant_timeout_warning >= 0
                THEN @memory_grant_timeout_warning
                ELSE 10.0
            END,
        @memory_grant_timeout_critical =
            CASE
                WHEN @memory_grant_timeout_critical >= 0
                THEN @memory_grant_timeout_critical
                ELSE 100.0
            END;

    /*
    Variable Declarations
    */
    DECLARE
        @product_version sysname =
            CONVERT
            (
                sysname,
                SERVERPROPERTY(N'ProductVersion')
            ),
        @product_version_major decimal(10, 2) =
            SUBSTRING
            (
                CONVERT
                (
                    sysname,
                    SERVERPROPERTY(N'ProductVersion')
                ),
                1,
                CHARINDEX
                (
                    '.',
                    CONVERT
                    (
                        sysname,
                        SERVERPROPERTY(N'ProductVersion')
                    )
                ) + 1
            ),
        @product_version_minor decimal(10, 2) =
            PARSENAME
            (
                CONVERT
                (
                    varchar(32),
                    CONVERT
                    (
                        sysname,
                        SERVERPROPERTY(N'ProductVersion')
                    )
                ),
                2
            ),
        @product_level sysname =
            CONVERT
            (
                sysname,
                SERVERPROPERTY(N'ProductLevel')
            ),
        @product_edition sysname =
            CONVERT
            (
                sysname,
                SERVERPROPERTY(N'Edition')
            ),
        @server_name sysname =
            CONVERT
            (
                sysname,
                SERVERPROPERTY(N'ServerName')
            ),
        @engine_edition integer =
            CONVERT
            (
                integer,
                SERVERPROPERTY(N'EngineEdition')
            ),
        @start_time datetime2(0) = SYSDATETIME(),
        @error_message nvarchar(4000) = N'',
        @sql nvarchar(max) = N'',
        @azure_sql_db bit = 0,
        @azure_managed_instance bit = 0,
        @aws_rds bit = 0,
        @is_sysadmin bit =
            ISNULL
            (
                IS_SRVROLEMEMBER(N'sysadmin'),
                0
            ),
        @can_read_file_io bit = 0,
        @has_view_server_state bit =
        /*
            I'm using this as a shortcut here so I don't
            have to do anything else later if not sa
        */
            ISNULL
            (
                IS_SRVROLEMEMBER(N'sysadmin'),
                0
            ),
        @current_database_name sysname,
        @current_database_id integer,
        @filter_database_id integer,
        @processors integer,
        @message nvarchar(4000),
        /* Memory configuration variables */
        @min_server_memory bigint,
        @max_server_memory bigint,
        @physical_memory_gb decimal(10, 2),
        /* MAXDOP and CTFP variables */
        @max_dop integer,
        @cost_threshold integer,
        /* Other configuration variables */
        @priority_boost bit,
        @lightweight_pooling bit,
        @affinity_mask bigint,
        @affinity_io_mask bigint,
        @affinity64_mask bigint,
        @affinity64_io_mask bigint,
        /* TempDB configuration variables */
        @tempdb_data_file_count integer,
        @tempdb_log_file_count integer,
        @min_data_file_size decimal(18, 2),
        @max_data_file_size decimal(18, 2),
        @size_difference_pct decimal(18, 2),
        @has_percent_growth bit,
        /* Set threshold for "slow" autogrowth (in ms) */
        @slow_autogrow_ms integer = 1000,  /* 1 second */
        @trace_path nvarchar(260),
        @has_tables bit = 0,
        /* Determine total waits, uptime, and significant waits */
        @total_waits bigint,
        @uptime_ms bigint,
        @significant_wait_threshold_avg decimal(10, 2) = 10.0, /* Or avg wait time > 10ms */
        /* Threshold settings for stolen memory alert */
        @buffer_pool_size_gb decimal(38, 2),
        @stolen_memory_gb decimal(38, 2),
        @stolen_memory_pct decimal(10, 2),
        @stolen_memory_threshold_pct decimal(10, 2) = 15.0, /* Alert if more than 15% memory is stolen */
        /* CPU scheduling variables */
        @signal_wait_time_ms bigint,
        @total_wait_time_ms bigint,
        @sos_scheduler_yield_ms bigint,
        @signal_wait_ratio decimal(10, 2),
        @sos_scheduler_yield_pct_of_uptime decimal(10, 2),
        /* First check what columns exist in sys.databases to handle version differences */
        @has_is_ledger bit = 0,
        @has_is_accelerated_database_recovery bit = 0,
        /*SQLDB stuff for IO stats*/
        @io_sql nvarchar(max) = N'',
        @file_io_sql nvarchar(max) = N'',
        @db_size_sql nvarchar(max) = N'',
        @tempdb_files_sql nvarchar(max) = N'',
        /* TempDB pagelatch contention variables */
        @pagelatch_wait_hours decimal(38, 6),
        @wait_base_hours decimal(38, 6),
        @pagelatch_ratio_to_uptime decimal(10,4),
        /* Memory health history variables (SQL Server 2025+) */
        @health_history_exists bit =
            CASE
                WHEN OBJECT_ID('sys.dm_os_memory_health_history') IS NOT NULL
                THEN CONVERT(bit, 'true')
                ELSE CONVERT(bit, 'false')
            END,
        @health_history_count bigint = 0;


    /*
    Check for VIEW SERVER STATE permission. Ask for it by name: on SQL Server
    2022 and later, VIEW SERVER PERFORMANCE STATE is enough to read
    sys.dm_os_sys_info, but not for every view that the checks read. Together
    with VIEW SERVER SECURITY STATE it is.
    Azure SQL DB has no such permission to ask for, so it gets a test read.
    */
    IF  @is_sysadmin = 0
    AND @engine_edition <> 5
    BEGIN
        SET @has_view_server_state =
            ISNULL
            (
                HAS_PERMS_BY_NAME(NULL, NULL, N'VIEW SERVER STATE'),
                0
            );

        /* These two names give NULL before SQL Server 2022 */
        IF  @has_view_server_state = 0
        AND HAS_PERMS_BY_NAME(NULL, NULL, N'VIEW SERVER PERFORMANCE STATE') = 1
        BEGIN
            SET @can_read_file_io = 1;

            IF HAS_PERMS_BY_NAME(NULL, NULL, N'VIEW SERVER SECURITY STATE') = 1
            BEGIN
                SET @has_view_server_state = 1;
            END;
        END;
    END;

    IF  @is_sysadmin = 0
    AND @engine_edition = 5
    BEGIN
        BEGIN TRY
            EXECUTE sys.sp_executesql
                N'
                    SELECT
                        @has_view_server_state = 1
                    FROM sys.dm_os_sys_info AS osi;
                ',
                N'@has_view_server_state bit OUTPUT',
                  @has_view_server_state OUTPUT;
        END TRY
        BEGIN CATCH
            SET @has_view_server_state = 0;
        END CATCH;
    END;

    IF @has_view_server_state = 1
    OR @engine_edition = 5
    BEGIN
        SET @can_read_file_io = 1;
    END;

    IF @debug = 1
    BEGIN
        SELECT
            permission_check = N'Permission Check',
            is_sysadmin = @is_sysadmin,
            has_view_server_state = @has_view_server_state;
    END;

    /*
    Environment Detection
    */

    /* Is this Azure SQL DB? */
    IF @engine_edition = 5
    BEGIN
        SET @azure_sql_db = 1;
    END;

    /* Is this Azure Managed Instance? */
    IF @engine_edition = 8
    BEGIN
        SET @azure_managed_instance = 1;
    END;

    /* Is this AWS RDS? Only check if not Azure */
    IF  @azure_sql_db = 0
    AND @azure_managed_instance = 0
    BEGIN
        IF DB_ID('rdsadmin') IS NOT NULL
        BEGIN
            SET @aws_rds = 1;
        END;
    END;

    IF @debug = 1
    BEGIN
        SELECT
            environment_check = N'Environment Check',
            product_version = @product_version,
            product_version_major = @product_version_major,
            engine_edition = @engine_edition,
            is_azure = @azure_sql_db,
            is_azure_managed_instance = @azure_managed_instance,
            is_aws_rds = @aws_rds;
    END;

    /*
    Validate @database_name up front, before any check runs. If the
    caller named a database that does not exist (a typo), or one that is
    not ONLINE (mid-restore, RECOVERY_PENDING, SUSPECT, a log-shipping
    standby), the per-database checks match no rows and the report comes
    back with no database findings and no error - reading as "this
    database is clean" when it was never looked at. Fail loudly here
    rather than running the whole server sweep and then returning empty.
    Azure SQL DB can only look at the database of the connection, so any
    other name is an error there.
    */
    IF  @azure_sql_db = 1
    AND @database_name <> DB_NAME()
    BEGIN
        RAISERROR(N'On Azure SQL Database, only the database of the connection can be checked. Connect to the database %s and run this again there, or leave out @database_name to check the current database.', 11, 1, @database_name) WITH NOWAIT;
    END;

    IF  @database_name IS NOT NULL
    AND @azure_sql_db = 0
    BEGIN
        IF NOT EXISTS
        (
            SELECT
                1/0
            FROM sys.databases AS d
            WHERE d.name = @database_name
        )
        BEGIN
            /*
            Severity 11 hands control to the CATCH block at the end of the
            procedure, whose THROW re-raises this to the caller, so no
            RETURN is needed (or reachable) here.
            */
            RAISERROR(N'The database %s does not exist on this server. Check the name and try again.', 11, 1, @database_name) WITH NOWAIT;
        END;

        IF NOT EXISTS
        (
            SELECT
                1/0
            FROM sys.databases AS d
            WHERE d.name = @database_name
            AND   d.state = 0 /* ONLINE */
        )
        BEGIN
            /*
            Severity 11 hands control to the CATCH block at the end of the
            procedure, whose THROW re-raises this to the caller, so no
            RETURN is needed (or reachable) here.
            */
            RAISERROR(N'The database %s exists but is not ONLINE, so its configuration cannot be analyzed. Run without @database_name for the server-level checks.', 11, 1, @database_name) WITH NOWAIT;
        END;

        SELECT TOP (1) @filter_database_id = d.database_id
        FROM sys.databases AS d
        WHERE d.name = @database_name
        AND   d.state = 0; /* ONLINE */
    END;

    /*
    Create a table for stuff I care about from sys.databases
    With comments on what we want to check
    */
    CREATE TABLE
        #databases
    (
        name sysname NOT NULL,
        database_id integer NOT NULL,
        compatibility_level tinyint NOT NULL,
        collation_name sysname NULL,
        user_access_desc nvarchar(60) NOT NULL,
        is_read_only bit NOT NULL,
        is_auto_close_on bit NOT NULL,
        is_auto_shrink_on bit NOT NULL,
        state_desc nvarchar(60) NOT NULL,
        snapshot_isolation_state_desc nvarchar(60) NOT NULL,
        is_read_committed_snapshot_on bit NOT NULL,
        is_auto_create_stats_on bit NOT NULL,
        is_auto_create_stats_incremental_on bit NOT NULL,
        is_auto_update_stats_on bit NOT NULL,
        is_auto_update_stats_async_on bit NOT NULL,
        is_ansi_nulls_on bit NOT NULL,
        is_ansi_warnings_on bit NOT NULL,
        is_concat_null_yields_null_on bit NOT NULL,
        is_quoted_identifier_on bit NOT NULL,
        is_parameterization_forced bit NOT NULL,
        is_query_store_on bit NOT NULL,
        is_distributor bit NOT NULL,
        is_cdc_enabled bit NOT NULL,
        delayed_durability_desc nvarchar(60) NULL,
        /*
        Nullable on purpose. A database that is closed (AUTO_CLOSE), OFFLINE, or
        otherwise inaccessible returns NULL for is_accelerated_database_recovery_on
        in sys.databases - ADR state lives with the database, not in master
        metadata, so it can't be read while the database is shut. The collection
        below has no state filter, so a single inaccessible database would
        otherwise fail this INSERT with Msg 515 and abort the whole check. NULL
        flows through harmlessly: the ADR finding tests "= 0", which NULL never
        satisfies, so a database we cannot assess simply gets no recommendation.
        */
        is_accelerated_database_recovery_on bit NULL,
        is_ledger_on bit NULL
    );

    /* Create table for database scoped configurations */
    CREATE TABLE
        #database_scoped_configs
    (
        database_id integer NOT NULL,
        database_name sysname NOT NULL,
        configuration_id integer NOT NULL,
        name nvarchar(60) NOT NULL,
        value sql_variant NULL,
        value_for_secondary sql_variant NULL,
        is_value_default bit NOT NULL
    );

    /*
    Create Results Table
    */
    CREATE TABLE
        #results
    (
        id integer IDENTITY PRIMARY KEY CLUSTERED,
        check_id integer NOT NULL,
        priority integer NOT NULL,
        category nvarchar(50) NOT NULL,
        finding nvarchar(200) NOT NULL,
        database_name sysname NOT NULL DEFAULT N'N/A',
        /*
        Wide, not sysname. The storage checks (3001, 3002, 3003) put a file or
        drive location in here: drive_location and physical_name are both
        nvarchar(260) and hold the full blob storage URL for a data file on
        Azure, and 3001/3002 append N' (' + type_desc + N')' on top of that.
        sysname truncates at 128 characters and even 260 is not enough for the
        longest path plus its suffix. Overflow raises Msg 8152 inside the outer
        TRY, which kills the entire run rather than just the storage findings.
        */
        object_name nvarchar(500) NOT NULL DEFAULT N'N/A',
        details nvarchar(4000) NULL,
        url nvarchar(200) NULL
    );

    /*
    Create Server Info Table
    */
    CREATE TABLE
        #server_info
    (
        id integer IDENTITY PRIMARY KEY CLUSTERED,
        /* Holds a label and a database name, so wider than sysname */
        info_type nvarchar(200) NOT NULL,
        value nvarchar(4000) NULL
    );

    /* Create temp table to store TempDB file info */
    CREATE TABLE
        #tempdb_files
    (
        file_id integer NOT NULL,
        file_name sysname NOT NULL,
        type_desc nvarchar(60) NOT NULL,
        size_mb decimal(18, 2) NOT NULL,
        max_size_mb decimal(18, 2) NOT NULL,
        growth_mb decimal(18, 2) NOT NULL,
        is_percent_growth bit NOT NULL
    );

    /* Create temp table for IO stats */
    CREATE TABLE
        #io_stats
    (
        database_name sysname NOT NULL,
        database_id integer NOT NULL,
        file_name sysname NOT NULL,
        type_desc nvarchar(60) NOT NULL,
        io_stall_read_ms bigint NOT NULL,
        num_of_reads bigint NOT NULL,
        avg_read_latency_ms decimal(18, 2) NOT NULL,
        io_stall_write_ms bigint NOT NULL,
        num_of_writes bigint NOT NULL,
        avg_write_latency_ms decimal(18, 2) NOT NULL,
        io_stall_ms bigint NOT NULL,
        total_io bigint NOT NULL,
        avg_io_latency_ms decimal(18, 2) NOT NULL,
        size_mb decimal(18, 2) NOT NULL,
        drive_location nvarchar(260) NULL,
        physical_name nvarchar(260) NOT NULL
    );

    /*
    Create Database List for Iteration
    */
    CREATE TABLE
        #database_list
    (
        id integer IDENTITY PRIMARY KEY CLUSTERED,
        database_name sysname NOT NULL,
        database_id integer NOT NULL,
        state integer NOT NULL,
        state_desc nvarchar(60) NOT NULL,
        compatibility_level integer NOT NULL,
        recovery_model_desc nvarchar(60) NOT NULL,
        is_read_only bit NOT NULL,
        is_in_standby bit NOT NULL,
        is_encrypted bit NOT NULL,
        create_date datetime NOT NULL,
        can_access bit NOT NULL
    );

    /* Create a temp table for trace flags */
    CREATE TABLE
        #trace_flags
    (
        trace_flag integer NOT NULL,
        status integer NOT NULL,
        global integer NOT NULL,
        session integer NOT NULL
    );

    /* Create temp table for trace events */
    CREATE TABLE
        #trace_events
    (
        id integer IDENTITY PRIMARY KEY CLUSTERED,
        event_time datetime NOT NULL,
        event_class integer NOT NULL,
        event_subclass integer NULL,
        event_name sysname NULL,
        category_name sysname NULL,
        database_name sysname NULL,
        database_id integer NULL,
        file_name nvarchar(260) NULL,
        object_name sysname NULL,
        object_type integer NULL,
        duration_ms bigint NULL,
        severity integer NULL,
        success bit NULL,
        error integer NULL,
        text_data nvarchar(MAX) NULL,
        file_growth bigint NULL,
        is_auto bit NULL,
        spid integer NOT NULL
    );

    /* Define event class mapping for more readable output */
    CREATE TABLE
        #event_class_map
    (
        event_class integer PRIMARY KEY CLUSTERED,
        event_name sysname NOT NULL,
        category_name sysname NOT NULL
    );

    /* Create temp table for wait stats */
    CREATE TABLE
        #wait_stats
    (
        id integer IDENTITY PRIMARY KEY CLUSTERED,
        wait_type nvarchar(60) NOT NULL,
        description nvarchar(100) NOT NULL,
        wait_time_ms bigint NOT NULL,
        wait_time_minutes AS (wait_time_ms / 1000.0 / 60.0),
        wait_time_hours AS (wait_time_ms / 1000.0 / 60.0 / 60.0),
        waiting_tasks_count bigint NOT NULL,
        avg_wait_ms AS (wait_time_ms * 1.0 / NULLIF(waiting_tasks_count, 0)),
        percentage decimal(5, 2) NOT NULL,
        signal_wait_time_ms bigint NOT NULL,
        /*
        decimal(38, 2), not decimal(6, 2). This is cumulative wait time
        across all schedulers as a percentage of wall-clock uptime, so
        on a many-core server it routinely runs to several hundred or
        several thousand percent (64 cores fully waiting is ~6400%).
        decimal(6, 2) caps at 9999.99, and the overflow THREW out of the
        whole procedure - no health findings at all - on exactly the
        busy, high-core servers that most need checking.
        */
        wait_time_percent_of_uptime decimal(38, 2) NULL,
        category nvarchar(50) NOT NULL
    );

    /* Create temp table for benign waits to filter out */
    CREATE TABLE
        #benign_waits
    (
        wait_type nvarchar(60) PRIMARY KEY CLUSTERED
    );

    /* Populate benign waits table */
    INSERT INTO
        #benign_waits
    (
        wait_type
    )
    VALUES
        (N'BROKER_EVENTHANDLER'),
        (N'BROKER_RECEIVE_WAITFOR'),
        (N'BROKER_TASK_STOP'),
        (N'BROKER_TO_FLUSH'),
        (N'BROKER_TRANSMITTER'),
        (N'CHECKPOINT_QUEUE'),
        (N'CLR_AUTO_EVENT'),
        (N'CLR_MANUAL_EVENT'),
        (N'DBMIRROR_DBM_EVENT'),
        (N'DBMIRROR_EVENTS_QUEUE'),
        (N'DBMIRROR_WORKER_QUEUE'),
        (N'DBMIRRORING_CMD'),
        (N'DIRTY_PAGE_POLL'),
        (N'DISPATCHER_QUEUE_SEMAPHORE'),
        (N'FSAGENT'),
        (N'FT_IFTS_SCHEDULER_IDLE_WAIT'),
        (N'FT_IFTSHC_MUTEX'),
        (N'HADR_CLUSAPI_CALL'),
        (N'HADR_FILESTREAM_IOMGR_IOCOMPLETION'),
        (N'HADR_LOGCAPTURE_WAIT'),
        (N'HADR_NOTIFICATION_DEQUEUE'),
        (N'HADR_TIMER_TASK'),
        (N'HADR_WORK_QUEUE'),
        (N'KSOURCE_WAKEUP'),
        (N'LAZYWRITER_SLEEP'),
        (N'LOGMGR_QUEUE'),
        (N'MEMORY_ALLOCATION_EXT'),
        (N'ONDEMAND_TASK_QUEUE'),
        (N'PARALLEL_REDO_DRAIN_WORKER'),
        (N'PARALLEL_REDO_WORKER_WAIT_WORK'),
        (N'PREEMPTIVE_XE_GETTARGETSTATE'),
        (N'PREEMPTIVE_XE_DISPATCHER'),
        (N'PVS_PREALLOCATE'),
        (N'PWAIT_DIRECTLOGCONSUMER_GETNEXT'),
        (N'PWAIT_EXTENSIBILITY_CLEANUP_TASK'),
        (N'QDS_ASYNC_QUEUE'),
        (N'QDS_PERSIST_TASK_MAIN_LOOP_SLEEP'),
        (N'QDS_CLEANUP_STALE_QUERIES_TASK_MAIN_LOOP_SLEEP'),
        (N'QDS_SHUTDOWN_QUEUE'),
        (N'REQUEST_FOR_DEADLOCK_SEARCH'),
        (N'RESOURCE_QUEUE'),
        (N'SERVER_IDLE_CHECK'),
        (N'SLEEP_DBSTARTUP'),
        (N'SLEEP_DCOMSTARTUP'),
        (N'SLEEP_MASTERDBREADY'),
        (N'SLEEP_MASTERMDREADY'),
        (N'SLEEP_MASTERUPGRADED'),
        (N'SLEEP_MSDBSTARTUP'),
        (N'SLEEP_SYSTEMTASK'),
        (N'SLEEP_TEMPDBSTARTUP'),
        (N'SNI_HTTP_ACCEPT'),
        (N'SOS_WORK_DISPATCHER'),
        (N'SP_SERVER_DIAGNOSTICS_SLEEP'),
        (N'SQLTRACE_BUFFER_FLUSH'),
        (N'SQLTRACE_INCREMENTAL_FLUSH_SLEEP'),
        (N'SQLTRACE_WAIT_ENTRIES'),
        (N'STARTUP_DEPENDENCY_MANAGER'),
        (N'WAIT_FOR_RESULTS'),
        (N'WAITFOR'),
        (N'WAITFOR_TASKSHUTDOWN'),
        (N'WAIT_XTP_HOST_WAIT'),
        (N'WAIT_XTP_OFFLINE_CKPT_NEW_LOG'),
        (N'WAIT_XTP_CKPT_CLOSE'),
        (N'XE_DISPATCHER_JOIN'),
        (N'XE_DISPATCHER_WAIT'),
        (N'XE_LIVE_TARGET_TVF'),
        (N'XE_TIMER_EVENT'),
        (N'XTP_PREEMPTIVE_TASK');

    /* Create temp table for database I/O stalls */
    CREATE TABLE
        #io_stalls_by_db
    (
        database_name sysname NOT NULL,
        database_id integer NOT NULL,
        total_io_stall_ms bigint NOT NULL,
        total_io_mb decimal(18, 2) NOT NULL,
        avg_io_stall_ms decimal(18, 2) NOT NULL,
        read_io_stall_ms bigint NOT NULL,
        read_io_mb decimal(18, 2) NOT NULL,
        avg_read_stall_ms decimal(18, 2) NOT NULL,
        write_io_stall_ms bigint NOT NULL,
        write_io_mb decimal(18, 2) NOT NULL,
        avg_write_stall_ms decimal(18, 2) NOT NULL,
        total_size_mb decimal(18, 2) NOT NULL
    );

    /*
    Collect basic server information (works on all platforms)
    */
    IF @debug = 1
    BEGIN
        RAISERROR('Collecting server information', 0, 1) WITH NOWAIT;
    END;

    /* Basic server information that works across all platforms */
    INSERT INTO
        #server_info
    (
        info_type,
        value
    )
    VALUES
        (N'sp_PerfCheck', N'Brought to you by Darling Data');

    INSERT INTO
        #server_info
    (
        info_type,
        value
    )
    VALUES
        (N'https://code.erikdarling.com', N'https://erikdarling.com');

    INSERT INTO
        #server_info
    (
        info_type,
        value
    )
    VALUES
    (
        N'Version',
        @version +
        N' (' +
        CONVERT
        (
            varchar(10),
            @version_date,
            101
        ) +
        N')'
    );

    /* Using server name variable declared earlier */
    INSERT INTO
        #server_info
    (
        info_type,
        value
    )
    VALUES
        (N'Server Name', @server_name);

    /* Using product version and level variables declared earlier */
    INSERT INTO
        #server_info
    (
        info_type,
        value
    )
    VALUES
    (
        N'SQL Server Version',
        @product_version +
        N' (' +
        @product_level +
        N')'
    );

    /* Using product edition variable declared earlier */
    INSERT INTO
        #server_info
    (
        info_type,
        value
    )
    VALUES
        (N'SQL Server Edition', @product_edition);

    /* Environment information - Already detected earlier */
    INSERT INTO
        #server_info
    (
        info_type,
        value
    )
    SELECT
        N'Environment',
        CASE
            WHEN @azure_sql_db = 1
            THEN N'Azure SQL Database'
            WHEN @azure_managed_instance = 1
            THEN N'Azure SQL Managed Instance'
            WHEN @aws_rds = 1
            THEN N'AWS RDS SQL Server'
            ELSE N'On-premises or IaaS SQL Server'
        END;

    /* Uptime information - works on all platforms if permissions allow */
    IF @has_view_server_state = 1
    BEGIN
        INSERT INTO
            #server_info
        (
            info_type,
            value
        )
        /*
        Whole days come from seconds. DATEDIFF(DAY, ...) counts midnights,
        so 16 hours of uptime that crosses midnight showed as 1 day next to
        a correct 16-hour time part.
        */
        SELECT
            N'Uptime',
            CONVERT
            (
                nvarchar(30),
                DATEDIFF
                (
                    SECOND,
                    osi.sqlserver_start_time,
                    SYSDATETIME()
                ) / 86400
            ) +
            N' days, ' +
            CONVERT
            (
                nvarchar(8),
                CONVERT
                (
                    time,
                    DATEADD
                    (
                        SECOND,
                        DATEDIFF
                        (
                            SECOND,
                            osi.sqlserver_start_time,
                            SYSDATETIME()
                        ) % 86400,
                        '00:00:00'
                    )
                ),
                108
            ) +
            N' (hh:mm:ss)'
        FROM sys.dm_os_sys_info AS osi;
    END
    ELSE
    BEGIN
        INSERT INTO
            #server_info
        (
            info_type,
            value
        )
        VALUES
            (N'Uptime', N'Information unavailable (requires VIEW SERVER STATE permission)');
    END;

    /* CPU information - works on all platforms if permissions allow */
    IF @has_view_server_state = 1
    BEGIN
        INSERT INTO
            #server_info
        (
            info_type,
            value
        )
        SELECT
            N'CPU',
            CONVERT(nvarchar(10), osi.cpu_count) +
            N' logical processors, ' +
            /*
            hyperthread_ratio is logical processors per socket, not a core
            count. Sockets times cores per socket is the physical core count;
            if either is not reported, leave the core count out.
            */
            ISNULL
            (
                CONVERT(nvarchar(10), NULLIF(osi.socket_count * osi.cores_per_socket, 0)) +
                N' physical cores, ',
                N''
            ) +
            CONVERT(nvarchar(10), ISNULL(osi.numa_node_count, 1)) +
            N' NUMA node(s)'
        FROM sys.dm_os_sys_info AS osi;

        /* Store processor count for TempDB file count checks */
        SELECT
            @processors = osi.cpu_count
        FROM sys.dm_os_sys_info AS osi;
    END
    ELSE
    BEGIN
        INSERT INTO
            #server_info
        (
            info_type,
            value
        )
        VALUES
            (N'CPU', N'Information unavailable (requires VIEW SERVER STATE permission)');
    END;

    /* Check for offline schedulers */
    IF @azure_sql_db = 0 /* Not applicable to Azure SQL DB */
    AND @has_view_server_state = 1 /* Requires VIEW SERVER STATE permission */
    BEGIN
        INSERT INTO
            #results
        (
            check_id,
            priority,
            category,
            finding,
            details,
            url
        )
        SELECT
            check_id = 4001,
            priority = 10, /* Critical: missing CPU resources */
            category = N'CPU Configuration',
            finding = N'Offline CPU Schedulers',
            details =
                CONVERT(nvarchar(10), COUNT_BIG(*)) +
                N' CPU scheduler(s) are offline out of ' +
                CONVERT(nvarchar(10), (SELECT cpu_count FROM sys.dm_os_sys_info)) +
                N' logical processors. This reduces available processing power. ' +
                N'Check affinity mask configuration, licensing, or VM CPU cores/sockets',
            url = N'https://erikdarling.com/sp_perfcheck/#OfflineCPU'
        FROM sys.dm_os_schedulers AS dos
        WHERE dos.is_online = 0
        HAVING
            COUNT_BIG(*) > 0; /* Only if there are offline schedulers */
    END;

    /* Check for forced grants and memory grant timeouts - requires VIEW SERVER STATE permission */
    IF @has_view_server_state = 1
    BEGIN
        /* Check for forced grants */
        INSERT INTO
            #results
        (
            check_id,
            priority,
            category,
            finding,
            details,
            url
        )
        SELECT
            check_id = 4101,
            priority =
                CASE
                    WHEN SUM(ders.forced_grant_count) >= @memory_grant_critical
                    THEN 20 /* High: heavy, sustained memory pressure */
                    WHEN SUM(ders.forced_grant_count) >= @memory_grant_warning
                    THEN 30 /* Medium */
                    ELSE 40 /* Low: a handful since startup, likely transient */
                END,
            category = N'Memory Pressure',
            finding = N'Memory-Starved Queries: Forced Grants',
            details =
                N'dm_exec_query_resource_semaphores reports ' +
                CONVERT(nvarchar(20), SUM(ders.forced_grant_count)) +
                N' forced memory grants since startup. Queries ran with less memory than they asked for and spilled to tempdb. ' +
                N'Review oversized grants (large sorts and hashes), query tuning, and max server memory.',
            url = N'https://erikdarling.com/sp_perfcheck/#MemoryStarved'
        FROM sys.dm_exec_query_resource_semaphores AS ders
        WHERE ders.forced_grant_count > 0
        HAVING
            SUM(ders.forced_grant_count) > 0; /* Only if there are actually forced grants */

        /* Check for memory grant timeouts */
        INSERT INTO
            #results
        (
            check_id,
            priority,
            category,
            finding,
            details,
            url
        )
        SELECT
            check_id = 4103,
            priority =
                CASE
                    WHEN SUM(ders.timeout_error_count) > @memory_grant_timeout_critical
                    THEN 20 /* High: queries repeatedly failing to get memory */
                    WHEN SUM(ders.timeout_error_count) > @memory_grant_timeout_warning
                    THEN 30 /* Medium */
                    ELSE 40 /* Low: a few since startup, likely transient */
                END,
            category = N'Memory Pressure',
            finding = N'Memory-Starved Queries: Grant Timeouts',
            details =
                N'dm_exec_query_resource_semaphores reports ' +
                CONVERT(nvarchar(20), SUM(ders.timeout_error_count)) +
                N' memory grant timeouts since startup. Queries waited a long time for a memory grant and gave up (error 8645). ' +
                N'Review oversized grants, RESOURCE_SEMAPHORE waits, and max server memory.',
            url = N'https://erikdarling.com/sp_perfcheck/#MemoryStarved'
        FROM sys.dm_exec_query_resource_semaphores AS ders
        WHERE ders.timeout_error_count > 0
        HAVING
            SUM(ders.timeout_error_count) > 0; /* Only if there are actually forced grants */
    END;

    /* Check for SQL Server memory dumps (on-prem only) */
    IF  @azure_sql_db = 0
    AND @azure_managed_instance = 0
    AND @has_view_server_state = 1 /* Requires sysadmin permission */
    BEGIN
        /* First check if the DMV exists (SQL 2008+) */
        IF OBJECT_ID('sys.dm_server_memory_dumps') IS NOT NULL
        BEGIN
            INSERT INTO
                #results
            (
                check_id,
                priority,
                category,
                finding,
                details,
                url
            )
            /*
            A creation_time before 1990 means that SQL Server does not know
            the date (Linux can give 1601-01-01). Those dumps sort last, so the
            one row kept is the newest dump that has a date, if there is one.
            */
            SELECT TOP (1)
                check_id = 4102,
                priority =
                    CASE
                        WHEN d.recent_dumps > 0
                        THEN 10 /* Critical: server crashing */
                        ELSE 30 /* Medium: dumps exist, but their age is not known */
                    END,
                category = N'Server Stability',
                finding = N'Memory Dumps Detected In Last 90 Days',
                details =
                    CASE
                        WHEN d.recent_dumps > 0
                        THEN CONVERT(nvarchar(20), d.recent_dumps) +
                             N' memory dump(s) found. Most recent: ' +
                             CONVERT(nvarchar(30), d.creation_time, 120) +
                             N' at ' +
                             d.filename +
                             CASE
                                 WHEN d.undated_dumps > 0
                                 THEN N'. SQL Server gives no date for another ' +
                                      CONVERT(nvarchar(20), d.undated_dumps) +
                                      N' dump(s), which may be old'
                                 ELSE N''
                             END +
                             N'. Check the SQL Server error log and Windows event logs.'
                        ELSE CONVERT(nvarchar(20), d.undated_dumps) +
                             N' memory dump(s) found, but SQL Server gives no date for them, so they may be old. One of them: ' +
                             d.filename +
                             N'. Check the dates of the files and the SQL Server error log.'
                    END,
                url = N'https://erikdarling.com/sp_perfcheck/#MemoryDumps'
            FROM
            (
                SELECT
                    dsmd.filename,
                    dsmd.creation_time,
                    recent_dumps =
                        SUM
                        (
                            CASE
                                WHEN dsmd.creation_time >= '19900101'
                                THEN 1
                                ELSE 0
                            END
                        ) OVER (),
                    undated_dumps =
                        SUM
                        (
                            CASE
                                WHEN dsmd.creation_time < '19900101'
                                THEN 1
                                ELSE 0
                            END
                        ) OVER ()
                FROM sys.dm_server_memory_dumps AS dsmd
                WHERE dsmd.creation_time >= DATEADD(DAY, -90, SYSDATETIME())
                OR    dsmd.creation_time < '19900101'
            ) AS d
            ORDER BY
                d.creation_time DESC,
                d.filename DESC;
        END;
    END;

    IF @has_view_server_state = 1
    BEGIN
    /* Check for high number of deadlocks */
    INSERT INTO
        #results
    (
        check_id,
        priority,
        category,
        finding,
        details,
        url
    )
    SELECT
        check_id = 5103,
        /*
        Rate is deadlocks-per-day, and it has to be computed from
        DATEDIFF(SECOND, ...) scaled by 86400, not DATEDIFF(DAY, ...).
        A DAY-based denominator rounds sub-day uptime to 0, the NULLIF then
        collapses the whole expression to NULL, and NULL evaluates as UNKNOWN
        in the WHERE below, which silently skips the deadlock check entirely
        until the server has been up across a calendar day boundary. The
        SECOND-based rate is identical in threshold semantics for any uptime
        of 1 second or more.
        */
        priority =
            CASE
                WHEN
                (
                    p.cntr_value *
                    86400.0 /
                    NULLIF
                    (
                        DATEDIFF
                        (
                            SECOND,
                            osi.sqlserver_start_time,
                            SYSDATETIME()
                        ),
                        0
                    )
                ) > 100
                THEN 20 /* High: >100 deadlocks/day */
                WHEN
                (
                    p.cntr_value *
                    86400.0 /
                    NULLIF
                    (
                        DATEDIFF
                        (
                            SECOND,
                            osi.sqlserver_start_time,
                            SYSDATETIME()
                        ),
                        0
                    )
                ) > 50
                THEN 20 /* High: >50 deadlocks/day is still severe */
                ELSE 30 /* Medium: >9 deadlocks/day */
            END,
        category = N'Concurrency',
        finding = N'High Number of Deadlocks',
        /*
        The text uses the same seconds-based uptime as the priority and the
        WHERE. DATEDIFF(DAY, ...) and DATEDIFF(HOUR, ...) count boundaries,
        so the per-day average in the text could differ from the rate that
        set the priority.
        */
        details =
            CASE
                WHEN DATEDIFF(SECOND, osi.sqlserver_start_time, SYSDATETIME()) >= 86400
                THEN
                    N'Server is averaging ' +
                    CONVERT(nvarchar(20), CONVERT(decimal(10, 2), p.cntr_value * 86400.0 /
                      DATEDIFF(SECOND, osi.sqlserver_start_time, SYSDATETIME()))) +
                    N' deadlocks per day since startup (' +
                    CONVERT(nvarchar(20), p.cntr_value) +
                    N' total deadlocks over ' +
                    CONVERT(nvarchar(20), CONVERT(decimal(10, 1), DATEDIFF(SECOND, osi.sqlserver_start_time, SYSDATETIME()) / 86400.0)) +
                    N' days). ' +
                    N'High deadlock rates indicate concurrency issues that should be investigated.'
                ELSE
                    N'Server has recorded ' +
                    CONVERT(nvarchar(20), p.cntr_value) +
                    N' deadlocks in ' +
                    CONVERT(nvarchar(20), CONVERT(decimal(10, 1), DATEDIFF(SECOND, osi.sqlserver_start_time, SYSDATETIME()) / 3600.0)) +
                    N' hours since startup. ' +
                    N'High deadlock rates indicate concurrency issues that should be investigated.'
            END,
        url = N'https://erikdarling.com/sp_perfcheck/#Deadlocks'
    FROM sys.dm_os_performance_counters AS p
    CROSS JOIN sys.dm_os_sys_info AS osi
    WHERE RTRIM(p.counter_name) = N'Number of Deadlocks/sec'
    AND   RTRIM(p.instance_name) = N'_Total'
    AND   p.cntr_value > 9 /* A few deadlocks soon after a restart are not a daily rate */
    AND
    (
        p.cntr_value *
        86400.0 /
        NULLIF
        (
            DATEDIFF
            (
                SECOND,
                osi.sqlserver_start_time,
                SYSDATETIME()
            ),
            0
        )
    ) > 9; /* More than 9 deadlocks per day */

    /* Check for large USERSTORE_TOKENPERM (security cache). It has a row for each memory node, so add them up */
    INSERT INTO
        #results
    (
        check_id,
        priority,
        category,
        finding,
        details,
        url
    )
    SELECT
        check_id = 4104,
        priority =
            CASE
                WHEN CONVERT(decimal(10, 2), (SUM(domc.pages_kb) / 1024.0 / 1024.0)) > 5
                THEN 20 /* High: >5GB security cache is severe */
                WHEN CONVERT(decimal(10, 2), (SUM(domc.pages_kb) / 1024.0 / 1024.0)) > 2
                THEN 30 /* Medium: 2-5GB security cache */
                ELSE 40 /* Low: 1-2GB security cache */
            END,
        category = N'Memory Usage',
        finding = N'Large Security Token Cache',
        details =
            N'TokenAndPermUserStore cache size is ' +
            CONVERT(nvarchar(20), CONVERT(decimal(10, 2), SUM(domc.pages_kb) / 1024.0 / 1024.0)) +
            N' GB. Large security caches can consume significant memory and may indicate security-related issues ' +
            N'such as excessive application role usage or frequent permission changes. ' +
            N'Consider using dbo.ClearTokenPerm stored procedure to manage this issue.',
        url = N'https://erikdarling.com/sp_perfcheck/#SecurityToken'
    FROM sys.dm_os_memory_clerks AS domc
    WHERE domc.type = N'USERSTORE_TOKENPERM'
    AND   domc.name = N'TokenAndPermUserStore'
    HAVING
        SUM(domc.pages_kb) >= 1048576; /* Only if bigger than 1 GB */

    /* Get physical memory for LPIM check */
    SELECT
        @physical_memory_gb =
            CONVERT
            (
                decimal(10, 2),
                osi.physical_memory_kb / 1024.0 / 1024.0
            )
    FROM sys.dm_os_sys_info AS osi;
    END;

    /* Check if Lock Pages in Memory is enabled.
       Only on-prem can change LPIM. Azure Managed Instance and AWS RDS
       both run SQL Server on platforms that don't expose the
       LockPagesInMemory user right, so flagging them is unactionable
       noise. Matches the IFI check gate below for consistency.
       The finding is also left out on Linux, which has no such right. */
    IF  @azure_sql_db = 0
    AND @azure_managed_instance = 0
    AND @aws_rds = 0
    AND @has_view_server_state = 1
    BEGIN
        /* The host platform: sys.dm_os_host_info is new in SQL Server 2017, and 2016 is Windows only */
        DECLARE
            @host_platform nvarchar(256) = N'Windows';

        IF OBJECT_ID(N'sys.dm_os_host_info') IS NOT NULL
        BEGIN
            EXECUTE sys.sp_executesql
                N'
                SELECT
                    @host_platform = dohi.host_platform
                FROM sys.dm_os_host_info AS dohi;',
                N'@host_platform nvarchar(256) OUTPUT',
                  @host_platform OUTPUT;
        END;

        INSERT INTO
            #results
        (
            check_id,
            priority,
            category,
            finding,
            details,
            url
        )
        SELECT
            check_id = 4105,
            priority = 40, /* Low: best practice */
            category = N'Memory Configuration',
            finding = N'Lock Pages in Memory Not Enabled',
            details =
                N'SQL Server is not using locked pages in memory (LPIM). This can lead to Windows ' +
                N'taking memory away from SQL Server under memory pressure, causing performance issues. ' +
                N'For production SQL Servers with 32GB of memory or more, LPIM should be enabled.',
            url = N'https://erikdarling.com/sp_perfcheck/#LPIM'
        FROM sys.dm_os_sys_info AS osi
        WHERE osi.sql_memory_model_desc = N'CONVENTIONAL' /* Conventional means not using LPIM */
        AND   @physical_memory_gb >= 31.5 /* Servers sold as 32GB often report a little less */
        AND   @host_platform <> N'Linux';

        INSERT
            #server_info
        (
            info_type,
            value
        )
        SELECT
            N'Memory Model',
            osi.sql_memory_model_desc
        FROM sys.dm_os_sys_info AS osi;
    END;

    /* Check if Instant File Initialization is enabled (on-prem only) */
    IF  @azure_sql_db = 0
    AND @azure_managed_instance = 0
    AND @aws_rds = 0
    AND @has_view_server_state = 1
    BEGIN
        INSERT INTO
            #server_info
        (
            info_type,
            value
        )
        SELECT
            N'Instant File Initialization',
            /* The aggregate gives a row even when the engine is not listed, as on Linux before 2025 */
            COALESCE
            (
                MAX
                (
                    CASE
                        WHEN dss.instant_file_initialization_enabled = N'Y'
                        THEN N'Enabled'
                        ELSE N'Disabled'
                    END
                ),
                N'Not reported by this platform'
            )
        FROM sys.dm_server_services AS dss
        WHERE dss.filename LIKE N'%sqlservr.exe%';

        INSERT INTO
            #results
        (
            check_id,
            priority,
            category,
            finding,
            details,
            url
        )
        SELECT TOP (1)
            check_id = 4106,
            priority = 40, /* Low: best practice */
            category = N'Storage Configuration',
            finding = N'Instant File Initialization Disabled',
            details =
                N'Instant File Initialization is not enabled. This can significantly slow down database file ' +
                N'creation and growth operations, as SQL Server must zero out data files before using them. ' +
                N'Enable this feature by granting the "Perform Volume Maintenance Tasks" permission to the SQL Server service account.',
            url = N'https://erikdarling.com/sp_perfcheck/#IFI'
        FROM sys.dm_server_services AS dss
        WHERE dss.filename LIKE N'%sqlservr.exe%'
        AND   dss.instant_file_initialization_enabled = N'N';
    END;

    /* Check if Resource Governor is enabled, leaving this check open for all versions */
    IF @has_view_server_state = 1
    BEGIN
        /* First, add Resource Governor status to server info */
        IF EXISTS (SELECT 1/0 FROM sys.resource_governor_configuration AS rgc WHERE rgc.is_enabled = 1)
        BEGIN
            INSERT INTO
                #server_info
            (
                info_type,
                value
            )
            SELECT
                N'Resource Governor',
                N'Enabled';

        END
        ELSE
        BEGIN
            INSERT INTO
                #server_info
            (
                info_type,
                value
            )
            SELECT
                N'Resource Governor',
                N'Disabled';
        END;
    END;

    /* Check for globally enabled trace flags (not in Azure) */
    IF  @azure_sql_db = 0
    AND @azure_managed_instance = 0
    AND @aws_rds = 0
    BEGIN
        /* Capture trace flags */
        BEGIN TRY
            INSERT INTO
                #trace_flags
            (
                trace_flag,
                status,
                global,
                session
            )
            EXECUTE sys.sp_executesql
                N'DBCC TRACESTATUS WITH NO_INFOMSGS';
        END TRY
        BEGIN CATCH
            IF @debug = 1
            BEGIN
                SET @error_message = N'Error capturing trace flags: ' + ERROR_MESSAGE();
                PRINT @error_message;
            END;

            /* Log error in results */
            INSERT INTO #results
            (
                check_id,
                priority,
                category,
                finding,
                details
            )
            VALUES
            (
                9998,
                50, /* Informational: collection error */
                N'Errors',
                N'Error Capturing Trace Flags',
                N'Unable to capture trace flags: ' + ERROR_MESSAGE()
            );
        END CATCH;

        /* Add trace flags to server info */
        IF EXISTS (SELECT 1/0 FROM #trace_flags AS tf WHERE tf.global = 1)
        BEGIN
            INSERT INTO
                #server_info
            (
                info_type,
                value
            )
            SELECT
                N'Global Trace Flags',
                STUFF
                (
                    (
                        SELECT
                            N', ' +
                            CONVERT(varchar(10), tf.trace_flag)
                        FROM #trace_flags AS tf
                        WHERE tf.global = 1
                        ORDER BY
                            tf.trace_flag
                        FOR
                            XML
                            PATH('')
                    ),
                    1,
                    2,
                    N''
                );
        END;

        /*
        Flag notable global trace flags with interpretation. The complete list
        is in #server_info; here we call out the ones that change behavior
        server-wide or are redundant on modern versions, with severity by how
        much they matter. Benign flags (backup-message suppression, lightweight
        profiling, deadlock logging) are left in the server-info list only.
        */
        INSERT INTO
            #results
        (
            check_id,
            priority,
            category,
            finding,
            object_name,
            details,
            url
        )
        SELECT
            check_id = 1012,
            priority =
                CASE tf.trace_flag
                    WHEN 1211 THEN 20 /* High: disables lock escalation entirely */
                    WHEN 3608 THEN 20 /* High: startup-only flag set globally */
                    WHEN 3609 THEN 20 /* High: startup-only flag set globally */
                    WHEN 1224 THEN 30 /* Medium */
                    WHEN 834  THEN 30 /* Medium */
                    ELSE 40 /* Low: notable but not dangerous */
                END,
            category = N'Server Configuration',
            finding = N'Notable Global Trace Flag',
            object_name = N'TF ' + CONVERT(nvarchar(10), tf.trace_flag),
            details =
                N'Global trace flag ' +
                CONVERT(nvarchar(10), tf.trace_flag) +
                N' is enabled. ' +
                CASE tf.trace_flag
                    WHEN 1211 THEN N'Disables lock escalation entirely, which can bloat lock memory and hurt concurrency. Almost never recommended; prefer 1224 if you truly must.'
                    WHEN 1224 THEN N'Disables count-based lock escalation (escalation still happens under memory pressure). Rarely necessary.'
                    WHEN 3608 THEN N'A startup-only flag (recover master only) that should not be set on a running production server.'
                    WHEN 3609 THEN N'A startup-only flag (skip tempdb creation) that should not be set on a running production server.'
                    WHEN 834  THEN N'Uses large-page allocations for the buffer pool. Can slow or block startup and interacts badly with columnstore; use deliberately.'
                    WHEN 4199 THEN N'Enables all query optimizer hotfixes globally, which can change plans server-wide. On 2016+ prefer the database-scoped QUERY_OPTIMIZER_HOTFIXES option.'
                    WHEN 8048 THEN N'Partitions memory objects per CPU to reduce spinlock contention. Only relevant on high-core NUMA servers.'
                    WHEN 1117 THEN N'Grows all files in a filegroup together. Redundant for tempdb on 2016+, where this is already the default.'
                    WHEN 1118 THEN N'Forces full-extent allocation. Redundant on 2016+, where this is already the default for tempdb.'
                    WHEN 2371 THEN N'Lowers the auto-update-statistics threshold. Redundant on 2016+ at compatibility level 130+.'
                    ELSE N'Review whether it is still needed.'
                END,
            url = N'https://erikdarling.com/sp_perfcheck/#TraceFlags'
        FROM #trace_flags AS tf
        WHERE tf.global = 1
        AND   tf.trace_flag IN (1211, 1224, 3608, 3609, 834, 4199, 8048, 1117, 1118, 2371);
    END;

    /* Memory information - works on all platforms if permissions allow */
    IF @has_view_server_state = 1
    BEGIN
        INSERT INTO
            #server_info
        (
            info_type,
            value
        )
        SELECT
            N'Memory',
            N'Total: ' +
            CONVERT
            (
                nvarchar(20),
                CONVERT
                (
                    decimal(10, 2),
                    osi.physical_memory_kb / 1024.0 / 1024.0
                )
            ) +
            N' GB, ' +
            N'Target: ' +
            CONVERT
            (
                nvarchar(20),
                CONVERT
                (
                    decimal(10, 2),
                    osi.committed_target_kb / 1024.0 / 1024.0
                )
            ) +
            N' GB'
        FROM sys.dm_os_sys_info AS osi;
    END
    ELSE
    BEGIN
        INSERT INTO
            #server_info
        (
            info_type,
            value
        )
        VALUES
            (N'Memory', N'Information unavailable (requires VIEW SERVER STATE permission)');
    END;

    DECLARE
        @can_read_trace bit = 0,
        @trace_has_dbcc_database bit = 0,
        @trace_was_read bit = 0,
        @trace_event_count bigint,
        @trace_oldest_event datetime,
        @trace_reach_minutes bigint,
        @trace_reach_text nvarchar(30),
        /* Goes into the names of the autogrow rows */
        @trace_window_text nvarchar(30) = N'up to 7 days';

    /* Check for important events in default trace */
    IF  @azure_sql_db = 0
    BEGIN
        /*
        Ask for the permission first. A failed read of sys.traces is caught
        below, but it dooms a transaction that the caller has open.

        Before SQL Server 2022 the trace records master as the database of
        every DBCC command. Managed Instance reports major version 12, but
        runs a current engine.
        */
        SELECT
            @can_read_trace =
                ISNULL(HAS_PERMS_BY_NAME(NULL, NULL, N'ALTER TRACE'), 0),
            @trace_has_dbcc_database =
                CASE
                    WHEN @product_version_major >= 16
                    OR   @azure_managed_instance = 1
                    THEN 1
                    ELSE 0
                END;

        /* Get default trace path */
        IF @can_read_trace = 1
        BEGIN TRY
            SELECT
                @trace_path =
                    REVERSE
                    (
                        SUBSTRING
                        (
                            REVERSE(t.path),
                            CHARINDEX
                            (
                                /* A Linux path starts with a slash, and has no backslash */
                                CASE
                                    WHEN LEFT(t.path, 1) = N'/'
                                    THEN N'/'
                                    ELSE NCHAR(92)
                                END,
                                REVERSE(t.path)
                            ),
                            260
                        )
                    ) + N'log.trc'
            FROM sys.traces AS t
            WHERE t.is_default = 1;
        END TRY
        BEGIN CATCH
            SELECT
                @trace_path = NULL,
                @can_read_trace = 0;
        END CATCH;

        IF @can_read_trace = 0
        BEGIN
            INSERT
                #results
            (
                check_id,
                priority,
                category,
                finding,
                database_name,
                object_name,
                details,
                url
            )
            VALUES
            (
                5000,
                50,
                N'Default Trace Permissions',
                N'Inadequate permissions',
                N'N/A',
                N'System Trace',
                N'Access to sys.traces is only available to accounts with elevated privileges, or when explicitly granted',
                N'GRANT ALTER TRACE TO ' +
                QUOTENAME(SUSER_NAME()) +
                N';'
            );
        END;

        IF @trace_path IS NOT NULL
        BEGIN
            /* Insert common event classes we're interested in */
            INSERT INTO
                #event_class_map
            (
                event_class,
                event_name,
                category_name
            )
            VALUES
                (92,  N'Data File Auto Grow',   N'Database'),
                (93,  N'Log File Auto Grow',    N'Database'),
                (94,  N'Data File Auto Shrink', N'Database'),
                (95,  N'Log File Auto Shrink',  N'Database'),
                (116, N'DBCC Event',            N'Database'),
                (137, N'Server Memory Change',  N'Server');

            /*
            Get relevant events from the default trace. The guard covers a
            missing or unreadable trace file. On failure, leave #trace_events
            empty - the trace-based checks below then simply find nothing - and
            record one informational note, rather than letting the error abort
            the whole procedure before it returns any findings.
            */
            /*
            On Linux, the read can fail for some seconds with error 568 (unexpected
            end of trace file), while SQL Server writes to that file. Try again.
            */
            DECLARE
                @trace_attempt integer = 0;

            WHILE @trace_attempt < 6
            BEGIN
                SET @trace_attempt += 1;

                BEGIN TRY
                    INSERT INTO
                        #trace_events
                    (
                        event_time,
                        event_class,
                        event_subclass,
                        database_name,
                        database_id,
                        file_name,
                        object_name,
                        object_type,
                        duration_ms,
                        severity,
                        success,
                        error,
                        text_data,
                        file_growth,
                        is_auto,
                        spid
                    )
                    SELECT
                        event_time = t.StartTime,
                        event_class = t.EventClass,
                        event_subclass = t.EventSubClass,
                        /*
                        The name that the trace row carries comes first: the id may
                        belong to another database now. The last fallbacks keep this
                        from being NULL, because database_name in #results is NOT
                        NULL, and Msg 515 would end the run.
                        */
                        database_name =
                            COALESCE
                            (
                                t.DatabaseName,
                                DB_NAME(t.DatabaseID),
                                N'database_id ' + CONVERT(nvarchar(11), t.DatabaseID),
                                N'N/A'
                            ),
                        database_id = t.DatabaseID,
                        file_name = t.FileName,
                        object_name = t.ObjectName,
                        object_type = t.ObjectType,
                        duration_ms = t.Duration / 1000, /* Duration is in microseconds, convert to ms */
                        severity = t.Severity,
                        success = t.Success,
                        error = t.Error,
                        text_data = t.TextData,
                        file_growth = t.IntegerData, /* Size of growth in Data/Log Auto Grow event */
                        is_auto = t.IsSystem,
                        spid = t.SPID
                    FROM sys.fn_trace_gettable(@trace_path, DEFAULT) AS t
                    WHERE
                    (
                        /* Auto-grow and auto-shrink events */
                        t.EventClass IN (92, 93, 94, 95)
                        /*
                        DBCC Events. The CASE keeps the LIKEs away from the text of
                        the other events, which can be hundreds of thousands.
                        */
                        OR
                            CASE
                                WHEN t.EventClass <> 116
                                THEN 0
                                WHEN t.TextData COLLATE Latin1_General_CI_AS LIKE N'%FREEPROCCACHE%'
                                OR   t.TextData COLLATE Latin1_General_CI_AS LIKE N'%FREESYSTEMCACHE%'
                                OR   t.TextData COLLATE Latin1_General_CI_AS LIKE N'%DROPCLEANBUFFERS%'
                                OR   t.TextData COLLATE Latin1_General_CI_AS LIKE N'%SHRINKDATABASE%'
                                OR   t.TextData COLLATE Latin1_General_CI_AS LIKE N'%SHRINKFILE%'
                                OR   t.TextData COLLATE Latin1_General_CI_AS LIKE N'%WRITEPAGE%'
                                THEN 1
                                ELSE 0
                            END = 1
                        /* Server memory change events */
                        OR t.EventClass = 137
                        /* Deadlock events - typically not in default trace but including for completeness */
                        OR t.EventClass = 148
                    )
                    /* Look back at the past 7 days of events at most */
                    AND t.StartTime > DATEADD(DAY, -7, SYSDATETIME())
                    AND
                    (
                        @filter_database_id IS NULL
                        /* An id can be reused, so the recorded name has to match too */
                        OR
                        (
                              t.DatabaseID = @filter_database_id
                          AND ISNULL(t.DatabaseName, @database_name) = @database_name
                        )
                        /* The database of a DBCC command is not known, so keep them all */
                        OR
                        (
                              t.EventClass = 116
                          AND @trace_has_dbcc_database = 0
                        )
                    );

                    SET @trace_was_read = 1;

                    BREAK;
                END TRY
                BEGIN CATCH
                    IF  ERROR_NUMBER() = 568
                    AND XACT_STATE() <> -1
                    AND @trace_attempt < 6
                    BEGIN
                        WAITFOR DELAY '00:00:01.500';
                        CONTINUE;
                    END;

                    INSERT INTO
                        #results
                    (
                        check_id,
                        priority,
                        category,
                        finding,
                        details,
                        url
                    )
                    VALUES
                    (
                        5004,
                        50, /* Informational: skipped check, not a problem */
                        N'Default Trace',
                        N'Default Trace Not Readable',
                        N'The default trace is registered but could not be read (' +
                        ERROR_MESSAGE() +
                        N'). Its auto-grow, auto-shrink, and DBCC findings are ' +
                        N'unavailable.' +
                        CASE
                            WHEN ERROR_NUMBER() = 568
                            THEN N' SQL Server was writing to the file. Run this again to get them.'
                            ELSE N''
                        END,
                        N'https://erikdarling.com/sp_perfcheck/'
                    );

                    BREAK;
                END CATCH;
            END;

            /*
            How far back the trace goes, from events of every class. The files
            are read oldest first, so the oldest event is among the first ones,
            and TOP stops the read there. The very first event can be some
            milliseconds younger than the ones after it.
            This comes after the read above: if a file is removed in between,
            the reach is too short, never too long.
            */
            IF @trace_was_read = 1
            BEGIN
                BEGIN TRY
                    SELECT
                        @trace_event_count = COUNT_BIG(*),
                        @trace_oldest_event = MIN(oldest.StartTime)
                    FROM
                    (
                        SELECT TOP (1000)
                            t.StartTime
                        FROM sys.fn_trace_gettable(@trace_path, DEFAULT) AS t
                        WHERE t.StartTime IS NOT NULL
                    ) AS oldest;
                END TRY
                BEGIN CATCH
                    SELECT
                        @trace_event_count = NULL,
                        @trace_oldest_event = NULL;
                END CATCH;

                SET @trace_reach_minutes =
                        DATEDIFF(MINUTE, @trace_oldest_event, SYSDATETIME());

                /* Rounded down, so that it does not claim more than there is */
                SET @trace_reach_text =
                        CASE
                            WHEN @trace_reach_minutes < 1
                            THEN N'less than 1 minute'
                            WHEN @trace_reach_minutes < 120
                            THEN CONVERT(nvarchar(20), @trace_reach_minutes) + N' minutes'
                            WHEN @trace_reach_minutes <= 2880
                            THEN CONVERT(nvarchar(20), CONVERT(decimal(18, 1), ROUND(@trace_reach_minutes / 60.0, 1, 1))) + N' hours'
                            WHEN @trace_reach_minutes > 2880
                            THEN CONVERT(nvarchar(20), CONVERT(decimal(18, 1), ROUND(@trace_reach_minutes / 1440.0, 1, 1))) + N' days'
                            ELSE NULL
                        END;

                SET @trace_window_text =
                        CASE
                            WHEN @trace_reach_minutes >= 10080
                            THEN N'7 days'
                            ELSE ISNULL(@trace_reach_text, @trace_window_text)
                        END;

                INSERT INTO
                    #server_info
                (
                    info_type,
                    value
                )
                VALUES
                (
                    N'Default Trace Covers',
                    CASE
                        WHEN @trace_event_count = 0
                        THEN N'Nothing (the trace has no events)'
                        WHEN @trace_reach_text IS NULL
                        THEN N'Unknown (the oldest event could not be read)'
                        WHEN @trace_reach_minutes < 1
                        THEN N'Less than 1 minute'
                        ELSE N'Last ' + @trace_reach_text
                    END
                );
            END;

            /* Update event names from map */
            UPDATE
                te
            SET
                te.event_name = m.event_name,
                te.category_name = m.category_name
            FROM #trace_events AS te
            JOIN #event_class_map AS m
              ON te.event_class = m.event_class;

            /* Check for slow autogrow events */
            INSERT INTO
                #results
            (
                check_id,
                priority,
                category,
                finding,
                database_name,
                object_name,
                details,
                url
            )
            SELECT TOP (10)
                check_id = 5001,
                priority =
                    CASE
                        WHEN te.event_class = 93
                        THEN 30 /* Medium: log file autogrow (zeroing required) */
                        ELSE 40 /* Low: data file autogrow */
                    END,
                category = N'Database File Configuration',
                finding =
                    CASE
                        WHEN te.event_class = 92
                        THEN N'Slow Data File Auto Grow'
                        WHEN te.event_class = 93
                        THEN N'Slow Log File Auto Grow'
                        ELSE N'Slow File Auto Grow'
                    END,
                database_name = te.database_name,
                object_name = ISNULL(te.file_name, N'N/A'),
                details =
                    N'Auto grow operation took ' +
                    CONVERT(nvarchar(20), te.duration_ms) +
                    N' ms (' +
                    CONVERT(nvarchar(20), te.duration_ms / 1000.0) +
                    N' seconds) on ' +
                    CONVERT(nvarchar(30), te.event_time, 120) +
                    N'. ' +
                    N'Growth amount: ' +
                    CONVERT(nvarchar(20), CONVERT(decimal(18,2), te.file_growth * 8.0 / 1024.0)) +
                    N' MB. ',
                url = N'https://erikdarling.com/sp_perfcheck/#AutoGrowth'
            FROM #trace_events AS te
            WHERE te.event_class IN (92, 93) /* Auto-grow events */
            AND   te.duration_ms > @slow_autogrow_ms
            ORDER BY
                te.duration_ms DESC;

            /* Check for auto-shrink events */
            INSERT INTO
                #results
            (
                check_id,
                priority,
                category,
                finding,
                database_name,
                object_name,
                details,
                url
            )
            SELECT TOP (10)
                check_id = 5002,
                priority = 40, /* Low: harmful config executing */
                category = N'Database File Configuration',
                finding =
                    CASE
                        WHEN te.event_class = 94
                        THEN N'Data File Auto Shrink'
                        WHEN te.event_class = 95
                        THEN N'Log File Auto Shrink'
                        ELSE N'File Auto Shrink'
                    END,
                database_name = te.database_name,
                object_name = ISNULL(te.file_name, N'N/A'),
                details =
                    N'Auto shrink operation occurred on ' +
                    CONVERT(nvarchar(30), te.event_time, 120) +
                    N'. ' +
                    N'Auto-shrink is generally not recommended as it can lead to file fragmentation and ' +
                    N'repeated grow/shrink cycles. Consider disabling auto-shrink on this database.',
                url = N'https://erikdarling.com/sp_perfcheck/#AutoShrink'
            FROM #trace_events AS te
            WHERE te.event_class IN (94, 95) /* Auto-shrink events */
            ORDER BY
                te.event_time DESC;

            /* Check for potentially problematic DBCC commands - group by command type */
            INSERT INTO
                #results
            (
                check_id,
                priority,
                category,
                finding,
                database_name,
                details,
                url
            )
            SELECT TOP (10)
                5003,
                priority =
                    CASE
                        WHEN dbcc_cmd.dbcc_pattern = N'DBCC FREEPROCCACHE (plan handle)'
                        THEN 50 /* Informational: evicts one plan, not the cache */
                        WHEN dbcc_cmd.dbcc_pattern LIKE N'%FREEPROCCACHE%'
                        OR   dbcc_cmd.dbcc_pattern LIKE N'%FREESYSTEMCACHE%'
                        OR   dbcc_cmd.dbcc_pattern LIKE N'%DROPCLEANBUFFERS%'
                        OR   dbcc_cmd.dbcc_pattern LIKE N'%WRITEPAGE%'
                        THEN 30 /* Medium: destructive DBCC commands */
                        ELSE 50 /* Informational: other DBCC commands */
                    END,
                N'System Management',
                N'Potentially Disruptive DBCC Commands',
                /* Name a database only when every command of the row ran in it */
                CASE
                    WHEN @trace_has_dbcc_database = 1
                    AND  COUNT_BIG(DISTINCT te.database_name) = 1
                    THEN MAX(te.database_name)
                    ELSE N'N/A'
                END,
                N'Found ' +
                CONVERT(nvarchar(20), COUNT_BIG(*)) +
                N' instances of "' +
                dbcc_cmd.dbcc_pattern +
                N'"' +
                CASE
                    WHEN @trace_has_dbcc_database = 1
                    AND  COUNT_BIG(DISTINCT te.database_name) > 1
                    THEN N' in ' +
                         CONVERT(nvarchar(20), COUNT_BIG(DISTINCT te.database_name)) +
                         N' databases'
                    ELSE N''
                END +
                N' between ' +
                CONVERT(nvarchar(30), MIN(te.event_time), 120) +
                N' and ' +
                CONVERT(nvarchar(30), MAX(te.event_time), 120) +
                N'. ' +
                CASE
                    WHEN @trace_has_dbcc_database = 0
                    THEN N'This version of SQL Server does not record the database they ran in. '
                    ELSE N''
                END +
                N'These commands can impact server performance or database integrity. ' +
                N'Review why these commands are being executed, especially if on a production system.',
                N'https://erikdarling.com/sp_perfcheck/#DisruptiveDBCC'
            FROM #trace_events AS te
            CROSS APPLY
            (
                SELECT dbcc_pattern =
                    CASE
                        /*
                        A plan_handle or sql_handle argument (or a variable,
                        which in practice holds one) evicts a single plan.
                        A quoted argument names a resource pool and flushes
                        that pool's whole cache, so it stays with the rest.
                        */
                        WHEN te.text_data COLLATE Latin1_General_CI_AS LIKE N'%FREEPROCCACHE%(%0x%'
                        OR   te.text_data COLLATE Latin1_General_CI_AS LIKE N'%FREEPROCCACHE%(%@%'
                        THEN N'DBCC FREEPROCCACHE (plan handle)'
                        WHEN te.text_data COLLATE Latin1_General_CI_AS LIKE N'%FREEPROCCACHE%' THEN N'DBCC FREEPROCCACHE'
                        WHEN te.text_data COLLATE Latin1_General_CI_AS LIKE N'%FREESYSTEMCACHE%' THEN N'DBCC FREESYSTEMCACHE'
                        WHEN te.text_data COLLATE Latin1_General_CI_AS LIKE N'%DROPCLEANBUFFERS%' THEN N'DBCC DROPCLEANBUFFERS'
                        WHEN te.text_data COLLATE Latin1_General_CI_AS LIKE N'%SHRINKDATABASE%' THEN N'DBCC SHRINKDATABASE'
                        WHEN te.text_data COLLATE Latin1_General_CI_AS LIKE N'%SHRINKFILE%' THEN N'DBCC SHRINKFILE'
                        WHEN te.text_data COLLATE Latin1_General_CI_AS LIKE N'%WRITEPAGE%' THEN N'DBCC WRITEPAGE'
                        ELSE LEFT(te.text_data, 40) /* Take first 40 chars for other commands just in case*/
                    END
            ) AS dbcc_cmd
            WHERE te.event_class = 116 /* DBCC events */
            AND   te.text_data IS NOT NULL
            GROUP BY
                dbcc_cmd.dbcc_pattern
            ORDER BY
                COUNT_BIG(*) DESC;

            /* Get summary of SLOW autogrow events for server_info */
            /* Data file autogrows */
            INSERT INTO
                #server_info
            (
                info_type,
                value
            )
            SELECT
                info_type = N'Slow Data File Autogrows (' + @trace_window_text + N')',
                value =
                    CONVERT
                    (
                        nvarchar(50),
                        COUNT_BIG(*)
                    ) +
                    N' events (avg ' +
                    CONVERT
                    (
                        nvarchar(20),
                        AVG(te.duration_ms) / 1000.0
                    ) +
                    N' sec)'
            FROM #trace_events AS te
            WHERE te.event_class = 92 /* Data file auto-grow */
            AND   te.duration_ms > @slow_autogrow_ms /* Only slow auto-grows */
            HAVING
                COUNT_BIG(*) > 0;

            /* Log file autogrows */
            INSERT INTO
                #server_info
            (
                info_type,
                value
            )
            SELECT
                info_type = N'Slow Log File Autogrows (' + @trace_window_text + N')',
                value =
                    CONVERT
                    (
                        nvarchar(50),
                        COUNT_BIG(*)
                    ) +
                    N' events (avg ' +
                    CONVERT
                    (
                        nvarchar(20),
                        AVG(te.duration_ms) / 1000.0
                    ) +
                    N' sec)'
            FROM #trace_events AS te
            WHERE te.event_class = 93 /* Log file auto-grow */
            AND   te.duration_ms > @slow_autogrow_ms /* Only slow auto-grows */
            HAVING
                COUNT_BIG(*) > 0;
        END;
        /*
        The default trace is off: sys.traces has no default row, so there is
        no path to read. Say so, rather than letting the trace-based checks
        go missing without a word. The permissions case above already wrote
        a 5000 row, so it is left alone here.
        */
        ELSE IF NOT EXISTS
        (
            SELECT
                1/0
            FROM #results AS r
            WHERE r.check_id = 5000
        )
        BEGIN
            INSERT INTO
                #results
            (
                check_id,
                priority,
                category,
                finding,
                details,
                url
            )
            VALUES
            (
                5004,
                50, /* Informational: skipped check, not a problem */
                N'Default Trace',
                N'Default Trace Disabled',
                N'The default trace is disabled on this server, so the auto-grow, ' +
                N'auto-shrink, and DBCC findings (5001 through 5003) were not checked. ' +
                N'Enable it with sp_configure ''default trace enabled'', 1 to include them.',
                N'https://erikdarling.com/sp_perfcheck/'
            );
        END;
    END;

    /* Check for significant wait stats */
    DECLARE
        @tick_uptime_ms bigint,
        @wait_collection_ms bigint,
        @wait_base_ms bigint,
        @wait_base_text nvarchar(60) = N'server uptime',
        @waits_cleared bit = 0,
        @waits_cleared_minutes decimal(38, 1);

    IF @has_view_server_state = 1
    BEGIN
        /* Get uptime */
        SELECT
            @uptime_ms =
                CASE
                    WHEN DATEDIFF(DAY, osi.sqlserver_start_time, SYSDATETIME()) >= 24
                    THEN DATEDIFF(SECOND, osi.sqlserver_start_time, SYSDATETIME()) * 1000.
                    ELSE DATEDIFF(MILLISECOND, osi.sqlserver_start_time, SYSDATETIME())
                END
        FROM sys.dm_os_sys_info AS osi;

        SET @wait_base_ms = @uptime_ms;

        /*
        Uptime from the tick counter, which clock changes do not move
        */
        SELECT
            @tick_uptime_ms =
                osi.ms_ticks - osi.sqlserver_start_time_ms_ticks
        FROM sys.dm_os_sys_info AS osi;

        /*
        Each of these waits belongs to one background thread that is nearly
        always waiting, so its total is a lower limit of how long the wait
        statistics have been collected. Two of them must agree, because one
        alone may be a thread that does not run all the time here.
        */
        SELECT
            @wait_collection_ms =
                CASE
                    WHEN SUM
                         (
                             CASE
                                 WHEN bgw.wait_time_ms >= bgw.longest_ms * 0.9
                                 THEN 1
                                 ELSE 0
                             END
                         ) >= 2
                    THEN MAX(bgw.longest_ms)
                    ELSE NULL
                END
        FROM
        (
            SELECT
                obw.wait_time_ms,
                longest_ms = MAX(obw.wait_time_ms) OVER ()
            FROM sys.dm_os_wait_stats AS obw
            WHERE obw.wait_type IN
                  (
                      N'DIRTY_PAGE_POLL',
                      N'HADR_FILESTREAM_IOMGR_IOCOMPLETION',
                      N'REQUEST_FOR_DEADLOCK_SEARCH',
                      N'SQLTRACE_INCREMENTAL_FLUSH_SLEEP',
                      N'XE_TIMER_EVENT'
                  )
        ) AS bgw;

        /*
        Cleared wait statistics cover less time than the server has been up.
        The 5 minute gap keeps a slow startup from looking like a clear.
        */
        IF  @azure_sql_db = 0
        AND @wait_collection_ms > 0
        AND @wait_collection_ms < @uptime_ms * 0.9
        AND @wait_collection_ms < @tick_uptime_ms * 0.9
        AND @uptime_ms - @wait_collection_ms >= 300000
        AND @tick_uptime_ms - @wait_collection_ms >= 300000
        BEGIN
            SELECT
                @waits_cleared = 1,
                @wait_base_ms =
                    /* Percentages of a few seconds mean nothing */
                    CASE
                        WHEN @wait_collection_ms < 60000
                        THEN 60000
                        ELSE @wait_collection_ms
                    END,
                @wait_base_text = N'the time since the wait statistics were cleared',
                @waits_cleared_minutes = @wait_collection_ms / 60000.0;

            INSERT INTO
                #server_info
            (
                info_type,
                value
            )
            VALUES
            (
                N'Wait Statistics Cleared',
                CASE
                    WHEN @waits_cleared_minutes < 1
                    THEN N'Less than 1 minute'
                    WHEN @waits_cleared_minutes >= 2880
                    THEN N'About ' + CONVERT(nvarchar(20), CONVERT(decimal(18, 1), @waits_cleared_minutes / 1440.0)) + N' days'
                    WHEN @waits_cleared_minutes >= 120
                    THEN N'About ' + CONVERT(nvarchar(20), CONVERT(decimal(18, 1), @waits_cleared_minutes / 60.0)) + N' hours'
                    ELSE N'About ' + CONVERT(nvarchar(20), @waits_cleared_minutes) + N' minutes'
                END +
                N' ago (wait percentages use this time, not server uptime)'
            );
        END;

        /* Get total wait time */
        SELECT
            @total_waits =
                SUM
                (
                    CONVERT
                    (
                        bigint,
                        osw.wait_time_ms
                    )
                )
        FROM sys.dm_os_wait_stats AS osw
        WHERE NOT EXISTS
        (
            SELECT
                1/0
            FROM #benign_waits AS bw
            WHERE bw.wait_type = osw.wait_type
        );

        /* Insert important waits into the temp table */
        INSERT INTO
            #wait_stats
        (
            wait_type,
            description,
            wait_time_ms,
            waiting_tasks_count,
            signal_wait_time_ms,
            percentage,
            category
        )
        SELECT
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
                    THEN N'Page latch waits, in tempdb or a user database'
                    WHEN dows.wait_type = N'PAGELATCH_SH'
                    THEN N'Page latch waits, in tempdb or a user database'
                    WHEN dows.wait_type = N'PAGELATCH_UP'
                    THEN N'Page latch waits, in tempdb or a user database'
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
                    WHEN dows.wait_type = N'HTMEMO'
                    THEN N'Potential batch mode performance issues'
                    WHEN dows.wait_type = N'HTDELETE'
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
                    ELSE N'Other significant wait type'
                END,
            wait_time_ms = dows.wait_time_ms,
            waiting_tasks_count = dows.waiting_tasks_count,
            signal_wait_time_ms = dows.signal_wait_time_ms,
            percentage =
                CONVERT
                (
                    decimal(5,2),
                    dows.wait_time_ms * 100.0 / NULLIF(@total_waits, 0)
                ),
            category =
                CASE
                    WHEN dows.wait_type IN (N'PAGEIOLATCH_SH', N'PAGEIOLATCH_EX', N'IO_COMPLETION', N'IO_RETRY')
                    THEN N'I/O'
                    WHEN dows.wait_type IN (N'RESOURCE_SEMAPHORE', N'RESOURCE_SEMAPHORE_QUERY_COMPILE', N'CMEMTHREAD', N'SLEEP_BPOOL_STEAL')
                    THEN N'Memory'
                    WHEN dows.wait_type IN (N'CXPACKET', N'CXCONSUMER', N'CXSYNC_PORT', N'CXSYNC_CONSUMER')
                    THEN N'Parallelism'
                    WHEN dows.wait_type IN (N'SOS_SCHEDULER_YIELD', N'THREADPOOL', N'RESOURCE_GOVERNOR_IDLE')
                    THEN N'CPU'
                    WHEN dows.wait_type IN (N'PAGELATCH_EX', N'PAGELATCH_SH', N'PAGELATCH_UP')
                    THEN N'Page Latch Contention'
                    WHEN dows.wait_type LIKE N'LCK%'
                    THEN N'Locking'
                    WHEN dows.wait_type IN (N'WRITELOG', N'LOGBUFFER', N'LOG_RATE_GOVERNOR', N'POOL_LOG_RATE_GOVERNOR')
                    THEN N'Transaction Log'
                    WHEN dows.wait_type IN (N'SLEEP_TASK', N'BPSORT', N'PWAIT_QRY_BPMEMORY', N'HTREPARTITION', N'HTBUILD', N'HTMEMO', N'HTDELETE', N'HTREINIT')
                    THEN N'Query Execution'
                    WHEN dows.wait_type = N'ASYNC_NETWORK_IO'
                    THEN N'Network'
                    WHEN dows.wait_type IN (N'HADR_SYNC_COMMIT', N'HADR_GROUP_COMMIT')
                    THEN N'Availability Groups'
                    WHEN dows.wait_type IN (N'IO_QUEUE_LIMIT', N'RESMGR_THROTTLED')
                    THEN N'Azure SQL Throttling'
                    WHEN dows.wait_type = N'BTREE_INSERT_FLOW_CONTROL'
                    THEN N'Index Management'
                    WHEN dows.wait_type = N'WAIT_ON_SYNC_STATISTICS_REFRESH'
                    THEN N'Statistics'
                    ELSE N'Other'
                END
        FROM sys.dm_os_wait_stats AS dows
        WHERE
        /* Only include specific wait types identified as important */
        (
               dows.wait_type = N'PAGEIOLATCH_SH'
            OR dows.wait_type = N'PAGEIOLATCH_EX'
            OR dows.wait_type = N'RESOURCE_SEMAPHORE'
            OR dows.wait_type = N'RESOURCE_SEMAPHORE_QUERY_COMPILE'
            OR dows.wait_type = N'CXPACKET'
            OR dows.wait_type = N'CXCONSUMER'
            OR dows.wait_type = N'CXSYNC_PORT'
            OR dows.wait_type = N'CXSYNC_CONSUMER'
            OR dows.wait_type = N'SOS_SCHEDULER_YIELD'
            OR dows.wait_type = N'THREADPOOL'
            OR dows.wait_type = N'RESOURCE_GOVERNOR_IDLE'
            OR dows.wait_type = N'CMEMTHREAD'
            OR dows.wait_type = N'PAGELATCH_EX'
            OR dows.wait_type = N'PAGELATCH_SH'
            OR dows.wait_type = N'PAGELATCH_UP'
            OR dows.wait_type LIKE N'LCK%'
            OR dows.wait_type = N'WRITELOG'
            OR dows.wait_type = N'LOGBUFFER'
            OR dows.wait_type = N'LOG_RATE_GOVERNOR'
            OR dows.wait_type = N'POOL_LOG_RATE_GOVERNOR'
            OR dows.wait_type = N'SLEEP_TASK'
            OR dows.wait_type = N'BPSORT'
            OR dows.wait_type = N'EXECSYNC'
            OR dows.wait_type = N'IO_COMPLETION'
            OR dows.wait_type = N'ASYNC_NETWORK_IO'
            OR dows.wait_type = N'SLEEP_BPOOL_STEAL'
            OR dows.wait_type = N'PWAIT_QRY_BPMEMORY'
            OR dows.wait_type = N'HTREPARTITION'
            OR dows.wait_type = N'HTBUILD'
            OR dows.wait_type = N'HTMEMO'
            OR dows.wait_type = N'HTDELETE'
            OR dows.wait_type = N'HTREINIT'
            OR dows.wait_type = N'BTREE_INSERT_FLOW_CONTROL'
            OR dows.wait_type = N'HADR_SYNC_COMMIT'
            OR dows.wait_type = N'HADR_GROUP_COMMIT'
            OR dows.wait_type = N'WAIT_ON_SYNC_STATISTICS_REFRESH'
            OR dows.wait_type = N'IO_QUEUE_LIMIT'
            OR dows.wait_type = N'IO_RETRY'
            OR dows.wait_type = N'RESMGR_THROTTLED'
        )
        /*
        Only include waits that are significant in terms of percentage of uptime
        (or of the time since the wait statistics were cleared),
        or average wait time (>1 second) backed by at least 60 seconds of total
        wait time. Without that floor, a handful of long waits (a few
        WAIT_AT_LOW_PRIORITY lock waits from an online index rebuild) is enough.
        An average of 250 ms also needs 1% of that time: on a server that has
        been up for months, 60 seconds of short blocking is noise. The query
        below keeps these for the resource categories only. Over 1 second there
        is a row without that 1%, but it is Low.
        */
        AND
        (
             (dows.wait_time_ms * 100.0 / NULLIF(@wait_base_ms, 0)) > @significant_wait_threshold_pct
          OR (
                  (dows.wait_time_ms * 1.0 / NULLIF(dows.waiting_tasks_count, 0)) > 1000.0 /* Average wait time > 1 second */
              AND dows.wait_time_ms >= 60000 /* ...and at least 60 seconds in total */
             )
          OR (
                  (dows.wait_time_ms * 1.0 / NULLIF(dows.waiting_tasks_count, 0)) >= 250.0
              AND dows.wait_time_ms >= 60000
              AND (dows.wait_time_ms * 100.0 / NULLIF(@wait_base_ms, 0)) >= 1.0
             )
        );

        /* The advice for THREADPOOL depends on MAXDOP */
        SELECT
            @max_dop =
                CONVERT(integer, c.value_in_use)
        FROM sys.configurations AS c
        WHERE c.name = N'max degree of parallelism';

        /* Calculate wait time as percentage of uptime */
        UPDATE
            #wait_stats
        SET
            #wait_stats.wait_time_percent_of_uptime =
                (wait_time_ms * 100.0 / NULLIF(@wait_base_ms, 0));

        /*
        Surface the significant waits as a health-check diagnosis rather than a
        flat list. Name each finding by what the wait means for the server
        (Storage / Lock / Memory / TempDB / CPU / Log / Parallelism ...), put the
        specific wait type and its plain-English meaning in object_name, and
        calibrate severity by category: resource-pressure waits (locking, memory,
        storage, page latch, log, CPU) earn High by dominating uptime OR by long
        average waits; parallelism is usually a cost threshold / MAXDOP symptom,
        so it takes a very high share just to reach Medium; everything else stays
        Low. SLEEP_TASK is collected for context but not surfaced as a finding.
        */
        INSERT INTO
            #results
        (
            check_id,
            priority,
            category,
            finding,
            object_name,
            details,
            url
        )
        SELECT TOP (10) /* the ten most significant waits */
            6001,
            priority =
                CASE
                    WHEN ws.category IN (N'Locking', N'Memory', N'I/O', N'Page Latch Contention', N'Transaction Log', N'CPU')
                    THEN
                        CASE
                            WHEN ws.wait_time_percent_of_uptime >= @wait_high_pct
                            OR   (ws.avg_wait_ms >= 1000.0 AND ws.wait_time_ms >= 60000 AND ws.wait_time_percent_of_uptime >= 1.0)
                            THEN 20 /* High: dominates uptime, or each wait is very long and the total is not trivial */
                            WHEN ws.wait_time_percent_of_uptime >= @wait_medium_pct
                            OR   (ws.avg_wait_ms >= 250.0 AND ws.wait_time_ms >= 60000 AND ws.wait_time_percent_of_uptime >= 1.0)
                            THEN 30 /* Medium */
                            ELSE 40 /* Low */
                        END
                    WHEN ws.category = N'Parallelism'
                    THEN
                        CASE
                            WHEN ws.wait_time_percent_of_uptime >= 100.0
                            THEN 30 /* Medium at most: usually a cost threshold / MAXDOP symptom */
                            ELSE 40 /* Low */
                        END
                    ELSE 40 /* Low: network, query execution, stats, AG, throttling, other */
                END,
            category = N'Wait Statistics',
            finding =
                CASE ws.category
                    WHEN N'I/O'                THEN N'Storage-Related Waits'
                    WHEN N'Memory'             THEN N'Memory-Related Waits'
                    WHEN N'Parallelism'        THEN N'Parallelism Waits'
                    WHEN N'CPU'                THEN N'CPU / Scheduling Waits'
                    WHEN N'Page Latch Contention'  THEN N'Page Latch Waits'
                    WHEN N'Locking'            THEN N'Lock / Blocking Waits'
                    WHEN N'Transaction Log'    THEN N'Transaction Log Waits'
                    WHEN N'Query Execution'    THEN N'Query Execution Waits'
                    WHEN N'Network'            THEN N'Network / Client Waits'
                    WHEN N'Availability Groups' THEN N'Availability Group Waits'
                    WHEN N'Azure SQL Throttling' THEN N'Azure SQL Throttling Waits'
                    WHEN N'Index Management'    THEN N'Index Maintenance Waits'
                    WHEN N'Statistics'         THEN N'Statistics Update Waits'
                    ELSE N'Other Significant Waits'
                END,
            object_name =
                ws.wait_type +
                N' (' +
                ws.description +
                N')',
            details =
                N'Wait type ' +
                ws.wait_type +
                N' accounts for ' +
                CONVERT(nvarchar(40), CONVERT(decimal(38, 2), ws.wait_time_percent_of_uptime)) +
                N'% of ' +
                @wait_base_text +
                N' (' +
                CONVERT(nvarchar(20), CONVERT(decimal(10, 2), ws.wait_time_hours)) +
                N' hours), averaging ' +
                CONVERT(nvarchar(40), CONVERT(decimal(38, 2), ws.avg_wait_ms)) +
                N' ms per wait. ' +
                CASE
                    WHEN ws.wait_type = N'RESOURCE_SEMAPHORE_QUERY_COMPILE'
                    THEN N'Queries are waiting for memory to compile, not to run: many large compiles happen at the same time. Look at plan reuse (parameterization, recompiles) and at very large queries.'
                    WHEN ws.wait_type = N'THREADPOOL'
                    THEN N'Worker threads ran out. Look for blocking chains and many sessions that run at the same time first; blocked sessions keep their worker threads.' +
                         CASE
                             WHEN @max_dop = 1
                             THEN N''
                             ELSE N' Then look at parallel queries, which use several worker threads each.'
                         END
                    WHEN ws.category = N'Locking'
                    THEN N'Time lost to blocking. Investigate long-running transactions and blocking chains; sp_PressureDetector shows live blockers.'
                    WHEN ws.category = N'Memory'
                    THEN N'Queries are waiting on memory. Review max server memory and query memory grants; oversized grants force RESOURCE_SEMAPHORE waits.'
                    WHEN ws.category = N'I/O'
                    THEN N'Reads are waiting on storage. Check the per-file latency findings and whether the working set fits in the buffer pool.'
                    WHEN ws.category = N'Page Latch Contention'
                    THEN N'Sessions are waiting on pages in memory. Server-wide wait stats do not say which database. Causes include allocation pages in tempdb and hot pages in a user database, such as inserts at the end of an index. The resource of a current wait shows which one: it starts with 2: for tempdb.'
                    WHEN ws.category = N'Transaction Log'
                    THEN N'Commits are waiting on the log. Check log storage latency, transaction sizes, and log backup frequency.'
                    WHEN ws.category = N'CPU'
                    THEN N'Scheduling pressure. Review parallelism settings and plan quality.'
                    WHEN ws.category = N'Parallelism'
                    THEN N'Usually a cost threshold for parallelism / MAXDOP tuning issue rather than a problem in itself.'
                    WHEN ws.category = N'Network'
                    THEN N'Usually client-side: the application consuming results slowly or a slow network, not the server.'
                    ELSE N'Description: ' + ws.description + N'.'
                END,
            url = N'https://erikdarling.com/sp_perfcheck/#WaitStats'
        FROM #wait_stats AS ws
        /*
        The ways into #wait_stats: a large share of uptime, or a long
        average wait (the priority CASE above rates those High for resource
        waits from 1% of uptime, and Low below that). Filtering on the share
        alone dropped the second.
        The long-average path needs at least 60 seconds of total wait time,
        so a few long waits do not qualify on their own.
        An average of 250 ms is a Medium row for resource waits, and only
        when it is also at least 1% of uptime.
        */
        WHERE
        (
             ws.wait_time_percent_of_uptime >= @significant_wait_threshold_pct
          OR (
                  (ws.wait_time_ms * 1.0 / NULLIF(ws.waiting_tasks_count, 0)) > 1000.0
              AND ws.wait_time_ms >= 60000
             )
          OR (
                  ws.category IN (N'Locking', N'Memory', N'I/O', N'Page Latch Contention', N'Transaction Log', N'CPU')
              AND ws.avg_wait_ms >= 250.0
              AND ws.wait_time_ms >= 60000
              AND ws.wait_time_percent_of_uptime >= 1.0
             )
        )
        AND   ws.wait_type <> N'SLEEP_TASK'
        /* Check 6102 reports this wait from 25% */
        AND   NOT
        (
              ws.wait_type = N'SOS_SCHEDULER_YIELD'
          AND ISNULL(ws.wait_time_percent_of_uptime, 0) >= 25.0
        )
        ORDER BY
            ws.wait_time_percent_of_uptime DESC;
    END;

    /* Calculate pagelatch wait time for the possible TempDB contention check */
    /* Check for CPU scheduling pressure (signal wait ratio) */
    /* Check for stolen memory from buffer pool */
    IF @has_view_server_state = 1
    BEGIN
        /* Calculate pagelatch wait time for TempDB contention check.
           It uses the same base time as the other wait checks. */
        SET @wait_base_hours = @wait_base_ms / 3600000.0;

        SELECT
            @pagelatch_wait_hours =
                SUM
                (
                    CASE
                        WHEN osw.wait_type IN (N'PAGELATCH_UP', N'PAGELATCH_SH', N'PAGELATCH_EX')
                        THEN osw.wait_time_ms / 1000.0 / 3600.0
                        ELSE 0
                    END
                )
        FROM sys.dm_os_wait_stats AS osw;

        SET @pagelatch_ratio_to_uptime =
            @pagelatch_wait_hours / NULLIF(@wait_base_hours, 0) * 100;

        /* Check for CPU scheduling pressure (signal wait ratio) */
        /* Get total and signal wait times */
        SELECT
            @signal_wait_time_ms =
                SUM(CONVERT(bigint, osw.signal_wait_time_ms)),
            @total_wait_time_ms =
                SUM(CONVERT(bigint, osw.wait_time_ms)),
            @sos_scheduler_yield_ms =
                SUM
                (
                    CASE
                        WHEN osw.wait_type = N'SOS_SCHEDULER_YIELD'
                        THEN CONVERT(bigint, osw.wait_time_ms)
                        ELSE CONVERT(bigint, 0)
                    END
                )
        FROM sys.dm_os_wait_stats AS osw
        WHERE NOT EXISTS
        (
            SELECT
                1/0
            FROM #benign_waits AS bw
            WHERE bw.wait_type = osw.wait_type
        )
        /*
        SLEEP_TASK is mostly idle background tasks, so it stays out of the
        ratio. It is not in #benign_waits because the wait stats check above
        collects it, and its share of a total that left it out can reach
        1,000% and overflow #wait_stats.percentage, a decimal(5, 2).
        */
        AND   osw.wait_type <> N'SLEEP_TASK';

        /* Calculate signal wait ratio (time spent waiting for CPU vs. total wait time) */
        IF @total_wait_time_ms > 0
        BEGIN
            SET @signal_wait_ratio =
                    (@signal_wait_time_ms * 100.0) / @total_wait_time_ms;

            /* Calculate SOS_SCHEDULER_YIELD percentage of uptime */
            IF  @wait_base_ms > 0
            AND @sos_scheduler_yield_ms > 0
            BEGIN
                SET @sos_scheduler_yield_pct_of_uptime =
                        (@sos_scheduler_yield_ms * 100.0) / @wait_base_ms;
            END;

            /* Add CPU scheduling info to server_info */
            INSERT INTO
                #server_info
             (
                 info_type,
                 value
             )
            VALUES
            (
                 N'Signal Wait Ratio',
                 CONVERT(nvarchar(10), CONVERT(decimal(10, 2), @signal_wait_ratio)) +
                 N'%' +
                 CASE
                     WHEN @signal_wait_time_ms < @wait_base_ms * 0.01
                     THEN N' (Very little time spent waiting for CPU)'
                     WHEN @signal_wait_ratio >= 50.0
                     THEN N' (High - CPU pressure detected)'
                     WHEN @signal_wait_ratio >= 25.0
                     THEN N' (Moderate - CPU pressure likely)'
                     ELSE N' (Normal)'
                 END
            );

            IF @sos_scheduler_yield_pct_of_uptime >= 10.0
            BEGIN
                INSERT INTO
                    #server_info
                (
                    info_type,
                    value
                )
                VALUES
                (
                    N'SOS_SCHEDULER_YIELD',
                    CONVERT
                    (
                        nvarchar(10),
                        CONVERT
                        (
                            decimal(10, 2),
                            @sos_scheduler_yield_pct_of_uptime
                        )
                    ) +
                    N'% of ' +
                    @wait_base_text
                );
            END;

            /*
            Add finding if signal wait ratio exceeds threshold. On an idle server
            the ratio can be high when almost nothing waited for CPU.
            */
            IF  @signal_wait_ratio >= 25.0
            AND @signal_wait_time_ms >= @wait_base_ms * 0.01
            BEGIN
                INSERT INTO
                    #results
                (
                    check_id,
                    priority,
                    category,
                    finding,
                    details,
                    url
                )
                VALUES
                (
                    6101,
                    CASE
                        WHEN @signal_wait_ratio >= 50.0
                        THEN 20 /* High: >=50% signal waits */
                        WHEN @signal_wait_ratio >= 30.0
                        THEN 30 /* Medium: >=30% signal waits */
                        ELSE 40 /* Low: notable signal waits */
                    END,
                    N'CPU Scheduling',
                    N'High Signal Wait Ratio',
                    N'Signal wait ratio is ' +
                    CONVERT(nvarchar(10), CONVERT(decimal(10, 2), @signal_wait_ratio)) +
                    N'%. This indicates significant CPU scheduling pressure. ' +
                    N'Processes are waiting to get scheduled on the CPU, which can impact query performance. ' +
                    N'Consider investigating high-CPU queries, reducing server load, or adding CPU resources.',
                    N'https://erikdarling.com/sp_perfcheck/#CPUPressure'
                );
            END;

            /* Add finding for significant SOS_SCHEDULER_YIELD waits */
            IF @sos_scheduler_yield_pct_of_uptime >= 25.0
            BEGIN
                INSERT INTO
                    #results
                (
                    check_id,
                    priority,
                    category,
                    finding,
                    details,
                    url
                )
                VALUES
                (
                    6102,
                    CASE
                        WHEN @sos_scheduler_yield_pct_of_uptime >= 50.0
                        OR   @sos_scheduler_yield_pct_of_uptime >= @wait_high_pct
                        THEN 20 /* High: >=50% of uptime in scheduler yields, or @wait_high_pct when that is lower */
                        /* Not Low: check 6001 rates 20 to 25% as Medium, and leaves the rest to this check */
                        ELSE 30 /* Medium: >=25% of uptime */
                    END,
                    N'CPU Scheduling',
                    N'High SOS_SCHEDULER_YIELD Waits',
                    N'SOS_SCHEDULER_YIELD waits account for ' +
                    CONVERT(nvarchar(10), CONVERT(decimal(10, 2), @sos_scheduler_yield_pct_of_uptime)) +
                    N'% of ' +
                    @wait_base_text +
                    N'. This indicates tasks frequently giving up their quantum of CPU time. ' +
                    N'This can be caused by CPU-intensive queries, causing threads to context switch frequently. ' +
                    N'Consider tuning queries with high CPU usage or adding CPU resources.',
                    N'https://erikdarling.com/sp_perfcheck/#CPUPressure'
                );
            END;
        END;

        /* Check for stolen memory from buffer pool */
        /* Get buffer pool size */
        SELECT
            @buffer_pool_size_gb =
                CONVERT
                (
                    decimal(38, 2),
                    SUM(domc.pages_kb) / 1024.0 / 1024.0
                )
        FROM sys.dm_os_memory_clerks AS domc
        WHERE domc.type = N'MEMORYCLERK_SQLBUFFERPOOL';

        /* Get stolen memory, and its share of the memory that SQL Server can use:
           the larger of the target and the total. The total can be above the
           target for a while after max server memory is lowered.
           object_name is matched with LIKE to cover default and named instances
           ("SQLServer:Memory Manager" and "MSSQL$INST:Memory Manager"). */
        SELECT
            @stolen_memory_gb =
                CONVERT
                (
                    decimal(38, 2),
                    mm.stolen_kb / 1024.0 / 1024.0
                ),
            @stolen_memory_pct =
                mm.stolen_kb * 100.0 /
                  NULLIF
                  (
                      CASE
                          WHEN mm.target_kb > mm.total_kb
                          THEN mm.target_kb
                          ELSE mm.total_kb
                      END,
                      0
                  )
        FROM
        (
            SELECT
                stolen_kb =
                    MAX(CASE WHEN RTRIM(dopc.counter_name) = N'Stolen Server Memory (KB)' THEN dopc.cntr_value ELSE 0 END),
                target_kb =
                    MAX(CASE WHEN RTRIM(dopc.counter_name) = N'Target Server Memory (KB)' THEN dopc.cntr_value ELSE 0 END),
                total_kb =
                    MAX(CASE WHEN RTRIM(dopc.counter_name) = N'Total Server Memory (KB)' THEN dopc.cntr_value ELSE 0 END)
            FROM sys.dm_os_performance_counters AS dopc
            WHERE RTRIM(dopc.object_name) LIKE N'%Memory Manager%'
            AND   RTRIM(dopc.counter_name) IN
                  (
                      N'Stolen Server Memory (KB)',
                      N'Target Server Memory (KB)',
                      N'Total Server Memory (KB)'
                  )
        ) AS mm;

        IF @buffer_pool_size_gb > 0
        BEGIN
            /* Query memory health history if available (SQL Server 2025+).
               OBJECT_ID existence-check only requires VIEW DEFINITION
               metadata access; reading the DMV itself requires
               VIEW SERVER STATE. Without gating on @has_view_server_state
               a non-sysadmin caller would hit an unhandled permission
               error from inside the sp_executesql. */
            IF @health_history_exists = CONVERT(bit, 'true')
            AND @has_view_server_state = 1
            BEGIN
                EXECUTE sys.sp_executesql
                    N'
                    SELECT
                        @health_history_count = COUNT_BIG(*)
                    FROM sys.dm_os_memory_health_history AS hh
                    WHERE hh.severity_level > 1;
                    ',
                    N'@health_history_count bigint OUTPUT',
                    @health_history_count OUTPUT;
            END;

            /* Add buffer pool info to server_info */
            INSERT INTO
                #server_info
            (
                info_type,
                value
            )
            VALUES
            (
                N'Buffer Pool Size',
                CONVERT
                (
                    nvarchar(20),
                    @buffer_pool_size_gb
                ) +
                N' GB'
            );

            INSERT INTO
                #server_info
            (
                info_type,
                value
            )
            VALUES
            (
                N'Stolen Memory',
                CONVERT
                (
                    nvarchar(20),
                    ISNULL(@stolen_memory_gb, 0)
                ) +
                N' GB (' +
                CONVERT
                (
                    nvarchar(10),
                    CONVERT
                    (
                        decimal(10, 1),
                        ISNULL(@stolen_memory_pct, 0)
                    )
                ) +
                N'% of the memory that SQL Server can use)'
            );

            /* Add memory health history count if available */
            IF @health_history_count > 0
            BEGIN
                INSERT INTO
                    #server_info
                (
                    info_type,
                    value
                )
                VALUES
                (
                    N'Memory Health History (Severity > 1)',
                    CONVERT
                    (
                        nvarchar(20),
                        @health_history_count
                    ) +
                    N' events'
                );
            END;

            /* Add finding if stolen memory exceeds threshold */
            IF @stolen_memory_pct > @stolen_memory_threshold_pct
            BEGIN
                INSERT INTO
                    #results
                (
                    check_id,
                    priority,
                    category,
                    finding,
                    details,
                    url
                )
                VALUES
                (
                    6002,
                    CASE
                        WHEN @stolen_memory_pct > 30
                        THEN 20 /* High: actively starving buffer pool */
                        WHEN @stolen_memory_pct > 15
                        THEN 30 /* Medium: significant stolen memory */
                        ELSE 40 /* Low: moderate stolen memory */
                    END,
                    N'Memory Usage',
                    N'High Stolen Memory Percentage',
                    N'Memory stolen from buffer pool: ' +
                    CONVERT(nvarchar(20), ISNULL(@stolen_memory_gb, 0)) +
                    N' GB (' +
                    CONVERT(nvarchar(10), CONVERT(decimal(10, 1), ISNULL(@stolen_memory_pct, 0))) +
                    N'% of the memory that SQL Server can use). This reduces memory available for data caching and can impact performance. ' +
                    N'Consider investigating memory usage by CLR, extended stored procedures, linked servers, or other memory clerks.',
                    N'https://erikdarling.com/sp_perfcheck/#StolenMemory'
                );

                /* Also add the top 5 non-buffer pool memory consumers for visibility */
                INSERT INTO
                    #results
                (
                    check_id,
                    priority,
                    category,
                    finding,
                    object_name,
                    details,
                    url
                )
                SELECT TOP (5)
                    check_id = 6003,
                    priority = 50, /* Informational: memory context */
                    category = N'Memory Usage',
                    finding = N'Top Memory Consumer',
                    object_name = domc.type,
                    details =
                        N'Memory clerk "' +
                        domc.type +
                        N'" is using ' +
                        CONVERT
                        (
                            nvarchar(20),
                            CONVERT
                            (
                                decimal(38, 2),
                                SUM(domc.pages_kb) / 1024.0 / 1024.0
                            )
                        ) +
                        N' GB of memory. This is one of the top consumers of memory outside the buffer pool.',
                    url = N'https://erikdarling.com/sp_perfcheck/#StolenMemory'
                FROM sys.dm_os_memory_clerks AS domc
                WHERE domc.type <> N'MEMORYCLERK_SQLBUFFERPOOL'
                GROUP BY
                    domc.type
                HAVING
                    SUM(domc.pages_kb) / 1024.0 / 1024.0 >= 1.0 /* Only show clerks using more than 1 GB */
                ORDER BY
                    SUM(domc.pages_kb) DESC;
            END;
        END;

        /* Check for I/O stalls per database */
        /* First clear any existing data */
        TRUNCATE TABLE
            #io_stalls_by_db;

        /* Get database-level I/O stall statistics */
        SET @io_sql = N'
        SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

        SELECT
            database_name = ISNULL(DB_NAME(fs.database_id), N''database id '' + CONVERT(nvarchar(10), fs.database_id)),
            database_id = fs.database_id,
            total_io_stall_ms = SUM(fs.io_stall),
            total_io_mb =
                CONVERT(decimal(18, 2), SUM(fs.num_of_bytes_read + fs.num_of_bytes_written) / 1024.0 / 1024.0),
            avg_io_stall_ms =
                CASE
                    WHEN SUM(fs.num_of_reads + fs.num_of_writes) = 0
                    THEN 0
                    ELSE CONVERT(decimal(18, 2), SUM(fs.io_stall) * 1.0 / SUM(fs.num_of_reads + fs.num_of_writes))
                END,
            read_io_stall_ms = SUM(fs.io_stall_read_ms),
            read_io_mb =
                CONVERT(decimal(18, 2), SUM(fs.num_of_bytes_read) / 1024.0 / 1024.0),
            avg_read_stall_ms =
                CASE
                    WHEN SUM(fs.num_of_reads) = 0
                    THEN 0
                    ELSE CONVERT(decimal(18, 2), SUM(fs.io_stall_read_ms) * 1.0 / SUM(fs.num_of_reads))
                END,
            write_io_stall_ms = SUM(fs.io_stall_write_ms),
            write_io_mb =
                CONVERT(decimal(18, 2), SUM(fs.num_of_bytes_written) / 1024.0 / 1024.0),
            avg_write_stall_ms =
                CASE
                    WHEN SUM(fs.num_of_writes) = 0
                    THEN 0
                    ELSE CONVERT(decimal(18, 2), SUM(fs.io_stall_write_ms) * 1.0 / SUM(fs.num_of_writes))
                END,
            total_size_mb = ISNULL(CONVERT(decimal(18, 2), SUM(CONVERT(bigint, mf.size)) * 8.0 / 1024.0), 0)
        FROM sys.dm_io_virtual_file_stats
        (' +
        CASE
            WHEN @filter_database_id IS NOT NULL
            THEN N'
            @filter_database_id'
            WHEN @azure_sql_db = 1
            THEN N'
            DB_ID()'
            ELSE N'
            NULL'
        END + N',
            NULL
        ) AS fs
        ' +
        CASE
            WHEN @azure_sql_db = 1
            THEN N'JOIN sys.database_files AS mf
          ON  fs.file_id = mf.file_id
          AND fs.database_id = DB_ID()'
            /* Without VIEW ANY DEFINITION, sys.master_files hides files */
            ELSE N'LEFT JOIN sys.master_files AS mf
          ON  fs.database_id = mf.database_id
          AND fs.file_id = mf.file_id'
        END + N'
        WHERE
        (
            ' +
        CASE
            WHEN @filter_database_id IS NOT NULL
            THEN N'1 = 1' /* Already narrowed by the database_id handed to the DMV above */
            WHEN @azure_sql_db = 1
            THEN N'1 = 1' /* Always true for Azure SQL DB since we only have the current database */
            ELSE N'fs.database_id > 4
          OR fs.database_id = 2'
        END +
        N'
        ) /* User databases or tempdb, unless @database_name narrowed it to one */
' +
        CASE
            WHEN @azure_sql_db = 1
            THEN N''
            /*
            Keep files that this login cannot see. A login that sees every file
            sees those of master too. Ids above 32000 are internal databases,
            which sys.master_files does not list for anybody.
            */
            ELSE N'
        AND
        (
             mf.file_id IS NOT NULL
          OR (
                  fs.database_id < 32000
              AND NOT EXISTS
                  (
                      SELECT
                          1/0
                      FROM sys.master_files AS m
                      WHERE m.database_id = 1
                  )
             )
        )'
        END + N'
        GROUP BY
            fs.database_id
        HAVING
            /* Slow, and over 1000 reads or writes on the slow side, as in checks 3001 and 3002 */
            (
                 SUM(fs.num_of_reads) > 1000
             AND SUM(fs.io_stall_read_ms) >= @slow_read_ms * SUM(fs.num_of_reads)
            )
         OR (
                 SUM(fs.num_of_writes) > 1000
             AND SUM(fs.io_stall_write_ms) >= @slow_write_ms * SUM(fs.num_of_writes)
            );';

        IF @debug = 1
        BEGIN
            PRINT @io_sql;
        END;

        BEGIN TRY
            INSERT INTO
                #io_stalls_by_db
            (
                database_name,
                database_id,
                total_io_stall_ms,
                total_io_mb,
                avg_io_stall_ms,
                read_io_stall_ms,
                read_io_mb,
                avg_read_stall_ms,
                write_io_stall_ms,
                write_io_mb,
                avg_write_stall_ms,
                total_size_mb
            )
            EXECUTE sys.sp_executesql
                @io_sql,
              N'@filter_database_id integer,
                @slow_read_ms decimal(10, 2),
                @slow_write_ms decimal(10, 2)',
                @filter_database_id,
                @slow_read_ms,
                @slow_write_ms;
        END TRY
        BEGIN CATCH
            IF @debug = 1
            BEGIN
                SET @error_message = N'Error collecting IO stall stats: ' + ERROR_MESSAGE();
                PRINT @error_message;
            END;

            /* Log error in results */
            INSERT INTO #results
            (
                check_id,
                priority,
                category,
                finding,
                details
            )
            VALUES
            (
                9997,
                50, /* Informational: collection error */
                N'Errors',
                N'Error Collecting IO Statistics',
                N'Unable to collect IO stall statistics: ' + ERROR_MESSAGE()
            );
        END CATCH;

        /* Add I/O stall summary to server_info - one line per database */
        INSERT INTO
            #server_info
        (
            info_type,
            value
        )
        SELECT TOP (5)
            info_type =
                N'Database I/O Stall: ' +
                i.database_name,
            value =
                N'Average latency: ' +
                CONVERT
                (
                    nvarchar(40),
                    CONVERT
                    (
                        decimal(38, 2),
                        i.avg_io_stall_ms
                    )
                ) +
                N' ms (Read: ' +
                CONVERT
                (
                    nvarchar(40),
                    CONVERT
                    (
                        decimal(38, 2),
                        i.avg_read_stall_ms
                    )
                ) +
                N' ms, Write: ' +
                CONVERT
                (
                    nvarchar(40),
                    CONVERT
                    (
                        decimal(38, 2),
                        i.avg_write_stall_ms
                    )
                ) +
                N' ms)'
        FROM #io_stalls_by_db AS i
        ORDER BY
            i.avg_io_stall_ms DESC;

        /* Check 6201 (High Database I/O Stalls) removed: duplicated by file-level checks 3001/3002/3003 */
    END;

    /*
    Storage Performance Checks - I/O Latency for database files
    */
    IF @debug = 1
    BEGIN
        RAISERROR('Checking storage performance', 0, 1) WITH NOWAIT;
    END;

    DECLARE
        @hidden_files bigint = 0,
        @mount_point_sql nvarchar(max) = N'';

    SET @file_io_sql = N'
    SELECT
        database_name = ISNULL(DB_NAME(fs.database_id), N''database id '' + CONVERT(nvarchar(10), fs.database_id)),
        fs.database_id,
        file_name = ISNULL(mf.name, N''file id '' + CONVERT(nvarchar(10), fs.file_id)),
        type_desc = ISNULL(mf.type_desc, N''''), /* Empty: a file this login cannot see */
        io_stall_read_ms = fs.io_stall_read_ms,
        num_of_reads = fs.num_of_reads,
        avg_read_latency_ms =
            CASE
                WHEN fs.num_of_reads = 0
                THEN 0
                ELSE fs.io_stall_read_ms * 1.0 / fs.num_of_reads
            END,
        io_stall_write_ms = fs.io_stall_write_ms,
        num_of_writes = fs.num_of_writes,
        avg_write_latency_ms =
            CASE
                WHEN fs.num_of_writes = 0
                THEN 0
                ELSE fs.io_stall_write_ms * 1.0 / fs.num_of_writes
            END,
        io_stall_ms = fs.io_stall,
        total_io = fs.num_of_reads + fs.num_of_writes,
        avg_io_latency_ms =
            CASE
                WHEN (fs.num_of_reads + fs.num_of_writes) = 0
                THEN 0
                ELSE fs.io_stall * 1.0 / (fs.num_of_reads + fs.num_of_writes)
            END,
        size_mb = ISNULL(mf.size * 8.0 / 1024, 0),
        drive_location =
            CASE
                WHEN mf.physical_name LIKE N''http%''
                THEN mf.physical_name
                WHEN mf.physical_name LIKE N''\\%''
                THEN N''UNC: '' +
                     SUBSTRING(mf.physical_name, 3, CHARINDEX(N''\'', mf.physical_name, 3) - 3)
                /* Linux: the directory of the file */
                WHEN mf.physical_name LIKE N''/%''
                THEN ISNULL(NULLIF(LEFT(mf.physical_name, LEN(mf.physical_name) - CHARINDEX(N''/'', REVERSE(mf.physical_name))), N''''), N''/'')
                ELSE UPPER(LEFT(mf.physical_name, 2))
            END,
        physical_name = ISNULL(mf.physical_name, N''file id '' + CONVERT(nvarchar(10), fs.file_id))
    FROM sys.dm_io_virtual_file_stats
    (' +
    CASE
        WHEN @filter_database_id IS NOT NULL
        THEN N'
        @filter_database_id'
        WHEN @azure_sql_db = 1
        THEN N'
        DB_ID()'
        ELSE N'
        NULL'
    END + N',
        NULL
    ) AS fs
    ' +
    CASE
        WHEN @azure_sql_db = 1
        THEN N'JOIN sys.database_files AS mf
      ON  fs.file_id = mf.file_id
      AND fs.database_id = DB_ID()'
        /* Without VIEW ANY DEFINITION, sys.master_files hides files */
        ELSE N'LEFT JOIN sys.master_files AS mf
      ON  fs.database_id = mf.database_id
      AND fs.file_id = mf.file_id'
    END + N'
    WHERE
    (
         fs.num_of_reads > 0
      OR fs.num_of_writes > 0
    ) /* Only include files with some activity */
' +
    CASE
        WHEN @azure_sql_db = 1
        THEN N''
        /*
        Keep files that this login cannot see. A login that sees every file
        sees those of master too. Ids above 32000 are internal databases,
        which sys.master_files does not list for anybody.
        */
        ELSE N'
    AND
    (
         mf.file_id IS NOT NULL
      OR (
              fs.database_id < 32000
          AND NOT EXISTS
              (
                  SELECT
                      1/0
                  FROM sys.master_files AS m
                  WHERE m.database_id = 1
              )
         )
    )'
    END + N';';

    IF @debug = 1
    BEGIN
        PRINT @file_io_sql;
    END;

    /*
    Gather IO Stats. Without the permission, skip the read: a failed read
    would end the transaction of a caller that has XACT_ABORT ON.
    */
    IF @can_read_file_io = 1
    BEGIN
        BEGIN TRY
            INSERT INTO
                #io_stats
            (
                database_name,
                database_id,
                file_name,
                type_desc,
                io_stall_read_ms,
                num_of_reads,
                avg_read_latency_ms,
                io_stall_write_ms,
                num_of_writes,
                avg_write_latency_ms,
                io_stall_ms,
                total_io,
                avg_io_latency_ms,
                size_mb,
                drive_location,
                physical_name
            )
            EXECUTE sys.sp_executesql
                @file_io_sql,
              N'@filter_database_id integer',
                @filter_database_id;
        END TRY
        BEGIN CATCH
            IF @debug = 1
            BEGIN
                SET @error_message = N'Error collecting file IO stats: ' + ERROR_MESSAGE();
                PRINT @error_message;
            END;

            /* Log error in results */
            INSERT INTO #results
            (
                check_id,
                priority,
                category,
                finding,
                details
            )
            VALUES
            (
                9996,
                50, /* Informational: collection error */
                N'Errors',
                N'Error Collecting File IO Statistics',
                N'Unable to collect file IO statistics: ' + ERROR_MESSAGE()
            );
        END CATCH;
    END;

    /* Say what is missing for the files this login cannot see */
    SELECT
        @hidden_files = COUNT_BIG(*)
    FROM #io_stats AS i
    WHERE i.type_desc = N'';

    IF @hidden_files > 0
    BEGIN
        INSERT INTO
            #results
        (
            check_id,
            priority,
            category,
            finding,
            details
        )
        VALUES
        (
            9996,
            50, /* Informational: missing permission */
            N'Errors',
            N'Error Collecting File IO Statistics',
            N'This login cannot see the names and locations of ' +
            CONVERT(nvarchar(20), @hidden_files) +
            N' database files. Slow files are listed by file id, check 3003 (Multiple Slow Files on Storage Location) leaves them out, ' +
            N'and the total database size is unknown. To see them, grant this login VIEW ANY DEFINITION.'
        );
    END;

    /*
    A volume can be mounted in a folder, so one drive letter can be several
    volumes. dm_os_volume_stats is called per file, so only look when a drive
    letter has more than one slow file.
    */
    IF  @azure_sql_db = 0
    AND @can_read_file_io = 1 /* sys.dm_os_volume_stats needs the same permission */
    BEGIN
        SET @mount_point_sql = N'
        UPDATE
            i
        SET
            i.drive_location =
                LEFT(v.volume_mount_point, LEN(v.volume_mount_point) - 1)
        FROM #io_stats AS i
        JOIN sys.master_files AS mf
          ON  mf.database_id = i.database_id
          AND mf.physical_name COLLATE DATABASE_DEFAULT = i.physical_name COLLATE DATABASE_DEFAULT
        CROSS APPLY sys.dm_os_volume_stats(mf.database_id, mf.file_id) AS v
        WHERE v.volume_mount_point LIKE N''_:\_%\''
        AND   i.drive_location IN
        (
            SELECT
                s.drive_location
            FROM #io_stats AS s
            WHERE s.drive_location LIKE N''[A-Z]:''
            AND
            (
                 (
                      s.avg_read_latency_ms > @slow_read_ms
                  AND s.num_of_reads > 1000
                 )
              OR (
                      s.avg_write_latency_ms > @slow_write_ms
                  AND s.num_of_writes > 1000
                 )
            )
            GROUP BY
                s.drive_location
            HAVING
                COUNT_BIG(*) > 1
        );';

        IF @debug = 1
        BEGIN
            PRINT @mount_point_sql;
        END;

        BEGIN TRY
            EXECUTE sys.sp_executesql
                @mount_point_sql,
              N'@slow_read_ms decimal(10, 2),
                @slow_write_ms decimal(10, 2)',
                @slow_read_ms,
                @slow_write_ms;
        END TRY
        BEGIN CATCH
            /* The drive letters stay */
            IF @debug = 1
            BEGIN
                SET @error_message = N'Error collecting volume mount points: ' + ERROR_MESSAGE();
                PRINT @error_message;
            END;
        END CATCH;
    END;

    /* Add results for slow reads */
    INSERT INTO
        #results
    (
        check_id,
        priority,
        category,
        finding,
        database_name,
        object_name,
        details,
        url
    )
    SELECT
        check_id = 3001,
        priority =
            CASE
                WHEN i.avg_read_latency_ms > @slow_read_ms * 5
                THEN 20 /* High: >100ms average reads (5x threshold) is bad storage */
                ELSE 30 /* Medium: over the 20ms threshold, worth investigating */
            END,
        category = N'Storage Performance',
        finding = N'Slow Read Latency',
        database_name = i.database_name,
        object_name =
            /*
            Drive/volume plus the physical file name on disk. This makes a file
            finding self-contained, tells apart every file (logical names repeat
            across databases and don't say where the file lives), and lines up
            with the drive-level rollup (check_id 3003), which shows the same
            drive. For blob storage drive_location already holds the whole URL, so
            use it as-is; otherwise take the last path segment after the final
            separator.
            */
            CASE
                WHEN i.drive_location = i.physical_name
                THEN i.physical_name
                ELSE
                    ISNULL(i.drive_location + N' ', N'') +
                    RIGHT
                    (
                        i.physical_name,
                        CHARINDEX
                        (
                            CASE WHEN i.physical_name LIKE N'/%' THEN N'/' ELSE N'\' END,
                            REVERSE(i.physical_name) + CASE WHEN i.physical_name LIKE N'/%' THEN N'/' ELSE N'\' END
                        ) - 1
                    )
            END +
            ISNULL(N' (' + NULLIF(i.type_desc, N'') + N')', N''),
        details =
            N'Average read latency of ' +
            CONVERT(nvarchar(20), CONVERT(decimal(10, 2), i.avg_read_latency_ms)) +
            N' ms for ' +
            CONVERT(nvarchar(20), i.num_of_reads) +
            N' reads. ' +
            N'This is above the ' +
            CONVERT(nvarchar(20), @slow_read_ms) +
            N' ms threshold and may indicate storage performance issues.',
        url = N'https://erikdarling.com/sp_perfcheck/#StoragePerformance'
    FROM #io_stats AS i
    WHERE i.avg_read_latency_ms > @slow_read_ms
    AND   i.num_of_reads > 1000; /* Only alert if there's been a significant number of reads */

    /* Add results for slow writes */
    INSERT INTO
        #results
    (
        check_id,
        priority,
        category,
        finding,
        database_name,
        object_name,
        details,
        url
    )
    SELECT
        check_id = 3002,
        priority =
            CASE
                WHEN i.avg_write_latency_ms > @slow_write_ms * 5
                THEN 20 /* High: >100ms average writes (5x threshold) is bad storage */
                ELSE 30 /* Medium: over the 20ms threshold, worth investigating */
            END,
        category = N'Storage Performance',
        finding = N'Slow Write Latency',
        database_name = i.database_name,
        object_name =
            /*
            Drive/volume plus the physical file name on disk. This makes a file
            finding self-contained, tells apart every file (logical names repeat
            across databases and don't say where the file lives), and lines up
            with the drive-level rollup (check_id 3003), which shows the same
            drive. For blob storage drive_location already holds the whole URL, so
            use it as-is; otherwise take the last path segment after the final
            separator.
            */
            CASE
                WHEN i.drive_location = i.physical_name
                THEN i.physical_name
                ELSE
                    ISNULL(i.drive_location + N' ', N'') +
                    RIGHT
                    (
                        i.physical_name,
                        CHARINDEX
                        (
                            CASE WHEN i.physical_name LIKE N'/%' THEN N'/' ELSE N'\' END,
                            REVERSE(i.physical_name) + CASE WHEN i.physical_name LIKE N'/%' THEN N'/' ELSE N'\' END
                        ) - 1
                    )
            END +
            ISNULL(N' (' + NULLIF(i.type_desc, N'') + N')', N''),
        details =
            N'Average write latency of ' +
            CONVERT(nvarchar(20), CONVERT(decimal(10, 2), i.avg_write_latency_ms)) +
            N' ms for ' +
            CONVERT(nvarchar(20), i.num_of_writes) +
            N' writes. ' +
            N'This is above the ' +
            CONVERT(nvarchar(20), @slow_write_ms) +
            N' ms threshold and may indicate storage performance issues.',
        url = N'https://erikdarling.com/sp_perfcheck/#StoragePerformance'
    FROM #io_stats AS i
    WHERE i.avg_write_latency_ms > @slow_write_ms
    AND   i.num_of_writes > 1000; /* Only alert if there's been a significant number of writes */

    /* Add drive level warnings if we have multiple slow files on same drive */
    INSERT INTO
        #results
    (
        check_id,
        priority,
        category,
        finding,
        object_name,
        details,
        url
    )
    SELECT
        check_id = 3003,
        priority =
            CASE
                WHEN SUM(i.io_stall_ms) * 1.0 / NULLIF(SUM(i.total_io), 0) >
                     CASE
                         WHEN @slow_read_ms < @slow_write_ms
                         THEN @slow_read_ms
                         ELSE @slow_write_ms
                     END
                THEN 20 /* High: the whole location is slow */
                ELSE 30 /* Medium: some files are slow, the location as a whole is not */
            END,
        category = N'Storage Performance',
        /*
        Stable label; the drive/volume that varies per row goes in object_name so
        this finding groups and the identity lives in a column, not the sentence.
        */
        finding = N'Multiple Slow Files on Storage Location',
        object_name = i.drive_location,
        details =
            CONVERT(nvarchar(10), SUM(s.is_slow)) +
            N' of ' +
            CONVERT(nvarchar(10), COUNT_BIG(*)) +
            N' database files have slow I/O. ' +
            N'Average latency of all ' +
            CONVERT(nvarchar(10), COUNT_BIG(*)) +
            N' files in this location, slow or not: ' +
            /* Total stall over total I/O for the location, not an average of per-file averages */
            CONVERT(nvarchar(40), CONVERT(decimal(38, 2), SUM(i.io_stall_ms) * 1.0 / NULLIF(SUM(i.total_io), 0))) +
            N' ms. ' +
            N'This may indicate an overloaded drive or underlying storage issue.',
        url = N'https://erikdarling.com/sp_perfcheck/#StoragePerformance'
    FROM #io_stats AS i
    CROSS APPLY
    (
        SELECT
            /* The same files 3001 and 3002 report: slow, and over 1000 reads or writes */
            is_slow =
                CASE
                    WHEN i.avg_read_latency_ms > @slow_read_ms
                    AND  i.num_of_reads > 1000
                    THEN 1
                    WHEN i.avg_write_latency_ms > @slow_write_ms
                    AND  i.num_of_writes > 1000
                    THEN 1
                    ELSE 0
                END
    ) AS s
    WHERE i.drive_location IS NOT NULL
    GROUP BY
        i.drive_location
    HAVING
        SUM(s.is_slow) > 1;

    /* Get database sizes - safely handles permissions */
    BEGIN TRY
        BEGIN
            SET @db_size_sql = N'
            SELECT
                N''Total Database Size'',
                CASE
                    WHEN @hidden_files > 0
                    OR   SUM(f.size * 8.0) IS NULL
                    THEN N''Unable to determine (permission error)''
                    ELSE
                        N''Allocated: '' +
                        CONVERT(nvarchar(20), CONVERT(decimal(10, 2), SUM(f.size * 8.0 / 1024.0 / 1024.0))) +
                        N'' GB''
                END
            FROM ' +
            CASE
                WHEN @azure_sql_db = 1
                THEN N'sys.database_files AS f
            WHERE f.type_desc = N''ROWS'''
                ELSE N'sys.master_files AS f
            WHERE f.type_desc = N''ROWS'''
            END +
            CASE
                WHEN @filter_database_id IS NOT NULL
                THEN N'
            AND f.database_id = @filter_database_id'
                WHEN @azure_sql_db = 1
                THEN N''
                /* A snapshot shows the full size of its source again */
                ELSE N'
            AND NOT EXISTS
            (
                SELECT
                    1/0
                FROM sys.databases AS d
                WHERE d.database_id = f.database_id
                AND   d.source_database_id IS NOT NULL
            )'
            END;

            IF @debug = 1
            BEGIN
                PRINT @db_size_sql;
            END;

            /* For non-Azure SQL DB, get size across all accessible databases */
            INSERT INTO
                #server_info
            (
                info_type,
                value
            )
            EXECUTE sys.sp_executesql
                @db_size_sql,
              N'@filter_database_id integer,
                @hidden_files bigint',
                @filter_database_id,
                @hidden_files;
        END;
    END TRY
    BEGIN CATCH
        /* If we can't access the files due to permissions */
        INSERT INTO
            #server_info
        (
            info_type,
            value
        )
        VALUES
            (N'Database Size', N'Unable to determine (permission error)');
    END CATCH;

    /*
    Collect Instance-level Configuration Settings - Platform aware
    */
    IF @azure_sql_db = 0 /* Skip some checks for Azure SQL DB */
    BEGIN
        /* Collect memory settings */
        SELECT
            @min_server_memory =
                CONVERT(bigint, c1.value_in_use),
            @max_server_memory =
                CONVERT(bigint, c2.value_in_use)
        FROM sys.configurations AS c1
        CROSS JOIN sys.configurations AS c2
        WHERE c1.name = N'min server memory (MB)'
        AND   c2.name = N'max server memory (MB)';

        /* Get physical memory for comparison; it stays NULL without permission */
        IF @has_view_server_state = 1
        BEGIN
            SELECT
                @physical_memory_gb =
                    CONVERT
                    (
                        decimal(10, 2),
                        osi.physical_memory_kb / 1024.0 / 1024.0
                    )
            FROM sys.dm_os_sys_info AS osi;
        END;

        /* Add min/max server memory info */
        INSERT INTO
            #server_info
        (
            info_type,
            value
        )
        VALUES
        (
            N'Min Server Memory',
            CONVERT(nvarchar(20), @min_server_memory) +
            N' MB'
        );

        INSERT INTO
            #server_info
        (
            info_type,
            value
        )
        VALUES
        (
            N'Max Server Memory',
            CONVERT(nvarchar(20), @max_server_memory) +
            N' MB'
        );

        /* Collect MAXDOP and CTFP settings */
        SELECT
            @max_dop =
                CONVERT(integer, c1.value_in_use),
            @cost_threshold =
                CONVERT(integer, c2.value_in_use)
        FROM sys.configurations AS c1
        CROSS JOIN sys.configurations AS c2
        WHERE c1.name = N'max degree of parallelism'
        AND   c2.name = N'cost threshold for parallelism';

        INSERT INTO
            #server_info
        (
            info_type,
            value
        )
        VALUES
        (
            N'MAXDOP',
            CONVERT(nvarchar(10), @max_dop)
        );

        INSERT INTO
            #server_info
        (
            info_type,
            value
        )
        VALUES
        (
            N'Cost Threshold for Parallelism',
            CONVERT(nvarchar(10), @cost_threshold)
        );

        /* Collect other significant configuration values */
        SELECT
            @priority_boost =
                CONVERT(bit, c1.value_in_use),
            @lightweight_pooling =
                CONVERT(bit, c2.value_in_use)
        FROM sys.configurations AS c1
        CROSS JOIN sys.configurations AS c2
        WHERE c1.name = N'priority boost'
        AND   c2.name = N'lightweight pooling';

        /* Collect affinity mask settings */
        SELECT
            @affinity_mask =
                CONVERT(bigint, c1.value_in_use),
            @affinity_io_mask =
                CONVERT(bigint, c2.value_in_use),
            @affinity64_mask =
                CONVERT(bigint, c3.value_in_use),
            @affinity64_io_mask =
                CONVERT(bigint, c4.value_in_use)
        FROM sys.configurations AS c1
        CROSS JOIN sys.configurations AS c2
        CROSS JOIN sys.configurations AS c3
        CROSS JOIN sys.configurations AS c4
        WHERE c1.name = N'affinity mask'
        AND   c2.name = N'affinity I/O mask'
        AND   c3.name = N'affinity64 mask'
        AND   c4.name = N'affinity64 I/O mask';
    END;

    /*
    Server Configuration Checks (separated from information gathering)
    */
    IF @azure_sql_db = 0 /* Skip these checks for Azure SQL DB */
    BEGIN
        /*
        TempDB Configuration Checks (not applicable to Azure SQL DB)
        */
        IF @debug = 1
        BEGIN
            RAISERROR('Checking TempDB configuration', 0, 1) WITH NOWAIT;
        END;

        SET @tempdb_files_sql = N'
        SELECT
            mf.file_id,
            mf.name,
            mf.type_desc,
            size_mb = CONVERT(decimal(18, 2), mf.size * 8.0 / 1024),
            max_size_mb =
                CASE
                    WHEN mf.max_size = -1
                    THEN -1 -- Unlimited
                    ELSE CONVERT(decimal(18, 2), mf.max_size * 8.0 / 1024)
                END,
            growth_mb =
                CASE
                    WHEN mf.is_percent_growth = 1
                    THEN CONVERT(decimal(18, 2), mf.growth) -- Percent
                    ELSE CONVERT(decimal(18, 2), mf.growth * 8.0 / 1024) -- MB
                END,
            mf.is_percent_growth
        FROM ' +
        CASE
            WHEN @azure_sql_db = 1
            THEN N'sys.database_files AS mf
        WHERE DB_NAME() = N''tempdb'';'
            /*
            Current sizes. For tempdb, sys.master_files holds the sizes the
            files are created with at startup, not what they have grown to.
            */
            ELSE N'tempdb.sys.database_files AS mf;'
        END;

        IF @debug = 1
        BEGIN
            PRINT @tempdb_files_sql;
        END;

        /* Get TempDB file information */
        BEGIN TRY
            INSERT INTO
                #tempdb_files
            (
                file_id,
                file_name,
                type_desc,
                size_mb,
                max_size_mb,
                growth_mb,
                is_percent_growth
            )
            EXECUTE sys.sp_executesql
                @tempdb_files_sql;
        END TRY
        BEGIN CATCH
            IF @debug = 1
            BEGIN
                SET @error_message = N'Error collecting TempDB file information: ' + ERROR_MESSAGE();
                PRINT @error_message;
            END;

            /* Log error in results */
            INSERT INTO #results
            (
                check_id,
                priority,
                category,
                finding,
                details
            )
            VALUES
            (
                9995,
                50, /* Informational: collection error */
                N'Errors',
                N'Error Collecting TempDB File Information',
                N'Unable to collect TempDB file information: ' +
                ERROR_MESSAGE()
            );
        END CATCH;

        DECLARE
            @has_log_percent_growth bit = 0,
            @growth_setting_count bigint = 0,
            @growth_settings nvarchar(max) = N'';

        /* Get file counts and size range */
        SELECT
            @tempdb_data_file_count =
                SUM
                (
                    CASE
                        WHEN tf.type_desc = N'ROWS'
                        THEN 1
                        ELSE 0
                    END
                ),
            @tempdb_log_file_count =
                SUM
                (
                    CASE
                        WHEN tf.type_desc = N'LOG'
                        THEN 1
                        ELSE 0
                    END
                ),
            @has_percent_growth =
                MAX
                (
                    CASE
                        WHEN tf.type_desc = N'ROWS'
                        AND  tf.is_percent_growth = 1
                        AND  tf.growth_mb > 0
                        THEN 1
                        ELSE 0
                    END
                ),
            @has_log_percent_growth =
                MAX
                (
                    CASE
                        WHEN tf.type_desc = N'LOG'
                        AND  tf.is_percent_growth = 1
                        AND  tf.growth_mb > 0
                        THEN 1
                        ELSE 0
                    END
                )
        FROM #tempdb_files AS tf;

        SELECT
            @min_data_file_size = MIN(tf.size_mb),
            @max_data_file_size = MAX(tf.size_mb)
        FROM #tempdb_files AS tf
        WHERE tf.type_desc = N'ROWS';

        /* Count the different growth settings of the data files */
        SELECT
            @growth_setting_count = COUNT_BIG(*)
        FROM
        (
            SELECT DISTINCT
                tf.growth_mb,
                is_percent_growth =
                    CASE
                        WHEN tf.growth_mb = 0
                        THEN 0
                        ELSE tf.is_percent_growth
                    END
            FROM #tempdb_files AS tf
            WHERE tf.type_desc = N'ROWS'
        ) AS g;

        /* Calculate size difference percentage */
        IF  @max_data_file_size > 0
        AND @min_data_file_size > 0
        BEGIN
            SET @size_difference_pct =
                    (
                      (@max_data_file_size - @min_data_file_size) /
                       @min_data_file_size
                    ) * 100;
        END;
        ELSE
        BEGIN
            SET @size_difference_pct = 0;
        END;

        /* Check for single data file */
        IF  @tempdb_data_file_count = 1
        AND @processors > 1
        BEGIN
            INSERT INTO
                #results
            (
                check_id,
                priority,
                category,
                finding,
                details,
                url
            )
            VALUES
            (
                2001,
                30, /* Medium: single file causes contention */
                N'TempDB Configuration',
                N'Single TempDB Data File',
                N'TempDB has only one data file on a ' + CONVERT(nvarchar(10), @processors) +
                N'-core system. This creates allocation contention. Recommendation: Add ' +
                CASE
                    WHEN @processors > 8 THEN N'8'
                    ELSE CONVERT(nvarchar(10), @processors)
                END + N' data files total.',
                N'https://erikdarling.com/sp_perfcheck/#TempDB'
            );
        END;

        /* Check for odd number of files compared to CPUs */
        IF  @tempdb_data_file_count % 2 <> 0
        AND @tempdb_data_file_count > 1 /* Check 2001 reports a single file */
        AND @tempdb_data_file_count <> @processors
        AND @processors > 1
        BEGIN
            INSERT INTO #results
            (
                check_id,
                priority,
                category,
                finding,
                details,
                url
            )
            VALUES
            (
                2002,
                50, /* Informational */
                N'TempDB Configuration',
                N'Odd Number of TempDB Files',
                N'TempDB has ' + CONVERT(nvarchar(10), @tempdb_data_file_count) +
                N' data files. This is an odd number and not equal to the ' +
                CONVERT(nvarchar(10), @processors) + ' logical processors. ' +
                N'Consider using an even number of files for better performance.',
                N'https://erikdarling.com/sp_perfcheck/#TempDB'
            );
        END;

        /* Check for more files than CPUs */
        IF  @tempdb_data_file_count > @processors
        BEGIN
            INSERT INTO
                #results
            (
                check_id,
                priority,
                category,
                finding,
                details,
                url
            )
            VALUES
            (
                2003,
                50, /* Informational */
                N'TempDB Configuration',
                N'More TempDB Files Than CPUs',
                N'TempDB has ' +
                CONVERT(nvarchar(10), @tempdb_data_file_count) +
                N' data files, which is more than the ' +
                CONVERT(nvarchar(10), @processors) +
                N' logical processors. ',
                N'https://erikdarling.com/sp_perfcheck/#TempDB'
            );
        END;

        /* Check for uneven file sizes (if difference > 10%) */
        IF @size_difference_pct > 10.0
        BEGIN
            INSERT INTO
                #results
            (
                check_id,
                priority,
                category,
                finding,
                details,
                url
            )
            VALUES
            (
                2004,
                40, /* Low: uneven file sizes */
                N'TempDB Configuration',
                N'Uneven TempDB Data File Sizes',
                N'TempDB data files vary in size by ' +
                CONVERT(nvarchar(10), CONVERT(integer, @size_difference_pct)) +
                N'%. Smallest: ' +
                CONVERT(nvarchar(10), CONVERT(integer, @min_data_file_size)) +
                N' MB, Largest: ' +
                CONVERT(nvarchar(10), CONVERT(integer, @max_data_file_size)) +
                N' MB. For best performance, TempDB data files should be the same size.',
                N'https://erikdarling.com/sp_perfcheck/#TempDB'
            );
        END;

        /* Check for mixed autogrowth settings */
        IF @growth_setting_count > 1
        BEGIN
            SELECT
                @growth_settings =
                    STUFF
                    (
                        (
                            SELECT
                                N', ' +
                                CONVERT(nvarchar(10), COUNT_BIG(*)) +
                                CASE
                                    WHEN COUNT_BIG(*) = 1
                                    THEN N' file '
                                    ELSE N' files '
                                END +
                                CASE
                                    WHEN g.growth_mb = 0
                                    THEN N'with growth off'
                                    WHEN g.is_percent_growth = 1
                                    THEN N'by ' + CONVERT(nvarchar(10), CONVERT(integer, g.growth_mb)) + N'%'
                                    ELSE N'by ' + CONVERT(nvarchar(20), g.growth_mb) + N' MB'
                                END
                            FROM
                            (
                                SELECT
                                    tf.growth_mb,
                                    is_percent_growth =
                                        CASE
                                            WHEN tf.growth_mb = 0
                                            THEN 0
                                            ELSE tf.is_percent_growth
                                        END
                                FROM #tempdb_files AS tf
                                WHERE tf.type_desc = N'ROWS'
                            ) AS g
                            GROUP BY
                                g.growth_mb,
                                g.is_percent_growth
                            ORDER BY
                                g.is_percent_growth,
                                g.growth_mb
                            FOR
                                XML
                                PATH(N''),
                                TYPE
                        ).value(N'./text()[1]', N'nvarchar(max)'),
                        1,
                        2,
                        N''
                    );

            INSERT INTO
                #results
            (
                check_id,
                priority,
                category,
                finding,
                details,
                url
            )
            VALUES
            (
                2005,
                40, /* Low: inconsistent growth settings */
                N'TempDB Configuration',
                N'Mixed TempDB Autogrowth Settings',
                N'TempDB data files have different autogrowth settings: ' +
                @growth_settings +
                N'. ' +
                N'This can lead to uneven file sizes over time. Use consistent settings for all files.',
                N'https://erikdarling.com/sp_perfcheck/#TempDB'
            );
        END;

        /* Check for percentage growth in tempdb */
        IF @has_percent_growth = 1
        OR @has_log_percent_growth = 1
        BEGIN
            INSERT INTO
                #results
            (
                check_id,
                priority,
                category,
                finding,
                details,
                url
            )
            VALUES
            (
                2006,
                40, /* Low: percent growth in tempdb */
                N'TempDB Configuration',
                N'Percentage Auto-Growth Setting in TempDB',
                CASE
                    WHEN @has_log_percent_growth = 0
                    THEN N'TempDB data files are'
                    WHEN @has_percent_growth = 0
                    THEN N'A TempDB log file is'
                    ELSE N'TempDB data files and a log file are'
                END +
                N' using percentage growth settings. This can lead to increasingly larger growth events as files grow. ' +
                N'TempDB is recreated on server restart, so using predictable fixed-size growth is recommended for better performance.',
                N'https://erikdarling.com/sp_perfcheck/#TempDB'
            );
        END;

        /*
        Check for possible TempDB allocation contention based on pagelatch waits.
        The wait stats are server-wide, so these waits can be in any database.
        */
        IF  @tempdb_data_file_count <= @processors
        AND @tempdb_data_file_count < 8
        AND @has_view_server_state = 1
        AND @pagelatch_ratio_to_uptime >= 1.0
        BEGIN
            INSERT INTO
                #results
            (
                check_id,
                priority,
                category,
                finding,
                details,
                url
            )
            VALUES
            (
                2010,
                30, /* Medium: active contention */
                N'TempDB Performance',
                N'Possible TempDB Allocation Contention',
                N'Server has spent ' +
                CONVERT(nvarchar(20), CONVERT(decimal(10,2), @pagelatch_wait_hours)) +
                N' hours (' +
                CONVERT(nvarchar(40), CONVERT(decimal(38, 2), @pagelatch_ratio_to_uptime)) +
                N'% of ' +
                CASE WHEN @waits_cleared = 1 THEN @wait_base_text ELSE N'uptime' END +
                N') waiting on page latches, in all databases. Possible TempDB allocation contention: server-wide wait stats do not say which database. ' +
                N'The resource of a current wait starts with 2: for tempdb. TempDB has ' +
                CONVERT(nvarchar(10), @tempdb_data_file_count) +
                N' data files. If the waits are in tempdb, ' +
                CASE
                    /* Never 8 or more files here, so this is one file per processor */
                    WHEN @tempdb_data_file_count = @processors
                    THEN N'more files are not likely to help, because there is already one for each logical processor. ' +
                         N'Look for queries that often create and drop temporary objects.'
                    ELSE N'consider adding files up to ' +
                         CASE
                             WHEN @processors > 8 THEN N'8'
                             ELSE CONVERT(nvarchar(10), @processors)
                         END +
                         N' total.'
                END,
                N'https://erikdarling.com/sp_perfcheck/#TempDB'
            );
        END;

        /* Memory configuration checks */
        IF @min_server_memory >= (@max_server_memory * 0.9) /* Within 10% */
        BEGIN
            INSERT INTO
                #results
            (
                check_id,
                priority,
                category,
                finding,
                details,
                url
            )
            VALUES
            (
                1001,
                40, /* Low: config recommendation */
                N'Server Configuration',
                N'Min Server Memory Too Close To Max',
                N'Min server memory (' +
                CONVERT(nvarchar(20), @min_server_memory) +
                N' MB) is >= 90% of max server memory (' +
                CONVERT(nvarchar(20), @max_server_memory) +
                N' MB). This prevents SQL Server from dynamically adjusting memory.',
                N'https://erikdarling.com/sp_perfcheck/#MinMaxMemory'
            );
        END;

        /* Check if max server memory is too close to physical memory */
        IF @max_server_memory >= (@physical_memory_gb * 1024 * 0.95) /* Within 5% */
        BEGIN
            INSERT INTO
                #results
            (
                check_id,
                priority,
                category,
                finding,
                details,
                url
            )
            VALUES
            (
                1002,
                20, /* High priority: OS-starvation risk */
                N'Server Configuration',
                N'Max Server Memory Too Close To Physical Memory',
                N'Max server memory (' +
                CONVERT(nvarchar(20), @max_server_memory) +
                N' MB) is >= 95% of physical memory (' +
                CONVERT(nvarchar(20), CONVERT(bigint, @physical_memory_gb * 1024)) +
                N' MB). This may not leave enough memory for the OS and other processes.',
                N'https://erikdarling.com/sp_perfcheck/#MinMaxMemory'
            );
        END;

        /* MAXDOP check */
        IF  @max_dop = 0
        AND @processors > 8
        BEGIN
            INSERT INTO
                #results
            (
                check_id,
                priority,
                category,
                finding,
                details,
                url
            )
            VALUES
            (
                1003,
                40, /* Low: config recommendation */
                N'Server Configuration',
                N'MAXDOP Not Configured',
                N'Max degree of parallelism is set to 0 (default) on a server with ' +
                CONVERT(nvarchar(10), @processors) +
                N' logical processors. This can lead to excessive parallelism.',
                N'https://erikdarling.com/sp_perfcheck/#MAXDOP'
            );
        END;

        /*
        Cost threshold for parallelism set too low. The default of 5 is far too
        low for modern hardware: it shoves trivial queries into parallel plans,
        burning CPU and worker threads on work that runs faster single-threaded.
        Flag anything under 50 (a sane starting point), escalating when it is
        still at or near the terrible default.

        Not raised when MAXDOP is 1. A database scoped MAXDOP, a hint, or a
        workload group can still allow parallel plans there; that is left out
        on purpose.
        */
        IF  @cost_threshold < 50
        AND @max_dop <> 1
        BEGIN
            INSERT INTO
                #results
            (
                check_id,
                priority,
                category,
                finding,
                details,
                url
            )
            VALUES
            (
                1004,
                CASE
                    WHEN @cost_threshold <= 5
                    THEN 20 /* High: still at or near the default of 5 */
                    ELSE 40 /* Low: configured, but lower than recommended */
                END,
                N'Server Configuration',
                N'Cost Threshold for Parallelism Too Low',
                N'Cost threshold for parallelism is set to ' +
                CONVERT(nvarchar(10), @cost_threshold) +
                N'. Low values push trivial queries into parallel plans, wasting CPU ' +
                N'and worker threads on work that runs faster single-threaded. A ' +
                N'starting point of 50 is far more reasonable than the default of 5.',
                N'https://erikdarling.com/sp_perfcheck/#CostThreshold'
            );
        END;

        /* Priority Boost check */
        IF @priority_boost = 1
        BEGIN
            INSERT INTO
                #results
            (
                check_id,
                priority,
                category,
                finding,
                details,
                url
            )
            VALUES
            (
                1005,
                20, /* High: priority boost is dangerous */
                N'Server Configuration',
                N'Priority Boost Enabled',
                N'Priority boost is enabled.
                  This can cause issues with Windows scheduling priorities and is not recommended.',
                N'https://erikdarling.com/sp_perfcheck/#PriorityBoost'
            );
        END;

        /* Lightweight Pooling check */
        IF @lightweight_pooling = 1
        BEGIN
            INSERT INTO
                #results
            (
                check_id,
                priority,
                category,
                finding,
                details,
                url
            )
            VALUES
            (
                1006,
                40, /* Low: rarely beneficial */
                N'Server Configuration',
                N'Lightweight Pooling Enabled',
                N'Lightweight pooling (fiber mode) is enabled.
                  This is rarely beneficial and can cause issues with OLEDB providers and other components.',
                N'https://erikdarling.com/sp_perfcheck/#LightweightPooling'
            );
        END;

        /* Affinity Mask check */
        IF @affinity_mask <> 0
        BEGIN
            INSERT INTO
                #results
            (
                check_id,
                priority,
                category,
                finding,
                details,
                url
            )
            VALUES
            (
                1008,
                50, /* Informational: may be intentional */
                N'Server Configuration',
                N'Affinity Mask Configured',
                N'Affinity mask has been manually configured to ' +
                CONVERT(nvarchar(20), @affinity_mask) +
                N'. This can limit SQL Server CPU usage and should only be used when necessary for specific CPU binding scenarios.',
                N'https://erikdarling.com/sp_perfcheck/#AffinityMask'
            );
        END;

        /* Affinity I/O Mask check */
        IF @affinity_io_mask <> 0
        BEGIN
            INSERT INTO
                #results
            (
                check_id,
                priority,
                category,
                finding,
                details,
                url
            )
            VALUES
            (
                1009,
                50, /* Informational: may be intentional */
                N'Server Configuration',
                N'Affinity I/O Mask Configured',
                N'Affinity I/O mask has been manually configured to ' +
                CONVERT(nvarchar(20), @affinity_io_mask) +
                N'. This binds I/O completion to specific CPUs and should only be used for specialized workloads.',
                N'https://erikdarling.com/sp_perfcheck/#AffinityIOMask'
            );
        END;

        /* Affinity64 Mask check */
        IF @affinity64_mask <> 0
        BEGIN
            INSERT INTO
                #results
            (
                check_id,
                priority,
                category,
                finding,
                details,
                url
            )
            VALUES
            (
                1010,
                50, /* Informational: may be intentional */
                N'Server Configuration',
                N'Affinity64 Mask Configured',
                N'Affinity64 mask has been manually configured to ' +
                CONVERT(nvarchar(20), @affinity64_mask) +
                N'. This can limit SQL Server CPU usage on high-CPU systems and should be carefully evaluated.',
                N'https://erikdarling.com/sp_perfcheck/#Affinity64Mask'
            );
        END;

        /* Affinity64 I/O Mask check */
        IF @affinity64_io_mask <> 0
        BEGIN
            INSERT INTO
                #results
            (
                check_id,
                priority,
                category,
                finding,
                details,
                url
            )
            VALUES
            (
                1011,
                50, /* Informational: may be intentional */
                N'Server Configuration',
                N'Affinity64 I/O Mask Configured',
                N'Affinity64 I/O mask has been manually configured to ' +
                CONVERT(nvarchar(20), @affinity64_io_mask) +
                N'. This binds I/O completion on high-CPU systems and should be carefully evaluated.',
                N'https://erikdarling.com/sp_perfcheck/#Affinity64IOMask'
            );
        END;

        /* Check for value_in_use <> running_value */
        INSERT INTO
            #results
        (
            check_id,
            priority,
            category,
            finding,
            details,
            url
        )
        SELECT
            check_id = 1007,
            priority = 10, /* Critical: server not running intended config */
            category = N'Server Configuration',
            finding = N'Configuration Pending Reconfigure',
            details =
                N'The configuration option "' +
                c.name +
                CASE
                    WHEN c.is_dynamic = 1
                    THEN N'" has been changed but requires a reconfigure to take effect. '
                    ELSE N'" has been changed but requires a restart of SQL Server to take effect ' +
                         N'(after a reconfigure, if that was not run yet). '
                END +
                N'Current value: ' +
                CONVERT(nvarchar(50), c.value_in_use) +
                N', ' +
                N'Pending value: ' +
                CONVERT(nvarchar(50), c.value),
            url = N'https://erikdarling.com/sp_perfcheck/#ServerSettings'
        FROM sys.configurations AS c
        WHERE c.value <> c.value_in_use
        AND NOT
        (
              c.name = N'min server memory (MB)'
          AND c.value = 0
          AND c.value_in_use = 16
        );
    END;

    /* Populate #databases table with version-aware dynamic SQL */
    IF COL_LENGTH(N'sys.databases', N'is_ledger_on') IS NOT NULL
    BEGIN
        SET @has_is_ledger = 1;
    END;

    IF COL_LENGTH(N'sys.databases', N'is_accelerated_database_recovery_on') IS NOT NULL
    BEGIN
        SET @has_is_accelerated_database_recovery = 1;
    END;

    IF @debug = 1
    BEGIN
        SELECT
            feature_check = N'Database columns',
            has_is_ledger = @has_is_ledger,
            has_is_accelerated_database_recovery = @has_is_accelerated_database_recovery;
    END;

    SET @sql += N'
    SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

    SELECT
        d.name,
        d.database_id,
        d.compatibility_level,
        d.collation_name,
        d.user_access_desc,
        d.is_read_only,
        d.is_auto_close_on,
        d.is_auto_shrink_on,
        d.state_desc,
        d.snapshot_isolation_state_desc,
        d.is_read_committed_snapshot_on,
        d.is_auto_create_stats_on,
        d.is_auto_create_stats_incremental_on,
        d.is_auto_update_stats_on,
        d.is_auto_update_stats_async_on,
        d.is_ansi_nulls_on,
        d.is_ansi_warnings_on,
        d.is_concat_null_yields_null_on,
        d.is_quoted_identifier_on,
        d.is_parameterization_forced,
        d.is_query_store_on,
        d.is_distributor,
        d.is_cdc_enabled,
        d.delayed_durability_desc,';

    /* Handle accelerated database recovery column */
    IF @has_is_accelerated_database_recovery = 1
    BEGIN
        SET @sql += N'
        d.is_accelerated_database_recovery_on';
    END
    ELSE
    BEGIN
        SET @sql += N'
        is_accelerated_database_recovery_on = CONVERT(bit, 0)';
    END;

    /* Add is_ledger_on if it exists */
    IF @has_is_ledger = 1
    BEGIN
        SET @sql += N',
        d.is_ledger_on';
    END;
    ELSE
    BEGIN
        SET @sql += N',
        is_ledger_on = CONVERT(bit, 0)'
    END

    /*
    Apply appropriate filters based on environment. Azure SQL DB compares the
    name: database_id in sys.databases can differ from DB_ID() there.
    */
    IF @azure_sql_db = 1
    BEGIN
        SET @sql += N'
    FROM sys.databases AS d
    WHERE d.name = DB_NAME();';
    END
    ELSE
    BEGIN
        IF @filter_database_id IS NULL
        BEGIN
            SET @sql += N'
    FROM sys.databases AS d
    WHERE d.database_id > 4
    AND   d.name <> N''rdsadmin'';'; /* Skip system databases, and the one that Amazon RDS manages */
        END
        ELSE
        BEGIN
            SET @sql += N'
    FROM sys.databases AS d
    WHERE d.database_id = @filter_database_id;';
        END
    END;

    IF @debug = 1
    BEGIN
        RAISERROR('SQL for #databases: %s', 0, 1, @sql) WITH NOWAIT;
        PRINT REPLICATE(N'=', 128);
        PRINT @sql;
    END;

    INSERT INTO
        #databases
    (
        name,
        database_id,
        compatibility_level,
        collation_name,
        user_access_desc,
        is_read_only,
        is_auto_close_on,
        is_auto_shrink_on,
        state_desc,
        snapshot_isolation_state_desc,
        is_read_committed_snapshot_on,
        is_auto_create_stats_on,
        is_auto_create_stats_incremental_on,
        is_auto_update_stats_on,
        is_auto_update_stats_async_on,
        is_ansi_nulls_on,
        is_ansi_warnings_on,
        is_concat_null_yields_null_on,
        is_quoted_identifier_on,
        is_parameterization_forced,
        is_query_store_on,
        is_distributor,
        is_cdc_enabled,
        delayed_durability_desc,
        is_accelerated_database_recovery_on,
        is_ledger_on
    )
    EXECUTE sys.sp_executesql
        @sql,
      N'@filter_database_id integer',
        @filter_database_id;

    IF @debug = 1
    BEGIN
        SELECT
            d.*
        FROM #databases AS d
        ORDER BY
            d.database_id;
    END;

    /* Build database list based on context */
    IF @azure_sql_db = 1
    BEGIN
        /* In Azure SQL DB, just use current database */
        INSERT
            #database_list
        (
            database_name,
            database_id,
            state,
            state_desc,
            compatibility_level,
            recovery_model_desc,
            is_read_only,
            is_in_standby,
            is_encrypted,
            create_date,
            can_access
        )
        SELECT
            database_name = d.name,
            database_id = d.database_id,
            state = d.state,
            state_desc = d.state_desc,
            compatibility_level = d.compatibility_level,
            recovery_model_desc = d.recovery_model_desc,
            is_read_only = d.is_read_only,
            is_in_standby = d.is_in_standby,
            is_encrypted = d.is_encrypted,
            create_date = d.create_date,
            can_access = 1
        FROM sys.databases AS d
        WHERE d.name = DB_NAME();
    END;
    ELSE
    BEGIN
        /* For non-Azure SQL DB, build list from all accessible databases */
        IF @filter_database_id IS NULL
        BEGIN
            /* All user databases */
            INSERT
                #database_list
            (
                database_name,
                database_id,
                state,
                state_desc,
                compatibility_level,
                recovery_model_desc,
                is_read_only,
                is_in_standby,
                is_encrypted,
                create_date,
                can_access
            )
            SELECT
                database_name = d.name,
                database_id = d.database_id,
                state = d.state,
                state_desc = d.state_desc,
                compatibility_level = d.compatibility_level,
                recovery_model_desc = d.recovery_model_desc,
                is_read_only = d.is_read_only,
                is_in_standby = d.is_in_standby,
                is_encrypted = d.is_encrypted,
                create_date = d.create_date,
                can_access = 1 /* Default to accessible, will check individually later */
            FROM sys.databases AS d
            WHERE d.database_id > 4 /* Skip system databases */
            AND   d.name <> N'rdsadmin' /* Amazon RDS manages this one */
            AND   d.source_database_id IS NULL /* Skip database snapshots */
            AND   d.state = 0; /* Only online databases */
        END;
        ELSE
        BEGIN
            /* Specific database */
            INSERT
                #database_list
            (
                database_name,
                database_id,
                state,
                state_desc,
                compatibility_level,
                recovery_model_desc,
                is_read_only,
                is_in_standby,
                is_encrypted,
                create_date,
                can_access
            )
            SELECT
                database_name = d.name,
                database_id = d.database_id,
                state = d.state,
                state_desc = d.state_desc,
                compatibility_level = d.compatibility_level,
                recovery_model_desc = d.recovery_model_desc,
                is_read_only = d.is_read_only,
                is_in_standby = d.is_in_standby,
                is_encrypted = d.is_encrypted,
                create_date = d.create_date,
                can_access = 1 /* Default to accessible, will check individually later */
            FROM sys.databases AS d
            WHERE d.database_id = @filter_database_id
            AND   d.state = 0; /* Only online databases */
        END;

        /*
        Databases that are not ONLINE (offline, restoring, recovery pending,
        and so on) are left out of the list above, so none of their checks
        run. Say so, with the state, instead of dropping them silently.

        A RESTORING database that is a log shipping secondary, a mirroring
        partner, or an availability group member is restoring on purpose,
        so it gets no row. A RESTORING database that is none of those
        (someone forgot WITH RECOVERY) still does. The whole exclusion is
        built as dynamic SQL and left out on Azure SQL DB. The msdb read is
        also left out on Managed Instance, which does not do log shipping,
        and when the caller cannot read that table: only sysadmin can by
        default, and a denied read would fail the whole run.
        */
        IF @filter_database_id IS NULL
        BEGIN
            SET @sql = N'
            INSERT INTO
                #results
            (
                check_id,
                priority,
                category,
                finding,
                database_name,
                details
            )
            SELECT
                check_id = 9994,
                priority = 50, /* Informational: database skipped */
                category = N''Errors'',
                finding = N''Database Not Checked'',
                database_name = d.name,
                details =
                    N''The database is '' +
                    d.state_desc +
                    N'', not ONLINE, so none of its checks ran.''
            FROM sys.databases AS d
            WHERE d.database_id > 4 /* Skip system databases */
            AND   d.name <> N''rdsadmin'' /* Amazon RDS manages this one */
            AND   d.state <> 0 /* Not online */' +
                CASE
                    WHEN @azure_sql_db = 0
                    THEN N'
            AND   NOT
            (
                d.state = 1 /* RESTORING */
                AND
                (
                    d.replica_id IS NOT NULL
                    OR EXISTS
                       (
                           SELECT
                               1/0
                           FROM sys.database_mirroring AS dm
                           WHERE dm.database_id = d.database_id
                           AND   dm.mirroring_guid IS NOT NULL
                       )' +
                CASE
                    WHEN  @azure_sql_db = 0
                    AND   @azure_managed_instance = 0
                    AND   HAS_PERMS_BY_NAME(N'msdb.dbo.log_shipping_secondary_databases', N'OBJECT', N'SELECT') = 1
                    THEN N'
                    OR EXISTS
                       (
                           SELECT
                               1/0
                           FROM msdb.dbo.log_shipping_secondary_databases AS lss
                           WHERE lss.secondary_database = d.name
                       )'
                    ELSE N''
                END + N'
                )
            )'
                    ELSE N''
                END + N';';

            IF @debug = 1
            BEGIN
                PRINT @sql;
            END;

            EXECUTE sys.sp_executesql
                @sql;

            /* sys.databases leaves out the databases this login may not see */
            IF HAS_PERMS_BY_NAME(NULL, NULL, N'VIEW ANY DATABASE') = 0
            BEGIN
                INSERT INTO
                    #results
                (
                    check_id,
                    priority,
                    category,
                    finding,
                    details
                )
                VALUES
                (
                    9994,
                    50, /* Informational: databases may be missing */
                    N'Errors',
                    N'Database Not Checked',
                    N'This login does not have VIEW ANY DATABASE, so it cannot see every database. ' +
                    N'Some databases may be missing from these results.'
                );
            END;
        END;

        /* Check each database for accessibility using three-part naming */
        DECLARE
            @skip_reason nvarchar(4000),
            @db_cursor CURSOR;

        SET @db_cursor =
            CURSOR
            LOCAL
            FAST_FORWARD
        FOR
        SELECT
            dl.database_name,
            dl.database_id
        FROM #database_list AS dl;

        OPEN @db_cursor;

        FETCH NEXT
        FROM @db_cursor
        INTO
            @current_database_name,
            @current_database_id;

        WHILE @@FETCH_STATUS = 0
        BEGIN
            /*
            Skip a database that is known not to open. A failed read would end
            the caller's transaction, even inside of TRY/CATCH.

            The first test finds a session that waits for exclusive use of the
            database, such as for ALTER DATABASE ... SET READ_ONLY. Both
            HAS_DBACCESS and a read can wait behind that session, and neither
            obeys LOCK_TIMEOUT, so look right before each database is opened.
            */
            SET @skip_reason = NULL;

            /* Not one IF with AND: that would check the permission on the view every time */
            IF @can_read_file_io = 1 /* sys.dm_os_waiting_tasks needs the same permission */
            BEGIN
                IF EXISTS
                (
                    SELECT
                        1/0
                    FROM sys.dm_os_waiting_tasks AS dowt
                    WHERE dowt.wait_type = N'LCK_M_X'
                    AND   dowt.resource_description LIKE
                              N'databaselock subresource=FULL dbid=' +
                              CONVERT(nvarchar(11), @current_database_id) +
                              N' %'
                )
                BEGIN
                    SET @skip_reason =
                        N'An ALTER DATABASE or DROP DATABASE is waiting for exclusive use of the database, so only its auto-shrink, auto-close, access mode, and statistics settings were checked. ' +
                        N'Run this again when that command is done.';
                END;
            END;

            IF @skip_reason IS NULL
            BEGIN
                IF ISNULL(HAS_DBACCESS(@current_database_name), 0) <> 1
                BEGIN
                    SET @skip_reason =
                        N'The database could not be opened, so only its auto-shrink, auto-close, access mode, and statistics settings were checked: this login has no access to it, ' +
                        N'or it is not available right now (in single user mode, for example).';
                END;
            END;

            IF @skip_reason IS NOT NULL
            BEGIN
                UPDATE
                    dl
                SET
                    dl.can_access = 0
                FROM #database_list AS dl
                WHERE dl.database_id = @current_database_id;

                INSERT INTO
                    #results
                (
                    check_id,
                    priority,
                    category,
                    finding,
                    database_name,
                    details
                )
                VALUES
                (
                    9994,
                    50, /* Informational: database skipped */
                    N'Errors',
                    N'Database Not Checked',
                    @current_database_name,
                    @skip_reason
                );

                IF @debug = 1
                BEGIN
                    SET @message =
                        N'Skipped database: ' +
                        @current_database_name;

                    RAISERROR(N'%s', 0, 1, @message) WITH NOWAIT;
                END;

                FETCH NEXT
                FROM @db_cursor
                INTO
                    @current_database_name,
                    @current_database_id;

                CONTINUE;
            END;

            /* Try to access database using three-part naming to ensure we have proper permissions */
            BEGIN TRY
                SET @sql = N'
                SELECT
                    @has_tables =
                        CASE
                            WHEN EXISTS
                            (
                                SELECT
                                    1/0
                                FROM ' +
                                QUOTENAME(@current_database_name) +
                                N'.sys.tables AS t
                            )
                            THEN 1
                            ELSE 0
                        END;';

                IF @debug = 1
                BEGIN
                    PRINT @sql;
                END;

                EXECUTE sys.sp_executesql
                    @sql,
                  N'@has_tables bit OUTPUT',
                    @has_tables OUTPUT;

                /*
                A database that AUTO_CLOSE has shut reports settings stored
                in the database itself wrongly in sys.databases: collation,
                delayed durability and ledger come back NULL, and ADR comes
                back 0 even when it is on. #databases was filled from that.
                Reading sys.databases through the database's own name opens
                it for the statement, so re-read those columns here.
                */
                IF EXISTS
                (
                    SELECT
                        1/0
                    FROM #databases AS d
                    WHERE d.database_id = @current_database_id
                    AND   d.is_auto_close_on = 1
                )
                BEGIN
                    SET @sql = N'
                    UPDATE
                        d
                    SET
                        d.collation_name = sd.collation_name,
                        d.snapshot_isolation_state_desc = ISNULL(sd.snapshot_isolation_state_desc, d.snapshot_isolation_state_desc),
                        d.is_read_committed_snapshot_on = ISNULL(sd.is_read_committed_snapshot_on, d.is_read_committed_snapshot_on),
                        d.delayed_durability_desc = sd.delayed_durability_desc' +
                    CASE
                        WHEN @has_is_accelerated_database_recovery = 1
                        THEN N',
                        d.is_accelerated_database_recovery_on = sd.is_accelerated_database_recovery_on'
                        ELSE N''
                    END +
                    CASE
                        WHEN @has_is_ledger = 1
                        THEN N',
                        d.is_ledger_on = sd.is_ledger_on'
                        ELSE N''
                    END + N'
                    FROM #databases AS d
                    JOIN ' +
                    QUOTENAME(@current_database_name) +
                    N'.sys.databases AS sd
                      ON sd.database_id = d.database_id
                    WHERE d.database_id = @current_database_id;';

                    IF @debug = 1
                    BEGIN
                        PRINT @sql;
                    END;

                    EXECUTE sys.sp_executesql
                        @sql,
                      N'@current_database_id integer',
                        @current_database_id;
                END;
            END TRY
            BEGIN CATCH
                /* If we can't access it, mark it */
                UPDATE
                    #database_list
                SET
                    #database_list.can_access = 0
                WHERE #database_list.database_id = @current_database_id;

                /* Say so in the results: a database that cannot be opened gets only the checks that read #databases */
                INSERT INTO
                    #results
                (
                    check_id,
                    priority,
                    category,
                    finding,
                    database_name,
                    details
                )
                VALUES
                (
                    9994,
                    50, /* Informational: database skipped */
                    N'Errors',
                    N'Database Not Checked',
                    @current_database_name,
                    N'The database could not be opened, so only its auto-shrink, auto-close, access mode, and statistics settings were checked: ' +
                    ERROR_MESSAGE()
                );

                IF @debug = 1
                BEGIN
                    SET @message =
                        N'Cannot access database: ' +
                        @current_database_name;

                    RAISERROR(N'%s', 0, 1, @message) WITH NOWAIT;
                END;
            END CATCH;

            FETCH NEXT
            FROM @db_cursor
            INTO
                @current_database_name,
                @current_database_id;
        END;
    END;

    /* Name the server checks that this login could not run, in one row */
    IF @has_view_server_state = 0
    BEGIN
        INSERT INTO
            #results
        (
            check_id,
            priority,
            category,
            finding,
            details
        )
        SELECT
            check_id = 9992,
            priority = 50, /* Informational: checks skipped */
            category = N'Errors',
            finding = N'Server Checks Skipped',
            details =
                N'This login cannot read server state, so these checks did not run: ' +
                N'waits, signal waits, page latch waits, stolen memory, memory grants, deadlocks, ' +
                N'I/O stalls, ' +
                CASE
                    WHEN @can_read_file_io = 0
                    THEN N'file latency, '
                    ELSE N''
                END +
                N'security token cache, Resource Governor' +
                CASE
                    WHEN @azure_sql_db = 0
                    THEN N', offline CPUs'
                    ELSE N''
                END +
                CASE
                    WHEN @azure_sql_db = 0
                    AND  @azure_managed_instance = 0
                    THEN N', memory dumps'
                    ELSE N''
                END +
                CASE
                    WHEN @azure_sql_db = 0
                    AND  @azure_managed_instance = 0
                    AND  @aws_rds = 0
                    THEN N', Lock Pages in Memory, Instant File Initialization'
                    ELSE N''
                END +
                CASE
                    WHEN @azure_sql_db = 0
                    THEN N', and settings compared with the CPU count or physical memory'
                    ELSE N''
                END +
                N'. To run them: ' +
                CASE
                    WHEN @azure_sql_db = 1
                    THEN N'in master, ALTER SERVER ROLE ##MS_ServerStateReader## ADD MEMBER ' +
                         ISNULL(QUOTENAME(SUSER_SNAME()), N'[your login]')
                    /* A contained database user has no login, and shows this kind of SID */
                    WHEN SUSER_SNAME() LIKE N'S-1-9-3-%'
                    THEN N'use a server login, because a contained database user cannot get this: GRANT VIEW SERVER STATE TO [that login]'
                    ELSE N'GRANT VIEW SERVER STATE TO ' +
                         ISNULL(QUOTENAME(SUSER_SNAME()), N'[your login]')
                END +
                N';';
    END;

    IF @debug = 1
    BEGIN
        SELECT
            dl.*
        FROM #database_list AS dl;
    END;

    /*
    Database Iteration and Checks
    */
    DECLARE
        @database_cursor CURSOR;

    SET @database_cursor =
        CURSOR
        LOCAL
        FAST_FORWARD
    FOR
    SELECT
        dl.database_name,
        dl.database_id
    FROM #database_list AS dl;

    OPEN @database_cursor;

    FETCH NEXT
    FROM @database_cursor
    INTO
        @current_database_name,
        @current_database_id;

    WHILE @@FETCH_STATUS = 0
    BEGIN
        IF @debug = 1
        BEGIN
            SET @message = N'Processing database: ' + @current_database_name;
            RAISERROR(N'%s', 0, 1, @message) WITH NOWAIT;
        END;

        /*
        Database-specific checks using three-part naming to maintain context
        */

        /* Check for auto-shrink enabled */
        INSERT INTO
            #results
        (
            check_id,
            priority,
            category,
            finding,
            database_name,
            details,
            url
        )
        SELECT
            check_id = 7001,
            priority = 30, /* Medium: actively harmful config */
            category = N'Database Configuration',
            finding = N'Auto-Shrink Enabled',
            database_name = d.name,
            details =
                N'Database has auto-shrink enabled, which can cause significant performance problems.',
            url = N'https://erikdarling.com/sp_perfcheck/#AutoShrink'
        FROM #databases AS d
        WHERE d.database_id = @current_database_id
        AND   d.is_auto_shrink_on = 1;

        /* Check for auto-close enabled */
        INSERT INTO
            #results
        (
            check_id,
            priority,
            category,
            finding,
            database_name,
            details,
            url
        )
        SELECT
            check_id = 7002,
            priority = 40, /* Low: bad practice but less destructive */
            category = N'Database Configuration',
            finding = N'Auto-Close Enabled',
            database_name = d.name,
            details =
                N'Database has auto-close enabled, which can cause connection delays while the database is reopened.
                 This setting can impact performance for applications that frequently connect to and disconnect from the database.',
            url = N'https://erikdarling.com/sp_perfcheck/#AutoClose'
        FROM #databases AS d
        WHERE d.database_id = @current_database_id
        AND   d.is_auto_close_on = 1;

        /* Check for non-MULTI_USER access mode */
        INSERT INTO
            #results
        (
            check_id,
            priority,
            category,
            finding,
            database_name,
            object_name,
            details,
            url
        )
        SELECT
            check_id = 7003,
            priority = 20, /* High: apps can't connect */
            category = N'Database Configuration',
            finding = N'Restricted Access Mode',
            database_name = d.name,
            object_name = d.user_access_desc,
            details =
                N'Database is not in MULTI_USER mode. Current mode: ' +
                d.user_access_desc +
                N'. This restricts normal database access and may prevent applications from connecting.',
            url = N'https://erikdarling.com/sp_perfcheck/#RestrictedAccess'
        FROM #databases AS d
        WHERE d.database_id = @current_database_id
        AND   d.user_access_desc <> N'MULTI_USER';

        /* Check for disabled auto-statistics settings */
        INSERT INTO
            #results
        (
            check_id,
            priority,
            category,
            finding,
            database_name,
            details,
            url
        )
        SELECT
            check_id = 7004,
            priority = 30, /* Medium: causes stale stats */
            category = N'Database Configuration',
            finding =
                CASE
                    WHEN d.is_auto_create_stats_on = 0
                    AND  d.is_auto_update_stats_on = 0
                    THEN N'Auto Create and Update Statistics Disabled'
                    WHEN d.is_auto_create_stats_on = 0
                    THEN N'Auto Create Statistics Disabled'
                    WHEN d.is_auto_update_stats_on = 0
                    THEN N'Auto Update Statistics Disabled'
                END,
            database_name = d.name,
            details =
                CASE
                    WHEN d.is_auto_create_stats_on = 0
                    AND  d.is_auto_update_stats_on = 0
                    THEN N'Both auto create and auto update statistics are disabled. This can lead to poor query performance due to outdated or missing statistics.'
                    WHEN d.is_auto_create_stats_on = 0
                    AND  d.is_auto_update_stats_on = 1
                    THEN N'Auto create statistics is disabled. This can lead to suboptimal query plans for columns without statistics.'
                    WHEN d.is_auto_update_stats_on = 0
                    AND  d.is_auto_create_stats_on = 1
                    THEN N'Auto update statistics is disabled. This can lead to poor query performance due to outdated statistics.'
                END,
            url = N'https://erikdarling.com/sp_perfcheck/#Statistics'
        FROM #databases AS d
        WHERE d.database_id = @current_database_id
        AND
        (
             d.is_auto_create_stats_on = 0
          OR d.is_auto_update_stats_on = 0
        );

        /*
        The checks below have to open the database. Look again for a session
        that waits for exclusive use of it: one can arrive after the test above.
        */
        IF  @azure_sql_db = 0
        AND @can_read_file_io = 1
        BEGIN
            IF EXISTS
            (
                SELECT
                    1/0
                FROM #database_list AS dl
                WHERE dl.database_id = @current_database_id
                AND   dl.can_access = 1
            )
            AND EXISTS
            (
                SELECT
                    1/0
                FROM sys.dm_os_waiting_tasks AS dowt
                WHERE dowt.wait_type = N'LCK_M_X'
                AND   dowt.resource_description LIKE
                          N'databaselock subresource=FULL dbid=' +
                          CONVERT(nvarchar(11), @current_database_id) +
                          N' %'
            )
            BEGIN
                UPDATE
                    dl
                SET
                    dl.can_access = 0
                FROM #database_list AS dl
                WHERE dl.database_id = @current_database_id;

                INSERT INTO
                    #results
                (
                    check_id,
                    priority,
                    category,
                    finding,
                    database_name,
                    details
                )
                VALUES
                (
                    9994,
                    50, /* Informational: database skipped */
                    N'Errors',
                    N'Database Not Checked',
                    @current_database_name,
                    N'An ALTER DATABASE or DROP DATABASE is waiting for exclusive use of the database, so only its auto-shrink, auto-close, access mode, and statistics settings were checked. ' +
                    N'Run this again when that command is done.'
                );
            END;
        END;

        /* Stop here if the database cannot be opened */
        IF EXISTS
        (
            SELECT
                1/0
            FROM #database_list AS dl
            WHERE dl.database_id = @current_database_id
            AND   dl.can_access = 0
        )
        BEGIN
            FETCH NEXT
            FROM @database_cursor
            INTO
                @current_database_name,
                @current_database_id;

            CONTINUE;
        END;

        /* Check Query Store Status */
        INSERT INTO
            #results
        (
            check_id,
            priority,
            category,
            finding,
            database_name,
            details,
            url
        )
        SELECT
            check_id = 7006,
            priority = 50, /* Informational: missed opportunity */
            category = N'Database Configuration',
            finding = N'Query Store Not Enabled',
            database_name = d.name,
            details = N'Query Store is not enabled.'
                    + N' Consider enabling Query Store to track query performance'
                    + N' over time and identify regression issues.',
            url = N'https://erikdarling.com/sp_perfcheck/#QueryStore'
        FROM #databases AS d
        WHERE d.database_id = @current_database_id
        AND   d.is_query_store_on = 0
        /* Query Store cannot be enabled in a read-only database */
        AND   d.is_read_only = 0
        /* Query Store cannot be enabled in master or tempdb */
        AND   d.database_id NOT IN (1, 2)
        /* Skip this check for Azure SQL DB since Query Store is typically always enabled
           and Azure might be reporting is_query_store_on incorrectly */
        AND   @azure_sql_db = 0;

        /*
        A cached plan holds the id of the database it was compiled for. The id
        at the start of the statements below gives a database that was made
        again under its old name a new plan.
        */

        /* For Azure SQL DB, explicitly check Query Store status since is_query_store_on might be incorrect */
        IF  @azure_sql_db = 1
        AND NOT EXISTS
        (
            SELECT
                1/0
            FROM #databases AS d
            WHERE d.database_id = @current_database_id
            AND   d.is_read_only = 1
        )
        BEGIN
            BEGIN TRY
                SET @sql = N'
            /* database_id: ' + CONVERT(nvarchar(11), @current_database_id) + N' */
            SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

            SELECT
                check_id = 7006,
                priority = 50, /* Informational: missed opportunity */
                category = N''Database Configuration'',
                finding = N''Query Store Not Enabled'',
                database_name = @current_database_name,
                details = N''Query Store is not enabled.
                          Consider enabling Query Store to track query performance
                          over time and identify regression issues.'',
                url = N''https://erikdarling.com/sp_perfcheck/#QueryStore''
            FROM ' + QUOTENAME(@current_database_name) + N'.sys.database_query_store_options AS qso
            WHERE qso.actual_state = 0 /* OFF */;';

                IF @debug = 1
                BEGIN
                    PRINT @sql;
                END;

                INSERT INTO
                    #results
                (
                    check_id,
                    priority,
                    category,
                    finding,
                    database_name,
                    details,
                    url
                )
                EXECUTE sys.sp_executesql
                    @sql,
                  N'@current_database_name sysname',
                    @current_database_name;
            END TRY
            BEGIN CATCH
                /* Keep the failure in the results so the skipped check is not read as clean */
                INSERT INTO
                    #results
                (
                    check_id,
                    priority,
                    category,
                    finding,
                    database_name,
                    details
                )
                VALUES
                (
                    9993,
                    50, /* Informational: collection error */
                    N'Errors',
                    N'Database Check Failed',
                    @current_database_name,
                    N'The check that Query Store is enabled could not run: ' +
                    ERROR_MESSAGE()
                );

                IF @debug = 1
                BEGIN
                    SET @message =
                        N'Error checking if Query Store is enabled for ' +
                        @current_database_name +
                        N': ' +
                        ERROR_MESSAGE();

                    RAISERROR(N'%s', 0, 1, @message) WITH NOWAIT;
                END;
            END CATCH;
        END;

        /* Check for Query Store in problematic state */
        BEGIN TRY
            /* The nvarchar(max) start keeps text of over 4,000 characters whole */
            SET @sql = CONVERT(nvarchar(max), N'') + N'
            /* database_id: ' + CONVERT(nvarchar(11), @current_database_id) + N' */
            SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

            SELECT
                check_id = 7011,
                priority = 30, /* Medium: QS not working as intended */
                category = N''Database Configuration'',
                finding = N''Query Store State Mismatch'',
                database_name = @current_database_name,
                details =
                    ''Query Store desired state ('' +
                    qso.desired_state_desc +
                    '') does not match actual state ('' +
                    qso.actual_state_desc + '').'' +
                    /* readonly_reason is a set of bits, so more than one of these can apply */
                    CASE
                        WHEN qso.readonly_reason = 0
                        THEN N'' No specific reason identified.''
                        ELSE N''''
                    END +
                    CASE
                        WHEN qso.readonly_reason & 1 <> 0
                        THEN N'' Database is in read-only mode.''
                        ELSE N''''
                    END +
                    CASE
                        WHEN qso.readonly_reason & 2 <> 0
                        THEN N'' Database is in single user mode.''
                        ELSE N''''
                    END +
                    CASE
                        WHEN qso.readonly_reason & 4 <> 0
                        THEN N'' Database is in emergency mode.''
                        ELSE N''''
                    END +
                    CASE
                        WHEN qso.readonly_reason & 65536 <> 0
                        THEN N'' Query Store has reached maximum size: '' +
                             CONVERT(nvarchar(20), qso.current_storage_size_mb) +
                             N'' of '' +
                             CONVERT(nvarchar(20), qso.max_storage_size_mb) +
                             N'' MB.''
                        ELSE N''''
                    END +
                    CASE
                        WHEN qso.readonly_reason & 131072 <> 0
                        THEN N'' The number of different statements in Query Store has reached the internal memory limit.''
                        ELSE N''''
                    END +
                    CASE
                        WHEN qso.readonly_reason & 262144 <> 0
                        THEN N'' Size of in-memory items waiting to be persisted on disk has reached the internal memory limit.''
                        ELSE N''''
                    END +
                    CASE
                        WHEN qso.readonly_reason & 524288 <> 0
                        THEN N'' Database has reached disk size limit.''
                        ELSE N''''
                    END +
                    CASE
                        WHEN qso.readonly_reason & ~983055 <> 0
                        THEN N'' Unknown reason code: '' +
                             CONVERT(nvarchar(20), qso.readonly_reason & ~983055) +
                             N''.''
                        ELSE N''''
                    END,
                url = N''https://erikdarling.com/sp_perfcheck/#QueryStoreHealth''
            FROM ' + QUOTENAME(@current_database_name) + N'.sys.database_query_store_options AS qso
            WHERE qso.desired_state <> 0 /* Not intentionally OFF */
            AND   qso.readonly_reason & 8 = 0 /* Ignore AG secondaries */
            AND   NOT
            (
                qso.readonly_reason = 1
                AND qso.actual_state = 1
            ) /* Ignore a Query Store that is READ_ONLY only because its database is */
            AND   qso.desired_state <> qso.actual_state /* States don''t match */
            /*
            OFF(0), READ_ONLY(1), or ERROR(3) while the desired state is
            READ_WRITE. State 1 has to be in this list: a Query Store that
            auto-flips to READ_ONLY because it filled up (readonly_reason
            65536) is its most common failure mode, and omitting 1 means that
            case is never flagged. AG secondaries (readonly_reason bit 8) and
            intentional READ_ONLY (desired = actual) are already excluded by
            the predicates above.
            */
            AND   qso.actual_state IN (0, 1, 3);';

            IF @debug = 1
            BEGIN
                PRINT @sql;
            END;

            INSERT INTO
                #results
            (
                check_id,
                priority,
                category,
                finding,
                database_name,
                details,
                url
            )
            EXECUTE sys.sp_executesql
                @sql,
              N'@current_database_name sysname',
                @current_database_name;

            /* Check for Query Store with potentially problematic settings */
            SET @sql = N'
            /* database_id: ' + CONVERT(nvarchar(11), @current_database_id) + N' */
            SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

            SELECT
                check_id = 7012,
                priority = 40, /* Low: tuning recommendation */
                category = N''Database Configuration'',
                finding = N''Query Store Suboptimal Configuration'',
                database_name = @current_database_name,
                details =
                    /* One sentence for each problem, without the first space */
                    STUFF
                    (
                        CASE
                            WHEN qso.max_storage_size_mb < 1000
                            THEN N'' Query Store max size ('' +
                                 CONVERT(nvarchar(20), qso.max_storage_size_mb) +
                                 N'' MB) is less than 1 GB. This may be too small for production databases.''
                            ELSE N''''
                        END +
                        CASE
                            WHEN qso.query_capture_mode_desc = N''NONE''
                            THEN N'' Query Store capture mode is set to NONE. No new queries will be captured.''
                            ELSE N''''
                        END +
                        CASE
                            WHEN qso.size_based_cleanup_mode_desc = N''OFF''
                            THEN N'' Size-based cleanup is disabled. Query Store may fill up and become read-only.''
                            ELSE N''''
                        END +
                        CASE
                            WHEN qso.stale_query_threshold_days > 0
                            AND  qso.stale_query_threshold_days < 3
                            THEN N'' Stale query threshold is only '' +
                                 CONVERT(nvarchar(20), qso.stale_query_threshold_days) +
                                 N'' days. Short retention periods may lose historical performance data.''
                            ELSE N''''
                        END +
                        CASE
                            WHEN qso.max_plans_per_query > 0
                            AND  qso.max_plans_per_query < 10
                            THEN N'' Max plans per query is only '' +
                                 CONVERT(nvarchar(20), qso.max_plans_per_query) +
                                 N''. This may cause relevant plans to be purged prematurely.''
                            ELSE N''''
                        END,
                        1,
                        1,
                        N''''
                    ),
                url = N''https://erikdarling.com/sp_perfcheck/#QueryStoreHealth''
            FROM ' + QUOTENAME(@current_database_name) + N'.sys.database_query_store_options AS qso
            WHERE qso.actual_state = 2 /* Query Store is ON */
            AND
            (
                   qso.max_storage_size_mb < 1000
                OR qso.query_capture_mode_desc = N''NONE''
                OR qso.size_based_cleanup_mode_desc = N''OFF''
                OR (qso.stale_query_threshold_days > 0 AND qso.stale_query_threshold_days < 3) /* 0 turns time-based cleanup off */
                OR (qso.max_plans_per_query > 0 AND qso.max_plans_per_query < 10) /* 0 means no limit */
            );';

            IF @debug = 1
            BEGIN
                PRINT @sql;
            END;

            INSERT INTO
                #results
            (
                check_id,
                priority,
                category,
                finding,
                database_name,
                details,
                url
            )
            EXECUTE sys.sp_executesql
                @sql,
              N'@current_database_name sysname',
                @current_database_name;

            /* Check for non-default database scoped configurations */
            /* First check if the sys.database_scoped_configurations view exists */
            SET @sql = N'
            /* database_id: ' + CONVERT(nvarchar(11), @current_database_id) + N' */
            IF EXISTS
            (
                SELECT
                    1/0
                FROM ' +
                QUOTENAME(@current_database_name) +
                N'.sys.all_objects AS ao
                WHERE ao.name = N''database_scoped_configurations''
            )
            BEGIN
                /* Delete any existing values for this database */
                TRUNCATE TABLE
                    #database_scoped_configs;

                /* Insert default values as reference for comparison */
                INSERT INTO
                    #database_scoped_configs
                (
                    database_id,
                    database_name,
                    configuration_id,
                    name,
                    value,
                    value_for_secondary,
                    is_value_default
                )
                VALUES
                    (@current_database_id, @current_database_name, 1,  N''MAXDOP'', NULL, NULL, 1),
                    (@current_database_id, @current_database_name, 2,  N''LEGACY_CARDINALITY_ESTIMATION'', NULL, NULL, 1),
                    (@current_database_id, @current_database_name, 3,  N''PARAMETER_SNIFFING'', NULL, NULL, 1),
                    (@current_database_id, @current_database_name, 4,  N''QUERY_OPTIMIZER_HOTFIXES'', NULL, NULL, 1),
                    (@current_database_id, @current_database_name, 7,  N''INTERLEAVED_EXECUTION_TVF'', NULL, NULL, 1),
                    (@current_database_id, @current_database_name, 8,  N''BATCH_MODE_MEMORY_GRANT_FEEDBACK'', NULL, NULL, 1),
                    (@current_database_id, @current_database_name, 9,  N''BATCH_MODE_ADAPTIVE_JOINS'', NULL, NULL, 1),
                    (@current_database_id, @current_database_name, 10, N''TSQL_SCALAR_UDF_INLINING'', NULL, NULL, 1),
                    (@current_database_id, @current_database_name, 13, N''OPTIMIZE_FOR_AD_HOC_WORKLOADS'', NULL, NULL, 1),
                    (@current_database_id, @current_database_name, 16, N''ROW_MODE_MEMORY_GRANT_FEEDBACK'', NULL, NULL, 1),
                    (@current_database_id, @current_database_name, 17, N''ISOLATE_SECURITY_POLICY_CARDINALITY'', NULL, NULL, 1),
                    (@current_database_id, @current_database_name, 18, N''BATCH_MODE_ON_ROWSTORE'', NULL, NULL, 1),
                    (@current_database_id, @current_database_name, 19, N''DEFERRED_COMPILATION_TV'', NULL, NULL, 1),
                    (@current_database_id, @current_database_name, 20, N''ACCELERATED_PLAN_FORCING'', NULL, NULL, 1),
                    (@current_database_id, @current_database_name, 24, N''LAST_QUERY_PLAN_STATS'', NULL, NULL, 1),
                    (@current_database_id, @current_database_name, 27, N''EXEC_QUERY_STATS_FOR_SCALAR_FUNCTIONS'', NULL, NULL, 1),
                    (@current_database_id, @current_database_name, 28, N''PARAMETER_SENSITIVE_PLAN_OPTIMIZATION'', NULL, NULL, 1),
                    (@current_database_id, @current_database_name, 31, N''CE_FEEDBACK'', NULL, NULL, 1),
                    (@current_database_id, @current_database_name, 33, N''MEMORY_GRANT_FEEDBACK_PERSISTENCE'', NULL, NULL, 1),
                    (@current_database_id, @current_database_name, 34, N''MEMORY_GRANT_FEEDBACK_PERCENTILE_GRANT'', NULL, NULL, 1),
                    (@current_database_id, @current_database_name, 35, N''OPTIMIZED_PLAN_FORCING'', NULL, NULL, 1),
                    (@current_database_id, @current_database_name, 37, N''DOP_FEEDBACK'', NULL, NULL, 1),
                    (@current_database_id, @current_database_name, 39, N''FORCE_SHOWPLAN_RUNTIME_PARAMETER_COLLECTION'', NULL, NULL, 1),
                    /* SQL Server 2025 options, real configuration_ids from the catalog (17.0). */
                    (@current_database_id, @current_database_name, 42, N''OPTIMIZED_SP_EXECUTESQL'', NULL, NULL, 1),
                    (@current_database_id, @current_database_name, 44, N''FULLTEXT_INDEX_VERSION'', NULL, NULL, 1),
                    (@current_database_id, @current_database_name, 47, N''OPTIONAL_PARAMETER_OPTIMIZATION'', NULL, NULL, 1);

                /* Get actual non-default settings */
                INSERT INTO
                    #database_scoped_configs
                (
                    database_id,
                    database_name,
                    configuration_id,
                    name,
                    value,
                    value_for_secondary,
                    is_value_default
                )
                SELECT
                    @current_database_id,
                    @current_database_name,
                    sc.configuration_id,
                    sc.name,
                    sc.value,
                    sc.value_for_secondary,
                    CASE
                        /* If only the value for the secondary is changed, it differs from the primary value, which is the default */
                        WHEN CONVERT(nvarchar(128), sc.value_for_secondary) <> CONVERT(nvarchar(128), sc.value) THEN 0
                        WHEN sc.name = N''MAXDOP'' AND CONVERT(integer, sc.value) = 0 THEN 1
                        WHEN sc.name = N''LEGACY_CARDINALITY_ESTIMATION'' AND CONVERT(integer, sc.value) = 0 THEN 1
                        WHEN sc.name = N''PARAMETER_SNIFFING'' AND CONVERT(integer, sc.value) = 1 THEN 1
                        WHEN sc.name = N''QUERY_OPTIMIZER_HOTFIXES'' AND CONVERT(integer, sc.value) = 0 THEN 1
                        WHEN sc.name = N''INTERLEAVED_EXECUTION_TVF'' AND CONVERT(integer, sc.value) = 1 THEN 1
                        WHEN sc.name = N''BATCH_MODE_MEMORY_GRANT_FEEDBACK'' AND CONVERT(integer, sc.value) = 1 THEN 1
                        WHEN sc.name = N''BATCH_MODE_ADAPTIVE_JOINS'' AND CONVERT(integer, sc.value) = 1 THEN 1
                        WHEN sc.name = N''TSQL_SCALAR_UDF_INLINING'' AND CONVERT(integer, sc.value) = 1 THEN 1
                        WHEN sc.name = N''OPTIMIZE_FOR_AD_HOC_WORKLOADS'' AND CONVERT(integer, sc.value) = 0 THEN 1
                        WHEN sc.name = N''ROW_MODE_MEMORY_GRANT_FEEDBACK'' AND CONVERT(integer, sc.value) = 1 THEN 1
                        WHEN sc.name = N''ISOLATE_SECURITY_POLICY_CARDINALITY'' AND CONVERT(integer, sc.value) = 0 THEN 1
                        WHEN sc.name = N''BATCH_MODE_ON_ROWSTORE'' AND CONVERT(integer, sc.value) = 1 THEN 1
                        WHEN sc.name = N''DEFERRED_COMPILATION_TV'' AND CONVERT(integer, sc.value) = 1 THEN 1
                        WHEN sc.name = N''ACCELERATED_PLAN_FORCING'' AND CONVERT(integer, sc.value) = 1 THEN 1
                        WHEN sc.name = N''LAST_QUERY_PLAN_STATS'' AND CONVERT(integer, sc.value) = 0 THEN 1
                        WHEN sc.name = N''EXEC_QUERY_STATS_FOR_SCALAR_FUNCTIONS'' AND CONVERT(integer, sc.value) = 1 THEN 1
                        WHEN sc.name = N''PARAMETER_SENSITIVE_PLAN_OPTIMIZATION'' AND CONVERT(integer, sc.value) = 1 THEN 1
                        WHEN sc.name = N''CE_FEEDBACK'' AND CONVERT(integer, sc.value) = 1 THEN 1
                        WHEN sc.name = N''MEMORY_GRANT_FEEDBACK_PERSISTENCE'' AND CONVERT(integer, sc.value) = 1 THEN 1
                        WHEN sc.name = N''MEMORY_GRANT_FEEDBACK_PERCENTILE_GRANT'' AND CONVERT(integer, sc.value) = 1 THEN 1
                        WHEN sc.name = N''OPTIMIZED_PLAN_FORCING'' AND CONVERT(integer, sc.value) = 1 THEN 1
                        /* DOP_FEEDBACK defaults to 0 through SQL Server 2022 and to 1 in 2025+, Azure SQL DB, and Managed Instance with the always-up-to-date update policy (ProductUpdateType = Continuous); inject that default so it is not flagged there. */
                        WHEN sc.name = N''DOP_FEEDBACK'' AND CONVERT(integer, sc.value) = ' + CASE
                            WHEN @product_version_major >= 17
                            OR   @azure_sql_db = 1
                            OR  (@azure_managed_instance = 1 AND CONVERT(nvarchar(128), SERVERPROPERTY(N'ProductUpdateType')) = N'Continuous')
                            THEN N'1'
                            ELSE N'0'
                        END + N' THEN 1
                        WHEN sc.name = N''FORCE_SHOWPLAN_RUNTIME_PARAMETER_COLLECTION'' AND CONVERT(integer, sc.value) = 0 THEN 1
                        /* SQL Server 2025 options. PREVIEW_FEATURES defaults to 0 and is not evaluated here. These three defaults match the live 2025 catalog (0, 2, 1). */
                        WHEN sc.name = N''OPTIMIZED_SP_EXECUTESQL'' AND CONVERT(integer, sc.value) = 0 THEN 1
                        WHEN sc.name = N''FULLTEXT_INDEX_VERSION'' AND CONVERT(integer, sc.value) = 2 THEN 1
                        WHEN sc.name = N''OPTIONAL_PARAMETER_OPTIMIZATION'' AND CONVERT(integer, sc.value) = 1 THEN 1
                        ELSE 0 /* Non-default */
                    END
                FROM ' + QUOTENAME(@current_database_name) + N'.sys.database_scoped_configurations AS sc
                WHERE sc.configuration_id IN
                      (
                        1, 2, 3, 4, 7, 8, 9,
                        10, 13, 16, 17, 18, 19, 20, 24,
                        27, 28, 31, 33, 34, 35, 37, 39,
                        /*
                        SQL Server 2025 options, using the real
                        configuration_ids from the catalog. 42, 44, and 47
                        are the three the CASE above actually evaluates.
                        40 and 41 do not belong here: they are
                        READABLE_SECONDARY_TEMPORARY_STATS_AUTO_CREATE and
                        _UPDATE, which the CASE has no entry for, so pulling
                        them flags every 2025 database non-default even at
                        their default of 1. 43 does not exist.
                        */
                        42, 44, 47
                      );
            END;';

            IF @debug = 1
            BEGIN
                SELECT
                    dsc.*
                FROM #database_scoped_configs AS dsc
                ORDER BY
                    dsc.database_id,
                    dsc.configuration_id;

                PRINT @current_database_id;
                PRINT @current_database_name;
                PRINT REPLICATE('=', 64);
                PRINT SUBSTRING(@sql,    1, 4000);
                PRINT SUBSTRING(@sql, 4001, 4000);
            END;

            EXECUTE sys.sp_executesql
                @sql,
              N'@current_database_id integer,
                @current_database_name sysname',
                @current_database_id,
                @current_database_name;

                /* Add results for non-default configurations */
                INSERT INTO
                    #results
                (
                    check_id,
                    priority,
                    category,
                    finding,
                    database_name,
                    object_name,
                    details,
                    url
                )
                SELECT
                    check_id = 7020,
                    priority = 50, /* Informational: non-default config */
                    category = N'Database Configuration',
                    finding = N'Non-Default Database Scoped Configuration',
                    database_name = dsc.database_name,
                    object_name = dsc.name,
                    details =
                        N'Database uses non-default setting for ' +
                        dsc.name +
                        N': ' +
                        ISNULL(CONVERT(nvarchar(100), dsc.value), N'NULL') +
                        CASE
                            WHEN dsc.value_for_secondary IS NOT NULL
                            THEN N' (Secondary: ' +
                                 CONVERT(nvarchar(100), dsc.value_for_secondary) +
                                 N')'
                            ELSE N''
                        END +
                        N'. ',
                    url = N'https://erikdarling.com/sp_perfcheck/#DSC'
                FROM #database_scoped_configs AS dsc
                WHERE dsc.database_id = @current_database_id
                AND   dsc.is_value_default = 0;
        END TRY
        BEGIN CATCH
            /* Keep the failure in the results so the skipped check is not read as clean */
            INSERT INTO
                #results
            (
                check_id,
                priority,
                category,
                finding,
                database_name,
                details
            )
            VALUES
            (
                9993,
                50, /* Informational: collection error */
                N'Errors',
                N'Database Check Failed',
                @current_database_name,
                N'The database configuration check could not run: ' +
                ERROR_MESSAGE()
            );

            IF @debug = 1
            BEGIN
                SET @message =
                    N'Error checking database configuration for ' +
                    @current_database_name +
                    N': ' +
                    ERROR_MESSAGE();

                RAISERROR(N'%s', 0, 1, @message) WITH NOWAIT;
            END;
        END CATCH;

        /* Check transaction durability */
        INSERT INTO
            #results
        (
            check_id,
            priority,
            category,
            finding,
            database_name,
            object_name,
            details,
            url
        )
        SELECT
            check_id = 7008,
            priority = 30, /* Medium: data loss risk on crash */
            category = N'Database Configuration',
            finding = N'Delayed Durability',
            database_name = d.name,
            object_name = d.delayed_durability_desc,
            details =
                N'Database uses ' +
                d.delayed_durability_desc +
                N' durability mode. This can improve performance but increases the risk of data loss during a server failure.',
            url = N'https://erikdarling.com/sp_perfcheck/#TransactionDurability'
        FROM #databases AS d
        WHERE d.database_id = @current_database_id
        AND   d.delayed_durability_desc <> N'DISABLED';

        /*
        Check if the database has accelerated database recovery disabled
        with SI/RCSI enabled.

        Gated on the column actually existing. Accelerated Database
        Recovery arrived in SQL Server 2019; on 2016 and 2017 the
        is_accelerated_database_recovery_on column does not exist, so the
        #databases builder hardcodes it to 0 for every database. The gate is
        what keeps the "= 0" predicate below from being trivially true on
        those versions, where the check would recommend enabling a feature
        they do not have for every database running snapshot isolation or
        RCSI.
        */
        IF @has_is_accelerated_database_recovery = 1
        BEGIN
            INSERT INTO
                #results
            (
                check_id,
                priority,
                category,
                finding,
                database_name,
                details,
                url
            )
            SELECT
                check_id = 7009,
                priority = 40, /* Low: recommendation */
                category = N'Database Configuration',
                finding = N'Accelerated Database Recovery Not Enabled With Snapshot Isolation',
                database_name = d.name,
                details =
                    N'Database has Snapshot Isolation or RCSI enabled but Accelerated Database Recovery (ADR) is disabled. ' +
                    N'ADR can significantly improve performance with these isolation levels by reducing version store cleanup overhead.',
                url = N'https://erikdarling.com/sp_perfcheck/#ADR'
            FROM #databases AS d
            WHERE d.database_id = @current_database_id
            AND   d.database_id > 4 /* Snapshot isolation is on in master and msdb by default */
            AND   d.name <> N'rdsadmin' /* Amazon RDS manages this one */
            AND   d.is_read_only = 0 /* A read-only database always shows snapshot isolation as ON */
            AND   d.is_accelerated_database_recovery_on = 0
            AND
            (
                  d.snapshot_isolation_state_desc = N'ON'
               OR d.is_read_committed_snapshot_on = 1
            );
        END;

        /* Check if ledger is enabled */
        INSERT INTO
            #results
        (
            check_id,
            priority,
            category,
            finding,
            database_name,
            details,
            url
        )
        SELECT
            check_id = 7010,
            priority = 50, /* Informational */
            category = N'Database Configuration',
            finding = N'Ledger Feature Enabled',
            database_name = d.name,
            details =
                N'Database has the ledger feature enabled, which adds blockchain-like capabilities
                 but may impact performance due to additional overhead for maintaining cryptographic verification.',
            url = N'https://erikdarling.com/sp_perfcheck/#Ledger'
        FROM #databases AS d
        WHERE d.database_id = @current_database_id
        AND   d.is_ledger_on = 1;

        /* Check for database file growth settings */
        BEGIN TRY
            /* Check for percentage growth settings on data files */
            SET @sql = N'
            SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

            SELECT
                check_id = 7101,
                priority = 40, /* Low: best practice */
                category = N''Database Files'',
                finding = N''Percentage Auto-Growth Setting on Data File'',
                database_name = @current_database_name,
                object_name = mf.name,
                details =
                    ''Database data file is using percentage growth setting ('' +
                    CONVERT(nvarchar(20), mf.growth) +
                    ''%). Current file size is '' +
                    CONVERT(nvarchar(20), CONVERT(decimal(18, 2), mf.size * 8.0 / 1024 / 1024)) +
                    '' GB. This can lead to increasingly larger growth events as the file grows,
                    potentially causing larger file sizes than intended. Even with instant file initialization enabled,
                    consider using a fixed size instead for more predictable growth.'',
                url = N''https://erikdarling.com/sp_perfcheck/#DataFileGrowth''
            FROM ' + QUOTENAME(@current_database_name) + N'.sys.database_files AS mf
            WHERE mf.is_percent_growth = 1
            AND   mf.growth > 0 /* 0 means auto-growth is off */
            AND   mf.type_desc = N''ROWS'';';

            IF @debug = 1
            BEGIN
                PRINT @sql;
            END;

            INSERT INTO
                #results
            (
                check_id,
                priority,
                category,
                finding,
                database_name,
                object_name,
                details,
                url
            )
            EXECUTE sys.sp_executesql
                @sql,
              N'@current_database_name sysname',
                @current_database_name;

            /* Check for percentage growth settings on log files */
            SET @sql = N'
            SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

            SELECT
                check_id = 7102,
                priority = 30, /* Medium: log file percent growth */
                category = N''Database Files'',
                finding = N''Percentage Auto-Growth Setting on Log File'',
                database_name = @current_database_name,
                object_name = mf.name,
                details =
                    ''Transaction log file is using percentage growth setting ('' +
                    CONVERT(nvarchar(20), mf.growth) +
                    ''%). Current file size is '' +
                    CONVERT(nvarchar(20), CONVERT(decimal(18, 2), mf.size * 8.0 / 1024 / 1024)) +
                    '' GB. This can lead to increasingly larger growth events and significant stalls
                    as log files must be zeroed out during auto-growth operations.
                    Always use fixed size growth for log files.'',
                url = N''https://erikdarling.com/sp_perfcheck/#LogFileGrowth''
            FROM ' + QUOTENAME(@current_database_name) + N'.sys.database_files AS mf
            WHERE mf.is_percent_growth = 1
            AND   mf.growth > 0 /* 0 means auto-growth is off */
            AND   mf.type_desc = N''LOG'';';

            IF @debug = 1
            BEGIN
                PRINT @sql;
            END;

            INSERT INTO
                #results
            (
                check_id,
                priority,
                category,
                finding,
                database_name,
                object_name,
                details,
                url
            )
            EXECUTE sys.sp_executesql
                @sql,
              N'@current_database_name sysname',
                @current_database_name;

            /* Check for non-optimal log growth increments in SQL Server 2022, Azure SQL DB, or Azure MI */
            IF @product_version_major >= 16
            OR @azure_sql_db = 1
            OR @azure_managed_instance = 1
            BEGIN
                SET @sql = N'
                SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

                SELECT
                    check_id = 7103,
                    priority = 40, /* Low: best practice for SQL 2022+ */
                    category = N''Database Files'',
                    finding = N''Non-Optimal Log File Growth Increment'',
                    database_name = @current_database_name,
                    object_name = mf.name,
                    details =
                        CASE
                            WHEN mf.growth = 0
                            THEN ''Transaction log file has auto-growth turned off. If the log fills and no other log file can grow, writes fail with error 9002. '' +
                                 ''If that is not deliberate, use a fixed growth increment of 64 MB.''
                            ELSE ''Transaction log file is using a growth increment of '' +
                                 CONVERT(nvarchar(20), CONVERT(decimal(18, 2), mf.growth * 8.0 / 1024)) + '' MB. '' +
                                 ''On SQL Server 2022, Azure SQL DB, or Azure MI, log growths of up to 64 MB can use instant file initialization; larger growths are zeroed out first. '' +
                                 ''Consider changing the growth increment to 64 MB for improved performance.''
                        END,
                    url = N''https://erikdarling.com/sp_perfcheck/#LogGrowthSize''
                FROM ' + QUOTENAME(@current_database_name) + N'.sys.database_files AS mf
                WHERE mf.type_desc = N''LOG''
                AND
                (
                     mf.growth = 0 /* auto-growth off, also when it was set as 0 percent */
                  OR
                  (
                      mf.is_percent_growth = 0
                      AND mf.growth * 8.0 / 1024 > 64 /* too large for instant file initialization */
                  )
                );';

                IF @debug = 1
                BEGIN
                    PRINT @sql;
                END;

                INSERT INTO
                    #results
                (
                    check_id,
                    priority,
                    category,
                    finding,
                    database_name,
                    object_name,
                    details,
                    url
                )
                EXECUTE sys.sp_executesql
                    @sql,
                  N'@current_database_name sysname',
                    @current_database_name;
            END;

            /* Check for very large fixed growth settings (>10GB) */
            SET @sql = N'
            SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

            SELECT
                check_id = 7104,
                priority = 40, /* Low: very large growth increment */
                category = N''Database Files'',
                finding = N''Extremely Large Auto-Growth Setting'',
                database_name = @current_database_name,
                object_name = mf.name,
                details =
                    ''Database file is using a very large fixed growth increment of '' +
                    CONVERT(nvarchar(20),
                    CONVERT(decimal(18, 2), mf.growth *
                    CONVERT(decimal(18, 2), 8.0) /
                    CONVERT(decimal(18, 2), 1024.0) /
                    CONVERT(decimal(18, 2), 1024.0))) +
                    '' GB. Very large growth increments can lead to excessive space allocation. '' +
                    CASE
                        WHEN mf.type_desc = N''ROWS''
                        THEN N''Even with instant file initialization, consider using smaller increments for more controlled growth.''
                        WHEN mf.type_desc = N''LOG''
                        THEN N''This can cause significant stalls as log files must be zeroed out during growth operations.''
                    END,
                url = N''https://erikdarling.com/sp_perfcheck/#LargeGrowth''
            FROM ' + QUOTENAME(@current_database_name) + N'.sys.database_files AS mf
            WHERE mf.is_percent_growth = 0
            AND   mf.type_desc IN (N''ROWS'', N''LOG'')
            AND   mf.growth * CONVERT(decimal(18, 2), 8.0) /
                  CONVERT(decimal(18, 2), 1024.0) /
                  CONVERT(decimal(18, 2), 1024.0) > 10.0; /* Growth > 10GB */';

            IF @debug = 1
            BEGIN
                PRINT @sql;
            END;

            INSERT INTO
                #results
            (
                check_id,
                priority,
                category,
                finding,
                database_name,
                object_name,
                details,
                url
            )
            EXECUTE sys.sp_executesql
                @sql,
              N'@current_database_name sysname',
                @current_database_name;
        END TRY
        BEGIN CATCH
            /* Keep the failure in the results so the skipped check is not read as clean */
            INSERT INTO
                #results
            (
                check_id,
                priority,
                category,
                finding,
                database_name,
                details
            )
            VALUES
            (
                9993,
                50, /* Informational: collection error */
                N'Errors',
                N'Database Check Failed',
                @current_database_name,
                N'The database file growth settings check could not run: ' +
                ERROR_MESSAGE()
            );

            IF @debug = 1
            BEGIN
                SET @message =
                    N'Error checking database file growth settings for ' +
                    @current_database_name +
                    N': ' +
                    ERROR_MESSAGE();

                RAISERROR(N'%s', 0, 1, @message) WITH NOWAIT;
            END;
        END CATCH;

        FETCH NEXT
        FROM @database_cursor
        INTO
            @current_database_name,
            @current_database_id;
    END;

    /* Add scan time footer to server info */
    INSERT INTO
        #server_info
    (
        info_type,
        value
    )
    VALUES
        (N'Run Date', CONVERT(varchar(25), @start_time, 121));

    /*
    Return Server Info First
    */
    SELECT
        [Server Information] =
            si.info_type,
        [Details] =
            si.value
    FROM #server_info AS si
    ORDER BY
        si.id;

    /*
    Return Performance Check Results
    */
    SELECT
        r.check_id,
        r.priority,
        priority_label =
            CASE r.priority
                WHEN 10 THEN N'Critical'
                WHEN 20 THEN N'High'
                WHEN 30 THEN N'Medium'
                WHEN 40 THEN N'Low'
                WHEN 50 THEN N'Informational'
                ELSE N'Unknown'
            END,
        r.category,
        r.finding,
        r.database_name,
        r.object_name,
        r.details,
        r.url
    FROM #results AS r
    ORDER BY
        r.priority,
        r.category,
        r.finding,
        r.database_name,
        r.check_id;
    END TRY
    BEGIN CATCH
        /*
        No ROLLBACK. This procedure only reads diagnostics and builds a result
        set - it opens no transaction of its own, so a ROLLBACK here could only
        unwind the CALLER's transaction on an internal error, destroying work it
        had no part in. That is the standard error-handling template misapplied
        to a read-only procedure.
        */
        THROW;
    END CATCH;
END;
GO
