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
██╗  ██╗███████╗ █████╗ ██╗  ████████╗██╗  ██╗
██║  ██║██╔════╝██╔══██╗██║  ╚══██╔══╝██║  ██║
███████║█████╗  ███████║██║     ██║   ███████║
██╔══██║██╔══╝  ██╔══██║██║     ██║   ██╔══██║
██║  ██║███████╗██║  ██║███████╗██║   ██║  ██║
╚═╝  ╚═╝╚══════╝╚═╝  ╚═╝╚══════╝╚═╝   ╚═╝  ╚═╝

██████╗  █████╗ ██████╗ ███████╗███████╗██████╗
██╔══██╗██╔══██╗██╔══██╗██╔════╝██╔════╝██╔══██╗
██████╔╝███████║██████╔╝███████╗█████╗  ██████╔╝
██╔═══╝ ██╔══██║██╔══██╗╚════██║██╔══╝  ██╔══██╗
██║     ██║  ██║██║  ██║███████║███████╗██║  ██║
╚═╝     ╚═╝  ╚═╝╚═╝  ╚═╝╚══════╝╚══════╝╚═╝  ╚═╝


Copyright 2027 Darling Data, LLC
https://www.erikdarling.com/

For usage and licensing details, run:
EXECUTE sp_HealthParser
    @help = 1;

For working through errors:
EXECUTE sp_HealthParser
    @debug = 1;

For support, head over to GitHub:
https://code.erikdarling.com
*/

IF OBJECT_ID(N'dbo.sp_HealthParser', N'P') IS NULL
   BEGIN
       EXECUTE (N'CREATE PROCEDURE dbo.sp_HealthParser AS RETURN 138;');
   END;
GO

ALTER PROCEDURE
    dbo.sp_HealthParser
(
    @what_to_check varchar(10) = 'all', /*Specify which portion of the data to check*/
    @start_date datetimeoffset(7) = NULL, /*Begin date for events*/
    @end_date datetimeoffset(7) = NULL, /*End date for events*/
    @warnings_only bit = 0, /*Only show results from recorded warnings*/
    @database_name sysname = NULL, /*Filter to a specific database for blocking*/
    @wait_duration_ms bigint = 500, /*Minimum duration to show query waits*/
    @wait_round_interval_minutes bigint = 60, /*Nearest interval to round wait stats to*/
    @skip_locks bit = 0, /*Skip the blocking and deadlocks*/
    @skip_waits bit = 0, /*Skip the wait stats*/
    @use_ring_buffer bit = 0, /*Use ring_buffer target instead of file target for system_health session*/
    @pending_task_threshold integer = 10, /*Minimum number of pending tasks to care about*/
    @log_to_table bit = 0, /*enable logging to permanent tables*/
    @log_database_name sysname = NULL, /*database to store logging tables*/
    @log_schema_name sysname = NULL, /*schema to store logging tables*/
    @log_table_name_prefix sysname = 'HealthParser', /*prefix for all logging tables*/
    @log_retention_days integer = 30, /*Number of days to keep logs, 0 = keep indefinitely*/
    @debug bit = 0, /*Select from temp tables to get event data in raw xml*/
    @help bit = 0, /*Get help*/
    @version varchar(30) = NULL OUTPUT, /*Script version*/
    @version_date datetime = NULL OUTPUT /*Script date*/
)
WITH
RECOMPILE
AS
BEGIN
    SET STATISTICS XML OFF;
    SET NOCOUNT ON;
    SET XACT_ABORT OFF;
    SET IMPLICIT_TRANSACTIONS OFF; /*a caller with it on would be left with an open transaction*/
    SET ROWCOUNT 0; /*A caller's ROWCOUNT would cut the events that are collected*/
    SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

    SELECT
        @version = '4.0',
        @version_date = '20270101';

    IF @help = 1
    BEGIN
        SELECT
            introduction =
                'hi, i''m sp_HealthParser!' UNION ALL
        SELECT  'you can use me to examine the contents of the system_health extended event session' UNION ALL
        SELECT  'i apologize if i take a long time, i have to do a lot of XML processing' UNION ALL
        SELECT  'you got me from https://code.erikdarling.com' UNION ALL
        SELECT  'from your loving sql server consultant, erik darling: https://erikdarling.com';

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
                    WHEN N'@what_to_check' THEN N'areas of system health to check'
                    WHEN N'@start_date' THEN N'earliest date to show data for; a value without an offset (or with +00:00) is server local time, like the output; converted to UTC internally'
                    WHEN N'@end_date' THEN N'latest date to show data for; a value without an offset (or with +00:00) is server local time, like the output; converted to UTC internally'
                    WHEN N'@warnings_only' THEN N'only show rows where a warning or error was reported (the blocked process report is not filtered); memory broker rows count as a warning only when the notification is SHRINK'
                    WHEN N'@database_name' THEN N'database name to show blocking events, deadlocks and their plans for'
                    WHEN N'@wait_duration_ms' THEN N'minimum wait duration; also the minimum average for waits by duration, so waits with a large total and a short average show only in waits by count'
                    WHEN N'@wait_round_interval_minutes' THEN N'interval to round minutes to for wait stats'
                    WHEN N'@skip_locks' THEN N'skip the blocking and deadlocking section'
                    WHEN N'@skip_waits' THEN N'skip the wait stats section'
                    WHEN N'@use_ring_buffer' THEN N'use ring_buffer target instead of file target for faster collection'
                    WHEN N'@pending_task_threshold' THEN N'minimum number of pending tasks to display'
                    WHEN N'@log_to_table' THEN N'enable logging to permanent tables instead of returning results; each logging table keeps the UTC time of every event in event_time_utc, and each run logs only events newer than the newest one stored there, so a daylight saving change cannot lose or repeat events; a waits time bucket that one run found still open is logged by the next run, also when it is from before @start_date'
                    WHEN N'@log_database_name' THEN N'database to store logging tables'
                    WHEN N'@log_schema_name' THEN N'schema to store logging tables'
                    WHEN N'@log_table_name_prefix' THEN N'prefix for all logging tables'
                    WHEN N'@log_retention_days' THEN N'how many days of data to retain'
                    WHEN N'@version' THEN N'OUTPUT; for support'
                    WHEN N'@version_date' THEN N'OUTPUT; for support'
                    WHEN N'@help' THEN N'how you got here'
                    WHEN N'@debug' THEN N'prints dynamic sql, selects from temp tables'
                END,
            valid_inputs =
                CASE
                    ap.name
                    WHEN N'@what_to_check' THEN N'all, waits, disk, cpu, memory, system, locking (also accepts wait, blocking, blocks, deadlock, deadlocks, lock, locks)'
                    WHEN N'@start_date' THEN N'a reasonable date'
                    WHEN N'@end_date' THEN N'a reasonable date'
                    WHEN N'@warnings_only' THEN N'NULL, 0, 1'
                    WHEN N'@database_name' THEN N'the name of a database'
                    WHEN N'@wait_duration_ms' THEN N'the minimum duration of a wait for queries with interesting waits, and the minimum average wait for waits by duration'
                    WHEN N'@wait_round_interval_minutes' THEN N'interval to round minutes to for top wait stats by count and duration'
                    WHEN N'@skip_locks' THEN N'0 or 1'
                    WHEN N'@skip_waits' THEN N'0 or 1'
                    WHEN N'@use_ring_buffer' THEN N'0 or 1'
                    WHEN N'@pending_task_threshold' THEN N'a valid integer'
                    WHEN N'@log_to_table' THEN N'0 or 1'
                    WHEN N'@log_database_name' THEN N'any valid database name'
                    WHEN N'@log_schema_name' THEN N'any valid schema name'
                    WHEN N'@log_table_name_prefix' THEN N'any valid identifier, 111 characters or fewer'
                    WHEN N'@log_retention_days' THEN N'a positive integer, or 0 to keep logs indefinitely'
                    WHEN N'@version' THEN N'none'
                    WHEN N'@version_date' THEN N'none'
                    WHEN N'@help' THEN N'0 or 1'
                    WHEN N'@debug' THEN N'0 or 1'
                END,
            defaults =
                CASE
                    ap.name
                    WHEN N'@what_to_check' THEN N'all'
                    WHEN N'@start_date' THEN N'seven days before @end_date or now, whichever is earlier'
                    WHEN N'@end_date' THEN N'current date'
                    WHEN N'@warnings_only' THEN N'0'
                    WHEN N'@database_name' THEN N'NULL'
                    WHEN N'@wait_duration_ms' THEN N'500'
                    WHEN N'@wait_round_interval_minutes' THEN N'60'
                    WHEN N'@skip_locks' THEN N'0'
                    WHEN N'@skip_waits' THEN N'0'
                    WHEN N'@use_ring_buffer' THEN N'0'
                    WHEN N'@pending_task_threshold' THEN N'10'
                    WHEN N'@log_to_table' THEN N'0'
                    WHEN N'@log_database_name' THEN N'NULL (current database)'
                    WHEN N'@log_schema_name' THEN N'NULL (dbo)'
                    WHEN N'@log_table_name_prefix' THEN N'HealthParser'
                    WHEN N'@log_retention_days' THEN N'30'
                    WHEN N'@version' THEN N'none; OUTPUT'
                    WHEN N'@version_date' THEN N'none; OUTPUT'
                    WHEN N'@help' THEN N'0'
                    WHEN N'@debug' THEN N'0'
                END
        FROM sys.all_parameters AS ap
        JOIN sys.all_objects AS o
          ON ap.object_id = o.object_id
        JOIN sys.types AS t
          ON  ap.system_type_id = t.system_type_id
          AND ap.user_type_id = t.user_type_id
        WHERE o.name = N'sp_HealthParser'
        ORDER BY
            ap.parameter_id
        OPTION(RECOMPILE);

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
', 0, 0) WITH NOWAIT;

        RETURN;
    END; /*End help section*/

    IF @debug = 1
    BEGIN
        RAISERROR('Declaring variables', 0, 0) WITH NOWAIT;
    END;

    DECLARE
        @sql nvarchar(max) =
            N'',
        @params nvarchar(max) =
            N'@start_date datetimeoffset(7),
              @end_date datetimeoffset(7),
              @file_pattern nvarchar(4000)',
        @azure bit  =
            CASE
                WHEN
                    CONVERT
                    (
                        integer,
                        SERVERPROPERTY('EngineEdition')
                    ) = 5
                THEN 1
                ELSE 0
            END,
        @azure_msg nchar(1),
        @mi bit  =
            CASE
                WHEN
                    CONVERT
                    (
                        integer,
                        SERVERPROPERTY('EngineEdition')
                    ) = 8
                THEN 1
                ELSE 0
            END,
        @mi_msg nchar(1),
        @dbid integer =
            DB_ID(@database_name),
        @timestamp_utc_mode tinyint,
        @sql_template nvarchar(max) = N'',
        @time_filter nvarchar(max) = N'',
        @error_filter nvarchar(max) = N'',
        @cross_apply nvarchar(max) = N'',
        @collection_cursor CURSOR,
        @area_name varchar(20),
        @object_name sysname,
        @temp_table sysname,
        @insert_list sysname,
        @collection_sql nvarchar(max),
        @one_pass_template nvarchar(max) = N'',
        @copy_template nvarchar(max) = N'',
        @object_list nvarchar(max) = N'',
        @event_tables integer = 0,
        @busy_event_tables integer = 0,
        @one_pass bit = 0,
        @ring_buffer_events integer,
        @ring_buffer_shown integer,
        @ring_buffer_oldest datetime2(7), /*UTC*/
        @ring_buffer_oldest_local nvarchar(19),
        /*
        Log to table stuff.

        These hold fully-qualified, QUOTENAME'd three-part names, not
        single identifiers — each part can quote out to 258 characters
        (128 doubled brackets plus delimiters), so three parts and two
        dots need 776. sysname silently truncated long-but-legal names
        and the resulting CREATE TABLE failed.
        */
        @log_table_significant_waits nvarchar(776),
        @log_table_waits_by_count nvarchar(776),
        @log_table_waits_by_duration nvarchar(776),
        @log_table_io_issues nvarchar(776),
        @log_table_cpu_tasks nvarchar(776),
        @log_table_memory_conditions nvarchar(776),
        @log_table_memory_broker nvarchar(776),
        @log_table_memory_node_oom nvarchar(776),
        @log_table_system_health nvarchar(776),
        @log_table_scheduler_issues nvarchar(776),
        @log_table_severe_errors nvarchar(776),
        @log_table_pending_tasks nvarchar(776),
        @log_table_blocking nvarchar(776),
        @log_table_deadlocks nvarchar(776),
        @cleanup_date datetime2(7),
        @check_sql nvarchar(max) = N'',
        @create_sql nvarchar(max) = N'',
        @insert_sql nvarchar(max) = N'',
        @log_database_schema nvarchar(1024),
        @max_event_time_utc datetime2(7),
        @fallback_date_utc datetime2(7),
        @fallback_date_waits_utc datetime2(7),
        @complete_date_utc datetime2(7),
        @waits_start_date datetimeoffset(7), /*Where the read of the waits snapshots starts*/
        @waits_read_back bit = 0, /*1 when the waits start before @start_date, to log a bucket that the last run put off*/
        @read_start_date datetimeoffset(7),
        @oldest_file_sql nvarchar(max) = N'',
        @oldest_file sysname, /*The name of the oldest system_health file*/
        @oldest_file_ticks bigint, /*Its start in UTC, in units of 100ns since 1601, from its name*/
        @oldest_file_date datetime2(0), /*UTC*/
        @oldest_file_date_local nvarchar(19),
        @event_file_count bigint,
        @max_rollover_files bigint,
        @dsql nvarchar(max) = N'',
        @mdsql_template nvarchar(max) = N'',
        @mdsql_execute nvarchar(max) = N'',
        @start_date_debug nvarchar(50),
        @end_date_debug nvarchar(50),
        @server_time_zone sysname = NULL,
        @start_date_local datetime2(7), /*The window in server local time, for messages*/
        @end_date_local datetime2(7),
        @file_pattern nvarchar(4000) = N'system_health*.xel',
        @target_data nvarchar(max),
        @target_file nvarchar(4000),
        @target_file_start bigint,
        @errorlog_folder nvarchar(4000),
        @target_name sysname,
        @session_running bit = 0,
        @target_found bit = 0,
        @read_error integer = 0,
        @permission_name sysname;

    IF @azure = 1
    BEGIN
        RAISERROR('This won''t work in Azure because it''s horrible', 11, 1) WITH NOWAIT;
        RETURN;
    END;

    IF @debug = 1
    BEGIN
        RAISERROR('Fixing parameters and variables', 0, 0) WITH NOWAIT;
    END;

    /*
    Get the server's time zone name, so a local date is converted with the
    UTC offset in effect on that date, not today's offset. Without it, a
    July date read in winter was off by the daylight saving hour, and a
    window across a daylight saving change had the wrong length (#1003).
    The event times in the results get the same treatment below.

    CURRENT_TIMEZONE_ID() exists only on SQL Server 2022 and later and in
    Azure, so it is called in dynamic SQL: in static code the procedure
    would not compile on older versions. On older versions
    @server_time_zone stays NULL and local times use the current UTC
    difference, as before.
    */
    IF
    (
        @mi = 1
     OR CONVERT
        (
            integer,
            PARSENAME
            (
                CONVERT
                (
                    sysname,
                    SERVERPROPERTY('ProductVersion')
                ),
                4
            )
        ) >= 16
    )
    BEGIN
        EXECUTE sys.sp_executesql
            N'
            SELECT
                @server_time_zone =
                    CURRENT_TIMEZONE_ID();
            ',
            N'@server_time_zone sysname OUTPUT',
            @server_time_zone OUTPUT;

        /*Only a name AT TIME ZONE accepts is used*/
        IF NOT EXISTS
        (
            SELECT
                1/0
            FROM sys.time_zone_info AS tzi
            WHERE tzi.name = @server_time_zone
        )
        BEGIN
            SELECT
                @server_time_zone = NULL;
        END;
    END;

    /*The window starts seven days before @end_date, which needs that much room*/
    IF  @start_date IS NULL
    AND @end_date < '00010109'
    BEGIN
        RAISERROR('@end_date is too early to start the window seven days before it. Pass @start_date too.', 16, 1) WITH NOWAIT;
        RETURN;
    END;

    /*
    Normalize dates to UTC offset for comparison with system_health events.
    When dates are NULL, use SYSUTCDATETIME(), which is already UTC.

    The results show event times in server local time, so a date passed
    without an offset is read as server local time too, the same way
    sp_QuickieStore and sp_HumanEventsBlockViewer read plain dates.
    It used to be read as UTC, so a window copied from the output missed
    its own events by the UTC offset. A plain value converts to
    datetimeoffset with an offset of +00:00, so an explicit +00:00 also
    reads as local; pass any other offset to give an exact instant.
    SWITCHOFFSET then converts to UTC.

    With the server's time zone known, AT TIME ZONE gives the local value
    the offset in effect on that date (#1003). It is converted to
    datetime2 first: AT TIME ZONE on a datetimeoffset would treat it as a
    UTC time. A local time skipped by a daylight saving change moves
    forward, and a repeated local time takes the offset from before the
    change. Without the time zone, it gets the server's current UTC
    offset.
    */
    SELECT
        @start_date =
            SWITCHOFFSET
            (
                CASE
                    WHEN DATEPART(TZOFFSET, @start_date) = 0
                    AND  @server_time_zone IS NOT NULL
                    THEN
                        CONVERT(datetime2(7), @start_date) AT TIME ZONE @server_time_zone
                    WHEN DATEPART(TZOFFSET, @start_date) = 0
                    THEN
                        TODATETIMEOFFSET
                        (
                            CONVERT(datetime2(7), @start_date),
                            DATEPART(TZOFFSET, SYSDATETIMEOFFSET())
                        )
                    ELSE @start_date
                END,
                '+00:00'
            ),
        @end_date =
            ISNULL
            (
                SWITCHOFFSET
                (
                    CASE
                        WHEN DATEPART(TZOFFSET, @end_date) = 0
                        AND  @server_time_zone IS NOT NULL
                        THEN
                            CONVERT(datetime2(7), @end_date) AT TIME ZONE @server_time_zone
                        WHEN DATEPART(TZOFFSET, @end_date) = 0
                        THEN
                            TODATETIMEOFFSET
                            (
                                CONVERT(datetime2(7), @end_date),
                                DATEPART(TZOFFSET, SYSDATETIMEOFFSET())
                            )
                        ELSE @end_date
                    END,
                    '+00:00'
                ),
                SYSUTCDATETIME()
            ),
        @wait_round_interval_minutes = /*do this i guess?*/
            CASE
                WHEN @wait_round_interval_minutes < 1
                THEN 1
                ELSE @wait_round_interval_minutes
            END,
        @azure_msg =
            CONVERT(nchar(1), @azure),
        @mi_msg =
            CONVERT(nchar(1), @mi),
        @timestamp_utc_mode =
            CASE
                WHEN EXISTS
                (
                    SELECT
                        1/0
                    FROM sys.all_columns AS ac
                    WHERE ac.object_id = OBJECT_ID(N'sys.fn_xe_file_target_read_file')
                    AND   ac.name = N'timestamp_utc'
                )
                THEN 1 +
                    CASE
                        WHEN
                            PARSENAME
                            (
                                CONVERT
                                (
                                    sysname,
                                    SERVERPROPERTY('PRODUCTVERSION')
                                ),
                                4
                            ) > 16
                        THEN 1
                        ELSE 0
                    END +
                    CASE
                        WHEN @mi = 1
                        THEN 1
                        ELSE 0
                    END
                ELSE 0
            END,
        @sql_template += N'
    INSERT INTO
        {temp_table}
    WITH
        (TABLOCK)
    (
        {insert_list}
    )
    SELECT
        {object_name} =
            ISNULL
            (
                xml.{object_name},
                CONVERT(xml, N''<event>event</event>'')
            )
    FROM
    (
        SELECT
            {object_name} =
                TRY_CAST(fx.event_data AS xml)
        FROM sys.fn_xe_file_target_read_file(@file_pattern, NULL, NULL, NULL) AS fx
        WHERE fx.object_name = N''{object_name}'' {time_filter}{error_filter}
    ) AS xml
    {cross_apply}
    OPTION(RECOMPILE);
',
        /*
        {table_check_literal} and {table_check} carry the same table
        name, but one lands inside a quoted string and the other is an
        identifier. A name containing a single quote (legal in delimited
        identifiers) is fine in the identifier position and fatal in the
        literal one unless its quotes are doubled — so the literal
        placeholder gets the quote-doubled value at every substitution
        site, and they cannot share a placeholder.
        */
        /*
        @fallback_date_utc covers the first logging run against empty
        tables. It used to be UTC now minus one day, which ignored
        @start_date and was compared with event_time columns stored in
        server local time, so a first run west of UTC logged only the
        last 19 hours or so. It is now the start of the requested
        window (set below).

        The high-water mark is kept in UTC. Event times are shown in
        server local time, converted with the offset in force when the
        procedure runs, so a daylight saving change moved the stored
        local maximum an hour away from the events it was compared
        with: an hour of events was never logged after the clocks went
        back, and an hour was logged twice after they went forward.
        event_time_utc holds the raw UTC time, and the comparison uses it.

        Rows logged before event_time_utc existed have no value in it.
        For a table with no UTC value yet, the local maximum is
        converted back with the current offset, which is exactly what
        the old comparison did, so the first run after an upgrade
        neither reloads nor skips history. From then on the rows carry
        a UTC value.
        */
        @mdsql_template = N'
    IF OBJECT_ID(N''{table_check_literal}'', ''U'') IS NOT NULL
    BEGIN
        SELECT
            @max_event_time_utc = MAX(l.event_time_utc)
        FROM {table_check} AS l;

        IF @max_event_time_utc IS NULL
        BEGIN
            SELECT
                @max_event_time_utc =
                    DATEADD
                    (
                        MINUTE,
                        0 - DATEDIFF
                            (
                                MINUTE,
                                GETUTCDATE(),
                                SYSDATETIME()
                            ),
                        MAX(l.{date_column})
                    )
            FROM {table_check} AS l;
        END;

        SELECT
            @max_event_time_utc =
                ISNULL
                (
                    @max_event_time_utc,
                    @fallback_date_utc
                );
    END;
';

    /*Without a start date, the window is the seven days before its end, or before now if the end is later*/
    IF @start_date IS NULL
    BEGIN
        SELECT
            @start_date =
                DATEADD
                (
                    DAY,
                    -7,
                    CASE
                        WHEN @end_date > SYSUTCDATETIME()
                        THEN SYSUTCDATETIME()
                        ELSE @end_date
                    END
                );
    END;

    SELECT
        @start_date_local =
            CONVERT
            (
                datetime2(7),
                CASE
                    WHEN @server_time_zone IS NOT NULL
                    THEN @start_date AT TIME ZONE @server_time_zone
                    ELSE SWITCHOFFSET(@start_date, DATEPART(TZOFFSET, SYSDATETIMEOFFSET()))
                END
            ),
        @end_date_local =
            CONVERT
            (
                datetime2(7),
                CASE
                    WHEN @server_time_zone IS NOT NULL
                    THEN @end_date AT TIME ZONE @server_time_zone
                    ELSE SWITCHOFFSET(@end_date, DATEPART(TZOFFSET, SYSDATETIMEOFFSET()))
                END
            );

    IF @start_date > @end_date
    BEGIN
        SELECT
            @start_date_debug = CONVERT(nvarchar(19), @start_date_local, 121),
            @end_date_debug = CONVERT(nvarchar(19), @end_date_local, 121);

        RAISERROR('@start_date (%s) is after @end_date (%s), both in server local time.', 16, 1, @start_date_debug, @end_date_debug) WITH NOWAIT;
        RETURN;
    END;

    SELECT
        @start_date_debug = @start_date,
        @end_date_debug = @end_date,
        @waits_start_date = @start_date,
        @fallback_date_utc =
            CONVERT
            (
                datetime2(7),
                SWITCHOFFSET
                (
                    @start_date,
                    '+00:00'
                )
            );

    IF @timestamp_utc_mode = 0
    BEGIN
        /* Pre-2017 handling */
        SET @time_filter = N'';
        SET @cross_apply = N'CROSS APPLY xml.{object_name}.nodes(''/event'') AS e(x)
CROSS APPLY (SELECT x.value( ''(@timestamp)[1]'', ''datetimeoffset'' )) ca ([utc_timestamp])
WHERE ca.utc_timestamp >= @start_date
AND   ca.utc_timestamp < @end_date';
    END;
    ELSE
    BEGIN
        /*
        2017+ handling. Use the same half-open (>= @start_date AND
        < @end_date) shape as the pre-2017 branch so an event captured
        at exactly @end_date is not included on 2017+ while excluded
        on pre-2017 — previously BETWEEN meant a closed interval on
        2017+ and a row at the boundary could appear or not depending
        on which branch ran.
        */
        SET @cross_apply = N'CROSS APPLY xml.{object_name}.nodes(''/event'') AS e(x)';

        IF @timestamp_utc_mode = 1
            SET @time_filter = N'
    AND   CONVERT(datetimeoffset(7), fx.timestamp_utc) >= @start_date
    AND   CONVERT(datetimeoffset(7), fx.timestamp_utc) <  @end_date';
        ELSE
            SET @time_filter = N'
    AND   fx.timestamp_utc >= @start_date
    AND   fx.timestamp_utc <  @end_date';
    END;

    SET @sql_template =
        REPLACE
        (
            REPLACE
            (
                @sql_template,
                '{time_filter}',
                @time_filter
            ),
            '{cross_apply}',
            @cross_apply
        );

    /*
    SQL Server 2016 only: when more than one event type is needed, the files
    are read once for all of them into #xe_events, and @copy_template moves
    each type into its own table. Same filters and conversion as
    @sql_template.
    */
    SELECT
        @one_pass_template = N'
    INSERT INTO
        #xe_events
    WITH
        (TABLOCK)
    (
        object_name,
        event_data
    )
    SELECT
        xml.object_name,
        event_data =
            ISNULL
            (
                xml.event_data,
                CONVERT(xml, N''<event>event</event>'')
            )
    FROM
    (
        SELECT
            fx.object_name,
            event_data =
                TRY_CAST(fx.event_data AS xml)
        FROM sys.fn_xe_file_target_read_file(@file_pattern, NULL, NULL, NULL) AS fx
        WHERE fx.object_name IN ({object_list}) ' +
        @time_filter + N'
        AND
        (
             fx.object_name <> N''error_reported''
          OR (1 = 1{error_filter})
        )
    ) AS xml
    ' +
    REPLACE
    (
        @cross_apply,
        '{object_name}',
        'event_data'
    ) + N'
    OPTION(RECOMPILE);
',
        @copy_template = N'
    INSERT INTO
        {temp_table}
    WITH
        (TABLOCK)
    (
        {insert_list}
    )
    SELECT
        xe.event_data
    FROM #xe_events AS xe
    WHERE xe.object_name = N''{object_name}''
    OPTION(RECOMPILE);
';

    /*If any parameters that expect non-NULL default values get passed in with NULLs, fix them*/
    SELECT
        @what_to_check = LOWER(ISNULL(@what_to_check, 'all') COLLATE Latin1_General_100_CI_AS),
        @warnings_only = ISNULL(@warnings_only, 0),
        @wait_duration_ms = ISNULL(@wait_duration_ms, 500),
        @wait_round_interval_minutes = ISNULL(@wait_round_interval_minutes, 60),
        @skip_locks = ISNULL(@skip_locks, 0),
        @skip_waits = ISNULL(@skip_waits, 0),
        @use_ring_buffer = ISNULL(@use_ring_buffer, 0),
        @pending_task_threshold = ISNULL(@pending_task_threshold, 10);

    /*Validate what to check*/
    IF @what_to_check NOT IN
        (
            'all',
            'cpu',
            'disk',
            'locking',
            'memory',
            'system',
            'waits'
        )
    BEGIN
        SELECT
            @what_to_check =
                CASE
                    WHEN @what_to_check = 'wait'
                    THEN 'waits'
                    WHEN @what_to_check IN
                         (
                           'blocking', 'blocks',
                           'deadlock', 'deadlocks',
                           'lock', 'locks'
                         )
                    THEN 'locking'
                    ELSE @what_to_check
                END;
    END;

    /*
    Anything else used to fall back to 'all' without a word, which ran
    the full (and slowest) check for a typo. Say what is valid instead.
    */
    IF @what_to_check NOT IN
        (
            'all',
            'cpu',
            'disk',
            'locking',
            'memory',
            'system',
            'waits'
        )
    BEGIN
        RAISERROR('@what_to_check = ''%s'' is not valid. Use all, waits, disk, cpu, memory, system, or locking (wait, blocking, blocks, deadlock, deadlocks, lock, and locks also work).', 11, 1, @what_to_check) WITH NOWAIT;
        RETURN;
    END;

    /* Validate logging parameters */
    IF @log_to_table = 1
    BEGIN
        SELECT
            /* Default database name to current database if not specified */
            @log_database_name = ISNULL(@log_database_name, DB_NAME()),
            /* Default schema name to dbo if not specified */
            @log_schema_name = ISNULL(@log_schema_name, N'dbo'),
            /* An explicit NULL prefix walks past the length guard and QUOTENAME(NULL) silently no-ops every logging table */
            @log_table_name_prefix = ISNULL(@log_table_name_prefix, N'HealthParser'),
            @log_retention_days =
                CASE
                    WHEN @log_retention_days < 0
                    THEN ABS(@log_retention_days)
                    ELSE @log_retention_days
                END;

        /*
        The first run against an empty log table starts at
        @fallback_date_utc. A table can be empty because the retention
        cleanup deleted its rows, so never start further back than the
        retention period, or the expired events are logged again.
        */
        IF  @log_retention_days > 0
        AND @fallback_date_utc < DATEADD(DAY, -@log_retention_days, SYSUTCDATETIME())
        BEGIN
            SELECT
                @fallback_date_utc =
                    DATEADD(DAY, -@log_retention_days, SYSUTCDATETIME());
        END;

        /*
        A run puts off the waits buckets that ended less than 2 minutes ago
        (see @complete_date_utc below). When the next run starts where that
        one ended, those buckets start before its @start_date. So when the
        waits tables are already there, the waits start 2 minutes earlier.
        */
        IF  @what_to_check IN ('all', 'waits')
        AND @skip_waits = 0
        AND @fallback_date_utc > '19000102'
        AND OBJECT_ID
            (
                QUOTENAME(@log_database_name) +
                N'.' +
                QUOTENAME(@log_schema_name) +
                N'.' +
                QUOTENAME(@log_table_name_prefix + N'_WaitsByCount'),
                N'U'
            ) IS NOT NULL
        BEGIN
            SELECT
                @waits_read_back = 1,
                @fallback_date_waits_utc =
                    DATEADD(MINUTE, -2, @fallback_date_utc);
        END;

        /*
        The two waits tables hold one row per time bucket, stamped with
        the bucket start. Round their start point down to the bucket
        size, in server local time like the buckets, so the bucket that
        contains it is logged too. It is 100ns less, because only rows
        newer than it are logged.
        */
        SELECT
            @fallback_date_waits_utc =
                CASE
                    WHEN @server_time_zone IS NULL
                    THEN
                        CONVERT
                        (
                            datetime2(7),
                            DATEADD
                            (
                                MINUTE,
                                DATEDIFF
                                (
                                    MINUTE,
                                    '19000101',
                                    DATEADD
                                    (
                                        MINUTE,
                                        DATEDIFF
                                        (
                                            MINUTE,
                                            GETUTCDATE(),
                                            SYSDATETIME()
                                        ),
                                        ISNULL(@fallback_date_waits_utc, @fallback_date_utc)
                                    )
                                ) / @wait_round_interval_minutes *
                                    @wait_round_interval_minutes,
                                '19000101'
                            )
                        )
                    ELSE
                        CONVERT
                        (
                            datetime2(7),
                            SWITCHOFFSET
                            (
                                CONVERT
                                (
                                    datetime2(7),
                                    DATEADD
                                    (
                                        MINUTE,
                                        DATEDIFF
                                        (
                                            MINUTE,
                                            '19000101',
                                            CONVERT
                                            (
                                                datetime2(7),
                                                ISNULL(@fallback_date_waits_utc, @fallback_date_utc) AT TIME ZONE 'UTC' AT TIME ZONE @server_time_zone
                                            )
                                        ) / @wait_round_interval_minutes *
                                            @wait_round_interval_minutes,
                                        '19000101'
                                    )
                                ) AT TIME ZONE @server_time_zone,
                                '+00:00'
                            )
                        )
                END;

        /* The NULL branch above is still in server local time */
        IF @server_time_zone IS NULL
        BEGIN
            SELECT
                @fallback_date_waits_utc =
                    DATEADD
                    (
                        MINUTE,
                        0 - DATEDIFF
                            (
                                MINUTE,
                                GETUTCDATE(),
                                SYSDATETIME()
                            ),
                        @fallback_date_waits_utc
                    );
        END;

        IF  @waits_read_back = 1
        AND @fallback_date_waits_utc < CONVERT(datetime2(7), @start_date)
        BEGIN
            SELECT
                @waits_start_date =
                    TODATETIMEOFFSET(@fallback_date_waits_utc, '+00:00');
        END;

        /*
        A waits bucket is logged once, so it must be complete: it has to
        end by @end_date, and at least 2 minutes ago, because
        system_health writes its file with a delay.
        */
        SELECT
            @fallback_date_waits_utc =
                DATEADD(NANOSECOND, -100, @fallback_date_waits_utc),
            @complete_date_utc =
                CASE
                    WHEN CONVERT(datetime2(7), @end_date) < DATEADD(MINUTE, -2, SYSUTCDATETIME())
                    THEN CONVERT(datetime2(7), @end_date)
                    ELSE DATEADD(MINUTE, -2, SYSUTCDATETIME())
                END;

        /*
        QUOTENAME returns NULL for any input over 128 characters, and a
        NULL name turns @create_sql NULL, which sys.sp_executesql runs
        as a silent no-op — no table, no error, no logging. The longest
        suffix appended to the prefix is _SignificantWaits (17), so the
        prefix must leave room for it. Fail loudly up front instead.
        */
        IF LEN(@log_table_name_prefix) > 111
        BEGIN
            RAISERROR('@log_table_name_prefix is limited to 111 characters, so the longest table name suffix (_SignificantWaits) still fits in an identifier. Shorten it and run me again.', 11, 1) WITH NOWAIT;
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
            RAISERROR('The specified logging database %s does not exist. Fix @log_database_name and run me again.', 11, 1, @log_database_name) WITH NOWAIT;
            RETURN;
        END;

        SET
            @log_database_schema =
                QUOTENAME(@log_database_name) +
                N'.' +
                QUOTENAME(@log_schema_name) +
                N'.';

        /* Generate fully qualified table names */
        SELECT
            @log_table_significant_waits =
                @log_database_schema +
                QUOTENAME(@log_table_name_prefix + N'_SignificantWaits'),
            @log_table_waits_by_count =
                @log_database_schema +
                QUOTENAME(@log_table_name_prefix + N'_WaitsByCount'),
            @log_table_waits_by_duration =
                @log_database_schema +
                QUOTENAME(@log_table_name_prefix + N'_WaitsByDuration'),
            @log_table_io_issues =
                @log_database_schema +
                QUOTENAME(@log_table_name_prefix + N'_IOIssues'),
            @log_table_cpu_tasks =
                @log_database_schema +
                QUOTENAME(@log_table_name_prefix + N'_CPUTasks'),
            @log_table_memory_conditions =
                @log_database_schema +
                QUOTENAME(@log_table_name_prefix + N'_MemoryConditions'),
            @log_table_memory_broker =
                @log_database_schema +
                QUOTENAME(@log_table_name_prefix + N'_MemoryBroker'),
            @log_table_memory_node_oom =
                @log_database_schema +
                QUOTENAME(@log_table_name_prefix + N'_MemoryNodeOOM'),
            @log_table_system_health =
                @log_database_schema +
                QUOTENAME(@log_table_name_prefix + N'_SystemHealth'),
            @log_table_scheduler_issues =
                @log_database_schema +
                QUOTENAME(@log_table_name_prefix + N'_SchedulerIssues'),
            @log_table_severe_errors =
                @log_database_schema +
                QUOTENAME(@log_table_name_prefix + N'_SevereErrors'),
            @log_table_pending_tasks =
                @log_database_schema +
                QUOTENAME(@log_table_name_prefix + N'_PendingTasks'),
            @log_table_blocking =
                @log_database_schema +
                QUOTENAME(@log_table_name_prefix + N'_Blocking'),
            @log_table_deadlocks =
                @log_database_schema +
                QUOTENAME(@log_table_name_prefix + N'_Deadlocks');

        /*
        Old versions of the scheduler issues table were shaped around per-scheduler
        columns (scheduler_id, status, ...) that the scheduler event never carried,
        so nothing was ever inserted into them. An empty one is dropped below and
        made again. One with rows has rows that somebody else put there: it stays,
        and the check after this one stops the run.
        */
        DECLARE
            @drop_scheduler_issues bit = 0;

        IF  OBJECT_ID(@log_table_scheduler_issues, N'U') IS NOT NULL
        AND COL_LENGTH(@log_table_scheduler_issues, N'sql_cpu_utilization') IS NULL
        AND NOT EXISTS
        (
            SELECT
                1/0
            FROM
            (
                VALUES
                    (N'id'),
                    (N'collection_time'),
                    (N'event_time'),
                    (N'scheduler_id'),
                    (N'cpu_id'),
                    (N'status'),
                    (N'is_online'),
                    (N'is_runnable'),
                    (N'is_running'),
                    (N'non_yielding_time_ms'),
                    (N'thread_quantum_ms')
            ) AS v (column_name)
            WHERE COL_LENGTH(@log_table_scheduler_issues, v.column_name) IS NULL
        )
        BEGIN
            SET @check_sql = N'
                IF NOT EXISTS
                (
                    SELECT
                        1/0
                    FROM ' + @log_table_scheduler_issues + N' AS si
                )
                BEGIN
                    SET @drop_scheduler_issues = 1;
                END;';

            EXECUTE sys.sp_executesql
                @check_sql,
              N'@drop_scheduler_issues bit OUTPUT',
                @drop_scheduler_issues OUTPUT;
        END;

        /*
        A table with the name of a log table can be somebody else's. Check the
        columns of every existing one before the first change, and stop if one
        is not a log table. Columns that a later version added are not in the
        lists: the upgrade steps below add them.
        A table with two lists had two layouts.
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
                            N''_SignificantWaits'',
                            N'',id,collection_time,event_time,wait_type,duration_ms,signal_duration_ms,'' +
                            N''wait_resource,query_text,session_id,''
                        ),
                        (
                            N''_WaitsByCount'',
                            N'',id,collection_time,event_time_rounded,wait_type,waits,average_wait_time_ms,'' +
                            N''max_wait_time_ms,''
                        ),
                        (
                            N''_WaitsByDuration'',
                            N'',id,collection_time,event_time_rounded,wait_type,average_wait_time_ms,'' +
                            N''max_wait_time_ms,''
                        ),
                        (
                            N''_IOIssues'',
                            N'',id,collection_time,event_time,state,ioLatchTimeouts,intervalLongIos,totalLongIos,'' +
                            N''longestPendingRequests_duration_ms,longestPendingRequests_filePath,''
                        ),
                        (
                            N''_CPUTasks'',
                            N'',id,collection_time,event_time,state,maxWorkers,workersCreated,workersIdle,'' +
                            N''tasksCompletedWithinInterval,pendingTasks,oldestPendingTaskWaitingTime,'' +
                            N''hasUnresolvableDeadlockOccurred,hasDeadlockedSchedulersOccurred,didBlockingOccur,''
                        ),
                        (
                            N''_MemoryConditions'',
                            N'',id,collection_time,event_time,lastNotification,outOfMemoryExceptions,'' +
                            N''isAnyPoolOutOfMemory,processOutOfMemoryPeriod,available_physical_memory_gb,'' +
                            N''available_virtual_memory_gb,available_paging_file_gb,working_set_gb,'' +
                            N''percent_of_committed_memory_in_ws,page_faults,system_physical_memory_high,'' +
                            N''system_physical_memory_low,process_physical_memory_low,process_virtual_memory_low,'' +
                            N''vm_reserved_gb,vm_committed_gb,locked_pages_allocated,large_pages_allocated,'' +
                            N''emergency_memory_gb,emergency_memory_in_use_gb,target_committed_gb,'' +
                            N''current_committed_gb,pages_allocated,pages_reserved,pages_free,pages_in_use,'' +
                            N''page_alloc_potential,numa_growth_phase,last_oom_factor,last_os_error,''
                        ),
                        (
                            N''_SystemHealth'',
                            N'',id,collection_time,event_time,state,spinlockBackoffs,sickSpinlockType,'' +
                            N''sickSpinlockTypeAfterAv,latchWarnings,isAccessViolationOccurred,'' +
                            N''writeAccessViolationCount,totalDumpRequests,intervalDumpRequests,'' +
                            N''nonYieldingTasksReported,pageFaults,systemCpuUtilization,sqlCpuUtilization,'' +
                            N''BadPagesDetected,BadPagesFixed,''
                        ),
                        (
                            N''_SevereErrors'',
                            N'',id,collection_time,event_time,error_number,severity,state,message,database_name,'' +
                            N''database_id,''
                        ),
                        (
                            N''_Blocking'',
                            N'',id,collection_time,event_time,currentdbname,activity,spid,ecid,query_text,'' +
                            N''wait_time_ms,status,isolation_level,transaction_count,last_transaction_started,'' +
                            N''last_transaction_completed,client_option_1,client_option_2,wait_resource,priority,'' +
                            N''log_used,client_app,host_name,login_name,process_id,scheduler_id,kpid,sbid,'' +
                            N''last_attention,xactid,currentdb,lock_timeout,host_pid,task_priority,owner_id,'' +
                            N''transaction_name,last_tran_started,xdes,lock_mode,blocked_process_report,''
                        ),
                        (
                            N''_Deadlocks'',
                            N'',id,collection_time,event_date,is_victim,database_name,current_database_name,'' +
                            N''query_text,deadlock_resources,isolation_level,lock_mode,status,wait_time,log_used,'' +
                            N''transaction_name,transaction_count,client_option_1,client_option_2,'' +
                            N''last_tran_started,last_batch_started,last_batch_completed,client_app,host_name,'' +
                            N''login_name,priority,deadlock_graph,''
                        ),
                        (
                            N''_PendingTasks'',
                            N'',id,collection_time,event_time,pending_tasks,entry_point_name,module_name,'' +
                            N''image_base,size,address,entry_point_count,''
                        ),
                        (
                            N''_MemoryBroker'',
                            N'',id,collection_time,event_time,broker_id,pool_metadata_id,delta_time,memory_ratio,'' +
                            N''new_target,overall,rate,currently_predicated,currently_allocated,'' +
                            N''previously_allocated,broker,notification,''
                        ),
                        (
                            N''_MemoryBroker'',
                            N'',id,collection_time,event_time,node_id,memory_available_gb,memory_requested_gb,'' +
                            N''memory_allocator,memory_allocation_type,memory_clerk_name,os_error,''
                        ),
                        (
                            N''_MemoryNodeOOM'',
                            N'',id,collection_time,event_time,node_id,memory_node_id,memory_utilization_pct,'' +
                            N''total_physical_memory_kb,available_physical_memory_kb,total_page_file_kb,'' +
                            N''available_page_file_kb,total_virtual_address_space_kb,'' +
                            N''available_virtual_address_space_kb,target_kb,reserved_kb,committed_kb,'' +
                            N''shared_committed_kb,awe_kb,pages_kb,failure_type,failure_value,resources,'' +
                            N''factor_text,factor_value,last_error,pool_metadata_id,is_process_in_job,'' +
                            N''is_system_physical_memory_high,is_system_physical_memory_low,'' +
                            N''is_process_physical_memory_low,is_process_virtual_memory_low,''
                        ),
                        (
                            N''_MemoryNodeOOM'',
                            N'',id,collection_time,event_time,node_id,memory_available_kb,memory_requested_kb,'' +
                            N''memory_available_mb,memory_requested_mb,memory_allocator,memory_allocation_type,'' +
                            N''memory_clerk_name,os_error,''
                        ),
                        (
                            N''_SchedulerIssues'',
                            N'',id,collection_time,event_time,sql_cpu_utilization,other_process_cpu,system_idle,'' +
                            N''memory_utilization,page_faults,working_set_delta_mb,''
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
            AND NOT
            (
                  @drop_scheduler_issues = 1
              AND t.name = @table_name + N''_SchedulerIssues''
            )
            ORDER BY
                t.name;';

        EXECUTE sys.sp_executesql
            @check_sql,
          N'@schema_name sysname,
            @table_name sysname,
            @drop_scheduler_issues bit,
            @not_a_log_table sysname OUTPUT',
            @log_schema_name,
            @log_table_name_prefix,
            @drop_scheduler_issues,
            @not_a_log_table OUTPUT;

        IF @not_a_log_table IS NOT NULL
        BEGIN
            RAISERROR(N'%s%s does not have the columns of a sp_HealthParser log table, so nothing was changed or logged. Rename that table, or use another @log_table_name_prefix or @log_schema_name.', 11, 1, @log_database_schema, @not_a_log_table) WITH NOWAIT;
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
                WHERE t.name = @table_name + N''_SignificantWaits''
                AND   s.name = @schema_name
            )
            BEGIN
                CREATE TABLE ' + @log_table_significant_waits + N'
                (
                    id bigint IDENTITY,
                    collection_time datetime2(7) NOT NULL DEFAULT SYSDATETIME(),
                    event_time datetime2(7) NULL,
                    event_time_utc datetime2(7) NULL,
                    wait_type nvarchar(60) NULL,
                    duration_ms nvarchar(30) NULL,
                    signal_duration_ms nvarchar(30) NULL,
                    wait_resource nvarchar(256) NULL,
                    query_text xml NULL,
                    session_id integer NULL,
                    PRIMARY KEY CLUSTERED (collection_time, id)
                );
                IF @debug = 1 BEGIN RAISERROR(''Created table %s for significant waits logging.'', 0, 1, N''' + REPLACE(@log_table_significant_waits, N'''', N'''''') + N''') WITH NOWAIT; END;
            END';

        EXECUTE sys.sp_executesql
            @create_sql,
          N'@schema_name sysname,
            @table_name sysname,
            @debug bit',
            @log_schema_name,
            @log_table_name_prefix,
            @debug;

        /* Create WaitsByCount table if it doesn't exist */
        SET @create_sql = N'
            IF NOT EXISTS
            (
                SELECT
                    1/0
                FROM ' + QUOTENAME(@log_database_name) + N'.sys.tables AS t
                JOIN ' + QUOTENAME(@log_database_name) + N'.sys.schemas AS s
                  ON t.schema_id = s.schema_id
                WHERE t.name = @table_name + N''_WaitsByCount''
                AND   s.name = @schema_name
            )
            BEGIN
                CREATE TABLE ' + @log_table_waits_by_count + N'
                (
                    id bigint IDENTITY,
                    collection_time datetime2(7) NOT NULL DEFAULT SYSDATETIME(),
                    event_time_rounded datetime2(7) NULL,
                    event_time_utc datetime2(7) NULL,
                    wait_type nvarchar(60) NULL,
                    waits nvarchar(30) NULL,
                    average_wait_time_ms nvarchar(30) NULL,
                    max_wait_time_ms nvarchar(30) NULL,
                    PRIMARY KEY CLUSTERED (collection_time, id)
                );
                IF @debug = 1 BEGIN RAISERROR(''Created table %s for waits by count logging.'', 0, 1, N''' + REPLACE(@log_table_waits_by_count, N'''', N'''''') + N''') WITH NOWAIT; END;
            END';

        EXECUTE sys.sp_executesql
            @create_sql,
          N'@schema_name sysname,
            @table_name sysname,
            @debug bit',
            @log_schema_name,
            @log_table_name_prefix,
            @debug;

        /* Create WaitsByDuration table if it doesn't exist */
        SET @create_sql = N'
            IF NOT EXISTS
            (
                SELECT
                    1/0
                FROM ' + QUOTENAME(@log_database_name) + N'.sys.tables AS t
                JOIN ' + QUOTENAME(@log_database_name) + N'.sys.schemas AS s
                  ON t.schema_id = s.schema_id
                WHERE t.name = @table_name + N''_WaitsByDuration''
                AND   s.name = @schema_name
            )
            BEGIN
                CREATE TABLE ' + @log_table_waits_by_duration + N'
                (
                    id bigint IDENTITY,
                    collection_time datetime2(7) NOT NULL DEFAULT SYSDATETIME(),
                    event_time_rounded datetime2(7) NULL,
                    event_time_utc datetime2(7) NULL,
                    wait_type nvarchar(60) NULL,
                    average_wait_time_ms nvarchar(30) NULL,
                    max_wait_time_ms nvarchar(30) NULL,
                    PRIMARY KEY CLUSTERED (collection_time, id)
                );
                IF @debug = 1 BEGIN RAISERROR(''Created table %s for waits by duration logging.'', 0, 1, N''' + REPLACE(@log_table_waits_by_duration, N'''', N'''''') + N''') WITH NOWAIT; END;
            END';

        EXECUTE sys.sp_executesql
            @create_sql,
          N'@schema_name sysname,
            @table_name sysname,
            @debug bit',
            @log_schema_name,
            @log_table_name_prefix,
            @debug;

        /* Create IOIssues table if it doesn't exist */
        SET @create_sql = N'
            IF NOT EXISTS
            (
                SELECT
                    1/0
                FROM ' + QUOTENAME(@log_database_name) + N'.sys.tables AS t
                JOIN ' + QUOTENAME(@log_database_name) + N'.sys.schemas AS s
                  ON t.schema_id = s.schema_id
                WHERE t.name = @table_name + N''_IOIssues''
                AND   s.name = @schema_name
            )
            BEGIN
                CREATE TABLE ' + @log_table_io_issues + N'
                (
                    id bigint IDENTITY,
                    collection_time datetime2(7) NOT NULL DEFAULT SYSDATETIME(),
                    event_time datetime2(7) NULL,
                    event_time_utc datetime2(7) NULL,
                    state nvarchar(256) NULL,
                    ioLatchTimeouts bigint NULL,
                    intervalLongIos bigint NULL,
                    totalLongIos bigint NULL,
                    longestPendingRequests_duration_ms nvarchar(30) NULL,
                    longestPendingRequests_filePath nvarchar(500) NULL,
                    PRIMARY KEY CLUSTERED (collection_time, id)
                );
                IF @debug = 1 BEGIN RAISERROR(''Created table %s for IO issues logging.'', 0, 1, N''' + REPLACE(@log_table_io_issues, N'''', N'''''') + N''') WITH NOWAIT; END;
            END';

        EXECUTE sys.sp_executesql
            @create_sql,
          N'@schema_name sysname,
            @table_name sysname,
            @debug bit',
            @log_schema_name,
            @log_table_name_prefix,
            @debug;

        /* Create CPUTasks table if it doesn't exist */
        SET @create_sql = CONVERT(nvarchar(max), N'') + N'
            IF NOT EXISTS
            (
                SELECT
                    1/0
                FROM ' + QUOTENAME(@log_database_name) + N'.sys.tables AS t
                JOIN ' + QUOTENAME(@log_database_name) + N'.sys.schemas AS s
                  ON t.schema_id = s.schema_id
                WHERE t.name = @table_name + N''_CPUTasks''
                AND   s.name = @schema_name
            )
            BEGIN
                CREATE TABLE ' + @log_table_cpu_tasks + N'
                (
                    id bigint IDENTITY,
                    collection_time datetime2(7) NOT NULL DEFAULT SYSDATETIME(),
                    event_time datetime2(7) NULL,
                    event_time_utc datetime2(7) NULL,
                    state nvarchar(256) NULL,
                    maxWorkers bigint NULL,
                    workersCreated bigint NULL,
                    workersIdle bigint NULL,
                    tasksCompletedWithinInterval bigint NULL,
                    pendingTasks bigint NULL,
                    oldestPendingTaskWaitingTime bigint NULL,
                    hasUnresolvableDeadlockOccurred bit NULL,
                    hasDeadlockedSchedulersOccurred bit NULL,
                    didBlockingOccur bit NULL,
                    pending_user_requests bigint NULL,
                    pending_entry_points nvarchar(max) NULL,
                    PRIMARY KEY CLUSTERED (collection_time, id)
                );
                IF @debug = 1 BEGIN RAISERROR(''Created table %s for CPU tasks logging.'', 0, 1, N''' + REPLACE(@log_table_cpu_tasks, N'''', N'''''') + N''') WITH NOWAIT; END;
            END;

            /*
            Tables created by older versions do not have the pending task
            columns, which replaced the _PendingTasks table. Add them.
            */
            IF NOT EXISTS
            (
                SELECT
                    1/0
                FROM ' + QUOTENAME(@log_database_name) + N'.sys.tables AS t
                JOIN ' + QUOTENAME(@log_database_name) + N'.sys.schemas AS s
                  ON s.schema_id = t.schema_id
                JOIN ' + QUOTENAME(@log_database_name) + N'.sys.columns AS c
                  ON c.object_id = t.object_id
                WHERE t.name = @table_name + N''_CPUTasks''
                AND   s.name = @schema_name
                AND   c.name = N''pending_user_requests''
            )
            BEGIN
                ALTER TABLE ' + @log_table_cpu_tasks + N'
                ADD
                    pending_user_requests bigint NULL,
                    pending_entry_points nvarchar(max) NULL;
                IF @debug = 1 BEGIN RAISERROR(''Added the pending task columns to %s.'', 0, 1, N''' + REPLACE(@log_table_cpu_tasks, N'''', N'''''') + N''') WITH NOWAIT; END;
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
        Create MemoryConditions table if it doesn't exist. Tables from
        older versions also have a name column, which was always the
        first memory report's name. It is nullable in every version, so
        the insert below, which leaves it out, works against them too.
        */
        SET @create_sql = CONVERT(nvarchar(max), N'') + N'
            IF NOT EXISTS
            (
                SELECT
                    1/0
                FROM ' + QUOTENAME(@log_database_name) + N'.sys.tables AS t
                JOIN ' + QUOTENAME(@log_database_name) + N'.sys.schemas AS s
                  ON t.schema_id = s.schema_id
                WHERE t.name = @table_name + N''_MemoryConditions''
                AND   s.name = @schema_name
            )
            BEGIN
                CREATE TABLE ' + @log_table_memory_conditions + N'
                (
                    id bigint IDENTITY,
                    collection_time datetime2(7) NOT NULL DEFAULT SYSDATETIME(),
                    event_time datetime2(7) NULL,
                    event_time_utc datetime2(7) NULL,
                    lastNotification nvarchar(128) NULL,
                    outOfMemoryExceptions bigint NULL,
                    isAnyPoolOutOfMemory bit NULL,
                    processOutOfMemoryPeriod bigint NULL,
                    available_physical_memory_gb bigint NULL,
                    available_virtual_memory_gb bigint NULL,
                    available_paging_file_gb bigint NULL,
                    working_set_gb bigint NULL,
                    percent_of_committed_memory_in_ws bigint NULL,
                    page_faults bigint NULL,
                    system_physical_memory_high bigint NULL,
                    system_physical_memory_low bigint NULL,
                    process_physical_memory_low bigint NULL,
                    process_virtual_memory_low bigint NULL,
                    vm_reserved_gb bigint NULL,
                    vm_committed_gb bigint NULL,
                    locked_pages_allocated bigint NULL,
                    large_pages_allocated bigint NULL,
                    emergency_memory_gb bigint NULL,
                    emergency_memory_in_use_gb bigint NULL,
                    target_committed_gb bigint NULL,
                    current_committed_gb bigint NULL,
                    pages_allocated bigint NULL,
                    pages_reserved bigint NULL,
                    pages_free bigint NULL,
                    pages_in_use bigint NULL,
                    page_alloc_potential bigint NULL,
                    numa_growth_phase bigint NULL,
                    last_oom_factor bigint NULL,
                    last_os_error bigint NULL,
                    PRIMARY KEY CLUSTERED (collection_time, id)
                );
                IF @debug = 1 BEGIN RAISERROR(''Created table %s for memory conditions logging.'', 0, 1, N''' + REPLACE(@log_table_memory_conditions, N'''', N'''''') + N''') WITH NOWAIT; END;
            END';

        EXECUTE sys.sp_executesql
            @create_sql,
          N'@schema_name sysname,
            @table_name sysname,
            @debug bit',
            @log_schema_name,
            @log_table_name_prefix,
            @debug;

        /* Create MemoryBroker table if it doesn't exist */
        SET @create_sql = N'
            IF NOT EXISTS
            (
                SELECT
                    1/0
                FROM ' + QUOTENAME(@log_database_name) + N'.sys.tables AS t
                JOIN ' + QUOTENAME(@log_database_name) + N'.sys.schemas AS s
                  ON t.schema_id = s.schema_id
                WHERE t.name = @table_name + N''_MemoryBroker''
                AND   s.name = @schema_name
            )
            BEGIN
                CREATE TABLE ' + @log_table_memory_broker + N'
                (
                    id bigint IDENTITY,
                    collection_time datetime2(7) NOT NULL DEFAULT SYSDATETIME(),
                    event_time datetime2(7) NULL,
                    event_time_utc datetime2(7) NULL,
                    broker_id bigint NULL,
                    pool_metadata_id bigint NULL,
                    delta_time bigint NULL,
                    memory_ratio bigint NULL,
                    new_target bigint NULL,
                    overall bigint NULL,
                    rate bigint NULL,
                    currently_predicated bigint NULL,
                    currently_allocated bigint NULL,
                    previously_allocated bigint NULL,
                    broker nvarchar(256) NULL,
                    notification nvarchar(256) NULL,
                    PRIMARY KEY CLUSTERED (collection_time, id)
                );
                IF @debug = 1 BEGIN RAISERROR(''Created table %s for memory broker logging.'', 0, 1, N''' + REPLACE(@log_table_memory_broker, N'''', N'''''') + N''') WITH NOWAIT; END;
            END';

        EXECUTE sys.sp_executesql
            @create_sql,
          N'@schema_name sysname,
            @table_name sysname,
            @debug bit',
            @log_schema_name,
            @log_table_name_prefix,
            @debug;

        /* Create MemoryNodeOOM table if it doesn't exist */
        SET @create_sql = CONVERT(nvarchar(max), N'') + N'
            IF NOT EXISTS
            (
                SELECT
                    1/0
                FROM ' + QUOTENAME(@log_database_name) + N'.sys.tables AS t
                JOIN ' + QUOTENAME(@log_database_name) + N'.sys.schemas AS s
                  ON t.schema_id = s.schema_id
                WHERE t.name = @table_name + N''_MemoryNodeOOM''
                AND   s.name = @schema_name
            )
            BEGIN
                CREATE TABLE ' + @log_table_memory_node_oom + N'
                (
                    id bigint IDENTITY,
                    collection_time datetime2(7) NOT NULL DEFAULT SYSDATETIME(),
                    event_time datetime2(7) NULL,
                    event_time_utc datetime2(7) NULL,
                    node_id bigint NULL,
                    memory_node_id bigint NULL,
                    memory_utilization_pct bigint NULL,
                    total_physical_memory_kb bigint NULL,
                    available_physical_memory_kb bigint NULL,
                    total_page_file_kb bigint NULL,
                    available_page_file_kb bigint NULL,
                    total_virtual_address_space_kb bigint NULL,
                    available_virtual_address_space_kb bigint NULL,
                    target_kb bigint NULL,
                    reserved_kb bigint NULL,
                    committed_kb bigint NULL,
                    shared_committed_kb numeric(38,0) NULL,
                    awe_kb bigint NULL,
                    pages_kb bigint NULL,
                    failure_type nvarchar(256) NULL,
                    failure_value bigint NULL,
                    resources bigint NULL,
                    factor_text nvarchar(256) NULL,
                    factor_value bigint NULL,
                    last_error bigint NULL,
                    pool_metadata_id bigint NULL,
                    is_process_in_job nvarchar(10) NULL,
                    is_system_physical_memory_high nvarchar(10) NULL,
                    is_system_physical_memory_low nvarchar(10) NULL,
                    is_process_physical_memory_low nvarchar(10) NULL,
                    is_process_virtual_memory_low nvarchar(10) NULL,
                    PRIMARY KEY CLUSTERED (collection_time, id)
                );
                IF @debug = 1 BEGIN RAISERROR(''Created table %s for memory node OOM logging.'', 0, 1, N''' + REPLACE(@log_table_memory_node_oom, N'''', N'''''') + N''') WITH NOWAIT; END;
            END';

        EXECUTE sys.sp_executesql
            @create_sql,
          N'@schema_name sysname,
            @table_name sysname,
            @debug bit',
            @log_schema_name,
            @log_table_name_prefix,
            @debug;

        /* Create SystemHealth table if it doesn't exist */
        SET @create_sql = N'
            IF NOT EXISTS
            (
                SELECT
                    1/0
                FROM ' + QUOTENAME(@log_database_name) + N'.sys.tables AS t
                JOIN ' + QUOTENAME(@log_database_name) + N'.sys.schemas AS s
                  ON t.schema_id = s.schema_id
                WHERE t.name = @table_name + N''_SystemHealth''
                AND   s.name = @schema_name
            )
            BEGIN
                CREATE TABLE ' + @log_table_system_health + N'
                (
                    id bigint IDENTITY,
                    collection_time datetime2(7) NOT NULL DEFAULT SYSDATETIME(),
                    event_time datetime2(7) NULL,
                    event_time_utc datetime2(7) NULL,
                    state nvarchar(256) NULL,
                    spinlockBackoffs bigint NULL,
                    sickSpinlockType nvarchar(256) NULL,
                    sickSpinlockTypeAfterAv nvarchar(256) NULL,
                    latchWarnings bigint NULL,
                    isAccessViolationOccurred bigint NULL,
                    writeAccessViolationCount bigint NULL,
                    totalDumpRequests bigint NULL,
                    intervalDumpRequests bigint NULL,
                    nonYieldingTasksReported bigint NULL,
                    pageFaults bigint NULL,
                    systemCpuUtilization bigint NULL,
                    sqlCpuUtilization bigint NULL,
                    BadPagesDetected bigint NULL,
                    BadPagesFixed bigint NULL,
                    PRIMARY KEY CLUSTERED (collection_time, id)
                );
                IF @debug = 1 BEGIN RAISERROR(''Created table %s for system health logging.'', 0, 1, N''' + REPLACE(@log_table_system_health, N'''', N'''''') + N''') WITH NOWAIT; END;
            END';

        EXECUTE sys.sp_executesql
            @create_sql,
          N'@schema_name sysname,
            @table_name sysname,
            @debug bit',
            @log_schema_name,
            @log_table_name_prefix,
            @debug;

        /* Create SchedulerIssues table if it doesn't exist */
        SET @create_sql = CONVERT(nvarchar(max), N'') + N'
            /* An empty table with the old layout, checked above */
            IF @drop_scheduler_issues = 1
            BEGIN
                DROP TABLE ' + @log_table_scheduler_issues + N';
            END;

            IF NOT EXISTS
            (
                SELECT
                    1/0
                FROM ' + QUOTENAME(@log_database_name) + N'.sys.tables AS t
                JOIN ' + QUOTENAME(@log_database_name) + N'.sys.schemas AS s
                  ON t.schema_id = s.schema_id
                WHERE t.name = @table_name + N''_SchedulerIssues''
                AND   s.name = @schema_name
            )
            BEGIN
                CREATE TABLE ' + @log_table_scheduler_issues + N'
                (
                    id bigint IDENTITY,
                    collection_time datetime2(7) NOT NULL DEFAULT SYSDATETIME(),
                    event_time datetime2(7) NULL,
                    event_time_utc datetime2(7) NULL,
                    sql_cpu_utilization integer NULL,
                    other_process_cpu integer NULL,
                    system_idle integer NULL,
                    memory_utilization integer NULL,
                    page_faults nvarchar(30) NULL,
                    working_set_delta_mb decimal(19, 2) NULL,
                    PRIMARY KEY CLUSTERED (collection_time, id)
                );
                IF @debug = 1 BEGIN RAISERROR(''Created table %s for scheduler issues logging.'', 0, 1, N''' + REPLACE(@log_table_scheduler_issues, N'''', N'''''') + N''') WITH NOWAIT; END;
            END';

        EXECUTE sys.sp_executesql
            @create_sql,
          N'@schema_name sysname,
            @table_name sysname,
            @debug bit,
            @drop_scheduler_issues bit',
            @log_schema_name,
            @log_table_name_prefix,
            @debug,
            @drop_scheduler_issues;

        /* Create SevereErrors table if it doesn't exist */
        SET @create_sql = N'
            IF NOT EXISTS
            (
                SELECT
                    1/0
                FROM ' + QUOTENAME(@log_database_name) + N'.sys.tables AS t
                JOIN ' + QUOTENAME(@log_database_name) + N'.sys.schemas AS s
                  ON t.schema_id = s.schema_id
                WHERE t.name = @table_name + N''_SevereErrors''
                AND   s.name = @schema_name
            )
            BEGIN
                CREATE TABLE ' + @log_table_severe_errors + N'
                (
                    id bigint IDENTITY,
                    collection_time datetime2(7) NOT NULL DEFAULT SYSDATETIME(),
                    event_time datetime2(7) NULL,
                    event_time_utc datetime2(7) NULL,
                    error_number integer NULL,
                    severity integer NULL,
                    state integer NULL,
                    message nvarchar(max) NULL,
                    database_name sysname NULL,
                    database_id integer NULL,
                    PRIMARY KEY CLUSTERED (collection_time, id)
                );
                IF @debug = 1 BEGIN RAISERROR(''Created table %s for severe errors logging.'', 0, 1, N''' + REPLACE(@log_table_severe_errors, N'''', N'''''') + N''') WITH NOWAIT; END;
            END';

        EXECUTE sys.sp_executesql
            @create_sql,
          N'@schema_name sysname,
            @table_name sysname,
            @debug bit',
            @log_schema_name,
            @log_table_name_prefix,
            @debug;

        /* Create Blocking table if it doesn't exist */
        SET @create_sql = CONVERT(nvarchar(max), N'') + N'
            IF NOT EXISTS
            (
                SELECT
                    1/0
                FROM ' + QUOTENAME(@log_database_name) + N'.sys.tables AS t
                JOIN ' + QUOTENAME(@log_database_name) + N'.sys.schemas AS s
                  ON t.schema_id = s.schema_id
                WHERE t.name = @table_name + N''_Blocking''
                AND   s.name = @schema_name
            )
            BEGIN
                CREATE TABLE ' + @log_table_blocking + N'
                (
                    id bigint IDENTITY,
                    collection_time datetime2(7) NOT NULL DEFAULT SYSDATETIME(),
                    event_time datetime2(7) NULL,
                    event_time_utc datetime2(7) NULL,
                    currentdbname nvarchar(128) NULL,
                    activity varchar(8) NULL,
                    spid integer NULL,
                    ecid integer NULL,
                    query_text xml NULL,
                    wait_time_ms bigint NULL,
                    status nvarchar(10) NULL,
                    isolation_level nvarchar(50) NULL,
                    transaction_count integer NULL,
                    last_transaction_started datetime2(7) NULL,
                    last_transaction_completed datetime2(7) NULL,
                    client_option_1 varchar(8000) NULL,
                    client_option_2 varchar(8000) NULL,
                    wait_resource nvarchar(1024) NULL,
                    priority integer NULL,
                    log_used bigint NULL,
                    client_app nvarchar(256) NULL,
                    host_name nvarchar(256) NULL,
                    login_name nvarchar(256) NULL,
                    process_id sysname NULL,
                    scheduler_id bigint NULL,
                    kpid bigint NULL,
                    sbid bigint NULL,
                    last_attention datetime2(7) NULL,
                    xactid bigint NULL,
                    currentdb bigint NULL,
                    lock_timeout bigint NULL,
                    host_pid bigint NULL,
                    task_priority bigint NULL,
                    owner_id bigint NULL,
                    transaction_name nvarchar(1024) NULL,
                    last_tran_started datetime2(7) NULL,
                    xdes sysname NULL,
                    lock_mode nvarchar(10) NULL,
                    blocked_process_report xml NULL,
                    PRIMARY KEY CLUSTERED (collection_time, id)
                );
                IF @debug = 1 BEGIN RAISERROR(''Created table %s for blocking logging.'', 0, 1, N''' + REPLACE(@log_table_blocking, N'''', N'''''') + N''') WITH NOWAIT; END;
            END';

        EXECUTE sys.sp_executesql
            @create_sql,
          N'@schema_name sysname,
            @table_name sysname,
            @debug bit',
            @log_schema_name,
            @log_table_name_prefix,
            @debug;

        /* Create Deadlocks table if it doesn't exist */
        SET @create_sql = N'
            IF NOT EXISTS
            (
                SELECT
                    1/0
                FROM ' + QUOTENAME(@log_database_name) + N'.sys.tables AS t
                JOIN ' + QUOTENAME(@log_database_name) + N'.sys.schemas AS s
                  ON t.schema_id = s.schema_id
                WHERE t.name = @table_name + N''_Deadlocks''
                AND   s.name = @schema_name
            )
            BEGIN
                CREATE TABLE ' + @log_table_deadlocks + N'
                (
                    id bigint IDENTITY,
                    collection_time datetime2(7) NOT NULL DEFAULT SYSDATETIME(),
                    event_date datetime2(7) NULL,
                    event_time_utc datetime2(7) NULL,
                    is_victim integer NULL,
                    database_name sysname NULL,
                    current_database_name sysname NULL,
                    query_text xml NULL,
                    deadlock_resources xml NULL,
                    isolation_level sysname NULL,
                    lock_mode sysname NULL,
                    status sysname NULL,
                    wait_time bigint NULL,
                    log_used bigint NULL,
                    transaction_name sysname NULL,
                    transaction_count bigint NULL,
                    client_option_1 varchar(500) NULL,
                    client_option_2 varchar(500) NULL,
                    last_tran_started datetime2(7) NULL,
                    last_batch_started datetime2(7) NULL,
                    last_batch_completed datetime2(7) NULL,
                    client_app nvarchar(1024) NULL,
                    host_name sysname NULL,
                    login_name sysname NULL,
                    priority smallint NULL,
                    deadlock_graph xml NULL,
                    PRIMARY KEY CLUSTERED (collection_time, id)
                );
                IF @debug = 1 BEGIN RAISERROR(''Created table %s for deadlocks logging.'', 0, 1, N''' + REPLACE(@log_table_deadlocks, N'''', N'''''') + N''') WITH NOWAIT; END;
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
        Tables created by older versions do not have event_time_utc,
        the UTC event time the high-water mark is compared in. Add it
        before the first use. Rows already in the table keep NULL.
        */
        SET @check_sql = N'';

        SELECT
            @check_sql +=
                N'
            ALTER TABLE ' + v.table_name + N'
            ADD event_time_utc datetime2(7) NULL;'
        FROM
        (
            VALUES
                (@log_table_significant_waits),
                (@log_table_waits_by_count),
                (@log_table_waits_by_duration),
                (@log_table_io_issues),
                (@log_table_cpu_tasks),
                (@log_table_memory_conditions),
                (@log_table_memory_broker),
                (@log_table_memory_node_oom),
                (@log_table_system_health),
                (@log_table_scheduler_issues),
                (@log_table_severe_errors),
                (@log_table_blocking),
                (@log_table_deadlocks)
        ) AS v (table_name)
        WHERE OBJECT_ID(v.table_name, N'U') IS NOT NULL
        AND   COL_LENGTH(v.table_name, N'event_time_utc') IS NULL;

        IF @check_sql <> N''
        BEGIN
            IF @debug = 1
            BEGIN
                PRINT @check_sql;
            END;

            EXECUTE sys.sp_executesql
                @check_sql;
        END;

        /* Handle log retention if specified */
        IF @log_to_table = 1 AND @log_retention_days > 0
        BEGIN
            IF @debug = 1
            BEGIN
                RAISERROR('Cleaning up log tables older than %i days', 0, 1, @log_retention_days) WITH NOWAIT;
            END;

            SET @cleanup_date =
                DATEADD
                (
                    DAY,
                    -@log_retention_days,
                    SYSDATETIME()
                );

            /*
            Clean up each log table.
            With long names the batch is longer than 4000 characters,
            so the concatenation starts from nvarchar(max)
            */
            SET @dsql = CONVERT(nvarchar(max), N'') + N'
    DELETE FROM ' + @log_table_significant_waits + '
    WHERE collection_time < @cleanup_date;

    DELETE FROM ' + @log_table_waits_by_count + '
    WHERE collection_time < @cleanup_date;

    DELETE FROM ' + @log_table_waits_by_duration + '
    WHERE collection_time < @cleanup_date;

    DELETE FROM ' + @log_table_io_issues + '
    WHERE collection_time < @cleanup_date;

    DELETE FROM ' + @log_table_cpu_tasks + '
    WHERE collection_time < @cleanup_date;

    DELETE FROM ' + @log_table_memory_conditions + '
    WHERE collection_time < @cleanup_date;

    DELETE FROM ' + @log_table_memory_broker + '
    WHERE collection_time < @cleanup_date;

    DELETE FROM ' + @log_table_memory_node_oom + '
    WHERE collection_time < @cleanup_date;

    DELETE FROM ' + @log_table_system_health + '
    WHERE collection_time < @cleanup_date;

    DELETE FROM ' + @log_table_scheduler_issues + '
    WHERE collection_time < @cleanup_date;

    DELETE FROM ' + @log_table_severe_errors + '
    WHERE collection_time < @cleanup_date;

    /*
    Pending task entry points used to go to _PendingTasks; they are
    columns of _CPUTasks now. The table is no longer created or
    written, but one left by an older version still ages out.
    */
    IF OBJECT_ID(N''' + REPLACE(@log_table_pending_tasks, N'''', N'''''') + ''', N''U'') IS NOT NULL
    BEGIN
        DELETE FROM ' + @log_table_pending_tasks + '
        WHERE collection_time < @cleanup_date;
    END;

    DELETE FROM ' + @log_table_blocking + '
    WHERE collection_time < @cleanup_date;

    DELETE FROM ' + @log_table_deadlocks + '
    WHERE collection_time < @cleanup_date;
            ';

            IF @debug = 1
            BEGIN
                PRINT @dsql;
            END;

            EXECUTE sys.sp_executesql
                @dsql,
              N'@cleanup_date datetime2(7)',
                @cleanup_date;

            IF @debug = 1
            BEGIN
                RAISERROR('Log cleanup complete', 0, 0) WITH NOWAIT;
            END;
        END;
    END;

    IF @debug = 1
    BEGIN
        RAISERROR('Creating temp tables', 0, 0) WITH NOWAIT;
    END;

    DECLARE
        @collection_areas table
    (
        id tinyint IDENTITY PRIMARY KEY CLUSTERED,
        area_name varchar(20) NOT NULL,
        object_name sysname NOT NULL,
        temp_table sysname NOT NULL,
        insert_list sysname NOT NULL,
        should_collect bit NOT NULL DEFAULT 0,
        is_processed bit NOT NULL DEFAULT 0
    );

    INSERT INTO
        @collection_areas
    (
        area_name,
        object_name,
        temp_table,
        insert_list,
        should_collect
    )
    SELECT
        v.area_name,
        v.object_name,
        v.temp_table,
        v.insert_list,
        should_collect =
            CASE
                /* The skip flags apply whether the area was asked for by name or through 'all' */
                WHEN v.area_name = 'locking'
                AND  @skip_locks = 1
                THEN 0
                WHEN v.area_name = 'waits'
                AND  @skip_waits = 1
                THEN 0
                WHEN @what_to_check = 'all'
                THEN 1
                WHEN @what_to_check = v.area_name
                THEN 1
                ELSE 0
            END
    FROM
    (
    /*
    Every area an output section reads under must have a row here for
    every event that section consumes, or that section silently returns
    nothing for that @what_to_check value — the readers do not collect
    for themselves. The collection cursor reads each object_name once,
    also when more areas name it, and several event types can fill one
    temp_table.

    The scheduler event's real name is
    scheduler_monitor_system_health_ring_buffer_recorded — the short
    name this used to filter on matches nothing, on any version, so the
    scheduler section had never returned a single row. The scheduler
    output runs under 'system' and 'cpu', and the CPU worker-thread,
    pending-task, and memory sections all read
    sp_server_diagnostics_component_result, so 'cpu' and 'memory' need
    rows for it too.
    */
    VALUES
        ('cpu', 'scheduler_monitor_system_health_ring_buffer_recorded', '#scheduler_monitor', 'scheduler_monitor'),
        ('cpu', 'scheduler_monitor_deadlock_ring_buffer_recorded', '#scheduler_problem', 'scheduler_problem'),
        ('cpu', 'scheduler_monitor_non_yielding_ring_buffer_recorded', '#scheduler_problem', 'scheduler_problem'),
        ('cpu', 'scheduler_monitor_non_yielding_iocp_ring_buffer_recorded', '#scheduler_problem', 'scheduler_problem'),
        ('cpu', 'scheduler_monitor_non_yielding_rm_ring_buffer_recorded', '#scheduler_problem', 'scheduler_problem'),
        ('cpu', 'scheduler_monitor_stalled_dispatcher_ring_buffer_recorded', '#scheduler_problem', 'scheduler_problem'),
        ('cpu', 'sp_server_diagnostics_component_result', '#sp_server_diagnostics_component_result', 'sp_server_diagnostics_component_result'),
        ('disk', 'sp_server_diagnostics_component_result', '#sp_server_diagnostics_component_result', 'sp_server_diagnostics_component_result'),
        ('locking', 'xml_deadlock_report', '#xml_deadlock_report', 'xml_deadlock_report'),
        ('locking', 'sp_server_diagnostics_component_result', '#sp_server_diagnostics_component_result', 'sp_server_diagnostics_component_result'),
        ('waits', 'wait_info', '#wait_info', 'wait_info'),
        ('waits', 'wait_info_external', '#wait_info', 'wait_info'),
        ('waits', 'sp_server_diagnostics_component_result', '#sp_server_diagnostics_component_result', 'sp_server_diagnostics_component_result'),
        ('system', 'scheduler_monitor_system_health_ring_buffer_recorded', '#scheduler_monitor', 'scheduler_monitor'),
        ('system', 'scheduler_monitor_deadlock_ring_buffer_recorded', '#scheduler_problem', 'scheduler_problem'),
        ('system', 'scheduler_monitor_non_yielding_ring_buffer_recorded', '#scheduler_problem', 'scheduler_problem'),
        ('system', 'scheduler_monitor_non_yielding_iocp_ring_buffer_recorded', '#scheduler_problem', 'scheduler_problem'),
        ('system', 'scheduler_monitor_non_yielding_rm_ring_buffer_recorded', '#scheduler_problem', 'scheduler_problem'),
        ('system', 'scheduler_monitor_stalled_dispatcher_ring_buffer_recorded', '#scheduler_problem', 'scheduler_problem'),
        ('system', 'sp_server_diagnostics_component_result', '#sp_server_diagnostics_component_result', 'sp_server_diagnostics_component_result'),
        ('system', 'error_reported', '#error_reported', 'error_reported'),
        ('memory', 'sp_server_diagnostics_component_result', '#sp_server_diagnostics_component_result', 'sp_server_diagnostics_component_result'),
        ('memory', 'memory_broker_ring_buffer_recorded', '#memory_broker', 'memory_broker'),
        ('memory', 'memory_node_oom_ring_buffer_recorded', '#memory_node_oom', 'memory_node_oom')
    ) AS v(area_name, object_name, temp_table, insert_list);

    /* Asking for an area by name while its skip flag is on collects and returns nothing, so say so */
    IF  @what_to_check = 'locking'
    AND @skip_locks = 1
    BEGIN
        RAISERROR('locking skipped, @skip_locks set to 1, so there is nothing to return', 0, 0) WITH NOWAIT;
    END;

    IF  @what_to_check = 'waits'
    AND @skip_waits = 1
    BEGIN
        RAISERROR('waits skipped, @skip_waits set to 1, so there is nothing to return', 0, 0) WITH NOWAIT;
    END;

    IF @debug = 1
    BEGIN
        SELECT
            table_name = '@collection_areas',
            ca.*
        FROM @collection_areas AS ca
        ORDER BY
            ca.id
        OPTION(RECOMPILE);
    END;

    /*
    The primary key turns each NOT EXISTS probe against this list into a
    seek; without it, every wait row scanned the whole list.
    */
    CREATE TABLE
        #ignore_waits
    (
        wait_type nvarchar(60) NOT NULL PRIMARY KEY CLUSTERED
    );

    CREATE TABLE
        #ignore_errors
    (
        error_number integer NOT NULL
    );

    CREATE TABLE
        #wait_info
    (
        wait_info xml NOT NULL
    );

    CREATE TABLE
        #sp_server_diagnostics_component_result
    (
        sp_server_diagnostics_component_result xml NOT NULL,
        component varchar(30) NULL
    );

    CREATE TABLE
        #xml_deadlock_report
    (
        xml_deadlock_report xml NOT NULL
    );

    CREATE TABLE
        #blocking_xml
    (
        event_time datetime2 NOT NULL,
        event_time_utc datetime2 NOT NULL,
        human_events_xml xml NOT NULL
    );

    CREATE TABLE
        #xe_events
    (
        object_name sysname NOT NULL,
        event_data xml NOT NULL
    );

    CREATE TABLE
        #x
    (
        x xml NOT NULL
    );

    CREATE TABLE
        #ring_buffer
    (
        ring_buffer xml NOT NULL,
        event_name sysname NULL
    );

    CREATE TABLE
        #scheduler_monitor
    (
        scheduler_monitor xml NOT NULL
    );

    CREATE TABLE
        #scheduler_problem
    (
        scheduler_problem xml NOT NULL
    );

    CREATE TABLE
        #error_reported
    (
        error_reported xml NOT NULL
    );

    CREATE TABLE
        #memory_broker
    (
        memory_broker xml NOT NULL
    );

    CREATE TABLE
        #memory_node_oom
    (
        memory_node_oom xml NOT NULL
    );

    /*
    Is system_health running, and does it have the target that is read?
    This needs the same permission as reading the events.
    */
    SELECT
        @target_name =
            CASE
                WHEN @mi = 1
                OR   @use_ring_buffer = 1
                THEN N'ring_buffer'
                ELSE N'event_file'
            END,
        @permission_name =
            CASE
                WHEN @mi = 1
                OR   CONVERT(integer, PARSENAME(CONVERT(sysname, SERVERPROPERTY('ProductVersion')), 4)) >= 16
                THEN N'VIEW SERVER PERFORMANCE STATE'
                ELSE N'VIEW SERVER STATE'
            END;

    BEGIN TRY
        SELECT
            @session_running = 1,
            @target_found =
                CASE
                    WHEN t.target_name IS NULL
                    THEN 0
                    ELSE 1
                END,
            @target_data =
                CASE
                    WHEN t.target_name = N'event_file'
                    THEN t.target_data
                END
        FROM sys.dm_xe_sessions AS s
        LEFT JOIN sys.dm_xe_session_targets AS t
          ON  t.event_session_address = s.address
          AND t.target_name = @target_name
        WHERE s.name = N'system_health'
        OPTION(RECOMPILE);
    END TRY
    BEGIN CATCH
        IF ERROR_NUMBER() IN (297, 300)
        BEGIN
            RAISERROR('This login cannot read the system_health session. It needs the %s permission.', 16, 1, @permission_name) WITH NOWAIT;
            RETURN;
        END;

        THROW;
    END CATCH;

    /*
    The current file name, taken as text: target_data does not escape & in
    a path, so it is not always valid XML.
    */
    SELECT
        @target_file_start =
            NULLIF(CHARINDEX(N'File name="', @target_data), 0) + LEN(N'File name="');

    SELECT
        @target_file =
            SUBSTRING
            (
                @target_data,
                @target_file_start,
                NULLIF(CHARINDEX(N'"', @target_data, @target_file_start), 0) - @target_file_start
            );

    /*
    Read the files that the running session writes, wherever they are:
    <folder and base name>_0_*, with the extension of the current file.
    A URL, or a name without _0_ in its file part, keeps the default
    pattern. _0_ reads the same reversed.
    */
    IF  @target_file NOT LIKE N'http%'
    AND CHARINDEX(N'_0_', REVERSE(@target_file)) > 0
    AND LEFT(REVERSE(@target_file), CHARINDEX(N'_0_', REVERSE(@target_file))) NOT LIKE N'%[\/]%'
    BEGIN
        SELECT
            @file_pattern =
                LEFT
                (
                    @target_file,
                    LEN(@target_file) - CHARINDEX(N'_0_', REVERSE(@target_file)) + 1
                ) + N'*' +
                CASE
                    WHEN CHARINDEX(N'.', REVERSE(@target_file)) BETWEEN 1 AND CHARINDEX(N'_0_', REVERSE(@target_file))
                    THEN RIGHT(@target_file, CHARINDEX(N'.', REVERSE(@target_file)))
                    ELSE N''
                END;

        /*Say so when the session does not write system_health files to the error log folder*/
        SELECT
            @errorlog_folder =
                CONVERT(nvarchar(4000), SERVERPROPERTY('ErrorLogFileName'));

        SELECT
            @errorlog_folder =
                LEFT
                (
                    @errorlog_folder,
                    LEN(@errorlog_folder) - PATINDEX(N'%[\/]%', REVERSE(@errorlog_folder)) + 1
                );

        IF LEFT(@target_file, LEN(@target_file) - CHARINDEX(N'_0_', REVERSE(@target_file)) + 1)
             <> @errorlog_folder + N'system_health_0_' COLLATE Latin1_General_100_CI_AS
        BEGIN
            RAISERROR('The events are read from %s only, so events in older files elsewhere are not included.', 10, 1, @file_pattern) WITH NOWAIT;
        END;
    END;

    IF @debug = 1
    BEGIN
        RAISERROR('system_health file pattern: %s', 0, 0, @file_pattern) WITH NOWAIT;
    END;

    /*The more you ignore waits, the worser they get*/
    IF  @what_to_check IN ('all', 'waits')
    AND @skip_waits = 0
    BEGIN
        IF @debug = 1
        BEGIN
            RAISERROR('Inserting ignorable waits to #ignore_waits', 0, 0) WITH NOWAIT;
        END;

        INSERT
            #ignore_waits
        WITH
            (TABLOCKX)
        (
            wait_type
        )
        SELECT
            dows.wait_type
        FROM sys.dm_os_wait_stats AS dows
        WHERE dows.wait_type IN
        (
            N'ASYNC_IO_COMPLETION', N'AZURE_IMDS_VERSIONS', N'BROKER_EVENTHANDLER', N'BROKER_RECEIVE_WAITFOR',
            N'BROKER_TASK_STOP', N'BROKER_TO_FLUSH', N'BROKER_TRANSMITTER', N'CHECKPOINT_QUEUE',
            N'CHKPT', N'CLR_AUTO_EVENT', N'CLR_MANUAL_EVENT', N'CLR_SEMAPHORE',
            N'DBMIRROR_DBM_EVENT', N'DBMIRROR_DBM_MUTEX', N'DBMIRROR_EVENTS_QUEUE', N'DBMIRROR_SEND',
            N'DBMIRROR_WORKER_QUEUE', N'DBMIRRORING_CMD', N'DIRTY_PAGE_POLL', N'DISPATCHER_QUEUE_SEMAPHORE',
            N'FSAGENT', N'FT_IFTS_SCHEDULER_IDLE_WAIT', N'FT_IFTSHC_MUTEX', N'HADR_CLUSAPI_CALL',
            N'HADR_FILESTREAM_IOMGR_IOCOMPLETION', N'HADR_LOGCAPTURE_WAIT', N'HADR_NOTIFICATION_DEQUEUE', N'HADR_TIMER_TASK',
            N'HADR_WORK_QUEUE', N'KSOURCE_WAKEUP', N'LAZYWRITER_SLEEP', N'LOGMGR_QUEUE',
            N'MEMORY_ALLOCATION_EXT', N'ONDEMAND_TASK_QUEUE', N'PARALLEL_REDO_DRAIN_WORKER', N'PARALLEL_REDO_LOG_CACHE',
            N'PARALLEL_REDO_TRAN_LIST', N'PARALLEL_REDO_WORKER_SYNC', N'PARALLEL_REDO_WORKER_WAIT_WORK', N'PREEMPTIVE_OS_FLUSHFILEBUFFERS',
            N'PREEMPTIVE_XE_GETTARGETSTATE', N'PVS_PREALLOCATE', N'PWAIT_ALL_COMPONENTS_INITIALIZED', N'PWAIT_DIRECTLOGCONSUMER_GETNEXT',
            N'PWAIT_EXTENSIBILITY_CLEANUP_TASK', N'QDS_ASYNC_QUEUE', N'QDS_CLEANUP_STALE_QUERIES_TASK_MAIN_LOOP_SLEEP', N'QDS_PERSIST_TASK_MAIN_LOOP_SLEEP',
            N'QDS_SHUTDOWN_QUEUE', N'REDO_THREAD_PENDING_WORK', N'REQUEST_FOR_DEADLOCK_SEARCH', N'RESOURCE_QUEUE',
            N'SERVER_IDLE_CHECK', N'SLEEP_DBSTARTUP', N'SLEEP_DCOMSTARTUP', N'SLEEP_MASTERDBREADY',
            N'SLEEP_MASTERMDREADY', N'SLEEP_MASTERUPGRADED', N'SLEEP_MSDBSTARTUP', N'SLEEP_SYSTEMTASK',
            N'SLEEP_TEMPDBSTARTUP', N'SNI_HTTP_ACCEPT', N'SOS_WORK_DISPATCHER', N'SP_SERVER_DIAGNOSTICS_SLEEP',
            N'SQLTRACE_BUFFER_FLUSH', N'SQLTRACE_INCREMENTAL_FLUSH_SLEEP', N'SQLTRACE_WAIT_ENTRIES', N'UCS_SESSION_REGISTRATION',
            N'VDI_CLIENT_OTHER', N'WAIT_FOR_RESULTS', N'WAIT_XTP_CKPT_CLOSE', N'WAIT_XTP_HOST_WAIT',
            N'WAIT_XTP_OFFLINE_CKPT_NEW_LOG', N'WAIT_XTP_RECOVERY', N'WAITFOR', N'WAITFOR_TASKSHUTDOWN',
            N'XE_DISPATCHER_JOIN', N'XE_DISPATCHER_WAIT', N'XE_FILE_TARGET_TVF', N'XE_LIVE_TARGET_TVF', N'XE_TIMER_EVENT'
        )
        OPTION(RECOMPILE);
    END; /*End waits ignore*/

    IF @debug = 1
    BEGIN
        SELECT
            table_name = '#ignore_waits',
            i.*
        FROM #ignore_waits AS i ORDER BY i.wait_type
        OPTION(RECOMPILE);
    END;

    /*
    Errors that are always left out. The file read leaves them out as text,
    before the conversion to XML: reset connections can log them by the ten
    thousand. Only the first element, error_number, is compared, with its
    white space removed. The filter on #error_reported below handles the
    ring buffer, and any event that is written in another way.
    */
    IF @what_to_check IN ('all', 'system')
    BEGIN
        INSERT
            #ignore_errors
        (
            error_number
        )
        VALUES
            (17830),
            (18056);

        SELECT
            @error_filter += N'
        AND   REPLACE(REPLACE(REPLACE(REPLACE(CONVERT(nvarchar(500), fx.event_data) COLLATE Latin1_General_BIN2, NCHAR(13), N''''), NCHAR(10), N''''), NCHAR(9), N''''), N'' '', N'''')
                  NOT LIKE N''%<dataname="error_number"><value>' +
                  CONVERT(nvarchar(11), ie.error_number) +
                  N'</value>%'''
        FROM #ignore_errors AS ie
        OPTION(RECOMPILE);
    END;

    /* First, ensure we're working with the correct collection areas */
    IF @debug = 1
    BEGIN
        RAISERROR('Beginning collection loop for system_health data', 0, 0) WITH NOWAIT;
    END;

    /* Declare a cursor to process each collection area */
    SET @collection_cursor =
        CURSOR
        LOCAL
        SCROLL
        DYNAMIC
        READ_ONLY
    FOR
    SELECT
        ca.area_name,
        ca.object_name,
        ca.temp_table,
        ca.insert_list
    FROM @collection_areas AS ca
    WHERE ca.should_collect = 1
    AND   ca.is_processed = 0
    ORDER BY
        ca.id;

    /*
    File target collection: read from system_health .xel files on disk
    Skip this path when using ring_buffer target or on Managed Instance
    */
    IF  @mi = 0
    AND @use_ring_buffer = 0
    BEGIN
        /*
        Read the files once for each event type. The file reader applies a
        filter on one object_name itself and skips the other events. It does
        not do that for a list of names (IN or OR): it builds every event,
        which takes minutes when system_health is full of events that are
        not used here. So never put more than one name in a read.

        SQL Server 2016 is the exception. A read of one name takes more than
        half as long as a read of a list there, so all event types are read
        in one pass when that replaces three or more passes, or both busy
        ones.
        */
        SELECT
            @event_tables = COUNT_BIG(DISTINCT ca.temp_table)
        FROM @collection_areas AS ca
        WHERE ca.should_collect = 1;

        SELECT
            @busy_event_tables = COUNT_BIG(DISTINCT ca.temp_table)
        FROM @collection_areas AS ca
        WHERE ca.should_collect = 1
        AND   ca.temp_table IN
              (
                  N'#sp_server_diagnostics_component_result',
                  N'#scheduler_monitor'
              );

        IF  @timestamp_utc_mode = 0
        AND
        (
             @event_tables >= 3
          OR @busy_event_tables = 2
        )
        BEGIN
            SELECT
                @object_list =
                    STUFF
                    (
                        (
                            SELECT
                                N', N''' + ca.object_name + N''''
                            FROM @collection_areas AS ca
                            WHERE ca.should_collect = 1
                            GROUP BY
                                ca.object_name
                            ORDER BY
                                ca.object_name
                            FOR XML
                                PATH(N''),
                                TYPE
                        ).value(N'./text()[1]', N'nvarchar(max)'),
                        1,
                        2,
                        N''
                    );

            SET
                @collection_sql =
                    REPLACE
                    (
                        REPLACE
                        (
                            @one_pass_template,
                            '{object_list}',
                            @object_list
                        ),
                        '{error_filter}',
                        @error_filter
                    );

            IF @debug = 1
            BEGIN
                RAISERROR('Collecting all event types in one pass for dates between %s and %s', 0, 1, @start_date_debug, @end_date_debug) WITH NOWAIT;
                PRINT @collection_sql;
                SET STATISTICS XML ON;
            END;

            EXECUTE sys.sp_executesql
                @collection_sql,
                @params,
                @waits_start_date,
                @end_date,
                @file_pattern;

            SELECT
                @read_error = @@ERROR;

            IF @debug = 1
            BEGIN
                SET STATISTICS XML OFF;
            END;

            IF @read_error IN (297, 300)
            BEGIN
                RAISERROR('This login cannot read the system_health session. It needs the %s permission.', 16, 1, @permission_name) WITH NOWAIT;
                RETURN;
            END;

            /*
            The loop below now copies from #xe_events instead of reading the
            files. Only the waits snapshots can be from before @start_date.
            */
            SELECT
                @sql_template =
                    CASE
                        WHEN @waits_start_date < @start_date
                        THEN
                            REPLACE
                            (
                                @copy_template,
                                N'OPTION(RECOMPILE)',
                                N'AND   xe.event_data.exist(''/event/@timestamp[. >= sql:variable("@start_date")]'') = 1
    OPTION(RECOMPILE)'
                            )
                        ELSE @copy_template
                    END,
                @one_pass = 1;
        END;

        OPEN @collection_cursor;

        FETCH NEXT
        FROM @collection_cursor
        INTO
            @area_name,
            @object_name,
            @temp_table,
            @insert_list;

        WHILE @@FETCH_STATUS = 0
        BEGIN
            /* Build the SQL statement for this collection area */
            SET
                @collection_sql =
                    REPLACE
                    (
                        REPLACE
                        (
                            REPLACE
                            (
                                REPLACE
                                (
                                    @sql_template,
                                    '{object_name}',
                                    @object_name
                                ),
                                '{temp_table}',
                                @temp_table
                            ),
                            '{insert_list}',
                            @insert_list
                        ),
                        '{error_filter}',
                        CASE
                            WHEN @object_name = N'error_reported'
                            THEN @error_filter
                            ELSE N''
                        END
                    );

            IF @debug = 1
            BEGIN
                RAISERROR('Collecting data for area: %s, object: %s, target table: %s', 0, 1, @area_name, @object_name, @temp_table) WITH NOWAIT;
                PRINT @collection_sql;
            END;

            IF @debug = 1
            BEGIN
                RAISERROR('Executing collection SQL for dates between %s and %s', 0, 0, @start_date_debug, @end_date_debug) WITH NOWAIT;
                SET STATISTICS XML ON;
            END;

            SELECT
                @read_start_date =
                    CASE
                        WHEN @object_name = N'sp_server_diagnostics_component_result'
                        THEN @waits_start_date
                        ELSE @start_date
                    END;

            EXECUTE sys.sp_executesql
                @collection_sql,
                @params,
                @read_start_date,
                @end_date,
                @file_pattern;

            SELECT
                @read_error = @@ERROR;

            IF @debug = 1
            BEGIN
                SET STATISTICS XML OFF;
            END;

            IF @read_error IN (297, 300)
            BEGIN
                RAISERROR('This login cannot read the system_health session. It needs the %s permission.', 16, 1, @permission_name) WITH NOWAIT;
                RETURN;
            END;

            UPDATE
                @collection_areas
            SET
                is_processed = 1
            WHERE temp_table = @temp_table
            AND   object_name = @object_name
            AND   should_collect = 1;

            FETCH NEXT
            FROM @collection_cursor
            INTO
                @area_name,
                @object_name,
                @temp_table,
                @insert_list;
        END;

        /* Each event type has its own copy now */
        IF @one_pass = 1
        BEGIN
            TRUNCATE TABLE #xe_events;
        END;

        IF @debug = 1
        BEGIN
            RAISERROR('Data collection complete', 0, 0) WITH NOWAIT;
        END;

        /*
        Say so when the window starts before the oldest file. The name of a
        file has the time when it was started, so no events are read for this.
        With fewer files than the session keeps, nothing was deleted yet, and
        the history starts there: that is a new server, not missing events.
        SQL Server 2016 has no view that lists files. There the oldest file is
        the one of the first event, and the number of files is not known.
        */
        IF OBJECT_ID(N'sys.dm_os_enumerate_filesystem') IS NOT NULL
        BEGIN
            SELECT
                @oldest_file_sql = N'
        SET XACT_ABORT OFF;

        BEGIN TRY
            SELECT
                @oldest_file = MIN(ef.file_or_directory_name),
                @event_file_count = COUNT_BIG(*)
            FROM sys.dm_os_enumerate_filesystem(@folder, @file_name) AS ef;
        END TRY
        BEGIN CATCH
            SELECT
                @oldest_file = NULL,
                @event_file_count = NULL;
        END CATCH;',
                @errorlog_folder =
                    CASE
                        WHEN @file_pattern LIKE N'%[\/]%'
                        THEN @file_pattern
                        ELSE CONVERT(nvarchar(4000), SERVERPROPERTY('ErrorLogFileName'))
                    END;

            SELECT
                @errorlog_folder =
                    LEFT
                    (
                        @errorlog_folder,
                        LEN(@errorlog_folder) - PATINDEX(N'%[\/]%', REVERSE(@errorlog_folder)) + 1
                    ),
                @target_file =
                    RIGHT
                    (
                        @file_pattern,
                        PATINDEX(N'%[\/]%', REVERSE(N'/' + @file_pattern)) - 1
                    );

            EXECUTE sys.sp_executesql
                @oldest_file_sql,
              N'@folder nvarchar(4000),
                @file_name nvarchar(4000),
                @oldest_file sysname OUTPUT,
                @event_file_count bigint OUTPUT',
                @errorlog_folder,
                @target_file,
                @oldest_file OUTPUT,
                @event_file_count OUTPUT;

            SELECT
                @max_rollover_files =
                    TRY_CONVERT(bigint, sesf.value)
            FROM sys.server_event_sessions AS ses
            JOIN sys.server_event_session_targets AS sest
              ON sest.event_session_id = ses.event_session_id
            JOIN sys.server_event_session_fields AS sesf
              ON  sesf.event_session_id = sest.event_session_id
              AND sesf.object_id = sest.target_id
            WHERE ses.name = N'system_health'
            AND   sest.name = N'event_file'
            AND   sesf.name = N'max_rollover_files';
        END;
        ELSE
        BEGIN
            SELECT TOP (1)
                @oldest_file =
                    RIGHT
                    (
                        fx.file_name,
                        PATINDEX(N'%[\/]%', REVERSE(N'/' + fx.file_name)) - 1
                    )
            FROM sys.fn_xe_file_target_read_file(@file_pattern, NULL, NULL, NULL) AS fx;
        END;

        SELECT
            @oldest_file_ticks =
                TRY_CONVERT
                (
                    bigint,
                    SUBSTRING
                    (
                        @oldest_file,
                        CHARINDEX(N'_0_', @oldest_file) + 3,
                        18
                    )
                );

        IF @oldest_file_ticks > 100000000000000000
        BEGIN
            SELECT
                @oldest_file_date =
                    DATEADD
                    (
                        SECOND,
                        @oldest_file_ticks % 864000000000 / 10000000,
                        DATEADD
                        (
                            DAY,
                            @oldest_file_ticks / 864000000000,
                            CONVERT(datetime2(0), '16010101')
                        )
                    );
        END;

        IF  @oldest_file_date > @start_date
        AND
        (
             @event_file_count >= NULLIF(@max_rollover_files, 0)
          OR @event_file_count IS NULL
        )
        AND @event_tables > 0
        BEGIN
            SELECT
                @oldest_file_date_local =
                    CONVERT
                    (
                        nvarchar(19),
                        CASE
                            WHEN @server_time_zone IS NULL
                            THEN
                                DATEADD
                                (
                                    MINUTE,
                                    DATEDIFF
                                    (
                                        MINUTE,
                                        GETUTCDATE(),
                                        SYSDATETIME()
                                    ),
                                    @oldest_file_date
                                )
                            ELSE
                                CONVERT
                                (
                                    datetime2(0),
                                    @oldest_file_date AT TIME ZONE 'UTC' AT TIME ZONE @server_time_zone
                                )
                        END,
                        121
                    );

            RAISERROR('Warning: the oldest system_health file that is left starts at %s (server local time), which is after the start of the window. Events from before that time are not included. To keep more of them, raise max_file_size or max_rollover_files of the session.', 0, 1, @oldest_file_date_local) WITH NOWAIT;
        END;
    END; /*End file target collection*/

    /*
    Ring buffer collection: read from system_health ring_buffer target
    Used for Managed Instance (always) and on-prem when @use_ring_buffer = 1
    Faster than file target because it avoids disk I/O
    */
    IF @mi = 1
    OR @use_ring_buffer = 1
    BEGIN
        IF @debug = 1
        BEGIN
            RAISERROR('Starting ring_buffer analysis', 0, 0) WITH NOWAIT;
            RAISERROR('Inserting #x', 0, 0) WITH NOWAIT;
        END;

        INSERT
            #x
        WITH
            (TABLOCKX)
        (
            x
        )
        SELECT
            x =
                ISNULL
                (
                    TRY_CAST(t.target_data AS xml),
                    CONVERT(xml, N'<event>event</event>')
                )
        FROM sys.dm_xe_session_targets AS t
        JOIN sys.dm_xe_sessions AS s
          ON s.address = t.event_session_address
        WHERE s.name = N'system_health'
        AND   t.target_name = N'ring_buffer'
        OPTION(RECOMPILE);

        /*
        The ring buffer target returns about 4 MB of XML at most, oldest
        events first, and marks the output truncated="1" when it had to
        leave events out. The ones left out are the newest, so only warn
        when the window (@end_date, already UTC) reaches past the newest
        event that was returned.
        */
        SELECT
            @ring_buffer_events = x.x.value('(/RingBufferTarget/@eventCount)[1]', 'integer'),
            @ring_buffer_shown = x.x.value('count(/RingBufferTarget/event)', 'integer')
        FROM #x AS x
        WHERE x.x.exist('/RingBufferTarget[@truncated = "1"]') = 1
        AND   x.x.exist('(/RingBufferTarget/event/@timestamp)[last()][. < sql:variable("@end_date")]') = 1
        OPTION(RECOMPILE);

        IF @ring_buffer_shown IS NOT NULL
        BEGIN
            IF @mi = 0
            BEGIN
                RAISERROR('Warning: the system_health ring buffer output was cut off. It returned %i of its %i events, and the newest events are the ones missing. The event_file target has the full history: run with @use_ring_buffer = 0.', 0, 1, @ring_buffer_shown, @ring_buffer_events) WITH NOWAIT;
            END;
            ELSE
            BEGIN
                RAISERROR('Warning: the system_health ring buffer output was cut off. It returned %i of its %i events, and the newest events are the ones missing.', 0, 1, @ring_buffer_shown, @ring_buffer_events) WITH NOWAIT;
            END;
        END;

        /*Say so when the window starts before the oldest event in the buffer*/
        SELECT
            @ring_buffer_oldest = MIN(e.x.value('@timestamp', 'datetime2(7)'))
        FROM #x AS x
        CROSS APPLY x.x.nodes('/RingBufferTarget/event') AS e(x)
        OPTION(RECOMPILE);

        IF @ring_buffer_oldest > @start_date
        BEGIN
            SELECT
                @ring_buffer_oldest_local =
                    CONVERT
                    (
                        nvarchar(19),
                        CASE
                            WHEN @server_time_zone IS NULL
                            THEN
                                DATEADD
                                (
                                    MINUTE,
                                    DATEDIFF
                                    (
                                        MINUTE,
                                        GETUTCDATE(),
                                        SYSDATETIME()
                                    ),
                                    @ring_buffer_oldest
                                )
                            ELSE
                                CONVERT
                                (
                                    datetime2(7),
                                    @ring_buffer_oldest AT TIME ZONE 'UTC' AT TIME ZONE @server_time_zone
                                )
                        END,
                        121
                    );

            RAISERROR('Warning: the oldest event in the system_health ring buffer is from %s (server local time), which is after the start of the window. Nothing before that time is included.', 0, 1, @ring_buffer_oldest_local) WITH NOWAIT;
        END;

        IF @debug = 1
        BEGIN
            SELECT TOP (100)
                table_name = '#x, top 100 rows',
                x.*
            FROM #x AS x;
        END;

        IF @debug = 1
        BEGIN
            RAISERROR('Inserting #ring_buffer', 0, 0) WITH NOWAIT;
        END;

        INSERT
            #ring_buffer
        WITH
            (TABLOCKX)
        (
            ring_buffer,
            event_name
        )
        SELECT
            x = e.x.query('.'),
            /*
            Keep the name, so each event type below is a plain filter
            instead of another pass over every event with exist(@name).
            */
            event_name = e.x.value('@name', 'sysname')
        FROM #x AS x
        CROSS APPLY x.x.nodes('//event') AS e(x)
        WHERE 1 = 1
        AND   e.x.exist('@timestamp[.>= sql:variable("@waits_start_date") and .< sql:variable("@end_date")]') = 1
        AND
        (
             e.x.exist('@timestamp[.>= sql:variable("@start_date")]') = 1
          OR e.x.exist('@name[.= "sp_server_diagnostics_component_result"]') = 1
        )
        AND   e.x.exist('@name[.= "security_error_ring_buffer_recorded"]') = 0
        AND   e.x.exist('@name[.= "connectivity_ring_buffer_recorded"]') = 0
        OPTION(RECOMPILE);

        IF @debug = 1
        BEGIN
            SELECT TOP (100)
                table_name = '#ring_buffer, top 100 rows',
                x.*
            FROM #ring_buffer AS x;
        END;

        IF  @what_to_check IN ('all', 'waits')
        AND @skip_waits = 0
        BEGIN
            IF @debug = 1
            BEGIN
                RAISERROR('Checking ring_buffer waits', 0, 0) WITH NOWAIT;
                RAISERROR('Inserting #wait_info', 0, 0) WITH NOWAIT;
            END;

            INSERT
                #wait_info
            WITH
                (TABLOCKX)
            (
                wait_info
            )
            SELECT
                rb.ring_buffer
            FROM #ring_buffer AS rb
            WHERE rb.event_name IN (N'wait_info', N'wait_info_external')
            OPTION(RECOMPILE);
        END;
        /*
        'cpu' and 'waits' belong here too: the worker-thread and
        pending-task sections read this table under 'cpu', and the
        waits-by-count/duration sections read it under 'waits' — the
        file-target routing table collects it for both, and this guard
        has to stay in step or the ring-buffer path silently returns
        nothing for those checks.
        */
        IF @what_to_check IN ('all', 'cpu', 'disk', 'locking', 'system', 'memory', 'waits')
        BEGIN
            IF @debug = 1
            BEGIN
                RAISERROR('Checking ring_buffer sp_server_diagnostics_component_result', 0, 0) WITH NOWAIT;
                RAISERROR('Inserting #sp_server_diagnostics_component_result', 0, 0) WITH NOWAIT;
            END;

            INSERT
                #sp_server_diagnostics_component_result
            WITH
                (TABLOCKX)
            (
                sp_server_diagnostics_component_result
            )
            SELECT
                rb.ring_buffer
            FROM #ring_buffer AS rb
            WHERE rb.event_name = N'sp_server_diagnostics_component_result'
            OPTION(RECOMPILE);
        END;

        IF
        (
             @what_to_check IN ('all', 'locking')
         AND @skip_locks = 0
        )
        BEGIN
            IF @debug = 1
            BEGIN
                RAISERROR('Checking ring_buffer deadlocks', 0, 0) WITH NOWAIT;
                RAISERROR('Inserting #xml_deadlock_report', 0, 0) WITH NOWAIT;
            END;

            INSERT
                #xml_deadlock_report
            WITH
                (TABLOCKX)
            (
                xml_deadlock_report
            )
            SELECT
                rb.ring_buffer
            FROM #ring_buffer AS rb
            WHERE rb.event_name = N'xml_deadlock_report'
            OPTION(RECOMPILE);
        END;

        /* Add scheduler_monitor collection for MI */
        IF @what_to_check IN ('all', 'system', 'cpu')
        BEGIN
            IF @debug = 1
            BEGIN
                RAISERROR('Checking ring_buffer scheduler monitor', 0, 0) WITH NOWAIT;
                RAISERROR('Inserting #scheduler_monitor', 0, 0) WITH NOWAIT;
            END;

            INSERT
                #scheduler_monitor
            WITH
                (TABLOCKX)
            (
                scheduler_monitor
            )
            SELECT
                rb.ring_buffer
            FROM #ring_buffer AS rb
            WHERE rb.event_name = N'scheduler_monitor_system_health_ring_buffer_recorded'
            OPTION(RECOMPILE);
        END;

        /* Deadlocked, non-yielding and stalled schedulers */
        IF @what_to_check IN ('all', 'system', 'cpu')
        BEGIN
            INSERT
                #scheduler_problem
            WITH
                (TABLOCKX)
            (
                scheduler_problem
            )
            SELECT
                rb.ring_buffer
            FROM #ring_buffer AS rb
            WHERE rb.event_name IN
            (
                N'scheduler_monitor_deadlock_ring_buffer_recorded',
                N'scheduler_monitor_non_yielding_ring_buffer_recorded',
                N'scheduler_monitor_non_yielding_iocp_ring_buffer_recorded',
                N'scheduler_monitor_non_yielding_rm_ring_buffer_recorded',
                N'scheduler_monitor_stalled_dispatcher_ring_buffer_recorded'
            )
            OPTION(RECOMPILE);
        END;

        /* Add error_reported collection for MI */
        IF @what_to_check IN ('all', 'system')
        BEGIN
            IF @debug = 1
            BEGIN
                RAISERROR('Checking ring_buffer error reported events', 0, 0) WITH NOWAIT;
                RAISERROR('Inserting #error_reported', 0, 0) WITH NOWAIT;
            END;

            INSERT
                #error_reported
            WITH
                (TABLOCKX)
            (
                error_reported
            )
            SELECT
                rb.ring_buffer
            FROM #ring_buffer AS rb
            WHERE rb.event_name = N'error_reported'
            OPTION(RECOMPILE);
        END;

        /* Add memory_broker collection for MI */
        IF @what_to_check IN ('all', 'memory')
        BEGIN
            IF @debug = 1
            BEGIN
                RAISERROR('Checking ring_buffer memory broker events', 0, 0) WITH NOWAIT;
                RAISERROR('Inserting #memory_broker', 0, 0) WITH NOWAIT;
            END;

            INSERT
                #memory_broker
            WITH
                (TABLOCKX)
            (
                memory_broker
            )
            SELECT
                rb.ring_buffer
            FROM #ring_buffer AS rb
            WHERE rb.event_name = N'memory_broker_ring_buffer_recorded'
            OPTION(RECOMPILE);
        END;

        /* Add memory node OOM collection for MI */
        IF @what_to_check IN ('all', 'memory')
        BEGIN
            IF @debug = 1
            BEGIN
                RAISERROR('Checking ring_buffer memory node OOM events', 0, 0) WITH NOWAIT;
                RAISERROR('Inserting #memory_node_oom', 0, 0) WITH NOWAIT;
            END;

            INSERT
                #memory_node_oom
            WITH
                (TABLOCKX)
            (
                memory_node_oom
            )
            SELECT
                rb.ring_buffer
            FROM #ring_buffer AS rb
            WHERE rb.event_name = N'memory_node_oom_ring_buffer_recorded'
            OPTION(RECOMPILE);
        END;

    END; /*End Managed Instance collection*/

    /*Without a running session or its target, say so: "nothing found" would be wrong*/
    IF  EXISTS
        (
            SELECT
                1/0
            FROM @collection_areas AS ca
            WHERE ca.should_collect = 1
        )
    AND NOT EXISTS (SELECT 1/0 FROM #wait_info AS x)
    AND NOT EXISTS (SELECT 1/0 FROM #sp_server_diagnostics_component_result AS x)
    AND NOT EXISTS (SELECT 1/0 FROM #xml_deadlock_report AS x)
    AND NOT EXISTS (SELECT 1/0 FROM #scheduler_monitor AS x)
    AND NOT EXISTS (SELECT 1/0 FROM #scheduler_problem AS x)
    AND NOT EXISTS (SELECT 1/0 FROM #error_reported AS x)
    AND NOT EXISTS (SELECT 1/0 FROM #memory_broker AS x)
    AND NOT EXISTS (SELECT 1/0 FROM #memory_node_oom AS x)
    BEGIN
        IF @session_running = 0
        BEGIN
            RAISERROR('No events were read, and the system_health session is not running or does not exist. Look for it in sys.server_event_sessions (defined) and sys.dm_xe_sessions (running).', 16, 1) WITH NOWAIT;
            RETURN;
        END;

        IF @target_found = 0
        BEGIN
            RAISERROR('No events were read, and the system_health session has no %s target. Look at its targets in sys.dm_xe_session_targets, joined to sys.dm_xe_sessions.', 16, 1, @target_name) WITH NOWAIT;
            RETURN;
        END;
    END;
    ELSE IF @session_running = 0
    BEGIN
        RAISERROR('The system_health session is not running, so newer events are missing.', 10, 1) WITH NOWAIT;
    END;
    ELSE IF @target_found = 0
    AND     @target_name = N'event_file'
    BEGIN
        RAISERROR('The system_health session has no event_file target, so newer events are missing.', 10, 1) WITH NOWAIT;
    END;

    /*
    Each sp_server_diagnostics_component_result event belongs to one
    component (SYSTEM, RESOURCE, QUERY_PROCESSING, IO_SUBSYSTEM, EVENTS).
    Tag every row once so each section below reads only its own events,
    instead of running an exist() over all of them. component is the
    event's first data field, so the first text in the event is its
    name; the @name lookup is the fallback.
    */
    UPDATE
        sdcr
    SET
        sdcr.component =
            CASE
                WHEN sdcr.sp_server_diagnostics_component_result.value('(/event/data/@name)[1]', 'varchar(30)') = 'component'
                THEN sdcr.sp_server_diagnostics_component_result.value('(/event/data/text/text())[1]', 'varchar(30)')
                ELSE sdcr.sp_server_diagnostics_component_result.value('(/event/data[@name="component"]/text/text())[1]', 'varchar(30)')
            END
    FROM #sp_server_diagnostics_component_result AS sdcr
    OPTION(RECOMPILE);

    IF @debug = 1
    BEGIN
        SELECT TOP (100)
            table_name = '#wait_info, top 100 rows',
            x.*
        FROM #wait_info AS x;

        SELECT TOP (100)
            table_name = '#sp_server_diagnostics_component_result, top 100 rows',
            x.*
        FROM #sp_server_diagnostics_component_result AS x;

        SELECT TOP (100)
            table_name = '#xml_deadlock_report, top 100 rows',
            x.*
        FROM #xml_deadlock_report AS x;

        SELECT TOP (100)
            table_name = '#scheduler_monitor, top 100 rows',
            x.*
        FROM #scheduler_monitor AS x;

        SELECT TOP (100)
            table_name = '#error_reported, top 100 rows',
            x.*
        FROM #error_reported AS x;

        SELECT TOP (100)
            table_name = '#memory_broker, top 100 rows',
            x.*
        FROM #memory_broker AS x;

        SELECT TOP (100)
            table_name = '#memory_node_oom, top 100 rows',
            x.*
        FROM #memory_node_oom AS x;
    END;

    /*Parse out the wait_info data*/
    IF  @what_to_check IN ('all', 'waits')
    AND @skip_waits = 0
    BEGIN
        IF @debug = 1
        BEGIN
            RAISERROR('Parsing queries with significant waits', 0, 0) WITH NOWAIT;
        END;

        SELECT
            event_time =
                CASE
                    WHEN @server_time_zone IS NULL
                    THEN
                        DATEADD
                        (
                            MINUTE,
                            DATEDIFF
                            (
                                MINUTE,
                                GETUTCDATE(),
                                SYSDATETIME()
                            ),
                            w.x.value('@timestamp', 'datetime2')
                        )
                    ELSE
                        CONVERT
                        (
                            datetime2(7),
                            w.x.value('@timestamp', 'datetime2') AT TIME ZONE 'UTC' AT TIME ZONE @server_time_zone
                        )
                END,
            event_time_utc = w.x.value('@timestamp', 'datetime2'),
            wait_type = w.x.value('(data[@name="wait_type"]/text/text())[1]', 'nvarchar(60)'),
            duration_ms = CONVERT(bigint, w.x.value('(data[@name="duration"]/value/text())[1]', 'bigint')),
            signal_duration_ms = CONVERT(bigint, w.x.value('(data[@name="signal_duration"]/value/text())[1]', 'bigint')),
            wait_resource = w.x.value('(data[@name="wait_resource"]/value/text())[1]', 'nvarchar(256)'),
            sql_text_pre = w.x.value('(action[@name="sql_text"]/value/text())[1]', 'nvarchar(max)'),
            session_id = w.x.value('(action[@name="session_id"]/value/text())[1]', 'integer'),
            /* Only the @debug output reads this XML copy */
            xml =
                CASE
                    WHEN @debug = 1
                    THEN w.x.query('.')
                END
        INTO #waits_queries
        FROM #wait_info AS wi
        CROSS APPLY wi.wait_info.nodes('//event') AS w(x)
        WHERE
        (
            (
                    w.x.exist('(action[@name="session_id"]/value/text())[.= 0]') = 0
                AND
                (
                        w.x.exist('(action[@name="sql_text"]/value/text())') = 1
                    /* A background session that waits for a lock has no text */
                     OR w.x.exist('(data[@name="wait_type"]/text/text())[substring(., 1, 4) = "LCK_"]') = 1
                )
            )
            /* A request that waits for a worker has no session and no text yet */
         OR w.x.exist('(data[@name="wait_type"]/text/text())[.= "SOS_WORKER"]') = 1
        )
        /* Skip only statements that start with BACKUP, not any text that mentions it */
        AND   LTRIM
              (
                  REPLACE
                  (
                      REPLACE
                      (
                          REPLACE
                          (
                              LEFT(ISNULL(w.x.value('(action[@name="sql_text"]/value/text())[1]', 'nvarchar(max)'), N''), 200),
                              NCHAR(9),
                              N' '
                          ),
                          NCHAR(10),
                          N' '
                      ),
                      NCHAR(13),
                      N' '
                  )
              ) NOT LIKE N'BACKUP%' COLLATE Latin1_General_100_CI_AS
        AND   w.x.exist('(data[@name="duration"]/value/text())[.>= sql:variable("@wait_duration_ms")]') = 1
        /* Compare the wait type as a value, not one exist() per ignored wait */
        AND   NOT EXISTS
              (
                  SELECT
                      1/0
                  FROM #ignore_waits AS i
                  WHERE i.wait_type = w.x.value('(data[@name="wait_type"]/text/text())[1]', 'nvarchar(60)')
              )
        OPTION(RECOMPILE, MAXDOP 1);

        IF @debug = 1
        BEGIN
            RAISERROR('Adding query_text to #waits_queries', 0, 0) WITH NOWAIT;
        END;

        ALTER TABLE #waits_queries
        ADD query_text AS
            REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
            REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
            REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                sql_text_pre COLLATE Latin1_General_BIN2,
            NCHAR(31),N'?'),NCHAR(30),N'?'),NCHAR(29),N'?'),NCHAR(28),N'?'),NCHAR(27),N'?'),NCHAR(26),N'?'),NCHAR(25),N'?'),NCHAR(24),N'?'),NCHAR(23),N'?'),NCHAR(22),N'?'),
            NCHAR(21),N'?'),NCHAR(20),N'?'),NCHAR(19),N'?'),NCHAR(18),N'?'),NCHAR(17),N'?'),NCHAR(16),N'?'),NCHAR(15),N'?'),NCHAR(14),N'?'),NCHAR(12),N'?'),
            NCHAR(11),N'?'),NCHAR(8),N'?'),NCHAR(7),N'?'),NCHAR(6),N'?'),NCHAR(5),N'?'),NCHAR(4),N'?'),NCHAR(3),N'?'),NCHAR(2),N'?'),NCHAR(1),N'?'),NCHAR(0),N'?')
        PERSISTED;

        IF @debug = 1
        BEGIN
            SELECT TOP (100)
                table_name = '#waits_queries, top 100 rows',
                x.*
            FROM #waits_queries AS x
            ORDER BY
                x.event_time DESC;
        END;

        /* First logging section, queries with significant waits*/
        IF NOT EXISTS
        (
            SELECT
                1/0
            FROM #waits_queries AS wq
        )
        BEGIN
            IF @log_to_table = 0
            BEGIN
                /* No results logic, only return if not logging */
                SELECT
                    finding =
                        CASE
                            WHEN @what_to_check NOT IN ('all', 'waits')
                            THEN 'waits skipped, @what_to_check set to ' +
                                 @what_to_check
                            WHEN @skip_waits = 1
                            THEN 'waits skipped, @skip_waits set to 1'
                            WHEN @what_to_check IN ('all', 'waits')
                            THEN 'no queries with significant waits found between ' +
                                 RTRIM(CONVERT(date, @start_date_local)) +
                                 ' and ' +
                                 RTRIM(CONVERT(date, @end_date_local)) +
                                 ' with a minimum duration of ' +
                                 RTRIM(@wait_duration_ms) +
                                 'ms.'
                            ELSE 'no queries with significant waits found!'
                        END;

                RAISERROR('No queries with significant waits found', 0, 0) WITH NOWAIT;
            END;
        END;
        ELSE
        BEGIN
            /* Build the query */
            SET @dsql = N'
            SELECT
                ' + CASE
                        WHEN @log_to_table = 1
                        THEN N''
                        ELSE N'finding = ''queries with significant waits'','
                    END +
              N'
                wq.event_time,
                ' + CASE
                        WHEN @log_to_table = 1
                        THEN N'wq.event_time_utc,'
                        ELSE N''
                    END + N'
                wq.wait_type,
                duration_ms =
                    REPLACE
                    (
                        CONVERT
                        (
                            nvarchar(30),
                            CONVERT
                            (
                                money,
                                wq.duration_ms
                            ),
                            1
                        ),
                    N''.00'',
                    N''''
                    ),
                signal_duration_ms =
                    REPLACE
                    (
                        CONVERT
                        (
                            nvarchar(30),
                            CONVERT
                            (
                                money,
                                wq.signal_duration_ms
                            ),
                            1
                        ),
                    N''.00'',
                    N''''
                    ),
                wq.wait_resource,
                query_text =
                    CASE
                        WHEN wq.query_text IS NOT NULL
                        THEN
                            (
                                SELECT
                                    [processing-instruction(query)] =
                                        REPLACE(wq.query_text, N''?>'', N''? >'')
                                FOR XML
                                    PATH(N''''),
                                    TYPE
                            )
                    END,
                wq.session_id
            FROM #waits_queries AS wq';

            /* Add the WHERE clause only for table logging */
            IF @log_to_table = 1
            BEGIN
                SET @mdsql_execute =
                    REPLACE
                    (
                        REPLACE
                        (
                            REPLACE
                            (
                                @mdsql_template,
                                '{table_check_literal}',
                                REPLACE(@log_table_significant_waits, N'''', N'''''')
                            ),
                            '{table_check}',
                            @log_table_significant_waits
                        ),
                        '{date_column}',
                        'event_time'
                    );

                IF @debug = 1
                BEGIN
                    PRINT @mdsql_execute;
                END;

                EXECUTE sys.sp_executesql
                    @mdsql_execute,
                  N'@max_event_time_utc datetime2(7) OUTPUT,
                    @fallback_date_utc datetime2(7)',
                    @max_event_time_utc OUTPUT,
                    @fallback_date_utc;

                SET @dsql += N'
            WHERE wq.event_time_utc > @max_event_time_utc';
            END;

            /* Add the ORDER BY clause */
            SET @dsql += N'
            ORDER BY
                wq.duration_ms DESC
            OPTION(RECOMPILE);
            ';

            /* Handle table logging */
            IF @log_to_table = 1
            BEGIN
                SET @insert_sql = N'
            INSERT INTO
                ' + @log_table_significant_waits + N'
            (
                event_time,
                event_time_utc,
                wait_type,
                duration_ms,
                signal_duration_ms,
                wait_resource,
                query_text,
                session_id
            )' +
                @dsql;

                IF @debug = 1
                BEGIN
                    PRINT @insert_sql;
                END;

                EXECUTE sys.sp_executesql
                    @insert_sql,
                  N'@max_event_time_utc datetime2(7)',
                    @max_event_time_utc;
            END;

            /* Execute the query for client results */
            IF @log_to_table = 0
            BEGIN
                IF @debug = 1
                BEGIN
                    PRINT @dsql;
                END;

                EXECUTE sys.sp_executesql
                    @dsql;
            END;
        END;

        /*Waits by count*/
        IF @debug = 1
        BEGIN
            RAISERROR('Parsing #waits_by_count', 0, 0) WITH NOWAIT;
        END;

        SELECT
            event_time =
                CASE
                    WHEN @server_time_zone IS NULL
                    THEN
                        DATEADD
                        (
                            MINUTE,
                            DATEDIFF
                            (
                                MINUTE,
                                GETUTCDATE(),
                                SYSDATETIME()
                            ),
                            wi.sp_server_diagnostics_component_result.value('(/event/@timestamp)[1]', 'datetime2')
                        )
                    ELSE
                        CONVERT
                        (
                            datetime2(7),
                            wi.sp_server_diagnostics_component_result.value('(/event/@timestamp)[1]', 'datetime2') AT TIME ZONE 'UTC' AT TIME ZONE @server_time_zone
                        )
                END,
            event_time_utc = wi.sp_server_diagnostics_component_result.value('(/event/@timestamp)[1]', 'datetime2'),
            wait_type = w2.x2.value('@waitType', 'nvarchar(60)'),
            waits = w2.x2.value('@waits', 'bigint'),
            average_wait_time_ms = CONVERT(bigint, w2.x2.value('@averageWaitTime', 'bigint')),
            max_wait_time_ms = CONVERT(bigint, w2.x2.value('@maxWaitTime', 'bigint')),
            /* Only the @debug output reads this XML copy */
            xml =
                CASE
                    WHEN @debug = 1
                    THEN wi.sp_server_diagnostics_component_result.query('/event')
                END
        INTO #topwaits_count
        FROM #sp_server_diagnostics_component_result AS wi
        CROSS APPLY wi.sp_server_diagnostics_component_result.nodes('/event/data/value/queryProcessing/topWaits/nonPreemptive/byCount/wait') AS w2(x2)
        WHERE wi.component = 'QUERY_PROCESSING'
        /*
        Compare the wait type as a value: an exist() per ignored wait ran
        one XQuery for every wait row times every row in #ignore_waits.
        */
        AND   NOT EXISTS
              (
                  SELECT
                      1/0
                  FROM #ignore_waits AS i
                  WHERE i.wait_type = w2.x2.value('@waitType', 'nvarchar(60)')
              )
        OPTION(RECOMPILE, MAXDOP 1);

        IF @debug = 1
        BEGIN
            SELECT TOP (100)
                table_name = '#topwaits_count, top 100 rows',
                x.*
            FROM #topwaits_count AS x
            ORDER BY
                x.event_time DESC;
        END;

        /*
        Each system_health snapshot reports the waits, average and max
        wait time since the server started, so they are not added up or
        averaged over a bucket, and they start again after a restart.
        Each bucket shows the values of its newest snapshot, one for
        each wait type.
        */
        SELECT
            finding = 'waits by count',
            x.event_time_rounded,
            x.wait_type,
            x.waits,
            x.average_wait_time_ms,
            x.max_wait_time_ms
        INTO #tc
        FROM
        (
            SELECT
                r.event_time_rounded,
                tc.wait_type,
                tc.waits,
                tc.average_wait_time_ms,
                tc.max_wait_time_ms,
                n =
                    ROW_NUMBER() OVER
                    (
                        PARTITION BY
                            tc.wait_type,
                            r.event_time_rounded
                        ORDER BY
                            tc.event_time_utc DESC
                    )
            FROM #topwaits_count AS tc
            CROSS APPLY
            (
                SELECT
                    event_time_rounded =
                        DATEADD
                        (
                            MINUTE,
                            DATEDIFF
                            (
                                MINUTE,
                                '19000101',
                                tc.event_time
                            ) / @wait_round_interval_minutes *
                                @wait_round_interval_minutes,
                            '19000101'
                        )
            ) AS r
        ) AS x
        WHERE x.n = 1
        OPTION(RECOMPILE, MAXDOP 1);

        /* Waits by count logging section */
        IF NOT EXISTS
        (
            SELECT
                1/0
            FROM #tc AS t
        )
        BEGIN
            IF @log_to_table = 0
            BEGIN
                /* No results logic, only return if not logging */
                SELECT
                    finding =
                        CASE
                            WHEN @what_to_check NOT IN ('all', 'waits')
                            THEN 'waits skipped, @what_to_check set to ' +
                                 @what_to_check
                            WHEN @skip_waits = 1
                            THEN 'waits skipped, @skip_waits set to 1'
                            WHEN @what_to_check IN ('all', 'waits')
                            THEN 'no significant waits found between ' +
                                 RTRIM(CONVERT(date, @start_date_local)) +
                                 ' and ' +
                                 RTRIM(CONVERT(date, @end_date_local)) +
                                 '.'
                            ELSE 'no significant waits found!'
                        END;

                RAISERROR('No waits by count found', 0, 0) WITH NOWAIT;
            END;
        END;
        ELSE
        BEGIN
            /* Build the query */
            SET @dsql = N'
            SELECT
                ' + CASE
                        WHEN @log_to_table = 1
                        THEN N''
                        ELSE N'finding = ''waits by count'','
                    END +
              N'
                t.event_time_rounded,
                ' + CASE
                        WHEN @log_to_table = 1
                        THEN N'
                CASE
                    WHEN @server_time_zone IS NULL
                    THEN
                        DATEADD
                        (
                            MINUTE,
                            0 - DATEDIFF
                                (
                                    MINUTE,
                                    GETUTCDATE(),
                                    SYSDATETIME()
                                ),
                            t.event_time_rounded
                        )
                    ELSE
                        CONVERT
                        (
                            datetime2(7),
                            SWITCHOFFSET
                            (
                                CONVERT(datetime2(7), t.event_time_rounded) AT TIME ZONE @server_time_zone,
                                ''+00:00''
                            )
                        )
                END,'
                        ELSE N''
                    END + N'
                t.wait_type,
                waits =
                    REPLACE
                    (
                        CONVERT
                        (
                            nvarchar(30),
                            CONVERT
                            (
                                money,
                                t.waits
                            ),
                            1
                        ),
                    N''.00'',
                    N''''
                    ),
                average_wait_time_ms =
                    REPLACE
                    (
                        CONVERT
                        (
                            nvarchar(30),
                            CONVERT
                            (
                                money,
                                t.average_wait_time_ms
                            ),
                            1
                        ),
                    N''.00'',
                    N''''
                    ),
                max_wait_time_ms =
                    REPLACE
                    (
                        CONVERT
                        (
                            nvarchar(30),
                            CONVERT
                            (
                                money,
                                t.max_wait_time_ms
                            ),
                            1
                        ),
                    N''.00'',
                    N''''
                    )
            FROM #tc AS t';

            /* Add the WHERE clause only for table logging */
            IF @log_to_table = 1
            BEGIN
                SET @mdsql_execute =
                    REPLACE
                    (
                        REPLACE
                        (
                            REPLACE
                            (
                                @mdsql_template,
                                '{table_check_literal}',
                                REPLACE(@log_table_waits_by_count, N'''', N'''''')
                            ),
                            '{table_check}',
                            @log_table_waits_by_count
                        ),
                        '{date_column}',
                        'event_time_rounded'
                    );

                IF @debug = 1
                BEGIN
                    PRINT @mdsql_execute;
                END;

                EXECUTE sys.sp_executesql
                    @mdsql_execute,
                  N'@max_event_time_utc datetime2(7) OUTPUT,
                    @fallback_date_utc datetime2(7)',
                    @max_event_time_utc OUTPUT,
                    @fallback_date_waits_utc;

                SET @dsql += N'
            WHERE CASE
                      WHEN @server_time_zone IS NULL
                      THEN
                          DATEADD
                          (
                              MINUTE,
                              0 - DATEDIFF
                                  (
                                      MINUTE,
                                      GETUTCDATE(),
                                      SYSDATETIME()
                                  ),
                              t.event_time_rounded
                          )
                      ELSE
                          CONVERT
                          (
                              datetime2(7),
                              SWITCHOFFSET
                              (
                                  CONVERT(datetime2(7), t.event_time_rounded) AT TIME ZONE @server_time_zone,
                                  ''+00:00''
                              )
                          )
                  END > @max_event_time_utc
            AND   CASE
                      WHEN @server_time_zone IS NULL
                      THEN
                          DATEADD
                          (
                              MINUTE,
                              0 - DATEDIFF
                                  (
                                      MINUTE,
                                      GETUTCDATE(),
                                      SYSDATETIME()
                                  ),
                              DATEADD(MINUTE, @wait_round_interval_minutes, t.event_time_rounded)
                          )
                      ELSE
                          CONVERT
                          (
                              datetime2(7),
                              SWITCHOFFSET
                              (
                                  CONVERT(datetime2(7), DATEADD(MINUTE, @wait_round_interval_minutes, t.event_time_rounded)) AT TIME ZONE @server_time_zone,
                                  ''+00:00''
                              )
                          )
                  END <= @complete_date_utc';
            END;

            /* Add the ORDER BY clause */
            SET @dsql += N'
            ORDER BY
                t.event_time_rounded DESC,
                t.waits DESC
            OPTION(RECOMPILE);
            ';

            /* Handle table logging */
            IF @log_to_table = 1
            BEGIN
                SET @insert_sql = N'
            INSERT INTO
                ' + @log_table_waits_by_count + N'
            (
                event_time_rounded,
                event_time_utc,
                wait_type,
                waits,
                average_wait_time_ms,
                max_wait_time_ms
            )' +
                @dsql;

                IF @debug = 1
                BEGIN
                    PRINT @insert_sql;
                END;

                EXECUTE sys.sp_executesql
                    @insert_sql,
                  N'@max_event_time_utc datetime2(7),
                    @server_time_zone sysname,
                    @complete_date_utc datetime2(7),
                    @wait_round_interval_minutes bigint',
                    @max_event_time_utc,
                    @server_time_zone,
                    @complete_date_utc,
                    @wait_round_interval_minutes;
            END;

            /* Execute the query for client results */
            IF @log_to_table = 0
            BEGIN
                IF @debug = 1
                BEGIN
                    PRINT @dsql;
                END;

                EXECUTE sys.sp_executesql
                    @dsql,
                  N'@server_time_zone sysname',
                    @server_time_zone;
            END;
        END;

        /*Grab waits by duration*/
        IF @debug = 1
        BEGIN
            RAISERROR('Parsing waits by duration', 0, 0) WITH NOWAIT;
        END;

        SELECT
            event_time =
                CASE
                    WHEN @server_time_zone IS NULL
                    THEN
                        DATEADD
                        (
                            MINUTE,
                            DATEDIFF
                            (
                                MINUTE,
                                GETUTCDATE(),
                                SYSDATETIME()
                            ),
                            wi.sp_server_diagnostics_component_result.value('(/event/@timestamp)[1]', 'datetime2')
                        )
                    ELSE
                        CONVERT
                        (
                            datetime2(7),
                            wi.sp_server_diagnostics_component_result.value('(/event/@timestamp)[1]', 'datetime2') AT TIME ZONE 'UTC' AT TIME ZONE @server_time_zone
                        )
                END,
            event_time_utc = wi.sp_server_diagnostics_component_result.value('(/event/@timestamp)[1]', 'datetime2'),
            wait_type = w2.x2.value('@waitType', 'nvarchar(60)'),
            waits = w2.x2.value('@waits', 'bigint'),
            average_wait_time_ms = CONVERT(bigint, w2.x2.value('@averageWaitTime', 'bigint')),
            max_wait_time_ms = CONVERT(bigint, w2.x2.value('@maxWaitTime', 'bigint')),
            /* Only the @debug output reads this XML copy */
            xml =
                CASE
                    WHEN @debug = 1
                    THEN wi.sp_server_diagnostics_component_result.query('/event')
                END
        INTO #topwaits_duration
        FROM #sp_server_diagnostics_component_result AS wi
        CROSS APPLY wi.sp_server_diagnostics_component_result.nodes('/event/data/value/queryProcessing/topWaits/nonPreemptive/byDuration/wait') AS w2(x2)
        WHERE wi.component = 'QUERY_PROCESSING'
        /*
        Compare the wait type as a value: an exist() per ignored wait ran
        one XQuery for every wait row times every row in #ignore_waits.
        */
        AND   NOT EXISTS
              (
                  SELECT
                      1/0
                  FROM #ignore_waits AS i
                  WHERE i.wait_type = w2.x2.value('@waitType', 'nvarchar(60)')
              )
        OPTION(RECOMPILE, MAXDOP 1);

        IF @debug = 1
        BEGIN
            SELECT TOP (100)
                table_name = '#topwaits_duration, top 100 rows',
                x.*
            FROM #topwaits_duration AS x
            ORDER BY
                x.event_time DESC;
        END;

        /*
        Each system_health snapshot reports the waits, average and max
        wait time since the server started, so they are not added up or
        averaged over a bucket, and they start again after a restart.
        Each bucket shows the values of its newest snapshot, one for
        each wait type.
        */
        SELECT
            finding = 'waits by duration',
            x.event_time_rounded,
            x.wait_type,
            x.waits,
            x.average_wait_time_ms,
            x.max_wait_time_ms
        INTO #td
        FROM
        (
            SELECT
                r.event_time_rounded,
                td.wait_type,
                td.waits,
                td.average_wait_time_ms,
                td.max_wait_time_ms,
                n =
                    ROW_NUMBER() OVER
                    (
                        PARTITION BY
                            td.wait_type,
                            r.event_time_rounded
                        ORDER BY
                            td.event_time_utc DESC
                    )
            FROM #topwaits_duration AS td
            CROSS APPLY
            (
                SELECT
                    event_time_rounded =
                        DATEADD
                        (
                            MINUTE,
                            DATEDIFF
                            (
                                MINUTE,
                                '19000101',
                                td.event_time
                            ) / @wait_round_interval_minutes *
                                @wait_round_interval_minutes,
                            '19000101'
                        )
            ) AS r
        ) AS x
        WHERE x.n = 1
        AND   x.average_wait_time_ms >= @wait_duration_ms
        OPTION(RECOMPILE, MAXDOP 1);

        /* Waits by duration logging section */
        IF NOT EXISTS
        (
            SELECT
                1/0
            FROM #td AS t
        )
        BEGIN
            IF @log_to_table = 0
            BEGIN
                /* No results logic, only return if not logging */
                SELECT
                    finding =
                        CASE
                            WHEN @what_to_check NOT IN ('all', 'waits')
                            THEN 'waits skipped, @what_to_check set to ' +
                                 @what_to_check
                            WHEN @skip_waits = 1
                            THEN 'waits skipped, @skip_waits set to 1'
                            WHEN EXISTS
                                 (
                                     SELECT
                                         1/0
                                     FROM #topwaits_duration AS td
                                 )
                            THEN 'no wait type had an average wait of at least ' +
                                 RTRIM(@wait_duration_ms) +
                                 'ms between ' +
                                 RTRIM(CONVERT(date, @start_date_local)) +
                                 ' and ' +
                                 RTRIM(CONVERT(date, @end_date_local)) +
                                 '. A lower @wait_duration_ms shows more, and waits by count lists the waits with short averages.'
                            WHEN @what_to_check IN ('all', 'waits')
                            THEN 'no significant waits found between ' +
                                 RTRIM(CONVERT(date, @start_date_local)) +
                                 ' and ' +
                                 RTRIM(CONVERT(date, @end_date_local)) +
                                 ' with a minimum average duration of ' +
                                 RTRIM(@wait_duration_ms) +
                                 'ms.'
                            ELSE 'no significant waits found!'
                        END;

                RAISERROR('No waits by duration', 0, 0) WITH NOWAIT;
            END;
        END;
        ELSE
        BEGIN
            /* Build the query */
            SET @dsql = N'
            SELECT
                ' + CASE
                        WHEN @log_to_table = 1
                        THEN N''
                        ELSE N'finding = ''waits by duration'','
                    END +
              N'
                t.event_time_rounded,
                ' + CASE
                        WHEN @log_to_table = 1
                        THEN N'
                CASE
                    WHEN @server_time_zone IS NULL
                    THEN
                        DATEADD
                        (
                            MINUTE,
                            0 - DATEDIFF
                                (
                                    MINUTE,
                                    GETUTCDATE(),
                                    SYSDATETIME()
                                ),
                            t.event_time_rounded
                        )
                    ELSE
                        CONVERT
                        (
                            datetime2(7),
                            SWITCHOFFSET
                            (
                                CONVERT(datetime2(7), t.event_time_rounded) AT TIME ZONE @server_time_zone,
                                ''+00:00''
                            )
                        )
                END,'
                        ELSE N''
                    END + N'
                t.wait_type,' +
                CASE
                    WHEN @log_to_table = 1
                    THEN N''
                    ELSE N'
                waits =
                    REPLACE
                    (
                        CONVERT
                        (
                            nvarchar(30),
                            CONVERT
                            (
                                money,
                                t.waits
                            ),
                            1
                        ),
                    N''.00'',
                    N''''
                    ),'
                END + N'
                average_wait_time_ms =
                    REPLACE
                    (
                        CONVERT
                        (
                            nvarchar(30),
                            CONVERT
                            (
                                money,
                                t.average_wait_time_ms
                            ),
                            1
                        ),
                    N''.00'',
                    N''''
                    ),
                max_wait_time_ms =
                    REPLACE
                    (
                        CONVERT
                        (
                            nvarchar(30),
                            CONVERT
                            (
                                money,
                                t.max_wait_time_ms
                            ),
                            1
                        ),
                    N''.00'',
                    N''''
                    )
            FROM #td AS t';

            /* Add the WHERE clause only for table logging */
            IF @log_to_table = 1
            BEGIN
                SET @mdsql_execute =
                    REPLACE
                    (
                        REPLACE
                        (
                            REPLACE
                            (
                                @mdsql_template,
                                '{table_check_literal}',
                                REPLACE(@log_table_waits_by_duration, N'''', N'''''')
                            ),
                            '{table_check}',
                            @log_table_waits_by_duration
                        ),
                        '{date_column}',
                        'event_time_rounded'
                    );

                IF @debug = 1
                BEGIN
                    PRINT @mdsql_execute;
                END;

                EXECUTE sys.sp_executesql
                    @mdsql_execute,
                  N'@max_event_time_utc datetime2(7) OUTPUT,
                    @fallback_date_utc datetime2(7)',
                    @max_event_time_utc OUTPUT,
                    @fallback_date_waits_utc;

                SET @dsql += N'
            WHERE CASE
                      WHEN @server_time_zone IS NULL
                      THEN
                          DATEADD
                          (
                              MINUTE,
                              0 - DATEDIFF
                                  (
                                      MINUTE,
                                      GETUTCDATE(),
                                      SYSDATETIME()
                                  ),
                              t.event_time_rounded
                          )
                      ELSE
                          CONVERT
                          (
                              datetime2(7),
                              SWITCHOFFSET
                              (
                                  CONVERT(datetime2(7), t.event_time_rounded) AT TIME ZONE @server_time_zone,
                                  ''+00:00''
                              )
                          )
                  END > @max_event_time_utc
            AND   CASE
                      WHEN @server_time_zone IS NULL
                      THEN
                          DATEADD
                          (
                              MINUTE,
                              0 - DATEDIFF
                                  (
                                      MINUTE,
                                      GETUTCDATE(),
                                      SYSDATETIME()
                                  ),
                              DATEADD(MINUTE, @wait_round_interval_minutes, t.event_time_rounded)
                          )
                      ELSE
                          CONVERT
                          (
                              datetime2(7),
                              SWITCHOFFSET
                              (
                                  CONVERT(datetime2(7), DATEADD(MINUTE, @wait_round_interval_minutes, t.event_time_rounded)) AT TIME ZONE @server_time_zone,
                                  ''+00:00''
                              )
                          )
                  END <= @complete_date_utc';
            END;

            /* Add the ORDER BY clause */
            SET @dsql += N'
            ORDER BY
                t.event_time_rounded DESC,
                t.average_wait_time_ms DESC
            OPTION(RECOMPILE);
            ';

            /* Handle table logging */
            IF @log_to_table = 1
            BEGIN
                SET @insert_sql = N'
            INSERT INTO
                ' + @log_table_waits_by_duration + N'
            (
                event_time_rounded,
                event_time_utc,
                wait_type,
                average_wait_time_ms,
                max_wait_time_ms
            )' +
                @dsql;

                IF @debug = 1
                BEGIN
                    PRINT @insert_sql;
                END;

                EXECUTE sys.sp_executesql
                    @insert_sql,
                  N'@max_event_time_utc datetime2(7),
                    @server_time_zone sysname,
                    @complete_date_utc datetime2(7),
                    @wait_round_interval_minutes bigint',
                    @max_event_time_utc,
                    @server_time_zone,
                    @complete_date_utc,
                    @wait_round_interval_minutes;
            END;

            /* Execute the query for client results */
            IF @log_to_table = 0
            BEGIN
                IF @debug = 1
                BEGIN
                    PRINT @dsql;
                END;

                EXECUTE sys.sp_executesql
                    @dsql,
                  N'@server_time_zone sysname',
                    @server_time_zone;
            END;
        END;

        /* The snapshots from before @start_date were for the waits tables only */
        IF @waits_start_date < @start_date
        BEGIN
            DELETE
                sdcr
            FROM #sp_server_diagnostics_component_result AS sdcr
            WHERE sdcr.sp_server_diagnostics_component_result.exist('/event/@timestamp[. < sql:variable("@start_date")]') = 1
            OPTION(RECOMPILE);
        END;
    END; /*End wait stats*/

    /*Grab IO stuff*/
    IF @what_to_check IN ('all', 'disk')
    BEGIN
        IF @debug = 1
        BEGIN
            RAISERROR('Parsing disk stuff', 0, 0) WITH NOWAIT;
        END;

        SELECT
            event_time =
                CASE
                    WHEN @server_time_zone IS NULL
                    THEN
                        DATEADD
                        (
                            MINUTE,
                            DATEDIFF
                            (
                                MINUTE,
                                GETUTCDATE(),
                                SYSDATETIME()
                            ),
                            wi.sp_server_diagnostics_component_result.value('(/event/@timestamp)[1]', 'datetime2')
                        )
                    ELSE
                        CONVERT
                        (
                            datetime2(7),
                            wi.sp_server_diagnostics_component_result.value('(/event/@timestamp)[1]', 'datetime2') AT TIME ZONE 'UTC' AT TIME ZONE @server_time_zone
                        )
                END,
            event_time_utc = wi.sp_server_diagnostics_component_result.value('(/event/@timestamp)[1]', 'datetime2'),
            state = wi.sp_server_diagnostics_component_result.value('(/event/data[@name="state"]/text/text())[1]', 'nvarchar(256)'),
            ioLatchTimeouts = wi.sp_server_diagnostics_component_result.value('(/event/data/value/ioSubsystem/@ioLatchTimeouts)[1]', 'bigint'),
            intervalLongIos = wi.sp_server_diagnostics_component_result.value('(/event/data/value/ioSubsystem/@intervalLongIos)[1]', 'bigint'),
            totalLongIos = wi.sp_server_diagnostics_component_result.value('(/event/data/value/ioSubsystem/@totalLongIos)[1]', 'bigint'),
            longestPendingRequests_duration_ms = CONVERT(bigint, w2.x2.value('@duration', 'bigint')),
            longestPendingRequests_filePath = w2.x2.value('@filePath', 'nvarchar(500)'),
            /* Only the @debug output reads this XML copy */
            xml =
                CASE
                    WHEN @debug = 1
                    THEN wi.sp_server_diagnostics_component_result.query('/event')
                END
        INTO #io
        FROM #sp_server_diagnostics_component_result AS wi
        OUTER APPLY wi.sp_server_diagnostics_component_result.nodes('/event/data/value/ioSubsystem/longestPendingRequests/pendingRequest') AS w2(x2)
        WHERE wi.component = 'IO_SUBSYSTEM'
        AND  (wi.sp_server_diagnostics_component_result.exist('/event/data[@name="state"]/text[.= "WARNING"]') = @warnings_only OR @warnings_only = 0)
        OPTION(RECOMPILE, MAXDOP 1);

        IF @debug = 1
        BEGIN
            SELECT TOP (100)
                table_name = '#io, top 100 rows',
                x.*
            FROM #io AS x
            ORDER BY
                x.event_time DESC;
        END;

        SELECT
            finding = 'potential io issues',
            i.event_time,
            event_time_utc = MIN(i.event_time_utc),
            i.state,
            i.ioLatchTimeouts,
            i.intervalLongIos,
            i.totalLongIos,
            longestPendingRequests_duration_ms =
                NULLIF(MAX(ISNULL(i.longestPendingRequests_duration_ms, -1)), -1),
            longestPendingRequests_filePath =
                ISNULL(i.longestPendingRequests_filePath, 'N/A')
        INTO #i
        FROM
        (
            SELECT
                io.*,
                snapshot_longest_ms =
                    MAX(ISNULL(io.longestPendingRequests_duration_ms, 0)) OVER
                    (
                        PARTITION BY
                            io.event_time_utc
                    )
            FROM #io AS io
        ) AS i
        /*
        Keep a snapshot when the state is not CLEAN or the interval counters
        moved. A WARNING snapshot with no pending request at that moment is
        still an io finding. Most CLEAN snapshots have a short pending
        request, so those need one of at least 100 ms.
        */
        WHERE
        (
             i.snapshot_longest_ms >= 100
          OR (i.state IS NULL AND i.longestPendingRequests_duration_ms IS NOT NULL)
          OR i.state <> N'CLEAN'
          OR i.intervalLongIos > 0
          OR i.ioLatchTimeouts > 0
        )
        GROUP BY
            i.event_time,
            i.state,
            i.ioLatchTimeouts,
            i.intervalLongIos,
            i.totalLongIos,
            ISNULL(i.longestPendingRequests_filePath, 'N/A')
        OPTION(RECOMPILE, MAXDOP 1);

        /* Potential IO issues logging section */
        IF NOT EXISTS
        (
            SELECT
                1/0
            FROM #i AS i
        )
        BEGIN
            IF @log_to_table = 0
            BEGIN
                /* No results logic, only return if not logging */
                SELECT
                    finding =
                        CASE
                            WHEN @what_to_check NOT IN ('all', 'disk')
                            THEN 'disk skipped, @what_to_check set to ' +
                                 @what_to_check
                            WHEN @what_to_check IN ('all', 'disk')
                            THEN 'no io issues found between ' +
                                 RTRIM(CONVERT(date, @start_date_local)) +
                                 ' and ' +
                                 RTRIM(CONVERT(date, @end_date_local)) +
                                 ' with @warnings_only set to ' +
                                 RTRIM(@warnings_only) +
                                 '. CLEAN snapshots with only pending requests under 100 ms are left out.'
                            ELSE 'no io issues found!'
                        END;
                RAISERROR('No io data found', 0, 0) WITH NOWAIT;
            END;
        END;
        ELSE
        BEGIN
            /* Build the query */
            SET @dsql = N'
            SELECT
                ' + CASE
                        WHEN @log_to_table = 1
                        THEN N''
                        ELSE N'finding = ''potential io issues'','
                    END +
              N'
                i.event_time,
                ' + CASE
                        WHEN @log_to_table = 1
                        THEN N'i.event_time_utc,'
                        ELSE N''
                    END + N'
                i.state,
                i.ioLatchTimeouts,
                i.intervalLongIos,
                i.totalLongIos,
                longestPendingRequests_duration_ms =
                    REPLACE
                    (
                        CONVERT
                        (
                            nvarchar(30),
                            CONVERT
                            (
                                money,
                                i.longestPendingRequests_duration_ms
                            ),
                            1
                        ),
                    N''.00'',
                    N''''
                    ),
                i.longestPendingRequests_filePath
            FROM #i AS i';

            /* Add the WHERE clause only for table logging */
            IF @log_to_table = 1
            BEGIN
                /* Get max event_time for IO issues */
                SET @mdsql_execute =
                    REPLACE
                    (
                        REPLACE
                        (
                            REPLACE
                            (
                                @mdsql_template,
                                '{table_check_literal}',
                                REPLACE(@log_table_io_issues, N'''', N'''''')
                            ),
                            '{table_check}',
                            @log_table_io_issues
                        ),
                        '{date_column}',
                        'event_time'
                    );

                IF @debug = 1
                BEGIN
                    PRINT @mdsql_execute;
                END;

                EXECUTE sys.sp_executesql
                    @mdsql_execute,
                  N'@max_event_time_utc datetime2(7) OUTPUT,
                    @fallback_date_utc datetime2(7)',
                    @max_event_time_utc OUTPUT,
                    @fallback_date_utc;

                SET @dsql += N'
            WHERE i.event_time_utc > @max_event_time_utc';
            END;

            /* Add the ORDER BY clause */
            SET @dsql += N'
            ORDER BY
                i.event_time DESC
            OPTION(RECOMPILE);
            ';

            /* Handle table logging */
            IF @log_to_table = 1
            BEGIN
                SET @insert_sql = N'
            INSERT INTO
                ' + @log_table_io_issues + N'
            (
                event_time,
                event_time_utc,
                state,
                ioLatchTimeouts,
                intervalLongIos,
                totalLongIos,
                longestPendingRequests_duration_ms,
                longestPendingRequests_filePath
            )'
                + @dsql;

                IF @debug = 1
                BEGIN
                    PRINT @insert_sql;
                END;

                EXECUTE sys.sp_executesql
                    @insert_sql,
                  N'@max_event_time_utc datetime2(7)',
                    @max_event_time_utc;
            END;

            /* Execute the query for client results */
            IF @log_to_table = 0
            BEGIN
                IF @debug = 1
                BEGIN
                    PRINT @dsql;
                END;

                EXECUTE sys.sp_executesql
                    @dsql;
            END;
        END;
    END; /*End disk*/

    /*Grab CPU details*/
    IF @what_to_check IN ('all', 'cpu')
    BEGIN
        IF @debug = 1
        BEGIN
            RAISERROR('Parsing CPU stuff', 0, 0) WITH NOWAIT;
        END;

        SELECT
            event_time =
                CASE
                    WHEN @server_time_zone IS NULL
                    THEN
                        DATEADD
                        (
                            MINUTE,
                            DATEDIFF
                            (
                                MINUTE,
                                GETUTCDATE(),
                                SYSDATETIME()
                            ),
                            wi.sp_server_diagnostics_component_result.value('(/event/@timestamp)[1]', 'datetime2')
                        )
                    ELSE
                        CONVERT
                        (
                            datetime2(7),
                            wi.sp_server_diagnostics_component_result.value('(/event/@timestamp)[1]', 'datetime2') AT TIME ZONE 'UTC' AT TIME ZONE @server_time_zone
                        )
                END,
            event_time_utc = wi.sp_server_diagnostics_component_result.value('(/event/@timestamp)[1]', 'datetime2'),
            name = wi.sp_server_diagnostics_component_result.value('(/event/@name)[1]', 'nvarchar(256)'),
            component = wi.sp_server_diagnostics_component_result.value('(/event/data[@name="component"]/text/text())[1]', 'nvarchar(256)'),
            state = wi.sp_server_diagnostics_component_result.value('(/event/data[@name="state"]/text/text())[1]', 'nvarchar(256)'),
            maxWorkers = wi.sp_server_diagnostics_component_result.value('(/event/data/value/queryProcessing/@maxWorkers)[1]', 'bigint'),
            workersCreated = wi.sp_server_diagnostics_component_result.value('(/event/data/value/queryProcessing/@workersCreated)[1]', 'bigint'),
            workersIdle = wi.sp_server_diagnostics_component_result.value('(/event/data/value/queryProcessing/@workersIdle)[1]', 'bigint'),
            tasksCompletedWithinInterval = wi.sp_server_diagnostics_component_result.value('(/event/data/value/queryProcessing/@tasksCompletedWithinInterval)[1]', 'bigint'),
            pendingTasks = wi.sp_server_diagnostics_component_result.value('(/event/data/value/queryProcessing/@pendingTasks)[1]', 'bigint'),
            oldestPendingTaskWaitingTime = wi.sp_server_diagnostics_component_result.value('(/event/data/value/queryProcessing/@oldestPendingTaskWaitingTime)[1]', 'bigint'),
            /*
            How to read the pending task columns: pendingTasks is how many
            tasks were waiting for a worker thread when the snapshot was
            taken. pending_user_requests is how many of them were client
            requests (batches and RPCs, the Process Command entry point).
            pending_entry_points lists the function each pending task will
            start in, with its count: the name SQL Server gives it, or
            module+offset for internal tasks, which stays the same across
            restarts of one build and can be looked up in that build's
            public symbols. User requests pending, with a non-zero
            oldestPendingTaskWaitingTime and workersCreated near
            maxWorkers, means worker thread starvation (THREADPOOL waits);
            look at blocking and parallelism in the same snapshot.
            Internal tasks pending for 0 ms are noise.
            */
            pending_user_requests =
                CONVERT
                (
                    bigint,
                    wi.sp_server_diagnostics_component_result.value
                    (
                        'sum(/event/data/value/queryProcessing/pendingTasks/entryPoint[@name = "Process Command"]/@count)',
                        'float'
                    )
                ),
            pending_entry_points =
                STUFF
                (
                    (
                        SELECT
                            N', ' +
                            ep.entry_point +
                            N' (' +
                            CONVERT(nvarchar(20), ep.entry_point_count) +
                            N')'
                        FROM
                        (
                            SELECT
                                entry_point =
                                    ISNULL
                                    (
                                        e.e.value('@name', 'sysname'),
                                        e.e.value('@moduleName', 'sysname') +
                                        N'+0x' +
                                        LOWER
                                        (
                                            SUBSTRING
                                            (
                                                hx.offset_hex,
                                                PATINDEX('%[^0]%', hx.offset_hex),
                                                16
                                            )
                                        )
                                    ),
                                entry_point_count =
                                    e.e.value('@count', 'bigint')
                            FROM wi.sp_server_diagnostics_component_result.nodes('/event/data/value/queryProcessing/pendingTasks/entryPoint') AS e(e)
                            CROSS APPLY
                            (
                                /*
                                The hex attributes can have an odd number of
                                digits, and xs:hexBinary returns nothing for
                                those, so pad them to an even length.
                                */
                                SELECT
                                    image_base =
                                        e.e.value
                                        (
                                            '
                                            for $h in substring(string((@imageBase)[1]), 3)[. != ""]
                                            return xs:hexBinary(if (string-length($h) mod 2 = 1) then concat("0", $h) else $h)
                                            ',
                                            'varbinary(8)'
                                        ),
                                    address =
                                        e.e.value
                                        (
                                            '
                                            for $h in substring(string((@address)[1]), 3)[. != ""]
                                            return xs:hexBinary(if (string-length($h) mod 2 = 1) then concat("0", $h) else $h)
                                            ',
                                            'varbinary(8)'
                                        )
                            ) AS hp
                            CROSS APPLY
                            (
                                SELECT
                                    offset_hex =
                                        CONVERT
                                        (
                                            varchar(16),
                                            CONVERT
                                            (
                                                varbinary(8),
                                                CONVERT(bigint, hp.address) - CONVERT(bigint, hp.image_base)
                                            ),
                                            2
                                        )
                            ) AS hx
                        ) AS ep
                        ORDER BY
                            ep.entry_point_count DESC,
                            ep.entry_point
                        FOR XML
                            PATH(N''),
                            TYPE
                    ).value(N'./text()[1]', N'nvarchar(max)'),
                    1,
                    2,
                    N''
                ),
            hasUnresolvableDeadlockOccurred = wi.sp_server_diagnostics_component_result.value('(/event/data/value/queryProcessing/@hasUnresolvableDeadlockOccurred)[1]', 'bit'),
            hasDeadlockedSchedulersOccurred = wi.sp_server_diagnostics_component_result.value('(/event/data/value/queryProcessing/@hasDeadlockedSchedulersOccurred)[1]', 'bit'),
            /* The same rule as in the blocked process report results: a task that waits on nobody is not blocking */
            didBlockingOccur =
                wi.sp_server_diagnostics_component_result.exist
                ('
                    for $r in /event/data/value/queryProcessing/blockingTasks/blocked-process-report
                    let $w := string(($r/blocked-process/process/@waitresource)[1])
                    where
                    (
                        $r/blocking-process/process/@spid != $r/blocked-process/process/@spid
                    )
                    or
                    (
                        empty($r/blocking-process/process/@spid)
                    and
                    (
                        substring($w, 1, 4) = ("KEY:", "RID:", "OIB:") or
                        substring($w, 1, 5) = ("PAGE:", "FILE:", "XACT:", "HOBT:") or
                        substring($w, 1, 7) = ("OBJECT:", "EXTENT:") or
                        substring($w, 1, 9) = ("DATABASE:", "METADATA:", "ROWGROUP:") or
                        substring($w, 1, 10) = ("ROW_GROUP:") or
                        substring($w, 1, 12) = ("APPLICATION:") or
                        substring($w, 1, 16) = ("ALLOCATION_UNIT:")
                    ))
                    return $r
                '),
            /* Only the @debug output reads this XML copy */
            xml =
                CASE
                    WHEN @debug = 1
                    THEN wi.sp_server_diagnostics_component_result.query('/event')
                END
        INTO #scheduler_details
        FROM #sp_server_diagnostics_component_result AS wi
        WHERE wi.component = 'QUERY_PROCESSING'
        AND
        (
            (
                 (@warnings_only = 0 OR wi.sp_server_diagnostics_component_result.exist('/event/data[@name="state"]/text[. = "WARNING" or . = "ERROR"]') = 1)
             /* The threshold applies whether or not @warnings_only is set */
             AND wi.sp_server_diagnostics_component_result.value('(/event/data/value/queryProcessing/@pendingTasks)[1]', 'bigint') >= @pending_task_threshold
            )
            /* A deadlock flag is shown whatever the state and task count */
         OR wi.sp_server_diagnostics_component_result.exist('/event/data/value/queryProcessing[@hasUnresolvableDeadlockOccurred = 1 or @hasDeadlockedSchedulersOccurred = 1]') = 1
        )
        OPTION(RECOMPILE, MAXDOP 1);

        IF @debug = 1
        BEGIN
            SELECT TOP (100)
                table_name = '#scheduler_details, top 100 rows',
                x.*
            FROM #scheduler_details AS x
            ORDER BY
                x.event_time DESC;
        END;
    END;

    /* CPU task details logging section */
    IF @what_to_check IN ('all', 'cpu')
    BEGIN
        IF @debug = 1
        BEGIN
            RAISERROR('Parsing scheduler stuff', 0, 0) WITH NOWAIT;
        END;

        IF NOT EXISTS
        (
            SELECT
                1/0
            FROM #scheduler_details AS sd
        )
        BEGIN
            IF @log_to_table = 0
                BEGIN
                /* No results logic, only return if not logging */
                SELECT
                    finding =
                        CASE
                            WHEN @what_to_check NOT IN ('all', 'cpu')
                            THEN 'cpu skipped, @what_to_check set to ' +
                                 @what_to_check
                            WHEN @what_to_check IN ('all', 'cpu')
                            THEN 'no cpu issues found between ' +
                                 RTRIM(CONVERT(date, @start_date_local)) +
                                 ' and ' +
                                 RTRIM(CONVERT(date, @end_date_local)) +
                                 ' with @warnings_only set to ' +
                                 RTRIM(@warnings_only) +
                                 ' and @pending_task_threshold set to ' +
                                 RTRIM(@pending_task_threshold) +
                                 '.'
                            ELSE 'no cpu issues found!'
                        END;

                RAISERROR('No scheduler data found', 0, 0) WITH NOWAIT;
            END;
        END;
        ELSE
        BEGIN
            /* Build the query */
            SET @dsql = N'
                SELECT
                    ' + CASE
                            WHEN @log_to_table = 1
                            THEN N''
                            ELSE N'finding = ''cpu task details'','
                        END +
                  N'
                    sd.event_time,
                    ' + CASE
                            WHEN @log_to_table = 1
                            THEN N'sd.event_time_utc,'
                            ELSE N''
                        END + N'
                    sd.state,
                    sd.maxWorkers,
                    sd.workersCreated,
                    sd.workersIdle,
                    sd.tasksCompletedWithinInterval,
                    sd.pendingTasks,
                    sd.oldestPendingTaskWaitingTime,
                    sd.pending_user_requests,
                    sd.pending_entry_points,
                    sd.hasUnresolvableDeadlockOccurred,
                    sd.hasDeadlockedSchedulersOccurred,
                    sd.didBlockingOccur
                FROM #scheduler_details AS sd';

            /* Add the WHERE clause only for table logging */
            IF @log_to_table = 1
            BEGIN
                /* Get max event_time for CPU task details */
                SET @mdsql_execute =
                    REPLACE
                    (
                        REPLACE
                        (
                            REPLACE
                            (
                                @mdsql_template,
                                '{table_check_literal}',
                                REPLACE(@log_table_cpu_tasks, N'''', N'''''')
                            ),
                            '{table_check}',
                            @log_table_cpu_tasks
                        ),
                        '{date_column}',
                        'event_time'
                    );

                IF @debug = 1
                BEGIN
                    PRINT @mdsql_execute;
                END;

                EXECUTE sys.sp_executesql
                    @mdsql_execute,
                  N'@max_event_time_utc datetime2(7) OUTPUT,
                    @fallback_date_utc datetime2(7)',
                    @max_event_time_utc OUTPUT,
                    @fallback_date_utc;

                SET @dsql += N'
            WHERE sd.event_time_utc > @max_event_time_utc';
            END;

            /* Add the ORDER BY clause */
            SET @dsql += N'
            ORDER BY
                sd.event_time DESC
            OPTION(RECOMPILE);
            ';

            /* Handle table logging */
            IF @log_to_table = 1
            BEGIN
                SET @insert_sql = N'
                INSERT INTO
                    ' + @log_table_cpu_tasks + N'
                (
                    event_time,
                    event_time_utc,
                    state,
                    maxWorkers,
                    workersCreated,
                    workersIdle,
                    tasksCompletedWithinInterval,
                    pendingTasks,
                    oldestPendingTaskWaitingTime,
                    pending_user_requests,
                    pending_entry_points,
                    hasUnresolvableDeadlockOccurred,
                    hasDeadlockedSchedulersOccurred,
                    didBlockingOccur
                )' +
                    @dsql;

                IF @debug = 1
                BEGIN
                    PRINT @insert_sql;
                END;

                EXECUTE sys.sp_executesql
                    @insert_sql,
                  N'@max_event_time_utc datetime2(7)',
                    @max_event_time_utc;
            END;

            /* Execute the query for client results */
            IF @log_to_table = 0
            BEGIN
                IF @debug = 1
                BEGIN
                    PRINT @dsql;
                END;

                EXECUTE sys.sp_executesql
                    @dsql;
            END;
        END;
    END;/*End CPU*/

    /*Grab memory details*/
    IF @what_to_check IN ('all', 'memory')
    BEGIN
        IF @debug = 1
        BEGIN
            RAISERROR('Parsing memory stuff', 0, 0) WITH NOWAIT;
        END;

        SELECT
            event_time =
                CASE
                    WHEN @server_time_zone IS NULL
                    THEN
                        DATEADD
                        (
                            MINUTE,
                            DATEDIFF
                            (
                                MINUTE,
                                GETUTCDATE(),
                                SYSDATETIME()
                            ),
                            s.sp_server_diagnostics_component_result.value('(//@timestamp)[1]', 'datetime2')
                        )
                    ELSE
                        CONVERT
                        (
                            datetime2(7),
                            s.sp_server_diagnostics_component_result.value('(//@timestamp)[1]', 'datetime2') AT TIME ZONE 'UTC' AT TIME ZONE @server_time_zone
                        )
                END,
            event_time_utc = s.sp_server_diagnostics_component_result.value('(//@timestamp)[1]', 'datetime2'),
            lastNotification = r.c.value('@lastNotification', 'varchar(128)'),
            outOfMemoryExceptions = r.c.value('@outOfMemoryExceptions', 'bigint'),
            isAnyPoolOutOfMemory = r.c.value('@isAnyPoolOutOfMemory', 'bit'),
            processOutOfMemoryPeriod = r.c.value('@processOutOfMemoryPeriod', 'bigint'),
            available_physical_memory_gb = CONVERT(decimal(19, 2), ROUND(mr.available_physical_memory / 1073741824.0, 2, 1)),
            available_virtual_memory_gb = CONVERT(decimal(19, 2), ROUND(mr.available_virtual_memory / 1073741824.0, 2, 1)),
            available_paging_file_gb = CONVERT(decimal(19, 2), ROUND(mr.available_paging_file / 1073741824.0, 2, 1)),
            working_set_gb = CONVERT(decimal(19, 2), ROUND(mr.working_set / 1073741824.0, 2, 1)),
            percent_of_committed_memory_in_ws = mr.percent_of_committed_memory_in_ws,
            page_faults = mr.page_faults,
            system_physical_memory_high = mr.system_physical_memory_high,
            system_physical_memory_low = mr.system_physical_memory_low,
            process_physical_memory_low = mr.process_physical_memory_low,
            process_virtual_memory_low = mr.process_virtual_memory_low,
            vm_reserved_gb = CONVERT(decimal(19, 2), ROUND(mr.vm_reserved / 1048576.0, 2, 1)),
            vm_committed_gb = CONVERT(decimal(19, 2), ROUND(mr.vm_committed / 1048576.0, 2, 1)),
            locked_pages_allocated = mr.locked_pages_allocated,
            large_pages_allocated = mr.large_pages_allocated,
            emergency_memory_gb = CONVERT(decimal(19, 2), ROUND(mr.emergency_memory / 1048576.0, 2, 1)),
            emergency_memory_in_use_gb = CONVERT(decimal(19, 2), ROUND(mr.emergency_memory_in_use / 1048576.0, 2, 1)),
            target_committed_gb = CONVERT(decimal(19, 2), ROUND(mr.target_committed / 1048576.0, 2, 1)),
            current_committed_gb = CONVERT(decimal(19, 2), ROUND(mr.current_committed / 1048576.0, 2, 1)),
            pages_allocated = mr.pages_allocated,
            pages_reserved = mr.pages_reserved,
            pages_free = mr.pages_free,
            pages_in_use = mr.pages_in_use,
            page_alloc_potential = mr.page_alloc_potential,
            numa_growth_phase = mr.numa_growth_phase,
            last_oom_factor = mr.last_oom_factor,
            last_os_error = mr.last_os_error,
            /* Only the @debug output reads this XML copy */
            xml =
                CASE
                    WHEN @debug = 1
                    THEN r.c.query('.')
                END
        INTO #memory
        FROM #sp_server_diagnostics_component_result AS s
        CROSS APPLY s.sp_server_diagnostics_component_result.nodes('/event/data/value/resource') AS r(c)
        OUTER APPLY
        (
            /*
            Each entry used to be its own //memoryReport/entry[@description]
            search of the whole event, 26 of them per row. Shred the
            entries once and PIVOT them by description instead.
            Memory node and clerk reports repeat these descriptions, so
            only the two server-wide reports are read. Only the 26 values
            we read are converted.
            */
            SELECT
                available_physical_memory = CONVERT(bigint, p.[Available Physical Memory]),
                available_virtual_memory = CONVERT(bigint, p.[Available Virtual Memory]),
                available_paging_file = CONVERT(bigint, p.[Available Paging File]),
                working_set = CONVERT(bigint, p.[Working Set]),
                percent_of_committed_memory_in_ws = CONVERT(bigint, p.[Percent of Committed Memory in WS]),
                page_faults = CONVERT(bigint, p.[Page Faults]),
                system_physical_memory_high = CONVERT(bigint, p.[System physical memory high]),
                system_physical_memory_low = CONVERT(bigint, p.[System physical memory low]),
                process_physical_memory_low = CONVERT(bigint, p.[Process physical memory low]),
                process_virtual_memory_low = CONVERT(bigint, p.[Process virtual memory low]),
                vm_reserved = CONVERT(bigint, p.[VM Reserved]),
                vm_committed = CONVERT(bigint, p.[VM Committed]),
                locked_pages_allocated = CONVERT(bigint, p.[Locked Pages Allocated]),
                large_pages_allocated = CONVERT(bigint, p.[Large Pages Allocated]),
                emergency_memory = CONVERT(bigint, p.[Emergency Memory]),
                emergency_memory_in_use = CONVERT(bigint, p.[Emergency Memory In Use]),
                target_committed = CONVERT(bigint, p.[Target Committed]),
                current_committed = CONVERT(bigint, p.[Current Committed]),
                pages_allocated = CONVERT(bigint, p.[Pages Allocated]),
                pages_reserved = CONVERT(bigint, p.[Pages Reserved]),
                pages_free = CONVERT(bigint, p.[Pages Free]),
                pages_in_use = CONVERT(bigint, p.[Pages In Use]),
                page_alloc_potential = CONVERT(bigint, p.[Page Alloc Potential]),
                numa_growth_phase = CONVERT(bigint, p.[NUMA Growth Phase]),
                last_oom_factor = CONVERT(bigint, p.[Last OOM Factor]),
                last_os_error = CONVERT(bigint, p.[Last OS Error])
            FROM
            (
                SELECT
                    description = en.e.value('@description', 'nvarchar(128)'),
                    value = en.e.value('@value', 'nvarchar(30)')
                FROM r.c.nodes('memoryReport[@name = "Process/System Counts" or @name = "Memory Manager"]/entry') AS en(e)
            ) AS e
            PIVOT
            (
                MAX(e.value)
                FOR e.description IN
                (
                    [Available Physical Memory],
                    [Available Virtual Memory],
                    [Available Paging File],
                    [Working Set],
                    [Percent of Committed Memory in WS],
                    [Page Faults],
                    [System physical memory high],
                    [System physical memory low],
                    [Process physical memory low],
                    [Process virtual memory low],
                    [VM Reserved],
                    [VM Committed],
                    [Locked Pages Allocated],
                    [Large Pages Allocated],
                    [Emergency Memory],
                    [Emergency Memory In Use],
                    [Target Committed],
                    [Current Committed],
                    [Pages Allocated],
                    [Pages Reserved],
                    [Pages Free],
                    [Pages In Use],
                    [Page Alloc Potential],
                    [NUMA Growth Phase],
                    [Last OOM Factor],
                    [Last OS Error]
                )
            ) AS p
        ) AS mr
        WHERE s.component = 'RESOURCE'
        AND
        (
             @warnings_only = 0
          OR s.sp_server_diagnostics_component_result.exist('/event/data[@name="state"]/text[. = "WARNING" or . = "ERROR"]') = 1
          OR r.c.exist('@outOfMemoryExceptions[. > 0]') = 1
          OR r.c.exist('@isAnyPoolOutOfMemory[. = 1]') = 1
          OR r.c.exist('@lastNotification[. = "RESOURCE_MEMPHYSICAL_LOW" or . = "RESOURCE_MEMVIRTUAL_LOW"]') = 1
          OR mr.system_physical_memory_low = 1
          OR mr.process_physical_memory_low = 1
          OR mr.process_virtual_memory_low = 1
        )
        OPTION(RECOMPILE, MAXDOP 1);

        IF @debug = 1
        BEGIN
            SELECT TOP (100)
                table_name = '#memory, top 100 rows',
                x.*
            FROM #memory AS x
            ORDER BY
                x.event_time DESC;
        END;

        /* Memory conditions logging section */
        IF NOT EXISTS
        (
            SELECT
                1/0
            FROM #memory AS m
        )
        BEGIN
            IF @log_to_table = 0
            BEGIN
                /* No results logic, only return if not logging */
                SELECT
                    finding =
                        CASE
                            WHEN @what_to_check NOT IN ('all', 'memory')
                            THEN 'memory skipped, @what_to_check set to ' +
                                 @what_to_check
                            WHEN @what_to_check IN ('all', 'memory')
                            THEN 'no memory issues found between ' +
                                 RTRIM(CONVERT(date, @start_date_local)) +
                                 ' and ' +
                                 RTRIM(CONVERT(date, @end_date_local)) +
                                 ' with @warnings_only set to ' +
                                 RTRIM(@warnings_only) +
                                 '.'
                            ELSE 'no memory issues found!'
                        END;

                RAISERROR('No memory condition data found', 0, 0) WITH NOWAIT;
            END;
        END;
        ELSE
        BEGIN
            /* Build the query */
            SET @dsql = N'
            SELECT
                ' + CASE
                        WHEN @log_to_table = 1
                        THEN N''
                        ELSE N'finding = ''memory conditions'','
                    END +
              N'm.event_time,
                ' + CASE
                        WHEN @log_to_table = 1
                        THEN N'm.event_time_utc,'
                        ELSE N''
                    END + N'
                m.lastNotification,
                m.outOfMemoryExceptions,
                m.isAnyPoolOutOfMemory,
                m.processOutOfMemoryPeriod,
                m.available_physical_memory_gb,
                m.available_virtual_memory_gb,
                m.available_paging_file_gb,
                m.working_set_gb,
                m.percent_of_committed_memory_in_ws,
                m.page_faults,
                m.system_physical_memory_high,
                m.system_physical_memory_low,
                m.process_physical_memory_low,
                m.process_virtual_memory_low,
                m.vm_reserved_gb,
                m.vm_committed_gb,
                m.locked_pages_allocated,
                m.large_pages_allocated,
                m.emergency_memory_gb,
                m.emergency_memory_in_use_gb,
                m.target_committed_gb,
                m.current_committed_gb,
                m.pages_allocated,
                m.pages_reserved,
                m.pages_free,
                m.pages_in_use,
                m.page_alloc_potential,
                m.numa_growth_phase,
                m.last_oom_factor,
                m.last_os_error
            FROM #memory AS m';

            /* Add the WHERE clause only for table logging */
            IF @log_to_table = 1
            BEGIN
                /* Get max event_time for memory conditions */
                SET @mdsql_execute =
                    REPLACE
                    (
                        REPLACE
                        (
                            REPLACE
                            (
                                @mdsql_template,
                                '{table_check_literal}',
                                REPLACE(@log_table_memory_conditions, N'''', N'''''')
                            ),
                            '{table_check}',
                            @log_table_memory_conditions
                        ),
                        '{date_column}',
                        'event_time'
                    );

                IF @debug = 1
                BEGIN
                    PRINT @mdsql_execute;
                END;

                EXECUTE sys.sp_executesql
                    @mdsql_execute,
                  N'@max_event_time_utc datetime2(7) OUTPUT,
                    @fallback_date_utc datetime2(7)',
                    @max_event_time_utc OUTPUT,
                    @fallback_date_utc;

                SET @dsql += N'
            WHERE m.event_time_utc > @max_event_time_utc';
            END;

            /* Add the ORDER BY clause */
            SET @dsql += N'
            ORDER BY
                m.event_time DESC
            OPTION(RECOMPILE);
            ';

            /* Handle table logging */
            IF @log_to_table = 1
            BEGIN
                SET @insert_sql = N'
            INSERT INTO
                ' + @log_table_memory_conditions + N'
            (
                event_time,
                event_time_utc,
                lastNotification,
                outOfMemoryExceptions,
                isAnyPoolOutOfMemory,
                processOutOfMemoryPeriod,
                available_physical_memory_gb,
                available_virtual_memory_gb,
                available_paging_file_gb,
                working_set_gb,
                percent_of_committed_memory_in_ws,
                page_faults,
                system_physical_memory_high,
                system_physical_memory_low,
                process_physical_memory_low,
                process_virtual_memory_low,
                vm_reserved_gb,
                vm_committed_gb,
                locked_pages_allocated,
                large_pages_allocated,
                emergency_memory_gb,
                emergency_memory_in_use_gb,
                target_committed_gb,
                current_committed_gb,
                pages_allocated,
                pages_reserved,
                pages_free,
                pages_in_use,
                page_alloc_potential,
                numa_growth_phase,
                last_oom_factor,
                last_os_error
            )'
            +
                @dsql;

                IF @debug = 1
                BEGIN
                    PRINT @insert_sql;
                END;

                EXECUTE sys.sp_executesql
                    @insert_sql,
                  N'@max_event_time_utc datetime2(7)',
                    @max_event_time_utc;
            END;

            /* Execute the query for client results */
            IF @log_to_table = 0
            BEGIN
                IF @debug = 1
                BEGIN
                    PRINT @dsql;
                END;

                EXECUTE sys.sp_executesql
                    @dsql;
            END;
        END;
    END; /*End memory*/

    /*Parse memory broker data*/
    IF @what_to_check IN ('all', 'memory')
    BEGIN
        IF @debug = 1
        BEGIN
            RAISERROR('Parsing memory broker data', 0, 0) WITH NOWAIT;
        END;

        SELECT
            event_time =
                CASE
                    WHEN @server_time_zone IS NULL
                    THEN
                        DATEADD
                        (
                            MINUTE,
                            DATEDIFF
                            (
                                MINUTE,
                                GETUTCDATE(),
                                SYSDATETIME()
                            ),
                            w.x.value('@timestamp', 'datetime2')
                        )
                    ELSE
                        CONVERT
                        (
                            datetime2(7),
                            w.x.value('@timestamp', 'datetime2') AT TIME ZONE 'UTC' AT TIME ZONE @server_time_zone
                        )
                END,
            event_time_utc = w.x.value('@timestamp', 'datetime2'),
            broker_id = w.x.value('(data[@name="id"]/value)[1]', 'bigint'),
            pool_metadata_id = w.x.value('(data[@name="pool_metadata_id"]/value)[1]', 'bigint'),
            delta_time = w.x.value('(data[@name="delta_time"]/value)[1]', 'bigint'),
            memory_ratio = w.x.value('(data[@name="memory_ratio"]/value)[1]', 'bigint'),
            new_target = w.x.value('(data[@name="new_target"]/value)[1]', 'bigint'),
            overall = w.x.value('(data[@name="overall"]/value)[1]', 'bigint'),
            rate = w.x.value('(data[@name="rate"]/value)[1]', 'bigint'),
            currently_predicated = w.x.value('(data[@name="currently_predicated"]/value)[1]', 'bigint'),
            currently_allocated = w.x.value('(data[@name="currently_allocated"]/value)[1]', 'bigint'),
            previously_allocated = w.x.value('(data[@name="previously_allocated"]/value)[1]', 'bigint'),
            broker = w.x.value('(data[@name="broker"]/value)[1]', 'nvarchar(256)'),
            notification = w.x.value('(data[@name="notification"]/value)[1]', 'nvarchar(256)'),
            /* Only the @debug output reads this XML copy */
            xml =
                CASE
                    WHEN @debug = 1
                    THEN w.x.query('.')
                END
        INTO #memory_broker_info
        FROM #memory_broker AS mb
        CROSS APPLY mb.memory_broker.nodes('//event') AS w(x)
        WHERE (w.x.exist('(data[@name="notification"]/value[.= "SHRINK"])') = @warnings_only OR @warnings_only = 0)
        OPTION(RECOMPILE, MAXDOP 1);

        IF @debug = 1
        BEGIN
            SELECT TOP (100)
                table_name = '#memory_broker_info, top 100 rows',
                x.*
            FROM #memory_broker_info AS x
            ORDER BY
                x.event_time DESC;
        END;

        /* Memory broker notifications logging section */
        IF NOT EXISTS
        (
            SELECT
                1/0
            FROM #memory_broker_info AS mbi
        )
        BEGIN
            IF @log_to_table = 0
            BEGIN
                /* No results logic, only return if not logging */
                SELECT
                    finding =
                        CASE
                            WHEN @what_to_check NOT IN ('all', 'memory')
                            THEN 'memory broker skipped, @what_to_check set to ' +
                                 @what_to_check
                            WHEN @what_to_check IN ('all', 'memory')
                            THEN 'no memory pressure events found between ' +
                                 RTRIM(CONVERT(date, @start_date_local)) +
                                 ' and ' +
                                 RTRIM(CONVERT(date, @end_date_local)) +
                                 ' with @warnings_only set to ' +
                                 RTRIM(@warnings_only) +
                                 '.'
                            ELSE 'no memory pressure events found!'
                        END;

                RAISERROR('No memory broker data found', 0, 0) WITH NOWAIT;
            END;
        END;
        ELSE
        BEGIN
            /* Build the query for memory broker notifications */
            SET @dsql = N'
            SELECT
                ' + CASE
                        WHEN @log_to_table = 1
                        THEN N'mbi.event_time,
                mbi.event_time_utc,
                mbi.broker_id,
                mbi.pool_metadata_id,
                mbi.delta_time,
                mbi.memory_ratio,
                mbi.new_target,
                mbi.overall,
                mbi.rate,
                mbi.currently_predicated,
                mbi.currently_allocated,
                mbi.previously_allocated,
                mbi.broker,
                mbi.notification'
                        ELSE N'finding = ''memory broker notifications'',
                mbi.event_time,
                mbi.broker_id,
                mbi.pool_metadata_id,
                mbi.delta_time,
                mbi.memory_ratio,
                new_target_gb =
                    REPLACE
                    (
                        CONVERT
                        (
                            nvarchar(30),
                            CONVERT
                            (
                                money,
                                mbi.new_target * 8 / 1024.0 / 1024.0
                            ),
                            1
                        ),
                    N''.00'',
                    N''''
                    ),
                overall_gb =
                    REPLACE
                    (
                        CONVERT
                        (
                            nvarchar(30),
                            CONVERT
                            (
                                money,
                                mbi.overall * 8 / 1024.0 / 1024.0
                            ),
                            1
                        ),
                    N''.00'',
                    N''''
                    ),
                mbi.rate,
                currently_predicated_gb =
                    REPLACE
                    (
                        CONVERT
                        (
                            nvarchar(30),
                            CONVERT
                            (
                                money,
                                mbi.currently_predicated * 8 / 1024.0 / 1024.0
                            ),
                            1
                        ),
                    N''.00'',
                    N''''
                    ),
                currently_allocated_gb =
                    REPLACE
                    (
                        CONVERT
                        (
                            nvarchar(30),
                            CONVERT
                            (
                                money,
                                mbi.currently_allocated * 8 / 1024.0 / 1024.0
                            ),
                            1
                        ),
                    N''.00'',
                    N''''
                    ),
                previously_allocated_gb =
                    REPLACE
                    (
                        CONVERT
                        (
                            nvarchar(30),
                            CONVERT
                            (
                                money,
                                mbi.previously_allocated * 8 / 1024.0 / 1024.0
                            ),
                            1
                        ),
                    N''.00'',
                    N''''
                    ),
                mbi.broker,
                mbi.notification'
                    END +
              N'
            FROM #memory_broker_info AS mbi';

            /* Add the WHERE clause only for table logging */
            IF @log_to_table = 1
            BEGIN
                /* Get max event_time for memory broker */
                SET @mdsql_execute =
                    REPLACE
                    (
                        REPLACE
                        (
                            REPLACE
                            (
                                @mdsql_template,
                                '{table_check_literal}',
                                REPLACE(@log_table_memory_broker, N'''', N'''''')
                            ),
                            '{table_check}',
                            @log_table_memory_broker
                        ),
                        '{date_column}',
                        'event_time'
                    );

                IF @debug = 1
                BEGIN
                    PRINT @mdsql_execute;
                END;

                EXECUTE sys.sp_executesql
                    @mdsql_execute,
                  N'@max_event_time_utc datetime2(7) OUTPUT,
                    @fallback_date_utc datetime2(7)',
                    @max_event_time_utc OUTPUT,
                    @fallback_date_utc;

                SET @dsql += N'
            WHERE mbi.event_time_utc > @max_event_time_utc';
            END;

            /* Add the ORDER BY clause */
            SET @dsql += N'
            ORDER BY
                mbi.event_time DESC,
                mbi.broker_id,
                mbi.pool_metadata_id,
                mbi.notification
            OPTION(RECOMPILE);
            ';

            /* Handle table logging */
            IF @log_to_table = 1
            BEGIN
                SET @insert_sql = N'
            INSERT INTO '
                + @log_table_memory_broker + N'
            (
                event_time,
                event_time_utc,
                broker_id,
                pool_metadata_id,
                delta_time,
                memory_ratio,
                new_target,
                overall,
                rate,
                currently_predicated,
                currently_allocated,
                previously_allocated,
                broker,
                notification
            )' +
                @dsql;

                IF @debug = 1
                BEGIN
                    PRINT @insert_sql;
                END;

                EXECUTE sys.sp_executesql
                    @insert_sql,
                  N'@max_event_time_utc datetime2(7)',
                    @max_event_time_utc;
            END;

            /* Execute the query for client results */
            IF @log_to_table = 0
            BEGIN
                IF @debug = 1
                BEGIN
                    PRINT @dsql;
                END;

                EXECUTE sys.sp_executesql
                    @dsql;
            END;
        END;
    END; /*End memory broker analysis*/

    /*Parse memory node OOM data*/
    IF @what_to_check IN ('all', 'memory')
    BEGIN
        IF @debug = 1
        BEGIN
            RAISERROR('Parsing memory node OOM data', 0, 0) WITH NOWAIT;
        END;

        SELECT
            event_time =
                CASE
                    WHEN @server_time_zone IS NULL
                    THEN
                        DATEADD
                        (
                            MINUTE,
                            DATEDIFF
                            (
                                MINUTE,
                                GETUTCDATE(),
                                SYSDATETIME()
                            ),
                            w.x.value('@timestamp', 'datetime2')
                        )
                    ELSE
                        CONVERT
                        (
                            datetime2(7),
                            w.x.value('@timestamp', 'datetime2') AT TIME ZONE 'UTC' AT TIME ZONE @server_time_zone
                        )
                END,
            event_time_utc = w.x.value('@timestamp', 'datetime2'),
            node_id = w.x.value('(data[@name="id"]/value)[1]', 'bigint'),
            memory_node_id = w.x.value('(data[@name="memory_node_id"]/value)[1]', 'bigint'),
            memory_utilization_pct = w.x.value('(data[@name="memory_utilization_pct"]/value)[1]', 'bigint'),
            total_physical_memory_kb = w.x.value('(data[@name="total_physical_memory_kb"]/value)[1]', 'bigint'),
            available_physical_memory_kb = w.x.value('(data[@name="available_physical_memory_kb"]/value)[1]', 'bigint'),
            total_page_file_kb = w.x.value('(data[@name="total_page_file_kb"]/value)[1]', 'bigint'),
            available_page_file_kb = w.x.value('(data[@name="available_page_file_kb"]/value)[1]', 'bigint'),
            total_virtual_address_space_kb = w.x.value('(data[@name="total_virtual_address_space_kb"]/value)[1]', 'bigint'),
            available_virtual_address_space_kb = w.x.value('(data[@name="available_virtual_address_space_kb"]/value)[1]', 'bigint'),
            target_kb = w.x.value('(data[@name="target_kb"]/value)[1]', 'bigint'),
            reserved_kb = w.x.value('(data[@name="reserved_kb"]/value)[1]', 'bigint'),
            committed_kb = w.x.value('(data[@name="committed_kb"]/value)[1]', 'bigint'),
            shared_committed_kb = w.x.value('(data[@name="shared_committed_kb"]/value)[1]', 'numeric(38,0)'),
            awe_kb = w.x.value('(data[@name="awe_kb"]/value)[1]', 'bigint'),
            pages_kb = w.x.value('(data[@name="pages_kb"]/value)[1]', 'bigint'),
            failure_type = w.x.value('(data[@name="failure"]/text)[1]', 'nvarchar(256)'),
            failure_value = w.x.value('(data[@name="failure"]/value)[1]', 'bigint'),
            resources = w.x.value('(data[@name="resources"]/value)[1]', 'bigint'),
            factor_text = w.x.value('(data[@name="factor"]/text)[1]', 'nvarchar(256)'),
            factor_value = w.x.value('(data[@name="factor"]/value)[1]', 'bigint'),
            last_error = w.x.value('(data[@name="last_error"]/value)[1]', 'bigint'),
            pool_metadata_id = w.x.value('(data[@name="pool_metadata_id"]/value)[1]', 'bigint'),
            is_process_in_job = w.x.value('(data[@name="is_process_in_job"]/value)[1]', 'nvarchar(10)'),
            is_system_physical_memory_high = w.x.value('(data[@name="is_system_physical_memory_high"]/value)[1]', 'nvarchar(10)'),
            is_system_physical_memory_low = w.x.value('(data[@name="is_system_physical_memory_low"]/value)[1]', 'nvarchar(10)'),
            is_process_physical_memory_low = w.x.value('(data[@name="is_process_physical_memory_low"]/value)[1]', 'nvarchar(10)'),
            is_process_virtual_memory_low = w.x.value('(data[@name="is_process_virtual_memory_low"]/value)[1]', 'nvarchar(10)'),
            /* Only the @debug output reads this XML copy */
            xml =
                CASE
                    WHEN @debug = 1
                    THEN w.x.query('.')
                END
        INTO #memory_node_oom_info
        FROM #memory_node_oom AS mno
        CROSS APPLY mno.memory_node_oom.nodes('//event') AS w(x)
        OPTION(RECOMPILE, MAXDOP 1);

        IF @debug = 1
        BEGIN
            SELECT TOP (100)
                table_name = '#memory_node_oom_info, top 100 rows',
                x.*
            FROM #memory_node_oom_info AS x
            ORDER BY
                x.event_time DESC;
        END;

        /* Memory node OOM events logging section */
        IF NOT EXISTS
        (
            SELECT
                1/0
            FROM #memory_node_oom_info AS mnoi
        )
        BEGIN
            IF @log_to_table = 0
            BEGIN
                /* No results logic, only return if not logging */
                SELECT
                    finding =
                        CASE
                            WHEN @what_to_check NOT IN ('all', 'memory')
                            THEN 'memory node OOM skipped, @what_to_check set to ' +
                                 @what_to_check
                            WHEN @what_to_check IN ('all', 'memory')
                            THEN 'no memory node OOM events found between ' +
                                 RTRIM(CONVERT(date, @start_date_local)) +
                                 ' and ' +
                                 RTRIM(CONVERT(date, @end_date_local)) +
                                 '.'
                            ELSE 'no memory node OOM events found!'
                        END;

                RAISERROR('No memory oom data found', 0, 0) WITH NOWAIT;
            END;
        END;
        ELSE
        BEGIN
            /* Build the query for memory node OOM events */
            SET @dsql = N'
            SELECT
                ' + CASE
                        WHEN @log_to_table = 1
                        THEN N'mnoi.event_time,
                mnoi.event_time_utc,
                mnoi.node_id,
                mnoi.memory_node_id,
                mnoi.memory_utilization_pct,
                mnoi.total_physical_memory_kb,
                mnoi.available_physical_memory_kb,
                mnoi.total_page_file_kb,
                mnoi.available_page_file_kb,
                mnoi.total_virtual_address_space_kb,
                mnoi.available_virtual_address_space_kb,
                mnoi.target_kb,
                mnoi.reserved_kb,
                mnoi.committed_kb,
                mnoi.shared_committed_kb,
                mnoi.awe_kb,
                mnoi.pages_kb,
                mnoi.failure_type,
                mnoi.failure_value,
                mnoi.resources,
                mnoi.factor_text,
                mnoi.factor_value,
                mnoi.last_error,
                mnoi.pool_metadata_id,
                mnoi.is_process_in_job,
                mnoi.is_system_physical_memory_high,
                mnoi.is_system_physical_memory_low,
                mnoi.is_process_physical_memory_low,
                mnoi.is_process_virtual_memory_low'
                        ELSE N'finding = ''memory node OOM events'',
                mnoi.event_time,
                mnoi.node_id,
                mnoi.memory_node_id,
                mnoi.memory_utilization_pct,
                total_physical_memory_gb =
                    REPLACE
                    (
                        CONVERT
                        (
                            nvarchar(30),
                            CONVERT
                            (
                                money,
                                mnoi.total_physical_memory_kb / 1024.0 / 1024.0
                            ),
                            1
                        ),
                    N''.00'',
                    N''''
                    ),
                available_physical_memory_gb =
                    REPLACE
                    (
                        CONVERT
                        (
                            nvarchar(30),
                            CONVERT
                            (
                                money,
                                mnoi.available_physical_memory_kb / 1024.0 / 1024.0
                            ),
                            1
                        ),
                    N''.00'',
                    N''''
                    ),
                total_page_file_gb =
                    REPLACE
                    (
                        CONVERT
                        (
                            nvarchar(30),
                            CONVERT
                            (
                                money,
                                mnoi.total_page_file_kb / 1024.0 / 1024.0
                            ),
                            1
                        ),
                    N''.00'',
                    N''''
                    ),
                available_page_file_gb =
                    REPLACE
                    (
                        CONVERT
                        (
                            nvarchar(30),
                            CONVERT
                            (
                                money,
                                mnoi.available_page_file_kb / 1024.0 / 1024.0
                            ),
                            1
                        ),
                    N''.00'',
                    N''''
                    ),
                target_gb =
                    REPLACE
                    (
                        CONVERT
                        (
                            nvarchar(30),
                            CONVERT
                            (
                                money,
                                mnoi.target_kb / 1024.0 / 1024.0
                            ),
                            1
                        ),
                    N''.00'',
                    N''''
                    ),
                reserved_gb =
                    REPLACE
                    (
                        CONVERT
                        (
                            nvarchar(30),
                            CONVERT
                            (
                                money,
                                mnoi.reserved_kb / 1024.0 / 1024.0
                            ),
                            1
                        ),
                    N''.00'',
                    N''''
                    ),
                committed_gb =
                    REPLACE
                    (
                        CONVERT
                        (
                            nvarchar(30),
                            CONVERT
                            (
                                money,
                                mnoi.committed_kb / 1024.0 / 1024.0
                            ),
                            1
                        ),
                    N''.00'',
                    N''''
                    ),
                shared_committed_gb =
                    REPLACE
                    (
                        CONVERT
                        (
                            nvarchar(30),
                            CONVERT
                            (
                                money,
                                /* A small negative number is written as an unsigned one */
                                CASE
                                    WHEN mnoi.shared_committed_kb > 9223372036854775808
                                    THEN mnoi.shared_committed_kb - 18446744073709551616
                                    ELSE mnoi.shared_committed_kb
                                END / 1024.0 / 1024.0
                            ),
                            1
                        ),
                    N''.00'',
                    N''''
                    ),
                awe_gb =
                    REPLACE
                    (
                        CONVERT
                        (
                            nvarchar(30),
                            CONVERT
                            (
                                money,
                                mnoi.awe_kb / 1024.0 / 1024.0
                            ),
                            1
                        ),
                    N''.00'',
                    N''''
                    ),
                pages_gb =
                    REPLACE
                    (
                        CONVERT
                        (
                            nvarchar(30),
                            CONVERT
                            (
                                money,
                                mnoi.pages_kb / 1024.0 / 1024.0
                            ),
                            1
                        ),
                    N''.00'',
                    N''''
                    ),
                mnoi.failure_type,
                mnoi.failure_value,
                mnoi.resources,
                mnoi.factor_text,
                mnoi.factor_value,
                mnoi.last_error,
                mnoi.pool_metadata_id,
                mnoi.is_process_in_job,
                mnoi.is_system_physical_memory_high,
                mnoi.is_system_physical_memory_low,
                mnoi.is_process_physical_memory_low,
                mnoi.is_process_virtual_memory_low'
                    END +
              N'
            FROM #memory_node_oom_info AS mnoi';

            /* Add the WHERE clause only for table logging */
            IF @log_to_table = 1
            BEGIN
                /* Get max event_time for memory node OOM */
                SET @mdsql_execute =
                    REPLACE
                    (
                        REPLACE
                        (
                            REPLACE
                            (
                                @mdsql_template,
                                '{table_check_literal}',
                                REPLACE(@log_table_memory_node_oom, N'''', N'''''')
                            ),
                            '{table_check}',
                            @log_table_memory_node_oom
                        ),
                        '{date_column}',
                        'event_time'
                    );

                IF @debug = 1
                BEGIN
                    PRINT @mdsql_execute;
                END;

                EXECUTE sys.sp_executesql
                    @mdsql_execute,
                  N'@max_event_time_utc datetime2(7) OUTPUT,
                    @fallback_date_utc datetime2(7)',
                    @max_event_time_utc OUTPUT,
                    @fallback_date_utc;

                SET @dsql += N'
            WHERE mnoi.event_time_utc > @max_event_time_utc';
            END;

            /* Add the ORDER BY clause */
            SET @dsql += N'
            ORDER BY
                mnoi.event_time DESC
            OPTION(RECOMPILE);
            ';

            /* Handle table logging */
            IF @log_to_table = 1
            BEGIN
                SET @insert_sql = N'
            INSERT INTO
                ' + @log_table_memory_node_oom + N'
            (
                event_time,
                event_time_utc,
                node_id,
                memory_node_id,
                memory_utilization_pct,
                total_physical_memory_kb,
                available_physical_memory_kb,
                total_page_file_kb,
                available_page_file_kb,
                total_virtual_address_space_kb,
                available_virtual_address_space_kb,
                target_kb,
                reserved_kb,
                committed_kb,
                shared_committed_kb,
                awe_kb,
                pages_kb,
                failure_type,
                failure_value,
                resources,
                factor_text,
                factor_value,
                last_error,
                pool_metadata_id,
                is_process_in_job,
                is_system_physical_memory_high,
                is_system_physical_memory_low,
                is_process_physical_memory_low,
                is_process_virtual_memory_low
            )' +
                @dsql;

                IF @debug = 1
                BEGIN
                    PRINT @insert_sql;
                END;

                EXECUTE sys.sp_executesql
                    @insert_sql,
                  N'@max_event_time_utc datetime2(7)',
                    @max_event_time_utc;
            END;

            /* Execute the query for client results */
            IF @log_to_table = 0
            BEGIN
                IF @debug = 1
                BEGIN
                    PRINT @dsql;
                END;

                EXECUTE sys.sp_executesql
                    @dsql;
            END;
        END;
    END; /*End memory node OOM analysis*/

    /*Grab health stuff*/
    IF @what_to_check IN ('all', 'system')
    BEGIN
        IF @debug = 1
        BEGIN
            RAISERROR('Parsing system stuff', 0, 0) WITH NOWAIT;
        END;

        SELECT
            event_time =
                CASE
                    WHEN @server_time_zone IS NULL
                    THEN
                        DATEADD
                        (
                            MINUTE,
                            DATEDIFF
                            (
                                MINUTE,
                                GETUTCDATE(),
                                SYSDATETIME()
                            ),
                            wi.sp_server_diagnostics_component_result.value('(/event/@timestamp)[1]', 'datetime2')
                        )
                    ELSE
                        CONVERT
                        (
                            datetime2(7),
                            wi.sp_server_diagnostics_component_result.value('(/event/@timestamp)[1]', 'datetime2') AT TIME ZONE 'UTC' AT TIME ZONE @server_time_zone
                        )
                END,
            event_time_utc = wi.sp_server_diagnostics_component_result.value('(/event/@timestamp)[1]', 'datetime2'),
            state = wi.sp_server_diagnostics_component_result.value('(/event/data[@name="state"]/text/text())[1]', 'nvarchar(256)'),
            spinlockBackoffs = wi.sp_server_diagnostics_component_result.value('(/event/data/value/system/@spinlockBackoffs)[1]', 'bigint'),
            sickSpinlockType = wi.sp_server_diagnostics_component_result.value('(/event/data/value/system/@sickSpinlockType)[1]', 'nvarchar(256)'),
            sickSpinlockTypeAfterAv = wi.sp_server_diagnostics_component_result.value('(/event/data/value/system/@sickSpinlockTypeAfterAv)[1]', 'nvarchar(256)'),
            latchWarnings = wi.sp_server_diagnostics_component_result.value('(/event/data/value/system/@latchWarnings)[1]', 'bigint'),
            isAccessViolationOccurred = wi.sp_server_diagnostics_component_result.value('(/event/data/value/system/@isAccessViolationOccurred)[1]', 'bigint'),
            writeAccessViolationCount = wi.sp_server_diagnostics_component_result.value('(/event/data/value/system/@writeAccessViolationCount)[1]', 'bigint'),
            totalDumpRequests = wi.sp_server_diagnostics_component_result.value('(/event/data/value/system/@totalDumpRequests)[1]', 'bigint'),
            intervalDumpRequests = wi.sp_server_diagnostics_component_result.value('(/event/data/value/system/@intervalDumpRequests)[1]', 'bigint'),
            nonYieldingTasksReported = wi.sp_server_diagnostics_component_result.value('(/event/data/value/system/@nonYieldingTasksReported)[1]', 'bigint'),
            pageFaults = wi.sp_server_diagnostics_component_result.value('(/event/data/value/system/@pageFaults)[1]', 'bigint'),
            systemCpuUtilization = wi.sp_server_diagnostics_component_result.value('(/event/data/value/system/@systemCpuUtilization)[1]', 'bigint'),
            sqlCpuUtilization = wi.sp_server_diagnostics_component_result.value('(/event/data/value/system/@sqlCpuUtilization)[1]', 'bigint'),
            BadPagesDetected = wi.sp_server_diagnostics_component_result.value('(/event/data/value/system/@BadPagesDetected)[1]', 'bigint'),
            BadPagesFixed = wi.sp_server_diagnostics_component_result.value('(/event/data/value/system/@BadPagesFixed)[1]', 'bigint'),
            /* Only the @debug output reads this XML copy */
            xml =
                CASE
                    WHEN @debug = 1
                    THEN wi.sp_server_diagnostics_component_result.query('/event')
                END
        INTO #health
        FROM #sp_server_diagnostics_component_result AS wi
        WHERE wi.component = 'SYSTEM'
        AND  (wi.sp_server_diagnostics_component_result.exist('/event/data[@name="state"]/text[. = "WARNING" or . = "ERROR"]') = @warnings_only OR @warnings_only = 0)
        OPTION(RECOMPILE, MAXDOP 1);

        IF @debug = 1
        BEGIN
            SELECT TOP (100)
                table_name = '#health, top 100 rows',
                x.*
            FROM #health AS x
            ORDER BY
                x.event_time DESC;
        END;

        /* Overall system health logging section */
        IF NOT EXISTS
        (
            SELECT
                1/0
            FROM #health AS h
        )
        BEGIN
            IF @log_to_table = 0
            BEGIN
                /* No results logic, only return if not logging */
                SELECT
                    finding =
                        CASE
                            WHEN @what_to_check NOT IN ('all', 'system')
                            THEN 'system health skipped, @what_to_check set to ' +
                                 @what_to_check
                            WHEN @what_to_check IN ('all', 'system')
                            THEN 'no system health issues found between ' +
                                 RTRIM(CONVERT(date, @start_date_local)) +
                                 ' and ' +
                                 RTRIM(CONVERT(date, @end_date_local)) +
                                 ' with @warnings_only set to ' +
                                 RTRIM(@warnings_only) +
                                 '.'
                            ELSE 'no system health issues found!'
                        END;

                RAISERROR('No system health data found', 0, 0) WITH NOWAIT;
            END;
        END;
        ELSE
        BEGIN
            /* Build the query */
            SET @dsql = N'
            SELECT
                ' + CASE
                        WHEN @log_to_table = 1
                        THEN N''
                        ELSE N'finding = ''overall system health'','
                    END +
              N'
                h.event_time,
                ' + CASE
                        WHEN @log_to_table = 1
                        THEN N'h.event_time_utc,'
                        ELSE N''
                    END + N'
                h.state,
                h.spinlockBackoffs,
                h.sickSpinlockType,
                h.sickSpinlockTypeAfterAv,
                h.latchWarnings,
                h.isAccessViolationOccurred,
                h.writeAccessViolationCount,
                h.totalDumpRequests,
                h.intervalDumpRequests,
                h.nonYieldingTasksReported,
                h.pageFaults,
                h.systemCpuUtilization,
                h.sqlCpuUtilization,
                h.BadPagesDetected,
                h.BadPagesFixed
            FROM #health AS h';

            /* Add the WHERE clause only for table logging */
            IF @log_to_table = 1
            BEGIN
                /* Get max event_time for system health */
                SET @mdsql_execute =
                    REPLACE
                    (
                        REPLACE
                        (
                            REPLACE
                            (
                                @mdsql_template,
                                '{table_check_literal}',
                                REPLACE(@log_table_system_health, N'''', N'''''')
                            ),
                            '{table_check}',
                            @log_table_system_health
                        ),
                        '{date_column}',
                        'event_time'
                    );

                IF @debug = 1
                BEGIN
                    PRINT @mdsql_execute;
                END;

                EXECUTE sys.sp_executesql
                    @mdsql_execute,
                  N'@max_event_time_utc datetime2(7) OUTPUT,
                    @fallback_date_utc datetime2(7)',
                    @max_event_time_utc OUTPUT,
                    @fallback_date_utc;

                SET @dsql = @dsql + N'
            WHERE h.event_time_utc > @max_event_time_utc';
            END;

            /* Add the ORDER BY clause */
            SET @dsql = @dsql + N'
            ORDER BY
                h.event_time DESC
            OPTION(RECOMPILE);
            ';

            /* Handle table logging */
            IF @log_to_table = 1
            BEGIN
                SET @insert_sql = N'
            INSERT INTO
                ' + @log_table_system_health + N'
            (
                event_time,
                event_time_utc,
                state,
                spinlockBackoffs,
                sickSpinlockType,
                sickSpinlockTypeAfterAv,
                latchWarnings,
                isAccessViolationOccurred,
                writeAccessViolationCount,
                totalDumpRequests,
                intervalDumpRequests,
                nonYieldingTasksReported,
                pageFaults,
                systemCpuUtilization,
                sqlCpuUtilization,
                BadPagesDetected,
                BadPagesFixed
            )' +
                @dsql;

                IF @debug = 1
                BEGIN
                    PRINT @insert_sql;
                END;

                EXECUTE sys.sp_executesql
                    @insert_sql,
                  N'@max_event_time_utc datetime2(7)',
                    @max_event_time_utc;
            END;

            /* Execute the query for client results */
            IF @log_to_table = 0
            BEGIN
                IF @debug = 1
                BEGIN
                    PRINT @dsql;
                END;

                EXECUTE sys.sp_executesql
                    @dsql;
            END;
        END;
    END; /*End system*/

    /*Parse scheduler monitor data*/
    IF @what_to_check IN ('all', 'system', 'cpu')
    BEGIN
        IF @debug = 1
        BEGIN
            RAISERROR('Parsing scheduler monitor data', 0, 0) WITH NOWAIT;
        END;

        /*
        The scheduler_monitor_system_health_ring_buffer_recorded event
        is a utilization sample, not a per-scheduler status record. Its
        data fields are process_utilization (SQL Server's CPU%),
        system_idle (idle CPU%), memory_utilization (percent of
        committed memory in the working set — 100 is healthy, low means
        the working set got trimmed), page_faults, and
        working_set_delta (bytes). The previous version of this section
        parsed scheduler_id / status / is_online and friends, which
        this event has never carried — every column came back NULL,
        and its WARNING filter matched nothing, ever.

        A sample is a warning when SQL Server's CPU is pinned, when
        other processes are eating half the box, or when the working
        set has been cut down — the classic external memory pressure
        signal.
        */
        SELECT
            event_time =
                CASE
                    WHEN @server_time_zone IS NULL
                    THEN
                        DATEADD
                        (
                            MINUTE,
                            DATEDIFF
                            (
                                MINUTE,
                                GETUTCDATE(),
                                SYSDATETIME()
                            ),
                            sm.scheduler_monitor.value('(/event/@timestamp)[1]', 'datetime2')
                        )
                    ELSE
                        CONVERT
                        (
                            datetime2(7),
                            sm.scheduler_monitor.value('(/event/@timestamp)[1]', 'datetime2') AT TIME ZONE 'UTC' AT TIME ZONE @server_time_zone
                        )
                END,
            event_time_utc = sm.scheduler_monitor.value('(/event/@timestamp)[1]', 'datetime2'),
            sql_cpu_utilization = v.sql_cpu_utilization,
            other_process_cpu =
                (100 - v.sql_cpu_utilization - v.system_idle),
            system_idle = v.system_idle,
            memory_utilization = v.memory_utilization,
            page_faults = v.page_faults,
            working_set_delta_mb = v.working_set_delta_mb,
            /* Only the @debug output reads this XML copy */
            xml =
                CASE
                    WHEN @debug = 1
                    THEN sm.scheduler_monitor.query('/event')
                END
        INTO #scheduler_issues
        FROM #scheduler_monitor AS sm
        OUTER APPLY
        (
            /*
            One pass over the event's data elements, PIVOTed by name. A
            separate (data[@name="..."]/value)[1] per column walked all
            ten data elements again for each of the five columns.
            */
            SELECT
                sql_cpu_utilization = CONVERT(integer, p.process_utilization),
                system_idle = CONVERT(integer, p.system_idle),
                memory_utilization = CONVERT(integer, p.memory_utilization),
                page_faults = CONVERT(bigint, p.page_faults),
                working_set_delta_mb =
                    CONVERT
                    (
                        decimal(19, 2),
                        CONVERT(bigint, p.working_set_delta) / 1048576.
                    )
            FROM
            (
                SELECT
                    name = dt.d.value('@name', 'nvarchar(60)'),
                    value = dt.d.value('(value/text())[1]', 'nvarchar(30)')
                FROM sm.scheduler_monitor.nodes('/event/data') AS dt(d)
            ) AS d
            PIVOT
            (
                MAX(d.value)
                FOR d.name IN
                (
                    process_utilization,
                    system_idle,
                    memory_utilization,
                    page_faults,
                    working_set_delta
                )
            ) AS p
        ) AS v
        WHERE
        (
             @warnings_only = 0
          OR v.sql_cpu_utilization >= 90
          OR (100 - v.sql_cpu_utilization - v.system_idle) >= 50
          OR v.memory_utilization <= 50
        )
        OPTION(RECOMPILE, MAXDOP 1);

        IF @debug = 1
        BEGIN
            SELECT TOP (100)
                table_name = '#scheduler_issues, top 100 rows',
                x.*
            FROM #scheduler_issues AS x
            ORDER BY
                x.event_time DESC;
        END;

        /* Scheduler monitor issues logging section */
        IF NOT EXISTS
        (
            SELECT
                1/0
            FROM #scheduler_issues AS si
        )
        BEGIN
            IF @log_to_table = 0
            BEGIN
                /* No results logic, only return if not logging */
                SELECT
                    finding =
                        CASE
                            WHEN @what_to_check NOT IN ('all', 'system', 'cpu')
                            THEN 'scheduler monitoring skipped, @what_to_check set to ' +
                                 @what_to_check
                            WHEN EXISTS
                                 (
                                     SELECT
                                         1/0
                                     FROM #scheduler_problem AS sp
                                 )
                            THEN 'no scheduler monitor samples to show, see the scheduler problems result'
                            WHEN @what_to_check IN ('all', 'system', 'cpu')
                            THEN 'no scheduler issues found between ' +
                                 RTRIM(CONVERT(date, @start_date_local)) +
                                 ' and ' +
                                 RTRIM(CONVERT(date, @end_date_local)) +
                                 ' with @warnings_only set to ' +
                                 RTRIM(@warnings_only) +
                                 '.'
                            ELSE 'no scheduler issues found!'
                        END;

                RAISERROR('No scheduler issues data found', 0, 0) WITH NOWAIT;
            END;
        END;
        ELSE
        BEGIN
            /* Build the query */
            SET @dsql = N'
            SELECT
                ' + CASE
                        WHEN @log_to_table = 1
                        THEN N''
                        ELSE N'finding = ''scheduler monitor health'','
                    END +
              N'
                si.event_time,
                ' + CASE
                        WHEN @log_to_table = 1
                        THEN N'si.event_time_utc,'
                        ELSE N''
                    END + N'
                si.sql_cpu_utilization,
                si.other_process_cpu,
                si.system_idle,
                si.memory_utilization,
                page_faults =
                    REPLACE
                    (
                        CONVERT
                        (
                            nvarchar(30),
                            CONVERT
                            (
                                money,
                                si.page_faults
                            ),
                            1
                        ),
                    N''.00'',
                    N''''
                    ),
                si.working_set_delta_mb
            FROM #scheduler_issues AS si';

            /* Add the WHERE clause only for table logging */
            IF @log_to_table = 1
            BEGIN
                /* Get max event_time for scheduler issues */
                SET @mdsql_execute =
                    REPLACE
                    (
                        REPLACE
                        (
                            REPLACE
                            (
                                @mdsql_template,
                                '{table_check_literal}',
                                REPLACE(@log_table_scheduler_issues, N'''', N'''''')
                            ),
                            '{table_check}',
                            @log_table_scheduler_issues
                        ),
                        '{date_column}',
                        'event_time'
                    );

                IF @debug = 1
                BEGIN
                    PRINT @mdsql_execute;
                END;

                EXECUTE sys.sp_executesql
                    @mdsql_execute,
                  N'@max_event_time_utc datetime2(7) OUTPUT,
                    @fallback_date_utc datetime2(7)',
                    @max_event_time_utc OUTPUT,
                    @fallback_date_utc;

                SET @dsql = @dsql + N'
            WHERE si.event_time_utc > @max_event_time_utc';
            END;

            /* Add the ORDER BY clause */
            SET @dsql = @dsql + N'
            ORDER BY
                si.event_time DESC
            OPTION(RECOMPILE);
            ';

            /* Handle table logging */
            IF @log_to_table = 1
            BEGIN
                SET @insert_sql = N'
            INSERT INTO
                ' + @log_table_scheduler_issues + N'
            (
                event_time,
                event_time_utc,
                sql_cpu_utilization,
                other_process_cpu,
                system_idle,
                memory_utilization,
                page_faults,
                working_set_delta_mb
            )' +
                @dsql;

                IF @debug = 1
                BEGIN
                    PRINT @insert_sql;
                END;

                EXECUTE sys.sp_executesql
                    @insert_sql,
                  N'@max_event_time_utc datetime2(7)',
                    @max_event_time_utc;
            END;

            /* Execute the query for client results */
            IF @log_to_table = 0
            BEGIN
                IF @debug = 1
                BEGIN
                    PRINT @dsql;
                END;

                EXECUTE sys.sp_executesql
                    @dsql;
            END;
        END;

        /*
        Deadlocked, non-yielding and stalled scheduler events. Each one is
        a problem, so @warnings_only keeps them all. They are not logged.
        */
        IF  @log_to_table = 0
        AND EXISTS
        (
            SELECT
                1/0
            FROM #scheduler_problem AS sp
        )
        BEGIN
            SELECT
                event_time =
                    CASE
                        WHEN @server_time_zone IS NULL
                        THEN
                            DATEADD
                            (
                                MINUTE,
                                DATEDIFF
                                (
                                    MINUTE,
                                    GETUTCDATE(),
                                    SYSDATETIME()
                                ),
                                sp.scheduler_problem.value('(/event/@timestamp)[1]', 'datetime2')
                            )
                        ELSE
                            CONVERT
                            (
                                datetime2(7),
                                sp.scheduler_problem.value('(/event/@timestamp)[1]', 'datetime2') AT TIME ZONE 'UTC' AT TIME ZONE @server_time_zone
                            )
                    END,
                problem =
                    CASE sp.scheduler_problem.value('(/event/@name)[1]', 'nvarchar(128)')
                        WHEN N'scheduler_monitor_deadlock_ring_buffer_recorded'
                        THEN N'deadlocked schedulers'
                        WHEN N'scheduler_monitor_non_yielding_ring_buffer_recorded'
                        THEN N'non-yielding scheduler'
                        WHEN N'scheduler_monitor_non_yielding_iocp_ring_buffer_recorded'
                        THEN N'non-yielding IOCP listener'
                        WHEN N'scheduler_monitor_non_yielding_rm_ring_buffer_recorded'
                        THEN N'non-yielding resource monitor'
                        WHEN N'scheduler_monitor_stalled_dispatcher_ring_buffer_recorded'
                        THEN N'stalled dispatcher'
                    END,
                opcode = sp.scheduler_problem.value('(/event/data[@name="opcode"]/text)[1]', 'nvarchar(10)'),
                node_id = sp.scheduler_problem.value('(/event/data[@name="node_id"]/value)[1]', 'bigint'),
                scheduler = sp.scheduler_problem.value('(/event/data[@name="scheduler"]/value)[1]', 'nvarchar(20)'),
                sql_cpu_utilization = sp.scheduler_problem.value('(/event/data[@name="process_utilization"]/value)[1]', 'integer'),
                system_idle = sp.scheduler_problem.value('(/event/data[@name="system_idle"]/value)[1]', 'integer'),
                worker_utilization = sp.scheduler_problem.value('(/event/data[@name="worker_utilization"]/value)[1]', 'bigint'),
                user_mode_time_ms =
                    CONVERT
                    (
                        bigint,
                        CASE
                            WHEN t.user_mode_time > 9223372036854775807
                            THEN t.user_mode_time - 18446744073709551616
                            ELSE t.user_mode_time
                        END / 10000
                    ),
                kernel_mode_time_ms =
                    CONVERT
                    (
                        bigint,
                        CASE
                            WHEN t.kernel_mode_time > 9223372036854775807
                            THEN t.kernel_mode_time - 18446744073709551616
                            ELSE t.kernel_mode_time
                        END / 10000
                    )
            INTO #scheduler_problem_info
            FROM #scheduler_problem AS sp
            CROSS APPLY
            (
                /* Unsigned in the event: a small negative number is written as a huge one */
                SELECT
                    user_mode_time = sp.scheduler_problem.value('(/event/data[@name="user_mode_time"]/value)[1]', 'decimal(20, 0)'),
                    kernel_mode_time = sp.scheduler_problem.value('(/event/data[@name="kernel_mode_time"]/value)[1]', 'decimal(20, 0)')
            ) AS t
            OPTION(RECOMPILE, MAXDOP 1);

            SET @dsql = N'
            SELECT
                finding = ''scheduler problems'',
                spi.event_time,
                spi.problem,
                spi.opcode,
                spi.node_id,
                spi.scheduler,
                spi.sql_cpu_utilization,
                spi.system_idle,
                spi.worker_utilization,
                spi.user_mode_time_ms,
                spi.kernel_mode_time_ms
            FROM #scheduler_problem_info AS spi
            ORDER BY
                spi.event_time DESC
            OPTION(RECOMPILE);
            ';

            IF @debug = 1
            BEGIN
                PRINT @dsql;
            END;

            EXECUTE sys.sp_executesql
                @dsql;
        END;

    END; /*End scheduler monitor analysis*/

    /*Parse error_reported data*/
    IF @what_to_check IN ('all', 'system')
    BEGIN
        IF @debug = 1
        BEGIN
            RAISERROR('Parsing error_reported data', 0, 0) WITH NOWAIT;
        END;

        SELECT
            event_time =
                CASE
                    WHEN @server_time_zone IS NULL
                    THEN
                        DATEADD
                        (
                            MINUTE,
                            DATEDIFF
                            (
                                MINUTE,
                                GETUTCDATE(),
                                SYSDATETIME()
                            ),
                            w.x.value('@timestamp', 'datetime2')
                        )
                    ELSE
                        CONVERT
                        (
                            datetime2(7),
                            w.x.value('@timestamp', 'datetime2') AT TIME ZONE 'UTC' AT TIME ZONE @server_time_zone
                        )
                END,
            event_time_utc = w.x.value('@timestamp', 'datetime2'),
            error_number = w.x.value('(data[@name="error_number"]/value)[1]', 'integer'),
            severity = w.x.value('(data[@name="severity"]/value)[1]', 'integer'),
            state = w.x.value('(data[@name="state"]/value)[1]', 'integer'),
            message = w.x.value('(data[@name="message"]/value)[1]', 'nvarchar(max)'),
            /*
            database_id rides on error_reported as an ACTION, not a
            data element — reading the data axis returns NULL for every
            event, which blanked these two columns for all severe
            errors. session_id further up reads the action axis the
            same way. DB_NAME(0) returns the current database, so
            errors raised outside any database (database_id 0) were
            labeled with the caller's database; NULLIF leaves them NULL.
            */
            database_name = DB_NAME(NULLIF(w.x.value('(action[@name="database_id"]/value)[1]', 'integer'), 0)),
            database_id = w.x.value('(action[@name="database_id"]/value)[1]', 'integer'),
            /* Only the @debug output reads this XML copy */
            xml =
                CASE
                    WHEN @debug = 1
                    THEN w.x.query('.')
                END
        INTO #error_info
        FROM #error_reported AS er
        CROSS APPLY er.error_reported.nodes('//event') AS w(x)
        WHERE w.x.exist('(data[@name="severity"]/value)[. >= 16]') = 1
        AND (@warnings_only = 0 OR w.x.exist('(data[@name="severity"]/value)[. >= 19]') = 1)
        AND NOT EXISTS
        (
            SELECT
                1/0
            FROM #ignore_errors AS ie
            WHERE w.x.value('(data[@name="error_number"]/value)[1]', 'integer') = ie.error_number
        )
        OPTION(RECOMPILE, MAXDOP 1);

        IF @debug = 1
        BEGIN
            SELECT TOP (100)
                table_name = '#error_info, top 100 rows',
                x.*
            FROM #error_info AS x
            ORDER BY
                x.event_time DESC;
        END;

        /* Severe errors reported logging section */
        IF NOT EXISTS
        (
            SELECT
                1/0
            FROM #error_info AS ei
        )
        BEGIN
            IF @log_to_table = 0
            BEGIN
                /* No results logic, only return if not logging */
                SELECT
                    finding =
                        CASE
                            WHEN @what_to_check NOT IN ('all', 'system')
                            THEN 'error reporting skipped, @what_to_check set to ' +
                                 @what_to_check
                            WHEN @what_to_check IN ('all', 'system')
                            THEN 'no severe errors found between ' +
                                 RTRIM(CONVERT(date, @start_date_local)) +
                                 ' and ' +
                                 RTRIM(CONVERT(date, @end_date_local)) +
                                 ' with @warnings_only set to ' +
                                 RTRIM(@warnings_only) +
                                 '. Errors 17830 and 18056 are always left out.'
                            ELSE 'no severe errors found!'
                        END;

                RAISERROR('No error data found', 0, 0) WITH NOWAIT;
            END;
        END;
        ELSE
        BEGIN
            /* Build the query */
            SET @dsql = N'
            SELECT
                ' + CASE
                        WHEN @log_to_table = 1
                        THEN N''
                        ELSE N'finding = ''severe errors reported'','
                    END +
              N'
                ei.event_time,
                ' + CASE
                        WHEN @log_to_table = 1
                        THEN N'ei.event_time_utc,'
                        ELSE N''
                    END + N'
                ei.error_number,
                ei.severity,
                ei.state,
                ei.message,
                ei.database_name,
                ei.database_id
            FROM #error_info AS ei';

            /* Add the WHERE clause only for table logging */
            IF @log_to_table = 1
            BEGIN
                /* Get max event_time for severe errors */
                SET @mdsql_execute =
                    REPLACE
                    (
                        REPLACE
                        (
                            REPLACE
                            (
                                @mdsql_template,
                                '{table_check_literal}',
                                REPLACE(@log_table_severe_errors, N'''', N'''''')
                            ),
                            '{table_check}',
                            @log_table_severe_errors
                        ),
                        '{date_column}',
                        'event_time'
                    );

                IF @debug = 1
                BEGIN
                    PRINT @mdsql_execute;
                END;

                EXECUTE sys.sp_executesql
                    @mdsql_execute,
                  N'@max_event_time_utc datetime2(7) OUTPUT,
                    @fallback_date_utc datetime2(7)',
                    @max_event_time_utc OUTPUT,
                    @fallback_date_utc;

                SET @dsql = @dsql + N'
            WHERE ei.event_time_utc > @max_event_time_utc';
            END;

            /* Add the ORDER BY clause */
            SET @dsql = @dsql + N'
            ORDER BY
                ei.event_time DESC,
                ei.severity DESC,
                ei.error_number
            OPTION(RECOMPILE);
            ';

            /* Handle table logging */
            IF @log_to_table = 1
            BEGIN
                SET @insert_sql = N'
            INSERT INTO
                ' + @log_table_severe_errors + N'
            (
                event_time,
                event_time_utc,
                error_number,
                severity,
                state,
                message,
                database_name,
                database_id
            )' +
                @dsql;

                IF @debug = 1
                BEGIN
                    PRINT @insert_sql;
                END;

                EXECUTE sys.sp_executesql
                    @insert_sql,
                  N'@max_event_time_utc datetime2(7)',
                    @max_event_time_utc;
            END;

            /* Execute the query for client results */
            IF @log_to_table = 0
            BEGIN
                IF @debug = 1
                BEGIN
                    PRINT @dsql;
                END;

                EXECUTE sys.sp_executesql
                    @dsql;
            END;

            /* For ignored errors, only display to client */
            IF  @log_to_table = 0
            AND @debug = 1
            BEGIN
                SELECT
                    error_numbers_ignored =
                        N'Error Number Ignored: ' +
                        CONVERT(nvarchar(100), ie.error_number)
                FROM #ignore_errors AS ie;
            END;
        END;
    END; /*End error_reported analysis*/

    /*Grab useless stuff*/

    /*
    I'm pulling this out for now, until I find a good use for it.
    SELECT
        event_time =
            CASE
                WHEN @server_time_zone IS NULL
                THEN
                    DATEADD
                    (
                        MINUTE,
                        DATEDIFF
                        (
                            MINUTE,
                            GETUTCDATE(),
                            SYSDATETIME()
                        ),
                        w.x.value('(//@timestamp)[1]', 'datetime2')
                    )
                ELSE
                    CONVERT
                    (
                        datetime2(7),
                        w.x.value('(//@timestamp)[1]', 'datetime2') AT TIME ZONE 'UTC' AT TIME ZONE @server_time_zone
                    )
            END,
        sessionId =
            w2.x2.value('@sessionId', 'bigint'),
        requestId =
            w2.x2.value('@requestId', 'bigint'),
        command =
            w2.x2.value('@command', 'nvarchar(256)'),
        taskAddress =
            CONVERT
            (
                binary(8),
                RIGHT
                (
                    '0000000000000000' +
                    SUBSTRING
                    (
                        w2.x2.value('@taskAddress', 'varchar(18)'),
                        3,
                        18
                    ),
                    16
                ),
                2
            ),
        cpuUtilization =
            w2.x2.value('@cpuUtilization', 'bigint'),
        cpuTimeMs =
            w2.x2.value('@cpuTimeMs', 'bigint'),
        xml = w2.x2.query('.')
    INTO #useless
    FROM #sp_server_diagnostics_component_result AS wi
    CROSS APPLY wi.sp_server_diagnostics_component_result.nodes('//event') AS w(x)
    CROSS APPLY w.x.nodes('//data[@name="data"]/value/queryProcessing/cpuIntensiveRequests/request') AS w2(x2)
    WHERE w.x.exist('(data[@name="component"]/text[.= "QUERY_PROCESSING"])') = 1
    AND   w.x.exist('//data[@name="data"]/value/queryProcessing/cpuIntensiveRequests/request') = 1
    AND  (w.x.exist('(data[@name="state"]/text[. = "WARNING" or . = "ERROR"])') = @warnings_only OR @warnings_only = 0)
    OPTION(RECOMPILE, MAXDOP 1);

    IF @debug = 1
    BEGIN
        SELECT TOP (100) table_name = '#useless, top 100 rows', x.* FROM #useless AS x ORDER BY x.event_time DESC;
    END;

    SELECT
        finding = 'cpu intensive requests',
        u.event_time,
        u.sessionId,
        u.requestId,
        u.command,
        u.taskAddress,
        u.cpuUtilization,
        u.cpuTimeMs
    FROM #useless AS u
    ORDER BY
        u.cpuTimeMs DESC
    OPTION(RECOMPILE);
    */

    /*Grab blocking stuff*/
    IF
    (
        @what_to_check IN ('all', 'locking')
    AND @skip_locks = 0
    )
    BEGIN
        /*Validate database name if provided*/
        IF  @database_name IS NOT NULL
        AND @dbid IS NULL
        BEGIN
            RAISERROR('The specified database %s does not exist.', 11, 1, @database_name) WITH NOWAIT;
            RETURN;
        END;

        /*
        The filters below compare names with a case-sensitive XQuery match.
        DB_ID() is not case-sensitive on a case-insensitive server, so use
        the catalog spelling of the name that passed validation.
        */
        IF @dbid IS NOT NULL
        BEGIN
            SELECT
                @database_name = DB_NAME(@dbid);
        END;

        IF @debug = 1
        BEGIN
            RAISERROR('Parsing locking stuff', 0, 0) WITH NOWAIT;
        END;

        INSERT
            #blocking_xml
        WITH
            (TABLOCK)
        (
            event_time,
            event_time_utc,
            human_events_xml
        )
        SELECT
            event_time =
                CASE
                    WHEN @server_time_zone IS NULL
                    THEN
                        DATEADD
                        (
                            MINUTE,
                            DATEDIFF
                            (
                                MINUTE,
                                GETUTCDATE(),
                                SYSDATETIME()
                            ),
                            wi.sp_server_diagnostics_component_result.value('(/event/@timestamp)[1]', 'datetime2')
                        )
                    ELSE
                        CONVERT
                        (
                            datetime2(7),
                            wi.sp_server_diagnostics_component_result.value('(/event/@timestamp)[1]', 'datetime2') AT TIME ZONE 'UTC' AT TIME ZONE @server_time_zone
                        )
                END,
            event_time_utc = wi.sp_server_diagnostics_component_result.value('(/event/@timestamp)[1]', 'datetime2'),
            /*
            sp_server_diagnostics also writes a report for a task that
            waits on nobody. Keep a report when another spid is the blocker,
            or when the blocker is empty and the wait is for a lock (a
            sleeping blocker gives that).
            */
            human_events_xml =
                wi.sp_server_diagnostics_component_result.query
                ('
                    for $r in /event/data/value/queryProcessing/blockingTasks/blocked-process-report
                    let $w := string(($r/blocked-process/process/@waitresource)[1])
                    where
                    (
                        $r/blocking-process/process/@spid != $r/blocked-process/process/@spid
                    )
                    or
                    (
                        empty($r/blocking-process/process/@spid)
                    and
                    (
                        substring($w, 1, 4) = ("KEY:", "RID:", "OIB:") or
                        substring($w, 1, 5) = ("PAGE:", "FILE:", "XACT:", "HOBT:") or
                        substring($w, 1, 7) = ("OBJECT:", "EXTENT:") or
                        substring($w, 1, 9) = ("DATABASE:", "METADATA:", "ROWGROUP:") or
                        substring($w, 1, 10) = ("ROW_GROUP:") or
                        substring($w, 1, 12) = ("APPLICATION:") or
                        substring($w, 1, 16) = ("ALLOCATION_UNIT:")
                    ))
                    return $r
                ')
        FROM #sp_server_diagnostics_component_result AS wi
        WHERE wi.component = 'QUERY_PROCESSING'
        AND   wi.sp_server_diagnostics_component_result.exist('/event/data/value/queryProcessing/blockingTasks/blocked-process-report') = 1
        /*
        No @warnings_only filter here. It used to keep a blocked process
        report only when the QUERY_PROCESSING component was in a WARNING
        state, and that state follows pending tasks, not blocking, so
        @warnings_only = 1 dropped most of the blocking.
        */
        OPTION(RECOMPILE);

        IF @debug = 1
        BEGIN
            SELECT TOP (100)
                table_name = '#blocking_xml, top 100 rows',
                x.*
            FROM #blocking_xml AS x
            ORDER BY
                x.event_time DESC;
        END;

        /*Blocked queries*/
        IF @debug = 1
        BEGIN
            RAISERROR('Parsing blocked queries', 0, 0) WITH NOWAIT;
        END;

        SELECT
            bx.event_time,
            bx.event_time_utc,
            currentdbname = pa.currentdbname,
            spid = pa.spid,
            ecid = pa.ecid,
            blocking_spid = br.br.value('(blocking-process/process/@spid)[1]', 'integer'),
            query_text_pre = bd.value('(process/inputbuf/text())[1]', 'nvarchar(max)'),
            wait_time = pa.wait_time,
            lastbatchstarted = pa.lastbatchstarted,
            lastbatchcompleted = pa.lastbatchcompleted,
            wait_resource = pa.wait_resource,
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
            process_id = pa.process_id,
            scheduler_id = pa.scheduler_id,
            kpid = pa.kpid,
            sbid = pa.sbid,
            last_attention = pa.last_attention,
            xactid = pa.xactid,
            currentdb = pa.currentdb,
            lock_timeout = pa.lock_timeout,
            host_pid = pa.host_pid,
            task_priority = pa.task_priority,
            owner_id = pa.owner_id,
            transaction_name = pa.transaction_name,
            last_tran_started = pa.last_tran_started,
            xdes = pa.xdes,
            lock_mode = pa.lock_mode,
            activity = 'blocked',
            blocked_process_report = bd.query('.')
        INTO #blocked
        FROM #blocking_xml AS bx
        OUTER APPLY bx.human_events_xml.nodes('/blocked-process-report') AS br(br)
        OUTER APPLY br.br.nodes('blocked-process') AS bd(bd)
        OUTER APPLY
        (
            /*
            One pass over the process attributes, PIVOTed by name. A
            separate value('(process/@...)[1]') per column walked the
            whole process element, stack frames and all, 32 times per
            row. The names compare in Latin1_General_BIN2, so they stay
            case-sensitive the way the XPath was.
            */
            SELECT
                currentdbname = CONVERT(sysname, p.currentdbname),
                spid = CONVERT(integer, p.spid),
                ecid = CONVERT(integer, p.ecid),
                wait_time = CONVERT(bigint, p.waittime),
                lastbatchstarted = CONVERT(datetime2, p.lastbatchstarted),
                lastbatchcompleted = CONVERT(datetime2, p.lastbatchcompleted),
                wait_resource = CONVERT(nvarchar(1024), p.waitresource),
                status = CONVERT(nvarchar(10), p.status),
                priority = CONVERT(integer, p.priority),
                transaction_count = CONVERT(integer, p.trancount),
                client_app = CONVERT(nvarchar(256), p.clientapp),
                host_name = CONVERT(nvarchar(256), p.hostname),
                login_name = CONVERT(nvarchar(256), p.loginname),
                isolation_level = CONVERT(nvarchar(50), p.isolationlevel),
                log_used = CONVERT(bigint, p.logused),
                clientoption1 = CONVERT(bigint, p.clientoption1),
                clientoption2 = CONVERT(bigint, p.clientoption2),
                process_id = CONVERT(sysname, p.id),
                scheduler_id = CONVERT(bigint, p.schedulerid),
                kpid = CONVERT(bigint, p.kpid),
                sbid = CONVERT(bigint, p.sbid),
                last_attention = CONVERT(datetime2, p.lastattention),
                xactid = CONVERT(bigint, p.xactid),
                currentdb = CONVERT(bigint, p.currentdb),
                lock_timeout = CONVERT(bigint, p.lockTimeout),
                host_pid = CONVERT(bigint, p.hostpid),
                task_priority = CONVERT(bigint, p.taskpriority),
                owner_id = CONVERT(bigint, p.ownerId),
                transaction_name = CONVERT(nvarchar(1024), p.transactionname),
                last_tran_started = CONVERT(datetime2, p.lasttranstarted),
                xdes = CONVERT(sysname, p.XDES),
                lock_mode = CONVERT(nvarchar(10), p.lockMode)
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
                    currentdbname,
                    spid,
                    ecid,
                    waittime,
                    lastbatchstarted,
                    lastbatchcompleted,
                    waitresource,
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
                    id,
                    schedulerid,
                    kpid,
                    sbid,
                    lastattention,
                    xactid,
                    currentdb,
                    lockTimeout,
                    hostpid,
                    taskpriority,
                    ownerId,
                    transactionname,
                    lasttranstarted,
                    XDES,
                    lockMode
                )
            ) AS p
        ) AS pa
        WHERE bd.exist('process/@spid') = 1
        AND   (@database_name IS NULL
               OR br.br.exist('*/process[@currentdbname = sql:variable("@database_name") or @currentdb = sql:variable("@dbid")]') = 1)
        OPTION(RECOMPILE, MAXDOP 1);

        IF @debug = 1
        BEGIN
            RAISERROR('Adding query_text to #blocked', 0, 0) WITH NOWAIT;
        END;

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

        IF @debug = 1
        BEGIN
            SELECT TOP (100)
                table_name = '#blocked, top 100 rows',
                x.*
            FROM #blocked AS x
            ORDER BY
                x.event_time DESC;
        END;

        /*Blocking queries*/
        IF @debug = 1
        BEGIN
            RAISERROR('Parsing blocking queries', 0, 0) WITH NOWAIT;
        END;

        SELECT
            bx.event_time,
            bx.event_time_utc,
            currentdbname = pa.currentdbname,
            spid = pa.spid,
            ecid = pa.ecid,
            blocking_spid = CONVERT(integer, NULL),
            query_text_pre = bg.value('(process/inputbuf/text())[1]', 'nvarchar(max)'),
            wait_time = pa.wait_time,
            last_batch_started = pa.last_batch_started,
            last_batch_completed = pa.last_batch_completed,
            wait_resource = pa.wait_resource,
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
            process_id = pa.process_id,
            scheduler_id = pa.scheduler_id,
            kpid = pa.kpid,
            sbid = pa.sbid,
            last_attention = pa.last_attention,
            xactid = pa.xactid,
            currentdb = pa.currentdb,
            lock_timeout = pa.lock_timeout,
            host_pid = pa.host_pid,
            task_priority = pa.task_priority,
            owner_id = pa.owner_id,
            transaction_name = pa.transaction_name,
            last_tran_started = pa.last_tran_started,
            xdes = pa.xdes,
            lock_mode = pa.lock_mode,
            activity = 'blocking',
            blocked_process_report = bg.query('.')
        INTO #blocking
        FROM #blocking_xml AS bx
        OUTER APPLY bx.human_events_xml.nodes('/blocked-process-report') AS br(br)
        OUTER APPLY br.br.nodes('blocking-process') AS bg(bg)
        OUTER APPLY
        (
            /*
            One pass over the process attributes, PIVOTed by name. A
            separate value('(process/@...)[1]') per column walked the
            whole process element, stack frames and all, 32 times per
            row. The names compare in Latin1_General_BIN2, so they stay
            case-sensitive the way the XPath was.
            */
            SELECT
                currentdbname = CONVERT(sysname, p.currentdbname),
                spid = CONVERT(integer, p.spid),
                ecid = CONVERT(integer, p.ecid),
                wait_time = CONVERT(bigint, p.waittime),
                last_batch_started = CONVERT(datetime2, p.lastbatchstarted),
                last_batch_completed = CONVERT(datetime2, p.lastbatchcompleted),
                wait_resource = CONVERT(nvarchar(1024), p.waitresource),
                status = CONVERT(nvarchar(10), p.status),
                priority = CONVERT(integer, p.priority),
                transaction_count = CONVERT(integer, p.trancount),
                client_app = CONVERT(nvarchar(256), p.clientapp),
                host_name = CONVERT(nvarchar(256), p.hostname),
                login_name = CONVERT(nvarchar(256), p.loginname),
                isolation_level = CONVERT(nvarchar(50), p.isolationlevel),
                log_used = CONVERT(bigint, p.logused),
                clientoption1 = CONVERT(bigint, p.clientoption1),
                clientoption2 = CONVERT(bigint, p.clientoption2),
                process_id = CONVERT(sysname, p.id),
                scheduler_id = CONVERT(bigint, p.schedulerid),
                kpid = CONVERT(bigint, p.kpid),
                sbid = CONVERT(bigint, p.sbid),
                last_attention = CONVERT(datetime2, p.lastattention),
                xactid = CONVERT(bigint, p.xactid),
                currentdb = CONVERT(bigint, p.currentdb),
                lock_timeout = CONVERT(bigint, p.lockTimeout),
                host_pid = CONVERT(bigint, p.hostpid),
                task_priority = CONVERT(bigint, p.taskpriority),
                owner_id = CONVERT(bigint, p.ownerId),
                transaction_name = CONVERT(nvarchar(1024), p.transactionname),
                last_tran_started = CONVERT(datetime2, p.lasttranstarted),
                xdes = CONVERT(sysname, p.XDES),
                lock_mode = CONVERT(nvarchar(10), p.lockMode)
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
                    currentdbname,
                    spid,
                    ecid,
                    waittime,
                    lastbatchstarted,
                    lastbatchcompleted,
                    waitresource,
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
                    id,
                    schedulerid,
                    kpid,
                    sbid,
                    lastattention,
                    xactid,
                    currentdb,
                    lockTimeout,
                    hostpid,
                    taskpriority,
                    ownerId,
                    transactionname,
                    lasttranstarted,
                    XDES,
                    lockMode
                )
            ) AS p
        ) AS pa
        WHERE bg.exist('process/@spid') = 1
        AND   (@database_name IS NULL
               OR br.br.exist('*/process[@currentdbname = sql:variable("@database_name") or @currentdb = sql:variable("@dbid")]') = 1)
        OPTION(RECOMPILE, MAXDOP 1);

        IF @debug = 1
        BEGIN
            RAISERROR('Adding query_text to #blocking', 0, 0) WITH NOWAIT;
        END;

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

        IF @debug = 1
        BEGIN
            SELECT TOP (100)
                table_name = '#blocking, top 100 rows',
                x.*
            FROM #blocking AS x
            ORDER BY
                x.event_time DESC;
        END;

        /* The name of each procedure in an input buffer, read once */
        CREATE TABLE
            #object_names
        (
            id integer IDENTITY PRIMARY KEY,
            query_text nvarchar(400) COLLATE Latin1_General_BIN2 NOT NULL,
            full_name nvarchar(257) COLLATE Latin1_General_BIN2 NULL,
            is_read bit NULL
        );

        /* The plans of the blocking and deadlock results, read once each */
        CREATE TABLE
            #cached_plans
        (
            id integer IDENTITY PRIMARY KEY,
            plan_handle varbinary(64) NOT NULL,
            statement_start_offset integer NOT NULL,
            statement_end_offset integer NOT NULL,
            plan_text nvarchar(max) NULL,
            statement_text_pre nvarchar(max) NULL,
            statement_text AS
                REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                    statement_text_pre COLLATE Latin1_General_BIN2,
                NCHAR(31),N'?'),NCHAR(30),N'?'),NCHAR(29),N'?'),NCHAR(28),N'?'),NCHAR(27),N'?'),NCHAR(26),N'?'),NCHAR(25),N'?'),NCHAR(24),N'?'),NCHAR(23),N'?'),NCHAR(22),N'?'),
                NCHAR(21),N'?'),NCHAR(20),N'?'),NCHAR(19),N'?'),NCHAR(18),N'?'),NCHAR(17),N'?'),NCHAR(16),N'?'),NCHAR(15),N'?'),NCHAR(14),N'?'),NCHAR(12),N'?'),
                NCHAR(11),N'?'),NCHAR(8),N'?'),NCHAR(7),N'?'),NCHAR(6),N'?'),NCHAR(5),N'?'),NCHAR(4),N'?'),NCHAR(3),N'?'),NCHAR(2),N'?'),NCHAR(1),N'?'),NCHAR(0),N'?'),
            query_plan xml NULL,
            is_read bit NULL
        );

        /*
        A read that takes a schema stability lock waits while another session
        changes that object. So read every row at once with a time-out. When a
        lock is in the way, read one row at a time: the first 10 locked rows
        wait 100 milliseconds, the others not at all. is_read is 0 for a row that
        could not be read. The SET options end with this batch, and XACT_ABORT is
        off so that a time-out does not doom a caller's transaction.
        */
        DECLARE
            @bounded_read nvarchar(max) = N'
        SET XACT_ABORT OFF;
        SET LOCK_TIMEOUT 1000;

        DECLARE
            @id integer = 0,
            @timeouts integer = 0;

        BEGIN TRY
            UPDATE
                t
            SET
                {set},
                t.is_read = 1
            FROM {from}
            WHERE t.is_read IS NULL
            OPTION(RECOMPILE, MAXDOP 1);
        END TRY
        BEGIN CATCH
            IF ERROR_NUMBER() <> 1222
            BEGIN
                THROW;
            END;

            SET LOCK_TIMEOUT 100;

            WHILE 1 = 1
            BEGIN
                SELECT
                    @id = MIN(t.id)
                FROM {table} AS t
                WHERE t.is_read IS NULL
                AND   t.id > @id;

                IF @id IS NULL
                BEGIN
                    BREAK;
                END;

                BEGIN TRY
                    UPDATE
                        t
                    SET
                        {set},
                        t.is_read = 1
                    FROM {from}
                    WHERE t.id = @id
                    OPTION(MAXDOP 1);
                END TRY
                BEGIN CATCH
                    IF ERROR_NUMBER() <> 1222
                    BEGIN
                        THROW;
                    END;

                    UPDATE
                        t
                    SET
                        t.is_read = 0
                    FROM {table} AS t
                    WHERE t.id = @id;

                    SELECT
                        @timeouts += 1;

                    IF @timeouts = 10
                    BEGIN
                        SET LOCK_TIMEOUT 0;
                    END;
                END CATCH;
            END;
        END CATCH;',
            @read_names nvarchar(max) = N'',
            @read_plans nvarchar(max) = N'',
            @unread_plans bigint = 0;

        SELECT
            @read_names =
                REPLACE(REPLACE(REPLACE(@bounded_read,
                N'{set}', N't.full_name =
                    OBJECT_SCHEMA_NAME
                    (
                        SUBSTRING
                        (
                            t.query_text,
                            CHARINDEX(N''Object Id = '', t.query_text) + 12,
                            LEN(t.query_text) - (CHARINDEX(N''Object Id = '', t.query_text) + 12)
                        ),
                        SUBSTRING
                        (
                            t.query_text,
                            CHARINDEX(N''Database Id = '', t.query_text) + 14,
                            CHARINDEX(N''Object Id'', t.query_text) - (CHARINDEX(N''Database Id = '', t.query_text) + 14)
                        )
                    ) +
                    N''.'' +
                    OBJECT_NAME
                    (
                        SUBSTRING
                        (
                            t.query_text,
                            CHARINDEX(N''Object Id = '', t.query_text) + 12,
                            LEN(t.query_text) - (CHARINDEX(N''Object Id = '', t.query_text) + 12)
                        ),
                        SUBSTRING
                        (
                            t.query_text,
                            CHARINDEX(N''Database Id = '', t.query_text) + 14,
                            CHARINDEX(N''Object Id'', t.query_text) - (CHARINDEX(N''Database Id = '', t.query_text) + 14)
                        )
                    )'),
                N'{from}', N'#object_names AS t'),
                N'{table}', N'#object_names');

        SELECT
            @read_plans =
                REPLACE(REPLACE(REPLACE(@bounded_read,
                N'{set}', N't.plan_text = qp.query_plan,
                t.statement_text_pre =
                    SUBSTRING
                    (
                        st.text COLLATE Latin1_General_BIN2,
                        t.statement_start_offset / 2 + 1,
                        (
                            CASE t.statement_end_offset
                                WHEN -1
                                THEN DATALENGTH(st.text)
                                ELSE t.statement_end_offset
                            END - t.statement_start_offset
                        ) / 2 + 1
                    )'),
                N'{from}', N'#cached_plans AS t
            OUTER APPLY sys.dm_exec_text_query_plan
            (
                t.plan_handle,
                t.statement_start_offset,
                t.statement_end_offset
            ) AS qp
            OUTER APPLY sys.dm_exec_sql_text(t.plan_handle) AS st'),
                N'{table}', N'#cached_plans');

        /* The names of the procedures in the input buffers */
        INSERT
            #object_names WITH (TABLOCKX)
        (
            query_text
        )
        SELECT DISTINCT
            LEFT(x.query_text, 400)
        FROM
        (
            SELECT
                b.query_text
            FROM #blocking AS b

            UNION ALL

            SELECT
                b.query_text
            FROM #blocked AS b
        ) AS x
        WHERE x.query_text
              LIKE CONVERT(nvarchar(1), 0x0a00, 0) + N'Proc |[Database Id = %' ESCAPE N'|'
        AND   NOT EXISTS
              (
                  SELECT
                      1/0
                  FROM #object_names AS n
                  WHERE n.query_text = LEFT(x.query_text, 400)
              )
        OPTION(RECOMPILE);

        IF ROWCOUNT_BIG() > 0
        BEGIN
            EXECUTE sys.sp_executesql
                @read_names;
        END;

        /*Put it together*/
        IF @debug = 1
        BEGIN
            RAISERROR('Inserting to #blocks', 0, 0) WITH NOWAIT;
        END;

        SELECT
            kheb.event_time,
            kheb.event_time_utc,
            kheb.currentdbname,
            kheb.activity,
            kheb.spid,
            kheb.ecid,
            kheb.blocking_spid,
            query_text =
                CASE
                    WHEN kheb.query_text
                         LIKE CONVERT(nvarchar(1), 0x0a00, 0) + N'Proc |[Database Id = %' ESCAPE N'|'
                    THEN
                        (
                            SELECT
                                /*
                                ISNULL because either metadata function
                                returns NULL when the database or object
                                no longer resolves (dropped, offline,
                                detached since the event fired) — and a
                                NULL here nulls the whole concatenation,
                                rendering the query column blank. The
                                raw text still carries the database and
                                object ids, which beats an empty cell.
                                COALESCE, not ISNULL: ISNULL types the
                                result as its first argument and cuts
                                the fallback text to 257 characters.
                                */
                                [processing-instruction(query)] =
                                    REPLACE(COALESCE
                                    (
                                        (
                                            SELECT
                                                n.full_name
                                            FROM #object_names AS n
                                            WHERE n.query_text = kheb.query_text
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
            kheb.transaction_count,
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
            kheb.process_id,
            kheb.scheduler_id,
            kheb.kpid,
            kheb.sbid,
            kheb.last_attention,
            kheb.xactid,
            kheb.currentdb,
            kheb.lock_timeout,
            kheb.host_pid,
            kheb.task_priority,
            kheb.owner_id,
            kheb.transaction_name,
            kheb.last_tran_started,
            kheb.xdes,
            kheb.lock_mode,
            kheb.blocked_process_report
        INTO #blocks
        FROM
        (
            SELECT
                bg.*
            FROM #blocking AS bg

            UNION ALL

            SELECT
                bd.*
            FROM #blocked AS bd
        ) AS kheb
        OPTION(RECOMPILE, MAXDOP 1);

        IF @debug = 1
        BEGIN
            SELECT TOP (100)
                table_name = '#blocks, top 100 rows',
                x.*
            FROM #blocks AS x
            ORDER BY
                x.event_time DESC;
        END;

        IF EXISTS
        (
            SELECT
                1/0
            FROM #blocks AS b
        )
        BEGIN
            /* Build the query */
            SET @dsql = N'
                SELECT
                    ' + CASE
                            WHEN @log_to_table = 1
                            THEN N''
                            ELSE N'finding = ''blocked process report'','
                        END +
                  N'
                    b.event_time,
                    ' + CASE
                            WHEN @log_to_table = 1
                            THEN N'b.event_time_utc,'
                            ELSE N''
                        END + N'
                    b.currentdbname,
                    b.activity,
                    b.spid,
                    b.ecid,
                    ' + CASE
                            WHEN @log_to_table = 1
                            THEN N''
                            ELSE N'b.blocking_spid,'
                        END + N'
                    b.query_text,
                    b.wait_time_ms,
                    b.status,
                    b.isolation_level,
                    b.transaction_count,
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
                    b.process_id,
                    b.scheduler_id,
                    b.kpid,
                    b.sbid,
                    b.last_attention,
                    b.xactid,
                    b.currentdb,
                    b.lock_timeout,
                    b.host_pid,
                    b.task_priority,
                    b.owner_id,
                    b.transaction_name,
                    b.last_tran_started,
                    b.xdes,
                    b.lock_mode,
                    b.blocked_process_report
                FROM #blocks AS b';

            /* Add the WHERE clause only for table logging */
            IF @log_to_table = 1
            BEGIN
                /* Get max event_time for blocking */
                SET @mdsql_execute =
                    REPLACE
                    (
                        REPLACE
                        (
                            REPLACE
                            (
                                @mdsql_template,
                                '{table_check_literal}',
                                REPLACE(@log_table_blocking, N'''', N'''''')
                            ),
                            '{table_check}',
                            @log_table_blocking
                        ),
                        '{date_column}',
                        'event_time'
                    );

                IF @debug = 1
                BEGIN
                    PRINT @mdsql_execute;
                END;

                EXECUTE sys.sp_executesql
                    @mdsql_execute,
                  N'@max_event_time_utc datetime2(7) OUTPUT,
                    @fallback_date_utc datetime2(7)',
                    @max_event_time_utc OUTPUT,
                    @fallback_date_utc;

                SET @dsql += N'
                WHERE b.event_time_utc > @max_event_time_utc';
            END;

            /* Add the ORDER BY clause */
            SET @dsql += N'
                ORDER BY
                    b.event_time DESC,
                    CASE
                        WHEN b.activity = ''blocking''
                        THEN -1
                        ELSE +1
                    END,
                    b.spid,
                    b.ecid
                OPTION(RECOMPILE);
            ';

            /* Handle table logging */
            IF @log_to_table = 1
            BEGIN
                SET @insert_sql = N'
                INSERT INTO
                    ' + @log_table_blocking + N'
                (
                    event_time,
                    event_time_utc,
                    currentdbname,
                    activity,
                    spid,
                    ecid,
                    query_text,
                    wait_time_ms,
                    status,
                    isolation_level,
                    transaction_count,
                    last_transaction_started,
                    last_transaction_completed,
                    client_option_1,
                    client_option_2,
                    wait_resource,
                    priority,
                    log_used,
                    client_app,
                    host_name,
                    login_name,
                    process_id,
                    scheduler_id,
                    kpid,
                    sbid,
                    last_attention,
                    xactid,
                    currentdb,
                    lock_timeout,
                    host_pid,
                    task_priority,
                    owner_id,
                    transaction_name,
                    last_tran_started,
                    xdes,
                    lock_mode,
                    blocked_process_report
                )' +
                    @dsql;

                IF @debug = 1
                BEGIN
                    PRINT @insert_sql;
                END;

                EXECUTE sys.sp_executesql
                    @insert_sql,
                  N'@max_event_time_utc datetime2(7)',
                    @max_event_time_utc;
            END;

            /* Execute the query for client results */
            IF @log_to_table = 0
            BEGIN
                IF @debug = 1
                BEGIN
                    PRINT @dsql;
                END;

                EXECUTE sys.sp_executesql
                    @dsql;
            END;
        END;
        ELSE
        BEGIN
            /*
            No-results messages are client output, and @log_to_table
            documents itself as log-instead-of-return — same guard the
            populated path above already uses.
            */
            IF @log_to_table = 0
            BEGIN
                SELECT
                    finding = CASE
                        WHEN @what_to_check NOT IN ('all', 'locking')
                        THEN 'blocking skipped, @what_to_check set to ' + @what_to_check
                        WHEN @skip_locks = 1
                        THEN 'blocking skipped, @skip_locks set to 1'
                        WHEN @what_to_check IN ('all', 'locking')
                        THEN 'no blocking found between ' +
                             RTRIM(CONVERT(date, @start_date_local)) +
                             ' and ' +
                             RTRIM(CONVERT(date, @end_date_local)) + ISNULL(N' in database ' + @database_name, N'')
                        ELSE 'no blocking found!'
                    END;
            END;
        END;

        /*Grab available plans from the cache*/
        IF @debug = 1
        BEGIN
            RAISERROR('Inserting to #available_plans (blocking)', 0, 0) WITH NOWAIT;
        END;

        /*
        The input buffer is the text of the outermost frame, the last one. The
        other frames get the text of their own statement below, from the cache.
        */
        SELECT DISTINCT
            b.*
        INTO #available_plans
        FROM
        (
            SELECT
                finding =
                    'available plans for blocking',
                b.currentdbname,
                b.currentdb,
                query_text =
                    CASE
                        WHEN n.c.exist('.[. is (../frame[last()])[1]]') = 1
                        THEN b.query_text.value('(processing-instruction())[1]', 'nvarchar(max)')
                    END,
                sql_handle =
                    CONVERT(varbinary(64), n.c.value('@sqlhandle', 'varchar(130)'), 1),
                stmtstart =
                    ISNULL(n.c.value('@stmtstart', 'integer'), 0),
                stmtend =
                    ISNULL(n.c.value('@stmtend', 'integer'), -1)
            FROM #blocks AS b
            CROSS APPLY b.blocked_process_report.nodes('/blocked-process/process/executionStack/frame[not(@sqlhandle = "0x0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000")]') AS n(c)

            UNION ALL

            SELECT
                finding =
                    CONVERT(varchar(30), 'available plans for blocking'),
                b.currentdbname,
                b.currentdb,
                query_text =
                    CASE
                        WHEN n.c.exist('.[. is (../frame[last()])[1]]') = 1
                        THEN b.query_text.value('(processing-instruction())[1]', 'nvarchar(max)')
                    END,
                sql_handle =
                    CONVERT(varbinary(64), n.c.value('@sqlhandle', 'varchar(130)'), 1),
                stmtstart =
                    ISNULL(n.c.value('@stmtstart', 'integer'), 0),
                stmtend =
                    ISNULL(n.c.value('@stmtend', 'integer'), -1)
            FROM #blocks AS b
            CROSS APPLY b.blocked_process_report.nodes('/blocking-process/process/executionStack/frame[not(@sqlhandle = "0x0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000")]') AS n(c)
        ) AS b
        OPTION(RECOMPILE, MAXDOP 1);

        IF @debug = 1
        BEGIN
            RAISERROR('Inserting to #deadlocks', 0, 0) WITH NOWAIT;
        END;

        SELECT
            x.xml_deadlock_report,
            event_date = x.xml_deadlock_report.value('(event/@timestamp)[1]', 'datetime2'),
            victim_id = x.xml_deadlock_report.value('(//deadlock/victim-list/victimProcess/@id)[1]', 'nvarchar(256)'),
            deadlock_graph = x.xml_deadlock_report.query('/event/data/value/deadlock')
        INTO #deadlocks
        FROM #xml_deadlock_report AS x
        OPTION(RECOMPILE, MAXDOP 1);

        IF @debug = 1
        BEGIN
            SELECT TOP (100)
                table_name = '#deadlocks, top 100 rows',
                x.*
            FROM #deadlocks AS x;
        END;

        IF @debug = 1
        BEGIN
            RAISERROR('Inserting to #deadlocks_parsed', 0, 0) WITH NOWAIT;
        END;

        SELECT
            x.event_date,
            x.event_date_utc,
            x.id,
            x.victim_id,
            x.is_victim_process,
            /*
            The process element carries the name of the database it ran
            in (currentdbname), so use that. DB_NAME() of the id is a
            lookup at run time: once a database is dropped and its id
            reused, an old deadlock showed the new database's name. The
            lookup is only the fallback when the element has no name.
            */
            database_name =
                COALESCE
                (
                    x.current_database_name,
                    DB_NAME(x.database_id),
                    N'UNKNOWN'
                ),
            x.current_database_name,
            x.database_id,
            x.query_text_pre,
            x.priority,
            x.log_used,
            x.wait_time,
            x.transaction_name,
            x.last_tran_started,
            x.last_batch_started,
            x.last_batch_completed,
            x.lock_mode,
            x.status,
            x.transaction_count,
            x.client_app,
            x.host_name,
            x.login_name,
            x.isolation_level,
            client_option_1 =
                SUBSTRING
                (
                    CASE WHEN x.clientoption1 & 16 = 16 THEN ', ARITHIGNORE' ELSE '' END +
                    CASE WHEN x.clientoption1 & 64 = 64 THEN ', ARITHABORT' ELSE '' END +
                    CASE WHEN x.clientoption1 & 32768 = 32768 THEN ', NUMERIC_ROUNDABORT' ELSE '' END +
                    CASE WHEN x.clientoption1 & 131072 = 131072 THEN ', XACT_ABORT' ELSE '' END +
                    CASE WHEN x.clientoption1 & 2097152 = 2097152 THEN ', NOCOUNT' ELSE '' END +
                    CASE WHEN x.clientoption1 & 134217728 = 134217728 THEN ', QUOTED_IDENTIFIER' ELSE '' END +
                    CASE WHEN x.clientoption1 & 536870912 = 536870912 THEN ', ANSI_NULL_DFLT_ON' ELSE '' END +
                    CASE WHEN x.clientoption1 & 1073741824 = 1073741824 THEN ', ANSI_NULL_DFLT_OFF' ELSE '' END,
                    3,
                    500
                ),
            client_option_2 =
                SUBSTRING
                (
                    CASE WHEN x.clientoption2 & 2 = 2 THEN ', IMPLICIT_TRANSACTIONS' ELSE '' END +
                    CASE WHEN x.clientoption2 & 4 = 4 THEN ', CURSOR_CLOSE_ON_COMMIT' ELSE '' END +
                    CASE WHEN x.clientoption2 & 8 = 8 THEN ', ANSI_WARNINGS' ELSE '' END +
                    CASE WHEN x.clientoption2 & 16 = 16 THEN ', ANSI_PADDING' ELSE '' END +
                    CASE WHEN x.clientoption2 & 32 = 32 THEN ', ANSI_NULLS' ELSE '' END +
                    CASE WHEN x.clientoption2 & 8192 = 8192 THEN ', CONCAT_NULL_YIELDS_NULL' ELSE '' END,
                    3,
                    500
                ),
            x.deadlock_resources,
            x.deadlock_graph,
            x.process_xml
        INTO #deadlocks_parsed
        FROM
        (
            SELECT
                event_date =
                    CASE
                        WHEN @server_time_zone IS NULL
                        THEN
                            DATEADD
                            (
                                MINUTE,
                                DATEDIFF
                                (
                                    MINUTE,
                                    GETUTCDATE(),
                                    SYSDATETIME()
                                ),
                                d.event_date
                            )
                        ELSE
                            CONVERT
                            (
                                datetime2(7),
                                d.event_date AT TIME ZONE 'UTC' AT TIME ZONE @server_time_zone
                            )
                    END,
                d.victim_id,
                d.deadlock_graph,
                id = e.x.value('@id', 'sysname'),
                /* A deadlock can name more than one victim, so test the whole victim-list */
                is_victim_process = e.x.exist('.[@id = ../../victim-list/victimProcess/@id]'),
                event_date_utc = d.event_date,
                database_id = e.x.value('@currentdb', 'bigint'),
                current_database_name = e.x.value('@currentdbname', 'sysname'),
                priority = e.x.value('@priority', 'smallint'),
                log_used = e.x.value('@logused', 'bigint'),
                wait_time = e.x.value('@waittime', 'bigint'),
                transaction_name = e.x.value('@transactionname', 'sysname'),
                last_tran_started = e.x.value('@lasttranstarted', 'datetime2'),
                last_batch_started = e.x.value('@lastbatchstarted', 'datetime2'),
                last_batch_completed = e.x.value('@lastbatchcompleted', 'datetime2'),
                lock_mode = e.x.value('@lockMode', 'sysname'),
                status = e.x.value('@status', 'sysname'),
                transaction_count = e.x.value('@trancount', 'bigint'),
                client_app = e.x.value('@clientapp', 'nvarchar(1024)'),
                host_name = e.x.value('@hostname', 'sysname'),
                login_name = e.x.value('@loginname', 'sysname'),
                isolation_level = e.x.value('@isolationlevel', 'sysname'),
                clientoption1 = e.x.value('@clientoption1', 'bigint'),
                clientoption2 = e.x.value('@clientoption2', 'bigint'),
                query_text_pre = e.x.value('(inputbuf/text())[1]', 'nvarchar(max)'),
                process_xml = e.x.query(N'.'),
                deadlock_resources = d.xml_deadlock_report.query('//deadlock/resource-list')
            FROM #deadlocks AS d
            CROSS APPLY d.xml_deadlock_report.nodes('//deadlock/process-list/process') AS e(x)
            /* One process in the database keeps every process of the deadlock */
            WHERE @database_name IS NULL
            OR    d.deadlock_graph.exist('/deadlock/process-list/process[@currentdbname = sql:variable("@database_name") or @currentdb = sql:variable("@dbid")]') = 1
        ) AS x
        OPTION(RECOMPILE, MAXDOP 1);

        IF @debug = 1
        BEGIN
            RAISERROR('Adding query_text to #deadlocks_parsed', 0, 0) WITH NOWAIT;
        END;

        ALTER TABLE #deadlocks_parsed
        ADD query_text AS
           REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
           REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
           REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
               query_text_pre COLLATE Latin1_General_BIN2,
           NCHAR(31),N'?'),NCHAR(30),N'?'),NCHAR(29),N'?'),NCHAR(28),N'?'),NCHAR(27),N'?'),NCHAR(26),N'?'),NCHAR(25),N'?'),NCHAR(24),N'?'),NCHAR(23),N'?'),NCHAR(22),N'?'),
           NCHAR(21),N'?'),NCHAR(20),N'?'),NCHAR(19),N'?'),NCHAR(18),N'?'),NCHAR(17),N'?'),NCHAR(16),N'?'),NCHAR(15),N'?'),NCHAR(14),N'?'),NCHAR(12),N'?'),
           NCHAR(11),N'?'),NCHAR(8),N'?'),NCHAR(7),N'?'),NCHAR(6),N'?'),NCHAR(5),N'?'),NCHAR(4),N'?'),NCHAR(3),N'?'),NCHAR(2),N'?'),NCHAR(1),N'?'),NCHAR(0),N'?')
        PERSISTED;

        /* The deadlock result and the deadlock plans show the same text */
        ALTER TABLE #deadlocks_parsed
        ADD query_text_resolved nvarchar(max) NULL;

        /* The names of the procedures in the input buffers */
        INSERT
            #object_names WITH (TABLOCKX)
        (
            query_text
        )
        SELECT DISTINCT
            LEFT(x.query_text, 400)
        FROM #deadlocks_parsed AS x
        WHERE x.query_text
              LIKE CONVERT(nvarchar(1), 0x0a00, 0) + N'Proc |[Database Id = %' ESCAPE N'|'
        AND   NOT EXISTS
              (
                  SELECT
                      1/0
                  FROM #object_names AS n
                  WHERE n.query_text = LEFT(x.query_text, 400)
              )
        OPTION(RECOMPILE);

        IF ROWCOUNT_BIG() > 0
        BEGIN
            EXECUTE sys.sp_executesql
                @read_names;
        END;

        UPDATE
            dp
        SET
            dp.query_text_resolved =
                CASE
                    WHEN dp.query_text
                         LIKE CONVERT(nvarchar(1), 0x0a00, 0) + N'Proc |[Database Id = %' ESCAPE N'|'
                    THEN
                        /*
                        Either metadata function returns NULL for a dropped
                        or offline database or object. Keep the raw text then.
                        COALESCE, not ISNULL: ISNULL would cut it to 257
                        characters.
                        */
                        COALESCE
                        (
                            (
                                SELECT
                                    n.full_name
                                FROM #object_names AS n
                                WHERE n.query_text = dp.query_text
                            ),
                            dp.query_text
                        )
                    ELSE dp.query_text
                END
        FROM #deadlocks_parsed AS dp
        OPTION(RECOMPILE);

        IF @debug = 1
        BEGIN
            SELECT TOP (100)
                table_name = '#deadlocks_parsed, top 100 rows',
                x.*
            FROM #deadlocks_parsed AS x;
        END;

        IF @debug = 1
        BEGIN
            RAISERROR('Returning deadlocks', 0, 0) WITH NOWAIT;
        END;

        IF EXISTS
        (
            SELECT
                1/0
            FROM #deadlocks_parsed AS dp
        )
        BEGIN
            /* Build the query */
            SET @dsql = N'
                SELECT
                    ' + CASE
                            WHEN @log_to_table = 1
                            THEN N''
                            ELSE N'finding = ''xml deadlock report'','
                        END +
                  N'
                    dp.event_date,
                    ' + CASE
                            WHEN @log_to_table = 1
                            THEN N'dp.event_date_utc,'
                            ELSE N''
                        END + N'
                    is_victim =
                        CASE
                            WHEN dp.is_victim_process = 1
                            THEN 1
                            ELSE 0
                        END,
                    dp.database_name,
                    dp.current_database_name,
                    query_text =
                        (
                            SELECT
                                [processing-instruction(query)] =
                                    REPLACE(dp.query_text_resolved COLLATE Latin1_General_BIN2, N''?>'', N''? >'')
                            FOR XML
                                PATH(N''''),
                                TYPE
                        ),
                    dp.deadlock_resources,
                    dp.isolation_level,
                    dp.lock_mode,
                    dp.status,
                    dp.wait_time,
                    dp.log_used,
                    dp.transaction_name,
                    dp.transaction_count,
                    dp.client_option_1,
                    dp.client_option_2,
                    dp.last_tran_started,
                    dp.last_batch_started,
                    dp.last_batch_completed,
                    dp.client_app,
                    dp.host_name,
                    dp.login_name,
                    dp.priority,
                    dp.deadlock_graph
                FROM #deadlocks_parsed AS dp';

            /* Add the WHERE clause only for table logging */
            IF @log_to_table = 1
            BEGIN
                /* Get max event_date for deadlocks */
                SET @mdsql_execute =
                    REPLACE
                    (
                        REPLACE
                        (
                            REPLACE
                            (
                                @mdsql_template,
                                '{table_check_literal}',
                                REPLACE(@log_table_deadlocks, N'''', N'''''')
                            ),
                            '{table_check}',
                            @log_table_deadlocks
                        ),
                        '{date_column}',
                        'event_date'
                    );

                IF @debug = 1
                BEGIN
                    PRINT @mdsql_execute;
                END;

                EXECUTE sys.sp_executesql
                    @mdsql_execute,
                  N'@max_event_time_utc datetime2(7) OUTPUT,
                    @fallback_date_utc datetime2(7)',
                    @max_event_time_utc OUTPUT,
                    @fallback_date_utc;

                SET @dsql += N'
                WHERE dp.event_date_utc > @max_event_time_utc';
            END;

            /* Add the ORDER BY clause */
            SET @dsql += N'
                ORDER BY
                    dp.event_date,
                    is_victim
                OPTION(RECOMPILE);
            ';

            /* Handle table logging */
            IF @log_to_table = 1
            BEGIN
                SET @insert_sql = N'
                INSERT INTO
                    ' + @log_table_deadlocks + N'
                (
                    event_date,
                    event_time_utc,
                    is_victim,
                    database_name,
                    current_database_name,
                    query_text,
                    deadlock_resources,
                    isolation_level,
                    lock_mode,
                    status,
                    wait_time,
                    log_used,
                    transaction_name,
                    transaction_count,
                    client_option_1,
                    client_option_2,
                    last_tran_started,
                    last_batch_started,
                    last_batch_completed,
                    client_app,
                    host_name,
                    login_name,
                    priority,
                    deadlock_graph
                )' +
                    @dsql;

                IF @debug = 1
                BEGIN
                    PRINT @insert_sql;
                END;

                EXECUTE sys.sp_executesql
                    @insert_sql,
                  N'@max_event_time_utc datetime2(7)',
                    @max_event_time_utc;
            END;

            /* Execute the query for client results */
            IF @log_to_table = 0
            BEGIN
                IF @debug = 1
                BEGIN
                    PRINT @dsql;
                END;

                EXECUTE sys.sp_executesql
                    @dsql;
            END;
        END;
        ELSE
        BEGIN
            /*
            Client output only — same @log_to_table guard as the
            blocking twin above.
            */
            IF @log_to_table = 0
            BEGIN
                SELECT
                    finding = CASE
                        WHEN @what_to_check NOT IN ('all', 'locking')
                        THEN 'deadlocks skipped, @what_to_check set to ' + @what_to_check
                        WHEN @skip_locks = 1
                        THEN 'deadlocks skipped, @skip_locks set to 1'
                        WHEN @what_to_check IN ('all', 'locking')
                        THEN 'no deadlocks found between ' +
                             RTRIM(CONVERT(date, @start_date_local)) +
                             ' and ' +
                             RTRIM(CONVERT(date, @end_date_local)) + ISNULL(N' in database ' + @database_name, N'')
                        ELSE 'no deadlocks found!'
                    END;
            END;
        END;

        IF @debug = 1
        BEGIN
            RAISERROR('Inserting #available_plans (deadlocks)', 0, 0) WITH NOWAIT;
        END;

        INSERT
            #available_plans WITH (TABLOCKX)
        (
            finding,
            currentdbname,
            currentdb,
            query_text,
            sql_handle,
            stmtstart,
            stmtend
        )
        /*
        #deadlocks_parsed has one row per process per deadlock, so the
        same frame repeats. DISTINCT matches the blocking branch.
        */
        SELECT DISTINCT
            finding =
                'available plans for deadlocks',
            dp.database_name,
            dp.database_id,
            /* The input buffer is the text of the last frame only, as above */
            query_text =
                CASE
                    WHEN e.x.exist('.[. is (../frame[last()])[1]]') = 1
                    THEN dp.query_text_resolved
                END,
            sql_handle =
                CONVERT(varbinary(64), e.x.value('@sqlhandle', 'varchar(130)'), 1),
            /*
            The plan lookup joins on these offsets, so hard-coded zeros
            never matched a cached statement. Read them from the frame,
            with the same defaults as the blocking branch.
            */
            stmtstart =
                ISNULL(e.x.value('@stmtstart', 'integer'), 0),
            stmtend =
                ISNULL(e.x.value('@stmtend', 'integer'), -1)
        FROM #deadlocks_parsed AS dp
        CROSS APPLY dp.process_xml.nodes('//executionStack/frame[not(@sqlhandle = "0x0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000")]') AS e(x)
        OPTION(RECOMPILE);

        IF @debug = 1
        BEGIN
            SELECT TOP (100)
                table_name = '#available_plans, top 100 rows',
                x.*
            FROM #available_plans AS x;
        END;

        IF @debug = 1
        BEGIN
            RAISERROR('Inserting #dm_exec_query_stats_sh', 0, 0) WITH NOWAIT;
        END;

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
            deqs.total_rows,
            /*
            The sql_handle of an ad hoc or prepared statement (0x02) is a hash
            of its text, so every database that runs it has the same one.
            */
            database_id =
            (
                SELECT
                    CONVERT(integer, depa.value)
                FROM sys.dm_exec_plan_attributes(deqs.plan_handle) AS depa
                WHERE SUBSTRING(deqs.sql_handle, 1, 1) = 0x02
                AND   depa.attribute = N'dbid'
            )
        INTO #dm_exec_query_stats_sh
        FROM sys.dm_exec_query_stats AS deqs
        WHERE EXISTS
        (
            SELECT
                1/0
            FROM #available_plans AS ap
            WHERE ap.sql_handle = deqs.sql_handle
        )
        AND deqs.query_hash IS NOT NULL;

        IF @debug = 1
        BEGIN
            RAISERROR('Indexing #dm_exec_query_stats_sh', 0, 0) WITH NOWAIT;
        END;

        CREATE CLUSTERED INDEX
            deqs_sh
        ON #dm_exec_query_stats_sh
        (
            sql_handle,
            plan_handle
        );

        /*
        The plans of the process's database, or every plan when that database
        has none. An ad hoc plan's database is where the batch was compiled,
        not always where it ran.
        */
        INSERT
            #cached_plans WITH (TABLOCKX)
        (
            plan_handle,
            statement_start_offset,
            statement_end_offset
        )
        SELECT DISTINCT
            deqs.plan_handle,
            deqs.statement_start_offset,
            deqs.statement_end_offset
        FROM #available_plans AS ap
        CROSS APPLY
        (
            SELECT TOP (1) WITH TIES
                deqs.*
            FROM #dm_exec_query_stats_sh AS deqs
            WHERE deqs.sql_handle = ap.sql_handle
            AND   deqs.statement_start_offset = ap.stmtstart
            AND   deqs.statement_end_offset = ap.stmtend
            ORDER BY
                CASE
                    WHEN deqs.database_id IS NULL
                    OR   deqs.database_id = ap.currentdb
                    THEN 0
                    ELSE 1
                END
        ) AS deqs
        OPTION(RECOMPILE, MAXDOP 1);

        IF ROWCOUNT_BIG() > 0
        BEGIN
            EXECUTE sys.sp_executesql
                @read_plans;
        END;

        /* A plan nested more than 128 levels deep does not convert */
        UPDATE
            cp
        SET
            cp.query_plan =
                ISNULL
                (
                    TRY_CAST(cp.plan_text AS xml),
                    CONVERT(xml, N'<?query_plan the plan cannot be shown as XML, read it with sys.dm_exec_text_query_plan ?>')
                )
        FROM #cached_plans AS cp
        WHERE cp.plan_text IS NOT NULL
        OPTION(RECOMPILE, MAXDOP 1);

        IF @debug = 1
        BEGIN
            RAISERROR('Inserting #all_available_plans (deadlocks)', 0, 0) WITH NOWAIT;
        END;

        SELECT
            ap.finding,
            ap.currentdbname,
            /* Only ad hoc and prepared plans carry a database_id */
            plan_database_name =
                DB_NAME(ap.database_id),
            query_text =
                (
                    SELECT
                        [processing-instruction(query)] =
                            REPLACE(ISNULL(ap.query_text, ap.statement_text) COLLATE Latin1_General_BIN2, N'?>', N'? >')
                    FOR XML
                        PATH(N''),
                        TYPE
                ),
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
        INTO #all_available_plans
        FROM
        (
            SELECT
                ap.*,
                c.statement_start_offset,
                c.statement_end_offset,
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
                c.database_id,
                c.query_plan,
                c.statement_text,
                c.is_read
            FROM #available_plans AS ap
            OUTER APPLY
            (
                SELECT
                    deqs.*,
                    cp.query_plan,
                    cp.statement_text,
                    cp.is_read
                FROM
                (
                    /* The same plans as above */
                    SELECT TOP (1) WITH TIES
                        deqs.*
                    FROM #dm_exec_query_stats_sh AS deqs
                    WHERE deqs.sql_handle = ap.sql_handle
                    AND   deqs.statement_start_offset = ap.stmtstart
                    AND   deqs.statement_end_offset = ap.stmtend
                    ORDER BY
                        CASE
                            WHEN deqs.database_id IS NULL
                            OR   deqs.database_id = ap.currentdb
                            THEN 0
                            ELSE 1
                        END
                ) AS deqs
                JOIN #cached_plans AS cp
                  ON  cp.plan_handle = deqs.plan_handle
                  AND cp.statement_start_offset = deqs.statement_start_offset
                  AND cp.statement_end_offset = deqs.statement_end_offset
            ) AS c
        ) AS ap
        /* The row of a plan that is locked stays, without its plan */
        WHERE ap.query_plan IS NOT NULL
        OR    ap.is_read = 0
        ORDER BY
            ap.avg_worker_time_ms DESC
        OPTION(RECOMPILE, MAXDOP 1);

        /*
        The available-plans grids and their no-plans messages are client
        output with no logging counterpart, so the documented
        log-instead-of-return contract suppresses the lot when
        @log_to_table = 1.
        */
        IF @log_to_table = 0
        BEGIN
            SELECT
                @unread_plans = COUNT_BIG(*)
            FROM #cached_plans AS cp
            WHERE cp.is_read = 0;

            IF @unread_plans > 0
            BEGIN
                RAISERROR(N'%I64d query plan(s) could not be read and are left out: another session is changing the schema of a table that they use. Run this again when that is done.', 10, 1, @unread_plans) WITH NOWAIT;
            END;

            IF EXISTS
            (
                SELECT
                    1/0
                FROM #all_available_plans AS ap
                WHERE ap.finding = 'available plans for blocking'
            )
            BEGIN
                SELECT
                    aap.*
                FROM #all_available_plans AS aap
                WHERE aap.finding = 'available plans for blocking'
                ORDER BY
                    aap.avg_worker_time_ms DESC
                OPTION(RECOMPILE);
            END;
            ELSE
            BEGIN
                /* Only show this message if we found blocking but no plans */
                IF EXISTS
                (
                    SELECT
                        1/0
                    FROM #blocks AS b
                )
                BEGIN
                    SELECT
                        finding = 'no cached plans with execution statistics found for blocking queries';
                END;
            END;

            IF EXISTS
            (
                SELECT
                    1/0
                FROM #all_available_plans AS ap
                WHERE ap.finding = 'available plans for deadlocks'
            )
            BEGIN
                SELECT
                    aap.*
                FROM #all_available_plans AS aap
                WHERE aap.finding = 'available plans for deadlocks'
                ORDER BY
                    aap.avg_worker_time_ms DESC
                OPTION(RECOMPILE);
            END;
            ELSE
            BEGIN
                /* Only show this message if we found deadlocks but no plans */
                IF EXISTS
                (
                    SELECT
                        1/0
                    FROM #deadlocks_parsed AS dp
                )
                BEGIN
                    SELECT
                        finding = 'no cached plans with execution statistics found for deadlock queries';
                END;
            END;
        END;
    END; /*End locks*/
END; /*Final End*/
GO
