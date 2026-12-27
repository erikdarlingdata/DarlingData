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

██████╗ ██╗      ██████╗  ██████╗██╗  ██╗
██╔══██╗██║     ██╔═══██╗██╔════╝██║ ██╔╝
██████╔╝██║     ██║   ██║██║     █████╔╝
██╔══██╗██║     ██║   ██║██║     ██╔═██╗
██████╔╝███████╗╚██████╔╝╚██████╗██║  ██╗
╚═════╝ ╚══════╝ ╚═════╝  ╚═════╝╚═╝  ╚═╝

██╗   ██╗██╗███████╗██╗    ██╗███████╗██████╗
██║   ██║██║██╔════╝██║    ██║██╔════╝██╔══██╗
██║   ██║██║█████╗  ██║ █╗ ██║█████╗  ██████╔╝
╚██╗ ██╔╝██║██╔══╝  ██║███╗██║██╔══╝  ██╔══██╗
 ╚████╔╝ ██║███████╗╚███╔███╔╝███████╗██║  ██║
  ╚═══╝  ╚═╝╚══════╝ ╚══╝╚══╝ ╚══════╝╚═╝  ╚═╝

Copyright 2027 Darling Data, LLC
https://www.erikdarling.com/

For usage and licensing details, run:
EXECUTE sp_HumanEventsBlockViewer
    @help = 1;

For working through errors:
EXECUTE sp_HumanEventsBlockViewer
    @debug = 1;

For support, head over to GitHub:
https://code.erikdarling.com
*/

IF OBJECT_ID(N'dbo.sp_HumanEventsBlockViewer', N'P') IS NULL
   BEGIN
       EXECUTE (N'CREATE PROCEDURE dbo.sp_HumanEventsBlockViewer AS RETURN 138;');
   END;
GO

ALTER PROCEDURE
    dbo.sp_HumanEventsBlockViewer
(
    @session_name sysname = N'keeper_HumanEvents_blocking', /*Event session name*/
    @target_type sysname = NULL, /*ring_buffer, event_file, or table*/
    @start_date datetime2 = NULL, /*when to start looking for blocking*/
    @end_date datetime2 = NULL, /*when to stop looking for blocking*/
    @database_name sysname = NULL, /*target a specific database*/
    @object_name sysname = NULL, /*target a specific schema-prefixed table*/
    @target_database sysname = NULL, /*database containing the table with BPR data*/
    @target_schema sysname = NULL, /*schema of the table*/
    @target_table sysname = NULL, /*table name*/
    @target_column sysname = NULL, /*column containing XML data*/
    @timestamp_column sysname = NULL, /*column containing UTC timestamp (optional); see @help = 1 for details*/
    @log_to_table bit = 0, /*enable logging to permanent tables*/
    @log_database_name sysname = NULL, /*database to store logging tables*/
    @log_schema_name sysname = NULL, /*schema to store logging tables*/
    @log_table_name_prefix sysname = 'HumanEventsBlockViewer', /*prefix for all logging tables*/
    @log_retention_days integer = 30, /*Number of days to keep logs, 0 = keep indefinitely*/
    @max_blocking_events integer = 5000, /*maximum blocking events to analyze, 0 = unlimited*/
    @skip_execution_plans bit = 0, /*skip the execution plans result set and go straight to the rollup*/
    @help bit = 0, /*get help with this procedure*/
    @debug bit = 0, /*print dynamic sql and select temp table contents*/
    @version varchar(30) = NULL OUTPUT, /*check the version number*/
    @version_date datetime = NULL OUTPUT /*check the version date*/
)
WITH RECOMPILE
AS
BEGIN
SET STATISTICS XML OFF;
SET NOCOUNT ON;
/*A caller's SET ROWCOUNT would cut every internal insert. It comes back on exit.*/
SET ROWCOUNT 0;
SET XACT_ABORT OFF;
SET IMPLICIT_TRANSACTIONS OFF; /*a caller with it on would be left with an open transaction*/
SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

SELECT
    @version = '6.0',
    @version_date = '20270101';

IF @help = 1
BEGIN
    SELECT
        introduction =
            'hi, i''m sp_HumanEventsBlockViewer!' UNION ALL
    SELECT  'you can use me in conjunction with sp_HumanEvents to quickly parse the sqlserver.blocked_process_report event' UNION ALL
    SELECT  'EXECUTE sp_HumanEvents @event_type = N''blocking'', @keep_alive = 1;' UNION ALL
    SELECT  'it will also work with any other extended event session that captures blocking' UNION ALL
    SELECT  'just use the @session_name parameter to point me there' UNION ALL
    SELECT  'EXECUTE dbo.sp_HumanEventsBlockViewer @session_name = N''blocked_process_report'';' UNION ALL
    SELECT  'the system_health session also works, if you are okay with its lousy blocked process report' UNION ALL
    SELECT  'all scripts and documentation are available here: https://code.erikdarling.com' UNION ALL
    SELECT  'from your loving sql server consultant, erik darling: https://erikdarling.com';

    SELECT
        parameter_name =
            ap.name,
        data_type = t.name,
        description =
            CASE ap.name
                 WHEN N'@session_name' THEN 'name of the extended event session to pull from'
                 WHEN N'@target_type' THEN 'target type of the extended event session (ring_buffer, event_file) or ''table'' to read from a table; NULL detects it from the session'
                 WHEN N'@start_date' THEN 'filter by date, in server local time'
                 WHEN N'@end_date' THEN 'filter by date, in server local time; without @start_date, the 7 days before it'
                 WHEN N'@database_name' THEN 'filter by database name'
                 WHEN N'@object_name' THEN 'filter by schema.table name (ignored for the system_health session; keeps page and row locks whose table is not sure). needs metadata access (VIEW DEFINITION) in the databases with the blocking'
                 WHEN N'@target_database' THEN 'database containing the table with blocked process report data'
                 WHEN N'@target_schema' THEN 'schema of the table containing blocked process report data'
                 WHEN N'@target_table' THEN 'table containing blocked process report data'
                 WHEN N'@target_column' THEN 'column containing blocked process report XML'
                 WHEN N'@timestamp_column' THEN 'column containing UTC timestamp for filtering (optional). MUST be stored in UTC — @start_date and @end_date are shifted to UTC internally to match the XML @timestamp attribute, and the same UTC-shifted values are used for this column filter. A column in local time will be filtered against the wrong window.'
                 WHEN N'@log_to_table' THEN N'enable logging to permanent tables instead of returning results'
                 WHEN N'@log_database_name' THEN N'database to store logging tables'
                 WHEN N'@log_schema_name' THEN N'schema to store logging tables'
                 WHEN N'@log_table_name_prefix' THEN N'prefix for all logging tables'
                 WHEN N'@log_retention_days' THEN N'how many days of data to retain'
                 WHEN N'@max_blocking_events' THEN N'maximum blocking events to analyze, 0 = unlimited'
                 WHEN N'@skip_execution_plans' THEN N'skip gathering and returning the execution plans result set and jump straight to the findings rollup'
                 WHEN N'@help' THEN 'how you got here'
                 WHEN N'@debug' THEN 'dumps raw temp table contents'
                 WHEN N'@version' THEN 'OUTPUT; for support'
                 WHEN N'@version_date' THEN 'OUTPUT; for support'
            END,
        valid_inputs =
            CASE ap.name
                 WHEN N'@session_name' THEN 'extended event session name capturing sqlserver.blocked_process_report, system_health also works'
                 WHEN N'@target_type' THEN 'event_file or ring_buffer or table'
                 WHEN N'@start_date' THEN 'a reasonable date'
                 WHEN N'@end_date' THEN 'a reasonable date'
                 WHEN N'@database_name' THEN 'a database that exists on this server'
                 WHEN N'@object_name' THEN 'a schema-prefixed table name'
                 WHEN N'@target_database' THEN 'a database that exists on this server'
                 WHEN N'@target_schema' THEN 'a schema in the target database'
                 WHEN N'@target_table' THEN 'a table in the target schema'
                 WHEN N'@target_column' THEN 'an XML column containing blocked process report data'
                 WHEN N'@timestamp_column' THEN 'a datetime / datetime2 / datetimeoffset column storing UTC timestamps'
                 WHEN N'@log_to_table' THEN N'0 or 1'
                 WHEN N'@log_database_name' THEN N'any valid database name'
                 WHEN N'@log_schema_name' THEN N'any valid schema name'
                 WHEN N'@log_table_name_prefix' THEN N'any valid identifier'
                 WHEN N'@log_retention_days' THEN N'a positive integer, or 0 to keep logs indefinitely'
                 WHEN N'@max_blocking_events' THEN N'0 to 2147483647 (0 = unlimited)'
                 WHEN N'@skip_execution_plans' THEN N'0 or 1'
                 WHEN N'@help' THEN '0 or 1'
                 WHEN N'@debug' THEN '0 or 1'
                 WHEN N'@version' THEN 'none; OUTPUT'
                 WHEN N'@version_date' THEN 'none; OUTPUT'
            END,
        defaults =
            CASE ap.name
                 WHEN N'@session_name' THEN 'keeper_HumanEvents_blocking'
                 WHEN N'@target_type' THEN 'NULL'
                 WHEN N'@start_date' THEN 'NULL; will shortcut to last 7 days'
                 WHEN N'@end_date' THEN 'NULL'
                 WHEN N'@database_name' THEN 'NULL'
                 WHEN N'@object_name' THEN 'NULL'
                 WHEN N'@target_database' THEN 'NULL'
                 WHEN N'@target_schema' THEN 'NULL'
                 WHEN N'@target_table' THEN 'NULL'
                 WHEN N'@target_column' THEN 'NULL'
                 WHEN N'@timestamp_column' THEN 'NULL'
                 WHEN N'@log_to_table' THEN N'0'
                 WHEN N'@log_database_name' THEN N'NULL (current database)'
                 WHEN N'@log_schema_name' THEN N'NULL (dbo)'
                 WHEN N'@log_table_name_prefix' THEN N'HumanEventsBlockViewer'
                 WHEN N'@log_retention_days' THEN N'30'
                 WHEN N'@max_blocking_events' THEN N'5000'
                 WHEN N'@skip_execution_plans' THEN N'0'
                 WHEN N'@help' THEN '0'
                 WHEN N'@debug' THEN '0'
                 WHEN N'@version' THEN 'none; OUTPUT'
                 WHEN N'@version_date' THEN 'none; OUTPUT'
            END
    FROM sys.all_parameters AS ap
    JOIN sys.all_objects AS o
      ON ap.object_id = o.object_id
    JOIN sys.types AS t
      ON  ap.system_type_id = t.system_type_id
      AND ap.user_type_id = t.user_type_id
    WHERE o.name = N'sp_HumanEventsBlockViewer'
    ORDER BY
        ap.parameter_id
    OPTION(RECOMPILE);

    SELECT
        blocked_process_report_setup =
            N'check the messages tab for setup commands';

    IF DB_ID(N'rdsadmin') IS NOT NULL
    BEGIN
        RAISERROR('
Unless you want to use the lousy version in system_health, the blocked process report needs to be enabled.
On Amazon RDS, set blocked process threshold (s) to 5 in the DB parameter group. sp_configure is not allowed there.
RDS does not accept the file name in the script below. Use EXECUTE dbo.sp_HumanEvents @event_type = N''blocking'', @keep_alive = 1; or a file in D:\rdsdbdata\Log\ instead.', 0, 1) WITH NOWAIT;
    END;
    ELSE
    BEGIN
        RAISERROR('
Unless you want to use the lousy version in system_health, the blocked process report needs to be enabled:
EXECUTE sys.sp_configure ''show advanced options'', 1;
RECONFIGURE;
EXECUTE sys.sp_configure ''blocked process threshold'', 5; /* Seconds of blocking before a report is generated */
RECONFIGURE;', 0, 1) WITH NOWAIT;
    END;

    RAISERROR('
/*Create an extended event to log the blocked process report*/
/*
This won''t work in Azure SQLDB, you need to customize it to create:
 * ON DATABASE instead of ON SERVER
 * With a ring_buffer target
*/
CREATE EVENT SESSION
    blocked_process_report
ON SERVER
    ADD EVENT
        sqlserver.blocked_process_report
    ADD TARGET
        package0.event_file
    (
        SET filename = N''bpr''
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
    STATE = START; ', 0, 1) WITH NOWAIT;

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
Check if the blocked process report is on at all. A session can still hold
reports from when it was on, so a run that reads one goes on, and the check
after the read gives the setup message when there are none.
*/
DECLARE
    @threshold_is_off bit = 0,
    @threshold_message nvarchar(1000) =
        CASE
            WHEN DB_ID(N'rdsadmin') IS NOT NULL
            THEN N'Unless you want to use the lousy version in system_health, the blocked process report needs to be enabled.
On Amazon RDS, set blocked process threshold (s) to 5 in the DB parameter group. sp_configure is not allowed there.'
            ELSE N'Unless you want to use the lousy version in system_health, the blocked process report needs to be enabled:
EXECUTE sys.sp_configure ''show advanced options'', 1;
RECONFIGURE;
EXECUTE sys.sp_configure ''blocked process threshold'', 5; /* Seconds of blocking before a report is generated */
RECONFIGURE;'
        END;

IF EXISTS
(
    SELECT
        1/0
    FROM sys.configurations AS c
    WHERE c.name = N'blocked process threshold (s)'
    AND   CONVERT(integer, c.value_in_use) = 0
)
AND @session_name NOT LIKE N'system%health'
/*
Table-source mode reads blocked process report XML somebody already
captured into a table, so the server's CURRENT threshold setting has
no bearing on it. The exemption needs both @target_table and
@target_column, because both are required to pass the table validation
further down.
*/
AND (@target_table IS NULL OR @target_column IS NULL)
BEGIN
    SET @threshold_is_off = 1;

    /*A logging run is set up to collect new reports, and there are none*/
    IF @log_to_table = 1
    BEGIN
        RAISERROR(@threshold_message, 11, 0) WITH NOWAIT;
        RETURN;
    END;
END;

/*Check if the blocked process report is well-configured*/
IF EXISTS
(
    SELECT
        1/0
    FROM sys.configurations AS c
    WHERE c.name = N'blocked process threshold (s)'
    AND   CONVERT(integer, c.value_in_use) <> 5
)
AND @session_name NOT LIKE N'system%health'
/* Same table-mode exemption as the check above. */
AND (@target_table IS NULL OR @target_column IS NULL)
AND @threshold_is_off = 0
BEGIN
    IF DB_ID(N'rdsadmin') IS NOT NULL
    BEGIN
        RAISERROR(N'For best results, set up the blocked process report.
On Amazon RDS, set blocked process threshold (s) to 5 in the DB parameter group. sp_configure is not allowed there.',
        10, 0) WITH NOWAIT;
    END;
    ELSE
    BEGIN
        RAISERROR(N'For best results, set up the blocked process report like this:
EXECUTE sys.sp_configure ''show advanced options'', 1;
RECONFIGURE;
EXECUTE sys.sp_configure ''blocked process threshold'', 5; /* Seconds of blocking before a report is generated */
RECONFIGURE;',
        10, 0) WITH NOWAIT;
    END;
END;

/*Set some variables for better decision-making later*/
IF @debug = 1
BEGIN
    RAISERROR('Declaring variables', 0, 1) WITH NOWAIT;
END;
DECLARE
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
    @product_version integer =
        CONVERT
        (
            integer,
            PARSENAME
            (
                CONVERT(sysname, SERVERPROPERTY('ProductVersion')),
                4
            )
        ),
    @server_time_zone sysname = NULL,
    @file_sql nvarchar(max) = N'',
    @file_time_filter nvarchar(max) = N'',
    @resolve_sql nvarchar(max),
    @resolve_database_id integer,
    @resolve_file_id integer,
    @resolve_page_id bigint,
    @resolve_object_id integer,
    @key_resolution_dbs CURSOR,
    @page_resolution_dbs CURSOR,
    @page_resolution_pages CURSOR,
    @azure_msg nchar(1),
    @session_id integer,
    @target_session_id integer,
    @file_name nvarchar(4000),
    @file_name_like nvarchar(4000),
    @is_system_health bit = 0,
    @is_system_health_msg nchar(1),
    @ring_buffer_truncated bit = 0,
    @ring_buffer_data nvarchar(max),
    @ring_event xml,
    @ring_event_start bigint,
    @ring_event_next bigint,
    @ring_event_count bigint = 0,
    @ring_events_removed bigint = 0,
    @ring_events_dropped bigint = 0,
    @ring_oldest_event datetime2(7),
    @ring_oldest_event_msg nvarchar(30),
    @ring_events_missing bit = 0,
    @events_skipped integer = 0,
    @reports_skipped integer = 0,
    @target_found bit = 0,
    @reports_left_out integer,
    @missing_permission nvarchar(200),
    @lock_timeout_changed bit = 0,
    @plan_sql nvarchar(max) = N'',
    @plan_cache_check bigint,
    @inputbuf_bom nvarchar(1) =
        CONVERT(nvarchar(1), 0x0a00, 0),
    @start_date_original datetime2 = @start_date,
    @end_date_original datetime2 = @end_date,
    @validation_sql nvarchar(max),
    /*
    Set by the table-source validation batch. A RETURN inside dynamic
    SQL exits only that batch — the caller keeps running — so the batch
    reports failure through this OUTPUT flag and the procedure checks
    it right after the EXECUTE. A return code will not work here:
    RETURN <value> is not allowed in an sp_executesql batch.
    */
    @validation_failed bit = 0,
    @extract_sql nvarchar(max),
    /*
    Log to table stuff. The table-name holder carries a fully-qualified,
    QUOTENAME'd three-part name — up to 258 characters per part plus two
    dots — so sysname silently truncated long-but-legal names and the
    CREATE TABLE failed on the mangled remainder.
    */
    @log_table_blocking nvarchar(776),
    @cleanup_date datetime2(7),
    @check_sql nvarchar(max) = N'',
    @create_sql nvarchar(max) = N'',
    @insert_sql nvarchar(max) = N'',
    @mdsql_execute nvarchar(max) = N'',
    @log_database_schema nvarchar(1024),
    @max_event_time datetime2(7),
    @dsql nvarchar(max) = N'',
    @mdsql nvarchar(max) = N'',
    @actual_start_date datetime2(7),
    @actual_end_date datetime2(7),
    @actual_event_count bigint,
    @reports_read bigint;

/*
Get the server's time zone name, so a local time is converted to UTC and
back with the UTC offset in effect on that date, not today's offset.
Without it, a July date read in winter was off by the daylight saving
hour, and a window across a daylight saving change had the wrong length
(#1003).

CURRENT_TIMEZONE_ID() exists only on SQL Server 2022 and later, Azure SQL
Database and Azure SQL Managed Instance, so it is called in dynamic SQL:
in static code the procedure would not compile on older versions. Older
versions read the name from the registry. When there is no name,
@server_time_zone stays NULL and local times use the current UTC
difference.
*/
IF
(
    @product_version >= 16
 OR @azure = 1
 OR CONVERT(integer, SERVERPROPERTY('EngineEdition')) = 8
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
ELSE
BEGIN
    /*
    Before SQL Server 2022 the name comes from the Windows registry. The read
    finds nothing on Linux, and fails for a login that may not run xp_regread.
    Both are fine: @server_time_zone then stays NULL.
    */
    DECLARE
        @registry_time_zone nvarchar(256),
        @no_daylight_saving integer;

    BEGIN TRY
        EXECUTE sys.sp_executesql
            N'
        EXECUTE master.dbo.xp_regread
            N''HKEY_LOCAL_MACHINE'',
            N''SYSTEM\CurrentControlSet\Control\TimeZoneInformation'',
            N''TimeZoneKeyName'',
            @registry_time_zone OUTPUT,
            N''no_output'';

        EXECUTE master.dbo.xp_regread
            N''HKEY_LOCAL_MACHINE'',
            N''SYSTEM\CurrentControlSet\Control\TimeZoneInformation'',
            N''DynamicDaylightTimeDisabled'',
            @no_daylight_saving OUTPUT,
            N''no_output'';
            ',
            N'@registry_time_zone nvarchar(256) OUTPUT,
              @no_daylight_saving integer OUTPUT',
            @registry_time_zone OUTPUT,
            @no_daylight_saving OUTPUT;
    END TRY
    BEGIN CATCH
        SELECT
            @registry_time_zone = NULL;
    END CATCH;

    /*
    The value can end with NCHAR(0), so the name is what comes before it. It is
    used only when AT TIME ZONE accepts it and its UTC offset now is the server's.
    With daylight saving off in Windows, today's offset is right for every date.
    */
    SELECT
        @server_time_zone = tzi.name
    FROM sys.time_zone_info AS tzi
    WHERE tzi.name =
          LEFT
          (
              @registry_time_zone,
              CHARINDEX
              (
                  NCHAR(0) COLLATE Latin1_General_BIN2,
                  @registry_time_zone + NCHAR(0) COLLATE Latin1_General_BIN2
              ) - 1
          )
    AND   DATEPART(TZOFFSET, SYSUTCDATETIME() AT TIME ZONE 'UTC' AT TIME ZONE tzi.name) =
          DATEPART(TZOFFSET, SYSDATETIMEOFFSET())
    AND   ISNULL(@no_daylight_saving, 0) = 0;
END;

/*Use some sane defaults for input parameters*/
IF @debug = 1
BEGIN
    RAISERROR('Setting variables', 0, 1) WITH NOWAIT;
END;

/*With only @end_date given, look at the 7 days before it*/
IF  @start_date IS NULL
AND @end_date IS NOT NULL
BEGIN
    SELECT
        @start_date =
            DATEADD(DAY, -7, @end_date);
END;

/*
Without the time zone, a date the caller gave can be an hour off. Say so once,
and only when it can matter: the date is in the past, the event existed, and a time zone with the server's offset now
has another offset on that date.
*/
IF  @server_time_zone IS NULL
AND ISNULL(@no_daylight_saving, 0) = 0
AND EXISTS
(
    SELECT
        1/0
    FROM
    (
        SELECT
            local_date =
                CONVERT(datetime2(7), @start_date)

        UNION ALL

        SELECT
            local_date =
                CONVERT(datetime2(7), @end_date)
    ) AS gd
    CROSS JOIN sys.time_zone_info AS tzi
    WHERE tzi.current_utc_offset = DATENAME(TZOFFSET, SYSDATETIMEOFFSET())
    AND   DATEPART
          (
              TZOFFSET,
              CASE
                  WHEN gd.local_date >= '20120101'
                  AND  gd.local_date < SYSDATETIME()
                  THEN gd.local_date
                  ELSE NULL
              END AT TIME ZONE tzi.name
          ) <> DATEPART(TZOFFSET, SYSDATETIMEOFFSET())
)
BEGIN
    RAISERROR('The time zone of the server is not known, so today''s UTC offset is used for @start_date and @end_date, and for the times in the results. On the other side of a daylight saving change they can be an hour off. These parameters take no UTC offset, so start an hour earlier and end an hour later to miss nothing.', 10, 1) WITH NOWAIT;
END;

/*
The dates the caller gives are local server time, and the extended events
timestamps are UTC, so the window is moved to UTC here. With the server's
time zone known, AT TIME ZONE gives each local date the offset in effect
on that date, then it is switched to +00:00. It is converted to datetime2
first: AT TIME ZONE on a datetimeoffset would treat it as a UTC time. A
local time skipped by a daylight saving change moves forward, and a
repeated local time takes the offset from before the change. Without the
time zone, it is moved by the current UTC difference, as before (#1003).
*/
SELECT
    @start_date =
        CASE
            WHEN @start_date IS NULL
            AND  @server_time_zone IS NOT NULL
            THEN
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
                                DAY,
                                -7,
                                SYSDATETIME()
                            )
                        ) AT TIME ZONE @server_time_zone,
                        N'+00:00'
                    )
                )
            WHEN @start_date IS NULL
            THEN
                DATEADD
                (
                    MINUTE,
                    DATEDIFF
                    (
                        MINUTE,
                        SYSDATETIME(),
                        GETUTCDATE()
                    ),
                    DATEADD
                        (
                            DAY,
                            -7,
                            SYSDATETIME()
                        )
                )
            WHEN @server_time_zone IS NOT NULL
            THEN
                CONVERT
                (
                    datetime2(7),
                    SWITCHOFFSET
                    (
                        CONVERT
                        (
                            datetime2(7),
                            @start_date
                        ) AT TIME ZONE @server_time_zone,
                        N'+00:00'
                    )
                )
            ELSE
                DATEADD
                (
                    MINUTE,
                    DATEDIFF
                    (
                        MINUTE,
                        SYSDATETIME(),
                        GETUTCDATE()
                    ),
                    @start_date
                )
        END,
    @end_date =
        CASE
            WHEN @end_date IS NULL
            AND  @server_time_zone IS NOT NULL
            THEN
                CONVERT
                (
                    datetime2(7),
                    SWITCHOFFSET
                    (
                        CONVERT
                        (
                            datetime2(7),
                            SYSDATETIME()
                        ) AT TIME ZONE @server_time_zone,
                        N'+00:00'
                    )
                )
            WHEN @end_date IS NULL
            THEN
                DATEADD
                (
                    MINUTE,
                    DATEDIFF
                    (
                        MINUTE,
                        SYSDATETIME(),
                        GETUTCDATE()
                    ),
                    SYSDATETIME()
                )
            WHEN @server_time_zone IS NOT NULL
            THEN
                CONVERT
                (
                    datetime2(7),
                    SWITCHOFFSET
                    (
                        CONVERT
                        (
                            datetime2(7),
                            @end_date
                        ) AT TIME ZONE @server_time_zone,
                        N'+00:00'
                    )
                )
            ELSE
                DATEADD
                (
                    MINUTE,
                    DATEDIFF
                    (
                        MINUTE,
                        SYSDATETIME(),
                        GETUTCDATE()
                    ),
                    @end_date
                )
        END,
    @is_system_health =
        CASE
            WHEN @session_name LIKE N'system%health'
            THEN 1
            ELSE 0
        END,
    /*
    {table_check_literal} carries the same name as {table_check}, but
    lands inside a quoted string where an apostrophe in a legal
    identifier is fatal unless doubled — so the literal position gets
    the quote-doubled value at the substitution site and the FROM keeps
    the raw bracketed name.

    The @fallback_date parameter covers the first (empty-table) logging
    run: it is the start of the requested window, in UTC like the
    watermark it stands in for.

    The watermark is the newest event_time_utc already logged. It used
    to be MAX(event_time), a local time worked out with the UTC offset
    in force on the day the run happened, so around a daylight saving
    change the watermark was an hour off: an hour of events was skipped
    in the autumn and logged twice in the spring. Rows logged before
    event_time_utc existed have it NULL; for those the UTC time comes
    from the event XML in the row, and only a row without it has its
    local time converted back with today's offset.
    CASE and not ISNULL, so that the XML is only read where it is
    needed: ISNULL reads it for every row of the table.
    */
    @mdsql = N'
IF OBJECT_ID(''{table_check_literal}'', ''U'') IS NOT NULL
BEGIN
    SELECT
        @max_event_time =
            ISNULL
            (
                MAX
                (
                    CASE
                        WHEN event_time_utc IS NOT NULL
                        THEN event_time_utc
                        ELSE
                            ISNULL
                            (
                                blocked_process_report_xml.value(''(/event/@timestamp)[1]'', ''datetime2''),
                                DATEADD
                                (
                                    MINUTE,
                                    DATEDIFF
                                    (
                                        MINUTE,
                                        SYSDATETIME(),
                                        GETUTCDATE()
                                    ),
                                    event_time
                                )
                            )
                    END
                ),
                @fallback_date
            )
    FROM {table_check};
END;';

IF @start_date >= @end_date
BEGIN
    RAISERROR(N'@start_date must be before @end_date. Without @end_date, @start_date must be in the past.', 11, 1) WITH NOWAIT;
    RETURN;
END;

/*
Normalize @target_type: trim first, so trailing spaces are not turned
into underscores, then convert inner spaces. The parameter comment and
help used to spell these "ring buffer" and "file", and those values
matched no branch below, so the run read nothing and reported 0 total events without an
error. Accept those spellings and reject anything else. NULL stays NULL
and is auto-detected further down.
*/
SELECT
    @target_type =
        CASE LOWER(REPLACE(LTRIM(RTRIM(@target_type)), N' ', N'_'))
            WHEN N'file'
            THEN N'event_file'
            WHEN N'ringbuffer'
            THEN N'ring_buffer'
            ELSE LOWER(REPLACE(LTRIM(RTRIM(@target_type)), N' ', N'_'))
        END;

IF @target_type NOT IN
   (
       N'event_file',
       N'ring_buffer',
       N'table'
   )
BEGIN
    RAISERROR(N'@target_type must be event_file, ring_buffer, or table (or NULL to detect it from the session). You passed: %s', 11, 1, @target_type) WITH NOWAIT;
    RETURN;
END;

/*
A misspelled @database_name used to return an empty report with no hint
why. It is a warning, not an error: reports keep the name of a database
that has since been dropped, and filtering on that name is legitimate.
*/
IF  @database_name IS NOT NULL
AND DB_ID(@database_name) IS NULL
BEGIN
    RAISERROR(N'Warning: there is no database named %s on this server. Only blocked process reports recorded under that name (for example, from a database that was dropped) will match.', 10, 1, @database_name) WITH NOWAIT;
END;

/*
Findings hold plain schema.object names, so take the brackets off a two-part
name. A name with a dot inside a part is left as given.
*/
IF  @object_name LIKE N'%[[]%'
AND PARSENAME(@object_name, 3) IS NULL
AND PARSENAME(@object_name, 2) NOT LIKE N'%.%'
AND PARSENAME(@object_name, 1) NOT LIKE N'%.%'
BEGIN
    SELECT
        @object_name =
            PARSENAME(@object_name, 2) + N'.' + PARSENAME(@object_name, 1);
END;

IF  @object_name NOT LIKE N'%.%'
AND @object_name NOT LIKE N'Unresolved%'
AND @object_name NOT LIKE N'Database: %'
AND @session_name NOT LIKE N'system%health'
BEGIN
    RAISERROR(N'Warning: @object_name needs a schema, like dbo.%s, so nothing will match it.', 10, 1, @object_name) WITH NOWAIT;
END;

IF @debug = 1
AND @is_system_health = 0
BEGIN
    RAISERROR('We are not using system_health', 0, 1) WITH NOWAIT;
END;

IF @is_system_health = 1
BEGIN
    RAISERROR('For best results, consider not using system_health as your target. Re-run with @help = 1 for guidance.', 0, 1) WITH NOWAIT;
END

/*
Note: I do not allow logging to a table from system_health, because the set of columns
and available data is too incomplete, and I don't want to juggle multiple
table definitions.

Logging to a table is only allowed from a blocked_process_report Extended Event,
but it can either be ring buffer or file target. I don't care about that.
*/
IF @is_system_health = 1
AND
(
  LOWER(@target_type) = N'table'
  OR @log_to_table = 1
)
BEGIN
    RAISERROR('Logging system_health to a table is not supported.
Either pick a different session or change both
@target_type to be ''event_file'' or ''ring_buffer''
and @log_to_table to be 0.', 11, 0) WITH NOWAIT;
    RETURN;
END

/*
The system_health path reads its own, thinner report and does not apply
@object_name. Say so, rather than return an unfiltered result for a
filter the caller asked for.
*/
IF  @is_system_health = 1
AND @object_name IS NOT NULL
BEGIN
    RAISERROR('@object_name is ignored for the system_health session, so the results are not filtered by it.', 0, 1) WITH NOWAIT;
END;

SELECT
    @azure_msg =
        CONVERT(nchar(1), @azure),
    @is_system_health_msg =
        CONVERT(nchar(1), @is_system_health);

/*
Change this here in case someone leave it NULL.
Either table parameter promotes to table mode, so a call that names only
one of them fails the table validation below. Requiring both here meant
a lone @target_table or @target_column was ignored without a word and
the XE session was read instead.
*/
IF  ISNULL(@target_database, DB_NAME()) IS NOT NULL
AND ISNULL(@target_schema, N'dbo') IS NOT NULL
AND
(
     @target_table IS NOT NULL
  OR @target_column IS NOT NULL
)
AND @is_system_health = 0
BEGIN
    SET @target_type = N'table';
END;

/* Check for table input early and validate */
IF LOWER(@target_type) = N'table'
BEGIN
    IF @debug = 1
    BEGIN
        RAISERROR('Table source detected, validating parameters', 0, 1) WITH NOWAIT;
    END;

    IF @target_database IS NULL
    BEGIN
        SET @target_database = DB_NAME();
    END;

    IF @target_schema IS NULL
    BEGIN
        SET @target_schema = N'dbo'
    END;

    /* Parameter validation  */
    IF @target_table IS NULL
    OR @target_column IS NULL
    BEGIN
        RAISERROR(N'
        When @target_type is ''table'', you must specify @target_table and @target_column.
        When @target_database or @target_schema is NULL, they default to DB_NAME() and dbo.
        ',
        11, 1) WITH NOWAIT;
        RETURN;
    END;

    /* Check if target database exists */
    IF NOT EXISTS
    (
        SELECT
            1/0
        FROM sys.databases AS d
        WHERE d.name = @target_database
    )
    BEGIN
        RAISERROR(N'The specified @target_database ''%s'' does not exist.', 11, 1, @target_database) WITH NOWAIT;
        RETURN;
    END;

    /* Use dynamic SQL to validate schema, table, and column existence */
    SET @validation_sql = N'
    /*Validate schema exists*/
    IF NOT EXISTS
    (
        SELECT
            1/0
        FROM ' + QUOTENAME(@target_database) + N'.sys.schemas AS s
        WHERE s.name = @schema
    )
    BEGIN
        RAISERROR(N''The specified @target_schema %s does not exist in @database %s'', 11, 1, @schema, @database) WITH NOWAIT;
        SET @validation_failed = 1;
        RETURN;
    END;

    /*Validate table exists*/
    IF NOT EXISTS
    (
        SELECT
            1/0
        FROM ' + QUOTENAME(@target_database) + N'.sys.tables AS t
        JOIN ' + QUOTENAME(@target_database) + N'.sys.schemas AS s
          ON t.schema_id = s.schema_id
        WHERE t.name = @table
        AND   s.name = @schema
    )
    BEGIN
        RAISERROR(N''The specified @target_table %s does not exist in @schema %s in database %s'', 11, 1, @table, @schema, @database) WITH NOWAIT;
        SET @validation_failed = 1;
        RETURN;
    END;

    /*Validate column name exists*/
    IF NOT EXISTS
    (
        SELECT
            1/0
        FROM ' + QUOTENAME(@target_database) + N'.sys.columns AS c
        JOIN ' + QUOTENAME(@target_database) + N'.sys.tables AS t
          ON c.object_id = t.object_id
        JOIN ' + QUOTENAME(@target_database) + N'.sys.schemas AS s
          ON t.schema_id = s.schema_id
        WHERE c.name = @column
        AND   t.name = @table
        AND   s.name = @schema
    )
    BEGIN
        RAISERROR(N''The specified @target_column %s does not exist in table %s.%s in database %s'', 11, 1, @column, @schema, @table, @database) WITH NOWAIT;
        SET @validation_failed = 1;
        RETURN;
    END;

    /* Validate column is XML type */
    IF NOT EXISTS
    (
        SELECT
            1/0
        FROM ' + QUOTENAME(@target_database) + N'.sys.columns AS c
        JOIN ' + QUOTENAME(@target_database) + N'.sys.types AS ty
          ON c.user_type_id = ty.user_type_id
        JOIN ' + QUOTENAME(@target_database) + N'.sys.tables AS t
          ON c.object_id = t.object_id
        JOIN ' + QUOTENAME(@target_database) + N'.sys.schemas AS s
          ON t.schema_id = s.schema_id
        WHERE c.name = @column
        AND   t.name = @table
        AND   s.name = @schema
        AND   ty.name = ''xml''
    )
    BEGIN
        RAISERROR(N''The specified @target_column %s must be of XML data type.'', 11, 1, @column) WITH NOWAIT;
        SET @validation_failed = 1;
        RETURN;
    END;
    ';

    /* Validate timestamp_column if specified */
    IF @timestamp_column IS NOT NULL
    BEGIN
        SET @validation_sql = @validation_sql + N'
    IF NOT EXISTS
    (
        SELECT
            1/0
        FROM ' + QUOTENAME(@target_database) + N'.sys.columns AS c
        JOIN ' + QUOTENAME(@target_database) + N'.sys.tables AS t
          ON c.object_id = t.object_id
        JOIN ' + QUOTENAME(@target_database) + N'.sys.schemas AS s
          ON t.schema_id = s.schema_id
        WHERE c.name = @timestamp_column
        AND   t.name = @table
        AND   s.name = @schema
    )
    BEGIN
        RAISERROR(N''The specified @timestamp_column %s does not exist in table %s.%s in database %s'', 11, 1, @timestamp_column, @schema, @table, @database) WITH NOWAIT;
        SET @validation_failed = 1;
        RETURN;
    END;

    /* Validate timestamp column is date-ish type */
    IF NOT EXISTS
    (
        SELECT
            1/0
        FROM ' + QUOTENAME(@target_database) + N'.sys.columns AS c
        JOIN ' + QUOTENAME(@target_database) + N'.sys.types AS ty
          ON c.system_type_id = ty.user_type_id
        JOIN ' + QUOTENAME(@target_database) + N'.sys.tables AS t
          ON c.object_id = t.object_id
        JOIN ' + QUOTENAME(@target_database) + N'.sys.schemas AS s
          ON t.schema_id = s.schema_id
        WHERE c.name = @timestamp_column
        AND   t.name = @table
        AND   s.name = @schema
        AND   ty.name IN (N''datetime'', N''datetime2'', N''datetimeoffset'', N''smalldatetime'')
    )
    BEGIN
        RAISERROR(N''The specified @timestamp_column %s must be of datetime, datetime2, datetimeoffset, or smalldatetime data type.'', 11, 1, @timestamp_column) WITH NOWAIT;
        SET @validation_failed = 1;
        RETURN;
    END;';
    END;

    IF @debug = 1
    BEGIN
        PRINT @validation_sql;
    END;

    EXECUTE sys.sp_executesql
        @validation_sql,
        N'
        @database sysname,
        @schema sysname,
        @table sysname,
        @column sysname,
        @timestamp_column sysname,
        @validation_failed bit OUTPUT
        ',
        @target_database,
        @target_schema,
        @target_table,
        @target_column,
        @timestamp_column,
        @validation_failed OUTPUT;

    IF @validation_failed = 1
    BEGIN
        RETURN;
    END;
END;

/* Validate logging parameters */
IF @log_to_table = 1
BEGIN
    SELECT
        /* Default database name to current database if not specified */
        @log_database_name = ISNULL(@log_database_name, DB_NAME()),
        /* Default schema name to dbo if not specified */
        @log_schema_name = ISNULL(@log_schema_name, N'dbo'),
        /* An explicit NULL prefix walks past the length guard and QUOTENAME(NULL) silently no-ops every logging statement */
        @log_table_name_prefix = ISNULL(@log_table_name_prefix, N'HumanEventsBlockViewer'),
        @log_retention_days =
            CASE
                WHEN @log_retention_days < 0
                THEN ABS(@log_retention_days)
                ELSE @log_retention_days
            END;

    /*
    QUOTENAME returns NULL for any input over 128 characters, and a NULL
    table name turns every logging statement below into a silent no-op:
    no table, no rows, no error. The one suffix appended to the prefix,
    _BlockedProcessReport, is 21 characters, so the prefix gets 107.
    */
    /* DATALENGTH, not LEN: LEN ignores trailing spaces, which still
       count toward the 128-character identifier limit inside QUOTENAME. */
    IF DATALENGTH(@log_table_name_prefix) > 214
    BEGIN
        RAISERROR(N'@log_table_name_prefix is limited to 107 characters, so the table name suffix (_BlockedProcessReport) still fits in an identifier. Shorten it and run me again.', 11, 1) WITH NOWAIT;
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
        RAISERROR(N'The specified logging database %s does not exist. Fix @log_database_name and run me again.', 11, 1, @log_database_name) WITH NOWAIT;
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
        @log_table_blocking =
            @log_database_schema +
            QUOTENAME(@log_table_name_prefix + N'_BlockedProcessReport');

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
                        N''_BlockedProcessReport'',
                        N'',id,collection_time,blocked_process_report,event_time,database_name,currentdbname,'' +
                        N''contentious_object,activity,blocking_tree,spid,ecid,query_text,wait_time_ms,'' +
                        N''status,isolation_level,lock_mode,resource_owner_type,transaction_count,'' +
                        N''transaction_name,last_transaction_started,last_transaction_completed,client_option_1,'' +
                        N''client_option_2,wait_resource,priority,log_used,client_app,host_name,login_name,'' +
                        N''transaction_id,blocked_process_report_xml,''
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
        RAISERROR(N'%s%s does not have the columns of a sp_HumanEventsBlockViewer log table, so nothing was changed or logged. Rename that table, or use another @log_table_name_prefix or @log_schema_name.', 11, 1, @log_database_schema, @not_a_log_table) WITH NOWAIT;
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

    SET @create_sql = CONVERT(nvarchar(max), N'') + N'
        IF NOT EXISTS
        (
            SELECT
                1/0
            FROM ' + QUOTENAME(@log_database_name) + N'.sys.tables AS t
            JOIN ' + QUOTENAME(@log_database_name) + N'.sys.schemas AS s
              ON t.schema_id = s.schema_id
            WHERE t.name = @table_name + N''_BlockedProcessReport''
            AND   s.name = @schema_name
        )
        BEGIN
            CREATE TABLE ' + @log_table_blocking + N'
            (
                id bigint IDENTITY,
                collection_time datetime2(7) NOT NULL DEFAULT SYSDATETIME(),
                blocked_process_report varchar(22) NOT NULL,
                event_time datetime2(7) NULL,
                database_name sysname NULL,
                currentdbname sysname NULL,
                contentious_object nvarchar(4000) NULL,
                activity varchar(8) NULL,
                blocking_tree varchar(8000) NULL,
                spid integer NULL,
                ecid integer NULL,
                query_text xml NULL,
                wait_time_ms bigint NULL,
                status nvarchar(10) NULL,
                isolation_level nvarchar(50) NULL,
                lock_mode nvarchar(10) NULL,
                resource_owner_type nvarchar(256) NULL,
                transaction_count integer NULL,
                transaction_name nvarchar(1024) NULL,
                last_transaction_started datetime2(7) NULL,
                last_transaction_completed datetime2(7) NULL,
                client_option_1 varchar(261) NULL,
                client_option_2 varchar(307) NULL,
                wait_resource nvarchar(1024) NULL,
                priority integer NULL,
                log_used bigint NULL,
                client_app nvarchar(256) NULL,
                host_name nvarchar(256) NULL,
                login_name nvarchar(256) NULL,
                transaction_id bigint NULL,
                blocked_process_report_xml xml NULL,
                event_time_utc datetime2(7) NULL,
                PRIMARY KEY CLUSTERED (collection_time, id)
            );
            /*
            The REPLACE doubles any single quote in the bracketed name:
            this embed sits inside a string literal, where an apostrophe
            in a legal identifier otherwise ends the literal early and
            the whole batch fails to compile.
            */
            IF @debug = 1 BEGIN RAISERROR(''Created table %s for blocked process report logging.'', 0, 1, ''' + REPLACE(@log_table_blocking, N'''', N'''''') + N''') WITH NOWAIT; END;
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
    Log tables created before event_time_utc existed get the column
    added. Their old rows keep it NULL, and the watermark read below
    falls back to the old local event_time for those.
    */
    SET @create_sql = N'
        IF NOT EXISTS
        (
            SELECT
                1/0
            FROM ' + QUOTENAME(@log_database_name) + N'.sys.columns AS c
            JOIN ' + QUOTENAME(@log_database_name) + N'.sys.tables AS t
              ON t.object_id = c.object_id
            JOIN ' + QUOTENAME(@log_database_name) + N'.sys.schemas AS s
              ON s.schema_id = t.schema_id
            WHERE t.name = @table_name + N''_BlockedProcessReport''
            AND   s.name = @schema_name
            AND   c.name = N''event_time_utc''
        )
        BEGIN
            ALTER TABLE ' + @log_table_blocking + N' ADD event_time_utc datetime2(7) NULL;
            IF @debug = 1 BEGIN RAISERROR(''Added event_time_utc column to %s for blocked process report logging.'', 0, 1, ''' + REPLACE(@log_table_blocking, N'''', N'''''') + N''') WITH NOWAIT; END;
        END';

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

        SET @cleanup_date =
            DATEADD
            (
                DAY,
                -@log_retention_days,
                SYSDATETIME()
            );

        /*
        Blocking older than the retention period is not read again: the
        cleanup below can empty the table, and the run would then start
        from the default seven days and log the expired reports again.
        @start_date is UTC here.
        */
        IF @start_date < DATEADD(DAY, -@log_retention_days, SYSUTCDATETIME())
        BEGIN
            SET @start_date = DATEADD(DAY, -@log_retention_days, SYSUTCDATETIME());
        END;

        /* Clean up each log table */
        SET @dsql = N'
        DELETE FROM ' + @log_table_blocking + '
        WHERE collection_time < @cleanup_date;';

        IF @debug = 1 BEGIN PRINT @dsql; END;

        EXECUTE sys.sp_executesql
            @dsql,
          N'@cleanup_date datetime2(7)',
            @cleanup_date;

        IF @debug = 1
        BEGIN
            RAISERROR('Log cleanup complete', 0, 1) WITH NOWAIT;
        END;
    END;
END;

/*Temp tables for staging results*/
IF @debug = 1
BEGIN
    RAISERROR('Creating temp tables', 0, 1) WITH NOWAIT;
END;
CREATE TABLE
    #x
(
    id integer IDENTITY NOT NULL,
    x xml
);

CREATE TABLE
    #blocking_xml
(
    /* pairs the blocked row of a report with its blocking row */
    event_id integer IDENTITY NOT NULL,
    human_events_xml xml
);

CREATE TABLE
    #block_findings
(
    id integer IDENTITY PRIMARY KEY CLUSTERED,
    check_id integer NOT NULL,
    database_name sysname NULL,
    object_name nvarchar(1000) NULL,
    finding_group nvarchar(100) NULL,
    finding nvarchar(4000) NULL,
    sort_order bigint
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

CREATE TABLE
    #sp_server_diagnostics_component_result
(
    sp_server_diagnostics_component_result xml
);

/*
Reading a plan waits behind a schema modification lock on a table in it. So
read the plans one at a time, each one once, and lose only the locked ones.
The first time-out takes one second, the next ones 0.1 seconds, and after 20
a locked plan is skipped at once: about three seconds in total. The lock
time-out ends with the dynamic batch, so the caller's comes back.
*/
SET @plan_sql = N'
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

        /* the database decides which plans of a statement are shown */
        UPDATE
            qp
        SET
            qp.dbid = CONVERT(integer, pa.value)
        FROM #query_plans AS qp
        CROSS APPLY sys.dm_exec_plan_attributes(@plan_handle) AS pa
        WHERE qp.plan_handle = @plan_handle
        AND   qp.statement_start_offset = @start_offset
        AND   qp.statement_end_offset = @end_offset
        AND   pa.attribute = N''dbid'';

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

IF LOWER(@target_type) = N'table'
BEGIN
    GOTO TableMode;
END;

/*Look to see if the session exists and is running*/
IF @debug = 1
BEGIN
    RAISERROR('Checking if the session exists', 0, 1) WITH NOWAIT;
END;
IF @azure = 0
BEGIN
    IF NOT EXISTS
    (
        SELECT
            1/0
        FROM sys.server_event_sessions AS ses
        JOIN sys.dm_xe_sessions AS dxs
          ON dxs.name = ses.name
        WHERE ses.name = @session_name
        AND   dxs.create_time IS NOT NULL
    )
    BEGIN
        IF ISNULL(HAS_PERMS_BY_NAME(NULL, NULL, N'VIEW SERVER STATE'), 0) = 0
        AND ISNULL(HAS_PERMS_BY_NAME(NULL, NULL, N'VIEW SERVER PERFORMANCE STATE'), 0) = 0
        BEGIN
            SELECT
                @missing_permission =
                    CASE
                        WHEN @product_version >= 16
                        THEN N'VIEW SERVER PERFORMANCE STATE'
                        ELSE N'VIEW SERVER STATE'
                    END;
        END;

        IF @missing_permission IS NOT NULL
        BEGIN
            RAISERROR(N'You do not have the %s permission, so the session %s is not visible to you.', 11, 1, @missing_permission, @session_name) WITH NOWAIT;
        END;
        ELSE
        BEGIN
            RAISERROR('A session with the name %s does not exist or is not currently active.', 11, 1, @session_name) WITH NOWAIT;

            IF @threshold_is_off = 1
            BEGIN
                RAISERROR(@threshold_message, 11, 0) WITH NOWAIT;
            END;
        END;

        RETURN;
    END;
END;

IF @azure = 1
BEGIN
    IF NOT EXISTS
    (
        SELECT
            1/0
        FROM sys.database_event_sessions AS ses
        JOIN sys.dm_xe_database_sessions AS dxs
          ON dxs.name = ses.name
        WHERE ses.name = @session_name
        AND   dxs.create_time IS NOT NULL
    )
    BEGIN
        IF ISNULL(HAS_PERMS_BY_NAME(QUOTENAME(DB_NAME()), N'DATABASE', N'VIEW DATABASE STATE'), 0) = 0
        BEGIN
            SELECT
                @missing_permission = N'VIEW DATABASE STATE';
        END;

        IF @missing_permission IS NOT NULL
        BEGIN
            RAISERROR(N'You do not have the %s permission, so the session %s is not visible to you.', 11, 1, @missing_permission, @session_name) WITH NOWAIT;
        END;
        ELSE
        BEGIN
            RAISERROR('A session with the name %s does not exist or is not currently active.', 11, 1, @session_name) WITH NOWAIT;

            IF @threshold_is_off = 1
            BEGIN
                RAISERROR(@threshold_message, 11, 0) WITH NOWAIT;
            END;
        END;

        RETURN;
    END;
END;

/*Figure out if we have a file or ring buffer target*/
IF @debug = 1
BEGIN
    RAISERROR('What kind of target does %s have?', 0, 1, @session_name) WITH NOWAIT;
END;
/*
Auto-detect @target_type when not supplied. When a session has both
targets attached, ORDER BY t.target_name picks 'event_file' over
'ring_buffer' alphabetically — this is DELIBERATE. event_file is the
more reliable target (ring_buffer has a finite in-memory window and
drops older events under pressure), so a blocking report built from
the file target has a better chance of covering the full window the
caller asked for. Don't "fix" the ORDER BY to ring_buffer unless you
want faster but less complete reads.

Only those two target types can be read. A session that also has an
event_counter, histogram, or pair_matching target used to have that one
sorted ahead of ring_buffer and picked, which no read branch below
handles, so the run read nothing and said nothing. Those targets are
left out of the pick, so a session with ring_buffer and a counter
reads the ring_buffer.
*/
IF @target_type IS NULL
BEGIN
    IF @azure = 0
    BEGIN
        SELECT TOP (1)
            @target_type =
                t.target_name
        FROM sys.dm_xe_sessions AS s
        JOIN sys.dm_xe_session_targets AS t
          ON s.address = t.event_session_address
        WHERE s.name = @session_name
        AND   t.target_name IN (N'event_file', N'ring_buffer')
        ORDER BY
            t.target_name
        OPTION(RECOMPILE);
    END;

    IF @azure = 1
    BEGIN
        SELECT TOP (1)
            @target_type =
                t.target_name
        FROM sys.dm_xe_database_sessions AS s
        JOIN sys.dm_xe_database_session_targets AS t
          ON s.address = t.event_session_address
        WHERE s.name = @session_name
        AND   t.target_name IN (N'event_file', N'ring_buffer')
        ORDER BY
            t.target_name
        OPTION(RECOMPILE);
    END;

    IF  @is_system_health = 1
    AND @target_type IS NOT NULL
    BEGIN
        RAISERROR('No @target_type specified, using the %s target for system_health.', 0, 1, @target_type) WITH NOWAIT;
    END;
END;

/*
A session without the target would read nothing and look like a server
without blocking. The two checks are separate statements: the database
scoped views do not exist on a box.
*/
IF @azure = 0
BEGIN
    IF EXISTS
    (
        SELECT
            1/0
        FROM sys.dm_xe_sessions AS s
        JOIN sys.dm_xe_session_targets AS t
          ON s.address = t.event_session_address
        WHERE s.name = @session_name
        AND   t.target_name = @target_type
    )
    BEGIN
        SELECT
            @target_found = 1;
    END;
END;

IF @azure = 1
BEGIN
    IF EXISTS
    (
        SELECT
            1/0
        FROM sys.dm_xe_database_sessions AS s
        JOIN sys.dm_xe_database_session_targets AS t
          ON s.address = t.event_session_address
        WHERE s.name = @session_name
        AND   t.target_name = @target_type
    )
    BEGIN
        SELECT
            @target_found = 1;
    END;
END;

IF @target_found = 0
BEGIN
    IF @target_type IS NULL
    BEGIN
        RAISERROR(N'The session %s has no ring_buffer or event_file target, so there is nothing to read.', 11, 1, @session_name) WITH NOWAIT;
    END;
    ELSE
    BEGIN
        RAISERROR(N'The session %s has no %s target. Leave @target_type NULL to use the target it has.', 11, 1, @session_name, @target_type) WITH NOWAIT;
    END;

    RETURN;
END;

/*
Dump whatever we got into a temp table
Note that system_health hits this branch if we use the ring_buffer target.
*/
IF  LOWER(@target_type) = N'ring_buffer'
BEGIN
    IF @azure = 0
    BEGIN
        IF @debug = 1
        BEGIN
            RAISERROR('Azure: %s', 0, 1, @azure_msg) WITH NOWAIT;
            RAISERROR('Inserting to #x for target type: %s and system health: %s', 0, 1, @target_type, @is_system_health_msg) WITH NOWAIT;
        END;

        SELECT
            @ring_buffer_data = t.target_data
        FROM sys.dm_xe_session_targets AS t
        JOIN sys.dm_xe_sessions AS s
          ON s.address = t.event_session_address
        WHERE s.name = @session_name
        AND   t.target_name = N'ring_buffer'
        OPTION(RECOMPILE);
    END;

    IF @azure = 1
    BEGIN
        IF @debug = 1
        BEGIN
            RAISERROR('Azure: %s', 0, 1, @azure_msg) WITH NOWAIT;
            RAISERROR('Inserting to #x for target type: %s and system health: %s', 0, 1, @target_type, @is_system_health_msg) WITH NOWAIT;
        END;

        SELECT
            @ring_buffer_data = t.target_data
        FROM sys.dm_xe_database_session_targets AS t
        JOIN sys.dm_xe_database_sessions AS s
          ON s.address = t.event_session_address
        WHERE s.name = @session_name
        AND   t.target_name = N'ring_buffer'
        OPTION(RECOMPILE);
    END;

    /*No RECOMPILE hint: it converts the XML once more to compile the plan*/
    INSERT
        #x WITH(TABLOCKX)
    (
        x
    )
    SELECT
        x = TRY_CAST(@ring_buffer_data AS xml);

    /*
    One event that is not valid XML for SQL Server, like a plan with more than
    128 levels, makes the whole buffer NULL. Then convert the events one by one.
    Each gets its own RingBufferTarget element, so the reads below work on
    both forms. The first row holds the attributes of the target.
    */
    IF  @ring_buffer_data IS NOT NULL
    AND EXISTS
    (
        SELECT
            1/0
        FROM #x AS x
        WHERE x.x IS NULL
    )
    BEGIN
        TRUNCATE TABLE #x;

        INSERT
            #x WITH(TABLOCKX)
        (
            x
        )
        SELECT
            x =
                TRY_CAST
                (
                    LEFT(@ring_buffer_data, CHARINDEX(N'>', @ring_buffer_data)) +
                    N'</RingBufferTarget>'
                    AS xml
                );

        SELECT
            @ring_event_start =
                CHARINDEX(N'<event name="', @ring_buffer_data COLLATE Latin1_General_BIN2);

        WHILE @ring_event_start > 0
        BEGIN
            SELECT
                @ring_event_next =
                    CHARINDEX(N'<event name="', @ring_buffer_data COLLATE Latin1_General_BIN2, @ring_event_start + 1);

            SELECT
                @ring_event =
                    TRY_CAST
                    (
                        N'<RingBufferTarget>' +
                        SUBSTRING
                        (
                            @ring_buffer_data,
                            @ring_event_start,
                            CASE
                                WHEN @ring_event_next > 0
                                THEN @ring_event_next
                                ELSE CHARINDEX(N'</RingBufferTarget>', @ring_buffer_data COLLATE Latin1_General_BIN2, @ring_event_start)
                            END - @ring_event_start
                        ) +
                        N'</RingBufferTarget>'
                        AS xml
                    );

            IF @ring_event IS NOT NULL
            BEGIN
                INSERT
                    #x
                (
                    x
                )
                VALUES
                (
                    @ring_event
                );
            END;
            ELSE
            BEGIN
                SELECT
                    @events_skipped += 1,
                    @reports_skipped +=
                        CASE
                            WHEN SUBSTRING(@ring_buffer_data, @ring_event_start, 100) LIKE
                                 CASE
                                     WHEN @is_system_health = 1
                                     THEN N'<event name="sp[_]server[_]diagnostics[_]component[_]result"%'
                                     ELSE N'<event name="blocked[_]process[_]report"%'
                                 END
                            THEN 1
                            ELSE 0
                        END;
            END;

            SELECT
                @ring_event_start = @ring_event_next;
        END;
    END;

    SELECT
        @ring_buffer_data = NULL;
END;

/*
SQL Server returns about 4 MB of ring buffer XML at most, oldest events
first, and marks the rest as cut with truncated="1".
*/
IF  LOWER(@target_type) = N'ring_buffer'
AND EXISTS
(
    SELECT
        1/0
    FROM #x AS x
    WHERE x.x.exist('/RingBufferTarget[@truncated = "1"]') = 1
)
BEGIN
    SELECT
        @ring_buffer_truncated = 1;

    RAISERROR(N'Warning: the ring buffer XML for session %s was truncated, so the newest events are missing and counts and totals are not complete. Use an event_file target.', 10, 1, @session_name) WITH NOWAIT;
END;

/*
A full ring buffer removes its oldest events to make room, and does not count
them as dropped. That only matters when the window starts before the oldest
event that is left. A logging run compares with the newest logged report
instead, once that is known.
*/
IF LOWER(@target_type) = N'ring_buffer'
BEGIN
    SELECT
        @ring_event_count =
            x.x.value('(/RingBufferTarget/@eventCount)[1]', 'bigint'),
        @ring_events_dropped =
            ISNULL(x.x.value('(/RingBufferTarget/@droppedCount)[1]', 'bigint'), 0),
        @ring_events_removed =
            x.x.value('(/RingBufferTarget/@totalEventsProcessed)[1]', 'bigint')
    FROM #x AS x
    WHERE x.x.exist('/RingBufferTarget/@eventCount') = 1
    OPTION(RECOMPILE);

    /*The events are in order, so the first one in each row is enough*/
    SELECT
        @ring_oldest_event =
            MIN(x.x.value('(/RingBufferTarget/event/@timestamp)[1]', 'datetime2(7)'))
    FROM #x AS x
    WHERE x.x.exist('/RingBufferTarget/event/@timestamp') = 1
    OPTION(RECOMPILE);

    SELECT
        @ring_events_removed =
            @ring_events_removed - @ring_event_count - @ring_events_dropped,
        @ring_oldest_event_msg =
            CONVERT(nvarchar(30), CONVERT(datetime2(0), @ring_oldest_event), 126);

    IF  @ring_events_removed > 0
    AND @ring_oldest_event > @start_date
    AND @log_to_table = 0
    BEGIN
        SELECT
            @ring_events_missing = 1;

        RAISERROR(N'Warning: the ring buffer of session %s was full and removed %I64d older events. Any blocking from before %s UTC is missing. Use a larger ring buffer or an event_file target.', 10, 1, @session_name, @ring_events_removed, @ring_oldest_event_msg) WITH NOWAIT;
    END;

    IF @ring_events_dropped > 0
    BEGIN
        RAISERROR(N'Warning: the ring buffer of session %s dropped %I64d events since it started, so blocking may be missing. Use a larger ring buffer or an event_file target.', 10, 1, @session_name, @ring_events_dropped) WITH NOWAIT;
    END;
END;

/*
Event files are filtered by time while they are read, before the conversion
to XML. SQL Server 2016 has no timestamp_utc column, so the reads that use it
are dynamic SQL, and 2016 only has the date filter on the XML. Up to SQL
Server 2022 the column finds no rows unless it is converted to datetimeoffset.
The same rule as sp_HealthParser. @start_date and @end_date are UTC here.
*/
IF EXISTS
(
    SELECT
        1/0
    FROM sys.all_columns AS ac
    WHERE ac.object_id = OBJECT_ID(N'sys.fn_xe_file_target_read_file')
    AND   ac.name = N'timestamp_utc'
)
BEGIN
    SELECT
        @file_time_filter =
            CASE
                WHEN @product_version > 16
                OR   CONVERT(integer, SERVERPROPERTY('EngineEdition')) = 8
                THEN N'
    AND   fx.timestamp_utc >= CONVERT(datetimeoffset(7), @start_date)
    AND   fx.timestamp_utc <  CONVERT(datetimeoffset(7), @end_date)'
                ELSE N'
    AND   CONVERT(datetimeoffset(7), fx.timestamp_utc) >= CONVERT(datetimeoffset(7), @start_date)
    AND   CONVERT(datetimeoffset(7), fx.timestamp_utc) <  CONVERT(datetimeoffset(7), @end_date)'
            END;
END;

IF  LOWER(@target_type) = N'event_file'
AND @is_system_health = 0
BEGIN
    IF @azure = 0
    BEGIN
        IF @debug = 1
        BEGIN
            RAISERROR('Azure: %s', 0, 1, @azure_msg) WITH NOWAIT;
            RAISERROR('Inserting to #x for target type: %s and system health: %s', 0, 1, @target_type, @is_system_health_msg) WITH NOWAIT;
        END;

        SELECT
            @session_id =
                t.event_session_id,
            @target_session_id =
                t.target_id
        FROM sys.server_event_session_targets t
        JOIN sys.server_event_sessions s
          ON s.event_session_id = t.event_session_id
        WHERE t.name = @target_type
        AND   s.name = @session_name
        OPTION(RECOMPILE);

        SELECT
            @file_name =
                CASE
                    WHEN f.file_name LIKE N'%.xel'
                    THEN LEFT(f.file_name, LEN(f.file_name) - 4)
                    ELSE f.file_name
                END
        FROM
        (
            SELECT
                file_name =
                    CONVERT
                    (
                        nvarchar(4000),
                        f.value
                    )
            FROM sys.server_event_session_fields AS f
            WHERE f.event_session_id = @session_id
            AND   f.object_id = @target_session_id
            AND   f.name = N'filename'
        ) AS f
        OPTION(RECOMPILE);
    END;

    IF @azure = 1
    BEGIN
        IF @debug = 1
        BEGIN
            RAISERROR('Azure: %s', 0, 1, @azure_msg) WITH NOWAIT;
            RAISERROR('Inserting to #x for target type: %s and system health: %s', 0, 1, @target_type, @is_system_health_msg) WITH NOWAIT;
        END;

        SELECT
            @session_id =
                t.event_session_id,
            @target_session_id =
                t.target_id
        FROM sys.database_event_session_targets AS t
        JOIN sys.database_event_sessions AS s
          ON s.event_session_id = t.event_session_id
        WHERE t.name = @target_type
        AND   s.name = @session_name
        OPTION(RECOMPILE);

        SELECT
            @file_name =
                CASE
                    WHEN f.file_name LIKE N'%.xel'
                    THEN LEFT(f.file_name, LEN(f.file_name) - 4)
                    ELSE f.file_name
                END
        FROM
        (
            SELECT
                file_name =
                    CONVERT
                    (
                        nvarchar(4000),
                        f.value
                    )
            FROM sys.database_event_session_fields AS f
            WHERE f.event_session_id = @session_id
            AND   f.object_id = @target_session_id
            AND   f.name = N'filename'
        ) AS f
        OPTION(RECOMPILE);
    END;

    /*
    Extended Events adds _0_<number>.xel to the file name in the target
    definition. Matching on that keeps a session from reading the files
    of one whose name merely starts the same. The NOT LIKE on the read
    below drops a name that itself starts with _0_, which the wildcard
    would still match. Azure Blob Storage takes no wildcard: there the
    path is a prefix, and every blob that starts with it is read.
    */
    SELECT
        @file_name_like =
            RIGHT
            (
                @file_name,
                CHARINDEX(N'\', REVERSE(REPLACE(@file_name, N'/', N'\')) + N'\') - 1
            ),
        @file_name =
            @file_name +
            CASE
                WHEN LOWER(@file_name) LIKE N'https://%'
                THEN N'_0_'
                ELSE N'_0_*.xel'
            END;

    SELECT
        @file_name_like =
            REPLACE(REPLACE(REPLACE(@file_name_like, N'[', N'[[]'), N'%', N'[%]'), N'_', N'[_]');

    IF @debug = 1
    BEGIN
        RAISERROR('Azure: %s', 0, 1, @azure_msg) WITH NOWAIT;
        RAISERROR('Inserting to #x for target type: %s and system health: %s', 0, 1, @target_type, @is_system_health_msg) WITH NOWAIT;
        RAISERROR('File name: %s', 0, 1, @file_name) WITH NOWAIT;
    END;

    SELECT
        @file_sql = N'
    INSERT
        #x WITH(TABLOCKX)
    (
        x
    )
    SELECT
        x = TRY_CAST(fx.event_data AS xml)
    FROM sys.fn_xe_file_target_read_file
         (
             @file_name,
             NULL,
             NULL,
             NULL
         ) AS fx
    WHERE fx.object_name = N''blocked_process_report''
    AND   fx.file_name NOT LIKE N''%'' + @file_name_like + N''[_]0[_]%[^0-9]%.xel''' +
        @file_time_filter + N'
    OPTION(RECOMPILE);';

    IF @debug = 1 BEGIN PRINT @file_sql; END;

    EXECUTE sys.sp_executesql
        @file_sql,
      N'@file_name nvarchar(4000),
        @file_name_like nvarchar(4000),
        @start_date datetime2(7),
        @end_date datetime2(7)',
        @file_name,
        @file_name_like,
        @start_date,
        @end_date;

    /*Only blocked process reports are read here*/
    SELECT
        @events_skipped = COUNT_BIG(*),
        @reports_skipped = COUNT_BIG(*)
    FROM #x AS x
    WHERE x.x IS NULL
    OPTION(RECOMPILE);
END;

IF @events_skipped > 0
BEGIN
    RAISERROR(N'Warning: %d events of session %s could not be converted to XML and were skipped. Blocked process reports among them, missing from the results: %d. Read the target of the session to see them.', 10, 1, @events_skipped, @session_name, @reports_skipped) WITH NOWAIT;
END;

IF  LOWER(@target_type) = N'ring_buffer'
AND @is_system_health = 0
BEGIN
    IF @debug = 1
    BEGIN
        RAISERROR('Inserting to #blocking_xml for target type: %s and system health: %s', 0, 1, @target_type, @is_system_health_msg) WITH NOWAIT;
    END;

    INSERT
        #blocking_xml
    WITH
        (TABLOCKX)
    (
        human_events_xml
    )
    SELECT
        human_events_xml
    FROM
    (
        SELECT TOP (CASE WHEN @max_blocking_events > 0 THEN @max_blocking_events ELSE 2147483647 END)
            human_events_xml = e.x.query('.'),
            event_timestamp = e.x.value('@timestamp', 'datetime2')
        FROM #x AS x
        CROSS APPLY x.x.nodes('/RingBufferTarget/event') AS e(x)
        WHERE e.x.exist('@name[ .= "blocked_process_report"]') = 1
        AND   e.x.exist('@timestamp[. >= sql:variable("@start_date") and .< sql:variable("@end_date")]') = 1
        ORDER BY
            event_timestamp DESC
    ) AS most_recent
    OPTION(RECOMPILE);
END;

IF  LOWER(@target_type) = N'event_file'
AND @is_system_health = 0
BEGIN
    IF @debug = 1
    BEGIN
        RAISERROR('Inserting to #blocking_xml for target type: %s and system health: %s', 0, 1, @target_type, @is_system_health_msg) WITH NOWAIT;
    END;

    INSERT
        #blocking_xml
    WITH
        (TABLOCKX)
    (
        human_events_xml
    )
    /*
    Each row of #x is one event here. The sort only carries the id, and the
    XML is joined back: a sort that carries the XML asks for gigabytes.
    */
    SELECT
        human_events_xml = x.x
    FROM
    (
        SELECT TOP (CASE WHEN @max_blocking_events > 0 THEN @max_blocking_events ELSE 2147483647 END)
            x.id,
            event_timestamp = x.x.value('(/event/@timestamp)[1]', 'datetime2')
        FROM #x AS x
        WHERE x.x.exist('/event/@timestamp[. >= sql:variable("@start_date") and .< sql:variable("@end_date")]') = 1
        ORDER BY
            event_timestamp DESC
    ) AS most_recent
    JOIN #x AS x
      ON x.id = most_recent.id
    OPTION(RECOMPILE);
END;

/*The threshold is 0: say so, and stop when there are no old reports to show*/
IF @threshold_is_off = 1
BEGIN
    IF EXISTS
    (
        SELECT
            1/0
        FROM #blocking_xml AS bx
    )
    BEGIN
        RAISERROR(N'The blocked process threshold is 0, so no new blocked process reports are made. These are the reports that the session %s still has. Run again with @help = 1 to see how to turn the threshold on.', 10, 1, @session_name) WITH NOWAIT;
    END;
    ELSE
    BEGIN
        RAISERROR(N'The session %s has no blocked process reports in this time range. Use an earlier @start_date to look for older ones.', 10, 1, @session_name) WITH NOWAIT;
        RAISERROR(@threshold_message, 11, 0) WITH NOWAIT;
        RETURN;
    END;
END;

/*
This section is special for the well-hidden and much less comprehensive blocked
process report stored in the system health extended event session.

We disallow many features here.
See where @is_system_health was declared for details.
That is also where we error out if somebody tries to use an unsupported feature.
*/
IF  @is_system_health = 1
BEGIN
    IF @debug = 1
    BEGIN
        RAISERROR('Inserting to #sp_server_diagnostics_component_result for target type: %s and system health: %s', 0, 1, @target_type, @is_system_health_msg) WITH NOWAIT;
    END;

    IF LOWER(@target_type) = N'ring_buffer'
    BEGIN
        INSERT
            #sp_server_diagnostics_component_result
        WITH
            (TABLOCKX)
        (
            sp_server_diagnostics_component_result
        )
        SELECT
            sp_server_diagnostics_component_result = e.x.query('.')
        FROM #x AS xml
        CROSS APPLY xml.x.nodes('/RingBufferTarget/event') AS e(x)
        WHERE e.x.exist('@name[ .= "sp_server_diagnostics_component_result"]') = 1
        AND   e.x.exist('data[@name="data"]/value/queryProcessing/blockingTasks/blocked-process-report') = 1
        AND   e.x.exist('@timestamp[. >= sql:variable("@start_date") and .< sql:variable("@end_date")]') = 1
        OPTION(RECOMPILE);
    END
    ELSE
    BEGIN
        SELECT
            @file_sql = N'
INSERT
    #sp_server_diagnostics_component_result
WITH
    (TABLOCKX)
(
    sp_server_diagnostics_component_result
)
SELECT
    xml.sp_server_diagnostics_component_result
FROM
(
    SELECT
        sp_server_diagnostics_component_result =
            TRY_CAST(fx.event_data AS xml)
    FROM sys.fn_xe_file_target_read_file(N''system_health*.xel'', NULL, NULL, NULL) AS fx
    WHERE fx.object_name = N''sp_server_diagnostics_component_result''' +
            @file_time_filter + N'
) AS xml
CROSS APPLY xml.sp_server_diagnostics_component_result.nodes(''/event'') AS e(x)
WHERE e.x.exist(''//data[@name="data"]/value/queryProcessing/blockingTasks/blocked-process-report'') = 1
AND   e.x.exist(''@timestamp[. >= sql:variable("@start_date") and .< sql:variable("@end_date")]'') = 1
OPTION(RECOMPILE);';

        IF @debug = 1 BEGIN PRINT @file_sql; END;

        EXECUTE sys.sp_executesql
            @file_sql,
          N'@start_date datetime2(7),
            @end_date datetime2(7)',
            @start_date,
            @end_date;
    END;

    IF @debug = 1
    BEGIN
        SELECT
            table_name = '#sp_server_diagnostics_component_result',
            ssdcr.*
        FROM #sp_server_diagnostics_component_result AS ssdcr
        OPTION(RECOMPILE);

        RAISERROR('Inserting to #blocking_xml_sh', 0, 1) WITH NOWAIT;
    END;

    /*
    system_health also reports a task that waits on nobody. Keep a report when
    another spid is the blocker, or when the blocker is empty and the wait is
    for a lock. The same rule as sp_HealthParser.
    */
    SELECT
        event_timestamp = w.x.value('(//@timestamp)[1]', 'datetime2'),
        report_count = w.x.value('count(data[@name="data"]/value/queryProcessing/blockingTasks/blocked-process-report)', 'integer'),
        human_events_xml =
            w.x.query
            ('
                for $r in data[@name="data"]/value/queryProcessing/blockingTasks/blocked-process-report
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
    INTO #blocking_reports_sh
    FROM #sp_server_diagnostics_component_result AS wi
    CROSS APPLY wi.sp_server_diagnostics_component_result.nodes('/event') AS w(x)
    OPTION(RECOMPILE);

    SELECT
        @reports_left_out =
            SUM(br.report_count - br.human_events_xml.value('count(blocked-process-report)', 'integer'))
    FROM #blocking_reports_sh AS br
    OPTION(RECOMPILE);

    IF @reports_left_out > 0
    BEGIN
        RAISERROR(N'%d system_health reports were left out: they have no other session as the blocker and no lock wait.', 10, 1, @reports_left_out) WITH NOWAIT;
    END;

    SELECT
        event_time,
        event_time_utc = event_timestamp,
        human_events_xml
    INTO #blocking_xml_sh
    FROM
    (
        SELECT TOP (CASE WHEN @max_blocking_events > 0 THEN @max_blocking_events ELSE 2147483647 END)
            event_time =
                CASE
                    WHEN @server_time_zone IS NOT NULL
                    THEN
                        CONVERT
                        (
                            datetime2(7),
                            br.event_timestamp
                            AT TIME ZONE 'UTC'
                            AT TIME ZONE @server_time_zone
                        )
                    ELSE
                        DATEADD
                        (
                            MINUTE,
                            DATEDIFF
                            (
                                MINUTE,
                                GETUTCDATE(),
                                SYSDATETIME()
                            ),
                            br.event_timestamp
                        )
                END,
            br.human_events_xml,
            br.event_timestamp
        FROM #blocking_reports_sh AS br
        WHERE br.human_events_xml.exist('blocked-process-report') = 1
        ORDER BY
            event_timestamp DESC
    ) AS most_recent
    OPTION(RECOMPILE);

    IF @debug = 1
    BEGIN
        SELECT
            table_name = '#blocking_xml',
            bxs.*
        FROM #blocking_xml_sh AS bxs
        OPTION(RECOMPILE);

        RAISERROR('Inserting to #blocked_sh', 0, 1) WITH NOWAIT;
    END;

    SELECT
        bx.event_time,
        bx.event_time_utc,
        currentdbname = pa.currentdbname,
        spid = pa.spid,
        ecid = pa.ecid,
        query_text_pre = bd.value('(process/inputbuf/text())[1]', 'nvarchar(max)'),
        wait_time = pa.wait_time,
        last_transaction_started = pa.last_transaction_started,
        last_transaction_completed = pa.last_transaction_completed,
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
        activity = 'blocked',
        blocked_process_report = bd.query('.'),
        pair_dbname = r.r.value('(blocking-process/process/@currentdbname)[1]', 'sysname')
    INTO #blocked_sh
    FROM #blocking_xml_sh AS bx
    OUTER APPLY bx.human_events_xml.nodes('/blocked-process-report') AS r(r)
    OUTER APPLY r.r.nodes('blocked-process') AS bd(bd)
    OUTER APPLY
    (
        /*
        One pass over the blocked process attributes, PIVOTed by name.
        system_health keeps several reports in one row, and each of the
        17 separate value() calls read past every report before this one,
        so the one pass saves time on this side too. The names compare in
        Latin1_General_BIN2, so they stay case-sensitive the way the XPath
        was.
        */
        SELECT
            currentdbname = CONVERT(sysname, p.currentdbname),
            spid = CONVERT(integer, p.spid),
            ecid = CONVERT(integer, p.ecid),
            wait_time = CONVERT(bigint, p.waittime),
            /* this report has batch times only */
            last_transaction_started = CONVERT(datetime2, NULL),
            last_transaction_completed = CONVERT(datetime2, NULL),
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
            clientoption2 = CONVERT(bigint, p.clientoption2)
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
                clientoption2
            )
        ) AS p
    ) AS pa
    /* the PIVOT above has read spid already, so no second pass with exist() */
    WHERE pa.spid IS NOT NULL
    OPTION(RECOMPILE);

    IF @debug = 1
    BEGIN
        RAISERROR('Adding query_text to #blocked_sh', 0, 1) WITH NOWAIT;
    END;

    ALTER TABLE #blocked_sh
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
        SELECT
            table_name = '#blocking_xml_sh',
            bxs.*
        FROM #blocking_xml_sh AS bxs
        OPTION(RECOMPILE);

        RAISERROR('Inserting to #blocking_sh', 0, 1) WITH NOWAIT;
    END;

    /*Blocking queries*/
    SELECT
        bx.event_time,
        bx.event_time_utc,
        currentdbname = pa.currentdbname,
        spid = pa.spid,
        ecid = pa.ecid,
        query_text_pre = bg.value('(process/inputbuf/text())[1]', 'nvarchar(max)'),
        wait_time = pa.wait_time,
        last_transaction_started = pa.last_transaction_started,
        last_transaction_completed = pa.last_transaction_completed,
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
        activity = 'blocking',
        blocked_process_report = bg.query('.'),
        pair_dbname = r.r.value('(blocked-process/process/@currentdbname)[1]', 'sysname')
    INTO #blocking_sh
    FROM #blocking_xml_sh AS bx
    OUTER APPLY bx.human_events_xml.nodes('/blocked-process-report') AS r(r)
    OUTER APPLY r.r.nodes('blocking-process') AS bg(bg)
    OUTER APPLY
    (
        /*
        One pass over the blocking process attributes, PIVOTed by name.
        blocking-process comes after the blocked process and its stack
        frames, and each of the 17 separate value() calls read past all
        of that again, so this is where the one pass saves time. The
        names compare in Latin1_General_BIN2, so they stay case-sensitive
        the way the XPath was.
        */
        SELECT
            currentdbname = CONVERT(sysname, p.currentdbname),
            spid = CONVERT(integer, p.spid),
            ecid = CONVERT(integer, p.ecid),
            wait_time = CONVERT(bigint, p.waittime),
            /* this report has batch times only */
            last_transaction_started = CONVERT(datetime2, NULL),
            last_transaction_completed = CONVERT(datetime2, NULL),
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
            clientoption2 = CONVERT(bigint, p.clientoption2)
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
                clientoption2
            )
        ) AS p
    ) AS pa
    /* the PIVOT above has read spid already, so no second pass with exist() */
    WHERE pa.spid IS NOT NULL
    OPTION(RECOMPILE);

    IF @debug = 1
    BEGIN
        RAISERROR('Adding query_text to #blocking_sh', 0, 1) WITH NOWAIT;
    END;

    ALTER TABLE #blocking_sh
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
        SELECT
            table_name = '#blocking_sh',
            bs.*
        FROM #blocking_sh AS bs
        OPTION(RECOMPILE);

        RAISERROR('Inserting to #blocks_sh', 0, 1) WITH NOWAIT;
    END;

    /*Put it together*/
    SELECT
        kheb.event_time,
        kheb.event_time_utc,
        kheb.currentdbname,
        kheb.activity,
        kheb.spid,
        kheb.ecid,
        query_text =
            CONVERT(xml, NULL),
        query_text_pre =
            kheb.query_text,
        wait_time_ms =
            kheb.wait_time,
        kheb.status,
        kheb.isolation_level,
        kheb.transaction_count,
        kheb.last_transaction_started,
        kheb.last_transaction_completed,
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
        kheb.blocked_process_report
    INTO #blocks_sh
    FROM
    (
        SELECT
            bg.*
        FROM #blocking_sh AS bg
        WHERE (bg.currentdbname = @database_name
               OR bg.pair_dbname = @database_name
               OR @database_name IS NULL)

        UNION ALL

        SELECT
            bd.*
        FROM #blocked_sh AS bd
        WHERE (bd.currentdbname = @database_name
               OR bd.pair_dbname = @database_name
               OR @database_name IS NULL)
    ) AS kheb
    OPTION(RECOMPILE);

    /*
    OBJECT_NAME waits behind a schema modification lock, so this gets the
    same one second cap as the name lookup for #blocks further down.
    */
    IF @@LOCK_TIMEOUT = -1
    BEGIN
        SET LOCK_TIMEOUT 1000;
        SET @lock_timeout_changed = 1;
    END;

    BEGIN TRY
        UPDATE
            kheb
        SET
            kheb.query_text = qt.query_text
        FROM #blocks_sh AS kheb
        CROSS APPLY
        (
            SELECT
                query_text =
                CASE
                    WHEN kheb.query_text_pre LIKE @inputbuf_bom + N'Proc |[Database Id = %' ESCAPE N'|'
                    /* another database can have this id by now */
                    AND  DB_NAME(TRY_CONVERT(integer, SUBSTRING(kheb.query_text_pre, CHARINDEX(N'Database Id = ', kheb.query_text_pre) + 14, CHARINDEX(N'Object Id', kheb.query_text_pre) - (CHARINDEX(N'Database Id = ', kheb.query_text_pre) + 14)))) =
                         ISNULL
                         (
                             CASE
                                 WHEN TRY_CONVERT(integer, SUBSTRING(kheb.query_text_pre, CHARINDEX(N'Database Id = ', kheb.query_text_pre) + 14, CHARINDEX(N'Object Id', kheb.query_text_pre) - (CHARINDEX(N'Database Id = ', kheb.query_text_pre) + 14)))
                                    = kheb.blocked_process_report.value('(//process/@currentdb)[1]', 'integer')
                                 THEN kheb.currentdbname
                                 ELSE DB_NAME(TRY_CONVERT(integer, SUBSTRING(kheb.query_text_pre, CHARINDEX(N'Database Id = ', kheb.query_text_pre) + 14, CHARINDEX(N'Object Id', kheb.query_text_pre) - (CHARINDEX(N'Database Id = ', kheb.query_text_pre) + 14))))
                             END,
                             DB_NAME(TRY_CONVERT(integer, SUBSTRING(kheb.query_text_pre, CHARINDEX(N'Database Id = ', kheb.query_text_pre) + 14, CHARINDEX(N'Object Id', kheb.query_text_pre) - (CHARINDEX(N'Database Id = ', kheb.query_text_pre) + 14))))
                         )
                    THEN
                        (
                            SELECT
                                [processing-instruction(query)] =
                                    REPLACE(ISNULL
                                    (
                                        OBJECT_SCHEMA_NAME
                                        (
                                                SUBSTRING
                                                (
                                                    kheb.query_text_pre,
                                                    CHARINDEX(N'Object Id = ', kheb.query_text_pre) + 12,
                                                    LEN(kheb.query_text_pre) - (CHARINDEX(N'Object Id = ', kheb.query_text_pre) + 12)
                                                )
                                                ,
                                                SUBSTRING
                                                (
                                                    kheb.query_text_pre,
                                                    CHARINDEX(N'Database Id = ', kheb.query_text_pre) + 14,
                                                    CHARINDEX(N'Object Id', kheb.query_text_pre) - (CHARINDEX(N'Database Id = ', kheb.query_text_pre) + 14)
                                                )
                                        ) +
                                        N'.' +
                                        OBJECT_NAME
                                        (
                                             SUBSTRING
                                             (
                                                 kheb.query_text_pre,
                                                 CHARINDEX(N'Object Id = ', kheb.query_text_pre) + 12,
                                                 LEN(kheb.query_text_pre) - (CHARINDEX(N'Object Id = ', kheb.query_text_pre) + 12)
                                             )
                                             ,
                                             SUBSTRING
                                             (
                                                 kheb.query_text_pre,
                                                 CHARINDEX(N'Database Id = ', kheb.query_text_pre) + 14,
                                                 CHARINDEX(N'Object Id', kheb.query_text_pre) - (CHARINDEX(N'Database Id = ', kheb.query_text_pre) + 14)
                                             )
                                        ),
                                        kheb.query_text_pre
                                    ) COLLATE Latin1_General_BIN2, N'?>', N'? >')
                            FOR XML
                                PATH(N''),
                                TYPE
                        )
                    ELSE
                        (
                            SELECT
                                [processing-instruction(query)] =
                                    REPLACE(kheb.query_text_pre COLLATE Latin1_General_BIN2, N'?>', N'? >')
                            FOR XML
                                PATH(N''),
                                TYPE
                        )
                END
        ) AS qt
        OPTION(RECOMPILE);
    END TRY
    BEGIN CATCH
        IF ERROR_NUMBER() <> 1222
        BEGIN
            THROW;
        END;

        UPDATE
            kheb
        SET
            kheb.query_text =
                (
                    SELECT
                        [processing-instruction(query)] =
                            REPLACE(kheb.query_text_pre COLLATE Latin1_General_BIN2, N'?>', N'? >')
                    FOR XML
                        PATH(N''),
                        TYPE
                )
        FROM #blocks_sh AS kheb
        OPTION(RECOMPILE);
    END CATCH;

    IF @lock_timeout_changed = 1
    BEGIN
        SET LOCK_TIMEOUT -1;
        SET @lock_timeout_changed = 0;
    END;

    IF @debug = 1
    BEGIN
        SELECT
            table_name = '#blocks_sh',
            bs.*
        FROM #blocks_sh AS bs
        OPTION(RECOMPILE);
    END;

    SELECT
        b.event_time,
        b.currentdbname,
        b.activity,
        b.spid,
        b.ecid,
        b.query_text,
        b.wait_time_ms,
        b.status,
        b.isolation_level,
        b.transaction_count,
        b.last_transaction_started,
        b.last_transaction_completed,
        b.client_option_1,
        b.client_option_2,
        b.wait_resource,
        b.priority,
        b.log_used,
        b.client_app,
        b.host_name,
        b.login_name,
        b.blocked_process_report
    FROM #blocks_sh AS b
    /*
    One system_health snapshot can list the same spid and ecid in
    several reports, so the keys above tie. The rest of the row,
    ending with the report itself, settles it: only rows that are
    equal in every column keep an arbitrary order, and those look
    the same.
    */
    ORDER BY
        b.event_time_utc DESC,
        CASE
            WHEN b.activity = 'blocking'
            THEN -1
            ELSE +1
        END,
        b.spid,
        b.ecid,
        b.wait_time_ms DESC,
        b.status,
        b.wait_resource,
        CONVERT(nvarchar(max), b.blocked_process_report)
    OPTION(RECOMPILE);

    /*
    When the caller only wants the blocking results, skip gathering and
    returning the execution plans. system_health has no findings rollup,
    so we simply return after the blocking results above.
    */
    IF @skip_execution_plans = 1
    BEGIN
        RETURN;
    END;

    IF @debug = 1
    BEGIN
        RAISERROR('Inserting to #available_plans_sh', 0, 1) WITH NOWAIT;
    END;

    SELECT DISTINCT
        b.*
    INTO #available_plans_sh
    FROM
    (
        SELECT
            available_plans =
                'available_plans',
            b.currentdbname,
            query_text =
                b.query_text.value('(processing-instruction())[1]', 'nvarchar(max)'),
            sql_handle =
                CONVERT(varbinary(64), n.c.value('@sqlhandle', 'varchar(130)'), 1),
            stmtstart =
                ISNULL(n.c.value('@stmtstart', 'integer'), 0),
            stmtend =
                ISNULL(n.c.value('@stmtend', 'integer'), -1)
        FROM #blocks_sh AS b
        CROSS APPLY b.blocked_process_report.nodes('/blocked-process/process/executionStack/frame[not(@sqlhandle = "0x0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000")]') AS n(c)

        UNION ALL

        SELECT
            available_plans =
                'available_plans',
            b.currentdbname,
            query_text =
                b.query_text.value('(processing-instruction())[1]', 'nvarchar(max)'),
            sql_handle =
                CONVERT(varbinary(64), n.c.value('@sqlhandle', 'varchar(130)'), 1),
            stmtstart =
                ISNULL(n.c.value('@stmtstart', 'integer'), 0),
            stmtend =
                ISNULL(n.c.value('@stmtend', 'integer'), -1)
        FROM #blocks_sh AS b
        CROSS APPLY b.blocked_process_report.nodes('/blocking-process/process/executionStack/frame[not(@sqlhandle = "0x0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000")]') AS n(c)
    ) AS b
    OPTION(RECOMPILE);

    IF @debug = 1
    BEGIN
        SELECT
            table_name = '#available_plans_sh',
            aps.*
        FROM #available_plans_sh AS aps
        OPTION(RECOMPILE);

        RAISERROR('Inserting to #dm_exec_query_stats_sh', 0, 1) WITH NOWAIT;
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
        avg_elapsed_time_ms =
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
                                NULLIF(deqs.last_execution_time, '19000101')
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
        max_worker_time_ms =
            deqs.max_worker_time / 1000.,
        max_elapsed_time_ms =
            deqs.max_elapsed_time / 1000.
    INTO #dm_exec_query_stats_sh
    FROM sys.dm_exec_query_stats AS deqs
    WHERE EXISTS
    (
        SELECT
            1/0
        FROM #available_plans_sh AS ap
        WHERE ap.sql_handle = deqs.sql_handle
    )
    AND deqs.query_hash IS NOT NULL
    OPTION(RECOMPILE);

    IF @debug = 1
    BEGIN
        RAISERROR('Creating clustered index on #dm_exec_query_stats_sh', 0, 1) WITH NOWAIT;
    END;

    CREATE CLUSTERED INDEX
        deqs_sh
    ON #dm_exec_query_stats_sh
    (
        sql_handle,
        plan_handle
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
    FROM #dm_exec_query_stats_sh AS deqs
    WHERE EXISTS
    (
        SELECT
            1/0
        FROM #available_plans_sh AS ap
        WHERE ap.sql_handle = deqs.sql_handle
        AND   ap.stmtstart = deqs.statement_start_offset
        AND   ap.stmtend = deqs.statement_end_offset
    )
    OPTION(RECOMPILE);

    EXECUTE sys.sp_executesql
        @plan_sql;

    SELECT
        ap.available_plans,
        ap.currentdbname,
        query_text =
            (
                SELECT
                    [processing-instruction(query)] =
                        REPLACE(ap.query_text COLLATE Latin1_General_BIN2, N'?>', N'? >')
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
        ap.max_worker_time_ms,
        ap.total_elapsed_time_ms,
        ap.avg_elapsed_time_ms,
        ap.max_elapsed_time_ms,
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
        ap.statement_end_offset,
        ap.plan_handle,
        query_text_sort = ap.query_text
    INTO #plan_results_sh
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
            c.avg_elapsed_time_ms,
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
            c.query_plan,
            c.has_plan_text,
            c.max_worker_time_ms,
            c.max_elapsed_time_ms
        FROM #available_plans_sh AS ap
        OUTER APPLY
        (
            SELECT
                deqs.*,
                deps.query_plan,
                deps.has_plan_text
            FROM #dm_exec_query_stats_sh AS deqs
            JOIN #query_plans AS deps
              ON  deps.plan_handle = deqs.plan_handle
              AND deps.statement_start_offset = deqs.statement_start_offset
              AND deps.statement_end_offset = deqs.statement_end_offset
            WHERE deqs.sql_handle = ap.sql_handle
            AND   deqs.statement_start_offset = ap.stmtstart
            AND   deqs.statement_end_offset = ap.stmtend
            /*
            The handle of ad hoc text (0x02) is the same in every database, so
            its plan has to come from the database of the report. The handle of
            a module (0x03) holds its own database.
            */
            AND
            (
                 SUBSTRING(ap.sql_handle, 1, 1) = 0x03
              OR deps.dbid = DB_ID(ap.currentdbname)
            )
        ) AS c
    ) AS ap
    WHERE ap.has_plan_text = 1
    OPTION(RECOMPILE, LOOP JOIN, HASH JOIN);

    IF EXISTS
    (
        SELECT
            1/0
        FROM #plan_results_sh AS ap
        WHERE ap.query_plan IS NULL
    )
    BEGIN
        RAISERROR('A plan is too deeply nested for the xml type, so its query_plan is NULL. To get it as text: SELECT p.query_plan FROM sys.dm_exec_query_stats AS s CROSS APPLY sys.dm_exec_text_query_plan(s.plan_handle, s.statement_start_offset, s.statement_end_offset) AS p WHERE s.sql_handle = the sql_handle of the row AND s.statement_start_offset = its statement_start_offset;', 10, 1) WITH NOWAIT;
    END;

    SELECT
        ap.available_plans,
        ap.currentdbname,
        ap.query_text,
        ap.query_plan,
        ap.creation_time,
        ap.last_execution_time,
        ap.execution_count,
        ap.executions_per_second,
        ap.total_worker_time_ms,
        ap.avg_worker_time_ms,
        ap.max_worker_time_ms,
        ap.total_elapsed_time_ms,
        ap.avg_elapsed_time_ms,
        ap.max_elapsed_time_ms,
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
    FROM #plan_results_sh AS ap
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
        ap.currentdbname,
        ap.query_text_sort
    OPTION(RECOMPILE);
    RETURN;
    /*End system health section, skips checks because most of them won't run*/
END;

TableMode:
IF LOWER(@target_type) = N'table'
BEGIN
    IF @debug = 1
    BEGIN
        RAISERROR('Extracting blocked process reports from table %s.%s.%s', 0, 1, @target_database, @target_schema, @target_table) WITH NOWAIT;
    END;

    /*
    Build dynamic SQL to extract the XML.

    The ORDER BY event_timestamp DESC under the TOP is what makes
    @max_blocking_events keep the MOST RECENT events, matching the
    ring buffer and event file paths and the summary text. Without it,
    TOP took whatever scan order produced — for an append-only log
    table, the OLDEST rows — and silently hid the newest events, which
    are the ones an investigation is usually after.
    */
    SET @extract_sql = N'
    SELECT
        me.human_events_xml
    FROM
    (
        SELECT TOP (' + CONVERT(nvarchar(20), CASE WHEN @max_blocking_events > 0 THEN @max_blocking_events ELSE 2147483647 END) + N')
            human_events_xml = e.x.query(''.''),
            event_timestamp = e.x.value(''@timestamp'', ''datetime2'')
        FROM ' +
        QUOTENAME(@target_database) +
        N'.' +
        QUOTENAME(@target_schema) +
        N'.' +
        QUOTENAME(@target_table) +
        N' AS s
        CROSS APPLY s.' +
        QUOTENAME(@target_column) +
        N'.nodes(''/event'') AS e(x)
        WHERE e.x.exist(''@name[ .= "blocked_process_report"]'') = 1';

    /*
    Add timestamp filtering if specified.

    NOTE: @start_date and @end_date are shifted from local to UTC earlier
    in the proc so they line up with the XML @timestamp attribute (which
    is UTC). The @timestamp_column value is passed through as-is, so the
    caller's column MUST already contain UTC timestamps — if it holds
    local time, rows will be filtered against the wrong window by the
    local-vs-UTC offset. See the parameter help text.
    */
    IF @timestamp_column IS NOT NULL
    BEGIN
            SET @extract_sql = @extract_sql + N'
        AND   s.' + QUOTENAME(@timestamp_column) + N' >= @start_date
        AND   s.' + QUOTENAME(@timestamp_column) + N' < @end_date';
    END;

    IF @timestamp_column IS NULL
    BEGIN
        SET @extract_sql = @extract_sql + N'
        AND   e.x.exist(''@timestamp[. >= sql:variable("@start_date") and . < sql:variable("@end_date")]'') = 1';
    END;

    SET @extract_sql = @extract_sql + N'
        ORDER BY
            event_timestamp DESC
    ) AS me
    OPTION(RECOMPILE);
    ';

    IF @debug = 1
    BEGIN
        PRINT @extract_sql;
    END;

    /* Execute the dynamic SQL*/
    INSERT
        #blocking_xml
    WITH
        (TABLOCKX)
    (
        human_events_xml
    )
    EXECUTE sys.sp_executesql
        @extract_sql,
      N'@start_date datetime2,
        @end_date datetime2',
        @start_date,
        @end_date;
END;

/*The newest reports win the limit, and the next logging run starts after them*/
IF  @log_to_table = 1
AND @max_blocking_events > 0
AND (SELECT COUNT_BIG(*) FROM #blocking_xml AS bx) >= @max_blocking_events
BEGIN
    RAISERROR(N'Warning: @max_blocking_events (%d) was reached, so older reports may have been skipped and will not be logged. Use a higher @max_blocking_events or run this more often.', 10, 1, @max_blocking_events) WITH NOWAIT;
END;

IF @debug = 1
BEGIN
    SELECT
        table_name = N'#blocking_xml',
        bx.*
    FROM #blocking_xml AS bx
    OPTION(RECOMPILE);

    RAISERROR('Inserting to #blocked', 0, 1) WITH NOWAIT;
END;

SELECT
    /* ISNULL so that SELECT INTO does not carry the IDENTITY along */
    event_id = ISNULL(bx.event_id, 0),
    wait_id = CONVERT(bigint, NULL),
    victim_key = CONVERT(bigint, NULL),
    loop_time_utc = CONVERT(datetime2(7), NULL),
    event_time =
        CASE
            WHEN @server_time_zone IS NOT NULL
            THEN
                CONVERT
                (
                    datetime2(7),
                    c.value('@timestamp', 'datetime2')
                    AT TIME ZONE 'UTC'
                    AT TIME ZONE @server_time_zone
                )
            ELSE
                DATEADD
                (
                    MINUTE,
                    DATEDIFF
                    (
                        MINUTE,
                        GETUTCDATE(),
                        SYSDATETIME()
                    ),
                    c.value('@timestamp', 'datetime2')
                )
        END,
    /*
    The XML timestamp is already UTC. Logging keeps it as event_time_utc
    and compares its watermark on that, because event_time above is
    shifted with today's UTC offset, which is wrong for any event on
    the other side of a daylight saving change.
    */
    event_time_utc = c.value('@timestamp', 'datetime2'),
    /*
    The name the event recorded comes first: reports can be days old,
    and by then the database may be dropped (DB_NAME returned NULL) or
    its id reused by another database (DB_NAME returned the wrong
    name). DB_NAME(0) returns the current database, so reports with
    database_id 0 (parallel workers waiting on each other) were
    attributed to the calling database. Those have no lock, so both rows
    of the report take the current database of the blocked process.
    */
    database_name =
        COALESCE
        (
            NULLIF(pd.database_name, N''),
            DB_NAME(NULLIF(pd.database_id, 0)),
            CASE
                WHEN ISNULL(pd.database_id, 0) = 0
                THEN NULLIF(pa.currentdbname, N'')
            END
        ),
    database_id = pd.database_id,
    object_id = pd.object_id,
    transaction_id = pd.transaction_id,
    resource_owner_type = pd.resource_owner_type,
    /* ISNULL: a BPR with no monitorLoop attribute otherwise NULLs this,
       which fails the NOT NULL #chain_edges inserts and turns every
       monitor_loop equality UNKNOWN, silently dropping the Top Lead
       Blocker rollup. Real loop counters are large positive numbers,
       so 0 cannot collide. */
    monitor_loop = ISNULL(c.value('(//@monitorLoop)[1]', 'integer'), 0),
    blocking_spid = bg.value('(process/@spid)[1]', 'integer'),
    blocking_ecid = bg.value('(process/@ecid)[1]', 'integer'),
    blocked_spid = pa.blocked_spid,
    blocked_ecid = pa.blocked_ecid,
    query_text_pre = bd.value('(process/inputbuf/text())[1]', 'nvarchar(max)'),
    wait_time = pa.wait_time,
    transaction_name = pa.transaction_name,
    last_transaction_started = pa.last_transaction_started,
    last_transaction_completed = pa.last_transaction_completed,
    wait_resource = pa.wait_resource,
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
    session_key = CONVERT(nvarchar(50), CONCAT(pa.blocked_spid, N':', CONVERT(nvarchar(33), pa.batch_started, 126))),
    blocking_level = 0,
    sort_order = CONVERT(varchar(400), ''),
    activity = CASE WHEN oa.c.exist('//blocked-process-report/blocked-process') = 1 THEN 'blocked' END,
    blocked_process_report = c.query('.')
INTO #blocked
/*
bd and bg are two independent APPLYs off the same event, not a chain, which looks
like it could cross-join unrelated blocked/blocking pairs. Confirmed against live
captures (separate unrelated pairs, and a genuine A-blocks-B-blocks-C chain) that a
single blocked-process-report event always has exactly one blocked-process element
and exactly one blocking-process element, so this never cross products and each event
gives one row. A victim with several simultaneous blockers does not put several
blocking-process elements in one report.
*/
FROM #blocking_xml AS bx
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
        resource_owner_type = CONVERT(nvarchar(256), p.resource_owner_type)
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
    It measures about the same as the 20 separate value() calls it
    replaced: these attributes open the report, so each call was
    cheap. It stays a PIVOT so the blocked and blocking statements
    read the same way. The names compare in Latin1_General_BIN2, so
    they stay case-sensitive the way the XPath was.
    */
    SELECT
        blocked_spid = CONVERT(integer, p.spid),
        blocked_ecid = CONVERT(integer, p.ecid),
        wait_time = CONVERT(bigint, p.waittime),
        transaction_name = CONVERT(nvarchar(1024), p.transactionname),
        last_transaction_started = CONVERT(datetime2, p.lasttranstarted),
        /* the report has no time for this, only the end of the last batch */
        last_transaction_completed = CONVERT(datetime2, NULL),
        wait_resource = CONVERT(nvarchar(1024), p.waitresource),
        lock_mode = CONVERT(nvarchar(10), p.lockMode),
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
        currentdbname = CONVERT(sysname, p.currentdbname),
        currentdbid = CONVERT(integer, p.currentdb),
        batch_started = CONVERT(datetime2, p.lastbatchstarted)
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

IF @debug = 1
BEGIN
    RAISERROR('Adding query_text to #blocked', 0, 1) WITH NOWAIT;
END;

ALTER TABLE
    #blocked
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
    RAISERROR('Adding blocking_desc to #blocked', 0, 1) WITH NOWAIT;
END;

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

/*
monitorLoop starts again at a restart, and one table can hold the reports of
several servers, so reports of one loop more than 60 seconds apart get
different numbers. wait_id is one number per wait: the same victim,
transaction and wait_resource, and the same start of the wait (event time
minus waittime) within 4 seconds of the report before: a report can be written
late, and the next wait on the same resource starts 5 seconds later or more,
because only waits of 5 seconds and more are reported.
*/
SELECT
    w.event_id,
    monitor_loop =
        CONVERT
        (
            integer,
            SUM(w.new_loop) OVER
            (
                ORDER BY
                    w.monitor_loop,
                    w.event_time_utc,
                    w.event_id
                ROWS UNBOUNDED PRECEDING
            )
        ),
    wait_id =
        SUM(w.new_wait) OVER
        (
            ORDER BY
                w.blocked_spid,
                w.blocked_ecid,
                w.transaction_id,
                w.wait_resource,
                w.event_time_utc,
                w.event_id
            ROWS UNBOUNDED PRECEDING
        )
INTO #report_keys
FROM
(
    SELECT
        b.event_id,
        b.monitor_loop,
        b.event_time_utc,
        b.blocked_spid,
        b.blocked_ecid,
        b.transaction_id,
        b.wait_resource,
        new_loop =
            CASE
                WHEN b.event_time_utc <=
                     DATEADD
                     (
                         SECOND,
                         60,
                         LAG(b.event_time_utc) OVER
                         (
                             PARTITION BY
                                 b.monitor_loop
                             ORDER BY
                                 b.event_time_utc,
                                 b.event_id
                         )
                     )
                THEN 0
                ELSE 1
            END,
        new_wait =
            CASE
                WHEN ws.wait_start BETWEEN
                         DATEADD
                         (
                             SECOND,
                             -4,
                             LAG(ws.wait_start) OVER
                             (
                                 PARTITION BY
                                     b.blocked_spid,
                                     b.blocked_ecid,
                                     b.transaction_id,
                                     b.wait_resource
                                 ORDER BY
                                     b.event_time_utc,
                                     b.event_id
                             )
                         )
                     AND DATEADD
                         (
                             SECOND,
                             4,
                             LAG(ws.wait_start) OVER
                             (
                                 PARTITION BY
                                     b.blocked_spid,
                                     b.blocked_ecid,
                                     b.transaction_id,
                                     b.wait_resource
                                 ORDER BY
                                     b.event_time_utc,
                                     b.event_id
                             )
                         )
                THEN CONVERT(bigint, 0)
                ELSE CONVERT(bigint, 1)
            END
    FROM #blocked AS b
    CROSS APPLY
    (
        SELECT
            wait_start =
                DATEADD
                (
                    MILLISECOND,
                    -CONVERT(integer, ISNULL(b.wait_time, 0) % 1000),
                    DATEADD
                    (
                        SECOND,
                        -CONVERT(integer, ISNULL(b.wait_time, 0) / 1000),
                        b.event_time_utc
                    )
                )
    ) AS ws
) AS w
OPTION(RECOMPILE);

/*
victim_key is what the findings count: the victim's transaction, or, when
that is 0 (a session-owned application lock), a negative number made of the
wait and the spid.
*/
UPDATE
    b
SET
    b.monitor_loop = rk.monitor_loop,
    b.wait_id = rk.wait_id,
    b.victim_key =
        CASE
            WHEN b.transaction_id <> 0
            THEN b.transaction_id
            ELSE -(rk.wait_id * 100000 + ISNULL(b.blocked_spid, 0))
        END
FROM #blocked AS b
JOIN #report_keys AS rk
  ON rk.event_id = b.event_id
OPTION(RECOMPILE);

/* the first time of each loop, for the order of the list */
UPDATE
    x
SET
    x.loop_time_utc = x.first_time_utc
FROM
(
    SELECT
        b.loop_time_utc,
        first_time_utc =
            MIN(b.event_time_utc) OVER
            (
                PARTITION BY
                    b.monitor_loop
            )
    FROM #blocked AS b
) AS x
OPTION(RECOMPILE);

IF @debug = 1
BEGIN
    RAISERROR('Adding indexes to to #blocked', 0, 1) WITH NOWAIT;
END;

CREATE CLUSTERED INDEX
    blocking
ON #blocked
    (monitor_loop, blocking_desc, blocked_desc);

CREATE INDEX
    blocked
ON #blocked
    (monitor_loop, blocked_desc, blocking_desc);

IF @debug = 1
BEGIN
    SELECT
        '#blocked' AS table_name,
        wa.*
    FROM #blocked AS wa
    OPTION(RECOMPILE);

    RAISERROR('Inserting to #blocking', 0, 1) WITH NOWAIT;
END;

SELECT
    event_id = ISNULL(bx.event_id, 0),
    wait_id = CONVERT(bigint, NULL),
    victim_key = CONVERT(bigint, NULL),
    loop_time_utc = CONVERT(datetime2(7), NULL),
    event_time =
        CASE
            WHEN @server_time_zone IS NOT NULL
            THEN
                CONVERT
                (
                    datetime2(7),
                    c.value('@timestamp', 'datetime2')
                    AT TIME ZONE 'UTC'
                    AT TIME ZONE @server_time_zone
                )
            ELSE
                DATEADD
                (
                    MINUTE,
                    DATEDIFF
                    (
                        MINUTE,
                        GETUTCDATE(),
                        SYSDATETIME()
                    ),
                    c.value('@timestamp', 'datetime2')
                )
        END,
    /*
    The XML timestamp is already UTC. Logging keeps it as event_time_utc
    and compares its watermark on that, because event_time above is
    shifted with today's UTC offset, which is wrong for any event on
    the other side of a daylight saving change.
    */
    event_time_utc = c.value('@timestamp', 'datetime2'),
    /*
    The name the event recorded comes first: reports can be days old,
    and by then the database may be dropped (DB_NAME returned NULL) or
    its id reused by another database (DB_NAME returned the wrong
    name). DB_NAME(0) returns the current database, so reports with
    database_id 0 (parallel workers waiting on each other) were
    attributed to the calling database. Those have no lock, so both rows
    of the report take the current database of the blocked process.
    */
    database_name =
        COALESCE
        (
            NULLIF(pd.database_name, N''),
            DB_NAME(NULLIF(pd.database_id, 0)),
            CASE
                WHEN ISNULL(pd.database_id, 0) = 0
                THEN NULLIF(bd.value('(process/@currentdbname)[1]', 'sysname'), N'')
            END
        ),
    database_id = pd.database_id,
    object_id = pd.object_id,
    /* the blocker's own transaction: the event's transaction_id is the victim's */
    transaction_id = pa.transaction_id,
    resource_owner_type = pd.resource_owner_type,
    /* ISNULL: a BPR with no monitorLoop attribute otherwise NULLs this,
       which fails the NOT NULL #chain_edges inserts and turns every
       monitor_loop equality UNKNOWN, silently dropping the Top Lead
       Blocker rollup. Real loop counters are large positive numbers,
       so 0 cannot collide. */
    monitor_loop = ISNULL(c.value('(//@monitorLoop)[1]', 'integer'), 0),
    blocking_spid = pa.blocking_spid,
    blocking_ecid = pa.blocking_ecid,
    blocked_spid = bd.value('(process/@spid)[1]', 'integer'),
    blocked_ecid = bd.value('(process/@ecid)[1]', 'integer'),
    query_text_pre = bg.value('(process/inputbuf/text())[1]', 'nvarchar(max)'),
    wait_time = pa.wait_time,
    transaction_name = pa.transaction_name,
    last_transaction_started = pa.last_transaction_started,
    last_transaction_completed = pa.last_transaction_completed,
    wait_resource = pa.wait_resource,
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
    session_key = CONVERT(nvarchar(50), CONCAT(pa.blocking_spid, N':', CONVERT(nvarchar(33), pa.batch_started, 126))),
    blocking_level = 0,
    sort_order = CONVERT(varchar(400), ''),
    activity = CASE WHEN oa.c.exist('//blocked-process-report/blocking-process') = 1 THEN 'blocking' END,
    blocked_process_report = c.query('.')
INTO #blocking
/*
bd and bg are two independent APPLYs off the same event, not a chain, which looks
like it could cross-join unrelated blocked/blocking pairs. Confirmed against live
captures (separate unrelated pairs, and a genuine A-blocks-B-blocks-C chain) that a
single blocked-process-report event always has exactly one blocked-process element
and exactly one blocking-process element, so this never cross products and each event
gives one row. A victim with several simultaneous blockers does not put several
blocking-process elements in one report.
*/
FROM #blocking_xml AS bx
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
        resource_owner_type = CONVERT(nvarchar(256), p.resource_owner_type)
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
            resource_owner_type
        )
    ) AS p
) AS pd
OUTER APPLY oa.c.nodes('//blocked-process-report/blocked-process') AS bd(bd)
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
        transaction_name = CONVERT(nvarchar(1024), p.transactionname),
        /* the report has batch times only for the blocking process */
        last_transaction_started = CONVERT(datetime2, NULL),
        last_transaction_completed = CONVERT(datetime2, NULL),
        batch_started = CONVERT(datetime2, p.lastbatchstarted),
        wait_resource = CONVERT(nvarchar(1024), p.waitresource),
        lock_mode = CONVERT(nvarchar(10), p.lockMode),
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
OPTION(RECOMPILE);

IF @debug = 1
BEGIN
    RAISERROR('Adding query_text to to #blocking', 0, 1) WITH NOWAIT;
END;

ALTER TABLE
    #blocking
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
    RAISERROR('Adding blocking_desc to to #blocking', 0, 1) WITH NOWAIT;
END;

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

/* the blocking row of a report takes the keys of its blocked row */
UPDATE
    bg
SET
    bg.monitor_loop = bd.monitor_loop,
    bg.wait_id = bd.wait_id,
    bg.victim_key = bd.victim_key,
    bg.loop_time_utc = bd.loop_time_utc
FROM #blocking AS bg
JOIN #blocked AS bd
  ON bd.event_id = bg.event_id
OPTION(RECOMPILE);

IF @debug = 1
BEGIN
    RAISERROR('Creating indexes on #blocking', 0, 1) WITH NOWAIT;
END;

CREATE CLUSTERED INDEX
    blocking
ON #blocking
    (monitor_loop, blocking_desc, blocked_desc);

CREATE INDEX
    blocked
ON #blocking
    (monitor_loop, blocked_desc, blocking_desc);

IF @debug = 1
BEGIN
    SELECT
        '#blocking' AS table_name,
        wa.*
    FROM #blocking AS wa
    OPTION(RECOMPILE);

    RAISERROR('Updating #blocked', 0, 1) WITH NOWAIT;
END;

/*
The blocking chains, walked one level at a time, on session and not on
session and worker: a session can wait in one worker and block in another.
A session gets one lead, level and path, the first time it is reached.
spid -1 is a blocker with no spid (unresolved process).
*/
CREATE TABLE
    #chain_edges
(
    monitor_loop integer NOT NULL,
    blocker_spid integer NOT NULL,
    victim_spid integer NOT NULL,
    PRIMARY KEY CLUSTERED (monitor_loop, blocker_spid, victim_spid)
);

CREATE TABLE
    #chain_sessions
(
    step integer NOT NULL,
    monitor_loop integer NOT NULL,
    spid integer NOT NULL,
    lead_spid integer NOT NULL,
    blocking_level integer NOT NULL,
    chain_path varchar(max) NOT NULL,
    PRIMARY KEY CLUSTERED (step, monitor_loop, spid),
    UNIQUE (monitor_loop, spid)
);

INSERT
    #chain_edges
(
    monitor_loop,
    blocker_spid,
    victim_spid
)
SELECT DISTINCT
    b.monitor_loop,
    ISNULL(b.blocking_spid, -1),
    b.blocked_spid
FROM #blocking AS b
WHERE b.blocked_spid IS NOT NULL
AND   ISNULL(b.blocking_spid, -1) <> b.blocked_spid
OPTION(RECOMPILE);

/* the leads: sessions that block and are not blocked */
INSERT
    #chain_sessions
(
    step,
    monitor_loop,
    spid,
    lead_spid,
    blocking_level,
    chain_path
)
SELECT DISTINCT
    0,
    e.monitor_loop,
    e.blocker_spid,
    e.blocker_spid,
    0,
    CONVERT(varchar(11), 100000 + e.blocker_spid)
FROM #chain_edges AS e
WHERE NOT EXISTS
(
    SELECT
        1/0
    FROM #chain_edges AS v
    WHERE v.monitor_loop = e.monitor_loop
    AND   v.victim_spid = e.blocker_spid
)
OPTION(RECOMPILE);

DECLARE
    @chain_step integer = 0;

WHILE 1 = 1
BEGIN
    SET @chain_step += 1;

    INSERT
        #chain_sessions
    (
        step,
        monitor_loop,
        spid,
        lead_spid,
        blocking_level,
        chain_path
    )
    SELECT
        @chain_step,
        c.monitor_loop,
        c.victim_spid,
        c.lead_spid,
        c.blocking_level,
        c.chain_path
    FROM
    (
        SELECT
            e.monitor_loop,
            e.victim_spid,
            s.lead_spid,
            blocking_level = s.blocking_level + 1,
            chain_path = s.chain_path + '.' + CONVERT(varchar(11), 100000 + e.victim_spid),
            n =
                ROW_NUMBER() OVER
                (
                    PARTITION BY
                        e.monitor_loop,
                        e.victim_spid
                    ORDER BY
                        s.chain_path
                )
        FROM #chain_sessions AS s
        JOIN #chain_edges AS e
          ON  e.monitor_loop = s.monitor_loop
          AND e.blocker_spid = s.spid
        WHERE s.step = @chain_step - 1
        AND   NOT EXISTS
        (
            SELECT
                1/0
            FROM #chain_sessions AS r
            WHERE r.monitor_loop = e.monitor_loop
            AND   r.spid = e.victim_spid
        )
    ) AS c
    WHERE c.n = 1
    OPTION(RECOMPILE);

    IF ROWCOUNT_BIG() > 0
    BEGIN
        CONTINUE;
    END;

    /* what no lead reaches is a cycle: its lowest blocking session leads it */
    INSERT
        #chain_sessions
    (
        step,
        monitor_loop,
        spid,
        lead_spid,
        blocking_level,
        chain_path
    )
    SELECT
        @chain_step,
        e.monitor_loop,
        MIN(e.blocker_spid),
        MIN(e.blocker_spid),
        0,
        CONVERT(varchar(11), 100000 + MIN(e.blocker_spid))
    FROM #chain_edges AS e
    WHERE NOT EXISTS
    (
        SELECT
            1/0
        FROM #chain_sessions AS r
        WHERE r.monitor_loop = e.monitor_loop
        AND   r.spid = e.blocker_spid
    )
    GROUP BY
        e.monitor_loop
    OPTION(RECOMPILE);

    IF ROWCOUNT_BIG() = 0
    BEGIN
        BREAK;
    END;
END;

/* a session that only blocks its own workers is its own lead */
INSERT
    #chain_sessions
(
    step,
    monitor_loop,
    spid,
    lead_spid,
    blocking_level,
    chain_path
)
SELECT DISTINCT
    @chain_step,
    b.monitor_loop,
    ISNULL(b.blocking_spid, -1),
    ISNULL(b.blocking_spid, -1),
    0,
    CONVERT(varchar(11), 100000 + ISNULL(b.blocking_spid, -1))
FROM #blocking AS b
WHERE b.blocking_desc <> b.blocked_desc
AND   NOT EXISTS
(
    SELECT
        1/0
    FROM #chain_sessions AS r
    WHERE r.monitor_loop = b.monitor_loop
    AND   r.spid = ISNULL(b.blocking_spid, -1)
)
OPTION(RECOMPILE);

/*
A row takes its blocker's level, and its place in the tree from the blocker's
path and then the victim. A report of a session blocking itself has no place.
*/
SELECT
    p.monitor_loop,
    p.blocking_desc,
    p.blocked_desc,
    p.blocking_level,
    sort_order =
        RIGHT
        (
            '000000000' +
            CONVERT
            (
                varchar(20),
                ROW_NUMBER() OVER
                (
                    PARTITION BY
                        p.monitor_loop
                    ORDER BY
                        p.chain_path,
                        p.blocked_ecid,
                        p.blocking_ecid
                )
            ),
            10
        )
INTO #chain_places
FROM
(
    SELECT DISTINCT
        b.monitor_loop,
        b.blocking_desc,
        b.blocked_desc,
        b.blocking_ecid,
        b.blocked_ecid,
        s.blocking_level,
        chain_path = s.chain_path + '.' + CONVERT(varchar(11), 100000 + b.blocked_spid)
    FROM #blocking AS b
    JOIN #chain_sessions AS s
      ON  s.monitor_loop = b.monitor_loop
      AND s.spid = ISNULL(b.blocking_spid, -1)
    WHERE b.blocking_desc <> b.blocked_desc
) AS p
OPTION(RECOMPILE);

UPDATE
    b
SET
    b.blocking_level = cp.blocking_level,
    b.sort_order = cp.sort_order
FROM #blocked AS b
JOIN #chain_places AS cp
  ON  cp.monitor_loop = b.monitor_loop
  AND cp.blocking_desc = b.blocking_desc
  AND cp.blocked_desc = b.blocked_desc
OPTION(RECOMPILE);

IF @debug = 1
BEGIN
    RAISERROR('Updating #blocking', 0, 1) WITH NOWAIT;
END;

UPDATE
    b
SET
    b.blocking_level = cp.blocking_level,
    b.sort_order = cp.sort_order
FROM #blocking AS b
JOIN #chain_places AS cp
  ON  cp.monitor_loop = b.monitor_loop
  AND cp.blocking_desc = b.blocking_desc
  AND cp.blocked_desc = b.blocked_desc
OPTION(RECOMPILE);

IF @debug = 1
BEGIN
    RAISERROR('Inserting #blocks', 0, 1) WITH NOWAIT;
END;

SELECT
    kheb.event_time,
    kheb.event_time_utc,
    kheb.database_name,
    kheb.object_id,
    contentious_object = CONVERT(nvarchar(4000), NULL),
    /* wait_resource-decoded contended object, populated after this SELECT. Typed NULLs here
       so the columns exist at compile time (ALTER + same-batch reference would not compile).
       lock_type holds the resource-type token, wide enough for the longest (ALLOCATION_UNIT). */
    lock_type = CONVERT(varchar(32), NULL),
    frag = CONVERT(nvarchar(1024), NULL),
    resource_database_id = CONVERT(integer, NULL),
    resource_hobt_id = CONVERT(bigint, NULL),
    resource_file_id = CONVERT(integer, NULL),
    resource_page_id = CONVERT(bigint, NULL),
    resource_object_id = CONVERT(integer, NULL),
    /* 1 = a PAGE or RID lock, and nothing in the report confirms the table */
    object_is_uncertain = CONVERT(bit, 0),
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
        CONVERT(xml, NULL),
    query_text_pre = kheb.query_text,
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
    kheb.database_id,
    kheb.currentdbname,
    kheb.currentdbid,
    kheb.session_key,
    kheb.blocked_process_report,
    kheb.sort_order,
    /* chain identity keys - the contentious-object inheritance UPDATE self-joins #blocks on these */
    kheb.monitor_loop,
    kheb.blocking_desc,
    kheb.blocked_desc,
    kheb.event_id,
    kheb.wait_id,
    kheb.victim_key,
    kheb.loop_time_utc,
    /*
    One per row: a report has one row for each side. The final result sorts it
    in place of the wide columns. An IDENTITY here makes this insert slower.
    */
    block_id = CONVERT(bigint, kheb.event_id) * 2 + kheb.side
INTO #blocks
FROM
(
    SELECT
        bg.*,
        side = 0
    FROM #blocking AS bg

    UNION ALL

    SELECT
        bd.*,
        side = 1
    FROM #blocked AS bd
) AS kheb
/* both rows of a report, when either of them matches */
WHERE
(
     @database_name IS NULL
  OR kheb.event_id IN
     (
         SELECT
             bg.event_id
         FROM #blocking AS bg
         WHERE bg.database_name = @database_name
         OR    bg.currentdbname = @database_name

         UNION ALL

         SELECT
             bd.event_id
         FROM #blocked AS bd
         WHERE bd.database_name = @database_name
         OR    bd.currentdbname = @database_name
     )
)
OPTION(RECOMPILE);

IF @debug = 1
BEGIN
    RAISERROR('Updating #blocks query_text column', 0, 1) WITH NOWAIT;
END;

/*
Name resolution can wait behind a schema modification lock on the object, for
as long as the DDL transaction holding it stays open, and the blocking being
diagnosed is often that same DDL. Cap the wait at one second. Unless the
caller already set a lock timeout, which then stays in force. A timeout fails
the whole set based UPDATE, so the fallback labels each row with the raw
inputbuf text, which has the database and object ids but not the name.
*/
IF @@LOCK_TIMEOUT = -1
BEGIN
    SET LOCK_TIMEOUT 1000;
    SET @lock_timeout_changed = 1;
END;

BEGIN TRY
    UPDATE
        kheb
    SET
        kheb.query_text = qt.query_text
    FROM #blocks AS kheb
    CROSS APPLY
    (
        SELECT
            query_text =
            CASE
                WHEN kheb.query_text_pre LIKE @inputbuf_bom + N'Proc |[Database Id = %' ESCAPE N'|'
                /* another database can have this id by now */
                AND  DB_NAME(TRY_CONVERT(integer, SUBSTRING(kheb.query_text_pre, CHARINDEX(N'Database Id = ', kheb.query_text_pre) + 14, CHARINDEX(N'Object Id', kheb.query_text_pre) - (CHARINDEX(N'Database Id = ', kheb.query_text_pre) + 14)))) =
                     ISNULL
                     (
                         CASE TRY_CONVERT(integer, SUBSTRING(kheb.query_text_pre, CHARINDEX(N'Database Id = ', kheb.query_text_pre) + 14, CHARINDEX(N'Object Id', kheb.query_text_pre) - (CHARINDEX(N'Database Id = ', kheb.query_text_pre) + 14)))
                             WHEN kheb.database_id
                             THEN kheb.database_name
                             WHEN kheb.currentdbid
                             THEN kheb.currentdbname
                             ELSE DB_NAME(TRY_CONVERT(integer, SUBSTRING(kheb.query_text_pre, CHARINDEX(N'Database Id = ', kheb.query_text_pre) + 14, CHARINDEX(N'Object Id', kheb.query_text_pre) - (CHARINDEX(N'Database Id = ', kheb.query_text_pre) + 14))))
                         END,
                         DB_NAME(TRY_CONVERT(integer, SUBSTRING(kheb.query_text_pre, CHARINDEX(N'Database Id = ', kheb.query_text_pre) + 14, CHARINDEX(N'Object Id', kheb.query_text_pre) - (CHARINDEX(N'Database Id = ', kheb.query_text_pre) + 14))))
                     )
                THEN
                    (
                        SELECT
                            [processing-instruction(query)] =
                                REPLACE(ISNULL
                                (
                                    OBJECT_SCHEMA_NAME
                                    (
                                            SUBSTRING
                                            (
                                                kheb.query_text_pre,
                                                CHARINDEX(N'Object Id = ', kheb.query_text_pre) + 12,
                                                LEN(kheb.query_text_pre) - (CHARINDEX(N'Object Id = ', kheb.query_text_pre) + 12)
                                            )
                                            ,
                                            SUBSTRING
                                            (
                                                kheb.query_text_pre,
                                                CHARINDEX(N'Database Id = ', kheb.query_text_pre) + 14,
                                                CHARINDEX(N'Object Id', kheb.query_text_pre) - (CHARINDEX(N'Database Id = ', kheb.query_text_pre) + 14)
                                            )
                                    ) +
                                    N'.' +
                                    OBJECT_NAME
                                    (
                                         SUBSTRING
                                         (
                                             kheb.query_text_pre,
                                             CHARINDEX(N'Object Id = ', kheb.query_text_pre) + 12,
                                             LEN(kheb.query_text_pre) - (CHARINDEX(N'Object Id = ', kheb.query_text_pre) + 12)
                                         )
                                         ,
                                         SUBSTRING
                                         (
                                             kheb.query_text_pre,
                                             CHARINDEX(N'Database Id = ', kheb.query_text_pre) + 14,
                                             CHARINDEX(N'Object Id', kheb.query_text_pre) - (CHARINDEX(N'Database Id = ', kheb.query_text_pre) + 14)
                                         )
                                    ),
                                    kheb.query_text_pre
                                ) COLLATE Latin1_General_BIN2, N'?>', N'? >')
                        FOR XML
                            PATH(N''),
                            TYPE
                    )
                ELSE
                    (
                        SELECT
                            [processing-instruction(query)] =
                                REPLACE(kheb.query_text_pre COLLATE Latin1_General_BIN2, N'?>', N'? >')
                        FOR XML
                            PATH(N''),
                            TYPE
                    )
            END
    ) AS qt
    OPTION(RECOMPILE);
END TRY
BEGIN CATCH
    IF ERROR_NUMBER() <> 1222
    BEGIN
        THROW;
    END;

    UPDATE
        kheb
    SET
        kheb.query_text =
            (
                SELECT
                    [processing-instruction(query)] =
                        REPLACE(kheb.query_text_pre COLLATE Latin1_General_BIN2, N'?>', N'? >')
                FOR XML
                    PATH(N''),
                    TYPE
            )
    FROM #blocks AS kheb
    OPTION(RECOMPILE);
END CATCH;

IF @lock_timeout_changed = 1
BEGIN
    SET LOCK_TIMEOUT -1;
    SET @lock_timeout_changed = 0;
END;

IF @debug = 1
BEGIN
    RAISERROR('Updating #blocks contentious_object column', 0, 1) WITH NOWAIT;
END;

/*
Resolve the contended object from wait_resource. The blocked_process_report event's
object_id is unreliable for KEY/PAGE/RID lock waits (it reports 0 or a non-object id),
so decode the lock resource string instead:
    KEY:    db:hobt (hash)    -> sys.partitions(hobt_id) -> object_id (per contended db)
    HOBT:   db:hobt           -> as KEY
    ROWGROUP: db:hobt:group   -> as KEY
    OBJECT: db:objid[:part]   -> object_id directly
    PAGE:   db:file:page      -> sys.dm_db_page_info -> object_id (2019+, VIEW DATABASE STATE)
    RID:    db:file:page:slot -> as PAGE
DATABASE has no object, so its row says 'Database: ' and the name.
Anything else (XACT, METADATA, APPLICATION, ...) has no user object and
keeps the 'Unresolved' sentinel the findings/output logic depends on. Compound resources
('XACT: ... KEY: ...') resolve off the embedded KEY/PAGE token. The resolved value stays
plain schema.object so the @object_name filter still matches. The owner of a page
is read now, not when the report was made, so a PAGE or RID name that the victim's
statement does not confirm gets the 'Unresolved' label with the owner in it.
*/

/* Classify by the resolvable token (prefers an embedded KEY/PAGE in a compound resource). */
UPDATE
    b
SET
    b.lock_type =
        CASE
            WHEN b.wait_resource LIKE N'%KEY: %'    THEN 'KEY'
            WHEN b.wait_resource LIKE N'%OBJECT: %' THEN 'OBJECT'
            WHEN b.wait_resource LIKE N'%RID: %'    THEN 'RID'
            WHEN b.wait_resource LIKE N'%PAGE: %'   THEN 'PAGE'
            WHEN b.wait_resource LIKE N'%HOBT: %'   THEN 'HOBT'
            WHEN b.wait_resource LIKE N'%ROWGROUP: %' THEN 'ROWGROUP'
            ELSE LEFT(UPPER(LEFT(b.wait_resource, CHARINDEX(N':', b.wait_resource + N':') - 1)), 32)
        END
FROM #blocks AS b
WHERE b.wait_resource IS NOT NULL
AND   b.wait_resource <> N''
OPTION(RECOMPILE);

/* Fragment after the '<type>: ' prefix (resolvable types only). */
UPDATE
    b
SET
    b.frag =
        SUBSTRING
        (
            b.wait_resource,
            CHARINDEX(b.lock_type + N': ', b.wait_resource) + LEN(b.lock_type) + 2,
            1024
        )
FROM #blocks AS b
WHERE b.lock_type IN ('KEY', 'OBJECT', 'RID', 'PAGE', 'HOBT', 'ROWGROUP')
OPTION(RECOMPILE);

/* Database id = first token of the fragment. */
UPDATE
    b
SET
    b.resource_database_id =
        TRY_CONVERT(integer, LEFT(b.frag, CHARINDEX(N':', b.frag + N':') - 1))
FROM #blocks AS b
WHERE b.frag IS NOT NULL
OPTION(RECOMPILE);

/*
A report can be read after its database is dropped and the id reused.
Use the id only when it still has the name the report gives for it.
*/
UPDATE
    b
SET
    b.resource_database_id = NULL
FROM #blocks AS b
WHERE
(
      b.resource_database_id = b.database_id
  AND ISNULL(DB_NAME(b.resource_database_id), N'') <> b.database_name
)
OR
(
      b.resource_database_id = b.currentdbid
  AND b.resource_database_id <> ISNULL(b.database_id, 0)
  AND ISNULL(DB_NAME(b.resource_database_id), N'') <> b.currentdbname
)
OPTION(RECOMPILE);

/* KEY, HOBT, ROWGROUP: hobt id is token 2, up to a space, a colon, or the end. */
UPDATE
    b
SET
    b.resource_hobt_id =
        TRY_CONVERT(bigint, LEFT(r.rest, PATINDEX(N'%[ :]%', r.rest + N' ') - 1))
FROM #blocks AS b
CROSS APPLY
(
    SELECT
        rest = LTRIM(SUBSTRING(b.frag, CHARINDEX(N':', b.frag) + 1, 1024))
) AS r
WHERE b.lock_type IN ('KEY', 'HOBT', 'ROWGROUP')
OPTION(RECOMPILE);

/* OBJECT: object id is token 2. */
UPDATE
    b
SET
    b.resource_object_id =
        TRY_CONVERT(integer, LEFT(r.rest, CHARINDEX(N':', r.rest + N':') - 1))
FROM #blocks AS b
CROSS APPLY
(
    SELECT
        rest = SUBSTRING(b.frag, CHARINDEX(N':', b.frag) + 1, 1024)
) AS r
WHERE b.lock_type = 'OBJECT'
OPTION(RECOMPILE);

/* PAGE / RID: file id is token 2, page id is token 3. */
UPDATE
    b
SET
    b.resource_file_id =
        TRY_CONVERT(integer, LEFT(r.rest, CHARINDEX(N':', r.rest + N':') - 1)),
    b.resource_page_id =
        TRY_CONVERT(bigint, LEFT(p.rest2, CHARINDEX(N':', p.rest2 + N':') - 1))
FROM #blocks AS b
CROSS APPLY
(
    SELECT
        rest = SUBSTRING(b.frag, CHARINDEX(N':', b.frag) + 1, 1024)
) AS r
CROSS APPLY
(
    SELECT
        rest2 = SUBSTRING(r.rest, CHARINDEX(N':', r.rest) + 1, 1024)
) AS p
WHERE b.lock_type IN ('PAGE', 'RID')
OPTION(RECOMPILE);

/* KEY / HOBT / ROWGROUP -> object_id via sys.partitions, per contended database (no cross-db form of the view). */
SET @key_resolution_dbs =
    CURSOR
    LOCAL FAST_FORWARD
    FOR
    SELECT DISTINCT
        b.resource_database_id
    FROM #blocks AS b
    WHERE b.lock_type IN ('KEY', 'HOBT', 'ROWGROUP')
    AND   b.resource_database_id IS NOT NULL
    AND   b.resource_hobt_id IS NOT NULL;

OPEN @key_resolution_dbs;
FETCH NEXT FROM @key_resolution_dbs INTO @resolve_database_id;
WHILE @@FETCH_STATUS = 0
BEGIN
    IF DB_NAME(@resolve_database_id) IS NOT NULL
    AND DATABASEPROPERTYEX(DB_NAME(@resolve_database_id), 'Status') = N'ONLINE'
    BEGIN
        SET @resolve_sql = N'
        BEGIN TRY
            UPDATE
                b
            SET
                b.resource_object_id = p.object_id
            FROM #blocks AS b
            JOIN ' + QUOTENAME(DB_NAME(@resolve_database_id)) + N'.sys.partitions AS p
              ON p.hobt_id = b.resource_hobt_id
            WHERE b.lock_type IN (''KEY'', ''HOBT'', ''ROWGROUP'')
            AND   b.resource_database_id = @resolve_database_id
            OPTION(RECOMPILE);
        END TRY
        BEGIN CATCH
            /* no metadata access to the database -> leave for labeling */
        END CATCH;';

        EXECUTE sys.sp_executesql
            @resolve_sql,
          N'@resolve_database_id integer',
            @resolve_database_id;
    END;
    FETCH NEXT FROM @key_resolution_dbs INTO @resolve_database_id;
END;

/* PAGE / RID -> object_id via sys.dm_db_page_info (2019+ or Azure SQL DB; needs VIEW DATABASE
   STATE, so TRY/CATCH per database). @product_version reads 12 on Azure SQL DB regardless of
   engine, so @azure carries the gate there. */
IF @product_version >= 15
OR @azure = 1
BEGIN
    SET @page_resolution_dbs =
        CURSOR
        LOCAL FAST_FORWARD
        FOR
        SELECT DISTINCT
            b.resource_database_id
        FROM #blocks AS b
        WHERE b.lock_type IN ('PAGE', 'RID')
        AND   b.resource_database_id IS NOT NULL
        AND   b.resource_page_id IS NOT NULL;

    OPEN @page_resolution_dbs;
    FETCH NEXT FROM @page_resolution_dbs INTO @resolve_database_id;
    WHILE @@FETCH_STATUS = 0
    BEGIN
        IF DB_NAME(@resolve_database_id) IS NOT NULL
        AND DATABASEPROPERTYEX(DB_NAME(@resolve_database_id), 'Status') = N'ONLINE'
        BEGIN
            /*
            One DMV call per distinct page, each in its own TRY/CATCH.
            dm_db_page_info RAISES for a deallocated or out-of-range
            page rather than returning NULL, so the previous set-based
            CROSS APPLY died on the first bad page and its CATCH
            swallowed the whole database's resolution — one stale page
            left every other page in that database unresolved. Per-page,
            a bad page loses only itself.
            */
            SET @page_resolution_pages =
                CURSOR
                LOCAL FAST_FORWARD
                FOR
                SELECT DISTINCT
                    b.resource_file_id,
                    b.resource_page_id
                FROM #blocks AS b
                WHERE b.lock_type IN ('PAGE', 'RID')
                AND   b.resource_database_id = @resolve_database_id
                AND   b.resource_file_id IS NOT NULL
                AND   b.resource_page_id IS NOT NULL;

            OPEN @page_resolution_pages;
            FETCH NEXT FROM @page_resolution_pages INTO @resolve_file_id, @resolve_page_id;
            WHILE @@FETCH_STATUS = 0
            BEGIN
                SET @resolve_object_id = NULL;
                SET @resolve_sql = N'
                BEGIN TRY
                    SELECT
                        @resolve_object_id = pi.object_id
                    FROM sys.dm_db_page_info(@resolve_database_id, @resolve_file_id, @resolve_page_id, ''LIMITED'') AS pi;
                END TRY
                BEGIN CATCH
                    /* no VIEW DATABASE STATE / page reallocated -> leave this page for labeling */
                END CATCH;';

                EXECUTE sys.sp_executesql
                    @resolve_sql,
                  N'@resolve_database_id integer,
                    @resolve_file_id integer,
                    @resolve_page_id bigint,
                    @resolve_object_id integer OUTPUT',
                    @resolve_database_id,
                    @resolve_file_id,
                    @resolve_page_id,
                    @resolve_object_id OUTPUT;

                IF @resolve_object_id IS NOT NULL
                BEGIN
                    UPDATE
                        b
                    SET
                        b.resource_object_id = @resolve_object_id
                    FROM #blocks AS b
                    WHERE b.lock_type IN ('PAGE', 'RID')
                    AND   b.resource_database_id = @resolve_database_id
                    AND   b.resource_file_id = @resolve_file_id
                    AND   b.resource_page_id = @resolve_page_id;
                END;

                FETCH NEXT FROM @page_resolution_pages INTO @resolve_file_id, @resolve_page_id;
            END;
        END;
        FETCH NEXT FROM @page_resolution_dbs INTO @resolve_database_id;
    END;
END;

/* Format (plain schema.object so the @object_name filter still matches) + label. Order:
   wait_resource-decoded object, then the event object_id (the previous behavior) as a fallback,
   then the database for a DATABASE lock, then the 'Unresolved' sentinel the findings/output
   logic keys on. */
/*
The name lookups below wait behind a schema modification lock the same way
the query_text ones do, so the same one second cap applies. The fallback
labels the row with the object id instead of its name, and keeps the
database and lock type the usual label carries.
*/
IF @@LOCK_TIMEOUT = -1
BEGIN
    SET LOCK_TIMEOUT 1000;
    SET @lock_timeout_changed = 1;
END;

DECLARE
    @name_timeouts integer = 0,
    @name_database_id integer,
    @name_object_id integer;

BEGIN TRY
    UPDATE
        b
    SET
        b.contentious_object =
            COALESCE
            (
                CASE
                    WHEN b.resource_object_id > 0
                    AND  b.resource_database_id IS NOT NULL
                    AND  OBJECT_NAME(b.resource_object_id, b.resource_database_id) IS NOT NULL
                    THEN CONCAT
                         (
                             OBJECT_SCHEMA_NAME(b.resource_object_id, b.resource_database_id),
                             N'.',
                             OBJECT_NAME(b.resource_object_id, b.resource_database_id)
                         )
                END,
                CASE
                    WHEN b.object_id > 0
                    AND  DB_NAME(b.database_id) = b.database_name
                    AND  OBJECT_NAME(b.object_id, b.database_id) IS NOT NULL
                    /* a KEY or HOBT report's object_id can be a number that is a system table's id */
                    AND
                    (
                         ISNULL(b.lock_type, '') NOT IN ('KEY', 'HOBT')
                      OR OBJECT_SCHEMA_NAME(b.object_id, b.database_id) <> N'sys'
                    )
                    THEN CONCAT
                         (
                             OBJECT_SCHEMA_NAME(b.object_id, b.database_id),
                             N'.',
                             OBJECT_NAME(b.object_id, b.database_id)
                         )
                END,
                CASE
                    WHEN b.lock_type = 'DATABASE'
                    THEN N'Database: ' + b.database_name
                END,
                N'Unresolved: ' +
                CASE
                    WHEN b.lock_type IS NULL
                    THEN N''
                    ELSE LOWER(b.lock_type) + N' lock, '
                END +
                N'database: ' + ISNULL(b.database_name, N'unknown')
            )
    FROM #blocks AS b
    OPTION(RECOMPILE);
END TRY
BEGIN CATCH
    IF ERROR_NUMBER() <> 1222
    BEGIN
        THROW;
    END;

    /*
    One locked object fails the whole set based UPDATE, so look the names
    up one at a time and lose only the locked ones. After five time-outs the
    rest are not tried, which bounds the total wait.
    lookup_state: 0 = not looked up, 1 = done, 2 = timed out.
    */
    SELECT DISTINCT
        n.database_id,
        n.object_id,
        object_name = CONVERT(nvarchar(261), NULL),
        lookup_state = CONVERT(tinyint, 0)
    INTO #object_names
    FROM #blocks AS b
    CROSS APPLY
    (
        VALUES
            (b.resource_database_id, b.resource_object_id),
            (CASE WHEN DB_NAME(b.database_id) = b.database_name THEN b.database_id END, b.object_id)
    ) AS n (database_id, object_id)
    WHERE n.object_id > 0
    AND   n.database_id IS NOT NULL
    OPTION(RECOMPILE);

    /* the caller can have a longer time-out of its own: then stop at the first one */
    IF @@LOCK_TIMEOUT > 1000
    BEGIN
        SET @name_timeouts = 4;
    END;

    WHILE @name_timeouts < 5
    BEGIN
        SELECT
            @name_database_id = NULL,
            @name_object_id = NULL;

        SELECT TOP (1)
            @name_database_id = o.database_id,
            @name_object_id = o.object_id
        FROM #object_names AS o
        WHERE o.lookup_state = 0
        OPTION(RECOMPILE);

        IF @name_object_id IS NULL
        BEGIN
            BREAK;
        END;

        BEGIN TRY
            UPDATE
                o
            SET
                o.object_name =
                    CASE
                        WHEN OBJECT_NAME(o.object_id, o.database_id) IS NOT NULL
                        THEN CONCAT
                             (
                                 OBJECT_SCHEMA_NAME(o.object_id, o.database_id),
                                 N'.',
                                 OBJECT_NAME(o.object_id, o.database_id)
                             )
                    END,
                o.lookup_state = 1
            FROM #object_names AS o
            WHERE o.database_id = @name_database_id
            AND   o.object_id = @name_object_id
            OPTION(RECOMPILE);
        END TRY
        BEGIN CATCH
            IF ERROR_NUMBER() <> 1222
            BEGIN
                THROW;
            END;

            SET @name_timeouts += 1;

            UPDATE
                o
            SET
                o.lookup_state = 2
            FROM #object_names AS o
            WHERE o.database_id = @name_database_id
            AND   o.object_id = @name_object_id
            OPTION(RECOMPILE);
        END CATCH;
    END;

    UPDATE
        b
    SET
        b.contentious_object =
            CASE
                WHEN r.lookup_state = 1
                AND  r.object_name IS NOT NULL
                THEN r.object_name
                WHEN ISNULL(r.lookup_state, 1) = 1
                AND  e.object_name IS NOT NULL
                AND  (ISNULL(b.lock_type, '') NOT IN ('KEY', 'HOBT') OR e.object_name NOT LIKE N'sys.%')
                THEN e.object_name
                WHEN b.lock_type = 'DATABASE'
                AND  b.database_name IS NOT NULL
                THEN N'Database: ' + b.database_name
                ELSE
                    N'Unresolved: ' +
                    CASE
                        WHEN b.lock_type IS NULL
                        THEN N''
                        ELSE LOWER(b.lock_type) + N' lock, '
                    END +
                    CASE
                        WHEN r.lookup_state <> 1
                        THEN N'object id: ' + CONVERT(nvarchar(20), r.object_id) + N' (name lookup timed out), '
                        WHEN e.lookup_state <> 1
                        THEN N'object id: ' + CONVERT(nvarchar(20), e.object_id) + N' (name lookup timed out), '
                        ELSE N''
                    END +
                    N'database: ' + ISNULL(b.database_name, N'unknown')
            END
    FROM #blocks AS b
    LEFT JOIN #object_names AS r
      ON  r.database_id = b.resource_database_id
      AND r.object_id = b.resource_object_id
    LEFT JOIN #object_names AS e
      ON  e.database_id = b.database_id
      AND e.object_id = b.object_id
      AND DB_NAME(b.database_id) = b.database_name
    OPTION(RECOMPILE);

    IF  @object_name IS NOT NULL
    AND EXISTS
    (
        SELECT
            1/0
        FROM #object_names AS o
        WHERE o.lookup_state <> 1
    )
    BEGIN
        RAISERROR('A name lookup timed out on a locked object, so the @object_name filter can miss rows. Run again when the schema change on that object has finished.', 10, 1) WITH NOWAIT;
    END;
END CATCH;

IF @lock_timeout_changed = 1
BEGIN
    SET LOCK_TIMEOUT -1;
    SET @lock_timeout_changed = 0;
END;

/*
A page can go to another table after the report. The report has no object for
a PAGE or RID lock, so the name counts only when the victim's input buffer or
one of its cached statements has the table name in it as a whole word. Other
names say that they are the owner at the time of the run, and the @object_name
filter keeps those rows.
*/
SELECT
    b.block_id,
    table_name =
        N'%[^a-z0-9_@#$]' +
        REPLACE(REPLACE(REPLACE(
            SUBSTRING(b.contentious_object, CHARINDEX(N'.', b.contentious_object) + 1, 4000),
            N'[', N'[[]'), N'%', N'[%]'), N'_', N'[_]') +
        N'[^a-z0-9_@#$]%',
    is_confirmed = CONVERT(bit, 0)
INTO #page_owners
FROM #blocks AS b
WHERE b.lock_type IN ('PAGE', 'RID')
AND   b.activity = 'blocked'
AND   b.resource_object_id > 0
AND   b.resource_object_id <> ISNULL(b.object_id, 0)
AND
(
      b.contentious_object NOT LIKE N'Unresolved%'
   OR b.contentious_object LIKE N'%(name lookup timed out)%'
)
OPTION(RECOMPILE);

UPDATE
    po
SET
    po.is_confirmed = 1
FROM #page_owners AS po
JOIN #blocks AS b
  ON b.block_id = po.block_id
WHERE N' ' + b.blocked_process_report.value('(/event/data/value/blocked-process-report/blocked-process/process/inputbuf/text())[1]', 'nvarchar(max)') + N' '
      LIKE po.table_name COLLATE Latin1_General_100_CI_AS
OPTION(RECOMPILE);

IF EXISTS
(
    SELECT
        1/0
    FROM #page_owners AS po
    WHERE po.is_confirmed = 0
)
BEGIN
    IF @@LOCK_TIMEOUT = -1
    BEGIN
        SET LOCK_TIMEOUT 1000;
        SET @lock_timeout_changed = 1;
    END;

    BEGIN TRY
        SELECT DISTINCT
            po.block_id,
            sql_handle =
                CONVERT(varbinary(64), n.c.value('@sqlhandle', 'varchar(130)'), 1),
            stmtstart =
                ISNULL(n.c.value('@stmtstart', 'integer'), 0),
            stmtend =
                ISNULL(n.c.value('@stmtend', 'integer'), -1)
        INTO #page_frames
        FROM #page_owners AS po
        JOIN #blocks AS b
          ON b.block_id = po.block_id
        CROSS APPLY b.blocked_process_report.nodes('/event/data/value/blocked-process-report/blocked-process/process/executionStack/frame[not(@sqlhandle = "0x0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000")]') AS n(c)
        WHERE po.is_confirmed = 0
        OPTION(RECOMPILE);

        SELECT
            h.sql_handle,
            text = t.text
        INTO #page_texts
        FROM
        (
            SELECT DISTINCT
                pf.sql_handle
            FROM #page_frames AS pf
            WHERE pf.sql_handle IS NOT NULL
        ) AS h
        CROSS APPLY sys.dm_exec_sql_text(h.sql_handle) AS t
        OPTION(RECOMPILE);

        UPDATE
            po
        SET
            po.is_confirmed = 1
        FROM #page_owners AS po
        WHERE po.is_confirmed = 0
        AND   EXISTS
        (
            SELECT
                1/0
            FROM #page_frames AS pf
            JOIN #page_texts AS pt
              ON pt.sql_handle = pf.sql_handle
            WHERE pf.block_id = po.block_id
            AND   N' ' +
                  SUBSTRING
                  (
                      pt.text,
                      pf.stmtstart / 2 + 1,
                      CASE
                          WHEN pf.stmtend < pf.stmtstart
                          THEN 2147483647
                          ELSE (pf.stmtend - pf.stmtstart) / 2 + 1
                      END
                  ) +
                  N' ' LIKE po.table_name COLLATE Latin1_General_100_CI_AS
        )
        OPTION(RECOMPILE);
    END TRY
    BEGIN CATCH
        /* no statement text -> the names stay unconfirmed */
        IF @debug = 1 BEGIN PRINT ERROR_MESSAGE(); END;
    END CATCH;

    IF @lock_timeout_changed = 1
    BEGIN
        SET LOCK_TIMEOUT -1;
        SET @lock_timeout_changed = 0;
    END;
END;

UPDATE
    b
SET
    b.object_is_uncertain =
        CASE
            WHEN @object_name LIKE N'Unresolved%'
            OR   @object_name LIKE N'Database: %'
            THEN 0
            ELSE 1
        END,
    b.contentious_object =
        CASE
            WHEN b.contentious_object LIKE N'Unresolved%'
            THEN REPLACE(b.contentious_object, N' lock, object id: ', N' lock, owner at the time of the run: object id ')
            ELSE N'Unresolved: ' +
                 LOWER(b.lock_type) +
                 N' lock, owner at the time of the run: ' +
                 b.contentious_object +
                 N', database: ' +
                 ISNULL(b.database_name, N'unknown')
        END
FROM #blocks AS b
JOIN #page_owners AS po
  ON po.block_id = b.block_id
WHERE po.is_confirmed = 0
OPTION(RECOMPILE);

IF  @object_name IS NOT NULL
AND EXISTS
(
    SELECT
        1/0
    FROM #blocks AS b
    WHERE b.object_is_uncertain = 1
)
BEGIN
    RAISERROR('Nothing in some page and row lock reports confirms the table, so @object_name does not filter them out. Their contentious_object starts with Unresolved and has the owner of the page at the time of the run.', 10, 1) WITH NOWAIT;
END;

/*
A blocker in the middle of a chain waits on the object its own blocker
holds, so decoding its own wait_resource names the wrong object: its
victims were counted under the table it was waiting on, not the one it
holds. A blocking row always takes the object from its paired blocked row
(same report, same blocker and victim), whether or not it resolved on its
own.
*/
UPDATE
    blocking_row
SET
    blocking_row.contentious_object = blocked_row.contentious_object,
    blocking_row.object_is_uncertain = blocked_row.object_is_uncertain
FROM #blocks AS blocking_row
JOIN #blocks AS blocked_row
  ON  blocked_row.monitor_loop = blocking_row.monitor_loop
  AND blocked_row.blocking_desc = blocking_row.blocking_desc
  AND blocked_row.blocked_desc = blocking_row.blocked_desc
  AND blocked_row.activity = 'blocked'
WHERE blocking_row.activity = 'blocking'
OPTION(RECOMPILE);

/*
Inherit the victim's resolved object onto its paired lead-blocker row.
The blocker legitimately has no waitresource to decode — it holds the
lock rather than waiting on it — and its event-level object_id is
unreliable for KEY/RID/PAGE locks, so its row fell through to the
Unresolved sentinel even though the paired victim row in the SAME
report already named the exact object. Left unpaired, one physical
contention showed up TWICE in the per-object rollups: once under the
real object and once under Unresolved.
*/
UPDATE
    unresolved
SET
    unresolved.contentious_object = resolved.contentious_object,
    unresolved.object_is_uncertain = resolved.object_is_uncertain
FROM #blocks AS unresolved
JOIN #blocks AS resolved
  ON  resolved.monitor_loop = unresolved.monitor_loop
  AND resolved.blocking_desc = unresolved.blocking_desc
  AND resolved.blocked_desc = unresolved.blocked_desc
  AND resolved.contentious_object NOT LIKE N'Unresolved%'
WHERE unresolved.contentious_object LIKE N'Unresolved%'
OPTION(RECOMPILE);

/*
A login without metadata access in a database can't read the object names
there, so the @object_name filter leaves those rows out. Say how many and
where. SELECT on the whole database shows the names of its tables too.
Lookups that timed out have their own message above.
*/
IF  @object_name IS NOT NULL
AND @object_name NOT LIKE N'Unresolved%'
AND @object_name NOT LIKE N'Database: %'
AND ISNULL(IS_SRVROLEMEMBER(N'sysadmin'), 0) = 0
BEGIN
    DECLARE
        @unread_rows integer = 0,
        @unread_databases nvarchar(4000) = N'';

    SELECT DISTINCT
        b.monitor_loop,
        b.blocking_desc,
        b.blocked_desc,
        d.database_name
    INTO #unread_names
    FROM #blocks AS b
    CROSS APPLY
    (
        SELECT
            database_name =
                DB_NAME
                (
                    CASE
                        WHEN b.resource_database_id IS NOT NULL
                        THEN b.resource_database_id
                        WHEN b.object_id > 0
                        AND  DB_NAME(b.database_id) = b.database_name
                        THEN b.database_id
                    END
                )
    ) AS d
    WHERE b.activity = 'blocked'
    AND   b.contentious_object LIKE N'Unresolved%'
    AND   b.contentious_object NOT LIKE N'%(name lookup timed out)%'
    /*the results keep these rows*/
    AND   b.object_is_uncertain = 0
    /*only locks that lead to an object*/
    AND
    (
         b.resource_object_id > 0
      OR b.object_id > 0
      OR b.resource_hobt_id IS NOT NULL
      OR
      (
            b.resource_page_id IS NOT NULL
        AND (@product_version >= 15 OR @azure = 1)
      )
    )
    AND   DATABASEPROPERTYEX(d.database_name, 'Status') = N'ONLINE'
    AND   ISNULL(HAS_PERMS_BY_NAME(QUOTENAME(d.database_name), N'DATABASE', N'VIEW DEFINITION'), 0) = 0
    AND   ISNULL(HAS_PERMS_BY_NAME(QUOTENAME(d.database_name), N'DATABASE', N'SELECT'), 0) = 0
    OPTION(RECOMPILE);

    /*the same rows that the results below would list*/
    SELECT
        @unread_rows = COUNT_BIG(*)
    FROM
    (
        SELECT DISTINCT
            b.transaction_id,
            b.spid,
            b.ecid,
            b.activity,
            b.contentious_object,
            b.wait_id
        FROM #blocks AS b
        WHERE EXISTS
        (
            SELECT
                1/0
            FROM #unread_names AS un
            WHERE un.monitor_loop = b.monitor_loop
            AND   un.blocking_desc = b.blocking_desc
            AND   un.blocked_desc = b.blocked_desc
        )
    ) AS b
    OPTION(RECOMPILE);

    IF @unread_rows > 0
    BEGIN
        SELECT
            @unread_databases =
                STUFF
                (
                    (
                        SELECT DISTINCT
                            N', ' +
                            un.database_name
                        FROM #unread_names AS un
                        FOR
                            XML
                            PATH(N''),
                            TYPE
                    ).value(N'./text()[1]', N'nvarchar(4000)'),
                    1,
                    2,
                    N''
                )
        OPTION(RECOMPILE);

        RAISERROR(N'Warning: %d rows were left out because this login can not read the name of their object, so blocking on %s can be missing. The login needs a user with VIEW DEFINITION in each of these databases, or CONNECT ANY DATABASE and VIEW ANY DEFINITION: %s', 10, 1, @unread_rows, @object_name, @unread_databases) WITH NOWAIT;
    END;
END;

CREATE INDEX
    block_id
ON #blocks
    (block_id);

/*
Either return results or log to a table.
The sorts only carry narrow columns, and the loop join reads the wide columns
and the XML in that order: a sort that carries them asks for about 110 KB of
memory for each report.
*/
SET @dsql = N'
SELECT
    blocked_process_report =
        ''blocked_process_report'',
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
    b.client_option_1,
    b.client_option_2,
    b.wait_resource,
    b.priority,
    b.log_used,
    b.client_app,
    b.host_name,
    b.login_name,
    b.transaction_id,
    blocked_process_report_xml =
        b.blocked_process_report{event_time_utc_column}
FROM
(
    SELECT
        b.block_id,
        b.loop_time_utc,
        b.monitor_loop,
        b.sort_order,
        activity_order =
            CASE
                WHEN b.activity = ''blocking''
                THEN -1
                ELSE +1
            END,
        b.spid,
        b.ecid,
        b.transaction_id,
        b.wait_id,
        b.contentious_object,
        b.event_time_utc,
        /*
        The newest report of each wait and blocker, with both of its rows.
        wait_id has the victim and its transaction in it. The transaction of
        the blocker is not a key: a session can hold a lock through several.
        */
        n =
            ROW_NUMBER() OVER
            (
                PARTITION BY
                    b.wait_id,
                    b.blocking_desc,
                    b.activity,
                    b.contentious_object
                ORDER BY
                    b.event_time_utc DESC,
                    b.event_id DESC
            )
    FROM #blocks AS b
) AS bs
JOIN #blocks AS b
  ON b.block_id = bs.block_id
WHERE bs.n = 1
AND  (bs.contentious_object = @object_name
      OR b.object_is_uncertain = 1
      OR @object_name IS NULL)';

/* Add the WHERE clause only for table logging */
IF @log_to_table = 1
BEGIN
    /*
    The fallback is the window start in UTC, the same domain as the
    watermark. @start_date has already been shifted to UTC, and when
    the caller relied on the defaults it is the proc's own seven days
    back.
    */
    DECLARE
        @start_date_fallback datetime2(7) = @start_date;

    /*
    Substituting into a separate variable keeps @mdsql a pristine
    template — the old code REPLACEd the name in and then tried to
    REPLACE it back out afterwards, which breaks the template forever
    if the table name happens to contain the placeholder text. The
    literal placeholder gets the quote-doubled name because it lands
    inside a quoted string; the identifier position takes it raw.
    */
    SET @mdsql_execute =
        REPLACE
        (
            REPLACE
            (
                @mdsql,
                '{table_check_literal}',
                REPLACE(@log_table_blocking, N'''', N'''''')
            ),
            '{table_check}',
            @log_table_blocking
        );

    IF @debug = 1 BEGIN PRINT @mdsql_execute; END;

    EXECUTE sys.sp_executesql
        @mdsql_execute,
      N'@max_event_time datetime2(7) OUTPUT,
        @fallback_date datetime2(7)',
        @max_event_time OUTPUT,
        @fallback_date = @start_date_fallback;

    /*Events that were logged before the ring buffer removed them are not missing*/
    IF  @ring_events_removed > 0
    AND @ring_oldest_event > @max_event_time
    BEGIN
        RAISERROR(N'Warning: the ring buffer of session %s was full and removed %I64d older events, so reports from before %s UTC may not be logged. Run this more often, or use a larger ring buffer or an event_file target.', 10, 1, @session_name, @ring_events_removed, @ring_oldest_event_msg) WITH NOWAIT;
    END;

    SET @dsql += N'
AND   bs.event_time_utc > @max_event_time';
END;

/* Add the ORDER BY clause */
SET @dsql += N'
ORDER BY
    bs.loop_time_utc,
    bs.monitor_loop,
    bs.sort_order,
    bs.activity_order,
    bs.spid,
    bs.ecid,
    bs.transaction_id,
    bs.wait_id,
    bs.block_id /*unique per row*/
OPTION(RECOMPILE, LOOP JOIN, FORCE ORDER);';

/* Handle table logging */
IF @log_to_table = 1
BEGIN
    SET @insert_sql = N'
INSERT INTO
    ' + @log_table_blocking + N'
(
    blocked_process_report,
    event_time,
    database_name,
    currentdbname,
    contentious_object,
    activity,
    blocking_tree,
    spid,
    ecid,
    query_text,
    wait_time_ms,
    status,
    isolation_level,
    lock_mode,
    resource_owner_type,
    transaction_count,
    transaction_name,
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
    transaction_id,
    blocked_process_report_xml,
    event_time_utc
)' +
    REPLACE
    (
        @dsql,
        N'{event_time_utc_column}',
        N',
    b.event_time_utc'
    );

    IF @debug = 1 BEGIN PRINT @insert_sql; END;

    EXECUTE sys.sp_executesql
        @insert_sql,
      N'@max_event_time datetime2(7),
        @object_name sysname',
        @max_event_time,
        @object_name;
END;

/* Execute the query for client results */
IF @log_to_table = 0
BEGIN
    /*Only the log table carries event_time_utc*/
    SET @dsql = REPLACE(@dsql, N'{event_time_utc_column}', N'');

    IF @debug = 1 BEGIN PRINT @dsql; END;

    EXECUTE sys.sp_executesql
        @dsql,
      N'@object_name sysname',
        @object_name;
END;

/*
Only run query plan and check stuff
when not logging to a table
*/
IF @log_to_table = 0
BEGIN
    /*
    When the caller only wants the findings rollup, skip gathering and
    returning the execution plans result set entirely and jump straight
    to the blocking rollup below.
    */
    IF @skip_execution_plans = 1
    BEGIN
        GOTO BlockingRollup;
    END;

    /*
    The plan cache needs a permission that reading a table does not. Without
    it, leave the plans out and go on to the findings.
    */
    BEGIN TRY
        SELECT TOP (1)
            @plan_cache_check = deqs.execution_count
        FROM sys.dm_exec_query_stats AS deqs
        OPTION(RECOMPILE);
    END TRY
    BEGIN CATCH
        IF ERROR_NUMBER() NOT IN (229, 262, 297, 300)
        BEGIN
            THROW;
        END;

        SELECT
            @missing_permission =
                CASE
                    WHEN @azure = 1
                    THEN N'VIEW DATABASE STATE permission (on Basic, S0, S1 and elastic pools, the ##MS_ServerStateReader## server role)'
                    WHEN @product_version >= 16
                    THEN N'VIEW SERVER PERFORMANCE STATE permission'
                    ELSE N'VIEW SERVER STATE permission'
                END;

        RAISERROR(N'The execution plans were left out, because reading them needs the %s. Use @skip_execution_plans = 1 to run without them.', 10, 1, @missing_permission) WITH NOWAIT;

        GOTO BlockingRollup;
    END CATCH;

    IF @debug = 1
    BEGIN
        RAISERROR('Inserting #available_plans', 0, 1) WITH NOWAIT;
    END;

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
            query_text =
                b.query_text.value('(processing-instruction())[1]', 'nvarchar(max)'),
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
        AND
        (
            (b.database_name = @database_name
                OR @database_name IS NULL)
         OR (b.currentdbname = @database_name
                OR @database_name IS NULL)
        )
        AND  (b.contentious_object = @object_name
                OR b.object_is_uncertain = 1
                OR @object_name IS NULL)

        UNION ALL

        SELECT
            available_plans =
                'available_plans',
            b.database_name,
            b.database_id,
            b.currentdbname,
            b.currentdbid,
            query_text =
                b.query_text.value('(processing-instruction())[1]', 'nvarchar(max)'),
            sql_handle =
                CONVERT(varbinary(64), n.c.value('@sqlhandle', 'varchar(130)'), 1),
            stmtstart =
                ISNULL(n.c.value('@stmtstart', 'integer'), 0),
            stmtend =
                ISNULL(n.c.value('@stmtend', 'integer'), -1)
        FROM #blocks AS b
        CROSS APPLY b.blocked_process_report.nodes('/event/data/value/blocked-process-report/blocked-process/process/executionStack/frame[not(@sqlhandle = "0x0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000")]') AS n(c)
        WHERE b.activity = 'blocked'
        AND
        (
            (b.database_name = @database_name
                OR @database_name IS NULL)
         OR (b.currentdbname = @database_name
                OR @database_name IS NULL)
        )
        AND  (b.contentious_object = @object_name
                OR b.object_is_uncertain = 1
                OR @object_name IS NULL)
    ) AS b
    OPTION(RECOMPILE);

    IF @debug = 1
    BEGIN
        SELECT
            '#available_plans' AS table_name,
            ap.*
        FROM #available_plans AS ap
        OPTION(RECOMPILE);

        RAISERROR('Inserting #dm_exec_query_stats', 0, 1) WITH NOWAIT;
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
        avg_elapsed_time_ms =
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
                                NULLIF(deqs.last_execution_time, '19000101')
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
        max_worker_time_ms =
            deqs.max_worker_time / 1000.,
        max_elapsed_time_ms =
            deqs.max_elapsed_time / 1000.
    INTO #dm_exec_query_stats
    FROM sys.dm_exec_query_stats AS deqs
    WHERE EXISTS
    (
       SELECT
           1/0
       FROM #available_plans AS ap
       WHERE ap.sql_handle = deqs.sql_handle
    )
    AND deqs.query_hash IS NOT NULL
    OPTION(RECOMPILE);

    IF @debug = 1
    BEGIN
        RAISERROR('Creating index on #dm_exec_query_stats', 0, 1) WITH NOWAIT;
    END;

    CREATE CLUSTERED INDEX
        deqs
    ON #dm_exec_query_stats
    (
        sql_handle,
        plan_handle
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

    EXECUTE sys.sp_executesql
        @plan_sql;

    SELECT
        ap.available_plans,
        ap.database_name,
        ap.currentdbname,
        query_text =
            (
                SELECT
                    [processing-instruction(query)] =
                        REPLACE(ap.query_text COLLATE Latin1_General_BIN2, N'?>', N'? >')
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
        ap.max_worker_time_ms,
        ap.total_elapsed_time_ms,
        ap.avg_elapsed_time_ms,
        ap.max_elapsed_time_ms,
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
        ap.statement_end_offset,
        ap.plan_handle,
        ap.database_id,
        ap.currentdbid,
        query_text_sort = ap.query_text
    INTO #plan_results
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
            c.avg_elapsed_time_ms,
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
            c.query_plan,
            c.has_plan_text,
            c.max_worker_time_ms,
            c.max_elapsed_time_ms
        FROM #available_plans AS ap
        OUTER APPLY
        (
            /*
            A call that crosses databases leaves the caller's plan compiled
            in neither database of the report. Plans from the report's
            databases win. With none, the statement's other plans are shown,
            when they are all from one database: the same text can be cached in
            many databases that have nothing to do with the report.
            */
            SELECT
                x.*
            FROM
            (
                SELECT
                    deqs.*,
                    deps.query_plan,
                    deps.has_plan_text,
                    database_match =
                        CASE WHEN deps.dbid IN (ap.database_id, ap.currentdbid) THEN 1 ELSE 0 END,
                    any_database_match =
                        MAX(CASE WHEN deps.dbid IN (ap.database_id, ap.currentdbid) THEN 1 ELSE 0 END) OVER (),
                    one_database =
                        CASE WHEN MIN(deps.dbid) OVER () = MAX(deps.dbid) OVER () THEN 1 ELSE 0 END
                FROM #dm_exec_query_stats AS deqs
                JOIN #query_plans AS deps
                  ON  deps.plan_handle = deqs.plan_handle
                  AND deps.statement_start_offset = deqs.statement_start_offset
                  AND deps.statement_end_offset = deqs.statement_end_offset
                WHERE deqs.sql_handle = ap.sql_handle
                AND   deqs.statement_start_offset = ap.stmtstart
                AND   deqs.statement_end_offset = ap.stmtend
            ) AS x
            WHERE x.database_match = 1
            OR
            (
                  x.any_database_match = 0
              AND x.one_database = 1
            )
        ) AS c
    ) AS ap
    WHERE ap.has_plan_text = 1
    OPTION(RECOMPILE, LOOP JOIN, HASH JOIN);

    IF EXISTS
    (
        SELECT
            1/0
        FROM #plan_results AS ap
        WHERE ap.query_plan IS NULL
    )
    BEGIN
        RAISERROR('A plan is too deeply nested for the xml type, so its query_plan is NULL. To get it as text: SELECT p.query_plan FROM sys.dm_exec_query_stats AS s CROSS APPLY sys.dm_exec_text_query_plan(s.plan_handle, s.statement_start_offset, s.statement_end_offset) AS p WHERE s.sql_handle = the sql_handle of the row AND s.statement_start_offset = its statement_start_offset;', 10, 1) WITH NOWAIT;
    END;

    SELECT
        ap.available_plans,
        ap.database_name,
        ap.currentdbname,
        ap.query_text,
        ap.query_plan,
        ap.creation_time,
        ap.last_execution_time,
        ap.execution_count,
        ap.executions_per_second,
        ap.total_worker_time_ms,
        ap.avg_worker_time_ms,
        ap.max_worker_time_ms,
        ap.total_elapsed_time_ms,
        ap.avg_elapsed_time_ms,
        ap.max_elapsed_time_ms,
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
    FROM #plan_results AS ap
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
        ap.query_text_sort
    OPTION(RECOMPILE);

    BlockingRollup:

    /*
    Capture the actual date range and report count from what is shown.
    #blocks has one 'blocked' row per blocked process report and per
    blocking process, so a report with two simultaneous blockers has two
    rows. Counting the rows overstated the header (2 reports printed as
    3 total events) and could print "limited to most recent 2" next to
    a count of 3. Count the distinct reports instead: a report is one
    blocked process in one monitor pass at one event time. The old
    count, COUNT_BIG(DISTINCT monitor_loop) over #blocked, counted
    monitor passes (one pass can raise several reports) and was taken
    before the @database_name and @object_name filters, so the header
    counted reports the output did not show. The "limited to most
    recent" note compares @max_blocking_events with the events read,
    before any filter, because that is what the limit applies to.
    #blocking_xml holds one row per event read, which is what the TOP
    limits.
    */
    /* the last possible date and not NULL, so that MIN raises no NULL warning */
    SELECT
        @actual_start_date =
            MIN(CASE WHEN x.first_n = 1 THEN x.event_time ELSE CONVERT(datetime2(7), '99991231') END),
        @actual_end_date =
            MIN(CASE WHEN x.last_n = 1 THEN x.event_time ELSE CONVERT(datetime2(7), '99991231') END),
        @actual_event_count = COUNT_BIG(*)
    FROM
    (
        /*first and last by UTC, shown as local time*/
        SELECT
            d.event_time,
            first_n =
                ROW_NUMBER() OVER
                (
                    ORDER BY
                        d.event_time_utc
                ),
            last_n =
                ROW_NUMBER() OVER
                (
                    ORDER BY
                        d.event_time_utc DESC
                )
        FROM
        (
            SELECT DISTINCT
                b.event_time,
                b.event_time_utc,
                b.monitor_loop,
                b.blocked_desc
            FROM #blocks AS b
            WHERE b.activity = 'blocked'
            AND   b.event_time IS NOT NULL
            AND  (b.contentious_object = @object_name
                  OR b.object_is_uncertain = 1
                  OR @object_name IS NULL)
        ) AS d
    ) AS x;

    SELECT
        @reports_read = COUNT_BIG(*)
    FROM #blocking_xml AS bx;

    /*
    Use original dates if no data found. The originals are NULL when
    the caller relied on the default window, and a NULL here
    concatenated the entire header finding away on an empty capture —
    so fall through to the always-populated defaulted dates. Those are
    shifted to UTC for the XML filter, so shift them back to local time
    to match the event times and the caller's own dates.
    */
    SELECT
        @actual_start_date =
            ISNULL
            (
                @actual_start_date,
                ISNULL
                (
                    @start_date_original,
                    CASE
                        WHEN @server_time_zone IS NOT NULL
                        THEN
                            CONVERT
                            (
                                datetime2(7),
                                @start_date
                                AT TIME ZONE 'UTC'
                                AT TIME ZONE @server_time_zone
                            )
                        ELSE
                            DATEADD(MINUTE, DATEDIFF(MINUTE, GETUTCDATE(), SYSDATETIME()), @start_date)
                    END
                )
            ),
        @actual_end_date =
            ISNULL
            (
                @actual_end_date,
                ISNULL
                (
                    @end_date_original,
                    CASE
                        WHEN @server_time_zone IS NOT NULL
                        THEN
                            CONVERT
                            (
                                datetime2(7),
                                @end_date
                                AT TIME ZONE 'UTC'
                                AT TIME ZONE @server_time_zone
                            )
                        ELSE
                            DATEADD(MINUTE, DATEDIFF(MINUTE, GETUTCDATE(), SYSDATETIME()), @end_date)
                    END
                )
            ),
        @actual_event_count = ISNULL(@actual_event_count, 0);

    IF @debug = 1
    BEGIN
        RAISERROR('Inserting #block_findings, check_id -1', 0, 1) WITH NOWAIT;
    END;

    INSERT
        #block_findings
    (
        check_id,
        database_name,
        object_name,
        finding_group,
        finding,
        sort_order
    )
    SELECT
        check_id = -1,
        database_name = N'erikdarling.com',
        object_name =
            N'sp_HumanEventsBlockViewer version ' +
            CONVERT(nvarchar(30), @version) +
            N'.',
        finding_group = N'https://code.erikdarling.com',
        finding =
            N'blocking events from ' +
            CONVERT(nvarchar(30), @actual_start_date, 126) +
            N' to ' +
            CONVERT(nvarchar(30), @actual_end_date, 126) +
            N' (' + CONVERT(nvarchar(30), @actual_event_count) +
            N' total events' +
            CASE
                WHEN @max_blocking_events > 0
                AND  @reports_read >= @max_blocking_events
                THEN N', limited to most recent ' +
                     CONVERT(nvarchar(30), @max_blocking_events) +
                     N')'
                ELSE N')'
            END +
            N'.' +
            CASE
                WHEN @ring_buffer_truncated = 1
                THEN N' The ring buffer XML was truncated, so the newest events are missing. Use an event_file target.'
                ELSE N''
            END +
            CASE
                WHEN @ring_events_missing = 1
                THEN N' The ring buffer was full and removed ' +
                     CONVERT(nvarchar(30), @ring_events_removed) +
                     N' older events, so any blocking from before ' +
                     @ring_oldest_event_msg +
                     N' UTC is missing.'
                ELSE N''
            END +
            CASE
                WHEN @ring_events_dropped > 0
                THEN N' The ring buffer dropped ' +
                     CONVERT(nvarchar(30), @ring_events_dropped) +
                     N' events since it started, so blocking may be missing.'
                ELSE N''
            END +
            CASE
                WHEN @reports_skipped > 0
                THEN N' ' +
                     CONVERT(nvarchar(30), @reports_skipped) +
                     N' blocked process reports could not be converted to XML and are missing.'
                ELSE N''
            END,
        1;

    IF @debug = 1
    BEGIN
        RAISERROR('Inserting #block_findings, check_id 1', 0, 1) WITH NOWAIT;
    END;

    INSERT
        #block_findings
    (
        check_id,
        database_name,
        object_name,
        finding_group,
        finding,
        sort_order
    )
    SELECT
        check_id =
            1,
        database_name =
            b.database_name,
        object_name =
            N'-',
        finding_group =
            N'Database Locks',
        finding =
            N'The database ' +
            ISNULL(b.database_name, N'unknown') +
            N' has been involved in ' +
            CONVERT(nvarchar(20), COUNT_BIG(DISTINCT b.victim_key)) +
            N' blocking sessions.',
       sort_order =
           ROW_NUMBER() OVER (ORDER BY COUNT_BIG(DISTINCT b.victim_key) DESC)
    FROM #blocks AS b
    /* Genuine lock contention only. Non-lock and self-referential reports are
       counted separately in check_id 10; IS NULL keeps unknown-type rows here
       so nothing is silently dropped. */
    WHERE (b.resource_owner_type = N'LOCK'
           OR b.resource_owner_type IS NULL)
    AND   (b.contentious_object = @object_name
           OR b.object_is_uncertain = 1
           OR @object_name IS NULL)
    GROUP BY
        b.database_name
    OPTION(RECOMPILE);

    IF @debug = 1
    BEGIN
        RAISERROR('Inserting #block_findings, check_id 2', 0, 1) WITH NOWAIT;
    END;

    INSERT
        #block_findings
    (
        check_id,
        database_name,
        object_name,
        finding_group,
        finding,
        sort_order
    )
    SELECT
        check_id =
            2,
        database_name =
            b.database_name,
        object_name =
            b.contentious_object,
        finding_group =
            N'Object Locks',
        finding =
            CASE
                WHEN b.contentious_object LIKE N'Database: %'
                THEN N'The database ' +
                     b.database_name
                WHEN b.contentious_object LIKE N'Unresolved%'
                THEN N'The object ' +
                     b.contentious_object
                ELSE N'The object ' +
                     b.contentious_object +
                     N' in database ' +
                     b.database_name
            END +
            N' has been involved in ' +
            CONVERT(nvarchar(20), COUNT_BIG(DISTINCT b.victim_key)) +
            N' blocking sessions.',
       sort_order =
           ROW_NUMBER() OVER (ORDER BY COUNT_BIG(DISTINCT b.victim_key) DESC)
    FROM #blocks AS b
    /* Genuine lock contention only. Non-lock and self-referential reports are
       counted separately in check_id 10; IS NULL keeps unknown-type rows here
       so nothing is silently dropped. */
    WHERE (b.resource_owner_type = N'LOCK'
           OR b.resource_owner_type IS NULL)
    AND   (b.contentious_object = @object_name
           OR b.object_is_uncertain = 1
           OR @object_name IS NULL)
    GROUP BY
        b.database_name,
        b.contentious_object
    OPTION(RECOMPILE);

    IF @debug = 1
    BEGIN
        RAISERROR('Inserting #block_findings, check_id 3', 0, 1) WITH NOWAIT;
    END;

    INSERT
        #block_findings
    (
        check_id,
        database_name,
        object_name,
        finding_group,
        finding,
        sort_order
    )
    SELECT
        check_id =
            3,
        database_name =
            b.database_name,
        object_name =
            CASE
                WHEN EXISTS
                     (
                         SELECT
                             1/0
                         FROM sys.databases AS d
                         WHERE d.name COLLATE DATABASE_DEFAULT = b.database_name COLLATE DATABASE_DEFAULT
                         AND   d.is_read_committed_snapshot_on = 1
                     )
                THEN N'You already enabled RCSI, but...'
                ELSE N'You Might Need RCSI'
            END,
        finding_group =
            N'Blocking Involving Selects',
        finding =
            N'There have been ' +
            CONVERT(nvarchar(20), COUNT_BIG(DISTINCT CONCAT(b.session_key, N'|', b.transaction_id))) +
            N' select queries involved in blocking sessions in ' +
            ISNULL(b.database_name, N'unknown') +
            N'.',
       sort_order =
           ROW_NUMBER() OVER (ORDER BY COUNT_BIG(DISTINCT CONCAT(b.session_key, N'|', b.transaction_id)) DESC)
    FROM #blocks AS b
    WHERE b.lock_mode IN
          (
              N'S',
              N'IS'
          )
    /*
    Only waits of reads. A write also waits for a S lock: in a foreign key
    check, where it has log records already (a DELETE has none, so it is left
    out by name), and on XACT resources with optimized locking, where it has a
    trancount of 2 and a read has 1. RCSI removes none of these waits. A write
    that is still reading its source has no log records, and RCSI helps it.
    */
    AND   ISNULL(b.log_used, 0) = 0
    AND   ISNULL(b.transaction_name, N'') <> N'DELETE'
    AND
    (
         ISNULL(b.wait_resource, N'') NOT LIKE N'XACT%'
      OR b.transaction_name = N'SELECT'
      OR b.transaction_count < 2
    )
    /*
    RCSI changes nothing for the tasks of the server itself, which have the
    status background. A Service Broker activated procedure has it too, and
    its reads have the transaction name SELECT. Check 6 counts both.
    */
    AND
    (
         ISNULL(b.status, N'') <> N'background'
      OR b.transaction_name = N'SELECT'
    )
    /*
    RCSI changes only reads at read committed. Checks 4 and 5 count repeatable
    read and serializable. A row with no isolation level still counts.
    */
    AND
    (
         ISNULL(b.isolation_level, N'') = N''
      OR b.isolation_level LIKE N'read committed%'
    )
    AND   (b.contentious_object = @object_name
           OR b.object_is_uncertain = 1
           OR @object_name IS NULL)
    GROUP BY
        b.database_name
    HAVING
        COUNT_BIG(DISTINCT CONCAT(b.session_key, N'|', b.transaction_id)) > 1
    OPTION(RECOMPILE);

    IF @debug = 1
    BEGIN
        RAISERROR('Inserting #block_findings, check_id 4', 0, 1) WITH NOWAIT;
    END;

    INSERT
        #block_findings
    (
        check_id,
        database_name,
        object_name,
        finding_group,
        finding,
        sort_order
    )
    SELECT
        check_id =
            4,
        database_name =
            b.database_name,
        object_name =
            N'-',
        finding_group =
            N'Repeatable Read Blocking',
        finding =
            N'There have been ' +
            CONVERT(nvarchar(20), COUNT_BIG(DISTINCT b.session_key)) +
            N' repeatable read queries involved in blocking sessions in ' +
            ISNULL(b.database_name, N'unknown') +
            N'.',
       sort_order =
           ROW_NUMBER() OVER (ORDER BY COUNT_BIG(DISTINCT b.session_key) DESC)
    FROM #blocks AS b
    WHERE b.isolation_level LIKE N'repeatable%'
    AND   (b.contentious_object = @object_name
           OR b.object_is_uncertain = 1
           OR @object_name IS NULL)
    GROUP BY
        b.database_name
    OPTION(RECOMPILE);

    IF @debug = 1
    BEGIN
        RAISERROR('Inserting #block_findings, check_id 5', 0, 1) WITH NOWAIT;
    END;

    INSERT
        #block_findings
    (
        check_id,
        database_name,
        object_name,
        finding_group,
        finding,
        sort_order
    )
    SELECT
        check_id =
            5,
        database_name =
            b.database_name,
        object_name =
            N'-',
        finding_group =
            N'Serializable Blocking',
        finding =
            N'There have been ' +
            CONVERT(nvarchar(20), COUNT_BIG(DISTINCT b.session_key)) +
            N' serializable queries involved in blocking sessions in ' +
            ISNULL(b.database_name, N'unknown') +
            N'.',
       sort_order =
           ROW_NUMBER() OVER (ORDER BY COUNT_BIG(DISTINCT b.session_key) DESC)
    FROM #blocks AS b
    WHERE b.isolation_level LIKE N'serializable%'
    AND   (b.contentious_object = @object_name
           OR b.object_is_uncertain = 1
           OR @object_name IS NULL)
    GROUP BY
        b.database_name
    OPTION(RECOMPILE);

    IF @debug = 1
    BEGIN
        RAISERROR('Inserting #block_findings, check_id 6.1', 0, 1) WITH NOWAIT;
    END;

    INSERT
        #block_findings
    (
        check_id,
        database_name,
        object_name,
        finding_group,
        finding,
        sort_order
    )
    SELECT
        check_id =
            6,
        database_name =
            b.database_name,
        object_name =
            N'-',
        finding_group =
            N'Sleeping Query Blocking',
        finding =
            N'There have been ' +
            CONVERT(nvarchar(20), COUNT_BIG(DISTINCT b.session_key)) +
            N' sleeping queries involved in blocking sessions in ' +
            ISNULL(b.database_name, N'unknown') +
            N'.',
       sort_order =
           ROW_NUMBER() OVER (ORDER BY COUNT_BIG(DISTINCT b.session_key) DESC)
    FROM #blocks AS b
    WHERE b.status = N'sleeping'
    AND   (b.contentious_object = @object_name
           OR b.object_is_uncertain = 1
           OR @object_name IS NULL)
    GROUP BY
        b.database_name
    OPTION(RECOMPILE);

    IF @debug = 1
    BEGIN
        RAISERROR('Inserting #block_findings, check_id 6.2', 0, 1) WITH NOWAIT;
    END;

    INSERT
        #block_findings
    (
        check_id,
        database_name,
        object_name,
        finding_group,
        finding,
        sort_order
    )
    SELECT
        check_id =
            6,
        database_name =
            b.database_name,
        object_name =
            N'-',
        finding_group =
            N'Background Query Blocking',
        finding =
            N'There have been ' +
            CONVERT(nvarchar(20), COUNT_BIG(DISTINCT b.session_key)) +
            N' background queries involved in blocking sessions in ' +
            ISNULL(b.database_name, N'unknown') +
            N'.',
       sort_order =
           ROW_NUMBER() OVER (ORDER BY COUNT_BIG(DISTINCT b.session_key) DESC)
    FROM #blocks AS b
    WHERE b.status = N'background'
    AND   (b.contentious_object = @object_name
           OR b.object_is_uncertain = 1
           OR @object_name IS NULL)
    GROUP BY
        b.database_name
    OPTION(RECOMPILE);

    IF @debug = 1
    BEGIN
        RAISERROR('Inserting #block_findings, check_id 6.3', 0, 1) WITH NOWAIT;
    END;

    INSERT
        #block_findings
    (
        check_id,
        database_name,
        object_name,
        finding_group,
        finding,
        sort_order
    )
    SELECT
        check_id =
            6,
        database_name =
            b.database_name,
        object_name =
            N'-',
        finding_group =
            N'Done Query Blocking',
        finding =
            N'There have been ' +
            CONVERT(nvarchar(20), COUNT_BIG(DISTINCT b.session_key)) +
            N' done queries involved in blocking sessions in ' +
            ISNULL(b.database_name, N'unknown') +
            N'.',
       sort_order =
           ROW_NUMBER() OVER (ORDER BY COUNT_BIG(DISTINCT b.session_key) DESC)
    FROM #blocks AS b
    WHERE b.status = N'done'
    AND   (b.contentious_object = @object_name
           OR b.object_is_uncertain = 1
           OR @object_name IS NULL)
    GROUP BY
        b.database_name
    OPTION(RECOMPILE);

    IF @debug = 1
    BEGIN
        RAISERROR('Inserting #block_findings, check_id 6.4', 0, 1) WITH NOWAIT;
    END;

    INSERT
        #block_findings
    (
        check_id,
        database_name,
        object_name,
        finding_group,
        finding,
        sort_order
    )
    SELECT
        check_id =
            6,
        database_name =
            b.database_name,
        object_name =
            N'-',
        finding_group =
            N'Compile Lock Blocking',
        finding =
            N'There have been ' +
            CONVERT(nvarchar(20), COUNT_BIG(DISTINCT b.wait_resource)) +
            N' compile locks blocking sessions in ' +
            ISNULL(b.database_name, N'unknown') +
            N'.',
       sort_order =
           ROW_NUMBER() OVER (ORDER BY COUNT_BIG(DISTINCT b.wait_resource) DESC)
    FROM #blocks AS b
    WHERE b.wait_resource LIKE N'%COMPILE%'
    AND   (b.contentious_object = @object_name
           OR b.object_is_uncertain = 1
           OR @object_name IS NULL)
    GROUP BY
        b.database_name
    OPTION(RECOMPILE);

    IF @debug = 1
    BEGIN
        RAISERROR('Inserting #block_findings, check_id 6.5', 0, 1) WITH NOWAIT;
    END;

    INSERT
        #block_findings
    (
        check_id,
        database_name,
        object_name,
        finding_group,
        finding,
        sort_order
    )
    SELECT
        check_id =
            6,
        database_name =
            b.database_name,
        object_name =
            N'-',
        finding_group =
            N'Application Lock Blocking',
        finding =
            N'There have been ' +
            CONVERT(nvarchar(20), COUNT_BIG(DISTINCT b.wait_resource)) +
            N' application locks blocking sessions in ' +
            ISNULL(b.database_name, N'unknown') +
            N'.',
       sort_order =
           ROW_NUMBER() OVER (ORDER BY COUNT_BIG(DISTINCT b.wait_resource) DESC)
    FROM #blocks AS b
    WHERE b.wait_resource LIKE N'APPLICATION%'
    AND   (b.contentious_object = @object_name
           OR b.object_is_uncertain = 1
           OR @object_name IS NULL)
    GROUP BY
        b.database_name
    OPTION(RECOMPILE);

    IF @debug = 1
    BEGIN
        RAISERROR('Inserting #block_findings, check_id 7.1', 0, 1) WITH NOWAIT;
    END;

    INSERT
        #block_findings
    (
        check_id,
        database_name,
        object_name,
        finding_group,
        finding,
        sort_order
    )
    SELECT
        check_id =
            7,
        database_name =
            b.database_name,
        object_name =
            N'-',
        finding_group =
            N'Implicit Transaction Blocking',
        finding =
            N'There have been ' +
            CONVERT(nvarchar(20), COUNT_BIG(DISTINCT b.session_key)) +
            N' implicit transaction queries involved in blocking sessions in ' +
            ISNULL(b.database_name, N'unknown') +
            N'.',
       sort_order =
           ROW_NUMBER() OVER (ORDER BY COUNT_BIG(DISTINCT b.session_key) DESC)
    FROM #blocks AS b
    WHERE
    (
         b.transaction_name = N'implicit_transaction'
         /* the blocking process has no transaction name */
      OR (
                 b.activity = 'blocking'
             AND b.client_option_2 LIKE N'%IMPLICIT_TRANSACTIONS%'
             AND b.transaction_count > 0
         )
    )
    AND   (b.contentious_object = @object_name
           OR b.object_is_uncertain = 1
           OR @object_name IS NULL)
    GROUP BY
        b.database_name
    OPTION(RECOMPILE);

    IF @debug = 1
    BEGIN
        RAISERROR('Inserting #block_findings, check_id 7.2', 0, 1) WITH NOWAIT;
    END;

    INSERT
        #block_findings
    (
        check_id,
        database_name,
        object_name,
        finding_group,
        finding,
        sort_order
    )
    SELECT
        check_id =
            7,
        database_name =
            b.database_name,
        object_name =
            N'-',
        finding_group =
            N'User Transaction Blocking',
        finding =
            N'There have been ' +
            CONVERT(nvarchar(20), COUNT_BIG(DISTINCT b.session_key)) +
            N' user transaction queries involved in blocking sessions in ' +
            ISNULL(b.database_name, N'unknown') +
            N'.',
       sort_order =
           ROW_NUMBER() OVER (ORDER BY COUNT_BIG(DISTINCT b.session_key) DESC)
    FROM #blocks AS b
    WHERE
    (
         b.transaction_name = N'user_transaction'
         /*
         The blocking process has no transaction name. A running statement
         without BEGIN TRANSACTION also has a trancount, so only sleeping ones.
         */
      OR (
                 b.activity = 'blocking'
             AND b.status = N'sleeping'
             AND b.transaction_count > 0
             AND ISNULL(b.client_option_2, N'') NOT LIKE N'%IMPLICIT_TRANSACTIONS%'
         )
    )
    AND   (b.contentious_object = @object_name
           OR b.object_is_uncertain = 1
           OR @object_name IS NULL)
    GROUP BY
        b.database_name
    OPTION(RECOMPILE);

    IF @debug = 1
    BEGIN
        RAISERROR('Inserting #block_findings, check_id 7.3', 0, 1) WITH NOWAIT;
    END;

    INSERT
        #block_findings
    (
        check_id,
        database_name,
        object_name,
        finding_group,
        finding,
        sort_order
    )
    SELECT
        check_id =
            7,
        database_name =
            b.database_name,
        object_name =
            N'-',
        finding_group =
            N'Auto-Stats Update Blocking',
        finding =
            N'There have been ' +
            CONVERT(nvarchar(20), COUNT_BIG(DISTINCT b.session_key)) +
            N' auto stats updates involved in blocking sessions in ' +
            ISNULL(b.database_name, N'unknown') +
            N'.',
       sort_order =
           ROW_NUMBER() OVER (ORDER BY COUNT_BIG(DISTINCT b.session_key) DESC)
    FROM #blocks AS b
    WHERE b.transaction_name = N'UpdateQPStats'
    AND   (b.contentious_object = @object_name
           OR b.object_is_uncertain = 1
           OR @object_name IS NULL)
    GROUP BY
        b.database_name
    OPTION(RECOMPILE);

    INSERT
        #block_findings
    (
        check_id,
        database_name,
        object_name,
        finding_group,
        finding,
        sort_order
    )
    SELECT
        check_id =
            7,
        database_name =
            b.database_name,
        object_name =
            N'-',
        finding_group =
            N'Query Compile Blocking',
        finding =
            N'There have been ' +
            CONVERT(nvarchar(20), COUNT_BIG(DISTINCT b.session_key)) +
            N' queries waiting for a lock while compiling, often because of a schema change, in ' +
            ISNULL(b.database_name, N'unknown') +
            N'.',
       sort_order =
           ROW_NUMBER() OVER (ORDER BY COUNT_BIG(DISTINCT b.session_key) DESC)
    FROM #blocks AS b
    WHERE b.transaction_name = N'sqlsource_transform'
    AND   (b.contentious_object = @object_name
           OR b.object_is_uncertain = 1
           OR @object_name IS NULL)
    GROUP BY
        b.database_name
    OPTION(RECOMPILE);

    IF @debug = 1
    BEGIN
        RAISERROR('Inserting #block_findings, check_id 8', 0, 1) WITH NOWAIT;
    END;

    INSERT
        #block_findings
    (
        check_id,
        database_name,
        object_name,
        finding_group,
        finding,
        sort_order
    )
    SELECT
        check_id = 8,
        b.database_name,
        object_name = N'-',
        finding_group = N'Login, App, and Host blocking',
        finding =
            N'This database has had ' +
            CONVERT
            (
                nvarchar(20),
                COUNT_BIG(DISTINCT b.victim_key)
            ) +
            N' instances of blocking involving the login ' +
            ISNULL
            (
                b.login_name,
                N'UNKNOWN'
            ) +
            N' from the application ' +
            ISNULL
            (
                b.client_app,
                N'UNKNOWN'
            ) +
            N' on host ' +
            ISNULL
            (
                b.host_name,
                N'UNKNOWN'
            ) +
            N'.',
       sort_order =
           ROW_NUMBER() OVER (ORDER BY COUNT_BIG(DISTINCT b.victim_key) DESC)
    FROM #blocks AS b
    WHERE (b.contentious_object = @object_name
           OR b.object_is_uncertain = 1
           OR @object_name IS NULL)
    GROUP BY
        b.database_name,
        b.login_name,
        b.client_app,
        b.host_name
    OPTION(RECOMPILE);

    IF @debug = 1
    BEGIN
        RAISERROR('Inserting #block_findings, check_id 9', 0, 1) WITH NOWAIT;
    END;

    /*
    Resolve the lead blockers' stored procedure names here, once per
    distinct inputbuf, instead of inline in the finding query. The lookup
    waits behind a schema modification lock the way the other name
    lookups do, so it gets the same one second cap. A timeout leaves the
    name NULL and the finding shows the raw inputbuf text, which carries
    the database and object ids.
    */
    CREATE TABLE
        #lead_object_names
    (
        query_text_pre nvarchar(max) COLLATE DATABASE_DEFAULT NOT NULL,
        lead_object_name nvarchar(1000) COLLATE DATABASE_DEFAULT NULL
    );

    INSERT
        #lead_object_names
    WITH
        (TABLOCK)
    (
        query_text_pre
    )
    SELECT DISTINCT
        b.query_text_pre
    FROM #blocking AS b
    WHERE b.query_text_pre LIKE @inputbuf_bom + N'Proc |[Database Id = %' ESCAPE N'|'
    AND   EXISTS
    (
        SELECT
            1/0
        FROM #chain_sessions AS cs
        WHERE cs.monitor_loop = b.monitor_loop
        AND   cs.lead_spid = ISNULL(b.blocking_spid, -1)
    )
    /* another database can have this id by now: the report has the name it had */
    AND   CASE
              WHEN b.query_text_pre LIKE @inputbuf_bom + N'Proc |[Database Id = %' ESCAPE N'|'
              THEN
                  CASE
                      TRY_CONVERT
                      (
                          integer,
                          SUBSTRING
                          (
                              b.query_text_pre,
                              CHARINDEX(N'Database Id = ', b.query_text_pre) + 14,
                              CHARINDEX(N'Object Id', b.query_text_pre) - (CHARINDEX(N'Database Id = ', b.query_text_pre) + 14)
                          )
                      )
                      WHEN b.database_id
                      THEN CASE WHEN ISNULL(DB_NAME(b.database_id), N'') <> b.database_name THEN 0 ELSE 1 END
                      WHEN b.currentdbid
                      THEN CASE WHEN ISNULL(DB_NAME(b.currentdbid), N'') <> b.currentdbname THEN 0 ELSE 1 END
                      ELSE 1
                  END
          END = 1
    OPTION(RECOMPILE);

    IF @@LOCK_TIMEOUT = -1
    BEGIN
        SET LOCK_TIMEOUT 1000;
        SET @lock_timeout_changed = 1;
    END;

    BEGIN TRY
        UPDATE
            lon
        SET
            lon.lead_object_name =
                OBJECT_SCHEMA_NAME
                (
                    SUBSTRING
                    (
                        lon.query_text_pre,
                        CHARINDEX(N'Object Id = ', lon.query_text_pre) + 12,
                        LEN(lon.query_text_pre) - (CHARINDEX(N'Object Id = ', lon.query_text_pre) + 12)
                    ),
                    SUBSTRING
                    (
                        lon.query_text_pre,
                        CHARINDEX(N'Database Id = ', lon.query_text_pre) + 14,
                        CHARINDEX(N'Object Id', lon.query_text_pre) - (CHARINDEX(N'Database Id = ', lon.query_text_pre) + 14)
                    )
                ) +
                N'.' +
                OBJECT_NAME
                (
                    SUBSTRING
                    (
                        lon.query_text_pre,
                        CHARINDEX(N'Object Id = ', lon.query_text_pre) + 12,
                        LEN(lon.query_text_pre) - (CHARINDEX(N'Object Id = ', lon.query_text_pre) + 12)
                    ),
                    SUBSTRING
                    (
                        lon.query_text_pre,
                        CHARINDEX(N'Database Id = ', lon.query_text_pre) + 14,
                        CHARINDEX(N'Object Id', lon.query_text_pre) - (CHARINDEX(N'Database Id = ', lon.query_text_pre) + 14)
                    )
                )
        FROM #lead_object_names AS lon
        OPTION(RECOMPILE);
    END TRY
    BEGIN CATCH
        IF ERROR_NUMBER() <> 1222
        BEGIN
            THROW;
        END;
    END CATCH;

    IF @lock_timeout_changed = 1
    BEGIN
        SET LOCK_TIMEOUT -1;
        SET @lock_timeout_changed = 0;
    END;

    IF @debug = 1
    BEGIN
        SELECT
            '#chain_sessions' AS table_name,
            cs.*
        FROM #chain_sessions AS cs
        OPTION(RECOMPILE);
    END;

    /*
    The statement of each lead, read from the XML once into narrow columns, so
    that the memory grant of what follows stays small.
    */
    SELECT
        b.event_id,
        b.monitor_loop,
        lead_spid = cs.spid,
        sql_handle =
            b.blocked_process_report.value
            (
                '(/event/data/value/blocked-process-report/blocking-process/process/executionStack/frame[not(@sqlhandle = "0x0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000")]/@sqlhandle)[1]',
                'varchar(130)'
            ),
        stmtstart =
            b.blocked_process_report.value
            (
                '(/event/data/value/blocked-process-report/blocking-process/process/executionStack/frame[not(@sqlhandle = "0x0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000")]/@stmtstart)[1]',
                'integer'
            ),
        stmtend =
            b.blocked_process_report.value
            (
                '(/event/data/value/blocked-process-report/blocking-process/process/executionStack/frame[not(@sqlhandle = "0x0000000000000000000000000000000000000000000000000000000000000000000000000000000000000000")]/@stmtend)[1]',
                'integer'
            )
    INTO #lead_frames
    FROM #blocking AS b
    JOIN #chain_sessions AS cs
      ON  cs.monitor_loop = b.monitor_loop
      AND cs.spid = ISNULL(b.blocking_spid, -1)
      AND cs.lead_spid = cs.spid
    OPTION(RECOMPILE);

    /*
    lead_key is the identity of a lead: its statement, or its inputbuf text
    when it has none. A sleeping lead (open transaction, nothing running) has
    an empty execution stack. Those leads are the classic culprit, so they
    stay, and different sleeping leads in one database do not merge.
    lead_object_name is what the detail output shows: for an inputbuf of the
    form "Proc [Database Id = N Object Id = M]", the schema.procedure name
    resolved above, else the raw text.
    */
    SELECT
        l.monitor_loop,
        l.lead_spid,
        lead_object_name =
            ISNULL
            (
                lon.lead_object_name,
                l.query_text_pre
            ),
        lead_key =
            DENSE_RANK() OVER
            (
                ORDER BY
                    l.sql_handle,
                    l.stmtstart,
                    l.stmtend,
                    CASE
                        WHEN l.sql_handle IS NULL
                        THEN l.query_text_pre
                    END
            )
    INTO #lead_sql
    FROM
    (
        SELECT
            lf.monitor_loop,
            lf.lead_spid,
            /*
            No NULL goes into MAX, because that raises a warning. The text gets
            a 1 in front and a missing text is 0, which sorts before all of
            them: a text can sort before an empty string.
            */
            sql_handle = CONVERT(varbinary(64), NULLIF(MAX(ISNULL(lf.sql_handle, '')), ''), 1),
            stmtstart = MAX(ISNULL(lf.stmtstart, 0)),
            stmtend = MAX(ISNULL(lf.stmtend, -1)),
            query_text_pre =
                STUFF
                (
                    NULLIF(MAX(ISNULL(N'1' + b.query_text_pre, N'0')), N'0'),
                    1,
                    1,
                    N''
                )
        FROM #lead_frames AS lf
        JOIN #blocking AS b
          ON b.event_id = lf.event_id
        GROUP BY
            lf.monitor_loop,
            lf.lead_spid
    ) AS l
    LEFT JOIN #lead_object_names AS lon
      ON lon.query_text_pre = l.query_text_pre
    OPTION(RECOMPILE);

    /*
    Each report adds its victim's waittime, less that of the report before it
    of the same wait, to the lead of the report. A wait is then counted once,
    whatever the lead runs and whoever leads. The object filter reads the
    blocked row in #blocks, which is filtered by @database_name already. Lock
    waits only, as in checks 1 and 2, and a session's wait on itself is not
    the wait of a victim.
    */
    SELECT
        w.database_name,
        w.lead_key,
        w.victim_key,
        /* a missing name stays NULL, as in #lead_sql */
        lead_object_name =
            STUFF
            (
                NULLIF(MAX(ISNULL(N'1' + w.lead_object_name, N'0')), N'0'),
                1,
                1,
                N''
            ),
        wait_time_ms = SUM(w.wait_time_ms)
    INTO #lead_waits
    FROM
    (
        SELECT
            bl.database_name,
            ls.lead_key,
            ls.lead_object_name,
            bl.victim_key,
            wait_time_ms =
                ISNULL(bl.wait_time_ms, 0) -
                LAG(ISNULL(bl.wait_time_ms, 0), 1, 0) OVER
                (
                    PARTITION BY
                        bl.wait_id
                    ORDER BY
                        bl.wait_time_ms,
                        bl.event_time_utc,
                        bl.event_id
                )
        FROM #blocking AS b
        JOIN #blocks AS bl
          ON  bl.event_id = b.event_id
          AND bl.activity = 'blocked'
        JOIN #chain_sessions AS cs
          ON  cs.monitor_loop = b.monitor_loop
          AND cs.spid = ISNULL(b.blocking_spid, -1)
        JOIN #lead_sql AS ls
          ON  ls.monitor_loop = cs.monitor_loop
          AND ls.lead_spid = cs.lead_spid
        WHERE
        (
            bl.resource_owner_type = N'LOCK'
         OR bl.resource_owner_type IS NULL
        )
        AND   b.blocking_desc <> b.blocked_desc
        AND
        (
            bl.contentious_object = @object_name
         OR bl.object_is_uncertain = 1
         OR @object_name IS NULL
        )
    ) AS w
    GROUP BY
        w.database_name,
        w.lead_key,
        w.victim_key
    OPTION(RECOMPILE);

    DECLARE
        @lead_wait_total_ms bigint;

    SELECT
        @lead_wait_total_ms = SUM(lw.wait_time_ms)
    FROM #lead_waits AS lw
    OPTION(RECOMPILE);

    INSERT
        #block_findings
    (
        check_id,
        database_name,
        object_name,
        finding_group,
        finding,
        sort_order
    )
    SELECT
        check_id =
            9,
        pv.database_name,
        object_name =
            LEFT
            (
                REPLACE
                (
                    REPLACE
                    (
                        ISNULL
                        (
                            pv.lead_object_name,
                            N'[Unknown]'
                        ),
                        NCHAR(13),
                        N' '
                    ),
                    NCHAR(10),
                    N' '
                ),
                200
            ),
        finding_group =
            N'Top Lead Blocker',
        finding =
            N'This lead blocker accounted for ' +
            CONVERT
            (
                nvarchar(30),
                pv.wait_time_ms / 1000 / 86400
            ) +
            N' ' +
            CONVERT
            (
                nvarchar(30),
                DATEADD
                (
                    SECOND,
                    pv.wait_time_ms / 1000 % 86400,
                    '19000101'
                ),
                14
            ) +
            N' of blocking wait time (' +
            ISNULL
            (
                CONVERT
                (
                    nvarchar(10),
                    CONVERT
                    (
                        decimal(5, 1),
                        100.0 *
                        pv.wait_time_ms /
                        NULLIF(@lead_wait_total_ms, 0)
                    )
                ),
                N'0.0'
            ) +
            N'% of total) across ' +
            CONVERT
            (
                nvarchar(20),
                pv.victims
            ) +
            N' blocked sessions in its chain.',
       sort_order =
           ROW_NUMBER() OVER
           (
               ORDER BY
                   pv.wait_time_ms DESC
           )
    FROM
    (
        /*
        The share is of all lead wait time, not only of the leads that pass
        the 10 percent bar. One statement text can run in several databases,
        so the name comes from the waits of this database.
        */
        SELECT
            lw.database_name,
            lw.lead_key,
            lead_object_name =
                STUFF
                (
                    NULLIF(MAX(ISNULL(N'1' + lw.lead_object_name, N'0')), N'0'),
                    1,
                    1,
                    N''
                ),
            wait_time_ms = SUM(lw.wait_time_ms),
            victims = COUNT_BIG(DISTINCT lw.victim_key)
        FROM #lead_waits AS lw
        GROUP BY
            lw.database_name,
            lw.lead_key
        HAVING
            SUM(lw.wait_time_ms) * 10 >= @lead_wait_total_ms
    ) AS pv
    OPTION(RECOMPILE);

    IF @debug = 1
    BEGIN
        RAISERROR('Inserting #block_findings, check_id 10', 0, 1) WITH NOWAIT;
    END;

    /*
    Non-lock and self-referential blocked process reports.

    The blocked process monitor fires for any task that waits longer than
    the configured blocked process threshold, not only lock waits. So a long
    memory grant (RESOURCE_SEMAPHORE), parallelism (CXPACKET/exchange), or
    other non-lock wait surfaces as a blocked process report, frequently with
    the blocked and blocking process being the same session (a session
    "blocking itself"). These carry a real signal but are not lock contention,
    so they would otherwise be miscounted alongside genuine lock blocking in
    the findings above. resource_owner_type is LOCK only for real lock waits;
    every other value (GENERIC, EXCHANGE, THREAD, etc.) is a non-lock wait.
    */
    INSERT
        #block_findings
    (
        check_id,
        database_name,
        object_name,
        finding_group,
        finding,
        sort_order
    )
    SELECT
        check_id =
            10,
        database_name =
            ISNULL(b.database_name, N'unknown'),
        object_name =
            N'-',
        finding_group =
            N'Non-Lock and Self Blocking',
        finding =
            N'The database ' +
            ISNULL(b.database_name, N'unknown') +
            N' has had ' +
            CONVERT(nvarchar(20), COUNT_BIG(DISTINCT CONCAT(b.monitor_loop, N'|', CONVERT(nvarchar(33), b.event_time_utc, 126), N'|', b.blocked_desc, N'|', b.blocking_desc))) +
            N' blocked process report(s) for non-lock waits such as memory grants, parallelism, or other non-lock resources. ' +
            N'The blocked process monitor fires for any task that waits longer than the configured blocked process threshold, not only lock waits, ' +
            N'so these frequently show a session blocking itself and do not indicate lock contention.',
        sort_order =
            ROW_NUMBER() OVER (ORDER BY COUNT_BIG(DISTINCT CONCAT(b.monitor_loop, N'|', CONVERT(nvarchar(33), b.event_time_utc, 126), N'|', b.blocked_desc, N'|', b.blocking_desc)) DESC)
    FROM #blocks AS b
    WHERE b.resource_owner_type <> N'LOCK'
    AND   (b.contentious_object = @object_name
           OR b.object_is_uncertain = 1
           OR @object_name IS NULL)
    GROUP BY
        b.database_name
    OPTION(RECOMPILE);

    IF @debug = 1
    BEGIN
        RAISERROR('Inserting #block_findings, check_id 1000', 0, 1) WITH NOWAIT;
    END;

    WITH
        b AS
    (
        SELECT
            b.database_name,
            b.wait_id,
            wait_time_ms =
                MAX(b.wait_time_ms)
        FROM #blocks AS b
        /* Genuine lock waits only, same as checks 1 and 2 */
        WHERE (b.resource_owner_type = N'LOCK'
               OR b.resource_owner_type IS NULL)
        AND   (b.contentious_object = @object_name
               OR b.object_is_uncertain = 1
               OR @object_name IS NULL)
        /*
        Victim rows only: blocking-activity rows carry the blocker's
        OWN wait (a WAITFOR, an I/O, being blocked elsewhere), which is
        not lock wait on this resource — and both activities share the
        event's wait_id, so without this the MAX could pick the
        blocker's unrelated wait and report it as lock wait time.
        */
        AND   b.activity = 'blocked'
        GROUP BY
            b.database_name,
            b.wait_id
    )
    INSERT
        #block_findings
    (
        check_id,
        database_name,
        object_name,
        finding_group,
        finding,
        sort_order
    )
    SELECT
        check_id =
            1000,
        b.database_name,
        object_name =
            N'-',
        finding_group =
            N'Total database block wait time',
        finding =
            N'This database has had ' +
            CONVERT
            (
                nvarchar(30),
                (
                    SUM
                    (
                        CONVERT
                        (
                            bigint,
                            b.wait_time_ms
                        )
                    ) / 1000 / 86400
                )
            ) +
            N' ' +
            CONVERT
              (
                  nvarchar(30),
                  DATEADD
                  (
                      SECOND,
                      (
                          SUM
                          (
                              CONVERT
                              (
                                  bigint,
                                  b.wait_time_ms
                              )
                          ) / 1000 % 86400
                      ),
                      '19000101'
                  ),
                  14
              ) +
            N' [dd hh:mm:ss] of lock wait time.',
       sort_order =
           ROW_NUMBER() OVER (ORDER BY SUM(CONVERT(bigint, b.wait_time_ms)) DESC)
    FROM b AS b
    GROUP BY
        b.database_name
    OPTION(RECOMPILE);

    IF @debug = 1
    BEGIN
        RAISERROR('Inserting #block_findings, check_id 1001', 0, 1) WITH NOWAIT;
    END;

    WITH
        b AS
    (
        SELECT
            b.database_name,
            b.wait_id,
            b.contentious_object,
            wait_time_ms =
                MAX(b.wait_time_ms)
        FROM #blocks AS b
        /* Genuine lock waits only, same as check_id 1000 above */
        WHERE (b.resource_owner_type = N'LOCK'
               OR b.resource_owner_type IS NULL)
        AND   (b.contentious_object = @object_name
               OR b.object_is_uncertain = 1
               OR @object_name IS NULL)
        /* Victim rows only — same reasoning as check_id 1000 above. */
        AND   b.activity = 'blocked'
        GROUP BY
            b.database_name,
            b.contentious_object,
            b.wait_id
    )
    INSERT
        #block_findings
    (
        check_id,
        database_name,
        object_name,
        finding_group,
        finding,
        sort_order
    )
    SELECT
        check_id =
            1001,
        b.database_name,
        object_name =
            b.contentious_object,
        finding_group =
            N'Total database and object block wait time',
        finding =
            N'This object has had ' +
            CONVERT
            (
                nvarchar(30),
                (
                    SUM
                    (
                        CONVERT
                        (
                            bigint,
                            b.wait_time_ms
                        )
                    ) / 1000 / 86400
                )
            ) +
            N' ' +
            CONVERT
              (
                  nvarchar(30),
                  DATEADD
                  (
                      SECOND,
                      (
                          SUM
                          (
                              CONVERT
                              (
                                  bigint,
                                  b.wait_time_ms
                              )
                          ) / 1000 % 86400
                      ),
                      '19000101'
                  ),
                  14
              ) +
            N' [dd hh:mm:ss] of lock wait time in database ' +
            ISNULL(b.database_name, N'unknown'),
       sort_order =
           ROW_NUMBER() OVER (ORDER BY SUM(CONVERT(bigint, b.wait_time_ms)) DESC)
    FROM b AS b
    GROUP BY
        b.database_name,
        b.contentious_object
    OPTION(RECOMPILE);

    IF @debug = 1
    BEGIN
        RAISERROR('Inserting #block_findings, check_id 2147483647', 0, 1) WITH NOWAIT;
    END;

    INSERT
        #block_findings
    (
        check_id,
        database_name,
        object_name,
        finding_group,
        finding,
        sort_order
    )
    SELECT
        check_id = 2147483647,
        database_name = N'erikdarling.com',
        object_name =
            N'sp_HumanEventsBlockViewer version ' +
            CONVERT(nvarchar(30), @version) + N'.',
        finding_group = N'https://code.erikdarling.com',
        finding = N'thanks for using me!',
        2147483647;

    SELECT
        findings =
             'findings',
        bf.check_id,
        bf.database_name,
        bf.object_name,
        bf.finding_group,
        bf.finding
    FROM #block_findings AS bf
    ORDER BY
        bf.check_id,
        bf.finding_group,
        bf.sort_order
    OPTION(RECOMPILE);
END;
END; --Final End
GO
