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
Copyright 2027 Darling Data, LLC
https://www.erikdarling.com/

For usage and licensing details, run:
EXECUTE dbo.sp_QueryStoreCleanup
    @help = 1;

For working through errors:
EXECUTE dbo.sp_QueryStoreCleanup
    @debug = 1;

For support, head over to GitHub:
https://code.erikdarling.com
*/

IF OBJECT_ID(N'dbo.sp_QueryStoreCleanup', N'P') IS NULL
BEGIN
    EXECUTE (N'CREATE PROCEDURE dbo.sp_QueryStoreCleanup AS RETURN 138;');
END;
GO

ALTER PROCEDURE
    dbo.sp_QueryStoreCleanup
(
    @database_name sysname = NULL,               /*database to clean; NULL = current database*/
    @cleanup_targets varchar(100) = 'all',       /*what to target: all, system, maintenance, custom, none*/
    @custom_query_filter nvarchar(1024) = NULL,  /*custom LIKE pattern when using custom target*/
    @dedupe_by varchar(50) = 'all',              /*deduplication strategy: all, query_hash, plan_hash, none*/
    @min_age_days integer = NULL,                /*only remove queries not executed in this many days*/
    @report_only bit = 0,                        /*1 = report what would be removed without removing*/
    @sort_direction varchar(10) = 'ASC',         /*removal order by query_id: ASC or DESC*/
    @compact_tables bit = 0,                     /*1 = afterwards, DBCC INDEXDEFRAG each Query Store internal table index*/
    @debug bit = 0,                              /*prints dynamic sql and diagnostics*/
    @help bit = 0,                               /*prints help information*/
    @version varchar(30) = NULL OUTPUT,          /*OUTPUT; for support*/
    @version_date datetime = NULL OUTPUT         /*OUTPUT; for support*/
)
WITH RECOMPILE
AS
BEGIN
    SET STATISTICS XML OFF;
    SET NOCOUNT ON;
    SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

    /*
    A caller's settings must not cut the removal list (ROWCOUNT), stop the
    compaction with Msg 8115 (NUMERIC_ROUNDABORT), or leave a transaction
    open that undoes the removal (IMPLICIT_TRANSACTIONS). A procedure puts
    the caller's settings back when it returns.
    */
    SET ROWCOUNT 0;
    SET NUMERIC_ROUNDABORT OFF;
    SET IMPLICIT_TRANSACTIONS OFF;

    SELECT
        @version = '2.0',
        @version_date = '20270101';

    /*
    Help section
    */
    IF @help = 1
    BEGIN
        /*
        Introduction
        */
        SELECT
            introduction =
                'hi, i''m sp_QueryStoreCleanup!' UNION ALL
        SELECT  'i clean up duplicate and noisy queries from query store' UNION ALL
        SELECT  'you can find me at https://code.erikdarling.com' UNION ALL
        SELECT  '' UNION ALL
        SELECT  'for support, head over to github:' UNION ALL
        SELECT  'https://code.erikdarling.com';

        /*
        Parameter descriptions
        */
        SELECT
            parameter_name =
                ap.name,
            data_type =
                t.name,
            description =
                CASE
                    ap.name
                    WHEN N'@database_name'
                    THEN 'the database to clean query store in. the default is the current database, but with a three-part call (tools.dbo.sp_QueryStoreCleanup) that is the database that holds the procedure, so it is best to pass this'
                    WHEN N'@cleanup_targets'
                    THEN 'what to target: all, system, maintenance (or maint), custom, none. an unknown item raises an error, and so does all or none together with other items. system matches FROM sys. and FROM [sys]., with any spaces, tabs or line breaks after FROM. maintenance looks at the start of the text, so a statement with a comment between its first words is not matched, except create index. query store drops a comment in front of a statement'
                    WHEN N'@custom_query_filter'
                    THEN 'custom LIKE pattern for query text filtering; also applied when @cleanup_targets = all. slower than the built-in targets'
                    WHEN N'@dedupe_by'
                    THEN 'deduplication strategy: all, query_hash, plan_hash, none. note: hash dedup removes ALL copies of duplicated hashes, not all-but-one. with a text filter, it only removes copies that match the filter. the variant queries of one parameter sensitive or optional parameter query count as one query. a query with a forced plan or a hint is never removed, protects its whole family of variants, and does not count as a copy. a parameter sensitive parent with no variants left is removed when another query shares its query_hash, but does not make that query a copy'
                    WHEN N'@min_age_days'
                    THEN 'only remove queries whose last execution is older than this many days; NULL = no age filter. the query and its plans are all checked. a compile counts as a run. one variant that is too new when the list is built keeps its whole family. a query that runs again during a removal is skipped. a value above 36500 counts as 36500'
                    WHEN N'@report_only'
                    THEN 'report what would be removed without removing: one summary row, then one row per query_hash, biggest first. @debug = 1 also lists every query_id. NULL is treated as 1, never as remove. a report also runs on a read-only database, a readable secondary or a READ_ONLY Query Store, and says when a removal would be refused. a removal also runs when Query Store went READ_ONLY on its own because it is full or low on memory, but not when OPERATION_MODE was set to READ_ONLY, or the database is read-only or a secondary. removing queries (@report_only = 0) needs ALTER permission on the database; the procedure checks once and stops with one error if the caller lacks it'
                    WHEN N'@sort_direction'
                    THEN 'removal order by query_id. to split a long removal, run two sessions at once, one ASC and one DESC. each skips queries the other already removed'
                    WHEN N'@compact_tables'
                    THEN 'afterwards, compact every Query Store internal table index with DBCC INDEXDEFRAG, to give back the pages removed queries leave part empty. online and cancellable, but logged, so an AG ships it to secondaries. with @cleanup_targets = none and @dedupe_by = none it only compacts, and when OPERATION_MODE was set to READ_ONLY it compacts without removing. compacting needs sysadmin, db_owner or db_ddladmin in the database, and cannot run in a transaction or on a read-only database or secondary'
                    WHEN N'@debug'
                    THEN 'prints dynamic sql and diagnostics'
                    WHEN N'@help'
                    THEN 'prints this help information'
                    WHEN N'@version'
                    THEN 'OUTPUT; for support'
                    WHEN N'@version_date'
                    THEN 'OUTPUT; for support'
                END,
            valid_inputs =
                CASE
                    ap.name
                    WHEN N'@database_name'
                    THEN 'a database name with query store enabled'
                    WHEN N'@cleanup_targets'
                    THEN 'all or none alone, or a comma-separated list of system, maintenance (or maint), custom'
                    WHEN N'@custom_query_filter'
                    THEN 'any valid LIKE pattern, e.g. N''%some_text%'''
                    WHEN N'@dedupe_by'
                    THEN 'all, query_hash, plan_hash, none'
                    WHEN N'@min_age_days'
                    THEN 'any positive integer, e.g. 7, 30, 90'
                    WHEN N'@report_only'
                    THEN '0 or 1; NULL is treated as 1'
                    WHEN N'@sort_direction'
                    THEN 'ASC, DESC'
                    WHEN N'@compact_tables'
                    THEN '0 or 1; NULL is treated as 0'
                    WHEN N'@debug'
                    THEN '0 or 1'
                    WHEN N'@help'
                    THEN '0 or 1'
                    WHEN N'@version'
                    THEN 'none; OUTPUT'
                    WHEN N'@version_date'
                    THEN 'none; OUTPUT'
                END,
            defaults =
                CASE
                    ap.name
                    WHEN N'@database_name'
                    THEN 'NULL; current database name if NULL'
                    WHEN N'@cleanup_targets'
                    THEN 'all'
                    WHEN N'@custom_query_filter'
                    THEN 'NULL'
                    WHEN N'@dedupe_by'
                    THEN 'all'
                    WHEN N'@min_age_days'
                    THEN 'NULL; no age filter'
                    WHEN N'@report_only'
                    THEN '0'
                    WHEN N'@sort_direction'
                    THEN 'ASC'
                    WHEN N'@compact_tables'
                    THEN '0'
                    WHEN N'@debug'
                    THEN '0'
                    WHEN N'@help'
                    THEN '0'
                    WHEN N'@version'
                    THEN 'none; OUTPUT'
                    WHEN N'@version_date'
                    THEN 'none; OUTPUT'
                END
        FROM sys.all_parameters AS ap
        JOIN sys.all_objects AS o
          ON ap.object_id = o.object_id
        JOIN sys.types AS t
          ON  ap.system_type_id = t.system_type_id
          AND ap.user_type_id = t.user_type_id
        WHERE o.name = N'sp_QueryStoreCleanup'
        ORDER BY
            ap.parameter_id
        OPTION(MAXDOP 1, RECOMPILE);

        /*
        Example usage
        */
        SELECT
            example =
                '/* default: clean all known noise from current database */' UNION ALL
        SELECT  'EXECUTE dbo.sp_QueryStoreCleanup;' UNION ALL
        SELECT  '' UNION ALL
        SELECT  '/* target a specific database */' UNION ALL
        SELECT  'EXECUTE dbo.sp_QueryStoreCleanup @database_name = N''YourDatabase'';' UNION ALL
        SELECT  '' UNION ALL
        SELECT  '/* report only mode */' UNION ALL
        SELECT  'EXECUTE dbo.sp_QueryStoreCleanup @database_name = N''YourDatabase'', @report_only = 1;' UNION ALL
        SELECT  '' UNION ALL
        SELECT  '/* clean only system DMV queries */' UNION ALL
        SELECT  'EXECUTE dbo.sp_QueryStoreCleanup @database_name = N''YourDatabase'', @cleanup_targets = ''system'';' UNION ALL
        SELECT  '' UNION ALL
        SELECT  '/* clean only maintenance noise (index rebuilds, stats updates, DBCC, etc.) */' UNION ALL
        SELECT  'EXECUTE dbo.sp_QueryStoreCleanup @database_name = N''YourDatabase'', @cleanup_targets = ''maintenance'';' UNION ALL
        SELECT  '' UNION ALL
        SELECT  '/* deduplicate all queries by query hash only, no text filtering */' UNION ALL
        SELECT  'EXECUTE dbo.sp_QueryStoreCleanup @database_name = N''YourDatabase'', @cleanup_targets = ''none'', @dedupe_by = ''query_hash'';' UNION ALL
        SELECT  '' UNION ALL
        SELECT  '/* custom text filter */' UNION ALL
        SELECT  'EXECUTE dbo.sp_QueryStoreCleanup @database_name = N''YourDatabase'', @cleanup_targets = ''custom'', @custom_query_filter = N''%my_noisy_query%'';' UNION ALL
        SELECT  '' UNION ALL
        SELECT  '/* combine targets */' UNION ALL
        SELECT  'EXECUTE dbo.sp_QueryStoreCleanup @database_name = N''YourDatabase'', @cleanup_targets = ''system,maint'';' UNION ALL
        SELECT  '' UNION ALL
        SELECT  '/* text-only removal, no deduplication required */' UNION ALL
        SELECT  'EXECUTE dbo.sp_QueryStoreCleanup @database_name = N''YourDatabase'', @cleanup_targets = ''system'', @dedupe_by = ''none'';' UNION ALL
        SELECT  '' UNION ALL
        SELECT  '/* only remove queries not executed in 30+ days */' UNION ALL
        SELECT  'EXECUTE dbo.sp_QueryStoreCleanup @database_name = N''YourDatabase'', @min_age_days = 30;' UNION ALL
        SELECT  '' UNION ALL
        SELECT  '/* split a long removal across two sessions: run both at the same time */' UNION ALL
        SELECT  'EXECUTE dbo.sp_QueryStoreCleanup @database_name = N''YourDatabase'', @cleanup_targets = ''custom'', @custom_query_filter = N''%my_noisy_query%'', @dedupe_by = ''none'', @sort_direction = ''ASC'';' UNION ALL
        SELECT  'EXECUTE dbo.sp_QueryStoreCleanup @database_name = N''YourDatabase'', @cleanup_targets = ''custom'', @custom_query_filter = N''%my_noisy_query%'', @dedupe_by = ''none'', @sort_direction = ''DESC'';' UNION ALL
        SELECT  '' UNION ALL
        SELECT  '/* emergency flush: remove all noise older than 7 days */' UNION ALL
        SELECT  'EXECUTE dbo.sp_QueryStoreCleanup @database_name = N''YourDatabase'', @dedupe_by = ''none'', @min_age_days = 7;' UNION ALL
        SELECT  '' UNION ALL
        SELECT  '/* compact Query Store''s internal tables after a big removal, without removing anything */' UNION ALL
        SELECT  'EXECUTE dbo.sp_QueryStoreCleanup @database_name = N''YourDatabase'', @cleanup_targets = ''none'', @dedupe_by = ''none'', @compact_tables = 1;';

        /*
        MIT License
        */
        RAISERROR('
MIT License

Copyright 2027 Darling Data, LLC
https://www.erikdarling.com/

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
', 0, 1) WITH NOWAIT;

        RETURN;
    END; /*End help section*/

    /*
    Variable declarations
    */
    DECLARE
        @sql nvarchar(max) = N'',
        @database_name_quoted nvarchar(258) = N'',
        @actual_state integer = NULL,
        @desired_state integer = NULL,
        @readonly_reason integer = NULL,
        @readonly_text nvarchar(200) = N'',
        @is_secondary bit = 0,
        @not_writable bit = 0,
        @can_compact bit = 0,
        @sp_executesql nvarchar(400) = N'',
        @compact_failed bigint = 0,
        @compact_indexes bigint = 0,
        @compact_failed_text nvarchar(100) = N'',
        @has_query_store_hints bit = 0,
        @include_system bit = 0,
        @include_maintenance bit = 0,
        @include_custom bit = 0,
        @no_text_filter bit = 0,
        @target_list varchar(101) = '',
        @target varchar(100) = '',
        @target_count integer = 0,
        @alone_target varchar(4) = NULL,
        @state_name nvarchar(30) = N'',
        @dedupe_query_hash bit = 0,
        @dedupe_plan_hash bit = 0,
        @no_dedupe bit = 0,
        @text_filter nvarchar(max) = N'',
        @dedupe_candidates nvarchar(max) = N'',
        @query_identity nvarchar(100) = N'qsq.query_id',
        @variant_join nvarchar(max) = N'',
        @dedupe_join_hint nvarchar(20) = N'',
        @removal_filters nvarchar(max) = N'',
        @age_cutoff datetime = NULL,
        @list_started datetimeoffset(7) = NULL,
        @text_target_count bigint = 0,
        @query_hash_dupe_count bigint = 0,
        @plan_hash_dupe_count bigint = 0,
        @empty_parent_count bigint = 0,
        @member_filters nvarchar(max) = N'',
        @removal_count bigint = 0,
        @remove_sql nvarchar(max) = N'',
        @error_message nvarchar(4000) = N'',
        @c CURSOR,
        @query_id bigint,
        @current bigint = 0,
        @removed bigint = 0,
        @skipped bigint = 0,
        @was_removed tinyint = 0,
        @is_parent bit = 0,
        @has_query_variants bit = 0,
        @has_forcing_locations bit = 0,
        @initial_compile_start_time datetimeoffset(7),
        @parent_query_id bigint,
        @dispatcher_plan_id bigint,
        @variant_parents_kept bigint = 0,
        @variant_waits bigint = 0,
        @variants_removed bit = 0,
        @compact_cursor CURSOR,
        @compact_object_id integer,
        @compact_index_id integer,
        @compact_table_name sysname,
        @compact_sql nvarchar(400) = N'',
        @compact_started datetime2(7),
        @compact_saved_mb decimal(18,1) = 0,
        @compact_saved_text nvarchar(30) = N'',
        @failed bigint = 0,
        @query_store_queries bigint = 0,
        @database_id integer = NULL,
        @search_text nvarchar(200) = N'',
        @squeeze_open nvarchar(200) = N'',
        @squeeze_close nvarchar(400) = N'',
        @white_space nvarchar(100) = N'',
        @pattern_open nvarchar(10) = N'',
        @pattern_close nvarchar(100) = N'';

    /*
    Default database to current
    */
    IF @database_name IS NULL
    BEGIN
        SELECT
            @database_name = DB_NAME();
    END;

    /*
    Validate database exists
    */
    IF DB_ID(@database_name) IS NULL
    BEGIN
        RAISERROR('Database %s does not exist.', 16, 1, @database_name) WITH NOWAIT;
        RETURN;
    END;

    SELECT
        @database_name_quoted = QUOTENAME(@database_name),
        @database_id = DB_ID(@database_name);

    /*
    Check Query Store is enabled
    */
    SELECT
        @sql = N'
SELECT
    @actual_state = dqso.actual_state,
    @desired_state = dqso.desired_state,
    @readonly_reason = dqso.readonly_reason
FROM ' + @database_name_quoted + N'.sys.database_query_store_options AS dqso
OPTION(RECOMPILE);';

    IF @debug = 1
    BEGIN
        RAISERROR('/* Query Store check */', 0, 1) WITH NOWAIT;
        PRINT @sql;
    END;

    EXECUTE sys.sp_executesql
        @sql,
        N'@actual_state integer OUTPUT, @desired_state integer OUTPUT, @readonly_reason integer OUTPUT',
        @actual_state OUTPUT,
        @desired_state OUTPUT,
        @readonly_reason OUTPUT;

    IF @actual_state IS NULL
    OR @actual_state = 0
    BEGIN
        RAISERROR('Query Store is not enabled for database %s.', 16, 1, @database_name) WITH NOWAIT;
        RETURN;
    END;

    /*
    A NULL @compact_tables never means compact: it means off, the way a NULL
    @report_only means report. Left NULL, it would skip the refusals below
    and the "would remove every query" check, then do nothing.
    Only 1 reports, and every other branch removes or compacts, so a NULL
    @report_only would remove queries. A NULL never means remove.
    */
    SELECT
        @compact_tables = ISNULL(@compact_tables, 0),
        @report_only = ISNULL(@report_only, 1);

    IF @actual_state = 3
    BEGIN
        RAISERROR('Query Store is in ERROR state for database %s. Cleanup cannot run until Query Store is recovered (see sys.database_query_store_options.readonly_reason).', 16, 1, @database_name) WITH NOWAIT;
        RETURN;
    END;

    /*
    sp_query_store_remove_query and DBCC INDEXDEFRAG both write to the
    database, so neither works when the database is not writable: a read-only
    database, a snapshot or a secondary replica. A report writes nothing.

    A writable database can still have a READ_ONLY Query Store:
    - desired_state 1: somebody set OPERATION_MODE = READ_ONLY on purpose.
      Removal is refused. @compact_tables = 1 only compacts.
    - desired_state 2: Query Store stopped writing on its own (full, or low
      on memory). sp_query_store_remove_query still works, and this is where
      a cleanup is needed most, so it runs.
    */
    SELECT
        @state_name =
            CASE
                @actual_state
                WHEN 1
                THEN N'READ_ONLY'
                WHEN 2
                THEN N'READ_WRITE'
                WHEN 4
                THEN N'READ_CAPTURE_SECONDARY'
                ELSE CONVERT(nvarchar(11), @actual_state)
            END,
        @is_secondary =
            CASE
                WHEN @actual_state = 4
                OR   @readonly_reason & 8 = 8
                THEN 1
                ELSE 0
            END;

    SELECT
        @not_writable =
            CASE
                WHEN @is_secondary = 1
                OR   @readonly_reason & 1 = 1
                OR   CONVERT(nvarchar(20), DATABASEPROPERTYEX(@database_name, 'Updateability')) = N'READ_ONLY'
                THEN 1
                ELSE 0
            END;

    IF  @report_only = 0
    AND @not_writable = 1
    AND @is_secondary = 1
    BEGIN
        RAISERROR('Database %s is a secondary replica (Query Store state %s), so queries cannot be removed and tables cannot be compacted here. Run the cleanup on the primary. @report_only = 1 still reports.', 16, 1, @database_name, @state_name) WITH NOWAIT;
        RETURN;
    END;

    IF  @report_only = 0
    AND @not_writable = 1
    BEGIN
        RAISERROR('Database %s is read-only (Query Store state %s), so queries cannot be removed and tables cannot be compacted. Make the database writable first. @report_only = 1 still reports.', 16, 1, @database_name, @state_name) WITH NOWAIT;
        RETURN;
    END;

    IF  @report_only = 1
    AND @not_writable = 1
    BEGIN
        IF @is_secondary = 1
        BEGIN
            RAISERROR('Database %s is a secondary replica (Query Store state %s). This is a report only: a removal would be refused here, and so would a compaction. Run the cleanup on the primary.', 0, 1, @database_name, @state_name) WITH NOWAIT;
        END;
        ELSE
        BEGIN
            RAISERROR('Database %s is read-only (Query Store state %s). This is a report only: a removal would be refused, and so would a compaction.', 0, 1, @database_name, @state_name) WITH NOWAIT;
        END;
    END;

    IF  @not_writable = 0
    AND @actual_state = 1
    AND @desired_state = 1
    AND @compact_tables = 0
    BEGIN
        IF @report_only = 0
        BEGIN
            RAISERROR('Query Store is in READ_ONLY state for database %s because it was set to READ_ONLY on purpose (OPERATION_MODE = READ_ONLY), so nothing is removed. Set it to READ_WRITE first, use @report_only = 1 to report, or use @compact_tables = 1 to compact only.', 16, 1, @database_name) WITH NOWAIT;
            RETURN;
        END;

        RAISERROR('Query Store is in READ_ONLY state for database %s because it was set to READ_ONLY on purpose. This is a report only: a removal would be refused in this state.', 0, 1, @database_name) WITH NOWAIT;
    END;

    IF  @not_writable = 0
    AND @actual_state = 1
    AND @desired_state = 2
    BEGIN
        SELECT
            @readonly_text =
                CASE
                    WHEN @readonly_reason & 65536 = 65536
                    THEN N'it reached MAX_STORAGE_SIZE_MB'
                    WHEN @readonly_reason & 131072 = 131072
                    THEN N'it reached the limit on the number of statements'
                    WHEN @readonly_reason & 262144 = 262144
                    THEN N'it reached the limit on in-memory items'
                    WHEN @readonly_reason & 524288 = 524288
                    THEN N'the database reached its size limit'
                    ELSE N'of readonly_reason ' + CONVERT(nvarchar(11), @readonly_reason)
                END;

        RAISERROR('Query Store is READ_ONLY for database %s because %s. Queries can still be removed, and it does not go back to READ_WRITE before there is room.', 0, 1, @database_name, @readonly_text) WITH NOWAIT;
    END;

    /*
    sys.query_store_query_hints is SQL Server 2022+ only (same probe pattern
    sp_QuickieStore uses for its 2022-era catalog views). A query with a
    forced hint gets the same removal protection as a query with a forced
    plan, but only where the view exists to check.
    */
    IF EXISTS
    (
        SELECT
            1/0
        FROM sys.all_objects AS ao
        WHERE ao.name = N'query_store_query_hints'
    )
    BEGIN
        SELECT
            @has_query_store_hints = 1;
    END;

    /*
    sys.query_store_query_variant is SQL Server 2022+ only. A parameter
    sensitive plan (PSP) parent query cannot be removed while any of its
    variant queries remain (Msg 12465), so parents need special handling.
    */
    IF EXISTS
    (
        SELECT
            1/0
        FROM sys.all_objects AS ao
        WHERE ao.name = N'query_store_query_variant'
    )
    BEGIN
        SELECT
            @has_query_variants = 1;
    END;

    /*
    Parse @cleanup_targets
    One item at a time: STRING_SPLIT needs compatibility level 130.
    Blank items are ignored.
    */
    SELECT
        @cleanup_targets = LOWER(LTRIM(RTRIM(@cleanup_targets)) COLLATE Latin1_General_100_CI_AS);

    SELECT
        @target_list = @cleanup_targets + ',';

    WHILE CHARINDEX(',', @target_list) > 0
    BEGIN
        SELECT
            @target = LTRIM(RTRIM(LEFT(@target_list, CHARINDEX(',', @target_list) - 1)));

        SELECT
            @target_list = SUBSTRING(@target_list, CHARINDEX(',', @target_list) + 1, 101);

        IF @target = ''
        BEGIN
            CONTINUE;
        END;

        SELECT
            @target_count += 1;

        IF @target = 'system'
        BEGIN
            SELECT
                @include_system = 1;
        END;
        ELSE IF @target IN ('maintenance', 'maint')
        BEGIN
            SELECT
                @include_maintenance = 1;
        END;
        ELSE IF @target = 'custom'
        BEGIN
            SELECT
                @include_custom = 1;
        END;
        ELSE IF @target IN ('all', 'none')
        BEGIN
            SELECT
                @alone_target = @target;
        END;
        ELSE
        BEGIN
            RAISERROR('Unknown item in @cleanup_targets: ''%s''. Use all, system, maintenance (or maint), custom, or none.', 16, 1, @target) WITH NOWAIT;
            RETURN;
        END;
    END;

    IF  @alone_target IS NOT NULL
    AND @target_count > 1
    BEGIN
        RAISERROR('The @cleanup_targets item ''%s'' cannot be combined with other items.', 16, 1, @alone_target) WITH NOWAIT;
        RETURN;
    END;

    IF @alone_target = 'all'
    BEGIN
        SELECT
            @include_system = 1,
            @include_maintenance = 1;

        IF @custom_query_filter IS NOT NULL
        BEGIN
            SELECT
                @include_custom = 1;
        END;
    END;
    ELSE IF @alone_target = 'none'
    BEGIN
        SELECT
            @no_text_filter = 1;
    END;

    /*
    Validate custom filter
    */
    IF  @include_custom = 1
    AND @custom_query_filter IS NULL
    BEGIN
        RAISERROR('@custom_query_filter is required when @cleanup_targets includes ''custom''.', 16, 1) WITH NOWAIT;
        RETURN;
    END;

    /*
    Validate at least one target is set
    */
    IF  @no_text_filter = 0
    AND @include_system = 0
    AND @include_maintenance = 0
    AND @include_custom = 0
    BEGIN
        RAISERROR('No valid cleanup targets specified. Use all, system, maintenance, custom, or none.', 16, 1) WITH NOWAIT;
        RETURN;
    END;

    IF  @custom_query_filter IS NOT NULL
    AND @include_custom = 0
    BEGIN
        RAISERROR('@custom_query_filter is not used: @cleanup_targets = ''%s'' does not include custom.', 0, 1, @cleanup_targets) WITH NOWAIT;
    END;

    /*
    Parse @dedupe_by
    */
    SELECT
        @dedupe_by = LOWER(LTRIM(RTRIM(@dedupe_by)) COLLATE Latin1_General_100_CI_AS);

    IF @dedupe_by = 'all'
    BEGIN
        SELECT
            @dedupe_query_hash = 1,
            @dedupe_plan_hash = 1;
    END;
    ELSE IF @dedupe_by = 'query_hash'
    BEGIN
        SELECT
            @dedupe_query_hash = 1;
    END;
    ELSE IF @dedupe_by = 'plan_hash'
    BEGIN
        SELECT
            @dedupe_plan_hash = 1;
    END;
    ELSE IF @dedupe_by = 'none'
    BEGIN
        SELECT
            @no_dedupe = 1;
    END;
    ELSE
    BEGIN
        RAISERROR('@dedupe_by must be all, query_hash, plan_hash, or none. You passed: %s', 16, 1, @dedupe_by) WITH NOWAIT;
        RETURN;
    END;

    /*
    Validate that @cleanup_targets and @dedupe_by aren't both none
    That would remove every query in query store
    */
    IF  @no_text_filter = 1
    AND @no_dedupe = 1
    AND @compact_tables = 0
    BEGIN
        RAISERROR('@cleanup_targets = ''none'' and @dedupe_by = ''none'' would remove every query in query store. That''s probably not what you want.', 16, 1) WITH NOWAIT;
        RETURN;
    END;

    /*
    Validate @min_age_days
    A negative value would push @age_cutoff into the future, which would
    silently disable the age filter instead of erroring, since nothing
    has a last_execution_time in the future.
    */
    IF @min_age_days <= 0
    BEGIN
        RAISERROR('@min_age_days must be a positive integer. You passed: %d', 16, 1, @min_age_days) WITH NOWAIT;
        RETURN;
    END;

    /*
    Nothing in Query Store is older than 2015, so a longer age limit means
    the same as 36500 days. It also keeps the cutoff inside the datetime
    range: an overflow leaves it NULL, which turns the age filter off.
    */
    IF @min_age_days > 36500
    BEGIN
        SELECT
            @min_age_days = 36500;
    END;

    SELECT
        @age_cutoff = DATEADD(DAY, -@min_age_days, GETUTCDATE());

    /*
    Validate @sort_direction
    */
    SELECT
        @sort_direction = UPPER(LTRIM(RTRIM(ISNULL(@sort_direction, 'ASC'))) COLLATE Latin1_General_100_CI_AS);

    IF @sort_direction NOT IN ('ASC', 'DESC')
    BEGIN
        RAISERROR('@sort_direction must be ASC or DESC. You passed: %s', 16, 1, @sort_direction) WITH NOWAIT;
        RETURN;
    END;

    /*
    Removing a query or compacting a table needs ALTER on the database. Check
    once here, so a caller who can only read Query Store gets one clear error
    instead of one "not removed" line per query. HAS_PERMS_BY_NAME parses the
    database name as a multi-part name, so it gets the quoted form: a plain
    name with a dot in it returns 0 even for a database owner.
    */
    IF  @report_only = 0
    AND HAS_PERMS_BY_NAME(@database_name_quoted, N'DATABASE', N'ALTER') <> 1
    BEGIN
        RAISERROR('Removing queries or compacting tables needs ALTER permission on database %s. Run it as a user with ALTER on that database, or use @report_only = 1.', 16, 1, @database_name) WITH NOWAIT;
        RETURN;
    END;

    /*
    DBCC INDEXDEFRAG needs more than ALTER on the database: sysadmin, or
    db_owner or db_ddladmin in that database. Without it every index fails
    after the removal is done, so check first, in the target database.
    */
    IF  @report_only = 0
    AND @compact_tables = 1
    BEGIN
        SELECT
            @sp_executesql = @database_name_quoted + N'.sys.sp_executesql',
            @sql = N'
SELECT
    @can_compact =
        CASE
            WHEN IS_SRVROLEMEMBER(N''sysadmin'') = 1
            OR   IS_ROLEMEMBER(N''db_owner'') = 1
            OR   IS_ROLEMEMBER(N''db_ddladmin'') = 1
            THEN 1
            ELSE 0
        END;';

        IF @debug = 1
        BEGIN
            RAISERROR('/* Compaction rights check */', 0, 1) WITH NOWAIT;
            PRINT @sql;
        END;

        EXECUTE @sp_executesql
            @sql,
            N'@can_compact bit OUTPUT',
            @can_compact OUTPUT;

        IF @can_compact = 0
        BEGIN
            RAISERROR('@compact_tables = 1 needs sysadmin, or db_owner or db_ddladmin in database %s. Nothing was removed. Run it with one of those, or with @compact_tables = 0.', 16, 1, @database_name) WITH NOWAIT;
            RETURN;
        END;
    END;

    /*
    Compaction fails on every index inside a transaction. A removal works,
    but a rollback undoes it.
    */
    IF  @report_only = 0
    AND @@TRANCOUNT > 0
    BEGIN
        IF @compact_tables = 1
        BEGIN
            RAISERROR('@compact_tables = 1 cannot run in a transaction. Nothing was removed. Commit or roll back first.', 16, 1) WITH NOWAIT;
            RETURN;
        END;

        RAISERROR('Warning: there is an open transaction. A rollback brings the removed queries back.', 0, 1) WITH NOWAIT;
    END;

    /*
    Name the database, since the default depends on how the call was made
    */
    SELECT
        @database_name = DB_NAME(@database_id);

    IF @report_only = 1
    BEGIN
        RAISERROR('Reporting on database %s.', 0, 1, @database_name) WITH NOWAIT;
    END;
    ELSE
    BEGIN
        RAISERROR('Cleaning database %s.', 0, 1, @database_name) WITH NOWAIT;
    END;

    /*
    OPERATION_MODE = READ_ONLY with @compact_tables = 1:
    skip removal and only compact
    */
    IF  @not_writable = 0
    AND @actual_state = 1
    AND @desired_state = 1
    AND @compact_tables = 1
    BEGIN
        RAISERROR('Query Store is in READ_ONLY state for database %s because it was set to READ_ONLY on purpose, so no queries are removed. Compacting its internal tables only.', 0, 1, @database_name) WITH NOWAIT;
        GOTO compact_tables;
    END;

    /*
    A query that Query Store first sees after this is not on the list and is
    not counted: a new variant of a family that was already read, or a new
    query that reuses a query_id after Query Store is cleared
    */
    SELECT
        @list_started = SYSDATETIMEOFFSET();

    /*
    Create temp tables
    */
    CREATE TABLE
        #text_targets
    (
        query_text_id bigint NOT NULL PRIMARY KEY
    );

    CREATE TABLE
        #query_hash_dupes
    (
        query_hash binary(8) NOT NULL,
        total_queries bigint NOT NULL
    );

    /*
    PSP parents with only a dispatcher plan and no variants left
    */
    CREATE TABLE
        #empty_parents
    (
        query_id bigint NOT NULL PRIMARY KEY,
        query_hash binary(8) NOT NULL
    );

    CREATE TABLE
        #plan_hash_dupes
    (
        query_plan_hash binary(8) NOT NULL,
        total_queries bigint NOT NULL
    );

    CREATE TABLE
        #removals
    (
        query_id bigint NOT NULL PRIMARY KEY,
        is_parent bit NOT NULL DEFAULT 0,
        initial_compile_start_time datetimeoffset(7) NULL,
        parent_query_id bigint NULL,
        dispatcher_plan_id bigint NULL
    );

    CREATE TABLE
        #query_variants
    (
        parent_query_id bigint NOT NULL,
        query_variant_query_id bigint NOT NULL,
        dispatcher_plan_id bigint NOT NULL
    );

    CREATE TABLE
        #dispatcher_queries
    (
        query_id bigint NOT NULL
    );

    /*
    Queries that are never removed, and never counted as a copy
    */
    CREATE TABLE
        #protected_queries
    (
        query_id bigint NOT NULL PRIMARY KEY
    );

    /*
    Queries newer than the @min_age_days cutoff
    */
    CREATE TABLE
        #recent_queries
    (
        query_id bigint NOT NULL PRIMARY KEY
    );

    /*
    With @min_age_days, the plans of the queries on the removal list
    */
    CREATE TABLE
        #removal_plans
    (
        query_id bigint NOT NULL,
        plan_id bigint NOT NULL,
        PRIMARY KEY (query_id, plan_id)
    );

    /*
    PSP parents whose variants are all on the removal list
    */
    CREATE TABLE
        #emptied_parents
    (
        query_id bigint NOT NULL PRIMARY KEY
    );

    /*
    No cleanup targets and no deduplication, with @compact_tables = 1:
    skip removal and only compact
    */
    IF  @no_text_filter = 1
    AND @no_dedupe = 1
    BEGIN
        RAISERROR('No cleanup targets. Compacting Query Store internal tables only.', 0, 1) WITH NOWAIT;
        GOTO compact_tables;
    END;

    /*
    Step 1: Find text targets
    */
    IF @no_text_filter = 0
    BEGIN
        /*
        The built-in patterns search under a binary collation, which is several
        times cheaper than a linguistic LIKE over query_sql_text. Both sides are
        upper-cased first, and the patterns are upper-cased under the column's
        collation, because a Turkish collation would turn i into a dotted
        capital I that the binary match can't find.

        The patterns for the start of a statement search its first 200
        characters, with tabs and line breaks turned into spaces and runs of
        spaces into one, so the spacing between the words doesn't matter.

        The system patterns take any spaces, tabs and line breaks after FROM.
        Squeezing a whole text is slow, so only a text that has sys. or sys] in
        it, and no match with one space, is squeezed, starting at the first FROM
        with two of them after it. A LIKE that starts with a set of characters
        is slow too, so the first test starts with a word.

        SQL Server itself puts (Dummy int) in front of an ALTER TABLE that adds
        a persisted computed column. An application's parameter list starts
        with (@, so that pattern can't match one.

        The custom filter is a plain LIKE on query_sql_text, so that it matches
        what the same LIKE shows: a binary compare gives ranges like [a-z]
        another meaning. The column is SQL_Latin1_General_CP1_CI_AS in every
        database, so it ignores case.
        */
        SELECT
            @search_text = N'UPPER(qsqt.query_sql_text) COLLATE Latin1_General_100_BIN2',
            @pattern_open = N'UPPER(',
            @pattern_close = N' COLLATE SQL_Latin1_General_CP1_CI_AS) COLLATE Latin1_General_100_BIN2',
            @squeeze_open = N'REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(',
            @squeeze_close = N', NCHAR(9), N'' ''), NCHAR(13), N'' ''), NCHAR(10), N'' ''), N'' '', NCHAR(1) + NCHAR(2)), NCHAR(2) + NCHAR(1), N''''), NCHAR(1) + NCHAR(2), N'' '')',
            @white_space = N' '' + NCHAR(9) + NCHAR(10) + NCHAR(13) + N''';

        /*
        Build text filter WHERE clause
        Each condition is prefixed with newline + "OR    " (7 chars)
        so we can STUFF off the leading OR and prepend WHERE
        */
        IF @include_system = 1
        BEGIN
            SELECT
                @text_filter += N'
OR    CASE
          WHEN st.search_text NOT LIKE N''%SYS[.\]]%'' ESCAPE N''\''
          THEN 0
          WHEN st.search_text LIKE N''%FROM[' + @white_space + N']SYS.%''
          THEN 1
          WHEN st.search_text LIKE N''%FROM[' + @white_space + N'][[]SYS].%''
          THEN 1
          WHEN st.search_text NOT LIKE N''%FROM[' + @white_space + N'][' + @white_space + N']%''
          THEN 0
          WHEN ' + @squeeze_open + N'REPLACE(SUBSTRING(st.search_text, PATINDEX(N''%FROM[' + @white_space + N'][' + @white_space + N']%'', st.search_text), 2147483647), N''[SYS].'', N''SYS.'')' + @squeeze_close + N' LIKE N''%FROM SYS.%''
          THEN 1
          ELSE 0
      END = 1';
        END;

        /*
        Maintenance patterns from sp_QuickieStore:
        index rebuilds, stats updates, DBCC, StatMan, maintenance plan params
        */
        IF @include_maintenance = 1
        BEGIN
            SELECT
                @text_filter += N'
OR    mt.start_text LIKE ' + @pattern_open + N'N''ALTER INDEX%''' + @pattern_close + N'
OR    mt.start_text LIKE ' + @pattern_open + N'N''ALTER TABLE%''' + @pattern_close + N'
OR    mt.start_text LIKE ' + @pattern_open + N'N''(Dummy int)ALTER TABLE%''' + @pattern_close + N'
OR    mt.start_text LIKE ' + @pattern_open + N'N''CREATE%INDEX%''' + @pattern_close + N'
OR    mt.start_text LIKE ' + @pattern_open + N'N''CREATE STATISTICS%''' + @pattern_close + N'
OR    mt.start_text LIKE ' + @pattern_open + N'N''UPDATE STATISTICS[-/ ["]%''' + @pattern_close + N'
OR    mt.start_text LIKE ' + @pattern_open + N'N''DBCC%''' + @pattern_close + N'
OR    st.search_text LIKE ' + @pattern_open + N'N''%SELECT StatMan%''' + @pattern_close + N'
OR    mt.start_text LIKE ' + @pattern_open + N'N''(@[_]msparam%''' + @pattern_close;
        END;

        IF @include_custom = 1
        BEGIN
            SELECT
                @text_filter += N'
OR    qsqt.query_sql_text LIKE @custom_query_filter';
        END;

        /*
        Remove leading newline + "OR    " (7 chars) and prepend WHERE
        */
        SELECT
            @text_filter = N'WHERE ' + STUFF(@text_filter, 1, 7, N'');

        SELECT
            @sql = N'
INSERT
    #text_targets
WITH
    (TABLOCK)
(
    query_text_id
)
SELECT
    qsqt.query_text_id
FROM ' + @database_name_quoted + N'.sys.query_store_query_text AS qsqt' +
        CASE
            WHEN @include_system = 1
            OR   @include_maintenance = 1
            THEN N'
CROSS APPLY
(
    SELECT
        search_text = ' + @search_text + N'
) AS st'
            ELSE N''
        END +
        CASE
            WHEN @include_maintenance = 1
            THEN N'
CROSS APPLY
(
    SELECT
        start_text = ' + @squeeze_open + N'UPPER(CONVERT(nvarchar(200), qsqt.query_sql_text)) COLLATE Latin1_General_100_BIN2' + @squeeze_close + N'
) AS mt'
            ELSE N''
        END + N'
' + @text_filter + N'
OPTION(RECOMPILE);';

        IF @debug = 1
        BEGIN
            RAISERROR('/* Step 1: Find text targets */', 0, 1) WITH NOWAIT;
            PRINT @sql;
        END;

        EXECUTE sys.sp_executesql
            @sql,
            N'@custom_query_filter nvarchar(1024)',
            @custom_query_filter;

        SELECT
            @text_target_count = ROWCOUNT_BIG();

        RAISERROR('Found %I64d query texts matching cleanup targets', 0, 1, @text_target_count) WITH NOWAIT;

        IF @debug = 1
        BEGIN
            SELECT
                tt.*
            FROM #text_targets AS tt;
        END;

        IF @text_target_count = 0
        BEGIN
            RAISERROR('No matching query texts found.', 0, 1) WITH NOWAIT;
            GOTO compact_tables;
        END;
    END;

    /*
    The variant queries of a parameter sensitive (or optional parameter) plan
    have their own query_id but are one query to the application: a family of
    the parent and its variants. Both dedupe steps count the parent's query_id
    in place of a variant's. Hashes that only one family shares are not
    duplicates, and a family is protected or too new as a whole.
    */
    IF @has_query_variants = 1
    BEGIN
        SELECT
            @sql = N'
INSERT
    #query_variants
WITH
    (TABLOCK)
(
    parent_query_id,
    query_variant_query_id,
    dispatcher_plan_id
)
SELECT
    qsqv.parent_query_id,
    qsqv.query_variant_query_id,
    qsqv.dispatcher_plan_id
FROM ' + @database_name_quoted + N'.sys.query_store_query_variant AS qsqv
OPTION(RECOMPILE);';

        IF @debug = 1
        BEGIN
            RAISERROR('/* PSP and optional parameter families */', 0, 1) WITH NOWAIT;
            PRINT @sql;
        END;

        EXECUTE sys.sp_executesql
            @sql;

        SELECT
            @query_identity = N'ISNULL(qv.parent_query_id, qsq.query_id)',
            @variant_join = N'
LEFT JOIN #query_variants AS qv
  ON qv.query_variant_query_id = qsq.query_id',
            @dedupe_join_hint = N', HASH JOIN';
    END;

    /*
    One list of protected queries, for both dedupe steps and the removal list:
    a forced plan, a Query Store hint, or a plan forced for a replica group
    (SQL Server 2022 and up, where is_forced_plan stays 0 for a secondary).
    */
    IF EXISTS
    (
        SELECT
            1/0
        FROM sys.all_objects AS ao
        WHERE ao.name = N'query_store_plan_forcing_locations'
    )
    BEGIN
        SELECT
            @has_forcing_locations = 1;
    END;

    SELECT
        @sql = N'
INSERT
    #protected_queries
WITH
    (TABLOCK)
(
    query_id
)
SELECT
    qsp.query_id
FROM ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
WHERE qsp.is_forced_plan = 1' +
        CASE
            WHEN @has_query_store_hints = 1
            THEN N'

UNION

SELECT
    qsqh.query_id
FROM ' + @database_name_quoted + N'.sys.query_store_query_hints AS qsqh'
            ELSE N''
        END +
        CASE
            WHEN @has_forcing_locations = 1
            THEN N'

UNION

SELECT
    pfl.query_id
FROM ' + @database_name_quoted + N'.sys.query_store_plan_forcing_locations AS pfl'
            ELSE N''
        END + N'
OPTION(RECOMPILE);';

    IF @debug = 1
    BEGIN
        RAISERROR('/* Protected queries */', 0, 1) WITH NOWAIT;
        PRINT @sql;
    END;

    EXECUTE sys.sp_executesql
        @sql;

    /*
    A family stays whole: a protected variant protects its parent,
    and a protected parent protects all of its variants
    */
    INSERT
        #protected_queries
    WITH
        (TABLOCK)
    (
        query_id
    )
    SELECT DISTINCT
        qv.parent_query_id
    FROM #query_variants AS qv
    WHERE EXISTS
          (
              SELECT
                  1/0
              FROM #protected_queries AS pq
              WHERE pq.query_id = qv.query_variant_query_id
          )
    AND   NOT EXISTS
          (
              SELECT
                  1/0
              FROM #protected_queries AS pq
              WHERE pq.query_id = qv.parent_query_id
          )
    OPTION(RECOMPILE);

    INSERT
        #protected_queries
    WITH
        (TABLOCK)
    (
        query_id
    )
    SELECT DISTINCT
        qv.query_variant_query_id
    FROM #query_variants AS qv
    WHERE EXISTS
          (
              SELECT
                  1/0
              FROM #protected_queries AS pq
              WHERE pq.query_id = qv.parent_query_id
          )
    AND   NOT EXISTS
          (
              SELECT
                  1/0
              FROM #protected_queries AS pq
              WHERE pq.query_id = qv.query_variant_query_id
          )
    OPTION(RECOMPILE);

    /*
    Step 2: Find query_hash duplicates
    */
    IF @dedupe_query_hash = 1
    BEGIN
        SELECT
            @sql = N'
INSERT
    #query_hash_dupes
WITH
    (TABLOCK)
(
    query_hash,
    total_queries
)
SELECT
    qsq.query_hash,
    total_queries = COUNT_BIG(DISTINCT ' + @query_identity + N')
FROM ' + @database_name_quoted + N'.sys.query_store_query AS qsq' +
        CASE
            WHEN @has_query_variants = 1
            THEN N'
LEFT JOIN ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
  ON qsp.query_id = qsq.query_id' + @variant_join
            ELSE N''
        END + N'
WHERE NOT EXISTS
      (
          SELECT
              1/0
          FROM #protected_queries AS pq
          WHERE pq.query_id = qsq.query_id
      )
AND   qsq.initial_compile_start_time <= @list_started' +
        CASE
            WHEN @has_query_variants = 1
            THEN N'
AND   ISNULL(qsp.plan_type, 0) <> 1'
            ELSE N''
        END +
        CASE
            WHEN @no_text_filter = 0
            THEN N'
AND   EXISTS
      (
          SELECT
              1/0
          FROM #text_targets AS tt
          WHERE tt.query_text_id = qsq.query_text_id
      )'
            ELSE N''
        END + N'
GROUP BY
    qsq.query_hash
HAVING
    COUNT_BIG(DISTINCT ' + @query_identity + N') > 1
OPTION(RECOMPILE' + @dedupe_join_hint + N');';

        IF @debug = 1
        BEGIN
            RAISERROR('/* Step 2: Find query_hash duplicates */', 0, 1) WITH NOWAIT;
            PRINT @sql;
        END;

        EXECUTE sys.sp_executesql
            @sql,
            N'@list_started datetimeoffset(7)',
            @list_started;

        SELECT
            @query_hash_dupe_count = ROWCOUNT_BIG();

        RAISERROR('Found %I64d duplicate query hashes', 0, 1, @query_hash_dupe_count) WITH NOWAIT;

        IF @debug = 1
        BEGIN
            SELECT
                qd.*
            FROM #query_hash_dupes AS qd;
        END;

        /*
        Step 2b: Find empty parents. Query Store's own cleanup can remove the
        variants of a family and leave the parent with only its dispatcher
        plan. Step 2 does not count such a parent, so it never makes another
        query a duplicate. It goes on the list by itself when any other query
        shares its query_hash.
        */
        IF @has_query_variants = 1
        BEGIN
            SELECT
                @member_filters = N'
AND   NOT EXISTS
      (
          SELECT
              1/0
          FROM #protected_queries AS pq
          WHERE pq.query_id = qsq.query_id
      )
AND   qsq.initial_compile_start_time <= @list_started' +
                CASE
                    WHEN @no_text_filter = 0
                    THEN N'
AND   EXISTS
      (
          SELECT
              1/0
          FROM #text_targets AS tt
          WHERE tt.query_text_id = qsq.query_text_id
      )'
                    ELSE N''
                END;

            SELECT
                @sql = N'
INSERT
    #empty_parents
WITH
    (TABLOCK)
(
    query_id,
    query_hash
)
SELECT
    qsq.query_id,
    qsq.query_hash
FROM ' + @database_name_quoted + N'.sys.query_store_query AS qsq
WHERE EXISTS
      (
          SELECT
              1/0
          FROM ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
          WHERE qsp.query_id = qsq.query_id
          GROUP BY
              qsp.query_id
          HAVING
              MIN(ISNULL(qsp.plan_type, 0)) = 1
          AND MAX(ISNULL(qsp.plan_type, 0)) = 1
      )
AND   NOT EXISTS
      (
          SELECT
              1/0
          FROM #query_variants AS qv
          WHERE qv.parent_query_id = qsq.query_id
      )' + @member_filters + N'
OPTION(RECOMPILE, HASH JOIN);';

            IF @debug = 1
            BEGIN
                RAISERROR('/* Step 2b: Find PSP parents with no variants left */', 0, 1) WITH NOWAIT;
                PRINT @sql;
            END;

            EXECUTE sys.sp_executesql
                @sql,
                N'@list_started datetimeoffset(7)',
                @list_started;

            SELECT
                @empty_parent_count = ROWCOUNT_BIG();
        END;

        IF @empty_parent_count > 0
        BEGIN
            SELECT
                @sql = N'
DELETE
    ep
FROM #empty_parents AS ep
WHERE NOT EXISTS
(
    SELECT
        1/0
    FROM ' + @database_name_quoted + N'.sys.query_store_query AS qsq
    WHERE qsq.query_hash = ep.query_hash
    AND   qsq.query_id <> ep.query_id' + @member_filters + N'
)
OPTION(RECOMPILE, HASH JOIN);';

            IF @debug = 1
            BEGIN
                RAISERROR('/* Step 2b: Drop the ones that share a query_hash with nothing */', 0, 1) WITH NOWAIT;
                PRINT @sql;
            END;

            EXECUTE sys.sp_executesql
                @sql,
                N'@list_started datetimeoffset(7)',
                @list_started;

            SELECT
                @empty_parent_count -= ROWCOUNT_BIG();

            IF @empty_parent_count > 0
            BEGIN
                RAISERROR('Found %I64d PSP parent queries with no variants left that share a query hash', 0, 1, @empty_parent_count) WITH NOWAIT;
            END;

            IF @debug = 1
            BEGIN
                SELECT
                    ep.*
                FROM #empty_parents AS ep;
            END;
        END;
    END;

    /*
    Step 3: Find plan_hash duplicates
    */
    IF @dedupe_plan_hash = 1
    BEGIN
        SELECT
            @sql = N'
INSERT
    #plan_hash_dupes
WITH
    (TABLOCK)
(
    query_plan_hash,
    total_queries
)
SELECT
    qsp.query_plan_hash,
    total_queries = COUNT_BIG(DISTINCT ' + @query_identity + N')
FROM ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
JOIN ' + @database_name_quoted + N'.sys.query_store_query AS qsq
  ON qsp.query_id = qsq.query_id' + @variant_join + N'
WHERE NOT EXISTS
      (
          SELECT
              1/0
          FROM #protected_queries AS pq
          WHERE pq.query_id = qsq.query_id
      )
AND   qsq.initial_compile_start_time <= @list_started' +
        CASE
            WHEN @has_query_variants = 1
            THEN N'
AND   ISNULL(qsp.plan_type, 0) <> 1'
            ELSE N''
        END +
        CASE
            WHEN @no_text_filter = 0
            THEN N'
AND   EXISTS
      (
          SELECT
              1/0
          FROM #text_targets AS tt
          WHERE tt.query_text_id = qsq.query_text_id
      )'
            ELSE N''
        END + N'
GROUP BY
    qsp.query_plan_hash
HAVING
    COUNT_BIG(DISTINCT ' + @query_identity + N') > 1
OPTION(RECOMPILE' + @dedupe_join_hint + N');';

        IF @debug = 1
        BEGIN
            RAISERROR('/* Step 3: Find plan_hash duplicates */', 0, 1) WITH NOWAIT;
            PRINT @sql;
        END;

        EXECUTE sys.sp_executesql
            @sql,
            N'@list_started datetimeoffset(7)',
            @list_started;

        SELECT
            @plan_hash_dupe_count = ROWCOUNT_BIG();

        RAISERROR('Found %I64d duplicate plan hashes', 0, 1, @plan_hash_dupe_count) WITH NOWAIT;

        IF @debug = 1
        BEGIN
            SELECT
                qd.*
            FROM #plan_hash_dupes AS qd;
        END;
    END;

    /*
    Check if any duplicates were found (skip when @no_dedupe = 1)
    */
    IF  @no_dedupe = 0
    AND @query_hash_dupe_count = 0
    AND @plan_hash_dupe_count = 0
    AND @empty_parent_count = 0
    BEGIN
        RAISERROR('No duplicates found.', 0, 1) WITH NOWAIT;
        GOTO compact_tables;
    END;

    /*
    With @min_age_days, list the queries that are too new: the query or one of
    its plans ran or compiled after the cutoff. A family with one such member
    stays whole.
    */
    IF @age_cutoff IS NOT NULL
    BEGIN
        SELECT
            @sql = N'
INSERT
    #recent_queries
WITH
    (TABLOCK)
(
    query_id
)
SELECT
    qsq.query_id
FROM ' + @database_name_quoted + N'.sys.query_store_query AS qsq
WHERE qsq.last_execution_time > @age_cutoff
OR    qsq.last_compile_start_time > @age_cutoff

UNION

SELECT
    qsp.query_id
FROM ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
WHERE qsp.last_execution_time > @age_cutoff
OR    qsp.last_compile_start_time > @age_cutoff
OPTION(RECOMPILE);';

        IF @debug = 1
        BEGIN
            RAISERROR('/* Queries newer than the age cutoff */', 0, 1) WITH NOWAIT;
            PRINT @sql;
        END;

        EXECUTE sys.sp_executesql
            @sql,
            N'@age_cutoff datetime',
            @age_cutoff;

        INSERT
            #recent_queries
        WITH
            (TABLOCK)
        (
            query_id
        )
        SELECT DISTINCT
            qv.parent_query_id
        FROM #query_variants AS qv
        WHERE EXISTS
              (
                  SELECT
                      1/0
                  FROM #recent_queries AS rc
                  WHERE rc.query_id = qv.query_variant_query_id
              )
        AND   NOT EXISTS
              (
                  SELECT
                      1/0
                  FROM #recent_queries AS rc
                  WHERE rc.query_id = qv.parent_query_id
              )
        OPTION(RECOMPILE);

        INSERT
            #recent_queries
        WITH
            (TABLOCK)
        (
            query_id
        )
        SELECT DISTINCT
            qv.query_variant_query_id
        FROM #query_variants AS qv
        WHERE EXISTS
              (
                  SELECT
                      1/0
                  FROM #recent_queries AS rc
                  WHERE rc.query_id = qv.parent_query_id
              )
        AND   NOT EXISTS
              (
                  SELECT
                      1/0
                  FROM #recent_queries AS rc
                  WHERE rc.query_id = qv.query_variant_query_id
              )
        OPTION(RECOMPILE);
    END;

    /*
    Build removal filters applied to both Step 4 paths and to the parents
    added after them: protected queries + optional age filter
    */
    SELECT
        @removal_filters = N'
AND   NOT EXISTS
      (
          SELECT
              1/0
          FROM #protected_queries AS pq
          WHERE pq.query_id = qsq.query_id
      )';

    IF @age_cutoff IS NOT NULL
    BEGIN
        SELECT
            @removal_filters += N'
AND   NOT EXISTS
      (
          SELECT
              1/0
          FROM #recent_queries AS rc
          WHERE rc.query_id = qsq.query_id
      )';
    END;

    /*
    Step 4: Build removal list
    */
    IF @no_dedupe = 1
    BEGIN
        /*
        No deduplication: all text-matched queries go directly to removal
        */
        SELECT
            @sql = N'
INSERT
    #removals
WITH
    (TABLOCK)
(
    query_id
)
SELECT DISTINCT
    qsq.query_id
FROM ' + @database_name_quoted + N'.sys.query_store_query AS qsq
WHERE EXISTS
      (
          SELECT
              1/0
          FROM #text_targets AS tt
          WHERE tt.query_text_id = qsq.query_text_id
      )' + @removal_filters + N'
OPTION(RECOMPILE, HASH JOIN);';
    END;
    ELSE
    BEGIN
        /*
        Build one candidate list per strategy that found results.
        Each is a plain EXISTS, which the optimizer can do as a hash
        join at every compatibility level. Both lists in one EXISTS,
        joined by UNION ALL, fail with Msg 8622 under HASH JOIN below
        compatibility level 150, because each branch correlates a
        different outer column. HASH JOIN makes the removal list much
        faster on a big Query Store, so it stays.
        */
        IF  @dedupe_query_hash = 1
        AND @query_hash_dupe_count > 0
        BEGIN
            SELECT
                @dedupe_candidates += N'
    SELECT
        qsq.query_id
    FROM ' + @database_name_quoted + N'.sys.query_store_query AS qsq
    WHERE EXISTS
          (
              SELECT
                  1/0
              FROM #query_hash_dupes AS qd
              WHERE qd.query_hash = qsq.query_hash
          )';
        END;

        IF  @dedupe_plan_hash = 1
        AND @plan_hash_dupe_count > 0
        BEGIN
            IF LEN(@dedupe_candidates) > 0
            BEGIN
                SELECT
                    @dedupe_candidates += N'

    UNION ALL
';
            END;

            SELECT
                @dedupe_candidates += N'
    SELECT
        qsp.query_id
    FROM ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
    WHERE EXISTS
          (
              SELECT
                  1/0
              FROM #plan_hash_dupes AS qd
              WHERE qd.query_plan_hash = qsp.query_plan_hash
          )';
        END;

        IF @empty_parent_count > 0
        BEGIN
            IF LEN(@dedupe_candidates) > 0
            BEGIN
                SELECT
                    @dedupe_candidates += N'

    UNION ALL
';
            END;

            SELECT
                @dedupe_candidates += N'
    SELECT
        ep.query_id
    FROM #empty_parents AS ep';
        END;

        /*
        DISTINCT because a query can be in more than one list, and in the plan
        hash list once per plan.

        With a text filter, the duplicate hashes come from queries that
        match it, but queries that don't match can share those hashes.
        Only matching queries are removed, so a cleanup never reaches
        past the filter it was given.
        */
        SELECT
            @sql = N'
INSERT
    #removals
WITH
    (TABLOCK)
(
    query_id
)
SELECT DISTINCT
    qsq.query_id
FROM
(' + @dedupe_candidates + N'
) AS qsq
WHERE 1 = 1' +
            CASE
                WHEN @no_text_filter = 0
                THEN N'
AND   EXISTS
      (
          SELECT
              1/0
          FROM ' + @database_name_quoted + N'.sys.query_store_query AS qsq_text
          JOIN #text_targets AS tt
            ON tt.query_text_id = qsq_text.query_text_id
          WHERE qsq_text.query_id = qsq.query_id
      )'
                ELSE N''
            END + @removal_filters + N'
OPTION(RECOMPILE, HASH JOIN);';
    END;

    IF @debug = 1
    BEGIN
        RAISERROR('/* Step 4: Build removal list */', 0, 1) WITH NOWAIT;
        PRINT @sql;
    END;

    EXECUTE sys.sp_executesql
        @sql;

    SELECT
        @removal_count = ROWCOUNT_BIG();

    /*
    PSP parents: a parent can only be removed after all of its variants.
    Drop parents with a variant that is not on the list, since removing
    them would fail every time, add parents whose variants are all on the
    list, so that no empty parent stays behind, and mark them to go last.
    A query that owns a dispatcher plan is marked as a parent too:
    sys.query_store_query_variant does not show variants that have not
    been flushed yet, but the removal still refuses the parent.
    */
    IF  @has_query_variants = 1
    AND @removal_count > 0
    BEGIN
        SELECT
            @sql = N'
INSERT
    #dispatcher_queries
WITH
    (TABLOCK)
(
    query_id
)
SELECT DISTINCT
    qsp.query_id
FROM ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
WHERE qsp.plan_type = 1
AND   EXISTS
      (
          SELECT
              1/0
          FROM #removals AS r
          WHERE r.query_id = qsp.query_id
      )
OPTION(RECOMPILE, HASH JOIN);';

        IF @debug = 1
        BEGIN
            RAISERROR('/* Step 4b: PSP variants of parents on the list */', 0, 1) WITH NOWAIT;
            PRINT @sql;
        END;

        EXECUTE sys.sp_executesql
            @sql;

        DELETE
            r
        FROM #removals AS r
        WHERE EXISTS
              (
                  SELECT
                      1/0
                  FROM #query_variants AS qv
                  WHERE qv.parent_query_id = r.query_id
                  AND   NOT EXISTS
                        (
                            SELECT
                                1/0
                            FROM #removals AS r2
                            WHERE r2.query_id = qv.query_variant_query_id
                        )
              )
        OPTION(RECOMPILE);

        SELECT
            @variant_parents_kept = ROWCOUNT_BIG();

        INSERT
            #emptied_parents
        WITH
            (TABLOCK)
        (
            query_id
        )
        SELECT DISTINCT
            qv.parent_query_id
        FROM #query_variants AS qv
        WHERE NOT EXISTS
              (
                  SELECT
                      1/0
                  FROM #removals AS r
                  WHERE r.query_id = qv.parent_query_id
              )
        AND   NOT EXISTS
              (
                  SELECT
                      1/0
                  FROM #query_variants AS qv2
                  WHERE qv2.parent_query_id = qv.parent_query_id
                  AND   NOT EXISTS
                        (
                            SELECT
                                1/0
                            FROM #removals AS r2
                            WHERE r2.query_id = qv2.query_variant_query_id
                        )
              )
        OPTION(RECOMPILE);

        /*
        An added parent passes the same filters as the rest of the list
        */
        SELECT
            @sql = N'
INSERT
    #removals
WITH
    (TABLOCK)
(
    query_id
)
SELECT
    qsq.query_id
FROM ' + @database_name_quoted + N'.sys.query_store_query AS qsq
WHERE EXISTS
      (
          SELECT
              1/0
          FROM #emptied_parents AS ep
          WHERE ep.query_id = qsq.query_id
      )' +
            CASE
                WHEN @no_text_filter = 0
                THEN N'
AND   EXISTS
      (
          SELECT
              1/0
          FROM #text_targets AS tt
          WHERE tt.query_text_id = qsq.query_text_id
      )'
                ELSE N''
            END + @removal_filters + N'
OPTION(RECOMPILE, HASH JOIN);';

        IF @debug = 1
        BEGIN
            RAISERROR('/* Step 4b: PSP parents whose variants are all on the list */', 0, 1) WITH NOWAIT;
            PRINT @sql;
        END;

        EXECUTE sys.sp_executesql
            @sql;

        SELECT
            @removal_count += ROWCOUNT_BIG();

        UPDATE
            r
        SET
            r.is_parent = 1
        FROM #removals AS r
        WHERE EXISTS
              (
                  SELECT
                      1/0
                  FROM #query_variants AS qv
                  WHERE qv.parent_query_id = r.query_id
              )
        OR    EXISTS
              (
                  SELECT
                      1/0
                  FROM #dispatcher_queries AS dq
                  WHERE dq.query_id = r.query_id
              )
        OPTION(RECOMPILE);

        SELECT
            @removal_count -= @variant_parents_kept;

        IF @variant_parents_kept > 0
        BEGIN
            RAISERROR('Kept %I64d PSP parent queries that have a variant not on the removal list. A parent cannot be removed while any variant remains.', 0, 1, @variant_parents_kept) WITH NOWAIT;
        END;
    END;

    RAISERROR('Found %I64d queries to remove', 0, 1, @removal_count) WITH NOWAIT;

    IF @debug = 1
    BEGIN
        SELECT
            r.*
        FROM #removals AS r;
    END;

    IF @removal_count = 0
    BEGIN
        RAISERROR('No queries to remove.', 0, 1) WITH NOWAIT;
        GOTO compact_tables;
    END;

    /*
    Step 5: Report or remove
    */
    IF @report_only = 1
    BEGIN
        /*
        Report mode: summarize what would be removed.
        Each Query Store view goes into its own temp table first,
        and only the temp tables are joined.
        */
        CREATE TABLE
            #report_queries
        (
            query_id bigint NOT NULL,
            query_hash binary(8) NOT NULL,
            query_text_id bigint NOT NULL,
            object_id bigint NOT NULL,
            last_execution_time datetimeoffset(7) NULL
        );

        CREATE TABLE
            #report_plans
        (
            plan_id bigint NOT NULL,
            query_id bigint NOT NULL,
            query_plan_hash binary(8) NOT NULL
        );

        CREATE TABLE
            #report_groups
        (
            query_hash binary(8) NOT NULL,
            queries bigint NOT NULL,
            query_texts bigint NOT NULL,
            plans bigint NOT NULL,
            plan_hashes bigint NOT NULL,
            object_id bigint NOT NULL,
            modules bigint NOT NULL,
            queries_in_modules bigint NOT NULL,
            oldest_last_execution datetimeoffset(7) NULL,
            newest_last_execution datetimeoffset(7) NULL,
            sample_query_id bigint NOT NULL
        );

        SELECT
            @sql = N'
INSERT
    #report_queries
WITH
    (TABLOCK)
(
    query_id,
    query_hash,
    query_text_id,
    object_id,
    last_execution_time
)
SELECT
    qsq.query_id,
    qsq.query_hash,
    qsq.query_text_id,
    object_id = ' +
        CASE
            WHEN @has_query_variants = 1
            THEN N'ISNULL(qsq_parent.object_id, qsq.object_id)'
            ELSE N'qsq.object_id'
        END + N',
    qsq.last_execution_time
FROM ' + @database_name_quoted + N'.sys.query_store_query AS qsq' +
        CASE
            WHEN @has_query_variants = 1
            THEN N'
LEFT JOIN ' + @database_name_quoted + N'.sys.query_store_query_variant AS qsqv
  ON qsqv.query_variant_query_id = qsq.query_id
LEFT JOIN ' + @database_name_quoted + N'.sys.query_store_query AS qsq_parent
  ON qsq_parent.query_id = qsqv.parent_query_id'
            ELSE N''
        END + N'
WHERE EXISTS
      (
          SELECT
              1/0
          FROM #removals AS r
          WHERE r.query_id = qsq.query_id
      )
OPTION(RECOMPILE, HASH JOIN);

INSERT
    #report_plans
WITH
    (TABLOCK)
(
    plan_id,
    query_id,
    query_plan_hash
)
SELECT
    qsp.plan_id,
    qsp.query_id,
    qsp.query_plan_hash
FROM ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
WHERE EXISTS
      (
          SELECT
              1/0
          FROM #removals AS r
          WHERE r.query_id = qsp.query_id
      )
OPTION(RECOMPILE, HASH JOIN);

SELECT
    @query_store_queries = COUNT_BIG(*)
FROM ' + @database_name_quoted + N'.sys.query_store_query AS qsq
OPTION(RECOMPILE);';

        IF @debug = 1
        BEGIN
            RAISERROR('/* Step 5: Report staging */', 0, 1) WITH NOWAIT;
            PRINT @sql;
        END;

        EXECUTE sys.sp_executesql
            @sql,
            N'@query_store_queries bigint OUTPUT',
            @query_store_queries OUTPUT;

        /*
        One row per query_hash, with the plan counts rolled up from #report_plans.
        A PSP parent query has no last_execution_time of its own (its variants
        run instead), so the oldest and newest times come from the rows that
        have one. MIN and MAX over the NULL would print "Null value is
        eliminated by an aggregate" and give the same answer.
        */
        INSERT
            #report_groups
        WITH
            (TABLOCK)
        (
            query_hash,
            queries,
            query_texts,
            plans,
            plan_hashes,
            object_id,
            modules,
            queries_in_modules,
            oldest_last_execution,
            newest_last_execution,
            sample_query_id
        )
        SELECT
            rq.query_hash,
            queries = COUNT_BIG(*),
            query_texts = COUNT_BIG(DISTINCT rq.query_text_id),
            plans = MAX(ISNULL(p.plans, 0)),
            plan_hashes = MAX(ISNULL(p.plan_hashes, 0)),
            object_id = MAX(rq.object_id),
            modules = MAX(ISNULL(m.modules, 0)),
            queries_in_modules = MAX(ISNULL(m.queries_in_modules, 0)),
            oldest_last_execution = le.oldest_last_execution,
            newest_last_execution = le.newest_last_execution,
            sample_query_id = MAX(rq.query_id)
        FROM #report_queries AS rq
        LEFT JOIN
        (
            SELECT
                rq2.query_hash,
                plans = COUNT_BIG(*),
                plan_hashes = COUNT_BIG(DISTINCT rp.query_plan_hash)
            FROM #report_plans AS rp
            JOIN #report_queries AS rq2
              ON rq2.query_id = rp.query_id
            GROUP BY
                rq2.query_hash
        ) AS p
          ON p.query_hash = rq.query_hash
        LEFT JOIN
        (
            SELECT
                rq4.query_hash,
                modules = COUNT_BIG(DISTINCT rq4.object_id),
                queries_in_modules = COUNT_BIG(*)
            FROM #report_queries AS rq4
            WHERE rq4.object_id <> 0
            GROUP BY
                rq4.query_hash
        ) AS m
          ON m.query_hash = rq.query_hash
        LEFT JOIN
        (
            SELECT
                rq3.query_hash,
                oldest_last_execution = MIN(rq3.last_execution_time),
                newest_last_execution = MAX(rq3.last_execution_time)
            FROM #report_queries AS rq3
            WHERE rq3.last_execution_time IS NOT NULL
            GROUP BY
                rq3.query_hash
        ) AS le
          ON le.query_hash = rq.query_hash
        GROUP BY
            rq.query_hash,
            le.oldest_last_execution,
            le.newest_last_execution
        OPTION(RECOMPILE);

        /*
        Summary: one row for the whole removal list. The oldest and newest
        times skip PSP parents' NULLs the same way the groups do.
        */
        SELECT
            queries_to_remove = COUNT_BIG(*),
            query_hashes = COUNT_BIG(DISTINCT rq.query_hash),
            query_texts = COUNT_BIG(DISTINCT rq.query_text_id),
            plans =
            (
                SELECT
                    COUNT_BIG(*)
                FROM #report_plans AS rp
            ),
            plan_hashes =
            (
                SELECT
                    COUNT_BIG(DISTINCT rp.query_plan_hash)
                FROM #report_plans AS rp
            ),
            queries_in_modules =
                SUM
                (
                    CASE
                        WHEN rq.object_id <> 0
                        THEN 1
                        ELSE 0
                    END
                ),
            oldest_last_execution =
            (
                SELECT
                    MIN(rq2.last_execution_time)
                FROM #report_queries AS rq2
                WHERE rq2.last_execution_time IS NOT NULL
            ),
            newest_last_execution =
            (
                SELECT
                    MAX(rq2.last_execution_time)
                FROM #report_queries AS rq2
                WHERE rq2.last_execution_time IS NOT NULL
            ),
            psp_parents_to_remove =
            (
                SELECT
                    COUNT_BIG(*)
                FROM #removals AS r
                WHERE r.is_parent = 1
            ),
            psp_parents_kept = @variant_parents_kept,
            query_store_queries = @query_store_queries,
            percent_of_query_store =
                CONVERT
                (
                    decimal(5,2),
                    COUNT_BIG(*) * 100. / NULLIF(@query_store_queries, 0)
                )
        FROM #report_queries AS rq
        OPTION(RECOMPILE);

        /*
        Groups: one row per query_hash, biggest first, with a sample of the text
        */
        SELECT
            @sql = N'
SELECT
    rg.query_hash,
    rg.queries,
    rg.query_texts,
    rg.plans,
    rg.plan_hashes,
    object_name =
        CASE
            WHEN rg.modules = 1
            THEN OBJECT_SCHEMA_NAME(rg.object_id, @database_id) +
                 N''.'' +
                 OBJECT_NAME(rg.object_id, @database_id)
        END,
    rg.modules,
    rg.queries_in_modules,
    rg.oldest_last_execution,
    rg.newest_last_execution,
    rg.sample_query_id,
    sample_query_sql_text =
        SUBSTRING
        (
            qsqt.query_sql_text,
            1,
            200
        )
FROM #report_groups AS rg
JOIN #report_queries AS rq
  ON rq.query_id = rg.sample_query_id
JOIN ' + @database_name_quoted + N'.sys.query_store_query_text AS qsqt
  ON qsqt.query_text_id = rq.query_text_id
ORDER BY
    rg.queries DESC,
    rg.query_hash
OPTION(RECOMPILE);';

        IF @debug = 1
        BEGIN
            RAISERROR('/* Step 5: Report groups */', 0, 1) WITH NOWAIT;
            PRINT @sql;
        END;

        EXECUTE sys.sp_executesql
            @sql,
            N'@database_id integer',
            @database_id;

        RAISERROR('%I64d queries would be removed (report only mode)', 0, 1, @removal_count) WITH NOWAIT;
        GOTO compact_tables;
    END;

    /*
    Removal mode: cursor through and remove each query
    */

    /*
    What the checks before each removal need: the query's first compile time,
    which tells it apart from a later query with the same query_id (the ids
    start again at 1 when Query Store is cleared), and a variant's parent and
    dispatcher plan. A query first seen after the list was started gets no
    first compile time, so it is skipped.
    */
    SELECT
        @sql = N'
UPDATE
    r
SET
    r.initial_compile_start_time = qsq.initial_compile_start_time
FROM #removals AS r
JOIN ' + @database_name_quoted + N'.sys.query_store_query AS qsq
  ON qsq.query_id = r.query_id
WHERE qsq.initial_compile_start_time <= @list_started
OPTION(RECOMPILE, HASH JOIN);';

    EXECUTE sys.sp_executesql
        @sql,
        N'@list_started datetimeoffset(7)',
        @list_started;

    IF @age_cutoff IS NOT NULL
    BEGIN
        SELECT
            @sql = N'
INSERT
    #removal_plans
WITH
    (TABLOCK)
(
    query_id,
    plan_id
)
SELECT
    qsp.query_id,
    qsp.plan_id
FROM ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
WHERE EXISTS
      (
          SELECT
              1/0
          FROM #removals AS r
          WHERE r.query_id = qsp.query_id
      )
OPTION(RECOMPILE, HASH JOIN);';

        EXECUTE sys.sp_executesql
            @sql;
    END;

    UPDATE
        r
    SET
        r.parent_query_id = qv.parent_query_id,
        r.dispatcher_plan_id = qv.dispatcher_plan_id
    FROM #removals AS r
    JOIN #query_variants AS qv
      ON qv.query_variant_query_id = r.query_id
    OPTION(RECOMPILE);

    /*
    Skip queries that are already gone, so two sessions working
    from opposite ends don't each retry the other's half.

    PSP parents go last, and are skipped without a removal attempt if a
    variant is still there (another session may not have reached it yet).

    A removal can run for hours, so just before each query is removed, check
    again that it has not run since the age cutoff, has no hint, and that a
    variant's dispatcher plan is not forced. sys.query_store_query shows a
    last execution only after a flush, so the plans it had when the list was
    built are checked too, each by plan_id, and its last compile stands for a
    run with a new plan. SQL Server itself refuses a query with a forced plan
    or hint (Msg 12425 and 12456), so its own plans are not looked up here:
    by query_id that gets slower as Query Store grows.
    */
    SELECT
        @remove_sql = N'
IF EXISTS
(
    SELECT
        1/0
    FROM ' + @database_name_quoted + N'.sys.query_store_query AS qsq
    WHERE qsq.query_id = @query_id
    AND   qsq.initial_compile_start_time = @initial_compile_start_time
)
BEGIN' +
        CASE
            WHEN @age_cutoff IS NOT NULL
            THEN N'
    IF EXISTS
    (
        SELECT
            1/0
        FROM ' + @database_name_quoted + N'.sys.query_store_query AS qsq
        WHERE qsq.query_id = @query_id
        AND
        (
             qsq.last_execution_time > @age_cutoff
          OR qsq.last_compile_start_time > @age_cutoff
        )
    )
    BEGIN
        SELECT
            @was_removed = 4;

        RETURN;
    END;

    DECLARE
        @plan_id bigint = 0;

    WHILE @plan_id IS NOT NULL
    BEGIN
        SELECT
            @plan_id = MIN(rp.plan_id)
        FROM #removal_plans AS rp
        WHERE rp.query_id = @query_id
        AND   rp.plan_id > @plan_id;

        IF EXISTS
        (
            SELECT
                1/0
            FROM ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
            WHERE qsp.plan_id = @plan_id
            AND   qsp.last_execution_time > @age_cutoff
        )
        BEGIN
            SELECT
                @was_removed = 4;

            RETURN;
        END;
    END;
'
            ELSE N''
        END +
        CASE
            WHEN @has_query_store_hints = 1
            THEN N'
    IF EXISTS
    (
        SELECT
            1/0
        FROM ' + @database_name_quoted + N'.sys.query_store_query_hints AS qsqh
        WHERE qsqh.query_id = @query_id
    )
    OR EXISTS
    (
        SELECT
            1/0
        FROM ' + @database_name_quoted + N'.sys.query_store_query_hints AS qsqh
        WHERE qsqh.query_id = @parent_query_id
    )
    BEGIN
        SELECT
            @was_removed = 3;

        RETURN;
    END;
'
            ELSE N''
        END +
        CASE
            WHEN @has_query_variants = 1
            THEN N'
    IF EXISTS
    (
        SELECT
            1/0
        FROM ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
        WHERE qsp.plan_id = @dispatcher_plan_id
        AND   qsp.is_forced_plan = 1
    )' +
                CASE
                    WHEN @has_forcing_locations = 1
                    THEN N'
    OR EXISTS
    (
        SELECT
            1/0
        FROM ' + @database_name_quoted + N'.sys.query_store_plan_forcing_locations AS pfl
        WHERE pfl.plan_id = @dispatcher_plan_id
    )'
                    ELSE N''
                END + N'
    BEGIN
        SELECT
            @was_removed = 3;

        RETURN;
    END;

    IF  @is_parent = 1
    AND EXISTS
        (
            SELECT
                1/0
            FROM ' + @database_name_quoted + N'.sys.query_store_query_variant AS qsqv
            WHERE qsqv.parent_query_id = @query_id
        )
    BEGIN
        SELECT
            @was_removed = 2;

        RETURN;
    END;
'
            ELSE N''
        END + N'
    EXECUTE ' + @database_name_quoted + N'.sys.sp_query_store_remove_query
        @query_id = @query_id;

    SELECT
        @was_removed = 1;
END;';

    IF @debug = 1
    BEGIN
        RAISERROR('/* Remove SQL */', 0, 1) WITH NOWAIT;
        PRINT @remove_sql;
    END;

    IF @sort_direction = 'DESC'
    BEGIN
        SET @c =
            CURSOR
            LOCAL
            DYNAMIC
            READ_ONLY
            FORWARD_ONLY
        FOR
        SELECT
            r.query_id,
            r.is_parent,
            r.initial_compile_start_time,
            r.parent_query_id,
            r.dispatcher_plan_id
        FROM #removals AS r
        ORDER BY
            r.is_parent,
            r.query_id DESC;
    END;
    ELSE
    BEGIN
        SET @c =
            CURSOR
            LOCAL
            DYNAMIC
            READ_ONLY
            FORWARD_ONLY
        FOR
        SELECT
            r.query_id,
            r.is_parent,
            r.initial_compile_start_time,
            r.parent_query_id,
            r.dispatcher_plan_id
        FROM #removals AS r
        ORDER BY
            r.is_parent,
            r.query_id ASC;
    END;

    OPEN @c;

    FETCH NEXT
    FROM @c
    INTO
        @query_id,
        @is_parent,
        @initial_compile_start_time,
        @parent_query_id,
        @dispatcher_plan_id;

    WHILE @@FETCH_STATUS = 0
    BEGIN
        SELECT
            @current += 1;

        BEGIN TRY
            SELECT
                @was_removed = 0;

            EXECUTE sys.sp_executesql
                @remove_sql,
                N'@query_id bigint, @is_parent bit, @initial_compile_start_time datetimeoffset(7), @parent_query_id bigint, @dispatcher_plan_id bigint, @age_cutoff datetime, @was_removed tinyint OUTPUT',
                @query_id,
                @is_parent,
                @initial_compile_start_time,
                @parent_query_id,
                @dispatcher_plan_id,
                @age_cutoff,
                @was_removed OUTPUT;

            IF @was_removed = 1
            BEGIN
                SELECT
                    @removed += 1,
                    @variants_removed =
                        CASE
                            WHEN @parent_query_id IS NOT NULL
                            OR   @is_parent = 1
                            THEN 1
                            ELSE @variants_removed
                        END;

                RAISERROR('Query %I64d of %I64d: query_id %I64d removed', 0, 1, @current, @removal_count, @query_id) WITH NOWAIT;
            END;
            ELSE IF @was_removed = 3
            BEGIN
                SELECT
                    @skipped += 1;

                RAISERROR('Query %I64d of %I64d: query_id %I64d skipped (plan forced or hint set after the list was built)', 0, 1, @current, @removal_count, @query_id) WITH NOWAIT;
            END;
            ELSE IF @was_removed = 4
            BEGIN
                SELECT
                    @skipped += 1;

                RAISERROR('Query %I64d of %I64d: query_id %I64d skipped (ran again after the list was built)', 0, 1, @current, @removal_count, @query_id) WITH NOWAIT;
            END;
            ELSE IF @was_removed = 2
            BEGIN
                SELECT
                    @variant_waits += 1;

                RAISERROR('Query %I64d of %I64d: query_id %I64d skipped (PSP parent, variants still present)', 0, 1, @current, @removal_count, @query_id) WITH NOWAIT;
            END;
            ELSE
            BEGIN
                SELECT
                    @skipped += 1;

                RAISERROR('Query %I64d of %I64d: query_id %I64d skipped (already gone)', 0, 1, @current, @removal_count, @query_id) WITH NOWAIT;
            END;
        END TRY
        BEGIN CATCH
            /*
            Msg 12465: a PSP parent whose variants are still there, including
            variants the catalog view did not show yet. Not a failure.
            */
            IF ERROR_NUMBER() = 12465
            BEGIN
                SELECT
                    @variant_waits += 1;

                RAISERROR('Query %I64d of %I64d: query_id %I64d skipped (PSP parent, variants still present)', 0, 1, @current, @removal_count, @query_id) WITH NOWAIT;
            END;
            /*
            Msg 12425 and 12456: SQL Server refuses a query with a forced
            plan or a Query Store hint. Not a failure.
            */
            ELSE IF ERROR_NUMBER() IN (12425, 12456)
            BEGIN
                SELECT
                    @skipped += 1;

                RAISERROR('Query %I64d of %I64d: query_id %I64d skipped (plan forced or hint set after the list was built)', 0, 1, @current, @removal_count, @query_id) WITH NOWAIT;
            END;
            /*
            Msg 12402: the query was there for the existence check, but
            another session removed it first. Same as already gone.
            */
            ELSE IF ERROR_NUMBER() = 12402
            BEGIN
                SELECT
                    @skipped += 1;

                RAISERROR('Query %I64d of %I64d: query_id %I64d skipped (already gone)', 0, 1, @current, @removal_count, @query_id) WITH NOWAIT;
            END;
            ELSE
            BEGIN
                SELECT
                    @failed += 1,
                    @error_message = ERROR_MESSAGE();

                RAISERROR('Query %I64d of %I64d: query_id %I64d not removed (%s)', 0, 1, @current, @removal_count, @query_id, @error_message) WITH NOWAIT;
            END;
        END CATCH;

        FETCH NEXT
        FROM @c
        INTO
            @query_id,
            @is_parent,
            @initial_compile_start_time,
            @parent_query_id,
            @dispatcher_plan_id;
    END;

    RAISERROR('Finished: %I64d of %I64d removed (%I64d skipped, %I64d PSP parents waiting on variants, %I64d failed)', 0, 1, @removed, @removal_count, @skipped, @variant_waits, @failed) WITH NOWAIT;

    IF @variants_removed = 1
    BEGIN
        RAISERROR('Variants or the parent of a parameter sensitive or optional parameter query were removed. Query Store does not capture that query again until its plan is compiled again: sp_recompile on a table of the query does that.', 0, 1) WITH NOWAIT;
    END;

compact_tables:

    /*
    Compact Query Store's internal tables. Removed queries leave the pages
    they lived on part empty inside sys.plan_persist_*. ALTER INDEX cannot
    see those tables outside the DAC, but DBCC INDEXDEFRAG can, by object_id
    and index_id. It runs online, one index at a time, as many small
    transactions, so a cancel keeps the work already done. Every page it
    moves is logged, and an availability group ships that to its
    secondaries. In report mode this only lists the indexes and their sizes.
    */
    IF @compact_tables = 1
    BEGIN
        CREATE TABLE
            #compact_indexes
        (
            object_id integer NOT NULL,
            index_id integer NOT NULL,
            table_name sysname NOT NULL,
            table_mb decimal(18,1) NOT NULL,
            before_mb decimal(18,1) NOT NULL,
            after_mb decimal(18,1) NULL,
            seconds integer NULL
        );

        SELECT
            @sql = N'
INSERT
    #compact_indexes
WITH
    (TABLOCK)
(
    object_id,
    index_id,
    table_name,
    table_mb,
    before_mb
)
SELECT
    x.object_id,
    x.index_id,
    x.table_name,
    x.table_mb,
    x.index_mb
FROM
(
    SELECT
        it.object_id,
        i.index_id,
        table_name = it.name,
        index_mb = SUM(a.total_pages) / 128.0,
        table_mb =
            SUM(SUM(a.total_pages)) OVER
            (
                PARTITION BY
                    it.object_id
            ) / 128.0
    FROM ' + @database_name_quoted + N'.sys.internal_tables AS it
    JOIN ' + @database_name_quoted + N'.sys.indexes AS i
      ON i.object_id = it.object_id
    JOIN ' + @database_name_quoted + N'.sys.partitions AS p
      ON  p.object_id = i.object_id
      AND p.index_id = i.index_id
    JOIN ' + @database_name_quoted + N'.sys.allocation_units AS a
      ON a.container_id = p.partition_id
    WHERE it.name LIKE N''plan[_]persist%''
    AND   i.index_id > 0
    GROUP BY
        it.object_id,
        it.name,
        i.index_id
) AS x
WHERE x.index_mb > 0
OPTION(RECOMPILE);';

        IF @debug = 1
        BEGIN
            RAISERROR('/* Compact: Query Store internal indexes */', 0, 1) WITH NOWAIT;
            PRINT @sql;
        END;

        EXECUTE sys.sp_executesql
            @sql;

        SELECT
            @compact_indexes = COUNT_BIG(*)
        FROM #compact_indexes AS ci;

        IF @compact_indexes = 0
        BEGIN
            RAISERROR('This login cannot see the internal tables of Query Store in database %s, so there is nothing to compact.', 0, 1, @database_name) WITH NOWAIT;
        END;

        /*
        Smallest table first, so the large plan, text and runtime stats
        tables come last and a cancel still leaves the rest done
        */
        SET @compact_cursor =
            CURSOR
            LOCAL
            FAST_FORWARD
        FOR
        SELECT
            ci.object_id,
            ci.index_id,
            ci.table_name
        FROM #compact_indexes AS ci
        ORDER BY
            ci.table_mb,
            ci.table_name,
            ci.index_id;

        OPEN @compact_cursor;

        FETCH NEXT
        FROM @compact_cursor
        INTO
            @compact_object_id,
            @compact_index_id,
            @compact_table_name;

        WHILE @@FETCH_STATUS = 0
        BEGIN
            SELECT
                @compact_sql =
                    N'DBCC INDEXDEFRAG (' +
                    CONVERT(nvarchar(11), @database_id) +
                    N', ' +
                    CONVERT(nvarchar(11), @compact_object_id) +
                    N', ' +
                    CONVERT(nvarchar(11), @compact_index_id) +
                    N') WITH NO_INFOMSGS;';

            IF @report_only = 1
            BEGIN
                RAISERROR('Would compact %s index %d: %s', 0, 1, @compact_table_name, @compact_index_id, @compact_sql) WITH NOWAIT;
            END;
            ELSE
            BEGIN
                RAISERROR('Compacting %s index %d', 0, 1, @compact_table_name, @compact_index_id) WITH NOWAIT;

                SELECT
                    @compact_started = SYSDATETIME();

                BEGIN TRY
                    EXECUTE sys.sp_executesql
                        @compact_sql;

                    UPDATE
                        ci
                    SET
                        ci.seconds = DATEDIFF(SECOND, @compact_started, SYSDATETIME())
                    FROM #compact_indexes AS ci
                    WHERE ci.object_id = @compact_object_id
                    AND   ci.index_id = @compact_index_id;
                END TRY
                BEGIN CATCH
                    SELECT
                        @compact_failed += 1,
                        @error_message = ERROR_MESSAGE();

                    RAISERROR('Compacting %s index %d failed: %s', 0, 1, @compact_table_name, @compact_index_id, @error_message) WITH NOWAIT;
                END CATCH;
            END;

            FETCH NEXT
            FROM @compact_cursor
            INTO
                @compact_object_id,
                @compact_index_id,
                @compact_table_name;
        END;

        IF @report_only = 0
        BEGIN
            SELECT
                @sql = N'
UPDATE
    ci
SET
    ci.after_mb = s.index_mb
FROM #compact_indexes AS ci
JOIN
(
    SELECT
        p.object_id,
        p.index_id,
        index_mb = SUM(a.total_pages) / 128.0
    FROM ' + @database_name_quoted + N'.sys.partitions AS p
    JOIN ' + @database_name_quoted + N'.sys.allocation_units AS a
      ON a.container_id = p.partition_id
    GROUP BY
        p.object_id,
        p.index_id
) AS s
  ON  s.object_id = ci.object_id
  AND s.index_id = ci.index_id
OPTION(RECOMPILE);';

            EXECUTE sys.sp_executesql
                @sql;

            SELECT
                @compact_saved_mb = ISNULL(SUM(ci.before_mb - ci.after_mb), 0)
            FROM #compact_indexes AS ci;

            SELECT
                @compact_saved_text = CONVERT(nvarchar(30), @compact_saved_mb);
        END;

        SELECT
            ci.table_name,
            ci.index_id,
            ci.before_mb,
            ci.after_mb,
            saved_mb = ci.before_mb - ci.after_mb,
            ci.seconds
        FROM #compact_indexes AS ci
        ORDER BY
            ci.table_mb DESC,
            ci.table_name,
            ci.index_id;

        IF @report_only = 0
        BEGIN
            IF @compact_failed > 0
            BEGIN
                SELECT
                    @compact_failed_text =
                        N'. ' +
                        CONVERT(nvarchar(20), @compact_failed) +
                        N' of ' +
                        CONVERT(nvarchar(20), @compact_indexes) +
                        N' indexes failed to compact';
            END;

            RAISERROR('Compacting finished: %s MB given back inside Query Store%s', 0, 1, @compact_saved_text, @compact_failed_text) WITH NOWAIT;
        END;
    END;

END;
GO
