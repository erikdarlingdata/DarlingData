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
██╗███╗   ██╗██████╗ ███████╗██╗  ██╗
██║████╗  ██║██╔══██╗██╔════╝╚██╗██╔╝
██║██╔██╗ ██║██║  ██║█████╗   ╚███╔╝
██║██║╚██╗██║██║  ██║██╔══╝   ██╔██╗
██║██║ ╚████║██████╔╝███████╗██╔╝ ██╗
╚═╝╚═╝  ╚═══╝╚═════╝ ╚══════╝╚═╝  ╚═╝

 ██████╗██╗     ███████╗ █████╗ ███╗   ██╗██╗   ██╗██████╗
██╔════╝██║     ██╔════╝██╔══██╗████╗  ██║██║   ██║██╔══██╗
██║     ██║     █████╗  ███████║██╔██╗ ██║██║   ██║██████╔╝
██║     ██║     ██╔══╝  ██╔══██║██║╚██╗██║██║   ██║██╔═══╝
╚██████╗███████╗███████╗██║  ██║██║ ╚████║╚██████╔╝██║
 ╚═════╝╚══════╝╚══════╝╚═╝  ╚═╝╚═╝  ╚═══╝ ╚═════╝ ╚═╝


Copyright 2027 Darling Data, LLC
https://www.erikdarling.com/

For usage and licensing details, run:
EXECUTE sp_IndexCleanup
    @help = 1;

For working through errors:
EXECUTE sp_IndexCleanup
    @debug = 1;

For support, head over to GitHub:
https://code.erikdarling.com

*/


IF OBJECT_ID('dbo.sp_IndexCleanup', 'P') IS NULL
BEGIN
    EXECUTE ('CREATE PROCEDURE dbo.sp_IndexCleanup AS RETURN 138;');
END;
GO

ALTER PROCEDURE
    dbo.sp_IndexCleanup
(
    @database_name sysname = NULL, /*focus on a single database*/
    @schema_name sysname = NULL, /*use when focusing on a single table/view, or to a single schema with no table name*/
    @table_name sysname = NULL, /*use when focusing on a single table or view*/
    @min_reads bigint = 0, /*only dedupe indexes with a minimum number of reads; an index clears by meeting this or @min_writes*/
    @min_writes bigint = 0, /*only dedupe indexes with a minimum number of writes; an index clears by meeting this or @min_reads*/
    @min_size_gb decimal(10,2) = 0, /*only look at tables with a minimum size*/
    @min_rows bigint = 0, /*only look at indexes with a minimum number of rows*/
    @dedupe_only bit = 'false', /*only perform deduplication, don't mark unused indexes for removal*/
    @scripts_only bit = 'false', /*return only the script result set: no summary report and no additional findings result sets*/
    @get_all_databases bit = 'false', /*looks for all accessible user databases and returns combined results*/
    @include_databases nvarchar(max) = NULL, /*comma-separated list of databases to include (only when @get_all_databases = 1)*/
    @exclude_databases nvarchar(max) = NULL, /*comma-separated list of databases to exclude (only when @get_all_databases = 1)*/
    @sort_order varchar(20) = 'default', /*controls final result ordering: default (script type first) or object (cluster rows for the same index; Key Subset disables sort under their replacement)*/
    @help bit = 'false', /*learn about the procedure and parameters*/
    @debug bit = 'false', /*print dynamic sql, show temp table contents*/
    @version varchar(20) = NULL OUTPUT, /*script version number*/
    @version_date datetime = NULL OUTPUT /*script version date*/
)
WITH RECOMPILE
AS
BEGIN
SET NOCOUNT ON;
BEGIN TRY
    SELECT
        @version = '3.0',
        @version_date = '20270101';

    IF
    /* Check SQL Server 2012+ for FORMAT and CONCAT functions */
    (
        CONVERT
        (
            integer,
            SERVERPROPERTY('EngineEdition')
        ) NOT IN (5, 8) /* Not Azure SQL DB or Managed Instance */
    AND CONVERT
        (
            integer,
            SUBSTRING
            (
                CONVERT
                (
                    varchar(20),
                    SERVERPROPERTY('ProductVersion')
                ),
                1,
                2
            )
        ) < 11) /* Pre-2012 */
    BEGIN
        RAISERROR('This procedure requires SQL Server 2012 (11.0) or later due to the use of FORMAT and CONCAT functions.', 11, 1);
        RETURN;
    END;

    /*
    Default the bit parameters when a caller passes NULL — an
    uninitialized bit variable, most often. Every downstream test is
    "= 0" or "= 1", and NULL satisfies neither.

    This has to run HERE, ahead of every consumer, and @dedupe_only is
    why. The low-uptime guard below both READS and WRITES it:

        IF @uptime_days <= 7 AND @dedupe_only = 0 SET @dedupe_only = 1;

    With NULL, "@dedupe_only = 0" is UNKNOWN, so that safety guard never
    fires — and defaulting the parameter any later means the procedure
    goes on to recommend dropping unused indexes based on a few days of
    usage stats, with the protection silently skipped. @help and @debug
    are consumed just below too, so a late default would be dead code
    for them.
    */
    SELECT
        @get_all_databases = ISNULL(@get_all_databases, 0),
        @dedupe_only = ISNULL(@dedupe_only, 0),
        @scripts_only = ISNULL(@scripts_only, 0),
        @debug = ISNULL(@debug, 0),
        @help = ISNULL(@help, 0);

    /*
    Help section, for help.
    Will become more helpful when out of beta.
    */
    IF @help = 1
    BEGIN
        SELECT
            help = N'hello, i am sp_IndexCleanup'
          UNION ALL
        SELECT
            help = N'this is a script to help clean up unused and duplicate indexes.'
          UNION ALL
        SELECT
            help = N'it will also help you add page compression to uncompressed indexes.'
          UNION ALL
        SELECT
            help = N'the merge, compression and rebuild scripts it writes set fillfactor = 100 on purpose, whatever the index''s own fill factor was. the original_index_definition column shows the index''s own options.'
          UNION ALL
        SELECT
            help = N'always validate all changes against a non-production environment!'
          UNION ALL
        SELECT
            help = N'please test carefully.'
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
                    WHEN N'@database_name' THEN 'the name of the database you wish to analyze'
                    WHEN N'@schema_name' THEN 'limits analysis to tables in the specified schema when used without @table_name'
                    WHEN N'@table_name' THEN 'the table or view name to filter indexes by, requires @schema_name if not dbo'
                    WHEN N'@min_reads' THEN 'minimum reads for an index to be deduped; applied per table AND per index, and an index clears by meeting this or @min_writes. Does not affect unused-index detection or compression'
                    WHEN N'@min_writes' THEN 'minimum writes for an index to be deduped; applied per table AND per index, and an index clears by meeting this or @min_reads. Does not affect unused-index detection or compression'
                    WHEN N'@min_size_gb' THEN 'minimum size in GB for a table to be analyzed; the size is the whole table, all of its indexes together'
                    WHEN N'@min_rows' THEN 'minimum number of rows for a table to be analyzed'
                    WHEN N'@dedupe_only' THEN 'only perform index deduplication, do not mark unused indexes for removal'
                    WHEN N'@scripts_only' THEN 'return only the script result set. Skips the summary report and every additional findings result set (UDF references, filtered indexes missing columns, databases with no qualifying objects), so the procedure always returns exactly one result set'
                    WHEN N'@get_all_databases' THEN 'set to 1 to analyze all accessible user databases. Not supported on Azure SQL Database: it raises an error, so pass @database_name instead'
                    WHEN N'@include_databases' THEN 'comma-separated list of databases to include when @get_all_databases = 1'
                    WHEN N'@exclude_databases' THEN 'comma-separated list of databases to exclude when @get_all_databases = 1'
                    WHEN N'@sort_order' THEN 'controls final result ordering: default groups by script type within each database, object groups all rows for the same index together (Key Subset disables sort under their replacement index)'
                    WHEN N'@help' THEN 'displays this help information'
                    WHEN N'@debug' THEN 'prints debug information during execution'
                    WHEN N'@version' THEN 'returns the version number of the procedure'
                    WHEN N'@version_date' THEN 'returns the date this version was released'
                    ELSE NULL
                END,
            valid_inputs =
                CASE
                    ap.name
                    WHEN N'@database_name' THEN 'the name of a database you care about indexes in'
                    WHEN N'@schema_name' THEN 'schema name or NULL for all schemas'
                    WHEN N'@table_name' THEN 'table (or view) name or NULL for all tables'
                    WHEN N'@min_reads' THEN 'any positive integer or 0'
                    WHEN N'@min_writes' THEN 'any positive integer or 0'
                    WHEN N'@min_size_gb' THEN 'any positive decimal or 0'
                    WHEN N'@min_rows' THEN 'any positive integer or 0'
                    WHEN N'@dedupe_only' THEN '0 or 1 - only perform index deduplication, do not mark unused indexes for removal'
                    WHEN N'@scripts_only' THEN '0 or 1 - return only the script result set, for automated collection'
                    WHEN N'@get_all_databases' THEN '0 or 1'
                    WHEN N'@include_databases' THEN 'comma-separated list of database names'
                    WHEN N'@exclude_databases' THEN 'comma-separated list of database names'
                    WHEN N'@sort_order' THEN 'default or object'
                    WHEN N'@help' THEN '0 or 1'
                    WHEN N'@debug' THEN '0 or 1'
                    WHEN N'@version' THEN 'OUTPUT parameter'
                    WHEN N'@version_date' THEN 'OUTPUT parameter'
                    ELSE NULL
                END,
            defaults =
                CASE
                    ap.name
                    WHEN N'@database_name' THEN 'NULL'
                    WHEN N'@schema_name' THEN 'NULL'
                    WHEN N'@table_name' THEN 'NULL'
                    WHEN N'@min_reads' THEN '0'
                    WHEN N'@min_writes' THEN '0'
                    WHEN N'@min_size_gb' THEN '0'
                    WHEN N'@min_rows' THEN '0'
                    WHEN N'@dedupe_only' THEN 'false'
                    WHEN N'@scripts_only' THEN 'false'
                    WHEN N'@get_all_databases' THEN 'false'
                    WHEN N'@include_databases' THEN 'NULL'
                    WHEN N'@exclude_databases' THEN 'NULL'
                    WHEN N'@sort_order' THEN 'default'
                    WHEN N'@help' THEN 'false'
                    WHEN N'@debug' THEN 'false'
                    WHEN N'@version' THEN 'NULL'
                    WHEN N'@version_date' THEN 'NULL'
                    ELSE NULL
                END
        FROM sys.all_parameters AS ap
        JOIN sys.all_objects AS o
          ON ap.object_id = o.object_id
        JOIN sys.types AS t
          ON  ap.system_type_id = t.system_type_id
          AND ap.user_type_id = t.user_type_id
        WHERE o.name = N'sp_IndexCleanup'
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
    Validate @sort_order
    */
    SET @sort_order = LOWER(LTRIM(RTRIM(ISNULL(@sort_order, N'default'))));

    IF @sort_order NOT IN (N'default', N'object')
    BEGIN
        RAISERROR(N'@sort_order must be either ''default'' or ''object''.', 16, 1);
        RETURN;
    END;

    IF @debug = 1
    BEGIN
        RAISERROR('Declaring variables', 0, 0) WITH NOWAIT;
    END;

    DECLARE
        /*general script variables*/
        @sql nvarchar(max) = N'',
        @object_id integer = NULL,
        @memory_optimized_table bit = 0,
        @full_object_name nvarchar(768) = NULL,
        @uptime_warning bit = 0, /* Will set after @uptime_days is calculated */
        /*print variables*/
        @online bit =
            CASE
                WHEN
                    CONVERT
                    (
                        integer,
                        SERVERPROPERTY('EngineEdition')
                    ) IN (3, 5, 8)
                THEN 'true' /* Enterprise, Azure SQL DB, Managed Instance */
                ELSE 'false'
            END,
        /*
        SQL Server 2016 and 2017 cannot rebuild a rowstore index online on a table that
        has a clustered columnstore index (Msg 35352). 2019 and later can. Azure
        SQL DB and Managed Instance report a 12.x version, so only a boxed
        server at major version 13 or 14 is held back.
        */
        @cci_blocks_online_rebuild bit =
            CASE
                WHEN
                    CONVERT
                    (
                        integer,
                        SERVERPROPERTY('EngineEdition')
                    ) NOT IN (5, 8)
                    AND CONVERT
                        (
                            integer,
                            SUBSTRING
                            (
                                CONVERT
                                (
                                    varchar(20),
                                    SERVERPROPERTY('ProductVersion')
                                ),
                                1,
                                2
                            )
                        ) IN (13, 14)
                THEN 1
                ELSE 0
            END,
        /* Compression variables */
        @can_compress bit =
            CASE
                WHEN
                    CONVERT
                    (
                        integer,
                        SERVERPROPERTY('EngineEdition')
                    ) IN (3, 5, 8)
                    OR
                    (
                      CONVERT
                      (
                          integer,
                          SERVERPROPERTY('EngineEdition')
                      ) IN (2, 4)
                      AND CONVERT
                          (
                              integer,
                              SUBSTRING
                              (
                                  CONVERT
                                  (
                                      varchar(20),
                                      SERVERPROPERTY('ProductVersion')
                                  ),
                                  1,
                                  2
                              )
                          ) >= 13
                    )
                THEN 1
                ELSE 0
            END,
        /* OPTIMIZE_FOR_SEQUENTIAL_KEY variables (SQL 2019+, Azure SQL DB, and Managed Instance) */
        @supports_optimize_for_sequential_key bit =
            CASE
                /* Azure SQL DB or Managed Instance */
                WHEN CONVERT(integer, SERVERPROPERTY('EngineEdition')) IN (5, 8)
                THEN 1
                /* SQL Server 2019+ (Enterprise, Standard, Web, or Express) */
                WHEN CONVERT(integer, SERVERPROPERTY('EngineEdition')) IN (2, 3, 4)
                     AND CONVERT
                         (
                             integer,
                             SUBSTRING
                             (
                                 CONVERT
                                 (
                                     varchar(20),
                                     SERVERPROPERTY('ProductVersion')
                                 ),
                                 1,
                                 2
                             )
                         ) >= 15
                THEN 1
                ELSE 0
            END,
        /* Temporal tables support (SQL 2016+, Azure SQL DB, and Managed Instance) */
        @supports_temporal_tables bit =
            CASE
                /* Azure SQL DB or Managed Instance */
                WHEN CONVERT(integer, SERVERPROPERTY('EngineEdition')) IN (5, 8)
                THEN 1
                /* SQL Server 2016+ */
                WHEN CONVERT
                     (
                         integer,
                         SUBSTRING
                         (
                             CONVERT
                             (
                                 varchar(20),
                                 SERVERPROPERTY('ProductVersion')
                             ),
                             1,
                             2
                         )
                     ) >= 13
                THEN 1
                ELSE 0
            END,
        /* sys.columns.graph_type (SQL 2017+, Azure SQL DB, and Managed Instance) */
        @supports_graph_tables bit =
            CASE
                /* Azure SQL DB or Managed Instance */
                WHEN CONVERT(integer, SERVERPROPERTY('EngineEdition')) IN (5, 8)
                THEN 1
                /* SQL Server 2017+ */
                WHEN CONVERT
                     (
                         integer,
                         SUBSTRING
                         (
                             CONVERT
                             (
                                 varchar(20),
                                 SERVERPROPERTY('ProductVersion')
                             ),
                             1,
                             2
                         )
                     ) >= 14
                THEN 1
                ELSE 0
            END,
        /* sys.stats.is_incremental (SQL 2014+, Azure SQL DB, and Managed Instance) */
        @supports_incremental_statistics bit =
            CASE
                /* Azure SQL DB or Managed Instance */
                WHEN CONVERT(integer, SERVERPROPERTY('EngineEdition')) IN (5, 8)
                THEN 1
                /* SQL Server 2014+ */
                WHEN CONVERT
                     (
                         integer,
                         SUBSTRING
                         (
                             CONVERT
                             (
                                 varchar(20),
                                 SERVERPROPERTY('ProductVersion')
                             ),
                             1,
                             2
                         )
                     ) >= 12
                THEN 1
                ELSE 0
            END,
        @is_azure_sql_db bit =
            CASE
                WHEN CONVERT
                     (
                         integer,
                         SERVERPROPERTY('EngineEdition')
                     ) = 5
                THEN 1
                ELSE 0
            END,
        /* Availability group metadata is only worth asking for where an AG can exist, and never on Azure SQL DB */
        @is_hadr_enabled bit =
            CASE
                WHEN CONVERT
                     (
                         integer,
                         SERVERPROPERTY('IsHadrEnabled')
                     ) = 1
                AND  CONVERT
                     (
                         integer,
                         SERVERPROPERTY('EngineEdition')
                     ) <> 5
                THEN 1
                ELSE 0
            END,
        /* Why an availability group secondary was skipped, and what to do about it */
        @read_intent_reason nvarchar(100) = N'Read-intent-only secondary, reconnect with ApplicationIntent=ReadOnly',
        @non_readable_reason nvarchar(100) = N'Non-readable secondary, use the primary or a readable secondary',
        /*
        Whole days, from seconds. DATEDIFF(DAY, ...) counts midnights, so
        16 hours of uptime that crossed midnight would count as 1 day, and
        the 7 and 14 day limits below would pass up to a day too early.
        */
        @uptime_days nvarchar(10) =
        (
            SELECT
                DATEDIFF
                (
                    SECOND,
                    osi.sqlserver_start_time,
                    SYSDATETIME()
                ) / 86400
            FROM sys.dm_os_sys_info AS osi
        ),
        @database_cursor CURSOR,
        @usage_window_days integer = 0, /* This database's usage window, set per database before Rule 1 */
        @usage_since_server_start bit = 0,
        @oldest_recorded_use datetime = NULL, /* Oldest last_user_* of the current database */
        @usage_maybe_emptied bit = 0,
        @target_executesql nvarchar(400) = N'',
        @skip_unused_rule bit = 0,
        @udf_detection_available bit = 1, /* 0 when the caller cannot SELECT sys.sql_expression_dependencies in the current database */
        @udf_apply nvarchar(max) = N'', /* The UDF-detection OUTER APPLY (or its NULL-returning stand-in) for the current database */
        @current_database_name sysname,
        @current_database_id integer,
        @error_msg nvarchar(2048),
        @conflict_list nvarchar(max) = N'',
        @rc bigint;

    /* Set uptime warning flag after @uptime_days is calculated */
    SELECT
        @uptime_warning =
            CASE
                WHEN CONVERT(integer, @uptime_days) < 14
                THEN 1
                ELSE 0
            END;

    /* Auto-enable dedupe_only mode if server uptime is low */
    IF CONVERT(integer, @uptime_days) <= 7 AND @dedupe_only = 0
    BEGIN
        IF @debug = 1
        BEGIN
            RAISERROR('Server uptime is less than 7 days. Automatically enabling @dedupe_only mode.', 0, 1) WITH NOWAIT;
        END;

        SET @dedupe_only = 1;
    END;

    /*
    Initial checks for object validity
    */
    IF @debug = 1
    BEGIN
        RAISERROR('Checking parameters...', 0, 0) WITH NOWAIT;
    END;

    IF  @schema_name IS NULL
    AND @table_name IS NOT NULL
    BEGIN
        IF @debug = 1
        BEGIN
            RAISERROR('Parameter @schema_name cannot be NULL when specifying a table, defaulting to dbo', 10, 1) WITH NOWAIT;
        END;

        SET @schema_name = N'dbo';
    END;

    IF @min_reads < 0
    OR @min_reads IS NULL
    BEGIN
        IF @debug = 1
        BEGIN
            RAISERROR('Parameter @min_reads cannot be NULL or negative. Setting to 0.', 10, 1) WITH NOWAIT;
        END;

        SET @min_reads = 0;
    END;

    IF @min_writes < 0
    OR @min_writes IS NULL
    BEGIN
        IF @debug = 1
        BEGIN
            RAISERROR('Parameter @min_writes cannot be NULL or negative. Setting to 0.', 10, 1) WITH NOWAIT;
        END;

        SET @min_writes = 0;
    END;

    IF @min_size_gb < 0
    OR @min_size_gb IS NULL
    BEGIN
        IF @debug = 1
        BEGIN
            RAISERROR('Parameter @min_size_gb cannot be NULL or negative. Setting to 0.', 10, 1) WITH NOWAIT;
        END;

        SET @min_size_gb = 0;
    END;

    IF @min_rows < 0
    OR @min_rows IS NULL
    BEGIN
        IF @debug = 1
        BEGIN
            RAISERROR('Parameter @min_rows cannot be NULL or negative. Setting to 0.', 10, 1) WITH NOWAIT;
        END;

        SET @min_rows = 0;
    END;

    /*
    Temp tables!
    */

    IF @debug = 1
    BEGIN
        RAISERROR('Creating temp tables', 0, 0) WITH NOWAIT;
    END;

    CREATE TABLE
        #filtered_objects
    (
        database_id integer NOT NULL,
        database_name sysname NOT NULL,
        schema_id integer NOT NULL,
        schema_name sysname NOT NULL,
        object_id integer NOT NULL,
        table_name sysname NOT NULL,
        index_id integer NOT NULL,
        index_name sysname NOT NULL,
        /* sys.indexes.type, so a script can tell a table whose base is a clustered columnstore index (5) */
        index_type tinyint NOT NULL,
        can_compress bit NOT NULL
    );

    CREATE CLUSTERED INDEX
        filtered_objects
    ON #filtered_objects
        (database_id, schema_id, object_id, index_id);

    CREATE TABLE
        #operational_stats
    (
        database_id integer NOT NULL,
        database_name sysname NOT NULL,
        schema_id integer NOT NULL,
        schema_name sysname NOT NULL,
        object_id integer NOT NULL,
        table_name sysname NOT NULL,
        index_id integer NOT NULL,
        index_name sysname NOT NULL,
        range_scan_count bigint NULL,
        singleton_lookup_count bigint NULL,
        forwarded_fetch_count bigint NULL,
        lob_fetch_in_pages bigint NULL,
        row_overflow_fetch_in_pages bigint NULL,
        leaf_insert_count bigint NULL,
        leaf_update_count bigint NULL,
        leaf_delete_count bigint NULL,
        leaf_ghost_count bigint NULL,
        nonleaf_insert_count bigint NULL,
        nonleaf_update_count bigint NULL,
        nonleaf_delete_count bigint NULL,
        leaf_allocation_count bigint NULL,
        nonleaf_allocation_count bigint NULL,
        row_lock_count bigint NULL,
        row_lock_wait_count bigint NULL,
        row_lock_wait_in_ms bigint NULL,
        page_lock_count bigint NULL,
        page_lock_wait_count bigint NULL,
        page_lock_wait_in_ms bigint NULL,
        index_lock_promotion_attempt_count bigint NULL,
        index_lock_promotion_count bigint NULL,
        page_latch_wait_count bigint NULL,
        page_latch_wait_in_ms bigint NULL,
        tree_page_latch_wait_count bigint NULL,
        tree_page_latch_wait_in_ms bigint NULL,
        page_io_latch_wait_count bigint NULL,
        page_io_latch_wait_in_ms bigint NULL,
        page_compression_attempt_count bigint NULL,
        page_compression_success_count bigint NULL,
        /* Hash column for optimized matching */
        index_hash AS
            CONVERT
            (
                varbinary(32),
                HASHBYTES
                (
                    'SHA2_256',
                    CONVERT(varbinary(8), database_id) +
                    CONVERT(varbinary(8), object_id) +
                    CONVERT(varbinary(8), index_id)
                )
            ) PERSISTED
        PRIMARY KEY CLUSTERED
            (database_id, schema_id, object_id, index_id)
    );

    /* Rows per table, heaps and clustered columnstore included, for the row counts */
    CREATE TABLE
        #table_rows
    (
        object_id integer NOT NULL,
        table_rows bigint NOT NULL
    );

    CREATE TABLE
        #partition_stats
    (
        database_id integer NOT NULL,
        database_name sysname NOT NULL,
        schema_id integer NOT NULL,
        schema_name sysname NOT NULL,
        object_id integer NOT NULL,
        table_name sysname NOT NULL,
        index_id integer NOT NULL,
        index_name sysname NULL,
        partition_id bigint NOT NULL,
        partition_number integer NOT NULL,
        total_rows bigint NULL,
        total_space_gb decimal(38, 4) NULL, /* Using 4 decimal places for GB to maintain precision */
        reserved_lob_gb decimal(38, 4) NULL, /* Using 4 decimal places for GB to maintain precision */
        reserved_row_overflow_gb decimal(38, 4) NULL, /* Using 4 decimal places for GB to maintain precision */
        data_compression_desc nvarchar(60) NULL,
        built_on sysname NULL,
        partition_function_name sysname NULL,
        partition_columns nvarchar(max),
        /* The index's own fill factor and pad_index setting, as sys.indexes holds them */
        fill_factor integer NULL,
        is_padded bit NULL,
        /* The WITH (...) options of the index as it was, built once per index and repeated on each partition row */
        index_options nvarchar(max) NULL,
        on_read_only_filegroup bit NOT NULL DEFAULT 0,
        /* Hash column for optimized matching */
        index_hash AS
            CONVERT
            (
                varbinary(32),
                HASHBYTES
                (
                    'SHA2_256',
                    CONVERT(varbinary(8), database_id) +
                    CONVERT(varbinary(8), object_id) +
                    CONVERT(varbinary(8), index_id)
                )
            ) PERSISTED
        PRIMARY KEY CLUSTERED
            (database_id, schema_id, object_id, index_id, partition_id)
    );

    /*
    One size and row count per index: #partition_stats rolled up across its
    partitions, built once per database and joined wherever a result needs it.
    */
    CREATE TABLE
        #partition_rollup
    (
        database_id integer NOT NULL,
        object_id integer NOT NULL,
        index_id integer NOT NULL,
        index_hash varbinary(32) NOT NULL,
        total_rows bigint NULL,
        total_space_gb decimal(38, 4) NULL, /* Using 4 decimal places for GB to maintain precision */
        compressible_space_gb decimal(38, 4) NULL, /* In-row pages of uncompressed partitions */
        PRIMARY KEY CLUSTERED
            (database_id, object_id, index_id)
    );

    CREATE TABLE
        #index_details
    (
        database_id integer NOT NULL,
        database_name sysname NOT NULL,
        schema_id integer NOT NULL,
        schema_name sysname NOT NULL,
        object_id integer NOT NULL,
        table_name sysname NOT NULL,
        index_id integer NOT NULL,
        index_name sysname NULL,
        column_name sysname NOT NULL,
        column_id integer NOT NULL,
        column_bytes integer NOT NULL, /* Fixed-length bytes, 0 for a variable-length column */
        is_primary_key bit NULL,
        is_unique bit NULL,
        is_unique_constraint bit NULL,
        is_indexed_view integer NOT NULL,
        is_foreign_key bit NULL,
        is_foreign_key_reference bit NULL,
        /*
        Whether a foreign key is BACKED BY this index, which is
        sys.foreign_keys.key_index_id and not a property of any column.
        is_foreign_key_reference above says only that some foreign key points at
        this column, so it cannot tell which of two indexes on that column the
        key actually depends on. ALTER INDEX ... DISABLE against the backing
        index disables the foreign key too, and only prints a warning, so every
        rule that picks a loser has to leave this index alone.
        */
        is_foreign_key_backing bit NULL,
        key_ordinal tinyint NOT NULL,
        index_column_id integer NOT NULL,
        is_descending_key bit NOT NULL,
        is_included_column bit NULL,
        filter_definition nvarchar(max) NULL,
        is_max_length integer NOT NULL,
        optimize_for_sequential_key bit NOT NULL,
        /*
        Index options that CREATE INDEX ... WITH (DROP_EXISTING = ON) resets to
        OFF unless the WITH list names them again: sys.indexes.ignore_dup_key and
        the no_recompute flag of the statistics sys.stats keeps for the index
        (stats_id = index_id). Every script that rebuilds through DROP_EXISTING has
        to carry them, or a duplicate insert that used to be skipped with a warning
        starts failing with error 2601, and statistics someone froze on purpose
        start updating on their own again.
        */
        ignore_dup_key bit NOT NULL,
        no_recompute bit NOT NULL,
        /*
        Three more that DROP_EXISTING resets: ALLOW_PAGE_LOCKS and ALLOW_ROW_LOCKS
        go back to ON, and STATISTICS_INCREMENTAL (sys.stats.is_incremental) goes
        back to OFF.
        */
        allow_page_locks bit NOT NULL,
        allow_row_locks bit NOT NULL,
        is_incremental bit NOT NULL,
        user_seeks bigint NOT NULL,
        user_scans bigint NOT NULL,
        user_lookups bigint NOT NULL,
        user_updates bigint NOT NULL,
        last_user_seek datetime NULL,
        last_user_scan datetime NULL,
        last_user_lookup datetime NULL,
        last_user_update datetime NULL,
        is_eligible_for_dedupe bit NOT NULL,
        /* Hash columns for optimized matching */
        index_hash AS
            CONVERT
            (
                varbinary(32),
                HASHBYTES
                (
                    'SHA2_256',
                    CONVERT(varbinary(8), CONVERT(integer, database_id)) +
                    CONVERT(varbinary(8), CONVERT(integer, object_id)) +
                    CONVERT(varbinary(8), CONVERT(integer, index_id))
                )
            ) PERSISTED,
        column_position_hash AS
            CONVERT
            (
                varbinary(32),
                HASHBYTES
                (
                    'SHA2_256',
                    CONVERT(varbinary(8), database_id) +
                    CONVERT(varbinary(8), object_id) +
                    CONVERT(varbinary(max), column_name) +
                    CONVERT(varbinary(8), key_ordinal)
                )
            ) PERSISTED,
        scope_hash AS
            CONVERT
            (
                varbinary(32),
                HASHBYTES
                (
                    'SHA2_256',
                    CONVERT(varbinary(8), database_id) +
                    CONVERT(varbinary(8), object_id)
                )
            ) PERSISTED
        PRIMARY KEY CLUSTERED
            (database_id, schema_id, object_id, index_id, column_id)
    );

    CREATE TABLE
        #index_analysis
    (
        database_id integer NOT NULL,
        database_name sysname NOT NULL,
        schema_id integer NOT NULL,
        schema_name sysname NOT NULL,
        object_id integer NOT NULL,
        table_name sysname NOT NULL,
        index_id integer NOT NULL,
        index_name sysname NOT NULL,
        is_unique bit NULL,
        key_columns nvarchar(max) NULL,
        included_columns nvarchar(max) NULL,
        filter_definition nvarchar(max) NULL,
        filter_search_text nvarchar(max) NULL, /* filter_definition without its string literals */
        /* Query plan for original CREATE INDEX statement */
        original_index_definition nvarchar(max) NULL,
        /*
        Consolidation rule that matched (e.g., Key Duplicate, Key Subset, etc)
        For exact duplicates, use one of: Exact Duplicate, Reverse Duplicate, or Equal Except For Filter
        */
        consolidation_rule nvarchar(256) NULL,
        /*
        Action to take (e.g., DISABLE, MERGE INCLUDES, KEEP)
        If NULL, no action to be taken
        */
        action nvarchar(100) NULL,
        /* Target index to merge with or use instead of this one */
        target_index_name sysname NULL,
        /* When this is a target, the index which points to it as a supersedes in consolidation */
        superseded_by nvarchar(4000) NULL,
        /*
        Whether this index cleared @min_reads / @min_writes on its own. Defaults
        to 1 and only drops to 0 when a caller sets a floor and this index misses
        it. Also drops to 0 for a graph-column index and a full-text KEY INDEX,
        which the dedupe rules must not rewrite or disable. The dedupe rules
        ignore anything marked 0; Rule 1 and compression analysis deliberately
        do not look at it, since an index can be too cold to be worth deduping
        while still being worth reporting as unused or worth compressing.
        */
        meets_usage_floor bit NOT NULL DEFAULT 1,
        /* Priority score from 0-1 to determine which index to keep (higher is better) */
        index_priority decimal(10,6) NULL,
        /* Hash columns for optimized matching */
        scope_hash AS
            CONVERT
            (
                varbinary(32),
                HASHBYTES
                (
                    'SHA2_256',
                    CONVERT(varbinary(8), database_id) +
                    CONVERT(varbinary(8), object_id)
                )
            ) PERSISTED,
        exact_match_hash AS
            CONVERT
            (
                varbinary(32),
                HASHBYTES
                (
                    'SHA2_256',
                    ISNULL(key_columns, N'') + N'|' +
                    ISNULL(included_columns, N'') + N'|' +
                    ISNULL(filter_definition, N'')
                )
            ) PERSISTED,
        key_filter_hash AS
            CONVERT
            (
                varbinary(32),
                HASHBYTES
                (
                    'SHA2_256',
                    ISNULL(key_columns, N'') + N'|' +
                    ISNULL(filter_definition, N'')
                )
            ) PERSISTED,
        index_hash AS
            CONVERT
            (
                varbinary(32),
                HASHBYTES
                (
                    'SHA2_256',
                    CONVERT(varbinary(8), database_id) +
                    CONVERT(varbinary(8), object_id) +
                    CONVERT(varbinary(8), index_id)
                )
            ) PERSISTED
    );

    CREATE CLUSTERED INDEX
        index_analysis
    ON #index_analysis
        (database_id, schema_id, object_id, index_id);

    /*
    Nonclustered indexes on hash columns for optimized matching.
    These support faster joins in consolidation rules by reducing
    multi-column comparisons to single hash comparisons.
    */
    CREATE INDEX
        scope_hash
    ON #index_analysis
        (scope_hash)
    INCLUDE
        (index_name);

    CREATE INDEX
        exact_match_hash
    ON #index_analysis
        (exact_match_hash);

    CREATE INDEX
        key_filter_hash
    ON #index_analysis
        (key_filter_hash);

    /*
    Nonclustered indexes on #index_details hash columns.
    These support faster correlation in EXISTS clauses by reducing
    multi-column comparisons to single hash comparisons.
    */
    CREATE INDEX
        index_hash
    ON #index_details
        (index_hash);

    CREATE INDEX
        column_position_hash
    ON #index_details
        (column_position_hash);

    CREATE INDEX
        scope_hash
    ON #index_details
        (scope_hash);

    /* Merged indexes whose row would be too wide */
    CREATE TABLE
        #wide_merges
    (
        scope_hash varbinary(32) NOT NULL,
        index_name sysname NOT NULL,
        row_too_wide bit NOT NULL /* 0 = too wide for page compression only */
    );

    CREATE TABLE
        #compression_eligibility
    (
        database_id integer NOT NULL,
        database_name sysname NOT NULL,
        schema_id integer NOT NULL,
        schema_name sysname NOT NULL,
        object_id integer NOT NULL,
        table_name sysname NOT NULL,
        index_id integer NOT NULL,
        index_name sysname NOT NULL,
        can_compress bit NOT NULL,
        reason nvarchar(200) NULL,
        read_only_filegroup bit NOT NULL DEFAULT 0, /* Only its writable partitions get compression scripts */
        /* Hash column for optimized matching */
        index_hash AS
            CONVERT
            (
                varbinary(32),
                HASHBYTES
                (
                    'SHA2_256',
                    CONVERT(varbinary(8), database_id) +
                    CONVERT(varbinary(8), object_id) +
                    CONVERT(varbinary(8), index_id)
                )
            ) PERSISTED
        PRIMARY KEY CLUSTERED
            (database_id, schema_id, object_id, index_id, can_compress)
    );

    /*
    The indexes the foreign key guard took a DISABLE away from.

    Written by the guard and read by its reporting insert, so the report can
    tell the two kinds of kept index apart. An index a foreign key is backed by
    can also be the legitimate WINNER of a dedupe pair, with its duplicate
    disabled as normal; saying "kept because of a foreign key" there would claim
    the guard did something it never did. Only the rows the guard changed are in
    here.

    Accumulates across databases like #index_analysis does, which needs no
    per-database filter of its own: index_hash is built from database_id,
    object_id and index_id, so a row cannot match an index in another database.
    */
    CREATE TABLE
        #foreign_key_kept
    (
        index_hash varbinary(32) NOT NULL PRIMARY KEY CLUSTERED
    );

    /*
    What Rule 7.5 overwrote when it promoted an index to MAKE UNIQUE: the rule,
    action and target the index held just before. A row whose action was DISABLE
    and whose target was a winner means a loser has been taken away from that
    winner, so the winner is unwound with the winners the foreign key guard
    leaves behind. Every row Rule 7.5 promotes is written here and the reader
    filters on the previous action, because an OUTPUT clause cannot.

    Accumulates across databases like #foreign_key_kept does. The reader matches
    on database_id and object_id, so a row cannot match an index in another
    database.
    */
    CREATE TABLE
        #promoted_losers
    (
        database_id integer NOT NULL,
        object_id integer NOT NULL,
        previous_action nvarchar(100) NULL,
        previous_rule nvarchar(256) NULL,
        previous_target sysname NULL
    );

    /*
    The keepers that have to take over IGNORE_DUP_KEY from a structure the scripts
    remove, and the loser each one takes it from (#916).

    A pair is only ever in here because the keeper won for a reason that outranks
    IGNORE_DUP_KEY, which today means a foreign key is backed by it, or because the
    rule that settled the pair does not read index_priority at all - Rule 7 always
    keeps the nonclustered index and drops the constraint. Where the IGNORE_DUP_KEY
    structure wins its own pair on the term above, nothing needs carrying: the one
    that stays is already the one that skips.

    Separate from #index_analysis because two later blocks read it - the WITH list
    of a rebuilt keeper and the script for one that is not rebuilt - and an EXISTS
    written twice is two places to get it wrong. index_hash is built from
    database_id, object_id and index_id, so this accumulates across databases
    without a filter of its own.
    */
    CREATE TABLE
        #ignore_dup_key_carried
    (
        index_hash varbinary(32) NOT NULL PRIMARY KEY CLUSTERED,
        loser_index_name sysname NOT NULL,
        /*
        ALTER INDEX ... SET (IGNORE_DUP_KEY = ON) is REFUSED against the index that
        backs a unique constraint: measured on SQL Server 2022 CU27, error 1979,
        "Cannot use index option ignore_dup_key to alter index '...' as it enforces
        a primary or unique constraint". So a constraint keeper cannot be given the
        option after the fact, and no script may be written for one.

        No shape reaches that today, and the term above is why: a constraint keeper
        only arises in Rule 7.5b, which pairs two constraints, and there the one
        with IGNORE_DUP_KEY outranks the strict one (450 against 50 plus whatever
        usage it has, which caps at 400). The only term that could lift a strict
        constraint over it is the foreign key one, and the rules exclude a column a
        foreign key references from that pairing anyway - tested, a pair of unique
        constraints on a referenced column reaches no dedupe rule and gets only a
        compression row.

        Carried as a column rather than trusted to stay unreachable, because it is
        the ordering of two magic numbers that makes it so, and the cost of being
        wrong is a generated script that fails. The filter is one predicate.
        */
        keeper_is_unique_constraint bit NOT NULL
    );

    CREATE TABLE
        #index_cleanup_results
    (
        result_type varchar(100) NOT NULL,
        sort_order integer NOT NULL,
        database_name nvarchar(max) NULL,
        schema_name nvarchar(max) NULL,
        table_name sysname NULL,
        index_name sysname NULL,
        script_type nvarchar(60) NULL, /* Type of script (e.g., MERGE SCRIPT, DISABLE SCRIPT, etc.) */
        consolidation_rule nvarchar(256) NULL, /* Reason for action (e.g., Exact Duplicate, Key Subset) */
        target_index_name sysname NULL, /* If this index is a duplicate, indicates which index is the preferred one */
        superseded_info nvarchar(4000) NULL, /* If this is a kept index, indicates which indexes it supersedes */
        additional_info nvarchar(max) NULL, /* Additional information about the action */
        original_index_definition nvarchar(max) NULL, /* Original statement to create the index */
        index_size_gb decimal(38, 4) NULL, /* Size of the index in GB */
        index_rows bigint NULL, /* Number of rows in the index */
        index_reads bigint NULL, /* Total reads (seeks + scans + lookups) */
        index_writes bigint NULL, /* Total writes */
        partition_number integer NULL, /* Set only on per-partition compression rows, which share everything else */
        script nvarchar(max) NULL /* Script to execute the action */
    );

    CREATE TABLE
        #key_duplicate_dedupe
    (
        database_id integer NOT NULL,
        object_id integer NOT NULL,
        database_name sysname NOT NULL,
        schema_name sysname NOT NULL,
        table_name sysname NOT NULL,
        base_key_columns nvarchar(max) NULL,
        filter_definition nvarchar(max) NULL,
        winning_index_name sysname NULL,
        /* Hash columns for optimized matching */
        scope_hash AS
            CONVERT
            (
                varbinary(32),
                HASHBYTES
                (
                    'SHA2_256',
                    CONVERT(varbinary(8), database_id) +
                    CONVERT(varbinary(8), object_id)
                )
            ) PERSISTED,
        key_filter_hash AS
            CONVERT
            (
                varbinary(32),
                HASHBYTES
                (
                    'SHA2_256',
                    ISNULL(base_key_columns, N'') + N'|' +
                    ISNULL(filter_definition, N'')
                )
            ) PERSISTED
    );

    CREATE TABLE
        #include_subset_dedupe
    (
        database_id integer NOT NULL,
        object_id integer NOT NULL,
        subset_index_name sysname NULL,
        superset_index_name sysname NULL,
        subset_included_columns nvarchar(max) NULL,
        superset_included_columns nvarchar(max) NULL,
        /* Hash column for optimized matching */
        scope_hash AS
            CONVERT
            (
                varbinary(32),
                HASHBYTES
                (
                    'SHA2_256',
                    CONVERT(varbinary(8), database_id) +
                    CONVERT(varbinary(8), object_id)
                )
            ) PERSISTED
    );

    /* Create a new temp table for detailed reporting statistics */
    CREATE TABLE
        #index_reporting_stats
    (
        summary_level varchar(20) NOT NULL, /* 'DATABASE', 'TABLE', 'INDEX', 'SUMMARY' */
        database_name sysname NULL,
        schema_name sysname NULL,
        table_name sysname NULL,
        index_name sysname NULL,
        server_uptime_days integer NULL,
        uptime_warning bit NULL,
        usage_since datetime2(0) NULL, /* DATABASE rows only */
        usage_since_reason nvarchar(500) NULL, /* DATABASE rows only */
        tables_analyzed integer NULL,
        index_count integer NULL,
        total_size_gb decimal(38, 4) NULL,
        total_rows bigint NULL,
        unused_indexes integer NULL,
        unused_size_gb decimal(38, 4) NULL,
        indexes_to_disable integer NULL,
        indexes_to_merge integer NULL,
        compressable_indexes integer NULL,
        avg_indexes_per_table decimal(10, 2) NULL,
        space_saved_gb decimal(10, 4) NULL,
        compression_min_savings_gb decimal(10, 4) NULL,
        compression_max_savings_gb decimal(10, 4) NULL,
        total_min_savings_gb decimal(10, 4) NULL,
        total_max_savings_gb decimal(10, 4) NULL,
        /* Index usage metrics */
        total_reads bigint NULL,
        total_writes bigint NULL,
        user_seeks bigint NULL,
        user_scans bigint NULL,
        user_lookups bigint NULL,
        user_updates bigint NULL,
        /* Operational stats */
        range_scan_count bigint NULL,
        singleton_lookup_count bigint NULL,
        /* Lock stats */
        row_lock_count bigint NULL,
        row_lock_wait_count bigint NULL,
        row_lock_wait_in_ms bigint NULL,
        page_lock_count bigint NULL,
        page_lock_wait_count bigint NULL,
        page_lock_wait_in_ms bigint NULL,
        /* Latch stats */
        page_latch_wait_count bigint NULL,
        page_latch_wait_in_ms bigint NULL,
        page_io_latch_wait_count bigint NULL,
        page_io_latch_wait_in_ms bigint NULL,
        /* Misc stats */
        forwarded_fetch_count bigint NULL,
        leaf_insert_count bigint NULL,
        leaf_update_count bigint NULL,
        leaf_delete_count bigint NULL
    );

    /* Create temp tables for database filtering */
    CREATE TABLE
        #include_databases
    (
        database_name sysname NOT NULL PRIMARY KEY CLUSTERED
    );

    CREATE TABLE
        #exclude_databases
    (
        database_name sysname NOT NULL PRIMARY KEY CLUSTERED
    );

    CREATE TABLE
        #databases
    (
        database_name sysname NOT NULL PRIMARY KEY CLUSTERED,
        database_id integer NOT NULL,
        /* Each database's own usage window, filled in once #databases is populated */
        usage_since datetime2(0) NULL,
        usage_since_reason nvarchar(500) NULL,
        usage_window_days integer NULL, /* Whole days, for the 7 and 14 day limits */
        usage_rate_days decimal(38, 2) NULL, /* Divisor for the per-day columns, never less than 1 */
        skip_unused_rule bit NULL,
        memory_optimized_object bit NULL /* @table_name is a memory-optimized table here */
    );

    /*
    Last restore of each database being analyzed, from msdb.dbo.restorehistory.
    Empty where that table is unavailable (Azure SQL DB, no permission).
    */
    CREATE TABLE
        #database_restores
    (
        database_name sysname NOT NULL PRIMARY KEY CLUSTERED,
        last_restore_date datetime NOT NULL
    );

    /*
    Databases analyzed here that are availability group primaries with at least
    one readable secondary. Reads on a secondary are not counted in this
    replica's index usage stats.
    */
    CREATE TABLE
        #ag_primary_readable_databases
    (
        database_name sysname NOT NULL PRIMARY KEY CLUSTERED
    );

    /*
    Databases analyzed here that are availability group databases on a replica
    that is not the primary. This replica's index usage stats only describe
    reads on this replica, so the unused index rule is skipped for them.
    */
    CREATE TABLE
        #ag_non_primary_databases
    (
        database_name sysname NOT NULL PRIMARY KEY CLUSTERED
    );

    CREATE TABLE
        #requested_but_skipped_databases
    (
        database_name sysname NOT NULL PRIMARY KEY CLUSTERED,
        reason nvarchar(100) NOT NULL
    );

    /*
    Databases where UDF detection was skipped because the caller cannot SELECT
    sys.sql_expression_dependencies there. contains_udf is NULL for their rows.
    */
    CREATE TABLE
        #udf_detection_skipped
    (
        database_name sysname NOT NULL PRIMARY KEY CLUSTERED
    );

    /*
    Databases on this replica that are availability group secondaries the current
    session cannot open, with how the local replica treats connections to its
    secondary role (READ_ONLY or NO). Empty unless the lookup below finds some.
    */
    CREATE TABLE
        #ag_secondary_databases
    (
        database_name sysname NOT NULL PRIMARY KEY CLUSTERED,
        secondary_role_allow_connections nvarchar(60) NOT NULL
    );

    CREATE TABLE
        #computed_columns_analysis
    (
        database_id integer NOT NULL,
        database_name sysname NOT NULL,
        schema_id integer NOT NULL,
        schema_name sysname NOT NULL,
        object_id integer NOT NULL,
        table_name sysname NOT NULL,
        column_id integer NOT NULL,
        column_name sysname NOT NULL,
        definition nvarchar(max) NULL,
        contains_udf bit NULL, /* NULL = not checked: caller cannot SELECT sys.sql_expression_dependencies */
        udf_names nvarchar(max) NULL,
        PRIMARY KEY CLUSTERED
            (database_id, schema_id, object_id, column_id)
    );

    CREATE TABLE
        #check_constraints_analysis
    (
        database_id integer NOT NULL,
        database_name sysname NOT NULL,
        schema_id integer NOT NULL,
        schema_name sysname NOT NULL,
        object_id integer NOT NULL,
        table_name sysname NOT NULL,
        constraint_id integer NOT NULL,
        constraint_name sysname NOT NULL,
        definition nvarchar(max) NULL,
        contains_udf bit NULL, /* NULL = not checked: caller cannot SELECT sys.sql_expression_dependencies */
        udf_names nvarchar(max) NULL,
        PRIMARY KEY CLUSTERED
            (database_id, schema_id, object_id, constraint_id)
    );

    CREATE TABLE
        #filtered_index_columns_analysis
    (
        database_id integer NOT NULL,
        database_name sysname NOT NULL,
        schema_id integer NOT NULL,
        schema_name sysname NOT NULL,
        object_id integer NOT NULL,
        table_name sysname NOT NULL,
        index_id integer NOT NULL,
        index_name sysname NULL,
        filter_definition nvarchar(max) NULL,
        missing_included_columns nvarchar(max) NULL,
        should_include_filter_columns bit NOT NULL,
        /* Built inside the database loop, while that database's #index_details and the rest are loaded */
        create_index_script nvarchar(max) NULL
    );

    CREATE CLUSTERED INDEX
        c
    ON #filtered_index_columns_analysis
        (database_id, schema_id, object_id, index_id);

    CREATE TABLE
        #merged_includes
    (
        scope_hash varbinary(32) NOT NULL,
        index_name sysname NOT NULL,
        key_columns nvarchar(max) NOT NULL,
        merged_includes nvarchar(max) NULL,
        PRIMARY KEY (scope_hash, index_name)
    );

    /* Parse @include_databases comma-separated list */
    IF  @get_all_databases = 1
    AND @include_databases IS NOT NULL
    BEGIN
        INSERT INTO
            #include_databases
        WITH
            (TABLOCK)
        (
            database_name
        )
        SELECT DISTINCT
            database_name =
                LTRIM(RTRIM(c.value(N'(./text())[1]', N'sysname')))
        FROM
        (
            SELECT
                x = CONVERT
                    (
                        xml,
                        N'<i>' +
                        REPLACE
                        (
                            /*
                            Escape the XML metacharacters before splicing
                            the list into a document. A database name is a
                            delimited identifier, so [Sales & Marketing] is
                            legal, and an unescaped & < or > made the
                            concatenated string malformed XML — CONVERT
                            threw 9411 and killed the whole run. The
                            ampersand MUST be escaped first: doing < first
                            would produce &lt;, whose & would then be
                            escaped again into &amp;lt;. .value() decodes
                            the entities on the way back out, so the real
                            name comes through intact.
                            */
                            REPLACE
                            (
                                REPLACE
                                (
                                    REPLACE
                                    (
                                        @include_databases,
                                        N'&',
                                        N'&amp;'
                                    ),
                                    N'<',
                                    N'&lt;'
                                ),
                                N'>',
                                N'&gt;'
                            ),
                            N',',
                            N'</i><i>'
                        ) +
                        N'</i>'
                    )
        ) AS a
        CROSS APPLY x.nodes(N'//i') AS t(c)
        WHERE LTRIM(RTRIM(c.value(N'(./text())[1]', N'sysname'))) <> N''
        OPTION(RECOMPILE);

        IF @debug = 1
        BEGIN
            SELECT
                table_name = '#include_databases',
                id.*
            FROM #include_databases AS id
            OPTION(RECOMPILE);
        END;
    END;

    /* Parse @exclude_databases comma-separated list */
    IF  @get_all_databases = 1
    AND @exclude_databases IS NOT NULL
    BEGIN
        INSERT INTO
            #exclude_databases
        WITH
            (TABLOCK)
        (
            database_name
        )
        SELECT DISTINCT
            database_name =
                LTRIM(RTRIM(c.value(N'(./text())[1]', N'sysname')))
        FROM
        (
            SELECT
                x = CONVERT
                    (
                        xml,
                        N'<i>' +
                        REPLACE
                        (
                            /*
                            Escape the XML metacharacters before splicing
                            the list into a document. A database name is a
                            delimited identifier, so [Sales & Marketing] is
                            legal, and an unescaped & < or > made the
                            concatenated string malformed XML — CONVERT
                            threw 9411 and killed the whole run. The
                            ampersand MUST be escaped first: doing < first
                            would produce &lt;, whose & would then be
                            escaped again into &amp;lt;. .value() decodes
                            the entities on the way back out, so the real
                            name comes through intact.
                            */
                            REPLACE
                            (
                                REPLACE
                                (
                                    REPLACE
                                    (
                                        @exclude_databases,
                                        N'&',
                                        N'&amp;'
                                    ),
                                    N'<',
                                    N'&lt;'
                                ),
                                N'>',
                                N'&gt;'
                            ),
                            N',',
                            N'</i><i>'
                        ) +
                        N'</i>'
                    )
        ) AS a
        CROSS APPLY x.nodes(N'//i') AS t(c)
        WHERE LTRIM(RTRIM(c.value(N'(./text())[1]', N'sysname'))) <> N''
        OPTION(RECOMPILE);

        IF @debug = 1
        BEGIN
            SELECT
                table_name = '#exclude_databases',
                ed.*
            FROM #exclude_databases AS ed
            OPTION(RECOMPILE);
        END;
    END;

    /* Check for conflicts between include and exclude lists */
    IF  @get_all_databases = 1
    AND @include_databases IS NOT NULL
    AND @exclude_databases IS NOT NULL
    BEGIN
        SELECT
            @conflict_list =
                @conflict_list +
                ed.database_name + N', '
        FROM #exclude_databases AS ed
        WHERE EXISTS
            (
                SELECT
                    1/0
                FROM #include_databases AS id
                WHERE id.database_name = ed.database_name
            )
        OPTION(RECOMPILE);

        /* If we found any conflicts, raise an error */
        IF DATALENGTH(@conflict_list) > 0
        BEGIN
            /* Remove trailing comma and space */
            SET @conflict_list = LEFT(@conflict_list, DATALENGTH(@conflict_list) / 2 - 2);

            SET @error_msg =
                N'The following databases appear in both @include_databases and @exclude_databases, which creates ambiguity: ' +
                @conflict_list + N'. Please remove these databases from one of the lists.';

            RAISERROR(N'%s', 16, 1, @error_msg);
            RETURN;
        END;
    END;

    /* Handle contradictory parameters */
    IF  @get_all_databases = 1
    AND @database_name IS NOT NULL
    BEGIN
        IF @debug = 1
        BEGIN
            RAISERROR(N'@database name being ignored since @get_all_databases is set to 1', 0, 0) WITH NOWAIT;
        END;
        SET @database_name = NULL;
    END;

    /* Azure SQL DB does not support @get_all_databases */
    IF  @get_all_databases = 1
    AND @is_azure_sql_db = 1
    BEGIN
        RAISERROR('@get_all_databases is not supported on Azure SQL Database. Please specify a @database_name instead.', 16, 1);
        RETURN;
    END;

    /*
    A database on an availability group secondary reads as "no access" to
    HAS_DBACCESS when the session has not asked for read intent, which is not a
    permissions problem and must not be reported as one. Find the databases on
    this replica that are secondaries this session cannot open, and whether the
    local replica takes read-intent connections to its secondary role (READ_ONLY)
    or no direct connections at all (NO), so the messages below can say which.

    Dynamic SQL, so the procedure still compiles where these views and
    functions do not exist. TRY/CATCH, so a permission error or anything else
    that goes wrong learns nothing and leaves the generic no-access message.
    */
    IF @is_hadr_enabled = 1
    BEGIN
        BEGIN TRY
            SELECT
                @sql = N'
            SELECT
                d.name,
                ar.secondary_role_allow_connections_desc
            FROM sys.databases AS d
            JOIN sys.availability_replicas AS ar
              ON ar.replica_id = d.replica_id
            WHERE d.replica_id IS NOT NULL
            AND   ISNULL(HAS_DBACCESS(d.name), 0) = 0
            AND   sys.fn_hadr_is_primary_replica(d.name) = 0
            AND   ar.secondary_role_allow_connections_desc IN (N''READ_ONLY'', N''NO'')
            OPTION(RECOMPILE);';

            INSERT INTO
                #ag_secondary_databases
            WITH
                (TABLOCK)
            (
                database_name,
                secondary_role_allow_connections
            )
            EXECUTE sys.sp_executesql
                @sql;
        END TRY
        BEGIN CATCH
            IF @debug = 1
            BEGIN
                SET @error_msg = ERROR_MESSAGE();

                RAISERROR('Availability group lookup failed: %s', 0, 0, @error_msg) WITH NOWAIT;
            END;
        END CATCH;
    END;

    /* Build the #databases table */
    IF @get_all_databases = 0
    BEGIN
        /* Default to current database if not system db */
        IF @database_name IS NULL
        AND DB_NAME() NOT IN
            (
                N'master',
                N'model',
                N'msdb',
                N'tempdb',
                N'rdsadmin'
            )
        BEGIN
            SET @database_name = DB_NAME();
        END;

        /*
        Strip brackets if user supplied them.

        Not PARSENAME: that parses dotted multi-part names, so a real
        database called Foo.Bar came back as just "Bar" and matched
        nothing (or worse, the wrong database). Strip only genuine
        surrounding brackets, and un-escape the doubled ]] that
        QUOTENAME would have produced inside them.
        */
        IF  @database_name IS NOT NULL
        AND LEFT(@database_name, 1) = N'['
        AND RIGHT(@database_name, 1) = N']'
        BEGIN
            SET @database_name =
                REPLACE
                (
                    SUBSTRING
                    (
                        @database_name,
                        2,
                        LEN(@database_name) - 2
                    ),
                    N']]',
                    N']'
                );
        END;

        /* Single database mode */
        IF @database_name IS NOT NULL
        BEGIN
            /*
            Preflight: if the database exists and is otherwise eligible but the current
            principal has no access, fail loud rather than letting downstream queries hang.
            sp_IndexCleanup queries sys.dm_db_partition_stats via three-part name, which
            under a SQL Server permission/recompile bug spins at 100% CPU forever instead
            of erroring (Msg 916). See PerformanceMonitor issue #915.
            */
            IF EXISTS
               (
                   SELECT
                       1/0
                   FROM sys.databases AS d
                   WHERE d.name = @database_name
                   AND   d.state = 0
                   AND   d.is_in_standby = 0
                   AND   d.is_read_only = 0
               )
            AND ISNULL(HAS_DBACCESS(@database_name), 0) = 0
            BEGIN
                SET @error_msg =
                    CASE
                        /* An availability group secondary taking read-intent connections only: the login is fine, the session is not */
                        WHEN EXISTS
                             (
                                 SELECT
                                     1/0
                                 FROM #ag_secondary_databases AS ag
                                 WHERE ag.database_name = @database_name
                                 AND   ag.secondary_role_allow_connections = N'READ_ONLY'
                             )
                        THEN N'Database ' +
                             QUOTENAME(@database_name) +
                             N' is on an availability group secondary that only accepts read-intent connections, and this session did not ask for read intent. Reconnect with ApplicationIntent=ReadOnly (sqlcmd -K ReadOnly, or Export-SqlResults -ReadOnlyIntent) and run this again.'
                        /* An availability group secondary that does not accept connections at all */
                        WHEN EXISTS
                             (
                                 SELECT
                                     1/0
                                 FROM #ag_secondary_databases AS ag
                                 WHERE ag.database_name = @database_name
                                 AND   ag.secondary_role_allow_connections = N'NO'
                             )
                        THEN N'Database ' +
                             QUOTENAME(@database_name) +
                             N' is on an availability group secondary that does not allow connections to its databases. Run this against the primary replica or a readable secondary.'
                        ELSE N'The current login has no access to database ' +
                             QUOTENAME(@database_name) +
                             N'. Run, against that database: CREATE USER [<login>] FOR LOGIN [<login>]; GRANT VIEW DATABASE STATE; GRANT VIEW DEFINITION;'
                    END;

                RAISERROR(N'%s', 16, 1, @error_msg);
                RETURN;
            END;

            /*
            Resolve the database_id locally with DB_ID() rather than trusting
            sys.databases. On Azure SQL DB, sys.databases.database_id is scoped
            to the logical server while DB_ID(), DB_NAME(), and the database_id
            column in every DMV are scoped to the database/elastic pool, and the
            two id spaces do not have to agree. Carrying the sys.databases id
            made DB_NAME(@database_id) return NULL (Msg 515 on NOT NULL
            database_name columns) and made DMV database_id joins match nothing.
            DB_ID(d.name) returns the same value as d.database_id everywhere
            except Azure, where it returns the id the DMVs actually use.
            */
            INSERT INTO
                #databases
            WITH
                (TABLOCK)
            (
                database_name,
                database_id
            )
            SELECT
                d.name,
                database_id =
                    ISNULL
                    (
                        DB_ID(d.name),
                        d.database_id
                    )
            FROM sys.databases AS d
            WHERE d.name = @database_name
            AND   d.state = 0
            AND   d.is_in_standby = 0
            AND   d.is_read_only = 0
            AND   HAS_DBACCESS(d.name) = 1
            OPTION(RECOMPILE);

            /* Get the database_id for backwards compatibility */
            SELECT
                @current_database_id = d.database_id
            FROM #databases AS d
            OPTION(RECOMPILE);
        END;
    END
    ELSE
    BEGIN
        /*
        Multi-database mode. HAS_DBACCESS gates which databases the current principal can
        actually query; without this filter, three-part-name queries against
        sys.dm_db_partition_stats hang indefinitely under a SQL Server permission/recompile
        bug. See PerformanceMonitor issue #915.
        */
        INSERT INTO
            #databases
        WITH
            (TABLOCK)
        (
            database_name,
            database_id
        )
        SELECT
            d.name,
            /* DB_ID(d.name) rather than d.database_id: see the single-database insert above */
            database_id =
                ISNULL
                (
                    DB_ID(d.name),
                    d.database_id
                )
        FROM sys.databases AS d
        WHERE d.database_id > 4 /* Skip system databases */
        AND   d.name <> N'rdsadmin'
        AND   d.state = 0
        AND   d.is_in_standby = 0
        AND   d.is_read_only = 0
        AND   HAS_DBACCESS(d.name) = 1
        AND   (
                @include_databases IS NULL
                OR EXISTS (SELECT 1/0 FROM #include_databases AS id WHERE id.database_name = d.name)
              )
        AND   (
                @exclude_databases IS NULL
                OR NOT EXISTS (SELECT 1/0 FROM #exclude_databases AS ed WHERE ed.database_name = d.name)
              )
        OPTION(RECOMPILE);

        /*
        Track databases that would otherwise qualify but were skipped because the current
        principal has no access. These surface in the SUMMARY row so the operator knows
        which databases need GRANT before they will be analyzed.
        */
        INSERT INTO
            #requested_but_skipped_databases
        WITH
            (TABLOCK)
        (
            database_name,
            reason
        )
        SELECT
            d.name,
            reason =
                CASE
                    /* Availability group secondaries say what the session needs, not what the login lacks */
                    WHEN ag.secondary_role_allow_connections = N'READ_ONLY'
                    THEN @read_intent_reason
                    WHEN ag.secondary_role_allow_connections = N'NO'
                    THEN @non_readable_reason
                    ELSE N'No database access for current login'
                END
        FROM sys.databases AS d
        LEFT JOIN #ag_secondary_databases AS ag
          ON ag.database_name = d.name
        WHERE d.database_id > 4
        AND   d.name <> N'rdsadmin'
        AND   d.state = 0
        AND   d.is_in_standby = 0
        AND   d.is_read_only = 0
        AND   ISNULL(HAS_DBACCESS(d.name), 0) = 0
        AND   (
                @include_databases IS NULL
                OR EXISTS (SELECT 1/0 FROM #include_databases AS id WHERE id.database_name = d.name)
              )
        AND   (
                @exclude_databases IS NULL
                OR NOT EXISTS (SELECT 1/0 FROM #exclude_databases AS ed WHERE ed.database_name = d.name)
              )
        OPTION(RECOMPILE);

        /*
        Surface a non-fatal warning listing the skipped databases. Severity 10 with NOWAIT
        matches existing progress messages and is visible regardless of @debug. Skipped
        databases never produce result-set rows; they appear in the SUMMARY row's
        "skipped databases" column.
        */
        IF EXISTS
           (
               SELECT
                   1/0
               FROM #requested_but_skipped_databases AS rbs
               WHERE rbs.reason = N'No database access for current login'
           )
        BEGIN
            SET @error_msg = N'';

            SELECT
                @error_msg =
                    @error_msg +
                    rbs.database_name +
                    N', '
            FROM #requested_but_skipped_databases AS rbs
            WHERE rbs.reason = N'No database access for current login'
            ORDER BY
                rbs.database_name
            OPTION(RECOMPILE);

            IF DATALENGTH(@error_msg) > 0
            BEGIN
                SET @error_msg = LEFT(@error_msg, DATALENGTH(@error_msg) / 2 - 2);

                SET @error_msg =
                    N'Skipping these databases - current login has no access: ' +
                    @error_msg +
                    N'. Run, against each: CREATE USER [<login>] FOR LOGIN [<login>]; GRANT VIEW DATABASE STATE; GRANT VIEW DEFINITION;';

                RAISERROR(N'%s', 10, 1, @error_msg) WITH NOWAIT;

                /* Reset for subsequent uses below. */
                SET @error_msg = N'';
            END;
        END;

        /*
        The same warning for availability group secondaries this session cannot
        read. They carry their own skip reasons, so the warning above, which
        tells the reader to grant permissions, no longer names them.
        */
        IF EXISTS
           (
               SELECT
                   1/0
               FROM #requested_but_skipped_databases AS rbs
               WHERE rbs.reason IN (@read_intent_reason, @non_readable_reason)
           )
        BEGIN
            SET @error_msg = N'';

            SELECT
                @error_msg =
                    @error_msg +
                    rbs.database_name +
                    N' (' +
                    rbs.reason +
                    N'), '
            FROM #requested_but_skipped_databases AS rbs
            WHERE rbs.reason IN (@read_intent_reason, @non_readable_reason)
            ORDER BY
                rbs.database_name
            OPTION(RECOMPILE);

            IF DATALENGTH(@error_msg) > 0
            BEGIN
                SET @error_msg = LEFT(@error_msg, DATALENGTH(@error_msg) / 2 - 2);

                SET @error_msg =
                    N'Skipping these availability group secondaries - this session cannot read them: ' +
                    @error_msg +
                    N'.';

                RAISERROR(N'%s', 10, 1, @error_msg) WITH NOWAIT;

                /* Reset for subsequent uses below. */
                SET @error_msg = N'';
            END;
        END;
    END;

    /* Check for empty database list */
    IF (SELECT COUNT_BIG(*) FROM #databases AS d) = 0
    BEGIN
        RAISERROR('No valid databases found to process.', 16, 1);
        RETURN;
    END;

    /*
    Each database's own usage window. Index usage stats start over when the
    server starts, and also when a database is restored or created, so the
    window is the latest of those three moments. The server start alone is
    the right answer only for a database that is older than the server uptime.

    The restore lookup is dynamic SQL in a TRY/CATCH: msdb.dbo.restorehistory
    does not exist on Azure SQL DB, and a login that cannot read it falls back
    to create_date instead of failing the run.
    */
    IF @is_azure_sql_db = 0
    BEGIN
        BEGIN TRY
            SELECT
                @sql = N'
            SELECT
                rh.destination_database_name,
                MAX(rh.restore_date)
            FROM msdb.dbo.restorehistory AS rh
            WHERE EXISTS
            (
                SELECT
                    1/0
                FROM #databases AS db
                WHERE db.database_name COLLATE DATABASE_DEFAULT = rh.destination_database_name COLLATE DATABASE_DEFAULT
            )
            GROUP BY
                rh.destination_database_name
            OPTION(RECOMPILE);';

            INSERT INTO
                #database_restores
            WITH
                (TABLOCK)
            (
                database_name,
                last_restore_date
            )
            EXECUTE sys.sp_executesql
                @sql;
        END TRY
        BEGIN CATCH
            IF @debug = 1
            BEGIN
                SET @error_msg = ERROR_MESSAGE();

                RAISERROR('Restore history lookup failed: %s', 0, 0, @error_msg) WITH NOWAIT;
            END;
        END CATCH;
    END;

    /*
    On an availability group primary, reads on a readable secondary are not
    counted in this replica's usage stats. Find the databases here that are
    primaries with at least one readable secondary (READ_ONLY or ALL), so the
    DATABASE row can say so. Same dynamic SQL and TRY/CATCH reasoning as the
    lookup above: a failure learns nothing and adds no note.
    */
    IF @is_hadr_enabled = 1
    BEGIN
        BEGIN TRY
            SELECT
                @sql = N'
            SELECT
                d.name
            FROM sys.databases AS d
            JOIN sys.availability_replicas AS lr
              ON lr.replica_id = d.replica_id
            WHERE d.replica_id IS NOT NULL
            AND   sys.fn_hadr_is_primary_replica(d.name) = 1
            AND   EXISTS
                  (
                      SELECT
                          1/0
                      FROM #databases AS db
                      WHERE db.database_name = d.name
                  )
            AND   EXISTS
                  (
                      SELECT
                          1/0
                      FROM sys.availability_replicas AS ar
                      WHERE ar.group_id = lr.group_id
                      AND   ar.replica_id <> lr.replica_id
                      AND   ar.secondary_role_allow_connections_desc IN (N''READ_ONLY'', N''ALL'')
                  )
            OPTION(RECOMPILE);';

            INSERT INTO
                #ag_primary_readable_databases
            WITH
                (TABLOCK)
            (
                database_name
            )
            EXECUTE sys.sp_executesql
                @sql;
        END TRY
        BEGIN CATCH
            IF @debug = 1
            BEGIN
                SET @error_msg = ERROR_MESSAGE();

                RAISERROR('Availability group readable secondary lookup failed: %s', 0, 0, @error_msg) WITH NOWAIT;
            END;
        END CATCH;
    END;

    /*
    On an availability group replica that is not the primary, the usage stats
    only describe reads on this replica, not the primary where the writes and
    most reads happen. Find the databases here that are not on their primary,
    so the unused index rule can be skipped for them and the DATABASE row can
    say why. Same dynamic SQL and TRY/CATCH reasoning as the lookups above: a
    failure learns nothing and skips nothing.
    */
    IF @is_hadr_enabled = 1
    BEGIN
        BEGIN TRY
            SELECT
                @sql = N'
            SELECT
                d.name
            FROM sys.databases AS d
            WHERE d.replica_id IS NOT NULL
            AND   sys.fn_hadr_is_primary_replica(d.name) = 0
            AND   EXISTS
                  (
                      SELECT
                          1/0
                      FROM #databases AS db
                      WHERE db.database_name = d.name
                  )
            OPTION(RECOMPILE);';

            INSERT INTO
                #ag_non_primary_databases
            WITH
                (TABLOCK)
            (
                database_name
            )
            EXECUTE sys.sp_executesql
                @sql;
        END TRY
        BEGIN CATCH
            IF @debug = 1
            BEGIN
                SET @error_msg = ERROR_MESSAGE();

                RAISERROR('Availability group non-primary lookup failed: %s', 0, 0, @error_msg) WITH NOWAIT;
            END;
        END CATCH;
    END;

    /*
    The reason names the moment that set the window. A restore under a new
    name also creates the database a moment after the restore is logged, so
    a create_date within 60 seconds of the winning time is credited to the
    restore when there is one. A restore over an existing database keeps the
    old create_date, and only the restore history shows it.

    Days come from seconds, because DATEDIFF(DAY, ...) counts midnights.
    The per-day columns divide by usage_rate_days: the window with its part
    day, or 1 when the window is shorter than a day, so a short window shows
    the count so far and is not scaled up to a full day.
    */
    UPDATE
        db
    SET
        db.usage_since = CONVERT(datetime2(0), w.usage_since),
        db.usage_window_days =
            w.usage_window_seconds / 86400,
        db.usage_rate_days =
            CASE
                WHEN w.usage_window_seconds < 86400
                THEN 1
                ELSE w.usage_window_seconds / 86400.0
            END,
        db.usage_since_reason =
            CASE
                WHEN c.restore_date >= DATEADD(SECOND, -60, w.usage_since)
                THEN N'Database restore'
                WHEN c.create_date >= DATEADD(SECOND, -60, w.usage_since)
                THEN N'Database create'
                ELSE N'Server start'
            END
    FROM #databases AS db
    CROSS JOIN sys.dm_os_sys_info AS osi
    LEFT JOIN sys.databases AS sd
      ON sd.name = db.database_name
    LEFT JOIN #database_restores AS dr
      ON dr.database_name = db.database_name
    CROSS APPLY
    (
        SELECT
            restore_date = dr.last_restore_date,
            create_date = sd.create_date,
            server_start = osi.sqlserver_start_time
    ) AS c
    CROSS APPLY
    (
        SELECT
            usage_since = MAX(v.usage_since),
            usage_window_seconds =
                DATEDIFF
                (
                    SECOND,
                    MAX(v.usage_since),
                    SYSDATETIME()
                )
        FROM
        (
            VALUES
                (c.restore_date),
                (c.create_date),
                (c.server_start)
        ) AS v (usage_since)
    ) AS w
    OPTION(RECOMPILE);

    /*
    Per database, the unused index rule needs more than 7 days of usage data.
    @dedupe_only is already 1 here when the server itself was started 7 days
    ago or less, or when the caller asked for it: those cases skip the rule for
    every database and are not repeated per database.

    Two more reasons skip the rule for a database. With AUTO_CLOSE on, the
    usage stats are emptied every time the database closes, which the window
    above cannot see. On an availability group replica that is not the primary,
    the usage stats only describe reads on that replica. An OFFLINE then ONLINE
    cycle also empties the stats, and nothing in sys.databases records it, so it
    cannot be detected (see the README).
    */
    UPDATE
        db
    SET
        db.skip_unused_rule =
            CASE
                WHEN @dedupe_only = 0
                AND  (
                         db.usage_window_days <= 7
                      OR sd.is_auto_close_on = 1
                      OR EXISTS
                         (
                             SELECT
                                 1/0
                             FROM #ag_non_primary_databases AS np
                             WHERE np.database_name = db.database_name
                         )
                     )
                THEN 1
                ELSE 0
            END,
        db.usage_since_reason =
            db.usage_since_reason +
            CASE
                WHEN @dedupe_only = 0
                AND  db.usage_window_days <= 7
                THEN N'. Unused Index rule skipped for this database: only ' +
                     CONVERT(nvarchar(10), db.usage_window_days) +
                     N' days of usage data (7 days or less)'
                ELSE N''
            END +
            CASE
                WHEN @dedupe_only = 0
                AND  sd.is_auto_close_on = 1
                THEN N'. Unused Index rule skipped for this database: AUTO_CLOSE is on, which empties the usage data each time the database closes'
                ELSE N''
            END +
            CASE
                WHEN @dedupe_only = 0
                AND  EXISTS
                     (
                         SELECT
                             1/0
                         FROM #ag_non_primary_databases AS np
                         WHERE np.database_name = db.database_name
                     )
                THEN N'. Unused Index rule skipped for this database: this replica is not the primary, and its usage data only covers reads on this replica'
                ELSE N''
            END +
            CASE
                WHEN EXISTS
                     (
                         SELECT
                             1/0
                         FROM #ag_primary_readable_databases AS ag
                         WHERE ag.database_name = db.database_name
                     )
                THEN N'. Availability group primary with readable secondaries: reads on the secondaries are not counted'
                ELSE N''
            END
    FROM #databases AS db
    LEFT JOIN sys.databases AS sd
      ON sd.name = db.database_name
    OPTION(RECOMPILE);

    /* Show database list in debug mode */
    IF @debug = 1
    BEGIN
        SELECT
            table_name = '#databases',
            d.*
        FROM #databases AS d
        OPTION(RECOMPILE);
    END;

    /*
    Identify databases that were requested but couldn't be processed.
    This must happen AFTER #databases is populated.
    */
    IF  @get_all_databases = 1
    AND @include_databases IS NOT NULL
    BEGIN
        INSERT INTO
            #requested_but_skipped_databases
        WITH
            (TABLOCK)
        (
            database_name,
            reason
        )
        SELECT
            id.database_name,
            reason =
                CASE
                    WHEN d.name IS NULL
                    THEN 'Database does not exist'
                    WHEN d.state <> 0
                    THEN 'Database not online'
                    WHEN d.is_in_standby = 1
                    THEN 'Database is in standby'
                    WHEN d.is_read_only = 1
                    THEN 'Database is read-only'
                    WHEN d.database_id <= 4
                    THEN 'System database'
                    WHEN ISNULL(HAS_DBACCESS(d.name), 0) = 0
                    AND  ag.secondary_role_allow_connections = N'READ_ONLY'
                    THEN @read_intent_reason
                    WHEN ISNULL(HAS_DBACCESS(d.name), 0) = 0
                    AND  ag.secondary_role_allow_connections = N'NO'
                    THEN @non_readable_reason
                    WHEN ISNULL(HAS_DBACCESS(d.name), 0) = 0
                    THEN 'No database access for current login'
                    ELSE 'Other issue'
                END
        FROM #include_databases AS id
        LEFT JOIN sys.databases AS d
          ON id.database_name = d.name
        LEFT JOIN #ag_secondary_databases AS ag
          ON ag.database_name = d.name
        WHERE NOT EXISTS
              (
                  SELECT
                      1/0
                  FROM #databases AS db
                  WHERE db.database_name = id.database_name
              )
        /* HAS_DBACCESS skips were already recorded above; avoid PK conflicts. */
        AND   NOT EXISTS
              (
                  SELECT
                      1/0
                  FROM #requested_but_skipped_databases AS rbs
                  WHERE rbs.database_name = id.database_name
              )
        OPTION(RECOMPILE);

        IF @debug = 1
        BEGIN
            SELECT
                table_name = '#requested_but_skipped_databases',
                rbsd.*
            FROM #requested_but_skipped_databases AS rbsd
            OPTION(RECOMPILE);
        END;
    END;

    /*Set up database cursor processing*/

    /* Create a cursor to process each database */
    SET @database_cursor =
        CURSOR
        LOCAL
        SCROLL
        DYNAMIC
        READ_ONLY
    FOR
    SELECT
        d.database_name,
        d.database_id
    FROM #databases AS d
    ORDER BY
        d.database_id;

    OPEN @database_cursor;

    FETCH FIRST
    FROM @database_cursor
    INTO
        @current_database_name,
        @current_database_id;

    /*
    Start insert queries
    */
    IF @debug = 1
    BEGIN
        RAISERROR('Generating #filtered_object insert', 0, 0) WITH NOWAIT;
    END;

    /*
    One pass per database. Read this before touching anything inside the loop.

    #index_analysis is NOT truncated between iterations - it accumulates every
    database's rows because the final result set is built from it after the
    cursor finishes. Every OTHER working temp table (#index_details,
    #partition_stats, #compression_eligibility, #merged_includes and the rest,
    reset just below) holds only the CURRENT database.

    So any statement in this loop that reads or writes #index_analysis must
    filter to ia.database_id = @current_database_id. Without it the statement
    also processes rows for databases already handled, whose context tables have
    since been truncated - and that produced silent, executable, WRONG DDL:
    merge scripts stripped of their INCLUDE lists (the recompute read an empty
    #index_details and returned NULL) and ALTER INDEX ... DISABLE against unique
    constraints (a NOT EXISTS guard passed vacuously against the empty table).
    Both ship a script that runs cleanly and quietly destroys index coverage or
    referential integrity.

    The scope is free in single-database runs and semantically free in general:
    scope_hash already encodes database plus object and every rule joins on it,
    so no rule can legitimately pair rows across databases anyway. For joins
    between two #index_analysis aliases, scoping the driven side is enough - the
    join carries the partner along. Statements that intentionally roll up across
    ALL databases live AFTER the loop and are not scoped.
    */
    WHILE @@FETCH_STATUS = 0
    BEGIN
        /*Truncate temp tables between database iterations*/
        IF @debug = 1
        BEGIN
            RAISERROR('Truncating per-database temp tables for the next iteration', 0, 0) WITH NOWAIT;
        END;

        TRUNCATE TABLE
            #filtered_objects;
        TRUNCATE TABLE
            #operational_stats;
        TRUNCATE TABLE
            #partition_stats;
        TRUNCATE TABLE
            #table_rows;
        TRUNCATE TABLE
            #partition_rollup;
        TRUNCATE TABLE
            #index_details;
        TRUNCATE TABLE
            #compression_eligibility;
        TRUNCATE TABLE
            #key_duplicate_dedupe;
        TRUNCATE TABLE
            #include_subset_dedupe;
        TRUNCATE TABLE
            #merged_includes;

        /*
        #computed_columns_analysis, #check_constraints_analysis and
        #filtered_index_columns_analysis are NOT reset here. They are the advisory
        findings, returned after the loop like #index_analysis, and keyed by
        database_id. Resetting them each pass left only the last database's
        findings when @get_all_databases = 1, and none at all once a later
        database without the @table_name object was reached.
        */

         /*Validate searched objects per-database*/
         IF  @schema_name IS NOT NULL
         AND @table_name IS NOT NULL
         BEGIN
             IF @debug = 1
             BEGIN
                 RAISERROR('validating object existence for %s.%s.%s.', 0, 0, @current_database_name, @schema_name, @table_name) WITH NOWAIT;
             END;

             SELECT
                 @full_object_name =
                     QUOTENAME(@current_database_name) +
                     N'.' +
                     QUOTENAME(@schema_name) +
                     N'.' +
                     QUOTENAME(@table_name);

             SET @object_id = OBJECT_ID(@full_object_name);

             IF @object_id IS NULL
             BEGIN
                 RAISERROR('The object %s doesn''t seem to exist', 10, 1, @full_object_name) WITH NOWAIT;

                 IF @get_all_databases = 0
                 BEGIN
                     RETURN;
                 END;

                 /* Get the next database and continue the loop */
                 FETCH NEXT
                 FROM @database_cursor
                 INTO
                     @current_database_name,
                     @current_database_id;
                 CONTINUE;
             END;

             SELECT
                 @memory_optimized_table = 0,
                 @sql = N'
        SELECT
            @memory_optimized_table = t.is_memory_optimized
        FROM ' + QUOTENAME(@current_database_name) + N'.sys.tables AS t
        WHERE t.object_id = @object_id
        OPTION(RECOMPILE);
        ';

             EXECUTE sys.sp_executesql
                 @sql,
               N'@object_id integer,
                 @memory_optimized_table bit OUTPUT',
                 @object_id,
                 @memory_optimized_table OUTPUT;

             IF @memory_optimized_table = 1
             BEGIN
                 RAISERROR('%s is a memory-optimized table. Memory-optimized tables are not analyzed.', 10, 1, @full_object_name) WITH NOWAIT;

                 UPDATE
                     d
                 SET
                     d.memory_optimized_object = 1
                 FROM #databases AS d
                 WHERE d.database_name = @current_database_name
                 OPTION(RECOMPILE);
             END;
         END;

        /* Process current database */
        IF @debug = 1
        BEGIN
            RAISERROR('Processing @current_database_name: %s and @current_database_id: %d', 0, 0, @current_database_name, @current_database_id) WITH NOWAIT;
        END;

        SELECT
            @sql = N'
        SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

        SELECT DISTINCT
            @database_id,
            /*
            @database_name, never DB_NAME(@database_id): on Azure SQL DB the id
            spaces differ and DB_NAME() of a foreign-space id returns NULL
            */
            database_name = @database_name,
            schema_id = s.schema_id,
            schema_name = s.name,
            object_id = i.object_id,
            table_name = o.name,
            index_id = i.index_id,
            index_name = ISNULL(i.name, o.name + N''.Heap''),
            index_type = i.type,
            can_compress =
                CASE
                    WHEN p.index_id > 0
                    AND  p.data_compression = 0
                    THEN 1
                    ELSE 0
                END
        FROM ' + QUOTENAME(@current_database_name) + N'.sys.indexes AS i
        JOIN ' + QUOTENAME(@current_database_name) + N'.sys.objects AS o
          ON i.object_id = o.object_id
        JOIN ' + QUOTENAME(@current_database_name) + N'.sys.schemas AS s
          ON o.schema_id = s.schema_id
        JOIN ' + QUOTENAME(@current_database_name) + N'.sys.partitions AS p
          ON  i.object_id = p.object_id
          AND i.index_id = p.index_id
        /* LEFT JOIN to dm_db_index_usage_stats removed 2026-01-15 - was dead code with no columns selected */
        WHERE o.is_ms_shipped = 0
        AND   o.type IN (N''U'', N''V'')
        AND   i.is_disabled = 0
        AND   i.is_hypothetical = 0
        /* Memory-optimized tables are never analyzed: their indexes take none of the scripts */
        AND   NOT EXISTS
        (
            SELECT
                1/0
            FROM ' + QUOTENAME(@current_database_name) + N'.sys.tables AS mt
            WHERE mt.object_id = i.object_id
            AND   mt.is_memory_optimized = 1
        )';

    IF @supports_temporal_tables = 1
    BEGIN
        IF @debug = 1
        BEGIN
            RAISERROR('adding temporal table screening', 0, 0) WITH NOWAIT;
        END;

        SET @sql += N'
        AND   NOT EXISTS
        (
            SELECT
                1/0
            FROM ' + QUOTENAME(@current_database_name) + N'.sys.tables AS t
            WHERE t.object_id = i.object_id
            AND   t.temporal_type = 1 /* history tables only; the current table of a system-versioned pair is analyzed */
        )';
    END;

    IF @object_id IS NOT NULL
    BEGIN
        IF @debug = 1
        BEGIN
            RAISERROR('adding object_id filter', 0, 0) WITH NOWAIT;
        END;

        SET @sql += N'
        AND   i.object_id = @object_id';
    END;

    IF  @schema_name IS NOT NULL
    AND @object_id IS NULL
    BEGIN
        IF @debug = 1
        BEGIN
            RAISERROR('adding schema_name filter', 0, 0) WITH NOWAIT;
        END;

        SET @sql += N'
        AND   s.name = @schema_name';
    END;

    SET @sql += N'
        AND EXISTS
        (
            SELECT
                1/0
            FROM ' + QUOTENAME(@current_database_name) + N'.sys.dm_db_partition_stats AS ps
            JOIN ' + QUOTENAME(@current_database_name) + N'.sys.allocation_units AS au
              ON ps.partition_id = au.container_id
            WHERE ps.object_id = i.object_id
            GROUP BY
                ps.object_id
            HAVING
                SUM(au.total_pages) * 8.0 / 1048576.0 >= @min_size_gb
        )
        AND EXISTS
        (
            SELECT
                1/0
            FROM ' + QUOTENAME(@current_database_name) + N'.sys.dm_db_partition_stats AS ps
            WHERE ps.object_id = i.object_id
            AND   ps.index_id IN (0, 1)
            GROUP BY
                ps.object_id
            HAVING
                SUM(ps.row_count) >= @min_rows
        )';

    /*
    Only filter on index usage when the caller actually asked for a read or write
    minimum. sys.dm_db_index_usage_stats has no row for an index that hasn't been
    touched since usage stats were last reset, and on Azure SQL DB / Hyperscale
    those stats reset on every failover and scaling operation. Appending this
    EXISTS unconditionally drops every index whenever the DMV is empty, which
    silently empties #filtered_objects and makes the procedure exit with no result
    set and no error. With the defaults (@min_reads = 0, @min_writes = 0) we want
    to analyze every index, including never-used ones (the whole point of the tool).
    @min_reads and @min_writes are validated to non-NULL, non-negative above.
    */
    /*
    Each term is gated on its own threshold being set. Without that gate,
    a caller who set only @min_reads still got SUM(user_updates) >= 0 as
    the other half of the OR - always true - so the whole filter did
    nothing. The OR itself is intended: an index counts as used if it
    clears EITHER floor.
    */
    IF  @min_reads > 0
    OR  @min_writes > 0
    BEGIN
        IF @debug = 1
        BEGIN
            RAISERROR('adding index usage reads/writes filter', 0, 0) WITH NOWAIT;
        END;

        SET @sql += N'
        AND EXISTS
        (
            SELECT
                1/0
            FROM ' + QUOTENAME(@current_database_name) + N'.sys.dm_db_index_usage_stats AS ius
            WHERE ius.object_id = i.object_id
            AND   ius.database_id = @database_id
            GROUP BY
                ius.object_id
            HAVING
                (
                    @min_reads > 0
                    AND SUM(ius.user_seeks + ius.user_scans + ius.user_lookups) >= @min_reads
                )
            OR
                (
                    @min_writes > 0
                    AND SUM(ius.user_updates) >= @min_writes
                )
        )';
    END;

    SET @sql += N'
        OPTION(RECOMPILE);
    ';

    IF @debug = 1
    BEGIN
        PRINT @sql;
    END;

    INSERT INTO
        #filtered_objects
    WITH
        (TABLOCK)
    (
        database_id,
        database_name,
        schema_id,
        schema_name,
        object_id,
        table_name,
        index_id,
        index_name,
        index_type,
        can_compress
    )
    EXECUTE sys.sp_executesql
        @sql,
      N'@database_id integer,
        @database_name sysname,
        @min_reads bigint,
        @min_writes bigint,
        @min_size_gb decimal(10,2),
        @min_rows bigint,
        @object_id integer,
        @schema_name sysname',
        @current_database_id,
        @current_database_name,
        @min_reads,
        @min_writes,
        @min_size_gb,
        @min_rows,
        @object_id,
        @schema_name;

    SET @rc = ROWCOUNT_BIG();

    IF @rc = 0
    BEGIN
        IF @debug = 1
        BEGIN
            RAISERROR('No rows inserted into #filtered_objects from %s; no indexes met the analysis criteria.', 10, 0, @current_database_name) WITH NOWAIT;
        END;

        /*
        Advance the cursor instead of bare-RETURNing. A bare RETURN here (the old
        single-database behavior) exited the procedure with no result set and no
        error. Falling through lets the database surface in the 'DATABASES WITH NO
        QUALIFYING OBJECTS' result set below, so the caller always gets feedback. In
        single-database mode the cursor is now exhausted and the loop ends normally.
        */
        FETCH NEXT
        FROM @database_cursor
        INTO
            @current_database_name,
            @current_database_id;
        CONTINUE;
    END;

    IF @debug = 1
    BEGIN
        SELECT
            table_name = '#filtered_objects',
            fo.*
        FROM #filtered_objects AS fo
        OPTION(RECOMPILE);

        RAISERROR('Generating #compression_eligibility insert', 0, 0) WITH NOWAIT;
    END;

    /* Populate compression eligibility table */
    INSERT INTO
        #compression_eligibility
    WITH
        (TABLOCK)
    (
        database_id,
        database_name,
        schema_id,
        schema_name,
        object_id,
        table_name,
        index_id,
        index_name,
        can_compress,
        reason
    )
    SELECT
        fo.database_id,
        fo.database_name,
        fo.schema_id,
        fo.schema_name,
        fo.object_id,
        fo.table_name,
        fo.index_id,
        fo.index_name,
        can_compress =
            CASE
                 @can_compress
                 WHEN 0
                 THEN 0
                 ELSE 1
            END,
        reason =
            CASE
                 @can_compress
                 WHEN 0
                 THEN N'SQL Server edition or version does not support compression'
                 ELSE NULL
            END
    FROM #filtered_objects AS fo
    WHERE fo.can_compress = 1
    OPTION(RECOMPILE);

    IF @debug = 1
    BEGIN
        SELECT
            table_name = '#compression_eligibility before update',
            ce.*
        FROM #compression_eligibility AS ce
        OPTION(RECOMPILE);
    END;

    /* Check for sparse columns or incompatible data types */
    IF @can_compress = 1
    BEGIN
        IF @debug = 1
        BEGIN
            RAISERROR('Updating #compression_eligibility', 0, 0) WITH NOWAIT;
        END;

        SELECT
            @sql = N'
        SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

        UPDATE
            ce
        SET
            ce.can_compress = 0,
            ce.reason = ''Table contains sparse columns''
        FROM #compression_eligibility AS ce
        WHERE EXISTS
        (
            SELECT
                1/0
            FROM ' + QUOTENAME(@current_database_name) + N'.sys.columns AS c
            WHERE c.object_id = ce.object_id
            AND   c.is_sparse = 1
        )
        OPTION(RECOMPILE);
        ';

        IF @debug = 1
        BEGIN
            PRINT @sql;
        END;

        EXECUTE sys.sp_executesql
            @sql;

         SELECT
            @sql = N'
        SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

        UPDATE
            ce
        SET
            ce.can_compress = 0,
            ce.reason = ''Index contains incompatible data types''
        FROM #compression_eligibility AS ce
        JOIN ' + QUOTENAME(@current_database_name) + N'.sys.indexes AS i
          ON i.object_id = ce.object_id AND i.index_id = ce.index_id
        WHERE ce.can_compress = 1
          AND i.type = 1
          AND EXISTS
          (
              SELECT
                  1/0
              FROM ' + QUOTENAME(@current_database_name) + N'.sys.columns AS c
              JOIN ' + QUOTENAME(@current_database_name) + N'.sys.types AS t
                ON c.user_type_id = t.user_type_id
              WHERE c.object_id = ce.object_id
              AND   t.name IN
                    (
                        N''text'',
                        N''ntext'',
                        N''image''
                    )
          )
          OPTION(RECOMPILE);
        ';

        IF @debug = 1
        BEGIN
            PRINT @sql;
        END;

        EXECUTE sys.sp_executesql
            @sql;
    END;

    IF @debug = 1
    BEGIN
        SELECT
            table_name = '#compression_eligibility after update',
            ce.*
        FROM #compression_eligibility AS ce
        OPTION(RECOMPILE);

        RAISERROR('Analyzing computed columns for UDF references', 0, 0) WITH NOWAIT;
    END;

    /*
    sys.sql_expression_dependencies is db_owner-only by default. A login with VIEW
    SERVER STATE and a plain user in the database gets Msg 229 on it, which used to
    end the whole run with no results for any database. Check the permission here and,
    where it is missing, skip only the UDF detection: contains_udf and udf_names stay
    NULL (NULL means "not checked", not "no UDF") and everything else is still analyzed.
    */
    SELECT
        @udf_detection_available =
            CONVERT
            (
                bit,
                ISNULL
                (
                    HAS_PERMS_BY_NAME
                    (
                        QUOTENAME(@current_database_name) + N'.sys.sql_expression_dependencies',
                        N'OBJECT',
                        N'SELECT'
                    ),
                    0
                )
            );

    IF @udf_detection_available = 0
    BEGIN
        INSERT INTO
            #udf_detection_skipped
        (
            database_name
        )
        VALUES
        (
            @current_database_name
        );

        RAISERROR('Skipping UDF detection in %s: no SELECT permission on sys.sql_expression_dependencies. contains_udf and udf_names are NULL for computed columns and check constraints there.', 10, 1, @current_database_name) WITH NOWAIT;
    END;

    /* Check for computed columns that potentially use UDFs */
    IF @udf_detection_available = 1
    BEGIN
        SELECT
            @udf_apply =
                N'
    OUTER APPLY
    (
        SELECT
            udf_checked = CONVERT(bit, 1),
            udf_names =
                STUFF
                (
                    (
                        SELECT
                            N'', '' +
                            QUOTENAME(s.name) +
                            N''.'' +
                            QUOTENAME(o.name)
                        FROM ' + QUOTENAME(@current_database_name) + N'.sys.sql_expression_dependencies AS sed
                        JOIN ' + QUOTENAME(@current_database_name) + N'.sys.objects AS o
                          ON o.object_id = sed.referenced_id
                        JOIN ' + QUOTENAME(@current_database_name) + N'.sys.schemas AS s
                          ON s.schema_id = o.schema_id
                        WHERE sed.referencing_id = cc.object_id
                        AND   sed.referencing_minor_id = cc.column_id
                        AND   sed.referencing_class = 1
                        AND   sed.referenced_class = 1
                        AND   o.type IN (N''FN'', N''IF'', N''TF'', N''FS'', N''FT'')
                        ORDER BY
                            s.name,
                            o.name
                        FOR
                            XML
                            PATH(N''''),
                            TYPE
                    ).value(''.'', ''nvarchar(max)''),
                    1,
                    2,
                    N''''
                )
    ) AS refs';
    END;
    ELSE
    BEGIN
        SELECT
            @udf_apply =
                N'
    OUTER APPLY
    (
        SELECT
            udf_checked = CONVERT(bit, 0),
            udf_names = CONVERT(nvarchar(max), NULL)
    ) AS refs';
    END;

    SELECT
        @sql = N'
    SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

    SELECT DISTINCT
        fo.database_id,
        fo.database_name,
        fo.schema_id,
        fo.schema_name,
        fo.object_id,
        fo.table_name,
        c.column_id,
        column_name = c.name,
        definition = cc.definition,
        /*
        UDF detection: Uses sys.sql_expression_dependencies, filtered to user-defined
        function object types (FN, IF, TF, FS, FT). This avoids the false positives
        the previous string-heuristic produced for schema-qualified type names,
        system functions called as [sys].[fn_xxx](), and ].[ embedded in string
        literals or comments.
        */
        contains_udf =
            CASE
                WHEN refs.udf_checked = 0
                THEN NULL
                WHEN refs.udf_names IS NOT NULL
                THEN 1
                ELSE 0
            END,
        udf_names = refs.udf_names
    FROM #filtered_objects AS fo
    JOIN ' + QUOTENAME(@current_database_name) + N'.sys.columns AS c
      ON fo.object_id = c.object_id
    JOIN ' + QUOTENAME(@current_database_name) + N'.sys.computed_columns AS cc
      ON  c.object_id = cc.object_id
      AND c.column_id = cc.column_id
    ' + @udf_apply + N'
    OPTION(RECOMPILE);';

    IF @debug = 1
    BEGIN
        PRINT @sql;
    END;

    INSERT INTO
        #computed_columns_analysis
    WITH
        (TABLOCK)
    (
        database_id,
        database_name,
        schema_id,
        schema_name,
        object_id,
        table_name,
        column_id,
        column_name,
        definition,
        contains_udf,
        udf_names
    )
    EXECUTE sys.sp_executesql
        @sql;

    IF @debug = 1
    BEGIN
        SELECT
            table_name = '#computed_columns_analysis',
            cca.*
        FROM #computed_columns_analysis AS cca
        OPTION(RECOMPILE);

        RAISERROR('Analyzing check constraints for UDF references', 0, 0) WITH NOWAIT;
    END;

    /* Check for check constraints that potentially use UDFs */
    IF @udf_detection_available = 1
    BEGIN
        SELECT
            @udf_apply =
                N'
    OUTER APPLY
    (
        SELECT
            udf_checked = CONVERT(bit, 1),
            udf_names =
                STUFF
                (
                    (
                        SELECT
                            N'', '' +
                            QUOTENAME(s.name) +
                            N''.'' +
                            QUOTENAME(o.name)
                        FROM ' + QUOTENAME(@current_database_name) + N'.sys.sql_expression_dependencies AS sed
                        JOIN ' + QUOTENAME(@current_database_name) + N'.sys.objects AS o
                          ON o.object_id = sed.referenced_id
                        JOIN ' + QUOTENAME(@current_database_name) + N'.sys.schemas AS s
                          ON s.schema_id = o.schema_id
                        WHERE sed.referencing_id = cc.object_id
                        AND   sed.referencing_class = 1
                        AND   sed.referenced_class = 1
                        AND   o.type IN (N''FN'', N''IF'', N''TF'', N''FS'', N''FT'')
                        ORDER BY
                            s.name,
                            o.name
                        FOR
                            XML
                            PATH(N''''),
                            TYPE
                    ).value(''.'', ''nvarchar(max)''),
                    1,
                    2,
                    N''''
                )
    ) AS refs';
    END;
    ELSE
    BEGIN
        SELECT
            @udf_apply =
                N'
    OUTER APPLY
    (
        SELECT
            udf_checked = CONVERT(bit, 0),
            udf_names = CONVERT(nvarchar(max), NULL)
    ) AS refs';
    END;

    SELECT
        @sql = N'
    SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

    SELECT DISTINCT
        fo.database_id,
        fo.database_name,
        fo.schema_id,
        fo.schema_name,
        fo.object_id,
        fo.table_name,
        cc.object_id AS constraint_id,
        constraint_name = cc.name,
        definition = cc.definition,
        /*
        UDF detection: Uses sys.sql_expression_dependencies, filtered to user-defined
        function object types (FN, IF, TF, FS, FT). This avoids the false positives
        the previous string-heuristic produced for schema-qualified type names,
        system functions called as [sys].[fn_xxx](), and ].[ embedded in string
        literals or comments.
        */
        contains_udf =
            CASE
                WHEN refs.udf_checked = 0
                THEN NULL
                WHEN refs.udf_names IS NOT NULL
                THEN 1
                ELSE 0
            END,
        udf_names = refs.udf_names
    FROM #filtered_objects AS fo
    JOIN ' + QUOTENAME(@current_database_name) + N'.sys.check_constraints AS cc
      ON fo.object_id = cc.parent_object_id
    ' + @udf_apply + N'
    OPTION(RECOMPILE);';

    IF @debug = 1
    BEGIN
        PRINT @sql;
    END;

    INSERT INTO
        #check_constraints_analysis
    WITH
        (TABLOCK)
    (
        database_id,
        database_name,
        schema_id,
        schema_name,
        object_id,
        table_name,
        constraint_id,
        constraint_name,
        definition,
        contains_udf,
        udf_names
    )
    EXECUTE sys.sp_executesql
        @sql;

    IF @debug = 1
    BEGIN
        SELECT
            table_name = '#check_constraints_analysis',
            cca.*
        FROM #check_constraints_analysis AS cca
        OPTION(RECOMPILE);

        RAISERROR('Generating #operational_stats insert', 0, 0) WITH NOWAIT;
    END;

    SELECT
        @sql = N'
    SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

    SELECT
        os.database_id,
        database_name = @database_name,
        schema_id = s.schema_id,
        schema_name = s.name,
        os.object_id,
        table_name = o.name,
        os.index_id,
        index_name = ISNULL(i.name, o.name + N''.Heap''),
        range_scan_count = SUM(os.range_scan_count),
        singleton_lookup_count = SUM(os.singleton_lookup_count),
        forwarded_fetch_count = SUM(os.forwarded_fetch_count),
        lob_fetch_in_pages = SUM(os.lob_fetch_in_pages),
        row_overflow_fetch_in_pages = SUM(os.row_overflow_fetch_in_pages),
        leaf_insert_count = SUM(os.leaf_insert_count),
        leaf_update_count = SUM(os.leaf_update_count),
        leaf_delete_count = SUM(os.leaf_delete_count),
        leaf_ghost_count = SUM(os.leaf_ghost_count),
        nonleaf_insert_count = SUM(os.nonleaf_insert_count),
        nonleaf_update_count = SUM(os.nonleaf_update_count),
        nonleaf_delete_count = SUM(os.nonleaf_delete_count),
        leaf_allocation_count = SUM(os.leaf_allocation_count),
        nonleaf_allocation_count = SUM(os.nonleaf_allocation_count),
        row_lock_count = SUM(os.row_lock_count),
        row_lock_wait_count = SUM(os.row_lock_wait_count),
        row_lock_wait_in_ms = SUM(os.row_lock_wait_in_ms),
        page_lock_count = SUM(os.page_lock_count),
        page_lock_wait_count = SUM(os.page_lock_wait_count),
        page_lock_wait_in_ms = SUM(os.page_lock_wait_in_ms),
        index_lock_promotion_attempt_count = SUM(os.index_lock_promotion_attempt_count),
        index_lock_promotion_count = SUM(os.index_lock_promotion_count),
        page_latch_wait_count = SUM(os.page_latch_wait_count),
        page_latch_wait_in_ms = SUM(os.page_latch_wait_in_ms),
        tree_page_latch_wait_count = SUM(os.tree_page_latch_wait_count),
        tree_page_latch_wait_in_ms = SUM(os.tree_page_latch_wait_in_ms),
        page_io_latch_wait_count = SUM(os.page_io_latch_wait_count),
        page_io_latch_wait_in_ms = SUM(os.page_io_latch_wait_in_ms),
        page_compression_attempt_count = SUM(os.page_compression_attempt_count),
        page_compression_success_count = SUM(os.page_compression_success_count)
    FROM ' + QUOTENAME(@current_database_name) + N'.sys.dm_db_index_operational_stats
    (
        @database_id,
        @object_id,
        NULL,
        NULL
    ) AS os
    JOIN ' + QUOTENAME(@current_database_name) + N'.sys.objects AS o
      ON os.object_id = o.object_id
    JOIN ' + QUOTENAME(@current_database_name) + N'.sys.schemas AS s
      ON o.schema_id = s.schema_id
    JOIN ' + QUOTENAME(@current_database_name) + N'.sys.indexes AS i
      ON  os.object_id = i.object_id
      AND os.index_id = i.index_id
    WHERE EXISTS
    (
        SELECT
            1/0
        FROM #filtered_objects AS fo
        WHERE fo.database_id = os.database_id
        AND   fo.object_id = os.object_id
    )
    GROUP BY
        os.database_id,
        s.schema_id,
        s.name,
        os.object_id,
        o.name,
        os.index_id,
        i.name
    OPTION(RECOMPILE);
    ';

    IF @debug = 1
    BEGIN
        PRINT @sql;
    END;

    INSERT INTO
        #operational_stats
    WITH
        (TABLOCK)
    (
        database_id,
        database_name,
        schema_id,
        schema_name,
        object_id,
        table_name,
        index_id,
        index_name,
        range_scan_count,
        singleton_lookup_count,
        forwarded_fetch_count,
        lob_fetch_in_pages,
        row_overflow_fetch_in_pages,
        leaf_insert_count,
        leaf_update_count,
        leaf_delete_count,
        leaf_ghost_count,
        nonleaf_insert_count,
        nonleaf_update_count,
        nonleaf_delete_count,
        leaf_allocation_count,
        nonleaf_allocation_count,
        row_lock_count,
        row_lock_wait_count,
        row_lock_wait_in_ms,
        page_lock_count,
        page_lock_wait_count,
        page_lock_wait_in_ms,
        index_lock_promotion_attempt_count,
        index_lock_promotion_count,
        page_latch_wait_count,
        page_latch_wait_in_ms,
        tree_page_latch_wait_count,
        tree_page_latch_wait_in_ms,
        page_io_latch_wait_count,
        page_io_latch_wait_in_ms,
        page_compression_attempt_count,
        page_compression_success_count
    )
    EXECUTE sys.sp_executesql
        @sql,
      N'@database_id integer,
        @database_name sysname,
        @object_id integer',
        @current_database_id,
        @current_database_name,
        @object_id;

    SET @rc = ROWCOUNT_BIG();

    IF @rc = 0
    BEGIN
        IF @debug = 1
        BEGIN
            RAISERROR('No rows inserted into #operational_stats', 0, 0) WITH NOWAIT;
        END;
    END;

    IF @debug = 1
    BEGIN
        SELECT
            table_name = '#operational_stats',
            os.*
        FROM #operational_stats AS os
        OPTION(RECOMPILE);

        RAISERROR('Generating #index_details insert', 0, 0) WITH NOWAIT;
    END;

    /*Stage dm_db_index_usage_stats for this database to avoid repeated DMV scans*/
    IF OBJECT_ID(N'tempdb..#usage_stats') IS NOT NULL
    BEGIN
        TRUNCATE TABLE #usage_stats;
    END;
    ELSE
    BEGIN
        CREATE TABLE
            #usage_stats
        (
            object_id int NOT NULL,
            index_id int NOT NULL,
            user_seeks bigint NOT NULL,
            user_scans bigint NOT NULL,
            user_lookups bigint NOT NULL,
            user_updates bigint NOT NULL,
            last_user_seek datetime NULL,
            last_user_scan datetime NULL,
            last_user_lookup datetime NULL,
            last_user_update datetime NULL,
            PRIMARY KEY CLUSTERED (object_id, index_id)
        );
    END;

    INSERT
        #usage_stats WITH (TABLOCK)
    (
        object_id,
        index_id,
        user_seeks,
        user_scans,
        user_lookups,
        user_updates,
        last_user_seek,
        last_user_scan,
        last_user_lookup,
        last_user_update
    )
    SELECT
        us.object_id,
        us.index_id,
        us.user_seeks,
        us.user_scans,
        us.user_lookups,
        us.user_updates,
        us.last_user_seek,
        us.last_user_scan,
        us.last_user_lookup,
        us.last_user_update
    FROM sys.dm_db_index_usage_stats AS us
    WHERE us.database_id = @current_database_id
    AND   EXISTS
    (
        SELECT
            1/0
        FROM #filtered_objects AS fo
        WHERE fo.database_id = @current_database_id
        AND   fo.object_id = us.object_id
    );

    /*
    The @min_rows filter in this batch SUMs row_count across partitions,
    matching the object pre-filter. Comparing each partition row on its
    own meant a partitioned table whose TOTAL rows cleared @min_rows was
    still analyzed by the pre-filter but then dropped here unless some
    single partition cleared the floor alone - the two filters disagreed
    about what "@min_rows" means.

    On is_eligible_for_dedupe below: the CASE tests i.type = 1 OR
    i.is_primary_key = 1 FIRST, and that order is load bearing. A
    nonclustered primary key is type = 2, so testing type = 2 first matched
    it as an ordinary nonclustered index and the is_primary_key branch could
    never be reached for the one kind of index it was written for. That let
    primary keys into the dedupe rules, which check only
    is_unique_constraint - 0 for a primary key. Rule 5 then emitted
    CREATE UNIQUE INDEX ... WITH (DROP_EXISTING = ON) against the PK
    (Msg 1907, while the paired DISABLE of the other index still ran), and
    Rule 2 could emit ALTER INDEX ... DISABLE against it, which does not
    error: it succeeds, and silently disables every inbound foreign key
    along with it.

    Primary keys are ineligible for dedupe. UNIQUE constraints deliberately
    are NOT: they stay eligible because Rule 7 and Rule 7.5 exist to replace
    a unique constraint with an equivalent nonclustered index, and they need
    the row to do it. A primary key has no such replacement path - nothing
    should ever drop one - so it is excluded here instead.

    Excluding a PK does not cost it its compression recommendation. The
    insert that backfills #index_analysis for compression already selects
    WHERE fo.index_id = 1 OR id.is_primary_key = 1, and already renders the
    definition as ALTER TABLE ... ADD CONSTRAINT ... PRIMARY KEY
    NONCLUSTERED. That code was unreachable until this CASE was fixed.

    Keep prose out of the string literal below. Without a max type on the
    left, everything up to the first CONVERT(nvarchar(max), ...) concatenates as
    nvarchar(4000), so padding it silently truncates the batch mid-statement
    instead of failing loudly. The empty nvarchar(max) the assignment starts from
    makes the whole concatenation nvarchar(max), which is what let the
    ignore_dup_key and no_recompute columns fit.
    */
    SELECT
        @sql = CONVERT(nvarchar(max), N'') + N'
    SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

    SELECT
        database_id = @database_id,
        database_name = @database_name,
        i.object_id,
        i.index_id,
        s.schema_id,
        schema_name = s.name,
        table_name = o.name,
        index_name = ISNULL(i.name, o.name + N''.Heap''),
        column_name = c.name,
        column_id = c.column_id,
        column_bytes =
            CASE
                WHEN c.system_type_id IN (34, 35, 98, 99, 165, 167, 231, 240, 241)
                THEN 0
                ELSE c.max_length
            END,
        i.is_primary_key,
        i.is_unique,
        i.is_unique_constraint,
        is_indexed_view =
            CASE
                WHEN o.type = ''V''
                THEN 1
                ELSE 0
            END,
        is_foreign_key =
            CASE
                WHEN EXISTS
                     (
                         SELECT
                             1/0
                         FROM ' + QUOTENAME(@current_database_name) + N'.sys.foreign_key_columns AS f
                         WHERE f.parent_column_id = c.column_id
                         AND   f.parent_object_id = c.object_id
                     )
                THEN 1
                ELSE 0
            END,
        is_foreign_key_reference =
            CASE
                WHEN EXISTS
                     (
                         SELECT
                             1/0
                         FROM ' + QUOTENAME(@current_database_name) + N'.sys.foreign_key_columns AS f
                         WHERE f.referenced_column_id = c.column_id
                         AND   f.referenced_object_id = c.object_id
                     )
                THEN 1
                ELSE 0
            END,
        is_foreign_key_backing =
            CASE
                WHEN EXISTS
                     (
                         SELECT
                             1/0
                         FROM ' + QUOTENAME(@current_database_name) + N'.sys.foreign_keys AS fk
                         WHERE fk.referenced_object_id = i.object_id
                         AND   fk.key_index_id = i.index_id
                     )
                THEN 1
                ELSE 0
            END,
        ic.key_ordinal,
        ic.index_column_id,
        ic.is_descending_key,
        ic.is_included_column,
        i.filter_definition,
        is_max_length =
            CASE
                WHEN EXISTS
                     (
                         SELECT
                             1/0
                         FROM ' + QUOTENAME(@current_database_name) + N'.sys.types AS t
                         WHERE  c.system_type_id = t.system_type_id
                         AND    c.user_type_id = t.user_type_id
                         AND    t.name IN (N''varchar'', N''nvarchar'')
                         AND    c.max_length = -1
                     )
                THEN 1
                ELSE 0
            END,' +
        CASE
            WHEN @supports_optimize_for_sequential_key = 1
            THEN N'
        optimize_for_sequential_key = ISNULL(i.optimize_for_sequential_key, 0),'
            ELSE N'
        optimize_for_sequential_key = 0,'
        END + N'
        ignore_dup_key = ISNULL(i.ignore_dup_key, 0),
        no_recompute =
            CASE
                WHEN EXISTS
                     (
                         SELECT
                             1/0
                         FROM ' + QUOTENAME(@current_database_name) + N'.sys.stats AS st
                         WHERE st.object_id = i.object_id
                         AND   st.stats_id = i.index_id
                         AND   st.no_recompute = 1
                     )
                THEN 1
                ELSE 0
            END,
        allow_page_locks = ISNULL(i.allow_page_locks, 1),
        allow_row_locks = ISNULL(i.allow_row_locks, 1),' +
        CASE
            WHEN @supports_incremental_statistics = 1
            THEN N'
        is_incremental =
            CASE
                WHEN EXISTS
                     (
                         SELECT
                             1/0
                         FROM ' + QUOTENAME(@current_database_name) + N'.sys.stats AS st
                         WHERE st.object_id = i.object_id
                         AND   st.stats_id = i.index_id
                         AND   st.is_incremental = 1
                     )
                THEN 1
                ELSE 0
            END,'
            ELSE N'
        is_incremental = 0,'
        END + N'
        user_seeks = ISNULL(us.user_seeks, 0),
        user_scans = ISNULL(us.user_scans, 0),
        user_lookups = ISNULL(us.user_lookups, 0),
        user_updates = ISNULL(us.user_updates, 0),
        us.last_user_seek,
        us.last_user_scan,
        us.last_user_lookup,
        us.last_user_update,
        is_eligible_for_dedupe =
            CASE
                WHEN
                (
                     i.type = 1
                  OR i.is_primary_key = 1
                )
                THEN 0
                WHEN i.type = 2
                THEN 1
            END
    FROM ' + QUOTENAME(@current_database_name) + N'.sys.indexes AS i
    JOIN ' + QUOTENAME(@current_database_name) + N'.sys.objects AS o
      ON i.object_id = o.object_id
    JOIN ' + QUOTENAME(@current_database_name) + N'.sys.schemas AS s
      ON o.schema_id = s.schema_id
    JOIN ' + QUOTENAME(@current_database_name) + N'.sys.index_columns AS ic
      ON  i.object_id = ic.object_id
      AND i.index_id = ic.index_id
    JOIN ' + QUOTENAME(@current_database_name) +
    CONVERT
    (
        nvarchar(max),
        N'.sys.columns AS c
      ON  ic.object_id = c.object_id
      AND ic.column_id = c.column_id
    LEFT JOIN #usage_stats AS us
      ON  i.object_id = us.object_id
      AND i.index_id = us.index_id
    WHERE o.is_ms_shipped = 0
    AND   o.type IN (N''U'', N''V'')
    AND   i.type IN (1, 2)
    AND   i.is_disabled = 0
    AND   i.is_hypothetical = 0
    AND   EXISTS
    (
        SELECT
            1/0
        FROM #filtered_objects AS fo
        WHERE fo.database_id = @database_id
        AND   fo.object_id = i.object_id
    )
    AND   EXISTS
    (
        SELECT
            1/0
        FROM '
    ) + QUOTENAME(@current_database_name) +
        CONVERT
        (
            nvarchar(max),
            N'.sys.dm_db_partition_stats ps
        WHERE ps.object_id = i.object_id
        AND   ps.index_id IN (0, 1)
        GROUP BY
            ps.object_id
        HAVING
            SUM(ps.row_count) >= @min_rows
    )'
        );

    IF @object_id IS NOT NULL
    BEGIN
        IF @debug = 1
        BEGIN
            RAISERROR('adding object+id filter', 0, 0) WITH NOWAIT;
        END;

        SELECT @sql += N'
    AND   i.object_id = @object_id';
    END;

    SELECT
        @sql += CONVERT
        (
            nvarchar(max),
            N'
    AND   NOT EXISTS
    (
          SELECT
              1/0
          FROM ' + QUOTENAME(@current_database_name) + N'.sys.objects AS so
          WHERE i.object_id = so.object_id
          AND   so.is_ms_shipped = 0
          AND   so.type = N''TF''
    )
    OPTION(RECOMPILE);
    '
        );

    IF @debug = 1
    BEGIN
        PRINT SUBSTRING(@sql,    1, 4000);
        PRINT SUBSTRING(@sql, 4001, 4000);
    END;

    INSERT INTO
        #index_details
    WITH
        (TABLOCK)
    (
        database_id,
        database_name,
        object_id,
        index_id,
        schema_id,
        schema_name,
        table_name,
        index_name,
        column_name,
        column_id,
        column_bytes,
        is_primary_key,
        is_unique,
        is_unique_constraint,
        is_indexed_view,
        is_foreign_key,
        is_foreign_key_reference,
        is_foreign_key_backing,
        key_ordinal,
        index_column_id,
        is_descending_key,
        is_included_column,
        filter_definition,
        is_max_length,
        optimize_for_sequential_key,
        ignore_dup_key,
        no_recompute,
        allow_page_locks,
        allow_row_locks,
        is_incremental,
        user_seeks,
        user_scans,
        user_lookups,
        user_updates,
        last_user_seek,
        last_user_scan,
        last_user_lookup,
        last_user_update,
        is_eligible_for_dedupe
    )
    EXECUTE sys.sp_executesql
        @sql,
      N'@database_id integer,
        @database_name sysname,
        @object_id integer,
        @min_rows bigint',
        @current_database_id,
        @current_database_name,
        @object_id,
        @min_rows;

    SET @rc = ROWCOUNT_BIG();

    IF @rc = 0
    BEGIN
        IF @debug = 1
        BEGIN
            RAISERROR('No rows inserted into #index_details', 0, 0) WITH NOWAIT;
        END;
    END;

    IF @debug = 1
    BEGIN
        SELECT
            table_name = '#index_details',
            *
        FROM #index_details AS id;

        RAISERROR('Generating #partition_stats insert', 0, 0) WITH NOWAIT;
    END;

    SELECT
        @sql = N'
    SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

    SELECT
        database_id = @database_id,
        database_name = @database_name,
        x.object_id,
        x.index_id,
        x.schema_id,
        x.schema_name,
        x.table_name,
        x.index_name,
        x.partition_id,
        x.partition_number,
        x.total_rows,
        x.total_space_gb,
        x.reserved_lob_gb,
        x.reserved_row_overflow_gb,
        x.data_compression_desc,
        x.fill_factor,
        x.is_padded,
        built_on =
            ISNULL
            (
                psfg.partition_scheme_name,
                psfg.filegroup_name
            ),
        psfg.partition_function_name,
        pc.partition_columns,
        x.on_read_only_filegroup
    FROM
    (
        SELECT DISTINCT
            ps.object_id,
            ps.index_id,
            s.schema_id,
            schema_name = s.name,
            table_name = o.name,
            index_name = ISNULL(i.name, o.name + N''.Heap''),
            ps.partition_id,
            p.partition_number,
            total_rows = ps.row_count,
            total_space_gb = SUM(a.total_pages) * 8 / 1024.0 / 1024.0, /* Convert directly to GB */
            /* One dm_db_partition_stats row per partition, repeated for each allocation unit: MAX, not SUM */
            reserved_lob_gb = MAX(ps.lob_reserved_page_count) * 8. / 1024. / 1024.0, /* Convert directly to GB */
            reserved_row_overflow_gb = MAX(ps.row_overflow_reserved_page_count) * 8. / 1024. / 1024.0, /* Convert directly to GB */
            p.data_compression_desc,
            fill_factor = CONVERT(integer, i.fill_factor),
            i.is_padded,
            i.data_space_id,
            on_read_only_filegroup =
                MAX(CASE WHEN a.type = 1 AND afg.is_read_only = 1 THEN 1 ELSE 0 END)
        FROM ' + QUOTENAME(@current_database_name) + N'.sys.indexes AS i
        JOIN ' + QUOTENAME(@current_database_name) + N'.sys.objects AS o
          ON i.object_id = o.object_id
        JOIN ' + QUOTENAME(@current_database_name) + N'.sys.schemas AS s
          ON o.schema_id = s.schema_id
        JOIN ' + QUOTENAME(@current_database_name) + N'.sys.partitions AS p
          ON  i.object_id = p.object_id
          AND i.index_id = p.index_id
        JOIN ' + QUOTENAME(@current_database_name) + N'.sys.allocation_units AS a
          ON p.partition_id = a.container_id
        LEFT JOIN ' + QUOTENAME(@current_database_name) + N'.sys.filegroups AS afg
          ON afg.data_space_id = a.data_space_id
        LEFT HASH JOIN ' + QUOTENAME(@current_database_name) + N'.sys.dm_db_partition_stats AS ps
          ON p.partition_id = ps.partition_id
        WHERE o.type IN (N''U'', N''V'')
        AND   i.type IN (1, 2)
        AND   EXISTS
        (
            SELECT
                1/0
            FROM #filtered_objects AS fo
            WHERE fo.database_id = @database_id
            AND   fo.object_id = i.object_id
        )';

    IF @object_id IS NOT NULL
    BEGIN
        IF @debug = 1
        BEGIN
            RAISERROR('adding in object_id filter', 0, 0) WITH NOWAIT;
        END;

        SELECT @sql += N'
        AND   i.object_id = @object_id';
    END;

    SELECT
        @sql += N'
        GROUP BY
            ps.object_id,
            ps.index_id,
            s.schema_id,
            s.name,
            o.name,
            i.name,
            ps.partition_id,
            p.partition_number,
            ps.row_count,
            p.data_compression_desc,
            i.fill_factor,
            i.is_padded,
            i.data_space_id
    ) AS x
    OUTER APPLY
    (
        SELECT
            filegroup_name =
                fg.name,
            partition_scheme_name =
                ps.name,
            partition_function_name =
                pf.name
        FROM ' + QUOTENAME(@current_database_name) + N'.sys.filegroups AS fg
        FULL JOIN ' + QUOTENAME(@current_database_name) + N'.sys.partition_schemes AS ps
          ON ps.data_space_id = fg.data_space_id
        LEFT JOIN ' + QUOTENAME(@current_database_name) + N'.sys.partition_functions AS pf
          ON pf.function_id = ps.function_id
        WHERE x.data_space_id = fg.data_space_id
        OR    x.data_space_id = ps.data_space_id
    ) AS psfg
    OUTER APPLY
    (
        SELECT
            partition_columns =
                STUFF
                (
                  (
                    SELECT
                        N'', '' +
                        QUOTENAME(c.name)
                    FROM ' + QUOTENAME(@current_database_name) + N'.sys.index_columns AS ic
                    JOIN ' + QUOTENAME(@current_database_name) + N'.sys.columns AS c
                      ON c.object_id = ic.object_id
                     AND c.column_id = ic.column_id
                    WHERE ic.object_id = x.object_id
                    AND   ic.index_id = x.index_id
                    AND   ic.partition_ordinal > 0
                    ORDER BY
                        ic.partition_ordinal
                    FOR
                        XML
                        PATH(''''),
                        TYPE
                  ).value(''.'', ''nvarchar(max)''),
                  1,
                  2,
                  ''''
                )
    ) AS pc
    OPTION(RECOMPILE);
    ';

    IF @debug = 1
    BEGIN
        PRINT SUBSTRING(@sql,    1, 4000);
        PRINT SUBSTRING(@sql, 4001, 4000);
    END;

    INSERT INTO
        #partition_stats WITH(TABLOCK)
    (
        database_id,
        database_name,
        object_id,
        index_id,
        schema_id,
        schema_name,
        table_name,
        index_name,
        partition_id,
        partition_number,
        total_rows,
        total_space_gb,
        reserved_lob_gb,
        reserved_row_overflow_gb,
        data_compression_desc,
        fill_factor,
        is_padded,
        built_on,
        partition_function_name,
        partition_columns,
        on_read_only_filegroup
    )
    EXECUTE sys.sp_executesql
        @sql,
      N'@database_id integer,
        @database_name sysname,
        @object_id integer',
        @current_database_id,
        @current_database_name,
        @object_id;

    SET @rc = ROWCOUNT_BIG();

    IF @rc = 0
    BEGIN
        IF @debug = 1
        BEGIN
            RAISERROR('No rows inserted into #partition_stats', 0, 0) WITH NOWAIT;
        END;
    END;

    /*
    Count each table's rows from its heap or clustered index. #partition_stats
    only holds rowstore indexes, so it has no count for a heap or for a table
    with a clustered columnstore index.
    */
    SELECT
        @sql = N'
    SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

    SELECT
        ps.object_id,
        table_rows =
            SUM(ps.row_count)
    FROM ' + QUOTENAME(@current_database_name) + N'.sys.dm_db_partition_stats AS ps
    WHERE ps.index_id IN (0, 1)
    AND EXISTS
    (
        SELECT
            1/0
        FROM #filtered_objects AS fo
        WHERE fo.database_id = @database_id
        AND   fo.object_id = ps.object_id
    )
    GROUP BY
        ps.object_id
    OPTION(RECOMPILE);
    ';

    IF @debug = 1
    BEGIN
        PRINT SUBSTRING(@sql, 1, 4000);
    END;

    INSERT INTO
        #table_rows WITH(TABLOCK)
    (
        object_id,
        table_rows
    )
    EXECUTE sys.sp_executesql
        @sql,
      N'@database_id integer',
        @current_database_id;

    /*
    Build the WITH (...) options of each index as it was, for the
    original_index_definition column: its own fill factor and pad_index
    setting, and its data compression. An index whose partitions differ in
    compression gets one DATA_COMPRESSION ... ON PARTITIONS clause per
    setting. The scripts this procedure generates set FILLFACTOR = 100 on
    purpose and do not read this column.
    */
    UPDATE
        ps
    SET
        ps.index_options =
            STUFF
            (
                CASE
                    WHEN ps.fill_factor NOT IN (0, 100)
                    THEN N', FILLFACTOR = ' +
                         CONVERT(nvarchar(10), ps.fill_factor)
                    ELSE N''
                END +
                CASE
                    WHEN ps.is_padded = 1
                    THEN N', PAD_INDEX = ON'
                    ELSE N''
                END +
                ISNULL
                (
                    (
                        SELECT
                            N', DATA_COMPRESSION = ' +
                            dc.data_compression_desc +
                            CASE
                                WHEN dc.setting_count > 1
                                THEN N' ON PARTITIONS (' +
                                     STUFF
                                     (
                                       (
                                         SELECT
                                             N', ' +
                                             CONVERT(nvarchar(10), pn.partition_number)
                                         FROM #partition_stats AS pn
                                         WHERE pn.database_id = ps.database_id
                                         AND   pn.object_id = ps.object_id
                                         AND   pn.index_id = ps.index_id
                                         AND   pn.data_compression_desc = dc.data_compression_desc
                                         ORDER BY
                                             pn.partition_number
                                         FOR
                                             XML
                                             PATH(''),
                                             TYPE
                                       ).value('text()[1]', 'nvarchar(max)'),
                                       1,
                                       2,
                                       ''
                                     ) +
                                     N')'
                                ELSE N''
                            END
                        FROM
                        (
                            SELECT
                                pd.data_compression_desc,
                                setting_count = COUNT_BIG(*) OVER ()
                            FROM
                            (
                                SELECT DISTINCT
                                    pc.data_compression_desc
                                FROM #partition_stats AS pc
                                WHERE pc.database_id = ps.database_id
                                AND   pc.object_id = ps.object_id
                                AND   pc.index_id = ps.index_id
                            ) AS pd
                        ) AS dc
                        /* A plain uncompressed index has nothing to record */
                        WHERE NOT
                        (
                            dc.setting_count = 1
                            AND dc.data_compression_desc = N'NONE'
                        )
                        ORDER BY
                            dc.data_compression_desc
                        FOR
                            XML
                            PATH(''),
                            TYPE
                    ).value('text()[1]', 'nvarchar(max)'),
                    N''
                ),
                1,
                2,
                N''
            )
    FROM #partition_stats AS ps
    WHERE ps.database_id = @current_database_id
    OPTION(RECOMPILE);

    /* Roll the partition rows up to one size and row count per index, once */
    INSERT INTO
        #partition_rollup
    WITH
        (TABLOCK)
    (
        database_id,
        object_id,
        index_id,
        index_hash,
        total_rows,
        total_space_gb,
        compressible_space_gb
    )
    SELECT
        ps.database_id,
        ps.object_id,
        ps.index_id,
        ps.index_hash,
        total_rows = SUM(ps.total_rows),
        total_space_gb = SUM(ps.total_space_gb),
        /* Page compression leaves LOB and row-overflow pages as they are */
        compressible_space_gb =
            SUM
            (
                CASE
                    WHEN ps.data_compression_desc = N'NONE'
                    AND  ps.total_space_gb > ISNULL(ps.reserved_lob_gb, 0) + ISNULL(ps.reserved_row_overflow_gb, 0)
                    THEN ps.total_space_gb - ISNULL(ps.reserved_lob_gb, 0) - ISNULL(ps.reserved_row_overflow_gb, 0)
                    ELSE 0
                END
            )
    FROM #partition_stats AS ps
    GROUP BY
        ps.database_id,
        ps.object_id,
        ps.index_id,
        ps.index_hash
    OPTION(RECOMPILE);

    IF @debug = 1
    BEGIN
        SELECT
            table_name = '#partition_stats',
            *
        FROM #partition_stats AS ps
        OPTION(RECOMPILE);

        SELECT
            table_name = '#partition_rollup',
            pr.*
        FROM #partition_rollup AS pr
        OPTION(RECOMPILE);

        RAISERROR('Performing #index_analysis insert', 0, 0) WITH NOWAIT;
    END;

    /*
    A page compressed row holds less than 8060 bytes, about 4 bytes less for
    each column. A clustered index carries every stored column of the table, a
    nonclustered index its own columns and the clustering key.
    */
    SELECT
        @sql = N'
    SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

    UPDATE
        ce
    SET
        ce.can_compress = 0,
        ce.reason = N''Index row is too wide for page compression''
    FROM #compression_eligibility AS ce
    CROSS APPLY
    (
        SELECT
            row_bytes =
                SUM
                (
                    CASE
                        WHEN c.system_type_id IN (34, 35, 98, 99, 165, 167, 231, 240, 241)
                        THEN 0
                        ELSE CONVERT(integer, c.max_length)
                    END
                ),
            column_count = COUNT_BIG(*)
        FROM ' + QUOTENAME(@current_database_name) + N'.sys.columns AS c
        WHERE c.object_id = ce.object_id
        AND
        (
            EXISTS
            (
                SELECT
                    1/0
                FROM ' + QUOTENAME(@current_database_name) + N'.sys.index_columns AS ic
                WHERE ic.object_id = c.object_id
                AND   ic.column_id = c.column_id
                AND
                (
                     ic.index_id = ce.index_id
                  OR
                     (
                         ic.index_id = 1
                     AND (ic.key_ordinal > 0 OR ic.partition_ordinal > 0)
                     )
                )
            )
            OR
            (
                ce.index_id = 1
            AND NOT EXISTS
                (
                    SELECT
                        1/0
                    FROM ' + QUOTENAME(@current_database_name) + N'.sys.computed_columns AS cc
                    WHERE cc.object_id = c.object_id
                    AND   cc.column_id = c.column_id
                    AND   cc.is_persisted = 0
                )
            )
        )
    ) AS w
    WHERE ce.can_compress = 1
    AND   w.row_bytes + 4 * w.column_count + 20 > 8060
    OPTION(RECOMPILE);
    ';

    IF @debug = 1
    BEGIN
        PRINT @sql;
    END;

    EXECUTE sys.sp_executesql
        @sql;

    /* An index with a partition on a read-only filegroup cannot be rebuilt (Msg 1924) */
    UPDATE
        ce
    SET
        ce.reason = N'Index has a partition on a read-only filegroup',
        ce.read_only_filegroup = ce.can_compress,
        ce.can_compress = 0
    FROM #compression_eligibility AS ce
    WHERE EXISTS
    (
        SELECT
            1/0
        FROM #partition_stats AS ps
        WHERE ps.database_id = ce.database_id
        AND   ps.object_id = ce.object_id
        AND   ps.index_id = ce.index_id
        AND   ps.on_read_only_filegroup = 1
    )
    OPTION(RECOMPILE);

    /* Already compressed indexes have no row yet, and are reported too */
    INSERT INTO
        #compression_eligibility
    WITH
        (TABLOCK)
    (
        database_id,
        database_name,
        schema_id,
        schema_name,
        object_id,
        table_name,
        index_id,
        index_name,
        can_compress,
        reason
    )
    SELECT DISTINCT
        ps.database_id,
        ps.database_name,
        ps.schema_id,
        ps.schema_name,
        ps.object_id,
        ps.table_name,
        ps.index_id,
        ps.index_name,
        can_compress = 0,
        reason = N'Index has a partition on a read-only filegroup'
    FROM #partition_stats AS ps
    WHERE ps.on_read_only_filegroup = 1
    AND   NOT EXISTS
    (
        SELECT
            1/0
        FROM #compression_eligibility AS ce
        WHERE ce.database_id = ps.database_id
        AND   ce.object_id = ps.object_id
        AND   ce.index_id = ps.index_id
    )
    OPTION(RECOMPILE);

    INSERT INTO
        #index_analysis
    WITH
        (TABLOCK)
    (
        database_id,
        database_name,
        schema_id,
        schema_name,
        table_name,
        object_id,
        index_id,
        index_name,
        is_unique,
        key_columns,
        included_columns,
        filter_definition,
        original_index_definition
    )
    SELECT
        @current_database_id,
        database_name = @current_database_name,
        id1.schema_id,
        id1.schema_name,
        id1.table_name,
        id1.object_id,
        id1.index_id,
        id1.index_name,
        id1.is_unique,
        key_columns =
            STUFF
            (
              (
                SELECT
                    N', ' +
                    QUOTENAME(id2.column_name) +
                    CASE
                        WHEN id2.is_descending_key = 1
                        THEN N' DESC'
                        ELSE N''
                    END
                FROM #index_details id2
                WHERE id2.object_id = id1.object_id
                AND   id2.index_id = id1.index_id
                AND   id2.is_included_column = 0
                /*
                   A partitioned index's partitioning column rides along at
                   key_ordinal = 0 when it is not a real key. Without this it was
                   emitted as a phantom LEADING key, corrupting rebuilt indexes
                   and poisoning duplicate/subset hashing.
                */
                AND   id2.key_ordinal > 0
                GROUP BY
                    id2.column_name,
                    id2.is_descending_key,
                    id2.key_ordinal
                ORDER BY
                    id2.key_ordinal
                FOR
                    XML
                    PATH(''),
                    TYPE
              ).value('text()[1]','nvarchar(max)'),
              1,
              2,
              ''
            ),
        included_columns =
            STUFF
            (
              (
                SELECT
                    N', ' +
                    QUOTENAME(id2.column_name)
                FROM #index_details id2
                WHERE id2.object_id = id1.object_id
                AND   id2.index_id = id1.index_id
                AND   id2.is_included_column = 1
                GROUP BY
                    id2.column_name
                ORDER BY
                    id2.column_name
                FOR
                    XML
                    PATH(''),
                    TYPE
              ).value('text()[1]','nvarchar(max)'),
              1,
              2,
              ''
            ),
        id1.filter_definition,
        /* Store the original index definition for validation */
        original_index_definition =
            CASE
                /* For unique constraints, use ALTER TABLE ADD CONSTRAINT syntax */
                WHEN id1.is_unique_constraint = 1
                THEN
                    N'ALTER TABLE ' +
                    QUOTENAME(@current_database_name) +
                    N'.' +
                    QUOTENAME(id1.schema_name) +
                    N'.' +
                    QUOTENAME(id1.table_name) +
                    N' ADD CONSTRAINT ' +
                    QUOTENAME(id1.index_name) +
                    N' UNIQUE ('
                /* For regular indexes, use CREATE INDEX syntax */
                ELSE
                    N'CREATE ' +
                    CASE
                        WHEN id1.is_unique = 1
                        THEN N'UNIQUE '
                    ELSE N''
                    END +
                    CASE
                        WHEN id1.index_id = 1
                        THEN N'CLUSTERED '
                        WHEN id1.index_id > 1
                        THEN N'NONCLUSTERED '
                        ELSE N''
                    END +
                    N'INDEX ' +
                    QUOTENAME(id1.index_name) +
                    N' ON ' +
                    QUOTENAME(@current_database_name) +
                    N'.' +
                    QUOTENAME(id1.schema_name) +
                    N'.' +
                    QUOTENAME(id1.table_name) +
                    N' ('
            END +
            STUFF
            (
                (
                    SELECT
                        N', ' +
                        QUOTENAME(id2.column_name) +
                        CASE
                            WHEN id2.is_descending_key = 1
                            THEN N' DESC'
                            ELSE N''
                        END
                    FROM #index_details id2
                    WHERE id2.object_id = id1.object_id
                    AND   id2.index_id = id1.index_id
                    AND   id2.is_included_column = 0
                    /*
                       A partitioned index's partitioning column rides along at
                       key_ordinal = 0 when it is not a real key. Without this it was
                       emitted as a phantom LEADING key, corrupting rebuilt indexes
                       and poisoning duplicate/subset hashing.
                    */
                    AND   id2.key_ordinal > 0
                    GROUP BY
                        id2.column_name,
                        id2.is_descending_key,
                        id2.key_ordinal
                    ORDER BY
                        id2.key_ordinal
                    FOR
                        XML
                        PATH(''),
                        TYPE
                ).value('text()[1]','nvarchar(max)'),
                1,
                2,
                ''
            ) +
            N')' +
            CASE
                WHEN EXISTS
                (
                    SELECT
                        1/0
                    FROM #index_details id3
                    WHERE id3.object_id = id1.object_id
                    AND   id3.index_id = id1.index_id
                    AND   id3.is_included_column = 1
                )
                THEN N' INCLUDE (' +
                    STUFF
                    (
                        (
                            SELECT
                                N', ' +
                                QUOTENAME(id4.column_name)
                            FROM #index_details id4
                            WHERE id4.object_id = id1.object_id
                            AND   id4.index_id = id1.index_id
                            AND   id4.is_included_column = 1
                            GROUP BY
                                id4.column_id,
                                id4.column_name
                            ORDER BY
                                id4.column_id,
                                id4.column_name
                            FOR
                                XML
                                PATH(''),
                                TYPE
                        ).value('text()[1]','nvarchar(max)'),
                        1,
                        2,
                        ''
                    ) +
                    N')'
                ELSE N''
            END +
            CASE
                WHEN id1.filter_definition IS NOT NULL
                THEN N' WHERE ' + id1.filter_definition
                ELSE N''
            END +
            /* The index's own options: compression, fill factor, pad_index */
            CASE
                WHEN psfg.index_options > N''
                THEN N' WITH (' +
                     psfg.index_options +
                     N')'
                ELSE N''
            END +
            /* Place the index back on its own filegroup or partition scheme */
            CASE
                WHEN psfg.partition_function_name IS NOT NULL
                THEN N' ON ' +
                     QUOTENAME(psfg.built_on) +
                     N'(' +
                     ISNULL(psfg.partition_columns, N'') +
                     N')'
                WHEN psfg.built_on IS NOT NULL
                THEN N' ON ' +
                     QUOTENAME(psfg.built_on)
                ELSE N''
            END +
            N';'
    FROM #index_details id1
    LEFT JOIN
    (
        /* One row per index carrying its storage/partition layout */
        SELECT
            ps.index_hash,
            ps.built_on,
            ps.partition_function_name,
            ps.partition_columns,
            ps.index_options
        FROM #partition_stats AS ps
        GROUP BY
            ps.index_hash,
            ps.built_on,
            ps.partition_function_name,
            ps.partition_columns,
            ps.index_options
    ) AS psfg
      ON psfg.index_hash = id1.index_hash
    WHERE id1.is_eligible_for_dedupe = 1
    GROUP BY
        id1.schema_name,
        id1.schema_id,
        id1.table_name,
        id1.index_name,
        id1.index_id,
        id1.is_unique,
        id1.object_id,
        id1.index_id,
        id1.filter_definition,
        id1.is_unique_constraint,
        psfg.built_on,
        psfg.partition_function_name,
        psfg.partition_columns,
        psfg.index_options
    OPTION(RECOMPILE);

    SET @rc = ROWCOUNT_BIG();

    IF @rc = 0
    BEGIN
        IF @debug = 1
        BEGIN
            RAISERROR('No rows inserted into #index_analysis', 0, 0) WITH NOWAIT;
        END;
    END;

    IF @debug = 1
    BEGIN
        SELECT
            table_name = '#index_analysis',
            ia.*
        FROM #index_analysis AS ia
        OPTION(RECOMPILE);

        RAISERROR('Starting updates', 0, 0) WITH NOWAIT;
    END;

    /* Calculate index priority scores based on actual columns that exist */
    UPDATE
        #index_analysis
    SET
        #index_analysis.index_priority =
            CASE
                WHEN #index_analysis.index_id = 1
                THEN 1000  /* Clustered indexes get highest priority */
                ELSE 0
            END
            +
            CASE
                /* Unique indexes get high priority, but reduce priority for unique constraints */
                WHEN #index_analysis.is_unique = 1 AND NOT EXISTS
                (
                    SELECT
                        1/0
                    FROM #index_details AS id_uc
                    WHERE id_uc.index_hash = #index_analysis.index_hash
                    AND   id_uc.is_unique_constraint = 1
                ) THEN 500
                /* Unique constraints get lower priority */
                WHEN #index_analysis.is_unique = 1 AND EXISTS
                (
                    SELECT
                        1/0
                    FROM #index_details AS id_uc
                    WHERE id_uc.index_hash = #index_analysis.index_hash
                    AND   id_uc.is_unique_constraint = 1
                ) THEN 50
                ELSE 0
            END
            +
            CASE
                WHEN EXISTS
                (
                    SELECT
                        1/0
                    FROM #index_details AS id
                    WHERE id.index_hash = #index_analysis.index_hash
                    AND   id.user_seeks > 0
                ) THEN 200
                ELSE 0
            END  /* Indexes with seeks get priority */
            +
            CASE
                WHEN EXISTS
                (
                    SELECT
                        1/0
                    FROM #index_details AS id
                    WHERE id.index_hash = #index_analysis.index_hash
                    AND   id.user_scans > 0
                ) THEN 100 ELSE 0
            END /* Indexes with scans get some priority */
            +
            CASE
                WHEN #index_analysis.included_columns IS NOT NULL
                AND  LEN(#index_analysis.included_columns) > 0
                THEN 50  /* Indexes with includes get priority over those without */
                ELSE 0
            END /* Prefer indexes with included columns */
            +
            /*
            Two properties the score could not see, so a pair holding one of them was
            settled on index_name - by the alphabet (#917, #916). A foreign key is backed
            by this index, and IGNORE_DUP_KEY decides what an insert of a duplicate key
            does. Removing either structure changes something a caller did not ask to
            change: the key gets disabled with its backing index, or inserts that used to
            skip a duplicate start failing.

            Where the two terms sit, and why:

            Each has to outrank every term that can DIFFER between the two structures of
            a pair, which is the seek (200), the scan (100) and the include (50) terms,
            350 together. 400 clears that.

            The foreign key term then has to outrank the IGNORE_DUP_KEY one plus those
            three, 750, because the ORDER of the two decides the case where one structure
            backs a key and the other skips duplicates. Measured on SQL Server 2022 CU27:
            keeping the index the key is backed by and giving it IGNORE_DUP_KEY leaves the
            key enabled and trusted, still skips a duplicate parent key, and still refuses
            an orphan child with 547 - while keeping the other one and disabling this one
            makes that same insert fail with 2601. So 800.

            Neither term reaches the clustered index's 1000 on its own. Their SUM can pass
            it, and that is not reachable: a clustered index and a primary key carry
            is_eligible_for_dedupe = 0 and never enter a pair. Keeping the sums under 1000
            is not possible anyway - the ordering above forces the foreign key term past
            700, and a unique index already carries 500.
            */
            CASE
                WHEN EXISTS
                (
                    SELECT
                        1/0
                    FROM #index_details AS id_fkb
                    WHERE id_fkb.index_hash = #index_analysis.index_hash
                    AND   id_fkb.is_foreign_key_backing = 1
                ) THEN 800
                ELSE 0
            END /* A foreign key is backed by this index */
            +
            CASE
                WHEN EXISTS
                (
                    SELECT
                        1/0
                    FROM #index_details AS id_idk
                    WHERE id_idk.index_hash = #index_analysis.index_hash
                    AND   id_idk.ignore_dup_key = 1
                ) THEN 400
                ELSE 0
            END /* This structure is the one that skips a duplicate key */
    WHERE #index_analysis.database_id = @current_database_id
    OPTION(RECOMPILE);

    IF @debug = 1
    BEGIN
        SELECT
            table_name = '#index_analysis after priority score',
            ia.*
        FROM #index_analysis AS ia
        OPTION(RECOMPILE);
    END;

    /* An index with a partition on a read-only filegroup takes no part in the rules below */
    UPDATE
        ia
    SET
        ia.meets_usage_floor = 0
    FROM #index_analysis AS ia
    WHERE EXISTS
    (
        SELECT
            1/0
        FROM #partition_stats AS ps
        WHERE ps.index_hash = ia.index_hash
        AND   ps.on_read_only_filegroup = 1
    )
    AND   ia.database_id = @current_database_id
    OPTION(RECOMPILE);

    /*
    Rule 1: Identify unused indexes

    The skip is per database: a database restored or created 7 days ago or
    less has too little usage data to call anything unused, even on a server
    that has been up for months. The warning label follows the same window.
    When the window is the server start, the label is the same as ever.
    */
    SELECT
        @usage_window_days = ISNULL(d.usage_window_days, CONVERT(integer, @uptime_days)),
        @usage_since_server_start =
            CASE
                WHEN d.usage_since_reason LIKE N'Server start%'
                THEN 1
                ELSE 0
            END,
        @skip_unused_rule = ISNULL(d.skip_unused_rule, 0)
    FROM #databases AS d
    WHERE d.database_id = @current_database_id
    OPTION(RECOMPILE);

    IF  @dedupe_only = 0
    AND @skip_unused_rule = 0
    BEGIN
        /*
        A new table, or an index built lately, has had too little time to be read.
        This runs in the target database, because STATS_DATE only sees that one.
        "Built lately" needs more than the statistics date, which maintenance
        also moves: either no usage row, or a disabled index beside it with the
        same first key column, which is what a merge leaves.
        */
        IF OBJECT_ID(N'tempdb..#index_ages') IS NOT NULL
        BEGIN
            TRUNCATE TABLE #index_ages;
        END;
        ELSE
        BEGIN
            CREATE TABLE
                #index_ages
            (
                object_id integer NOT NULL,
                index_id integer NOT NULL,
                table_age_days integer NOT NULL,
                built_lately bit NOT NULL,
                PRIMARY KEY CLUSTERED (object_id, index_id)
            );
        END;

        SELECT
            @sql = CONVERT(nvarchar(max), N'') + N'
        SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

        INSERT
            #index_ages
        WITH
            (TABLOCK)
        (
            object_id,
            index_id,
            table_age_days,
            built_lately
        )
        SELECT
            i.object_id,
            i.index_id,
            table_age_days =
                DATEDIFF(SECOND, o.create_date, SYSDATETIME()) / 86400,
            built_lately =
                CASE
                    WHEN DATEDIFF(SECOND, STATS_DATE(i.object_id, i.index_id), SYSDATETIME()) / 86400 <= 7
                    AND
                    (
                        NOT EXISTS
                        (
                            SELECT
                                1/0
                            FROM #usage_stats AS us
                            WHERE us.object_id = i.object_id
                            AND   us.index_id = i.index_id
                        )
                     OR EXISTS
                        (
                            SELECT
                                1/0
                            FROM sys.indexes AS di
                            JOIN sys.index_columns AS dc
                              ON  dc.object_id = di.object_id
                              AND dc.index_id = di.index_id
                              AND dc.key_ordinal = 1
                            JOIN sys.index_columns AS ic
                              ON  ic.object_id = dc.object_id
                              AND ic.column_id = dc.column_id
                              AND ic.key_ordinal = 1
                            WHERE di.object_id = i.object_id
                            AND   di.type = 2
                            AND   di.is_disabled = 1
                            AND   ic.index_id = i.index_id
                        )
                    )
                    THEN 1
                    ELSE 0
                END
        FROM sys.indexes AS i
        JOIN sys.objects AS o
          ON o.object_id = i.object_id
        WHERE EXISTS
        (
            SELECT
                1/0
            FROM #index_analysis AS ia
            WHERE ia.database_id = @database_id
            AND   ia.object_id = i.object_id
            AND   ia.index_id = i.index_id
        )
        OPTION(RECOMPILE);

        SELECT
            @oldest_recorded_use = MIN(v.last_use)
        FROM sys.dm_db_index_usage_stats AS us
        JOIN sys.tables AS t
          ON t.object_id = us.object_id
        CROSS APPLY
        (
            VALUES
                (us.last_user_seek),
                (us.last_user_scan),
                (us.last_user_lookup),
                (us.last_user_update)
        ) AS v (last_use)
        WHERE us.database_id = @database_id
        AND   t.is_ms_shipped = 0
        OPTION(RECOMPILE);',
            @target_executesql =
                QUOTENAME(@current_database_name) + N'.sys.sp_executesql',
            @oldest_recorded_use = NULL;

        IF @debug = 1
        BEGIN
            PRINT SUBSTRING(@sql, 1, 4000);
            PRINT SUBSTRING(@sql, 4001, 4000);
        END;

        EXECUTE @target_executesql
            @sql,
          N'@database_id integer,
            @oldest_recorded_use datetime OUTPUT',
            @current_database_id,
            @oldest_recorded_use OUTPUT;

        /*
        The numbers can be emptied without moving the usage window. A recent
        oldest use, or none at all, under a long window says it may have
        happened. A quiet database looks the same, so this warns and no more.
        */
        SELECT
            @usage_maybe_emptied =
                CASE
                    WHEN @usage_window_days > 7
                    AND
                    (
                        @oldest_recorded_use IS NULL
                     OR DATEDIFF(SECOND, @oldest_recorded_use, SYSDATETIME()) / 86400 <= 7
                    )
                    THEN 1
                    ELSE 0
                END;

        IF @usage_maybe_emptied = 1
        BEGIN
            UPDATE
                d
            SET
                d.usage_since_reason =
                    d.usage_since_reason +
                    ISNULL
                    (
                        N'. Oldest use recorded is ' + CONVERT(nvarchar(10), @oldest_recorded_use, 23),
                        N'. No use of a user table is recorded'
                    ) +
                    N', so the usage numbers may have been emptied (' +
                    CASE
                        WHEN EXISTS
                             (
                                 SELECT
                                     1/0
                                 FROM sys.databases AS sd
                                 WHERE sd.database_id = d.database_id
                                 AND   sd.replica_id IS NOT NULL
                             )
                        THEN N'failover, READ_COMMITTED_SNAPSHOT change, READ_ONLY change, snapshot revert, OFFLINE and ONLINE)'
                        ELSE N'READ_COMMITTED_SNAPSHOT change, READ_ONLY change, snapshot revert, OFFLINE and ONLINE, failover)'
                    END
            FROM #databases AS d
            WHERE d.database_id = @current_database_id
            OPTION(RECOMPILE);
        END;

        UPDATE
            #index_analysis
        SET
            #index_analysis.consolidation_rule =
                CASE
                    WHEN EXISTS
                         (
                             SELECT
                                 1/0
                             FROM #index_ages AS ag
                             WHERE ag.object_id = #index_analysis.object_id
                             AND   ag.index_id = #index_analysis.index_id
                             AND   ag.table_age_days < 14
                         )
                    THEN 'Unused Index (WARNING: Table < 14 days old - usage data may be incomplete)'
                    WHEN @usage_maybe_emptied = 1
                    THEN 'Unused Index (WARNING: Usage numbers may have been emptied - usage data may be incomplete)'
                    WHEN @usage_window_days < 14
                    AND  @usage_since_server_start = 1
                    THEN 'Unused Index (WARNING: Server uptime < 14 days - usage data may be incomplete)'
                    WHEN @usage_window_days < 14
                    THEN 'Unused Index (WARNING: Database usage window < 14 days - usage data may be incomplete)'
                    ELSE 'Unused Index'
                END,
            #index_analysis.action = N'DISABLE'
        WHERE EXISTS
        (
            SELECT
                1/0
            FROM #index_details id
            WHERE id.index_hash = #index_analysis.index_hash
            AND   id.user_seeks = 0
            AND   id.user_scans = 0
            AND   id.user_lookups = 0
            AND   id.is_primary_key = 0  /* Don't disable primary keys */
            AND   id.is_unique_constraint = 0  /* Don't disable unique constraints */
            AND   id.is_unique = 0  /* Don't disable plain unique indexes — they enforce uniqueness even without a constraint */
            AND   id.is_eligible_for_dedupe = 1 /* Only eligible indexes */
        )
        AND #index_analysis.index_id <> 1 /* Don't disable clustered indexes */
        AND #index_analysis.meets_usage_floor = 1 /* Read-only filegroup */
        AND #index_analysis.database_id = @current_database_id
        AND NOT EXISTS
        (
            SELECT
                1/0
            FROM #index_ages AS ag
            WHERE ag.object_id = #index_analysis.object_id
            AND   ag.index_id = #index_analysis.index_id
            AND
            (
                ag.table_age_days <= 7
             OR ag.built_lately = 1
            )
        )
        OPTION(RECOMPILE);
    END;

    IF @debug = 1
    BEGIN
        SELECT
            table_name = '#index_analysis after rule 1',
            ia.*
        FROM #index_analysis AS ia
        OPTION(RECOMPILE);
    END;

    /*
    Apply @min_reads / @min_writes per index, not just per object.

    The filter that built #filtered_objects only asks whether a TABLE clears the
    floors: it groups sys.dm_db_index_usage_stats by object_id, summing usage
    across every index on the object. A table busy enough to qualify dragged in
    all of its indexes with it, including ones nowhere near the floor the caller
    asked for, which is not what '@min_reads: only look at indexes with a
    minimum number of reads' promises.

    This marks rather than deletes, and it sits between Rule 1 and the dedupe
    rules. Both of those are deliberate:

      - Marking keeps the row. Compression analysis reaches nonclustered indexes
        through #index_analysis, and compression eligibility has nothing to do
        with usage: an index can be far too cold to bother deduping and still be
        worth compressing. Deleting the row would take its compression
        recommendation with it.
      - Rule 1 (unused indexes) has already run, and it does not look at this
        flag, so a never-read index is still reported as unused. Screening ahead
        of Rule 1 would make it unreachable: Rule 1's predicate is reads = 0,
        which is a strict subset of everything a reads floor removes, so
        @min_reads alone would silently switch unused-index detection off.

    An index clears the screen if it meets EITHER floor, matching the object
    filter's OR, with each term gated on its own threshold being set so that
    passing only @min_reads doesn't leave user_updates >= 0 as an always-true
    escape hatch on the write side.
    */
    IF  @min_reads > 0
    OR  @min_writes > 0
    BEGIN
        UPDATE
            ia
        SET
            ia.meets_usage_floor = 0
        FROM #index_analysis AS ia
        WHERE EXISTS
        (
            SELECT
                1/0
            FROM #index_details AS id
            WHERE id.index_hash = ia.index_hash
            AND   NOT
            (
                (
                        @min_reads > 0
                    AND (id.user_seeks + id.user_scans + id.user_lookups) >= @min_reads
                )
                OR
                (
                        @min_writes > 0
                    AND id.user_updates >= @min_writes
                )
            )
        )
        AND   ia.database_id = @current_database_id
        OPTION(RECOMPILE);

        SET @rc = ROWCOUNT_BIG();

        IF @debug = 1
        BEGIN
            RAISERROR('Index-level reads/writes filter excluded %I64d indexes from dedupe analysis', 0, 0, @rc) WITH NOWAIT;
        END;
    END;

    /*
    Keep two kinds of index out of the dedupe and merge rules, with the same
    flag the floors above use, and for the same reasons: Rule 1 has already
    run, and compression analysis does not look at it.

      - An index on a graph pseudo-column ($node_id, $from_id, $to_id and so
        on). Those columns reach #index_details under internal names, so a
        MERGE script written from them fails with Msg 13908 while the paired
        DISABLE of the narrower index still runs, and the index that carried
        the INCLUDE is gone with no replacement. sys.columns.graph_type only
        exists on SQL Server 2017 and later, so the test is added to the
        statement only where it exists.
      - The KEY INDEX of a full-text index. A duplicate unique index can pair
        with it, and nothing stops ALTER INDEX ... DISABLE on it the way
        DROP is refused (Msg 7613), which would break the full-text index.
      - The unique index or constraint that Change Data Capture names in
        cdc.change_tables, which cannot be disabled or dropped (Msg 22983,
        22979). The cdc schema only exists where CDC has been enabled.
    */
    SELECT
        @sql = N'
    SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

    UPDATE
        ia
    SET
        ia.meets_usage_floor = 0
    FROM #index_analysis AS ia
    WHERE ia.database_id = @current_database_id
    AND
    (
        EXISTS
        (
            SELECT
                1/0
            FROM ' + QUOTENAME(@current_database_name) + N'.sys.fulltext_indexes AS fi
            WHERE fi.object_id = ia.object_id
            AND   fi.unique_index_id = ia.index_id
        )' +
        CASE
            WHEN HAS_PERMS_BY_NAME(QUOTENAME(@current_database_name) + N'.cdc.change_tables', N'OBJECT', N'SELECT') = 1
            THEN N'
        OR EXISTS
        (
            SELECT
                1/0
            FROM ' + QUOTENAME(@current_database_name) + N'.cdc.change_tables AS ct
            JOIN ' + QUOTENAME(@current_database_name) + N'.sys.indexes AS ci
              ON  ci.object_id = ct.source_object_id
              AND ci.name = ct.index_name
            WHERE ci.object_id = ia.object_id
            AND   ci.index_id = ia.index_id
        )'
            ELSE N''
        END +
        CASE
            WHEN @supports_graph_tables = 1
            THEN N'
        OR EXISTS
        (
            SELECT
                1/0
            FROM ' + QUOTENAME(@current_database_name) + N'.sys.index_columns AS ic
            JOIN ' + QUOTENAME(@current_database_name) + N'.sys.columns AS c
              ON  c.object_id = ic.object_id
              AND c.column_id = ic.column_id
            WHERE ic.object_id = ia.object_id
            AND   ic.index_id = ia.index_id
            AND   c.graph_type IS NOT NULL
        )'
            ELSE N''
        END + N'
    )
    OPTION(RECOMPILE);';

    IF @debug = 1
    BEGIN
        PRINT SUBSTRING(@sql, 1, 4000);
    END;

    EXECUTE sys.sp_executesql
        @sql,
      N'@current_database_id integer',
        @current_database_id;

    /* Rule 2: Exact duplicates - matching key columns and includes */
    UPDATE
        ia1
    SET
        ia1.consolidation_rule = N'Exact Duplicate',
        ia1.target_index_name =
            CASE
                WHEN ia1.index_name = winner.index_name
                THEN NULL  /* This index is the keeper */
                ELSE winner.index_name  /* The keeper replaces this index */
            END,
        ia1.action =
            CASE
                WHEN ia1.index_name = winner.index_name
                THEN N'KEEP'  /* This index is the keeper */
                ELSE N'DISABLE'  /* Other index gets disabled */
            END
    FROM #index_analysis AS ia1
    CROSS APPLY
    (
        /*
        The one index of the group that stays: the highest priority, then the
        first name. Every other member points at it, however many there are.
        Comparing with one partner at a time let a third duplicate survive, or
        name an index that was also being disabled.
        */
        SELECT TOP (1)
            ia2.index_name,
            group_size =
                COUNT_BIG(*) OVER ()
        FROM #index_analysis AS ia2
        WHERE ia2.scope_hash = ia1.scope_hash  /* Same database and object */
        AND   ia2.exact_match_hash = ia1.exact_match_hash  /* Exact match: keys + includes + filter */
        AND   ia2.consolidation_rule IS NULL  /* Not already processed */
        AND   ia2.meets_usage_floor = 1
        AND NOT EXISTS
        (
            SELECT
                1/0
            FROM #index_details AS id2_uc
            WHERE id2_uc.index_hash = ia2.index_hash
            AND   id2_uc.is_unique_constraint = 1
        )
        AND EXISTS
        (
            SELECT
                1/0
            FROM #index_details AS id2
            WHERE id2.index_hash = ia2.index_hash
            AND   id2.is_eligible_for_dedupe = 1
        )
        AND NOT EXISTS
        (
            SELECT
                1/0
            FROM #index_details AS id1
            JOIN #index_details AS id2
              ON id2.column_position_hash = id1.column_position_hash  /* Same table + column + position */
            WHERE id1.index_hash = ia1.index_hash  /* Specific index from ia1 */
            AND   id2.index_hash = ia2.index_hash  /* Specific index from ia2 */
            AND   id1.is_descending_key <> id2.is_descending_key  /* Different sort direction */
        )
        ORDER BY
            ia2.index_priority DESC,
            ia2.index_name
    ) AS winner
    WHERE winner.group_size > 1
    AND   ia1.consolidation_rule IS NULL  /* Not already processed */
    /* Must have cleared @min_reads / @min_writes on its own */
    AND   ia1.meets_usage_floor = 1
    /* Exclude unique constraints - we'll handle those separately in Rule 7 */
    AND NOT EXISTS
    (
        SELECT
            1/0
        FROM #index_details AS id1_uc
        WHERE id1_uc.index_hash = ia1.index_hash
        AND   id1_uc.is_unique_constraint = 1
    )
    AND EXISTS
    (
        SELECT
            1/0
        FROM #index_details AS id1
        WHERE id1.index_hash = ia1.index_hash
        AND   id1.is_eligible_for_dedupe = 1
    )
    AND   ia1.database_id = @current_database_id
    OPTION(RECOMPILE);

    IF @debug = 1
    BEGIN
        SELECT
            table_name = '#index_analysis after rule 2',
            ia.*
        FROM #index_analysis AS ia
        OPTION(RECOMPILE);
    END;

    UPDATE
        ia1
    SET
        ia1.consolidation_rule = N'Key Subset',
        ia1.target_index_name =
        (
            /* Select the closest superset (fewest extra columns) for deterministic results */
            SELECT TOP (1)
                ia2_inner.index_name
            FROM #index_analysis AS ia2_inner
            WHERE ia2_inner.scope_hash = ia1.scope_hash
            AND   ia2_inner.index_name <> ia1.index_name
            AND   ia2_inner.key_columns COLLATE Latin1_General_BIN2 LIKE (REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(ia1.key_columns, '~', '~~'), '[', '~['), ']', '~]'), '_', '~_'), '%', '~%') + N', %') ESCAPE '~'
            AND   ISNULL(ia2_inner.filter_definition, N'') COLLATE Latin1_General_BIN2 = ISNULL(ia1.filter_definition, N'')
            AND   NOT (ia1.is_unique = 1 AND ia2_inner.is_unique = 0)
            AND   ia2_inner.consolidation_rule IS NULL
            /* Same usage floor as the outer join below: an index that missed
               @min_reads / @min_writes cannot serve as the merge target. */
            AND   ia2_inner.meets_usage_floor = 1
            AND EXISTS
            (
                SELECT
                    1/0
                FROM #index_details AS id2_inner
                WHERE id2_inner.index_hash = ia2_inner.index_hash
                AND   id2_inner.is_eligible_for_dedupe = 1
            )
            /* Same constraint exclusion as the outer join below: a
               unique constraint cannot serve as the merge target. */
            AND NOT EXISTS
            (
                SELECT
                    1/0
                FROM #index_details AS id2_uc_inner
                WHERE id2_uc_inner.index_hash = ia2_inner.index_hash
                AND   id2_uc_inner.is_unique_constraint = 1
            )
            AND NOT EXISTS
            (
                SELECT
                    1/0
                FROM #index_details AS id1_check
                JOIN #index_details AS id2_check
                  ON id2_check.column_position_hash = id1_check.column_position_hash  /* Same table + column + position */
                WHERE id1_check.index_hash = ia1.index_hash  /* Specific index from ia1 */
                AND   id2_check.index_hash = ia2_inner.index_hash  /* Specific index from ia2_inner */
                AND   id1_check.is_descending_key <> id2_check.is_descending_key  /* Different sort direction */
            )
            ORDER BY
                LEN(ia2_inner.key_columns),  /* Prefer shorter key columns (closest superset) */
                ia2_inner.index_name  /* Then alphabetically for stability */
        ),
        ia1.action = N'DISABLE'  /* The narrower index gets disabled */
    FROM #index_analysis AS ia1
    JOIN #index_analysis AS ia2
      ON  ia1.scope_hash = ia2.scope_hash  /* Same database and object */
      AND ia1.index_name <> ia2.index_name
      AND ia2.key_columns COLLATE Latin1_General_BIN2 LIKE (REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(ia1.key_columns, '~', '~~'), '[', '~['), ']', '~]'), '_', '~_'), '%', '~%') + N', %') ESCAPE '~'  /* ia2 has wider key that starts with ia1's key */
      AND ISNULL(ia1.filter_definition, '') COLLATE Latin1_General_BIN2 = ISNULL(ia2.filter_definition, '')  /* Matching filters */
      /* Never disable a unique narrower index via supersession.
         A unique index on (A) enforces "A is unique" — a wider index on
         (A, B) only enforces "(A, B) is unique", which is a weaker guarantee.
         This applies whether the wider index is unique or not. */
      AND ia1.is_unique = 0
    WHERE ia1.consolidation_rule IS NULL  /* Not already processed */
    AND   ia2.consolidation_rule IS NULL  /* Not already processed */
    /* Both sides must have cleared @min_reads / @min_writes on their own */
    AND   ia1.meets_usage_floor = 1
    AND   ia2.meets_usage_floor = 1
    /* Don't disable unique constraints */
    AND NOT EXISTS
    (
        SELECT
            1/0
        FROM #index_details AS id1_uc
        WHERE id1_uc.index_hash = ia1.index_hash
        AND   id1_uc.is_unique_constraint = 1
    )
    /*
    And don't pick one as the wider TARGET either. Merging a subset's
    includes into a constraint-backed index emits CREATE INDEX ... WITH
    (DROP_EXISTING = ON) against the constraint's index, which SQL
    Server refuses outright (Msg 1907) — while the paired DISABLE of
    the subset still runs, silently losing a covering index the
    constraint never absorbed. Passing on the dedupe entirely is the
    safe trade: the subset survives, the constraint stays untouched.
    */
    AND NOT EXISTS
    (
        SELECT
            1/0
        FROM #index_details AS id2_uc
        WHERE id2_uc.index_hash = ia2.index_hash
        AND   id2_uc.is_unique_constraint = 1
    )
    AND EXISTS
    (
        SELECT
            1/0
        FROM #index_details AS id1
        WHERE id1.index_hash = ia1.index_hash
        AND   id1.is_eligible_for_dedupe = 1
    )
    AND EXISTS
    (
        SELECT
            1/0
        FROM #index_details AS id2
        WHERE id2.index_hash = ia2.index_hash
        AND   id2.is_eligible_for_dedupe = 1
    )
    AND NOT EXISTS
    (
        SELECT
            1/0
        FROM #index_details AS id1
        JOIN #index_details AS id2
          ON id2.column_position_hash = id1.column_position_hash  /* Same table + column + position */
        WHERE id1.index_hash = ia1.index_hash  /* Specific index from ia1 */
        AND   id2.index_hash = ia2.index_hash  /* Specific index from ia2 */
        AND   id1.is_descending_key <> id2.is_descending_key  /* Different sort direction */
    )
    AND   ia1.database_id = @current_database_id
    OPTION(RECOMPILE);

    DECLARE @rule3_rowcount bigint = ROWCOUNT_BIG();

    IF @debug = 1
    BEGIN
        RAISERROR('Rule 3 UPDATE completed - rows affected: %I64d', 0, 0, @rule3_rowcount) WITH NOWAIT;

        SELECT
            table_name = '#index_analysis after rule 3',
            ia.*
        FROM #index_analysis AS ia
        OPTION(RECOMPILE);
    END;

    /* Resolve subset chains: if A -> B -> C, flatten so A -> C directly.
       Without this, includes from transitive subsets are lost because
       Rule 6 only collects includes from direct subsets of the final superset. */
    DECLARE @chains_resolved bigint = 1;

    WHILE @chains_resolved > 0
    BEGIN
        UPDATE
            ia1
        SET
            ia1.target_index_name = ia2.target_index_name
        FROM #index_analysis AS ia1
        JOIN #index_analysis AS ia2
          ON  ia1.scope_hash = ia2.scope_hash
          AND ia1.target_index_name = ia2.index_name
        WHERE ia1.consolidation_rule = N'Key Subset'
        AND   ia1.action = N'DISABLE'
        AND   ia2.consolidation_rule = N'Key Subset'
        AND   ia2.action = N'DISABLE'
        AND   ia2.target_index_name IS NOT NULL
        AND   ia1.target_index_name <> ia2.target_index_name
        AND   ia1.database_id = @current_database_id;

        SET @chains_resolved = ROWCOUNT_BIG();
    END;

    IF @debug = 1
    BEGIN
        RAISERROR('Subset chain resolution completed', 0, 0) WITH NOWAIT;

        SELECT
            table_name = '#index_analysis after chain resolution',
            ia.*
        FROM #index_analysis AS ia
        WHERE ia.consolidation_rule = N'Key Subset'
        OPTION(RECOMPILE);
    END;

    /* Rule 4: Mark superset indexes for merging with includes from subset */
    UPDATE
        ia2
    SET
        ia2.consolidation_rule = N'Key Superset',
        ia2.action = N'MERGE INCLUDES',  /* The wider index gets merged with includes */
        ia2.superseded_by =
            ISNULL
            (
                ia2.superseded_by +
                ', ',
                ''
            ) +
            N'Supersedes ' +
            ia1.index_name
    FROM #index_analysis AS ia1
    JOIN #index_analysis AS ia2
      ON  ia1.scope_hash = ia2.scope_hash  /* Same database and object */
      AND ia1.target_index_name = ia2.index_name  /* Link from Rule 3 */
    WHERE ia1.consolidation_rule = N'Key Subset'
    AND   ia1.action = N'DISABLE'
    AND   ia2.consolidation_rule IS NULL  /* Not already processed */
    AND   ia2.database_id = @current_database_id
    OPTION(RECOMPILE);

    IF @debug = 1
    BEGIN
        SELECT
            table_name = '#index_analysis after rule 4',
            ia.*
        FROM #index_analysis AS ia
        OPTION(RECOMPILE);
    END;

    /* Rule 5: Key duplicates - matching key columns, different includes */
    UPDATE
        ia1
    SET
        ia1.consolidation_rule = N'Key Duplicate',
        ia1.target_index_name =
            CASE
                /* If one is unique and the other isn't, prefer the unique one */
                WHEN ia1.is_unique = 1
                AND  ia2.is_unique = 0
                THEN NULL
                WHEN ia1.is_unique = 0
                AND  ia2.is_unique = 1
                THEN ia2.index_name
                /* Otherwise use priority */
                WHEN ia1.index_priority >= ia2.index_priority
                THEN NULL
                ELSE ia2.index_name
            END,
        ia1.action =
            CASE
                WHEN (ia1.is_unique = 1 AND ia2.is_unique = 0)
                OR
                (
                    ia1.index_priority >= ia2.index_priority
                  AND NOT (ia1.is_unique = 0 AND ia2.is_unique = 1)
                )
                AND ISNULL(ia1.included_columns, N'') <> ISNULL(ia2.included_columns, N'')
                THEN N'MERGE INCLUDES'  /* Keep this index but merge includes */
                ELSE N'DISABLE'  /* Other index is keeper, disable this one */
            END,
        /* For the winning index, set clear superseded_by text for the report */
        ia1.superseded_by =
            CASE
                WHEN (ia1.is_unique = 1 AND ia2.is_unique = 0)
                OR
                (
                    ia1.index_priority >= ia2.index_priority
                  AND NOT (ia1.is_unique = 0 AND ia2.is_unique = 1)
                )
                THEN N'Supersedes ' +
                     ia2.index_name
                ELSE NULL
            END
    FROM #index_analysis AS ia1
    JOIN #index_analysis AS ia2
      ON  ia1.scope_hash = ia2.scope_hash  /* Same database and object */
      AND ia1.index_name <> ia2.index_name
      AND ia1.key_filter_hash = ia2.key_filter_hash  /* Same keys and filter */
      AND ISNULL(ia1.included_columns, '') <> ISNULL(ia2.included_columns, '')  /* Different includes */
    WHERE ia1.consolidation_rule IS NULL  /* Not already processed */
    AND   ia2.consolidation_rule IS NULL  /* Not already processed */
    /* Both sides must have cleared @min_reads / @min_writes on their own */
    AND   ia1.meets_usage_floor = 1
    AND   ia2.meets_usage_floor = 1
    /* Exclude pairs where either one is a unique constraint (we'll handle those separately in Rule 7) */
    AND NOT EXISTS
    (
        SELECT
            1/0
        FROM #index_details AS id1_uc
        WHERE id1_uc.index_hash = ia1.index_hash
        AND   id1_uc.is_unique_constraint = 1
    )
    AND NOT EXISTS
    (
        SELECT
            1/0
        FROM #index_details AS id2_uc
        WHERE id2_uc.index_hash = ia2.index_hash
        AND   id2_uc.is_unique_constraint = 1
    )
    AND EXISTS
    (
        SELECT
            1/0
        FROM #index_details AS id1
        WHERE id1.index_hash = ia1.index_hash
        AND   id1.is_eligible_for_dedupe = 1
    )
    AND EXISTS
    (
        SELECT
            1/0
        FROM #index_details AS id2
        WHERE id2.index_hash = ia2.index_hash
        AND   id2.is_eligible_for_dedupe = 1
    )
    AND   ia1.database_id = @current_database_id
    OPTION(RECOMPILE);

    DECLARE @rule5_rowcount bigint = ROWCOUNT_BIG();

    IF @debug = 1
    BEGIN
        RAISERROR('Rule 5 UPDATE completed - rows affected: %I64d', 0, 0, @rule5_rowcount) WITH NOWAIT;

        SELECT
            table_name = '#index_analysis after rule 5',
            ia.*
        FROM #index_analysis AS ia
        OPTION(RECOMPILE);
    END;

    /* Rule 6: Merge includes from subset to superset indexes */
    /* Pre-compute merged includes in a temp table to handle multiple subsets per superset */
    IF @debug = 1
    BEGIN
        SELECT
            debug_label = 'Subsets for Rule 6 merge',
            superset_name = superset.index_name,
            subset_name = subset.index_name,
            subset_includes = subset.included_columns
        FROM #index_analysis AS superset
        JOIN #index_analysis AS subset
          ON  subset.scope_hash = superset.scope_hash
          AND subset.target_index_name = superset.index_name
          AND subset.action = N'DISABLE'
          AND subset.consolidation_rule = N'Key Subset'
        WHERE superset.action = N'MERGE INCLUDES'
        AND   superset.consolidation_rule = N'Key Superset'
        OPTION(RECOMPILE);
    END;

    /* Gather all supersets that need include merging */
    INSERT INTO
        #merged_includes
    WITH
        (TABLOCK)
    (
        scope_hash,
        index_name,
        key_columns,
        merged_includes
    )
    SELECT
        superset.scope_hash,
        superset.index_name,
        superset.key_columns,
        /*
        Merge the superset's own includes with those of every subset it
        supersedes.

        This reads #index_details, one row per column, instead of splitting the
        included_columns strings on ', '. A column name may legally contain a
        comma and a space, so that delimiter could tear [Last, First] into two
        fragments and the DISTINCT sort could then slot another column between
        them, emitting a broken INCLUDE list while the paired DISABLE still ran.
        Reading the columns directly also removes the need to escape entities for
        the XML round-trip.

        The no-op check before the MERGE SCRIPT compares this list with one it
        builds the same way: QUOTENAME(column_name), joined with ', ', in
        column_name order. Change the format here and it has to change there.
        */
        merged_includes =
            STUFF
            (
                (
                    SELECT
                        N', ' +
                        QUOTENAME(idc.column_name)
                    FROM #index_details AS idc
                    WHERE idc.is_included_column = 1
                    AND
                    (
                        /* The superset's own includes */
                        idc.index_hash = superset.index_hash
                        /* Plus those of every subset it supersedes */
                        OR EXISTS
                           (
                               SELECT
                                   1/0
                               FROM #index_analysis AS subset
                               WHERE subset.scope_hash = superset.scope_hash
                               AND   subset.target_index_name = superset.index_name
                               AND   subset.action = N'DISABLE'
                               AND   subset.consolidation_rule = N'Key Subset'
                               AND   subset.index_hash = idc.index_hash
                           )
                    )
                    /*
                    A column already in the superset's key doesn't need
                    including. Matching column names exactly beats searching the
                    key_columns string for one.
                    */
                    AND NOT EXISTS
                    (
                        SELECT
                            1/0
                        FROM #index_details AS idk
                        WHERE idk.index_hash = superset.index_hash
                        AND   idk.is_included_column = 0
                        AND   idk.column_name COLLATE Latin1_General_BIN2 = idc.column_name
                    )
                    GROUP BY
                        idc.column_name
                    ORDER BY
                        idc.column_name
                    FOR
                        XML
                        PATH(''),
                        TYPE
                ).value('text()[1]', 'nvarchar(max)'),
                1,
                2,
                ''
            )
    FROM #index_analysis AS superset
    WHERE superset.action = N'MERGE INCLUDES'
    AND   superset.consolidation_rule = N'Key Superset'
    AND   superset.database_id = @current_database_id
    OPTION(RECOMPILE);

    /* Apply the pre-computed merged includes */
    UPDATE
        ia
    SET
        ia.included_columns = mi.merged_includes
    FROM #index_analysis AS ia
    JOIN #merged_includes AS mi
      ON  mi.scope_hash = ia.scope_hash
      AND mi.index_name = ia.index_name
    WHERE ia.database_id = @current_database_id
    OPTION(RECOMPILE);

    IF @debug = 1
    BEGIN
        SELECT
            table_name = '#index_analysis after rule 6',
            ia.*
        FROM #index_analysis AS ia
        OPTION(RECOMPILE);
    END;

    /* Update the superseded_by column for the wider index in a separate statement.
       Uses FOR XML PATH to aggregate all subset names when multiple subsets target
       the same superset (e.g., after chain resolution flattens A -> B -> C). */
    UPDATE
        ia2
    SET
        ia2.superseded_by =
            N'Supersedes ' +
            STUFF
            (
                (
                    SELECT
                        N', ' +
                        ia1_inner.index_name
                    FROM #index_analysis AS ia1_inner
                    WHERE ia1_inner.scope_hash = ia2.scope_hash
                    AND   ia1_inner.target_index_name = ia2.index_name
                    AND   ia1_inner.consolidation_rule = N'Key Subset'
                    AND   ia1_inner.action = N'DISABLE'
                    ORDER BY
                        ia1_inner.index_name
                    FOR
                        XML
                        PATH(''),
                        TYPE
                ).value('text()[1]', 'nvarchar(max)'),
                1,
                2,
                N''
            )
    FROM #index_analysis AS ia2
    WHERE ia2.consolidation_rule = N'Key Superset'
    AND   ia2.action = N'MERGE INCLUDES'
    AND   EXISTS
    (
        SELECT
            1/0
        FROM #index_analysis AS ia1_check
        WHERE ia1_check.scope_hash = ia2.scope_hash
        AND   ia1_check.target_index_name = ia2.index_name
        AND   ia1_check.consolidation_rule = N'Key Subset'
        AND   ia1_check.action = N'DISABLE'
    )
    AND   ia2.database_id = @current_database_id
    OPTION(RECOMPILE);

    IF @debug = 1
    BEGIN
        SELECT
            table_name = '#index_analysis after update superseded',
            ia.*
        FROM #index_analysis AS ia
        OPTION(RECOMPILE);
    END;

    /* Rule 7: Unique constraint vs. nonclustered index handling */
    UPDATE
        ia1
    SET
        ia1.consolidation_rule = N'Unique Constraint Replacement',
        ia1.action =
            CASE
                WHEN ia1.is_unique = 0
                THEN 'MAKE UNIQUE'  /* Convert to unique index */
                ELSE 'KEEP'  /* Already unique, so just keep it */
            END
    FROM #index_analysis AS ia1
    WHERE ia1.consolidation_rule IS NULL /* Not already processed */
    AND   ia1.action IS NULL /* Not already processed by earlier rules */
    /* Must have cleared @min_reads / @min_writes on its own */
    AND   ia1.meets_usage_floor = 1
    /*
    A filtered index can never stand in for a unique constraint: the
    constraint enforces uniqueness over EVERY row, the filtered index
    only over rows matching its predicate. Promoting one and dropping
    the constraint silently un-enforced uniqueness outside the filter.
    */
    AND   ia1.filter_definition IS NULL
    /*
    A partitioned index can only be made UNIQUE if its partitioning
    column is part of its key — SQL Server rejects anything else with
    Msg 1908. The key list correctly excludes a partition column that is
    not a real key, but the ON clause still partitions by it, so
    promoting such an index emits a CREATE UNIQUE that can never run
    while the paired DROP CONSTRAINT runs fine: the constraint goes and
    nothing replaces it. Pass on the recommendation entirely.
    */
    AND NOT EXISTS
    (
        SELECT
            1/0
        FROM #partition_stats AS ps_uq
        WHERE ps_uq.index_hash = ia1.index_hash
        AND   ps_uq.partition_columns IS NOT NULL
        AND   CHARINDEX(ps_uq.partition_columns, ia1.key_columns) = 0
    )
    AND EXISTS
    (
        /* Find nonclustered indexes */
        SELECT
            1/0
        FROM #index_details AS id1
        WHERE id1.index_hash = ia1.index_hash
        AND   id1.is_eligible_for_dedupe = 1
    )
    AND EXISTS
    (
        /* Find unique constraints with matching key columns */
        SELECT
            1/0
        FROM #index_details AS id2
        WHERE id2.scope_hash = ia1.scope_hash
        AND   id2.is_unique_constraint = 1
        /*
        The constraint has to be a different index from ia1. ia1 can itself be
        a unique constraint, and without this it matched its own index: the
        two key sets are identical by definition, so every unique constraint in
        the database qualified, and was reported KEPT as a replacement when no
        other index shared its keys. Two constraints with the same keys still
        match each other, which is what Rule 7.5b needs.
        */
        AND   id2.index_hash <> ia1.index_hash
        AND NOT EXISTS
        (
            /* Verify key columns match between index and unique constraint,
               in order and sort direction, as Rule 7.5 does: a unique index on
               the same columns in another order replaces nothing.
               Both directions of EXCEPT must be empty so the two key-column
               lists are identical — otherwise an index with extra key columns
               (e.g. NC (A,B,C) vs UC (A,B)) would be treated as equivalent
               and the wider index would get promoted as a MAKE UNIQUE
               replacement that cannot actually back the same FK references.
            */
            SELECT
                id2_inner.column_name COLLATE Latin1_General_BIN2,
                id2_inner.key_ordinal,
                id2_inner.is_descending_key
            FROM #index_details AS id2_inner
            WHERE id2_inner.index_hash = id2.index_hash
            AND   id2_inner.is_included_column = 0
            AND   id2_inner.key_ordinal > 0

            EXCEPT

            SELECT
                id1_inner.column_name COLLATE Latin1_General_BIN2,
                id1_inner.key_ordinal,
                id1_inner.is_descending_key
            FROM #index_details AS id1_inner
            WHERE id1_inner.index_hash = ia1.index_hash
            AND   id1_inner.is_included_column = 0
            AND   id1_inner.key_ordinal > 0
        )
        AND NOT EXISTS
        (
            SELECT
                id1_inner.column_name COLLATE Latin1_General_BIN2,
                id1_inner.key_ordinal,
                id1_inner.is_descending_key
            FROM #index_details AS id1_inner
            WHERE id1_inner.index_hash = ia1.index_hash
            AND   id1_inner.is_included_column = 0
            AND   id1_inner.key_ordinal > 0

            EXCEPT

            SELECT
                id2_inner.column_name COLLATE Latin1_General_BIN2,
                id2_inner.key_ordinal,
                id2_inner.is_descending_key
            FROM #index_details AS id2_inner
            WHERE id2_inner.index_hash = id2.index_hash
            AND   id2_inner.is_included_column = 0
            AND   id2_inner.key_ordinal > 0
        )
    )
    AND   ia1.database_id = @current_database_id
    OPTION(RECOMPILE);

    IF @debug = 1
    BEGIN
        SELECT
            table_name = '#index_analysis after rule 7',
            ia.*
        FROM #index_analysis AS ia
        OPTION(RECOMPILE);
    END;

    /* Rule 7.5: Mark unique constraints that have matching nonclustered indexes for disabling */
    /* First, mark unique constraints for disabling */
    UPDATE
        ia_uc
    SET
        ia_uc.consolidation_rule = N'Unique Constraint Replacement',
        ia_uc.action = N'DISABLE', /* Mark unique constraint for disabling */
        ia_uc.target_index_name = replacement.index_name /* Point to the nonclustered index that will replace it */
    FROM #index_analysis AS ia_uc /* Unique constraint */
    JOIN #index_details AS id_uc /* Join to get unique constraint details */
      ON  id_uc.index_hash = ia_uc.index_hash
      AND id_uc.is_unique_constraint = 1 /* This is a unique constraint */
    CROSS APPLY
    (
        /*
        One replacement, picked in a fixed order: the index that already takes
        a subset's includes (Key Superset), then unique, then priority, then
        name. A plain join took whichever row it read first, which could follow
        the order the indexes were created in.
        */
        SELECT TOP (1)
            ia_nc.index_name
        FROM #index_analysis AS ia_nc /* Find nonclustered index */
        WHERE ia_nc.scope_hash = ia_uc.scope_hash  /* Same database and object */
        AND   ia_nc.index_name <> ia_uc.index_name /* Different index */
        AND   ia_uc.key_columns COLLATE Latin1_General_BIN2 = ia_nc.key_columns  /* Verify key columns EXACT match */
        /* A filtered index only enforces uniqueness inside its predicate;
           it can never replace a full-table unique constraint. */
        AND   ia_nc.filter_definition IS NULL
        /* Same Msg 1908 guard as Rule 7: a partitioned index whose
           partition column is not in its key cannot be made unique. */
        AND NOT EXISTS
        (
            SELECT
                1/0
            FROM #partition_stats AS ps_uq
            WHERE ps_uq.index_hash = ia_nc.index_hash
            AND   ps_uq.partition_columns IS NOT NULL
            AND   CHARINDEX(ps_uq.partition_columns, ia_nc.key_columns) = 0
        )
        AND   ia_nc.meets_usage_floor = 1
        /* ia_nc must be a true nonclustered index, not another unique constraint.
           Without this, two UCs with identical keys both match each other and
           both get action = DISABLE pointing at the other, with neither getting
           MAKE UNIQUE in the next step — so every UC in the group ends up
           dropped. UC-vs-UC duplicates are handled in Rule 7.5b below. */
        AND NOT EXISTS
        (
            SELECT
                1/0
            FROM #index_details AS id_nc
            WHERE id_nc.index_hash = ia_nc.index_hash
            AND   id_nc.is_unique_constraint = 1
        )
        ORDER BY
            CASE
                WHEN ia_nc.consolidation_rule = N'Key Superset'
                THEN 0
                ELSE 1
            END,
            ia_nc.is_unique DESC,
            ia_nc.index_priority DESC,
            ia_nc.index_name
    ) AS replacement
    /* Both sides must have cleared @min_reads / @min_writes on their own */
    WHERE ia_uc.meets_usage_floor = 1
    AND NOT EXISTS
    (
        /* Don't propose replacing a unique constraint that backs an inbound
           foreign key. Dropping it would be blocked by SQL Server, and
           ALTER INDEX ... DISABLE on its backing index silently disables
           every FK referencing it (leaving orphan rows possible). The user's
           cleanup script would either error mid-execution or break
           referential integrity without warning. */
        SELECT
            1/0
        FROM #index_details AS id_fk
        WHERE id_fk.index_hash = ia_uc.index_hash
        AND   id_fk.is_foreign_key_reference = 1
        AND   id_fk.is_included_column = 0
    )
    AND   ia_uc.database_id = @current_database_id
    OPTION(RECOMPILE);

    /* Second, mark nonclustered indexes to be made unique */
    UPDATE
        ia_nc
    SET
        ia_nc.consolidation_rule = N'Unique Constraint Replacement',
        ia_nc.action = N'MAKE UNIQUE', /* Mark nonclustered index to be made unique */
        /* CRITICAL: Set target_index_name to NULL to ensure it gets a MERGE script */
        ia_nc.target_index_name = NULL
    OUTPUT
        deleted.database_id,
        deleted.object_id,
        deleted.action,
        deleted.consolidation_rule,
        deleted.target_index_name
    INTO #promoted_losers
        (
            database_id,
            object_id,
            previous_action,
            previous_rule,
            previous_target
        )
    FROM #index_analysis AS ia_nc /* Nonclustered index */
    JOIN #index_details AS id_nc /* Join to get nonclustered index details */
      ON  id_nc.index_hash = ia_nc.index_hash
      AND id_nc.is_unique_constraint = 0 /* This is not a unique constraint */
    /* Same filtered-index guard as the DISABLE marking above. */
    WHERE ia_nc.filter_definition IS NULL
    /* Same usage floor as the DISABLE marking above: this index is the one
       being rewritten as unique, so it must have cleared @min_reads /
       @min_writes on its own. */
    AND   ia_nc.meets_usage_floor = 1
    /* Same Msg 1908 guard as the DISABLE marking above. */
    AND NOT EXISTS
    (
        SELECT
            1/0
        FROM #partition_stats AS ps_uq
        WHERE ps_uq.index_hash = ia_nc.index_hash
        AND   ps_uq.partition_columns IS NOT NULL
        AND   CHARINDEX(ps_uq.partition_columns, ia_nc.key_columns) = 0
    )
    /* Two conditions for matching:
       1. Index key columns exactly match a unique constraint's key columns
       2. A unique constraint is already marked for DISABLE and has this index as target
       An index that replaces no constraint keeps what an earlier rule gave it,
       such as the MERGE INCLUDES that takes a subset's includes. */
    AND EXISTS
    (
        /* Find unique constraint with matching keys that should be disabled */
        SELECT
            1/0
        FROM #index_analysis AS ia_uc
        JOIN #index_details AS id_uc
          ON  id_uc.index_hash = ia_uc.index_hash
          AND id_uc.is_unique_constraint = 1
        WHERE ia_uc.scope_hash = ia_nc.scope_hash
        /* And the constraint has to clear the floor too. The DISABLE marking
           above passed on any that didn't, so promoting this index would
           leave a MAKE UNIQUE with no constraint to replace. */
        AND   ia_uc.meets_usage_floor = 1
        /* Check that both indexes have EXACTLY the same key columns */
        AND   ia_uc.key_columns COLLATE Latin1_General_BIN2 = ia_nc.key_columns
        /* And that the constraint is being replaced, by this index */
        AND   ia_uc.action = N'DISABLE'
        AND   ia_uc.target_index_name = ia_nc.index_name
    )
    AND   ia_nc.database_id = @current_database_id
    OPTION(RECOMPILE);

    /* CRITICAL: Ensure that only the unique constraints that exactly match get this treatment */
    /* And remove the marks Rule 7 left on indexes that replace no constraint */
    UPDATE
        ia
    SET
        action = NULL,
        consolidation_rule = NULL,
        target_index_name = NULL
    FROM #index_analysis AS ia
    WHERE ia.consolidation_rule = N'Unique Constraint Replacement'
    AND   ia.action IN (N'MAKE UNIQUE', N'KEEP')
    /* A constraint's own KEEP stays: Rule 7.5b reads it */
    AND NOT EXISTS
    (
        SELECT
            1/0
        FROM #index_details AS id_own
        WHERE id_own.index_hash = ia.index_hash
        AND   id_own.is_unique_constraint = 1
    )
    AND NOT EXISTS
    (
        /* Check if there's a unique constraint with matching keys that points to this index */
        SELECT
            1/0
        FROM #index_analysis AS ia_uc
        WHERE ia_uc.scope_hash = ia.scope_hash
        AND   ia_uc.key_columns COLLATE Latin1_General_BIN2 = ia.key_columns
        AND   ia_uc.action = N'DISABLE'
        AND   ia_uc.target_index_name = ia.index_name
    )
    AND   ia.database_id = @current_database_id
    OPTION(RECOMPILE);

    /* Make sure the nonclustered index has the superseded_by field set correctly */
    UPDATE
        ia_nc
    SET
        ia_nc.superseded_by =
            CASE
                WHEN ia_nc.superseded_by IS NULL
                THEN N'Will replace constraint ' +
                     ia_uc.index_name
                ELSE ia_nc.superseded_by +
                     N', will replace constraint ' + ia_uc.index_name
            END
    FROM #index_analysis AS ia_nc
    JOIN #index_analysis AS ia_uc
      ON  ia_uc.scope_hash = ia_nc.scope_hash  /* Same database and object */
      AND ia_uc.action = N'DISABLE'
      AND ia_uc.target_index_name = ia_nc.index_name
    WHERE ia_nc.action = N'MAKE UNIQUE'
    AND   ia_nc.database_id = @current_database_id
    OPTION(RECOMPILE);

    IF @debug = 1
    BEGIN
        SELECT
            table_name = '#index_analysis after rule 7.5',
            ia.*
        FROM #index_analysis AS ia
        OPTION(RECOMPILE);
    END;

    /* Rule 7.5b: Duplicate unique constraints with no replacement nonclustered
       index. Rule 7 marks every UC with a matching-key sibling as KEEP under
       'Unique Constraint Replacement'. When two or more UCs share identical
       keys and there is no separate nonclustered index to promote (Rule 7.5
       would otherwise fold them in), we still need to drop all but one.
       Demote the loser(s) to DISABLE so the existing DISABLE CONSTRAINT
       SCRIPT path emits a single DROP CONSTRAINT for the duplicates while
       the keeper stays silent. */
    UPDATE
        ia_loser
    SET
        ia_loser.action = N'DISABLE',
        ia_loser.target_index_name = ia_keeper.index_name
    FROM #index_analysis AS ia_loser
    JOIN #index_analysis AS ia_keeper
      ON  ia_keeper.scope_hash = ia_loser.scope_hash
      AND ia_keeper.index_name <> ia_loser.index_name
      AND ia_keeper.key_columns COLLATE Latin1_General_BIN2 = ia_loser.key_columns
      AND ISNULL(ia_keeper.filter_definition, N'') COLLATE Latin1_General_BIN2 = ISNULL(ia_loser.filter_definition, N'')
    WHERE ia_loser.action = N'KEEP'
    AND   ia_loser.consolidation_rule = N'Unique Constraint Replacement'
    AND   ia_keeper.action = N'KEEP'
    AND   ia_keeper.consolidation_rule = N'Unique Constraint Replacement'
    /* Both sides must have cleared @min_reads / @min_writes on their own */
    AND   ia_loser.meets_usage_floor = 1
    AND   ia_keeper.meets_usage_floor = 1
    /* Both rows must be unique constraints (not regular nonclustered indexes
       that Rule 7 also marked KEEP for some reason) */
    AND EXISTS
    (
        SELECT
            1/0
        FROM #index_details AS id_loser
        WHERE id_loser.index_hash = ia_loser.index_hash
        AND   id_loser.is_unique_constraint = 1
    )
    AND EXISTS
    (
        SELECT
            1/0
        FROM #index_details AS id_keeper
        WHERE id_keeper.index_hash = ia_keeper.index_hash
        AND   id_keeper.is_unique_constraint = 1
    )
    /* Demote the loser deterministically: lower priority, or alphabetically
       later when tied. Mirrors the keep/drop tiebreak used by Rule 2. */
    AND
    (
        ia_loser.index_priority < ia_keeper.index_priority
        OR
        (
            ia_loser.index_priority = ia_keeper.index_priority
            AND ia_loser.index_name > ia_keeper.index_name
        )
    )
    /* When 3+ UCs are duplicates, ensure ia_keeper is the single overall
       winner (no other UC beats it). This makes target_index_name
       deterministic and points every loser at the same surviving UC. */
    AND NOT EXISTS
    (
        SELECT
            1/0
        FROM #index_analysis AS ia_better
        WHERE ia_better.scope_hash = ia_keeper.scope_hash
        AND   ia_better.index_name <> ia_keeper.index_name
        AND   ia_better.key_columns COLLATE Latin1_General_BIN2 = ia_keeper.key_columns
        AND   ISNULL(ia_better.filter_definition, N'') COLLATE Latin1_General_BIN2 = ISNULL(ia_keeper.filter_definition, N'')
        AND   ia_better.action = N'KEEP'
        AND   ia_better.consolidation_rule = N'Unique Constraint Replacement'
        AND EXISTS
        (
            SELECT
                1/0
            FROM #index_details AS id_better
            WHERE id_better.index_hash = ia_better.index_hash
            AND   id_better.is_unique_constraint = 1
        )
        AND
        (
            ia_better.index_priority > ia_keeper.index_priority
            OR
            (
                ia_better.index_priority = ia_keeper.index_priority
                AND ia_better.index_name < ia_keeper.index_name
            )
        )
    )
    /* Don't propose dropping a UC that backs an inbound foreign key */
    AND NOT EXISTS
    (
        SELECT
            1/0
        FROM #index_details AS id_fk
        WHERE id_fk.index_hash = ia_loser.index_hash
        AND   id_fk.is_foreign_key_reference = 1
        AND   id_fk.is_included_column = 0
    )
    AND   ia_loser.database_id = @current_database_id
    OPTION(RECOMPILE);

    IF @debug = 1
    BEGIN
        SELECT
            table_name = '#index_analysis after rule 7.5b',
            ia.*
        FROM #index_analysis AS ia
        OPTION(RECOMPILE);
    END;

    /* Rule 7.6: Handle Key Duplicates of MAKE UNIQUE indexes */
    /* After a unique constraint is replaced, other indexes with same keys should be disabled */
    /* and their includes should be merged into the MAKE UNIQUE index */
    UPDATE
        ia_dup
    SET
        ia_dup.consolidation_rule = N'Key Duplicate',
        ia_dup.action = N'DISABLE',
        ia_dup.target_index_name = ia_winner.index_name,
        /* A loser claims to supersede nothing. Rule 5 wrote a "Supersedes" note on both sides of the pair, and Rule 7.5 reset this row without clearing it */
        ia_dup.superseded_by = NULL
    FROM #index_analysis AS ia_dup
    JOIN #index_analysis AS ia_winner
      ON  ia_winner.scope_hash = ia_dup.scope_hash
      AND ia_winner.key_filter_hash = ia_dup.key_filter_hash
      AND ia_winner.index_name <> ia_dup.index_name
      AND ia_winner.action = N'MAKE UNIQUE'
      AND ia_winner.consolidation_rule = N'Unique Constraint Replacement'
    WHERE
    (
        (
              ia_dup.consolidation_rule IS NULL
          AND ia_dup.action IS NULL
        )
        /*
        Rule 7.5 promotes only the replacement, so the other indexes on these
        keys still hold what an earlier rule gave them
        */
        OR ia_dup.consolidation_rule IN
           (
               N'Key Duplicate',
               N'Exact Duplicate',
               N'Key Superset'
           )
    )
    /* Both sides must have cleared @min_reads / @min_writes on their own */
    AND   ia_dup.meets_usage_floor = 1
    AND   ia_winner.meets_usage_floor = 1
    /* Exclude unique constraints (they're handled separately) */
    AND NOT EXISTS
    (
        SELECT
            1/0
        FROM #index_details AS id_uc
        WHERE id_uc.index_hash = ia_dup.index_hash
        AND   id_uc.is_unique_constraint = 1
    )
    /*
    Both sides must be present in #index_details and eligible for dedupe, the
    same check Rules 2, 3, 5 and 7 make: a row still in #index_analysis whose
    index is a primary key or is otherwise ineligible must not be picked up here.
    Cross-database staleness is handled by the @current_database_id scope below,
    not by this predicate.
    */
    AND EXISTS
    (
        SELECT
            1/0
        FROM #index_details AS id_dup
        WHERE id_dup.index_hash = ia_dup.index_hash
        AND   id_dup.is_eligible_for_dedupe = 1
    )
    AND EXISTS
    (
        SELECT
            1/0
        FROM #index_details AS id_win
        WHERE id_win.index_hash = ia_winner.index_hash
        AND   id_win.is_eligible_for_dedupe = 1
    )
    /*
    Only rows for the database being processed. #index_analysis accumulates
    across the whole cursor for the final output, so without this every rule
    re-runs over already-processed databases whose per-database context tables
    (#index_details and the rest) have since been truncated - which produced
    silent, wrong DDL. See the note at the top of the cursor loop.
    */
    AND   ia_dup.database_id = @current_database_id
    OPTION(RECOMPILE);

    /*
    No loser may name an index this run disables. Rule 7.6 can disable an index
    that Key Subset or Key Duplicate losers point at, so move each of them to
    that index's own target, until nothing moves. This has to happen before the
    includes are merged: the merge finds a winner's losers by target_index_name,
    so a subset left behind would have its includes in no index.
    */
    DECLARE @targets_moved bigint = 1;

    WHILE @targets_moved > 0
    BEGIN
        UPDATE
            ia
        SET
            ia.target_index_name = ia_target.target_index_name
        FROM #index_analysis AS ia
        JOIN #index_analysis AS ia_target
          ON  ia_target.scope_hash = ia.scope_hash
          AND ia_target.index_name = ia.target_index_name
        WHERE ia.action = N'DISABLE'
        AND   ia.consolidation_rule IN
              (
                  N'Key Subset',
                  N'Key Duplicate'
              )
        AND   ia_target.action = N'DISABLE'
        AND   ia_target.target_index_name <> ia.index_name
        AND   ia.database_id = @current_database_id
        OPTION(RECOMPILE);

        SET @targets_moved = ROWCOUNT_BIG();
    END;

    /* Merge includes from the disabled Key Duplicates into the MAKE UNIQUE index */
    UPDATE
        ia_winner
    SET
        /*
        Merge the includes of every index being disabled in this winner's favor
        into the index being made unique.

        Sourced from #index_details, one row per column, rather than splitting
        included_columns on ', '. A column name may legally contain a comma and
        a space, which made that delimiter ambiguous: [Last, First] tore into two
        fragments the DISTINCT sort could separate, producing a broken INCLUDE
        list on a script whose paired DISABLE still ran.

        Both loser rules matter, and missing one is not a cosmetic error. Rule 7.5
        can rewrite a row Rule 6 already processed as a Key Superset into MAKE
        UNIQUE, so a winner arriving here may own Key SUBSET losers as well as Key
        DUPLICATE ones. Reading only Key Duplicates discarded the subsets'
        includes that Rule 6 had already merged in, while their DISABLE still
        ran - a covering column silently gone, on a script that executes cleanly.
        The old string-splitting code survived this by accident: it read the
        accumulated included_columns, so an earlier merge carried forward.
        Re-deriving from disk does not, which is why every loser has to be
        gathered here explicitly.

        Key duplicates share the winner's keys, but key subsets do not, so losers
        are matched on target_index_name rather than key_filter_hash, and a column
        already in the winner's key is excluded - SQL Server rejects an index that
        includes its own key column (Msg 1909).
        */
        ia_winner.included_columns =
            STUFF
            (
                (
                    SELECT
                        N', ' +
                        QUOTENAME(idc.column_name)
                    FROM #index_details AS idc
                    WHERE idc.is_included_column = 1
                    AND   idc.scope_hash = ia_winner.scope_hash
                    AND
                    (
                        /* The winner's own includes */
                        idc.index_hash = ia_winner.index_hash
                        /* Plus those of every index being disabled in its favor */
                        OR EXISTS
                           (
                               SELECT
                                   1/0
                               FROM #index_analysis AS ia_loser
                               WHERE ia_loser.scope_hash = ia_winner.scope_hash
                               AND   ia_loser.action = N'DISABLE'
                               AND   ia_loser.target_index_name = ia_winner.index_name
                               AND   ia_loser.consolidation_rule IN
                                     (
                                         N'Key Duplicate',
                                         N'Key Subset'
                                     )
                               AND   ia_loser.index_hash = idc.index_hash
                           )
                    )
                    /* A column already in the winner's key doesn't need including */
                    AND NOT EXISTS
                    (
                        SELECT
                            1/0
                        FROM #index_details AS idk
                        WHERE idk.index_hash = ia_winner.index_hash
                        AND   idk.is_included_column = 0
                        AND   idk.column_name COLLATE Latin1_General_BIN2 = idc.column_name
                    )
                    GROUP BY
                        idc.column_name
                    ORDER BY
                        idc.column_name
                    FOR
                        XML
                        PATH(''),
                        TYPE
                ).value('text()[1]', 'nvarchar(max)'),
                1,
                2,
                ''
            ),
        /*
        Rebuild the winner's note from the rows that point at it, the way the
        unwind after the foreign key guard does, rather than appending to the
        note an earlier rule left. Appending produced two defects: the
        duplicates were listed without the word "Supersedes", and a duplicate
        an earlier rule had already named (Rule 5 writes a note on both sides
        of a key duplicate pair) was named twice.
        */
        ia_winner.superseded_by =
            NULLIF
            (
                ISNULL(sp.constraint_part, N'') +
                CASE
                    WHEN sp.constraint_part IS NOT NULL
                    AND  sp.loser_part IS NOT NULL
                    THEN N', '
                    ELSE N''
                END +
                ISNULL(N'Supersedes ' + sp.loser_part, N''),
                N''
            )
    FROM #index_analysis AS ia_winner
    CROSS APPLY
    (
        SELECT
            loser_part =
                STUFF
                (
                    (
                        SELECT
                            N', ' +
                            ia_loser.index_name
                        FROM #index_analysis AS ia_loser
                        WHERE ia_loser.scope_hash = ia_winner.scope_hash
                        AND   ia_loser.action = N'DISABLE'
                        AND   ia_loser.target_index_name = ia_winner.index_name
                        AND   ia_loser.consolidation_rule IN
                              (
                                  N'Key Subset',
                                  N'Key Duplicate'
                              )
                        ORDER BY
                            ia_loser.index_name
                        /* TYPE plus .value() so an index named [a&b] isn't reported as [a&amp;b] */
                        FOR
                            XML
                            PATH(''),
                            TYPE
                    ).value('text()[1]', 'nvarchar(max)'),
                    1,
                    2,
                    N''
                ),
            constraint_part =
                N'Will replace constraint ' +
                STUFF
                (
                    (
                        SELECT
                            N', ' +
                            ia_uc.index_name
                        FROM #index_analysis AS ia_uc
                        WHERE ia_uc.scope_hash = ia_winner.scope_hash
                        AND   ia_uc.action = N'DISABLE'
                        AND   ia_uc.consolidation_rule = N'Unique Constraint Replacement'
                        AND   ia_uc.target_index_name = ia_winner.index_name
                        ORDER BY
                            ia_uc.index_name
                        FOR
                            XML
                            PATH(''),
                            TYPE
                    ).value('text()[1]', 'nvarchar(max)'),
                    1,
                    2,
                    N''
                )
    ) AS sp
    WHERE ia_winner.action = N'MAKE UNIQUE'
    AND   ia_winner.consolidation_rule = N'Unique Constraint Replacement'
    AND EXISTS
    (
        SELECT
            1/0
        FROM #index_analysis AS ia_loser
        WHERE ia_loser.scope_hash = ia_winner.scope_hash
        AND   ia_loser.key_filter_hash = ia_winner.key_filter_hash
        AND   ia_loser.action = N'DISABLE'
        AND   ia_loser.consolidation_rule = N'Key Duplicate'
        AND   ia_loser.target_index_name = ia_winner.index_name
    )
    AND   ia_winner.database_id = @current_database_id
    OPTION(RECOMPILE);

    IF @debug = 1
    BEGIN
        SELECT
            table_name = '#index_analysis after rule 7.6',
            ia.*
        FROM #index_analysis AS ia
        OPTION(RECOMPILE);
    END;

    /* Rule 8: Identify indexes with same keys but in different order after first column */
    /* This rule flags indexes that have the same set of key columns but ordered differently */
    /* These need manual review as they may be redundant depending on query patterns */
    UPDATE
        ia1
    SET
        ia1.consolidation_rule = N'Same Keys Different Order',
        ia1.action = N'REVIEW',  /* These need manual review */
        ia1.target_index_name = ia2.index_name  /* Reference the partner index */
    FROM #index_analysis AS ia1
    JOIN #index_analysis AS ia2
      ON  ia1.scope_hash = ia2.scope_hash  /* Same database and object */
      AND ia1.index_name < ia2.index_name  /* Only process each pair once */
      AND ia1.consolidation_rule IS NULL  /* Not already processed */
      AND ia2.consolidation_rule IS NULL  /* Not already processed */
      /* Both sides must have cleared @min_reads / @min_writes on their own */
      AND ia1.meets_usage_floor = 1
      AND ia2.meets_usage_floor = 1
      AND ISNULL(ia1.filter_definition, '') COLLATE Latin1_General_BIN2 = ISNULL(ia2.filter_definition, '')  /* Matching filters */
    WHERE
        /* Leading columns match */
        EXISTS
        (
            SELECT
                1/0
            FROM #index_details AS id1
            JOIN #index_details AS id2
              ON id2.column_position_hash = id1.column_position_hash
            WHERE id1.index_hash = ia1.index_hash
            AND   id2.index_hash = ia2.index_hash
            AND   id1.key_ordinal = 1
        )
        /*
        Same set of key columns but in different order.

        Both directions of EXCEPT have to come back empty for the two sets to be
        identical. One direction only proves that the first index's keys are
        all in the second, so an index with a subset of the other's keys passed
        whenever its name happened to sort first (pairs are visited once, lower
        name first) and was skipped whenever it sorted second: the label
        depended on the index names, and went to pairs whose key columns differ.
        */
        AND NOT EXISTS
        (
            /* Every key column of the first index is a key column of the second */
            SELECT
                id1.column_name COLLATE Latin1_General_BIN2
            FROM #index_details AS id1
            WHERE id1.index_hash = ia1.index_hash
            AND   id1.is_included_column = 0
            AND   id1.key_ordinal > 0

            EXCEPT

            SELECT
                id2.column_name COLLATE Latin1_General_BIN2
            FROM #index_details AS id2
            WHERE id2.index_hash = ia2.index_hash
            AND   id2.is_included_column = 0
            AND   id2.key_ordinal > 0
        )
        AND NOT EXISTS
        (
            /* And every key column of the second index is a key column of the first */
            SELECT
                id2.column_name COLLATE Latin1_General_BIN2
            FROM #index_details AS id2
            WHERE id2.index_hash = ia2.index_hash
            AND   id2.is_included_column = 0
            AND   id2.key_ordinal > 0

            EXCEPT

            SELECT
                id1.column_name COLLATE Latin1_General_BIN2
            FROM #index_details AS id1
            WHERE id1.index_hash = ia1.index_hash
            AND   id1.is_included_column = 0
            AND   id1.key_ordinal > 0
        )
        /* But the order is different (excluding the first column) */
        AND EXISTS
        (
            /* There's at least one column in a different position */
            SELECT
                1/0
            FROM #index_details AS id1
            JOIN #index_details AS id2
              ON  id2.scope_hash = id1.scope_hash
              AND id2.column_name COLLATE Latin1_General_BIN2 = id1.column_name
              AND id2.key_ordinal <> id1.key_ordinal
              AND id1.key_ordinal > 1  /* After the first column */
              AND id2.key_ordinal > 1  /* After the first column */
            WHERE id1.index_hash = ia1.index_hash
            AND   id2.index_hash = ia2.index_hash
        )
    AND   ia1.database_id = @current_database_id
    OPTION(RECOMPILE);

    IF @debug = 1
    BEGIN
        SELECT
            table_name = '#index_analysis after rule 8',
            ia.*
        FROM #index_analysis AS ia
        OPTION(RECOMPILE);
    END;

    /* Create a reference to the detailed summary that will appear at the end */
    IF @debug = 1
    BEGIN
        RAISERROR('Generating #index_cleanup_results insert', 0, 0) WITH NOWAIT;
    END;

    INSERT INTO
        #index_cleanup_results
    WITH
        (TABLOCK)
    (
        result_type,
        sort_order,
        database_name,
        schema_name,
        table_name,
        index_name,
        consolidation_rule,
        script_type,
        additional_info,
        target_index_name,
        superseded_info,
        original_index_definition,
        script,
        index_size_gb,
        index_rows,
        index_reads,
        index_writes
    )
    SELECT
        result_type = 'SUMMARY',
        sort_order = -1,
        database_name =
            N'processed databases: ' +
            CASE
                WHEN @get_all_databases = 0
                THEN ISNULL(@database_name, N'None')
                ELSE
                    ISNULL
                    (
                        STUFF
                        (
                            (
                                SELECT
                                    N', ' +
                                    d.database_name
                                FROM #databases AS d
                                ORDER BY
                                    d.database_name
                                FOR
                                    XML
                                    PATH(''),
                                    TYPE
                            ).value('.', 'nvarchar(max)'),
                            1,
                            2,
                            N''
                        ),
                        N'None'
                    )
            END,
        schema_name =
            N'skipped databases: ' +
            ISNULL
            (
                STUFF
                (
                    (
                        SELECT
                            N', ' +
                            rbs.database_name +
                            N' (' +
                            rbs.reason +
                            N')'
                        FROM #requested_but_skipped_databases AS rbs
                        ORDER BY
                            rbs.database_name
                        FOR
                            XML
                            PATH(''),
                            TYPE
                    ).value('.', 'nvarchar(max)'),
                    1,
                    2,
                    N''
                ),
                N'None'
            ),
        table_name = N'brought to you by erikdarling.com',
        index_name = N'for support: https://code.erikdarling.com/',
        consolidation_rule =
            N'run date: ' +
            CONVERT(nvarchar(30), SYSDATETIME(), 120) +
            N' | ' +
            CASE
                WHEN @uptime_warning = 1
                THEN N'WARNING: Server uptime only ' +
                     @uptime_days +
                     N' days - usage data may be incomplete!'
                ELSE N'Server uptime: ' +
                     @uptime_days +
                     N' days'
            END,
        script_type = N'Index Cleanup Scripts',
        additional_info = N'A detailed index analysis report appears after these scripts',
        target_index_name = N'ALWAYS TEST THESE RECOMMENDATIONS',
        superseded_info = N'IN A NON-PRODUCTION ENVIRONMENT FIRST!',
        original_index_definition = N'please enjoy responsibly!',
        script = N'happy index cleaning!',
        index_size_gb = 0,
        index_rows = 0,
        index_reads = 0,
        index_writes = 0
    OPTION(RECOMPILE);


    /* Identify key duplicates where both indexes have MERGE INCLUDES action */
    IF @debug = 1
    BEGIN
        RAISERROR('Generating #key_duplicate_dedupe insert', 0, 0) WITH NOWAIT;
    END;

    INSERT INTO
        #key_duplicate_dedupe
    WITH
        (TABLOCK)
    (
        database_id,
        object_id,
        database_name,
        schema_name,
        table_name,
        base_key_columns,
        filter_definition,
        winning_index_name
    )
    SELECT
        ia.database_id,
        ia.object_id,
        database_name = MAX(ia.database_name),
        schema_name = MAX(ia.schema_name),
        table_name = MAX(ia.table_name),
        base_key_columns = ia.key_columns,
        filter_definition = ISNULL(ia.filter_definition, N''),
        /* Choose a unique index first, then one a foreign key or IGNORE_DUP_KEY depends on, then the most included columns, then the first alphabetically */
        winning_index_name =
            (
                SELECT TOP (1)
                    candidate.index_name
                FROM #index_analysis AS candidate
                WHERE candidate.scope_hash = ia.scope_hash
                AND   candidate.key_filter_hash = ia.key_filter_hash
                AND   candidate.action = N'MERGE INCLUDES'
                AND   candidate.consolidation_rule = N'Key Duplicate'
                ORDER BY
                    /*
                    A unique index first. Rule 5 leaves more than one candidate
                    when an index's arbitrary partner was not the unique one, and
                    disabling the unique index for a non-unique duplicate drops
                    the uniqueness with nothing in the output to say so (#918)
                    */
                    candidate.is_unique DESC,
                    /*
                    Then the index a foreign key is backed by, then the one that
                    skips duplicate keys: the two terms index_priority gained in
                    #917 and #916, in the same order. Rule 5 leaves this step more
                    than one candidate when three or more indexes share a key, and
                    without them a plain unique index with more includes won here.
                    The guard then kept the foreign key's index and the keeper took
                    over IGNORE_DUP_KEY, so nothing broke, but the wrong index was
                    rebuilt and the right one was reported as a duplicate.
                    */
                    CASE
                        WHEN EXISTS
                        (
                            SELECT
                                1/0
                            FROM #index_details AS id_fkb
                            WHERE id_fkb.index_hash = candidate.index_hash
                            AND   id_fkb.is_foreign_key_backing = 1
                        )
                        THEN 1
                        ELSE 0
                    END DESC,
                    CASE
                        WHEN EXISTS
                        (
                            SELECT
                                1/0
                            FROM #index_details AS id_idk
                            WHERE id_idk.index_hash = candidate.index_hash
                            AND   id_idk.ignore_dup_key = 1
                        )
                        THEN 1
                        ELSE 0
                    END DESC,
                    /* Then prefer indexes with more included columns (by length as a proxy) */
                    LEN(ISNULL(candidate.included_columns, '')) DESC,
                    /* Then alphabetically for stability */
                    candidate.index_name
            )
    FROM #index_analysis AS ia
    WHERE ia.action = N'MERGE INCLUDES'
      AND ia.consolidation_rule = N'Key Duplicate'
      AND ia.database_id = @current_database_id
    GROUP BY
        ia.database_id,
        ia.object_id,
        ia.key_columns,
        ia.filter_definition,
        ia.scope_hash,
        ia.key_filter_hash
    HAVING
        COUNT_BIG(*) > 1
    OPTION(RECOMPILE); /* Only groups with multiple MERGE INCLUDES */

    /* Update the index_analysis table to make only one index the winner in each group */
    IF @debug = 1
    BEGIN
        RAISERROR('Generating #index_analysis updates', 0, 0) WITH NOWAIT;
    END;

    UPDATE
        ia
    SET
        ia.action = N'DISABLE',
        ia.target_index_name = kdd.winning_index_name,
        ia.superseded_by = NULL
    FROM #index_analysis AS ia
    JOIN #key_duplicate_dedupe AS kdd
      ON  ia.scope_hash = kdd.scope_hash
      AND ia.key_filter_hash = kdd.key_filter_hash
    WHERE ia.index_name <> kdd.winning_index_name
    AND   ia.action = N'MERGE INCLUDES'
    AND   ia.consolidation_rule = N'Key Duplicate'
    AND   ia.database_id = @current_database_id
    OPTION(RECOMPILE);

    /*
    Point every key duplicate loser at its group's winner.

    Rule 5 updates each index through a join to all of its duplicates, so each
    index takes its action and its target from one partner, whichever row the
    join applied. A loser can therefore point at an index that is itself being
    disabled: a partner Rule 5 disabled in favor of a third index, or a
    candidate the statement above just disabled. The single-winner merge below
    and the unwind after the foreign key guard both find a winner's losers by
    target_index_name, so a loser pointing at another loser could have its
    includes merged into no index, and the report named an index that is going
    away as its replacement.

    After the statement above, each group holds one MERGE INCLUDES row, its
    winner. Only a loser whose target is another key duplicate loser moves, so
    a Rule 7.6 duplicate that points at its MAKE UNIQUE winner stays put.
    */
    UPDATE
        ia
    SET
        ia.target_index_name = winner.index_name
    FROM #index_analysis AS ia
    JOIN #index_analysis AS target_loser
      ON  target_loser.scope_hash = ia.scope_hash
      AND target_loser.index_name = ia.target_index_name
    JOIN #index_analysis AS winner
      ON  winner.scope_hash = ia.scope_hash
      AND winner.key_filter_hash = ia.key_filter_hash
    WHERE ia.action = N'DISABLE'
    AND   ia.consolidation_rule = N'Key Duplicate'
    AND   target_loser.action = N'DISABLE'
    AND   target_loser.consolidation_rule = N'Key Duplicate'
    AND   winner.action = N'MERGE INCLUDES'
    AND   winner.consolidation_rule = N'Key Duplicate'
    AND   ia.database_id = @current_database_id
    OPTION(RECOMPILE);

    /*
    Write each winner's "Supersedes <index>" text from the losers that now
    point at it, so it names every index the winner replaces and never the
    winner itself. Editing a list of the group's candidates with REPLACE left
    the winner in its own list when its name sorted last, and Rule 5's text
    names only the one partner each index was paired with.

    Built from #index_analysis rows rather than by editing text, like the
    unwind after the foreign key guard, so a name that contains another
    index's name cannot be cut in the wrong place.
    */
    UPDATE
        ia
    SET
        ia.superseded_by =
            N'Supersedes ' +
            sp.loser_part
    FROM #index_analysis AS ia
    CROSS APPLY
    (
        SELECT
            loser_part =
                STUFF
                (
                    (
                        SELECT
                            N', ' +
                            ia_loser.index_name
                        FROM #index_analysis AS ia_loser
                        WHERE ia_loser.scope_hash = ia.scope_hash
                        AND   ia_loser.key_filter_hash = ia.key_filter_hash
                        AND   ia_loser.action = N'DISABLE'
                        AND   ia_loser.consolidation_rule = N'Key Duplicate'
                        AND   ia_loser.target_index_name = ia.index_name
                        ORDER BY
                            ia_loser.index_name
                        FOR
                            XML
                            PATH(''),
                            TYPE
                    ).value('text()[1]', 'nvarchar(max)'),
                    1,
                    2,
                    N''
                )
    ) AS sp
    WHERE ia.action = N'MERGE INCLUDES'
    AND   ia.consolidation_rule = N'Key Duplicate'
    AND   sp.loser_part IS NOT NULL
    AND   ia.database_id = @current_database_id
    OPTION(RECOMPILE);

    /* Merge all included columns from Key Duplicate indexes into the winning index */
    IF @debug = 1
    BEGIN
        RAISERROR('Merging included columns from Key Duplicate indexes', 0, 0) WITH NOWAIT;
    END;

    /*
    Merge every disabled duplicate's includes into the winner.

    This reads #index_details rather than splitting the winner's and losers'
    included_columns strings apart on ', '. That delimiter is ambiguous: a column
    name is allowed to contain a comma and a space, so [Last, First] used to tear
    into [Last and First], and the DISTINCT sort could then slot another column
    between the halves - emitting INCLUDE ([col_b], [Last, [zzz], First]), which
    fails with Msg 102 while the paired DISABLE of the loser still runs.

    #index_details already holds one row per column, so there is nothing to parse
    and nothing to re-escape. Winner and losers share key_filter_hash, meaning
    identical keys, and SQL Server will not let a key column also be an include,
    so no key-column exclusion is needed here.
    */
    UPDATE
        ia
    SET
        ia.included_columns =
            STUFF
            (
                (
                    SELECT
                        N', ' +
                        QUOTENAME(idc.column_name)
                    FROM #index_details AS idc
                    WHERE idc.is_included_column = 1
                    AND   idc.scope_hash = ia.scope_hash
                    AND
                    (
                        /* The winner's own includes */
                        idc.index_hash = ia.index_hash
                        /* Plus every duplicate it is about to disable */
                        OR EXISTS
                           (
                               SELECT
                                   1/0
                               FROM #index_analysis AS loser
                               WHERE loser.scope_hash = ia.scope_hash
                               AND   loser.key_filter_hash = ia.key_filter_hash
                               AND   loser.index_name <> ia.index_name
                               AND   loser.action = N'DISABLE'
                               AND   loser.consolidation_rule = N'Key Duplicate'
                               AND   loser.index_hash = idc.index_hash
                           )
                    )
                    GROUP BY
                        idc.column_name
                    ORDER BY
                        idc.column_name
                    FOR
                        XML
                        PATH(''),
                        TYPE
                ).value('text()[1]', 'nvarchar(max)'),
                1,
                2,
                N''
            )
    FROM #index_analysis AS ia
    WHERE ia.action = N'MERGE INCLUDES'
    AND   ia.consolidation_rule = N'Key Duplicate'
    AND   EXISTS
    (
        SELECT
            1/0
        FROM #key_duplicate_dedupe AS kdd
        WHERE kdd.scope_hash = ia.scope_hash
        AND   kdd.winning_index_name = ia.index_name
    )
    AND   ia.database_id = @current_database_id
    OPTION(RECOMPILE);

    /* Insert Key Duplicate winners into #merged_includes so they get MERGE scripts */
    INSERT INTO
        #merged_includes
    WITH
        (TABLOCK)
    (
        scope_hash,
        index_name,
        key_columns,
        merged_includes
    )
    SELECT
        ia.scope_hash,
        ia.index_name,
        ia.key_columns,
        ia.included_columns
    FROM #index_analysis AS ia
    WHERE ia.action = N'MERGE INCLUDES'
    AND   ia.consolidation_rule = N'Key Duplicate'
    AND   EXISTS
    (
        SELECT
            1/0
        FROM #key_duplicate_dedupe AS kdd
        WHERE kdd.scope_hash = ia.scope_hash
        AND   kdd.winning_index_name = ia.index_name
    )
    /* Only insert if there were actually losers with different includes */
    AND   EXISTS
    (
        SELECT
            1/0
        FROM #index_analysis AS loser
        WHERE loser.scope_hash = ia.scope_hash
        AND   loser.key_filter_hash = ia.key_filter_hash
        AND   loser.action = N'DISABLE'
        AND   loser.consolidation_rule = N'Key Duplicate'
        AND   loser.included_columns IS NOT NULL
        AND   ISNULL(loser.included_columns, N'') <> ISNULL(ia.included_columns, N'')
    )
    AND   ia.database_id = @current_database_id
    OPTION(RECOMPILE);

    /*
    Rule 5 settles a unique-vs-non-unique key duplicate in a single pass: the
    unique index is marked MERGE INCLUDES and the non-unique loser is marked
    DISABLE immediately. That leaves the group holding exactly one MERGE INCLUDES
    row, and #key_duplicate_dedupe above only collects groups holding more than
    one (HAVING COUNT_BIG(*) > 1), so nothing ever merged the loser's includes
    into the winner. The winner was then downgraded to KEEP further down for
    having no merged includes, while the loser's DISABLE still ran: any include
    the winner did not already carry was silently dropped.

    Rule 5 excludes unique constraints on both sides, so a winner reaching here
    is always a plain unique index. Unlike a constraint-backed index (Msg 1907),
    that accepts CREATE UNIQUE INDEX ... INCLUDE (...) WITH (DROP_EXISTING = ON),
    so the merge is safe to emit.

    Includes come from #index_details, one row per column, rather than from
    splitting included_columns on ', ' - a column name may legally contain a
    comma and a space, which made that delimiter ambiguous.

    Only rows whose merged list actually differs from what the winner already
    covers are recorded. When a loser's includes are a subset of the winner's,
    the existing KEEP plus the loser's DISABLE is already correct, and emitting a
    rebuild that changes nothing would be noise.
    */
    INSERT INTO
        #merged_includes
    WITH
        (TABLOCK)
    (
        scope_hash,
        index_name,
        key_columns,
        merged_includes
    )
    SELECT
        kd.scope_hash,
        kd.index_name,
        kd.key_columns,
        kd.merged_includes
    FROM
    (
        SELECT
            ia.scope_hash,
            ia.index_name,
            ia.key_columns,
            original_includes = ia.included_columns,
            merged_includes =
                STUFF
                (
                    (
                        SELECT
                            N', ' +
                            QUOTENAME(idc.column_name)
                        FROM #index_details AS idc
                        WHERE idc.is_included_column = 1
                        AND   idc.scope_hash = ia.scope_hash
                        AND
                        (
                            /* The winner's own includes */
                            idc.index_hash = ia.index_hash
                            /* Plus every duplicate it is about to disable */
                            OR EXISTS
                               (
                                   SELECT
                                       1/0
                                   FROM #index_analysis AS loser
                                   WHERE loser.scope_hash = ia.scope_hash
                                   AND   loser.key_filter_hash = ia.key_filter_hash
                                   AND   loser.target_index_name = ia.index_name
                                   AND   loser.action = N'DISABLE'
                                   AND   loser.consolidation_rule = N'Key Duplicate'
                                   AND   loser.index_hash = idc.index_hash
                               )
                        )
                        GROUP BY
                            idc.column_name
                        ORDER BY
                            idc.column_name
                        FOR
                            XML
                            PATH(''),
                            TYPE
                    ).value('text()[1]', 'nvarchar(max)'),
                    1,
                    2,
                    N''
                )
        FROM #index_analysis AS ia
        WHERE ia.action = N'MERGE INCLUDES'
        AND   ia.consolidation_rule = N'Key Duplicate'
        /* Leave the multi-winner groups handled above alone */
        AND   NOT EXISTS
        (
            SELECT
                1/0
            FROM #merged_includes AS mi
            WHERE mi.scope_hash = ia.scope_hash
            AND   mi.index_name = ia.index_name
        )
        AND   EXISTS
        (
            SELECT
                1/0
            FROM #index_analysis AS loser_check
            WHERE loser_check.scope_hash = ia.scope_hash
            AND   loser_check.key_filter_hash = ia.key_filter_hash
            AND   loser_check.target_index_name = ia.index_name
            AND   loser_check.action = N'DISABLE'
            AND   loser_check.consolidation_rule = N'Key Duplicate'
            AND   loser_check.included_columns IS NOT NULL
        )
        AND   ia.database_id = @current_database_id
    ) AS kd
    WHERE ISNULL(kd.merged_includes, N'') <> ISNULL(kd.original_includes, N'')
    OPTION(RECOMPILE);

    /*
    Apply them. Winners handled by the multi-winner path above already carry
    their merged list, so this only moves the single-winner rows just recorded.
    */
    UPDATE
        ia
    SET
        ia.included_columns = mi.merged_includes
    FROM #index_analysis AS ia
    JOIN #merged_includes AS mi
      ON  mi.scope_hash = ia.scope_hash
      AND mi.index_name = ia.index_name
    WHERE ia.action = N'MERGE INCLUDES'
    AND   ia.consolidation_rule = N'Key Duplicate'
    AND   ISNULL(ia.included_columns, N'') <> ISNULL(mi.merged_includes, N'')
    AND   ia.database_id = @current_database_id
    OPTION(RECOMPILE);

    IF @debug = 1
    BEGIN
        SELECT
            table_name = '#index_analysis after single-winner key duplicate merge',
            ia.*
        FROM #index_analysis AS ia
        OPTION(RECOMPILE);
    END;

    /* Find indexes with same key columns where one has includes that are a subset of another */
    IF @debug = 1
    BEGIN
        RAISERROR('Generating #include_subset_dedupe insert', 0, 0) WITH NOWAIT;
    END;

    INSERT INTO
        #include_subset_dedupe
    WITH
        (TABLOCK)
    (
        database_id,
        object_id,
        subset_index_name,
        superset_index_name,
        subset_included_columns,
        superset_included_columns
    )
    SELECT
        ia1.database_id,
        ia1.object_id,
        ia1.index_name AS subset_index_name,
        ia2.index_name AS superset_index_name,
        ia1.included_columns AS subset_included_columns,
        ia2.included_columns AS superset_included_columns
    FROM #index_analysis AS ia1
    JOIN #index_analysis AS ia2
      ON  ia1.scope_hash = ia2.scope_hash  /* Same database and object */
      AND ia1.key_filter_hash = ia2.key_filter_hash  /* Same keys and filter */
      AND ia1.index_name <> ia2.index_name
      AND ia1.action = N'MERGE INCLUDES'
      AND ia2.action = N'MERGE INCLUDES'
      AND ia1.consolidation_rule = N'Key Duplicate'
      AND ia2.consolidation_rule = N'Key Duplicate'
      /* Find where subset's includes are contained within superset's includes */
      AND
      (
           ia1.included_columns IS NULL
        OR CHARINDEX(ia1.included_columns, ia2.included_columns) > 0
      )
      /* Don't match if lengths are the same (would be exact duplicates) */
      AND
      (
           ia1.included_columns IS NULL
        OR ia2.included_columns IS NULL
        OR LEN(ia1.included_columns) < LEN(ia2.included_columns)
      )
    WHERE ia1.database_id = @current_database_id
    OPTION(RECOMPILE);

    /* Update the subset indexes to be disabled, since supersets already contain their columns */
    IF @debug = 1
    BEGIN
        RAISERROR('Generating #index_analysis updates', 0, 0) WITH NOWAIT;
    END;

    UPDATE
        ia
    SET
        ia.action = N'DISABLE',
        ia.target_index_name = isd.superset_index_name,
        ia.superseded_by = NULL
    FROM #index_analysis AS ia
    JOIN #include_subset_dedupe AS isd
      ON  ia.scope_hash = isd.scope_hash
      AND ia.index_name = isd.subset_index_name
    WHERE ia.database_id = @current_database_id
    OPTION(RECOMPILE);

    /* Update the superset indexes to indicate they supersede the subset indexes */
    UPDATE
        ia
    SET
        ia.superseded_by =
            CASE
                WHEN ia.superseded_by IS NULL
                THEN N'Supersedes ' +
                     isd.subset_index_name
                ELSE ia.superseded_by +
                     N', ' +
                     isd.subset_index_name
            END
    FROM #index_analysis AS ia
    JOIN #include_subset_dedupe AS isd
      ON  ia.scope_hash = isd.scope_hash
      AND ia.index_name = isd.superset_index_name
    WHERE ia.database_id = @current_database_id
    OPTION(RECOMPILE);

    /*
    Work out the row of each index that takes columns from the ones it replaces:
    its own, theirs and the clustering key, each column once. Without
    compression the row has 8060 bytes less its overhead, which depends on the
    clustering key (a uniquifier or a RID). Page compression takes about 4 more
    bytes per column, and an index that is already compressed stays so.
    */
    TRUNCATE TABLE
        #wide_merges;

    INSERT INTO
        #wide_merges
    WITH
        (TABLOCK)
    (
        scope_hash,
        index_name,
        row_too_wide
    )
    SELECT
        ia.scope_hash,
        ia.index_name,
        row_too_wide =
            CASE
                WHEN w.row_bytes + w.column_count / 8 + o.overhead > 8060
                THEN 1
                WHEN w.row_bytes + 4 * w.column_count + 20 > 8060
                AND  EXISTS
                     (
                         SELECT
                             1/0
                         FROM #partition_stats AS ps
                         WHERE ps.index_hash = ia.index_hash
                         AND   ps.data_compression_desc <> N'NONE'
                     )
                THEN 1
                ELSE 0
            END
    FROM #index_analysis AS ia
    CROSS APPLY
    (
        SELECT
            row_bytes = SUM(c.column_bytes),
            column_count = COUNT_BIG(*)
        FROM
        (
            SELECT
                id.column_id,
                column_bytes = MAX(id.column_bytes)
            FROM #index_details AS id
            WHERE id.database_id = ia.database_id
            AND   id.object_id = ia.object_id
            AND
            (
                 id.index_hash = ia.index_hash
              OR (id.index_id = 1 AND id.key_ordinal > 0)
              OR EXISTS
                 (
                     SELECT
                         1/0
                     FROM #index_analysis AS loser
                     WHERE loser.scope_hash = ia.scope_hash
                     AND   loser.target_index_name = ia.index_name
                     AND   loser.action = N'DISABLE'
                     AND   loser.consolidation_rule IN (N'Key Subset', N'Key Duplicate')
                     AND   loser.index_hash = id.index_hash
                 )
            )
            GROUP BY
                id.column_id
        ) AS c
    ) AS w
    CROSS APPLY
    (
        SELECT
            overhead =
                CASE
                    WHEN COUNT_BIG(*) = 0
                    THEN 13 /* Heap */
                    WHEN MIN(CONVERT(integer, id.is_unique)) = 1
                    THEN 5
                    ELSE 13 /* Uniquifier */
                END
        FROM #index_details AS id
        WHERE id.database_id = ia.database_id
        AND   id.object_id = ia.object_id
        AND   id.index_id = 1
    ) AS o
    WHERE ia.action IN (N'MERGE INCLUDES', N'MAKE UNIQUE')
    AND   ia.target_index_name IS NULL
    AND   ia.database_id = @current_database_id
    AND
    (
         w.row_bytes + w.column_count / 8 + o.overhead > 8060
      OR w.row_bytes + 4 * w.column_count + 20 > 8060
    )
    /* Only where a replaced index brings a column the keeper does not have */
    AND   EXISTS
    (
        SELECT
            1/0
        FROM #index_analysis AS loser
        JOIN #index_details AS id_loser
          ON id_loser.index_hash = loser.index_hash
        WHERE loser.scope_hash = ia.scope_hash
        AND   loser.target_index_name = ia.index_name
        AND   loser.action = N'DISABLE'
        AND   loser.consolidation_rule IN (N'Key Subset', N'Key Duplicate')
        AND   NOT EXISTS
        (
            SELECT
                1/0
            FROM #index_details AS id_own
            WHERE id_own.index_hash = ia.index_hash
            AND   id_own.column_id = id_loser.column_id
        )
    )
    OPTION(RECOMPILE);

    /* The merged row fits only without page compression */
    UPDATE
        ce
    SET
        ce.can_compress = 0,
        ce.reason = N'Merged index row is too wide for page compression'
    FROM #compression_eligibility AS ce
    JOIN #index_analysis AS ia
      ON ia.index_hash = ce.index_hash
    JOIN #wide_merges AS wm
      ON  wm.scope_hash = ia.scope_hash
      AND wm.index_name = ia.index_name
    WHERE wm.row_too_wide = 0
    AND   ce.can_compress = 1
    OPTION(RECOMPILE);

    /*
    The merged row does not fit at all: every replaced index that brings a new
    column stays, and the keeper keeps its own include list.
    */
    UPDATE
        loser
    SET
        loser.action = N'KEEP',
        loser.consolidation_rule = NULL,
        loser.target_index_name = NULL,
        loser.superseded_by = NULL
    FROM #index_analysis AS loser
    JOIN #wide_merges AS wm
      ON  wm.scope_hash = loser.scope_hash
      AND wm.index_name = loser.target_index_name
    JOIN #index_analysis AS ia
      ON  ia.scope_hash = wm.scope_hash
      AND ia.index_name = wm.index_name
    WHERE wm.row_too_wide = 1
    AND   loser.action = N'DISABLE'
    AND   loser.consolidation_rule IN (N'Key Subset', N'Key Duplicate')
    AND   EXISTS
    (
        SELECT
            1/0
        FROM #index_details AS id_loser
        WHERE id_loser.index_hash = loser.index_hash
        AND   NOT EXISTS
        (
            SELECT
                1/0
            FROM #index_details AS id_own
            WHERE id_own.index_hash = ia.index_hash
            AND   id_own.column_id = id_loser.column_id
        )
    )
    OPTION(RECOMPILE);

    UPDATE
        ia
    SET
        ia.included_columns =
            STUFF
            (
                (
                    SELECT
                        N', ' +
                        QUOTENAME(idc.column_name)
                    FROM #index_details AS idc
                    WHERE idc.index_hash = ia.index_hash
                    AND   idc.is_included_column = 1
                    GROUP BY
                        idc.column_name
                    ORDER BY
                        idc.column_name
                    FOR
                        XML
                        PATH(''),
                        TYPE
                ).value('text()[1]', 'nvarchar(max)'),
                1,
                2,
                N''
            ),
        ia.superseded_by =
            N'Supersedes ' +
            STUFF
            (
                (
                    SELECT
                        N', ' +
                        loser.index_name
                    FROM #index_analysis AS loser
                    WHERE loser.scope_hash = ia.scope_hash
                    AND   loser.target_index_name = ia.index_name
                    AND   loser.action = N'DISABLE'
                    ORDER BY
                        loser.index_name
                    FOR
                        XML
                        PATH(''),
                        TYPE
                ).value('text()[1]', 'nvarchar(max)'),
                1,
                2,
                N''
            )
    FROM #index_analysis AS ia
    JOIN #wide_merges AS wm
      ON  wm.scope_hash = ia.scope_hash
      AND wm.index_name = ia.index_name
    WHERE wm.row_too_wide = 1
    OPTION(RECOMPILE);

    /* A keeper left with nothing to replace is an ordinary kept index */
    UPDATE
        ia
    SET
        ia.action = N'KEEP',
        ia.consolidation_rule = NULL
    FROM #index_analysis AS ia
    JOIN #wide_merges AS wm
      ON  wm.scope_hash = ia.scope_hash
      AND wm.index_name = ia.index_name
    WHERE wm.row_too_wide = 1
    AND   ia.action = N'MERGE INCLUDES'
    AND   ia.superseded_by IS NULL
    OPTION(RECOMPILE);

    /*
    Record the keepers that have to take over IGNORE_DUP_KEY from a loser (#916).

    Two unique structures on the same keys can differ in IGNORE_DUP_KEY, and
    removing the one that has it changes what an insert of a duplicate key does:
    measured on 2022 CU27, SQL Server skips the row while either structure skips
    it, and raises 2601 once the last one is gone. The term above makes the
    skipper win its own pair, so the common case needs nothing carried. Two
    things still reach here:

      - A pair the skipper LOSES, which today means a foreign key is backed by
        the other structure. That term outranks this one on purpose - keeping the
        index the key depends on and giving it IGNORE_DUP_KEY is the one outcome
        where nothing changes, measured in both directions.
      - Rule 7, which does not read index_priority at all: it keeps the
        nonclustered index and drops the constraint whichever of them skips.

    Collected here, before the rules' losers are read by anything else, and
    consumed in two places: the WITH list of a keeper that is being rebuilt
    anyway, and an ALTER INDEX ... SET for one that is not.
    */
    INSERT INTO
        #ignore_dup_key_carried
    WITH
        (TABLOCK)
    (
        index_hash,
        loser_index_name,
        keeper_is_unique_constraint
    )
    SELECT
        ia_keep.index_hash,
        loser_index_name =
            MIN(ia_loser.index_name),
        keeper_is_unique_constraint =
            MAX(CONVERT(integer, id_keep.is_unique_constraint))
    FROM #index_analysis AS ia_keep
    JOIN #index_details AS id_keep
      ON id_keep.index_hash = ia_keep.index_hash
    JOIN #index_analysis AS ia_loser
      ON  ia_loser.scope_hash = ia_keep.scope_hash
      AND ia_loser.target_index_name = ia_keep.index_name
      AND ia_loser.index_name <> ia_keep.index_name
    JOIN #index_details AS id_loser
      ON id_loser.index_hash = ia_loser.index_hash
    WHERE ia_keep.database_id = @current_database_id
    AND   ia_loser.action = N'DISABLE'
    /* The loser skips duplicates and the keeper does not, so the behaviour would change */
    AND   id_loser.ignore_dup_key = 1
    AND   id_keep.ignore_dup_key = 0
    GROUP BY
        ia_keep.index_hash
    OPTION(RECOMPILE);

    SET @rc = ROWCOUNT_BIG();

    IF @debug = 1
    BEGIN
        RAISERROR('%I64d keeper(s) have to take over IGNORE_DUP_KEY', 0, 0, @rc) WITH NOWAIT;
    END;

    /*
    Never disable an index that a foreign key is backed by.

    A foreign key names its backing index in sys.foreign_keys.key_index_id, and
    ALTER INDEX ... DISABLE against that index disables the foreign key too. SQL
    Server only prints a warning, so the cleanup script looks like it worked
    while the key stops being enforced: measured on 2022 CU27, the key is left
    is_disabled = 1 and is_not_trusted = 1, and an INSERT naming a parent row
    that does not exist succeeds from then on.

    The per-column is_foreign_key_reference flag the dedupe rules already check
    cannot answer this. It says a key points at the COLUMN, so with two unique
    indexes on the same column it is 1 for both and tells us nothing about which
    one the key depends on. That is the pair in the repro: the key is backed by
    the index the rules disabled.

    This sits after every rule rather than inside each one. The rules pick a
    loser in nine places, by priority, by width and by name, and a guard in each
    is a guard the tenth rule can be written without.

    Clearing superseded_by on the LOSER row below changes nothing, because a
    loser's superseded_by is already NULL: the claim "Supersedes <index>" and the
    merged include list both live on the WINNER's row, which still carries them
    after this statement. The statement after it unwinds the winners, so no
    keeper is left claiming it supersedes an index that is staying, or getting a
    MERGE SCRIPT that adds the includes of an index that is staying.

    consolidation_rule and target_index_name are deliberately LEFT ALONE. The
    rule still matched, and the reporting insert below reads both to say which
    index this one duplicates, so a reader learns the pair exists instead of
    seeing the index pass silently. The action is what decides what happens to
    it, and that is now KEEP.

    Both indexes are kept when the loser backs a key. Promoting the other one
    instead is not safe to do blindly: when both back keys there is no loser to
    pick at all, and that is the case this would get wrong.

    Only DISABLE is reverted. MERGE INCLUDES rebuilds its index through
    DROP_EXISTING with the key columns intact, so the key keeps its backing
    index and the foreign key is never touched.
    */
    UPDATE
        ia
    SET
        ia.action = N'KEEP',
        ia.superseded_by = NULL
    OUTPUT
        inserted.index_hash
    INTO #foreign_key_kept
        (index_hash)
    FROM #index_analysis AS ia
    WHERE ia.action = N'DISABLE'
    AND   ia.database_id = @current_database_id
    AND EXISTS
    (
        SELECT
            1/0
        FROM #index_details AS id_fkb
        WHERE id_fkb.index_hash = ia.index_hash
        AND   id_fkb.is_foreign_key_backing = 1
    )
    OPTION(RECOMPILE);

    SET @rc = ROWCOUNT_BIG();

    IF @debug = 1
    BEGIN
        RAISERROR('Kept %I64d index(es) a foreign key is backed by', 0, 0, @rc) WITH NOWAIT;
    END;

    /*
    Unwind the winners of the indexes the guard just kept.

    A winner's include list and its "Supersedes <index>" text were built while
    the loser was still going to be disabled. With the loser staying, a winner
    left alone would be rebuilt with includes it has no reason to absorb, and its
    report would claim it supersedes an index that is staying.

    Each affected winner gets its include list rebuilt from its own includes plus
    those of the losers still being disabled, and its superseded_by rebuilt from
    the same losers. A MERGE INCLUDES winner left with no loser goes back to KEEP.
    A MAKE UNIQUE winner is not reverted: it still replaces its constraint.

    The same unwind covers the winner of an index Rule 7.5 promoted to MAKE
    UNIQUE. That index was a Key Subset or Key Duplicate loser until Rule 7.5
    rewrote its action and cleared its target, so the winner's include list and
    "Supersedes <index>" text still count it as a loser, and the winner would be
    rebuilt to take the includes of an index that is staying. The row Rule 7.5
    left in #promoted_losers names the winner, since the loser's own target is
    gone.

    Both strings come from #index_details and #index_analysis rows rather than
    from editing the old text, so a name that contains another index's name, or a
    comma, cannot be cut in the wrong place.
    */
    UPDATE
        ia
    SET
        ia.included_columns =
            STUFF
            (
                (
                    SELECT
                        N', ' +
                        QUOTENAME(idc.column_name)
                    FROM #index_details AS idc
                    WHERE idc.is_included_column = 1
                    AND   idc.scope_hash = ia.scope_hash
                    AND
                    (
                        /* The winner's own includes */
                        idc.index_hash = ia.index_hash
                        /* Plus those of the losers still being disabled */
                        OR EXISTS
                           (
                               SELECT
                                   1/0
                               FROM #index_analysis AS ia_loser
                               WHERE ia_loser.scope_hash = ia.scope_hash
                               AND   ia_loser.action = N'DISABLE'
                               AND   ia_loser.target_index_name = ia.index_name
                               AND   ia_loser.consolidation_rule IN
                                     (
                                         N'Key Subset',
                                         N'Key Duplicate'
                                     )
                               AND   ia_loser.index_hash = idc.index_hash
                           )
                    )
                    /* A column already in the winner's key doesn't need including */
                    AND NOT EXISTS
                    (
                        SELECT
                            1/0
                        FROM #index_details AS idk
                        WHERE idk.index_hash = ia.index_hash
                        AND   idk.is_included_column = 0
                        AND   idk.column_name COLLATE Latin1_General_BIN2 = idc.column_name
                    )
                    GROUP BY
                        idc.column_name
                    ORDER BY
                        idc.column_name
                    FOR
                        XML
                        PATH(''),
                        TYPE
                ).value('text()[1]', 'nvarchar(max)'),
                1,
                2,
                N''
            ),
        ia.superseded_by =
            NULLIF
            (
                ISNULL(sp.constraint_part, N'') +
                CASE
                    WHEN sp.constraint_part IS NOT NULL
                    AND  sp.loser_part IS NOT NULL
                    THEN N', '
                    ELSE N''
                END +
                ISNULL(N'Supersedes ' + sp.loser_part, N''),
                N''
            ),
        ia.action =
            CASE
                WHEN ia.action = N'MERGE INCLUDES'
                AND  sp.loser_part IS NULL
                THEN N'KEEP'
                ELSE ia.action
            END
    FROM #index_analysis AS ia
    CROSS APPLY
    (
        SELECT
            loser_part =
                STUFF
                (
                    (
                        SELECT
                            N', ' +
                            ia_loser.index_name
                        FROM #index_analysis AS ia_loser
                        WHERE ia_loser.scope_hash = ia.scope_hash
                        AND   ia_loser.action = N'DISABLE'
                        AND   ia_loser.target_index_name = ia.index_name
                        AND   ia_loser.consolidation_rule IN
                              (
                                  N'Key Subset',
                                  N'Key Duplicate'
                              )
                        ORDER BY
                            ia_loser.index_name
                        FOR
                            XML
                            PATH(''),
                            TYPE
                    ).value('text()[1]', 'nvarchar(max)'),
                    1,
                    2,
                    N''
                ),
            constraint_part =
                N'Will replace constraint ' +
                STUFF
                (
                    (
                        SELECT
                            N', ' +
                            ia_uc.index_name
                        FROM #index_analysis AS ia_uc
                        WHERE ia_uc.scope_hash = ia.scope_hash
                        AND   ia_uc.action = N'DISABLE'
                        AND   ia_uc.consolidation_rule = N'Unique Constraint Replacement'
                        AND   ia_uc.target_index_name = ia.index_name
                        ORDER BY
                            ia_uc.index_name
                        FOR
                            XML
                            PATH(''),
                            TYPE
                    ).value('text()[1]', 'nvarchar(max)'),
                    1,
                    2,
                    N''
                )
    ) AS sp
    WHERE ia.action IN (N'MERGE INCLUDES', N'MAKE UNIQUE')
    AND   ia.database_id = @current_database_id
    AND
    (
        EXISTS
        (
            SELECT
                1/0
            FROM #index_analysis AS ia_kept
            JOIN #foreign_key_kept AS fkk
              ON fkk.index_hash = ia_kept.index_hash
            WHERE ia_kept.scope_hash = ia.scope_hash
            AND   ia_kept.target_index_name = ia.index_name
            AND   ia_kept.consolidation_rule IN
                  (
                      N'Key Subset',
                      N'Key Duplicate'
                  )
        )
        OR EXISTS
        (
            SELECT
                1/0
            FROM #promoted_losers AS pl
            WHERE pl.database_id = ia.database_id
            AND   pl.object_id = ia.object_id
            AND   pl.previous_target = ia.index_name
            AND   pl.previous_action = N'DISABLE'
            AND   pl.previous_rule IN
                  (
                      N'Key Subset',
                      N'Key Duplicate'
                  )
        )
    )
    OPTION(RECOMPILE);

    /*
    Update winning indexes that don't actually need changes to have action = N'KEEP'.

    A MERGE SCRIPT rebuilds the whole index through DROP_EXISTING, which is a lot
    of work on a large table, so it is only worth emitting when it changes the
    index: the merged include list differs from the index's current one, or a
    MAKE UNIQUE row turns a non-unique index into a unique one. Options such as
    compression are covered by the compression row below, which an index reaches
    once it is KEEP, so no compression advice is lost.

    The merged list is compared with the index's own includes, rebuilt from
    #index_details in the same order the list was built in. The check this
    replaces asked whether Rule 6 had recorded merged includes for the index, but
    Rule 6 records a row for every Key Superset winner whether or not the list
    changed, and the check only ever looked at MERGE INCLUDES rows, so it missed
    both a superset that already covers its subset and a unique index that
    already replaces its constraint.

    Every statement that writes included_columns builds the list the same way:
    QUOTENAME(column_name), joined with ', ', in column_name order. That covers
    Rule 6, the other merges, and the winner unwind above. If one of them ever
    orders the list differently, an unchanged list stops matching here, and the
    index gets a MERGE SCRIPT that changes nothing again. Keep them in step.
    */
    UPDATE
        ia
    SET
        /* Change action to 'KEEP' for indexes that don't need to be modified */
        ia.action = N'KEEP'
    FROM #index_analysis AS ia
    WHERE ia.action IN (N'MERGE INCLUDES', N'MAKE UNIQUE')
    AND   ia.database_id = @current_database_id
    /* A MAKE UNIQUE row only changes the index when it is not unique yet */
    AND
    (
         ia.action = N'MERGE INCLUDES'
      OR ia.is_unique = 1
    )
    /* The merged include list is the index's own include list */
    AND   ISNULL(ia.included_columns, N'') =
          ISNULL
          (
              STUFF
              (
                  (
                      SELECT
                          N', ' +
                          QUOTENAME(idc.column_name)
                      FROM #index_details AS idc
                      WHERE idc.index_hash = ia.index_hash
                      AND   idc.is_included_column = 1
                      GROUP BY
                          idc.column_name
                      ORDER BY
                          idc.column_name
                      FOR
                          XML
                          PATH(''),
                          TYPE
                  ).value('text()[1]', 'nvarchar(max)'),
                  1,
                  2,
                  N''
              ),
              N''
          )
    OPTION(RECOMPILE);

    /* Insert merge scripts for indexes */
    IF @debug = 1
    BEGIN
        SELECT
            table_name = '#index_analysis after all updates',
            ia.*
        FROM #index_analysis AS ia
        OPTION(RECOMPILE);

        RAISERROR('Generating #index_cleanup_results insert, MERGE', 0, 0) WITH NOWAIT;
    END;

    INSERT INTO
        #index_cleanup_results
    WITH
        (TABLOCK)
    (
        result_type,
        sort_order,
        database_name,
        schema_name,
        table_name,
        index_name,
        script_type,
        consolidation_rule,
        target_index_name,
        script,
        additional_info,
        superseded_info,
        original_index_definition,
        index_size_gb,
        index_rows,
        index_reads,
        index_writes
    )
    SELECT DISTINCT
        result_type = 'MERGE',
        /* Put merge target indexes higher in sort order (5) so they appear before
           indexes that will be disabled (20) */
        sort_order = 5,
        ia.database_name,
        ia.schema_name,
        ia.table_name,
        ia.index_name,
        script_type = N'MERGE SCRIPT',
        ia.consolidation_rule,
        ia.target_index_name,
        script =
            /* SQL Agent and ODBC sqlcmd connect with it OFF, and then the MERGE fails while the DISABLE after it works */
            N'SET QUOTED_IDENTIFIER ON; ' +
            CASE
                WHEN ia.action = N'MAKE UNIQUE'
                THEN N'CREATE UNIQUE '
                WHEN ia.is_unique = 1
                THEN N'CREATE UNIQUE '
                ELSE N'CREATE '
            END +
            N'INDEX ' +
            QUOTENAME(ia.index_name) +
            N' ON ' +
            QUOTENAME(ia.database_name) +
            N'.' +
            QUOTENAME(ia.schema_name) +
            N'.' +
            QUOTENAME(ia.table_name) +
            N' (' +
            ia.key_columns +
            N')' +
            CASE
                WHEN ia.included_columns IS NOT NULL
                AND  LEN(ia.included_columns) > 0
                AND  ia.action = N'MERGE INCLUDES'
                THEN N' INCLUDE (' +
                     ia.included_columns +
                     N')'
                WHEN ia.included_columns IS NOT NULL
                AND  LEN(ia.included_columns) > 0
                THEN N' INCLUDE (' +
                     ia.included_columns +
                     N')'
                ELSE N''
            END +
            CASE
                WHEN ia.filter_definition IS NOT NULL
                THEN N' WHERE ' +
                     ia.filter_definition
                ELSE N''
            END +
            N' WITH (DROP_EXISTING = ON, FILLFACTOR = 100, SORT_IN_TEMPDB = ON, ONLINE = ' +
            /*
            SQL Server refuses CREATE INDEX ... WITH (DROP_EXISTING = ON, ONLINE = ON)
            on a table whose base is a clustered columnstore index: measured on 2022
            CU27, Msg 35352. The paired DISABLE still runs, so the loser's columns
            would be covered by nothing. ALTER INDEX ... REBUILD WITH (ONLINE = ON) is
            accepted on the same table, and a nonclustered columnstore index does not
            cause the error, so only this case is written offline.
            */
            CASE
                WHEN @online = 1
                AND  NOT EXISTS
                (
                    SELECT
                        1/0
                    FROM #filtered_objects AS fo_cci
                    WHERE fo_cci.database_id = ia.database_id
                    AND   fo_cci.object_id = ia.object_id
                    AND   fo_cci.index_type = 5
                )
                THEN N'ON'
                ELSE N'OFF'
            END +
            CASE
                WHEN ce.can_compress = 1
                THEN N', DATA_COMPRESSION = PAGE'
                ELSE N''
                END +
            CASE
                WHEN @supports_optimize_for_sequential_key = 1
                AND EXISTS
                (
                    SELECT
                        1/0
                    FROM #index_details AS id_ofsk
                    WHERE id_ofsk.index_hash = ia.index_hash
                    AND   id_ofsk.optimize_for_sequential_key = 1
                )
                THEN N', OPTIMIZE_FOR_SEQUENTIAL_KEY = ON'
                ELSE N''
            END +
            /*
            DROP_EXISTING resets both options below to OFF, so carry them. The index
            also carries IGNORE_DUP_KEY from any structure of its pair the scripts
            remove, not only from a unique constraint a MAKE UNIQUE row replaces
            (#914, generalised by #916): whatever is going away, the structure that
            takes over enforcing uniqueness has to keep skipping the duplicates it
            used to skip, or those inserts start failing with error 2601.

            #ignore_dup_key_carried is the whole population - a keeper that does not
            skip with a loser that does - so this arm and the ALTER INDEX ... SET row
            below read one definition rather than two that can drift apart. The
            keeper's own flag still stands on its own: an index that already skips
            keeps doing so through the rebuild whether or not it won a pair.
            */
            CASE
                WHEN EXISTS
                (
                    SELECT
                        1/0
                    FROM #index_details AS id_idk
                    WHERE id_idk.index_hash = ia.index_hash
                    AND   id_idk.ignore_dup_key = 1
                )
                OR EXISTS
                (
                    SELECT
                        1/0
                    FROM #ignore_dup_key_carried AS idkc
                    WHERE idkc.index_hash = ia.index_hash
                    AND   idkc.keeper_is_unique_constraint = 0
                )
                THEN N', IGNORE_DUP_KEY = ON'
                ELSE N''
            END +
            CASE
                WHEN EXISTS
                (
                    SELECT
                        1/0
                    FROM #index_details AS id_nrc
                    WHERE id_nrc.index_hash = ia.index_hash
                    AND   id_nrc.no_recompute = 1
                )
                THEN N', STATISTICS_NORECOMPUTE = ON'
                ELSE N''
            END +
            /*
            DROP_EXISTING resets these three as well: row and page locks back to
            allowed, and incremental statistics back to OFF. Only a value that
            differs from the default needs naming.
            */
            CASE
                WHEN EXISTS
                (
                    SELECT
                        1/0
                    FROM #index_details AS id_apl
                    WHERE id_apl.index_hash = ia.index_hash
                    AND   id_apl.allow_page_locks = 0
                )
                THEN N', ALLOW_PAGE_LOCKS = OFF'
                ELSE N''
            END +
            CASE
                WHEN EXISTS
                (
                    SELECT
                        1/0
                    FROM #index_details AS id_arl
                    WHERE id_arl.index_hash = ia.index_hash
                    AND   id_arl.allow_row_locks = 0
                )
                THEN N', ALLOW_ROW_LOCKS = OFF'
                ELSE N''
            END +
            CASE
                WHEN EXISTS
                (
                    SELECT
                        1/0
                    FROM #index_details AS id_inc
                    WHERE id_inc.index_hash = ia.index_hash
                    AND   id_inc.is_incremental = 1
                )
                THEN N', STATISTICS_INCREMENTAL = ON'
                ELSE N''
            END +
            N')' +
            CASE
                WHEN ps.partition_function_name IS NOT NULL
                THEN N' ON ' +
                     QUOTENAME(ps.built_on) +
                     N'(' +
                     ISNULL(ps.partition_columns, N'') +
                     N')'
                WHEN ps.built_on IS NOT NULL
                THEN N' ON ' +
                     QUOTENAME(ps.built_on)
                ELSE N''
            END + N';',
            /* Additional info about what this script does */
        additional_info =
            ISNULL
            (
                CASE
                    WHEN ia.action = N'MERGE INCLUDES'
                    THEN N'This index will absorb includes from duplicate indexes'
                    WHEN ia.action = N'MAKE UNIQUE'
                    THEN N'This index will replace a unique constraint'
                    ELSE NULL
                END + N'. ',
                N''
            ) +
            N'This script empties the usage numbers of the index, so wait before you run sp_IndexCleanup again',
        /* Add superseded_by information if available */
        ia.superseded_by,
        /* Original index definition for validation */
        ia.original_index_definition,
        ps_roll.total_space_gb,
        ps_roll.total_rows,
        index_reads =
            (id.user_seeks + id.user_scans + id.user_lookups),
        id.user_updates
    FROM #index_analysis AS ia
    LEFT JOIN #partition_rollup AS ps_roll
      ON ps_roll.index_hash = ia.index_hash
    LEFT JOIN #index_details AS id
      ON  id.index_hash = ia.index_hash
      AND id.is_included_column = 0 /* Get only one row per index */
      AND id.key_ordinal > 0
    LEFT JOIN
    (
        /* Get the partition info for each index */
        SELECT
            ps.database_id,
            ps.object_id,
            ps.index_id,
            ps.index_hash,
            ps.built_on,
            ps.partition_function_name,
            ps.partition_columns
        FROM #partition_stats AS ps
        GROUP BY
            ps.database_id,
            ps.object_id,
            ps.index_id,
            ps.index_hash,
            ps.built_on,
            ps.partition_function_name,
            ps.partition_columns
    ) AS ps
      ON ia.index_hash = ps.index_hash
    LEFT JOIN #compression_eligibility AS ce
      ON ia.index_hash = ce.index_hash
    WHERE ia.action IN (N'MERGE INCLUDES', N'MAKE UNIQUE')
    /* Only create merge scripts for the indexes that should remain after merging */
    AND   ia.target_index_name IS NULL
    /*
    Backstop behind the Rule 3 target exclusions: CREATE INDEX ... WITH
    (DROP_EXISTING = ON) can never succeed against a constraint-backed
    index (Msg 1907), so no matter what upstream rules decide, never
    emit a merge script for one.

    "Constraint-backed" means a primary key as well as a unique
    constraint. is_unique_constraint is 0 for a primary key, so testing
    it alone left PKs unguarded here.
    */
    AND NOT EXISTS
    (
        SELECT
            1/0
        FROM #index_details AS id_uc_guard
        WHERE id_uc_guard.index_hash = ia.index_hash
        AND
        (
             id_uc_guard.is_unique_constraint = 1
          OR id_uc_guard.is_primary_key = 1
        )
    )
    /*
    Second backstop, behind the Rule 7 / 7.5 guards: any script that
    comes out of here as CREATE UNIQUE must not partition on a column
    outside its own key, or SQL Server rejects it with Msg 1908 — and
    the paired DROP CONSTRAINT would still succeed, leaving the table
    with no uniqueness at all.
    */
    AND
    (
           ia.action <> N'MAKE UNIQUE'
       AND ia.is_unique = 0
        OR NOT EXISTS
           (
               SELECT
                   1/0
               FROM #partition_stats AS ps_uq_guard
               WHERE ps_uq_guard.index_hash = ia.index_hash
               AND   ps_uq_guard.partition_columns IS NOT NULL
               AND   CHARINDEX(ps_uq_guard.partition_columns, ia.key_columns) = 0
           )
    )
    AND   ia.database_id = @current_database_id
    OPTION(RECOMPILE);

    /* Debug which indexes are getting MERGE scripts */
    IF @debug = 1
    BEGIN
        RAISERROR('Indexes getting MERGE scripts:', 0, 0) WITH NOWAIT;
        SELECT
            ia.index_name,
            ia.action,
            ia.consolidation_rule,
            ia.target_index_name,
            script_type = 'WILL GET MERGE SCRIPT',
            ia.included_columns
        FROM #index_analysis AS ia
        WHERE ia.action IN (N'MERGE INCLUDES', N'MAKE UNIQUE')
        AND   ia.target_index_name IS NULL
        ORDER BY
            ia.index_name
        OPTION(RECOMPILE);
    END;

    /*
    Hand IGNORE_DUP_KEY to a keeper that is not being rebuilt (#916).

    A keeper that gets a MERGE SCRIPT already carries the option in its WITH list
    above, so this row is for the rest: a plain KEEP, and the Rule 7 index that
    replaces a constraint and was already unique, which #914 writes no script for
    because the rebuild would add neither a column nor uniqueness.

    sort_order 6, between the merge scripts (5) and the disables (20), and that
    ordering is the point rather than cosmetics: while either structure skips a
    duplicate, SQL Server skips it, so the keeper has to be skipping BEFORE the
    loser is disabled. Run the other way round, an insert between the two
    statements fails with 2601.

    Measured on 2022 CU27: ALTER INDEX ... SET (IGNORE_DUP_KEY = ON) against a
    plain unique index is accepted, leaves sys.indexes.ignore_dup_key = 1, and the
    index then skips a duplicate for a single-row and a 500-row insert alike. The
    constraint keeper that cannot take it never reaches here - it is filtered out
    below, and its pair was left alone by the guard above.
    */
    IF @debug = 1
    BEGIN
        RAISERROR('Generating #index_cleanup_results insert, IGNORE_DUP_KEY', 0, 0) WITH NOWAIT;
    END;

    INSERT INTO
        #index_cleanup_results
    WITH
        (TABLOCK)
    (
        result_type,
        sort_order,
        database_name,
        schema_name,
        table_name,
        index_name,
        script_type,
        consolidation_rule,
        target_index_name,
        script,
        additional_info
    )
    SELECT
        result_type = 'IGNORE_DUP_KEY',
        sort_order = 6,
        ia.database_name,
        ia.schema_name,
        ia.table_name,
        ia.index_name,
        script_type = N'IGNORE_DUP_KEY SCRIPT',
        ia.consolidation_rule,
        ia.target_index_name,
        script =
            N'ALTER INDEX ' +
            QUOTENAME(ia.index_name) +
            N' ON ' +
            QUOTENAME(ia.database_name) +
            N'.' +
            QUOTENAME(ia.schema_name) +
            N'.' +
            QUOTENAME(ia.table_name) +
            N' SET (IGNORE_DUP_KEY = ON);',
        additional_info =
            N'Takes over IGNORE_DUP_KEY from ' +
            idkc.loser_index_name +
            N', which the scripts remove. Without it, an insert of a duplicate key starts failing with error 2601 instead of skipping the row. Run this before the DISABLE script.'
    FROM #index_analysis AS ia
    JOIN #ignore_dup_key_carried AS idkc
      ON idkc.index_hash = ia.index_hash
    WHERE ia.database_id = @current_database_id
    AND   idkc.keeper_is_unique_constraint = 0
    /* A rebuilt keeper carries the option in its own WITH list instead */
    AND   ia.action NOT IN (N'MERGE INCLUDES', N'MAKE UNIQUE')
    /* The loser has to actually be going away: either guard may have kept it */
    AND EXISTS
    (
        SELECT
            1/0
        FROM #index_analysis AS ia_loser
        WHERE ia_loser.scope_hash = ia.scope_hash
        AND   ia_loser.target_index_name = ia.index_name
        AND   ia_loser.action = N'DISABLE'
    )
    OPTION(RECOMPILE);

    /* Insert disable scripts for unneeded indexes */
    IF @debug = 1
    BEGIN
        RAISERROR('Generating #index_cleanup_results insert, DISABLE', 0, 0) WITH NOWAIT;

        /* Debug for indexes that should get DISABLE scripts */
        RAISERROR('Indexes that should get DISABLE scripts:', 0, 0) WITH NOWAIT;
        SELECT
            ia.index_name,
            ia.consolidation_rule,
            ia.action,
            ia.target_index_name,
            ia.is_unique,
            ia.index_priority,
            is_unique_constraint =
                CASE
                    WHEN EXISTS
                    (
                        SELECT
                            1/0
                        FROM #index_details AS id
                        WHERE id.index_hash = ia.index_hash
                        AND   id.is_unique_constraint = 1
                    )
                    THEN 'YES'
                    ELSE 'NO'
                END,
            make_unique_target =
                CASE
                    WHEN EXISTS
                    (
                        SELECT
                            1/0
                        FROM #index_analysis AS ia_make
                        WHERE ia_make.scope_hash = ia.scope_hash
                        AND   ia_make.action = N'MAKE UNIQUE'
                        AND   ia_make.target_index_name = ia.index_name
                    )
                    THEN 'YES'
                    ELSE 'NO'
                END,
            will_get_script =
                CASE
                    WHEN ia.action = N'DISABLE'
                    AND NOT EXISTS
                    (
                        SELECT 1
                        FROM #index_details AS id_uc
                        WHERE id_uc.index_hash = ia.index_hash
                        AND id_uc.is_unique_constraint = 1
                    )
                    THEN 'YES'
                    ELSE 'NO'
                END
        FROM #index_analysis AS ia
        ORDER BY
            ia.index_name
        OPTION(RECOMPILE);

        /* Debug for all indexes marked with action = DISABLE */
        RAISERROR('All indexes with action = DISABLE:', 0, 0) WITH NOWAIT;
        SELECT
            ia.index_name,
            ia.consolidation_rule,
            ia.action,
            ia.target_index_name
        FROM #index_analysis AS ia
        WHERE ia.action = N'DISABLE'
        ORDER BY
            ia.index_name
        OPTION(RECOMPILE);
    END;

    INSERT INTO
        #index_cleanup_results
    WITH
        (TABLOCK)
    (
        result_type,
        sort_order,
        database_name,
        schema_name,
        table_name,
        index_name,
        script_type,
        consolidation_rule,
        script,
        additional_info,
        target_index_name,
        superseded_info,
        original_index_definition,
        index_size_gb,
        index_rows,
        index_reads,
        index_writes
    )
    SELECT DISTINCT
        result_type = 'DISABLE',
        /* Sort duplicate/subset indexes first (20), then unused indexes last (25) */
        sort_order =
            CASE
                WHEN ia.consolidation_rule LIKE 'Unused Index%'
                THEN 25
                ELSE 20
            END,
        ia.database_name,
        ia.schema_name,
        ia.table_name,
        ia.index_name,
        script_type = 'DISABLE SCRIPT',
        ia.consolidation_rule,
        script =
            /* Use regular DISABLE syntax for indexes */
            N'ALTER INDEX ' +
            QUOTENAME(ia.index_name) +
            N' ON ' +
            QUOTENAME(ia.database_name) +
            N'.' +
            QUOTENAME(ia.schema_name) +
            N'.' +
            QUOTENAME(ia.table_name) +
            N' DISABLE;',
            CASE
                WHEN ia.consolidation_rule = N'Key Subset'
                THEN N'This index is superseded by a wider index: ' +
                     ISNULL(ia.target_index_name, N'(unknown)')
                WHEN ia.consolidation_rule = N'Exact Duplicate'
                THEN N'This index is an exact duplicate of: ' +
                     ISNULL(ia.target_index_name, N'(unknown)')
                WHEN ia.consolidation_rule = N'Key Duplicate'
                THEN N'This index has the same keys as: ' +
                     ISNULL(ia.target_index_name, N'(unknown)')
                WHEN ia.consolidation_rule LIKE 'Unused Index%'
                THEN ia.consolidation_rule
                WHEN ia.action = N'DISABLE'
                THEN N'This index is redundant and will be disabled'
                ELSE N'This index is redundant'
            END,
        ia.target_index_name,  /* Include the target index name */
        superseded_info = NULL,  /* Don't need superseded_by info for disabled indexes */
        /* Original index definition for validation */
        ia.original_index_definition,
        ps.total_space_gb,
        ps.total_rows,
        index_reads =
            (id.user_seeks + id.user_scans + id.user_lookups),
        id.user_updates
    FROM #index_analysis AS ia
    LEFT JOIN #partition_rollup AS ps
      ON ps.index_hash = ia.index_hash
    LEFT JOIN #index_details AS id
      ON  id.index_hash = ia.index_hash
      AND id.is_included_column = 0 /* Get only one row per index */
      AND id.key_ordinal > 0
    WHERE ia.action = N'DISABLE'
    /*
    Exclude unique constraints - they are handled by DISABLE CONSTRAINT scripts.

    Primary keys are excluded here too, but they are NOT rerouted to that
    path: a unique constraint can legitimately be replaced by a promoted
    nonclustered index and dropped, a primary key never can. Excluding one
    here means it gets no script at all, which is the only safe answer.
    ALTER INDEX ... DISABLE against a primary key does not error - it
    succeeds, and silently disables every foreign key referencing it, after
    which orphan rows insert cleanly. A script that succeeds while being
    wrong is the worst thing this procedure can emit.
    */
    AND NOT EXISTS
    (
        SELECT
            1/0
        FROM #index_details AS id_uc
        WHERE id_uc.index_hash = ia.index_hash
        AND
        (
             id_uc.is_unique_constraint = 1
          OR id_uc.is_primary_key = 1
        )
    )
    /* Also exclude any index that is also going to be made unique in rule 7.5 */
    AND NOT EXISTS
    (
        SELECT
            1/0
        FROM #index_analysis AS ia_unique
        WHERE ia_unique.scope_hash = ia.scope_hash
        AND   ia_unique.index_name = ia.index_name
        AND   ia_unique.action = N'MAKE UNIQUE'
    )
    AND   ia.database_id = @current_database_id
    OPTION(RECOMPILE);

    /* Add clustered indexes to #index_analysis specifically for compression purposes */
    IF @debug = 1
    BEGIN
        RAISERROR('Adding clustered indexes to #index_analysis for compression', 0, 0) WITH NOWAIT;
    END;

    INSERT INTO
        #index_analysis
    WITH
        (TABLOCK)
    (
        database_id,
        database_name,
        schema_id,
        schema_name,
        table_name,
        object_id,
        index_id,
        index_name,
        is_unique,
        key_columns,
        included_columns,
        filter_definition,
        original_index_definition
    )
    SELECT
        fo.database_id,
        fo.database_name,
        fo.schema_id,
        fo.schema_name,
        fo.table_name,
        fo.object_id,
        fo.index_id,
        fo.index_name,
        is_unique =
            CASE
                WHEN ce.can_compress = 1
                THEN id.is_unique
                ELSE NULL
            END,
        key_columns =
            STUFF
            (
              (
                SELECT
                    N', ' +
                    QUOTENAME(id2.column_name) +
                    CASE
                        WHEN id2.is_descending_key = 1
                        THEN N' DESC'
                        ELSE N''
                    END
                FROM #index_details id2
                WHERE id2.object_id = fo.object_id
                AND   id2.index_id = fo.index_id
                AND   id2.is_included_column = 0
                /*
                   A partitioned index's partitioning column rides along at
                   key_ordinal = 0 when it is not a real key. Without this it was
                   emitted as a phantom LEADING key, corrupting rebuilt indexes
                   and poisoning duplicate/subset hashing.
                */
                AND   id2.key_ordinal > 0
                GROUP BY
                    id2.column_name,
                    id2.is_descending_key,
                    id2.key_ordinal
                ORDER BY
                    id2.key_ordinal
                FOR
                    XML
                    PATH(''),
                    TYPE
              ).value('text()[1]','nvarchar(max)'),
              1,
              2,
              ''
            ),
        included_columns = NULL, /* Clustered indexes cannot have included columns */
        filter_definition = NULL, /* Clustered indexes cannot have filters */
        original_index_definition =
            CASE
                WHEN id.is_primary_key = 1
                OR   id.is_unique_constraint = 1
                THEN
                    N'ALTER TABLE ' +
                    QUOTENAME(fo.database_name) +
                    N'.' +
                    QUOTENAME(fo.schema_name) +
                    N'.' +
                    QUOTENAME(fo.table_name) +
                    N' ADD CONSTRAINT ' +
                    QUOTENAME(fo.index_name) +
                    CASE
                        WHEN id.is_primary_key = 1
                        THEN N' PRIMARY KEY '
                        ELSE N' UNIQUE '
                    END +
                    CASE
                        WHEN ce.index_id = 1
                        THEN N'CLUSTERED'
                        ELSE N'NONCLUSTERED'
                    END
                    +
                    N' (' +
                    STUFF
                    (
                      (
                        SELECT
                            N', ' +
                            QUOTENAME(id2.column_name) +
                            CASE
                                WHEN id2.is_descending_key = 1
                                THEN N' DESC'
                                ELSE N''
                            END
                        FROM #index_details id2
                        WHERE id2.object_id = fo.object_id
                        AND   id2.index_id = fo.index_id
                        AND   id2.is_included_column = 0
                        /*
                           A partitioned index's partitioning column rides along at
                           key_ordinal = 0 when it is not a real key. Without this it was
                           emitted as a phantom LEADING key, corrupting rebuilt indexes
                           and poisoning duplicate/subset hashing.
                        */
                        AND   id2.key_ordinal > 0
                        GROUP BY
                            id2.column_name,
                            id2.is_descending_key,
                            id2.key_ordinal
                        ORDER BY
                            id2.key_ordinal
                        FOR
                            XML
                            PATH(''),
                            TYPE
                      ).value('text()[1]','nvarchar(max)'),
                      1,
                      2,
                      ''
                    ) +
                    N')' +
                    CASE
                        WHEN psfg.index_options > N''
                        THEN N' WITH (' +
                             psfg.index_options +
                             N')'
                        ELSE N''
                    END +
                    CASE
                        WHEN psfg.partition_function_name IS NOT NULL
                        THEN N' ON ' +
                             QUOTENAME(psfg.built_on) +
                             N'(' +
                             ISNULL(psfg.partition_columns, N'') +
                             N')'
                        WHEN psfg.built_on IS NOT NULL
                        THEN N' ON ' +
                             QUOTENAME(psfg.built_on)
                        ELSE N''
                    END +
                    N';'
                WHEN id.is_primary_key = 0
                THEN N'CREATE ' +
                    CASE
                        WHEN id.is_unique = 1
                        THEN N'UNIQUE '
                        ELSE N''
                    END +
                N'CLUSTERED INDEX ' +
                QUOTENAME(fo.index_name) +
                N' ON ' +
                QUOTENAME(fo.database_name) +
                N'.' +
                QUOTENAME(fo.schema_name) +
                N'.' +
                QUOTENAME(fo.table_name) +
                N' (' +
                STUFF
                (
                  (
                    SELECT
                        N', ' +
                        QUOTENAME(id2.column_name) +
                        CASE
                            WHEN id2.is_descending_key = 1
                            THEN N' DESC'
                            ELSE N''
                        END
                    FROM #index_details id2
                    WHERE id2.object_id = fo.object_id
                    AND   id2.index_id = fo.index_id
                    AND   id2.is_included_column = 0
                    /*
                       A partitioned index's partitioning column rides along at
                       key_ordinal = 0 when it is not a real key. Without this it was
                       emitted as a phantom LEADING key, corrupting rebuilt indexes
                       and poisoning duplicate/subset hashing.
                    */
                    AND   id2.key_ordinal > 0
                    GROUP BY
                        id2.column_name,
                        id2.is_descending_key,
                        id2.key_ordinal
                    ORDER BY
                        id2.key_ordinal
                    FOR
                        XML
                        PATH(''),
                        TYPE
                  ).value('text()[1]','nvarchar(max)'),
                  1,
                  2,
                  ''
                ) +
                N')' +
                CASE
                    WHEN psfg.index_options > N''
                    THEN N' WITH (' +
                         psfg.index_options +
                         N')'
                    ELSE N''
                END +
                CASE
                    WHEN psfg.partition_function_name IS NOT NULL
                    THEN N' ON ' +
                         QUOTENAME(psfg.built_on) +
                         N'(' +
                         ISNULL(psfg.partition_columns, N'') +
                         N')'
                    WHEN psfg.built_on IS NOT NULL
                    THEN N' ON ' +
                         QUOTENAME(psfg.built_on)
                    ELSE N''
                END +
                N';'
            ELSE N''
        END
    FROM #filtered_objects AS fo
    JOIN #index_details AS id
      ON  id.database_id = fo.database_id
      AND id.object_id = fo.object_id
      AND id.index_id = fo.index_id
      AND id.key_ordinal = 1 /* Only need one row per index */
    JOIN #compression_eligibility AS ce
      ON  ce.database_id = fo.database_id
      AND ce.object_id = fo.object_id
      AND ce.index_id = fo.index_id
    LEFT JOIN
    (
        /* One row per index carrying its storage/partition layout */
        SELECT
            ps.database_id,
            ps.object_id,
            ps.index_id,
            ps.built_on,
            ps.partition_function_name,
            ps.partition_columns,
            ps.index_options
        FROM #partition_stats AS ps
        GROUP BY
            ps.database_id,
            ps.object_id,
            ps.index_id,
            ps.built_on,
            ps.partition_function_name,
            ps.partition_columns,
            ps.index_options
    ) AS psfg
      ON  psfg.database_id = fo.database_id
      AND psfg.object_id = fo.object_id
      AND psfg.index_id = fo.index_id
    WHERE
    (
         fo.index_id = 1 /* Clustered indexes only */
      OR id.is_primary_key = 1
    )
    AND   (ce.can_compress = 1 OR ce.read_only_filegroup = 1) /* Only those eligible for compression */
    AND   fo.can_compress = 1 /* One #filtered_objects row per index, not one per partition compression mix */
    AND   fo.database_id = @current_database_id
    /* Only add if not already in #index_analysis */
    AND   NOT EXISTS
    (
        SELECT
            1/0
        FROM #index_analysis AS ia
        WHERE ia.database_id = fo.database_id
        AND   ia.object_id = fo.object_id
        AND   ia.index_id = fo.index_id
    )
    OPTION(RECOMPILE);

    /* If any clustered indexes were added, mark them as KEEP */
    UPDATE
        #index_analysis
    SET
        #index_analysis.action = N'KEEP'
    WHERE #index_analysis.index_id = 1 /* Clustered indexes */
    AND   #index_analysis.action IS NULL
    AND   #index_analysis.database_id = @current_database_id;

    /* Update index priority for clustered indexes to ensure they're not chosen for deduplication */
    UPDATE
        #index_analysis
    SET
        #index_analysis.index_priority = 1000 /* Maximum priority */
    WHERE #index_analysis.index_id = 1 /* Clustered indexes */
    AND   #index_analysis.index_priority IS NULL
    AND   #index_analysis.database_id = @current_database_id;

    IF @debug = 1
    BEGIN
        SELECT
            table_name = '#index_analysis after adding clustered indexes',
            *
        FROM #index_analysis AS ia
        WHERE ia.index_id = 1
        OPTION(RECOMPILE);
    END;

    /* Insert compression scripts for remaining indexes */
    IF @debug = 1
    BEGIN
        RAISERROR('Generating #index_cleanup_results insert, COMPRESS', 0, 0) WITH NOWAIT;
    END;

    INSERT INTO
        #index_cleanup_results
    WITH
        (TABLOCK)
    (
        result_type,
        sort_order,
        database_name,
        schema_name,
        table_name,
        index_name,
        script_type,
        script,
        additional_info,
        target_index_name,
        superseded_info,
        original_index_definition,
        index_size_gb,
        index_rows,
        index_reads,
        index_writes
    )
    SELECT DISTINCT
        result_type = 'COMPRESS',
        sort_order = 40,
        ia.database_name,
        ia.schema_name,
        ia.table_name,
        ia.index_name,
        script_type = 'COMPRESSION SCRIPT',
        script =
            N'SET QUOTED_IDENTIFIER ON; ALTER INDEX ' +
            QUOTENAME(ia.index_name) +
            N' ON ' +
            QUOTENAME(ia.database_name) +
            N'.' +
            QUOTENAME(ia.schema_name) +
            N'.' +
            QUOTENAME(ia.table_name) +
            CASE
                WHEN ps.partition_function_name IS NOT NULL
                THEN N' REBUILD PARTITION = ALL'
                ELSE N' REBUILD'
            END +
            N' WITH (FILLFACTOR = 100, SORT_IN_TEMPDB = ON, ONLINE = ' +
            CASE
                WHEN @online = 1
                /* SQL Server 2016 and 2017 refuse this on a clustered columnstore table (Msg 35352) */
                AND  NOT EXISTS
                (
                    SELECT
                        1/0
                    FROM #filtered_objects AS fo_cci
                    WHERE @cci_blocks_online_rebuild = 1
                    AND   fo_cci.database_id = ia.database_id
                    AND   fo_cci.object_id = ia.object_id
                    AND   fo_cci.index_type = 5
                )
                THEN N'ON'
                ELSE N'OFF'
            END +
            CASE
                WHEN ce.can_compress = 1
                THEN N', DATA_COMPRESSION = PAGE'
                ELSE N''
            END +
            CASE
                WHEN @supports_optimize_for_sequential_key = 1
                AND EXISTS
                (
                    SELECT
                        1/0
                    FROM #index_details AS id_ofsk
                    WHERE id_ofsk.index_hash = ia.index_hash
                    AND   id_ofsk.optimize_for_sequential_key = 1
                )
                THEN N', OPTIMIZE_FOR_SEQUENTIAL_KEY = ON'
                ELSE N''
            END +
            N');',
        additional_info = N'Compression type: All Partitions',
        superseded_info = NULL, /* No target index for compression scripts */
        ia.superseded_by, /* Include superseded_by info for compression scripts */
        /* Original index definition for validation */
        ia.original_index_definition,
        ps_full.total_space_gb,
        ps_full.total_rows,
        index_reads =
            (id.user_seeks + id.user_scans + id.user_lookups),
        id.user_updates
    FROM #index_analysis AS ia
    LEFT JOIN
    (
        /* Get the partition info for each index */
        SELECT
            ps.database_id,
            ps.object_id,
            ps.index_id,
            ps.index_hash,
            ps.built_on,
            ps.partition_function_name,
            ps.partition_columns
        FROM #partition_stats AS ps
        GROUP BY
            ps.database_id,
            ps.object_id,
            ps.index_id,
            ps.index_hash,
            ps.built_on,
            ps.partition_function_name,
            ps.partition_columns
    ) AS ps
      ON ia.index_hash = ps.index_hash
    LEFT JOIN #partition_rollup AS ps_full
      ON ps_full.index_hash = ia.index_hash
    LEFT JOIN #index_details AS id
      ON  id.index_hash = ia.index_hash
      AND id.is_included_column = 0 /* Get only one row per index */
      AND id.key_ordinal > 0
    JOIN #compression_eligibility AS ce
      ON ia.index_hash = ce.index_hash
    WHERE
        /* Indexes that are not being disabled or merged */
        (ia.action IS NULL OR ia.action IN (N'KEEP', N'REVIEW'))
        /* Only indexes eligible for compression */
    AND  ce.can_compress = 1
    AND  ia.database_id = @current_database_id
        /* A whole-index rebuild only when no partition is compressed yet; mixed ones get per-partition scripts */
    AND  NOT EXISTS
         (
             SELECT
                 1/0
             FROM #partition_stats AS ps_done
             WHERE ps_done.index_hash = ia.index_hash
             AND   ps_done.data_compression_desc <> N'NONE'
         )
    OPTION(RECOMPILE);

    /* Insert disable scripts for unique constraints */
    IF @debug = 1
    BEGIN
        RAISERROR('Generating #index_cleanup_results insert, CONSTRAINT', 0, 0) WITH NOWAIT;
    END;

    INSERT INTO
        #index_cleanup_results
    WITH
        (TABLOCK)
    (
        result_type,
        sort_order,
        database_name,
        schema_name,
        table_name,
        index_name,
        script_type,
        consolidation_rule,
        target_index_name,
        additional_info,
        script,
        original_index_definition,
        index_size_gb,
        index_rows,
        index_reads,
        index_writes
    )
    SELECT DISTINCT
        result_type = 'CONSTRAINT',
        sort_order = 30,
        ia_uc.database_name,
        ia_uc.schema_name,
        ia_uc.table_name,
        ia_uc.index_name,
        script_type = 'DISABLE CONSTRAINT SCRIPT',
        ia_uc.consolidation_rule,
        ia_uc.target_index_name,
        additional_info =
            N'This constraint is being replaced by: ' +
            ISNULL(ia_uc.target_index_name, N'(unknown)'),
        script =
            N'ALTER TABLE ' +
            QUOTENAME(ia_uc.database_name) +
            N'.' +
            QUOTENAME(ia_uc.schema_name) +
            N'.' +
            QUOTENAME(ia_uc.table_name) +
            N' DROP CONSTRAINT ' +
            QUOTENAME(ia_uc.index_name) +
            N';',
        /* Original index definition for validation */
        original_index_definition = ia_uc.original_index_definition,
        ps.total_space_gb,
        ps.total_rows,
        index_reads =
            (id2.user_seeks + id2.user_scans + id2.user_lookups),
        id2.user_updates
    FROM #index_analysis AS ia_uc
    JOIN #index_details AS id
      ON  id.index_hash = ia_uc.index_hash
      AND id.is_unique_constraint = 1
    LEFT JOIN #index_details AS id2
      ON  id2.index_hash = ia_uc.index_hash
      AND id2.is_included_column = 0 /* Get only one row per index */
      AND id2.key_ordinal > 0
    LEFT JOIN #partition_rollup AS ps
      ON ps.index_hash = ia_uc.index_hash
    WHERE
        /* Only constraints that are marked for disabling */
        ia_uc.action = N'DISABLE'
        /* That have consolidation_rule of 'Unique Constraint Replacement' */
        AND ia_uc.consolidation_rule = N'Unique Constraint Replacement'
        AND ia_uc.database_id = @current_database_id
    OPTION(RECOMPILE);

    /* Insert per-partition compression scripts */
    IF @debug = 1
    BEGIN
        RAISERROR('Generating #index_cleanup_results insert, COMPRESS_PARTITION', 0, 0) WITH NOWAIT;
    END;

    INSERT INTO
        #index_cleanup_results
    WITH
        (TABLOCK)
    (
        result_type,
        sort_order,
        database_name,
        schema_name,
        table_name,
        index_name,
        script_type,
        script,
        additional_info,
        target_index_name,
        superseded_info,
        original_index_definition,
        index_size_gb,
        index_rows,
        index_reads,
        index_writes,
        partition_number
    )
    SELECT DISTINCT
        result_type = 'COMPRESS_PARTITION',
        sort_order = 50,
        ia.database_name,
        ia.schema_name,
        ia.table_name,
        ia.index_name,
        script_type = 'COMPRESSION SCRIPT - PARTITION',
        script =
            N'SET QUOTED_IDENTIFIER ON; ALTER INDEX ' +
            QUOTENAME(ia.index_name) +
            N' ON ' +
            QUOTENAME(ia.database_name) +
            N'.' +
            QUOTENAME(ia.schema_name) +
            N'.' +
            QUOTENAME(ia.table_name) +
            N' REBUILD PARTITION = ' +
            CONVERT
            (
                nvarchar(20),
                ps.partition_number
            ) +
            /*
            A single-partition rebuild accepts only SORT_IN_TEMPDB, MAXDOP, ONLINE,
            the compression options, RESUMABLE and WAIT_AT_LOW_PRIORITY. FILLFACTOR
            and OPTIMIZE_FOR_SEQUENTIAL_KEY are refused with Msg 155 (measured on
            2022 CU27), and the rebuild keeps the index's own values for both.
            */
            N' WITH (SORT_IN_TEMPDB = ON, ONLINE = ' +
            CASE
                WHEN @online = 1
                /* SQL Server 2016 and 2017 refuse this on a clustered columnstore table (Msg 35352) */
                AND  NOT EXISTS
                (
                    SELECT
                        1/0
                    FROM #filtered_objects AS fo_cci
                    WHERE @cci_blocks_online_rebuild = 1
                    AND   fo_cci.database_id = ia.database_id
                    AND   fo_cci.object_id = ia.object_id
                    AND   fo_cci.index_type = 5
                )
                THEN N'ON'
                ELSE N'OFF'
            END +
            N', DATA_COMPRESSION = PAGE);',
            N'Compression type: Per Partition | Partition: ' +
            CONVERT
            (
                nvarchar(20),
                ps.partition_number
            ) +
            N' | Rows: ' +
            CONVERT
            (
                nvarchar(20),
                ps.total_rows
            ) +
            N' | Size: ' +
            CONVERT
            (
                nvarchar(20),
                CONVERT
                (
                    decimal(10,4),
                    ps.total_space_gb
                )
            ) +
            N' GB',
        target_index_name = NULL,
        superseded_info = NULL,
        ia.original_index_definition,
        ps.total_space_gb,
        ps.total_rows,
        index_reads =
            (id.user_seeks + id.user_scans + id.user_lookups),
        id.user_updates,
        ps.partition_number
    FROM #index_analysis AS ia
    JOIN #partition_stats AS ps
      ON ia.index_hash = ps.index_hash
    LEFT JOIN #index_details AS id
      ON  id.index_hash = ia.index_hash
      AND id.is_included_column = 0 /* Get only one row per index */
      AND id.key_ordinal > 0
    JOIN #compression_eligibility AS ce
      ON ia.index_hash = ce.index_hash
    WHERE
        /* Only partitioned indexes */
        ps.partition_function_name IS NOT NULL
        /* Only partitions still uncompressed, the same test #filtered_objects makes for a whole index */
    AND  ps.data_compression_desc = N'NONE'
        /* Indexes that are not being disabled or merged */
    AND  (ia.action IS NULL OR ia.action IN (N'KEEP', N'REVIEW'))
        /* Only indexes eligible for compression, and only writable partitions */
    AND   (ce.can_compress = 1 OR ce.read_only_filegroup = 1)
    AND   ps.on_read_only_filegroup = 0
    AND   ia.database_id = @current_database_id
    OPTION(RECOMPILE);

    /* Insert compression ineligible info */
    IF @debug = 1
    BEGIN
        RAISERROR('Generating #index_cleanup_results insert, INELIGIBLE', 0, 0) WITH NOWAIT;
    END;

    INSERT INTO
        #index_cleanup_results
    WITH
        (TABLOCK)
    (
        result_type,
        sort_order,
        database_name,
        schema_name,
        table_name,
        index_name,
        script_type,
        additional_info,
        original_index_definition,
        index_size_gb,
        index_rows,
        index_reads,
        index_writes
    )
    SELECT DISTINCT
        result_type = 'INELIGIBLE',
        sort_order = 90,
        ce.database_name,
        ce.schema_name,
        ce.table_name,
        ce.index_name,
        script_type = 'COMPRESSION INELIGIBLE',
        ce.reason,
        /* Original index definition for validation */
        original_index_definition =
            (
                SELECT TOP (1)
                    ia.original_index_definition
                FROM #index_analysis AS ia
                WHERE ia.database_id = ce.database_id
                AND   ia.object_id = ce.object_id
                AND   ia.index_id = ce.index_id
            ),
        ps.total_space_gb,
        ps.total_rows,
        index_reads =
            (id.user_seeks + id.user_scans + id.user_lookups),
        id.user_updates
    FROM #compression_eligibility AS ce
    LEFT JOIN #partition_rollup AS ps
      ON  ps.database_id = ce.database_id
      AND ps.object_id = ce.object_id
      AND ps.index_id = ce.index_id
    LEFT JOIN #index_details AS id
      ON  id.database_id = ce.database_id
      AND id.object_id = ce.object_id
      AND id.index_id = ce.index_id
      AND id.is_included_column = 0 /* Get only one row per index */
      AND id.key_ordinal > 0
    WHERE ce.can_compress = 0
    AND   ce.database_id = @current_database_id
    OPTION(RECOMPILE);


    /* Insert indexes identified for manual review */
    IF @debug = 1
    BEGIN
        RAISERROR('Generating #index_cleanup_results insert, REVIEW', 0, 0) WITH NOWAIT;
    END;

    INSERT INTO
        #index_cleanup_results
    WITH
        (TABLOCK)
    (
        result_type,
        sort_order,
        database_name,
        schema_name,
        table_name,
        index_name,
        script_type,
        consolidation_rule,
        target_index_name,
        additional_info,
        original_index_definition,
        index_size_gb,
        index_rows,
        index_reads,
        index_writes
    )
    SELECT DISTINCT
        result_type = 'REVIEW',
        sort_order = 93, /* Just before KEPT indexes */
        ia.database_name,
        ia.schema_name,
        ia.table_name,
        ia.index_name,
        script_type = 'NEEDS REVIEW',
        ia.consolidation_rule,
        ia.target_index_name,
        additional_info =
            CASE
                WHEN ia.consolidation_rule = N'Same Keys Different Order'
                THEN N'This index has the same key columns as ' +
                     ISNULL(ia.target_index_name, N'(unknown)') +
                     N' but in a different order. May be redundant depending on query patterns.'
                ELSE N'This index needs manual review'
            END,
        /* Original index definition for validation */
        ia.original_index_definition,
        ps.total_space_gb,
        ps.total_rows,
        index_reads =
            (id.user_seeks + id.user_scans + id.user_lookups),
        id.user_updates
    FROM #index_analysis AS ia
    LEFT JOIN #partition_rollup AS ps
      ON ps.index_hash = ia.index_hash
    LEFT JOIN #index_details AS id
      ON  id.index_hash = ia.index_hash
      AND id.is_included_column = 0 /* Get only one row per index */
      AND id.key_ordinal > 0
    WHERE ia.action = N'REVIEW'
    AND   ia.database_id = @current_database_id
    OPTION(RECOMPILE);

    /*
    Indexes a foreign key is backed by, which a dedupe rule had picked as the
    loser before the guard above kept them.

    Reported rather than passed over in silence: without this the index reaches
    the results only through its compression row, where consolidation_rule is
    N/A, so a reader is never told that a duplicate pair exists on the table or
    that something stopped it from being cleaned up. Both of those are decisions
    only the reader can make, and they need the pair named to make them.

    A row of its own, after the compression insert and before the KEPT one, so
    neither is changed: the compression recommendation still reaches the results
    exactly as it did, and the generic "This index is being kept" row the KEPT
    insert would otherwise emit is replaced by this one, which says why.

    Driven by #foreign_key_kept, the rows the guard actually changed, and not by
    is_foreign_key_backing. An index a foreign key is backed by can also win its
    pair on merit, with the duplicate disabled as normal, and this row would then
    credit the guard with a decision the rules had already made correctly.

    The foreign key is not named here. Its name lives in the target database's
    sys.foreign_keys, which only the collection's dynamic SQL can read, and
    #index_details carries the fact and not the name.
    */
    IF @debug = 1
    BEGIN
        RAISERROR('Generating #index_cleanup_results insert, FOREIGN KEY BACKED', 0, 0) WITH NOWAIT;
    END;

    INSERT INTO
        #index_cleanup_results
    WITH
        (TABLOCK)
    (
        result_type,
        sort_order,
        database_name,
        schema_name,
        table_name,
        index_name,
        script_type,
        consolidation_rule,
        target_index_name,
        additional_info,
        original_index_definition,
        index_size_gb,
        index_rows,
        index_reads,
        index_writes
    )
    SELECT DISTINCT
        result_type = 'KEPT',
        sort_order = 94, /* Between NEEDS REVIEW and the other kept indexes */
        ia.database_name,
        ia.schema_name,
        ia.table_name,
        ia.index_name,
        script_type = 'KEPT - FOREIGN KEY',
        ia.consolidation_rule,
        ia.target_index_name,
        additional_info =
            N'A foreign key is backed by this index, so disabling it would disable the key too. Kept for that reason, although it matched ' +
            ISNULL(ia.consolidation_rule, N'(unknown)') +
            N' with ' +
            ISNULL(ia.target_index_name, N'(unknown)') +
            N'. Review the pair by hand if you want the duplicate gone.',
        /* Original index definition for validation */
        ia.original_index_definition,
        ps.total_space_gb,
        ps.total_rows,
        index_reads =
            (id.user_seeks + id.user_scans + id.user_lookups),
        id.user_updates
    FROM #index_analysis AS ia
    LEFT JOIN #partition_rollup AS ps
      ON ps.index_hash = ia.index_hash
    LEFT JOIN #index_details AS id
      ON  id.index_hash = ia.index_hash
      AND id.is_included_column = 0 /* Get only one row per index */
      AND id.key_ordinal > 0
    WHERE ia.database_id = @current_database_id
    AND EXISTS
    (
        SELECT
            1/0
        FROM #foreign_key_kept AS fkk
        WHERE fkk.index_hash = ia.index_hash
    )
    OPTION(RECOMPILE);

    /* Insert kept indexes into results - Consolidated all kept indexes logic in one place */
    IF @debug = 1
    BEGIN
        RAISERROR('Generating #index_cleanup_results insert, KEPT INDEXES', 0, 0) WITH NOWAIT;
    END;

    INSERT INTO
        #index_cleanup_results
    WITH
        (TABLOCK)
    (
        result_type,
        sort_order,
        database_name,
        schema_name,
        table_name,
        index_name,
        script_type,
        consolidation_rule,
        superseded_info,
        additional_info,
        original_index_definition,
        index_size_gb,
        index_rows,
        index_reads,
        index_writes,
        script
    )
    SELECT DISTINCT
        result_type = 'KEPT',
        sort_order = 95, /* Put kept indexes at the end */
        ia.database_name,
        ia.schema_name,
        ia.table_name,
        ia.index_name,
        script_type =
            CASE
                /* Add compression status to script_type */
                WHEN ce.can_compress = 1
                THEN 'KEPT - NEEDS COMPRESSION'
                ELSE 'KEPT'
            END,
        ia.consolidation_rule,
        ia.superseded_by,
        additional_info =
            CASE
                WHEN ia.superseded_by IS NOT NULL
                THEN N'This index supersedes other indexes and already has all needed columns'
                WHEN ia.action = N'KEEP'
                THEN N'This index is being kept'
                WHEN ia.action IS NULL
                THEN N'No consolidation or optimization opportunities found'
                ELSE NULL
            END,
        /* Original index definition for validation */
        ia.original_index_definition,
        ps.total_space_gb,
        ps.total_rows,
        index_reads =
            (id.user_seeks + id.user_scans + id.user_lookups),
        id.user_updates,
        /* Include compression script directly on KEPT records when needed */
        script =
            CASE
                WHEN ce.can_compress = 1
                THEN N'SET QUOTED_IDENTIFIER ON; ALTER INDEX ' +
                    QUOTENAME(ia.index_name) +
                    N' ON ' +
                    QUOTENAME(ia.database_name) +
                    N'.' +
                    QUOTENAME(ia.schema_name) +
                    N'.' +
                    QUOTENAME(ia.table_name) +
                    CASE
                        WHEN ps_part.partition_function_name IS NOT NULL
                        THEN N' REBUILD PARTITION = ALL'
                        ELSE N' REBUILD'
                    END +
                    N' WITH (FILLFACTOR = 100, SORT_IN_TEMPDB = ON, ONLINE = ' +
                    CASE
                        WHEN @online = 1
                        /* SQL Server 2016 and 2017 refuse this on a clustered columnstore table (Msg 35352) */
                        AND  NOT EXISTS
                        (
                            SELECT
                                1/0
                            FROM #filtered_objects AS fo_cci
                            WHERE @cci_blocks_online_rebuild = 1
                            AND   fo_cci.database_id = ia.database_id
                            AND   fo_cci.object_id = ia.object_id
                            AND   fo_cci.index_type = 5
                        )
                        THEN N'ON'
                        ELSE N'OFF'
                    END +
                    N', DATA_COMPRESSION = PAGE' +
                    CASE
                        WHEN @supports_optimize_for_sequential_key = 1
                        AND EXISTS
                        (
                            SELECT
                                1/0
                            FROM #index_details AS id_ofsk
                            WHERE id_ofsk.index_hash = ia.index_hash
                            AND   id_ofsk.optimize_for_sequential_key = 1
                        )
                        THEN N', OPTIMIZE_FOR_SEQUENTIAL_KEY = ON'
                        ELSE N''
                    END +
                    N');'
                ELSE NULL
            END
    FROM #index_analysis AS ia
    LEFT JOIN #partition_rollup AS ps
      ON ps.index_hash = ia.index_hash
    LEFT JOIN
    (
        /* Get the partition info for each index */
        SELECT
            ps.database_id,
            ps.object_id,
            ps.index_id,
            ps.partition_function_name
        FROM #partition_stats AS ps
        GROUP BY
            ps.database_id,
            ps.object_id,
            ps.index_id,
            ps.partition_function_name
    ) AS ps_part
      ON  ia.database_id = ps_part.database_id
      AND ia.object_id = ps_part.object_id
      AND ia.index_id = ps_part.index_id
    LEFT JOIN #index_details AS id
      ON  id.index_hash = ia.index_hash
      AND id.is_included_column = 0 /* Get only one row per index */
      AND id.key_ordinal > 0
    LEFT JOIN #compression_eligibility AS ce
      ON  ia.database_id = ce.database_id
      AND ia.object_id = ce.object_id
      AND ia.index_id = ce.index_id
    /* Check that this index is not already in the results */
    WHERE NOT EXISTS
    (
        SELECT
            1/0
        FROM #index_cleanup_results AS ir
        WHERE ir.database_name = ia.database_name
        AND   ir.schema_name = ia.schema_name
        AND   ir.table_name = ia.table_name
        AND   ir.index_name = ia.index_name
        /* Exclude if already has a non-compression entry OR already has a compression script */
        AND   (ir.script_type NOT LIKE N'COMPRESSION%' OR ir.result_type IN (N'COMPRESS', N'COMPRESS_PARTITION'))
    )
    /* Include only indexes that should be kept */
    AND
    (
        ia.action = N'KEEP'
        OR
        (
          ia.action IS NULL
          AND ia.index_id > 0
        )
    )
    AND   ia.database_id = @current_database_id
    OPTION(RECOMPILE);

    IF @debug = 1
    BEGIN
        RAISERROR('Analyzing filtered indexes for columns to include', 0, 0) WITH NOWAIT;
    END;

    /* Take the string literals out, so 'x [Status]' is not read as a column name */
    UPDATE
        ia
    SET
        ia.filter_search_text = ia.filter_definition
    FROM #index_analysis AS ia
    WHERE ia.filter_definition IS NOT NULL
    AND   ia.database_id = @current_database_id
    OPTION(RECOMPILE);

    WHILE ROWCOUNT_BIG() > 0
    BEGIN
        UPDATE
            ia
        SET
            ia.filter_search_text =
                STUFF(ia.filter_search_text, q.open_quote, q.close_quote - q.open_quote + 1, N'')
        FROM #index_analysis AS ia
        CROSS APPLY
        (
            SELECT
                open_quote = CHARINDEX(N'''', ia.filter_search_text),
                close_quote = CHARINDEX(N'''', ia.filter_search_text, CHARINDEX(N'''', ia.filter_search_text) + 1)
        ) AS q
        WHERE q.open_quote > 0
        AND   q.close_quote > q.open_quote
        AND   ia.database_id = @current_database_id
        OPTION(RECOMPILE);
    END;

    /*
    Analyze filtered indexes to identify columns used in filters that should be included.

    A column is referenced by the filter when its bracketed name is in the
    filter text, because filter_definition always stores column names in
    brackets: ([SiteID]=(1)). Matching the bare name as a substring found [ID]
    inside [SiteID] and recommended a column the filter never mentions. CHARINDEX
    and not LIKE, since in a LIKE pattern the brackets are a character class.

    This runs after every rule and every script, because the finding has to
    describe the index the scripts leave behind. Run ahead of the rules, it
    named a filter column that a merge was about to add, so its script listed
    the column twice (Msg 1909), and it scripted indexes the same run disables:
    CREATE INDEX ... WITH (DROP_EXISTING = ON) rebuilds a disabled index, so the
    script undid the DISABLE. Now a column counts as present when the index
    has it or takes it over from a loser it absorbs - the same losers the
    include merges read - and an index the run disables gets no finding.

    CONVERT to nvarchar(max) first, so the concatenation below cannot be cut
    off at 4,000 characters.
    */
    SELECT
        @sql = CONVERT(nvarchar(max), N'') + N'
    SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

    SELECT DISTINCT
        ia.database_id,
        ia.database_name,
        ia.schema_id,
        ia.schema_name,
        ia.object_id,
        ia.table_name,
        ia.index_id,
        ia.index_name,
        ia.filter_definition,
        missing_included_columns =
            (
                SELECT
                    STUFF
                    (
                        (
                            /* Column names in filter_definition that the index will not carry */
                            SELECT
                                N'', '' +
                                QUOTENAME(c.name)
                            FROM ' + QUOTENAME(@current_database_name) + N'.sys.columns AS c
                            WHERE c.object_id = ia.object_id
                            AND   CHARINDEX
                                  (
                                      QUOTENAME(c.name) COLLATE DATABASE_DEFAULT,
                                      /* An apostrophe in the name itself would be taken for a literal */
                                      CASE WHEN c.name LIKE N''%''''%'' THEN ia.filter_definition ELSE ia.filter_search_text END
                                  ) > 0
                            AND   NOT EXISTS
                            (
                                SELECT
                                    1/0
                                FROM #index_details AS id
                                WHERE id.object_id = ia.object_id
                                AND   id.index_id = ia.index_id
                                AND   id.column_id = c.column_id
                            )
                            AND   NOT EXISTS
                            (
                                SELECT
                                    1/0
                                FROM #index_analysis AS ia_loser
                                JOIN #index_details AS id_loser
                                  ON id_loser.index_hash = ia_loser.index_hash
                                WHERE ia_loser.scope_hash = ia.scope_hash
                                AND   ia_loser.target_index_name = ia.index_name
                                AND   ia_loser.action = N''DISABLE''
                                AND   ia_loser.consolidation_rule IN
                                      (
                                          N''Key Subset'',
                                          N''Key Duplicate''
                                      )
                                AND   id_loser.is_included_column = 1
                                AND   id_loser.column_id = c.column_id
                            )
                            GROUP BY
                                c.name
                            FOR
                                XML
                                PATH(''''),
                                TYPE
                        ).value(''text()[1]'',''nvarchar(max)''),
                        1,
                        2,
                        N''''
                    )
            ),
        should_include_filter_columns =
            CASE
                WHEN EXISTS
                (
                    /* The same test: a filter column the index will not carry */
                    SELECT
                        1/0
                    FROM ' + QUOTENAME(@current_database_name) + N'.sys.columns AS c
                    WHERE c.object_id = ia.object_id
                    AND   CHARINDEX
                          (
                              QUOTENAME(c.name) COLLATE DATABASE_DEFAULT,
                              /* An apostrophe in the name itself would be taken for a literal */
                              CASE WHEN c.name LIKE N''%''''%'' THEN ia.filter_definition ELSE ia.filter_search_text END
                          ) > 0
                    AND   NOT EXISTS
                    (
                        SELECT
                            1/0
                        FROM #index_details AS id
                        WHERE id.object_id = ia.object_id
                        AND   id.index_id = ia.index_id
                        AND   id.column_id = c.column_id
                    )
                    AND   NOT EXISTS
                    (
                        SELECT
                            1/0
                        FROM #index_analysis AS ia_loser
                        JOIN #index_details AS id_loser
                          ON id_loser.index_hash = ia_loser.index_hash
                        WHERE ia_loser.scope_hash = ia.scope_hash
                        AND   ia_loser.target_index_name = ia.index_name
                        AND   ia_loser.action = N''DISABLE''
                        AND   ia_loser.consolidation_rule IN
                              (
                                  N''Key Subset'',
                                  N''Key Duplicate''
                              )
                        AND   id_loser.is_included_column = 1
                        AND   id_loser.column_id = c.column_id
                    )
                )
                THEN 1
                ELSE 0
            END
    FROM #index_analysis AS ia
    WHERE ia.filter_definition IS NOT NULL
    AND   ia.database_id = @current_database_id
    /* An index this run disables gets no finding */
    AND   ISNULL(ia.action, N'''') <> N''DISABLE''
    OPTION(RECOMPILE);';

    IF @debug = 1
    BEGIN
        RAISERROR('Filtered index analysis SQL:', 0, 1) WITH NOWAIT;
        PRINT SUBSTRING(@sql,    1, 4000);
        PRINT SUBSTRING(@sql, 4001, 4000);
    END;

    INSERT INTO
        #filtered_index_columns_analysis
    WITH
        (TABLOCK)
    (
        database_id,
        database_name,
        schema_id,
        schema_name,
        object_id,
        table_name,
        index_id,
        index_name,
        filter_definition,
        missing_included_columns,
        should_include_filter_columns
    )
    EXECUTE sys.sp_executesql
        @sql,
      N'@current_database_id integer',
        @current_database_id;

    IF @debug = 1
    BEGIN
        SELECT
            table_name = '#filtered_index_columns_analysis',
            fica.*
        FROM #filtered_index_columns_analysis AS fica
        OPTION(RECOMPILE);
    END;

    /*
    Script the filtered-index findings for this database, now, while its
    #index_details, #partition_stats, #compression_eligibility and #filtered_objects
    are loaded. The findings are returned after the loop, and a script built there
    read those tables when they held only the last database's rows, so with
    @get_all_databases = 1 every other database's script lost its compression, its
    index options and its filegroup or partition scheme.
    */
    UPDATE
        fica
    SET
        /*
        Rebuild the index with the filter columns appended to the INCLUDE
        list, using DROP_EXISTING so the existing index is replaced in a
        single statement. Pieces are reused from #index_analysis, so the
        key columns, existing includes, and filter all match the original.
        The WITH options and partition ON clause mirror the merge/create
        scripts so this advice stays consistent with the rest of the tool.
        */
        fica.create_index_script =
            N'SET QUOTED_IDENTIFIER ON; CREATE ' +
            CASE
                WHEN ia.is_unique = 1
                THEN N'UNIQUE '
                ELSE N''
            END +
            N'NONCLUSTERED INDEX ' +
            QUOTENAME(fica.index_name) +
            N' ON ' +
            QUOTENAME(fica.database_name) +
            N'.' +
            QUOTENAME(fica.schema_name) +
            N'.' +
            QUOTENAME(fica.table_name) +
            N' (' +
            ia.key_columns +
            N') INCLUDE (' +
            CASE
                WHEN ia.included_columns IS NOT NULL
                AND  LEN(ia.included_columns) > 0
                THEN ia.included_columns + N', ' + fica.missing_included_columns
                ELSE fica.missing_included_columns
            END +
            N')' +
            CASE
                WHEN fica.filter_definition IS NOT NULL
                THEN N' WHERE ' + fica.filter_definition
                ELSE N''
            END +
            N' WITH (DROP_EXISTING = ON, FILLFACTOR = 100, SORT_IN_TEMPDB = ON, ONLINE = ' +
            /* Offline on a clustered columnstore table, for the reason given at the MERGE SCRIPT (Msg 35352) */
            CASE
                WHEN @online = 1
                AND  NOT EXISTS
                (
                    SELECT
                        1/0
                    FROM #filtered_objects AS fo_cci
                    WHERE fo_cci.database_id = ia.database_id
                    AND   fo_cci.object_id = ia.object_id
                    AND   fo_cci.index_type = 5
                )
                THEN N'ON'
                ELSE N'OFF'
            END +
            CASE
                WHEN ce.can_compress = 1
                THEN N', DATA_COMPRESSION = PAGE'
                ELSE N''
            END +
            CASE
                WHEN @supports_optimize_for_sequential_key = 1
                AND EXISTS
                (
                    SELECT
                        1/0
                    FROM #index_details AS id_ofsk
                    WHERE id_ofsk.index_hash = ia.index_hash
                    AND   id_ofsk.optimize_for_sequential_key = 1
                )
                THEN N', OPTIMIZE_FOR_SEQUENTIAL_KEY = ON'
                ELSE N''
            END +
            CASE
                WHEN EXISTS
                (
                    SELECT
                        1/0
                    FROM #index_details AS id_idk
                    WHERE id_idk.index_hash = ia.index_hash
                    AND   id_idk.ignore_dup_key = 1
                )
                THEN N', IGNORE_DUP_KEY = ON'
                ELSE N''
            END +
            CASE
                WHEN EXISTS
                (
                    SELECT
                        1/0
                    FROM #index_details AS id_nrc
                    WHERE id_nrc.index_hash = ia.index_hash
                    AND   id_nrc.no_recompute = 1
                )
                THEN N', STATISTICS_NORECOMPUTE = ON'
                ELSE N''
            END +
            /* The other three DROP_EXISTING resets, as in the MERGE SCRIPT */
            CASE
                WHEN EXISTS
                (
                    SELECT
                        1/0
                    FROM #index_details AS id_apl
                    WHERE id_apl.index_hash = ia.index_hash
                    AND   id_apl.allow_page_locks = 0
                )
                THEN N', ALLOW_PAGE_LOCKS = OFF'
                ELSE N''
            END +
            CASE
                WHEN EXISTS
                (
                    SELECT
                        1/0
                    FROM #index_details AS id_arl
                    WHERE id_arl.index_hash = ia.index_hash
                    AND   id_arl.allow_row_locks = 0
                )
                THEN N', ALLOW_ROW_LOCKS = OFF'
                ELSE N''
            END +
            CASE
                WHEN EXISTS
                (
                    SELECT
                        1/0
                    FROM #index_details AS id_inc
                    WHERE id_inc.index_hash = ia.index_hash
                    AND   id_inc.is_incremental = 1
                )
                THEN N', STATISTICS_INCREMENTAL = ON'
                ELSE N''
            END +
            N')' +
            CASE
                WHEN ps.partition_function_name IS NOT NULL
                THEN N' ON ' +
                     QUOTENAME(ps.built_on) +
                     N'(' +
                     ISNULL(ps.partition_columns, N'') +
                     N')'
                WHEN ps.built_on IS NOT NULL
                THEN N' ON ' +
                     QUOTENAME(ps.built_on)
                ELSE N''
            END +
            N';'
    FROM #filtered_index_columns_analysis AS fica
    JOIN #index_analysis AS ia
      ON  ia.database_id = fica.database_id
      AND ia.schema_id = fica.schema_id
      AND ia.object_id = fica.object_id
      AND ia.index_id = fica.index_id
    LEFT JOIN
    (
        /* One row per index carrying its storage/partition layout */
        SELECT
            ps.index_hash,
            ps.built_on,
            ps.partition_function_name,
            ps.partition_columns
        FROM #partition_stats AS ps
        GROUP BY
            ps.index_hash,
            ps.built_on,
            ps.partition_function_name,
            ps.partition_columns
    ) AS ps
      ON ps.index_hash = ia.index_hash
    LEFT JOIN #compression_eligibility AS ce
      ON ce.index_hash = ia.index_hash
    WHERE fica.should_include_filter_columns = 1
    AND   fica.database_id = @current_database_id
    OPTION(RECOMPILE);

    /*
    Table-level reporting statistics.

    All three reporting levels (TABLE, DATABASE, SUMMARY) are built bottom-up
    from #index_analysis restricted to index_id > 0 (the nonclustered indexes,
    plus the clustered indexes added as compression candidates, never heaps) so
    the numbers reconcile exactly: SUM(TABLE) = DATABASE = SUMMARY. The
    analyzed_indexes spine produces one row per analyzed index with its
    metrics pre-aggregated, which avoids the partition and key-column fan-out
    that previously inflated the rolled-up index counts and write totals.
    */
    IF @debug = 1
    BEGIN
        RAISERROR('Generating #index_reporting_stats insert, TABLE', 0, 0) WITH NOWAIT;
    END;

    WITH
        analyzed_indexes AS
    (
        SELECT
            ia.database_name,
            ia.schema_name,
            ia.table_name,
            ia.object_id,
            ia.action,
            index_size_gb = ISNULL(pps.total_space_gb, 0),
            compressible_size_gb = ISNULL(pps.compressible_space_gb, 0),
            can_compress = ISNULL(ce.can_compress, 0),
            user_seeks = ISNULL(us.user_seeks, 0),
            user_scans = ISNULL(us.user_scans, 0),
            user_lookups = ISNULL(us.user_lookups, 0),
            user_updates = ISNULL(us.user_updates, 0),
            range_scan_count = ISNULL(os.range_scan_count, 0),
            singleton_lookup_count = ISNULL(os.singleton_lookup_count, 0),
            row_lock_count = ISNULL(os.row_lock_count, 0),
            row_lock_wait_count = ISNULL(os.row_lock_wait_count, 0),
            row_lock_wait_in_ms = ISNULL(os.row_lock_wait_in_ms, 0),
            page_lock_count = ISNULL(os.page_lock_count, 0),
            page_lock_wait_count = ISNULL(os.page_lock_wait_count, 0),
            page_lock_wait_in_ms = ISNULL(os.page_lock_wait_in_ms, 0),
            page_latch_wait_count = ISNULL(os.page_latch_wait_count, 0),
            page_latch_wait_in_ms = ISNULL(os.page_latch_wait_in_ms, 0),
            page_io_latch_wait_count = ISNULL(os.page_io_latch_wait_count, 0),
            page_io_latch_wait_in_ms = ISNULL(os.page_io_latch_wait_in_ms, 0),
            forwarded_fetch_count = ISNULL(os.forwarded_fetch_count, 0),
            leaf_insert_count = ISNULL(os.leaf_insert_count, 0),
            leaf_update_count = ISNULL(os.leaf_update_count, 0),
            leaf_delete_count = ISNULL(os.leaf_delete_count, 0)
        FROM #index_analysis AS ia
        LEFT JOIN #partition_rollup AS pps
          ON pps.index_hash = ia.index_hash
        LEFT JOIN #compression_eligibility AS ce
          ON ce.index_hash = ia.index_hash
        LEFT JOIN #usage_stats AS us
          ON  us.object_id = ia.object_id
          AND us.index_id = ia.index_id
        LEFT JOIN #operational_stats AS os
          ON os.index_hash = ia.index_hash
        /*
        index_id > 0 keeps heaps out but includes clustered indexes. #index_analysis
        only carries clustered indexes that are compression candidates (see the
        clustered-index insert), so this counts every index the tool actually
        examined and can act on: nonclustered dedup candidates plus clustered
        compression candidates. That makes the headline reflect tables we looked
        at for compression even when they have no nonclustered indexes, and lets
        compressable_indexes line up with the compression scripts.
        */
        WHERE ia.database_id = @current_database_id
        AND   ia.index_id > 0
    ),
        analyzed_table_rows AS
    (
        /* Clustered/heap row count per table, summed across partitions */
        SELECT
            tr.object_id,
            tr.table_rows
        FROM #table_rows AS tr
    )
    INSERT INTO
        #index_reporting_stats
    WITH
        (TABLOCK)
    (
        summary_level,
        database_name,
        schema_name,
        table_name,
        tables_analyzed,
        index_count,
        total_size_gb,
        total_rows,
        indexes_to_disable,
        indexes_to_merge,
        compressable_indexes,
        unused_indexes,
        unused_size_gb,
        compression_min_savings_gb,
        compression_max_savings_gb,
        total_min_savings_gb,
        total_max_savings_gb,
        total_reads,
        total_writes,
        user_seeks,
        user_scans,
        user_lookups,
        user_updates,
        range_scan_count,
        singleton_lookup_count,
        row_lock_count,
        row_lock_wait_count,
        row_lock_wait_in_ms,
        page_lock_count,
        page_lock_wait_count,
        page_lock_wait_in_ms,
        page_latch_wait_count,
        page_latch_wait_in_ms,
        page_io_latch_wait_count,
        page_io_latch_wait_in_ms,
        forwarded_fetch_count,
        leaf_insert_count,
        leaf_update_count,
        leaf_delete_count
    )
    SELECT
        summary_level = 'TABLE',
        ai.database_name,
        ai.schema_name,
        ai.table_name,
        tables_analyzed = 1,
        index_count = COUNT_BIG(*),
        total_size_gb = SUM(ai.index_size_gb),
        total_rows = MAX(atr.table_rows),
        indexes_to_disable =
            SUM
            (
                CASE
                    WHEN ai.action = N'DISABLE'
                    THEN 1
                    ELSE 0
                END
            ),
        indexes_to_merge =
            SUM
            (
                CASE
                    WHEN ai.action IN (N'MERGE INCLUDES', N'MAKE UNIQUE')
                    THEN 1
                    ELSE 0
                END
            ),
        compressable_indexes =
            SUM
            (
                CASE
                    /* An index that gets disabled gets no compression script */
                    WHEN ai.can_compress = 1
                    AND  ISNULL(ai.action, N'') <> N'DISABLE'
                    THEN 1
                    ELSE 0
                END
            ),
        unused_indexes =
            SUM
            (
                CASE
                    WHEN ai.action = N'DISABLE'
                    THEN 1
                    ELSE 0
                END
            ),
        unused_size_gb =
            SUM
            (
                CASE
                    WHEN ai.action = N'DISABLE'
                    THEN ai.index_size_gb
                    ELSE 0
                END
            ),
        compression_min_savings_gb =
            SUM
            (
                CASE
                    WHEN (ai.action IS NULL OR ai.action IN (N'KEEP', N'REVIEW'))
                    AND   ai.can_compress = 1
                    THEN ai.compressible_size_gb * 0.20
                    ELSE 0
                END
            ),
        compression_max_savings_gb =
            SUM
            (
                CASE
                    WHEN (ai.action IS NULL OR ai.action IN (N'KEEP', N'REVIEW'))
                    AND   ai.can_compress = 1
                    THEN ai.compressible_size_gb * 0.60
                    ELSE 0
                END
            ),
        total_min_savings_gb =
            SUM
            (
                CASE
                    WHEN ai.action = N'DISABLE'
                    THEN ai.index_size_gb
                    WHEN (ai.action IS NULL OR ai.action IN (N'KEEP', N'REVIEW'))
                    AND   ai.can_compress = 1
                    THEN ai.compressible_size_gb * 0.20
                    ELSE 0
                END
            ),
        total_max_savings_gb =
            SUM
            (
                CASE
                    WHEN ai.action = N'DISABLE'
                    THEN ai.index_size_gb
                    WHEN (ai.action IS NULL OR ai.action IN (N'KEEP', N'REVIEW'))
                    AND   ai.can_compress = 1
                    THEN ai.compressible_size_gb * 0.60
                    ELSE 0
                END
            ),
        total_reads = SUM(ai.user_seeks + ai.user_scans + ai.user_lookups),
        total_writes = SUM(ai.user_updates),
        user_seeks = SUM(ai.user_seeks),
        user_scans = SUM(ai.user_scans),
        user_lookups = SUM(ai.user_lookups),
        user_updates = SUM(ai.user_updates),
        range_scan_count = SUM(ai.range_scan_count),
        singleton_lookup_count = SUM(ai.singleton_lookup_count),
        row_lock_count = SUM(ai.row_lock_count),
        row_lock_wait_count = SUM(ai.row_lock_wait_count),
        row_lock_wait_in_ms = SUM(ai.row_lock_wait_in_ms),
        page_lock_count = SUM(ai.page_lock_count),
        page_lock_wait_count = SUM(ai.page_lock_wait_count),
        page_lock_wait_in_ms = SUM(ai.page_lock_wait_in_ms),
        page_latch_wait_count = SUM(ai.page_latch_wait_count),
        page_latch_wait_in_ms = SUM(ai.page_latch_wait_in_ms),
        page_io_latch_wait_count = SUM(ai.page_io_latch_wait_count),
        page_io_latch_wait_in_ms = SUM(ai.page_io_latch_wait_in_ms),
        forwarded_fetch_count = SUM(ai.forwarded_fetch_count),
        leaf_insert_count = SUM(ai.leaf_insert_count),
        leaf_update_count = SUM(ai.leaf_update_count),
        leaf_delete_count = SUM(ai.leaf_delete_count)
    FROM analyzed_indexes AS ai
    LEFT JOIN analyzed_table_rows AS atr
      ON atr.object_id = ai.object_id
    GROUP BY
        ai.database_name,
        ai.schema_name,
        ai.table_name,
        ai.object_id
    OPTION(RECOMPILE);

    /*
    Database-level reporting statistics: a straight roll-up of this database's
    TABLE rows, which guarantees DATABASE = SUM(TABLE) for every column.
    */
    IF @debug = 1
    BEGIN
        RAISERROR('Generating #index_reporting_stats insert, DATABASE', 0, 0) WITH NOWAIT;
    END;

    INSERT INTO
        #index_reporting_stats
    WITH
        (TABLOCK)
    (
        summary_level,
        database_name,
        tables_analyzed,
        index_count,
        total_size_gb,
        total_rows,
        indexes_to_disable,
        indexes_to_merge,
        compressable_indexes,
        unused_indexes,
        unused_size_gb,
        compression_min_savings_gb,
        compression_max_savings_gb,
        total_min_savings_gb,
        total_max_savings_gb,
        total_reads,
        total_writes,
        user_seeks,
        user_scans,
        user_lookups,
        user_updates,
        range_scan_count,
        singleton_lookup_count,
        row_lock_count,
        row_lock_wait_count,
        row_lock_wait_in_ms,
        page_lock_count,
        page_lock_wait_count,
        page_lock_wait_in_ms,
        page_latch_wait_count,
        page_latch_wait_in_ms,
        page_io_latch_wait_count,
        page_io_latch_wait_in_ms,
        forwarded_fetch_count,
        leaf_insert_count,
        leaf_update_count,
        leaf_delete_count
    )
    SELECT
        summary_level = 'DATABASE',
        irs.database_name,
        tables_analyzed = SUM(irs.tables_analyzed),
        index_count = SUM(irs.index_count),
        total_size_gb = SUM(irs.total_size_gb),
        total_rows = SUM(irs.total_rows),
        indexes_to_disable = SUM(irs.indexes_to_disable),
        indexes_to_merge = SUM(irs.indexes_to_merge),
        compressable_indexes = SUM(irs.compressable_indexes),
        unused_indexes = SUM(irs.unused_indexes),
        unused_size_gb = SUM(irs.unused_size_gb),
        compression_min_savings_gb = SUM(irs.compression_min_savings_gb),
        compression_max_savings_gb = SUM(irs.compression_max_savings_gb),
        total_min_savings_gb = SUM(irs.total_min_savings_gb),
        total_max_savings_gb = SUM(irs.total_max_savings_gb),
        total_reads = SUM(irs.total_reads),
        total_writes = SUM(irs.total_writes),
        user_seeks = SUM(irs.user_seeks),
        user_scans = SUM(irs.user_scans),
        user_lookups = SUM(irs.user_lookups),
        user_updates = SUM(irs.user_updates),
        range_scan_count = SUM(irs.range_scan_count),
        singleton_lookup_count = SUM(irs.singleton_lookup_count),
        row_lock_count = SUM(irs.row_lock_count),
        row_lock_wait_count = SUM(irs.row_lock_wait_count),
        row_lock_wait_in_ms = SUM(irs.row_lock_wait_in_ms),
        page_lock_count = SUM(irs.page_lock_count),
        page_lock_wait_count = SUM(irs.page_lock_wait_count),
        page_lock_wait_in_ms = SUM(irs.page_lock_wait_in_ms),
        page_latch_wait_count = SUM(irs.page_latch_wait_count),
        page_latch_wait_in_ms = SUM(irs.page_latch_wait_in_ms),
        page_io_latch_wait_count = SUM(irs.page_io_latch_wait_count),
        page_io_latch_wait_in_ms = SUM(irs.page_io_latch_wait_in_ms),
        forwarded_fetch_count = SUM(irs.forwarded_fetch_count),
        leaf_insert_count = SUM(irs.leaf_insert_count),
        leaf_update_count = SUM(irs.leaf_update_count),
        leaf_delete_count = SUM(irs.leaf_delete_count)
    FROM #index_reporting_stats AS irs
    WHERE irs.summary_level = 'TABLE'
    AND   irs.database_name = @current_database_name
    GROUP BY
        irs.database_name
    OPTION(RECOMPILE);

    /* This database's own usage window goes on its DATABASE row, and nowhere else */
    UPDATE
        irs
    SET
        irs.usage_since = d.usage_since,
        irs.usage_since_reason = d.usage_since_reason
    FROM #index_reporting_stats AS irs
    JOIN #databases AS d
      ON d.database_name = irs.database_name
    WHERE irs.summary_level = 'DATABASE'
    AND   irs.database_name = @current_database_name
    OPTION(RECOMPILE);

    /*
    The server-wide SUMMARY row is generated after the database cursor
    completes (see below), rolling up every DATABASE row so the top line
    always equals the sum of the detail.
    */

    /* We're not doing index-level summaries - focusing on database and table level reports */

    /*
    Return the consolidated results in a single result set
    Results are ordered by:
    1. Summary information (overall stats, savings estimates)
    2. Merge scripts (includes merges and unique conversions) - sort_order 5
    3. Disable scripts (for redundant indexes) - sort_order 20
    4. Constraint scripts (for unique constraints to disable)
    5. Compression scripts (for tables eligible for compression)
    6. Partition-specific compression scripts
    7. Ineligible objects (tables that can't be compressed)
    8. Kept indexes - sort_order 95

    Note: Merge target scripts are sorted higher in the results (sort_order 5)
    so that new merged indexes are created before subset indexes are disabled.

    Within each category, indexes are sorted by size and impact for better prioritization.
    */
    IF @debug = 1
    BEGIN
        SELECT
            table_name = '#index_reporting_stats',
            irs.*
        FROM #index_reporting_stats AS irs
        OPTION(RECOMPILE);

        SELECT
            table_name = '#index_cleanup_results',
            icr.*
        FROM #index_cleanup_results AS icr
        OPTION(RECOMPILE);
    END;

        /* Get the next database */
        FETCH NEXT
        FROM @database_cursor
        INTO
            @current_database_name,
            @current_database_id;
    END;

    /*
    Server-wide SUMMARY row. Built after the cursor finishes by rolling up
    every DATABASE row, so SUMMARY = SUM(DATABASE) = SUM(TABLE) regardless of
    how many databases were processed.
    */
    IF @debug = 1
    BEGIN
        RAISERROR('Generating #index_reporting_stats insert, SUMMARY', 0, 0) WITH NOWAIT;
    END;

    INSERT INTO
        #index_reporting_stats
    WITH
        (TABLOCK)
    (
        summary_level,
        server_uptime_days,
        uptime_warning,
        tables_analyzed,
        index_count,
        total_size_gb,
        indexes_to_disable,
        indexes_to_merge,
        compressable_indexes,
        avg_indexes_per_table,
        space_saved_gb,
        compression_min_savings_gb,
        compression_max_savings_gb,
        total_min_savings_gb,
        total_max_savings_gb,
        total_rows
    )
    SELECT
        summary_level = 'SUMMARY',
        server_uptime_days = @uptime_days,
        uptime_warning = @uptime_warning,
        tables_analyzed = SUM(irs.tables_analyzed),
        index_count = SUM(irs.index_count),
        total_size_gb = SUM(irs.total_size_gb),
        indexes_to_disable = SUM(irs.unused_indexes),
        indexes_to_merge = SUM(irs.indexes_to_merge),
        compressable_indexes = SUM(irs.compressable_indexes),
        avg_indexes_per_table =
            SUM(irs.index_count) * 1.0 /
            NULLIF(SUM(irs.tables_analyzed), 0),
        space_saved_gb = SUM(irs.unused_size_gb),
        compression_min_savings_gb = SUM(irs.compression_min_savings_gb),
        compression_max_savings_gb = SUM(irs.compression_max_savings_gb),
        total_min_savings_gb = SUM(irs.total_min_savings_gb),
        total_max_savings_gb = SUM(irs.total_max_savings_gb),
        total_rows = SUM(irs.total_rows)
    FROM #index_reporting_stats AS irs
    WHERE irs.summary_level = 'DATABASE'
    OPTION(RECOMPILE);

    IF @debug = 1
    BEGIN
        RAISERROR('Generating #index_cleanup_results, RESULTS', 0, 0) WITH NOWAIT;
    END;

    SELECT
        /* First, show the information needed to understand the script */
        script_type =
            CASE
                WHEN ir.result_type = 'KEPT'
                AND  ir.script_type IS NULL
                THEN 'KEPT'
                ELSE ir.script_type
            END,
        ir.additional_info,
        /* Then show identifying information for the index */
        ir.database_name,
        ir.schema_name,
        ir.table_name,
        ir.index_name,
        /* Then show relationship information */
        consolidation_rule = ISNULL(ir.consolidation_rule, N'N/A'),
        target_index_name = ISNULL(ir.target_index_name, N'N/A'),
        /* Include superseded_by info for winning indexes */
        superseded_info =
            CASE
                WHEN ia.superseded_by IS NOT NULL
                THEN ia.superseded_by
                ELSE ISNULL(ir.superseded_info, N'N/A')
            END,
        /* Add size and usage metrics */
        index_size_gb =
            CASE
                WHEN ir.result_type = 'SUMMARY'
                THEN '0.0000'
                ELSE FORMAT(ISNULL(ir.index_size_gb, 0), 'N4')
            END,
        index_rows =
            CASE
                WHEN ir.result_type = 'SUMMARY'
                THEN '0'
                ELSE FORMAT(ISNULL(ir.index_rows, 0), 'N0')
            END,
        index_reads =
            CASE
                WHEN ir.result_type = 'SUMMARY'
                THEN '0'
                ELSE FORMAT(ISNULL(ir.index_reads, 0), 'N0')
            END,
        index_writes =
            CASE
                WHEN ir.result_type = 'SUMMARY'
                THEN '0'
                ELSE FORMAT(ISNULL(ir.index_writes, 0), 'N0')
            END,
        original_index_definition =
            CASE
                WHEN ir.result_type = 'SUMMARY'
                THEN N'please enjoy responsibly!'
                ELSE ia.original_index_definition
            END,
        /* Finally show the actual script */
        ir.script
    FROM
    (
        /* Use a subquery with ROW_NUMBER to ensure we only get one row per index */
        SELECT
            irs.*,
            ROW_NUMBER() OVER
            (
                PARTITION BY
                    irs.database_name,
                    irs.schema_name,
                    irs.table_name,
                    irs.index_name,
                    irs.script_type,
                    /* NULL on every row but the per-partition ones, which would otherwise collapse to one partition */
                    irs.partition_number
                ORDER BY
                    irs.result_type DESC
            ) AS rn
        FROM #index_cleanup_results AS irs
    ) AS ir
    LEFT JOIN #index_analysis AS ia
      ON  ir.database_name = ia.database_name
      AND ir.schema_name = ia.schema_name
      AND ir.table_name = ia.table_name
      AND ir.index_name = ia.index_name
    WHERE ir.rn = 1 /* Take only the first row for each index */
    ORDER BY
        /* The summary row is first, whatever the database names sort like */
        CASE WHEN ir.result_type = 'SUMMARY' THEN 0 ELSE 1 END,
        ir.database_name,
        /* Object mode: cluster by schema/table/index before script type */
        CASE WHEN @sort_order = N'object' THEN ir.schema_name END,
        CASE WHEN @sort_order = N'object' THEN ir.table_name END,
        /*
        Any DISABLE SCRIPT or DISABLE CONSTRAINT row that points at a
        replacement (target_index_name IS NOT NULL) sorts under that
        replacement's index_name, so losers end up next to their keeper
        regardless of consolidation_rule (Key Subset, Unique Constraint
        Replacement, Exact Duplicate, Key Duplicate, etc.).
        */
        CASE
            WHEN @sort_order = N'object'
             AND ir.script_type IN (N'DISABLE SCRIPT', N'DISABLE CONSTRAINT SCRIPT')
             AND ir.target_index_name IS NOT NULL
            THEN ir.target_index_name
            WHEN @sort_order = N'object'
            THEN ir.index_name
        END,
        /*
        Within a paired cluster, the keeper sorts before its losers. Without
        this, a keeper that's a KEPT index (sort_order 95) would sort after
        its DISABLE losers (sort_order 20).
        */
        CASE
            WHEN @sort_order = N'object'
             AND ir.script_type IN (N'DISABLE SCRIPT', N'DISABLE CONSTRAINT SCRIPT')
             AND ir.target_index_name IS NOT NULL
            THEN 2
            WHEN @sort_order = N'object'
            THEN 1
        END,
        /* Always order by script type within the current grouping */
        ir.sort_order,
        /*
        Default mode: within each sort_order group, prioritize by writes,
        then size and usage. Writes rank first because an unused index that
        absorbs heavy writes is pure write-amplification overhead, making it
        the highest-value removal even when it isn't the largest on disk.
        */
        CASE
            WHEN @sort_order <> N'default'
            THEN NULL
            /* For SUMMARY, keep the original order */
            WHEN ir.result_type = 'SUMMARY'
            THEN 0
            /*
            Compression candidates are prioritized by size (the next key),
            not by writes: the goal is reclaiming the most space, so the
            largest indexes come first regardless of write volume. Returning
            a constant here ties all COMPRESS / COMPRESS_PARTITION rows on
            this key so the size key below becomes their primary sort.
            */
            WHEN ir.result_type IN ('COMPRESS', 'COMPRESS_PARTITION')
            THEN 0
            /* For script categories, order by write overhead first */
            ELSE ISNULL(ir.index_writes, 0)
        END DESC,
        CASE
            WHEN @sort_order <> N'default'
            THEN NULL
            /* For SUMMARY, keep the original order */
            WHEN ir.result_type = 'SUMMARY'
            THEN 0
            /* For script categories, order by size and impact */
            ELSE ISNULL(ir.index_size_gb, 0)
        END DESC,
        CASE
            WHEN @sort_order <> N'default'
            THEN NULL
            /* For SUMMARY, keep the original order */
            WHEN ir.result_type = 'SUMMARY'
            THEN 0
            /* For script categories, consider rows as secondary sort */
            ELSE ISNULL(ir.index_rows, 0)
        END DESC,
        /* Then by database, schema, table, index name for consistent ordering */
        ir.schema_name,
        ir.table_name,
        ir.index_name,
        ir.partition_number
    OPTION(RECOMPILE);

    /*
    @scripts_only = 1 returns just the script result set above, for automated
    collection across many servers: no summary report and none of the additional
    findings result sets that follow (UDF references, filtered indexes needing
    included columns, databases with no qualifying objects). Nothing after this
    point feeds the script result set, so stop here.
    */
    IF @scripts_only = 1
    BEGIN
        IF @debug = 1
        BEGIN
            RAISERROR('@scripts_only = 1: skipping the summary report and the additional findings result sets', 0, 0) WITH NOWAIT;
        END;

        RETURN;
    END;

    /*
    This section now REPLACES the existing summary view rather than supplementing it
    We'll modify the existing query below rather than creating new output panes
    */

    /* Return streamlined reporting statistics focused on key metrics */
    IF @debug = 1
    BEGIN
        RAISERROR('Generating #index_reporting_stats, REPORT', 0, 0) WITH NOWAIT;
    END;

    /*
    Pre-calculate server uptime for use in daily calculations
    */
    DECLARE
        @server_uptime_days decimal(38,2) =
        (
            SELECT TOP (1)
                irs.server_uptime_days
            FROM #index_reporting_stats AS irs
            WHERE irs.summary_level = 'SUMMARY'
        );

    /*
    UNION ALL approach: Three separate queries for each summary level
    This eliminates complex CASE logic and makes each level's reporting clear
    */
    SELECT
        x.level,
        x.database_info,
        x.schema_name,
        x.table_name,
        x.tables_analyzed,
        x.total_indexes,
        x.removable_indexes,
        x.mergeable_indexes,
        x.compressable_indexes,
        x.percent_removable,
        x.current_size_gb,
        x.size_after_cleanup_gb,
        x.space_saved_gb,
        x.space_reduction_percent,
        x.compression_savings_potential,
        x.compression_savings_potential_total,
        x.computed_columns_with_udfs,
        x.check_constraints_with_udfs,
        x.filtered_indexes_needing_includes,
        x.total_rows,
        x.reads_breakdown,
        x.writes,
        x.daily_write_ops_saved,
        x.lock_wait_count,
        x.daily_lock_waits_saved,
        x.avg_lock_wait_ms,
        x.latch_wait_count,
        x.daily_latch_waits_saved,
        x.avg_latch_wait_ms,
        x.usage_since,
        x.usage_since_reason
    FROM
    (
        /* ===== SUMMARY LEVEL ===== */
        SELECT
            level = 'ANALYZED OBJECT DETAILS',
            database_info =
                CASE
                    WHEN irs.uptime_warning = 1
                    THEN 'WARNING: Server uptime only ' +
                         CONVERT(varchar(10), irs.server_uptime_days) +
                         ' days - usage data may be incomplete!'
                    ELSE 'Server uptime: ' +
                         CONVERT(varchar(10), irs.server_uptime_days) +
                         ' days'
                END,
            schema_name = 'ALWAYS TEST THESE RECOMMENDATIONS',
            table_name = 'IN A NON-PRODUCTION ENVIRONMENT FIRST!',
            /* ISNULL to match the DATABASE and TABLE levels below: an
               empty scope rendered this as NULL instead of 0 */
            tables_analyzed = FORMAT(ISNULL(irs.tables_analyzed, 0), 'N0'),
            total_indexes = FORMAT(ISNULL(irs.index_count, 0), 'N0'),
            removable_indexes = FORMAT(ISNULL(irs.indexes_to_disable, 0), 'N0'),
            mergeable_indexes = FORMAT(ISNULL(irs.indexes_to_merge, 0), 'N0'),
            compressable_indexes = FORMAT(ISNULL(irs.compressable_indexes, 0), 'N0'),
            percent_removable =
                CASE
                    WHEN irs.index_count > 0
                    THEN FORMAT(100.0 * ISNULL(irs.indexes_to_disable, 0) / NULLIF(irs.index_count, 0), 'N1') + '%'
                    ELSE '0.0%'
                END,
            current_size_gb = FORMAT(ISNULL(irs.total_size_gb, 0), 'N2'),
            size_after_cleanup_gb = FORMAT(ISNULL(irs.total_size_gb, 0) - ISNULL(irs.space_saved_gb, 0), 'N2'),
            space_saved_gb = FORMAT(ISNULL(irs.space_saved_gb, 0), 'N2'),
            space_reduction_percent =
                CASE
                    WHEN ISNULL(irs.total_size_gb, 0) > 0
                    THEN FORMAT((ISNULL(irs.space_saved_gb, 0) / NULLIF(irs.total_size_gb, 0)) * 100, 'N1') + '%'
                    ELSE '0.0%'
                END,
            compression_savings_potential =
                N'minimum: ' +
                FORMAT(ISNULL(irs.compression_min_savings_gb, 0), 'N2') +
                N' GB maximum ' +
                FORMAT(ISNULL(irs.compression_max_savings_gb, 0), 'N2') +
                N'GB',
            compression_savings_potential_total =
                N'total minimum: ' +
                FORMAT(ISNULL(irs.total_min_savings_gb, 0), 'N2') +
                N' GB total maximum: ' +
                FORMAT(ISNULL(irs.total_max_savings_gb, 0), 'N2') +
                N'GB',
            computed_columns_with_udfs =
                CONVERT
                (
                    nvarchar(20),
                    (
                        SELECT
                            COUNT_BIG(*)
                        FROM #computed_columns_analysis AS cca
                        WHERE cca.contains_udf = 1
                    )
                ) +
                CASE
                    WHEN EXISTS
                         (
                             SELECT
                                 1/0
                             FROM #udf_detection_skipped AS uds
                         )
                    THEN N' (not checked in some databases)'
                    ELSE N''
                END,
            check_constraints_with_udfs =
                CONVERT
                (
                    nvarchar(20),
                    (
                        SELECT
                            COUNT_BIG(*)
                        FROM #check_constraints_analysis AS cca
                        WHERE cca.contains_udf = 1
                    )
                ) +
                CASE
                    WHEN EXISTS
                         (
                             SELECT
                                 1/0
                             FROM #udf_detection_skipped AS uds
                         )
                    THEN N' (not checked in some databases)'
                    ELSE N''
                END,
            filtered_indexes_needing_includes =
                CONVERT
                (
                    nvarchar(20),
                    (
                        SELECT
                            COUNT_BIG(*)
                        FROM #filtered_index_columns_analysis AS fica
                        WHERE fica.should_include_filter_columns = 1
                    )
                ),
            total_rows = FORMAT(ISNULL(irs.total_rows, 0), 'N0'),
            reads_breakdown = 'N/A',
            writes = 'N/A',
            daily_write_ops_saved = 'N/A',
            lock_wait_count = 'N/A',
            daily_lock_waits_saved = 'N/A',
            avg_lock_wait_ms = 'N/A',
            latch_wait_count = 'N/A',
            daily_latch_waits_saved = 'N/A',
            avg_latch_wait_ms = 'N/A',
            usage_since = CONVERT(datetime2(0), NULL),
            usage_since_reason = CONVERT(nvarchar(500), NULL),
            /* Hidden sort columns */
            sort_database = irs.database_name,
            sort_level = 0,
            sort_unused_size = 0.0,
            sort_total_size = 0.0
        FROM #index_reporting_stats AS irs
        WHERE irs.summary_level = 'SUMMARY'

        UNION ALL

        /* ===== DATABASE LEVEL ===== */
        SELECT
            level = 'DATABASE',
            database_info = irs.database_name,
            schema_name = N'N/A',
            table_name = N'N/A',
            tables_analyzed = FORMAT(ISNULL(irs.tables_analyzed, 0), 'N0'),
            total_indexes = FORMAT(ISNULL(irs.index_count, 0), 'N0'),
            removable_indexes = FORMAT(ISNULL(irs.unused_indexes, 0), 'N0'),
            mergeable_indexes = FORMAT(ISNULL(irs.indexes_to_merge, 0), 'N0'),
            compressable_indexes = FORMAT(ISNULL(irs.compressable_indexes, 0), 'N0'),
            percent_removable =
                CASE
                    WHEN irs.index_count > 0
                    THEN FORMAT(100.0 * ISNULL(irs.unused_indexes, 0) / NULLIF(irs.index_count, 0), 'N1') + '%'
                    ELSE '0.0%'
                END,
            current_size_gb = FORMAT(ISNULL(irs.total_size_gb, 0), 'N2'),
            size_after_cleanup_gb = FORMAT(ISNULL(irs.total_size_gb, 0) - ISNULL(irs.unused_size_gb, 0), 'N2'),
            space_saved_gb = FORMAT(ISNULL(irs.unused_size_gb, 0), 'N2'),
            space_reduction_percent =
                CASE
                    WHEN ISNULL(irs.total_size_gb, 0) > 0
                    THEN FORMAT((ISNULL(irs.unused_size_gb, 0) / NULLIF(irs.total_size_gb, 0)) * 100, 'N1') + '%'
                    ELSE '0.0%'
                END,
            compression_savings_potential =
                N'minimum: ' +
                FORMAT(ISNULL(irs.compression_min_savings_gb, 0), 'N2') +
                N' GB maximum ' +
                FORMAT(ISNULL(irs.compression_max_savings_gb, 0), 'N2') +
                N'GB',
            compression_savings_potential_total =
                N'total minimum: ' +
                FORMAT(ISNULL(irs.total_min_savings_gb, 0), 'N2') +
                N' GB total maximum: ' +
                FORMAT(ISNULL(irs.total_max_savings_gb, 0), 'N2') +
                N'GB',
            computed_columns_with_udfs =
                CASE
                    WHEN EXISTS
                         (
                             SELECT
                                 1/0
                             FROM #udf_detection_skipped AS uds
                             WHERE uds.database_name = irs.database_name
                         )
                    THEN N'not checked'
                    ELSE
                        CONVERT
                        (
                            nvarchar(20),
                            (
                                SELECT
                                    COUNT_BIG(*)
                                FROM #computed_columns_analysis AS cca
                                WHERE cca.database_name = irs.database_name
                                AND   cca.contains_udf = 1
                            )
                        )
                END,
            check_constraints_with_udfs =
                CASE
                    WHEN EXISTS
                         (
                             SELECT
                                 1/0
                             FROM #udf_detection_skipped AS uds
                             WHERE uds.database_name = irs.database_name
                         )
                    THEN N'not checked'
                    ELSE
                        CONVERT
                        (
                            nvarchar(20),
                            (
                                SELECT
                                    COUNT_BIG(*)
                                FROM #check_constraints_analysis AS cca
                                WHERE cca.database_name = irs.database_name
                                AND   cca.contains_udf = 1
                            )
                        )
                END,
            filtered_indexes_needing_includes =
                CONVERT
                (
                    nvarchar(20),
                    (
                        SELECT
                            COUNT_BIG(*)
                        FROM #filtered_index_columns_analysis AS fica
                        WHERE fica.database_name = irs.database_name
                        AND   fica.should_include_filter_columns = 1
                    )
                ),
            total_rows = FORMAT(ISNULL(irs.total_rows, 0), 'N0'),
            reads_breakdown =
                FORMAT(ISNULL(irs.total_reads, 0), 'N0') +
                ' (' +
                FORMAT(ISNULL(irs.user_seeks, 0), 'N0') +
                ' seeks, ' +
                FORMAT(ISNULL(irs.user_scans, 0), 'N0') +
                ' scans, ' +
                FORMAT(ISNULL(irs.user_lookups, 0), 'N0') +
                ' lookups)',
            writes = FORMAT(ISNULL(irs.total_writes, 0), 'N0'),
            daily_write_ops_saved = 'N/A',
            lock_wait_count =
                FORMAT(ISNULL(irs.row_lock_wait_count, 0) +
                       ISNULL(irs.page_lock_wait_count, 0), 'N0'),
            daily_lock_waits_saved = 'N/A',
            avg_lock_wait_ms =
                CASE
                    WHEN (ISNULL(irs.row_lock_wait_count, 0) + ISNULL(irs.page_lock_wait_count, 0)) > 0
                    THEN FORMAT(1.0 * (ISNULL(irs.row_lock_wait_in_ms, 0) +
                         ISNULL(irs.page_lock_wait_in_ms, 0)) /
                         NULLIF(ISNULL(irs.row_lock_wait_count, 0) +
                         ISNULL(irs.page_lock_wait_count, 0), 0), 'N2')
                    ELSE '0'
                END,
            latch_wait_count =
                FORMAT(ISNULL(irs.page_latch_wait_count, 0) +
                       ISNULL(irs.page_io_latch_wait_count, 0), 'N0'),
            daily_latch_waits_saved = 'N/A',
            avg_latch_wait_ms =
                CASE
                    WHEN (ISNULL(irs.page_latch_wait_count, 0) + ISNULL(irs.page_io_latch_wait_count, 0)) > 0
                    THEN FORMAT(1.0 * (ISNULL(irs.page_latch_wait_in_ms, 0) +
                         ISNULL(irs.page_io_latch_wait_in_ms, 0)) /
                         NULLIF(ISNULL(irs.page_latch_wait_count, 0) +
                         ISNULL(irs.page_io_latch_wait_count, 0), 0), 'N2')
                    ELSE '0'
                END,
            usage_since = irs.usage_since,
            usage_since_reason = irs.usage_since_reason,
            /* Hidden sort columns */
            sort_database = irs.database_name,
            sort_level = 1,
            sort_unused_size = 0.0,
            sort_total_size = 0.0
        FROM #index_reporting_stats AS irs
        WHERE irs.summary_level = 'DATABASE'

        UNION ALL

        /* ===== TABLE LEVEL ===== */
        SELECT
            level = 'TABLE',
            database_info = irs.database_name,
            schema_name = irs.schema_name,
            table_name = irs.table_name,
            tables_analyzed = FORMAT(ISNULL(irs.tables_analyzed, 0), 'N0'),
            total_indexes = FORMAT(ISNULL(irs.index_count, 0), 'N0'),
            removable_indexes = FORMAT(ISNULL(irs.unused_indexes, 0), 'N0'),
            mergeable_indexes = FORMAT(ISNULL(irs.indexes_to_merge, 0), 'N0'),
            compressable_indexes = FORMAT(ISNULL(irs.compressable_indexes, 0), 'N0'),
            percent_removable =
                CASE
                    WHEN irs.index_count > 0
                    THEN FORMAT(100.0 * ISNULL(irs.unused_indexes, 0) / NULLIF(irs.index_count, 0), 'N1') + '%'
                    ELSE '0.0%'
                END,
            current_size_gb = FORMAT(ISNULL(irs.total_size_gb, 0), 'N2'),
            size_after_cleanup_gb = FORMAT(ISNULL(irs.total_size_gb, 0) - ISNULL(irs.unused_size_gb, 0), 'N2'),
            space_saved_gb = FORMAT(ISNULL(irs.unused_size_gb, 0), 'N2'),
            space_reduction_percent =
                CASE
                    WHEN ISNULL(irs.total_size_gb, 0) > 0
                    THEN FORMAT((ISNULL(irs.unused_size_gb, 0) / NULLIF(irs.total_size_gb, 0)) * 100, 'N1') + '%'
                    ELSE '0.0%'
                END,
            compression_savings_potential =
                N'minimum: ' +
                FORMAT(ISNULL(irs.compression_min_savings_gb, 0), 'N2') +
                N' GB maximum ' +
                FORMAT(ISNULL(irs.compression_max_savings_gb, 0), 'N2') +
                N'GB',
            compression_savings_potential_total =
                N'total minimum: ' +
                FORMAT(ISNULL(irs.total_min_savings_gb, 0), 'N2') +
                N' GB total maximum: ' +
                FORMAT(ISNULL(irs.total_max_savings_gb, 0), 'N2') +
                N'GB',
            computed_columns_with_udfs =
                CASE
                    WHEN EXISTS
                         (
                             SELECT
                                 1/0
                             FROM #udf_detection_skipped AS uds
                             WHERE uds.database_name = irs.database_name
                         )
                    THEN N'not checked'
                    ELSE
                        CONVERT
                        (
                            nvarchar(20),
                            (
                                SELECT
                                    COUNT_BIG(*)
                                FROM #computed_columns_analysis AS cca
                                WHERE cca.database_name = irs.database_name
                                AND   cca.schema_name = irs.schema_name
                                AND   cca.table_name = irs.table_name
                                AND   cca.contains_udf = 1
                            )
                        )
                END,
            check_constraints_with_udfs =
                CASE
                    WHEN EXISTS
                         (
                             SELECT
                                 1/0
                             FROM #udf_detection_skipped AS uds
                             WHERE uds.database_name = irs.database_name
                         )
                    THEN N'not checked'
                    ELSE
                        CONVERT
                        (
                            nvarchar(20),
                            (
                                SELECT
                                    COUNT_BIG(*)
                                FROM #check_constraints_analysis AS cca
                                WHERE cca.database_name = irs.database_name
                                AND   cca.schema_name = irs.schema_name
                                AND   cca.table_name = irs.table_name
                                AND   cca.contains_udf = 1
                            )
                        )
                END,
            filtered_indexes_needing_includes =
                CONVERT
                (
                    nvarchar(20),
                    (
                        SELECT
                            COUNT_BIG(*)
                        FROM #filtered_index_columns_analysis AS fica
                        WHERE fica.database_name = irs.database_name
                        AND   fica.schema_name = irs.schema_name
                        AND   fica.table_name = irs.table_name
                        AND   fica.should_include_filter_columns = 1
                    )
                ),
            total_rows = FORMAT(ISNULL(irs.total_rows, 0), 'N0'),
            reads_breakdown =
                FORMAT(ISNULL(irs.total_reads, 0), 'N0') +
                ' (' +
                FORMAT(ISNULL(irs.user_seeks, 0), 'N0') +
                ' seeks, ' +
                FORMAT(ISNULL(irs.user_scans, 0), 'N0') +
                ' scans, ' +
                FORMAT(ISNULL(irs.user_lookups, 0), 'N0') +
                ' lookups)',
            writes = FORMAT(ISNULL(irs.total_writes, 0), 'N0'),
            /*
            The per-day columns divide by the table's own database usage
            window, the same window the Unused Index rule used, because the
            usage and operational counters restart when a database is
            restored or created. A window under one day divides by 1.
            Server uptime is the fallback.
            */
            daily_write_ops_saved =
                CASE
                    WHEN ISNULL(irs.unused_indexes, 0) > 0
                    THEN FORMAT
                         (
                             CONVERT
                             (
                                 decimal(38,2),
                                 ISNULL
                                 (
                                     irs.user_updates /
                                     NULLIF
                                     (
                                         CONVERT
                                         (
                                             decimal(38,2),
                                             ISNULL
                                             (
                                                 d.usage_rate_days,
                                                 @server_uptime_days
                                             )
                                         ),
                                         0
                                     ) *
                                     (
                                         ISNULL
                                         (
                                             irs.unused_indexes,
                                             0
                                         ) /
                                         NULLIF
                                         (
                                             CONVERT
                                             (
                                                 decimal(38,2),
                                                 irs.index_count
                                             ),
                                             0
                                         )
                                     ),
                                     0
                                 )
                             ),
                             'N0'
                         )
                    ELSE '0'
                END,
            lock_wait_count =
                FORMAT
                (
                    ISNULL(irs.row_lock_wait_count,  0) +
                    ISNULL(irs.page_lock_wait_count, 0),
                    'N0'
                ),
            daily_lock_waits_saved =
                CASE
                    WHEN ISNULL(irs.unused_indexes, 0) > 0
                    THEN FORMAT
                         (
                             CONVERT
                             (
                                 decimal(38,2),
                                 ISNULL
                                 (
                                     (irs.row_lock_wait_count + irs.page_lock_wait_count) /
                                     NULLIF
                                     (
                                         CONVERT
                                         (
                                             decimal(38,2),
                                             ISNULL
                                             (
                                                 d.usage_rate_days,
                                                 @server_uptime_days
                                             )
                                         ),
                                         0
                                     ) *
                                     (
                                         ISNULL
                                         (
                                             irs.unused_indexes,
                                             0
                                         ) /
                                         NULLIF
                                         (
                                             CONVERT
                                             (
                                                 decimal(38,2),
                                                 irs.index_count
                                             ),
                                             0
                                         )
                                     ),
                                     0
                                 )
                             ),
                             'N0'
                         )
                    ELSE '0'
                END,
            avg_lock_wait_ms =
                CASE
                    WHEN (ISNULL(irs.row_lock_wait_count, 0) + ISNULL(irs.page_lock_wait_count, 0)) > 0
                    THEN FORMAT(1.0 * (ISNULL(irs.row_lock_wait_in_ms, 0) +
                         ISNULL(irs.page_lock_wait_in_ms, 0)) /
                         NULLIF(ISNULL(irs.row_lock_wait_count, 0) +
                         ISNULL(irs.page_lock_wait_count, 0), 0), 'N2')
                    ELSE '0'
                END,
            latch_wait_count =
                FORMAT(ISNULL(irs.page_latch_wait_count, 0) +
                       ISNULL(irs.page_io_latch_wait_count, 0), 'N0'),
            daily_latch_waits_saved =
                CASE
                    WHEN ISNULL(irs.unused_indexes, 0) > 0
                    THEN FORMAT
                         (
                             CONVERT
                             (
                                 decimal(38,2),
                                 ISNULL
                                 (
                                     (irs.page_latch_wait_count + irs.page_io_latch_wait_count) /
                                     NULLIF
                                     (
                                         CONVERT
                                         (
                                             decimal(38,2),
                                             ISNULL
                                             (
                                                 d.usage_rate_days,
                                                 @server_uptime_days
                                             )
                                         ),
                                         0
                                     ) *
                                     (
                                         ISNULL
                                         (
                                             irs.unused_indexes,
                                             0
                                         ) /
                                         NULLIF
                                         (
                                             CONVERT
                                             (
                                                 decimal(38,2),
                                                 irs.index_count
                                             ),
                                             0
                                         )
                                     ),
                                     0
                                 )
                             ),
                             'N0'
                         )
                    ELSE '0'
                END,
            avg_latch_wait_ms =
                CASE
                    WHEN (ISNULL(irs.page_latch_wait_count, 0) + ISNULL(irs.page_io_latch_wait_count, 0)) > 0
                    THEN FORMAT(1.0 * (ISNULL(irs.page_latch_wait_in_ms, 0) +
                         ISNULL(irs.page_io_latch_wait_in_ms, 0)) /
                         NULLIF(ISNULL(irs.page_latch_wait_count, 0) +
                         ISNULL(irs.page_io_latch_wait_count, 0), 0), 'N2')
                    ELSE '0'
                END,
            usage_since = CONVERT(datetime2(0), NULL),
            usage_since_reason = CONVERT(nvarchar(500), NULL),
            /* Hidden sort columns */
            sort_database = irs.database_name,
            sort_level = 2,
            sort_unused_size = ISNULL(irs.unused_size_gb, 0),
            sort_total_size = ISNULL(irs.total_size_gb, 0)
        FROM #index_reporting_stats AS irs
        LEFT JOIN #databases AS d
          ON d.database_name = irs.database_name
        WHERE irs.summary_level = 'TABLE'
    ) AS x
    ORDER BY
        x.sort_database,
        x.sort_level,
        x.sort_unused_size DESC,
        x.sort_total_size DESC,
        x.schema_name,
        x.table_name
    OPTION(RECOMPILE);

    /* Output message for dedupe_only mode */
    IF @dedupe_only = 1
    BEGIN
        IF @debug = 1
        BEGIN
            RAISERROR('Note: Operating in dedupe_only mode. Unused indexes were considered for deduplication only, not for removal.', 0, 1) WITH NOWAIT;
        END;
    END;

    /* Display detailed reports for computed columns with UDFs */
    IF EXISTS
    (
        SELECT
            1/0
        FROM #computed_columns_analysis  AS cca
        WHERE cca.contains_udf = 1
    )
    BEGIN
        SELECT
            finding_type = 'COMPUTED COLUMNS WITH UDF REFERENCES',
            cca.database_name,
            cca.schema_name,
            cca.table_name,
            cca.column_name,
            cca.definition,
            recommendation = 'Consider replacing UDF with inline logic to improve performance'
        FROM #computed_columns_analysis AS cca
        WHERE cca.contains_udf = 1
        ORDER BY
            cca.database_name,
            cca.schema_name,
            cca.table_name,
            cca.column_name;
    END;

    /* Display detailed reports for check constraints with UDFs */
    IF EXISTS
    (
        SELECT
            1/0
        FROM #check_constraints_analysis AS cca
        WHERE cca.contains_udf = 1
    )
    BEGIN
        SELECT
            finding_type = 'CHECK CONSTRAINTS WITH UDF REFERENCES',
            cca.database_name,
            cca.schema_name,
            cca.table_name,
            cca.constraint_name,
            cca.definition,
            recommendation = 'Consider replacing UDF with inline logic to improve performance'
        FROM #check_constraints_analysis AS cca
        WHERE cca.contains_udf = 1
        ORDER BY
            cca.database_name,
            cca.schema_name,
            cca.table_name,
            cca.constraint_name;
    END;

    /* Display detailed reports for filtered indexes that need column optimization */
    IF EXISTS
    (
        SELECT
            1/0
        FROM #filtered_index_columns_analysis AS fica
        WHERE fica.should_include_filter_columns = 1
    )
    BEGIN
        SELECT
            finding_type = 'FILTERED INDEXES NEEDING INCLUDED COLUMNS',
            fica.database_name,
            fica.schema_name,
            fica.table_name,
            fica.index_name,
            fica.filter_definition,
            ia.original_index_definition,
            fica.missing_included_columns,
            /* Built inside the database loop, for the reason given there */
            fica.create_index_script,
            recommendation = 'Add filter columns to INCLUDE list to improve performance and avoid key lookups'
        FROM #filtered_index_columns_analysis AS fica
        JOIN #index_analysis AS ia
          ON  ia.database_id = fica.database_id
          AND ia.schema_id = fica.schema_id
          AND ia.object_id = fica.object_id
          AND ia.index_id = fica.index_id
        WHERE fica.should_include_filter_columns = 1
        ORDER BY
            fica.database_name,
            fica.schema_name,
            fica.table_name,
            fica.index_name;
    END;

    /* Check for databases that were processed but had no objects to analyze */
    IF EXISTS
    (
        SELECT
            1/0
        FROM #databases AS d
        WHERE NOT EXISTS
        (
            SELECT
                1/0
            FROM #index_reporting_stats AS irs
            WHERE irs.database_name = d.database_name
        )
    )
    BEGIN
        WITH
            empty_databases AS
        (
            SELECT
                database_name,
                memory_optimized_object
            FROM #databases AS d
            WHERE NOT EXISTS
            (
                SELECT
                    1/0
                FROM #index_reporting_stats AS irs
                WHERE irs.database_name = d.database_name
            )
        )
        SELECT
            finding_type = 'DATABASES WITH NO QUALIFYING OBJECTS',
            database_name = d.database_name + N' - Nothing Found',
            recommendation =
                CASE
                    WHEN d.memory_optimized_object = 1
                    THEN 'Memory-optimized tables are not analyzed'
                    ELSE 'Database was processed but no objects met the analysis criteria'
                END
        FROM empty_databases AS d
        ORDER BY
            database_name
        OPTION(RECOMPILE);
    END;

END TRY
BEGIN CATCH
    IF @@TRANCOUNT > 0
    BEGIN
        ROLLBACK;
    END;

    THROW;
END CATCH;
END; /*Final End*/
GO
