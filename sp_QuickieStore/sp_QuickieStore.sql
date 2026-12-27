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

 ██████╗ ██╗   ██╗██╗ ██████╗██╗  ██╗██╗███████╗
██╔═══██╗██║   ██║██║██╔════╝██║ ██╔╝██║██╔════╝
██║   ██║██║   ██║██║██║     █████╔╝ ██║█████╗
██║▄▄ ██║██║   ██║██║██║     ██╔═██╗ ██║██╔══╝
╚██████╔╝╚██████╔╝██║╚██████╗██║  ██╗██║███████╗
 ╚══▀▀═╝  ╚═════╝ ╚═╝ ╚═════╝╚═╝  ╚═╝╚═╝╚══════╝

███████╗████████╗ ██████╗ ██████╗ ███████╗██╗
██╔════╝╚══██╔══╝██╔═══██╗██╔══██╗██╔════╝██║
███████╗   ██║   ██║   ██║██████╔╝█████╗  ██║
╚════██║   ██║   ██║   ██║██╔══██╗██╔══╝  ╚═╝
███████║   ██║   ╚██████╔╝██║  ██║███████╗██╗
╚══════╝   ╚═╝    ╚═════╝ ╚═╝  ╚═╝╚══════╝╚═╝

Copyright 2027 Darling Data, LLC
https://www.erikdarling.com/

For usage and licensing details, run:
EXECUTE sp_QuickieStore
    @help = 1;

For working through errors:
EXECUTE sp_QuickieStore
    @debug = 1;

For performance issues:
EXECUTE sp_QuickieStore
    @troubleshoot_performance = 1;

For support, head over to GitHub:
https://code.erikdarling.com

*/

IF OBJECT_ID(N'dbo.sp_QuickieStore', N'P') IS NULL
   BEGIN
       EXECUTE (N'CREATE PROCEDURE dbo.sp_QuickieStore AS RETURN 138;');
   END;
GO

ALTER PROCEDURE
    dbo.sp_QuickieStore
(
    @database_name sysname = NULL, /*the name of the database you want to look at query store in*/
    @sort_order varchar(50) = 'cpu', /*the runtime metric you want to prioritize results by; varchar(50) so the documented 'average '/'avg ' prefix forms (e.g. 'average buffer latches waits') aren't truncated before normalization and silently fall back to cpu*/
    @top bigint = 10, /*the number of queries you want to pull back*/
    @start_date datetimeoffset(7) = NULL, /*the begin date of your search; no offset (or +00:00) means server local time, any other offset is used as given; converted to UTC internally*/
    @end_date datetimeoffset(7) = NULL, /*the end date of your search; no offset (or +00:00) means server local time, any other offset is used as given; converted to UTC internally*/
    @timezone sysname = NULL, /*user specified time zone to override dates displayed in results*/
    @execution_count bigint = NULL, /*the minimum number of executions a query must have*/
    @duration_ms bigint = NULL, /*a plan shows up if one of its intervals averaged this many ms or more. The results count all of its intervals in the time period*/
    @execution_type_desc nvarchar(60) = NULL, /*the type of execution you want to filter by (regular, aborted, exception, failed); failed bundles aborted and exception*/
    @procedure_schema sysname = NULL, /*the schema of the procedure you're searching for*/
    @procedure_name sysname = NULL, /*the name of the programmable object you're searching for*/
    @include_plan_ids nvarchar(4000) = NULL, /*a list of plan ids to search for*/
    @include_query_ids nvarchar(4000) = NULL, /*a list of query ids to search for*/
    @include_query_hashes nvarchar(4000) = NULL, /*a list of query hashes to search for*/
    @include_plan_hashes nvarchar(4000) = NULL, /*a list of query plan hashes to search for*/
    @include_sql_handles nvarchar(4000) = NULL, /*a list of sql handles to search for*/
    @ignore_plan_ids nvarchar(4000) = NULL, /*a list of plan ids to ignore*/
    @ignore_query_ids nvarchar(4000) = NULL, /*a list of query ids to ignore*/
    @ignore_query_hashes nvarchar(4000) = NULL, /*a list of query hashes to ignore*/
    @ignore_plan_hashes nvarchar(4000) = NULL, /*a list of query plan hashes to ignore*/
    @ignore_sql_handles nvarchar(4000) = NULL, /*a list of sql handles to ignore*/
    @query_text_search nvarchar(4000) = NULL, /*query text to search for; matched with LIKE, so _ % [ ] are wildcards unless @escape_brackets = 1*/
    @query_text_search_not nvarchar(4000) = NULL, /*query text to exclude; matched with LIKE, so _ % [ ] are wildcards unless @escape_brackets = 1*/
    @escape_brackets bit = 0, /*Set this bit to 1 to treat [, ], and _ as literals (not LIKE wildcards) in the query text search; helpful for .NET Entity Framework and other ORM queries. Percent (%) stays a wildcard.*/
    @escape_character nchar(1) = N'\', /*Sets the ESCAPE character for special character searches, defaults to the SQL standard backslash (\) character*/
    @only_queries_with_hints bit = 0, /*Set this bit to 1 to retrieve only queries with query hints*/
    @only_queries_with_feedback bit = 0, /*Set this bit to 1 to retrieve only queries with query feedback*/
    @only_queries_with_variants bit = 0, /*Set this bit to 1 to retrieve only queries with query variants*/
    @only_queries_with_forced_plans bit = 0, /*Set this bit to 1 to retrieve only queries with forced plans*/
    @only_queries_with_forced_plan_failures bit = 0, /*Set this bit to 1 to retrieve only queries with forced plan failures*/
    @wait_filter varchar(20) = NULL, /*wait category to search for; category details are below*/
    @query_type varchar(11) = NULL, /*filter for only ad hoc queries or only from queries from modules*/
    @expert_mode bit = 0, /*returns additional columns and results*/
    @hide_help_table bit = 0, /*hides the "bottom table" that shows help and support information*/
    @format_output bit = 1, /*returns numbers formatted with commas and most decimals rounded away*/
    @get_all_databases bit = 0, /*looks for query store enabled user databases and returns combined results from all of them. Databases the login cannot access, or cannot read Query Store in, are skipped*/
    @include_databases nvarchar(max) = NULL, /*comma-separated (or one per line) list of databases to include (only when @get_all_databases = 1)*/
    @exclude_databases nvarchar(max) = NULL, /*comma-separated (or one per line) list of databases to exclude (only when @get_all_databases = 1)*/
    @workdays bit = 0, /*Use this to filter out weekends and after-hours queries*/
    @work_start time(0) = '9am', /*Use this to set a specific start of your work days*/
    @work_end time(0) = '5pm', /*Use this to set a specific end of your work days*/
    @regression_baseline_start_date datetimeoffset(7) = NULL, /*the begin date of the baseline that you are checking for regressions against (if any); no offset (or +00:00) means server local time, any other offset is used as given; converted to UTC internally*/
    @regression_baseline_end_date datetimeoffset(7) = NULL, /*the end date of the baseline that you are checking for regressions against (if any); no offset (or +00:00) means server local time, any other offset is used as given; converted to UTC internally*/
    @regression_comparator varchar(20) = NULL, /*what difference to use ('relative' or 'absolute') when comparing @sort_order's metric for the normal time period with the regression time period.*/
    @regression_direction varchar(20) = NULL, /*when comparing against the regression baseline, what do you want the results sorted by ('magnitude', 'improved', or 'regressed')?*/
    @include_query_hash_totals bit = 0, /*will add additional columns to final output with total resource usage by query hash within the requested date window, may be skewed by query_hash and query_plan_hash bugs with forced plans/plan guides*/
    @include_maintenance bit = 0, /*Set this bit to 1 to add maintenance operations such as index creation to the result set*/
    @find_high_impact bit = 0, /*finds the vital few queries consuming disproportionate resources across cpu, duration, reads, writes, memory, and executions*/
    @primary_window nvarchar(20) = NULL, /*with @find_high_impact, restricts results to queries whose majority activity is in this window: business, off-hours, or weekend*/
    @find_parameter_sensitive bit = 0, /*finds plan shapes whose runtime metrics swing wildly across executions of the same plan: classic parameter sensitivity*/
    @plan_parsing bit = 0, /*shreds each plan once and returns an extra result set of plan findings (eager index spools, missing indexes, non-SARGable predicates, etc.)*/
    @help bit = 0, /*return available parameter details, etc.*/
    @debug bit = 0, /*prints dynamic sql, statement length, parameter and variable values, and raw temp table contents*/
    @troubleshoot_performance bit = 0, /*set statistics xml on for queries against views*/
    @log_to_table bit = 0, /*enable logging to permanent tables instead of returning results*/
    @log_database_name sysname = NULL, /*database to store logging tables*/
    @log_schema_name sysname = NULL, /*schema to store logging tables*/
    @log_table_name_prefix sysname = N'QuickieStore', /*prefix for all logging table names*/
    @log_retention_days integer = 30, /*days of data to retain, 0 = keep indefinitely*/
    @version varchar(30) = NULL OUTPUT, /*OUTPUT; for support*/
    @version_date datetime = NULL OUTPUT /*OUTPUT; for support*/
)
WITH RECOMPILE
AS
BEGIN
SET STATISTICS XML OFF;
SET NOCOUNT ON;
SET XACT_ABORT OFF;
SET ROWCOUNT 0; /*a caller's SET ROWCOUNT would cut every read and write here; theirs comes back on exit*/
SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

BEGIN TRY
/*
These are for your outputs.
*/
SELECT
    @version = '7.0',
    @version_date = '20270101';

/*
Helpful section! For help.
*/
IF @help = 1
BEGIN
    /*
    Introduction
    */
    SELECT
        introduction =
           'hi, i''m sp_QuickieStore!' UNION ALL
    SELECT 'you got me from https://code.erikdarling.com' UNION ALL
    SELECT 'i can be used to quickly grab misbehaving queries from query store' UNION ALL
    SELECT 'the plan analysis is mostly up to you; XML shredding only happens when you set @plan_parsing = 1' UNION ALL
    SELECT 'so what can you do, and how do you do it? read below!' UNION ALL
    SELECT  'from your loving sql server consultant, erik darling: https://erikdarling.com';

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
                WHEN N'@database_name' THEN 'the name of the database you want to look at query store in'
                WHEN N'@sort_order' THEN 'the runtime metric you want to prioritize results by'
                WHEN N'@top' THEN 'the number of queries you want to pull back'
                WHEN N'@start_date' THEN 'the begin date of your search; no offset (or +00:00) means server local time, any other offset is used as given; converted to UTC internally'
                WHEN N'@end_date' THEN 'the end date of your search; no offset (or +00:00) means server local time, any other offset is used as given; converted to UTC internally; an end date at or before @start_date is replaced with one seven days after it, with a message. The numbers are those of whole Query Store intervals: an interval that overlaps the dates counts in full'
                WHEN N'@timezone' THEN 'user specified time zone to override dates displayed in results; without it they are in server local time, with the offset of each date on SQL Server 2022 and later and Azure, and with today''s offset on older versions'
                WHEN N'@execution_count' THEN 'the minimum number of executions a query must have. All of its plans in the time period count (after @execution_type_desc and @workdays), not only the plans that pass the other filters'
                WHEN N'@duration_ms' THEN 'a plan shows up if one of its intervals averaged this many ms or more. The results count all of its intervals in the time period'
                WHEN N'@execution_type_desc' THEN 'the type of execution you want to filter by (regular, aborted, exception, failed); failed bundles aborted and exception'
                WHEN N'@procedure_schema' THEN 'the schema of the procedure you''re searching for; without @procedure_name, all procedures in that schema'
                WHEN N'@procedure_name' THEN 'the name of the programmable object you''re searching for'
                WHEN N'@include_plan_ids' THEN 'a list of plan ids to search for; on 2022+ a dispatcher plan id covers the plans of its variants. With more than one include list, a plan that matches any of them is returned'
                WHEN N'@include_query_ids' THEN 'a list of query ids to search for; on 2022+ a parent query id covers its variants. With more than one include list, a plan that matches any of them is returned'
                WHEN N'@include_query_hashes' THEN 'a list of query hashes to search for. With more than one include list, a plan that matches any of them is returned'
                WHEN N'@include_plan_hashes' THEN 'a list of query plan hashes to search for. With more than one include list, a plan that matches any of them is returned'
                WHEN N'@include_sql_handles' THEN 'a list of sql handles to search for. With more than one include list, a plan that matches any of them is returned'
                WHEN N'@ignore_plan_ids' THEN 'a list of plan ids to ignore; on 2022+ a dispatcher plan id covers the plans of its variants'
                WHEN N'@ignore_query_ids' THEN 'a list of query ids to ignore; on 2022+ a parent query id covers its variants'
                WHEN N'@ignore_query_hashes' THEN 'a list of query hashes to ignore'
                WHEN N'@ignore_plan_hashes' THEN 'a list of query plan hashes to ignore'
                WHEN N'@ignore_sql_handles' THEN 'a list of sql handles to ignore'
                WHEN N'@query_text_search' THEN 'query text to search for; matched with LIKE, so _ % [ ] are treated as wildcards unless you set @escape_brackets = 1'
                WHEN N'@query_text_search_not' THEN 'query text to exclude; matched with LIKE, so _ % [ ] are treated as wildcards unless you set @escape_brackets = 1'
                WHEN N'@escape_brackets' THEN 'Set this bit to 1 to treat [, ], and _ as literals (not LIKE wildcards) in @query_text_search / @query_text_search_not; helpful for .NET Entity Framework and other ORM query text. Percent (%) stays a wildcard.'
                WHEN N'@escape_character' THEN 'Sets the ESCAPE character for special character searches, defaults to the SQL standard backslash (\) character'
                WHEN N'@only_queries_with_hints' THEN 'only return queries with query hints'
                WHEN N'@only_queries_with_feedback' THEN 'only return queries with query feedback'
                WHEN N'@only_queries_with_variants' THEN 'only return queries with query variants'
                WHEN N'@only_queries_with_forced_plans' THEN 'only return queries with forced plans; returns all plans of those queries'
                WHEN N'@only_queries_with_forced_plan_failures' THEN 'only return queries with forced plan failures; returns all plans of those queries'
                WHEN N'@wait_filter' THEN 'wait category to search for; category details are below. With @execution_type_desc or @workdays, only waits from executions that pass them count'
                WHEN N'@query_type' THEN 'filter for only ad hoc queries or only from queries from modules'
                WHEN N'@expert_mode' THEN 'returns additional columns and results. Memory grants and threads come from this database''s plan cache entries and need VIEW SERVER PERFORMANCE STATE (VIEW SERVER STATE before 2022); queries with the same text and query_hash share the totals'
                WHEN N'@hide_help_table' THEN 'hides the "bottom table" that shows help and support information'
                WHEN N'@format_output' THEN 'returns numbers formatted with commas and most decimals rounded away'
                WHEN N'@get_all_databases' THEN 'looks for query store enabled user databases and returns combined results from all of them. Databases the login cannot access, or cannot read Query Store in, are skipped. The last result set names the skipped databases that have Query Store on'
                WHEN N'@include_databases' THEN 'comma-separated (or one per line) list of databases to include (only when @get_all_databases = 1)'
                WHEN N'@exclude_databases' THEN 'comma-separated (or one per line) list of databases to exclude (only when @get_all_databases = 1)'
                WHEN N'@workdays' THEN 'use this to filter out weekends and after-hours queries'
                WHEN N'@work_start' THEN 'use this to set a specific start of your work days'
                WHEN N'@work_end' THEN 'use this to set a specific end of your work days; this time itself is not part of the work day, so use 00:00 for midnight'
                WHEN N'@regression_baseline_start_date' THEN 'the begin date of the baseline that you are checking for regressions against (if any); no offset (or +00:00) means server local time, any other offset is used as given; converted to UTC internally'
                WHEN N'@regression_baseline_end_date' THEN 'the end date of the baseline that you are checking for regressions against (if any); no offset (or +00:00) means server local time, any other offset is used as given; converted to UTC internally; the baseline period cannot overlap the current period, and without @start_date the current period starts at this date if it is later than the default start'
                WHEN N'@regression_comparator' THEN 'what difference to use (''relative'' or ''absolute'') when comparing @sort_order''s metric for the normal time period with any regression time period. With ''relative'', a change from 0 shows as NULL and ranks as the biggest regression, and 0 in both periods is 0.'
                WHEN N'@regression_direction' THEN 'when comparing against any regression baseline, what do you want the results sorted by (''magnitude'', ''improved'', or ''regressed'')?'
                WHEN N'@include_query_hash_totals' THEN N'will add additional columns to final output with total resource usage by query hash within the requested date window, may be skewed by query_hash and query_plan_hash bugs with forced plans/plan guides'
                WHEN N'@include_maintenance' THEN N'Set this bit to 1 to add maintenance operations such as index creation to the result set. The procedure''s own statements are left out with them at 0'
                WHEN N'@find_high_impact' THEN N'finds the vital few queries consuming disproportionate resources across cpu, duration, reads, writes, memory, and executions'
                WHEN N'@primary_window' THEN N'with @find_high_impact, restricts results to queries whose majority activity is in this window (business, off-hours, or weekend)'
                WHEN N'@find_parameter_sensitive' THEN N'finds plan shapes whose runtime metrics swing wildly across executions of the same plan: classic parameter sensitivity'
                WHEN N'@plan_parsing' THEN N'shreds each plan once and returns an extra result set of plan findings (eager index spools, missing indexes, non-SARGable predicates, etc.)'
                WHEN N'@help' THEN 'how you got here'
                WHEN N'@debug' THEN 'prints dynamic sql, statement length, parameter and variable values, and raw temp table contents'
                WHEN N'@troubleshoot_performance' THEN 'set statistics xml on for queries against views'
                WHEN N'@log_to_table' THEN 'enable logging to permanent tables instead of returning results'
                WHEN N'@log_database_name' THEN 'database to store logging tables'
                WHEN N'@log_schema_name' THEN 'schema to store logging tables'
                WHEN N'@log_table_name_prefix' THEN 'prefix for all logging table names'
                WHEN N'@log_retention_days' THEN 'days of data to retain, 0 = keep indefinitely'
                WHEN N'@version' THEN 'OUTPUT; for support'
                WHEN N'@version_date' THEN 'OUTPUT; for support'
            END,
        valid_inputs =
            CASE
                ap.name
                WHEN N'@database_name' THEN 'a database name with query store enabled'
                WHEN N'@sort_order' THEN 'cpu, logical reads, physical reads, writes, duration, memory, log, tempdb, executions, recent, plan count by hashes, cpu waits, lock waits, locks waits, latch waits, latches waits, buffer latch waits, buffer latches waits, buffer io waits, log waits, log io waits, network waits, network io waits, parallel waits, parallelism waits, memory waits, total waits, rows, total cpu, total logical reads, total physical reads, total writes, total duration, total memory, total log, total tempdb, total rows (avg/average prefix also accepted, e.g. avg cpu, average duration; waits are ranked by total wait time with or without it)'
                WHEN N'@top' THEN '0 or a positive integer up to 9,223,372,036,854,775,807'
                WHEN N'@start_date' THEN 'January 1, 1753, through December 31, 9999'
                WHEN N'@end_date' THEN 'January 1, 1753, through December 31, 9999'
                WHEN N'@timezone' THEN 'SELECT tzi.* FROM sys.time_zone_info AS tzi;'
                WHEN N'@execution_count' THEN 'a positive integer between 1 and 9,223,372,036,854,775,807'
                WHEN N'@duration_ms' THEN 'a positive integer between 1 and 9,223,372,036,854,775,807'
                WHEN N'@execution_type_desc' THEN 'regular, aborted, exception, failed'
                WHEN N'@procedure_schema' THEN 'a valid schema in your database'
                WHEN N'@procedure_name' THEN 'a valid programmable object in your database, can use wildcards; an exact name wins over a wildcard match. With @get_all_databases = 1, a name whose only wildcard is _ is a plain name'
                WHEN N'@include_plan_ids' THEN 'a string; comma separated for multiple ids'
                WHEN N'@include_query_ids' THEN 'a string; comma separated for multiple ids'
                WHEN N'@include_query_hashes' THEN 'a string; comma separated for multiple hashes'
                WHEN N'@include_plan_hashes' THEN 'a string; comma separated for multiple hashes'
                WHEN N'@include_sql_handles' THEN 'a string; comma separated for multiple handles'
                WHEN N'@ignore_plan_ids' THEN 'a string; comma separated for multiple ids'
                WHEN N'@ignore_query_ids' THEN 'a string; comma separated for multiple ids'
                WHEN N'@ignore_query_hashes' THEN 'a string; comma separated for multiple hashes'
                WHEN N'@ignore_plan_hashes' THEN 'a string; comma separated for multiple hashes'
                WHEN N'@ignore_sql_handles' THEN 'a string; comma separated for multiple handles'
                WHEN N'@query_text_search' THEN 'a string; leading and trailing wildcards will be added if missing. At most 4000 characters with them and any escape characters'
                WHEN N'@query_text_search_not' THEN 'a string; leading and trailing wildcards will be added if missing. At most 4000 characters with them and any escape characters'
                WHEN N'@escape_brackets' THEN '0 or 1'
                WHEN N'@escape_character' THEN 'some escape character, SQL standard is backslash (\)'
                WHEN N'@only_queries_with_hints' THEN '0 or 1'
                WHEN N'@only_queries_with_feedback' THEN '0 or 1'
                WHEN N'@only_queries_with_variants' THEN '0 or 1'
                WHEN N'@only_queries_with_forced_plans' THEN '0 or 1'
                WHEN N'@only_queries_with_forced_plan_failures' THEN '0 or 1'
                WHEN N'@wait_filter' THEN 'cpu, lock, latch, buffer latch, buffer io, log io, network io, parallelism, memory'
                WHEN N'@query_type' THEN 'ad hoc, adhoc, proc, procedure, whatever.'
                WHEN N'@expert_mode' THEN '0 or 1'
                WHEN N'@hide_help_table' THEN '0 or 1'
                WHEN N'@format_output' THEN '0 or 1'
                WHEN N'@get_all_databases' THEN '0 or 1'
                WHEN N'@include_databases' THEN 'a string; comma separated database names'
                WHEN N'@exclude_databases' THEN 'a string; comma separated database names'
                WHEN N'@workdays' THEN '0 or 1'
                WHEN N'@work_start' THEN 'a time like 8am, 9am or something'
                WHEN N'@work_end' THEN 'a time like 5pm, 6pm or something'
                WHEN N'@regression_baseline_start_date' THEN 'January 1, 1753, through December 31, 9999'
                WHEN N'@regression_baseline_end_date' THEN 'January 1, 1753, through December 31, 9999'
                WHEN N'@regression_comparator' THEN 'relative, absolute'
                WHEN N'@regression_direction' THEN 'regressed, worse, improved, better, magnitude, absolute, whatever'
                WHEN N'@include_query_hash_totals' THEN N'0 or 1'
                WHEN N'@include_maintenance' THEN N'0 or 1'
                WHEN N'@find_high_impact' THEN N'0 or 1'
                WHEN N'@primary_window' THEN N'business, off-hours, or weekend (any unambiguous prefix works: b, biz, off, overnight, w, wknd, etc.)'
                WHEN N'@find_parameter_sensitive' THEN N'0 or 1'
                WHEN N'@plan_parsing' THEN N'0 or 1'
                WHEN N'@help' THEN '0 or 1'
                WHEN N'@debug' THEN '0 or 1'
                WHEN N'@troubleshoot_performance' THEN '0 or 1'
                WHEN N'@log_to_table' THEN '0 or 1'
                WHEN N'@log_database_name' THEN 'a valid database name'
                WHEN N'@log_schema_name' THEN 'a valid schema name'
                WHEN N'@log_table_name_prefix' THEN 'a valid identifier of up to 110 characters'
                WHEN N'@log_retention_days' THEN 'a positive integer, or 0'
                WHEN N'@version' THEN 'none; OUTPUT'
                WHEN N'@version_date' THEN 'none; OUTPUT'
            END,
        defaults =
            CASE
                ap.name
                WHEN N'@database_name' THEN 'NULL; current database name if NULL'
                WHEN N'@sort_order' THEN 'cpu'
                WHEN N'@top' THEN '10'
                WHEN N'@start_date' THEN 'the last seven days, or the seven days before @end_date if you set only @end_date'
                WHEN N'@end_date' THEN 'NULL'
                WHEN N'@timezone' THEN 'NULL'
                WHEN N'@execution_count' THEN 'NULL'
                WHEN N'@duration_ms' THEN 'NULL'
                WHEN N'@execution_type_desc' THEN 'NULL'
                WHEN N'@procedure_schema' THEN 'NULL; dbo if NULL and procedure name is not NULL'
                WHEN N'@procedure_name' THEN 'NULL'
                WHEN N'@include_plan_ids' THEN 'NULL'
                WHEN N'@include_query_ids' THEN 'NULL'
                WHEN N'@include_query_hashes' THEN 'NULL'
                WHEN N'@include_plan_hashes' THEN 'NULL'
                WHEN N'@include_sql_handles' THEN 'NULL'
                WHEN N'@ignore_plan_ids' THEN 'NULL'
                WHEN N'@ignore_query_ids' THEN 'NULL'
                WHEN N'@ignore_query_hashes' THEN 'NULL'
                WHEN N'@ignore_plan_hashes' THEN 'NULL'
                WHEN N'@ignore_sql_handles' THEN 'NULL'
                WHEN N'@query_text_search' THEN 'NULL'
                WHEN N'@query_text_search_not' THEN 'NULL'
                WHEN N'@escape_brackets' THEN '0'
                WHEN N'@escape_character' THEN '\'
                WHEN N'@only_queries_with_hints' THEN '0'
                WHEN N'@only_queries_with_feedback' THEN '0'
                WHEN N'@only_queries_with_variants' THEN '0'
                WHEN N'@only_queries_with_forced_plans' THEN '0'
                WHEN N'@only_queries_with_forced_plan_failures' THEN '0'
                WHEN N'@wait_filter' THEN 'NULL'
                WHEN N'@query_type' THEN 'NULL'
                WHEN N'@expert_mode' THEN '0'
                WHEN N'@hide_help_table' THEN '0'
                WHEN N'@format_output' THEN '1'
                WHEN N'@get_all_databases' THEN '0'
                WHEN N'@include_databases' THEN 'NULL'
                WHEN N'@exclude_databases' THEN 'NULL'
                WHEN N'@workdays' THEN '0'
                WHEN N'@work_start' THEN '9am'
                WHEN N'@work_end' THEN '5pm'
                WHEN N'@regression_baseline_start_date' THEN 'NULL'
                WHEN N'@regression_baseline_end_date' THEN 'NULL; One week after @regression_baseline_start_date if that is specified, but no later than @start_date if the baseline starts before it'
                WHEN N'@regression_comparator' THEN 'NULL; absolute if @regression_baseline_start_date is specified'
                WHEN N'@regression_direction' THEN 'NULL; regressed if @regression_baseline_start_date is specified'
                WHEN N'@include_query_hash_totals' THEN N'0'
                WHEN N'@include_maintenance' THEN N'0'
                WHEN N'@find_high_impact' THEN N'0'
                WHEN N'@primary_window' THEN N'NULL'
                WHEN N'@find_parameter_sensitive' THEN N'0'
                WHEN N'@plan_parsing' THEN N'0'
                WHEN N'@help' THEN '0'
                WHEN N'@debug' THEN '0'
                WHEN N'@troubleshoot_performance' THEN '0'
                WHEN N'@log_to_table' THEN '0'
                WHEN N'@log_database_name' THEN 'NULL; current database'
                WHEN N'@log_schema_name' THEN 'NULL; dbo'
                WHEN N'@log_table_name_prefix' THEN 'QuickieStore'
                WHEN N'@log_retention_days' THEN '30'
                WHEN N'@version' THEN 'none; OUTPUT'
                WHEN N'@version_date' THEN 'none; OUTPUT'
            END
    FROM sys.all_parameters AS ap
    JOIN sys.all_objects AS o
      ON ap.object_id = o.object_id
    JOIN sys.types AS t
      ON  ap.system_type_id = t.system_type_id
      AND ap.user_type_id = t.user_type_id
    WHERE o.name = N'sp_QuickieStore'
    ORDER BY
        ap.parameter_id
    OPTION(RECOMPILE/*sp_QuickieStore own statement*/);

    /*
    Wait categories: Only 2017+
    */
    IF EXISTS
    (
        SELECT
            1/0
        FROM sys.all_objects AS ao
        WHERE ao.name = N'query_store_wait_stats'
    )
    BEGIN
        SELECT
            wait_categories =
               'cpu (1): SOS_SCHEDULER_YIELD' UNION ALL
        SELECT 'lock (3): LCK_M_%' UNION ALL
        SELECT 'latch (4): LATCH_%' UNION ALL
        SELECT 'buffer latch (5): PAGELATCH_%' UNION ALL
        SELECT 'buffer io (6): PAGEIOLATCH_%' UNION ALL
        SELECT 'log io (14): LOGMGR, LOGBUFFER, LOGMGR_RESERVE_APPEND, LOGMGR_FLUSH, LOGMGR_PMM_LOG, CHKPT, WRITELOG' UNION ALL
        SELECT 'network io (15): ASYNC_NETWORK_IO, NET_WAITFOR_PACKET, PROXY_NETWORK_IO, EXTERNAL_SCRIPT_NETWORK_IOF' UNION ALL
        SELECT 'parallelism (16): CXPACKET, EXCHANGE, HT%, BMP%, BP%' UNION ALL
        SELECT 'memory (17): RESOURCE_SEMAPHORE, CMEMTHREAD, CMEMPARTITIONED, EE_PMOLOCK, MEMORY_ALLOCATION_EXT, RESERVED_MEMORY_ALLOCATION_EXT, MEMORY_GRANT_UPDATE';
    END;

    /*
    Results
    */
    SELECT
        results =
           'results returned at the end of the procedure:' UNION ALL
    SELECT REPLICATE('-', 100) UNION ALL
    SELECT 'Runtime Stats: data from query_store_runtime_stats, along with query plan, query text, wait stats (2017+, when enabled), and parent object' UNION ALL
    SELECT '    top_waits: top 5 Query Store wait categories for this plan with total wait time in ms' UNION ALL
    SELECT REPLICATE('-', 100) UNION ALL
    SELECT 'Compilation Stats (expert mode only): data from query_store_query about compilation metrics' UNION ALL
    SELECT REPLICATE('-', 100) UNION ALL
    SELECT 'Resource Stats (expert mode only): data from dm_exec_query_stats, when available' UNION ALL
    SELECT 'query store does not currently track some details about memory grants and thread usage' UNION ALL
    SELECT 'so i go back to a plan cache view to try to track it down' UNION ALL
    SELECT REPLICATE('-', 100) UNION ALL
    SELECT 'Query Store Plan Feedback (2022+, expert mode, or when using only_queries_with_feedback): Lists queries that have been adjusted based on automated feedback mechanisms' UNION ALL
    SELECT REPLICATE('-', 100) UNION ALL
    SELECT 'Query Store Hints (2022+, expert mode or when using @only_queries_with_hints): lists hints applied to queries from automated feedback mechanisms' UNION ALL
    SELECT REPLICATE('-', 100) UNION ALL
    SELECT 'Query Variants (2022+, expert mode or when using @only_queries_with_variants): lists plan variants from the Parameter Sensitive Plan feedback mechanism' UNION ALL
    SELECT REPLICATE('-', 100) UNION ALL
    SELECT 'Query Store Waits By Query (2017+, expert mode only): information about query duration and logged wait stats' UNION ALL
    SELECT 'it can sometimes be useful to compare query duration to query wait times' UNION ALL
    SELECT REPLICATE('-', 100) UNION ALL
    SELECT 'Query Store Waits Total (2017+, expert mode only): wait stats totals for the queries in the results above, in the chosen date range' UNION ALL
    SELECT REPLICATE('-', 100) UNION ALL
    SELECT 'Query Replicas (2022+, expert mode only): lists plans forced on AG replicas' UNION ALL
    SELECT REPLICATE('-', 100) UNION ALL
    SELECT 'Plan Findings (only when @plan_parsing = 1): one row per plan and rule, returned after the result sets above. Columns:' UNION ALL
    SELECT '    database_name, query_id, plan_id, rule_id, rule_name, finding (the details), object_name, node_ids (plan operator ids; "4, 7, 12 and 3 more")' UNION ALL
    SELECT 'each plan is converted to XML and shredded once, then the rules run over the shredded rows. rules, by rule_id:' UNION ALL
    SELECT '    0 plan not checked, 1 eager index spool, 2 serial plan, 3 scalar UDF, 4 lookup with predicate, 5 NOT IN on nullable column,' UNION ALL
    SELECT '    6 implicit conversion prevents seek, 7 missing index request, 8 late filter, 9 scan with residual predicate,' UNION ALL
    SELECT '    10 non-SARGable predicate, 11 table-valued function, 12 TOP over scan, 13 many-to-many merge join,' UNION ALL
    SELECT '    14 table variable, 15 remote query, 16 wide DML, 17 Standard Edition batch mode DOP 2, 18 scan on inner side of nested loops,' UNION ALL
    SELECT '    19 long compile' UNION ALL
    SELECT 'advice to change a system table (schema sys) is left out' UNION ALL
    SELECT 'no row means the rule did not fire, or the plan did not have the attribute the rule reads (older builds omit some)' UNION ALL
    SELECT 'cannot be combined with @find_high_impact, @find_parameter_sensitive, the @regression_ parameters or @log_to_table' UNION ALL
    SELECT REPLICATE('-', 100) UNION ALL
    SELECT 'Query Store Options (expert mode only): details about current query store configuration';

    /*
    High Impact column guide
    */
    SELECT
        high_impact_columns =
           'when using @find_high_impact = 1, the result set contains these columns:' UNION ALL
    SELECT REPLICATE('-', 100) UNION ALL
    SELECT 'this mode honors @top, @sort_order (as a tiebreak), @work_start/@work_end, @primary_window, and the' UNION ALL
    SELECT '    query-hash include/ignore lists (@include_query_hashes, @ignore_query_hashes), which filter before' UNION ALL
    SELECT '    the top-N picks so filtered-out hashes do not consume slots. Shares and percentiles are still' UNION ALL
    SELECT '    computed over the FULL workload: ignoring a query does not change what percent of the server' UNION ALL
    SELECT '    another query consumed. With @include_maintenance = 0 the full workload is the one without' UNION ALL
    SELECT '    maintenance queries, so shares are of the total without them. Results here are query_hash-grained, so the plan-hash lists and the other' UNION ALL
    SELECT '    filter parameters do not apply.' UNION ALL
    SELECT '    @top is per resource dimension (top N by cpu, by duration, by reads, etc., unioned), so the result' UNION ALL
    SELECT '    set typically contains several times @top rows.' UNION ALL
    SELECT REPLICATE('-', 100) UNION ALL
    SELECT 'database_name: the database being analyzed' UNION ALL
    SELECT 'start_date, end_date: the time window analyzed, in server local time, or in @timezone when that is set' UNION ALL
    SELECT REPLICATE('-', 100) UNION ALL
    SELECT 'primary_window: when this query runs most. Business (during @work_start to @work_end on weekdays),' UNION ALL
    SELECT '    Off-hours (weekday nights), Weekend, or Spread (no single window > 50%). Percentage shown.' UNION ALL
    SELECT '    The hours are in server local time, and @timezone does not move them. A NULL hour is 8 hours' UNION ALL
    SELECT '    from the other one, or 09:00 to 17:00 when both are NULL. Equal hours mean all day.' UNION ALL
    SELECT '    Unknown: a Query Store interval longer than 60 minutes (the 1440 minute setting) can cross a' UNION ALL
    SELECT '    window boundary, so the window cannot be told. @primary_window leaves these queries out.' UNION ALL
    SELECT '    Use @primary_window = ''business'' / ''off-hours'' / ''weekend'' to filter to queries whose majority activity falls in that window.' UNION ALL
    SELECT REPLICATE('-', 100) UNION ALL
    SELECT 'object_name: the stored procedure, function, or trigger this query belongs to, or "Adhoc" for ad hoc SQL' UNION ALL
    SELECT 'query_sql_text: representative query text (the most-executed variant for this query_hash)' UNION ALL
    SELECT 'query_plan: the most recent execution plan (XML) for this query_hash' UNION ALL
    SELECT 'top_waits: top 3 Query Store wait categories with total wait time in ms (SQL 2017+ with wait stats enabled, omitted otherwise)' UNION ALL
    SELECT 'query_hash: the query_hash that groups all parameterized variants of the same query' UNION ALL
    SELECT 'query_count: how many distinct query_ids share this hash (parameterized variants)' UNION ALL
    SELECT 'plan_count: how many distinct plans exist across all variants. >1 may indicate plan instability.' UNION ALL
    SELECT 'query_id_list, plan_id_list: comma-separated IDs for drilling into Query Store views' UNION ALL
    SELECT REPLICATE('-', 100) UNION ALL
    SELECT 'impact_score: 0.00 to 1.00. The average PERCENT_RANK across all active resource dimensions.' UNION ALL
    SELECT '    0.90 means this query outranks 90% of all queries in the database on the metrics where it registers.' UNION ALL
    SELECT '    A query is shown with a score of 0.50 or more, or 10% of any total. For the 10% rule the query''s own' UNION ALL
    SELECT '    total must be at least 1,000 ms (cpu, duration), 100 MB (reads, writes, memory, tempdb),' UNION ALL
    SELECT '    1,000 executions or 100,000 rows.' UNION ALL
    SELECT '    A dimension is "active" when the query accounts for >= 0.1% of the total.' UNION ALL
    SELECT '    A metric with a total of 0 does not count. tempdb is NULL before SQL Server 2017, which does not record it.' UNION ALL
    SELECT 'high_signals: which dimensions scored above the 80th percentile (e.g. "cpu, duration, physical reads")' UNION ALL
    SELECT REPLICATE('-', 100) UNION ALL
    SELECT 'total_executions: how many times this query_hash executed in the time window' UNION ALL
    SELECT 'cpu_share, duration_share, physical_reads_share, writes_share, memory_share, executions_share, tempdb_share, rows_share:' UNION ALL
    SELECT '    what percentage of the server''s total for that metric this single query_hash consumed.' UNION ALL
    SELECT '    This is the 80/20 answer: "this one query is X% of all CPU on the server."' UNION ALL
    SELECT 'total_cpu_ms, total_duration_ms, total_physical_reads_mb, total_writes_mb, total_memory_mb,' UNION ALL
    SELECT '    total_tempdb_mb, total_rows, max_dop: absolute window totals, so a big share on a quiet server' UNION ALL
    SELECT '    is not mistaken for a big number. Shares answer "how dominant"; these answer "how much".' UNION ALL
    SELECT 'resource_metrics: clickable XML rollup of total/avg/min/max for cpu, duration, physical reads, writes, memory,' UNION ALL
    SELECT '    tempdb, executions, rows, and max DOP. Click the column in SSMS to see the full breakdown.' UNION ALL
    SELECT REPLICATE('-', 100) UNION ALL
    SELECT 'diagnostics: rule-based signals layered on top of the score:' UNION ALL
    SELECT '    wait time (dur/cpu=Nx) - duration far exceeds CPU time, meaning the query spends most of its time waiting' UNION ALL
    SELECT '        (blocking, resource contention, I/O). The multiplier shows how much worse duration is vs CPU.' UNION ALL
    SELECT '    param sensitive (1 plan, cpu Nx) - single plan but wildly varying CPU times across executions.' UNION ALL
    SELECT '        Classic parameter sniffing: one plan shape that works for some parameter values but not others.' UNION ALL
    SELECT '    plan instability (N plans) - N different plan shapes (query_plan_hash), more than one, with fewer than' UNION ALL
    SELECT '        5 executions per shape. Texts with the word RECOMPILE are left out.' UNION ALL
    SELECT '        The optimizer keeps recompiling frequently, which usually means inconsistent performance.' UNION ALL
    SELECT '    spills/spools (N MB/exec) - at least 1 MB/exec of writes, or of tempdb space (2017+), on a query without' UNION ALL
    SELECT '        the words INSERT, UPDATE, DELETE, MERGE or INTO. N is the larger of the two.' UNION ALL
    SELECT '        This typically means tempdb spills from underestimated memory grants, or worktable spools.' UNION ALL
    SELECT REPLICATE('-', 100) UNION ALL
    SELECT 'volatile_metrics: flags metrics with extreme variance: (max - min) / avg > 10x.' UNION ALL
    SELECT '    Only flagged when the absolute max exceeds meaningful thresholds (1s duration, 100ms CPU, 1MB physical reads/writes/memory).' UNION ALL
    SELECT '    High volatility means the query''s performance is unpredictable, even if the average looks acceptable.'  UNION ALL
    SELECT REPLICATE('-', 100) UNION ALL
    SELECT 'WORKLOAD CONCENTRATION SUMMARY (separate result set, returned before the query details):' UNION ALL
    SELECT 'total_query_hashes: how many distinct query_hashes had executions in the time window' UNION ALL
    SELECT 'surfaced_query_hashes: how many are in the detail result set, after top-N, the score or share filter and @primary_window' UNION ALL
    SELECT 'top_n_cpu_pct, top_n_duration_pct, top_n_reads_pct, top_n_writes_pct, top_n_memory_pct, top_n_executions_pct,' UNION ALL
    SELECT 'top_n_tempdb_pct, top_n_rows_pct:' UNION ALL
    SELECT '    what percentage of the server''s total for each metric the queries in the detail result account for.' UNION ALL
    SELECT '    If top_n_cpu_pct = 88.2, the surfaced queries are 88.2% of all CPU in the time window.' UNION ALL
    SELECT 'workload_profile: Concentrated (>= 50%), Moderate (25-49%), Flat (< 25%), or No results (no detail rows).' UNION ALL
    SELECT '    Based on the highest concentration across the metrics where the surfaced queries together reach' UNION ALL
    SELECT '    the minimum amounts for a large share (1,000 ms, 100 MB, 1,000 executions, 100,000 rows).' UNION ALL
    SELECT '    Concentrated: a few queries dominate. Tuning them individually will have the most impact.' UNION ALL
    SELECT '    Moderate: some outliers, but a long tail of smaller queries also matters.' UNION ALL
    SELECT '    Flat: no dominant queries. Individual query tuning has limited value.' UNION ALL
    SELECT 'recommendation: actionable guidance based on the workload profile.' UNION ALL
    SELECT '    For flat workloads: consider forced parameterization, look for missing schema prefixes,' UNION ALL
    SELECT '    temp table patterns causing recompilation, or RECOMPILE hints generating unique plans.';

    /*
    Parameter Sensitive column guide
    */
    SELECT
        parameter_sensitive_columns =
           'when using @find_parameter_sensitive = 1, results are one row per plan shape (query_hash + query_plan_hash) with these columns:' UNION ALL
    SELECT REPLICATE('-', 100) UNION ALL
    SELECT 'a plan shape groups every plan_id that compiled to the same query_plan_hash for the same query_hash,' UNION ALL
    SELECT '    so recompiles of the same plan are analyzed together. Wild metric swings within one shape mean' UNION ALL
    SELECT '    the same plan is fast for some parameter values and slow for others: classic parameter sensitivity.' UNION ALL
    SELECT '    Only regular executions feed the statistics; aborted and exception executions are counted separately.' UNION ALL
    SELECT '    This mode honors @top, @sort_order, @execution_count, @duration_ms, and the hash-based' UNION ALL
    SELECT '    include/ignore lists (@include_query_hashes, @ignore_query_hashes, @include_plan_hashes,' UNION ALL
    SELECT '    @ignore_plan_hashes), which filter shapes before the top-N cut. The other filter parameters' UNION ALL
    SELECT '    (@procedure_name, @query_text_search, the id-based lists, etc.) do not apply here.' UNION ALL
    SELECT '    Maintenance queries are left out unless @include_maintenance = 1.' UNION ALL
    SELECT REPLICATE('-', 100) UNION ALL
    SELECT 'database_name: the database being analyzed' UNION ALL
    SELECT 'start_date, end_date: the time window analyzed' UNION ALL
    SELECT 'object_name: the stored procedure, function, or trigger this query belongs to, or "Adhoc" for ad hoc SQL' UNION ALL
    SELECT 'query_sql_text: representative query text (the most-executed query_id in this shape)' UNION ALL
    SELECT 'query_plan: the most recently executed plan (XML) for this shape' UNION ALL
    SELECT 'top_waits: top 3 Query Store wait categories for this shape with total wait time in ms (SQL 2017+ with wait stats enabled, omitted otherwise)' UNION ALL
    SELECT 'query_hash, query_plan_hash: the grouping keys' UNION ALL
    SELECT 'query_count, plan_count: distinct query_ids and plan_ids that make up this shape' UNION ALL
    SELECT 'shapes_for_query_hash: how many distinct plan shapes this query_hash has in the time window.' UNION ALL
    SELECT '    1 shape with high volatility = one plan that cannot serve every parameter value.' UNION ALL
    SELECT '    Multiple shapes = the optimizer also flips plans; check the other shapes'' averages in signals.' UNION ALL
    SELECT 'query_id_list, plan_id_list: comma-separated IDs for drilling into Query Store views' UNION ALL
    SELECT REPLICATE('-', 100) UNION ALL
    SELECT 'ranked_on, volatility_score: results are ranked by the coefficient of variation (stdev / average) of the' UNION ALL
    SELECT '    @sort_order metric (cpu, duration, physical reads, writes, memory, rows, tempdb; anything else = cpu),' UNION ALL
    SELECT '    multiplied by the log of the total work the shape did in the window for that metric, and by the log of' UNION ALL
    SELECT '    its average for one execution. Volatility alone is scale-blind (a 3ms query that sometimes hits 60ms' UNION ALL
    SELECT '    would outrank a 2 second query that sometimes hits 40 seconds), so a shape has to be both volatile and' UNION ALL
    SELECT '    expensive to rank highly. A tiny query with a few slow executions ranks low, even when it runs very often.' UNION ALL
    SELECT '    A shape with 1,000 or more executions whose swing in that metric comes from one slow execution' UNION ALL
    SELECT '    sorts after all the others, and shows only when there is room in @top.' UNION ALL
    SELECT '    volatility_score is the raw coefficient of variation: the stdev is properly combined across runtime' UNION ALL
    SELECT '    stat intervals, weighted by executions, so one weird interval does not dominate.' UNION ALL
    SELECT '    0 = perfectly stable, 1 = the stdev equals the average, bigger = wilder.' UNION ALL
    SELECT 'signals: rule-based reads on the swings. Nx means max is N times min for that metric' UNION ALL
    SELECT '    (tiny mins are floored at 0.001 ms / 1 row first, so extreme ratios are lower bounds; displayed' UNION ALL
    SELECT '    ratios cap at 9999+, and "rows flat" means the shape never returned a row):' UNION ALL
    SELECT '    parameter sensitive (cpu Nx, rows Nx) - big cpu swings while rows barely move. The plan does wildly' UNION ALL
    SELECT '        different amounts of work for similar-sized results: the strongest sniffing signal.' UNION ALL
    SELECT '    one slow execution (cpu Nx) - the same swings, but one execution among 1,000 or more explains them.' UNION ALL
    SELECT '        A statistics update or a cold read does this too, so it does not show parameter sensitivity.' UNION ALL
    SELECT '    row driven (cpu Nx, rows Nx) - cpu swings of 20x or more that track row count swings. Work scales with' UNION ALL
    SELECT '        honest data volume, so this is probably not a parameter sensitivity problem. Needs a max cpu of 10 ms.' UNION ALL
    SELECT '    mixed swings (cpu Nx, rows Nx) - cpu moves more than the row count swings alone explain, but not' UNION ALL
    SELECT '        decisively; look for parameter sensitivity layered on top of honest data-volume variance.' UNION ALL
    SELECT '    intermittent waits (duration Nx, cpu Nx) - duration swings without cpu swings: blocking, grants, or I/O,' UNION ALL
    SELECT '        not parameter sensitivity. Check top_waits. A max cpu under 10 ms shows as "cpu flat".' UNION ALL
    SELECT '    memory grant swings (Nx) / tempdb swings (Nx) - grant or spill behavior varies between executions.' UNION ALL
    SELECT '    timed out or cancelled N times / errored N times - aborted (client timeout/cancel) and exception executions.' UNION ALL
    SELECT '        Timeouts on a volatile shape are often the bad-parameter executions themselves.' UNION ALL
    SELECT '    psp variants involved (2022+) - Parameter Sensitive Plan optimization already dispatched variants here.' UNION ALL
    SELECT '    other plan shapes exist (N, avg cpu X to Y ms) - the same query_hash compiled to other shapes whose' UNION ALL
    SELECT '        averages diverge: the optimizer is flipping between good and bad plans.' UNION ALL
    SELECT REPLICATE('-', 100) UNION ALL
    SELECT 'total_executions, aborted_executions, exception_executions: execution counts for this shape in the window' UNION ALL
    SELECT 'min/avg/max cpu, duration (ms) and rows, each with a volatility (coefficient of variation) column' UNION ALL
    SELECT 'last_execution_time: the most recent regular execution of this shape in the time window' UNION ALL
    SELECT 'variance_metrics: clickable XML rollup with min/avg/max/volatility for memory, physical reads, writes,' UNION ALL
    SELECT '    and tempdb (2017+), plus max DOP. Click the column in SSMS to see the full breakdown.' UNION ALL
    SELECT REPLICATE('-', 100) UNION ALL
    SELECT 'what this mode cannot tell you: Query Store never records which parameter values produced the min or max,' UNION ALL
    SELECT '    so this convicts the query, not the values. Compare compiled parameter values across the plan_ids in' UNION ALL
    SELECT '    plan_id_list, or use sp_HumanEvents to catch live executions with runtime parameter values.' UNION ALL
    SELECT REPLICATE('-', 100) UNION ALL
    SELECT 'SHAPE VOLATILITY SUMMARY (separate result set, returned before the query details):' UNION ALL
    SELECT 'total_shapes: how many plan shapes had regular executions in the time window' UNION ALL
    SELECT 'shapes_past_floors: how many cleared the noise floors (executions and minimum cpu/duration)' UNION ALL
    SELECT 'surfaced_shapes: how many made it into the detail result set after hash filters and top-N ranking' UNION ALL
    SELECT 'multi_shape_query_hashes: how many query_hashes compiled to more than one plan shape in the window' UNION ALL
    SELECT 'wait_stats: whether the per-shape top_waits column is available, and why not when it is not' UNION ALL
    SELECT 'ranked_on: which metric''s volatility ranked the results, from @sort_order (work-weighted)';

    /*
    Plan count by hashes guide
    */
    SELECT
        plan_count_by_hashes_columns =
           'when using @sort_order = ''plan count by hashes'', results are one row per query hash:' UNION ALL
    SELECT REPLICATE('-', 100) UNION ALL
    SELECT 'the top @top query hashes by how many plan hashes (plan shapes) they have in the time window.' UNION ALL
    SELECT '    the filters choose the query hashes: a hash needs at least one plan that passes them. The plan' UNION ALL
    SELECT '    hashes are counted over every plan of the hash that ran in the window (time period,' UNION ALL
    SELECT '    @execution_type_desc, and @workdays).' UNION ALL
    SELECT '    each row shows one representative plan: of the plans that pass the filters, the one with the most' UNION ALL
    SELECT '    executions in the window, then the most recently run one. The runtime columns, query text, and' UNION ALL
    SELECT '    query_plan are for that plan.' UNION ALL
    SELECT REPLICATE('-', 100) UNION ALL
    SELECT 'query_hash_from_hash_counting: the query hash' UNION ALL
    SELECT 'plan_hash_count_for_query_hash: distinct plan hashes (plan shapes). The results are ranked on this.' UNION ALL
    SELECT 'the columns below count over every plan of the query hash that ran in the window, to show why it has' UNION ALL
    SELECT '    so many plans:' UNION ALL
    SELECT 'plan_count_reasons: the counts below in words, one sentence for each rule that applies, joined by | .' UNION ALL
    SELECT '    NULL when no rule applies. The rules:' UNION ALL
    SELECT '    more than one query text, and at least half as many texts as query_ids, not counting Parameter' UNION ALL
    SELECT '        Sensitive Plan variants: the texts differ only in literal values. When a text starts with a' UNION ALL
    SELECT '        parameter list, the texts are parameterized already, and differ in the declared parameters' UNION ALL
    SELECT '        (often the length of a string parameter) or in comments or white space' UNION ALL
    SELECT '    more than one batch, and at least half as many batches as query_ids: the statement uses a temp' UNION ALL
    SELECT '        table or table variable and runs in batches whose text changes' UNION ALL
    SELECT '    more than one context setting: it compiled under different SET options, with the ones that differ' UNION ALL
    SELECT '    more than one module: the same statement is in several modules' UNION ALL
    SELECT '    more plan hashes than query_ids: queries compiled more than one plan shape each' UNION ALL
    SELECT '    any Parameter Sensitive Plan variants (2022+)' UNION ALL
    SELECT '    more than one compatibility level' UNION ALL
    SELECT 'plan_id_count_for_query_hash: distinct plans. Many plans but few shapes means the same plan compiled again.' UNION ALL
    SELECT 'query_id_count_for_query_hash: distinct query_ids. Query Store makes a new query_id for each different' UNION ALL
    SELECT '    combination of query text, context settings, parent object, and, for some queries, batch.' UNION ALL
    SELECT 'query_text_id_count_for_query_hash: distinct query texts' UNION ALL
    SELECT 'batch_sql_handle_count_for_query_hash: distinct batches. Query Store fills batch_sql_handle only for' UNION ALL
    SELECT '    queries that use a temp table or table variable, and gives the same statement in each batch its own query_id.' UNION ALL
    SELECT 'object_id_count_for_query_hash: distinct modules (ad hoc statements are not counted)' UNION ALL
    SELECT 'compatibility_level_count_for_query_hash: distinct compatibility levels the plans compiled under' UNION ALL
    SELECT 'context_settings_count_for_query_hash: distinct context settings (SET options, language, date format, and so on)' UNION ALL
    SELECT 'context_settings_that_differ_for_query_hash: the settings that differ across those context settings' UNION ALL
    SELECT 'variant_query_count_for_query_hash (2022+): query_ids that are Parameter Sensitive Plan variants';

    /*
    Limitations
    */
    SELECT
        limitations =
           'frigid shortcomings:'  UNION ALL
    SELECT 'you need to be on at least SQL Server 2016 SP2, 2017 CU3, or any higher version to run this' UNION ALL
    SELECT 'if you''re on azure sql db then you''ll need to be in compat level 130' UNION ALL
    SELECT 'i do not currently support synapse or edge or other memes, and azure sql db support is not guaranteed';

    /*
    License to F5
    */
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
END; /*End @help section*/


/*
The values below are checked against fixed lists of lowercase words.
When the database that holds this procedure has a case sensitive
collation, 'Duration' or 'Improved' would miss those lists and fall
back to a different value, so lowercase them once before any check.
The collation is named because a Turkish one lowercases I to a dotless i.
*/
SELECT
    @sort_order = LOWER(@sort_order COLLATE Latin1_General_100_CI_AS),
    @regression_comparator = LOWER(@regression_comparator COLLATE Latin1_General_100_CI_AS),
    @regression_direction = LOWER(@regression_direction COLLATE Latin1_General_100_CI_AS),
    @execution_type_desc = NULLIF(LOWER(@execution_type_desc COLLATE Latin1_General_100_CI_AS), ''),
    @wait_filter = LOWER(@wait_filter COLLATE Latin1_General_100_CI_AS);


/*
A NULL bit parameter means its default. This runs before the first check reads one:
a NULL mode switch matches neither = 0 nor = 1
*/
SELECT
    @escape_brackets =
        ISNULL(@escape_brackets, 0),
    @only_queries_with_hints =
        ISNULL(@only_queries_with_hints, 0),
    @only_queries_with_feedback =
        ISNULL(@only_queries_with_feedback, 0),
    @only_queries_with_variants =
        ISNULL(@only_queries_with_variants, 0),
    @only_queries_with_forced_plans =
        ISNULL(@only_queries_with_forced_plans, 0),
    @only_queries_with_forced_plan_failures =
        ISNULL(@only_queries_with_forced_plan_failures, 0),
    @expert_mode =
        ISNULL(@expert_mode, 0),
    @hide_help_table =
        ISNULL(@hide_help_table, 0),
    @format_output =
        ISNULL(@format_output, 1),
    @get_all_databases =
        ISNULL(@get_all_databases, 0),
    @workdays =
        ISNULL(@workdays, 0),
    @include_query_hash_totals =
        ISNULL(@include_query_hash_totals, 0),
    @include_maintenance =
        ISNULL(@include_maintenance, 0),
    @find_high_impact =
        ISNULL(@find_high_impact, 0),
    @find_parameter_sensitive =
        ISNULL(@find_parameter_sensitive, 0),
    @plan_parsing =
        ISNULL(@plan_parsing, 0),
    @help =
        ISNULL(@help, 0),
    @debug =
        ISNULL(@debug, 0),
    @troubleshoot_performance =
        ISNULL(@troubleshoot_performance, 0),
    @log_to_table =
        ISNULL(@log_to_table, 0);


/*
Normalize Sort Order.
Allow avg/average prefix for backwards compatibility,
e.g. 'avg cpu' or 'average cpu' maps to 'cpu'.
*/
IF LOWER(@sort_order COLLATE Latin1_General_100_CI_AS) LIKE 'average %'
BEGIN
    SELECT
        @sort_order = LTRIM(SUBSTRING(@sort_order, 9, LEN(@sort_order)));
END;

IF LOWER(@sort_order COLLATE Latin1_General_100_CI_AS) LIKE 'avg %'
BEGIN
    SELECT
        @sort_order = LTRIM(SUBSTRING(@sort_order, 5, LEN(@sort_order)));
END;

/*
Validate Sort Order.
We do this super early on, because we care about it even
when populating the tables that we declare very soon.
*/
IF @sort_order NOT IN
   (
       'cpu',
       'logical reads',
       'physical reads',
       'writes',
       'duration',
       'memory',
       'log',
       'tempdb',
       'executions',
       'recent',
       'plan count by hashes',
       'cpu waits',
       'lock waits',
       'locks waits',
       'latch waits',
       'latches waits',
       'buffer latch waits',
       'buffer latches waits',
       'buffer io waits',
       'log waits',
       'log io waits',
       'network waits',
       'network io waits',
       'parallel waits',
       'parallelism waits',
       'memory waits',
       'total waits',
       'rows',
       'total cpu',
       'total logical reads',
       'total physical reads',
       'total writes',
       'total duration',
       'total memory',
       'total log',
       'total tempdb',
       'total rows'
   )
BEGIN
   RAISERROR('The sort order (%s) you chose is so out of this world that I''m using cpu instead', 10, 1, @sort_order) WITH NOWAIT;

   SELECT
       @sort_order = 'cpu';
END;

DECLARE
    @sort_order_is_a_wait bit;

/*
Checks if the sort order is for a wait.
Cuts out a lot of repetition.
*/
IF LOWER(@sort_order COLLATE Latin1_General_100_CI_AS) IN
   (
       'cpu waits',
       'lock waits',
       'locks waits',
       'latch waits',
       'latches waits',
       'buffer latch waits',
       'buffer latches waits',
       'buffer io waits',
       'log waits',
       'log io waits',
       'network waits',
       'network io waits',
       'parallel waits',
       'parallelism waits',
       'memory waits',
       'total waits'
   )
BEGIN
   SELECT
       @sort_order_is_a_wait = 1;
END;

/*
We also validate regression mode super early.
We need to do this here so we can build @ColumnDefinitions correctly.
It also lets us fail fast, if needed.
*/
DECLARE
    @regression_mode bit;

/*
Set @regression_mode if the given arguments indicate that
we are checking for regressed queries.
Also set any default parameters for regression mode while we're at it.
*/
IF @regression_baseline_start_date IS NOT NULL
BEGIN
    SELECT
        @regression_mode = 1,
        @regression_comparator =
            ISNULL(@regression_comparator, 'absolute'),
        @regression_direction =
            ISNULL(@regression_direction, 'regressed');
END;

/*
Error out if the @regression parameters do not make sense.
*/
IF
(
  @regression_baseline_start_date IS NULL
  AND
  (
      @regression_baseline_end_date IS NOT NULL
   OR @regression_comparator IS NOT NULL
   OR @regression_direction IS NOT NULL
  )
)
BEGIN
    RAISERROR('@regression_baseline_start_date is mandatory if you have specified any other @regression_ parameter.', 11, 1) WITH NOWAIT;
    RETURN;
END;

/*
Validate @regression_comparator.
*/
IF
(
    @regression_comparator IS NOT NULL
AND @regression_comparator NOT IN ('relative', 'absolute')
)
BEGIN
   RAISERROR('The regression_comparator (%s) you chose is so out of this world that I''m using ''absolute'' instead', 10, 1, @regression_comparator) WITH NOWAIT;

   SELECT
       @regression_comparator = 'absolute';
END;

/*
Validate @regression_direction.
*/
IF
(
    @regression_direction IS NOT NULL
AND @regression_direction NOT IN ('regressed', 'worse', 'improved', 'better', 'magnitude', 'absolute')
)
BEGIN
   RAISERROR('The regression_direction (%s) you chose is so out of this world that I''m using ''regressed'' instead', 10, 1, @regression_direction) WITH NOWAIT;

   SELECT
       @regression_direction = 'regressed';
END;

/*
Error out if we're trying to do regression mode with 'recent'
as our @sort_order. How could that ever make sense?
*/
IF
(
    @regression_mode = 1
AND @sort_order = 'recent'
)
BEGIN
    RAISERROR('Your @sort_order is ''recent'', but you are trying to compare metrics for two time periods.
If you can imagine a useful way to do that, then make a feature request.
Otherwise, either stop specifying any @regression_ parameters or specify a different @sort_order.', 11, 1) WITH NOWAIT;
    RETURN;
END;

/*
Error out if we're trying to do regression mode with 'plan count by hashes'
as our @sort_order. How could that ever make sense?
*/
IF
(
    @regression_mode = 1
AND @sort_order = 'plan count by hashes'
)
BEGIN
    RAISERROR('Your @sort_order is ''plan count by hashes'', but you are trying to compare metrics for two time periods.
This is probably not useful, since our method of comparing two time period relies on only checking query hashes that are in both time periods.
If you can imagine a useful way to do that, then make a feature request.
Otherwise, either stop specifying any @regression_ parameters or specify a different @sort_order.', 11, 1) WITH NOWAIT;
    RETURN;
END;

/*
Error out if @regression_comparator tells us to use division,
but @regression_direction tells us to take the modulus.
It doesn't make sense to specifically ask us to remove the sign
of something that doesn't care about it.
*/
IF
(
    @regression_comparator = 'relative'
AND @regression_direction IN ('absolute', 'magnitude')
)
BEGIN
    RAISERROR('Your @regression_comparator is ''relative'', but you have asked for an ''absolute'' or ''magnitude'' @regression_direction. This is probably a mistake.
Your @regression_direction tells us to take the absolute value of our result of comparing the metrics in the current time period to the baseline time period,
but your @regression_comparator is telling us to use division to compare the two time periods. This is unlikely to produce useful results.
If you can imagine a useful way to do that, then make a feature request. Otherwise, either change @regression_direction to another value
(e.g. ''better'' or ''worse'') or change @regression_comparator to ''absolute''.', 11, 1) WITH NOWAIT;
    RETURN;
END;

/*
@find_high_impact can't be used with @get_all_databases
because the results would be diluted across databases
*/
IF
(
    @find_high_impact = 1
AND @get_all_databases = 1
)
BEGIN
    RAISERROR('@find_high_impact cannot be used with @get_all_databases. Run @find_high_impact against each database individually.', 11, 1) WITH NOWAIT;
    RETURN;
END;

/*
@log_to_table can't be used with @find_high_impact
because @find_high_impact takes a completely separate code path
*/
IF
(
    @log_to_table = 1
AND @find_high_impact = 1
)
BEGIN
    RAISERROR('@log_to_table cannot be used with @find_high_impact. Run them separately.', 11, 1) WITH NOWAIT;
    RETURN;
END;

/*
@find_parameter_sensitive is a takeover mode like @find_high_impact,
so the two of them can't be combined, and it can't be combined with
the things @find_high_impact can't be combined with either.
The hash-based include and ignore lists are honored in this mode
(shapes are keyed by query_hash + query_plan_hash); the id-based
lists and text filters are not
*/
IF
(
    @find_parameter_sensitive = 1
AND @find_high_impact = 1
)
BEGIN
    RAISERROR('@find_parameter_sensitive cannot be used with @find_high_impact. Pick one mode per run.', 11, 1) WITH NOWAIT;
    RETURN;
END;

IF
(
    @find_parameter_sensitive = 1
AND @get_all_databases = 1
)
BEGIN
    RAISERROR('@find_parameter_sensitive cannot be used with @get_all_databases. Run @find_parameter_sensitive against each database individually.', 11, 1) WITH NOWAIT;
    RETURN;
END;

IF
(
    @log_to_table = 1
AND @find_parameter_sensitive = 1
)
BEGIN
    RAISERROR('@log_to_table cannot be used with @find_parameter_sensitive. Run them separately.', 11, 1) WITH NOWAIT;
    RETURN;
END;

/*
The takeover modes have no baseline comparison, so say that the @regression_ parameters do nothing
*/
IF
(
    @regression_mode = 1
AND
(
     @find_high_impact = 1
  OR @find_parameter_sensitive = 1
)
)
BEGIN
    RAISERROR('The @regression_ parameters are ignored with @find_high_impact and @find_parameter_sensitive.', 10, 1) WITH NOWAIT;
END;

/*
@plan_parsing adds one result set to the normal path, so it can't be
combined with the takeover modes (which skip that path), with
regression mode (two time windows, no plan findings for either),
or with logging (the findings are not logged to a table).
*/
IF
(
    @plan_parsing = 1
AND @find_high_impact = 1
)
BEGIN
    RAISERROR('@plan_parsing cannot be used with @find_high_impact. Run them separately.', 11, 1) WITH NOWAIT;
    RETURN;
END;

IF
(
    @plan_parsing = 1
AND @find_parameter_sensitive = 1
)
BEGIN
    RAISERROR('@plan_parsing cannot be used with @find_parameter_sensitive. Run them separately.', 11, 1) WITH NOWAIT;
    RETURN;
END;

IF
(
    @plan_parsing = 1
AND ISNULL(@regression_mode, 0) = 1
)
BEGIN
    RAISERROR('@plan_parsing cannot be used with the @regression_ parameters. Run them separately.', 11, 1) WITH NOWAIT;
    RETURN;
END;

IF
(
    @plan_parsing = 1
AND @log_to_table = 1
)
BEGIN
    RAISERROR('@plan_parsing cannot be used with @log_to_table. Run them separately.', 11, 1) WITH NOWAIT;
    RETURN;
END;

/*
@primary_window only applies to the @find_high_impact path, and must
match one of the three bucket labels by case-insensitive prefix: b/o/w
*/
IF @primary_window IS NOT NULL
BEGIN
    IF @find_high_impact = 0
    BEGIN
        RAISERROR('@primary_window only applies when @find_high_impact = 1.', 11, 1) WITH NOWAIT;
        RETURN;
    END;

    IF  LOWER(@primary_window COLLATE Latin1_General_100_CI_AS) NOT LIKE N'b%'
    AND LOWER(@primary_window COLLATE Latin1_General_100_CI_AS) NOT LIKE N'o%'
    AND LOWER(@primary_window COLLATE Latin1_General_100_CI_AS) NOT LIKE N'w%'
    BEGIN
        RAISERROR('@primary_window must start with b (business), o (off-hours), or w (weekend).', 11, 1) WITH NOWAIT;
        RETURN;
    END;
END;

/*
A negative @top would fail later as a TOP with a negative row count
*/
IF @top < 0
BEGIN
    RAISERROR('@top must be 0 or greater. You supplied %I64d.', 11, 1, @top) WITH NOWAIT;
    RETURN;
END;

/*
These are the tables that we'll use to grab data from query store
It will be fun
You'll love it
*/

/*
Plans we'll be working on
*/
CREATE TABLE
    #distinct_plans
(
    plan_id bigint PRIMARY KEY CLUSTERED
);

/*
Hold plan_ids for procedures we're searching
*/
CREATE TABLE
    #procedure_plans
(
    plan_id bigint PRIMARY KEY CLUSTERED
);

/*
Hold plan_ids for procedures we're searching
*/
CREATE TABLE
    #procedure_object_ids
(
    [object_id] bigint PRIMARY KEY CLUSTERED
);

/*
Hold plan_ids for ad hoc or procedures we're searching for
*/
CREATE TABLE
    #query_types
(
    plan_id bigint PRIMARY KEY CLUSTERED
);

/*
Hold plan_ids for plans we want
*/
CREATE TABLE
    #include_plan_ids
(
    plan_id bigint PRIMARY KEY CLUSTERED
                   WITH (IGNORE_DUP_KEY = ON)
);

/*
Hold query_ids for plans we want
*/
CREATE TABLE
    #include_query_ids
(
    query_id bigint PRIMARY KEY CLUSTERED
);

/*
Hold plan_ids for ignored plans
*/
CREATE TABLE
    #ignore_plan_ids
(
    plan_id bigint PRIMARY KEY CLUSTERED
                   WITH (IGNORE_DUP_KEY = ON)
);

/*
Hold query_ids for ignored plans
*/
CREATE TABLE
    #ignore_query_ids
(
    query_id bigint PRIMARY KEY CLUSTERED
);

/*
Hold query hashes for plans we want
*/
CREATE TABLE
    #include_query_hashes
(
    query_hash_s varchar(131),
    query_hash AS
        CONVERT
        (
            binary(8),
            query_hash_s,
            1
        ) PERSISTED NOT NULL
          PRIMARY KEY CLUSTERED
          WITH (IGNORE_DUP_KEY = ON)
);

/*
For filtering by @execution_count.
This is only used for filtering, so it only needs one column.
*/
CREATE TABLE
    #plan_ids_having_enough_executions
(
    plan_id bigint PRIMARY KEY CLUSTERED,
);

/*
For filtering by @duration_ms.
A plan is in here when any one of its intervals meets @duration_ms.
*/
CREATE TABLE
    #plan_ids_having_enough_duration
(
    plan_id bigint PRIMARY KEY CLUSTERED
);

/*
The following two tables are for adding extra columns
on to our output. We need these for sorting by anything
that isn't in #query_store_runtime_stats.

We still have to declare these tables even when they're
not used because the debug output breaks if we don't.

They are database dependent but not truncated at
the end of each loop, so we need a database_id
column.

We do not truncate these because we need them to still
be in scope and fully populated when we return our
final results from #query_store_runtime_stats, which
is done after the point where we would truncate.
*/

/*
Holds one row per query hash, with one representative plan_id,
the count of plan hashes the query hash has, and counts that
show why it has so many plans.
Only used when we're sorting by how many plan hashes each
query hash has.
*/
CREATE TABLE
    #plan_ids_with_query_hashes
(
    database_id integer NOT NULL,
    plan_id bigint NOT NULL,
    query_hash binary(8) NOT NULL,
    plan_hash_count_for_query_hash integer NOT NULL,
    plan_count_reasons nvarchar(2000) NULL,
    plan_id_count_for_query_hash bigint NULL,
    query_id_count_for_query_hash bigint NULL,
    query_text_id_count_for_query_hash bigint NULL,
    batch_sql_handle_count_for_query_hash bigint NULL,
    object_id_count_for_query_hash bigint NULL,
    compatibility_level_count_for_query_hash bigint NULL,
    context_settings_count_for_query_hash bigint NULL,
    context_settings_that_differ_for_query_hash nvarchar(256) NULL,
    variant_query_count_for_query_hash bigint NULL,
    has_parameterized_text bit NULL,
    PRIMARY KEY CLUSTERED (database_id, plan_id, query_hash)
);

/*
Largely just exists because total_query_wait_time_ms
isn't in our normal output.

Unfortunately needs an extra column for regression
mode's benefit. The alternative was either a
horrible UNPIVOT with an extra temp table
or changing @parameters everywhere (and
therefore every sp_executesql).
*/
CREATE TABLE
    #plan_ids_with_total_waits
(
    database_id integer NOT NULL,
    plan_id bigint NOT NULL,
    from_regression_baseline varchar(3) NOT NULL,
    total_query_wait_time_ms bigint NOT NULL,
    PRIMARY KEY CLUSTERED(database_id, plan_id, from_regression_baseline)
);

/*
Used in regression mode to hold the
statistics for each query hash in our
baseline time period.
*/
CREATE TABLE
    #regression_baseline_runtime_stats
(
    query_hash binary(8) NOT NULL PRIMARY KEY CLUSTERED,
    /* Nullable to protect from division by 0. */
    regression_metric_average float NULL
);

/*
Used in regression mode to hold the
statistics for each query hash in our
normal time period.
*/
CREATE TABLE
    #regression_current_runtime_stats
(
    query_hash binary(8) NOT NULL PRIMARY KEY CLUSTERED,
    /* Nullable to protect from division by 0. */
    current_metric_average float NULL
);

/*
Used in regression mode to hold the
results of comparing our two time
periods.

This is also used just like a
sort-helping table. For example,
it is used to bolt columns
on to our final output.
*/
CREATE TABLE
    #regression_changes
(
    database_id integer NOT NULL,
    plan_id bigint NOT NULL,
    query_hash binary(8) NOT NULL,
    change_since_regression_time_period float NULL,
    current_metric_average float NULL,
    PRIMARY KEY CLUSTERED (database_id, plan_id, query_hash)
);

/*
Hold plan hashes for plans we want
*/
CREATE TABLE
    #include_plan_hashes
(
    plan_hash_s varchar(131),
    plan_hash AS
        CONVERT
        (
            binary(8),
            plan_hash_s,
            1
        ) PERSISTED NOT NULL
          PRIMARY KEY CLUSTERED
          WITH (IGNORE_DUP_KEY = ON)
);

/*
Hold query hashes for ignored plans
*/
CREATE TABLE
    #ignore_query_hashes
(
    query_hash_s varchar(131),
    query_hash AS
        CONVERT
        (
            binary(8),
            query_hash_s,
            1
        ) PERSISTED NOT NULL
          PRIMARY KEY CLUSTERED
          WITH (IGNORE_DUP_KEY = ON)
);

/*
Hold plan hashes for ignored plans
*/
CREATE TABLE
    #ignore_plan_hashes
(
    plan_hash_s varchar(131),
    plan_hash AS
        CONVERT
        (
            binary(8),
            plan_hash_s,
            1
        ) PERSISTED NOT NULL
          PRIMARY KEY CLUSTERED
          WITH (IGNORE_DUP_KEY = ON)
);

/*
Hold sql handles for plans we want
*/
CREATE TABLE
    #include_sql_handles
(
    sql_handle_s varchar(131),
    sql_handle AS
        CONVERT
        (
            varbinary(64),
            sql_handle_s,
            1
        ) PERSISTED NOT NULL
          PRIMARY KEY CLUSTERED
          WITH (IGNORE_DUP_KEY = ON)
);

/*
Hold sql handles for ignored plans
*/
CREATE TABLE
    #ignore_sql_handles
(
    sql_handle_s varchar(131),
    sql_handle AS
        CONVERT
        (
            varbinary(64),
            sql_handle_s,
            1
        ) PERSISTED NOT NULL
          PRIMARY KEY CLUSTERED
          WITH (IGNORE_DUP_KEY = ON)
);

/*
Hold plan_ids for only query with hints
*/
CREATE TABLE
    #only_queries_with_hints
(
    plan_id bigint PRIMARY KEY CLUSTERED
);

/*
Hold plan_ids for only query with feedback
*/
CREATE TABLE
    #only_queries_with_feedback
(
    plan_id bigint PRIMARY KEY CLUSTERED
);

/*
Hold plan_ids for only query with variants
*/
CREATE TABLE
    #only_queries_with_variants
(
    plan_id bigint PRIMARY KEY CLUSTERED
);

/*
Hold plan_ids for forced plans and/or forced plan failures
I'm overloading this a bit for simplicity, since searching for
failures is just an extension of searching for forced plans
*/

CREATE TABLE
    #forced_plans_failures
(
    plan_id bigint PRIMARY KEY CLUSTERED
);

/*
Hold plan_ids for matching query text
*/
CREATE TABLE
    #query_text_search
(
    plan_id bigint PRIMARY KEY CLUSTERED
);

/*
Hold plan_ids for matching query text (not)
*/
CREATE TABLE
    #query_text_search_not
(
    plan_id bigint PRIMARY KEY CLUSTERED
);

/*
Hold plan_ids for matching wait filter
*/
CREATE TABLE
    #wait_filter
(
    plan_id bigint PRIMARY KEY CLUSTERED
);

/*
Index and statistics entries to avoid
*/
CREATE TABLE
    #maintenance_plans
(
    plan_id bigint PRIMARY KEY CLUSTERED
);

/*
Query Store Setup
*/
CREATE TABLE
    #database_query_store_options
(
    database_id integer NOT NULL,
    desired_state_desc nvarchar(60) NULL,
    actual_state_desc nvarchar(60) NULL,
    readonly_reason nvarchar(1000) NULL,
    current_storage_size_mb bigint NULL,
    flush_interval_seconds bigint NULL,
    interval_length_minutes bigint NULL,
    max_storage_size_mb bigint NULL,
    stale_query_threshold_days bigint NULL,
    max_plans_per_query bigint NULL,
    query_capture_mode_desc nvarchar(60) NULL,
    capture_policy_execution_count integer NULL,
    capture_policy_total_compile_cpu_time_ms bigint NULL,
    capture_policy_total_execution_cpu_time_ms bigint NULL,
    capture_policy_stale_threshold_hours integer NULL,
    size_based_cleanup_mode_desc nvarchar(60) NULL,
    wait_stats_capture_mode_desc nvarchar(60) NULL
);

/*
Query Store Trouble
*/
CREATE TABLE
    #query_store_trouble
(
    database_id integer NOT NULL,
    desired_state_desc nvarchar(60) NULL,
    actual_state_desc nvarchar(60) NULL,
    readonly_reason nvarchar(1000) NULL,
    current_storage_size_mb bigint NULL,
    flush_interval_seconds bigint NULL,
    interval_length_minutes bigint NULL,
    max_storage_size_mb bigint NULL,
    stale_query_threshold_days bigint NULL,
    max_plans_per_query bigint NULL,
    query_capture_mode_desc nvarchar(60) NULL,
    size_based_cleanup_mode_desc nvarchar(60) NULL
);

/*
Plans and Plan information
*/
CREATE TABLE
    #query_store_plan
(
    database_id integer NOT NULL,
    plan_id bigint NOT NULL,
    query_id bigint NOT NULL,
    all_plan_ids varchar(max),
    plan_group_id bigint NULL,
    engine_version nvarchar(32) NULL,
    compatibility_level smallint NOT NULL,
    query_plan_hash binary(8) NOT NULL,
    query_plan nvarchar(max) NULL,
    is_online_index_plan bit NOT NULL,
    is_trivial_plan bit NOT NULL,
    is_parallel_plan bit NOT NULL,
    is_forced_plan bit NOT NULL,
    toggle_forcing nvarchar(300) NOT NULL,
    is_natively_compiled bit NOT NULL,
    force_failure_count bigint NOT NULL,
    last_force_failure_reason_desc nvarchar(128) NULL,
    count_compiles bigint NULL,
    initial_compile_start_time datetimeoffset(7) NOT NULL,
    last_compile_start_time datetimeoffset(7) NULL,
    last_execution_time datetimeoffset(7) NULL,
    avg_compile_duration_ms float NULL,
    last_compile_duration_ms float NULL,
    plan_forcing_type_desc nvarchar(60) NULL,
    has_compile_replay_script bit NULL,
    is_optimized_plan_forcing_disabled bit NULL,
    plan_type_desc nvarchar(120) NULL,
    /* Later steps join on these keys once per plan or query, so they need an index */
    PRIMARY KEY CLUSTERED (database_id, plan_id)
);

/*
Every plan for the queries in #query_store_plan,
to build all_plan_ids in one pass
*/
CREATE TABLE
    #all_plan_ids
(
    query_id bigint NOT NULL,
    plan_id bigint NOT NULL,
    PRIMARY KEY CLUSTERED (query_id, plan_id)
);

/*
Queries and Compile Information
*/
CREATE TABLE
    #query_store_query
(
    database_id integer NOT NULL,
    query_id bigint NOT NULL,
    query_text_id bigint NOT NULL,
    context_settings_id bigint NOT NULL,
    object_id bigint NULL,
    object_name AS
        ISNULL
        (
            QUOTENAME
            (
                OBJECT_SCHEMA_NAME
                (
                    object_id,
                    database_id
                )
            ) +
            N'.' +
            QUOTENAME
            (
                OBJECT_NAME
                (
                    object_id,
                    database_id
                )
            ),
            CASE
                WHEN object_id > 0
                THEN N'Unknown object_id: ' +
                     RTRIM(object_id)
                ELSE N'Adhoc'
            END
        ),
    batch_sql_handle varbinary(64) NULL,
    query_hash binary(8) NOT NULL,
    is_internal_query bit NOT NULL,
    query_parameterization_type_desc nvarchar(60) NULL,
    initial_compile_start_time datetimeoffset(7) NOT NULL,
    last_compile_start_time datetimeoffset(7) NULL,
    last_execution_time datetimeoffset(7) NULL,
    last_compile_batch_sql_handle varbinary(64) NULL,
    last_compile_batch_offset_start bigint NULL,
    last_compile_batch_offset_end bigint NULL,
    count_compiles bigint NULL,
    avg_compile_duration_ms float NULL,
    total_compile_duration_ms AS
        (count_compiles * avg_compile_duration_ms),
    last_compile_duration_ms float NULL,
    avg_bind_duration_ms float NULL,
    total_bind_duration_ms AS
        (count_compiles * avg_bind_duration_ms),
    last_bind_duration_ms float NULL,
    avg_bind_cpu_time_ms float NULL,
    total_bind_cpu_time_ms AS
        (count_compiles * avg_bind_cpu_time_ms),
    last_bind_cpu_time_ms float NULL,
    avg_optimize_duration_ms float NULL,
    total_optimize_duration_ms AS
        (count_compiles * avg_optimize_duration_ms),
    last_optimize_duration_ms float NULL,
    avg_optimize_cpu_time_ms float NULL,
    total_optimize_cpu_time_ms AS
        (count_compiles * avg_optimize_cpu_time_ms),
    last_optimize_cpu_time_ms float NULL,
    avg_compile_memory_mb float NULL,
    total_compile_memory_mb AS
        (count_compiles * avg_compile_memory_mb),
    last_compile_memory_mb float NULL,
    max_compile_memory_mb float NULL,
    is_clouddb_internal_query bit NULL,
    PRIMARY KEY CLUSTERED (database_id, query_id)
);

/*
Query Text And Columns From sys.dm_exec_query_stats
*/
CREATE TABLE
    #query_store_query_text
(
    database_id integer NOT NULL,
    query_text_id bigint NOT NULL,
    query_sql_text xml NULL,
    statement_sql_handle varbinary(64) NULL,
    is_part_of_encrypted_module bit NOT NULL,
    has_restricted_text bit NOT NULL,
    PRIMARY KEY CLUSTERED (database_id, query_text_id)
);

/*
Copies of the query texts that FOR XML cannot take, repaired
*/
CREATE TABLE
    #query_text_repairs
(
    database_id integer NOT NULL,
    query_text_id bigint NOT NULL,
    query_sql_text nvarchar(max) NULL,
    PRIMARY KEY CLUSTERED (database_id, query_text_id)
);

/*
Figure it out.
*/
CREATE TABLE
    #dm_exec_query_stats
(
    database_id integer NOT NULL,
    statement_sql_handle varbinary(64) NOT NULL,
    query_hash binary(8) NOT NULL,
    total_grant_mb float NULL,
    last_grant_mb float NULL,
    min_grant_mb float NULL,
    max_grant_mb float NULL,
    total_used_grant_mb float NULL,
    last_used_grant_mb float NULL,
    min_used_grant_mb float NULL,
    max_used_grant_mb float NULL,
    total_ideal_grant_mb float NULL,
    last_ideal_grant_mb float NULL,
    min_ideal_grant_mb float NULL,
    max_ideal_grant_mb float NULL,
    total_reserved_threads bigint NULL,
    last_reserved_threads bigint NULL,
    min_reserved_threads bigint NULL,
    max_reserved_threads bigint NULL,
    total_used_threads bigint NULL,
    last_used_threads bigint NULL,
    min_used_threads bigint NULL,
    max_used_threads bigint NULL
);

/*
Runtime stats information
*/
CREATE TABLE
    #query_store_runtime_stats
(
    database_id integer NOT NULL,
    runtime_stats_id bigint NOT NULL,
    plan_id bigint NOT NULL,
    runtime_stats_interval_id bigint NOT NULL,
    execution_type_desc nvarchar(60) NULL,
    first_execution_time datetimeoffset(7) NOT NULL,
    last_execution_time datetimeoffset(7) NOT NULL,
    count_executions bigint NOT NULL,
    executions_per_second AS
        ISNULL
        (
            count_executions * 1. /
                NULLIF
                (
                    /* less than a second apart counts as one second */
                    ISNULL
                    (
                        NULLIF
                        (
                            DATEDIFF
                            (
                                SECOND,
                                first_execution_time,
                                last_execution_time
                            ),
                            0
                        ),
                        1
                    ),
                    0
                ),
            0
        ),
    avg_duration_ms float NULL,
    last_duration_ms float NOT NULL,
    min_duration_ms float NOT NULL,
    max_duration_ms float NOT NULL,
    total_duration_ms AS
        (avg_duration_ms * count_executions),
    avg_cpu_time_ms float NULL,
    last_cpu_time_ms float NOT NULL,
    min_cpu_time_ms float NOT NULL,
    max_cpu_time_ms float NOT NULL,
    total_cpu_time_ms AS
        (avg_cpu_time_ms * count_executions),
    avg_logical_io_reads_mb float NULL,
    last_logical_io_reads_mb float NOT NULL,
    min_logical_io_reads_mb float NOT NULL,
    max_logical_io_reads_mb float NOT NULL,
    total_logical_io_reads_mb AS
        (avg_logical_io_reads_mb * count_executions),
    avg_logical_io_writes_mb float NULL,
    last_logical_io_writes_mb float NOT NULL,
    min_logical_io_writes_mb float NOT NULL,
    max_logical_io_writes_mb float NOT NULL,
    total_logical_io_writes_mb AS
        (avg_logical_io_writes_mb * count_executions),
    avg_physical_io_reads_mb float NULL,
    last_physical_io_reads_mb float NOT NULL,
    min_physical_io_reads_mb float NOT NULL,
    max_physical_io_reads_mb float NOT NULL,
    total_physical_io_reads_mb AS
        (avg_physical_io_reads_mb * count_executions),
    avg_clr_time_ms float NULL,
    last_clr_time_ms float NOT NULL,
    min_clr_time_ms float NOT NULL,
    max_clr_time_ms float NOT NULL,
    total_clr_time_ms AS
        (avg_clr_time_ms * count_executions),
    last_dop bigint NOT NULL,
    min_dop bigint NOT NULL,
    max_dop bigint NOT NULL,
    avg_query_max_used_memory_mb float NULL,
    last_query_max_used_memory_mb float NOT NULL,
    min_query_max_used_memory_mb float NOT NULL,
    max_query_max_used_memory_mb float NOT NULL,
    total_query_max_used_memory_mb AS
        (avg_query_max_used_memory_mb * count_executions),
    avg_rowcount float NULL,
    last_rowcount bigint NOT NULL,
    min_rowcount bigint NOT NULL,
    max_rowcount bigint NOT NULL,
    total_rowcount AS
        (avg_rowcount * count_executions),
    avg_num_physical_io_reads float NULL,
    last_num_physical_io_reads bigint NULL,
    min_num_physical_io_reads bigint NULL,
    max_num_physical_io_reads bigint NULL,
    total_num_physical_io_reads AS
        (avg_num_physical_io_reads * count_executions),
    avg_log_bytes_used_mb float NULL,
    last_log_bytes_used_mb float NULL,
    min_log_bytes_used_mb float NULL,
    max_log_bytes_used_mb float NULL,
    total_log_bytes_used_mb AS
        (avg_log_bytes_used_mb * count_executions),
    avg_tempdb_space_used_mb float NULL,
    last_tempdb_space_used_mb float NULL,
    min_tempdb_space_used_mb float NULL,
    max_tempdb_space_used_mb float NULL,
    total_tempdb_space_used_mb AS
        (avg_tempdb_space_used_mb * count_executions),
    from_regression_baseline varchar(3) NULL,
    context_settings nvarchar(256) NULL
);

/*
Wait Stats, When Available (2017+)
*/
CREATE TABLE
    #query_store_wait_stats
(
    database_id integer NOT NULL,
    plan_id bigint NOT NULL,
    wait_category_desc nvarchar(60) NOT NULL,
    total_query_wait_time_ms bigint NOT NULL,
    avg_query_wait_time_ms float NULL,
    last_query_wait_time_ms bigint NOT NULL,
    min_query_wait_time_ms bigint NOT NULL,
    max_query_wait_time_ms bigint NOT NULL,
    from_regression_baseline varchar(3) NULL,
    /*
    The last interval with this wait for this plan,
    so wait stats in total can take the latest last
    */
    last_runtime_stats_interval_id bigint NULL
);

/*
Tuning Recommendations, When Available (2017+)
*/
CREATE TABLE
    #tuning_recommendations
(
    database_id integer NOT NULL,
    score integer NULL,
    last_refresh datetime2 NULL,
    /* These are from JSON, so the true schema cannot be known */
    regressed_plan_id bigint NULL,
    recommended_plan_id bigint NULL
);

/*
Context is everything
*/
CREATE TABLE
    #query_context_settings
(
    database_id integer NOT NULL,
    context_settings_id bigint NOT NULL,
    set_options varbinary(8) NULL,
    language_id smallint NOT NULL,
    date_format smallint NOT NULL,
    date_first tinyint NOT NULL,
    status varbinary(2) NULL,
    required_cursor_options integer NOT NULL,
    acceptable_cursor_options integer NOT NULL,
    merge_action_type smallint NOT NULL,
    default_schema_id integer NOT NULL,
    is_replication_specific bit NOT NULL,
    is_contained varbinary(1) NULL
);

/*
Feed me Seymour
*/
CREATE TABLE
    #query_store_plan_feedback
(
    database_id integer NOT NULL,
    plan_feedback_id bigint NOT NULL,
    plan_id bigint NULL,
    feature_desc nvarchar(120) NULL,
    feedback_data nvarchar(max) NULL,
    state_desc nvarchar(120) NULL,
    create_time datetimeoffset(7) NOT NULL,
    last_updated_time datetimeoffset(7) NULL
);

/*
America's Most Hinted
*/
CREATE TABLE
    #query_store_query_hints
(
    database_id integer NOT NULL,
    query_hint_id bigint NOT NULL,
    query_id bigint NOT NULL,
    query_hint_text nvarchar(max) NULL,
    last_query_hint_failure_reason_desc nvarchar(256) NULL,
    query_hint_failure_count bigint NOT NULL,
    source_desc nvarchar(256) NULL
);

/*
Plan parsing (@plan_parsing = 1): each plan is converted to xml once
(plan_state: 0 = converted, 1 = no plan text, 2 = would not convert),
then shredded once into the tables below. The rules read these tables.
Operator rows are keyed on the statement and on the QueryPlan inside it (qp_id):
a cursor has one QueryPlan per phase and each numbers its NodeIds from 0.
*/
CREATE TABLE
    #plan_parsing_xml
(
    database_id integer NOT NULL,
    plan_id bigint NOT NULL,
    plan_xml xml NULL,
    plan_state tinyint NOT NULL
);

/*
One row per plan with the Query Store numbers and hint flags the rules need
*/
CREATE TABLE
    #plan_facts
(
    database_id integer NOT NULL,
    plan_id bigint NOT NULL,
    query_id bigint NOT NULL,
    plan_state tinyint NOT NULL,
    compatibility_level smallint NULL,
    avg_compile_duration_ms float NULL,
    count_executions bigint NULL,
    avg_cpu_ms float NULL,
    avg_duration_ms float NULL,
    max_dop bigint NULL,
    executions_per_day float NULL,
    qs_hint_maxdop_2 bit NOT NULL,
    not_in_text bit NOT NULL,
    PRIMARY KEY CLUSTERED (database_id, plan_id)
);

/*
One row per QueryPlan: the plan of a StmtSimple, one per phase of a StmtCursor,
and the plan of the IF condition of a StmtCond. qp_xml is that QueryPlan on its own,
so every later pass reads one QueryPlan at a time
*/
CREATE TABLE
    #plan_statements
(
    database_id integer NOT NULL,
    plan_id bigint NOT NULL,
    stmt_id integer NOT NULL,
    qp_id integer NOT NULL,
    stmt_type nvarchar(60) NULL,
    plan_guide_name nvarchar(400) NULL,
    operation_type nvarchar(60) NULL,
    non_parallel_reason nvarchar(200) NULL,
    qp_xml xml NOT NULL,
    PRIMARY KEY CLUSTERED (database_id, plan_id, stmt_id, qp_id)
);

/*
One row per operator (RelOp) and object it touches
*/
CREATE TABLE
    #plan_operators
(
    database_id integer NOT NULL,
    plan_id bigint NOT NULL,
    stmt_id integer NOT NULL,
    qp_id integer NOT NULL,
    node_id integer NOT NULL,
    physical_op nvarchar(60) NULL,
    logical_op nvarchar(60) NULL,
    est_rows float NULL,
    table_cardinality float NULL,
    exec_mode nvarchar(10) NULL,
    is_lookup bit NULL,
    many_to_many bit NULL,
    top_one bit NULL,
    startup_expr bit NULL,
    is_scan bit NOT NULL DEFAULT 0,
    pred_text nvarchar(4000) NULL,
    pred_intrinsic bit NULL,
    pred_convert bit NULL,
    pred_if bit NULL,
    pred_like_lead bit NULL,
    pred_base_col bit NULL,
    pred_expr_col bit NULL,
    pred_bitmap_only bit NULL,
    pred_cast bit NULL,
    obj_database nvarchar(258) NULL,
    obj_schema nvarchar(258) NULL,
    obj_table nvarchar(258) NULL,
    obj_index nvarchar(258) NULL,
    obj_storage nvarchar(60) NULL,
    obj_alias nvarchar(258) NULL,
    is_bulk_load bit NULL
);

/*
Every object under an operator (a wide DML operator lists one per index)
*/
CREATE TABLE
    #plan_objects
(
    database_id integer NOT NULL,
    plan_id bigint NOT NULL,
    stmt_id integer NOT NULL,
    qp_id integer NOT NULL,
    node_id integer NOT NULL,
    obj_database nvarchar(258) NULL,
    obj_schema nvarchar(258) NULL,
    obj_table nvarchar(258) NULL,
    obj_index nvarchar(258) NULL,
    obj_storage nvarchar(60) NULL,
    obj_alias nvarchar(258) NULL
);

/*
Indexes that one INSERT, UPDATE, DELETE or MERGE maintains, for the wide DML rule.
Created here, with the other plan tables, so the debug dump finds it on every exit
*/
CREATE TABLE
    #plan_dml_indexes
(
    database_id integer NOT NULL,
    plan_id bigint NOT NULL,
    stmt_id integer NOT NULL,
    obj_schema nvarchar(258) NULL,
    obj_table nvarchar(258) NULL,
    obj_index nvarchar(258) NULL
);

/*
Predicate text and flags, for the operators the rules look at.
pred_xml is a copy of the predicate on its own, so the flags read a small document
*/
CREATE TABLE
    #plan_predicates
(
    database_id integer NOT NULL,
    plan_id bigint NOT NULL,
    stmt_id integer NOT NULL,
    qp_id integer NOT NULL,
    node_id integer NOT NULL,
    startup_expr bit NULL,
    pred_text nvarchar(4000) NULL,
    pred_intrinsic bit NULL,
    pred_convert bit NULL,
    pred_if bit NULL,
    pred_like_lead bit NULL,
    pred_base_col bit NULL,
    pred_expr_col bit NULL,
    pred_bitmap_only bit NULL,
    pred_cast bit NULL,
    pred_xml xml NULL
);

/*
Lookups, many-to-many merge joins and Top (1) operators (special: lookup, m2m, top1).
A lookup keeps small copies of the columns it fetches and of its predicate, so its columns are read from those
*/
CREATE TABLE
    #plan_specials
(
    database_id integer NOT NULL,
    plan_id bigint NOT NULL,
    stmt_id integer NOT NULL,
    qp_id integer NOT NULL,
    node_id integer NOT NULL,
    special varchar(10) NOT NULL,
    pred_text nvarchar(4000) NULL,
    fetch_xml xml NULL,
    pred_xml xml NULL,
    obj_alias nvarchar(258) NULL
);

/*
Column references, one row each: the seek columns of an eager index spool (seek),
its output columns (output), the columns a lookup fetches (fetch), and the columns its own predicate reads (lkpred).
Only references to a table are kept. is_equality is 1 for the Prefix part of a seek.
*/
CREATE TABLE
    #plan_columns
(
    database_id integer NOT NULL,
    plan_id bigint NOT NULL,
    stmt_id integer NOT NULL,
    qp_id integer NOT NULL,
    node_id integer NOT NULL,
    col_role varchar(10) NOT NULL,
    is_equality bit NOT NULL,
    col_ord integer NOT NULL,
    col_database nvarchar(258) NULL,
    col_schema nvarchar(258) NULL,
    col_table nvarchar(258) NULL,
    col_name sysname NULL
);

/*
Parent and child operators: one row per child, child_ordinal 1 is the first child
*/
CREATE TABLE
    #plan_edges
(
    database_id integer NOT NULL,
    plan_id bigint NOT NULL,
    stmt_id integer NOT NULL,
    qp_id integer NOT NULL,
    parent_node_id integer NOT NULL,
    child_node_id integer NOT NULL,
    child_ordinal integer NULL
);

/*
Rule 8, for a Filter whose predicate reads a computed value (an Expr): the parts of its predicate
(the conditions of a top level AND, or the whole predicate), the Exprs each part reads, and where
each Expr of the statement comes from (is_agg: an aggregate or a window function; has_base: a table column)
*/
CREATE TABLE
    #plan_filter_parts
(
    database_id integer NOT NULL,
    plan_id bigint NOT NULL,
    stmt_id integer NOT NULL,
    qp_id integer NOT NULL,
    node_id integer NOT NULL,
    part_ord integer NOT NULL,
    part_base_col bit NOT NULL,
    part_agg bit NULL,
    part_flag bit NULL,
    part_xml xml NULL
);

CREATE TABLE
    #plan_filter_part_exprs
(
    database_id integer NOT NULL,
    plan_id bigint NOT NULL,
    stmt_id integer NOT NULL,
    qp_id integer NOT NULL,
    node_id integer NOT NULL,
    part_ord integer NOT NULL,
    expr_name sysname NOT NULL
);

CREATE TABLE
    #plan_expr_defs
(
    database_id integer NOT NULL,
    plan_id bigint NOT NULL,
    stmt_id integer NOT NULL,
    qp_id integer NOT NULL,
    expr_name sysname NULL,
    is_agg bit NOT NULL,
    has_base bit NOT NULL,
    def_xml xml NULL
);

CREATE TABLE
    #plan_expr_refs
(
    database_id integer NOT NULL,
    plan_id bigint NOT NULL,
    stmt_id integer NOT NULL,
    qp_id integer NOT NULL,
    expr_name sysname NOT NULL,
    ref_name sysname NOT NULL
);

/*
The Exprs that come from an aggregate or a window function (agg), directly or through other Exprs,
and the ones built from a table column (base)
*/
CREATE TABLE
    #plan_expr_class
(
    database_id integer NOT NULL,
    plan_id bigint NOT NULL,
    stmt_id integer NOT NULL,
    qp_id integer NOT NULL,
    expr_name sysname NOT NULL,
    expr_source varchar(4) NOT NULL
);

/*
Columns an anti semi join compares for equality (eq) and
columns that an operator tests with IS NULL (isnull), for the NOT IN rule
*/
CREATE TABLE
    #plan_anti_cols
(
    database_id integer NOT NULL,
    plan_id bigint NOT NULL,
    stmt_id integer NOT NULL,
    qp_id integer NOT NULL,
    node_id integer NOT NULL,
    col_kind varchar(6) NOT NULL,
    col_ref nvarchar(1000) NOT NULL
);

/*
Where large scans, table variable scans and Top operators sit in the plan
*/
CREATE TABLE
    #plan_relations
(
    database_id integer NOT NULL,
    plan_id bigint NOT NULL,
    stmt_id integer NOT NULL,
    qp_id integer NOT NULL,
    node_id integer NOT NULL,
    parent_node_id integer NULL,
    parent_op nvarchar(60) NULL,
    gp_node_id integer NULL,
    gp_op nvarchar(60) NULL,
    child_1_id integer NULL,
    child_1_op nvarchar(60) NULL,
    gchild_1_id integer NULL
);

/*
Plan warnings and scalar UDFs: warning_type is convert or udf
*/
CREATE TABLE
    #plan_warnings
(
    database_id integer NOT NULL,
    plan_id bigint NOT NULL,
    stmt_id integer NOT NULL,
    qp_id integer NOT NULL,
    node_id integer NULL,
    warning_type varchar(10) NOT NULL,
    detail nvarchar(4000) NULL
);

/*
One row per missing index request
*/
CREATE TABLE
    #plan_missing_indexes
(
    database_id integer NOT NULL,
    plan_id bigint NOT NULL,
    stmt_id integer NOT NULL,
    qp_id integer NOT NULL,
    impact float NULL,
    mi_database nvarchar(258) NULL,
    mi_schema nvarchar(258) NULL,
    mi_table nvarchar(258) NULL,
    equality_cols nvarchar(max) NULL,
    inequality_cols nvarchar(max) NULL,
    include_cols nvarchar(max) NULL,
    n_equality integer NULL,
    n_inequality integer NULL,
    n_include integer NULL
);

/*
Database scoped MAXDOP, for the serial plan and Standard Edition batch mode rules
*/
CREATE TABLE
    #plan_database_maxdop
(
    database_id integer NOT NULL,
    maxdop integer NULL
);

/*
Findings before they are folded to one row per plan and rule
*/
CREATE TABLE
    #plan_findings
(
    finding_id integer IDENTITY NOT NULL,
    database_id integer NOT NULL,
    plan_id bigint NOT NULL,
    query_id bigint NOT NULL,
    rule_id integer NOT NULL,
    rule_name varchar(60) NOT NULL,
    stmt_id integer NULL,
    qp_id integer NULL,
    node_id integer NULL,
    phase varchar(10) NULL,
    object_name nvarchar(1000) NULL,
    finding nvarchar(max) NULL
);

/*
Variant? Deviant? You decide!
*/
CREATE TABLE
    #query_store_query_variant
(
    database_id integer NOT NULL,
    query_variant_query_id bigint NOT NULL,
    parent_query_id bigint NOT NULL,
    dispatcher_plan_id bigint NOT NULL
);

/*
Replicants
*/
CREATE TABLE
    #query_store_replicas
(
    database_id integer NOT NULL,
    replica_group_id bigint NOT NULL,
    role_type smallint NOT NULL,
    replica_name nvarchar(1288) NULL
);

/*Gonna try gathering this based on*/
CREATE TABLE
    #query_hash_totals
(
    database_id integer NOT NULL,
    query_hash binary(8) NOT NULL,
    total_executions bigint NOT NULL,
    total_duration_ms float NOT NULL,
    total_cpu_time_ms float NOT NULL,
    total_logical_reads_mb float NOT NULL,
    total_physical_reads_mb float NOT NULL,
    total_logical_writes_mb float NOT NULL,
    total_clr_time_ms float NOT NULL,
    total_memory_mb float NOT NULL,
    total_rowcount float NOT NULL,
    total_num_physical_io_reads float NULL,
    total_log_bytes_used_mb float NULL,
    total_tempdb_space_used_mb float NULL,
    /* 'No' is the current period, 'Yes' the regression baseline */
    from_regression_baseline varchar(3) NOT NULL,
    PRIMARY KEY CLUSTERED(query_hash, database_id, from_regression_baseline)
);

/*
Location, location, location
*/
CREATE TABLE
    #query_store_plan_forcing_locations
(
    database_id integer NOT NULL,
    plan_forcing_location_id bigint NOT NULL,
    query_id bigint NOT NULL,
    plan_id bigint NOT NULL,
    replica_group_id bigint NOT NULL
);

/*
Tuning In, Tuning Out
*/
CREATE TABLE
    #database_automatic_tuning_configurations
(
    database_id integer NOT NULL,
    [option] nvarchar(120) NULL,
    option_value nvarchar(120) NULL,
    [type] nvarchar(120) NULL,
    type_value nvarchar(120) NULL,
    details nvarchar(4000) NULL,
    [state] integer NULL
);

/*
Trouble Loves Me
*/
CREATE TABLE
    #troubleshoot_performance
(
    id bigint IDENTITY PRIMARY KEY CLUSTERED,
    current_table nvarchar(100) NOT NULL,
    start_time datetime NOT NULL,
    end_time datetime NULL,
    runtime_ms AS
        FORMAT
        (
            DATEDIFF
            (
                MILLISECOND,
                start_time,
                end_time
            ),
            'N0'
        )
);

/*GET ALL THOSE DATABASES*/
CREATE TABLE
    #databases
(
    database_name sysname PRIMARY KEY CLUSTERED
);

/* Create tables for database filtering */
CREATE TABLE
    #include_databases
(
    database_name sysname PRIMARY KEY CLUSTERED
);

CREATE TABLE
    #exclude_databases
(
    database_name sysname PRIMARY KEY CLUSTERED
);

CREATE TABLE
    #requested_but_skipped_databases
(
    database_name sysname PRIMARY KEY CLUSTERED,
    reason varchar(100) NOT NULL
);

/* Create a table variable to store ALL column definitions with logical ordering */
DECLARE
    @ColumnDefinitions table
(
    column_id integer
        PRIMARY KEY CLUSTERED, /* Controls the ordering of columns in output */
    metric_group nvarchar(50) NOT NULL, /* Grouping (duration, cpu, etc.) */
    metric_type nvarchar(20) NOT NULL, /* Type within group (avg, total, last, min, max) */
    column_name nvarchar(100) NOT NULL, /* Column name as it appears in output */
    column_source nvarchar(max) NOT NULL, /* Source expression or formula */
    is_conditional bit NOT NULL, /* Is this a conditional column (depends on a parameter) */
    condition_param nvarchar(50) NULL, /* Parameter name this column depends on */
    condition_value sql_variant NULL, /* Value the parameter must have */
    expert_only bit NOT NULL, /* Only include in expert mode */
    format_pattern nvarchar(20) NULL /* Format pattern (e.g., 'N0', 'P2', NULL for no formatting) */
);

/* Fill the table with ALL columns, including SQL 2022 views and regression columns */

/* Basic metadata columns (still part of prefix, but in the table) */
INSERT INTO
    @ColumnDefinitions
(
    column_id, metric_group, metric_type, column_name, column_source, is_conditional, condition_param, condition_value, expert_only, format_pattern
)
VALUES
    (10, 'emergency_troubleshooting', 'toggle_forcing', 'toggle_forcing', 'qsp.toggle_forcing', 0, NULL, NULL, 1, NULL),
    (20, 'metadata', 'force_count', 'force_failure_count', 'qsp.force_failure_count', 0, NULL, NULL, 0, NULL),
    (30, 'metadata', 'force_reason', 'last_force_failure_reason_desc', 'qsp.last_force_failure_reason_desc', 0, NULL, NULL, 0, NULL),
    /* SQL 2022 specific columns */
    (40, 'sql_2022', 'feedback', 'has_query_feedback', 'CASE WHEN EXISTS (SELECT 1/0 FROM #query_store_plan_feedback AS qspf WHERE qspf.plan_id = qsp.plan_id AND qspf.database_id = qsp.database_id) THEN ''Yes'' ELSE ''No'' END', 1, 'sql_2022_views', 1, 0, NULL),
    (50, 'sql_2022', 'hints', 'has_query_store_hints', 'CASE WHEN EXISTS (SELECT 1/0 FROM #query_store_query_hints AS qsqh WHERE qsqh.query_id = qsp.query_id AND qsqh.database_id = qsp.database_id) OR EXISTS (SELECT 1/0 FROM #query_store_query_variant AS qsqv JOIN #query_store_query_hints AS qsqh ON qsqh.query_id = qsqv.parent_query_id AND qsqh.database_id = qsqv.database_id WHERE qsqv.query_variant_query_id = qsp.query_id AND qsqv.database_id = qsp.database_id) THEN ''Yes'' ELSE ''No'' END', 1, 'sql_2022_views', 1, 0, NULL),
    (55, 'sql_2022', 'hints', 'set_query_store_hints', '''EXECUTE ''+ QUOTENAME(DB_NAME(qsp.database_id)) + ''.sys.sp_query_store_set_hints @query_id = '' + CONVERT(nvarchar(20), qsq.query_id) + '', @query_hints = N''''OPTION(older_hints_go_here, USE HINT(''''''''newer_hints_go_here''''''''))'''';''', 1, 'sql_2022_views', 1, 1, NULL),
    (60, 'sql_2022', 'variants', 'has_plan_variants', 'CASE WHEN EXISTS (SELECT 1/0 FROM #query_store_query_variant AS qsqv WHERE qsqv.query_variant_query_id = qsp.query_id AND qsqv.database_id = qsp.database_id) THEN ''Yes'' ELSE ''No'' END', 1, 'sql_2022_views', 1, 0, NULL),
    (70, 'sql_2022', 'replay', 'has_compile_replay_script', 'qsp.has_compile_replay_script', 1, 'sql_2022_views', 1, 0, NULL),
    (80, 'sql_2022', 'opt_forcing', 'is_optimized_plan_forcing_disabled', 'qsp.is_optimized_plan_forcing_disabled', 1, 'sql_2022_views', 1, 0, NULL),
    (90, 'sql_2022', 'plan_type', 'plan_type_desc', 'qsp.plan_type_desc', 1, 'sql_2022_views', 1, 0, NULL),
    /* New version features */
    (95, 'new_features', 'forcing_type', 'plan_forcing_type_desc', 'qsp.plan_forcing_type_desc', 1, 'new', 1, 0, NULL),
    (96, 'new_features', 'forcing_status', 'plan_force_recommendation_status', 'tr.plan_force_recommendation_status', 1, 'new', 1, 1, NULL),
    (97, 'new_features', 'top_waits', 'top_waits', 'w.top_waits', 1, 'new', 1, 0, NULL),
    /* Date/time columns (not conditional, always included) */
    (100, 'execution_time', 'first', 'first_execution_time', 'CASE WHEN @timezone IS NULL THEN SWITCHOFFSET(qsrs.first_execution_time, @utc_offset_string) WHEN @timezone IS NOT NULL THEN qsrs.first_execution_time AT TIME ZONE @timezone END', 0, NULL, NULL, 0, NULL),
    (110, 'execution_time', 'first_utc', 'first_execution_time_utc', 'qsrs.first_execution_time', 0, NULL, NULL, 0, NULL),
    (120, 'execution_time', 'last', 'last_execution_time', 'CASE WHEN @timezone IS NULL THEN SWITCHOFFSET(qsrs.last_execution_time, @utc_offset_string) WHEN @timezone IS NOT NULL THEN qsrs.last_execution_time AT TIME ZONE @timezone END', 0, NULL, NULL, 0, NULL),
    (130, 'execution_time', 'last_utc', 'last_execution_time_utc', 'qsrs.last_execution_time', 0, NULL, NULL, 0, NULL),
    /* Regression mode columns */
    (140, 'regression', 'baseline', 'from_regression_baseline_time_period', 'qsrs.from_regression_baseline', 1, 'regression_mode', 1, 0, NULL),
    (150, 'regression', 'hash', 'query_hash_from_regression_checking', 'regression.query_hash', 1, 'regression_mode', 1, 0, NULL),
    /* Execution columns */
    (200, 'executions', 'count', 'count_executions', 'qsrs.count_executions', 0, NULL, NULL, 0, 'N0'),
    (210, 'executions', 'per_second', 'executions_per_second', 'qsrs.executions_per_second', 0, NULL, NULL, 0, 'N2'),
    /* Hash totals - conditionally added */
    (215, 'executions', 'count_hash', 'count_executions_by_query_hash', 'qht.total_executions', 1, 'include_query_hash_totals', 1, 0, 'N0'),
    /* Duration metrics (group together avg, total, last, min, max) */
    (300, 'duration', 'avg', 'avg_duration_ms', 'qsrs.avg_duration_ms', 0, NULL, NULL, 0, 'N0'),
    (310, 'duration', 'last', 'last_duration_ms', 'qsrs.last_duration_ms', 0, NULL, NULL, 1, 'N0'),
    (320, 'duration', 'min', 'min_duration_ms', 'qsrs.min_duration_ms', 0, NULL, NULL, 0, 'N0'),
    (330, 'duration', 'max', 'max_duration_ms', 'qsrs.max_duration_ms', 0, NULL, NULL, 0, 'N0'),
    (340, 'duration', 'total', 'total_duration_ms', 'qsrs.total_duration_ms', 0, NULL, NULL, 0, 'N0'),
    /* Hash totals for duration */
    (315, 'duration', 'total_hash', 'total_duration_ms_by_query_hash', 'qht.total_duration_ms', 1, 'include_query_hash_totals', 1, 0, 'N0'),
    /* CPU metrics */
    (400, 'cpu', 'avg', 'avg_cpu_time_ms', 'qsrs.avg_cpu_time_ms', 0, NULL, NULL, 0, 'N0'),
    (410, 'cpu', 'last', 'last_cpu_time_ms', 'qsrs.last_cpu_time_ms', 0, NULL, NULL, 1, 'N0'),
    (420, 'cpu', 'min', 'min_cpu_time_ms', 'qsrs.min_cpu_time_ms', 0, NULL, NULL, 0, 'N0'),
    (430, 'cpu', 'max', 'max_cpu_time_ms', 'qsrs.max_cpu_time_ms', 0, NULL, NULL, 0, 'N0'),
    (440, 'cpu', 'total', 'total_cpu_time_ms', 'qsrs.total_cpu_time_ms', 0, NULL, NULL, 0, 'N0'),
    /* Hash totals for CPU */
    (415, 'cpu', 'total_hash', 'total_cpu_time_ms_by_query_hash', 'qht.total_cpu_time_ms', 1, 'include_query_hash_totals', 1, 0, 'N0'),
    /* Logical IO Reads */
    (500, 'logical_io_reads', 'avg', 'avg_logical_io_reads_mb', 'qsrs.avg_logical_io_reads_mb', 0, NULL, NULL, 0, 'N0'),
    (510, 'logical_io_reads', 'last', 'last_logical_io_reads_mb', 'qsrs.last_logical_io_reads_mb', 0, NULL, NULL, 1, 'N0'),
    (520, 'logical_io_reads', 'min', 'min_logical_io_reads_mb', 'qsrs.min_logical_io_reads_mb', 0, NULL, NULL, 1, 'N0'),
    (530, 'logical_io_reads', 'max', 'max_logical_io_reads_mb', 'qsrs.max_logical_io_reads_mb', 0, NULL, NULL, 0, 'N0'),
    (540, 'logical_io_reads', 'total', 'total_logical_io_reads_mb', 'qsrs.total_logical_io_reads_mb', 0, NULL, NULL, 0, 'N0'),
    /* Hash totals for logical reads */
    (515, 'logical_io_reads', 'total_hash', 'total_logical_io_reads_mb_by_query_hash', 'qht.total_logical_reads_mb', 1, 'include_query_hash_totals', 1, 0, 'N0'),
    /* Logical IO Writes */
    (600, 'logical_io_writes', 'avg', 'avg_logical_io_writes_mb', 'qsrs.avg_logical_io_writes_mb', 0, NULL, NULL, 0, 'N0'),
    (610, 'logical_io_writes', 'last', 'last_logical_io_writes_mb', 'qsrs.last_logical_io_writes_mb', 0, NULL, NULL, 1, 'N0'),
    (620, 'logical_io_writes', 'min', 'min_logical_io_writes_mb', 'qsrs.min_logical_io_writes_mb', 0, NULL, NULL, 1, 'N0'),
    (630, 'logical_io_writes', 'max', 'max_logical_io_writes_mb', 'qsrs.max_logical_io_writes_mb', 0, NULL, NULL, 0, 'N0'),
    (640, 'logical_io_writes', 'total', 'total_logical_io_writes_mb', 'qsrs.total_logical_io_writes_mb', 0, NULL, NULL, 0, 'N0'),
    /* Hash totals for logical writes */
    (615, 'logical_io_writes', 'total_hash', 'total_logical_io_writes_mb_by_query_hash', 'qht.total_logical_writes_mb', 1, 'include_query_hash_totals', 1, 0, 'N0'),
    /* Physical IO Reads */
    (700, 'physical_io_reads', 'avg', 'avg_physical_io_reads_mb', 'qsrs.avg_physical_io_reads_mb', 0, NULL, NULL, 0, 'N0'),
    (710, 'physical_io_reads', 'last', 'last_physical_io_reads_mb', 'qsrs.last_physical_io_reads_mb', 0, NULL, NULL, 1, 'N0'),
    (720, 'physical_io_reads', 'min', 'min_physical_io_reads_mb', 'qsrs.min_physical_io_reads_mb', 0, NULL, NULL, 1, 'N0'),
    (730, 'physical_io_reads', 'max', 'max_physical_io_reads_mb', 'qsrs.max_physical_io_reads_mb', 0, NULL, NULL, 0, 'N0'),
    (740, 'physical_io_reads', 'total', 'total_physical_io_reads_mb', 'qsrs.total_physical_io_reads_mb', 0, NULL, NULL, 0, 'N0'),
    /* Hash totals for physical reads */
    (715, 'physical_io_reads', 'total_hash', 'total_physical_io_reads_mb_by_query_hash', 'qht.total_physical_reads_mb', 1, 'include_query_hash_totals', 1, 0, 'N0'),
    /* CLR Time */
    (800, 'clr_time', 'avg', 'avg_clr_time_ms', 'qsrs.avg_clr_time_ms', 0, NULL, NULL, 0, 'N0'),
    (810, 'clr_time', 'last', 'last_clr_time_ms', 'qsrs.last_clr_time_ms', 0, NULL, NULL, 1, 'N0'),
    (820, 'clr_time', 'min', 'min_clr_time_ms', 'qsrs.min_clr_time_ms', 0, NULL, NULL, 1, 'N0'),
    (830, 'clr_time', 'max', 'max_clr_time_ms', 'qsrs.max_clr_time_ms', 0, NULL, NULL, 0, 'N0'),
    (840, 'clr_time', 'total', 'total_clr_time_ms', 'qsrs.total_clr_time_ms', 0, NULL, NULL, 0, 'N0'),
    /* Hash totals for CLR time */
    (815, 'clr_time', 'total_hash', 'total_clr_time_ms_by_query_hash', 'qht.total_clr_time_ms', 1, 'include_query_hash_totals', 1, 0, 'N0'),
    /* DOP (Degree of Parallelism) */
    (900, 'dop', 'last', 'last_dop', 'qsrs.last_dop', 0, NULL, NULL, 1, NULL),
    (910, 'dop', 'min', 'min_dop', 'qsrs.min_dop', 0, NULL, NULL, 0, NULL),
    (920, 'dop', 'max', 'max_dop', 'qsrs.max_dop', 0, NULL, NULL, 0, NULL),
    /* Memory metrics */
    (1000, 'memory', 'avg', 'avg_query_max_used_memory_mb', 'qsrs.avg_query_max_used_memory_mb', 0, NULL, NULL, 0, 'N0'),
    (1010, 'memory', 'last', 'last_query_max_used_memory_mb', 'qsrs.last_query_max_used_memory_mb', 0, NULL, NULL, 1, 'N0'),
    (1020, 'memory', 'min', 'min_query_max_used_memory_mb', 'qsrs.min_query_max_used_memory_mb', 0, NULL, NULL, 1, 'N0'),
    (1030, 'memory', 'max', 'max_query_max_used_memory_mb', 'qsrs.max_query_max_used_memory_mb', 0, NULL, NULL, 0, 'N0'),
    (1040, 'memory', 'total', 'total_query_max_used_memory_mb', 'qsrs.total_query_max_used_memory_mb', 0, NULL, NULL, 0, 'N0'),
    /* Hash totals for memory */
    (1015, 'memory', 'total_hash', 'total_query_max_used_memory_mb_by_query_hash', 'qht.total_memory_mb', 1, 'include_query_hash_totals', 1, 0, 'N0'),
    /* Row counts */
    (1100, 'rowcount', 'avg', 'avg_rowcount', 'qsrs.avg_rowcount', 0, NULL, NULL, 0, 'N0'),
    (1110, 'rowcount', 'last', 'last_rowcount', 'qsrs.last_rowcount', 0, NULL, NULL, 1, 'N0'),
    (1120, 'rowcount', 'min', 'min_rowcount', 'qsrs.min_rowcount', 0, NULL, NULL, 1, 'N0'),
    (1130, 'rowcount', 'max', 'max_rowcount', 'qsrs.max_rowcount', 0, NULL, NULL, 0, 'N0'),
    (1140, 'rowcount', 'total', 'total_rowcount', 'qsrs.total_rowcount', 0, NULL, NULL, 0, 'N0'),
    /* Hash totals for row counts */
    (1115, 'rowcount', 'total_hash', 'total_rowcount_by_query_hash', 'qht.total_rowcount', 1, 'include_query_hash_totals', 1, 0, 'N0'),
    /* New metrics for newer versions */
    /* Physical IO Reads (for newer versions). These count read operations, not pages, so there is no MB conversion */
    (1200, 'num_physical_io_reads', 'avg', 'avg_num_physical_io_reads', 'qsrs.avg_num_physical_io_reads', 1, 'new', 1, 0, 'N0'),
    (1210, 'num_physical_io_reads', 'last', 'last_num_physical_io_reads', 'qsrs.last_num_physical_io_reads', 1, 'new', 1, 1, 'N0'),
    (1220, 'num_physical_io_reads', 'min', 'min_num_physical_io_reads', 'qsrs.min_num_physical_io_reads', 1, 'new', 1, 1, 'N0'),
    (1230, 'num_physical_io_reads', 'max', 'max_num_physical_io_reads', 'qsrs.max_num_physical_io_reads', 1, 'new', 1, 0, 'N0'),
    (1240, 'num_physical_io_reads', 'total', 'total_num_physical_io_reads', 'qsrs.total_num_physical_io_reads', 1, 'new', 1, 0, 'N0'),
    /* Hash totals for new physical IO reads */
    (1215, 'num_physical_io_reads', 'total_hash', 'total_num_physical_io_reads_by_query_hash', 'qht.total_num_physical_io_reads', 1, 'new_with_hash_totals', 1, 0, 'N0'),
    /* Finish adding the remaining columns (log bytes and tempdb usage) */
    /* Log bytes used */
    (1300, 'log_bytes', 'avg', 'avg_log_bytes_used_mb', 'qsrs.avg_log_bytes_used_mb', 1, 'new', 1, 0, 'N0'),
    (1310, 'log_bytes', 'last', 'last_log_bytes_used_mb', 'qsrs.last_log_bytes_used_mb', 1, 'new', 1, 1, 'N0'),
    (1320, 'log_bytes', 'min', 'min_log_bytes_used_mb', 'qsrs.min_log_bytes_used_mb', 1, 'new', 1, 1, 'N0'),
    (1330, 'log_bytes', 'max', 'max_log_bytes_used_mb', 'qsrs.max_log_bytes_used_mb', 1, 'new', 1, 0, 'N0'),
    (1340, 'log_bytes', 'total', 'total_log_bytes_used_mb', 'qsrs.total_log_bytes_used_mb', 1, 'new', 1, 0, 'N0'),
    /* Hash totals for log bytes */
    (1315, 'log_bytes', 'total_hash', 'total_log_bytes_used_mb_by_query_hash', 'qht.total_log_bytes_used_mb', 1, 'new_with_hash_totals', 1, 0, 'N0'),
    /* TempDB usage  */
    (1400, 'tempdb', 'avg', 'avg_tempdb_space_used_mb', 'qsrs.avg_tempdb_space_used_mb', 1, 'new', 1, 0, 'N0'),
    (1410, 'tempdb', 'last', 'last_tempdb_space_used_mb', 'qsrs.last_tempdb_space_used_mb', 1, 'new', 1, 1, 'N0'),
    (1420, 'tempdb', 'min', 'min_tempdb_space_used_mb', 'qsrs.min_tempdb_space_used_mb', 1, 'new', 1, 1, 'N0'),
    (1430, 'tempdb', 'max', 'max_tempdb_space_used_mb', 'qsrs.max_tempdb_space_used_mb', 1, 'new', 1, 0, 'N0'),
    (1440, 'tempdb', 'total', 'total_tempdb_space_used_mb', 'qsrs.total_tempdb_space_used_mb', 1, 'new', 1, 0, 'N0'),
    /* Hash totals for tempdb */
    (1415, 'tempdb', 'total_hash', 'total_tempdb_space_used_mb_by_query_hash', 'qht.total_tempdb_space_used_mb', 1, 'new_with_hash_totals', 1, 0, 'N0'),
    /* Context settings and sorting columns  */
    (1500, 'metadata', 'context', 'context_settings', 'qsrs.context_settings', 0, NULL, NULL, 0, NULL);

/* Add special sorting columns based on @sort_order */
/* Plan hash count for 'plan count by hashes' sort */
IF @sort_order = 'plan count by hashes'
BEGIN
    INSERT INTO
        @ColumnDefinitions (column_id, metric_group, metric_type, column_name, column_source, is_conditional, condition_param, condition_value, expert_only, format_pattern)
    VALUES
        /* 230, so just before avg_query_duration_ms. */
        (230, 'sort_order', 'query_hash', 'query_hash_from_hash_counting', 'hashes.query_hash', 0, NULL, NULL, 0, NULL),
        (231, 'sort_order', 'plan_hash_count', 'plan_hash_count_for_query_hash', 'hashes.plan_hash_count_for_query_hash', 0, NULL, NULL, 0, 'N0'),
        /* Why the query hash has so many plans, counted over the window */
        (232, 'sort_order', 'reasons', 'plan_count_reasons', 'hashes.plan_count_reasons', 0, NULL, NULL, 0, NULL),
        (250, 'sort_order', 'plan_ids', 'plan_id_count_for_query_hash', 'hashes.plan_id_count_for_query_hash', 0, NULL, NULL, 0, 'N0'),
        (251, 'sort_order', 'query_ids', 'query_id_count_for_query_hash', 'hashes.query_id_count_for_query_hash', 0, NULL, NULL, 0, 'N0'),
        (252, 'sort_order', 'query_texts', 'query_text_id_count_for_query_hash', 'hashes.query_text_id_count_for_query_hash', 0, NULL, NULL, 0, 'N0'),
        (253, 'sort_order', 'batches', 'batch_sql_handle_count_for_query_hash', 'hashes.batch_sql_handle_count_for_query_hash', 0, NULL, NULL, 0, 'N0'),
        (254, 'sort_order', 'modules', 'object_id_count_for_query_hash', 'hashes.object_id_count_for_query_hash', 0, NULL, NULL, 0, 'N0'),
        (255, 'sort_order', 'compat_levels', 'compatibility_level_count_for_query_hash', 'hashes.compatibility_level_count_for_query_hash', 0, NULL, NULL, 0, 'N0'),
        (256, 'sort_order', 'contexts', 'context_settings_count_for_query_hash', 'hashes.context_settings_count_for_query_hash', 0, NULL, NULL, 0, 'N0'),
        (257, 'sort_order', 'context_diffs', 'context_settings_that_differ_for_query_hash', 'hashes.context_settings_that_differ_for_query_hash', 0, NULL, NULL, 0, NULL),
        (258, 'sort_order', 'variants', 'variant_query_count_for_query_hash', 'hashes.variant_query_count_for_query_hash', 1, 'sql_2022_views', 1, 0, 'N0');
END;

/* Dynamic regression change column based on formatting and comparator */
IF @regression_mode = 1 AND @regression_comparator = 'relative' AND @format_output = 1
BEGIN
    INSERT INTO
        @ColumnDefinitions (column_id, metric_group, metric_type, column_name, column_source, is_conditional, condition_param, condition_value, expert_only, format_pattern)
    VALUES (160, 'regression', 'change', 'change_in_average_for_query_hash_since_regression_time_period', 'regression.change_since_regression_time_period', 1, 'regression_mode', 1, 0, 'P2');
END;
ELSE IF @regression_mode = 1 AND @format_output = 1
BEGIN
    INSERT INTO
        @ColumnDefinitions (column_id, metric_group, metric_type, column_name, column_source, is_conditional, condition_param, condition_value, expert_only, format_pattern)
    VALUES (160, 'regression', 'change', 'change_in_average_for_query_hash_since_regression_time_period', 'regression.change_since_regression_time_period', 1, 'regression_mode', 1, 0, 'N2');
END;
ELSE IF @regression_mode = 1
BEGIN
    INSERT INTO
        @ColumnDefinitions (column_id, metric_group, metric_type, column_name, column_source, is_conditional, condition_param, condition_value, expert_only, format_pattern)
    VALUES (160, 'regression', 'change', 'change_in_average_for_query_hash_since_regression_time_period', 'regression.change_since_regression_time_period', 1, 'regression_mode', 1, 0, NULL);
END;

/* Wait time for wait-based sorting */
IF @sort_order_is_a_wait = 1
BEGIN
    INSERT INTO
        @ColumnDefinitions (column_id, metric_group, metric_type, column_name, column_source, is_conditional, condition_param, condition_value, expert_only, format_pattern)
    VALUES
        /* 240, so just before avg_query_duration_ms. */
        (
            240,
            'sort_order',
            'wait_time',
            'total_wait_time_from_sort_order_ms',
            /* In regression mode, a plan can have no row for the wait in a period */
            CASE
                WHEN @regression_mode = 1
                THEN 'ISNULL(waits.total_query_wait_time_ms, 0)'
                ELSE 'waits.total_query_wait_time_ms'
            END,
            0,
            NULL,
            NULL,
            0,
            'N0'
        );
END;

/* ROW_NUMBER window function for sorting. plan_id repeats across databases, so partition by both */
INSERT INTO
    @ColumnDefinitions (column_id, metric_group, metric_type, column_name, column_source, is_conditional, condition_param, condition_value, expert_only, format_pattern)
VALUES
    (
        2000,
        'metadata',
        'n',
        'n',
        'ROW_NUMBER() OVER (PARTITION BY qsrs.database_id, qsrs.plan_id ORDER BY ' +
        CASE WHEN @regression_mode = 1 THEN
             /* As seen when populating #regression_changes */
             CASE @regression_direction
                  WHEN 'regressed' THEN 'regression.change_since_regression_time_period'
                  WHEN 'worse' THEN 'regression.change_since_regression_time_period'
                  WHEN 'improved' THEN 'regression.change_since_regression_time_period * -1.0'
                  WHEN 'better' THEN 'regression.change_since_regression_time_period * -1.0'
                  WHEN 'magnitude' THEN 'ABS(regression.change_since_regression_time_period)'
                  WHEN 'absolute' THEN 'ABS(regression.change_since_regression_time_period)'
             END
        ELSE
            CASE @sort_order
                 WHEN 'cpu' THEN 'qsrs.avg_cpu_time_ms'
                 WHEN 'logical reads' THEN 'qsrs.avg_logical_io_reads_mb'
                 WHEN 'physical reads' THEN 'qsrs.avg_physical_io_reads_mb'
                 WHEN 'writes' THEN 'qsrs.avg_logical_io_writes_mb'
                 WHEN 'duration' THEN 'qsrs.avg_duration_ms'
                 WHEN 'memory' THEN 'qsrs.avg_query_max_used_memory_mb'
                 WHEN 'log' THEN 'qsrs.avg_log_bytes_used_mb'
                 WHEN 'tempdb' THEN 'qsrs.avg_tempdb_space_used_mb' /*This gets validated later*/
                 WHEN 'executions' THEN 'qsrs.count_executions'
                 WHEN 'recent' THEN 'qsrs.last_execution_time'
                 WHEN 'rows' THEN 'qsrs.avg_rowcount'
                 WHEN 'total cpu' THEN 'qsrs.total_cpu_time_ms'
                 WHEN 'total logical reads' THEN 'qsrs.total_logical_io_reads_mb'
                 WHEN 'total physical reads' THEN 'qsrs.total_physical_io_reads_mb'
                 WHEN 'total writes' THEN 'qsrs.total_logical_io_writes_mb'
                 WHEN 'total duration' THEN 'qsrs.total_duration_ms'
                 WHEN 'total memory' THEN 'qsrs.total_query_max_used_memory_mb'
                 WHEN 'total log' THEN 'qsrs.total_log_bytes_used_mb'
                 WHEN 'total tempdb' THEN 'qsrs.total_tempdb_space_used_mb' /*This gets validated later*/
                 WHEN 'total rows' THEN 'qsrs.total_rowcount'
                 WHEN 'plan count by hashes' THEN 'hashes.plan_hash_count_for_query_hash DESC, hashes.query_hash'
                 ELSE CASE WHEN @sort_order_is_a_wait = 1 THEN 'waits.total_query_wait_time_ms'
                 ELSE 'qsrs.avg_cpu_time_ms' END
            END
        END + ' DESC)',
        0,
        NULL,
        NULL,
        0,
        NULL
    );

/* Create a table variable to define parameter processing */
DECLARE
    @FilterParameters table
(
    parameter_name nvarchar(100) NOT NULL,
    parameter_value nvarchar(4000) NOT NULL,
    temp_table_name sysname NOT NULL,
    column_name sysname NOT NULL,
    data_type sysname NOT NULL,
    is_include bit NOT NULL,
    requires_secondary_processing bit NOT NULL
);

/* Populate with parameter definitions*/
INSERT INTO
    @FilterParameters
(
    parameter_name,
    parameter_value,
    temp_table_name,
    column_name,
    data_type,
    is_include,
    requires_secondary_processing
)
SELECT
    v.parameter_name,
    v.parameter_value,
    v.temp_table_name,
    v.column_name,
    v.data_type,
    v.is_include,
    v.requires_secondary_processing
FROM
(
    VALUES
        /* Include parameters */
        ('include_plan_ids', @include_plan_ids, '#include_plan_ids', 'plan_id', 'bigint', 1, 0),
        ('include_query_ids', @include_query_ids, '#include_query_ids', 'query_id', 'bigint', 1, 1),
        ('include_query_hashes', @include_query_hashes, '#include_query_hashes', 'query_hash_s', 'varchar', 1, 1),
        ('include_plan_hashes', @include_plan_hashes, '#include_plan_hashes', 'plan_hash_s', 'varchar', 1, 1),
        ('include_sql_handles', @include_sql_handles, '#include_sql_handles', 'sql_handle_s', 'varchar', 1, 1),
        /* Ignore parameters */
        ('ignore_plan_ids', @ignore_plan_ids, '#ignore_plan_ids', 'plan_id', 'bigint', 0, 0),
        ('ignore_query_ids', @ignore_query_ids, '#ignore_query_ids', 'query_id', 'bigint', 0, 1),
        ('ignore_query_hashes', @ignore_query_hashes, '#ignore_query_hashes', 'query_hash_s', 'varchar', 0, 1),
        ('ignore_plan_hashes', @ignore_plan_hashes, '#ignore_plan_hashes', 'plan_hash_s', 'varchar', 0, 1),
        ('ignore_sql_handles', @ignore_sql_handles, '#ignore_sql_handles', 'sql_handle_s', 'varchar', 0, 1)
    ) AS v
    (
        parameter_name,
        parameter_value,
        temp_table_name,
        column_name,
        data_type,
        is_include,
        requires_secondary_processing
    )
/*
A list with only commas and white space is blank, the same as no list.
A blank include list would add an EXISTS against an empty table and
hide every row.
*/
WHERE PATINDEX(N'%[^, ' + NCHAR(9) + NCHAR(10) + NCHAR(13) + N']%', v.parameter_value) > 0;

/*
A schema without a name means every procedure in that schema,
so the wildcard search does the rest.
*/
IF  NULLIF(@procedure_schema, N'') IS NOT NULL
AND NULLIF(@procedure_name, N'') IS NULL
BEGIN
    SELECT
        @procedure_name = N'%';
END;

/*
A three-part db.schema.proc paste: use its database when the caller
didn't pass @database_name, unless the whole text is itself the name
of an object. Schema and name are split further down, in each database.
This runs before the @database_name default below so a three-part
paste can supply its own database.
*/
IF  PARSENAME(@procedure_name, 3) IS NOT NULL
AND PARSENAME(@procedure_name, 2) IS NOT NULL
AND @database_name IS NULL
AND OBJECT_ID
    (
        QUOTENAME(DB_NAME()) + N'.' +
        QUOTENAME(ISNULL(NULLIF(@procedure_schema, N''), N'dbo')) + N'.' +
        QUOTENAME(@procedure_name)
    ) IS NULL
BEGIN
    SELECT
        @database_name = PARSENAME(@procedure_name, 3);
END;

/*
Try to be helpful by subbing in a database name if null
*/
IF
  (
      @database_name IS NULL
      AND LOWER(DB_NAME())
          NOT IN
          (
              N'master',
              N'model',
              N'msdb',
              N'tempdb',
              N'dbatools',
              N'dbadmin',
              N'dbmaintenance',
              N'rdsadmin',
              N'other_memes'
          )
      AND @get_all_databases = 0
  )
BEGIN
    SELECT
        @database_name =
            DB_NAME();
END;

/*
Variables for the variable gods
*/
DECLARE
    @azure bit,
    @engine integer,
    @product_version integer,
    @database_id integer,
    @database_name_quoted nvarchar(258),
    @procedure_name_quoted nvarchar(1024),
    @procedure_filter nvarchar(500),
    @collation sysname,
    @text_search_column nvarchar(200),
    @text_search_open nvarchar(10),
    @text_search_close nvarchar(100),
    @new bit,
    @sql nvarchar(max),
    @isolation_level nvarchar(max),
    @parameters nvarchar(4000),
    @queries_top bigint,
    @nc10 nvarchar(2),
    @where_clause nvarchar(max),
    @window_clause nvarchar(max),
    @query_text_search_original_value nvarchar(4000),
    @query_text_search_not_original_value nvarchar(4000),
    @procedure_exists bit,
    @query_store_exists bit,
    @query_store_trouble bit,
    @query_store_waits_enabled bit,
    @sql_2022_views bit,
    @ags_present bit,
    @string_split_ints nvarchar(1500),
    @string_split_strings nvarchar(1500),
    @current_table nvarchar(100),
    @troubleshoot_insert nvarchar(max),
    @troubleshoot_update nvarchar(max),
    @troubleshoot_info nvarchar(max),
    @rc bigint,
    @em tinyint,
    @fo tinyint,
    @start_date_original datetimeoffset(7),
    @end_date_original datetimeoffset(7),
    @utc_minutes_difference bigint,
    @server_time_zone sysname = NULL,
    @utc_offset_case nvarchar(max) = NULL,
    @local_work_start time(0),
    @local_work_end time(0),
    @utc_offset_string nvarchar(6),
    @df integer,
    @work_start_utc time(0),
    @work_end_utc time(0),
    @regression_baseline_start_date_original datetimeoffset(7),
    @regression_baseline_end_date_original datetimeoffset(7),
    @regression_where_clause nvarchar(max),
    @regression_partition nvarchar(max),
    @column_sql nvarchar(max),
    @param_name nvarchar(100),
    @param_value nvarchar(4000),
    @temp_table sysname,
    @column_name sysname,
    @data_type sysname,
    @is_include bit,
    @requires_secondary_processing bit,
    @split_sql nvarchar(max),
    @error_msg nvarchar(2000),
    @error_number integer, /*the error the CATCH block caught, raised again after the debug output*/
    @error_severity integer,
    @error_state integer,
    @error_line integer,
    @error_message nvarchar(2048),
    @conflict_list nvarchar(max) = N'',
    @database_cursor CURSOR,
    @filter_cursor CURSOR,
    @dynamic_sql nvarchar(max) = N'',
    @secondary_sql nvarchar(max) = N'',
    @temp_target_table nvarchar(100),
    @exist_or_not_exist nvarchar(20),
    /*Log to table stuff*/
    /* nvarchar(1024), not sysname: each holds a full 3-part quoted name (@log_database_schema + QUOTENAME(prefix_suffix)); sysname(128) truncated it, cutting the closing bracket on a long log database/schema name and breaking the generated CREATE/INSERT/DELETE. Matches @log_database_schema's own width. */
    @log_table_runtime_stats nvarchar(1024),
    @log_table_compilation_stats nvarchar(1024),
    @log_table_resource_stats nvarchar(1024),
    @log_table_wait_stats_by_query nvarchar(1024),
    @log_table_wait_stats_total nvarchar(1024),
    @log_table_plan_feedback nvarchar(1024),
    @log_table_query_hints nvarchar(1024),
    @log_table_query_variants nvarchar(1024),
    @log_table_query_store_options nvarchar(1024),
    @cleanup_date datetime2(7),
    @create_sql nvarchar(max),
    @insert_sql nvarchar(max),
    @insert_column_list nvarchar(max),
    @log_database_schema nvarchar(1024);

/*
In cases where we are escaping @query_text_search and
looping over multiple databases, we need to make sure
to not escape the string more than once.

The solution is to reset to the original value each loop.
This therefore needs to be done before the cursor.
*/
IF
(
    @get_all_databases = 1
AND @escape_brackets = 1
)
BEGIN
    SELECT
         @query_text_search_original_value = @query_text_search,
         @query_text_search_not_original_value = @query_text_search_not;
END;

/*
Each database splits and matches the procedure name again,
so keep what the caller passed.
*/
DECLARE
    @procedure_schema_original sysname = NULLIF(@procedure_schema, N''),
    @procedure_name_original sysname = NULLIF(@procedure_name, N''),
    @procedure_name_is_pattern bit,
    @procedure_schema_named sysname,
    @procedure_schema_differs bit,
    @procedure_permission_note nvarchar(400),
    @procedure_schema_note nvarchar(200);

/* Validate logging parameters */
IF @log_to_table = 1
BEGIN
    SELECT
        @log_database_name = ISNULL(@log_database_name, DB_NAME()),
        @log_schema_name = ISNULL(@log_schema_name, N'dbo'),
        /* A NULL prefix makes every log table name NULL, and nothing gets logged */
        @log_table_name_prefix = ISNULL(@log_table_name_prefix, N'QuickieStore'),
        @log_retention_days =
            CASE
                WHEN @log_retention_days < 0
                THEN ABS(@log_retention_days)
                ELSE @log_retention_days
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
        RAISERROR('The specified logging database %s does not exist.', 11, 1, @log_database_name) WITH NOWAIT;
        RETURN;
    END;

    /*
    QUOTENAME returns NULL for more than 128 characters, so a longer table
    name would leave its statement NULL and log nothing
    */
    IF DATALENGTH(@log_table_name_prefix + N'_QueryStoreOptions') > 256
    BEGIN
        DECLARE
            @log_prefix_max integer = 128 - LEN(N'_QueryStoreOptions'); /*the longest suffix*/

        RAISERROR('@log_table_name_prefix is too long: the longest prefix that fits is %d characters.', 11, 1, @log_prefix_max) WITH NOWAIT;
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
        @log_table_runtime_stats =
            @log_database_schema +
            QUOTENAME(@log_table_name_prefix + N'_RuntimeStats'),
        @log_table_compilation_stats =
            @log_database_schema +
            QUOTENAME(@log_table_name_prefix + N'_CompilationStats'),
        @log_table_resource_stats =
            @log_database_schema +
            QUOTENAME(@log_table_name_prefix + N'_ResourceStats'),
        @log_table_wait_stats_by_query =
            @log_database_schema +
            QUOTENAME(@log_table_name_prefix + N'_WaitStatsByQuery'),
        @log_table_wait_stats_total =
            @log_database_schema +
            QUOTENAME(@log_table_name_prefix + N'_WaitStatsTotal'),
        @log_table_plan_feedback =
            @log_database_schema +
            QUOTENAME(@log_table_name_prefix + N'_PlanFeedback'),
        @log_table_query_hints =
            @log_database_schema +
            QUOTENAME(@log_table_name_prefix + N'_QueryHints'),
        @log_table_query_variants =
            @log_database_schema +
            QUOTENAME(@log_table_name_prefix + N'_QueryVariants'),
        @log_table_query_store_options =
            @log_database_schema +
            QUOTENAME(@log_table_name_prefix + N'_QueryStoreOptions');

    /*
    A table with the name of a log table can be somebody else's. Check the
    columns of every existing one before the first change, and stop if one
    is not a log table. Columns that a later version added are not in the
    lists: the upgrade steps below add them.
    */
    DECLARE
        @not_a_log_table sysname;

    SET @create_sql = CONVERT(nvarchar(max), N'') + N'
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
                        N''_RuntimeStats'',
                        N'',id,collection_time,source,database_name,query_id,plan_id,all_plan_ids,'' +
                        N''query_plan_hash,query_hash,statement_sql_handle,execution_type_desc,object_name,'' +
                        N''query_sql_text,query_plan,compatibility_level,toggle_forcing,force_failure_count,'' +
                        N''last_force_failure_reason_desc,has_query_feedback,has_query_store_hints,'' +
                        N''set_query_store_hints,has_plan_variants,has_compile_replay_script,'' +
                        N''is_optimized_plan_forcing_disabled,plan_type_desc,plan_forcing_type_desc,'' +
                        N''plan_force_recommendation_status,top_waits,first_execution_time,'' +
                        N''first_execution_time_utc,last_execution_time,last_execution_time_utc,'' +
                        N''from_regression_baseline_time_period,query_hash_from_regression_checking,'' +
                        N''change_in_average_for_query_hash_since_regression_time_period,count_executions,'' +
                        N''executions_per_second,count_executions_by_query_hash,avg_duration_ms,'' +
                        N''last_duration_ms,min_duration_ms,max_duration_ms,total_duration_ms,'' +
                        N''total_duration_ms_by_query_hash,avg_cpu_time_ms,last_cpu_time_ms,min_cpu_time_ms,'' +
                        N''max_cpu_time_ms,total_cpu_time_ms,total_cpu_time_ms_by_query_hash,'' +
                        N''avg_logical_io_reads_mb,last_logical_io_reads_mb,min_logical_io_reads_mb,'' +
                        N''max_logical_io_reads_mb,total_logical_io_reads_mb,'' +
                        N''total_logical_io_reads_mb_by_query_hash,avg_logical_io_writes_mb,'' +
                        N''last_logical_io_writes_mb,min_logical_io_writes_mb,max_logical_io_writes_mb,'' +
                        N''total_logical_io_writes_mb,total_logical_io_writes_mb_by_query_hash,'' +
                        N''avg_physical_io_reads_mb,last_physical_io_reads_mb,min_physical_io_reads_mb,'' +
                        N''max_physical_io_reads_mb,total_physical_io_reads_mb,'' +
                        N''total_physical_io_reads_mb_by_query_hash,avg_clr_time_ms,last_clr_time_ms,'' +
                        N''min_clr_time_ms,max_clr_time_ms,total_clr_time_ms,total_clr_time_ms_by_query_hash,'' +
                        N''last_dop,min_dop,max_dop,avg_query_max_used_memory_mb,last_query_max_used_memory_mb,'' +
                        N''min_query_max_used_memory_mb,max_query_max_used_memory_mb,'' +
                        N''total_query_max_used_memory_mb,total_query_max_used_memory_mb_by_query_hash,'' +
                        N''avg_rowcount,last_rowcount,min_rowcount,max_rowcount,total_rowcount,'' +
                        N''total_rowcount_by_query_hash,avg_log_bytes_used_mb,last_log_bytes_used_mb,'' +
                        N''min_log_bytes_used_mb,max_log_bytes_used_mb,total_log_bytes_used_mb,'' +
                        N''total_log_bytes_used_mb_by_query_hash,avg_tempdb_space_used_mb,'' +
                        N''last_tempdb_space_used_mb,min_tempdb_space_used_mb,max_tempdb_space_used_mb,'' +
                        N''total_tempdb_space_used_mb,total_tempdb_space_used_mb_by_query_hash,'' +
                        N''query_hash_from_hash_counting,plan_hash_count_for_query_hash,'' +
                        N''total_wait_time_from_sort_order_ms,context_settings,''
                    ),
                    (
                        N''_CompilationStats'',
                        N'',id,collection_time,source,database_name,query_id,object_name,query_text_id,'' +
                        N''query_parameterization_type_desc,initial_compile_start_time,'' +
                        N''initial_compile_start_time_utc,last_compile_start_time,last_compile_start_time_utc,'' +
                        N''last_execution_time,last_execution_time_utc,count_compiles,avg_compile_duration_ms,'' +
                        N''total_compile_duration_ms,last_compile_duration_ms,avg_bind_duration_ms,'' +
                        N''total_bind_duration_ms,last_bind_duration_ms,avg_bind_cpu_time_ms,'' +
                        N''total_bind_cpu_time_ms,last_bind_cpu_time_ms,avg_optimize_duration_ms,'' +
                        N''total_optimize_duration_ms,last_optimize_duration_ms,avg_optimize_cpu_time_ms,'' +
                        N''total_optimize_cpu_time_ms,last_optimize_cpu_time_ms,avg_compile_memory_mb,'' +
                        N''total_compile_memory_mb,last_compile_memory_mb,max_compile_memory_mb,query_hash,'' +
                        N''batch_sql_handle,statement_sql_handle,last_compile_batch_sql_handle,'' +
                        N''last_compile_batch_offset_start,last_compile_batch_offset_end,''
                    ),
                    (
                        N''_ResourceStats'',
                        N'',id,collection_time,source,database_name,query_id,object_name,total_grant_mb,'' +
                        N''last_grant_mb,min_grant_mb,max_grant_mb,total_used_grant_mb,last_used_grant_mb,'' +
                        N''min_used_grant_mb,max_used_grant_mb,total_ideal_grant_mb,last_ideal_grant_mb,'' +
                        N''min_ideal_grant_mb,max_ideal_grant_mb,total_reserved_threads,last_reserved_threads,'' +
                        N''min_reserved_threads,max_reserved_threads,total_used_threads,last_used_threads,'' +
                        N''min_used_threads,max_used_threads,''
                    ),
                    (
                        N''_WaitStatsByQuery'',
                        N'',id,collection_time,source,database_name,plan_id,object_name,wait_category_desc,'' +
                        N''total_query_wait_time_ms,total_query_duration_ms,avg_query_wait_time_ms,'' +
                        N''avg_query_duration_ms,last_query_wait_time_ms,last_query_duration_ms,'' +
                        N''min_query_wait_time_ms,min_query_duration_ms,max_query_wait_time_ms,'' +
                        N''max_query_duration_ms,''
                    ),
                    (
                        N''_WaitStatsTotal'',
                        N'',id,collection_time,source,database_name,wait_category_desc,'' +
                        N''total_query_wait_time_ms,total_query_duration_ms,avg_query_wait_time_ms,'' +
                        N''avg_query_duration_ms,last_query_wait_time_ms,last_query_duration_ms,'' +
                        N''min_query_wait_time_ms,min_query_duration_ms,max_query_wait_time_ms,'' +
                        N''max_query_duration_ms,''
                    ),
                    (
                        N''_PlanFeedback'',
                        N'',id,collection_time,database_name,plan_feedback_id,plan_id,feature_desc,'' +
                        N''feedback_data,state_desc,create_time,create_time_utc,last_updated_time,'' +
                        N''last_updated_time_utc,''
                    ),
                    (
                        N''_QueryHints'',
                        N'',id,collection_time,database_name,query_hint_id,query_id,query_hint_text,'' +
                        N''remove_hint,last_query_hint_failure_reason_desc,query_hint_failure_count,source_desc,''
                    ),
                    (
                        N''_QueryVariants'',
                        N'',id,collection_time,database_name,query_variant_query_id,parent_query_id,'' +
                        N''dispatcher_plan_id,''
                    ),
                    (
                        N''_QueryStoreOptions'',
                        N'',id,collection_time,source,database_name,desired_state_desc,actual_state_desc,'' +
                        N''readonly_reason,current_storage_size_mb,flush_interval_seconds,'' +
                        N''interval_length_minutes,max_storage_size_mb,stale_query_threshold_days,'' +
                        N''max_plans_per_query,query_capture_mode_desc,wait_stats_capture_mode_desc,'' +
                        N''capture_policy_execution_count,capture_policy_total_compile_cpu_time_ms,'' +
                        N''capture_policy_total_execution_cpu_time_ms,capture_policy_stale_threshold_hours,'' +
                        N''size_based_cleanup_mode_desc,''
                    )
            ) AS l (table_suffix, column_list)
        )
        SELECT TOP (1) /*sp_QuickieStore own statement*/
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
        @create_sql,
      N'@schema_name sysname,
        @table_name sysname,
        @not_a_log_table sysname OUTPUT',
        @log_schema_name,
        @log_table_name_prefix,
        @not_a_log_table OUTPUT;

    IF @not_a_log_table IS NOT NULL
    BEGIN
        RAISERROR(N'%s%s does not have the columns of a sp_QuickieStore log table, so nothing was changed or logged. Rename that table, or use another @log_table_name_prefix or @log_schema_name.', 11, 1, @log_database_schema, @not_a_log_table) WITH NOWAIT;
        RETURN;
    END;

    /* Check if schema exists and create it if needed */
    SET @create_sql = N'
        IF NOT EXISTS
        (
            SELECT
                1/0 /*sp_QuickieStore own statement*/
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
        @create_sql,
      N'@schema_name sysname,
        @db_name sysname,
        @debug bit',
        @log_schema_name,
        @log_database_name,
        @debug;

    /* Create RuntimeStats table */
    SET @create_sql = N'
        IF NOT EXISTS
        (
            SELECT
                1/0 /*sp_QuickieStore own statement*/
            FROM ' + QUOTENAME(@log_database_name) + N'.sys.tables AS t
            JOIN ' + QUOTENAME(@log_database_name) + N'.sys.schemas AS s
              ON t.schema_id = s.schema_id
            WHERE t.name = @table_name + N''_RuntimeStats''
            AND   s.name = @schema_name
        )
        BEGIN
            CREATE TABLE ' + @log_table_runtime_stats + N'
            (
                id bigint IDENTITY,
                collection_time datetime2(7) NOT NULL DEFAULT SYSDATETIME(),
                source nvarchar(40) NULL,
                database_name sysname NULL,
                query_id bigint NULL,
                plan_id bigint NULL,
                all_plan_ids varchar(max) NULL,
                query_plan_hash binary(8) NULL,
                query_hash binary(8) NULL,
                statement_sql_handle varbinary(64) NULL,
                execution_type_desc nvarchar(60) NULL,
                object_name nvarchar(257) NULL,
                query_sql_text xml NULL,
                query_plan xml NULL,
                compatibility_level smallint NULL,
                toggle_forcing nvarchar(300) NULL,
                force_failure_count bigint NULL,
                last_force_failure_reason_desc nvarchar(128) NULL,
                has_query_feedback nvarchar(3) NULL,
                has_query_store_hints nvarchar(3) NULL,
                set_query_store_hints nvarchar(max) NULL,
                has_plan_variants nvarchar(3) NULL,
                has_compile_replay_script bit NULL,
                is_optimized_plan_forcing_disabled bit NULL,
                plan_type_desc nvarchar(120) NULL,
                plan_forcing_type_desc nvarchar(60) NULL,
                plan_force_recommendation_status nvarchar(max) NULL,
                top_waits nvarchar(max) NULL,
                first_execution_time datetimeoffset(7) NULL,
                first_execution_time_utc datetimeoffset(7) NULL,
                last_execution_time datetimeoffset(7) NULL,
                last_execution_time_utc datetimeoffset(7) NULL,
                from_regression_baseline_time_period varchar(3) NULL,
                query_hash_from_regression_checking binary(8) NULL,
                change_in_average_for_query_hash_since_regression_time_period float NULL,
                count_executions bigint NULL,
                executions_per_second decimal(38,6) NULL,
                count_executions_by_query_hash bigint NULL,
                avg_duration_ms float NULL,
                last_duration_ms float NULL,
                min_duration_ms float NULL,
                max_duration_ms float NULL,
                total_duration_ms float NULL,
                total_duration_ms_by_query_hash float NULL,
                avg_cpu_time_ms float NULL,
                last_cpu_time_ms float NULL,
                min_cpu_time_ms float NULL,
                max_cpu_time_ms float NULL,
                total_cpu_time_ms float NULL,
                total_cpu_time_ms_by_query_hash float NULL,
                avg_logical_io_reads_mb float NULL,
                last_logical_io_reads_mb float NULL,
                min_logical_io_reads_mb float NULL,
                max_logical_io_reads_mb float NULL,
                total_logical_io_reads_mb float NULL,
                total_logical_io_reads_mb_by_query_hash float NULL,
                avg_logical_io_writes_mb float NULL,
                last_logical_io_writes_mb float NULL,
                min_logical_io_writes_mb float NULL,
                max_logical_io_writes_mb float NULL,
                total_logical_io_writes_mb float NULL,
                total_logical_io_writes_mb_by_query_hash float NULL,
                avg_physical_io_reads_mb float NULL,
                last_physical_io_reads_mb float NULL,
                min_physical_io_reads_mb float NULL,
                max_physical_io_reads_mb float NULL,
                total_physical_io_reads_mb float NULL,
                total_physical_io_reads_mb_by_query_hash float NULL,
                avg_clr_time_ms float NULL,
                last_clr_time_ms float NULL,
                min_clr_time_ms float NULL,
                max_clr_time_ms float NULL,
                total_clr_time_ms float NULL,
                total_clr_time_ms_by_query_hash float NULL,
                last_dop bigint NULL,
                min_dop bigint NULL,
                max_dop bigint NULL,
                avg_query_max_used_memory_mb float NULL,
                last_query_max_used_memory_mb float NULL,
                min_query_max_used_memory_mb float NULL,
                max_query_max_used_memory_mb float NULL,
                total_query_max_used_memory_mb float NULL,
                total_query_max_used_memory_mb_by_query_hash float NULL,
                avg_rowcount float NULL,
                last_rowcount float NULL,
                min_rowcount float NULL,
                max_rowcount float NULL,
                total_rowcount float NULL,
                total_rowcount_by_query_hash float NULL,
                avg_num_physical_io_reads float NULL,
                last_num_physical_io_reads float NULL,
                min_num_physical_io_reads float NULL,
                max_num_physical_io_reads float NULL,
                total_num_physical_io_reads float NULL,
                total_num_physical_io_reads_by_query_hash float NULL,
                avg_log_bytes_used_mb float NULL,
                last_log_bytes_used_mb float NULL,
                min_log_bytes_used_mb float NULL,
                max_log_bytes_used_mb float NULL,
                total_log_bytes_used_mb float NULL,
                total_log_bytes_used_mb_by_query_hash float NULL,
                avg_tempdb_space_used_mb float NULL,
                last_tempdb_space_used_mb float NULL,
                min_tempdb_space_used_mb float NULL,
                max_tempdb_space_used_mb float NULL,
                total_tempdb_space_used_mb float NULL,
                total_tempdb_space_used_mb_by_query_hash float NULL,
                query_hash_from_hash_counting binary(8) NULL,
                plan_hash_count_for_query_hash bigint NULL,
                plan_count_reasons nvarchar(2000) NULL,
                plan_id_count_for_query_hash bigint NULL,
                query_id_count_for_query_hash bigint NULL,
                query_text_id_count_for_query_hash bigint NULL,
                batch_sql_handle_count_for_query_hash bigint NULL,
                object_id_count_for_query_hash bigint NULL,
                compatibility_level_count_for_query_hash bigint NULL,
                context_settings_count_for_query_hash bigint NULL,
                context_settings_that_differ_for_query_hash nvarchar(256) NULL,
                variant_query_count_for_query_hash bigint NULL,
                total_wait_time_from_sort_order_ms bigint NULL,
                context_settings nvarchar(256) NULL,
                PRIMARY KEY CLUSTERED (collection_time, id)
            );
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
    Upgrade path: _RuntimeStats tables created before the
    num_physical_io_reads columns lost their _mb suffix need the
    new columns added, or the insert fails. The old _mb columns
    stay, with the rows logged before
    */
    SET @create_sql = N'
        IF NOT EXISTS
        (
            SELECT
                1/0 /*sp_QuickieStore own statement*/
            FROM ' + QUOTENAME(@log_database_name) + N'.sys.columns AS c
            JOIN ' + QUOTENAME(@log_database_name) + N'.sys.tables AS t
              ON c.object_id = t.object_id
            JOIN ' + QUOTENAME(@log_database_name) + N'.sys.schemas AS s
              ON t.schema_id = s.schema_id
            WHERE t.name = @table_name + N''_RuntimeStats''
            AND   s.name = @schema_name
            AND   c.name = N''avg_num_physical_io_reads''
        )
        BEGIN
            ALTER TABLE ' + @log_table_runtime_stats + N' ADD
                avg_num_physical_io_reads float NULL,
                last_num_physical_io_reads float NULL,
                min_num_physical_io_reads float NULL,
                max_num_physical_io_reads float NULL,
                total_num_physical_io_reads float NULL,
                total_num_physical_io_reads_by_query_hash float NULL;
            IF @debug = 1 BEGIN RAISERROR(''Added num_physical_io_reads columns to %s for runtime stats logging.'', 0, 1, ''' + REPLACE(@log_table_runtime_stats, N'''', N'''''') + N''') WITH NOWAIT; END;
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
    Upgrade path: _RuntimeStats tables created before 'plan count by hashes'
    explained its plan counts need those columns, or the insert fails
    */
    SET @create_sql = N'
        IF NOT EXISTS
        (
            SELECT
                1/0 /*sp_QuickieStore own statement*/
            FROM ' + QUOTENAME(@log_database_name) + N'.sys.columns AS c
            JOIN ' + QUOTENAME(@log_database_name) + N'.sys.tables AS t
              ON c.object_id = t.object_id
            JOIN ' + QUOTENAME(@log_database_name) + N'.sys.schemas AS s
              ON t.schema_id = s.schema_id
            WHERE t.name = @table_name + N''_RuntimeStats''
            AND   s.name = @schema_name
            AND   c.name = N''plan_count_reasons''
        )
        BEGIN
            ALTER TABLE ' + @log_table_runtime_stats + N' ADD
                plan_count_reasons nvarchar(2000) NULL,
                plan_id_count_for_query_hash bigint NULL,
                query_id_count_for_query_hash bigint NULL,
                query_text_id_count_for_query_hash bigint NULL,
                batch_sql_handle_count_for_query_hash bigint NULL,
                object_id_count_for_query_hash bigint NULL,
                compatibility_level_count_for_query_hash bigint NULL,
                context_settings_count_for_query_hash bigint NULL,
                context_settings_that_differ_for_query_hash nvarchar(256) NULL,
                variant_query_count_for_query_hash bigint NULL;
            IF @debug = 1 BEGIN RAISERROR(''Added plan count by hashes columns to %s for runtime stats logging.'', 0, 1, ''' + REPLACE(@log_table_runtime_stats, N'''', N'''''') + N''') WITH NOWAIT; END;
        END';

    EXECUTE sys.sp_executesql
        @create_sql,
      N'@schema_name sysname,
        @table_name sysname,
        @debug bit',
        @log_schema_name,
        @log_table_name_prefix,
        @debug;

    /* Create CompilationStats table */
    SET @create_sql = N'
        IF NOT EXISTS
        (
            SELECT
                1/0 /*sp_QuickieStore own statement*/
            FROM ' + QUOTENAME(@log_database_name) + N'.sys.tables AS t
            JOIN ' + QUOTENAME(@log_database_name) + N'.sys.schemas AS s
              ON t.schema_id = s.schema_id
            WHERE t.name = @table_name + N''_CompilationStats''
            AND   s.name = @schema_name
        )
        BEGIN
            CREATE TABLE ' + @log_table_compilation_stats + N'
            (
                id bigint IDENTITY,
                collection_time datetime2(7) NOT NULL DEFAULT SYSDATETIME(),
                source nvarchar(40) NULL,
                database_name sysname NULL,
                query_id bigint NULL,
                object_name nvarchar(257) NULL,
                query_text_id bigint NULL,
                query_parameterization_type_desc nvarchar(60) NULL,
                initial_compile_start_time datetimeoffset(7) NULL,
                initial_compile_start_time_utc datetimeoffset(7) NULL,
                last_compile_start_time datetimeoffset(7) NULL,
                last_compile_start_time_utc datetimeoffset(7) NULL,
                last_execution_time datetimeoffset(7) NULL,
                last_execution_time_utc datetimeoffset(7) NULL,
                count_compiles bigint NULL,
                avg_compile_duration_ms float NULL,
                total_compile_duration_ms float NULL,
                last_compile_duration_ms float NULL,
                avg_bind_duration_ms float NULL,
                total_bind_duration_ms float NULL,
                last_bind_duration_ms float NULL,
                avg_bind_cpu_time_ms float NULL,
                total_bind_cpu_time_ms float NULL,
                last_bind_cpu_time_ms float NULL,
                avg_optimize_duration_ms float NULL,
                total_optimize_duration_ms float NULL,
                last_optimize_duration_ms float NULL,
                avg_optimize_cpu_time_ms float NULL,
                total_optimize_cpu_time_ms float NULL,
                last_optimize_cpu_time_ms float NULL,
                avg_compile_memory_mb float NULL,
                total_compile_memory_mb float NULL,
                last_compile_memory_mb float NULL,
                max_compile_memory_mb float NULL,
                query_hash binary(8) NULL,
                batch_sql_handle varbinary(64) NULL,
                statement_sql_handle varbinary(64) NULL,
                last_compile_batch_sql_handle varbinary(64) NULL,
                last_compile_batch_offset_start bigint NULL,
                last_compile_batch_offset_end bigint NULL,
                PRIMARY KEY CLUSTERED (collection_time, id)
            );
        END';

    EXECUTE sys.sp_executesql
        @create_sql,
      N'@schema_name sysname,
        @table_name sysname,
        @debug bit',
        @log_schema_name,
        @log_table_name_prefix,
        @debug;

    /* Create ResourceStats table */
    SET @create_sql = N'
        IF NOT EXISTS
        (
            SELECT
                1/0 /*sp_QuickieStore own statement*/
            FROM ' + QUOTENAME(@log_database_name) + N'.sys.tables AS t
            JOIN ' + QUOTENAME(@log_database_name) + N'.sys.schemas AS s
              ON t.schema_id = s.schema_id
            WHERE t.name = @table_name + N''_ResourceStats''
            AND   s.name = @schema_name
        )
        BEGIN
            CREATE TABLE ' + @log_table_resource_stats + N'
            (
                id bigint IDENTITY,
                collection_time datetime2(7) NOT NULL DEFAULT SYSDATETIME(),
                source nvarchar(40) NULL,
                database_name sysname NULL,
                query_id bigint NULL,
                object_name nvarchar(257) NULL,
                total_grant_mb float NULL,
                last_grant_mb float NULL,
                min_grant_mb float NULL,
                max_grant_mb float NULL,
                total_used_grant_mb float NULL,
                last_used_grant_mb float NULL,
                min_used_grant_mb float NULL,
                max_used_grant_mb float NULL,
                total_ideal_grant_mb float NULL,
                last_ideal_grant_mb float NULL,
                min_ideal_grant_mb float NULL,
                max_ideal_grant_mb float NULL,
                total_reserved_threads bigint NULL,
                last_reserved_threads bigint NULL,
                min_reserved_threads bigint NULL,
                max_reserved_threads bigint NULL,
                total_used_threads bigint NULL,
                last_used_threads bigint NULL,
                min_used_threads bigint NULL,
                max_used_threads bigint NULL,
                PRIMARY KEY CLUSTERED (collection_time, id)
            );
        END';

    EXECUTE sys.sp_executesql
        @create_sql,
      N'@schema_name sysname,
        @table_name sysname,
        @debug bit',
        @log_schema_name,
        @log_table_name_prefix,
        @debug;

    /* Create WaitStatsByQuery table */
    SET @create_sql = N'
        IF NOT EXISTS
        (
            SELECT
                1/0 /*sp_QuickieStore own statement*/
            FROM ' + QUOTENAME(@log_database_name) + N'.sys.tables AS t
            JOIN ' + QUOTENAME(@log_database_name) + N'.sys.schemas AS s
              ON t.schema_id = s.schema_id
            WHERE t.name = @table_name + N''_WaitStatsByQuery''
            AND   s.name = @schema_name
        )
        BEGIN
            CREATE TABLE ' + @log_table_wait_stats_by_query + N'
            (
                id bigint IDENTITY,
                collection_time datetime2(7) NOT NULL DEFAULT SYSDATETIME(),
                source nvarchar(40) NULL,
                database_name sysname NULL,
                plan_id bigint NULL,
                object_name nvarchar(257) NULL,
                wait_category_desc nvarchar(60) NULL,
                total_query_wait_time_ms bigint NULL,
                total_query_duration_ms float NULL,
                avg_query_wait_time_ms float NULL,
                avg_query_duration_ms float NULL,
                last_query_wait_time_ms bigint NULL,
                last_query_duration_ms float NULL,
                min_query_wait_time_ms bigint NULL,
                min_query_duration_ms float NULL,
                max_query_wait_time_ms bigint NULL,
                max_query_duration_ms float NULL,
                from_regression_baseline_time_period varchar(3) NULL,
                PRIMARY KEY CLUSTERED (collection_time, id)
            );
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
    Upgrade path: _WaitStatsByQuery tables created before
    from_regression_baseline_time_period existed need the column added,
    or the regression mode insert fails
    */
    SET @create_sql = N'
        IF NOT EXISTS
        (
            SELECT
                1/0 /*sp_QuickieStore own statement*/
            FROM ' + QUOTENAME(@log_database_name) + N'.sys.columns AS c
            JOIN ' + QUOTENAME(@log_database_name) + N'.sys.tables AS t
              ON c.object_id = t.object_id
            JOIN ' + QUOTENAME(@log_database_name) + N'.sys.schemas AS s
              ON t.schema_id = s.schema_id
            WHERE t.name = @table_name + N''_WaitStatsByQuery''
            AND   s.name = @schema_name
            AND   c.name = N''from_regression_baseline_time_period''
        )
        BEGIN
            ALTER TABLE ' + @log_table_wait_stats_by_query + N' ADD from_regression_baseline_time_period varchar(3) NULL;
            IF @debug = 1 BEGIN RAISERROR(''Added from_regression_baseline_time_period column to %s for wait stats logging.'', 0, 1, ''' + REPLACE(@log_table_wait_stats_by_query, N'''', N'''''') + N''') WITH NOWAIT; END;
        END';

    EXECUTE sys.sp_executesql
        @create_sql,
      N'@schema_name sysname,
        @table_name sysname,
        @debug bit',
        @log_schema_name,
        @log_table_name_prefix,
        @debug;

    /* Create WaitStatsTotal table */
    SET @create_sql = N'
        IF NOT EXISTS
        (
            SELECT
                1/0 /*sp_QuickieStore own statement*/
            FROM ' + QUOTENAME(@log_database_name) + N'.sys.tables AS t
            JOIN ' + QUOTENAME(@log_database_name) + N'.sys.schemas AS s
              ON t.schema_id = s.schema_id
            WHERE t.name = @table_name + N''_WaitStatsTotal''
            AND   s.name = @schema_name
        )
        BEGIN
            CREATE TABLE ' + @log_table_wait_stats_total + N'
            (
                id bigint IDENTITY,
                collection_time datetime2(7) NOT NULL DEFAULT SYSDATETIME(),
                source nvarchar(40) NULL,
                database_name sysname NULL,
                wait_category_desc nvarchar(60) NULL,
                total_query_wait_time_ms bigint NULL,
                total_query_duration_ms float NULL,
                avg_query_wait_time_ms float NULL,
                avg_query_duration_ms float NULL,
                last_query_wait_time_ms bigint NULL,
                last_query_duration_ms float NULL,
                min_query_wait_time_ms bigint NULL,
                min_query_duration_ms float NULL,
                max_query_wait_time_ms bigint NULL,
                max_query_duration_ms float NULL,
                from_regression_baseline_time_period varchar(3) NULL,
                PRIMARY KEY CLUSTERED (collection_time, id)
            );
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
    Upgrade path: _WaitStatsTotal tables created before
    from_regression_baseline_time_period existed need the column added,
    or the regression mode insert fails
    */
    SET @create_sql = N'
        IF NOT EXISTS
        (
            SELECT
                1/0 /*sp_QuickieStore own statement*/
            FROM ' + QUOTENAME(@log_database_name) + N'.sys.columns AS c
            JOIN ' + QUOTENAME(@log_database_name) + N'.sys.tables AS t
              ON c.object_id = t.object_id
            JOIN ' + QUOTENAME(@log_database_name) + N'.sys.schemas AS s
              ON t.schema_id = s.schema_id
            WHERE t.name = @table_name + N''_WaitStatsTotal''
            AND   s.name = @schema_name
            AND   c.name = N''from_regression_baseline_time_period''
        )
        BEGIN
            ALTER TABLE ' + @log_table_wait_stats_total + N' ADD from_regression_baseline_time_period varchar(3) NULL;
            IF @debug = 1 BEGIN RAISERROR(''Added from_regression_baseline_time_period column to %s for wait stats logging.'', 0, 1, ''' + REPLACE(@log_table_wait_stats_total, N'''', N'''''') + N''') WITH NOWAIT; END;
        END';

    EXECUTE sys.sp_executesql
        @create_sql,
      N'@schema_name sysname,
        @table_name sysname,
        @debug bit',
        @log_schema_name,
        @log_table_name_prefix,
        @debug;

    /* Create PlanFeedback table */
    SET @create_sql = N'
        IF NOT EXISTS
        (
            SELECT
                1/0 /*sp_QuickieStore own statement*/
            FROM ' + QUOTENAME(@log_database_name) + N'.sys.tables AS t
            JOIN ' + QUOTENAME(@log_database_name) + N'.sys.schemas AS s
              ON t.schema_id = s.schema_id
            WHERE t.name = @table_name + N''_PlanFeedback''
            AND   s.name = @schema_name
        )
        BEGIN
            CREATE TABLE ' + @log_table_plan_feedback + N'
            (
                id bigint IDENTITY,
                collection_time datetime2(7) NOT NULL DEFAULT SYSDATETIME(),
                database_name sysname NULL,
                plan_feedback_id bigint NULL,
                plan_id bigint NULL,
                feature_desc nvarchar(120) NULL,
                feedback_data nvarchar(max) NULL,
                state_desc nvarchar(120) NULL,
                create_time datetimeoffset(7) NULL,
                create_time_utc datetimeoffset(7) NULL,
                last_updated_time datetimeoffset(7) NULL,
                last_updated_time_utc datetimeoffset(7) NULL,
                PRIMARY KEY CLUSTERED (collection_time, id)
            );
        END';

    EXECUTE sys.sp_executesql
        @create_sql,
      N'@schema_name sysname,
        @table_name sysname,
        @debug bit',
        @log_schema_name,
        @log_table_name_prefix,
        @debug;

    /* Create QueryHints table */
    SET @create_sql = N'
        IF NOT EXISTS
        (
            SELECT
                1/0 /*sp_QuickieStore own statement*/
            FROM ' + QUOTENAME(@log_database_name) + N'.sys.tables AS t
            JOIN ' + QUOTENAME(@log_database_name) + N'.sys.schemas AS s
              ON t.schema_id = s.schema_id
            WHERE t.name = @table_name + N''_QueryHints''
            AND   s.name = @schema_name
        )
        BEGIN
            CREATE TABLE ' + @log_table_query_hints + N'
            (
                id bigint IDENTITY,
                collection_time datetime2(7) NOT NULL DEFAULT SYSDATETIME(),
                database_name sysname NULL,
                query_hint_id bigint NULL,
                query_id bigint NULL,
                query_hint_text nvarchar(max) NULL,
                remove_hint nvarchar(max) NULL,
                last_query_hint_failure_reason_desc nvarchar(256) NULL,
                query_hint_failure_count bigint NULL,
                source_desc nvarchar(60) NULL,
                PRIMARY KEY CLUSTERED (collection_time, id)
            );
        END';

    EXECUTE sys.sp_executesql
        @create_sql,
      N'@schema_name sysname,
        @table_name sysname,
        @debug bit',
        @log_schema_name,
        @log_table_name_prefix,
        @debug;

    /* Create QueryVariants table */
    SET @create_sql = N'
        IF NOT EXISTS
        (
            SELECT
                1/0 /*sp_QuickieStore own statement*/
            FROM ' + QUOTENAME(@log_database_name) + N'.sys.tables AS t
            JOIN ' + QUOTENAME(@log_database_name) + N'.sys.schemas AS s
              ON t.schema_id = s.schema_id
            WHERE t.name = @table_name + N''_QueryVariants''
            AND   s.name = @schema_name
        )
        BEGIN
            CREATE TABLE ' + @log_table_query_variants + N'
            (
                id bigint IDENTITY,
                collection_time datetime2(7) NOT NULL DEFAULT SYSDATETIME(),
                database_name sysname NULL,
                query_variant_query_id bigint NULL,
                parent_query_id bigint NULL,
                dispatcher_plan_id bigint NULL,
                PRIMARY KEY CLUSTERED (collection_time, id)
            );
        END';

    EXECUTE sys.sp_executesql
        @create_sql,
      N'@schema_name sysname,
        @table_name sysname,
        @debug bit',
        @log_schema_name,
        @log_table_name_prefix,
        @debug;

    /* Create QueryStoreOptions table */
    SET @create_sql = N'
        IF NOT EXISTS
        (
            SELECT
                1/0 /*sp_QuickieStore own statement*/
            FROM ' + QUOTENAME(@log_database_name) + N'.sys.tables AS t
            JOIN ' + QUOTENAME(@log_database_name) + N'.sys.schemas AS s
              ON t.schema_id = s.schema_id
            WHERE t.name = @table_name + N''_QueryStoreOptions''
            AND   s.name = @schema_name
        )
        BEGIN
            CREATE TABLE ' + @log_table_query_store_options + N'
            (
                id bigint IDENTITY,
                collection_time datetime2(7) NOT NULL DEFAULT SYSDATETIME(),
                source nvarchar(40) NULL,
                database_name sysname NULL,
                desired_state_desc nvarchar(60) NULL,
                actual_state_desc nvarchar(60) NULL,
                readonly_reason nvarchar(1000) NULL,
                current_storage_size_mb bigint NULL,
                flush_interval_seconds bigint NULL,
                interval_length_minutes bigint NULL,
                max_storage_size_mb bigint NULL,
                stale_query_threshold_days integer NULL,
                max_plans_per_query bigint NULL,
                query_capture_mode_desc nvarchar(60) NULL,
                wait_stats_capture_mode_desc nvarchar(60) NULL,
                capture_policy_execution_count integer NULL,
                capture_policy_total_compile_cpu_time_ms bigint NULL,
                capture_policy_total_execution_cpu_time_ms bigint NULL,
                capture_policy_stale_threshold_hours integer NULL,
                size_based_cleanup_mode_desc nvarchar(60) NULL,
                PRIMARY KEY CLUSTERED (collection_time, id)
            );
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
    Upgrade path: _QueryStoreOptions tables created with a narrower
    readonly_reason cannot hold two reasons at once, and the insert fails.
    max_length is in bytes, and -1 is max
    */
    SET @create_sql = N'
        IF EXISTS
        (
            SELECT
                1/0 /*sp_QuickieStore own statement*/
            FROM ' + QUOTENAME(@log_database_name) + N'.sys.columns AS c
            JOIN ' + QUOTENAME(@log_database_name) + N'.sys.tables AS t
              ON c.object_id = t.object_id
            JOIN ' + QUOTENAME(@log_database_name) + N'.sys.schemas AS s
              ON t.schema_id = s.schema_id
            WHERE t.name = @table_name + N''_QueryStoreOptions''
            AND   s.name = @schema_name
            AND   c.name = N''readonly_reason''
            AND   c.max_length BETWEEN 1 AND 1999
        )
        BEGIN
            ALTER TABLE ' + @log_table_query_store_options + N'
                ALTER COLUMN readonly_reason nvarchar(1000) NULL;
            IF @debug = 1 BEGIN RAISERROR(''Widened the readonly_reason column of %s for Query Store options logging.'', 0, 1, ''' + REPLACE(@log_table_query_store_options, N'''', N'''''') + N''') WITH NOWAIT; END;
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
    IF @log_retention_days > 0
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
        With long names the batch is longer than 4000 characters,
        so the concatenation starts from nvarchar(max)
        */
        SET @create_sql = CONVERT(nvarchar(max), N'') + N'
    DELETE FROM ' + @log_table_runtime_stats + N'
    WHERE collection_time < @cleanup_date /*sp_QuickieStore own statement*/;

    DELETE FROM ' + @log_table_compilation_stats + N'
    WHERE collection_time < @cleanup_date /*sp_QuickieStore own statement*/;

    DELETE FROM ' + @log_table_resource_stats + N'
    WHERE collection_time < @cleanup_date /*sp_QuickieStore own statement*/;

    DELETE FROM ' + @log_table_wait_stats_by_query + N'
    WHERE collection_time < @cleanup_date /*sp_QuickieStore own statement*/;

    DELETE FROM ' + @log_table_wait_stats_total + N'
    WHERE collection_time < @cleanup_date /*sp_QuickieStore own statement*/;

    DELETE FROM ' + @log_table_plan_feedback + N'
    WHERE collection_time < @cleanup_date /*sp_QuickieStore own statement*/;

    DELETE FROM ' + @log_table_query_hints + N'
    WHERE collection_time < @cleanup_date /*sp_QuickieStore own statement*/;

    DELETE FROM ' + @log_table_query_variants + N'
    WHERE collection_time < @cleanup_date /*sp_QuickieStore own statement*/;

    DELETE FROM ' + @log_table_query_store_options + N'
    WHERE collection_time < @cleanup_date /*sp_QuickieStore own statement*/;
        ';

        IF @debug = 1
        BEGIN
            PRINT @create_sql;
        END;

        EXECUTE sys.sp_executesql
            @create_sql,
          N'@cleanup_date datetime2(7)',
            @cleanup_date;

        IF @debug = 1
        BEGIN
            RAISERROR('Log cleanup complete', 0, 0) WITH NOWAIT;
        END;
    END;
END; /*End @log_to_table validation and setup*/


/*
With only @end_date given, search the seven days before it, the same
length as the default window. Leaving @start_date at its default put
it after an older @end_date, and the window was then quietly moved to
seven days after the default start. @start_date keeps the offset of
@end_date, so both are read the same way in the UTC conversion below.
*/
DECLARE
    @start_date_given bit =
        CASE
            WHEN @start_date IS NULL
            THEN 0
            ELSE 1
        END;

IF
(
    @start_date IS NULL
AND @end_date IS NOT NULL
)
BEGIN
    SELECT
        @start_date =
            DATEADD
            (
                DAY,
                -7,
                @end_date
            );
END;


/*
We also need to capture original values here.
Doing it inside a loop over multiple databases
would break the UTC conversion.
*/
SELECT
    @start_date_original =
        ISNULL
        (
            @start_date,
            DATEADD
            (
                DAY,
                -7,
                DATEDIFF
                (
                    DAY,
                    '19000101',
                    SYSUTCDATETIME()
                )
            )
        ),
    @end_date_original =
        ISNULL
        (
            @end_date,
            DATEADD
            (
                DAY,
                1,
                DATEADD
                (
                    MINUTE,
                    0,
                    DATEDIFF
                    (
                        DAY,
                        '19000101',
                        SYSUTCDATETIME()
                    )
                )
            )
        );

/*
Converting to UTC adds up to 14 hours, which fails at the end of 9999.
Later dates move back to December 30th and keep their offset.
*/
SELECT
    @start_date_original =
        CASE
            WHEN @start_date_original > '99991230'
            THEN SWITCHOFFSET(CONVERT(datetimeoffset(7), '99991230'), DATEPART(TZOFFSET, @start_date_original))
            ELSE @start_date_original
        END,
    @end_date_original =
        CASE
            WHEN @end_date_original > '99991230'
            THEN SWITCHOFFSET(CONVERT(datetimeoffset(7), '99991230'), DATEPART(TZOFFSET, @end_date_original))
            ELSE @end_date_original
        END;

/*
Set the _original variables, as we have
for other values that would break inside
the loop without them.

This is also where we enforce the default
that leaving @regression_baseline_end_date
unspecified will set it to be a week
after @regression_baseline_start_date.

We do not need to account for the possibility
of @regression_baseline_start_date being NULL.
Due to the above error-throwing, it cannot be
NULL if we are doing anything that would care
about it.
*/
SELECT
    @regression_baseline_start_date_original =
        @regression_baseline_start_date,
    @regression_baseline_end_date_original =
        ISNULL
        (
            @regression_baseline_end_date,
            DATEADD
            (
                DAY,
                CASE WHEN @regression_baseline_start_date < '99991224' THEN 7 ELSE 0 END,
                @regression_baseline_start_date
            )
        );

/* The same limit as for @start_date and @end_date above */
SELECT
    @regression_baseline_start_date_original =
        CASE
            WHEN @regression_baseline_start_date_original > '99991230'
            THEN SWITCHOFFSET(CONVERT(datetimeoffset(7), '99991230'), DATEPART(TZOFFSET, @regression_baseline_start_date_original))
            ELSE @regression_baseline_start_date_original
        END,
    @regression_baseline_end_date_original =
        CASE
            WHEN @regression_baseline_end_date_original > '99991230'
            THEN SWITCHOFFSET(CONVERT(datetimeoffset(7), '99991230'), DATEPART(TZOFFSET, @regression_baseline_end_date_original))
            ELSE @regression_baseline_end_date_original
        END;

/*
Error out if the @execution_type_desc value is invalid.
*/
IF
(
    @execution_type_desc IS NOT NULL
AND @execution_type_desc NOT IN ('regular', 'aborted', 'exception', 'failed')
)
BEGIN
    RAISERROR('@execution_type_desc can only take one of these four non-NULL values:
    1) ''regular'' (meaning a successful execution),
    2) ''aborted'' (meaning that the client cancelled the query),
    3) ''exception'' (meaning that an exception cancelled the query),
    4) ''failed'' (a convenience value that bundles both ''aborted'' and ''exception'').

You supplied ''%s''.

If you leave @execution_type_desc NULL, then we grab every type of execution.

See the official documentation for sys.query_store_runtime_stats for more details on the execution types.', 11, 1, @execution_type_desc) WITH NOWAIT;
    RETURN;
END;


/*
This section is in a cursor whether we
hit one database, or multiple

I do all the variable assignment in the
cursor block because some of them
are assigned for the specific database
that is currently being looked at
*/

/*
Look at databases to include or exclude
*/
IF @get_all_databases = 1
BEGIN
    /* Check for contradictory parameters */
    IF @database_name IS NOT NULL
    BEGIN
        IF @debug = 1
        BEGIN
            RAISERROR(N'@database name being ignored since @get_all_databases is set to 1', 0, 0) WITH NOWAIT;
        END;
        SET @database_name = NULL;
    END;

    /* Parse @include_databases if specified using XML for compatibility */
    IF @include_databases IS NOT NULL
    BEGIN
        INSERT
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
                        /* escape &, <, > before building the XML (innermost, so the tags we add stay literal); a legal database name like R&D otherwise makes CONVERT(xml, ...) throw error 9411 and aborts the procedure */
                        N'<i>' +
                        REPLACE
                        (
                            REPLACE(REPLACE(REPLACE(
                            /* a line break or tab separates names too, so a list can have one name per line */
                            REPLACE(REPLACE(REPLACE(@include_databases, NCHAR(13), N','), NCHAR(10), N','), NCHAR(9), N','),
                            N'&', N'&amp;'), N'<', N'&lt;'), N'>', N'&gt;'),
                            N',',
                            N'</i><i>'
                        ) +
                        N'</i>'
                    )
        ) AS a
        CROSS APPLY x.nodes(N'//i') AS t(c)
        WHERE LTRIM(RTRIM(c.value(N'(./text())[1]', N'sysname'))) <> N''
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);

        /* A blank list (only separators or spaces) means no filter, not a filter that matches nothing */
        IF NOT EXISTS
           (
               SELECT
                   1/0
               FROM #include_databases AS id
           )
        BEGIN
            SET @include_databases = NULL;
        END;
    END;

    /* Parse @exclude_databases if specified using XML for compatibility */
    IF @exclude_databases IS NOT NULL
    BEGIN
        INSERT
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
                        /* escape &, <, > before building the XML (innermost, so the tags we add stay literal); a legal database name like R&D otherwise makes CONVERT(xml, ...) throw error 9411 and aborts the procedure */
                        N'<i>' +
                        REPLACE
                        (
                            REPLACE(REPLACE(REPLACE(
                            /* a line break or tab separates names too, so a list can have one name per line */
                            REPLACE(REPLACE(REPLACE(@exclude_databases, NCHAR(13), N','), NCHAR(10), N','), NCHAR(9), N','),
                            N'&', N'&amp;'), N'<', N'&lt;'), N'>', N'&gt;'),
                            N',',
                            N'</i><i>'
                        ) +
                        N'</i>'
                    )
        ) AS a
        CROSS APPLY x.nodes(N'//i') AS t(c)
        WHERE LTRIM(RTRIM(c.value(N'(./text())[1]', N'sysname'))) <> N''
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);

        /* Check for databases in both include and exclude lists */
        IF @include_databases IS NOT NULL
        BEGIN
            /* Build list of conflicting databases */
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
            OPTION(RECOMPILE/*sp_QuickieStore own statement*/);

            /* If we found any conflicts, raise an error */
            IF LEN(@conflict_list) > 0
            BEGIN
                /* Remove trailing comma and space. LEN does not count the trailing space, so take off one character */
                SET @conflict_list = LEFT(@conflict_list, LEN(@conflict_list) - 1);

                SET @error_msg =
                    N'The following databases appear in both @include_databases and @exclude_databases, which creates ambiguity: ' +
                    @conflict_list + N'. Please remove these databases from one of the lists.';

                RAISERROR(@error_msg, 16, 1);
                RETURN;
            END;
        END;
    END;
END;

/*
Build up the databases to process
*/
IF
(
SELECT
    CONVERT
    (
        sysname,
        SERVERPROPERTY('EngineEdition')
    )
) IN (5, 8)
BEGIN
    INSERT INTO
        #databases
    WITH
        (TABLOCK)
    (
        database_name
    )
    SELECT
        database_name =
            ISNULL(@database_name, DB_NAME())
    WHERE @get_all_databases = 0

    UNION ALL

    SELECT
        database_name =
            d.name
    FROM sys.databases AS d
    WHERE @get_all_databases = 1
    AND   d.is_query_store_on = 1
    AND   d.database_id > 4
    AND   d.state = 0
    AND   d.is_in_standby = 0
    AND   d.is_read_only = 0
    AND   ISNULL(HAS_DBACCESS(d.name), 0) = 1
    /*
    A database the caller can enter but cannot read Query Store in fails the whole
    run on the first Query Store view (Msg 262 or Msg 297). Query Store needs VIEW
    DATABASE PERFORMANCE STATE on SQL Server 2022 and later, and VIEW DATABASE STATE
    before that. HAS_PERMS_BY_NAME returns NULL for a permission the server does
    not know, so the first call decides where the permission exists and the second
    call decides on older versions. Both calls count a permission that implies the
    one asked for, such as CONTROL on the database or VIEW SERVER STATE.
    */
    AND   ISNULL
          (
              HAS_PERMS_BY_NAME(QUOTENAME(d.name), N'DATABASE', N'VIEW DATABASE PERFORMANCE STATE'),
              ISNULL(HAS_PERMS_BY_NAME(QUOTENAME(d.name), N'DATABASE', N'VIEW DATABASE STATE'), 0)
          ) = 1
    AND   (
            @include_databases IS NULL
            OR EXISTS (SELECT 1/0 FROM #include_databases AS id WHERE id.database_name = d.name)
          )
    AND   (
            @exclude_databases IS NULL
            OR NOT EXISTS (SELECT 1/0 FROM #exclude_databases AS ed WHERE ed.database_name = d.name)
          )
    OPTION(RECOMPILE/*sp_QuickieStore own statement*/);

    /* Track which databases were skipped: the requested ones, or without an include list those with Query Store on */
    IF  @get_all_databases = 1
    BEGIN
        INSERT
            #requested_but_skipped_databases
        WITH
            (TABLOCK)
        (
            database_name,
            reason
        )
        SELECT
            r.database_name,
            reason =
                CASE
                    WHEN d.name IS NULL
                    THEN 'Database does not exist'
                    WHEN d.state <> 0
                    THEN 'Database not online'
                    WHEN d.is_query_store_on = 0
                    THEN 'Query Store not enabled'
                    WHEN d.is_in_standby = 1
                    THEN 'Database is in standby'
                    WHEN d.is_read_only = 1
                    THEN 'Database is read-only'
                    WHEN d.database_id <= 4
                    THEN 'System database'
                    WHEN ISNULL(HAS_DBACCESS(d.name), 0) = 0
                    THEN 'No database access'
                    WHEN ISNULL
                         (
                             HAS_PERMS_BY_NAME(QUOTENAME(d.name), N'DATABASE', N'VIEW DATABASE PERFORMANCE STATE'),
                             ISNULL(HAS_PERMS_BY_NAME(QUOTENAME(d.name), N'DATABASE', N'VIEW DATABASE STATE'), 0)
                         ) = 0
                    THEN 'No permission to read Query Store'
                    ELSE 'Other issue'
                END
        FROM
        (
            SELECT
                id.database_name
            FROM #include_databases AS id

            UNION ALL

            /* Without an include list: every database with Query Store on that could have been picked */
            SELECT
                database_name =
                    d.name
            FROM sys.databases AS d
            WHERE @include_databases IS NULL
            AND   d.is_query_store_on = 1
            AND   d.database_id > 4
            AND   (
                    @exclude_databases IS NULL
                    OR NOT EXISTS (SELECT 1/0 FROM #exclude_databases AS ed WHERE ed.database_name = d.name)
                  )
        ) AS r
        LEFT JOIN sys.databases AS d
          ON r.database_name = d.name
        WHERE NOT EXISTS
              (
                  SELECT
                      1/0
                  FROM #databases AS db
                  WHERE db.database_name = r.database_name
              )
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
    END;
END;
ELSE
BEGIN
    INSERT
        #databases
    WITH
        (TABLOCK)
    (
        database_name
    )
    SELECT
        database_name =
            ISNULL(@database_name, DB_NAME())
    WHERE @get_all_databases = 0

    UNION ALL

    SELECT
        database_name =
            d.name
    FROM sys.databases AS d
    WHERE @get_all_databases = 1
    AND   d.is_query_store_on = 1
    AND   d.name NOT IN (N'master', N'model', N'msdb', N'tempdb', N'rdsadmin')
    AND   d.state = 0
    AND   d.is_in_standby = 0
    AND   d.is_read_only = 0
    /*
    A database the caller cannot enter still shows ONLINE here, and querying
    it fails the whole run with Msg 916 (the login has no user in it), Msg 924
    (single-user and held by another session) or Msg 976 (an availability
    group secondary the session cannot read). HAS_DBACCESS returns 0 for all
    three, so those databases are skipped instead.
    */
    AND   ISNULL(HAS_DBACCESS(d.name), 0) = 1
    /*
    A database the caller can enter but cannot read Query Store in fails the whole
    run on the first Query Store view (Msg 262 or Msg 297). Query Store needs VIEW
    DATABASE PERFORMANCE STATE on SQL Server 2022 and later, and VIEW DATABASE STATE
    before that. HAS_PERMS_BY_NAME returns NULL for a permission the server does
    not know, so the first call decides where the permission exists and the second
    call decides on older versions. Both calls count a permission that implies the
    one asked for, such as CONTROL on the database or VIEW SERVER STATE.
    */
    AND   ISNULL
          (
              HAS_PERMS_BY_NAME(QUOTENAME(d.name), N'DATABASE', N'VIEW DATABASE PERFORMANCE STATE'),
              ISNULL(HAS_PERMS_BY_NAME(QUOTENAME(d.name), N'DATABASE', N'VIEW DATABASE STATE'), 0)
          ) = 1
    AND   (
            @include_databases IS NULL
            OR EXISTS (SELECT 1/0 FROM #include_databases AS id WHERE id.database_name = d.name)
          )
    AND   (
            @exclude_databases IS NULL
            OR NOT EXISTS (SELECT 1/0 FROM #exclude_databases AS ed WHERE ed.database_name = d.name)
          )
    OPTION(RECOMPILE/*sp_QuickieStore own statement*/);

    /* Track which databases were skipped: the requested ones, or without an include list those with Query Store on */
    IF  @get_all_databases = 1
    BEGIN
        INSERT
            #requested_but_skipped_databases
        WITH
            (TABLOCK)
        (
            database_name,
            reason
        )
        SELECT
            r.database_name,
            reason =
                CASE
                    WHEN d.name IS NULL THEN 'Database does not exist'
                    WHEN d.state <> 0 THEN 'Database not online'
                    WHEN d.is_query_store_on = 0 THEN 'Query Store not enabled'
                    WHEN d.is_in_standby = 1 THEN 'Database is in standby'
                    WHEN d.is_read_only = 1 THEN 'Database is read-only'
                    WHEN d.database_id <= 4 THEN 'System database'
                    WHEN ISNULL(HAS_DBACCESS(d.name), 0) = 0 THEN 'No database access'
                    WHEN ISNULL
                         (
                             HAS_PERMS_BY_NAME(QUOTENAME(d.name), N'DATABASE', N'VIEW DATABASE PERFORMANCE STATE'),
                             ISNULL(HAS_PERMS_BY_NAME(QUOTENAME(d.name), N'DATABASE', N'VIEW DATABASE STATE'), 0)
                         ) = 0
                    THEN 'No permission to read Query Store'
                    ELSE 'Other issue'
                END
        FROM
        (
            SELECT
                id.database_name
            FROM #include_databases AS id

            UNION ALL

            /* Without an include list: every database with Query Store on that could have been picked */
            SELECT
                database_name =
                    d.name
            FROM sys.databases AS d
            WHERE @include_databases IS NULL
            AND   d.is_query_store_on = 1
            AND   d.name NOT IN (N'master', N'model', N'msdb', N'tempdb', N'rdsadmin')
            AND   (
                    @exclude_databases IS NULL
                    OR NOT EXISTS (SELECT 1/0 FROM #exclude_databases AS ed WHERE ed.database_name = d.name)
                  )
        ) AS r
        LEFT JOIN sys.databases AS d
          ON r.database_name = d.name
        WHERE NOT EXISTS
              (
                  SELECT
                      1/0
                  FROM #databases AS db
                  WHERE db.database_name = r.database_name
              )
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
    END;
END;

/*
Get the server's time zone name, so a local date is converted with the
UTC offset in effect on that date, not today's offset. Without it, a
July date read in winter was off by the daylight saving hour, and a
window across a daylight saving change had the wrong length (#1003).

CURRENT_TIMEZONE_ID() exists only on SQL Server 2022 and later and in
Azure, so it is called in dynamic SQL: in static code the procedure would
not compile on older versions. @product_version and @azure are not set
yet here, so SERVERPROPERTY is read directly. On older versions
@server_time_zone stays NULL and local dates use the current UTC
difference, as before.
*/
IF
(
    CONVERT
    (
        integer,
        SERVERPROPERTY('EngineEdition')
    ) IN (5, 8)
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
                CURRENT_TIMEZONE_ID() /*sp_QuickieStore own statement*/;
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

/*
Convert @start_date and @end_date to UTC once, before the database loop.
Inside the loop the second database would see the defaults the first pass
filled in and shift them by the server's UTC offset.

A date with a non-zero offset already says which instant it means,
so it only gets switched to UTC. A date without an offset arrives
here as +00:00 and is read as server local time. With the server's time
zone known, AT TIME ZONE gives it the offset in effect on that date. It
is converted to datetime2 first: AT TIME ZONE on a datetimeoffset would
treat it as a UTC time. A local time skipped by a daylight saving change
moves forward, and a repeated local time takes the offset from before
the change. Without the time zone, it is moved by the server's current
UTC difference.
*/
SELECT
    @utc_minutes_difference =
        DATEDIFF
        (
            MINUTE,
            SYSDATETIME(),
            SYSUTCDATETIME()
        ),
    @start_date =
        CASE
            WHEN @start_date IS NULL
            THEN
                DATEADD
                (
                    DAY,
                    -7,
                    DATEDIFF
                    (
                        DAY,
                        '19000101',
                        SYSUTCDATETIME()
                    )
                )
            WHEN @start_date IS NOT NULL
            AND  DATEPART(TZOFFSET, @start_date_original) <> 0
            THEN
                SWITCHOFFSET
                (
                    @start_date_original,
                    '+00:00'
                )
            WHEN @start_date IS NOT NULL
            AND  @server_time_zone IS NOT NULL
            THEN
                SWITCHOFFSET
                (
                    CONVERT
                    (
                        datetime2(7),
                        @start_date_original
                    ) AT TIME ZONE @server_time_zone,
                    '+00:00'
                )
            WHEN @start_date IS NOT NULL
            THEN
                DATEADD
                (
                    MINUTE,
                    @utc_minutes_difference,
                    @start_date_original
                )
        END,
    @end_date =
        CASE
            WHEN @end_date IS NULL
            THEN
                DATEADD
                (
                    DAY,
                    1,
                    DATEADD
                    (
                        MINUTE,
                        0,
                        DATEDIFF
                        (
                            DAY,
                            '19000101',
                            SYSUTCDATETIME()
                        )
                    )
                )
            WHEN @end_date IS NOT NULL
            AND  DATEPART(TZOFFSET, @end_date_original) <> 0
            THEN
                SWITCHOFFSET
                (
                    @end_date_original,
                    '+00:00'
                )
            WHEN @end_date IS NOT NULL
            AND  @server_time_zone IS NOT NULL
            THEN
                SWITCHOFFSET
                (
                    CONVERT
                    (
                        datetime2(7),
                        @end_date_original
                    ) AT TIME ZONE @server_time_zone,
                    '+00:00'
                )
            WHEN @end_date IS NOT NULL
            THEN
                DATEADD
                (
                    MINUTE,
                    @utc_minutes_difference,
                    @end_date_original
                )
        END;

/*
I need to tweak this so the WHERE clause on the last execution column
works correctly as >= @start_date and < @end_date, otherwise there are no results
*/
IF @start_date >= @end_date
BEGIN
    SELECT
        @end_date =
            DATEADD
            (
                DAY,
                CASE WHEN @start_date < '99991224' THEN 7 ELSE 0 END,
                @start_date
            ),
        /*
        Same seven days as @end_date above: these originals feed the
        logging tables and debug output, so a different span here would
        record a window the queries did not actually use
        */
        @end_date_original =
            DATEADD
            (
                DAY,
                CASE WHEN @start_date < '99991224' THEN 7 ELSE 0 END,
                @start_date_original
            );

    DECLARE
        @replaced_start_date nvarchar(19) = CONVERT(nvarchar(19), @start_date, 121),
        @replaced_end_date nvarchar(19) = CONVERT(nvarchar(19), @end_date, 121);

    RAISERROR('@end_date is at or before @start_date (%s UTC). The end date used is %s UTC.', 10, 1, @replaced_start_date, @replaced_end_date) WITH NOWAIT;
END;

/*
Same conversion for @regression_baseline_start_date and @regression_baseline_end_date.
*/
IF @regression_mode = 1
BEGIN
/*
We set both _date_original variables earlier.
Offsets work the same way as for @start_date and @end_date.
*/
    /* An end date that was not given is filled in below, and is not checked */
    DECLARE
        @regression_baseline_end_date_given bit =
            CASE
                WHEN @regression_baseline_end_date IS NULL
                THEN 0
                ELSE 1
            END;

    SELECT
        @regression_baseline_start_date =
            CASE
                WHEN DATEPART(TZOFFSET, @regression_baseline_start_date_original) <> 0
                THEN
                    SWITCHOFFSET
                    (
                        @regression_baseline_start_date_original,
                        '+00:00'
                    )
                WHEN @server_time_zone IS NOT NULL
                THEN
                    SWITCHOFFSET
                    (
                        CONVERT
                        (
                            datetime2(7),
                            @regression_baseline_start_date_original
                        ) AT TIME ZONE @server_time_zone,
                        '+00:00'
                    )
                ELSE
                    DATEADD
                    (
                        MINUTE,
                        @utc_minutes_difference,
                        @regression_baseline_start_date_original
                    )
            END,
        @regression_baseline_end_date =
            CASE
                WHEN DATEPART(TZOFFSET, @regression_baseline_end_date_original) <> 0
                THEN
                    SWITCHOFFSET
                    (
                        @regression_baseline_end_date_original,
                        '+00:00'
                    )
                WHEN @server_time_zone IS NOT NULL
                THEN
                    SWITCHOFFSET
                    (
                        CONVERT
                        (
                            datetime2(7),
                            @regression_baseline_end_date_original
                        ) AT TIME ZONE @server_time_zone,
                        '+00:00'
                    )
                ELSE
                    DATEADD
                    (
                        MINUTE,
                        @utc_minutes_difference,
                        @regression_baseline_end_date_original
                    )
            END;

    /* A filled-in end date stops at @start_date when the baseline starts before it */
    IF  @regression_baseline_end_date_given = 0
    AND @regression_baseline_start_date < @start_date
    AND @regression_baseline_end_date > @start_date
    BEGIN
        SELECT
            @regression_baseline_end_date = @start_date,
            @regression_baseline_end_date_original = @start_date_original;
    END;

    /*
    Error out if the @regression_baseline_start_date and
    @regression_baseline_end_date are incompatible.
    We could try and guess a sensible resolution, but
    I do not think that we can know what people want.
    The dates are compared in UTC: two different offsets, or one date
    with an offset and one without, order differently as given
    */
    IF  @regression_baseline_end_date_given = 1
    AND @regression_baseline_start_date >= @regression_baseline_end_date
    BEGIN
        RAISERROR('@regression_baseline_start_date has been set greater than or equal to @regression_baseline_end_date.
This does not make sense. Check that the values of both parameters are as you intended them to be.', 11, 1) WITH NOWAIT;
        RETURN;
    END;

    /*
    A @start_date that was not given moves up to a baseline end that falls
    inside the current period. The takeover modes ignore the baseline.
    */
    IF  @start_date_given = 0
    AND @regression_baseline_end_date_given = 1
    AND @find_high_impact = 0
    AND @find_parameter_sensitive = 0
    AND @regression_baseline_end_date > @start_date
    AND @regression_baseline_end_date < @end_date
    BEGIN
        SELECT
            @start_date = @regression_baseline_end_date,
            @start_date_original = @regression_baseline_end_date_original;

        DECLARE
            @moved_start_date nvarchar(19) = CONVERT(nvarchar(19), @start_date, 121);

        RAISERROR('@start_date was not given, so the current period starts where the baseline ends: %s UTC.', 10, 1, @moved_start_date) WITH NOWAIT;
    END;

    /*
    A row in both periods would count only for the current one, which makes
    the baseline too small. We do not guess which of the two periods to cut:
    either one could be the one that was meant. Touching periods are fine.
    */
    IF  @regression_baseline_start_date < @end_date
    AND @regression_baseline_end_date > @start_date
    AND @find_high_impact = 0
    AND @find_parameter_sensitive = 0
    BEGIN
        DECLARE
            @overlap_baseline_start nvarchar(19) = CONVERT(nvarchar(19), @regression_baseline_start_date, 121),
            @overlap_baseline_end nvarchar(19) = CONVERT(nvarchar(19), @regression_baseline_end_date, 121),
            @overlap_start nvarchar(19) = CONVERT(nvarchar(19), @start_date, 121),
            @overlap_end nvarchar(19) = CONVERT(nvarchar(19), @end_date, 121);

        RAISERROR('The baseline period (%s to %s UTC) overlaps the current period (%s to %s UTC).
Change @start_date or the baseline dates, so that the two periods do not overlap.', 11, 1, @overlap_baseline_start, @overlap_baseline_end, @overlap_start, @overlap_end) WITH NOWAIT;
        RETURN;
    END;
END;

/*
Build the UTC to local offset, in minutes, for the Query Store UTC times
that get read as local times: the @workdays filter on runtime stats and the
time buckets of the high impact queries. Those can run over millions of rows,
and AT TIME ZONE costs about 4 microseconds a row, so it is not called per row.
Instead the daylight saving changes inside the time period are found here, once,
and the offset becomes a CASE over those few change times. That costs about what
a single DATEADD costs, and it is exact for every row (#1003).

@utc_offset_case holds the offset expression with {ts} standing for the UTC
column. With no change in the period it is one number. It stays NULL when the
time zone is not known, and those code paths keep using today's UTC difference.

Regression mode scans the baseline period too, because its filter is the same
text with other dates, and the change times are written into it as literals.

First, the days whose UTC offset differs from the next day's. Then, in each of
those days, the first minute with the new offset: that is the change time.
*/
IF @server_time_zone IS NOT NULL
BEGIN
    DECLARE
        @tz_span_start datetime2(7) = CONVERT(datetime2(7), @start_date),
        @tz_span_end datetime2(7) = CONVERT(datetime2(7), @end_date),
        @tz_offset integer,
        @tz_row integer = 1,
        @tz_rows integer;

    DECLARE
        @tz_days table
    (
        day_start datetime2(7) NOT NULL,
        day_offset integer NOT NULL
    );

    DECLARE
        @tz_changes table
    (
        change_id integer IDENTITY PRIMARY KEY,
        change_utc datetime2(7) NOT NULL,
        utc_to_local integer NOT NULL
    );

    IF @regression_mode = 1
    BEGIN
        SELECT
            @tz_span_start =
                CASE
                    WHEN @regression_baseline_start_date < @start_date
                    THEN CONVERT(datetime2(7), @regression_baseline_start_date)
                    ELSE @tz_span_start
                END,
            @tz_span_end =
                CASE
                    WHEN @regression_baseline_end_date > @end_date
                    THEN CONVERT(datetime2(7), @regression_baseline_end_date)
                    ELSE @tz_span_end
                END;
    END;

    /*
    No runtime stats exist past now, so the span ends a day after now at the
    latest. It has one row per day and adds a day to each, which overflows
    for an end date of 9999-12-31. A start date after that moves back with it.
    */
    IF @tz_span_end > DATEADD(DAY, 1, SYSUTCDATETIME())
    BEGIN
        SELECT
            @tz_span_end = DATEADD(DAY, 1, SYSUTCDATETIME());
    END;

    IF @tz_span_start > @tz_span_end
    BEGIN
        SELECT
            @tz_span_start = @tz_span_end;
    END;

    SELECT
        @tz_offset =
            DATEPART
            (
                TZOFFSET,
                @tz_span_start AT TIME ZONE 'UTC' AT TIME ZONE @server_time_zone
            );

    INSERT
        @tz_days
    (
        day_start,
        day_offset
    )
    SELECT
        day_start = d.day_start,
        day_offset = d.day_offset
    FROM
    (
        SELECT TOP (DATEDIFF(DAY, @tz_span_start, @tz_span_end) + 1)
            day_start =
                DATEADD
                (
                    DAY,
                    ROW_NUMBER() OVER
                    (
                        ORDER BY
                            (SELECT NULL)
                    ) - 1,
                    @tz_span_start
                )
        FROM sys.all_columns AS ac1
        CROSS JOIN sys.all_columns AS ac2
    ) AS days
    CROSS APPLY
    (
        SELECT
            day_start = days.day_start,
            day_offset =
                DATEPART(TZOFFSET, days.day_start AT TIME ZONE 'UTC' AT TIME ZONE @server_time_zone),
            next_offset =
                DATEPART(TZOFFSET, DATEADD(DAY, 1, days.day_start) AT TIME ZONE 'UTC' AT TIME ZONE @server_time_zone)
    ) AS d
    WHERE d.day_offset <> d.next_offset;

    INSERT
        @tz_changes
    (
        change_utc,
        utc_to_local
    )
    SELECT
        change_utc = c.change_utc,
        utc_to_local = c.utc_to_local
    FROM @tz_days AS td
    CROSS APPLY
    (
        SELECT TOP (1)
            change_utc = DATEADD(MINUTE, m.minute_number, td.day_start),
            utc_to_local =
                DATEPART(TZOFFSET, DATEADD(MINUTE, m.minute_number, td.day_start) AT TIME ZONE 'UTC' AT TIME ZONE @server_time_zone)
        FROM
        (
            SELECT TOP (1440)
                minute_number =
                    ROW_NUMBER() OVER
                    (
                        ORDER BY
                            (SELECT NULL)
                    )
            FROM sys.all_columns AS ac
        ) AS m
        WHERE DATEPART(TZOFFSET, DATEADD(MINUTE, m.minute_number, td.day_start) AT TIME ZONE 'UTC' AT TIME ZONE @server_time_zone) <> td.day_offset
        ORDER BY
            m.minute_number
    ) AS c
    WHERE c.change_utc > @tz_span_start
    AND   c.change_utc < @tz_span_end
    ORDER BY
        c.change_utc;

    SELECT
        @tz_rows = COUNT_BIG(*)
    FROM @tz_changes AS tc;

    IF @tz_rows = 0
    BEGIN
        SELECT
            @utc_offset_case = CONVERT(nvarchar(10), @tz_offset);
    END;
    ELSE
    BEGIN
        SELECT
            @utc_offset_case = N'CASE';

        WHILE @tz_row <= @tz_rows
        BEGIN
            SELECT
                @utc_offset_case +=
                    N' WHEN {ts} < ''' +
                    CONVERT(nvarchar(27), tc.change_utc, 126) +
                    N'+00:00'' THEN ' +
                    CONVERT(nvarchar(10), @tz_offset)
            FROM @tz_changes AS tc
            WHERE tc.change_id = @tz_row;

            SELECT
                @tz_offset = tc.utc_to_local
            FROM @tz_changes AS tc
            WHERE tc.change_id = @tz_row;

            SELECT
                @tz_row += 1;
        END;

        SELECT
            @utc_offset_case +=
                N' ELSE ' +
                CONVERT(nvarchar(10), @tz_offset) +
                N' END';
    END;
END;

/*
These describe the server, not a database, so work them out once, before
the database loop. The final output reads them after the loop, and they
must not change when the last database is skipped.

@ags_present starts at 0 here and is not reset per database: it stays 1
once any database that was not skipped has found availability groups.
*/
SELECT
    @azure =
        CASE
            WHEN
                CONVERT
                (
                    sysname,
                    SERVERPROPERTY('EDITION')
                ) = N'SQL Azure'
            THEN 1
            ELSE 0
        END,
    @engine =
        CONVERT
        (
            integer,
            SERVERPROPERTY('ENGINEEDITION')
        ),
    @product_version =
        CONVERT
        (
            integer,
            PARSENAME
            (
                CONVERT
                (
                    sysname,
                    SERVERPROPERTY('PRODUCTVERSION')
                ),
                4
            )
        ),
    @ags_present = 0;

/*
The plan cache and sys.dm_os_schedulers need a server permission. VIEW SERVER
PERFORMANCE STATE is new in SQL Server 2022: HAS_PERMS_BY_NAME returns NULL
for it before that.
*/
DECLARE
    @server_state bit,
    @plan_cache_denied bit = 0,
    @plan_cache_message bit = 0;

SELECT
    @server_state =
        ISNULL
        (
            HAS_PERMS_BY_NAME(NULL, NULL, N'VIEW SERVER PERFORMANCE STATE'),
            ISNULL(HAS_PERMS_BY_NAME(NULL, NULL, N'VIEW SERVER STATE'), 0)
        );

/*
Some things are version dependent.
Normally, I'd check for object existence, but the documentation
leads me to believe that certain things won't be back-ported,
like the wait stats DMV, and tempdb spills columns
*/
SELECT
    @new =
        CASE
            WHEN @product_version > 13
            OR   @engine IN (5, 8)
            THEN 1
            ELSE 0
        END;

/*
See if our cool new 2022 views exist.

Threshold is >= 4 rather than = 5 because query_store_replicas is
the one view in this set that standard Azure SQL Database tiers can
be missing (replicas are managed differently there). The other four
are what the sproc actually uses for hints, feedback, and variants,
and those work fine on Azure SQL DB. Requiring all 5 would disable
every 2022-era feature on DBs that are legitimately 2022-class.
4 of 5 plus the rest being older builds is not a realistic shape —
pre-2022 servers have 0 or 1 of these views, not 4.
*/
SELECT
    @sql_2022_views =
        CASE
            WHEN COUNT_BIG(*) >= 4
            THEN 1
            ELSE 0
        END
FROM sys.all_objects AS ao
WHERE ao.name IN
      (
          N'query_store_plan_feedback',
          N'query_store_query_hints',
          N'query_store_query_variant',
          N'query_store_replicas',
          N'query_store_plan_forcing_locations'
      )
OPTION(RECOMPILE/*sp_QuickieStore own statement*/);

SET
    @database_cursor =
        CURSOR
        LOCAL
        SCROLL
        DYNAMIC
        READ_ONLY
FOR
SELECT
    d.database_name
FROM #databases AS d;

OPEN @database_cursor;

FETCH FIRST
FROM @database_cursor
INTO @database_name;

WHILE @@FETCH_STATUS = 0
BEGIN
/*
These tables need to get cleared out
to avoid result pollution and
primary key violations
*/
IF @debug = 1
BEGIN
    RAISERROR('Truncating per-database temp tables for the next iteration', 0, 0) WITH NOWAIT;
END;

TRUNCATE TABLE
    #regression_baseline_runtime_stats;

TRUNCATE TABLE
    #regression_current_runtime_stats;

TRUNCATE TABLE
    #distinct_plans;

TRUNCATE TABLE
    #procedure_plans;

TRUNCATE TABLE
    #procedure_object_ids;

TRUNCATE TABLE
    #maintenance_plans;

TRUNCATE TABLE
    #query_text_search;

TRUNCATE TABLE
    #query_text_search_not;

TRUNCATE TABLE
    #query_types;

TRUNCATE TABLE
    #wait_filter;

TRUNCATE TABLE
    #only_queries_with_hints;

TRUNCATE TABLE
    #only_queries_with_feedback;

TRUNCATE TABLE
    #only_queries_with_variants;

TRUNCATE TABLE
    #forced_plans_failures;

TRUNCATE TABLE
    #plan_ids_having_enough_executions;

TRUNCATE TABLE
    #plan_ids_having_enough_duration;

TRUNCATE TABLE
    #include_plan_ids;

TRUNCATE TABLE
    #include_query_ids;

TRUNCATE TABLE
    #include_query_hashes;

TRUNCATE TABLE
    #include_plan_hashes;

TRUNCATE TABLE
    #include_sql_handles;

TRUNCATE TABLE
    #ignore_plan_ids;

TRUNCATE TABLE
    #ignore_query_ids;

TRUNCATE TABLE
    #ignore_query_hashes;

TRUNCATE TABLE
    #ignore_plan_hashes;

TRUNCATE TABLE
    #ignore_sql_handles;

/*
#query_hash_totals is not cleared here: the final output joins it after the
database loop, and each pass inserts only its own database_id.
*/

TRUNCATE TABLE
    #all_plan_ids;


/*
Some variable assignment, because why not?
*/
IF @debug = 1
BEGIN
    RAISERROR('Starting analysis for database %s', 0, 0, @database_name) WITH NOWAIT;
END;

SELECT
    @database_id =
        DB_ID(@database_name),
    @database_name_quoted =
        QUOTENAME(@database_name),
    @procedure_name_quoted =
        QUOTENAME(@database_name) +
        N'.' +
        QUOTENAME
        (
            ISNULL
            (
                @procedure_schema,
                N'dbo'
            )
        ) +
        N'.' +
        QUOTENAME(@procedure_name),
    @collation =
        CONVERT
        (
            sysname,
            DATABASEPROPERTYEX
            (
                @database_name,
                'Collation'
            )
        ),
    @sql = N'',
    @isolation_level =
        N'
SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;',
    @parameters =
        N'@top bigint,
          @start_date datetimeoffset(7),
          @end_date datetimeoffset(7),
          @execution_count bigint,
          @duration_ms bigint,
          @execution_type_desc nvarchar(60),
          @database_id integer,
          @queries_top bigint,
          @work_start_utc time(0),
          @work_end_utc time(0),
          @regression_baseline_start_date datetimeoffset(7),
          @regression_baseline_end_date datetimeoffset(7)',
    @queries_top =
        9223372036854775807,
    @nc10 = NCHAR(10),
    @where_clause = N'',
    @query_text_search =
        CASE
            WHEN @get_all_databases = 1
            AND  @escape_brackets = 1
            THEN @query_text_search_original_value
            ELSE @query_text_search
         END,
    @query_text_search_not =
        CASE
            WHEN @get_all_databases = 1
            AND  @escape_brackets = 1
            THEN @query_text_search_not_original_value
            ELSE @query_text_search_not
         END,
    @procedure_exists = 0,
    @query_store_exists = 0,
    @query_store_trouble = 0,
    @query_store_waits_enabled = 0,
    @current_table = N'',
    /*
    Both reusable list splitters below carry WHERE ids.ids IS NOT NULL: a
    leading, trailing, or doubled comma in a caller's list (e.g. '123,456,')
    produces an empty <x></x> node whose value is NULL, which otherwise flows
    into the NOT NULL primary-key id/hash/handle columns and aborts the whole
    procedure with Msg 515. The @include_databases splitter already guarded this.
    Spaces separate values the same as commas, so '50 51' is two ids, not 5051,
    and the empty node that '50, 51' leaves between them is dropped the same way.
    */
    @string_split_ints = N'
        SELECT DISTINCT
            ids =
                LTRIM
                (
                    RTRIM
                    (
                        ids.ids
                    )
                )
        FROM
        (
            SELECT
                ids =
                    x.x.value
                        (
                            ''(./text())[1]'',
                            ''bigint''
                        )
            FROM
            (
                SELECT
                    ids =
                        CONVERT
                        (
                            xml,
                            ''<x>'' +
                            REPLACE
                            (
                                REPLACE
                                (
                                    CONVERT(nvarchar(max), @ids),
                                    '','',
                                    ''</x><x>''
                                ),
                                '' '',
                                ''</x><x>''
                            ) +
                            ''</x>''
                        )
            ) AS ids
                CROSS APPLY ids.nodes(''x'') AS x (x)
        ) AS ids
        WHERE ids.ids IS NOT NULL
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
        ',
    @string_split_strings = N'
        SELECT DISTINCT
            ids =
                LTRIM
                (
                    RTRIM
                    (
                        ids.ids
                    )
                )
        FROM
        (
            SELECT
                ids =
                    x.x.value
                        (
                            ''(./text())[1]'',
                            ''varchar(131)''
                        )
            FROM
            (
                SELECT
                    ids =
                        CONVERT
                        (
                            xml,
                            ''<x>'' +
                            REPLACE
                            (
                                REPLACE
                                (
                                    CONVERT(nvarchar(max), @ids),
                                    '','',
                                    ''</x><x>''
                                ),
                                '' '',
                                ''</x><x>''
                            ) +
                            ''</x>''
                        )
            ) AS ids
                CROSS APPLY ids.nodes(''x'') AS x (x)
        ) AS ids
        WHERE ids.ids IS NOT NULL
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
        ',
    @troubleshoot_insert = N'
        INSERT
            #troubleshoot_performance
        WITH
            (TABLOCK)
        (
            current_table,
            start_time
        )
        VALUES
        (
            @current_table,
            GETDATE()
        )
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
        ',
    @troubleshoot_update = N'
        UPDATE
            tp
        SET
            tp.end_time = GETDATE()
        FROM #troubleshoot_performance AS tp
        WHERE tp.current_table = @current_table
        AND   tp.end_time IS NULL
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
        ',
    @troubleshoot_info = N'
        SELECT
            (
                SELECT TOP (1)
                    runtime_ms =
                        tp.runtime_ms,
                    current_table =
                        tp.current_table,
                    query_length =
                        FORMAT(LEN(@sql), ''N0''),
                    ''processing-instruction(statement_text)'' =
                        REPLACE(@sql, N''?>'', N''? >'')
                FROM #troubleshoot_performance AS tp
                WHERE tp.current_table = @current_table
                ORDER BY
                    tp.id DESC
                FOR XML
                    PATH(N''''),
                    TYPE
            ).query(''.[1]'') AS current_query
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
        ',
    @rc = 0,
    @em = @expert_mode,
    @fo = @format_output,
    /*
    There is no direct way to get the user's timezone in a
    format compatible with sys.time_zone_info.

    We also cannot directly get their UTC offset,
    so we need this hack to get it instead.

    This is to make our datetimeoffsets have the
    correct offset in cases where the user didn't
    give us their timezone.
    */
    @utc_offset_string = RIGHT(SYSDATETIMEOFFSET(), 6),
    @df = @@DATEFIRST,
    @work_start_utc = @work_start,
    @work_end_utc = @work_end;

/*
With the server's time zone known and no @timezone, show each time with the
offset in effect on its own date, not today's.
*/
IF  @timezone IS NULL
AND @server_time_zone IS NOT NULL
BEGIN
    SELECT
        @timezone = @server_time_zone;
END;

/*
Some parameters can't be NULL,
and some shouldn't be empty strings
*/
SELECT
    @sort_order =
        ISNULL(@sort_order, 'cpu'),
    @top =
        ISNULL(@top, 10),
    @procedure_schema =
        NULLIF(@procedure_schema, ''),
    @procedure_name =
        NULLIF(@procedure_name, ''),
    @query_text_search =
        NULLIF(@query_text_search, ''),
    @query_text_search_not =
        NULLIF(@query_text_search_not, ''),
    @escape_character =
        ISNULL(@escape_character, N'\'),
    @wait_filter =
        NULLIF(@wait_filter, ''),
    @query_type =
        NULLIF(@query_type, '');

/*
@FilterParameters holds only the lists that are not blank,
so a blank list becomes NULL here too.
*/
SELECT
    @include_plan_ids =
        (
            SELECT
                MAX(fp.parameter_value)
            FROM @FilterParameters AS fp
            WHERE fp.parameter_name = N'include_plan_ids'
        ),
    @include_query_ids =
        (
            SELECT
                MAX(fp.parameter_value)
            FROM @FilterParameters AS fp
            WHERE fp.parameter_name = N'include_query_ids'
        ),
    @include_query_hashes =
        (
            SELECT
                MAX(fp.parameter_value)
            FROM @FilterParameters AS fp
            WHERE fp.parameter_name = N'include_query_hashes'
        ),
    @include_plan_hashes =
        (
            SELECT
                MAX(fp.parameter_value)
            FROM @FilterParameters AS fp
            WHERE fp.parameter_name = N'include_plan_hashes'
        ),
    @include_sql_handles =
        (
            SELECT
                MAX(fp.parameter_value)
            FROM @FilterParameters AS fp
            WHERE fp.parameter_name = N'include_sql_handles'
        ),
    @ignore_plan_ids =
        (
            SELECT
                MAX(fp.parameter_value)
            FROM @FilterParameters AS fp
            WHERE fp.parameter_name = N'ignore_plan_ids'
        ),
    @ignore_query_ids =
        (
            SELECT
                MAX(fp.parameter_value)
            FROM @FilterParameters AS fp
            WHERE fp.parameter_name = N'ignore_query_ids'
        ),
    @ignore_query_hashes =
        (
            SELECT
                MAX(fp.parameter_value)
            FROM @FilterParameters AS fp
            WHERE fp.parameter_name = N'ignore_query_hashes'
        ),
    @ignore_plan_hashes =
        (
            SELECT
                MAX(fp.parameter_value)
            FROM @FilterParameters AS fp
            WHERE fp.parameter_name = N'ignore_plan_hashes'
        ),
    @ignore_sql_handles =
        (
            SELECT
                MAX(fp.parameter_value)
            FROM @FilterParameters AS fp
            WHERE fp.parameter_name = N'ignore_sql_handles'
        );

/*
Let's make sure things will work
*/

/*
Database are you there?
A database with no collation to report is not always a missing one: it can be
offline, or closed by AUTO_CLOSE. sys.databases tells them apart. Azure SQL DB
(engine 5) has only the two functions above to go on.
*/
DECLARE
    @database_state tinyint,
    @database_state_desc nvarchar(60),
    @database_skip_reason varchar(100);

/* The variables keep their values from the database before this one */
SELECT
    @database_state = NULL,
    @database_state_desc = NULL,
    @database_skip_reason = NULL;

IF @engine <> 5
BEGIN
    SELECT
        @database_state = d.state,
        @database_state_desc = d.state_desc,
        @collation = ISNULL(@collation, d.collation_name)
    FROM sys.databases AS d
    WHERE d.name = @database_name
    OPTION(RECOMPILE/*sp_QuickieStore own statement*/);

    /*
    A database that AUTO_CLOSE has closed has no collation until something
    reads it. The collation is asked for in the batch that reads the database,
    so it cannot close again in between.
    */
    IF  @database_state IN (0, 5)
    AND @collation IS NULL
    BEGIN
        SELECT
            @current_table = 'opening a closed database',
            @sql = N'
SELECT
    @collation = d.collation_name
FROM sys.databases AS d
WHERE d.name = @database_name
AND   EXISTS
      (
          SELECT
              1/0
          FROM ' + @database_name_quoted + N'.sys.schemas AS s
      )
OPTION(RECOMPILE/*sp_QuickieStore own statement*/);' + @nc10;

        IF @debug = 1
        BEGIN
            PRINT LEN(@sql);
            PRINT @sql;
        END;

        EXECUTE sys.sp_executesql
            @sql,
          N'@database_name sysname,
            @collation sysname OUTPUT',
            @database_name,
            @collation OUTPUT;
    END;
END;

/*
EMERGENCY (5) stays in: its Query Store can be read
*/
SELECT
    @database_skip_reason =
        CASE
            WHEN @engine = 5
             AND (@database_id IS NULL OR @collation IS NULL)
            THEN 'Database does not exist'
            WHEN @engine <> 5
             AND @database_state IS NULL
            THEN 'Database does not exist'
            WHEN @database_state NOT IN (0, 5)
            THEN 'Database not online'
        END;

IF @database_skip_reason IS NOT NULL
BEGIN
    IF @database_skip_reason = 'Database not online'
    BEGIN
        RAISERROR('Database %s is not online: its state is %s', 10, 1, @database_name, @database_state_desc) WITH NOWAIT;
    END;
    ELSE
    BEGIN
        RAISERROR('Database %s does not exist', 10, 1, @database_name) WITH NOWAIT;
    END;

    IF @get_all_databases = 0
    BEGIN
        IF @debug = 1
        BEGIN
            GOTO DEBUG;
        END;
        ELSE
        BEGIN
            RETURN;
        END;
    END;

    IF @get_all_databases = 1
    BEGIN
        /* Skipped databases are listed as skipped in the results footer, not as processed */
        INSERT
            #requested_but_skipped_databases
        WITH
            (TABLOCK)
        (
            database_name,
            reason
        )
        SELECT
            database_name = @database_name,
            reason = @database_skip_reason
        WHERE NOT EXISTS
        (
            SELECT
                1/0
            FROM #requested_but_skipped_databases AS rbs
            WHERE rbs.database_name = @database_name
        );

        FETCH NEXT
        FROM @database_cursor
        INTO @database_name;

        CONTINUE;
    END;
END;

/*
Database what are you?
*/
IF
(
    @azure = 1
AND @engine NOT IN (5, 8)
)
BEGIN
    RAISERROR('Not all Azure offerings are supported, please try avoiding memes', 11, 1) WITH NOWAIT;
    IF @debug = 1
    BEGIN
        GOTO DEBUG;
    END;
    ELSE
    BEGIN
        RETURN;
    END;
END;

/*
Sometimes sys.databases will report Query Store being on, but it's really not
*/
SELECT
    @current_table = 'checking query store existence',
    @sql = @isolation_level;

IF @troubleshoot_performance = 1
BEGIN

    EXECUTE sys.sp_executesql
        @troubleshoot_insert,
      N'@current_table nvarchar(100)',
        @current_table;

    SET STATISTICS XML ON;
END;

SELECT
    @sql += N'
SELECT
    @query_store_exists =
        CASE
            WHEN EXISTS
                 (
                     SELECT
                         1/0
                     FROM ' + @database_name_quoted + N'.sys.database_query_store_options AS dqso
                     WHERE
                     (
                          dqso.actual_state = 0
                       OR dqso.actual_state IS NULL
                     )
                 )
            OR   NOT EXISTS
                 (
                     SELECT
                         1/0
                     FROM ' + @database_name_quoted + N'.sys.database_query_store_options AS dqso
                 )
            THEN 0
            ELSE 1
        END
OPTION(RECOMPILE/*sp_QuickieStore own statement*/);' + @nc10;

IF @debug = 1
BEGIN
    PRINT LEN(@sql);
    PRINT @sql;
END;

EXECUTE sys.sp_executesql
    @sql,
  N'@query_store_exists bit OUTPUT',
    @query_store_exists OUTPUT;

IF @troubleshoot_performance = 1
BEGIN
    SET STATISTICS XML OFF;

    EXECUTE sys.sp_executesql
        @troubleshoot_update,
      N'@current_table nvarchar(100)',
        @current_table;

    EXECUTE sys.sp_executesql
        @troubleshoot_info,
      N'@sql nvarchar(max),
        @current_table nvarchar(100)',
        @sql,
        @current_table;
END;

IF @query_store_exists = 0
BEGIN
    RAISERROR('Query Store doesn''t seem to be enabled for database: %s', 10, 1, @database_name) WITH NOWAIT;

    IF @get_all_databases = 0
    BEGIN
        IF @debug = 1
        BEGIN
            GOTO DEBUG;
        END;
        ELSE
        BEGIN
            RETURN;
        END;
    END;

    IF @get_all_databases = 1
    BEGIN
        /* Skipped databases are listed as skipped in the results footer, not as processed */
        INSERT
            #requested_but_skipped_databases
        WITH
            (TABLOCK)
        (
            database_name,
            reason
        )
        SELECT
            database_name = @database_name,
            reason = 'Query Store not enabled'
        WHERE NOT EXISTS
        (
            SELECT
                1/0
            FROM #requested_but_skipped_databases AS rbs
            WHERE rbs.database_name = @database_name
        );

        FETCH NEXT
        FROM @database_cursor
        INTO @database_name;

        CONTINUE;
    END;
END;

/*
A runtime stats row covers a whole interval, and the date and @workdays
filters test the time of its last execution.
*/
IF
(
    @workdays = 1
 OR CONVERT(time(7), @start_date) <> '00:00'
 OR CONVERT(time(7), @end_date) <> '00:00'
 OR CONVERT(time(7), @regression_baseline_start_date) <> '00:00'
 OR CONVERT(time(7), @regression_baseline_end_date) <> '00:00'
)
BEGIN
    DECLARE
        @interval_length_minutes integer;

    SELECT
        @sql = @isolation_level + N'
SELECT
    @interval_length_minutes =
        MAX(dqso.interval_length_minutes)
FROM ' + @database_name_quoted + N'.sys.database_query_store_options AS dqso
OPTION(RECOMPILE/*sp_QuickieStore own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    EXECUTE sys.sp_executesql
        @sql,
      N'@interval_length_minutes integer OUTPUT',
        @interval_length_minutes OUTPUT;

    IF @interval_length_minutes > 60
    BEGIN
        RAISERROR('Query Store in %s uses intervals of %d minutes. A runtime stats row covers its whole interval and counts for the time of its last execution, so results near the limits of @workdays and of the dates can be missing or too large.', 10, 1, @database_name_quoted, @interval_length_minutes) WITH NOWAIT;
    END;
END;

/*
If Query Store is enabled, but in read only mode for some reason, return some information about why
*/
SELECT
    @current_table = 'checking for query store trouble',
    @sql = @isolation_level;

IF @troubleshoot_performance = 1
BEGIN

    EXECUTE sys.sp_executesql
        @troubleshoot_insert,
      N'@current_table nvarchar(100)',
        @current_table;

    SET STATISTICS XML ON;
END;

SELECT
    @sql += N'
SELECT
    database_id =
        @database_id,
    desired_state_desc,
    actual_state_desc,
    readonly_reason =
        CASE
            WHEN dqso.readonly_reason = 0
            THEN ''None''
            ELSE ISNULL
                 (
                     NULLIF
                     (
                         STUFF
                         (
                             CASE
                                 WHEN (dqso.readonly_reason & 1) = 1
                                 THEN ''; Database is read-only''
                                 ELSE ''''
                             END +
                             CASE
                                 WHEN (dqso.readonly_reason & 2) = 2
                                 THEN ''; Database in single user mode''
                                 ELSE ''''
                             END +
                             CASE
                                 WHEN (dqso.readonly_reason & 4) = 4
                                 THEN ''; Database is in emergency mode''
                                 ELSE ''''
                             END +
                             CASE
                                 WHEN (dqso.readonly_reason & 8) = 8
                                 THEN ''; Database is AG secondary''
                                 ELSE ''''
                             END +
                             CASE
                                 WHEN (dqso.readonly_reason & 65536) = 65536
                                 THEN ''; Reached max size: '' +
                                      FORMAT(dqso.current_storage_size_mb, ''N0'') +
                                      '' of '' +
                                      FORMAT(dqso.max_storage_size_mb, ''N0'') +
                                      ''.''
                                 ELSE ''''
                             END +
                             CASE
                                 WHEN (dqso.readonly_reason & 131072) = 131072
                                 THEN ''; The number of different statements in Query Store has reached the internal memory limit''
                                 ELSE ''''
                             END +
                             CASE
                                 WHEN (dqso.readonly_reason & 262144) = 262144
                                 THEN ''; Size of in-memory items waiting to be persisted on disk has reached the internal memory limit''
                                 ELSE ''''
                             END +
                             CASE
                                 WHEN (dqso.readonly_reason & 524288) = 524288
                                 THEN ''; Database has reached disk size limit''
                                 ELSE ''''
                             END +
                             CASE
                                 WHEN (dqso.readonly_reason & ~983055) <> 0
                                 THEN ''; Unknown reason: '' +
                                      CONVERT(varchar(11), dqso.readonly_reason & ~983055)
                                 ELSE ''''
                             END,
                             1,
                             2,
                             ''''
                         ),
                         ''''
                     ),
                     ''Unknown reason: '' +
                     CONVERT(varchar(11), dqso.readonly_reason)
                 )
        END,
    current_storage_size_mb,
    flush_interval_seconds,
    interval_length_minutes,
    max_storage_size_mb,
    stale_query_threshold_days,
    max_plans_per_query,
    query_capture_mode_desc,
    size_based_cleanup_mode_desc
FROM ' + CONVERT(nvarchar(max), @database_name_quoted) + N'.sys.database_query_store_options AS dqso
WHERE dqso.desired_state <> 4
AND   dqso.readonly_reason <> 8
AND   dqso.desired_state <> dqso.actual_state
AND   dqso.actual_state IN (1, 3)
OPTION(RECOMPILE/*sp_QuickieStore own statement*/);' + @nc10;

IF @debug = 1
BEGIN
    PRINT LEN(@sql);
    PRINT @sql;
END;

INSERT
    #query_store_trouble
WITH
    (TABLOCK)
(
    database_id,
    desired_state_desc,
    actual_state_desc,
    readonly_reason,
    current_storage_size_mb,
    flush_interval_seconds,
    interval_length_minutes,
    max_storage_size_mb,
    stale_query_threshold_days,
    max_plans_per_query,
    query_capture_mode_desc,
    size_based_cleanup_mode_desc
)
EXECUTE sys.sp_executesql
    @sql,
  N'@database_id integer',
    @database_id;

IF ROWCOUNT_BIG() > 0
BEGIN
    SELECT
        @query_store_trouble = 1;
END;

IF @troubleshoot_performance = 1
BEGIN
    SET STATISTICS XML OFF;

    EXECUTE sys.sp_executesql
        @troubleshoot_update,
      N'@current_table nvarchar(100)',
        @current_table;

    EXECUTE sys.sp_executesql
        @troubleshoot_info,
      N'@sql nvarchar(max),
        @current_table nvarchar(100)',
        @sql,
        @current_table;
END;


/*
If you specified a procedure name, we need to figure out if there are any plans for it available
*/
IF @procedure_name IS NOT NULL
BEGIN
    /*
    An object with exactly this name wins, also when the name has a dot,
    an underscore or brackets in it. Otherwise the name is split into
    schema and name, without brackets, and if that is not an object
    either, a name with %, _ or [ is a LIKE pattern. With
    @get_all_databases = 1 a name whose only wildcard is _ is a plain name.
    */
    SELECT
        @current_table = 'checking procedure existence',
        @sql = @isolation_level,
        @procedure_schema = ISNULL(@procedure_schema_original, N'dbo'),
        @procedure_name = @procedure_name_original,
        @procedure_name_is_pattern = 0,
        @procedure_schema_differs = 0;

    SELECT
        @procedure_name_quoted =
            @database_name_quoted + N'.' +
            QUOTENAME(@procedure_schema) + N'.' +
            QUOTENAME(@procedure_name);

    IF OBJECT_ID(@procedure_name_quoted) IS NULL
    BEGIN
        IF  PARSENAME(@procedure_name_original, 2) IS NOT NULL
        AND @procedure_schema_original IS NOT NULL
        BEGIN
            /* The two schemas are compared under the collation of the database searched */
            SELECT
                @sql = N'
SELECT
    @procedure_schema_differs =
        CASE
            WHEN @procedure_schema COLLATE ' + @collation + N' = @name_schema
            THEN 0
            ELSE 1
        END /*sp_QuickieStore own statement*/;',
                @procedure_schema_named = PARSENAME(@procedure_name_original, 2);

            EXECUTE sys.sp_executesql
                @sql,
              N'@procedure_schema sysname,
                @name_schema sysname,
                @procedure_schema_differs bit OUTPUT',
                @procedure_schema,
                @procedure_schema_named,
                @procedure_schema_differs OUTPUT;

        END;

        /*
        Two different schemas: the name is not split. A wildcard is tried on
        the whole name in @procedure_schema. In one database, finding nothing
        is an error. With @get_all_databases = 1 the database is skipped.
        */
        IF @procedure_schema_differs = 1
        BEGIN
            IF @get_all_databases = 0
            OR @procedure_name LIKE N'%[%[]%'
            BEGIN
                SELECT
                    @procedure_name_is_pattern = 1;
            END;
        END;
        ELSE
        BEGIN
            /* PARSENAME returns NULL for a name that it can't split, such as p[_]x */
            IF PARSENAME(@procedure_name_original, 2) IS NOT NULL
            OR PARSENAME(@procedure_name_original, 3) IS NULL
            BEGIN
                SELECT
                    @procedure_schema = ISNULL(PARSENAME(@procedure_name_original, 2), @procedure_schema),
                    @procedure_name = ISNULL(PARSENAME(@procedure_name_original, 1), @procedure_name_original);
            END;

            SELECT
                @procedure_name_quoted =
                    @database_name_quoted + N'.' +
                    QUOTENAME(@procedure_schema) + N'.' +
                    QUOTENAME(@procedure_name);

            IF  OBJECT_ID(@procedure_name_quoted) IS NULL
            AND @procedure_name LIKE N'%[%_[]%'
            AND
            (
                 @get_all_databases = 0
              OR @procedure_name LIKE N'%[%[]%'
            )
            BEGIN
                SELECT
                    @procedure_name_is_pattern = 1;
            END;
        END;
    END;

    /*
    Without VIEW DEFINITION a procedure can be hidden from the login, so a
    message about a name that matched no object has to say so
    */
    SELECT
        @procedure_permission_note =
            CASE
                WHEN HAS_PERMS_BY_NAME(@database_name_quoted, N'DATABASE', N'VIEW DEFINITION') = 1
                THEN N''
                ELSE
                    NCHAR(10) +
                    N'This login may not be allowed to see the procedure. VIEW DEFINITION in database ' +
                    @database_name +
                    N' is needed.'
            END,
        /* No schema in either parameter. A name found whole can have a dot in it, which is not a schema */
        @procedure_schema_note =
            CASE
                WHEN @procedure_schema_original IS NULL
                AND
                (
                     PARSENAME(@procedure_name_original, 2) IS NULL
                  OR @procedure_name = @procedure_name_original
                )
                THEN
                    NCHAR(10) +
                    N'No schema was given, so only dbo was searched. Use @procedure_schema or schema.name for another one'
                ELSE N''
            END;

    IF  @procedure_name_is_pattern = 1
    AND @get_all_databases = 0
    AND @procedure_name LIKE N'%[_[]%'
    AND @procedure_name NOT LIKE N'%[%]%'
    BEGIN
        RAISERROR('No procedure has exactly the name %s in schema %s, so it is searched for as a pattern.%s', 10, 1, @procedure_name, @procedure_schema, @procedure_permission_note) WITH NOWAIT;
    END;

    IF @procedure_name_is_pattern = 1
    BEGIN
        SELECT
            @current_table = 'getting procedure object ids for wildcard',
            @sql = @isolation_level;

        IF @troubleshoot_performance = 1
        BEGIN
            EXECUTE sys.sp_executesql
                @troubleshoot_insert,
              N'@current_table nvarchar(100)',
                @current_table;

            SET STATISTICS XML ON;
        END;

        SELECT @sql += N'
SELECT
    p.object_id
FROM ' + @database_name_quoted + N'.sys.objects AS p
JOIN ' + @database_name_quoted + N'.sys.schemas AS s
  ON p.schema_id = s.schema_id
WHERE s.name = @procedure_schema
AND   p.name LIKE @procedure_name
AND   p.type IN (N''P'', N''FN'', N''TF'', N''IF'', N''TR'', N''PC'', N''FS'', N''FT'')
OPTION(RECOMPILE/*sp_QuickieStore own statement*/);' + @nc10;

        IF @debug = 1
        BEGIN
            PRINT LEN(@sql);
            PRINT @sql;
        END;

        INSERT
            #procedure_object_ids
        WITH
            (TABLOCK)
        (
            [object_id]
        )
        EXECUTE sys.sp_executesql
            @sql,
          N'@procedure_schema sysname,
            @procedure_name sysname',
            @procedure_schema,
            @procedure_name;

        /*
        With @get_all_databases = 1, a database without a match is
        skipped by the procedure existence check below, the same as
        an exact name, rather than ending the whole run
        */
        IF  ROWCOUNT_BIG() = 0
        AND @get_all_databases = 0
        BEGIN
            IF @procedure_schema_differs = 1
            BEGIN
                RAISERROR('@procedure_schema is %s, but @procedure_name names the schema %s. Use the same schema in both, or leave @procedure_schema out.%s', 11, 1, @procedure_schema, @procedure_schema_named, @procedure_permission_note) WITH NOWAIT;
            END;
            ELSE
            BEGIN
                RAISERROR('No object_ids were found for %s in schema %s%s', 10, 1, @procedure_name, @procedure_schema, @procedure_permission_note) WITH NOWAIT;
            END;

            RETURN;
        END;

        IF @troubleshoot_performance = 1
        BEGIN
            SET STATISTICS XML OFF;

            EXECUTE sys.sp_executesql
                @troubleshoot_update,
              N'@current_table nvarchar(100)',
                @current_table;

            EXECUTE sys.sp_executesql
                @troubleshoot_info,
              N'@sql nvarchar(max),
                @current_table nvarchar(100)',
                @sql,
                @current_table;
        END;

        SELECT
            @current_table = 'checking wildcard procedure existence',
            @sql = @isolation_level;

        IF @troubleshoot_performance = 1
        BEGIN
            EXECUTE sys.sp_executesql
                @troubleshoot_insert,
              N'@current_table nvarchar(100)',
                @current_table;

            SET STATISTICS XML ON;
        END;

        SELECT
            @sql += N'
SELECT
    @procedure_exists =
        MAX(x.procedure_exists)
    FROM
    (
        SELECT
            procedure_exists =
                CASE
                    WHEN EXISTS
                         (
                             SELECT
                                 1/0
                             FROM ' + @database_name_quoted + N'.sys.query_store_query AS qsq
                             WHERE EXISTS
                             (
                                 SELECT
                                     1/0
                                 FROM #procedure_object_ids AS p
                                 WHERE qsq.[object_id] = p.[object_id]
                             )
                         )
                    THEN 1
                    ELSE 0
                END
    ) AS x
OPTION(RECOMPILE/*sp_QuickieStore own statement*/);' + @nc10;

        IF @debug = 1
        BEGIN
            PRINT LEN(@sql);
            PRINT @sql;
        END;

        EXECUTE sys.sp_executesql
            @sql,
          N'@procedure_exists bit OUTPUT,
            @procedure_name_quoted nvarchar(1024)', /* nvarchar(1024) to match the variable's declaration; sysname truncated a quoted 3-part name over 128 chars, so OBJECT_ID failed and a valid procedure was falsely reported absent */
            @procedure_exists OUTPUT,
            @procedure_name_quoted;

        IF @troubleshoot_performance = 1
        BEGIN
            SET STATISTICS XML OFF;

            EXECUTE sys.sp_executesql
                @troubleshoot_update,
              N'@current_table nvarchar(100)',
                @current_table;

            EXECUTE sys.sp_executesql
                @troubleshoot_info,
              N'@sql nvarchar(max),
                @current_table nvarchar(100)',
                @sql,
                @current_table;
        END;
    END; /*End procedure object id check*/

    IF @procedure_name_is_pattern = 0
    BEGIN
        SELECT
            @current_table = 'checking single procedure existence',
            @sql = @isolation_level;

        IF @troubleshoot_performance = 1
        BEGIN
            EXECUTE sys.sp_executesql
                @troubleshoot_insert,
              N'@current_table nvarchar(100)',
                @current_table;

            SET STATISTICS XML ON;
        END;

        SELECT
            @sql += N'
SELECT
    @procedure_exists =
        CASE
            WHEN EXISTS
                 (
                     SELECT
                         1/0
                     FROM ' + @database_name_quoted + N'.sys.query_store_query AS qsq
                     WHERE qsq.object_id = OBJECT_ID(@procedure_name_quoted)
                 )
            THEN 1
            ELSE 0
        END
OPTION(RECOMPILE/*sp_QuickieStore own statement*/);' + @nc10;

        IF @debug = 1
        BEGIN
            PRINT LEN(@sql);
            PRINT @sql;
        END;

        EXECUTE sys.sp_executesql
            @sql,
          N'@procedure_exists bit OUTPUT,
            @procedure_name_quoted nvarchar(1024)', /* nvarchar(1024) to match the variable's declaration; sysname truncated a quoted 3-part name over 128 chars, so OBJECT_ID failed and a valid procedure was falsely reported absent */
            @procedure_exists OUTPUT,
            @procedure_name_quoted;

        IF @troubleshoot_performance = 1
        BEGIN
            SET STATISTICS XML OFF;

            EXECUTE sys.sp_executesql
                @troubleshoot_update,
              N'@current_table nvarchar(100)',
                @current_table;

            EXECUTE sys.sp_executesql
                @troubleshoot_info,
              N'@sql nvarchar(max),
                @current_table nvarchar(100)',
                @sql,
                @current_table;
        END;
    END;

    /* The note is only for a name or pattern that matched no object */
    IF OBJECT_ID(@procedure_name_quoted) IS NOT NULL
    OR EXISTS
       (
           SELECT
               1/0
           FROM #procedure_object_ids AS poi
       )
    BEGIN
        SELECT
            @procedure_permission_note = N'';
    END;

    IF
    (
        @procedure_exists = 0
    AND @get_all_databases = 1
    )
    BEGIN
        RAISERROR('The stored procedure %s in schema %s does not appear to have any entries in Query Store for database %s
Check that you spelled everything correctly and you''re in the right database%s
We will skip this database and continue%s',
                       10, 1, @procedure_name, @procedure_schema, @database_name, @procedure_schema_note, @procedure_permission_note) WITH NOWAIT;
        /* Skipped databases are listed as skipped in the results footer, not as processed */
        INSERT
            #requested_but_skipped_databases
        WITH
            (TABLOCK)
        (
            database_name,
            reason
        )
        SELECT
            database_name = @database_name,
            reason = 'Procedure not in Query Store'
        WHERE NOT EXISTS
        (
            SELECT
                1/0
            FROM #requested_but_skipped_databases AS rbs
            WHERE rbs.database_name = @database_name
        );

        FETCH NEXT
        FROM @database_cursor
        INTO @database_name;

        CONTINUE;
    END;

    IF
    (
        @procedure_exists = 0
    AND @get_all_databases = 0
    )
        BEGIN
            RAISERROR('The stored procedure %s in schema %s does not appear to have any entries in Query Store for database %s
Check that you spelled everything correctly and you''re in the right database%s%s',
                       10, 1, @procedure_name, @procedure_schema, @database_name, @procedure_schema_note, @procedure_permission_note) WITH NOWAIT;

        IF @get_all_databases = 0
        BEGIN
            IF @debug = 1
            BEGIN
                GOTO DEBUG;
            END;
            ELSE
            BEGIN
                RETURN;
            END;
        END;
    END;
END; /*End procedure existence checking*/

/*
Hints aren't in Query Store until 2022, so we can't do that on television
*/
IF
(
  (
       @only_queries_with_hints    = 1
    OR @only_queries_with_feedback = 1
    OR @only_queries_with_variants = 1
  )
  AND  @sql_2022_views = 0
)
BEGIN
    RAISERROR('Query Store hints, feedback, and variants are not available prior to SQL Server 2022', 10, 1) WITH NOWAIT;

    /*
    Instance-level condition: these views are missing for EVERY database on a
    pre-2022 instance, so halt in both single- and all-databases mode. The old
    IF @get_all_databases = 0 guard let all-databases mode fall through and
    return fully unfiltered results after only a level-10 warning.
    */
    IF @debug = 1
    BEGIN
        GOTO DEBUG;
    END;
    ELSE
    BEGIN
        RETURN;
    END;
END;

/*
Wait stats aren't in Query Store until 2017, so we can't do that on television
*/
IF
(
    @wait_filter IS NOT NULL
AND @new = 0
)
BEGIN
    RAISERROR('Query Store wait stats are not available prior to SQL Server 2017', 10, 1) WITH NOWAIT;

    /*
    Instance-level condition (@new is a per-instance version flag): wait stats
    are missing for EVERY database on a pre-2017 instance, so halt in both
    single- and all-databases mode rather than falling through in all-databases
    mode and ignoring the @wait_filter the caller asked for.
    */
    IF @debug = 1
    BEGIN
        GOTO DEBUG;
    END;
    ELSE
    BEGIN
        RETURN;
    END;
END;

/*
Make sure the wait filter is valid
*/
IF
(
    @new = 1
AND @wait_filter NOT IN
    (
        'cpu',
        'lock',
        'locks',
        'latch',
        'latches',
        'buffer latch',
        'buffer latches',
        'buffer io',
        'log',
        'log io',
        'network',
        'network io',
        'parallel',
        'parallelism',
        'memory'
    )
)
BEGIN
    RAISERROR('The wait category (%s) you chose is invalid', 10, 1, @wait_filter) WITH NOWAIT;

    /*
    An invalid wait category is invalid for every database, so halt in both
    single- and all-databases mode. Falling through in all-databases mode let
    the invalid value reach the ELSE-less routing CASE, which returned NULL,
    NULL'd the whole dynamic SQL, and silently produced zero rows.
    */
    IF @debug = 1
    BEGIN
        GOTO DEBUG;
    END;
    ELSE
    BEGIN
        RETURN;
    END;
END;

/*
These columns are only available in 2017+.
This is an instance-level check.
We do it before the database-level checks because the relevant DMVs may not exist on old versions.
@wait_filter has already been checked.
*/
IF
(
  (
      @sort_order IN (N'log', N'total log', N'tempdb', N'total tempdb')
   OR @sort_order_is_a_wait = 1
  )
  AND
  (
      @new = 0
  )
)
BEGIN
   RAISERROR('The sort order (%s) you chose is invalid in product version %i, reverting to sorting by cpu.', 10, 1, @sort_order, @product_version) WITH NOWAIT;

   SELECT
       @sort_order = N'cpu',
       @sort_order_is_a_wait = 0;

   DELETE
   FROM @ColumnDefinitions
   WHERE metric_type IN (N'wait_time', N'top_waits');

   UPDATE
       @ColumnDefinitions
   SET
       column_source = N'ROW_NUMBER() OVER (PARTITION BY qsrs.database_id, qsrs.plan_id ORDER BY qsrs.avg_cpu_time_ms DESC)'
   WHERE metric_type = N'n';
END;

/*
Wait stat capture can be enabled or disabled in settings.
This is a database-level check.
*/
IF
(
  @new = 1
)
BEGIN
    SELECT
        @current_table = 'checking query store waits are enabled',
        @sql = @isolation_level;

    IF @troubleshoot_performance = 1
    BEGIN

        EXECUTE sys.sp_executesql
            @troubleshoot_insert,
          N'@current_table nvarchar(100)',
            @current_table;

        SET STATISTICS XML ON;
    END;

    SELECT
        @sql += N'
SELECT
    @query_store_waits_enabled =
        CASE
            WHEN EXISTS
                 (
                     SELECT
                         1/0
                     FROM ' + @database_name_quoted + N'.sys.database_query_store_options AS dqso
                     WHERE dqso.wait_stats_capture_mode = 1
                 )
            THEN 1
            ELSE 0
        END
OPTION(RECOMPILE/*sp_QuickieStore own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    EXECUTE sys.sp_executesql
        @sql,
      N'@query_store_waits_enabled bit OUTPUT',
        @query_store_waits_enabled OUTPUT;

    IF @troubleshoot_performance = 1
    BEGIN
        SET STATISTICS XML OFF;

        EXECUTE sys.sp_executesql
            @troubleshoot_update,
          N'@current_table nvarchar(100)',
            @current_table;

        EXECUTE sys.sp_executesql
            @troubleshoot_info,
          N'@sql nvarchar(max),
            @current_table nvarchar(100)',
            @sql,
            @current_table;
    END;
END;

/*
To avoid mixing sort orders in the @get_all_databases = 1 case, we skip the
database if something wait related is requested on a database that does not capture waits.

There is an edge case.
If you have capturing wait stats disabled, your database can still hold wait stats.
This happens if you turned capturing off after having it on.
We make no attempt to handle this.
Instead, we assume that anyone with capturing wait stats turned off does not want to see them.
*/
IF
(
  (
      @wait_filter IS NOT NULL
   OR @sort_order_is_a_wait = 1
  )
  AND
  (
      @query_store_waits_enabled = 0
  )
)
BEGIN
    IF @get_all_databases = 1
    BEGIN
        RAISERROR('Query Store wait stats are not enabled for database %s, but you have requested them. We are skipping this database and continuing with any that remain.', 10, 1, @database_name_quoted) WITH NOWAIT;
        /* Skipped databases are listed as skipped in the results footer, not as processed */
        INSERT
            #requested_but_skipped_databases
        WITH
            (TABLOCK)
        (
            database_name,
            reason
        )
        SELECT
            database_name = @database_name,
            reason = 'Query Store wait stats not enabled'
        WHERE NOT EXISTS
        (
            SELECT
                1/0
            FROM #requested_but_skipped_databases AS rbs
            WHERE rbs.database_name = @database_name
        );

        FETCH NEXT
        FROM @database_cursor
        INTO @database_name;

        CONTINUE;
    END;
    ELSE
    BEGIN
        RAISERROR('Query Store wait stats are not enabled for database %s, but you have requested them. We are reverting to sorting by cpu without respect for any wait filters.', 10, 1, @database_name_quoted) WITH NOWAIT;

        SELECT
            @sort_order = N'cpu',
            @sort_order_is_a_wait = 0,
            @wait_filter = NULL;

        DELETE
        FROM @ColumnDefinitions
        WHERE metric_type IN (N'wait_time');

        UPDATE
            @ColumnDefinitions
        SET
            column_source = N'ROW_NUMBER() OVER (PARTITION BY qsrs.database_id, qsrs.plan_id ORDER BY qsrs.avg_cpu_time_ms DESC)'
        WHERE metric_type = N'n';
    END;
END;

/* There is no reason to show the top_waits column if we know it is NULL. */
IF
(
        @query_store_waits_enabled = 0
    AND @get_all_databases = 0
)
BEGIN
    DELETE
    FROM @ColumnDefinitions
    WHERE metric_type IN (N'top_waits');
END;

/*Check that the selected @timezone is valid*/
IF @timezone IS NOT NULL
BEGIN
    IF NOT EXISTS
       (
           SELECT
               1/0
           FROM sys.time_zone_info AS tzi
           WHERE tzi.name = @timezone
       )
       BEGIN
           RAISERROR('The time zone you chose (%s) is not valid. Please check sys.time_zone_info for a valid list.', 10, 1, @timezone) WITH NOWAIT;
           IF @debug = 1
           BEGIN
               GOTO DEBUG;
           END;
           ELSE
           BEGIN
               RETURN;
           END;
       END;
END;

/*
See if AGs are a thing so we can skip the checks for replica stuff
*/
IF @azure = 1
BEGIN
    SELECT
        @ags_present = 0;
END;
ELSE
BEGIN
    IF
    (
        SELECT
            CONVERT
            (
                sysname,
                SERVERPROPERTY('EngineEdition')
            )
    ) NOT IN (5, 8)
    BEGIN
        SELECT
            @ags_present =
                CASE
                    WHEN EXISTS
                         (
                             SELECT
                                 1/0
                             FROM sys.availability_groups AS ag
                         )
                    THEN 1
                    ELSE 0
                END
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
    END;
END;

/*
Find high impact queries: the vital few consuming
disproportionate resources across multiple dimensions.
Scores queries using PERCENT_RANK across 6 metrics,
then shows share-of-total for the 80/20 context.
*/
/*
Half of a surrogate pair (half an emoji) makes FOR XML fail with error 6841.
These patterns find one under a binary collation, where each half is one character:
a high half (D800 to DBFF) with no low half (DC00 to DFFF) after it,
or a low half with no high half before it.
The update below replaces them with ? in the query_sql_text of a temp table.
It rebuilds a text once, from the bytes of its characters in hex,
so the time does not grow with the number of halves.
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
        N'[' + CONVERT(nchar(1), 0x00DC) + N'-' + CONVERT(nchar(1), 0xFFDF) + N']%',
    @surrogate_repair_sql nvarchar(max);

SELECT
    @surrogate_repair_sql = N'
UPDATE
    r
SET
    r.query_sql_text =
        CONVERT(nvarchar(max), CONVERT(varbinary(max), x.hex, 2))
FROM {table} AS r
CROSS APPLY
(
    SELECT
        query_sql_text =
            r.query_sql_text COLLATE Latin1_General_BIN2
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
                    THEN ''3F00''
                    /* a low half with no high half before it */
                    WHEN u.this_unit BETWEEN 56320 AND 57343
                    AND  ISNULL(u.previous_unit, 0) NOT BETWEEN 55296 AND 56319
                    THEN ''3F00''
                    ELSE CONVERT(char(4), CONVERT(binary(2), SUBSTRING(t.query_sql_text, n.n, 1)), 2)
                END
            FROM
            (
                SELECT TOP (DATALENGTH(t.query_sql_text) / 2)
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
                    previous_unit = UNICODE(SUBSTRING(t.query_sql_text, n.n - 1, 1)),
                    this_unit = UNICODE(SUBSTRING(t.query_sql_text, n.n, 1)),
                    next_unit = UNICODE(SUBSTRING(t.query_sql_text, n.n + 1, 1))
            ) AS u
            ORDER BY
                n.n
            FOR
                XML
                PATH(''''),
                TYPE
        ).value(''.'', ''varchar(max)'')
) AS x
WHERE CASE
          WHEN PATINDEX(@surrogate_any, t.query_sql_text) = 0
          THEN 0
          WHEN PATINDEX(@surrogate_high_unpaired, t.query_sql_text) > 0
          OR   PATINDEX(@surrogate_low_unpaired, t.query_sql_text) > 0
          OR   PATINDEX(@surrogate_high_at_end, t.query_sql_text) > 0
          OR   PATINDEX(@surrogate_low_at_start, t.query_sql_text) > 0
          THEN 1
          ELSE 0
      END = 1
OPTION(RECOMPILE/*sp_QuickieStore own statement*/);';

/*
This matches the maintenance patterns directly, under a binary
collation on upper-cased text, the same way the text search does.
Nine NOT LIKEs on every query text under the column's linguistic
collation took most of the run time of a default run on a big
Query Store.

The patterns that only look at the start of the text test the
first 40 characters, which is not a max type. Every LIKE against
the upper-cased nvarchar(max) text costs about as much as the
upper-casing itself, so only the two patterns that can match past
the start of the text look at all of it.

The procedure's own statements are left out here too: they carry a comment
in their OPTION clause, which Query Store keeps in the text, and those
without one belong to the procedure when it is in this database.

Normal mode, @find_high_impact and @find_parameter_sensitive all run this text.
*/
DECLARE
    @maintenance_plans_sql nvarchar(max);

SELECT
    @maintenance_plans_sql = N'
SELECT DISTINCT
   qsp.plan_id
FROM ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
JOIN ' + @database_name_quoted + N'.sys.query_store_query AS qsq
  ON qsq.query_id = qsp.query_id
/*
The text patterns are matched in here so that each text is tested once,
before the join, and not once for each of its plans.
*/
LEFT JOIN
(
    SELECT
        qsqt.query_text_id
    FROM ' + @database_name_quoted + N'.sys.query_store_query_text AS qsqt
    CROSS APPLY
    (
        SELECT
            query_sql_text_start =
                UPPER(CONVERT(nvarchar(40), qsqt.query_sql_text)) COLLATE Latin1_General_100_BIN2
    ) AS u
    WHERE u.query_sql_text_start LIKE N''ALTER INDEX%''
    OR    u.query_sql_text_start LIKE N''ALTER TABLE%''
    OR    u.query_sql_text_start LIKE N''CREATE STATISTICS%''
    OR    u.query_sql_text_start LIKE N''UPDATE STATISTICS[^A-Z0-9_@#$]%''
    OR    u.query_sql_text_start LIKE N''DBCC%''
    OR    u.query_sql_text_start LIKE N''(@[_]MSPARAM%''
    /* The internal query of DBCC CHECKCONSTRAINTS */
    OR    u.query_sql_text_start LIKE N''(@PRIV[_]CC[_]%''
    OR    u.query_sql_text_start LIKE N''(DUMMY INT)%''
    OR    u.query_sql_text_start LIKE N''WAITFOR%''
    OR
    (
          u.query_sql_text_start LIKE N''CREATE%''
      AND UPPER(qsqt.query_sql_text) COLLATE Latin1_General_100_BIN2 LIKE N''CREATE%INDEX%''
    )
    /* The statistics part of an index build has a parameter list in front of CREATE */
    OR
    (
          u.query_sql_text_start LIKE N''(@SAMPLEPERCENT %''
      AND UPPER(qsqt.query_sql_text) COLLATE Latin1_General_100_BIN2 LIKE N''(@SAMPLEPERCENT %)CREATE%INDEX%''
    )
    OR    UPPER(qsqt.query_sql_text) COLLATE Latin1_General_100_BIN2 LIKE N''%SELECT STATMAN[^A-Z0-9_@#$]%''
    OR    CHARINDEX(N''/*sp_QuickieStore own statement*/'', qsqt.query_sql_text COLLATE Latin1_General_100_BIN2) > 0
) AS maintenance_texts
  ON maintenance_texts.query_text_id = qsq.query_text_id
WHERE qsp.is_online_index_plan = 1
OR    maintenance_texts.query_text_id IS NOT NULL
OR    EXISTS
      (
          SELECT
              1/0
          FROM ' + @database_name_quoted + N'.sys.objects AS o
          WHERE o.object_id = qsq.object_id
          AND   o.name = N''sp_QuickieStore''
      )
OPTION(RECOMPILE/*sp_QuickieStore own statement*/);' + @nc10;

/*
The two takeover modes never reach the maintenance filter below, so
list the maintenance plans for them here, with the same text.
*/
IF  @include_maintenance = 0
AND
(
     @find_high_impact = 1
  OR @find_parameter_sensitive = 1
)
BEGIN
    SELECT
        @current_table = 'inserting #maintenance_plans',
        @sql = @isolation_level;

    IF @troubleshoot_performance = 1
    BEGIN
        EXECUTE sys.sp_executesql
            @troubleshoot_insert,
          N'@current_table nvarchar(100)',
            @current_table;

        SET STATISTICS XML ON;
    END;

    SELECT
        @sql += @maintenance_plans_sql;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    INSERT
        #maintenance_plans
    WITH
        (TABLOCK)
    (
        plan_id
    )
    EXECUTE sys.sp_executesql
        @sql;

    /*From inside the database, the first run cannot list its own plan*/
    IF DB_ID() = @database_id
    BEGIN
        TRUNCATE TABLE
            #maintenance_plans;

        INSERT
            #maintenance_plans
        WITH
            (TABLOCK)
        (
            plan_id
        )
        EXECUTE sys.sp_executesql
            @sql;
    END;

    IF @troubleshoot_performance = 1
    BEGIN
        SET STATISTICS XML OFF;

        EXECUTE sys.sp_executesql
            @troubleshoot_update,
          N'@current_table nvarchar(100)',
            @current_table;

        EXECUTE sys.sp_executesql
            @troubleshoot_info,
          N'@sql nvarchar(max),
            @current_table nvarchar(100)',
            @sql,
            @current_table;
    END;
END;

IF @find_high_impact = 1
BEGIN
    /*Create temp tables for high impact analysis*/
    CREATE TABLE
        #hi_plan_stats
    (
        plan_id bigint NOT NULL
            PRIMARY KEY CLUSTERED,
        total_executions bigint NOT NULL,
        total_cpu_ms decimal(38, 6) NOT NULL,
        min_cpu_ms decimal(38, 6) NULL,
        max_cpu_ms decimal(38, 6) NULL,
        total_duration_ms decimal(38, 6) NOT NULL,
        min_duration_ms decimal(38, 6) NULL,
        max_duration_ms decimal(38, 6) NULL,
        total_physical_reads_mb decimal(38, 6) NOT NULL,
        min_physical_reads_mb decimal(38, 6) NULL,
        max_physical_reads_mb decimal(38, 6) NULL,
        total_writes_mb decimal(38, 6) NOT NULL,
        min_writes_mb decimal(38, 6) NULL,
        max_writes_mb decimal(38, 6) NULL,
        total_memory_mb decimal(38, 6) NOT NULL,
        min_memory_mb decimal(38, 6) NULL,
        max_memory_mb decimal(38, 6) NULL,
        max_dop bigint NULL,
        total_dop decimal(38, 6) NULL, /* avg_dop times executions, for the weighted average */
        total_tempdb_mb decimal(38, 6) NOT NULL DEFAULT (0),
        total_rows bigint NOT NULL DEFAULT (0)
    );

    CREATE TABLE
        #hi_query_stats
    (
        query_hash binary(8) NOT NULL
            PRIMARY KEY CLUSTERED,
        query_count bigint NOT NULL,
        plan_count bigint NOT NULL,
        plan_hash_count bigint NOT NULL,
        total_executions bigint NOT NULL,
        total_cpu_ms decimal(38, 6) NOT NULL,
        avg_cpu_ms decimal(38, 6) NULL,
        min_cpu_ms decimal(38, 6) NULL,
        max_cpu_ms decimal(38, 6) NULL,
        total_duration_ms decimal(38, 6) NOT NULL,
        avg_duration_ms decimal(38, 6) NULL,
        min_duration_ms decimal(38, 6) NULL,
        max_duration_ms decimal(38, 6) NULL,
        total_physical_reads_mb decimal(38, 6) NOT NULL,
        avg_physical_reads_mb decimal(38, 6) NULL,
        min_physical_reads_mb decimal(38, 6) NULL,
        max_physical_reads_mb decimal(38, 6) NULL,
        total_writes_mb decimal(38, 6) NOT NULL,
        avg_writes_mb decimal(38, 6) NULL,
        min_writes_mb decimal(38, 6) NULL,
        max_writes_mb decimal(38, 6) NULL,
        total_memory_mb decimal(38, 6) NOT NULL,
        avg_memory_mb decimal(38, 6) NULL,
        min_memory_mb decimal(38, 6) NULL,
        max_memory_mb decimal(38, 6) NULL,
        max_dop bigint NULL,
        avg_dop decimal(38, 6) NULL,
        total_tempdb_mb decimal(38, 6) NOT NULL DEFAULT (0),
        avg_tempdb_mb decimal(38, 6) NULL,
        total_rows bigint NOT NULL DEFAULT (0),
        avg_rows decimal(38, 6) NULL /* decimal, like every sibling average; bigint here integer-divided total_rows/total_executions and truncated (3/4 -> 0) */
    );

    CREATE TABLE
        #hi_interesting
    (
        query_hash binary(8) NOT NULL
            PRIMARY KEY CLUSTERED
    );

    CREATE TABLE
        #hi_representative_text
    (
        query_hash binary(8) NOT NULL
            PRIMARY KEY CLUSTERED,
        query_sql_text nvarchar(max) NULL,
        rn bigint NOT NULL
    );

    CREATE TABLE
        #hi_time_buckets
    (
        query_hash binary(8) NOT NULL,
        time_bucket nvarchar(20) NOT NULL,
        executions bigint NOT NULL
    );

    CREATE TABLE
        #hi_primary_window
    (
        query_hash binary(8) NOT NULL
            PRIMARY KEY CLUSTERED,
        primary_window nvarchar(60) NULL
    );

    CREATE TABLE
        #hi_query_waits
    (
        query_hash binary(8) NOT NULL
            PRIMARY KEY CLUSTERED,
        top_waits nvarchar(max) NULL
    );

    CREATE TABLE
        #hi_wait_staging
    (
        query_hash binary(8) NOT NULL,
        wait_category_desc nvarchar(60) NOT NULL,
        total_wait_ms decimal(38, 6) NOT NULL,
        rn bigint NOT NULL,
        PRIMARY KEY CLUSTERED
            (query_hash, rn)
    );

    CREATE TABLE
        #hi_query_identifiers
    (
        query_hash binary(8) NOT NULL
            PRIMARY KEY CLUSTERED,
        query_id_list nvarchar(max) NULL,
        plan_id_list nvarchar(max) NULL,
        object_name nvarchar(500) NULL
    );

    CREATE TABLE
        #hi_id_staging_queries
    (
        query_hash binary(8) NOT NULL,
        query_id bigint NOT NULL,
        query_text_id bigint NOT NULL,
        PRIMARY KEY CLUSTERED
            (query_hash, query_id)
    );

    CREATE TABLE
        #hi_id_staging_plans
    (
        query_hash binary(8) NOT NULL,
        plan_id bigint NOT NULL,
        last_execution_time datetimeoffset(7) NULL,
        PRIMARY KEY CLUSTERED
            (query_hash, plan_id)
    );

    CREATE TABLE
        #hi_id_staging_objects
    (
        query_hash binary(8) NOT NULL,
        object_id integer NOT NULL,
        PRIMARY KEY CLUSTERED
            (query_hash, object_id)
    );

    CREATE TABLE
        #hi_plans
    (
        query_hash binary(8) NOT NULL
            PRIMARY KEY CLUSTERED,
        query_plan nvarchar(max) NULL
    );

    CREATE TABLE
        #hi_output
    (
        primary_window nvarchar(60) NULL,
        object_name nvarchar(500) NULL,
        query_sql_text nvarchar(max) NULL,
        top_waits nvarchar(max) NULL,
        query_hash binary(8) NOT NULL
            PRIMARY KEY CLUSTERED,
        query_count bigint NOT NULL,
        plan_count bigint NOT NULL,
        query_id_list nvarchar(max) NULL,
        plan_id_list nvarchar(max) NULL,
        impact_score decimal(4, 2) NULL,
        high_signals nvarchar(4000) NULL,
        total_executions bigint NOT NULL,
        cpu_share decimal(5, 1) NULL,
        duration_share decimal(5, 1) NULL,
        physical_reads_share decimal(5, 1) NULL,
        writes_share decimal(5, 1) NULL,
        memory_share decimal(5, 1) NULL,
        executions_share decimal(5, 1) NULL,
        tempdb_share decimal(5, 1) NULL,
        rows_share decimal(5, 1) NULL,
        diagnostics nvarchar(4000) NULL,
        volatile_metrics nvarchar(4000) NULL,
        resource_metrics xml NULL,
        total_cpu_ms decimal(38, 6) NULL,
        total_duration_ms decimal(38, 6) NULL,
        total_physical_reads_mb decimal(38, 6) NULL,
        total_writes_mb decimal(38, 6) NULL,
        total_memory_mb decimal(38, 6) NULL,
        total_tempdb_mb decimal(38, 6) NULL,
        total_rows bigint NULL,
        max_dop bigint NULL
    );

    CREATE TABLE
        #hi_eligible
    (
        query_hash binary(8) NOT NULL
            PRIMARY KEY CLUSTERED
    );

    /*
    The query-hash include and ignore lists apply in this mode (results
    are query_hash-grained, so the plan-hash lists do not). They are
    parsed locally with the same splitter (the main filter-processing
    section is never reached from here: this mode returns at the end of
    its block). The lists gate which hashes are ELIGIBLE for the top-N
    picks in step 2 — before the TOP, so a filtered-out hash does not
    consume a slot. Shares and percentiles in step 3 are still computed
    over the full workload on purpose: ignoring a query must not change
    what percent of the server another query consumed.
    */
    IF
    (
       @include_query_hashes IS NOT NULL
    OR @ignore_query_hashes  IS NOT NULL
    )
    BEGIN
        SELECT
            @include_query_hashes =
                REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                LTRIM(RTRIM(@include_query_hashes)),
                CHAR(10), N' '), CHAR(13), N' '),
                NCHAR(10), N' '), NCHAR(13), N' '),
                NCHAR(9), N' '),
            @ignore_query_hashes =
                REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                LTRIM(RTRIM(@ignore_query_hashes)),
                CHAR(10), N' '), CHAR(13), N' '),
                NCHAR(10), N' '), NCHAR(13), N' '),
                NCHAR(9), N' ');

        IF @include_query_hashes IS NOT NULL
        BEGIN
            INSERT
                #include_query_hashes WITH (TABLOCK)
            (
                query_hash_s
            )
            EXECUTE sys.sp_executesql
                @string_split_strings,
              N'@ids nvarchar(4000)',
                @include_query_hashes;
        END;

        IF @ignore_query_hashes IS NOT NULL
        BEGIN
            INSERT
                #ignore_query_hashes WITH (TABLOCK)
            (
                query_hash_s
            )
            EXECUTE sys.sp_executesql
                @string_split_strings,
              N'@ids nvarchar(4000)',
                @ignore_query_hashes;
        END;
    END;

    /*Step 1a: Stage interval IDs for the time window*/
    CREATE TABLE
        #hi_intervals
    (
        runtime_stats_interval_id bigint NOT NULL
        PRIMARY KEY CLUSTERED
    );

    SELECT
        @current_table = 'inserting #hi_intervals',
        @sql = @isolation_level;

    IF @troubleshoot_performance = 1
    BEGIN
        EXECUTE sys.sp_executesql
            @troubleshoot_insert,
          N'@current_table nvarchar(100)',
            @current_table;

        SET STATISTICS XML ON;
    END;

    SELECT
        @sql += N'
SELECT
    qsrsi.runtime_stats_interval_id
FROM ' + @database_name_quoted + N'.sys.query_store_runtime_stats_interval AS qsrsi
WHERE qsrsi.end_time   >  @start_date
AND   qsrsi.start_time <  @end_date
OPTION(RECOMPILE/*sp_QuickieStore own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    INSERT
        #hi_intervals WITH (TABLOCK)
    (
        runtime_stats_interval_id
    )
    EXECUTE sys.sp_executesql
        @sql,
      N'@start_date datetimeoffset(7),
        @end_date datetimeoffset(7)',
        @start_date,
        @end_date;

    IF @troubleshoot_performance = 1
    BEGIN
        SET STATISTICS XML OFF;

        EXECUTE sys.sp_executesql
            @troubleshoot_update,
          N'@current_table nvarchar(100)',
            @current_table;

        EXECUTE sys.sp_executesql
            @troubleshoot_info,
          N'@sql nvarchar(max),
            @current_table nvarchar(100)',
            @sql,
            @current_table;
    END;

    /*Step 1b: Aggregate runtime stats to plan_id level using staged intervals*/
    SELECT
        @current_table = 'inserting #hi_plan_stats',
        @sql = @isolation_level;

    IF @troubleshoot_performance = 1
    BEGIN
        EXECUTE sys.sp_executesql
            @troubleshoot_insert,
          N'@current_table nvarchar(100)',
            @current_table;

        SET STATISTICS XML ON;
    END;

    SELECT
        @sql += N'
SELECT
    qsrs.plan_id,
    total_executions =
        SUM(qsrs.count_executions),
    total_cpu_ms =
        SUM(qsrs.avg_cpu_time / 1000.0 * qsrs.count_executions),
    min_cpu_ms =
        MIN(qsrs.min_cpu_time / 1000.0),
    max_cpu_ms =
        MAX(qsrs.max_cpu_time / 1000.0),
    total_duration_ms =
        SUM(qsrs.avg_duration / 1000.0 * qsrs.count_executions),
    min_duration_ms =
        MIN(qsrs.min_duration / 1000.0),
    max_duration_ms =
        MAX(qsrs.max_duration / 1000.0),
    total_physical_reads_mb =
        SUM(qsrs.avg_physical_io_reads * 8.0 / 1024.0 * qsrs.count_executions),
    min_physical_reads_mb =
        MIN(qsrs.min_physical_io_reads * 8.0 / 1024.0),
    max_physical_reads_mb =
        MAX(qsrs.max_physical_io_reads * 8.0 / 1024.0),
    total_writes_mb =
        SUM(qsrs.avg_logical_io_writes * 8.0 / 1024.0 * qsrs.count_executions),
    min_writes_mb =
        MIN(qsrs.min_logical_io_writes * 8.0 / 1024.0),
    max_writes_mb =
        MAX(qsrs.max_logical_io_writes * 8.0 / 1024.0),
    total_memory_mb =
        SUM(qsrs.avg_query_max_used_memory * 8.0 / 1024.0 * qsrs.count_executions),
    min_memory_mb =
        MIN(qsrs.min_query_max_used_memory * 8.0 / 1024.0),
    max_memory_mb =
        MAX(qsrs.max_query_max_used_memory * 8.0 / 1024.0),
    max_dop =
        MAX(qsrs.max_dop),
    total_dop =
        SUM(qsrs.avg_dop * qsrs.count_executions),' +
    CASE
        WHEN @new = 1
        THEN N'
    total_tempdb_mb =
        SUM(qsrs.avg_tempdb_space_used * 8.0 / 1024.0 * qsrs.count_executions),'
        ELSE N'
    total_tempdb_mb =
        CONVERT(decimal(38, 6), 0),'
    END + N'
    total_rows =
        SUM(CONVERT(bigint, ROUND(qsrs.avg_rowcount * qsrs.count_executions, 0)))
FROM ' + @database_name_quoted + N'.sys.query_store_runtime_stats AS qsrs
WHERE EXISTS
(
    SELECT
        1/0
    FROM #hi_intervals AS hi
    WHERE hi.runtime_stats_interval_id = qsrs.runtime_stats_interval_id
)
AND NOT EXISTS
(
    SELECT
        1/0
    FROM #maintenance_plans AS mp
    WHERE mp.plan_id = qsrs.plan_id
)
GROUP BY
    qsrs.plan_id
HAVING
    SUM(qsrs.count_executions) > 0
OPTION(RECOMPILE, HASH JOIN/*sp_QuickieStore own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    INSERT
        #hi_plan_stats WITH (TABLOCK)
    (
        plan_id,
        total_executions,
        total_cpu_ms,
        min_cpu_ms,
        max_cpu_ms,
        total_duration_ms,
        min_duration_ms,
        max_duration_ms,
        total_physical_reads_mb,
        min_physical_reads_mb,
        max_physical_reads_mb,
        total_writes_mb,
        min_writes_mb,
        max_writes_mb,
        total_memory_mb,
        min_memory_mb,
        max_memory_mb,
        max_dop,
        total_dop,
        total_tempdb_mb,
        total_rows
    )
    EXECUTE sys.sp_executesql
        @sql;

    IF @troubleshoot_performance = 1
    BEGIN
        SET STATISTICS XML OFF;

        EXECUTE sys.sp_executesql
            @troubleshoot_update,
          N'@current_table nvarchar(100)',
            @current_table;

        EXECUTE sys.sp_executesql
            @troubleshoot_info,
          N'@sql nvarchar(max),
            @current_table nvarchar(100)',
            @sql,
            @current_table;
    END;

    /*Step 1b: Roll up to query_hash level (qsp + qsq against pre-aggregated temp table)*/
    SELECT
        @current_table = 'inserting #hi_query_stats',
        @sql = @isolation_level;

    IF @troubleshoot_performance = 1
    BEGIN
        EXECUTE sys.sp_executesql
            @troubleshoot_insert,
          N'@current_table nvarchar(100)',
            @current_table;

        SET STATISTICS XML ON;
    END;

    SELECT
        @sql += N'
SELECT
    qsq.query_hash,
    query_count =
        COUNT(DISTINCT qsp.query_id),
    plan_count =
        COUNT(DISTINCT ps.plan_id),
    plan_hash_count =
        COUNT(DISTINCT qsp.query_plan_hash),
    total_executions =
        SUM(ps.total_executions),
    total_cpu_ms =
        SUM(ps.total_cpu_ms),
    avg_cpu_ms =
        SUM(ps.total_cpu_ms) /
        NULLIF(SUM(ps.total_executions), 0),
    min_cpu_ms =
        MIN(ps.min_cpu_ms),
    max_cpu_ms =
        MAX(ps.max_cpu_ms),
    total_duration_ms =
        SUM(ps.total_duration_ms),
    avg_duration_ms =
        SUM(ps.total_duration_ms) /
        NULLIF(SUM(ps.total_executions), 0),
    min_duration_ms =
        MIN(ps.min_duration_ms),
    max_duration_ms =
        MAX(ps.max_duration_ms),
    total_physical_reads_mb =
        SUM(ps.total_physical_reads_mb),
    avg_physical_reads_mb =
        SUM(ps.total_physical_reads_mb) /
        NULLIF(SUM(ps.total_executions), 0),
    min_physical_reads_mb =
        MIN(ps.min_physical_reads_mb),
    max_physical_reads_mb =
        MAX(ps.max_physical_reads_mb),
    total_writes_mb =
        SUM(ps.total_writes_mb),
    avg_writes_mb =
        SUM(ps.total_writes_mb) /
        NULLIF(SUM(ps.total_executions), 0),
    min_writes_mb =
        MIN(ps.min_writes_mb),
    max_writes_mb =
        MAX(ps.max_writes_mb),
    total_memory_mb =
        SUM(ps.total_memory_mb),
    avg_memory_mb =
        SUM(ps.total_memory_mb) /
        NULLIF(SUM(ps.total_executions), 0),
    min_memory_mb =
        MIN(ps.min_memory_mb),
    max_memory_mb =
        MAX(ps.max_memory_mb),
    max_dop =
        MAX(ps.max_dop),
    avg_dop =
        SUM(ps.total_dop) /
        NULLIF(SUM(ps.total_executions), 0),
    total_tempdb_mb =
        SUM(ps.total_tempdb_mb),
    avg_tempdb_mb =
        SUM(ps.total_tempdb_mb) /
        NULLIF(SUM(ps.total_executions), 0),
    total_rows =
        SUM(ps.total_rows),
    avg_rows =
        CONVERT(decimal(38, 6), SUM(ps.total_rows)) /
        NULLIF(SUM(ps.total_executions), 0)
FROM #hi_plan_stats AS ps
JOIN ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
    ON qsp.plan_id = ps.plan_id
JOIN ' + @database_name_quoted + N'.sys.query_store_query AS qsq
    ON qsq.query_id = qsp.query_id
GROUP BY
    qsq.query_hash
OPTION(RECOMPILE/*sp_QuickieStore own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    INSERT
        #hi_query_stats WITH (TABLOCK)
    (
        query_hash,
        query_count,
        plan_count,
        plan_hash_count,
        total_executions,
        total_cpu_ms,
        avg_cpu_ms,
        min_cpu_ms,
        max_cpu_ms,
        total_duration_ms,
        avg_duration_ms,
        min_duration_ms,
        max_duration_ms,
        total_physical_reads_mb,
        avg_physical_reads_mb,
        min_physical_reads_mb,
        max_physical_reads_mb,
        total_writes_mb,
        avg_writes_mb,
        min_writes_mb,
        max_writes_mb,
        total_memory_mb,
        avg_memory_mb,
        min_memory_mb,
        max_memory_mb,
        max_dop,
        avg_dop,
        total_tempdb_mb,
        avg_tempdb_mb,
        total_rows,
        avg_rows
    )
    EXECUTE sys.sp_executesql
        @sql;

    IF @troubleshoot_performance = 1
    BEGIN
        SET STATISTICS XML OFF;

        EXECUTE sys.sp_executesql
            @troubleshoot_update,
          N'@current_table nvarchar(100)',
            @current_table;

        EXECUTE sys.sp_executesql
            @troubleshoot_info,
          N'@sql nvarchar(max),
            @current_table nvarchar(100)',
            @sql,
            @current_table;
    END;

    /*
    Stage the hashes eligible for the top-N picks. With no lists set this
    is every hash; the include/ignore lists narrow it here, before the
    TOP picks, so a filtered-out hash never consumes a slot.
    */
    INSERT
        #hi_eligible WITH (TABLOCK)
    (
        query_hash
    )
    SELECT
        qs.query_hash
    FROM #hi_query_stats AS qs
    WHERE
    (
        NOT EXISTS
        (
            SELECT
                1/0
            FROM #include_query_hashes AS iqh
        )
     OR EXISTS
        (
            SELECT
                1/0
            FROM #include_query_hashes AS iqh
            WHERE iqh.query_hash = qs.query_hash
        )
    )
    AND NOT EXISTS
    (
        SELECT
            1/0
        FROM #ignore_query_hashes AS igh
        WHERE igh.query_hash = qs.query_hash
    );

    /*
    Step 2: Top N per metric (static SQL, temp tables only).
    query_hash breaks ties, so a rerun picks the same hashes at the cut.
    */
    INSERT
        #hi_interesting WITH (TABLOCK)
    (
        query_hash
    )
    SELECT
        qs.query_hash
    FROM
    (
        SELECT TOP (@top)
            qs.query_hash
        FROM #hi_query_stats AS qs
        WHERE EXISTS
        (
            SELECT
                1/0
            FROM #hi_eligible AS e
            WHERE e.query_hash = qs.query_hash
        )
        ORDER BY qs.total_cpu_ms DESC, qs.query_hash

        UNION

        SELECT TOP (@top)
            qs.query_hash
        FROM #hi_query_stats AS qs
        WHERE EXISTS
        (
            SELECT
                1/0
            FROM #hi_eligible AS e
            WHERE e.query_hash = qs.query_hash
        )
        ORDER BY qs.total_duration_ms DESC, qs.query_hash

        UNION

        SELECT TOP (@top)
            qs.query_hash
        FROM #hi_query_stats AS qs
        WHERE EXISTS
        (
            SELECT
                1/0
            FROM #hi_eligible AS e
            WHERE e.query_hash = qs.query_hash
        )
        ORDER BY qs.total_physical_reads_mb DESC, qs.query_hash

        UNION

        SELECT TOP (@top)
            qs.query_hash
        FROM #hi_query_stats AS qs
        WHERE qs.total_writes_mb > 0
        AND   EXISTS
        (
            SELECT
                1/0
            FROM #hi_eligible AS e
            WHERE e.query_hash = qs.query_hash
        )
        ORDER BY qs.total_writes_mb DESC, qs.query_hash

        UNION

        SELECT TOP (@top)
            qs.query_hash
        FROM #hi_query_stats AS qs
        WHERE EXISTS
        (
            SELECT
                1/0
            FROM #hi_eligible AS e
            WHERE e.query_hash = qs.query_hash
        )
        ORDER BY qs.total_memory_mb DESC, qs.query_hash

        UNION

        SELECT TOP (@top)
            qs.query_hash
        FROM #hi_query_stats AS qs
        WHERE EXISTS
        (
            SELECT
                1/0
            FROM #hi_eligible AS e
            WHERE e.query_hash = qs.query_hash
        )
        ORDER BY qs.total_executions DESC, qs.query_hash

        UNION

        SELECT TOP (@top)
            qs.query_hash
        FROM #hi_query_stats AS qs
        WHERE qs.total_tempdb_mb > 0
        AND   EXISTS
        (
            SELECT
                1/0
            FROM #hi_eligible AS e
            WHERE e.query_hash = qs.query_hash
        )
        ORDER BY qs.total_tempdb_mb DESC, qs.query_hash

        UNION

        SELECT TOP (@top)
            qs.query_hash
        FROM #hi_query_stats AS qs
        WHERE qs.total_rows > 0
        AND   EXISTS
        (
            SELECT
                1/0
            FROM #hi_eligible AS e
            WHERE e.query_hash = qs.query_hash
        )
        ORDER BY qs.total_rows DESC, qs.query_hash
    ) AS qs;

    /*
    Step 3: Score with PERCENT_RANK (static SQL, SELECT INTO)
    A metric with a total of 0 (tempdb before SQL Server 2017, for one)
    gets a NULL percentile, so it does not count in the score.
    */
    SELECT
        qs.*,
        cpu_pctl =
            CASE WHEN qs.total_cpu_ms >=
                      NULLIF(SUM(qs.total_cpu_ms) OVER (), 0) * 0.001
                 THEN PERCENT_RANK() OVER (ORDER BY qs.total_cpu_ms)
            END,
        duration_pctl =
            CASE WHEN qs.total_duration_ms >=
                      NULLIF(SUM(qs.total_duration_ms) OVER (), 0) * 0.001
                 THEN PERCENT_RANK() OVER (ORDER BY qs.total_duration_ms)
            END,
        reads_pctl =
            CASE WHEN qs.total_physical_reads_mb >=
                      NULLIF(SUM(qs.total_physical_reads_mb) OVER (), 0) * 0.001
                 THEN PERCENT_RANK() OVER (ORDER BY qs.total_physical_reads_mb)
            END,
        writes_pctl =
            CASE WHEN qs.total_writes_mb >=
                      NULLIF(SUM(qs.total_writes_mb) OVER (), 0) * 0.001
                 THEN PERCENT_RANK() OVER (ORDER BY qs.total_writes_mb)
            END,
        memory_pctl =
            CASE WHEN qs.total_memory_mb >=
                      NULLIF(SUM(qs.total_memory_mb) OVER (), 0) * 0.001
                 THEN PERCENT_RANK() OVER (ORDER BY qs.total_memory_mb)
            END,
        executions_pctl =
            CASE WHEN qs.total_executions >=
                      NULLIF(SUM(CONVERT(float, qs.total_executions)) OVER (), 0) * 0.001
                 THEN PERCENT_RANK() OVER (ORDER BY qs.total_executions)
            END,
        tempdb_pctl =
            CASE WHEN qs.total_tempdb_mb >=
                      NULLIF(SUM(qs.total_tempdb_mb) OVER (), 0) * 0.001
                 THEN PERCENT_RANK() OVER (ORDER BY qs.total_tempdb_mb)
            END,
        rows_pctl =
            CASE WHEN qs.total_rows >=
                      NULLIF(SUM(CONVERT(float, qs.total_rows)) OVER (), 0) * 0.001
                 THEN PERCENT_RANK() OVER (ORDER BY qs.total_rows)
            END,
        cpu_share =
            CONVERT(decimal(5, 1), 100.0 * qs.total_cpu_ms /
            NULLIF(SUM(qs.total_cpu_ms) OVER (), 0)),
        duration_share =
            CONVERT(decimal(5, 1), 100.0 * qs.total_duration_ms /
            NULLIF(SUM(qs.total_duration_ms) OVER (), 0)),
        reads_share =
            CONVERT(decimal(5, 1), 100.0 * qs.total_physical_reads_mb /
            NULLIF(SUM(qs.total_physical_reads_mb) OVER (), 0)),
        writes_share =
            CONVERT(decimal(5, 1), 100.0 * qs.total_writes_mb /
            NULLIF(SUM(qs.total_writes_mb) OVER (), 0)),
        memory_share =
            CONVERT(decimal(5, 1), 100.0 * qs.total_memory_mb /
            NULLIF(SUM(qs.total_memory_mb) OVER (), 0)),
        executions_share =
            CONVERT
            (
                decimal(5, 1),
                100.0 * qs.total_executions /
                NULLIF(SUM(CONVERT(float, qs.total_executions)) OVER (), 0)
            ),
        tempdb_share =
            CONVERT(decimal(5, 1), 100.0 * qs.total_tempdb_mb /
            NULLIF(SUM(qs.total_tempdb_mb) OVER (), 0)),
        rows_share =
            CONVERT
            (
                decimal(5, 1),
                100.0 * qs.total_rows /
                NULLIF(SUM(CONVERT(float, qs.total_rows)) OVER (), 0)
            ),
        /*10% of a total counts only when the query's own total is worth a look*/
        has_large_share =
            CASE
                WHEN (qs.total_cpu_ms >= 1000 AND qs.total_cpu_ms >= NULLIF(SUM(qs.total_cpu_ms) OVER (), 0) * 0.10)
                  OR (qs.total_duration_ms >= 1000 AND qs.total_duration_ms >= NULLIF(SUM(qs.total_duration_ms) OVER (), 0) * 0.10)
                  OR (qs.total_physical_reads_mb >= 100 AND qs.total_physical_reads_mb >= NULLIF(SUM(qs.total_physical_reads_mb) OVER (), 0) * 0.10)
                  OR (qs.total_writes_mb >= 100 AND qs.total_writes_mb >= NULLIF(SUM(qs.total_writes_mb) OVER (), 0) * 0.10)
                  OR (qs.total_memory_mb >= 100 AND qs.total_memory_mb >= NULLIF(SUM(qs.total_memory_mb) OVER (), 0) * 0.10)
                  OR (qs.total_executions >= 1000 AND qs.total_executions >= NULLIF(SUM(CONVERT(float, qs.total_executions)) OVER (), 0) * 0.10)
                  OR (qs.total_tempdb_mb >= 100 AND qs.total_tempdb_mb >= NULLIF(SUM(qs.total_tempdb_mb) OVER (), 0) * 0.10)
                  OR (qs.total_rows >= 100000 AND qs.total_rows >= NULLIF(SUM(CONVERT(float, qs.total_rows)) OVER (), 0) * 0.10)
                THEN 1
                ELSE 0
            END
    INTO #hi_scored
    FROM #hi_query_stats AS qs;

    /*Step 3b: Stage query_ids for interesting hashes (reused by text, time bucketing, and identifiers)*/
    SELECT
        @current_table = 'inserting #hi_id_staging_queries',
        @sql = @isolation_level;

    IF @troubleshoot_performance = 1
    BEGIN
        EXECUTE sys.sp_executesql
            @troubleshoot_insert,
          N'@current_table nvarchar(100)',
            @current_table;

        SET STATISTICS XML ON;
    END;

    SELECT
        @sql += N'
SELECT DISTINCT
    qsq.query_hash,
    qsq.query_id,
    qsq.query_text_id
FROM ' + @database_name_quoted + N'.sys.query_store_query AS qsq
JOIN #hi_interesting AS i
    ON qsq.query_hash = i.query_hash
OPTION(RECOMPILE/*sp_QuickieStore own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    INSERT
        #hi_id_staging_queries WITH (TABLOCK)
    (
        query_hash,
        query_id,
        query_text_id
    )
    EXECUTE sys.sp_executesql
        @sql;

    IF @troubleshoot_performance = 1
    BEGIN
        SET STATISTICS XML OFF;

        EXECUTE sys.sp_executesql
            @troubleshoot_update,
          N'@current_table nvarchar(100)',
            @current_table;

        EXECUTE sys.sp_executesql
            @troubleshoot_info,
          N'@sql nvarchar(max),
            @current_table nvarchar(100)',
            @sql,
            @current_table;
    END;

    /*
    Step 3c: Representative query text per query_hash.
    query_text_id comes from the staging table, so this does not read
    sys.query_store_query again. The hash join reads each view once:
    nested loops read the in-memory part of the plan and query views
    again for every staged row, about 14 ms each, 10 seconds in all
    on a Query Store with 16,000 queries.
    */
    SELECT
        @current_table = 'inserting #hi_representative_text',
        @sql = @isolation_level;

    IF @troubleshoot_performance = 1
    BEGIN
        EXECUTE sys.sp_executesql
            @troubleshoot_insert,
          N'@current_table nvarchar(100)',
            @current_table;

        SET STATISTICS XML ON;
    END;

    SELECT
        @sql += N'
SELECT
    ranked.query_hash,
    qsqt.query_sql_text,
    ranked.rn
FROM
(
    SELECT
        sq.query_hash,
        sq.query_text_id,
        rn =
            ROW_NUMBER() OVER
            (
                PARTITION BY sq.query_hash
                ORDER BY SUM(qsrs.count_executions) DESC, sq.query_text_id
            )
    FROM #hi_id_staging_queries AS sq
    JOIN ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
        ON qsp.query_id = sq.query_id
    JOIN ' + @database_name_quoted + N'.sys.query_store_runtime_stats AS qsrs
        ON qsrs.plan_id = qsp.plan_id
    JOIN ' + @database_name_quoted + N'.sys.query_store_runtime_stats_interval AS qsrsi
        ON qsrsi.runtime_stats_interval_id = qsrs.runtime_stats_interval_id
    WHERE qsrsi.end_time   >  @start_date
    AND   qsrsi.start_time <  @end_date' + @nc10;

    SELECT
        @sql += N'    GROUP BY
        sq.query_hash,
        sq.query_text_id
) AS ranked
JOIN ' + @database_name_quoted + N'.sys.query_store_query_text AS qsqt
    ON qsqt.query_text_id = ranked.query_text_id
WHERE ranked.rn = 1
OPTION(RECOMPILE, HASH JOIN/*sp_QuickieStore own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    INSERT
        #hi_representative_text WITH (TABLOCK)
    (
        query_hash,
        query_sql_text,
        rn
    )
    EXECUTE sys.sp_executesql
        @sql,
      N'@start_date datetimeoffset(7),
        @end_date datetimeoffset(7)',
        @start_date,
        @end_date;

    SELECT
        @sql =
            REPLACE(@surrogate_repair_sql, N'{table}', N'#hi_representative_text');

    EXECUTE sys.sp_executesql
        @sql,
      N'@surrogate_any nvarchar(10),
        @surrogate_high_unpaired nvarchar(20),
        @surrogate_low_unpaired nvarchar(20),
        @surrogate_high_at_end nvarchar(10),
        @surrogate_low_at_start nvarchar(10)',
        @surrogate_any,
        @surrogate_high_unpaired,
        @surrogate_low_unpaired,
        @surrogate_high_at_end,
        @surrogate_low_at_start;

    IF @troubleshoot_performance = 1
    BEGIN
        SET STATISTICS XML OFF;

        EXECUTE sys.sp_executesql
            @troubleshoot_update,
          N'@current_table nvarchar(100)',
            @current_table;

        EXECUTE sys.sp_executesql
            @troubleshoot_info,
          N'@sql nvarchar(max),
            @current_table nvarchar(100)',
            @sql,
            @current_table;
    END;

    /*Step 4: Time bucketing (starts from staged query_ids, skips query_store_query)*/
    DECLARE
        @hi_utc_to_local smallint = -@utc_minutes_difference,
        /*A NULL hour is 8 hours from the other one, or 09:00 to 17:00 for both*/
        @hi_work_start time(0) =
            ISNULL(@work_start, ISNULL(DATEADD(HOUR, -8, @work_end), '09:00')),
        @hi_work_end time(0) =
            ISNULL(@work_end, ISNULL(DATEADD(HOUR, 8, @work_start), '17:00'));

    SELECT
        @current_table = 'inserting #hi_time_buckets',
        @sql = @isolation_level;

    IF @troubleshoot_performance = 1
    BEGIN
        EXECUTE sys.sp_executesql
            @troubleshoot_insert,
          N'@current_table nvarchar(100)',
            @current_table;

        SET STATISTICS XML ON;
    END;

    /*
    Weekend detection uses DATEDIFF(DAY, 0, local) % 7 IN (5, 6), which is
    independent of @@DATEFIRST and language: SQL Server's day 0 (1900-01-01)
    is a Monday, so the modulo is 0=Mon..5=Sat..6=Sun everywhere. The old
    DATEPART(WEEKDAY, ...) IN (1, 7) only meant Sat+Sun under @@DATEFIRST = 7;
    on a DATEFIRST = 1 server it mislabeled Monday as Weekend and Saturday as
    a weekday. The SELECT and GROUP BY expressions below must stay identical.

    An interval longer than 60 minutes (the 1440 minute setting) can cross
    a window boundary, so its bucket is Unknown unless it starts and ends
    on a weekend. Shorter intervals are bucketed by their start time.

    Equal work hours mean all day.

    The hash join reads sys.query_store_plan once. With a small @top or
    a short window, nested loops read its in-memory part again for every
    staged query, about 14 ms each.
    */
    SELECT
        @sql += N'
SELECT
    sq.query_hash,
    time_bucket =
        CASE
            WHEN DATEDIFF(MINUTE, qsrsi.start_time, qsrsi.end_time) > 60
            AND
            (
                DATEDIFF
                (
                    DAY,
                    0,
                    DATEADD(MINUTE, @utc_minutes_original, CONVERT(datetime, qsrsi.start_time))
                ) % 7 NOT IN (5, 6)
             OR DATEDIFF
                (
                    DAY,
                    0,
                    DATEADD(MINUTE, @utc_minutes_original - 1, CONVERT(datetime, qsrsi.end_time))
                ) % 7 NOT IN (5, 6)
            )
                THEN N''Unknown''
            WHEN DATEDIFF
                 (
                     DAY,
                     0,
                     DATEADD(MINUTE, @utc_minutes_original, CONVERT(datetime, qsrsi.start_time))
                 ) % 7 IN (5, 6)
                THEN N''Weekend''
            WHEN
            (
                @work_start < @work_end
            AND
                CONVERT
                (
                    time,
                    DATEADD(MINUTE, @utc_minutes_original, CONVERT(datetime, qsrsi.start_time))
                ) >= @work_start
            AND
                CONVERT
                (
                    time,
                    DATEADD(MINUTE, @utc_minutes_original, CONVERT(datetime, qsrsi.start_time))
                ) < @work_end
            )
            OR
            (
                @work_start >= @work_end
            AND
                (
                    CONVERT
                    (
                        time,
                        DATEADD(MINUTE, @utc_minutes_original, CONVERT(datetime, qsrsi.start_time))
                    ) >= @work_start
                 OR
                    CONVERT
                    (
                        time,
                        DATEADD(MINUTE, @utc_minutes_original, CONVERT(datetime, qsrsi.start_time))
                    ) < @work_end
                )
            )
                THEN N''Business''
            ELSE N''Off-hours''
        END,
    executions =
        SUM(qsrs.count_executions)
FROM #hi_id_staging_queries AS sq
JOIN ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
    ON qsp.query_id = sq.query_id
JOIN ' + @database_name_quoted + N'.sys.query_store_runtime_stats AS qsrs
    ON qsrs.plan_id = qsp.plan_id
JOIN ' + @database_name_quoted + N'.sys.query_store_runtime_stats_interval AS qsrsi
    ON qsrsi.runtime_stats_interval_id = qsrs.runtime_stats_interval_id
WHERE qsrsi.end_time   >  @start_date
AND   qsrsi.start_time <  @end_date' + @nc10;

    /*A second append: pieces under 4000 characters would truncate as one.*/
    SELECT
        @sql += N'GROUP BY
    sq.query_hash,
    CASE
        WHEN DATEDIFF(MINUTE, qsrsi.start_time, qsrsi.end_time) > 60
        AND
        (
            DATEDIFF
            (
                DAY,
                0,
                DATEADD(MINUTE, @utc_minutes_original, CONVERT(datetime, qsrsi.start_time))
            ) % 7 NOT IN (5, 6)
         OR DATEDIFF
            (
                DAY,
                0,
                DATEADD(MINUTE, @utc_minutes_original - 1, CONVERT(datetime, qsrsi.end_time))
            ) % 7 NOT IN (5, 6)
        )
            THEN N''Unknown''
        WHEN DATEDIFF
             (
                 DAY,
                 0,
                 DATEADD(MINUTE, @utc_minutes_original, CONVERT(datetime, qsrsi.start_time))
             ) % 7 IN (5, 6)
            THEN N''Weekend''
        WHEN
        (
            @work_start < @work_end
        AND
            CONVERT
            (
                time,
                DATEADD(MINUTE, @utc_minutes_original, CONVERT(datetime, qsrsi.start_time))
            ) >= @work_start
        AND
            CONVERT
            (
                time,
                DATEADD(MINUTE, @utc_minutes_original, CONVERT(datetime, qsrsi.start_time))
            ) < @work_end
        )
        OR
        (
            @work_start >= @work_end
        AND
            (
                CONVERT
                (
                    time,
                    DATEADD(MINUTE, @utc_minutes_original, CONVERT(datetime, qsrsi.start_time))
                ) >= @work_start
             OR
                CONVERT
                (
                    time,
                    DATEADD(MINUTE, @utc_minutes_original, CONVERT(datetime, qsrsi.start_time))
                ) < @work_end
            )
        )
            THEN N''Business''
        ELSE N''Off-hours''
    END
OPTION(RECOMPILE, HASH JOIN/*sp_QuickieStore own statement*/);' + @nc10;

    /*
    With the time zone known, the offset is the one in effect at each interval's
    start time, not today's (#1003). It is a number, or a CASE over the daylight
    saving change times in the time period, so it is written into every place the
    parameter was used, the SELECT and the GROUP BY alike.
    */
    IF @utc_offset_case IS NOT NULL
    BEGIN
        SELECT
            @sql =
                REPLACE
                (
                    @sql,
                    N'@utc_minutes_original',
                    REPLACE(@utc_offset_case, N'{ts}', N'qsrsi.start_time')
                );
    END;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    INSERT
        #hi_time_buckets WITH (TABLOCK)
    (
        query_hash,
        time_bucket,
        executions
    )
    EXECUTE sys.sp_executesql
        @sql,
      N'@start_date datetimeoffset(7),
        @end_date datetimeoffset(7),
        @utc_minutes_original smallint,
        @work_start time(0),
        @work_end time(0)',
        @start_date,
        @end_date,
        @hi_utc_to_local,
        @hi_work_start,
        @hi_work_end;

    IF @troubleshoot_performance = 1
    BEGIN
        SET STATISTICS XML OFF;

        EXECUTE sys.sp_executesql
            @troubleshoot_update,
          N'@current_table nvarchar(100)',
            @current_table;

        EXECUTE sys.sp_executesql
            @troubleshoot_info,
          N'@sql nvarchar(max),
            @current_table nvarchar(100)',
            @sql,
            @current_table;
    END;

    /*Derive primary execution window per query_hash (static SQL)*/
    INSERT
        #hi_primary_window WITH (TABLOCK)
    (
        query_hash,
        primary_window
    )
    SELECT
        pcts.query_hash,
        primary_window =
            CASE
                WHEN MAX(CASE WHEN pcts.time_bucket = N'Business'  THEN pcts.pct ELSE 0 END) > 50
                    THEN N'Business ('  +
                         CONVERT(nvarchar(10), MAX(CASE WHEN pcts.time_bucket = N'Business' THEN pcts.pct ELSE 0 END)) +
                         N'%)'
                WHEN MAX(CASE WHEN pcts.time_bucket = N'Off-hours' THEN pcts.pct ELSE 0 END) > 50
                    THEN N'Off-hours (' +
                         CONVERT(nvarchar(10), MAX(CASE WHEN pcts.time_bucket = N'Off-hours' THEN pcts.pct ELSE 0 END)) +
                         N'%)'
                WHEN MAX(CASE WHEN pcts.time_bucket = N'Weekend'   THEN pcts.pct ELSE 0 END) > 50
                    THEN N'Weekend ('   +
                         CONVERT(nvarchar(10), MAX(CASE WHEN pcts.time_bucket = N'Weekend' THEN pcts.pct ELSE 0 END)) +
                         N'%)'
                WHEN MAX(CASE WHEN pcts.time_bucket = N'Unknown' THEN 1 ELSE 0 END) = 1
                    THEN N'Unknown'
                ELSE N'Spread'
            END
    FROM
    (
        SELECT
            tb.query_hash,
            tb.time_bucket,
            pct =
                /* decimal, not integer: CONVERT(integer, 50.99) = 50, so a genuine 50.1-50.99% majority was truncated to exactly 50 and failed the '> 50' test below, mislabeling the query 'Spread' */
                CONVERT
                (
                    decimal(5, 1),
                    100.0 * tb.executions /
                    SUM(tb.executions) OVER (PARTITION BY tb.query_hash)
                )
        FROM #hi_time_buckets AS tb
    ) AS pcts
    GROUP BY
        pcts.query_hash;

    IF  @primary_window IS NOT NULL
    AND EXISTS
    (
        SELECT
            1/0
        FROM #hi_primary_window AS pw
        WHERE pw.primary_window = N'Unknown'
    )
    BEGIN
        RAISERROR('Warning: a Query Store interval longer than 60 minutes can cross a window boundary, so primary_window is Unknown for some queries. @primary_window leaves those queries out.', 10, 1) WITH NOWAIT;
    END;

    /*Step 5: Wait stats (SQL 2017+ only, two-stage approach)*/
    IF
    (
        @new = 1
    AND @query_store_waits_enabled = 1
    )
    BEGIN
        /*Stage 1: Dynamic SQL populates staging table*/
        SELECT
            @current_table = 'inserting #hi_wait_staging',
            @sql = @isolation_level;

        IF @troubleshoot_performance = 1
        BEGIN
            EXECUTE sys.sp_executesql
                @troubleshoot_insert,
              N'@current_table nvarchar(100)',
                @current_table;

            SET STATISTICS XML ON;
        END;

        SELECT
            @sql += N'
SELECT
    qsq.query_hash,
    qsws.wait_category_desc,
    total_wait_ms =
        SUM(qsws.total_query_wait_time_ms),
    rn =
        ROW_NUMBER() OVER
        (
            PARTITION BY qsq.query_hash
            ORDER BY SUM(qsws.total_query_wait_time_ms) DESC, qsws.wait_category_desc
        )
FROM ' + @database_name_quoted + N'.sys.query_store_wait_stats AS qsws
JOIN ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
    ON qsws.plan_id = qsp.plan_id
JOIN ' + @database_name_quoted + N'.sys.query_store_query AS qsq
    ON qsp.query_id = qsq.query_id
JOIN ' + @database_name_quoted + N'.sys.query_store_runtime_stats_interval AS qsrsi
    ON qsws.runtime_stats_interval_id = qsrsi.runtime_stats_interval_id
JOIN #hi_interesting AS i
    ON qsq.query_hash = i.query_hash
WHERE qsrsi.end_time   >  @start_date
AND   qsrsi.start_time <  @end_date
GROUP BY
    qsq.query_hash,
    qsws.wait_category_desc
OPTION(RECOMPILE/*sp_QuickieStore own statement*/);' + @nc10;

        IF @debug = 1
        BEGIN
            PRINT LEN(@sql);
            PRINT @sql;
        END;

        INSERT
            #hi_wait_staging WITH (TABLOCK)
        (
            query_hash,
            wait_category_desc,
            total_wait_ms,
            rn
        )
        EXECUTE sys.sp_executesql
            @sql,
          N'@start_date datetimeoffset(7),
            @end_date datetimeoffset(7)',
            @start_date,
            @end_date;

        IF @troubleshoot_performance = 1
        BEGIN
            SET STATISTICS XML OFF;

            EXECUTE sys.sp_executesql
                @troubleshoot_update,
              N'@current_table nvarchar(100)',
                @current_table;

            EXECUTE sys.sp_executesql
                @troubleshoot_info,
              N'@sql nvarchar(max),
                @current_table nvarchar(100)',
                @sql,
                @current_table;
        END;

        /*Stage 2: Aggregate top 3 waits per hash (static SQL, XML PATH)*/
        INSERT
            #hi_query_waits WITH (TABLOCK)
        (
            query_hash,
            top_waits
        )
        SELECT
            ws.query_hash,
            top_waits =
                STUFF
                (
                    (
                        SELECT
                            N', ' +
                            ws2.wait_category_desc +
                            N' (' +
                            CONVERT(nvarchar(20), CONVERT(bigint, ws2.total_wait_ms)) +
                            N' ms)'
                        FROM #hi_wait_staging AS ws2
                        WHERE ws2.query_hash = ws.query_hash
                        AND   ws2.rn <= 3
                        ORDER BY
                            ws2.rn
                        FOR
                            XML PATH(N''),
                            TYPE
                    ).value(N'./text()[1]', N'nvarchar(max)'),
                    1,
                    2,
                    N''
                )
        FROM
        (
            SELECT DISTINCT
                ws.query_hash
            FROM #hi_wait_staging AS ws
        ) AS ws;
    END; /*End wait stats*/

    /*Step 5b: Query identifiers (plan and object IDs)*/
    SELECT
        @sql = @isolation_level;

    SELECT
        @sql += N'
SELECT DISTINCT
    qsq.query_hash,
    qsp.plan_id,
    qsp.last_execution_time
FROM ' + @database_name_quoted + N'.sys.query_store_query AS qsq
JOIN ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
    ON qsq.query_id = qsp.query_id
JOIN #hi_interesting AS i
    ON qsq.query_hash = i.query_hash
OPTION(RECOMPILE/*sp_QuickieStore own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    INSERT
        #hi_id_staging_plans WITH (TABLOCK)
    (
        query_hash,
        plan_id,
        last_execution_time
    )
    EXECUTE sys.sp_executesql
        @sql;

    SELECT
        @sql = @isolation_level;

    SELECT
        @sql += N'
SELECT DISTINCT
    qsq.query_hash,
    qsq.object_id
FROM ' + @database_name_quoted + N'.sys.query_store_query AS qsq
JOIN #hi_interesting AS i
    ON qsq.query_hash = i.query_hash
WHERE qsq.object_id > 0
OPTION(RECOMPILE/*sp_QuickieStore own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    INSERT
        #hi_id_staging_objects WITH (TABLOCK)
    (
        query_hash,
        object_id
    )
    EXECUTE sys.sp_executesql
        @sql;

    /*Stage 2: Aggregate IDs with XML PATH (static SQL)*/
    INSERT
        #hi_query_identifiers WITH (TABLOCK)
    (
        query_hash,
        query_id_list,
        plan_id_list,
        object_name
    )
    SELECT
        i.query_hash,
        query_id_list =
            STUFF
            (
                (
                    SELECT DISTINCT
                        N', ' +
                        CONVERT(nvarchar(20), sq.query_id)
                    FROM #hi_id_staging_queries AS sq
                    WHERE sq.query_hash = i.query_hash
                    ORDER BY
                        N', ' +
                        CONVERT(nvarchar(20), sq.query_id)
                    FOR
                        XML PATH(N''),
                        TYPE
                ).value(N'./text()[1]', N'nvarchar(max)'),
                1,
                2,
                N''
            ),
        plan_id_list =
            STUFF
            (
                (
                    SELECT DISTINCT
                        N', ' +
                        CONVERT(nvarchar(20), sp.plan_id)
                    FROM #hi_id_staging_plans AS sp
                    WHERE sp.query_hash = i.query_hash
                    ORDER BY
                        N', ' +
                        CONVERT(nvarchar(20), sp.plan_id)
                    FOR
                        XML PATH(N''),
                        TYPE
                ).value(N'./text()[1]', N'nvarchar(max)'),
                1,
                2,
                N''
            ),
        object_name =
            ISNULL
            (
                QUOTENAME
                (
                    OBJECT_SCHEMA_NAME
                    (
                        (
                            SELECT TOP (1)
                                so.object_id
                            FROM #hi_id_staging_objects AS so
                            WHERE so.query_hash = i.query_hash
                            ORDER BY
                                so.object_id
                        ),
                        @database_id
                    )
                ) +
                N'.' +
                QUOTENAME
                (
                    OBJECT_NAME
                    (
                        (
                            SELECT TOP (1)
                                so.object_id
                            FROM #hi_id_staging_objects AS so
                            WHERE so.query_hash = i.query_hash
                            ORDER BY
                                so.object_id
                        ),
                        @database_id
                    )
                ),
                CASE
                    WHEN EXISTS
                    (
                        SELECT
                            1/0
                        FROM #hi_id_staging_objects AS so
                        WHERE so.query_hash = i.query_hash
                    )
                    THEN N'Unknown object_id'
                    ELSE N'Adhoc'
                END
            )
    FROM #hi_interesting AS i;

    /*Step 6: Assemble output (static SQL, no plans yet)*/
    SELECT
        @current_table = 'inserting #hi_output',
        @sql = N'';

    IF @troubleshoot_performance = 1
    BEGIN
        EXECUTE sys.sp_executesql
            @troubleshoot_insert,
          N'@current_table nvarchar(100)',
            @current_table;

        SET STATISTICS XML ON;
    END;

    INSERT
        #hi_output WITH (TABLOCK)
    (
        primary_window,
        object_name,
        query_sql_text,
        top_waits,
        query_hash,
        query_count,
        plan_count,
        query_id_list,
        plan_id_list,
        impact_score,
        high_signals,
        total_executions,
        cpu_share,
        duration_share,
        physical_reads_share,
        writes_share,
        memory_share,
        executions_share,
        tempdb_share,
        rows_share,
        diagnostics,
        volatile_metrics,
        resource_metrics,
        total_cpu_ms,
        total_duration_ms,
        total_physical_reads_mb,
        total_writes_mb,
        total_memory_mb,
        total_tempdb_mb,
        total_rows,
        max_dop
    )
    SELECT
        pw.primary_window,
        qi.object_name,
        rt.query_sql_text,
        top_waits =
            CASE
                WHEN @new = 1
                 AND @query_store_waits_enabled = 1
                THEN qw.top_waits
            END,
        s.query_hash,
        /*
        query_count and plan_count are the all-time number of distinct
        query_ids and plans for this query_hash (matching query_id_list
        and plan_id_list), not just the ones active in the analyzed
        window. The #hi_query_stats counts only cover window-active
        query_ids and plans, which under-counts here; #hi_query_stats.
        plan_count is still used below for the window-scoped plan
        instability diagnostics.
        */
        query_count =
        (
            SELECT
                COUNT_BIG(DISTINCT sq.query_id)
            FROM #hi_id_staging_queries AS sq
            WHERE sq.query_hash = s.query_hash
        ),
        plan_count =
        (
            SELECT
                COUNT_BIG(DISTINCT sp.plan_id)
            FROM #hi_id_staging_plans AS sp
            WHERE sp.query_hash = s.query_hash
        ),
        qi.query_id_list,
        qi.plan_id_list,
        impact_score =
            CONVERT
            (
                decimal(4, 2),
                (
                    ISNULL(s.cpu_pctl, 0) +
                    ISNULL(s.duration_pctl, 0) +
                    ISNULL(s.reads_pctl, 0) +
                    ISNULL(s.writes_pctl, 0) +
                    ISNULL(s.memory_pctl, 0) +
                    ISNULL(s.executions_pctl, 0) +
                    ISNULL(s.tempdb_pctl, 0) +
                    ISNULL(s.rows_pctl, 0)
                ) /
                NULLIF
                (
                    CASE WHEN s.cpu_pctl        IS NOT NULL THEN 1 ELSE 0 END +
                    CASE WHEN s.duration_pctl   IS NOT NULL THEN 1 ELSE 0 END +
                    CASE WHEN s.reads_pctl      IS NOT NULL THEN 1 ELSE 0 END +
                    CASE WHEN s.writes_pctl     IS NOT NULL THEN 1 ELSE 0 END +
                    CASE WHEN s.memory_pctl     IS NOT NULL THEN 1 ELSE 0 END +
                    CASE WHEN s.executions_pctl IS NOT NULL THEN 1 ELSE 0 END +
                    CASE WHEN s.tempdb_pctl     IS NOT NULL THEN 1 ELSE 0 END +
                    CASE WHEN s.rows_pctl       IS NOT NULL THEN 1 ELSE 0 END,
                    0
                )
            ),
        high_signals =
            STUFF
            (
                ISNULL(N', ' + CASE WHEN s.cpu_pctl        >= 0.80 THEN N'cpu' END, N'') +
                ISNULL(N', ' + CASE WHEN s.duration_pctl   >= 0.80 THEN N'duration' END, N'') +
                ISNULL(N', ' + CASE WHEN s.reads_pctl      >= 0.80 THEN N'physical reads' END, N'') +
                ISNULL(N', ' + CASE WHEN s.writes_pctl     >= 0.80 THEN N'writes' END, N'') +
                ISNULL(N', ' + CASE WHEN s.memory_pctl     >= 0.80 THEN N'memory' END, N'') +
                ISNULL(N', ' + CASE WHEN s.executions_pctl >= 0.80 THEN N'executions' END, N'') +
                ISNULL(N', ' + CASE WHEN s.tempdb_pctl     >= 0.80 THEN N'tempdb' END, N'') +
                ISNULL(N', ' + CASE WHEN s.rows_pctl       >= 0.80 THEN N'rows' END, N''),
                1,
                2,
                N''
            ),
        s.total_executions,
        s.cpu_share,
        s.duration_share,
        physical_reads_share =
            s.reads_share,
        s.writes_share,
        s.memory_share,
        s.executions_share,
        s.tempdb_share,
        s.rows_share,
        diagnostics =
            STUFF
            (
                ISNULL
                (
                    N' | ' +
                    CASE
                        WHEN s.avg_duration_ms > s.avg_cpu_ms * 5
                         AND s.avg_duration_ms > 100
                        THEN N'wait time (dur/cpu=' +
                             CONVERT
                             (
                                 nvarchar(20),
                                 CONVERT(integer, s.avg_duration_ms / NULLIF(s.avg_cpu_ms, 0))
                             ) +
                             N'x)'
                    END,
                    N''
                ) +
                ISNULL
                (
                    N' | ' +
                    CASE
                        WHEN s.plan_count = 1
                         AND s.max_cpu_ms > 100
                         AND (s.max_cpu_ms - s.min_cpu_ms) /
                             NULLIF(s.avg_cpu_ms, 0) > 10
                        THEN N'param sensitive (1 plan, cpu ' +
                             CONVERT
                             (
                                 nvarchar(20),
                                 CONVERT(integer, (s.max_cpu_ms - s.min_cpu_ms) / NULLIF(s.avg_cpu_ms, 0))
                             ) +
                             N'x)'
                    END,
                    N''
                ) +
                ISNULL
                (
                    N' | ' +
                    CASE
                        WHEN s.plan_hash_count > 1
                         AND s.total_executions / NULLIF(s.plan_hash_count, 0) < 5
                         AND tx.padded_text NOT LIKE N'%[^a-z0-9_@#$]RECOMPILE[^a-z0-9_@#$]%'
                        THEN N'plan instability (' +
                             CONVERT(nvarchar(10), s.plan_hash_count) +
                             N' plans)'
                    END,
                    N''
                ) +
                ISNULL
                (
                    N' | ' +
                    CASE
                        /*
                        The per-exec floor keeps this from firing as
                        "spills/spools (0.0 MB/exec)" when a huge execution
                        count carries a few stray KB of writes.
                        */
                        WHEN sp.spill_mb >= 1
                         AND dml.has_dml = 0
                        THEN N'spills/spools (' +
                             CONVERT
                             (
                                 nvarchar(20),
                                 CONVERT(decimal(10, 1), sp.spill_mb)
                             ) +
                             N' MB/exec)'
                    END,
                    N''
                ) +
                ISNULL
                (
                    N' | ' +
                    CASE
                        /*
                        The average DOP over all executions: one parallel run
                        does not make a serial query a parallel one.
                        */
                        WHEN s.avg_dop >= 1.5
                         AND s.avg_duration_ms > 0
                        THEN N'parallel efficiency (' +
                             CONVERT
                             (
                                 nvarchar(20),
                                 CONVERT
                                 (
                                     decimal(5, 1),
                                     IIF
                                     (
                                         (CONVERT(float, s.avg_cpu_ms) / NULLIF(s.avg_duration_ms, 0) - 1.0) /
                                         NULLIF(s.avg_dop - 1.0, 0) * 100.0 > 100.0,
                                         100.0,
                                         IIF
                                         (
                                             (CONVERT(float, s.avg_cpu_ms) / NULLIF(s.avg_duration_ms, 0) - 1.0) /
                                             NULLIF(s.avg_dop - 1.0, 0) * 100.0 < 0.0,
                                             0.0,
                                             (CONVERT(float, s.avg_cpu_ms) / NULLIF(s.avg_duration_ms, 0) - 1.0) /
                                             NULLIF(s.avg_dop - 1.0, 0) * 100.0
                                         )
                                     )
                                 )
                             ) +
                             N'% @ avg DOP ' +
                             CONVERT(nvarchar(20), CONVERT(decimal(10, 1), s.avg_dop)) +
                             N')'
                    END,
                    N''
                ) +
                ISNULL
                (
                    N' | ' +
                    CASE
                        WHEN (s.max_duration_ms - s.min_duration_ms) /
                             NULLIF(s.avg_duration_ms, 0) > 10
                         AND s.max_duration_ms > 1000
                         AND
                         (
                              s.max_cpu_ms < 10
                           OR (s.max_cpu_ms - s.min_cpu_ms) /
                              NULLIF(s.avg_cpu_ms, 0) < 3
                         )
                        THEN N'intermittent waits (duration ' +
                             CONVERT
                             (
                                 nvarchar(20),
                                 CONVERT(integer, (s.max_duration_ms - s.min_duration_ms) / NULLIF(s.avg_duration_ms, 0))
                             ) +
                             N'x, cpu ' +
                             CASE
                                 WHEN s.max_cpu_ms < 10
                                 THEN N'flat'
                                 ELSE CONVERT
                                      (
                                          nvarchar(20),
                                          CONVERT(decimal(5, 1), (s.max_cpu_ms - s.min_cpu_ms) / NULLIF(s.avg_cpu_ms, 0))
                                      ) +
                                      N'x'
                             END +
                             N')'
                    END,
                    N''
                ) +
                ISNULL
                (
                    N' | ' +
                    CASE
                        WHEN s.total_executions < 10
                         AND (s.cpu_share > 5
                          OR  s.duration_share > 5)
                        THEN N'rare but expensive (' +
                             CONVERT(nvarchar(20), s.total_executions) +
                             N' execs, ' +
                             CONVERT
                             (
                                 nvarchar(20),
                                 CONVERT
                                 (
                                     decimal(5, 1),
                                     IIF(s.cpu_share > s.duration_share, s.cpu_share, s.duration_share)
                                 )
                             ) +
                             N'% share)'
                    END,
                    N''
                ) +
                ISNULL
                (
                    N' | ' +
                    CASE
                        WHEN s.query_count > 10
                        THEN N'adhoc bloat (' +
                             CONVERT(nvarchar(20), s.query_count) +
                             N' variants)'
                    END,
                    N''
                ) +
                ISNULL
                (
                    N' | ' +
                    CASE
                        WHEN sc.scan_mb > 50
                        THEN N'scan heavy (' +
                             CONVERT
                             (
                                 nvarchar(20),
                                 CONVERT(decimal(10, 1), sc.scan_mb)
                             ) +
                             N' MB/exec)'
                    END,
                    N''
                ),
                1,
                3,
                N''
            ),
        volatile_metrics =
            STUFF
            (
                ISNULL
                (
                    N', ' +
                    CASE
                        WHEN s.max_cpu_ms > 100
                         AND (s.max_cpu_ms - s.min_cpu_ms) /
                             NULLIF(s.avg_cpu_ms, 0) > 10
                        THEN N'cpu (' +
                             CONVERT
                             (
                                 nvarchar(20),
                                 CONVERT(integer, (s.max_cpu_ms - s.min_cpu_ms) / NULLIF(s.avg_cpu_ms, 0))
                             ) +
                             N'x)'
                    END,
                    N''
                ) +
                ISNULL
                (
                    N', ' +
                    CASE
                        WHEN s.max_duration_ms > 1000
                         AND (s.max_duration_ms - s.min_duration_ms) /
                             NULLIF(s.avg_duration_ms, 0) > 10
                        THEN N'duration (' +
                             CONVERT
                             (
                                 nvarchar(20),
                                 CONVERT(integer, (s.max_duration_ms - s.min_duration_ms) / NULLIF(s.avg_duration_ms, 0))
                             ) +
                             N'x)'
                    END,
                    N''
                ) +
                ISNULL
                (
                    N', ' +
                    CASE
                        WHEN s.max_physical_reads_mb > 1
                         AND (s.max_physical_reads_mb - s.min_physical_reads_mb) /
                             NULLIF(s.avg_physical_reads_mb, 0) > 10
                        THEN N'physical reads (' +
                             CONVERT
                             (
                                 nvarchar(20),
                                 CONVERT(integer, (s.max_physical_reads_mb - s.min_physical_reads_mb) / NULLIF(s.avg_physical_reads_mb, 0))
                             ) +
                             N'x)'
                    END,
                    N''
                ) +
                ISNULL
                (
                    N', ' +
                    CASE
                        WHEN s.max_writes_mb > 1
                         AND (s.max_writes_mb - s.min_writes_mb) /
                             NULLIF(s.avg_writes_mb, 0) > 10
                        THEN N'writes (' +
                             CONVERT
                             (
                                 nvarchar(20),
                                 CONVERT(integer, (s.max_writes_mb - s.min_writes_mb) / NULLIF(s.avg_writes_mb, 0))
                             ) +
                             N'x)'
                    END,
                    N''
                ) +
                ISNULL
                (
                    N', ' +
                    CASE
                        WHEN s.max_memory_mb > 1
                         AND (s.max_memory_mb - s.min_memory_mb) /
                             NULLIF(s.avg_memory_mb, 0) > 10
                        THEN N'memory (' +
                             CONVERT
                             (
                                 nvarchar(20),
                                 CONVERT(integer, (s.max_memory_mb - s.min_memory_mb) / NULLIF(s.avg_memory_mb, 0))
                             ) +
                             N'x)'
                    END,
                    N''
                ),
                1,
                2,
                N''
            ),
        resource_metrics =
        (
            SELECT
                [cpu/@total_ms]            = s.total_cpu_ms,
                [cpu/@avg_ms]              = s.avg_cpu_ms,
                [cpu/@min_ms]              = s.min_cpu_ms,
                [cpu/@max_ms]              = s.max_cpu_ms,
                [duration/@total_ms]       = s.total_duration_ms,
                [duration/@avg_ms]         = s.avg_duration_ms,
                [duration/@min_ms]         = s.min_duration_ms,
                [duration/@max_ms]         = s.max_duration_ms,
                [physical_reads/@total_mb] = s.total_physical_reads_mb,
                [physical_reads/@avg_mb]   = s.avg_physical_reads_mb,
                [physical_reads/@min_mb]   = s.min_physical_reads_mb,
                [physical_reads/@max_mb]   = s.max_physical_reads_mb,
                [writes/@total_mb]         = s.total_writes_mb,
                [writes/@avg_mb]           = s.avg_writes_mb,
                [writes/@min_mb]           = s.min_writes_mb,
                [writes/@max_mb]           = s.max_writes_mb,
                [memory/@total_mb]         = s.total_memory_mb,
                [memory/@avg_mb]           = s.avg_memory_mb,
                [memory/@min_mb]           = s.min_memory_mb,
                [memory/@max_mb]           = s.max_memory_mb,
                [tempdb/@total_mb]         = CASE WHEN @new = 1 THEN s.total_tempdb_mb END,
                [tempdb/@avg_mb]           = CASE WHEN @new = 1 THEN s.avg_tempdb_mb END,
                [executions/@total]        = s.total_executions,
                [rows/@total]              = s.total_rows,
                [rows/@avg]                = s.avg_rows,
                [parallelism/@max_dop]     = s.max_dop
            FOR
                XML
                PATH(N'metrics'),
                TYPE
        ),
        s.total_cpu_ms,
        s.total_duration_ms,
        s.total_physical_reads_mb,
        s.total_writes_mb,
        s.total_memory_mb,
        total_tempdb_mb =
            CASE WHEN @new = 1 THEN s.total_tempdb_mb END,
        s.total_rows,
        s.max_dop
    FROM #hi_scored AS s
    JOIN #hi_interesting AS i
        ON s.query_hash = i.query_hash
    LEFT JOIN #hi_representative_text AS rt
        ON  s.query_hash = rt.query_hash
        AND rt.rn = 1
    LEFT JOIN #hi_query_identifiers AS qi
        ON s.query_hash = qi.query_hash
    LEFT JOIN #hi_primary_window AS pw
        ON s.query_hash = pw.query_hash
    LEFT JOIN #hi_query_waits AS qw
        ON s.query_hash = qw.query_hash
    CROSS APPLY
    (
        /*
        A word counts only as a whole word. Brackets are replaced by a
        letter, so a bracketed name is not one.
        */
        SELECT
            padded_text =
                N' ' +
                REPLACE(REPLACE(rt.query_sql_text, N'[', N'a'), N']', N'a') COLLATE Latin1_General_CI_AS +
                N' '
    ) AS tx
    CROSS APPLY
    (
        /*
        tempdb space counts the pages of a #temp table that the statement
        fills, so it says nothing about spills when the text has a DML word.
        */
        SELECT
            has_dml =
                CASE
                    WHEN tx.padded_text NOT LIKE N'%[^a-z0-9_@#$]INSERT[^a-z0-9_@#$]%'
                     AND tx.padded_text NOT LIKE N'%[^a-z0-9_@#$]UPDATE[^a-z0-9_@#$]%'
                     AND tx.padded_text NOT LIKE N'%[^a-z0-9_@#$]DELETE[^a-z0-9_@#$]%'
                     AND tx.padded_text NOT LIKE N'%[^a-z0-9_@#$]MERGE[^a-z0-9_@#$]%'
                     AND tx.padded_text NOT LIKE N'%[^a-z0-9_@#$]INTO[^a-z0-9_@#$]%'
                    THEN 0
                    ELSE 1
                END
    ) AS dml
    CROSS APPLY
    (
        /*Physical reads that are not reads of spilled data*/
        SELECT
            scan_mb =
                s.avg_physical_reads_mb -
                CASE
                    WHEN dml.has_dml = 0
                    THEN ISNULL(s.avg_tempdb_mb, 0)
                    ELSE 0
                END
    ) AS sc
    CROSS APPLY
    (
        /*The larger of logical writes and tempdb space, per execution*/
        SELECT
            spill_mb =
                MAX(m.mb)
        FROM
        (
            VALUES
                (s.total_writes_mb / NULLIF(s.total_executions, 0)),
                (s.avg_tempdb_mb)
        ) AS m (mb)
        WHERE m.mb IS NOT NULL
    ) AS sp
    WHERE
    (
        (
            ISNULL(s.cpu_pctl, 0) +
            ISNULL(s.duration_pctl, 0) +
            ISNULL(s.reads_pctl, 0) +
            ISNULL(s.writes_pctl, 0) +
            ISNULL(s.memory_pctl, 0) +
            ISNULL(s.executions_pctl, 0) +
            ISNULL(s.tempdb_pctl, 0) +
            ISNULL(s.rows_pctl, 0)
        ) /
        NULLIF
        (
            CASE WHEN s.cpu_pctl        IS NOT NULL THEN 1 ELSE 0 END +
            CASE WHEN s.duration_pctl   IS NOT NULL THEN 1 ELSE 0 END +
            CASE WHEN s.reads_pctl      IS NOT NULL THEN 1 ELSE 0 END +
            CASE WHEN s.writes_pctl     IS NOT NULL THEN 1 ELSE 0 END +
            CASE WHEN s.memory_pctl     IS NOT NULL THEN 1 ELSE 0 END +
            CASE WHEN s.executions_pctl IS NOT NULL THEN 1 ELSE 0 END +
            CASE WHEN s.tempdb_pctl     IS NOT NULL THEN 1 ELSE 0 END +
            CASE WHEN s.rows_pctl       IS NOT NULL THEN 1 ELSE 0 END,
            0
        ) >= 0.50
     OR s.has_large_share = 1
    );

    /*@primary_window: remove the rows outside it, and note whether there were any*/
    DECLARE
        @hi_window_removed bit = 0;

    IF @primary_window IS NOT NULL
    BEGIN
        DELETE
            o
        FROM #hi_output AS o
        WHERE NOT EXISTS
        (
            SELECT
                1/0
            WHERE o.primary_window LIKE
                CASE
                    WHEN LOWER(@primary_window COLLATE Latin1_General_100_CI_AS) LIKE N'b%'
                    THEN N'Business%'
                    WHEN LOWER(@primary_window COLLATE Latin1_General_100_CI_AS) LIKE N'o%'
                    THEN N'Off-hours%'
                    WHEN LOWER(@primary_window COLLATE Latin1_General_100_CI_AS) LIKE N'w%'
                    THEN N'Weekend%'
                END
        );

        IF ROWCOUNT_BIG() > 0
        BEGIN
            SELECT
                @hi_window_removed = 1;
        END;
    END;

    IF @troubleshoot_performance = 1
    BEGIN
        SET STATISTICS XML OFF;

        EXECUTE sys.sp_executesql
            @troubleshoot_update,
          N'@current_table nvarchar(100)',
            @current_table;
    END;

    /*
    Step 6b: Workload concentration summary.
    Built from #hi_output, so it counts the rows the detail result shows:
    the score filter and @primary_window are already applied.
    */
    DECLARE
        @hi_surfaced bigint,
        @hi_cpu_pct decimal(5, 1),
        @hi_duration_pct decimal(5, 1),
        @hi_reads_pct decimal(5, 1),
        @hi_writes_pct decimal(5, 1),
        @hi_memory_pct decimal(5, 1),
        @hi_executions_pct decimal(5, 1),
        @hi_tempdb_pct decimal(5, 1),
        @hi_rows_pct decimal(5, 1),
        @hi_max_pct decimal(5, 1),
        @hi_left_out bit = 0,
        @hi_basis nvarchar(200) = N'';

    /*Add up the unrounded numbers of the rows shown, then round once*/
    SELECT
        @hi_surfaced = COUNT_BIG(*),
        @hi_cpu_pct =
            ISNULL(100.0 * SUM(o.total_cpu_ms) / NULLIF(MAX(t.total_cpu_ms), 0), 0),
        @hi_duration_pct =
            ISNULL(100.0 * SUM(o.total_duration_ms) / NULLIF(MAX(t.total_duration_ms), 0), 0),
        @hi_reads_pct =
            ISNULL(100.0 * SUM(o.total_physical_reads_mb) / NULLIF(MAX(t.total_physical_reads_mb), 0), 0),
        @hi_writes_pct =
            ISNULL(100.0 * SUM(o.total_writes_mb) / NULLIF(MAX(t.total_writes_mb), 0), 0),
        @hi_memory_pct =
            ISNULL(100.0 * SUM(o.total_memory_mb) / NULLIF(MAX(t.total_memory_mb), 0), 0),
        @hi_executions_pct =
            ISNULL(100.0 * SUM(CONVERT(float, o.total_executions)) / NULLIF(MAX(t.total_executions), 0), 0),
        /* NULL in every row before SQL Server 2017, and the percent is 0 then */
        @hi_tempdb_pct =
            ISNULL(100.0 * SUM(ISNULL(o.total_tempdb_mb, 0)) / NULLIF(MAX(t.total_tempdb_mb), 0), 0),
        @hi_rows_pct =
            ISNULL(100.0 * SUM(CONVERT(float, o.total_rows)) / NULLIF(MAX(t.total_rows), 0), 0)
    FROM #hi_output AS o
    CROSS JOIN
    (
        SELECT
            total_cpu_ms =
                SUM(qs.total_cpu_ms),
            total_duration_ms =
                SUM(qs.total_duration_ms),
            total_physical_reads_mb =
                SUM(qs.total_physical_reads_mb),
            total_writes_mb =
                SUM(qs.total_writes_mb),
            total_memory_mb =
                SUM(qs.total_memory_mb),
            total_executions =
                SUM(CONVERT(float, qs.total_executions)),
            total_tempdb_mb =
                SUM(qs.total_tempdb_mb),
            total_rows =
                SUM(CONVERT(float, qs.total_rows))
        FROM #hi_query_stats AS qs
    ) AS t;

    /*Did @primary_window or a hash list leave query hashes out?*/
    IF  @hi_window_removed = 1
    OR  EXISTS
    (
        SELECT
            1/0
        FROM #hi_query_stats AS qs
        WHERE NOT EXISTS
        (
            SELECT
                1/0
            FROM #hi_eligible AS e
            WHERE e.query_hash = qs.query_hash
        )
    )
    BEGIN
        SELECT
            @hi_left_out = 1,
            @hi_basis = N' This is based only on the rows shown: @primary_window or a query hash list left other query hashes out.';
    END;

    /*
    The verdict uses the same minimum amounts as the share filter, so one small
    INSERT in a read only workload does not make it Concentrated
    */
    SELECT
        @hi_max_pct = ISNULL(MAX(v.pct), 0)
    FROM
    (
        SELECT
            total_cpu_ms =
                SUM(CONVERT(float, o.total_cpu_ms)),
            total_duration_ms =
                SUM(CONVERT(float, o.total_duration_ms)),
            total_physical_reads_mb =
                SUM(CONVERT(float, o.total_physical_reads_mb)),
            total_writes_mb =
                SUM(CONVERT(float, o.total_writes_mb)),
            total_memory_mb =
                SUM(CONVERT(float, o.total_memory_mb)),
            total_executions =
                SUM(CONVERT(float, o.total_executions)),
            total_tempdb_mb =
                SUM(CONVERT(float, ISNULL(o.total_tempdb_mb, 0))),
            total_rows =
                SUM(CONVERT(float, o.total_rows))
        FROM #hi_output AS o
    ) AS o
    CROSS APPLY
    (
        VALUES
            (@hi_cpu_pct, o.total_cpu_ms, 1000),
            (@hi_duration_pct, o.total_duration_ms, 1000),
            (@hi_reads_pct, o.total_physical_reads_mb, 100),
            (@hi_writes_pct, o.total_writes_mb, 100),
            (@hi_memory_pct, o.total_memory_mb, 100),
            (@hi_executions_pct, o.total_executions, 1000),
            (@hi_tempdb_pct, o.total_tempdb_mb, 100),
            (@hi_rows_pct, o.total_rows, 100000)
    ) AS v (pct, amount, minimum_amount)
    WHERE v.amount >= v.minimum_amount;

    SELECT
        total_query_hashes =
            (SELECT COUNT_BIG(*) FROM #hi_query_stats),
        surfaced_query_hashes = @hi_surfaced,
        top_n_cpu_pct = @hi_cpu_pct,
        top_n_duration_pct = @hi_duration_pct,
        top_n_reads_pct = @hi_reads_pct,
        top_n_writes_pct = @hi_writes_pct,
        top_n_memory_pct = @hi_memory_pct,
        top_n_executions_pct = @hi_executions_pct,
        top_n_tempdb_pct =
            CASE
                WHEN @new = 1
                THEN @hi_tempdb_pct
            END,
        top_n_rows_pct = @hi_rows_pct,
        workload_profile =
            CASE
                WHEN @hi_surfaced = 0
                THEN N'No results'
                WHEN @hi_max_pct >= 50
                THEN N'Concentrated'
                WHEN @hi_max_pct >= 25
                THEN N'Moderate'
                ELSE N'Flat'
            END,
        recommendation =
            CASE
                WHEN NOT EXISTS
                     (
                         SELECT
                             1/0
                         FROM #hi_query_stats AS qs
                     )
                THEN N'No Query Store runtime stats in the time window.'
                WHEN @hi_surfaced = 0
                 AND @hi_window_removed = 1
                THEN N'No detail rows: no query_hash with an impact score of 0.50 or more, or a large share of a total, is in the requested @primary_window. Run without @primary_window to see the others.'
                WHEN @hi_surfaced = 0
                THEN N'No detail rows: no eligible query_hash has an impact score of 0.50 or more, or a large share of a total.'
                WHEN @hi_max_pct >= 50
                THEN N'Tune the surfaced queries for the most impact.' + @hi_basis
                WHEN @hi_max_pct >= 25
                THEN N'Some outliers, but a significant long tail. Tune surfaced queries, then investigate hash sprawl from missing schema prefixes, RECOMPILE hints, or temp table patterns.' + @hi_basis
                WHEN @hi_left_out = 1
                THEN N'No dominant queries among the rows shown.' + @hi_basis
                ELSE N'No dominant queries. Look for forced parameterization opportunities, missing schema prefixes (dbo.Proc vs Proc), temp table patterns causing recompilation, or RECOMPILE hints generating unique plans.'
            END;

    /*
    Step 6c: The latest plan per output query hash, read in one pass.
    The latest plan_id comes from the staging table, so only the
    picked plans are read and decompressed. An apply per output row in
    the final select sorted every staged plan of the hash with its
    plan text to find the latest one, and could read the in-memory
    part of sys.query_store_plan again for every row. The final select
    cannot take OPTION(HASH JOIN) because of its query_sql_text subquery.
    */
    SELECT
        @current_table = 'inserting #hi_plans',
        @sql = @isolation_level;

    IF @troubleshoot_performance = 1
    BEGIN
        EXECUTE sys.sp_executesql
            @troubleshoot_insert,
          N'@current_table nvarchar(100)',
            @current_table;

        SET STATISTICS XML ON;
    END;

    SELECT
        @sql += N'
SELECT
    lp.query_hash,
    qsp.query_plan
FROM
(
    SELECT
        sp.query_hash,
        sp.plan_id,
        n =
            ROW_NUMBER() OVER
            (
                PARTITION BY
                    sp.query_hash
                ORDER BY
                    sp.last_execution_time DESC,
                    sp.plan_id DESC
            )
    FROM #hi_id_staging_plans AS sp
    WHERE EXISTS
    (
        SELECT
            1/0
        FROM #hi_output AS o
        WHERE o.query_hash = sp.query_hash
    )
) AS lp
JOIN ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
  ON qsp.plan_id = lp.plan_id
WHERE lp.n = 1
OPTION(RECOMPILE, HASH JOIN/*sp_QuickieStore own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    INSERT
        #hi_plans WITH (TABLOCK)
    (
        query_hash,
        query_plan
    )
    EXECUTE sys.sp_executesql
        @sql;

    IF @troubleshoot_performance = 1
    BEGIN
        SET STATISTICS XML OFF;

        EXECUTE sys.sp_executesql
            @troubleshoot_update,
          N'@current_table nvarchar(100)',
            @current_table;

        EXECUTE sys.sp_executesql
            @troubleshoot_info,
          N'@sql nvarchar(max),
            @current_table nvarchar(100)',
            @sql,
            @current_table;
    END;

    /*Step 7: Final output with plans*/
    SELECT
        @current_table = 'selecting high impact results',
        @sql = @isolation_level;

    IF @troubleshoot_performance = 1
    BEGIN
        EXECUTE sys.sp_executesql
            @troubleshoot_insert,
          N'@current_table nvarchar(100)',
            @current_table;

        SET STATISTICS XML ON;
    END;

    SELECT
        @sql += N'
SELECT
    database_name =
        @database_name,
    start_date =
        ' +
        CASE
            WHEN @timezone IS NOT NULL
            THEN N'@start_date AT TIME ZONE @timezone'
            ELSE N'SWITCHOFFSET(@start_date, @utc_offset_string)'
        END + N',
    end_date =
        ' +
        CASE
            WHEN @timezone IS NOT NULL
            THEN N'@end_date AT TIME ZONE @timezone'
            ELSE N'SWITCHOFFSET(@end_date, @utc_offset_string)'
        END + N',
    o.primary_window,
    o.object_name,
    query_sql_text =
        (
             SELECT
                 [processing-instruction(query)] =
                     REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                     REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                     REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                         o.query_sql_text COLLATE Latin1_General_BIN2,
                     NCHAR(31),N''?''),NCHAR(30),N''?''),NCHAR(29),N''?''),NCHAR(28),N''?''),NCHAR(27),N''?''),NCHAR(26),N''?''),NCHAR(25),N''?''),NCHAR(24),N''?''),NCHAR(23),N''?''),NCHAR(22),N''?''),
                     NCHAR(21),N''?''),NCHAR(20),N''?''),NCHAR(19),N''?''),NCHAR(18),N''?''),NCHAR(17),N''?''),NCHAR(16),N''?''),NCHAR(15),N''?''),NCHAR(14),N''?''),NCHAR(12),N''?''),
                     NCHAR(11),N''?''),NCHAR(8),N''?''),NCHAR(7),N''?''),NCHAR(6),N''?''),NCHAR(5),N''?''),NCHAR(4),N''?''),NCHAR(3),N''?''),NCHAR(2),N''?''),NCHAR(1),N''?''),NCHAR(0),N''''),
                     NCHAR(65534),N''?''),NCHAR(65535),N''?''), N''?>'', N''? >'')
             FOR XML
                 PATH(N''''),
                 TYPE
        ),
    query_plan =
        TRY_CAST(qp.query_plan AS xml),
    ' +
    CASE
        WHEN @new = 1
         AND @query_store_waits_enabled = 1
        THEN N'o.top_waits,
    '
        ELSE N''
    END + N'o.query_hash,
    o.query_count,
    o.plan_count,
    o.query_id_list,
    o.plan_id_list,
    o.impact_score,
    o.high_signals,
    o.total_executions,
    o.cpu_share,
    o.duration_share,
    o.physical_reads_share,
    o.writes_share,
    o.memory_share,
    o.executions_share,
    o.tempdb_share,
    o.rows_share,
    o.total_cpu_ms,
    o.total_duration_ms,
    o.total_physical_reads_mb,
    o.total_writes_mb,
    o.total_memory_mb,
    o.total_tempdb_mb,
    o.total_rows,
    o.max_dop,
    o.diagnostics,
    o.volatile_metrics,
    o.resource_metrics
FROM #hi_output AS o
LEFT JOIN #hi_plans AS qp
  ON qp.query_hash = o.query_hash
ORDER BY
    o.impact_score DESC,
    ' +
    CASE REPLACE(LOWER(@sort_order COLLATE Latin1_General_100_CI_AS), N'total ', N'')
        WHEN 'duration'       THEN N'o.duration_share'
        WHEN 'physical reads' THEN N'o.physical_reads_share'
        WHEN 'writes'         THEN N'o.writes_share'
        WHEN 'memory'         THEN N'o.memory_share'
        WHEN 'executions'     THEN N'o.executions_share'
        WHEN 'tempdb'         THEN N'o.tempdb_share'
        WHEN 'rows'           THEN N'o.rows_share'
        ELSE N'o.cpu_share'
    END + N' DESC,
    o.query_hash
OPTION(RECOMPILE/*sp_QuickieStore own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    EXECUTE sys.sp_executesql
        @sql,
      N'@database_name sysname,
        @start_date datetimeoffset(7),
        @end_date datetimeoffset(7),
        @utc_offset_string varchar(6),
        @timezone sysname',
        @database_name,
        @start_date,
        @end_date,
        @utc_offset_string,
        @timezone;

    IF @troubleshoot_performance = 1
    BEGIN
        SET STATISTICS XML OFF;

        EXECUTE sys.sp_executesql
            @troubleshoot_update,
          N'@current_table nvarchar(100)',
            @current_table;

        EXECUTE sys.sp_executesql
            @troubleshoot_info,
          N'@sql nvarchar(max),
            @current_table nvarchar(100)',
            @sql,
            @current_table;
    END;

    /*
    This mode returns here, so it shows the Query Store trouble result itself
    */
    IF
    (
        @log_to_table = 0
    AND EXISTS
        (
            SELECT
                1/0
            FROM #query_store_trouble AS qst
        )
    )
    BEGIN
        SELECT
            query_store_trouble =
                 'Query Store may be in a disagreeable state',
            database_name =
                DB_NAME(qst.database_id),
            qst.desired_state_desc,
            qst.actual_state_desc,
            qst.readonly_reason,
            qst.current_storage_size_mb,
            qst.flush_interval_seconds,
            qst.interval_length_minutes,
            qst.max_storage_size_mb,
            qst.stale_query_threshold_days,
            qst.max_plans_per_query,
            qst.query_capture_mode_desc,
            qst.size_based_cleanup_mode_desc
        FROM #query_store_trouble AS qst
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
    END;

    /*Exit: go to DEBUG dump or return*/
    IF @debug = 1
    BEGIN
        GOTO DEBUG;
    END;
    ELSE
    BEGIN
        RETURN;
    END;
END; /*End @find_high_impact*/

/*
Find parameter sensitive queries: plan shapes (query_hash + query_plan_hash)
whose runtime metrics swing wildly across executions of the same plan.
Groups every plan_id that compiled to the same shape, computes a proper
execution-weighted coefficient of variation from the stdev columns, and
ranks shapes by how unpredictable the @sort_order metric is.
*/
IF @find_parameter_sensitive = 1
BEGIN
    /*Create temp tables for parameter sensitivity analysis*/
    CREATE TABLE
        #ps_intervals
    (
        runtime_stats_interval_id bigint NOT NULL
            PRIMARY KEY CLUSTERED
    );

    CREATE TABLE
        #ps_shape_stats
    (
        query_hash binary(8) NOT NULL,
        query_plan_hash binary(8) NOT NULL,
        query_count bigint NOT NULL,
        plan_count bigint NOT NULL,
        last_execution_time datetimeoffset(7) NULL,
        total_executions bigint NOT NULL,
        aborted_executions bigint NOT NULL,
        exception_executions bigint NOT NULL,
        total_cpu_ms decimal(38, 6) NULL,
        min_cpu_ms decimal(38, 6) NULL,
        avg_cpu_ms decimal(38, 6) NULL,
        max_cpu_ms decimal(38, 6) NULL,
        cpu_volatility decimal(19, 4) NULL,
        total_duration_ms decimal(38, 6) NULL,
        min_duration_ms decimal(38, 6) NULL,
        avg_duration_ms decimal(38, 6) NULL,
        max_duration_ms decimal(38, 6) NULL,
        duration_volatility decimal(19, 4) NULL,
        min_rows bigint NULL,
        avg_rows decimal(38, 6) NULL,
        max_rows bigint NULL,
        rows_volatility decimal(19, 4) NULL,
        min_memory_mb decimal(38, 6) NULL,
        avg_memory_mb decimal(38, 6) NULL,
        max_memory_mb decimal(38, 6) NULL,
        memory_volatility decimal(19, 4) NULL,
        min_physical_reads_mb decimal(38, 6) NULL,
        avg_physical_reads_mb decimal(38, 6) NULL,
        max_physical_reads_mb decimal(38, 6) NULL,
        physical_reads_volatility decimal(19, 4) NULL,
        min_writes_mb decimal(38, 6) NULL,
        avg_writes_mb decimal(38, 6) NULL,
        max_writes_mb decimal(38, 6) NULL,
        writes_volatility decimal(19, 4) NULL,
        min_tempdb_mb decimal(38, 6) NULL,
        avg_tempdb_mb decimal(38, 6) NULL,
        max_tempdb_mb decimal(38, 6) NULL,
        tempdb_volatility decimal(19, 4) NULL,
        max_dop bigint NULL,
        PRIMARY KEY CLUSTERED
            (query_hash, query_plan_hash)
    );

    CREATE TABLE
        #ps_query_rollup
    (
        query_hash binary(8) NOT NULL
            PRIMARY KEY CLUSTERED,
        shape_count bigint NOT NULL,
        min_shape_avg_cpu_ms decimal(38, 6) NULL,
        max_shape_avg_cpu_ms decimal(38, 6) NULL
    );

    CREATE TABLE
        #ps_interesting
    (
        query_hash binary(8) NOT NULL,
        query_plan_hash binary(8) NOT NULL,
        one_slow_cpu_execution bit NOT NULL,
        one_slow_ranked_execution bit NOT NULL,
        PRIMARY KEY CLUSTERED
            (query_hash, query_plan_hash)
    );

    CREATE TABLE
        #ps_id_staging
    (
        query_hash binary(8) NOT NULL,
        query_plan_hash binary(8) NOT NULL,
        query_id bigint NOT NULL,
        plan_id bigint NOT NULL,
        query_text_id bigint NOT NULL,
        last_execution_time datetimeoffset(7) NULL,
        PRIMARY KEY CLUSTERED
            (query_hash, query_plan_hash, query_id, plan_id)
    );

    CREATE TABLE
        #ps_representative_text
    (
        query_hash binary(8) NOT NULL,
        query_plan_hash binary(8) NOT NULL,
        query_sql_text nvarchar(max) NULL,
        rn bigint NOT NULL,
        PRIMARY KEY CLUSTERED
            (query_hash, query_plan_hash)
    );

    CREATE TABLE
        #ps_plans
    (
        query_hash binary(8) NOT NULL,
        query_plan_hash binary(8) NOT NULL,
        query_plan nvarchar(max) NULL,
        PRIMARY KEY CLUSTERED
            (query_hash, query_plan_hash)
    );

    CREATE TABLE
        #ps_object_staging
    (
        query_hash binary(8) NOT NULL,
        query_plan_hash binary(8) NOT NULL,
        object_id integer NOT NULL,
        PRIMARY KEY CLUSTERED
            (query_hash, query_plan_hash, object_id)
    );

    CREATE TABLE
        #ps_wait_staging
    (
        query_hash binary(8) NOT NULL,
        query_plan_hash binary(8) NOT NULL,
        wait_category_desc nvarchar(60) NOT NULL,
        total_wait_ms decimal(38, 6) NOT NULL,
        rn bigint NOT NULL,
        PRIMARY KEY CLUSTERED
            (query_hash, query_plan_hash, rn)
    );

    CREATE TABLE
        #ps_shape_waits
    (
        query_hash binary(8) NOT NULL,
        query_plan_hash binary(8) NOT NULL,
        top_waits nvarchar(max) NULL,
        PRIMARY KEY CLUSTERED
            (query_hash, query_plan_hash)
    );

    CREATE TABLE
        #ps_variant_flags
    (
        query_hash binary(8) NOT NULL,
        query_plan_hash binary(8) NOT NULL,
        has_variants bit NOT NULL,
        PRIMARY KEY CLUSTERED
            (query_hash, query_plan_hash)
    );

    CREATE TABLE
        #ps_identifiers
    (
        query_hash binary(8) NOT NULL,
        query_plan_hash binary(8) NOT NULL,
        query_id_list nvarchar(max) NULL,
        plan_id_list nvarchar(max) NULL,
        object_name nvarchar(500) NULL,
        PRIMARY KEY CLUSTERED
            (query_hash, query_plan_hash)
    );

    CREATE TABLE
        #ps_output
    (
        object_name nvarchar(500) NULL,
        query_sql_text nvarchar(max) NULL,
        top_waits nvarchar(max) NULL,
        query_hash binary(8) NOT NULL,
        query_plan_hash binary(8) NOT NULL,
        query_count bigint NOT NULL,
        plan_count bigint NOT NULL,
        shapes_for_query_hash bigint NOT NULL,
        query_id_list nvarchar(max) NULL,
        plan_id_list nvarchar(max) NULL,
        ranked_on nvarchar(40) NOT NULL,
        volatility_score decimal(19, 4) NULL,
        signals nvarchar(4000) NULL,
        total_executions bigint NOT NULL,
        aborted_executions bigint NOT NULL,
        exception_executions bigint NOT NULL,
        min_cpu_ms decimal(38, 6) NULL,
        avg_cpu_ms decimal(38, 6) NULL,
        max_cpu_ms decimal(38, 6) NULL,
        cpu_volatility decimal(19, 4) NULL,
        min_duration_ms decimal(38, 6) NULL,
        avg_duration_ms decimal(38, 6) NULL,
        max_duration_ms decimal(38, 6) NULL,
        duration_volatility decimal(19, 4) NULL,
        min_rows bigint NULL,
        avg_rows decimal(38, 6) NULL,
        max_rows bigint NULL,
        rows_volatility decimal(19, 4) NULL,
        last_execution_time datetimeoffset(7) NULL,
        variance_metrics xml NULL,
        one_slow_ranked_execution bit NOT NULL,
        sort_value float NULL,
        PRIMARY KEY CLUSTERED
            (query_hash, query_plan_hash)
    );

    /*
    Local knobs: minimum executions for variance to mean anything,
    and which metric's volatility ranks the results
    */
    DECLARE
        @ps_min_executions bigint =
            ISNULL(@execution_count, 2),
        @ps_rank_metric nvarchar(20) =
            CASE
                WHEN @sort_order IN
                     (
                         'duration',
                         'physical reads',
                         'writes',
                         'memory',
                         'rows'
                     )
                THEN @sort_order
                WHEN @sort_order = 'tempdb'
                 AND @new = 1
                THEN @sort_order
                ELSE N'cpu'
            END;

    /*
    The hash-based include and ignore lists apply in this mode, because
    plan shapes are keyed by the same columns (query_hash + query_plan_hash).
    The main filter-processing section is never reached from here (this mode
    returns at the end of its block), so the lists are parsed locally with
    the same splitter. The id-based lists and text filters do not apply:
    shapes aggregate across query and plan ids.
    */
    IF
    (
       @include_query_hashes IS NOT NULL
    OR @ignore_query_hashes  IS NOT NULL
    OR @include_plan_hashes  IS NOT NULL
    OR @ignore_plan_hashes   IS NOT NULL
    )
    BEGIN
        SELECT
            @include_query_hashes =
                REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                LTRIM(RTRIM(@include_query_hashes)),
                CHAR(10), N' '), CHAR(13), N' '),
                NCHAR(10), N' '), NCHAR(13), N' '),
                NCHAR(9), N' '),
            @ignore_query_hashes =
                REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                LTRIM(RTRIM(@ignore_query_hashes)),
                CHAR(10), N' '), CHAR(13), N' '),
                NCHAR(10), N' '), NCHAR(13), N' '),
                NCHAR(9), N' '),
            @include_plan_hashes =
                REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                LTRIM(RTRIM(@include_plan_hashes)),
                CHAR(10), N' '), CHAR(13), N' '),
                NCHAR(10), N' '), NCHAR(13), N' '),
                NCHAR(9), N' '),
            @ignore_plan_hashes =
                REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                LTRIM(RTRIM(@ignore_plan_hashes)),
                CHAR(10), N' '), CHAR(13), N' '),
                NCHAR(10), N' '), NCHAR(13), N' '),
                NCHAR(9), N' ');

        IF @include_query_hashes IS NOT NULL
        BEGIN
            INSERT
                #include_query_hashes WITH (TABLOCK)
            (
                query_hash_s
            )
            EXECUTE sys.sp_executesql
                @string_split_strings,
              N'@ids nvarchar(4000)',
                @include_query_hashes;
        END;

        IF @ignore_query_hashes IS NOT NULL
        BEGIN
            INSERT
                #ignore_query_hashes WITH (TABLOCK)
            (
                query_hash_s
            )
            EXECUTE sys.sp_executesql
                @string_split_strings,
              N'@ids nvarchar(4000)',
                @ignore_query_hashes;
        END;

        IF @include_plan_hashes IS NOT NULL
        BEGIN
            INSERT
                #include_plan_hashes WITH (TABLOCK)
            (
                plan_hash_s
            )
            EXECUTE sys.sp_executesql
                @string_split_strings,
              N'@ids nvarchar(4000)',
                @include_plan_hashes;
        END;

        IF @ignore_plan_hashes IS NOT NULL
        BEGIN
            INSERT
                #ignore_plan_hashes WITH (TABLOCK)
            (
                plan_hash_s
            )
            EXECUTE sys.sp_executesql
                @string_split_strings,
              N'@ids nvarchar(4000)',
                @ignore_plan_hashes;
        END;
    END;

    /*Step 1a: Stage interval IDs for the time window*/
    SELECT
        @current_table = 'inserting #ps_intervals',
        @sql = @isolation_level;

    IF @troubleshoot_performance = 1
    BEGIN
        EXECUTE sys.sp_executesql
            @troubleshoot_insert,
          N'@current_table nvarchar(100)',
            @current_table;

        SET STATISTICS XML ON;
    END;

    SELECT
        @sql += N'
SELECT
    qsrsi.runtime_stats_interval_id
FROM ' + @database_name_quoted + N'.sys.query_store_runtime_stats_interval AS qsrsi
WHERE qsrsi.end_time   >  @start_date
AND   qsrsi.start_time <  @end_date
OPTION(RECOMPILE/*sp_QuickieStore own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    INSERT
        #ps_intervals WITH (TABLOCK)
    (
        runtime_stats_interval_id
    )
    EXECUTE sys.sp_executesql
        @sql,
      N'@start_date datetimeoffset(7),
        @end_date datetimeoffset(7)',
        @start_date,
        @end_date;

    IF @troubleshoot_performance = 1
    BEGIN
        SET STATISTICS XML OFF;

        EXECUTE sys.sp_executesql
            @troubleshoot_update,
          N'@current_table nvarchar(100)',
            @current_table;

        EXECUTE sys.sp_executesql
            @troubleshoot_info,
          N'@sql nvarchar(max),
            @current_table nvarchar(100)',
            @sql,
            @current_table;
    END;

    /*
    Step 1b: Aggregate runtime stats to plan shape level.
    Only regular executions (execution_type = 0) feed the statistics,
    because aborted executions have truncated metrics that poison
    min/max and stdev; they get counted separately instead.
    The variance combination is the standard execution-weighted
    formula: combined variance = SUM(n * (stdev^2 + avg^2)) / SUM(n)
    minus the square of the combined average, computed in float
    because the native microsecond values squared overflow decimals.
    One group per execution type, and only the regular one is kept: a CASE for
    the type in each aggregate hands it NULLs, and that sends a warning.
    */
    SELECT
        @current_table = 'inserting #ps_shape_stats',
        @sql = @isolation_level;

    IF @troubleshoot_performance = 1
    BEGIN
        EXECUTE sys.sp_executesql
            @troubleshoot_insert,
          N'@current_table nvarchar(100)',
            @current_table;

        SET STATISTICS XML ON;
    END;

    SELECT
        @sql += N'
SELECT
    x.query_hash,
    x.query_plan_hash,
    x.query_count,
    x.plan_count,
    x.last_execution_time,
    total_executions = x.n,
    x.aborted_executions,
    x.exception_executions,
    total_cpu_ms =
        CONVERT(decimal(38, 6), x.cpu_sum / 1000.0),
    min_cpu_ms =
        CONVERT(decimal(38, 6), x.cpu_min / 1000.0),
    avg_cpu_ms =
        CONVERT(decimal(38, 6), x.cpu_sum / v.n_float / 1000.0),
    max_cpu_ms =
        CONVERT(decimal(38, 6), x.cpu_max / 1000.0),
    cpu_volatility =
        CONVERT
        (
            decimal(19, 4),
            SQRT
            (
                CASE
                    WHEN (x.cpu_ex2 / v.n_float) - POWER(x.cpu_sum / v.n_float, 2) < 0
                    THEN 0
                    ELSE (x.cpu_ex2 / v.n_float) - POWER(x.cpu_sum / v.n_float, 2)
                END
            ) /
            NULLIF(x.cpu_sum / v.n_float, 0)
        ),
    total_duration_ms =
        CONVERT(decimal(38, 6), x.duration_sum / 1000.0),
    min_duration_ms =
        CONVERT(decimal(38, 6), x.duration_min / 1000.0),
    avg_duration_ms =
        CONVERT(decimal(38, 6), x.duration_sum / v.n_float / 1000.0),
    max_duration_ms =
        CONVERT(decimal(38, 6), x.duration_max / 1000.0),
    duration_volatility =
        CONVERT
        (
            decimal(19, 4),
            SQRT
            (
                CASE
                    WHEN (x.duration_ex2 / v.n_float) - POWER(x.duration_sum / v.n_float, 2) < 0
                    THEN 0
                    ELSE (x.duration_ex2 / v.n_float) - POWER(x.duration_sum / v.n_float, 2)
                END
            ) /
            NULLIF(x.duration_sum / v.n_float, 0)
        ),
    min_rows =
        CONVERT(bigint, x.rows_min),
    avg_rows =
        CONVERT(decimal(38, 6), x.rows_sum / v.n_float),
    max_rows =
        CONVERT(bigint, x.rows_max),
    rows_volatility =
        CONVERT
        (
            decimal(19, 4),
            SQRT
            (
                CASE
                    WHEN (x.rows_ex2 / v.n_float) - POWER(x.rows_sum / v.n_float, 2) < 0
                    THEN 0
                    ELSE (x.rows_ex2 / v.n_float) - POWER(x.rows_sum / v.n_float, 2)
                END
            ) /
            NULLIF(x.rows_sum / v.n_float, 0)
        ),
    min_memory_mb =
        CONVERT(decimal(38, 6), x.memory_min * 8.0 / 1024.0),
    avg_memory_mb =
        CONVERT(decimal(38, 6), x.memory_sum / v.n_float * 8.0 / 1024.0),
    max_memory_mb =
        CONVERT(decimal(38, 6), x.memory_max * 8.0 / 1024.0),
    memory_volatility =
        CONVERT
        (
            decimal(19, 4),
            SQRT
            (
                CASE
                    WHEN (x.memory_ex2 / v.n_float) - POWER(x.memory_sum / v.n_float, 2) < 0
                    THEN 0
                    ELSE (x.memory_ex2 / v.n_float) - POWER(x.memory_sum / v.n_float, 2)
                END
            ) /
            NULLIF(x.memory_sum / v.n_float, 0)
        ),
    min_physical_reads_mb =
        CONVERT(decimal(38, 6), x.physical_reads_min * 8.0 / 1024.0),
    avg_physical_reads_mb =
        CONVERT(decimal(38, 6), x.physical_reads_sum / v.n_float * 8.0 / 1024.0),
    max_physical_reads_mb =
        CONVERT(decimal(38, 6), x.physical_reads_max * 8.0 / 1024.0),
    physical_reads_volatility =
        CONVERT
        (
            decimal(19, 4),
            SQRT
            (
                CASE
                    WHEN (x.physical_reads_ex2 / v.n_float) - POWER(x.physical_reads_sum / v.n_float, 2) < 0
                    THEN 0
                    ELSE (x.physical_reads_ex2 / v.n_float) - POWER(x.physical_reads_sum / v.n_float, 2)
                END
            ) /
            NULLIF(x.physical_reads_sum / v.n_float, 0)
        ),
    min_writes_mb =
        CONVERT(decimal(38, 6), x.writes_min * 8.0 / 1024.0),
    avg_writes_mb =
        CONVERT(decimal(38, 6), x.writes_sum / v.n_float * 8.0 / 1024.0),
    max_writes_mb =
        CONVERT(decimal(38, 6), x.writes_max * 8.0 / 1024.0),
    writes_volatility =
        CONVERT
        (
            decimal(19, 4),
            SQRT
            (
                CASE
                    WHEN (x.writes_ex2 / v.n_float) - POWER(x.writes_sum / v.n_float, 2) < 0
                    THEN 0
                    ELSE (x.writes_ex2 / v.n_float) - POWER(x.writes_sum / v.n_float, 2)
                END
            ) /
            NULLIF(x.writes_sum / v.n_float, 0)
        ),
    min_tempdb_mb =
        CONVERT(decimal(38, 6), x.tempdb_min * 8.0 / 1024.0),
    avg_tempdb_mb =
        CONVERT(decimal(38, 6), x.tempdb_sum / v.n_float * 8.0 / 1024.0),
    max_tempdb_mb =
        CONVERT(decimal(38, 6), x.tempdb_max * 8.0 / 1024.0),
    tempdb_volatility =
        CONVERT
        (
            decimal(19, 4),
            SQRT
            (
                CASE
                    WHEN (x.tempdb_ex2 / v.n_float) - POWER(x.tempdb_sum / v.n_float, 2) < 0
                    THEN 0
                    ELSE (x.tempdb_ex2 / v.n_float) - POWER(x.tempdb_sum / v.n_float, 2)
                END
            ) /
            NULLIF(x.tempdb_sum / v.n_float, 0)
        ),
    x.max_dop
FROM
(
    SELECT
        qsq.query_hash,
        qsp.query_plan_hash,
        qsrs.execution_type,
        query_count =
            COUNT_BIG(DISTINCT qsp.query_id),
        plan_count =
            COUNT_BIG(DISTINCT qsp.plan_id),
        last_execution_time =
            MAX(qsrs.last_execution_time),
        n =
            SUM(qsrs.count_executions),
        aborted_executions =
            SUM(SUM(CASE WHEN qsrs.execution_type = 3 THEN qsrs.count_executions ELSE 0 END)) OVER
            (
                PARTITION BY
                    qsq.query_hash,
                    qsp.query_plan_hash
            ),
        exception_executions =
            SUM(SUM(CASE WHEN qsrs.execution_type = 4 THEN qsrs.count_executions ELSE 0 END)) OVER
            (
                PARTITION BY
                    qsq.query_hash,
                    qsp.query_plan_hash
            ),
        cpu_sum =
            SUM(qsrs.avg_cpu_time * qsrs.count_executions),
        cpu_ex2 =
            SUM(qsrs.count_executions * (qsrs.stdev_cpu_time * qsrs.stdev_cpu_time + qsrs.avg_cpu_time * qsrs.avg_cpu_time)),
        cpu_min =
            MIN(qsrs.min_cpu_time),
        cpu_max =
            MAX(qsrs.max_cpu_time),
        duration_sum =
            SUM(qsrs.avg_duration * qsrs.count_executions),
        duration_ex2 =
            SUM(qsrs.count_executions * (qsrs.stdev_duration * qsrs.stdev_duration + qsrs.avg_duration * qsrs.avg_duration)),
        duration_min =
            MIN(qsrs.min_duration),
        duration_max =
            MAX(qsrs.max_duration),
        rows_sum =
            SUM(qsrs.avg_rowcount * qsrs.count_executions),
        rows_ex2 =
            SUM(qsrs.count_executions * (qsrs.stdev_rowcount * qsrs.stdev_rowcount + qsrs.avg_rowcount * qsrs.avg_rowcount)),
        rows_min =
            MIN(qsrs.min_rowcount),
        rows_max =
            MAX(qsrs.max_rowcount),
        memory_sum =
            SUM(qsrs.avg_query_max_used_memory * qsrs.count_executions),
        memory_ex2 =
            SUM(qsrs.count_executions * (qsrs.stdev_query_max_used_memory * qsrs.stdev_query_max_used_memory + qsrs.avg_query_max_used_memory * qsrs.avg_query_max_used_memory)),
        memory_min =
            MIN(qsrs.min_query_max_used_memory),
        memory_max =
            MAX(qsrs.max_query_max_used_memory),
        physical_reads_sum =
            SUM(qsrs.avg_physical_io_reads * qsrs.count_executions),
        physical_reads_ex2 =
            SUM(qsrs.count_executions * (qsrs.stdev_physical_io_reads * qsrs.stdev_physical_io_reads + qsrs.avg_physical_io_reads * qsrs.avg_physical_io_reads)),
        physical_reads_min =
            MIN(qsrs.min_physical_io_reads),
        physical_reads_max =
            MAX(qsrs.max_physical_io_reads),
        writes_sum =
            SUM(qsrs.avg_logical_io_writes * qsrs.count_executions),
        writes_ex2 =
            SUM(qsrs.count_executions * (qsrs.stdev_logical_io_writes * qsrs.stdev_logical_io_writes + qsrs.avg_logical_io_writes * qsrs.avg_logical_io_writes)),
        writes_min =
            MIN(qsrs.min_logical_io_writes),
        writes_max =
            MAX(qsrs.max_logical_io_writes),' +
    CASE
        WHEN @new = 1
        THEN N'
        tempdb_sum =
            SUM(qsrs.avg_tempdb_space_used * qsrs.count_executions),
        tempdb_ex2 =
            SUM(qsrs.count_executions * (qsrs.stdev_tempdb_space_used * qsrs.stdev_tempdb_space_used + qsrs.avg_tempdb_space_used * qsrs.avg_tempdb_space_used)),
        tempdb_min =
            MIN(qsrs.min_tempdb_space_used),
        tempdb_max =
            MAX(qsrs.max_tempdb_space_used),'
        ELSE N'
        /*NULL, not 0: a zero would render in variance_metrics as a real
          measurement of no tempdb use, when the truth is the columns
          do not exist before 2017. NULL attributes drop out of the XML.*/
        tempdb_sum =
            CONVERT(float, NULL),
        tempdb_ex2 =
            CONVERT(float, NULL),
        tempdb_min =
            CONVERT(float, NULL),
        tempdb_max =
            CONVERT(float, NULL),'
    END + N'
        max_dop =
            MAX(qsrs.max_dop)
    FROM ' + @database_name_quoted + N'.sys.query_store_runtime_stats AS qsrs
    JOIN ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
        ON qsp.plan_id = qsrs.plan_id
    JOIN ' + @database_name_quoted + N'.sys.query_store_query AS qsq
        ON qsq.query_id = qsp.query_id
    WHERE EXISTS
    (
        SELECT
            1/0
        FROM #ps_intervals AS pi
        WHERE pi.runtime_stats_interval_id = qsrs.runtime_stats_interval_id
    )
    AND NOT EXISTS
    (
        SELECT
            1/0
        FROM #maintenance_plans AS mp
        WHERE mp.plan_id = qsrs.plan_id
    )
    GROUP BY
        qsq.query_hash,
        qsp.query_plan_hash,
        qsrs.execution_type
) AS x
CROSS APPLY
(
    VALUES
        /* NULLIF: a group that WHERE removes can have 0 executions */
        (CONVERT(float, NULLIF(x.n, 0)))
) AS v (n_float)
WHERE x.execution_type = 0
AND   x.n > 0
OPTION(RECOMPILE, HASH JOIN/*sp_QuickieStore own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    INSERT
        #ps_shape_stats WITH (TABLOCK)
    (
        query_hash,
        query_plan_hash,
        query_count,
        plan_count,
        last_execution_time,
        total_executions,
        aborted_executions,
        exception_executions,
        total_cpu_ms,
        min_cpu_ms,
        avg_cpu_ms,
        max_cpu_ms,
        cpu_volatility,
        total_duration_ms,
        min_duration_ms,
        avg_duration_ms,
        max_duration_ms,
        duration_volatility,
        min_rows,
        avg_rows,
        max_rows,
        rows_volatility,
        min_memory_mb,
        avg_memory_mb,
        max_memory_mb,
        memory_volatility,
        min_physical_reads_mb,
        avg_physical_reads_mb,
        max_physical_reads_mb,
        physical_reads_volatility,
        min_writes_mb,
        avg_writes_mb,
        max_writes_mb,
        writes_volatility,
        min_tempdb_mb,
        avg_tempdb_mb,
        max_tempdb_mb,
        tempdb_volatility,
        max_dop
    )
    EXECUTE sys.sp_executesql
        @sql;

    IF @troubleshoot_performance = 1
    BEGIN
        SET STATISTICS XML OFF;

        EXECUTE sys.sp_executesql
            @troubleshoot_update,
          N'@current_table nvarchar(100)',
            @current_table;

        EXECUTE sys.sp_executesql
            @troubleshoot_info,
          N'@sql nvarchar(max),
            @current_table nvarchar(100)',
            @sql,
            @current_table;
    END;

    /*Step 2: Roll up shape counts and average divergence per query_hash (static SQL)*/
    INSERT
        #ps_query_rollup WITH (TABLOCK)
    (
        query_hash,
        shape_count,
        min_shape_avg_cpu_ms,
        max_shape_avg_cpu_ms
    )
    SELECT
        ps.query_hash,
        shape_count =
            COUNT_BIG(*),
        min_shape_avg_cpu_ms =
            MIN(ps.avg_cpu_ms),
        max_shape_avg_cpu_ms =
            MAX(ps.avg_cpu_ms)
    FROM #ps_shape_stats AS ps
    GROUP BY
        ps.query_hash;

    /*
    Step 3: Pick the top N shapes by the volatility of the ranking metric,
    weighted by the log of the total work the shape did in the window, and by
    the log of its average, which is the size of one execution.
    The coefficient of variation alone is scale-blind: a 3ms query that
    sometimes hits 60ms would outrank a 2 second query that sometimes hits
    40 seconds. Total work alone does not fix that, because a tiny query that
    runs very often has a lot of it. So a shape has to be volatile, do a lot
    of work, and do it in executions of some size to rank high. The size of
    one execution counts on a quiet system too.
    The average is a float, so that a very small one does not become 0.
    The sort_value of step 6 has the same expression: keep the two equal.
    The noise floors keep trivia out: a shape must have enough executions
    for variance to mean anything, and must have done a measurable amount
    of work at least once. @duration_ms takes over the work floor when set.
    The hash-based include and ignore lists filter here, before the top-N.

    A shape whose swing comes from one slow execution among thousands sorts
    last: a statistics update or a cold read gives the same numbers.
    executions * variance / (max - average)^2 is about 1 when one execution
    explains all of the variance, and 0 when there is no variance. Every other
    slow execution adds the square of its share: one at half the excess of the
    slowest adds 0.25, and one at a tenth adds 0.01. So the limit is close to 1:
    at 1.25, 24 executions at a tenth of the slowest would count as nothing.
    Under 1,000 executions, a rare slow value can be real sensitivity.
    */
    INSERT
        #ps_interesting WITH (TABLOCK)
    (
        query_hash,
        query_plan_hash,
        one_slow_cpu_execution,
        one_slow_ranked_execution
    )
    SELECT TOP (@top)
        ps.query_hash,
        ps.query_plan_hash,
        sf.one_slow_cpu_execution,
        sf.one_slow_ranked_execution
    FROM #ps_shape_stats AS ps
    CROSS APPLY
    (
        SELECT
            cpu_slow_executions =
                ps.total_executions *
                POWER(CONVERT(float, ps.cpu_volatility) * ps.avg_cpu_ms, 2) /
                NULLIF(POWER(CONVERT(float, ps.max_cpu_ms) - ps.avg_cpu_ms, 2), 0),
            ranked_slow_executions =
                ps.total_executions *
                POWER(rm.volatility * rm.average, 2) /
                NULLIF(POWER(rm.maximum - rm.average, 2), 0)
        FROM
        (
            SELECT
                volatility =
                    CONVERT
                    (
                        float,
                        CASE @ps_rank_metric
                            WHEN N'duration' THEN ps.duration_volatility
                            WHEN N'physical reads' THEN ps.physical_reads_volatility
                            WHEN N'writes' THEN ps.writes_volatility
                            WHEN N'memory' THEN ps.memory_volatility
                            WHEN N'rows' THEN ps.rows_volatility
                            WHEN N'tempdb' THEN ps.tempdb_volatility
                            ELSE ps.cpu_volatility
                        END
                    ),
                average =
                    CONVERT
                    (
                        float,
                        CASE @ps_rank_metric
                            WHEN N'duration' THEN ps.avg_duration_ms
                            WHEN N'physical reads' THEN ps.avg_physical_reads_mb
                            WHEN N'writes' THEN ps.avg_writes_mb
                            WHEN N'memory' THEN ps.avg_memory_mb
                            WHEN N'rows' THEN ps.avg_rows
                            WHEN N'tempdb' THEN ps.avg_tempdb_mb
                            ELSE ps.avg_cpu_ms
                        END
                    ),
                maximum =
                    CASE @ps_rank_metric
                        WHEN N'duration' THEN CONVERT(float, ps.max_duration_ms)
                        WHEN N'physical reads' THEN CONVERT(float, ps.max_physical_reads_mb)
                        WHEN N'writes' THEN CONVERT(float, ps.max_writes_mb)
                        WHEN N'memory' THEN CONVERT(float, ps.max_memory_mb)
                        WHEN N'rows' THEN CONVERT(float, ps.max_rows)
                        WHEN N'tempdb' THEN CONVERT(float, ps.max_tempdb_mb)
                        ELSE CONVERT(float, ps.max_cpu_ms)
                    END
        ) AS rm
    ) AS se
    CROSS APPLY
    (
        SELECT
            one_slow_cpu_execution =
                CASE
                    WHEN ps.total_executions >= 1000
                    AND  se.cpu_slow_executions >= 0.5
                    AND  se.cpu_slow_executions < 1.05
                    THEN 1
                    ELSE 0
                END,
            one_slow_ranked_execution =
                CASE
                    WHEN ps.total_executions >= 1000
                    AND  se.ranked_slow_executions >= 0.5
                    AND  se.ranked_slow_executions < 1.05
                    THEN 1
                    ELSE 0
                END
    ) AS sf
    WHERE ps.total_executions >= @ps_min_executions
    AND
    (
        (
             @duration_ms IS NOT NULL
         AND ps.max_duration_ms >= @duration_ms
        )
     OR
        (
             @duration_ms IS NULL
         AND
            (
                ps.max_cpu_ms >= 10
             OR ps.max_duration_ms >= 100
            )
        )
    )
    AND
    (
        NOT EXISTS
        (
            SELECT
                1/0
            FROM #include_query_hashes AS iqh
        )
     OR EXISTS
        (
            SELECT
                1/0
            FROM #include_query_hashes AS iqh
            WHERE iqh.query_hash = ps.query_hash
        )
    )
    AND
    (
        NOT EXISTS
        (
            SELECT
                1/0
            FROM #include_plan_hashes AS iph
        )
     OR EXISTS
        (
            SELECT
                1/0
            FROM #include_plan_hashes AS iph
            WHERE iph.plan_hash = ps.query_plan_hash
        )
    )
    AND NOT EXISTS
    (
        SELECT
            1/0
        FROM #ignore_query_hashes AS igh
        WHERE igh.query_hash = ps.query_hash
    )
    AND NOT EXISTS
    (
        SELECT
            1/0
        FROM #ignore_plan_hashes AS igp
        WHERE igp.plan_hash = ps.query_plan_hash
    )
    ORDER BY
        sf.one_slow_ranked_execution,
        CASE @ps_rank_metric
            WHEN N'duration' THEN ps.duration_volatility
            WHEN N'physical reads' THEN ps.physical_reads_volatility
            WHEN N'writes' THEN ps.writes_volatility
            WHEN N'memory' THEN ps.memory_volatility
            WHEN N'rows' THEN ps.rows_volatility
            WHEN N'tempdb' THEN ps.tempdb_volatility
            ELSE ps.cpu_volatility
        END *
        LOG10
        (
            10. +
            ISNULL
            (
                CASE @ps_rank_metric
                    WHEN N'duration' THEN ps.total_duration_ms
                    WHEN N'physical reads' THEN ps.avg_physical_reads_mb * ps.total_executions
                    WHEN N'writes' THEN ps.avg_writes_mb * ps.total_executions
                    WHEN N'memory' THEN ps.avg_memory_mb * ps.total_executions
                    WHEN N'rows' THEN ps.avg_rows * ps.total_executions
                    WHEN N'tempdb' THEN ps.avg_tempdb_mb * ps.total_executions
                    ELSE ps.total_cpu_ms
                END,
                0.
            )
        ) *
        LOG10
        (
            1. +
            ISNULL
            (
                CONVERT
                (
                    float,
                    CASE @ps_rank_metric
                        WHEN N'duration' THEN ps.avg_duration_ms
                        WHEN N'physical reads' THEN ps.avg_physical_reads_mb
                        WHEN N'writes' THEN ps.avg_writes_mb
                        WHEN N'memory' THEN ps.avg_memory_mb
                        WHEN N'rows' THEN ps.avg_rows
                        WHEN N'tempdb' THEN ps.avg_tempdb_mb
                        ELSE ps.avg_cpu_ms
                    END
                ),
                0.
            )
        ) DESC,
        ps.total_cpu_ms DESC,
        ps.query_hash,
        ps.query_plan_hash;

    /*Step 3b: Shape volatility summary, returned before the details*/
    SELECT
        total_shapes =
            (
                SELECT
                    COUNT_BIG(*)
                FROM #ps_shape_stats AS ps
            ),
        shapes_past_floors =
            (
                SELECT
                    COUNT_BIG(*)
                FROM #ps_shape_stats AS ps
                WHERE ps.total_executions >= @ps_min_executions
                AND
                (
                    (
                         @duration_ms IS NOT NULL
                     AND ps.max_duration_ms >= @duration_ms
                    )
                 OR
                    (
                         @duration_ms IS NULL
                     AND
                        (
                            ps.max_cpu_ms >= 10
                         OR ps.max_duration_ms >= 100
                        )
                    )
                )
            ),
        surfaced_shapes =
            (
                SELECT
                    COUNT_BIG(*)
                FROM #ps_interesting AS i
            ),
        multi_shape_query_hashes =
            (
                SELECT
                    COUNT_BIG(*)
                FROM #ps_query_rollup AS qr
                WHERE qr.shape_count > 1
            ),
        wait_stats =
            CASE
                WHEN @new = 0
                THEN N'top_waits is not available before SQL Server 2017; the column is omitted'
                WHEN @query_store_waits_enabled = 0
                THEN N'query store wait stats capture is off for this database; the top_waits column is omitted'
                ELSE N'top_waits shows the top 3 wait categories per shape'
            END,
        ranked_on =
            @ps_rank_metric + N' volatility, work-weighted';

    /*
    Step 4: Stage query and plan ids for the interesting shapes.
    Window-scoped to regular executions so the id lists agree with
    query_count and plan_count in the shape statistics.
    */
    SELECT
        @current_table = 'inserting #ps_id_staging',
        @sql = @isolation_level;

    IF @troubleshoot_performance = 1
    BEGIN
        EXECUTE sys.sp_executesql
            @troubleshoot_insert,
          N'@current_table nvarchar(100)',
            @current_table;

        SET STATISTICS XML ON;
    END;

    SELECT
        @sql += N'
SELECT DISTINCT
    qsq.query_hash,
    qsp.query_plan_hash,
    qsp.query_id,
    qsp.plan_id,
    qsq.query_text_id,
    qsp.last_execution_time
FROM ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
JOIN ' + @database_name_quoted + N'.sys.query_store_query AS qsq
    ON qsq.query_id = qsp.query_id
JOIN #ps_interesting AS i
    ON  i.query_hash = qsq.query_hash
    AND i.query_plan_hash = qsp.query_plan_hash
WHERE EXISTS
(
    SELECT
        1/0
    FROM ' + @database_name_quoted + N'.sys.query_store_runtime_stats AS qsrs
    JOIN #ps_intervals AS pi
        ON pi.runtime_stats_interval_id = qsrs.runtime_stats_interval_id
    WHERE qsrs.plan_id = qsp.plan_id
    AND   qsrs.execution_type = 0
)
OPTION(RECOMPILE/*sp_QuickieStore own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    INSERT
        #ps_id_staging WITH (TABLOCK)
    (
        query_hash,
        query_plan_hash,
        query_id,
        plan_id,
        query_text_id,
        last_execution_time
    )
    EXECUTE sys.sp_executesql
        @sql;

    IF @troubleshoot_performance = 1
    BEGIN
        SET STATISTICS XML OFF;

        EXECUTE sys.sp_executesql
            @troubleshoot_update,
          N'@current_table nvarchar(100)',
            @current_table;

        EXECUTE sys.sp_executesql
            @troubleshoot_info,
          N'@sql nvarchar(max),
            @current_table nvarchar(100)',
            @sql,
            @current_table;
    END;

    /*
    Step 4b: Representative query text per shape (the most-executed query_id in the window).
    query_text_id comes from the staging table, so this does not read
    sys.query_store_query, whose in-memory part nested loops read again
    for every staged row, about 14 ms each.
    */
    SELECT
        @current_table = 'inserting #ps_representative_text',
        @sql = @isolation_level;

    IF @troubleshoot_performance = 1
    BEGIN
        EXECUTE sys.sp_executesql
            @troubleshoot_insert,
          N'@current_table nvarchar(100)',
            @current_table;

        SET STATISTICS XML ON;
    END;

    SELECT
        @sql += N'
SELECT
    ranked.query_hash,
    ranked.query_plan_hash,
    qsqt.query_sql_text,
    ranked.rn
FROM
(
    SELECT
        s.query_hash,
        s.query_plan_hash,
        s.query_text_id,
        rn =
            ROW_NUMBER() OVER
            (
                PARTITION BY
                    s.query_hash,
                    s.query_plan_hash
                ORDER BY
                    SUM(qsrs.count_executions) DESC,
                    s.query_text_id
            )
    FROM #ps_id_staging AS s
    JOIN ' + @database_name_quoted + N'.sys.query_store_runtime_stats AS qsrs
        ON qsrs.plan_id = s.plan_id
    WHERE EXISTS
    (
        SELECT
            1/0
        FROM #ps_intervals AS pi
        WHERE pi.runtime_stats_interval_id = qsrs.runtime_stats_interval_id
    )
    AND qsrs.execution_type = 0
    GROUP BY
        s.query_hash,
        s.query_plan_hash,
        s.query_text_id
) AS ranked
JOIN ' + @database_name_quoted + N'.sys.query_store_query_text AS qsqt
    ON qsqt.query_text_id = ranked.query_text_id
WHERE ranked.rn = 1
OPTION(RECOMPILE/*sp_QuickieStore own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    INSERT
        #ps_representative_text WITH (TABLOCK)
    (
        query_hash,
        query_plan_hash,
        query_sql_text,
        rn
    )
    EXECUTE sys.sp_executesql
        @sql;

    SELECT
        @sql =
            REPLACE(@surrogate_repair_sql, N'{table}', N'#ps_representative_text');

    EXECUTE sys.sp_executesql
        @sql,
      N'@surrogate_any nvarchar(10),
        @surrogate_high_unpaired nvarchar(20),
        @surrogate_low_unpaired nvarchar(20),
        @surrogate_high_at_end nvarchar(10),
        @surrogate_low_at_start nvarchar(10)',
        @surrogate_any,
        @surrogate_high_unpaired,
        @surrogate_low_unpaired,
        @surrogate_high_at_end,
        @surrogate_low_at_start;

    IF @troubleshoot_performance = 1
    BEGIN
        SET STATISTICS XML OFF;

        EXECUTE sys.sp_executesql
            @troubleshoot_update,
          N'@current_table nvarchar(100)',
            @current_table;

        EXECUTE sys.sp_executesql
            @troubleshoot_info,
          N'@sql nvarchar(max),
            @current_table nvarchar(100)',
            @sql,
            @current_table;
    END;

    /*
    Step 4c: Object ids per shape, for module name resolution.
    Parameter Sensitive Plan variants have object_id 0, so they take
    the object of their parent query instead of Adhoc.
    */
    SELECT
        @sql = @isolation_level;

    SELECT
        @sql += N'
SELECT DISTINCT
    s.query_hash,
    s.query_plan_hash,
    qsq.object_id
FROM #ps_id_staging AS s
JOIN ' + @database_name_quoted + N'.sys.query_store_query AS qsq
    ON qsq.query_id = s.query_id
WHERE qsq.object_id > 0' +
    CASE
        WHEN @sql_2022_views = 1
        THEN N'
UNION
SELECT
    s.query_hash,
    s.query_plan_hash,
    qsq_parent.object_id
FROM #ps_id_staging AS s
JOIN ' + @database_name_quoted + N'.sys.query_store_query_variant AS qsqv
    ON qsqv.query_variant_query_id = s.query_id
JOIN ' + @database_name_quoted + N'.sys.query_store_query AS qsq_parent
    ON qsq_parent.query_id = qsqv.parent_query_id
WHERE qsq_parent.object_id > 0'
        ELSE N''
    END + N'
OPTION(RECOMPILE/*sp_QuickieStore own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    INSERT
        #ps_object_staging WITH (TABLOCK)
    (
        query_hash,
        query_plan_hash,
        object_id
    )
    EXECUTE sys.sp_executesql
        @sql;

    /*Step 5: Wait stats per shape (SQL 2017+ only, two-stage approach)*/
    IF
    (
        @new = 1
    AND @query_store_waits_enabled = 1
    )
    BEGIN
        /*Stage 1: Dynamic SQL populates staging table*/
        SELECT
            @current_table = 'inserting #ps_wait_staging',
            @sql = @isolation_level;

        IF @troubleshoot_performance = 1
        BEGIN
            EXECUTE sys.sp_executesql
                @troubleshoot_insert,
              N'@current_table nvarchar(100)',
                @current_table;

            SET STATISTICS XML ON;
        END;

        SELECT
            @sql += N'
SELECT
    s.query_hash,
    s.query_plan_hash,
    qsws.wait_category_desc,
    total_wait_ms =
        SUM(qsws.total_query_wait_time_ms),
    rn =
        ROW_NUMBER() OVER
        (
            PARTITION BY
                s.query_hash,
                s.query_plan_hash
            ORDER BY
                SUM(qsws.total_query_wait_time_ms) DESC,
                qsws.wait_category_desc
        )
FROM ' + @database_name_quoted + N'.sys.query_store_wait_stats AS qsws
JOIN #ps_id_staging AS s
    ON qsws.plan_id = s.plan_id
WHERE EXISTS
(
    SELECT
        1/0
    FROM #ps_intervals AS pi
    WHERE pi.runtime_stats_interval_id = qsws.runtime_stats_interval_id
)
GROUP BY
    s.query_hash,
    s.query_plan_hash,
    qsws.wait_category_desc
OPTION(RECOMPILE/*sp_QuickieStore own statement*/);' + @nc10;

        IF @debug = 1
        BEGIN
            PRINT LEN(@sql);
            PRINT @sql;
        END;

        INSERT
            #ps_wait_staging WITH (TABLOCK)
        (
            query_hash,
            query_plan_hash,
            wait_category_desc,
            total_wait_ms,
            rn
        )
        EXECUTE sys.sp_executesql
            @sql;

        IF @troubleshoot_performance = 1
        BEGIN
            SET STATISTICS XML OFF;

            EXECUTE sys.sp_executesql
                @troubleshoot_update,
              N'@current_table nvarchar(100)',
                @current_table;

            EXECUTE sys.sp_executesql
                @troubleshoot_info,
              N'@sql nvarchar(max),
                @current_table nvarchar(100)',
                @sql,
                @current_table;
        END;

        /*Stage 2: Aggregate top 3 waits per shape (static SQL, XML PATH)*/
        INSERT
            #ps_shape_waits WITH (TABLOCK)
        (
            query_hash,
            query_plan_hash,
            top_waits
        )
        SELECT
            ws.query_hash,
            ws.query_plan_hash,
            top_waits =
                STUFF
                (
                    (
                        SELECT
                            N', ' +
                            ws2.wait_category_desc +
                            N' (' +
                            CONVERT(nvarchar(20), CONVERT(bigint, ws2.total_wait_ms)) +
                            N' ms)'
                        FROM #ps_wait_staging AS ws2
                        WHERE ws2.query_hash = ws.query_hash
                        AND   ws2.query_plan_hash = ws.query_plan_hash
                        AND   ws2.rn <= 3
                        ORDER BY
                            ws2.rn
                        FOR
                            XML PATH(N''),
                            TYPE
                    ).value(N'./text()[1]', N'nvarchar(max)'),
                    1,
                    2,
                    N''
                )
        FROM
        (
            SELECT DISTINCT
                ws.query_hash,
                ws.query_plan_hash
            FROM #ps_wait_staging AS ws
        ) AS ws;
    END; /*End wait stats*/

    /*Step 5b: Flag shapes the Parameter Sensitive Plan feature already touched (SQL 2022+ only)*/
    IF @sql_2022_views = 1
    BEGIN
        SELECT
            @current_table = 'inserting #ps_variant_flags',
            @sql = @isolation_level;

        SELECT
            @sql += N'
SELECT DISTINCT
    s.query_hash,
    s.query_plan_hash,
    has_variants =
        CONVERT(bit, 1)
FROM #ps_id_staging AS s
WHERE EXISTS
(
    SELECT
        1/0
    FROM ' + @database_name_quoted + N'.sys.query_store_query_variant AS qsqv
    WHERE qsqv.query_variant_query_id = s.query_id
    OR    qsqv.parent_query_id = s.query_id
)
OPTION(RECOMPILE/*sp_QuickieStore own statement*/);' + @nc10;

        IF @debug = 1
        BEGIN
            PRINT LEN(@sql);
            PRINT @sql;
        END;

        INSERT
            #ps_variant_flags WITH (TABLOCK)
        (
            query_hash,
            query_plan_hash,
            has_variants
        )
        EXECUTE sys.sp_executesql
            @sql;
    END; /*End variant flags*/

    /*Step 5c: Aggregate ids with XML PATH and resolve object names (static SQL)*/
    INSERT
        #ps_identifiers WITH (TABLOCK)
    (
        query_hash,
        query_plan_hash,
        query_id_list,
        plan_id_list,
        object_name
    )
    SELECT
        i.query_hash,
        i.query_plan_hash,
        query_id_list =
            STUFF
            (
                (
                    SELECT DISTINCT
                        N', ' +
                        CONVERT(nvarchar(20), s.query_id)
                    FROM #ps_id_staging AS s
                    WHERE s.query_hash = i.query_hash
                    AND   s.query_plan_hash = i.query_plan_hash
                    ORDER BY
                        N', ' +
                        CONVERT(nvarchar(20), s.query_id)
                    FOR
                        XML PATH(N''),
                        TYPE
                ).value(N'./text()[1]', N'nvarchar(max)'),
                1,
                2,
                N''
            ),
        plan_id_list =
            STUFF
            (
                (
                    SELECT DISTINCT
                        N', ' +
                        CONVERT(nvarchar(20), s.plan_id)
                    FROM #ps_id_staging AS s
                    WHERE s.query_hash = i.query_hash
                    AND   s.query_plan_hash = i.query_plan_hash
                    ORDER BY
                        N', ' +
                        CONVERT(nvarchar(20), s.plan_id)
                    FOR
                        XML PATH(N''),
                        TYPE
                ).value(N'./text()[1]', N'nvarchar(max)'),
                1,
                2,
                N''
            ),
        object_name =
            ISNULL
            (
                QUOTENAME
                (
                    OBJECT_SCHEMA_NAME
                    (
                        (
                            SELECT TOP (1)
                                os.object_id
                            FROM #ps_object_staging AS os
                            WHERE os.query_hash = i.query_hash
                            AND   os.query_plan_hash = i.query_plan_hash
                            ORDER BY
                                os.object_id
                        ),
                        @database_id
                    )
                ) +
                N'.' +
                QUOTENAME
                (
                    OBJECT_NAME
                    (
                        (
                            SELECT TOP (1)
                                os.object_id
                            FROM #ps_object_staging AS os
                            WHERE os.query_hash = i.query_hash
                            AND   os.query_plan_hash = i.query_plan_hash
                            ORDER BY
                                os.object_id
                        ),
                        @database_id
                    )
                ),
                CASE
                    WHEN EXISTS
                    (
                        SELECT
                            1/0
                        FROM #ps_object_staging AS os
                        WHERE os.query_hash = i.query_hash
                        AND   os.query_plan_hash = i.query_plan_hash
                    )
                    THEN N'Unknown object_id'
                    ELSE N'Adhoc'
                END
            )
    FROM #ps_interesting AS i;

    /*Step 6: Assemble output (static SQL, no plans yet)*/
    SELECT
        @current_table = 'inserting #ps_output',
        @sql = N'';

    IF @troubleshoot_performance = 1
    BEGIN
        EXECUTE sys.sp_executesql
            @troubleshoot_insert,
          N'@current_table nvarchar(100)',
            @current_table;

        SET STATISTICS XML ON;
    END;

    INSERT
        #ps_output WITH (TABLOCK)
    (
        object_name,
        query_sql_text,
        top_waits,
        query_hash,
        query_plan_hash,
        query_count,
        plan_count,
        shapes_for_query_hash,
        query_id_list,
        plan_id_list,
        ranked_on,
        volatility_score,
        signals,
        total_executions,
        aborted_executions,
        exception_executions,
        min_cpu_ms,
        avg_cpu_ms,
        max_cpu_ms,
        cpu_volatility,
        min_duration_ms,
        avg_duration_ms,
        max_duration_ms,
        duration_volatility,
        min_rows,
        avg_rows,
        max_rows,
        rows_volatility,
        last_execution_time,
        variance_metrics,
        one_slow_ranked_execution,
        sort_value
    )
    SELECT
        qi.object_name,
        rt.query_sql_text,
        top_waits =
            CASE
                WHEN @new = 1
                 AND @query_store_waits_enabled = 1
                THEN qw.top_waits
            END,
        ps.query_hash,
        ps.query_plan_hash,
        ps.query_count,
        ps.plan_count,
        shapes_for_query_hash =
            ISNULL(qr.shape_count, 1),
        qi.query_id_list,
        qi.plan_id_list,
        ranked_on =
            @ps_rank_metric + N' volatility, work-weighted',
        volatility_score =
            CASE @ps_rank_metric
                WHEN N'duration' THEN ps.duration_volatility
                WHEN N'physical reads' THEN ps.physical_reads_volatility
                WHEN N'writes' THEN ps.writes_volatility
                WHEN N'memory' THEN ps.memory_volatility
                WHEN N'rows' THEN ps.rows_volatility
                WHEN N'tempdb' THEN ps.tempdb_volatility
                ELSE ps.cpu_volatility
            END,
        signals =
            STUFF
            (
                ISNULL
                (
                    N' | ' +
                    CASE
                        WHEN sw.cpu_ratio >= 20
                         AND ps.max_cpu_ms >= 10
                         AND sw.cpu_ratio >= sw.rows_ratio * 10
                         AND i.one_slow_cpu_execution = 1
                        THEN N'one slow execution (cpu ' +
                             CASE
                                 WHEN sw.cpu_ratio > 9999.
                                 THEN N'9999+'
                                 ELSE CONVERT(nvarchar(20), CONVERT(bigint, sw.cpu_ratio))
                             END +
                             N'x)'
                        WHEN sw.cpu_ratio >= 20
                         AND ps.max_cpu_ms >= 10
                         AND sw.cpu_ratio >= sw.rows_ratio * 10
                        THEN N'parameter sensitive (cpu ' +
                             CASE
                                 WHEN sw.cpu_ratio > 9999.
                                 THEN N'9999+'
                                 ELSE CONVERT(nvarchar(20), CONVERT(bigint, sw.cpu_ratio))
                             END +
                             N'x, rows ' +
                             CASE
                                 WHEN ps.max_rows = 0
                                 THEN N'flat'
                                 WHEN sw.rows_ratio > 9999.
                                 THEN N'9999+x'
                                 ELSE CONVERT(nvarchar(20), CONVERT(bigint, sw.rows_ratio)) + N'x'
                             END +
                             N')'
                    END,
                    N''
                ) +
                ISNULL
                (
                    N' | ' +
                    CASE
                        WHEN sw.rows_ratio >= 20
                         AND sw.cpu_ratio >= 20
                         AND ps.max_cpu_ms >= 10
                         AND sw.cpu_ratio <= sw.rows_ratio * 2
                        THEN N'row driven (cpu ' +
                             CASE
                                 WHEN sw.cpu_ratio > 9999.
                                 THEN N'9999+'
                                 ELSE CONVERT(nvarchar(20), CONVERT(bigint, sw.cpu_ratio))
                             END +
                             N'x, rows ' +
                             CASE
                                 WHEN sw.rows_ratio > 9999.
                                 THEN N'9999+'
                                 ELSE CONVERT(nvarchar(20), CONVERT(bigint, sw.rows_ratio))
                             END +
                             N'x)'
                    END,
                    N''
                ) +
                ISNULL
                (
                    N' | ' +
                    CASE
                        WHEN sw.cpu_ratio >= 20
                         AND ps.max_cpu_ms >= 10
                         AND sw.cpu_ratio < sw.rows_ratio * 10
                         AND
                         (
                              sw.rows_ratio < 20
                           OR sw.cpu_ratio > sw.rows_ratio * 2
                         )
                        THEN N'mixed swings (cpu ' +
                             CASE
                                 WHEN sw.cpu_ratio > 9999.
                                 THEN N'9999+'
                                 ELSE CONVERT(nvarchar(20), CONVERT(bigint, sw.cpu_ratio))
                             END +
                             N'x, rows ' +
                             CASE
                                 WHEN sw.rows_ratio > 9999.
                                 THEN N'9999+'
                                 ELSE CONVERT(nvarchar(20), CONVERT(bigint, sw.rows_ratio))
                             END +
                             N'x)'
                    END,
                    N''
                ) +
                ISNULL
                (
                    N' | ' +
                    CASE
                        WHEN sw.duration_ratio >= 20
                         AND ps.max_duration_ms >= 1000
                         AND
                         (
                              ps.max_cpu_ms < 10
                           OR sw.cpu_ratio < 3
                         )
                        THEN N'intermittent waits (duration ' +
                             CASE
                                 WHEN sw.duration_ratio > 9999.
                                 THEN N'9999+'
                                 ELSE CONVERT(nvarchar(20), CONVERT(bigint, sw.duration_ratio))
                             END +
                             N'x, cpu ' +
                             CASE
                                 WHEN ps.max_cpu_ms < 10
                                 THEN N'flat'
                                 ELSE CONVERT(nvarchar(20), CONVERT(decimal(5, 1), sw.cpu_ratio)) + N'x'
                             END +
                             N')'
                    END,
                    N''
                ) +
                ISNULL
                (
                    N' | ' +
                    CASE
                        WHEN sw.memory_ratio >= 10
                         AND ps.max_memory_mb >= 8
                        THEN N'memory grant swings (' +
                             CASE
                                 WHEN sw.memory_ratio > 9999.
                                 THEN N'9999+'
                                 ELSE CONVERT(nvarchar(20), CONVERT(bigint, sw.memory_ratio))
                             END +
                             N'x)'
                    END,
                    N''
                ) +
                ISNULL
                (
                    N' | ' +
                    CASE
                        WHEN sw.tempdb_ratio >= 10
                         AND ps.max_tempdb_mb >= 8
                        THEN N'tempdb swings (' +
                             CASE
                                 WHEN sw.tempdb_ratio > 9999.
                                 THEN N'9999+'
                                 ELSE CONVERT(nvarchar(20), CONVERT(bigint, sw.tempdb_ratio))
                             END +
                             N'x)'
                    END,
                    N''
                ) +
                ISNULL
                (
                    N' | ' +
                    CASE
                        WHEN ps.aborted_executions > 0
                        THEN N'timed out or cancelled ' +
                             CONVERT(nvarchar(20), ps.aborted_executions) +
                             N' times'
                    END,
                    N''
                ) +
                ISNULL
                (
                    N' | ' +
                    CASE
                        WHEN ps.exception_executions > 0
                        THEN N'errored ' +
                             CONVERT(nvarchar(20), ps.exception_executions) +
                             N' times'
                    END,
                    N''
                ) +
                ISNULL
                (
                    N' | ' +
                    CASE
                        WHEN vf.has_variants = 1
                        THEN N'psp variants involved'
                    END,
                    N''
                ) +
                ISNULL
                (
                    N' | ' +
                    CASE
                        WHEN qr.shape_count > 1
                        THEN N'other plan shapes exist (' +
                             CONVERT(nvarchar(20), qr.shape_count) +
                             N' total, shape avg cpu ' +
                             CONVERT(nvarchar(20), CONVERT(decimal(19, 1), qr.min_shape_avg_cpu_ms)) +
                             N' to ' +
                             CONVERT(nvarchar(20), CONVERT(decimal(19, 1), qr.max_shape_avg_cpu_ms)) +
                             N' ms)'
                    END,
                    N''
                ),
                1,
                3,
                N''
            ),
        ps.total_executions,
        ps.aborted_executions,
        ps.exception_executions,
        ps.min_cpu_ms,
        ps.avg_cpu_ms,
        ps.max_cpu_ms,
        ps.cpu_volatility,
        ps.min_duration_ms,
        ps.avg_duration_ms,
        ps.max_duration_ms,
        ps.duration_volatility,
        ps.min_rows,
        ps.avg_rows,
        ps.max_rows,
        ps.rows_volatility,
        ps.last_execution_time,
        variance_metrics =
        (
            SELECT
                [memory/@min_mb]              = ps.min_memory_mb,
                [memory/@avg_mb]              = ps.avg_memory_mb,
                [memory/@max_mb]              = ps.max_memory_mb,
                [memory/@volatility]          = ps.memory_volatility,
                [physical_reads/@min_mb]      = ps.min_physical_reads_mb,
                [physical_reads/@avg_mb]      = ps.avg_physical_reads_mb,
                [physical_reads/@max_mb]      = ps.max_physical_reads_mb,
                [physical_reads/@volatility]  = ps.physical_reads_volatility,
                [writes/@min_mb]              = ps.min_writes_mb,
                [writes/@avg_mb]              = ps.avg_writes_mb,
                [writes/@max_mb]              = ps.max_writes_mb,
                [writes/@volatility]          = ps.writes_volatility,
                [tempdb/@min_mb]              = ps.min_tempdb_mb,
                [tempdb/@avg_mb]              = ps.avg_tempdb_mb,
                [tempdb/@max_mb]              = ps.max_tempdb_mb,
                [tempdb/@volatility]          = ps.tempdb_volatility,
                [parallelism/@max_dop]        = ps.max_dop
            FOR
                XML
                PATH(N'metrics'),
                TYPE
        ),
        i.one_slow_ranked_execution,
        /*
        The same weighted volatility expression that picked the top-N
        in step 3, kept so the final result set presents in rank order.
        volatility_score stays the raw coefficient of variation.
        */
        sort_value =
            CASE @ps_rank_metric
                WHEN N'duration' THEN ps.duration_volatility
                WHEN N'physical reads' THEN ps.physical_reads_volatility
                WHEN N'writes' THEN ps.writes_volatility
                WHEN N'memory' THEN ps.memory_volatility
                WHEN N'rows' THEN ps.rows_volatility
                WHEN N'tempdb' THEN ps.tempdb_volatility
                ELSE ps.cpu_volatility
            END *
            LOG10
            (
                10. +
                ISNULL
                (
                    CASE @ps_rank_metric
                        WHEN N'duration' THEN ps.total_duration_ms
                        WHEN N'physical reads' THEN ps.avg_physical_reads_mb * ps.total_executions
                        WHEN N'writes' THEN ps.avg_writes_mb * ps.total_executions
                        WHEN N'memory' THEN ps.avg_memory_mb * ps.total_executions
                        WHEN N'rows' THEN ps.avg_rows * ps.total_executions
                        WHEN N'tempdb' THEN ps.avg_tempdb_mb * ps.total_executions
                        ELSE ps.total_cpu_ms
                    END,
                    0.
                )
            ) *
            LOG10
            (
                1. +
                ISNULL
                (
                    CONVERT
                    (
                        float,
                        CASE @ps_rank_metric
                            WHEN N'duration' THEN ps.avg_duration_ms
                            WHEN N'physical reads' THEN ps.avg_physical_reads_mb
                            WHEN N'writes' THEN ps.avg_writes_mb
                            WHEN N'memory' THEN ps.avg_memory_mb
                            WHEN N'rows' THEN ps.avg_rows
                            WHEN N'tempdb' THEN ps.avg_tempdb_mb
                            ELSE ps.avg_cpu_ms
                        END
                    ),
                    0.
                )
            )
    FROM #ps_shape_stats AS ps
    JOIN #ps_interesting AS i
        ON  i.query_hash = ps.query_hash
        AND i.query_plan_hash = ps.query_plan_hash
    CROSS APPLY
    (
        /*
        max/min ratios with clamped mins, not (max - min) / avg: when a
        third of executions are slow, the average inflates and the swing
        reads small even when max/min is four orders of magnitude apart,
        which is exactly the case this mode exists to catch
        */
        VALUES
            (
                ps.max_cpu_ms /
                    CASE
                        WHEN ps.min_cpu_ms < 0.001
                        THEN 0.001
                        ELSE ps.min_cpu_ms
                    END,
                ps.max_duration_ms /
                    CASE
                        WHEN ps.min_duration_ms < 0.001
                        THEN 0.001
                        ELSE ps.min_duration_ms
                    END,
                CONVERT(decimal(38, 6), ps.max_rows) /
                    CASE
                        WHEN ps.min_rows < 1
                        THEN 1
                        ELSE ps.min_rows
                    END,
                ps.max_memory_mb /
                    CASE
                        WHEN ps.min_memory_mb < 0.001
                        THEN 0.001
                        ELSE ps.min_memory_mb
                    END,
                ps.max_tempdb_mb /
                    CASE
                        WHEN ps.min_tempdb_mb < 0.001
                        THEN 0.001
                        ELSE ps.min_tempdb_mb
                    END
            )
    ) AS sw (cpu_ratio, duration_ratio, rows_ratio, memory_ratio, tempdb_ratio)
    LEFT JOIN #ps_representative_text AS rt
        ON  rt.query_hash = ps.query_hash
        AND rt.query_plan_hash = ps.query_plan_hash
        AND rt.rn = 1
    LEFT JOIN #ps_identifiers AS qi
        ON  qi.query_hash = ps.query_hash
        AND qi.query_plan_hash = ps.query_plan_hash
    LEFT JOIN #ps_shape_waits AS qw
        ON  qw.query_hash = ps.query_hash
        AND qw.query_plan_hash = ps.query_plan_hash
    LEFT JOIN #ps_variant_flags AS vf
        ON  vf.query_hash = ps.query_hash
        AND vf.query_plan_hash = ps.query_plan_hash
    LEFT JOIN #ps_query_rollup AS qr
        ON qr.query_hash = ps.query_hash;

    IF @troubleshoot_performance = 1
    BEGIN
        SET STATISTICS XML OFF;

        EXECUTE sys.sp_executesql
            @troubleshoot_update,
          N'@current_table nvarchar(100)',
            @current_table;
    END;

    /*
    Step 6b: The latest plan per output shape, read in one pass.
    The latest plan_id comes from the staging table, so only the
    picked plans are read and decompressed. An apply per output row in
    the final select read the in-memory part of sys.query_store_plan
    again for every row, about 14 ms each, and the final select cannot
    take OPTION(HASH JOIN) because of its query_sql_text subquery.
    */
    SELECT
        @current_table = 'inserting #ps_plans',
        @sql = @isolation_level;

    IF @troubleshoot_performance = 1
    BEGIN
        EXECUTE sys.sp_executesql
            @troubleshoot_insert,
          N'@current_table nvarchar(100)',
            @current_table;

        SET STATISTICS XML ON;
    END;

    SELECT
        @sql += N'
SELECT
    lp.query_hash,
    lp.query_plan_hash,
    qsp.query_plan
FROM
(
    SELECT
        s.query_hash,
        s.query_plan_hash,
        s.plan_id,
        n =
            ROW_NUMBER() OVER
            (
                PARTITION BY
                    s.query_hash,
                    s.query_plan_hash
                ORDER BY
                    s.last_execution_time DESC,
                    s.plan_id DESC
            )
    FROM #ps_id_staging AS s
    WHERE EXISTS
    (
        SELECT
            1/0
        FROM #ps_output AS o
        WHERE o.query_hash = s.query_hash
        AND   o.query_plan_hash = s.query_plan_hash
    )
) AS lp
JOIN ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
  ON qsp.plan_id = lp.plan_id
WHERE lp.n = 1
OPTION(RECOMPILE, HASH JOIN/*sp_QuickieStore own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    INSERT
        #ps_plans WITH (TABLOCK)
    (
        query_hash,
        query_plan_hash,
        query_plan
    )
    EXECUTE sys.sp_executesql
        @sql;

    IF @troubleshoot_performance = 1
    BEGIN
        SET STATISTICS XML OFF;

        EXECUTE sys.sp_executesql
            @troubleshoot_update,
          N'@current_table nvarchar(100)',
            @current_table;

        EXECUTE sys.sp_executesql
            @troubleshoot_info,
          N'@sql nvarchar(max),
            @current_table nvarchar(100)',
            @sql,
            @current_table;
    END;

    /*Step 7: Final output with plans*/
    SELECT
        @current_table = 'selecting parameter sensitivity results',
        @sql = @isolation_level;

    IF @troubleshoot_performance = 1
    BEGIN
        EXECUTE sys.sp_executesql
            @troubleshoot_insert,
          N'@current_table nvarchar(100)',
            @current_table;

        SET STATISTICS XML ON;
    END;

    SELECT
        @sql += N'
SELECT
    database_name =
        @database_name,
    start_date =
        ' +
        CASE
            WHEN @timezone IS NOT NULL
            THEN N'@start_date AT TIME ZONE @timezone'
            ELSE N'SWITCHOFFSET(@start_date, @utc_offset_string)'
        END + N',
    end_date =
        ' +
        CASE
            WHEN @timezone IS NOT NULL
            THEN N'@end_date AT TIME ZONE @timezone'
            ELSE N'SWITCHOFFSET(@end_date, @utc_offset_string)'
        END + N',
    o.object_name,
    query_sql_text =
        (
             SELECT
                 [processing-instruction(query)] =
                     REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                     REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                     REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                         o.query_sql_text COLLATE Latin1_General_BIN2,
                     NCHAR(31),N''?''),NCHAR(30),N''?''),NCHAR(29),N''?''),NCHAR(28),N''?''),NCHAR(27),N''?''),NCHAR(26),N''?''),NCHAR(25),N''?''),NCHAR(24),N''?''),NCHAR(23),N''?''),NCHAR(22),N''?''),
                     NCHAR(21),N''?''),NCHAR(20),N''?''),NCHAR(19),N''?''),NCHAR(18),N''?''),NCHAR(17),N''?''),NCHAR(16),N''?''),NCHAR(15),N''?''),NCHAR(14),N''?''),NCHAR(12),N''?''),
                     NCHAR(11),N''?''),NCHAR(8),N''?''),NCHAR(7),N''?''),NCHAR(6),N''?''),NCHAR(5),N''?''),NCHAR(4),N''?''),NCHAR(3),N''?''),NCHAR(2),N''?''),NCHAR(1),N''?''),NCHAR(0),N''''),
                     NCHAR(65534),N''?''),NCHAR(65535),N''?''), N''?>'', N''? >'')
             FOR XML
                 PATH(N''''),
                 TYPE
        ),
    query_plan =
        TRY_CAST(qp.query_plan AS xml),
    ' +
    CASE
        WHEN @new = 1
         AND @query_store_waits_enabled = 1
        THEN N'o.top_waits,
    '
        ELSE N''
    END + N'o.query_hash,
    o.query_plan_hash,
    o.query_count,
    o.plan_count,
    o.shapes_for_query_hash,
    o.query_id_list,
    o.plan_id_list,
    o.ranked_on,
    o.volatility_score,
    o.signals,
    o.total_executions,
    o.aborted_executions,
    o.exception_executions,
    o.min_cpu_ms,
    o.avg_cpu_ms,
    o.max_cpu_ms,
    o.cpu_volatility,
    o.min_duration_ms,
    o.avg_duration_ms,
    o.max_duration_ms,
    o.duration_volatility,
    o.min_rows,
    o.avg_rows,
    o.max_rows,
    o.rows_volatility,
    last_execution_time =
        ' +
        CASE
            WHEN @timezone IS NOT NULL
            THEN N'o.last_execution_time AT TIME ZONE @timezone'
            ELSE N'SWITCHOFFSET(o.last_execution_time, @utc_offset_string)'
        END + N',
    o.variance_metrics
FROM #ps_output AS o
LEFT JOIN #ps_plans AS qp
  ON  qp.query_hash = o.query_hash
  AND qp.query_plan_hash = o.query_plan_hash
ORDER BY
    o.one_slow_ranked_execution,
    o.sort_value DESC,
    o.query_hash,
    o.query_plan_hash
OPTION(RECOMPILE/*sp_QuickieStore own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    EXECUTE sys.sp_executesql
        @sql,
      N'@database_name sysname,
        @start_date datetimeoffset(7),
        @end_date datetimeoffset(7),
        @utc_offset_string varchar(6),
        @timezone sysname',
        @database_name,
        @start_date,
        @end_date,
        @utc_offset_string,
        @timezone;

    IF @troubleshoot_performance = 1
    BEGIN
        SET STATISTICS XML OFF;

        EXECUTE sys.sp_executesql
            @troubleshoot_update,
          N'@current_table nvarchar(100)',
            @current_table;

        EXECUTE sys.sp_executesql
            @troubleshoot_info,
          N'@sql nvarchar(max),
            @current_table nvarchar(100)',
            @sql,
            @current_table;
    END;

    /*
    This mode returns here, so it shows the Query Store trouble result itself
    */
    IF
    (
        @log_to_table = 0
    AND EXISTS
        (
            SELECT
                1/0
            FROM #query_store_trouble AS qst
        )
    )
    BEGIN
        SELECT
            query_store_trouble =
                 'Query Store may be in a disagreeable state',
            database_name =
                DB_NAME(qst.database_id),
            qst.desired_state_desc,
            qst.actual_state_desc,
            qst.readonly_reason,
            qst.current_storage_size_mb,
            qst.flush_interval_seconds,
            qst.interval_length_minutes,
            qst.max_storage_size_mb,
            qst.stale_query_threshold_days,
            qst.max_plans_per_query,
            qst.query_capture_mode_desc,
            qst.size_based_cleanup_mode_desc
        FROM #query_store_trouble AS qst
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
    END;

    /*Exit: go to DEBUG dump or return*/
    IF @debug = 1
    BEGIN
        GOTO DEBUG;
    END;
    ELSE
    BEGIN
        RETURN;
    END;
END; /*End @find_parameter_sensitive*/

/*
Get filters ready, or whatever
We're only going to pull some stuff from runtime stats and plans
*/
IF @start_date <= @end_date
BEGIN
    SELECT
        @where_clause += N'AND   qsrs.last_execution_time >= @start_date
    AND   qsrs.first_execution_time < @end_date' + @nc10;
END;

/*Other filters*/
IF @execution_type_desc IS NOT NULL
BEGIN
    IF @execution_type_desc = N'failed'
    BEGIN
        SELECT
            @where_clause += N'    AND   qsrs.execution_type_desc IN (N''aborted'', N''exception'')' + @nc10;
    END;
    ELSE
    BEGIN
        SELECT
            @where_clause += N'    AND   qsrs.execution_type_desc = @execution_type_desc' + @nc10;
    END;
END;

IF @workdays = 1
BEGIN
    IF  @work_start_utc IS NULL
    AND @work_end_utc   IS NULL
    BEGIN
         SELECT
             @work_start_utc = '09:00',
             @work_end_utc = '17:00';
    END;

    IF  @work_start_utc IS NOT NULL
    AND @work_end_utc   IS NULL
    BEGIN
        SELECT
            @work_end_utc =
                DATEADD
                (
                    HOUR,
                    8,
                    @work_start_utc
                );
    END;

    IF  @work_start_utc IS NULL
    AND @work_end_utc   IS NOT NULL
    BEGIN
        SELECT
            @work_start_utc =
                DATEADD
                (
                    HOUR,
                    -8,
                    @work_end_utc
                );
    END;

    /*
    The work hours as given, in server local time. With the time zone known the
    filter below compares them to the local time of each row, so a daylight
    saving change inside the time period moves no row to the wrong side (#1003).
    */
    SELECT
        @local_work_start = @work_start_utc,
        @local_work_end = @work_end_utc;

    SELECT
        @work_start_utc =
            DATEADD
            (
                MINUTE,
                @utc_minutes_difference,
                @work_start_utc
            ),
        @work_end_utc =
            DATEADD
            (
                MINUTE,
                @utc_minutes_difference,
                @work_end_utc
            );

    /*
    Derive the weekday from the LOCAL execution time, not the raw UTC value, so
    it stays consistent with the local work-hour window above: qsrs.last_execution_time
    is UTC, so shift it back to local by -@utc_minutes_difference (embedded as a
    literal because @utc_minutes_difference isn't in the shared @parameters list).
    Without this, a query run on a local weekday morning that lands on the previous
    UTC day (far-east time zones) was dropped as a weekend/wrong day.
    DATEDIFF(DAY, 0, local) % 7 is @@DATEFIRST-independent (0 = Monday .. 4 = Friday,
    since 1900-01-01 was a Monday), so one predicate covers every server instead of
    only @@DATEFIRST 1 and 7 (the other values previously skipped the filter).
    */
    IF @utc_offset_case IS NULL
    BEGIN
        SELECT
            @where_clause += N'AND   DATEDIFF(DAY, 0, DATEADD(MINUTE, ' +
                             CONVERT(nvarchar(20), -1 * @utc_minutes_difference) +
                             N', qsrs.last_execution_time)) % 7 BETWEEN 0 AND 4' + @nc10;
    END;

    /*
    With the time zone known, the offset is the one in effect at each row's time
    (@utc_offset_case, built once above from the daylight saving changes in the
    time period), not today's. The weekday and the work hours are both read from
    the local time of the row. Local time can repeat or skip an hour at a change,
    so the hour test is on the local time, not on a UTC window shifted by one offset.
    The work hours can span local midnight, which the second branch covers.
    The row's time is not rounded, and the end of the work day is not part of it.
    */
    IF @utc_offset_case IS NOT NULL
    BEGIN
        SELECT
            @where_clause += N'AND   DATEDIFF(DAY, 0, DATEADD(MINUTE, ' +
                             REPLACE(@utc_offset_case, N'{ts}', N'qsrs.last_execution_time') +
                             N', qsrs.last_execution_time)) % 7 BETWEEN 0 AND 4' + @nc10;

        IF @local_work_start < @local_work_end
        BEGIN
            SELECT
                @where_clause += N'AND   CONVERT(time(7), DATEADD(MINUTE, ' +
                                 REPLACE(@utc_offset_case, N'{ts}', N'qsrs.last_execution_time') +
                                 N', qsrs.last_execution_time)) >= ''' +
                                 CONVERT(nvarchar(8), @local_work_start, 108) +
                                 N'''' + @nc10 +
                                 N'AND   CONVERT(time(7), DATEADD(MINUTE, ' +
                                 REPLACE(@utc_offset_case, N'{ts}', N'qsrs.last_execution_time') +
                                 N', qsrs.last_execution_time)) < ''' +
                                 CONVERT(nvarchar(8), @local_work_end, 108) +
                                 N'''' + @nc10;
        END;
        ELSE
        BEGIN
            SELECT
                @where_clause += N'AND
(' + @nc10 +
N'      CONVERT(time(7), DATEADD(MINUTE, ' +
                REPLACE(@utc_offset_case, N'{ts}', N'qsrs.last_execution_time') +
                N', qsrs.last_execution_time)) >= ''' + CONVERT(nvarchar(8), @local_work_start, 108) + N'''' + @nc10 +
N'   OR CONVERT(time(7), DATEADD(MINUTE, ' +
                REPLACE(@utc_offset_case, N'{ts}', N'qsrs.last_execution_time') +
                N', qsrs.last_execution_time)) < ''' + CONVERT(nvarchar(8), @local_work_end, 108) + N'''' + @nc10 +
N')' + @nc10;
        END;
    END;

    IF  @work_start_utc IS NOT NULL
    AND @work_end_utc IS NOT NULL
    AND @utc_offset_case IS NULL
    BEGIN
        /*
          depending on local TZ, work time might span midnight UTC;
          account for that by splitting the interval into before/after midnight.
          for example:
              [09:00 - 17:00) PST
           =  [17:00 - 01:00) UTC
           =  [17:00 - 00:00) + [00:00 - 01:00) UTC

          NB: the row's time is compared as it is. Converting it to time(0)
          rounds, it does not truncate: 08:59:59.997 becomes 09:00:00, the
          start of the work day. Only the last half second
          before midnight stays at 23:59:59.
        */
        IF @work_start_utc < @work_end_utc
        SELECT
            @where_clause += N'AND   CONVERT(time(7), qsrs.last_execution_time) >= @work_start_utc
AND   CONVERT(time(7), qsrs.last_execution_time) < @work_end_utc' + @nc10;
        ELSE
        SELECT
            @where_clause += N'AND
(' + @nc10 +
N'      CONVERT(time(7), qsrs.last_execution_time) >= @work_start_utc' + @nc10 +
N'   OR CONVERT(time(7), qsrs.last_execution_time) < @work_end_utc' + @nc10 +
N')' + @nc10;
    END; /*Work hours*/
END; /*Final end*/

/*
The filters on the runtime stats rows themselves: time period, execution
type, and work hours. @execution_count and the 'plan count by hashes'
ranking and counts read every plan in these rows.
*/
SELECT
    @window_clause = @where_clause;

/*
@duration_ms filters plans, not intervals.
A plan qualifies when any one of its runtime stats intervals in the
time period meets @duration_ms. Every interval of a qualifying plan
then counts, so its executions, totals and averages cover all of its
runs. Filtering the intervals themselves dropped the fast runs of a
plan before they were added up, which understated executions and
totals and overstated averages.

The interval filters built so far (time period, execution type, work
hours) apply to the intervals that are looked at here. Plan level
filters are added to @where_clause after this point.

In regression mode, @where_clause is also used for the baseline time
period, so a plan qualifies when it meets @duration_ms in either time
period. Otherwise a plan that only ran in the baseline period could
never qualify. The baseline version of the time period filter is made
with the same REPLACE as @regression_where_clause further down. It
does not leave out current period rows: the OR with the current period
gives the same rows either way.
*/
IF @duration_ms IS NOT NULL
BEGIN
    SELECT
        @current_table = 'inserting #plan_ids_having_enough_duration',
        @sql = @isolation_level;

    IF @troubleshoot_performance = 1
    BEGIN
        EXECUTE sys.sp_executesql
            @troubleshoot_insert,
          N'@current_table nvarchar(100)',
            @current_table;

        SET STATISTICS XML ON;
    END;

    SELECT
        @sql += N'
    SELECT
        qsrs.plan_id
    FROM ' + @database_name_quoted + N'.sys.query_store_runtime_stats AS qsrs
    WHERE qsrs.avg_duration >= (@duration_ms * 1000.)
    AND
    (
        (
            1 = 1
            ' + @where_clause + N'
        )' +
    CASE
        WHEN @regression_mode = 1
        THEN N'
     OR (
            1 = 1
            ' +
            REPLACE
            (
                REPLACE
                (
                    @where_clause,
                    '@start_date',
                    '@regression_baseline_start_date'
                ),
                '@end_date',
                '@regression_baseline_end_date'
            ) + N'
        )'
        ELSE N''
    END
    + N'
    )
    GROUP BY
        qsrs.plan_id
    OPTION(RECOMPILE/*sp_QuickieStore own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    INSERT
        #plan_ids_having_enough_duration
    WITH
        (TABLOCK)
    (
        plan_id
    )
    EXECUTE sys.sp_executesql
        @sql,
        @parameters,
        @top,
        @start_date,
        @end_date,
        @execution_count,
        @duration_ms,
        @execution_type_desc,
        @database_id,
        @queries_top,
        @work_start_utc,
        @work_end_utc,
        @regression_baseline_start_date,
        @regression_baseline_end_date;

    IF @troubleshoot_performance = 1
    BEGIN
        SET STATISTICS XML OFF;

        EXECUTE sys.sp_executesql
            @troubleshoot_update,
          N'@current_table nvarchar(100)',
            @current_table;

        EXECUTE sys.sp_executesql
            @troubleshoot_info,
          N'@sql nvarchar(max),
            @current_table nvarchar(100)',
            @sql,
            @current_table;
    END;

    SELECT
        @where_clause += N'    AND   EXISTS
    (
        SELECT
            1/0
        FROM #plan_ids_having_enough_duration AS enough_duration
        WHERE enough_duration.plan_id = qsrs.plan_id
    )' + @nc10;
END;

/*
In this section we set up the filter if someone's searching for
a single stored procedure in Query Store.
*/
IF
(
    @procedure_name IS NOT NULL
AND @procedure_exists = 1
)
BEGIN
    SELECT
        @current_table = 'inserting #procedure_plans',
        @sql = @isolation_level;

    IF @troubleshoot_performance = 1
    BEGIN
        EXECUTE sys.sp_executesql
            @troubleshoot_insert,
          N'@current_table nvarchar(100)',
            @current_table;

        SET STATISTICS XML ON;
    END;

    /*
    Parameter Sensitive Plan variants are queries of their own, with
    object_id 0. Their runtime stats are on the variant plans, so
    the variants of the procedure's queries come along here.

    The variants are a second branch of a UNION ALL rather than an
    apply per query, so the hash join can read sys.query_store_plan
    once. Nested loops read its in-memory part again for every query
    of the procedure, about 14 ms each.
    */
    SELECT
        @procedure_filter =
            CASE
                WHEN @procedure_name_is_pattern = 0
                THEN N'qsq.object_id = OBJECT_ID(@procedure_name_quoted)'
                ELSE N'EXISTS
    (
        SELECT
            1/0
        FROM #procedure_object_ids AS poi
        WHERE poi.[object_id] = qsq.[object_id]
    )'
            END;

    SELECT
        @sql += N'
SELECT DISTINCT
    qsp.plan_id
FROM
(
    SELECT
        query_id = qsq.query_id
    FROM ' + @database_name_quoted + N'.sys.query_store_query AS qsq
    WHERE ' + @procedure_filter +
    CASE
        WHEN @sql_2022_views = 1
        THEN N'

    UNION ALL

    SELECT
        query_id = qsqv.query_variant_query_id
    FROM ' + @database_name_quoted + N'.sys.query_store_query AS qsq
    JOIN ' + @database_name_quoted + N'.sys.query_store_query_variant AS qsqv
      ON qsqv.parent_query_id = qsq.query_id
    WHERE ' + @procedure_filter
        ELSE N''
    END + N'
) AS q
JOIN ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
  ON qsp.query_id = q.query_id
OPTION(RECOMPILE, HASH JOIN/*sp_QuickieStore own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    INSERT
        #procedure_plans
    WITH
        (TABLOCK)
    (
        plan_id
    )
    EXECUTE sys.sp_executesql
        @sql,
      N'@procedure_name_quoted nvarchar(1024)', /* nvarchar(1024) to match the variable's declaration; sysname truncated a quoted 3-part name over 128 chars */
        @procedure_name_quoted;

    IF @troubleshoot_performance = 1
    BEGIN
        SET STATISTICS XML OFF;

        EXECUTE sys.sp_executesql
            @troubleshoot_update,
          N'@current_table nvarchar(100)',
            @current_table;

        EXECUTE sys.sp_executesql
            @troubleshoot_info,
          N'@sql nvarchar(max),
            @current_table nvarchar(100)',
            @sql,
            @current_table;
    END;

    SELECT
        @where_clause += N'    AND   EXISTS
        (
            SELECT
                1/0
            FROM #procedure_plans AS pp
            WHERE pp.plan_id = qsrs.plan_id
        )'  + @nc10;
END; /*End procedure filter table population*/


/*
In this section we set up the filter if someone's searching for
either ad hoc queries or queries from modules.
*/
IF LEN(@query_type) > 0
BEGIN
    SELECT
        @current_table = 'inserting #query_types',
        @sql = @isolation_level;

    IF @troubleshoot_performance = 1
    BEGIN
        EXECUTE sys.sp_executesql
            @troubleshoot_insert,
          N'@current_table nvarchar(100)',
            @current_table;

        SET STATISTICS XML ON;
    END;

    /*
    Parameter Sensitive Plan variants have object_id 0, so they
    take the object_id of their parent query.

    The hash join reads each view once. Nested loops read the
    in-memory part of sys.query_store_plan again for every module
    query, about 14 ms each.
    */
    SELECT
        @sql += N'
SELECT DISTINCT
    qsp.plan_id
FROM ' + @database_name_quoted + N'.sys.query_store_query AS qsq
JOIN ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
  ON qsq.query_id = qsp.query_id' +
    CASE
        WHEN @sql_2022_views = 1
        THEN N'
LEFT JOIN ' + @database_name_quoted + N'.sys.query_store_query_variant AS qsqv
  ON qsqv.query_variant_query_id = qsq.query_id
LEFT JOIN ' + @database_name_quoted + N'.sys.query_store_query AS qsq_parent
  ON qsq_parent.query_id = qsqv.parent_query_id
WHERE ISNULL(qsq_parent.object_id, qsq.object_id) '
        ELSE N'
WHERE qsq.object_id '
    END +
CASE
    WHEN LOWER(@query_type COLLATE Latin1_General_100_CI_AS) LIKE 'a%'
    THEN N'= 0'
    ELSE N'<> 0'
END
+ N'
OPTION(RECOMPILE, HASH JOIN/*sp_QuickieStore own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    INSERT
        #query_types
    WITH
        (TABLOCK)
    (
        plan_id
    )
    EXECUTE sys.sp_executesql
        @sql;

    IF @troubleshoot_performance = 1
    BEGIN
        SET STATISTICS XML OFF;

        EXECUTE sys.sp_executesql
            @troubleshoot_update,
          N'@current_table nvarchar(100)',
            @current_table;

        EXECUTE sys.sp_executesql
            @troubleshoot_info,
          N'@sql nvarchar(max),
            @current_table nvarchar(100)',
            @sql,
            @current_table;
    END;

    SELECT
        @where_clause += N'    AND   EXISTS
        (
            SELECT
                1/0
            FROM #query_types AS qt
            WHERE qt.plan_id = qsrs.plan_id
        )'  + @nc10;
END; /*End query type filter table population*/


/*
This section filters query or plan ids, both inclusive and exclusive
*/
IF
(
   @include_plan_ids  IS NOT NULL
OR @include_query_ids IS NOT NULL
OR @ignore_plan_ids   IS NOT NULL
OR @ignore_query_ids  IS NOT NULL
OR @include_query_hashes IS NOT NULL
OR @include_plan_hashes  IS NOT NULL
OR @include_sql_handles  IS NOT NULL
OR @ignore_query_hashes  IS NOT NULL
OR @ignore_plan_hashes   IS NOT NULL
OR @ignore_sql_handles   IS NOT NULL
)
BEGIN
    SET @filter_cursor =
        CURSOR
        LOCAL
        FORWARD_ONLY
        STATIC
        READ_ONLY
    FOR
    SELECT
        parameter_name,
        parameter_value,
        temp_table_name,
        column_name,
        data_type,
        is_include,
        requires_secondary_processing
    FROM @FilterParameters AS fp;

    OPEN @filter_cursor;

    FETCH NEXT
    FROM @filter_cursor
    INTO
        @param_name,
        @param_value,
        @temp_table,
        @column_name,
        @data_type,
        @is_include,
        @requires_secondary_processing;

    WHILE @@FETCH_STATUS = 0
    BEGIN
        /* Clean parameter value */
        SELECT
            @param_value =
                REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                LTRIM(RTRIM(@param_value)),
                CHAR(10), N' '), CHAR(13), N' '),
                NCHAR(10), N' '), NCHAR(13), N' '),
                NCHAR(9), N' ');

        /* Log current operation if debugging */
        IF @debug = 1
        BEGIN
            RAISERROR('Processing %s with value %s', 0, 0, @param_name, @param_value) WITH NOWAIT;
        END;

        /* Set current table name for troubleshooting */
        SELECT
            @current_table = 'inserting ' + @temp_table;

        /* Choose appropriate string split function based on data type */
        IF @data_type = N'bigint'
        BEGIN
            SELECT
                @split_sql = @string_split_ints;
        END
        ELSE
        BEGIN
            SELECT
                @split_sql = @string_split_strings;
        END;

        /* Execute the initial insert with troubleshooting if enabled */
        IF @troubleshoot_performance = 1
        BEGIN
            EXECUTE sys.sp_executesql
                @troubleshoot_insert,
              N'@current_table nvarchar(100)',
                @current_table;

            SET STATISTICS XML ON;
        END;

        /* Execute the dynamic SQL to populate the temporary table */
        SET @dynamic_sql = N'
        INSERT INTO /*sp_QuickieStore own statement*/
            ' + @temp_table + N'
        WITH
            (TABLOCK)
        (
            ' + @column_name +
      N')
        EXECUTE sys.sp_executesql
            @split_sql,
         N''@ids nvarchar(4000)'',
            @param_value;';

        IF @debug = 1
        BEGIN
            PRINT @dynamic_sql;
        END;

        /* The error handler prints @sql, so point it at this statement and the list it splits */
        SELECT
            @sql =
                N'/* @' + @param_name + N' = ' + @param_value + N' */' +
                @split_sql;

        /* Id lists hold numbers only, so name the bad value here rather than fail a conversion later */
        IF  @data_type = N'bigint'
        AND @param_value LIKE N'%[^0-9, ]%'
        BEGIN
            RAISERROR('@%s takes numbers separated by commas or spaces. You supplied: %s', 11, 1, @param_name, @param_value) WITH NOWAIT;
            RETURN;
        END;

        EXECUTE sys.sp_executesql
            @dynamic_sql,
          N'@split_sql nvarchar(max),
            @param_value nvarchar(4000)',
            @split_sql,
            @param_value;

        IF @troubleshoot_performance = 1
        BEGIN
            SET STATISTICS XML OFF;

            EXECUTE sys.sp_executesql
                @troubleshoot_update,
              N'@current_table nvarchar(100)',
                @current_table;

            EXECUTE sys.sp_executesql
                @troubleshoot_info,
              N'@sql nvarchar(max),
                @current_table nvarchar(100)',
                @split_sql,
                @current_table;
        END;

        /* Secondary processing (for parameters that need to populate plan IDs) */
        IF @requires_secondary_processing = 1
        OR
        (
              @sql_2022_views = 1
          AND @param_name IN (N'include_plan_ids', N'ignore_plan_ids')
        )
        BEGIN
            SELECT
                @current_table = 'inserting #include_plan_ids for ' + @param_name;

            /*
            Build appropriate SQL based on parameter type.
            The hash joins read each Query Store view once. Nested loops
            read the in-memory part of a view again for every id in the
            list, about 14 ms each.
            */
            /*
            A dispatcher plan (Parameter Sensitive Plan optimization) has no
            runtime stats, so in a plan id list it stands for the plans of its
            variants. The list's table holds only the listed plan_ids here.
            */
            IF @param_name = 'include_plan_ids'
            OR @param_name = 'ignore_plan_ids'
            BEGIN
                SET @secondary_sql = @isolation_level;

                SELECT @secondary_sql += N'
                SELECT
                    qsp.plan_id
                FROM ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
                WHERE EXISTS
                      (
                          SELECT
                              1/0
                          FROM ' + @database_name_quoted + N'.sys.query_store_query_variant AS qsqv
                          JOIN ' + @temp_table + N' AS idi
                            ON idi.plan_id = qsqv.dispatcher_plan_id
                          WHERE qsqv.query_variant_query_id = qsp.query_id
                      )
                OPTION(RECOMPILE, HASH JOIN/*sp_QuickieStore own statement*/);' + @nc10;
            END;
            ELSE

            IF @param_name = 'include_query_ids'
            OR @param_name = 'ignore_query_ids'
            BEGIN
                SET @secondary_sql = @isolation_level;

                SELECT @secondary_sql += N'
                SELECT DISTINCT
                    qsp.plan_id
                FROM ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
                WHERE EXISTS
                      (
                          SELECT
                              1/0
                          FROM #' +
                              CASE
                                  WHEN @is_include = 1
                                  THEN N'include'
                                  ELSE N'ignore'
                              END +
                              N'_query_ids AS iqi
                          WHERE iqi.query_id = qsp.query_id
                      )' +
                CASE
                    WHEN @sql_2022_views = 1
                    THEN N'
                /* A parent query_id covers its variants, which have the runtime stats */
                UNION ALL
                SELECT
                    qsp.plan_id
                FROM ' + @database_name_quoted + N'.sys.query_store_query_variant AS qsqv
                JOIN ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
                  ON qsp.query_id = qsqv.query_variant_query_id
                WHERE EXISTS
                      (
                          SELECT
                              1/0
                          FROM #' +
                              CASE
                                  WHEN @is_include = 1
                                  THEN N'include'
                                  ELSE N'ignore'
                              END +
                              N'_query_ids AS iqi
                          WHERE iqi.query_id = qsqv.parent_query_id
                      )'
                    ELSE N''
                END + N'
                OPTION(RECOMPILE, HASH JOIN/*sp_QuickieStore own statement*/);' + @nc10;
            END;
            ELSE

            IF @param_name = 'include_query_hashes'
            OR @param_name = 'ignore_query_hashes'
            BEGIN
                SET @secondary_sql = @isolation_level;

                SELECT @secondary_sql += N'
                SELECT DISTINCT
                    qsp.plan_id
                FROM ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
                WHERE EXISTS
                      (
                          SELECT
                              1/0
                          FROM ' + @database_name_quoted + N'.sys.query_store_query AS qsq
                          WHERE qsq.query_id = qsp.query_id
                          AND   EXISTS
                                (
                                    SELECT
                                        1/0
                                    FROM #' +
                                        CASE
                                            WHEN @is_include = 1
                                            THEN N'include'
                                            ELSE N'ignore'
                                         END +
                                         N'_query_hashes AS iqh
                                    WHERE iqh.query_hash = qsq.query_hash
                                )
                      )
                OPTION(RECOMPILE, HASH JOIN/*sp_QuickieStore own statement*/);' + @nc10;
            END;
            ELSE

            IF @param_name = 'include_plan_hashes'
            OR @param_name = 'ignore_plan_hashes'
            BEGIN
                SET @secondary_sql = @isolation_level;

                SELECT @secondary_sql += N'
                SELECT DISTINCT
                    qsp.plan_id
                FROM ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
                WHERE EXISTS
                      (
                          SELECT
                              1/0
                          FROM #' +
                              CASE
                                  WHEN @is_include = 1
                                  THEN N'include'
                                  ELSE N'ignore'
                              END + N'_plan_hashes AS iph
                          WHERE iph.plan_hash = qsp.query_plan_hash
                      )
                OPTION(RECOMPILE, HASH JOIN/*sp_QuickieStore own statement*/);' + @nc10;
            END;
            ELSE

            IF @param_name = 'include_sql_handles'
            OR @param_name = 'ignore_sql_handles'
            BEGIN
                SET @secondary_sql = @isolation_level;

                SELECT @secondary_sql += N'
                SELECT DISTINCT
                    qsp.plan_id
                FROM ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
                WHERE EXISTS
                      (
                          SELECT
                              1/0
                          FROM ' + @database_name_quoted + N'.sys.query_store_query AS qsq
                          WHERE qsp.query_id = qsq.query_id
                          AND EXISTS
                              (
                                  SELECT
                                      1/0
                                  FROM ' + @database_name_quoted + N'.sys.query_store_query_text AS qsqt
                                  WHERE qsqt.query_text_id = qsq.query_text_id
                                  AND   EXISTS
                                        (
                                            SELECT
                                                1/0
                                            FROM #' +
                                                CASE
                                                    WHEN @is_include = 1
                                                    THEN N'include'
                                                    ELSE N'ignore'
                                                END + N'_sql_handles AS ish
                                            WHERE ish.sql_handle = qsqt.statement_sql_handle
                                        )
                              )
                      )
                OPTION(RECOMPILE, HASH JOIN/*sp_QuickieStore own statement*/);' + @nc10;
            END;

            /* Process secondary sql if defined */
            IF @secondary_sql IS NOT NULL
            BEGIN
                IF @troubleshoot_performance = 1
                BEGIN
                    EXECUTE sys.sp_executesql
                        @troubleshoot_insert,
                      N'@current_table nvarchar(100)',
                        @current_table;

                    SET STATISTICS XML ON;
                END;

                IF @debug = 1
                BEGIN
                    PRINT @secondary_sql;
                END;

                SELECT
                    @sql = @secondary_sql;

                /* Insert into the correct target table based on include/ignore */
                IF @is_include = 1
                BEGIN
                    INSERT INTO
                        #include_plan_ids
                    WITH
                        (TABLOCK)
                    (
                        plan_id
                    )
                    EXECUTE sys.sp_executesql
                        @secondary_sql;
                END
                ELSE
                BEGIN
                    INSERT INTO
                        #ignore_plan_ids
                    WITH
                        (TABLOCK)
                    (
                        plan_id
                    )
                    EXECUTE sys.sp_executesql
                        @secondary_sql;
                END;

                IF @troubleshoot_performance = 1
                BEGIN
                    SET STATISTICS XML OFF;

                    EXECUTE sys.sp_executesql
                        @troubleshoot_update,
                      N'@current_table nvarchar(100)',
                        @current_table;

                    EXECUTE sys.sp_executesql
                        @troubleshoot_info,
                      N'@sql nvarchar(max), @current_table nvarchar(100)',
                        @secondary_sql,
                        @current_table;
                END;
            END;
        END;

        /* Update where clause based on parameter type */
        IF @param_name = 'include_plan_ids'
        OR @param_name = 'ignore_plan_ids'
        OR @requires_secondary_processing = 1
        BEGIN
            /* Choose the correct table and exists/not exists operator */
            SELECT
                @temp_target_table =
                    CASE
                        WHEN @is_include = 1
                        THEN N'#include_plan_ids'
                        ELSE N'#ignore_plan_ids'
                    END,
                @exist_or_not_exist =
                    CASE
                        WHEN @is_include = 1
                        THEN N'EXISTS'
                        ELSE N'NOT EXISTS'
                    END;

            /* Add the filter condition to the where clause */
            SELECT
                @where_clause +=
                N'AND   ' +
                @exist_or_not_exist +
                N'
              (
                 SELECT
                    1/0
                 FROM ' + @temp_target_table + N' AS idi
                 WHERE idi.plan_id = qsrs.plan_id
              )' + @nc10;

              IF @debug = 1
              BEGIN
                  PRINT @where_clause;
              END;
        END;

        FETCH NEXT
        FROM @filter_cursor
        INTO
            @param_name,
            @param_value,
            @temp_table,
            @column_name,
            @data_type,
            @is_include,
            @requires_secondary_processing;
    END;
END; /*End hash and handle filtering*/

IF @sql_2022_views = 1
BEGIN
    IF @only_queries_with_hints = 1
    BEGIN
        SELECT
            @current_table = 'inserting #only_queries_with_hints',
            @sql = @isolation_level;

        IF @troubleshoot_performance = 1
        BEGIN
            EXECUTE sys.sp_executesql
                @troubleshoot_insert,
              N'@current_table nvarchar(100)',
                @current_table;

            SET STATISTICS XML ON;
        END;

        SELECT
            @sql += N'
    SELECT DISTINCT
        qsp.plan_id
    FROM ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
    WHERE EXISTS
          (
              SELECT
                  1/0
              FROM ' + @database_name_quoted + N'.sys.query_store_query_hints AS qsqh
              WHERE qsqh.query_id = qsp.query_id
          )
    /* A hint on a parent query applies to its variants, which have the runtime stats */
    OR    EXISTS
          (
              SELECT
                  1/0
              FROM ' + @database_name_quoted + N'.sys.query_store_query_variant AS qsqv
              JOIN ' + @database_name_quoted + N'.sys.query_store_query_hints AS qsqh
                ON qsqh.query_id = qsqv.parent_query_id
              WHERE qsqv.query_variant_query_id = qsp.query_id
          )';

        SELECT
            @sql += N'
    OPTION(RECOMPILE/*sp_QuickieStore own statement*/);' + @nc10;

        IF @debug = 1
        BEGIN
            PRINT LEN(@sql);
            PRINT @sql;
        END;

        INSERT
            #only_queries_with_hints
        WITH
            (TABLOCK)
        (
            plan_id
        )
        EXECUTE sys.sp_executesql
            @sql;

        IF @troubleshoot_performance = 1
        BEGIN
            SET STATISTICS XML OFF;

            EXECUTE sys.sp_executesql
                @troubleshoot_update,
              N'@current_table nvarchar(100)',
                @current_table;

            EXECUTE sys.sp_executesql
                @troubleshoot_info,
              N'@sql nvarchar(max),
                @current_table nvarchar(100)',
                @sql,
                @current_table;
        END;

        SELECT
            @where_clause += N'    AND   EXISTS
           (
               SELECT
                   1/0
               FROM #only_queries_with_hints AS qst
               WHERE qst.plan_id = qsrs.plan_id
           )' + @nc10;
    END;

    IF @only_queries_with_feedback = 1
    BEGIN
        SELECT
            @current_table = 'inserting #only_queries_with_feedback',
            @sql = @isolation_level;

        IF @troubleshoot_performance = 1
        BEGIN
            EXECUTE sys.sp_executesql
                @troubleshoot_insert,
              N'@current_table nvarchar(100)',
                @current_table;

            SET STATISTICS XML ON;
        END;

        SELECT
            @sql += N'
    SELECT DISTINCT
        qsp.plan_id
    FROM ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
    WHERE EXISTS
          (
              SELECT
                  1/0
              FROM ' + @database_name_quoted + N'.sys.query_store_plan_feedback AS qsqf
              WHERE qsqf.plan_id = qsp.plan_id
          )';

        SELECT
            @sql += N'
    OPTION(RECOMPILE/*sp_QuickieStore own statement*/);' + @nc10;

        IF @debug = 1
        BEGIN
            PRINT LEN(@sql);
            PRINT @sql;
        END;

        INSERT
            #only_queries_with_feedback
        WITH
            (TABLOCK)
        (
            plan_id
        )
        EXECUTE sys.sp_executesql
            @sql;

        IF @troubleshoot_performance = 1
        BEGIN
            SET STATISTICS XML OFF;

            EXECUTE sys.sp_executesql
                @troubleshoot_update,
              N'@current_table nvarchar(100)',
                @current_table;

            EXECUTE sys.sp_executesql
                @troubleshoot_info,
              N'@sql nvarchar(max),
                @current_table nvarchar(100)',
                @sql,
                @current_table;
        END;

        SELECT
            @where_clause += N'    AND   EXISTS
           (
               SELECT
                   1/0
               FROM #only_queries_with_feedback AS qst
               WHERE qst.plan_id = qsrs.plan_id
           )' + @nc10;
    END;

    IF @only_queries_with_variants = 1
    BEGIN
        SELECT
            @current_table = 'inserting #only_queries_with_variants',
            @sql = @isolation_level;

        IF @troubleshoot_performance = 1
        BEGIN
            EXECUTE sys.sp_executesql
                @troubleshoot_insert,
              N'@current_table nvarchar(100)',
                @current_table;

            SET STATISTICS XML ON;
        END;

        SELECT
            @sql += N'
    SELECT DISTINCT
        qsp.plan_id
    FROM ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
    WHERE EXISTS
          (
              SELECT
                  1/0
              FROM ' + @database_name_quoted + N'.sys.query_store_query_variant AS qsqv
              WHERE qsqv.query_variant_query_id = qsp.query_id
          )';

        SELECT
            @sql += N'
    OPTION(RECOMPILE/*sp_QuickieStore own statement*/);' + @nc10;

        IF @debug = 1
        BEGIN
            PRINT LEN(@sql);
            PRINT @sql;
        END;

        INSERT
            #only_queries_with_variants
        WITH
            (TABLOCK)
        (
            plan_id
        )
        EXECUTE sys.sp_executesql
            @sql;

        IF @troubleshoot_performance = 1
        BEGIN
            SET STATISTICS XML OFF;

            EXECUTE sys.sp_executesql
                @troubleshoot_update,
              N'@current_table nvarchar(100)',
                @current_table;

            EXECUTE sys.sp_executesql
                @troubleshoot_info,
              N'@sql nvarchar(max),
                @current_table nvarchar(100)',
                @sql,
                @current_table;
        END;

        SELECT
            @where_clause += N'    AND   EXISTS
           (
               SELECT
                   1/0
               FROM #only_queries_with_variants AS qst
               WHERE qst.plan_id = qsrs.plan_id
           )' + @nc10;
    END;
END;

IF
(
     @only_queries_with_forced_plans = 1
  OR @only_queries_with_forced_plan_failures = 1
)
BEGIN
    SELECT
        @current_table = 'inserting #forced_plans_failures',
        @sql = @isolation_level;

    IF @troubleshoot_performance = 1
    BEGIN
        EXECUTE sys.sp_executesql
            @troubleshoot_insert,
          N'@current_table nvarchar(100)',
            @current_table;

        SET STATISTICS XML ON;
    END;

    /*
    Every plan of a query that has a forced plan: when forcing fails, the
    query runs on another of its plans. A forced dispatcher plan (2022+)
    brings in all of the variants of its query.
    */
    SELECT
        @sql += N'
SELECT
    qsp.plan_id
FROM ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
WHERE EXISTS
      (
          SELECT
              1/0
          FROM
          (
              SELECT
                  qsf.query_id
              FROM ' + @database_name_quoted + N'.sys.query_store_plan AS qsf
              WHERE qsf.is_forced_plan = 1' +
        CASE
            WHEN @only_queries_with_forced_plan_failures = 1
            THEN N'
              AND   qsf.last_force_failure_reason > 0'
            ELSE N''
        END +
        CASE
            WHEN @sql_2022_views = 1
            THEN N'
              UNION ALL
              SELECT
                  query_id = qsqv.query_variant_query_id
              FROM ' + @database_name_quoted + N'.sys.query_store_plan AS qsf
              JOIN ' + @database_name_quoted + N'.sys.query_store_query_variant AS qsqv
                ON qsqv.dispatcher_plan_id = qsf.plan_id
              WHERE qsf.is_forced_plan = 1' +
                CASE
                    WHEN @only_queries_with_forced_plan_failures = 1
                    THEN N'
              AND   qsf.last_force_failure_reason > 0'
                    ELSE N''
                END
            ELSE N''
        END;

    SELECT
        @sql += N'
          ) AS forced
          WHERE forced.query_id = qsp.query_id
      )
OPTION(RECOMPILE, HASH JOIN/*sp_QuickieStore own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    INSERT
        #forced_plans_failures
    WITH
        (TABLOCK)
    (
        plan_id
    )
    EXECUTE sys.sp_executesql
        @sql;

    IF @troubleshoot_performance = 1
    BEGIN
        SET STATISTICS XML OFF;

        EXECUTE sys.sp_executesql
            @troubleshoot_update,
          N'@current_table nvarchar(100)',
            @current_table;

        EXECUTE sys.sp_executesql
            @troubleshoot_info,
          N'@sql nvarchar(max),
            @current_table nvarchar(100)',
            @sql,
            @current_table;
    END;

    SELECT
        @where_clause += N'    AND   EXISTS
       (
           SELECT
               1/0
           FROM #forced_plans_failures AS fpf
           WHERE fpf.plan_id = qsrs.plan_id
       )' + @nc10;
END;

/*
Text searches run under a binary collation, which is several times
cheaper than a linguistic LIKE over query_sql_text. query_sql_text is
SQL_Latin1_General_CP1_CI_AS whatever the database collation is, so
a plain LIKE on it was always case-insensitive. Both sides are upper-cased
first so the matches stay the same, and the search text is upper-cased
under the column's collation, because a Turkish collation would turn
i into a dotted capital I that the binary match can't find.
*/
DECLARE
    /* nvarchar(max), so nothing is cut before the length is checked */
    @text_search_pattern nvarchar(max),
    @text_search_length integer;

IF
(
    @query_text_search IS NOT NULL
 OR @query_text_search_not IS NOT NULL
)
BEGIN
    SELECT
        @text_search_column = N'UPPER(qsqt.query_sql_text) COLLATE Latin1_General_100_BIN2',
        @text_search_open = N'UPPER(',
        @text_search_close =
            N' COLLATE SQL_Latin1_General_CP1_CI_AS) COLLATE Latin1_General_100_BIN2' +
            CASE
                /* A single quote as the escape character has to be doubled inside the literal */
                WHEN @escape_brackets = 1
                THEN N' ESCAPE ''' +
                     REPLACE(UPPER(@escape_character COLLATE SQL_Latin1_General_CP1_CI_AS), N'''', N'''''') +
                     N''''
                ELSE N''
            END;
END;

IF @query_text_search IS NOT NULL
BEGIN
    SELECT
        @text_search_pattern = @query_text_search;

    IF
    (
        LEFT
        (
            @text_search_pattern,
            1
        ) <> N'%'
    )
    BEGIN
        SELECT
            @text_search_pattern =
                N'%' + @text_search_pattern;
    END;

    IF
    (
        LEFT
        (
            REVERSE
            (
                @text_search_pattern
            ),
            1
        ) <> N'%'
    )
    BEGIN
        SELECT
            @text_search_pattern =
                @text_search_pattern + N'%';
    END;

    /* If our query texts contains square brackets (common in Entity Framework queries), add a leading escape character to each bracket character */
    /* The escape character itself is doubled first, or LIKE reads it as escaping the next character. When it is [, ] or _ the doubling already escapes that character, so it is not escaped again */
    IF @escape_brackets = 1
    BEGIN
        SELECT
            @text_search_pattern =
                REPLACE(REPLACE(REPLACE(REPLACE(
                    @text_search_pattern,
                @escape_character, @escape_character + @escape_character),
                N'[', CASE WHEN @escape_character = N'[' THEN N'[' ELSE @escape_character + N'[' END),
                N']', CASE WHEN @escape_character = N']' THEN N']' ELSE @escape_character + N']' END),
                N'_', CASE WHEN @escape_character = N'_' THEN N'_' ELSE @escape_character + N'_' END);
    END;

    SELECT
        @text_search_length = DATALENGTH(@text_search_pattern) / 2;

    IF @text_search_length > 4000
    BEGIN
        RAISERROR('@query_text_search is %i characters long with its wildcards and escape characters, and LIKE takes at most 4000. Use a shorter piece of the text.', 11, 1, @text_search_length) WITH NOWAIT;
        RETURN;
    END;

    SELECT
        @query_text_search = @text_search_pattern;

    SELECT
        @current_table = 'inserting #query_text_search',
        @sql = @isolation_level;

    IF @troubleshoot_performance = 1
    BEGIN
        EXECUTE sys.sp_executesql
            @troubleshoot_insert,
          N'@current_table nvarchar(100)',
            @current_table;

        SET STATISTICS XML ON;
    END;

    SELECT
        @sql += N'
SELECT DISTINCT
    qsp.plan_id
FROM ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
WHERE EXISTS
      (
          SELECT
              1/0
          FROM ' + @database_name_quoted + N'.sys.query_store_query AS qsq
          WHERE qsp.query_id = qsq.query_id
          AND EXISTS
              (
                  SELECT
                      1/0
                  FROM ' + @database_name_quoted + N'.sys.query_store_query_text AS qsqt
                  WHERE qsqt.query_text_id = qsq.query_text_id
                  AND   ' + @text_search_column + N' LIKE ' + @text_search_open + N'@query_text_search' + @text_search_close + N'
              )
      )';

    /* @text_search_close carries the ESCAPE clause when @escape_brackets = 1 */

/*If we're searching by a procedure name, limit the text search to it */
IF
(
    @procedure_name IS NOT NULL
AND @procedure_exists = 1
)
BEGIN
    SELECT
        @sql += N'
    AND   EXISTS
          (
              SELECT
                  1/0
              FROM #procedure_plans AS pp
              WHERE pp.plan_id = qsp.plan_id
          )';
END;

    SELECT
        @sql += N'
    OPTION(RECOMPILE/*sp_QuickieStore own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    INSERT
        #query_text_search
    WITH
        (TABLOCK)
    (
        plan_id
    )
    EXECUTE sys.sp_executesql
        @sql,
      N'@query_text_search nvarchar(4000)',
        @query_text_search;

    IF @troubleshoot_performance = 1
    BEGIN
        SET STATISTICS XML OFF;

        EXECUTE sys.sp_executesql
            @troubleshoot_update,
          N'@current_table nvarchar(100)',
            @current_table;

        EXECUTE sys.sp_executesql
            @troubleshoot_info,
          N'@sql nvarchar(max),
            @current_table nvarchar(100)',
            @sql,
            @current_table;
    END;

    SELECT
        @where_clause += N'    AND   EXISTS
       (
           SELECT
               1/0
           FROM #query_text_search AS qst
           WHERE qst.plan_id = qsrs.plan_id
       )' + @nc10;
END;

IF @query_text_search_not IS NOT NULL
BEGIN
    SELECT
        @text_search_pattern = @query_text_search_not;

    IF
    (
        LEFT
        (
            @text_search_pattern,
            1
        ) <> N'%'
    )
    BEGIN
        SELECT
            @text_search_pattern =
                N'%' + @text_search_pattern;
    END;

    IF
    (
        LEFT
        (
            REVERSE
            (
                @text_search_pattern
            ),
            1
        ) <> N'%'
    )
    BEGIN
        SELECT
            @text_search_pattern =
                @text_search_pattern + N'%';
    END;

    /* If our query texts contains square brackets (common in Entity Framework queries), add a leading escape character to each bracket character */
    /* The escape character itself is doubled first, or LIKE reads it as escaping the next character. When it is [, ] or _ the doubling already escapes that character, so it is not escaped again */
    IF @escape_brackets = 1
    BEGIN
        SELECT
            @text_search_pattern =
                REPLACE(REPLACE(REPLACE(REPLACE(
                    @text_search_pattern,
                @escape_character, @escape_character + @escape_character),
                N'[', CASE WHEN @escape_character = N'[' THEN N'[' ELSE @escape_character + N'[' END),
                N']', CASE WHEN @escape_character = N']' THEN N']' ELSE @escape_character + N']' END),
                N'_', CASE WHEN @escape_character = N'_' THEN N'_' ELSE @escape_character + N'_' END);
    END;

    SELECT
        @text_search_length = DATALENGTH(@text_search_pattern) / 2;

    IF @text_search_length > 4000
    BEGIN
        RAISERROR('@query_text_search_not is %i characters long with its wildcards and escape characters, and LIKE takes at most 4000. Use a shorter piece of the text.', 11, 1, @text_search_length) WITH NOWAIT;
        RETURN;
    END;

    SELECT
        @query_text_search_not = @text_search_pattern;

    SELECT
        @current_table = 'inserting #query_text_search_not',
        @sql = @isolation_level;

    IF @troubleshoot_performance = 1
    BEGIN
        EXECUTE sys.sp_executesql
            @troubleshoot_insert,
          N'@current_table nvarchar(100)',
            @current_table;

        SET STATISTICS XML ON;
    END;

    SELECT
        @sql += N'
SELECT DISTINCT
    qsp.plan_id
FROM ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
WHERE EXISTS
      (
          SELECT
              1/0
          FROM ' + @database_name_quoted + N'.sys.query_store_query AS qsq
          WHERE qsp.query_id = qsq.query_id
          AND EXISTS
              (
                  SELECT
                      1/0
                  FROM ' + @database_name_quoted + N'.sys.query_store_query_text AS qsqt
                  WHERE qsqt.query_text_id = qsq.query_text_id
                  AND   ' + @text_search_column + N' LIKE ' + @text_search_open + N'@query_text_search_not' + @text_search_close + N'
              )
      )';

    /* @text_search_close carries the ESCAPE clause when @escape_brackets = 1 */

/*If we're searching by a procedure name, limit the text search to it */
IF
(
    @procedure_name IS NOT NULL
AND @procedure_exists = 1
)
BEGIN
    SELECT
        @sql += N'
    AND   EXISTS
          (
              SELECT
                  1/0
              FROM #procedure_plans AS pp
              WHERE pp.plan_id = qsp.plan_id
          )';
END;

    SELECT
        @sql += N'
    OPTION(RECOMPILE/*sp_QuickieStore own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    INSERT
        #query_text_search_not
    WITH
        (TABLOCK)
    (
        plan_id
    )
    EXECUTE sys.sp_executesql
        @sql,
      N'@query_text_search_not nvarchar(4000)',
        @query_text_search_not;

    IF @troubleshoot_performance = 1
    BEGIN
        SET STATISTICS XML OFF;

        EXECUTE sys.sp_executesql
            @troubleshoot_update,
          N'@current_table nvarchar(100)',
            @current_table;

        EXECUTE sys.sp_executesql
            @troubleshoot_info,
          N'@sql nvarchar(max),
            @current_table nvarchar(100)',
            @sql,
            @current_table;
    END;

    SELECT
        @where_clause += N'    AND   NOT EXISTS
       (
           SELECT
               1/0
           FROM #query_text_search_not AS qst
           WHERE qst.plan_id = qsrs.plan_id
       )' + @nc10;
END;

/*
Validate wait stats stuff
*/
IF @wait_filter IS NOT NULL
BEGIN
    BEGIN
        SELECT
            @current_table = 'inserting #wait_filter',
            @sql = @isolation_level;

        IF @troubleshoot_performance = 1
        BEGIN
            EXECUTE sys.sp_executesql
                @troubleshoot_insert,
              N'@current_table nvarchar(100)',
                @current_table;

            SET STATISTICS XML ON;
        END;

        /*
        No TOP here: this is a filter, and @top applies after all of
        the filters. A TOP here kept only the plans with the most of
        this wait, so other filters could leave nothing behind.
        */
        SELECT
            @sql += N'
SELECT
    qsws.plan_id
FROM  ' + @database_name_quoted + N'.sys.query_store_wait_stats AS qsws
/*
Only waits of runtime stats rows that pass the time period,
execution type, and work hours filters count. In regression mode
a plan with such waits in either time period qualifies.
*/
JOIN  ' + @database_name_quoted + N'.sys.query_store_runtime_stats AS qsrs
  ON  qsws.plan_id = qsrs.plan_id
  AND qsws.runtime_stats_interval_id = qsrs.runtime_stats_interval_id
  AND qsws.execution_type = qsrs.execution_type
WHERE 1 = 1
AND
(
    (
        1 = 1
        ' + @window_clause + N'
    )' +
CASE
    WHEN @regression_mode = 1
    THEN N'
 OR (
        1 = 1
        ' +
        REPLACE
        (
            REPLACE
            (
                @window_clause,
                '@start_date',
                '@regression_baseline_start_date'
            ),
            '@end_date',
            '@regression_baseline_end_date'
        ) + N'
    )'
    ELSE N''
END
+ N'
)
AND   qsws.wait_category = ' +
CASE @wait_filter
     WHEN 'cpu' THEN N'1'
     WHEN 'lock' THEN N'3'
     WHEN 'locks' THEN N'3'
     WHEN 'latch' THEN N'4'
     WHEN 'latches' THEN N'4'
     WHEN 'buffer latch' THEN N'5'
     WHEN 'buffer latches' THEN N'5'
     WHEN 'buffer io' THEN N'6'
     WHEN 'log' THEN N'14'
     WHEN 'log io' THEN N'14'
     WHEN 'network' THEN N'15'
     WHEN 'network io' THEN N'15'
     WHEN 'parallel' THEN N'16'
     WHEN 'parallelism' THEN N'16'
     WHEN 'memory' THEN N'17'
END
+ N'
GROUP BY
    qsws.plan_id
HAVING
    SUM(qsws.avg_query_wait_time_ms) > 0
OPTION(RECOMPILE/*sp_QuickieStore own statement*/);' + @nc10;
    END;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    INSERT
        #wait_filter
    WITH
        (TABLOCK)
    (
        plan_id
    )
    EXECUTE sys.sp_executesql
        @sql,
      N'@start_date datetimeoffset(7),
        @end_date datetimeoffset(7),
        @regression_baseline_start_date datetimeoffset(7),
        @regression_baseline_end_date datetimeoffset(7),
        @execution_type_desc nvarchar(60),
        @work_start_utc time(0),
        @work_end_utc time(0)',
        @start_date,
        @end_date,
        @regression_baseline_start_date,
        @regression_baseline_end_date,
        @execution_type_desc,
        @work_start_utc,
        @work_end_utc;

    IF @troubleshoot_performance = 1
    BEGIN
        SET STATISTICS XML OFF;

        EXECUTE sys.sp_executesql
            @troubleshoot_update,
          N'@current_table nvarchar(100)',
            @current_table;

        EXECUTE sys.sp_executesql
            @troubleshoot_info,
          N'@sql nvarchar(max),
            @current_table nvarchar(100)',
            @sql,
            @current_table;
    END;

    SELECT
        @where_clause += N'AND   EXISTS
       (
           SELECT
               1/0
           FROM #wait_filter AS wf
           WHERE wf.plan_id = qsrs.plan_id
       )' + @nc10;
END;

/*
This section screens out index create and alter statements because who cares
*/
IF @include_maintenance = 0
BEGIN
SELECT
    @current_table = 'inserting #maintenance_plans',
    @sql = @isolation_level;

IF @troubleshoot_performance = 1
BEGIN
    EXECUTE sys.sp_executesql
        @troubleshoot_insert,
      N'@current_table nvarchar(100)',
        @current_table;

    SET STATISTICS XML ON;
END;

SELECT
    @sql += @maintenance_plans_sql;

IF @debug = 1
BEGIN
    PRINT LEN(@sql);
    PRINT @sql;
END;

INSERT
    #maintenance_plans
WITH
    (TABLOCK)
(
    plan_id
)
EXECUTE sys.sp_executesql
    @sql;

/*
Run from inside the database, the statement above is stored there too,
and it cannot list its own plan the first time, so list them again.
*/
IF DB_ID() = @database_id
BEGIN
    TRUNCATE TABLE
        #maintenance_plans;

    INSERT
        #maintenance_plans
    WITH
        (TABLOCK)
    (
        plan_id
    )
    EXECUTE sys.sp_executesql
        @sql;
END;

IF @troubleshoot_performance = 1
BEGIN
    SET STATISTICS XML OFF;

    EXECUTE sys.sp_executesql
        @troubleshoot_update,
      N'@current_table nvarchar(100)',
        @current_table;

    EXECUTE sys.sp_executesql
        @troubleshoot_info,
      N'@sql nvarchar(max),
        @current_table nvarchar(100)',
        @sql,
        @current_table;
END;

SELECT
    @where_clause += N'    AND   NOT EXISTS
      (
          SELECT
              1/0
          FROM #maintenance_plans AS mp
          WHERE mp.plan_id = qsrs.plan_id
      )' + @nc10;
END;

/*
Filtering by @execution_count is non-trivial.
In the Query Store DMVs, execution counts only exist in
sys.query_store_runtime_stats.
That DMV has no query_id column (or anything similar),
but we promised that @execution_count would filter by the
number of executions of the query.
The best column for us in the DMV is plan_id, so we need
to get from there to query_id.
Because we do most of our filtering work in #distinct_plans,
we must also make what we do here compatible with that.

In conclusion, we want produce a temp table holding the
plan_ids for the queries with @execution_count or more executions.

This is similar to the sort-helping tables that you are
about to see, but easier because we do not need to return or sort
by the execution count.
We just need to know that these plans have enough executions.

The rows are summed per query, and query_id comes from
sys.query_store_plan, which has it, instead of a join to
sys.query_store_query.

The executions are counted in the current time period only, over
every plan of the query: the execution type and work hours filters
apply to them, and the filters that choose plans do not. Every
plan_id of a query that has enough of them goes into the table,
whether or not that plan ran in the current period. In
regression mode this table also filters the baseline time period,
and a plan that only ran in the baseline would otherwise be
filtered out of the comparison it belongs in.
*/
IF @execution_count > 0
BEGIN
    SELECT
        @current_table = 'inserting #plan_ids_having_enough_executions',
        @sql = @isolation_level;

    IF @troubleshoot_performance = 1
    BEGIN
        EXECUTE sys.sp_executesql
            @troubleshoot_insert,
          N'@current_table nvarchar(100)',
            @current_table;

        SET STATISTICS XML ON;
    END;

    SELECT
        @sql += N'
    SELECT
        qsp_all.plan_id
    FROM
    (
       SELECT
           qsp.query_id
       FROM ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
       JOIN ' + @database_name_quoted + N'.sys.query_store_runtime_stats AS qsrs
         ON qsp.plan_id = qsrs.plan_id
       WHERE 1 = 1
       ' + @window_clause
         + N'
       GROUP BY
           qsp.query_id
       HAVING
           SUM(qsrs.count_executions) >= @execution_count
    ) AS qualifying_queries
    JOIN ' + @database_name_quoted + N'.sys.query_store_plan AS qsp_all
      ON qsp_all.query_id = qualifying_queries.query_id
    OPTION(RECOMPILE, HASH JOIN/*sp_QuickieStore own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    INSERT
        #plan_ids_having_enough_executions
    WITH
        (TABLOCK)
    (
        plan_id
    )
    EXECUTE sys.sp_executesql
        @sql,
        @parameters,
        @top,
        @start_date,
        @end_date,
        @execution_count,
        @duration_ms,
        @execution_type_desc,
        @database_id,
        @queries_top,
        @work_start_utc,
        @work_end_utc,
        @regression_baseline_start_date,
        @regression_baseline_end_date;

    IF @troubleshoot_performance = 1
    BEGIN
        SET STATISTICS XML OFF;

        EXECUTE sys.sp_executesql
            @troubleshoot_update,
          N'@current_table nvarchar(100)',
            @current_table;

        EXECUTE sys.sp_executesql
            @troubleshoot_info,
          N'@sql nvarchar(max),
            @current_table nvarchar(100)',
            @sql,
            @current_table;
    END;

SELECT
    @where_clause += N'    AND EXISTS
    (
        SELECT
            1/0
        FROM #plan_ids_having_enough_executions AS enough_executions
        WHERE enough_executions.plan_id = qsrs.plan_id
    )' + @nc10;
END;

/*
Tidy up the where clause a bit
*/
SELECT
    @where_clause =
        SUBSTRING
        (
            @where_clause,
            1,
            LEN(@where_clause) - 1
        );

/*
Regression mode differs significantly from our defaults.
In this mode, we measure every query hash in the time period
specified by @regression_baseline_start_date and
@regression_baseline_end_date ("the baseline time period").
Our measurements are taken based on the metric given
by @sort_order.
For all of the hashes we have taken measurements for, we
make the same measurement for the time period specified
by @start_date and @end_date ("the current time period").
We then compare each hashes' measurement across the two
time periods, by the means specified by
@regression_comparator and take the @top results ordered by
@regression_direction.
We then get every plan_id in both time periods for those
query hashes and carry on as normal.

This gives us three immediate concerns. We:
   1) Need to adjust our @where_clause to refer to the
      baseline time period.
   2) Need all of the queries from the baseline time
      period (rather than just the @top whatever).
   3) Are interested in the query hashes rather than
      just plan_ids.

We address part of the first concern immediately.
Later, we will do some wicked and foul things to
modify our dynamic SQL's usages of @where_clause
to use @regression_where_clause.
*/
IF @regression_mode = 1
BEGIN

/*
Fragility note for future maintainers:

This block rebuilds @where_clause into @regression_where_clause by
textually replacing the tokens '@start_date' and '@end_date' with their
regression-baseline counterparts. It works today because the ONLY site
that introduces those tokens into @where_clause is the date-range
filter added further up (look for
    "qsrs.last_execution_time >= @start_date
     AND qsrs.first_execution_time < @end_date")
and that's exactly the fragment we want rewritten for the baseline
window.

If a new filter is ever added that references @start_date or @end_date
for a DIFFERENT purpose (e.g. a statistical lookback window that should
NOT move with the regression baseline), this string REPLACE will
silently corrupt it. Either:
  - don't use @start_date / @end_date as parameter names in any other
    @where_clause += fragment, or
  - switch to a sentinel-token approach (e.g. build with '{{start}}'
    / '{{end}}' and REPLACE to the appropriate parameter name per
    window) so the regression rewrite is explicit.
*/
SELECT
    @regression_where_clause =
        REPLACE
        (
            REPLACE
            (
                @where_clause,
                '@start_date',
                '@regression_baseline_start_date'
            ),
           '@end_date',
           '@regression_baseline_end_date'
        );

    /*
    A row that overlaps both periods belongs to the current one, so the
    baseline leaves it out. Added after the REPLACE so these two dates
    keep naming the current period.
    */
    IF @start_date <= @end_date
    BEGIN
        SELECT
            @regression_where_clause += @nc10 +
                N'    AND   NOT (qsrs.last_execution_time >= @start_date AND qsrs.first_execution_time < @end_date)' + @nc10;
    END;
END;

/*
Populate sort-helping tables, if needed.

In theory, these exist just to put in scope
columns that wouldn't normally be in scope.
However, they're also quite helpful for the next
temp table, #distinct_plans.

Note that this block must come after we are done with
anything that edits @where_clause because we want to use
that here.

Regression mode complicates this process considerably.
It forces us to use different dates.
We also have to adjust @top.

Luckily, the 'plan count by hashes' sort
order is not supported in regression mode.
Earlier on, we throw an error if somebody
tries (it just doesn't make sense).
*/
IF @sort_order = 'plan count by hashes'
BEGIN
    SELECT
        @current_table = 'inserting #plan_ids_with_query_hashes',
        @sql = @isolation_level;

    IF @troubleshoot_performance = 1
    BEGIN
        EXECUTE sys.sp_executesql
            @troubleshoot_insert,
          N'@current_table nvarchar(100)',
            @current_table;

        SET STATISTICS XML ON;
    END;

    SELECT
    /*
    One row per query hash: the top @top query hashes by how many
    plan hashes they have, each with one representative plan. The
    filters choose the query hashes: a hash needs at least one plan
    that passes them. The plan hashes are counted over every plan of
    the hash in the window. The representative is, of the plans that
    pass, the one with the most executions in the window, then the most
    recently run one, then the highest plan_id. Returning every plan of
    each query hash made a hash with tens of thousands of query_ids
    bring all of their plans along, when the count is the point.
    */
        @sql += N'
    SELECT
        @database_id,
        hashes.plan_id,
        hashes.query_hash,
        hashes.plan_hash_count_for_query_hash
    FROM
    (
        SELECT
            plans.plan_id,
            plans.query_hash,
            plans.plan_hash_count_for_query_hash,
            ranking =
                DENSE_RANK() OVER
                (
                    ORDER BY
                        plans.plan_hash_count_for_query_hash DESC,
                        plans.query_hash DESC
                )
        FROM
        (
            SELECT
                plan_hashes.plan_id,
                plan_hashes.query_hash,
                plan_hash_count_for_query_hash =
                    MAX(plan_hashes.plan_hash_number) OVER
                    (
                        PARTITION BY
                            plan_hashes.query_hash
                    ),
                plan_hashes.passes_filters,
                plan_rank =
                    ROW_NUMBER() OVER
                    (
                        PARTITION BY
                            plan_hashes.query_hash
                        ORDER BY
                            plan_hashes.passes_filters DESC,
                            plan_hashes.count_executions DESC,
                            plan_hashes.last_execution_time DESC,
                            plan_hashes.plan_id DESC
                    )
            FROM
            (
                SELECT
                    qsp.plan_id,
                    qsq.query_hash,
                    /* The plan level filters, which @where_clause has after the window filters */
                    passes_filters =
                        CASE
                            WHEN 1 = 1
                            ' + ISNULL(STUFF(@where_clause, 1, LEN(@window_clause), N''), N'') + N'
                            THEN 1
                            ELSE 0
                        END,
                    count_executions =
                        SUM(qsrs.count_executions),
                    last_execution_time =
                        MAX(qsrs.last_execution_time),
                    /* The highest number per query hash is its count of distinct plan hashes */
                    plan_hash_number =
                        DENSE_RANK() OVER
                        (
                            PARTITION BY
                                qsq.query_hash
                            ORDER BY
                                qsp.query_plan_hash
                        )
                FROM ' + @database_name_quoted + N'.sys.query_store_query AS qsq
                JOIN ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
                  ON qsq.query_id = qsp.query_id
                JOIN ' + @database_name_quoted + N'.sys.query_store_runtime_stats AS qsrs
                  ON qsp.plan_id = qsrs.plan_id
                WHERE 1 = 1
                ' + @window_clause
                  + N'
                GROUP BY
                    qsq.query_hash,
                    qsp.query_plan_hash,
                    qsp.plan_id,
                    qsrs.plan_id
            ) AS plan_hashes
        ) AS plans
        /* The first plan of a hash passes if any of its plans does */
        WHERE plans.plan_rank = 1
        AND   plans.passes_filters = 1
    ) AS hashes
    WHERE hashes.ranking <= @top
    OPTION(RECOMPILE, OPTIMIZE FOR (@top = 9223372036854775807)/*sp_QuickieStore own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    INSERT
        #plan_ids_with_query_hashes
    WITH
        (TABLOCK)
    (
        database_id,
        plan_id,
        query_hash,
        plan_hash_count_for_query_hash
    )
    EXECUTE sys.sp_executesql
        @sql,
        @parameters,
        @top,
        @start_date,
        @end_date,
        @execution_count,
        @duration_ms,
        @execution_type_desc,
        @database_id,
        @queries_top,
        @work_start_utc,
        @work_end_utc,
        @regression_baseline_start_date,
        @regression_baseline_end_date;

    IF @troubleshoot_performance = 1
    BEGIN
        SET STATISTICS XML OFF;

        EXECUTE sys.sp_executesql
            @troubleshoot_update,
          N'@current_table nvarchar(100)',
            @current_table;

        EXECUTE sys.sp_executesql
            @troubleshoot_info,
          N'@sql nvarchar(max),
            @current_table nvarchar(100)',
            @sql,
            @current_table;
    END;

    /*
    Counts that show why each of those query hashes has so many plans,
    over every plan of the query hash that ran in the window, whether or
    not the plan passes the filters.
    The hash join reads each view once. With few query hashes, nested
    loops read the in-memory parts of sys.query_store_query and
    sys.query_store_plan again for every query of the hashes, and a
    literal-text hash can have thousands of queries.
    */
    SELECT
        @current_table = 'updating #plan_ids_with_query_hashes plan counts',
        @sql = @isolation_level;

    IF @troubleshoot_performance = 1
    BEGIN
        EXECUTE sys.sp_executesql
            @troubleshoot_insert,
          N'@current_table nvarchar(100)',
            @current_table;

        SET STATISTICS XML ON;
    END;

    SELECT
        @sql += N'
    UPDATE
        hashes
    SET
        hashes.plan_id_count_for_query_hash = counts.plan_id_count,
        hashes.query_id_count_for_query_hash = counts.query_id_count,
        hashes.query_text_id_count_for_query_hash = counts.query_text_id_count,
        hashes.batch_sql_handle_count_for_query_hash = counts.batch_sql_handle_count,
        hashes.object_id_count_for_query_hash = counts.object_id_count,
        hashes.compatibility_level_count_for_query_hash = counts.compatibility_level_count,
        hashes.context_settings_count_for_query_hash = counts.context_settings_count,
        hashes.context_settings_that_differ_for_query_hash = counts.context_settings_that_differ,
        hashes.variant_query_count_for_query_hash = counts.variant_query_count,
        hashes.has_parameterized_text = counts.has_parameterized_text
    FROM #plan_ids_with_query_hashes AS hashes
    JOIN
    (
        SELECT
            p.query_hash,
            plan_id_count =
                COUNT_BIG(*),
            query_id_count =
                COUNT_BIG(DISTINCT p.query_id),
            query_text_id_count =
                COUNT_BIG(DISTINCT p.query_text_id),
            has_parameterized_text =
                MAX(p.is_parameterized),
            /* Subtracting the flag takes the stand-in value back out, see below */
            batch_sql_handle_count =
                COUNT_BIG(DISTINCT p.batch_sql_handle) -
                MAX(p.no_batch_sql_handle),
            object_id_count =
                COUNT_BIG(DISTINCT p.object_id) -
                MAX(p.is_ad_hoc),
            compatibility_level_count =
                COUNT_BIG(DISTINCT p.compatibility_level),
            context_settings_count =
                COUNT_BIG(DISTINCT p.context_settings_id),
            /* A setting differs when its lowest and highest values differ */
            context_settings_that_differ =
                STUFF
                (
                    CASE
                        WHEN MIN(p.set_options & 1) < MAX(p.set_options & 1)
                        THEN N'', ANSI_PADDING''
                        ELSE N''''
                    END +
                    CASE
                        WHEN MIN(p.set_options & 8) < MAX(p.set_options & 8)
                        THEN N'', CONCAT_NULL_YIELDS_NULL''
                        ELSE N''''
                    END +
                    CASE
                        WHEN MIN(p.set_options & 16) < MAX(p.set_options & 16)
                        THEN N'', ANSI_WARNINGS''
                        ELSE N''''
                    END +
                    CASE
                        WHEN MIN(p.set_options & 32) < MAX(p.set_options & 32)
                        THEN N'', ANSI_NULLS''
                        ELSE N''''
                    END +
                    CASE
                        WHEN MIN(p.set_options & 64) < MAX(p.set_options & 64)
                        THEN N'', QUOTED_IDENTIFIER''
                        ELSE N''''
                    END +
                    CASE
                        WHEN MIN(p.set_options & 4096) < MAX(p.set_options & 4096)
                        THEN N'', ARITH_ABORT''
                        ELSE N''''
                    END +
                    CASE
                        WHEN MIN(p.set_options & 8192) < MAX(p.set_options & 8192)
                        THEN N'', NUMERIC_ROUNDABORT''
                        ELSE N''''
                    END +
                    CASE
                        WHEN MIN(p.language_id) < MAX(p.language_id)
                        THEN N'', LANGUAGE''
                        ELSE N''''
                    END +
                    CASE
                        WHEN MIN(p.date_format) < MAX(p.date_format)
                        THEN N'', DATEFORMAT''
                        ELSE N''''
                    END +
                    CASE
                        WHEN MIN(p.date_first) < MAX(p.date_first)
                        THEN N'', DATEFIRST''
                        ELSE N''''
                    END +
                    CASE
                        WHEN MIN(p.default_schema_id) < MAX(p.default_schema_id)
                        THEN N'', default schema''
                        ELSE N''''
                    END,
                    1,
                    2,
                    N''''
                ),
            variant_query_count =' +
            CASE
                WHEN @sql_2022_views = 1
                THEN N'
                COUNT_BIG(DISTINCT p.variant_query_id) -
                MAX(p.not_a_variant)'
                ELSE N'
                CONVERT(bigint, NULL)'
            END + N'
        FROM
        (
            /*
            One row per plan of these query hashes that ran in the window.
            0x and 0 stand in for NULL and for ad hoc, so no aggregate above
            drops a NULL and prints a warning. No real batch_sql_handle,
            module, or query_id has those values.
            */
            SELECT
                qsq.query_hash,
                qsq.query_id,
                qsq.query_text_id,
                /* A text that starts with a parameter list. A variant''s text does not count */
                is_parameterized =
                    CASE
                        WHEN parameterized.query_text_id IS NOT NULL' +
            CASE
                WHEN @sql_2022_views = 1
                THEN N'
                        AND  qsqv.query_variant_query_id IS NULL'
                ELSE N''
            END + N'
                        THEN 1
                        ELSE 0
                    END,
                batch_sql_handle =
                    ISNULL(qsq.batch_sql_handle, 0x),
                no_batch_sql_handle =
                    CASE
                        WHEN qsq.batch_sql_handle IS NULL
                        THEN 1
                        ELSE 0
                    END,
                object_id =
                    ISNULL(qsq.object_id, 0),
                is_ad_hoc =
                    CASE
                        WHEN ISNULL(qsq.object_id, 0) = 0
                        THEN 1
                        ELSE 0
                    END,
                qsp.compatibility_level,
                qsq.context_settings_id,
                set_options =
                    CONVERT(integer, ISNULL(qcs.set_options, 0x)),
                qcs.language_id,
                qcs.date_format,
                qcs.date_first,
                qcs.default_schema_id' +
            CASE
                WHEN @sql_2022_views = 1
                THEN N',
                variant_query_id =
                    ISNULL(qsqv.query_variant_query_id, 0),
                not_a_variant =
                    CASE
                        WHEN qsqv.query_variant_query_id IS NULL
                        THEN 1
                        ELSE 0
                    END'
                ELSE N''
            END + N'
            FROM ' + @database_name_quoted + N'.sys.query_store_query AS qsq
            JOIN ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
              ON qsp.query_id = qsq.query_id
            JOIN ' + @database_name_quoted + N'.sys.query_context_settings AS qcs
              ON qcs.context_settings_id = qsq.context_settings_id
            LEFT JOIN
            (
                SELECT
                    qsqt.query_text_id
                FROM ' + @database_name_quoted + N'.sys.query_store_query_text AS qsqt
                WHERE qsqt.query_sql_text LIKE N''(@%''
            ) AS parameterized
              ON parameterized.query_text_id = qsq.query_text_id' +
            CASE
                WHEN @sql_2022_views = 1
                THEN N'
            LEFT JOIN ' + @database_name_quoted + N'.sys.query_store_query_variant AS qsqv
              ON qsqv.query_variant_query_id = qsq.query_id'
                ELSE N''
            END + N'
            WHERE EXISTS
            (
                SELECT
                    1/0
                FROM #plan_ids_with_query_hashes AS hashes
                WHERE hashes.query_hash = qsq.query_hash
                AND   hashes.database_id = @database_id
            )
            AND   EXISTS
            (
                SELECT
                    1/0
                FROM ' + @database_name_quoted + N'.sys.query_store_runtime_stats AS qsrs
                WHERE qsrs.plan_id = qsp.plan_id
                ' + @window_clause
                  + N'
            )
        ) AS p
        GROUP BY
            p.query_hash
    ) AS counts
      ON counts.query_hash = hashes.query_hash
    WHERE hashes.database_id = @database_id
    OPTION(RECOMPILE, HASH JOIN/*sp_QuickieStore own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    EXECUTE sys.sp_executesql
        @sql,
        @parameters,
        @top,
        @start_date,
        @end_date,
        @execution_count,
        @duration_ms,
        @execution_type_desc,
        @database_id,
        @queries_top,
        @work_start_utc,
        @work_end_utc,
        @regression_baseline_start_date,
        @regression_baseline_end_date;

    IF @troubleshoot_performance = 1
    BEGIN
        SET STATISTICS XML OFF;

        EXECUTE sys.sp_executesql
            @troubleshoot_update,
          N'@current_table nvarchar(100)',
            @current_table;

        EXECUTE sys.sp_executesql
            @troubleshoot_info,
          N'@sql nvarchar(max),
            @current_table nvarchar(100)',
            @sql,
            @current_table;
    END;

    /*
    Put the counts into words, one sentence for each rule that applies.
    When no rule applies, plan_count_reasons stays NULL.
    */
    UPDATE
        hashes
    SET
        hashes.plan_count_reasons =
            STUFF
            (
                /* Parameter Sensitive Plan variants have texts of their own, so they do not count as literal values */
                CASE
                    WHEN hashes.query_text_id_count_for_query_hash - ISNULL(hashes.variant_query_count_for_query_hash, 0) > 1
                    AND  (hashes.query_text_id_count_for_query_hash - ISNULL(hashes.variant_query_count_for_query_hash, 0)) * 2 >=
                         hashes.query_id_count_for_query_hash - ISNULL(hashes.variant_query_count_for_query_hash, 0)
                    THEN N' | ' +
                         FORMAT(hashes.query_text_id_count_for_query_hash - ISNULL(hashes.variant_query_count_for_query_hash, 0), 'N0') +
                         CASE
                             WHEN hashes.has_parameterized_text = 1
                             THEN N' query texts are parameterized already. They differ in the declared parameters (often the length of a string parameter) or in comments or white space.'
                             ELSE N' query texts differ only in literal values. Parameterize them, or use forced parameterization.'
                         END
                    ELSE N''
                END +
                CASE
                    WHEN hashes.batch_sql_handle_count_for_query_hash > 1
                    AND  hashes.batch_sql_handle_count_for_query_hash * 2 >= hashes.query_id_count_for_query_hash
                    THEN N' | The statement uses a temporary table or table variable and ran in ' +
                         FORMAT(hashes.batch_sql_handle_count_for_query_hash, 'N0') +
                         N' different batches. Query Store gives it a new query_id in each batch. Send the batch with parameters, or move it into a stored procedure, so the batch text stays the same.'
                    ELSE N''
                END +
                CASE
                    WHEN hashes.context_settings_count_for_query_hash > 1
                    THEN N' | Compiled under ' +
                         FORMAT(hashes.context_settings_count_for_query_hash, 'N0') +
                         N' different sets of SET options' +
                         CASE
                             WHEN hashes.context_settings_that_differ_for_query_hash LIKE N'%,%'
                             THEN N' (' + hashes.context_settings_that_differ_for_query_hash + N' differ)'
                             WHEN hashes.context_settings_that_differ_for_query_hash IS NOT NULL
                             THEN N' (' + hashes.context_settings_that_differ_for_query_hash + N' differs)'
                             ELSE N''
                         END +
                         N'.'
                    ELSE N''
                END +
                CASE
                    WHEN hashes.object_id_count_for_query_hash > 1
                    THEN N' | The same statement is in ' +
                         FORMAT(hashes.object_id_count_for_query_hash, 'N0') +
                         N' modules.'
                    ELSE N''
                END +
                CASE
                    WHEN hashes.plan_hash_count_for_query_hash > hashes.query_id_count_for_query_hash
                    AND  hashes.query_id_count_for_query_hash = 1
                    THEN N' | One query compiled ' +
                         FORMAT(hashes.plan_hash_count_for_query_hash, 'N0') +
                         N' different plan shapes. Look at recompiles, parameter sensitivity, and statistics changes.'
                    WHEN hashes.plan_hash_count_for_query_hash > hashes.query_id_count_for_query_hash
                    THEN N' | ' +
                         FORMAT(hashes.query_id_count_for_query_hash, 'N0') +
                         N' queries compiled ' +
                         FORMAT(hashes.plan_hash_count_for_query_hash, 'N0') +
                         N' different plan shapes. Look at recompiles, parameter sensitivity, and statistics changes.'
                    ELSE N''
                END +
                CASE
                    WHEN hashes.variant_query_count_for_query_hash = 1
                    THEN N' | Parameter Sensitive Plan optimization made 1 variant.'
                    WHEN hashes.variant_query_count_for_query_hash > 1
                    THEN N' | Parameter Sensitive Plan optimization made ' +
                         FORMAT(hashes.variant_query_count_for_query_hash, 'N0') +
                         N' variants.'
                    ELSE N''
                END +
                CASE
                    WHEN hashes.compatibility_level_count_for_query_hash > 1
                    THEN N' | Compiled under ' +
                         FORMAT(hashes.compatibility_level_count_for_query_hash, 'N0') +
                         N' compatibility levels.'
                    ELSE N''
                END,
                1,
                3,
                N''
            )
    FROM #plan_ids_with_query_hashes AS hashes
    WHERE hashes.database_id = @database_id
    OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
END;
IF @sort_order = 'total waits'
BEGIN
    SELECT
        @current_table = 'inserting #plan_ids_with_total_waits',
        @sql = @isolation_level;

    IF @troubleshoot_performance = 1
    BEGIN
        EXECUTE sys.sp_executesql
            @troubleshoot_insert,
          N'@current_table nvarchar(100)',
            @current_table;

        SET STATISTICS XML ON;
    END;

    SELECT
        @sql += N'
    SELECT TOP (@top)
        @database_id,
        qsws.plan_id,
        from_regression_baseline =
            ' +
    CASE
        WHEN @regression_mode = 1
        THEN N'periods.from_regression_baseline'
        ELSE N'''No'''
    END + N',
        total_query_wait_time_ms =
            SUM(qsws.total_query_wait_time_ms)
    FROM ' + @database_name_quoted + N'.sys.query_store_wait_stats AS qsws' +
    CASE
        WHEN @regression_mode = 1
        THEN N'
    CROSS APPLY
    (
        VALUES
            (''No''),
            (''Yes'')
    ) AS periods (from_regression_baseline)'
        ELSE N''
    END;

    /*
    Query Store can hold two runtime stats rows for one plan, interval,
    and execution type, one from disk and one from memory. Testing them
    with EXISTS reads each wait stats row once, where a join repeats it.
    */
    SELECT
        @sql += N'
    WHERE ';

    SELECT
        @sql += N'EXISTS
    (
        SELECT
            1/0
        FROM ' + @database_name_quoted + N'.sys.query_store_runtime_stats AS qsrs
        WHERE qsrs.plan_id = qsws.plan_id
        AND   qsrs.runtime_stats_interval_id = qsws.runtime_stats_interval_id
        AND   qsrs.execution_type = qsws.execution_type
        ';

    SELECT
        @sql +=
            CASE
                WHEN @regression_mode = 1
                THEN N'AND ( ( 1 = 1
        ' + @regression_where_clause + N' )
        OR
        ( 1 = 1
        ' + @where_clause + N' ) )
        AND   CASE
                  WHEN qsrs.last_execution_time >= @start_date
                  AND  qsrs.first_execution_time < @end_date
                  THEN ''No''
                  ELSE ''Yes''
              END = periods.from_regression_baseline'
                ELSE @where_clause
            END;

    SELECT
        @sql += N'
    )
    GROUP BY
        qsws.plan_id' +
    CASE
        WHEN @regression_mode = 1
        THEN N',
        periods.from_regression_baseline'
        ELSE N''
    END + N'
    ORDER BY
        SUM(qsws.total_query_wait_time_ms) DESC,
        qsws.plan_id
    OPTION(RECOMPILE, OPTIMIZE FOR (@top = 9223372036854775807)/*sp_QuickieStore own statement*/);' + @nc10;

    IF @regression_mode = 1
    BEGIN

        /* Very stupid way to stop us repeating the above code. */
        SELECT
           @sql = REPLACE
                   (
                       @sql,
                       'TOP (@top)',
                       'TOP (2147483647 + (0 * @top))'
                   );
    END;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    INSERT
        #plan_ids_with_total_waits
    WITH
        (TABLOCK)
    (
        database_id,
        plan_id,
        from_regression_baseline,
        total_query_wait_time_ms
    )
    EXECUTE sys.sp_executesql
        @sql,
        @parameters,
        @top,
        @start_date,
        @end_date,
        @execution_count,
        @duration_ms,
        @execution_type_desc,
        @database_id,
        @queries_top,
        @work_start_utc,
        @work_end_utc,
        @regression_baseline_start_date,
        @regression_baseline_end_date;

    IF @troubleshoot_performance = 1
    BEGIN
        SET STATISTICS XML OFF;

        EXECUTE sys.sp_executesql
            @troubleshoot_update,
          N'@current_table nvarchar(100)',
            @current_table;

        EXECUTE sys.sp_executesql
            @troubleshoot_info,
          N'@sql nvarchar(max),
            @current_table nvarchar(100)',
            @sql,
            @current_table;
    END;
END;
/*
'total waits' is special. It sums every wait category,
so we cover it above rather than here.
*/

IF  @sort_order_is_a_wait = 1
AND @sort_order <> 'total waits'
BEGIN
    SELECT
        @current_table = 'inserting #plan_ids_with_total_waits',
        @sql = @isolation_level;

    IF @troubleshoot_performance = 1
    BEGIN
        EXECUTE sys.sp_executesql
            @troubleshoot_insert,
          N'@current_table nvarchar(100)',
            @current_table;

        SET STATISTICS XML ON;
    END;

    SELECT
        @sql += N'
    SELECT TOP (@top)
        @database_id,
        qsws.plan_id,
        from_regression_baseline =
            ' +
    CASE
        WHEN @regression_mode = 1
        THEN N'periods.from_regression_baseline'
        ELSE N'''No'''
    END + N',
        total_query_wait_time_ms =
            SUM(qsws.total_query_wait_time_ms)
    FROM ' + @database_name_quoted + N'.sys.query_store_wait_stats AS qsws' +
    CASE
        WHEN @regression_mode = 1
        THEN N'
    CROSS APPLY
    (
        VALUES
            (''No''),
            (''Yes'')
    ) AS periods (from_regression_baseline)'
        ELSE N''
    END;

    /*
    Query Store can hold two runtime stats rows for one plan, interval,
    and execution type, one from disk and one from memory. Testing them
    with EXISTS reads each wait stats row once, where a join repeats it.
    */
    SELECT
        @sql += N'
    WHERE ' +
    N'qsws.wait_category = ' +
    CASE @sort_order
         WHEN 'cpu waits' THEN N'1'
         WHEN 'lock waits' THEN N'3'
         WHEN 'locks waits' THEN N'3'
         WHEN 'latch waits' THEN N'4'
         WHEN 'latches waits' THEN N'4'
         WHEN 'buffer latch waits' THEN N'5'
         WHEN 'buffer latches waits' THEN N'5'
         WHEN 'buffer io waits' THEN N'6'
         WHEN 'log waits' THEN N'14'
         WHEN 'log io waits' THEN N'14'
         WHEN 'network waits' THEN N'15'
         WHEN 'network io waits' THEN N'15'
         WHEN 'parallel waits' THEN N'16'
         WHEN 'parallelism waits' THEN N'16'
         WHEN 'memory waits' THEN N'17'
    END + N'
    AND   ';

    SELECT
        @sql += N'EXISTS
    (
        SELECT
            1/0
        FROM ' + @database_name_quoted + N'.sys.query_store_runtime_stats AS qsrs
        WHERE qsrs.plan_id = qsws.plan_id
        AND   qsrs.runtime_stats_interval_id = qsws.runtime_stats_interval_id
        AND   qsrs.execution_type = qsws.execution_type
        ';

    SELECT
        @sql +=
            CASE
                WHEN @regression_mode = 1
                THEN N'AND ( ( 1 = 1
        ' + @regression_where_clause + N' )
        OR
        ( 1 = 1
        ' + @where_clause + N' ) )
        AND   CASE
                  WHEN qsrs.last_execution_time >= @start_date
                  AND  qsrs.first_execution_time < @end_date
                  THEN ''No''
                  ELSE ''Yes''
              END = periods.from_regression_baseline'
                ELSE @where_clause
            END;

    SELECT
        @sql += N'
    )
    GROUP BY
        qsws.plan_id' +
    CASE
        WHEN @regression_mode = 1
        THEN N',
        periods.from_regression_baseline'
        ELSE N''
    END + N'
    ORDER BY
        SUM(qsws.total_query_wait_time_ms) DESC,
        qsws.plan_id
    OPTION(RECOMPILE, OPTIMIZE FOR (@top = 9223372036854775807)/*sp_QuickieStore own statement*/);' + @nc10;

    IF @regression_mode = 1
    BEGIN

        /* Very stupid way to stop us repeating the above code. */
        SELECT
           @sql = REPLACE
                   (
                       @sql,
                       'TOP (@top)',
                       'TOP (2147483647 + (0 * @top))'
                   );
    END;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    INSERT
        #plan_ids_with_total_waits
    WITH
        (TABLOCK)
    (
        database_id,
        plan_id,
        from_regression_baseline,
        total_query_wait_time_ms
    )
    EXECUTE sys.sp_executesql
        @sql,
        @parameters,
        @top,
        @start_date,
        @end_date,
        @execution_count,
        @duration_ms,
        @execution_type_desc,
        @database_id,
        @queries_top,
        @work_start_utc,
        @work_end_utc,
        @regression_baseline_start_date,
        @regression_baseline_end_date;

    IF @troubleshoot_performance = 1
    BEGIN
        SET STATISTICS XML OFF;

        EXECUTE sys.sp_executesql
            @troubleshoot_update,
          N'@current_table nvarchar(100)',
            @current_table;

        EXECUTE sys.sp_executesql
            @troubleshoot_info,
          N'@sql nvarchar(max),
            @current_table nvarchar(100)',
            @sql,
            @current_table;
    END;
END;
/*End populating sort-helping tables*/

/*
This is where the bulk of the regression mode
work is done. We grab the metrics for both time
periods for each query hash, compare them,
and get the @top.
*/
IF @regression_mode = 1
BEGIN
    /*
    We begin by getting the metrics per query hash
    in the time period.
    */
    SELECT
        @current_table = 'inserting #regression_baseline_runtime_stats',
        @sql = @isolation_level;

    IF @troubleshoot_performance = 1
    BEGIN
        EXECUTE sys.sp_executesql
            @troubleshoot_insert,
          N'@current_table nvarchar(100)',
            @current_table;

        SET STATISTICS XML ON;
    END;

    SELECT
        @sql += N'
    SELECT
        qsq.query_hash,
        /* All of these but count_executions are already floats.
           qsrs.avg_* columns are themselves per-interval averages, so
           AVG(avg_*) is an unweighted mean of means. Weight by
           count_executions to get the true cross-interval average —
           otherwise intervals with very few executions get the same
           pull on the number as intervals with many, and regression
           detection skews toward sparse outlier intervals. */
        regression_metric_average =
            CONVERT
            (
                float,
                ' +
                CASE @sort_order
                     WHEN 'cpu' THEN N'SUM(qsrs.avg_cpu_time * qsrs.count_executions) / NULLIF(SUM(CONVERT(float, qsrs.count_executions)), 0)'
                     WHEN 'logical reads' THEN N'SUM(qsrs.avg_logical_io_reads * qsrs.count_executions) / NULLIF(SUM(CONVERT(float, qsrs.count_executions)), 0)'
                     WHEN 'physical reads' THEN N'SUM(qsrs.avg_physical_io_reads * qsrs.count_executions) / NULLIF(SUM(CONVERT(float, qsrs.count_executions)), 0)'
                     WHEN 'writes' THEN N'SUM(qsrs.avg_logical_io_writes * qsrs.count_executions) / NULLIF(SUM(CONVERT(float, qsrs.count_executions)), 0)'
                     WHEN 'duration' THEN N'SUM(qsrs.avg_duration * qsrs.count_executions) / NULLIF(SUM(CONVERT(float, qsrs.count_executions)), 0)'
                     WHEN 'memory' THEN N'SUM(qsrs.avg_query_max_used_memory * qsrs.count_executions) / NULLIF(SUM(CONVERT(float, qsrs.count_executions)), 0)'
                     WHEN 'log' THEN N'SUM(qsrs.avg_log_bytes_used * qsrs.count_executions) / NULLIF(SUM(CONVERT(float, qsrs.count_executions)), 0)'
                     WHEN 'tempdb' THEN N'SUM(qsrs.avg_tempdb_space_used * qsrs.count_executions) / NULLIF(SUM(CONVERT(float, qsrs.count_executions)), 0)'
                     /* executions compares the period''s total for the query hash, like the count_executions column beside it */
                     WHEN 'executions' THEN N'SUM(CONVERT(float, qsrs.count_executions))'
                     WHEN 'rows' THEN N'SUM(qsrs.avg_rowcount * qsrs.count_executions) / NULLIF(SUM(CONVERT(float, qsrs.count_executions)), 0)'
                     WHEN 'total cpu' THEN N'SUM(qsrs.avg_cpu_time * qsrs.count_executions)'
                     WHEN 'total logical reads' THEN N'SUM(qsrs.avg_logical_io_reads * qsrs.count_executions)'
                     WHEN 'total physical reads' THEN N'SUM(qsrs.avg_physical_io_reads * qsrs.count_executions)'
                     WHEN 'total writes' THEN N'SUM(qsrs.avg_logical_io_writes * qsrs.count_executions)'
                     WHEN 'total duration' THEN N'SUM(qsrs.avg_duration * qsrs.count_executions)'
                     WHEN 'total memory' THEN N'SUM(qsrs.avg_query_max_used_memory * qsrs.count_executions)'
                     WHEN 'total log' THEN N'SUM(qsrs.avg_log_bytes_used * qsrs.count_executions)'
                     WHEN 'total tempdb' THEN N'SUM(qsrs.avg_tempdb_space_used * qsrs.count_executions)'
                     WHEN 'total rows' THEN N'SUM(qsrs.avg_rowcount * qsrs.count_executions)'
                     /*
                     Waits: each plan's total over the period, added up for
                     the query hash. NULL when no plan has a row for the wait.
                     */
                     ELSE CASE WHEN @sort_order_is_a_wait = 1 THEN N'CASE WHEN MAX(CASE WHEN waits.total_query_wait_time_ms IS NULL THEN 0 ELSE 1 END) = 1 THEN SUM(ISNULL(waits.total_query_wait_time_ms, 0)) END' ELSE N'SUM(qsrs.avg_cpu_time * qsrs.count_executions) / NULLIF(SUM(CONVERT(float, qsrs.count_executions)), 0)' END
                END
                + N'
            )
    FROM ' + @database_name_quoted + N'.sys.query_store_query AS qsq
    JOIN ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
      ON qsq.query_id = qsp.query_id';

    /*
    A wait metric is added up once per plan, so runtime stats are only
    tested. The other metrics are built from the runtime stats rows.
    */
    SELECT
        @sql +=
            CASE
                WHEN @sort_order_is_a_wait = 1
                THEN N''
                ELSE N'
    JOIN ' + @database_name_quoted + N'.sys.query_store_runtime_stats AS qsrs
      ON qsp.plan_id = qsrs.plan_id'
            END;

    SELECT
        @sql += N'
    LEFT JOIN #plan_ids_with_total_waits AS waits
      ON  qsp.plan_id = waits.plan_id
      AND waits.database_id = @database_id
      AND waits.from_regression_baseline = ''Yes''
    WHERE 1 = 1
    ';

    SELECT
        @sql +=
            CASE
                WHEN @sort_order_is_a_wait = 1
                THEN N'AND EXISTS
    (
        SELECT
            1/0
        FROM ' + @database_name_quoted + N'.sys.query_store_runtime_stats AS qsrs
        WHERE qsrs.plan_id = qsp.plan_id
        ' + @regression_where_clause + N'
    )'
                ELSE @regression_where_clause
            END;

    SELECT
        @sql += N'
    GROUP
        BY qsq.query_hash
    OPTION(RECOMPILE/*sp_QuickieStore own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    INSERT
        #regression_baseline_runtime_stats
    WITH
        (TABLOCK)
    (
        query_hash,
        regression_metric_average
    )
    EXECUTE sys.sp_executesql
        @sql,
        @parameters,
        @top,
        @start_date,
        @end_date,
        @execution_count,
        @duration_ms,
        @execution_type_desc,
        @database_id,
        @queries_top,
        @work_start_utc,
        @work_end_utc,
        @regression_baseline_start_date,
        @regression_baseline_end_date;

    IF @troubleshoot_performance = 1
    BEGIN
        SET STATISTICS XML OFF;

        EXECUTE sys.sp_executesql
            @troubleshoot_update,
          N'@current_table nvarchar(100)',
            @current_table;

        EXECUTE sys.sp_executesql
            @troubleshoot_info,
          N'@sql nvarchar(max),
            @current_table nvarchar(100)',
            @sql,
            @current_table;
    END;

    /*
    We now take the same measurement for all of the same query hashes,
    but in the @where_clause time period.
    */
    SELECT
        @current_table = 'inserting #regression_current_runtime_stats',
        @sql = @isolation_level;

    IF @troubleshoot_performance = 1
    BEGIN
        EXECUTE sys.sp_executesql
            @troubleshoot_insert,
          N'@current_table nvarchar(100)',
            @current_table;

        SET STATISTICS XML ON;
    END;

    SELECT
        @sql += N'
    SELECT
        qsq.query_hash,
        /* All of these but count_executions are already floats.
           Averages are weighted by count_executions, and executions and
           the totals are sums, the same as the baseline block above, so
           the two periods compare like with like. */
        current_metric_average =
            CONVERT
            (
                float,
                ' +
                CASE @sort_order
                     WHEN 'cpu' THEN N'SUM(qsrs.avg_cpu_time * qsrs.count_executions) / NULLIF(SUM(CONVERT(float, qsrs.count_executions)), 0)'
                     WHEN 'logical reads' THEN N'SUM(qsrs.avg_logical_io_reads * qsrs.count_executions) / NULLIF(SUM(CONVERT(float, qsrs.count_executions)), 0)'
                     WHEN 'physical reads' THEN N'SUM(qsrs.avg_physical_io_reads * qsrs.count_executions) / NULLIF(SUM(CONVERT(float, qsrs.count_executions)), 0)'
                     WHEN 'writes' THEN N'SUM(qsrs.avg_logical_io_writes * qsrs.count_executions) / NULLIF(SUM(CONVERT(float, qsrs.count_executions)), 0)'
                     WHEN 'duration' THEN N'SUM(qsrs.avg_duration * qsrs.count_executions) / NULLIF(SUM(CONVERT(float, qsrs.count_executions)), 0)'
                     WHEN 'memory' THEN N'SUM(qsrs.avg_query_max_used_memory * qsrs.count_executions) / NULLIF(SUM(CONVERT(float, qsrs.count_executions)), 0)'
                     WHEN 'log' THEN N'SUM(qsrs.avg_log_bytes_used * qsrs.count_executions) / NULLIF(SUM(CONVERT(float, qsrs.count_executions)), 0)'
                     WHEN 'tempdb' THEN N'SUM(qsrs.avg_tempdb_space_used * qsrs.count_executions) / NULLIF(SUM(CONVERT(float, qsrs.count_executions)), 0)'
                     WHEN 'executions' THEN N'SUM(CONVERT(float, qsrs.count_executions))'
                     WHEN 'rows' THEN N'SUM(qsrs.avg_rowcount * qsrs.count_executions) / NULLIF(SUM(CONVERT(float, qsrs.count_executions)), 0)'
                     WHEN 'total cpu' THEN N'SUM(qsrs.avg_cpu_time * qsrs.count_executions)'
                     WHEN 'total logical reads' THEN N'SUM(qsrs.avg_logical_io_reads * qsrs.count_executions)'
                     WHEN 'total physical reads' THEN N'SUM(qsrs.avg_physical_io_reads * qsrs.count_executions)'
                     WHEN 'total writes' THEN N'SUM(qsrs.avg_logical_io_writes * qsrs.count_executions)'
                     WHEN 'total duration' THEN N'SUM(qsrs.avg_duration * qsrs.count_executions)'
                     WHEN 'total memory' THEN N'SUM(qsrs.avg_query_max_used_memory * qsrs.count_executions)'
                     WHEN 'total log' THEN N'SUM(qsrs.avg_log_bytes_used * qsrs.count_executions)'
                     WHEN 'total tempdb' THEN N'SUM(qsrs.avg_tempdb_space_used * qsrs.count_executions)'
                     WHEN 'total rows' THEN N'SUM(qsrs.avg_rowcount * qsrs.count_executions)'
                     ELSE CASE WHEN @sort_order_is_a_wait = 1 THEN N'CASE WHEN MAX(CASE WHEN waits.total_query_wait_time_ms IS NULL THEN 0 ELSE 1 END) = 1 THEN SUM(ISNULL(waits.total_query_wait_time_ms, 0)) END' ELSE N'SUM(qsrs.avg_cpu_time * qsrs.count_executions) / NULLIF(SUM(CONVERT(float, qsrs.count_executions)), 0)' END
                END
                + N'
            )
    FROM ' + @database_name_quoted + N'.sys.query_store_query AS qsq
    JOIN ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
      ON qsq.query_id = qsp.query_id';

    /*
    A wait metric is added up once per plan, so runtime stats are only
    tested. The other metrics are built from the runtime stats rows.
    */
    SELECT
        @sql +=
            CASE
                WHEN @sort_order_is_a_wait = 1
                THEN N''
                ELSE N'
    JOIN ' + @database_name_quoted + N'.sys.query_store_runtime_stats AS qsrs
      ON qsp.plan_id = qsrs.plan_id'
            END;

    SELECT
        @sql += N'
    LEFT JOIN #plan_ids_with_total_waits AS waits
      ON  qsp.plan_id = waits.plan_id
      AND waits.database_id = @database_id
      AND waits.from_regression_baseline = ''No''
    WHERE 1 = 1
    AND EXISTS
    (
        SELECT
            1/0
        FROM #regression_baseline_runtime_stats AS base
        WHERE base.query_hash = qsq.query_hash
    )
    ';

    SELECT
        @sql +=
            CASE
                WHEN @sort_order_is_a_wait = 1
                THEN N'AND EXISTS
    (
        SELECT
            1/0
        FROM ' + @database_name_quoted + N'.sys.query_store_runtime_stats AS qsrs
        WHERE qsrs.plan_id = qsp.plan_id
        ' + @where_clause + N'
    )'
                ELSE @where_clause
            END;

    SELECT
        @sql += N'
    GROUP
        BY qsq.query_hash
    OPTION(RECOMPILE/*sp_QuickieStore own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    INSERT
        #regression_current_runtime_stats
    WITH
        (TABLOCK)
    (
        query_hash,
        current_metric_average
    )
    EXECUTE sys.sp_executesql
        @sql,
        @parameters,
        @top,
        @start_date,
        @end_date,
        @execution_count,
        @duration_ms,
        @execution_type_desc,
        @database_id,
        @queries_top,
        @work_start_utc,
        @work_end_utc,
        @regression_baseline_start_date,
        @regression_baseline_end_date;

    IF @troubleshoot_performance = 1
    BEGIN
        SET STATISTICS XML OFF;

        EXECUTE sys.sp_executesql
            @troubleshoot_update,
          N'@current_table nvarchar(100)',
            @current_table;

        EXECUTE sys.sp_executesql
            @troubleshoot_info,
          N'@sql nvarchar(max),
            @current_table nvarchar(100)',
            @sql,
            @current_table;
    END;

    SELECT
        @current_table = 'inserting #regression_changes',
        @sql = @isolation_level;

    IF @troubleshoot_performance = 1
    BEGIN
        EXECUTE sys.sp_executesql
            @troubleshoot_insert,
          N'@current_table nvarchar(100)',
            @current_table;

        SET STATISTICS XML ON;
    END;

    /*
    Now that we have the data from
    both time periods, we must
    compare them as @regression_comparator
    demands and order them as
    @regression_direction demands.

    However, we care about query_hashes
    here despite everything after this
    wanting plan_ids. This means we
    must repeat some of the tricks
    we used for #plan_ids_with_query_hashes.
    */
    SELECT
        @sql +=
    /* nvarchar(max) first, or this statement's right side is cut at 4,000 characters */
    CONVERT(nvarchar(max), N'') +
    N'
    SELECT
        @database_id,
        plans_for_hashes.plan_id,
        hashes_with_changes.query_hash,
        change_since_regression_time_period =
        ' +
        /*
        If we are returning differences that are not percentages,
        then we need the units we show for any given metric to be
        the same as anywhere else that gives the same metric.
        If we do not, then our final output will look wrong.
        For example, our CPU time will be 1,000 times bigger
        here than it is in any other column.
        To avoid this problem, we need to replicate the calculations
        later used to populate #query_store_runtime_stats.
        */
        CASE @regression_comparator
            WHEN 'absolute' THEN
                CASE @sort_order
                     WHEN 'cpu' THEN N'hashes_with_changes.change_since_regression_time_period / 1000.'
                     WHEN 'logical reads' THEN N'(hashes_with_changes.change_since_regression_time_period * 8.) / 1024.'
                     WHEN 'physical reads' THEN N'(hashes_with_changes.change_since_regression_time_period * 8.) / 1024.'
                     WHEN 'writes' THEN N'(hashes_with_changes.change_since_regression_time_period * 8.) / 1024.'
                     WHEN 'duration' THEN N'hashes_with_changes.change_since_regression_time_period / 1000.'
                     WHEN 'memory' THEN N'(hashes_with_changes.change_since_regression_time_period * 8.) / 1024.'
                     WHEN 'log' THEN N'hashes_with_changes.change_since_regression_time_period / 1048576.'
                     WHEN 'tempdb' THEN N'(hashes_with_changes.change_since_regression_time_period * 8.) / 1024.'
                     WHEN 'executions' THEN N'hashes_with_changes.change_since_regression_time_period'
                     WHEN 'rows' THEN N'hashes_with_changes.change_since_regression_time_period'
                     WHEN 'total cpu' THEN N'hashes_with_changes.change_since_regression_time_period / 1000.'
                     WHEN 'total logical reads' THEN N'(hashes_with_changes.change_since_regression_time_period * 8.) / 1024.'
                     WHEN 'total physical reads' THEN N'(hashes_with_changes.change_since_regression_time_period * 8.) / 1024.'
                     WHEN 'total writes' THEN N'(hashes_with_changes.change_since_regression_time_period * 8.) / 1024.'
                     WHEN 'total duration' THEN N'hashes_with_changes.change_since_regression_time_period / 1000.'
                     WHEN 'total memory' THEN N'(hashes_with_changes.change_since_regression_time_period * 8.) / 1024.'
                     WHEN 'total log' THEN N'hashes_with_changes.change_since_regression_time_period / 1048576.'
                     WHEN 'total tempdb' THEN N'(hashes_with_changes.change_since_regression_time_period * 8.) / 1024.'
                     WHEN 'total rows' THEN N'hashes_with_changes.change_since_regression_time_period'
                     /* Wait times are already in milliseconds */
                     ELSE CASE WHEN @sort_order_is_a_wait = 1 THEN N'hashes_with_changes.change_since_regression_time_period' ELSE N'hashes_with_changes.change_since_regression_time_period / 1000.' END
                END
            ELSE N'hashes_with_changes.change_since_regression_time_period' END
        + N',
        hashes_with_changes.current_metric_average
    FROM
    (
        SELECT TOP (@top)
            compared_stats.query_hash,
            compared_stats.change_since_regression_time_period,
            compared_stats.current_metric_average
        FROM
        (
            SELECT
                current_stats.query_hash,
                current_stats.current_metric_average,
                change_since_regression_time_period =
                '
                + CASE @regression_comparator
                      WHEN 'relative'
                      /*
                      0 before and 0 now is no change. 0 before and more now has
                      no percentage: the change stays NULL, and from_zero ranks it
                      as the biggest regression. A wait with no row is 0.
                      */
                      THEN CASE
                               WHEN @sort_order_is_a_wait = 1
                               THEN N'CASE
                    WHEN ISNULL(current_stats.current_metric_average, 0.0) = 0.0
                    AND  ISNULL(baseline.regression_metric_average, 0.0) = 0.0
                    THEN 0.0
                    ELSE ((ISNULL(current_stats.current_metric_average, 0.0) / NULLIF(baseline.regression_metric_average, 0.0)) - 1.0)
                END,
                from_zero =
                CASE
                    WHEN ISNULL(baseline.regression_metric_average, 0.0) = 0.0
                    AND  current_stats.current_metric_average > 0.0
                    THEN 1
                    ELSE 0
                END'
                               ELSE N'CASE
                    WHEN current_stats.current_metric_average = 0.0
                    AND  baseline.regression_metric_average = 0.0
                    THEN 0.0
                    ELSE ((current_stats.current_metric_average / NULLIF(baseline.regression_metric_average, 0.0)) - 1.0)
                END,
                from_zero =
                CASE
                    WHEN baseline.regression_metric_average = 0.0
                    AND  current_stats.current_metric_average > 0.0
                    THEN 1
                    ELSE 0
                END'
                           END
                      WHEN 'absolute'
                      THEN CASE
                               WHEN @sort_order_is_a_wait = 1
                               THEN N'(ISNULL(current_stats.current_metric_average, 0.0) - ISNULL(baseline.regression_metric_average, 0.0))'
                               ELSE N'(current_stats.current_metric_average - baseline.regression_metric_average)'
                           END
                  END
                + N'
            FROM #regression_current_runtime_stats AS current_stats
            JOIN #regression_baseline_runtime_stats AS baseline
              ON current_stats.query_hash = baseline.query_hash' +
                /* A hash with the wait in neither period has no change to rank */
                CASE
                    WHEN @sort_order_is_a_wait = 1
                    THEN N'
            WHERE current_stats.current_metric_average IS NOT NULL
            OR    baseline.regression_metric_average IS NOT NULL'
                    ELSE N''
                END + N'
        ) AS compared_stats
        ORDER BY
            '
            /*
            Current metrics that are better than that of the baseline period,
            will give change_since_regression_time_period values that
            are smaller than metrics that are worse.
            In other words, ORDER BY change_since_regression_time_period DESC
            gives us the regressed queries first.
            This is true regardless of @regression_comparator.
            To make @regression_direction behave as intended, we
            need to account for this. We could use dynamic SQL,
            but mathematics has given us better tools.
            */
            + CASE
                  WHEN @regression_comparator = 'relative'
                  AND  @regression_direction IN ('regressed', 'worse')
                  THEN N'compared_stats.from_zero DESC,
            '
                  ELSE N''
              END
            + CASE @regression_direction
                   WHEN 'regressed' THEN N'change_since_regression_time_period'
                   WHEN 'worse' THEN N'change_since_regression_time_period'
                   WHEN 'improved' THEN N'change_since_regression_time_period * -1.0'
                   WHEN 'better' THEN N'change_since_regression_time_period * -1.0'
                   /*
                   The following two branches cannot be hit if
                   @regression_comparator is 'relative'.
                   We have made errors be thrown if somebody tries
                   to mix the two.
                   If you can figure out a way to make the two make
                   sense together, then feel free to add it in.
                   */
                   WHEN 'magnitude' THEN N'ABS(change_since_regression_time_period)'
                   WHEN 'absolute' THEN N'ABS(change_since_regression_time_period)'
              END
            + N' DESC,
            '
            /* The changes from 0 are all NULL: the largest current metric first */
            + CASE
                  WHEN @regression_comparator = 'relative'
                  THEN N'CASE WHEN compared_stats.from_zero = 1 THEN compared_stats.current_metric_average END DESC,
            '
                  ELSE N''
              END
            + N'compared_stats.query_hash
    ) AS hashes_with_changes
    JOIN
    (
       SELECT DISTINCT
           qsq.query_hash,
           qsp.plan_id
       FROM ' + @database_name_quoted + N'.sys.query_store_query AS qsq
       JOIN ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
         ON qsq.query_id = qsp.query_id
       JOIN ' + @database_name_quoted + N'.sys.query_store_runtime_stats AS qsrs
         ON qsp.plan_id = qsrs.plan_id
        WHERE
            ( 1 = 1
            '
            /* We want each time period's plan_ids for these query hashes. */
            + @regression_where_clause
            + N'
            )
        OR
            ( 1 = 1
            '
            + @where_clause
         + N'
            )
    ) AS plans_for_hashes
      ON hashes_with_changes.query_hash = plans_for_hashes.query_hash
    OPTION(RECOMPILE, OPTIMIZE FOR (@top = 9223372036854775807)/*sp_QuickieStore own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    INSERT
        #regression_changes
    WITH
        (TABLOCK)
    (
        database_id,
        plan_id,
        query_hash,
        change_since_regression_time_period,
        current_metric_average
    )
    EXECUTE sys.sp_executesql
        @sql,
        @parameters,
        @top,
        @start_date,
        @end_date,
        @execution_count,
        @duration_ms,
        @execution_type_desc,
        @database_id,
        @queries_top,
        @work_start_utc,
        @work_end_utc,
        @regression_baseline_start_date,
        @regression_baseline_end_date;

    IF @troubleshoot_performance = 1
    BEGIN
        SET STATISTICS XML OFF;

        EXECUTE sys.sp_executesql
            @troubleshoot_update,
          N'@current_table nvarchar(100)',
            @current_table;

        EXECUTE sys.sp_executesql
            @troubleshoot_info,
          N'@sql nvarchar(max),
            @current_table nvarchar(100)',
            @sql,
            @current_table;
    END;

END;

/*
This gets the plan_ids we care about.

We unfortunately need an ELSE IF chain here
because the final branch contains defaults
that we only want to hit if we did not hit
any others.
*/
SELECT
    @current_table = 'inserting #distinct_plans',
    @sql = @isolation_level;

IF @troubleshoot_performance = 1
BEGIN
    EXECUTE sys.sp_executesql
        @troubleshoot_insert,
      N'@current_table nvarchar(100)',
        @current_table;

    SET STATISTICS XML ON;
END;

IF @regression_mode = 1
BEGIN
    SELECT
        @sql += N'
    SELECT DISTINCT
        plan_id
    FROM #regression_changes
    WHERE database_id = @database_id
    OPTION(RECOMPILE/*sp_QuickieStore own statement*/);' + @nc10;
END;
ELSE IF @sort_order = 'plan count by hashes'
BEGIN
    SELECT
        @sql += N'
    SELECT DISTINCT
        plan_id
    FROM #plan_ids_with_query_hashes
    WHERE database_id = @database_id
    OPTION(RECOMPILE/*sp_QuickieStore own statement*/);' + @nc10;
END;
ELSE IF @sort_order_is_a_wait = 1
BEGIN
    SELECT
        @sql += N'
    SELECT DISTINCT
        plan_id
    FROM #plan_ids_with_total_waits
    WHERE database_id = @database_id
    OPTION(RECOMPILE/*sp_QuickieStore own statement*/);' + @nc10;
END;
ELSE
BEGIN
    SELECT
        @sql += N'
    SELECT TOP (@top)
        qsrs.plan_id
    FROM ' + @database_name_quoted + N'.sys.query_store_runtime_stats AS qsrs
    WHERE 1 = 1
    ' + @where_clause
      + N'
    GROUP BY
        qsrs.plan_id
    ORDER BY
        ' +
    /*
    Executions and totals add up across intervals, so rank by the sum.
    The max of one interval misses plans that run steadily. Averages
    rank by the average over the window, weighted by executions, which
    is the number the results show.
    */
    CASE
        WHEN @sort_order = 'executions'
        OR   @sort_order LIKE 'total %'
        THEN N'SUM('
        WHEN @sort_order = 'recent'
        THEN N'MAX('
        ELSE N'SUM('
    END +
    CASE @sort_order
         WHEN 'cpu' THEN N'qsrs.avg_cpu_time'
         WHEN 'logical reads' THEN N'qsrs.avg_logical_io_reads'
         WHEN 'physical reads' THEN N'qsrs.avg_physical_io_reads'
         WHEN 'writes' THEN N'qsrs.avg_logical_io_writes'
         WHEN 'duration' THEN N'qsrs.avg_duration'
         WHEN 'memory' THEN N'qsrs.avg_query_max_used_memory'
         WHEN 'log' THEN N'qsrs.avg_log_bytes_used'
         WHEN 'tempdb' THEN N'qsrs.avg_tempdb_space_used'
         WHEN 'executions' THEN N'qsrs.count_executions'
         WHEN 'recent' THEN N'qsrs.last_execution_time'
         WHEN 'rows' THEN N'qsrs.avg_rowcount'
         WHEN 'total cpu' THEN N'qsrs.avg_cpu_time * qsrs.count_executions'
         WHEN 'total logical reads' THEN N'qsrs.avg_logical_io_reads * qsrs.count_executions'
         WHEN 'total physical reads' THEN N'qsrs.avg_physical_io_reads * qsrs.count_executions'
         WHEN 'total writes' THEN N'qsrs.avg_logical_io_writes * qsrs.count_executions'
         WHEN 'total duration' THEN N'qsrs.avg_duration * qsrs.count_executions'
         WHEN 'total memory' THEN N'qsrs.avg_query_max_used_memory * qsrs.count_executions'
         WHEN 'total log' THEN N'qsrs.avg_log_bytes_used * qsrs.count_executions'
         WHEN 'total tempdb' THEN N'qsrs.avg_tempdb_space_used * qsrs.count_executions'
         WHEN 'total rows' THEN N'qsrs.avg_rowcount * qsrs.count_executions'
         ELSE N'qsrs.avg_cpu_time'
    END +
    CASE
        WHEN @sort_order = 'executions'
        OR   @sort_order LIKE 'total %'
        OR   @sort_order = 'recent'
        THEN N')'
        ELSE N' * qsrs.count_executions) / NULLIF(SUM(CONVERT(float, qsrs.count_executions)), 0)'
    END +
    /* plan_id breaks ties, so a rerun keeps the same plans at the cut */
    N' DESC,
        qsrs.plan_id
    OPTION(RECOMPILE, OPTIMIZE FOR (@top = 9223372036854775807)/*sp_QuickieStore own statement*/);' + @nc10;
END;

IF @debug = 1
BEGIN
    PRINT LEN(@sql);
    PRINT @sql;
END;

INSERT
    #distinct_plans
WITH
    (TABLOCK)
(
    plan_id
)
EXECUTE sys.sp_executesql
    @sql,
    @parameters,
    @top,
    @start_date,
    @end_date,
    @execution_count,
    @duration_ms,
    @execution_type_desc,
    @database_id,
    @queries_top,
    @work_start_utc,
    @work_end_utc,
    @regression_baseline_start_date,
    @regression_baseline_end_date;

IF @troubleshoot_performance = 1
BEGIN
    SET STATISTICS XML OFF;

    EXECUTE sys.sp_executesql
        @troubleshoot_update,
      N'@current_table nvarchar(100)',
        @current_table;

    EXECUTE sys.sp_executesql
        @troubleshoot_info,
      N'@sql nvarchar(max),
        @current_table nvarchar(100)',
        @sql,
        @current_table;
END; /*End gathering plan ids*/

/*
This gets the runtime stats for the plans we care about.
The wait stats insert further down reuses @where_clause, so
waits cover the same runtime stats rows.

In regression mode, a plan's rows from both time periods
go through the same LAST_VALUE windows, so each window is
also partitioned by time period. Otherwise, the baseline
row's last_ values would come from the current period.

Query Store's avg_ columns are averages per interval, so the
averages here are weighted by count_executions. A plain AVG
gives an interval with one execution the same pull as an
interval with thousands, and the total_ columns, which are
avg_ * count_executions, would be wrong too.
*/
SELECT
    @current_table = 'inserting #query_store_runtime_stats',
    @sql = @isolation_level,
    @regression_partition =
        CASE
            WHEN @regression_mode = 1
            THEN N',
                    CASE
                        WHEN qsrs.last_execution_time >= @start_date
                        AND  qsrs.first_execution_time < @end_date
                        THEN ''No''
                        ELSE ''Yes''
                    END'
            ELSE N''
        END;

IF @troubleshoot_performance = 1
BEGIN
    EXECUTE sys.sp_executesql
        @troubleshoot_insert,
      N'@current_table nvarchar(100)',
        @current_table;

    SET STATISTICS XML ON;
END;

SELECT
    @sql += N'
SELECT
    @database_id,
    MAX(qsrs_with_lasts.runtime_stats_id),
    qsrs_with_lasts.plan_id,
    MAX(qsrs_with_lasts.runtime_stats_interval_id),
    /* A plan can have regular, aborted, and exception rows, so list each type it has */
    STUFF
    (
        MAX(CASE WHEN qsrs_with_lasts.execution_type = 0 THEN N'', '' + qsrs_with_lasts.execution_type_desc ELSE N'''' END) +
        MAX(CASE WHEN qsrs_with_lasts.execution_type = 3 THEN N'', '' + qsrs_with_lasts.execution_type_desc ELSE N'''' END) +
        MAX(CASE WHEN qsrs_with_lasts.execution_type = 4 THEN N'', '' + qsrs_with_lasts.execution_type_desc ELSE N'''' END),
        1,
        2,
        N''''
    ),
    MIN(qsrs_with_lasts.first_execution_time),
    MAX(qsrs_with_lasts.partitioned_last_execution_time),
    SUM(qsrs_with_lasts.count_executions),
    (SUM(qsrs_with_lasts.avg_duration * qsrs_with_lasts.count_executions) / NULLIF(SUM(CONVERT(float, qsrs_with_lasts.count_executions)), 0)) / 1000.,
    MAX((qsrs_with_lasts.partitioned_last_duration / 1000.)),
    MIN((qsrs_with_lasts.min_duration / 1000.)),
    MAX((qsrs_with_lasts.max_duration / 1000.)),
    (SUM(qsrs_with_lasts.avg_cpu_time * qsrs_with_lasts.count_executions) / NULLIF(SUM(CONVERT(float, qsrs_with_lasts.count_executions)), 0)) / 1000.,
    MAX((qsrs_with_lasts.partitioned_last_cpu_time / 1000.)),
    MIN((qsrs_with_lasts.min_cpu_time / 1000.)),
    MAX((qsrs_with_lasts.max_cpu_time / 1000.)),
    ((SUM(qsrs_with_lasts.avg_logical_io_reads * qsrs_with_lasts.count_executions) / NULLIF(SUM(CONVERT(float, qsrs_with_lasts.count_executions)), 0)) * 8.) / 1024.,
    MAX(((qsrs_with_lasts.partitioned_last_logical_io_reads * 8.) / 1024.)),
    MIN(((qsrs_with_lasts.min_logical_io_reads * 8.) / 1024.)),
    MAX(((qsrs_with_lasts.max_logical_io_reads * 8.) / 1024.)),
    ((SUM(qsrs_with_lasts.avg_logical_io_writes * qsrs_with_lasts.count_executions) / NULLIF(SUM(CONVERT(float, qsrs_with_lasts.count_executions)), 0)) * 8.) / 1024.,
    MAX(((qsrs_with_lasts.partitioned_last_logical_io_writes * 8.) / 1024.)),
    MIN(((qsrs_with_lasts.min_logical_io_writes * 8.) / 1024.)),
    MAX(((qsrs_with_lasts.max_logical_io_writes * 8.) / 1024.)),
    ((SUM(qsrs_with_lasts.avg_physical_io_reads * qsrs_with_lasts.count_executions) / NULLIF(SUM(CONVERT(float, qsrs_with_lasts.count_executions)), 0)) * 8.) / 1024.,
    MAX(((qsrs_with_lasts.partitioned_last_physical_io_reads * 8.) / 1024.)),
    MIN(((qsrs_with_lasts.min_physical_io_reads * 8.) / 1024.)),
    MAX(((qsrs_with_lasts.max_physical_io_reads * 8.) / 1024.)),
    (SUM(qsrs_with_lasts.avg_clr_time * qsrs_with_lasts.count_executions) / NULLIF(SUM(CONVERT(float, qsrs_with_lasts.count_executions)), 0)) / 1000.,
    MAX((qsrs_with_lasts.partitioned_last_clr_time / 1000.)),
    MIN((qsrs_with_lasts.min_clr_time / 1000.)),
    MAX((qsrs_with_lasts.max_clr_time / 1000.)),
    MAX(qsrs_with_lasts.partitioned_last_dop),
    MIN(qsrs_with_lasts.min_dop),
    MAX(qsrs_with_lasts.max_dop),
    ((SUM(qsrs_with_lasts.avg_query_max_used_memory * qsrs_with_lasts.count_executions) / NULLIF(SUM(CONVERT(float, qsrs_with_lasts.count_executions)), 0)) * 8.) / 1024.,
    MAX(((qsrs_with_lasts.partitioned_last_query_max_used_memory * 8.) / 1024.)),
    MIN(((qsrs_with_lasts.min_query_max_used_memory * 8.) / 1024.)),
    MAX(((qsrs_with_lasts.max_query_max_used_memory * 8.) / 1024.)),
    SUM(qsrs_with_lasts.avg_rowcount * qsrs_with_lasts.count_executions) / NULLIF(SUM(CONVERT(float, qsrs_with_lasts.count_executions)), 0),
    MAX(qsrs_with_lasts.partitioned_last_rowcount),
    MIN(qsrs_with_lasts.min_rowcount),
    MAX(qsrs_with_lasts.max_rowcount),';

IF @new = 1
BEGIN
    SELECT
        @sql += N'
    SUM(qsrs_with_lasts.avg_num_physical_io_reads * qsrs_with_lasts.count_executions) / NULLIF(SUM(CONVERT(float, qsrs_with_lasts.count_executions)), 0),
    MAX(qsrs_with_lasts.partitioned_last_num_physical_io_reads),
    MIN(qsrs_with_lasts.min_num_physical_io_reads),
    MAX(qsrs_with_lasts.max_num_physical_io_reads),
    (SUM(qsrs_with_lasts.avg_log_bytes_used * qsrs_with_lasts.count_executions) / NULLIF(SUM(CONVERT(float, qsrs_with_lasts.count_executions)), 0)) / 1048576.,
    MAX((qsrs_with_lasts.partitioned_last_log_bytes_used / 1048576.)),
    MIN((qsrs_with_lasts.min_log_bytes_used / 1048576.)),
    MAX((qsrs_with_lasts.max_log_bytes_used / 1048576.)),
    ((SUM(qsrs_with_lasts.avg_tempdb_space_used * qsrs_with_lasts.count_executions) / NULLIF(SUM(CONVERT(float, qsrs_with_lasts.count_executions)), 0)) * 8.) / 1024.,
    MAX(((qsrs_with_lasts.partitioned_last_tempdb_space_used * 8) / 1024.)),
    MIN(((qsrs_with_lasts.min_tempdb_space_used * 8) / 1024.)),
    MAX(((qsrs_with_lasts.max_tempdb_space_used * 8) / 1024.)),';
END;

IF @new = 0
BEGIN
    SELECT
        @sql += N'
    NULL,
    NULL,
    NULL,
    NULL,
    NULL,
    NULL,
    NULL,
    NULL,
    NULL,
    NULL,
    NULL,
    NULL,';
END;

/*
In regression mode, we do not mind seeing the
same plan_id twice. We need the below to make
the two time periods under consideration
distinct.
*/
IF @regression_mode = 1
BEGIN
   SELECT
       @sql +=  N'
   CASE
       WHEN qsrs_with_lasts.last_execution_time >= @start_date
       AND  qsrs_with_lasts.first_execution_time < @end_date
       THEN ''No''
       ELSE ''Yes''
   END,';
END;
ELSE
BEGIN
   SELECT
       @sql +=  N'
    NULL,';
END;

SELECT
    @sql += N'
    context_settings = NULL
FROM
(
    SELECT
        qsrs.*,
        /*
        We need this here to make sure that PARTITION BY runs before GROUP BY but after CROSS APPLY.
        If it were after GROUP BY, then we would be dealing with already aggregated data.
        If it were inside the CROSS APPLY, then we would be dealing with windows of size one.
        Both are very wrong, so we need this.

        Last values come from the row with the latest last_execution_time,
        whatever its execution type, so an aborted or timed out run does
        not hide a newer regular run. The windows are not partitioned by
        execution type, and a tie on last_execution_time goes to the later
        interval. Every row of a plan, or of a plan and time period in
        regression mode, carries the same value, so the MAX in the select
        list only picks it up.
        */
        partitioned_last_execution_time =
            LAST_VALUE(qsrs.last_execution_time) OVER
            (
                PARTITION BY
                    qsrs.plan_id' + @regression_partition + N'
                ORDER BY
                    qsrs.last_execution_time ASC,
                    qsrs.runtime_stats_interval_id ASC
                ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING
            ),
        partitioned_last_duration =
            LAST_VALUE(qsrs.last_duration) OVER
            (
                PARTITION BY
                    qsrs.plan_id' + @regression_partition + N'
                ORDER BY
                    qsrs.last_execution_time ASC,
                    qsrs.runtime_stats_interval_id ASC
                ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING
            ),
        partitioned_last_cpu_time =
            LAST_VALUE(qsrs.last_cpu_time) OVER
            (
                PARTITION BY
                    qsrs.plan_id' + @regression_partition + N'
                ORDER BY
                    qsrs.last_execution_time ASC,
                    qsrs.runtime_stats_interval_id ASC
                ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING
            ),
        partitioned_last_logical_io_reads =
            LAST_VALUE(qsrs.last_logical_io_reads) OVER
            (
                PARTITION BY
                    qsrs.plan_id' + @regression_partition + N'
                ORDER BY
                    qsrs.last_execution_time ASC,
                    qsrs.runtime_stats_interval_id ASC
                ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING
            ),
        partitioned_last_logical_io_writes =
            LAST_VALUE(qsrs.last_logical_io_writes) OVER
            (
                PARTITION BY
                    qsrs.plan_id' + @regression_partition + N'
                ORDER BY
                    qsrs.last_execution_time ASC,
                    qsrs.runtime_stats_interval_id ASC
                ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING
            ),
        partitioned_last_physical_io_reads =
            LAST_VALUE(qsrs.last_physical_io_reads) OVER
            (
                PARTITION BY
                    qsrs.plan_id' + @regression_partition + N'
                ORDER BY
                    qsrs.last_execution_time ASC,
                    qsrs.runtime_stats_interval_id ASC
                ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING
            ),
        partitioned_last_clr_time =
            LAST_VALUE(qsrs.last_clr_time) OVER
            (
                PARTITION BY
                    qsrs.plan_id' + @regression_partition + N'
                ORDER BY
                    qsrs.last_execution_time ASC,
                    qsrs.runtime_stats_interval_id ASC
                ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING
            ),
        partitioned_last_dop =
            LAST_VALUE(qsrs.last_dop) OVER
            (
                PARTITION BY
                    qsrs.plan_id' + @regression_partition + N'
                ORDER BY
                    qsrs.last_execution_time ASC,
                    qsrs.runtime_stats_interval_id ASC
                ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING
            ),
        partitioned_last_query_max_used_memory =
            LAST_VALUE(qsrs.last_query_max_used_memory) OVER
            (
                PARTITION BY
                    qsrs.plan_id' + @regression_partition + N'
                ORDER BY
                    qsrs.last_execution_time ASC,
                    qsrs.runtime_stats_interval_id ASC
                ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING
            ),
        partitioned_last_rowcount =
            LAST_VALUE(qsrs.last_rowcount) OVER
            (
                PARTITION BY
                    qsrs.plan_id' + @regression_partition + N'
                ORDER BY
                    qsrs.last_execution_time ASC,
                    qsrs.runtime_stats_interval_id ASC
                ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING
            ),';

IF @new = 1
BEGIN
    SELECT
        @sql += N'
        partitioned_last_num_physical_io_reads =
            LAST_VALUE(qsrs.last_num_physical_io_reads) OVER
            (
                PARTITION BY
                    qsrs.plan_id' + @regression_partition + N'
                ORDER BY
                    qsrs.last_execution_time ASC,
                    qsrs.runtime_stats_interval_id ASC
                ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING
            ),
        partitioned_last_log_bytes_used =
            LAST_VALUE(qsrs.last_log_bytes_used) OVER
            (
                PARTITION BY
                    qsrs.plan_id' + @regression_partition + N'
                ORDER BY
                    qsrs.last_execution_time ASC,
                    qsrs.runtime_stats_interval_id ASC
                ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING
            ),
        partitioned_last_tempdb_space_used =
            LAST_VALUE(qsrs.last_tempdb_space_used) OVER
            (
                PARTITION BY
                    qsrs.plan_id' + @regression_partition + N'
                ORDER BY
                    qsrs.last_execution_time ASC,
                    qsrs.runtime_stats_interval_id ASC
                ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING
            )';
END;

IF @new = 0
BEGIN
    SELECT
        @sql += N'
        not_used = NULL';
END;

SELECT
    @sql += N'
    FROM #distinct_plans AS dp
    CROSS APPLY
    (
        SELECT TOP (@queries_top)
            qsrs.*';

    SELECT
        @sql += N'
        FROM ' + @database_name_quoted + N'.sys.query_store_runtime_stats AS qsrs';
        IF @regression_mode = 1
        BEGIN
            SELECT
                @sql += N'
        JOIN #regression_changes AS regression
          ON qsrs.plan_id = regression.plan_id
         AND regression.database_id = @database_id';
        END;
        ELSE IF @sort_order = 'plan count by hashes'
        BEGIN
            SELECT
                @sql += N'
        JOIN #plan_ids_with_query_hashes AS hashes
          ON qsrs.plan_id = hashes.plan_id
         AND hashes.database_id = @database_id';
        END;
        ELSE IF @sort_order_is_a_wait = 1
        BEGIN
            /*
            Note that we do not need this join in
            regression mode, even if we are looking
            at a wait. The tables here are only for
            sorting. In regression mode, we sort
            by columns found in #regression_changes.
            */
            SELECT
                @sql += N'
        JOIN #plan_ids_with_total_waits AS waits
          ON qsrs.plan_id = waits.plan_id
         AND waits.database_id = @database_id';
        END;

    /*
    In regression mode, the two time periods are ORed, and the
    OR needs its own outer parentheses. AND binds tighter than OR,
    so without them the current time period's rows lose the plan_id
    filter above, and every plan's rows repeat once per row in
    #distinct_plans, which multiplies count_executions and every
    total_ column.
    */
    SELECT
        @sql += N'
        WHERE qsrs.plan_id = dp.plan_id
        AND   1 = 1
        '
        + CASE
              WHEN @regression_mode = 1
              THEN N' AND ( ( 1 = 1
          ' +
          @regression_where_clause
          + N' )
    OR
          ( 1 = 1
          ' + @where_clause
          + N' ) ) '
              ELSE @where_clause
          END
      + N'
    ORDER BY
        ' +
    CASE @regression_mode
    WHEN 1 THEN
        /* As seen when populating #regression_changes. */
        CASE @regression_direction
           WHEN 'regressed' THEN N'regression.change_since_regression_time_period'
           WHEN 'worse' THEN N'regression.change_since_regression_time_period'
           WHEN 'improved' THEN N'regression.change_since_regression_time_period * -1.0'
           WHEN 'better' THEN N'regression.change_since_regression_time_period * -1.0'
           WHEN 'magnitude' THEN N'ABS(regression.change_since_regression_time_period)'
           WHEN 'absolute' THEN N'ABS(regression.change_since_regression_time_period)'
        END
        ELSE
        CASE @sort_order
             WHEN 'cpu' THEN N'qsrs.avg_cpu_time'
             WHEN 'logical reads' THEN N'qsrs.avg_logical_io_reads'
             WHEN 'physical reads' THEN N'qsrs.avg_physical_io_reads'
             WHEN 'writes' THEN N'qsrs.avg_logical_io_writes'
             WHEN 'duration' THEN N'qsrs.avg_duration'
             WHEN 'memory' THEN N'qsrs.avg_query_max_used_memory'
             WHEN 'log' THEN N'qsrs.avg_log_bytes_used'
             WHEN 'tempdb' THEN N'qsrs.avg_tempdb_space_used'
             WHEN 'executions' THEN N'qsrs.count_executions'
             WHEN 'recent' THEN N'qsrs.last_execution_time'
             WHEN 'rows' THEN N'qsrs.avg_rowcount'
             WHEN 'total cpu' THEN N'qsrs.avg_cpu_time * qsrs.count_executions'
             WHEN 'total logical reads' THEN N'qsrs.avg_logical_io_reads * qsrs.count_executions'
             WHEN 'total physical reads' THEN N'qsrs.avg_physical_io_reads * qsrs.count_executions'
             WHEN 'total writes' THEN N'qsrs.avg_logical_io_writes * qsrs.count_executions'
             WHEN 'total duration' THEN N'qsrs.avg_duration * qsrs.count_executions'
             WHEN 'total memory' THEN N'qsrs.avg_query_max_used_memory * qsrs.count_executions'
             WHEN 'total log' THEN N'qsrs.avg_log_bytes_used * qsrs.count_executions'
             WHEN 'total tempdb' THEN N'qsrs.avg_tempdb_space_used * qsrs.count_executions'
             WHEN 'total rows' THEN N'qsrs.avg_rowcount * qsrs.count_executions'
             WHEN 'plan count by hashes' THEN N'hashes.plan_hash_count_for_query_hash DESC,
                hashes.query_hash'
             ELSE CASE WHEN @sort_order_is_a_wait = 1 THEN N'waits.total_query_wait_time_ms' ELSE N'qsrs.avg_cpu_time' END
        END
    END + N' DESC
    ) AS qsrs
) AS qsrs_with_lasts
GROUP BY
    qsrs_with_lasts.plan_id ' +
/*
In regression mode, we do not mind seeing the
same plan_id twice. We need the below to make
the two time periods under consideration
distinct.
*/
CASE @regression_mode
     WHEN 1
     THEN  N',
   CASE
       WHEN qsrs_with_lasts.last_execution_time >= @start_date AND qsrs_with_lasts.first_execution_time < @end_date
       THEN ''No''
       ELSE ''Yes''
   END'
   ELSE N' '
END
+
N'
OPTION(RECOMPILE, OPTIMIZE FOR (@queries_top = 9223372036854775807)/*sp_QuickieStore own statement*/);' + @nc10;

IF @debug = 1
BEGIN
    PRINT LEN(@sql);

    IF LEN(@sql) > 4000
    BEGIN
        SELECT
            query =
            (
                SELECT
                    [processing-instruction(_)] =
                        REPLACE(@sql, N'?>', N'? >')
                FOR XML
                    PATH(''),
                    TYPE
            );
    END;
    ELSE
    BEGIN
        PRINT @sql;
    END;
END;

INSERT
    #query_store_runtime_stats
WITH
    (TABLOCK)
(
    database_id, runtime_stats_id, plan_id, runtime_stats_interval_id, execution_type_desc,
    first_execution_time, last_execution_time, count_executions,
    avg_duration_ms, last_duration_ms, min_duration_ms, max_duration_ms,
    avg_cpu_time_ms, last_cpu_time_ms, min_cpu_time_ms, max_cpu_time_ms,
    avg_logical_io_reads_mb, last_logical_io_reads_mb, min_logical_io_reads_mb, max_logical_io_reads_mb,
    avg_logical_io_writes_mb, last_logical_io_writes_mb, min_logical_io_writes_mb, max_logical_io_writes_mb,
    avg_physical_io_reads_mb, last_physical_io_reads_mb, min_physical_io_reads_mb, max_physical_io_reads_mb,
    avg_clr_time_ms, last_clr_time_ms, min_clr_time_ms, max_clr_time_ms,
    last_dop, min_dop, max_dop,
    avg_query_max_used_memory_mb, last_query_max_used_memory_mb, min_query_max_used_memory_mb, max_query_max_used_memory_mb,
    avg_rowcount, last_rowcount, min_rowcount, max_rowcount,
    avg_num_physical_io_reads, last_num_physical_io_reads, min_num_physical_io_reads, max_num_physical_io_reads,
    avg_log_bytes_used_mb, last_log_bytes_used_mb, min_log_bytes_used_mb, max_log_bytes_used_mb,
    avg_tempdb_space_used_mb, last_tempdb_space_used_mb, min_tempdb_space_used_mb, max_tempdb_space_used_mb,
    from_regression_baseline,
    context_settings
)
EXECUTE sys.sp_executesql
    @sql,
    @parameters,
    @top,
    @start_date,
    @end_date,
    @execution_count,
    @duration_ms,
    @execution_type_desc,
    @database_id,
    @queries_top,
    @work_start_utc,
    @work_end_utc,
    @regression_baseline_start_date,
    @regression_baseline_end_date;

IF @troubleshoot_performance = 1
BEGIN
    SET STATISTICS XML OFF;

    EXECUTE sys.sp_executesql
        @troubleshoot_update,
      N'@current_table nvarchar(100)',
        @current_table;

    EXECUTE sys.sp_executesql
        @troubleshoot_info,
      N'@sql nvarchar(max),
        @current_table nvarchar(100)',
        @sql,
        @current_table;
END; /*End getting runtime stats*/

/*
This gets the query plans we're after
*/
SELECT
    @current_table = 'inserting #query_store_plan',
    @sql = @isolation_level;

IF @troubleshoot_performance = 1
BEGIN
    EXECUTE sys.sp_executesql
        @troubleshoot_insert,
      N'@current_table nvarchar(100)',
        @current_table;

    SET STATISTICS XML ON;
END;

SELECT
    @sql += N'
SELECT
    @database_id,
    qsp.plan_id,
    qsp.query_id,
    /* Filled in below, in one pass over sys.query_store_plan */
    all_plan_ids = NULL,
    qsp.plan_group_id,
    qsp.engine_version,
    qsp.compatibility_level,
    qsp.query_plan_hash,
    qsp.query_plan,
    qsp.is_online_index_plan,
    qsp.is_trivial_plan,
    qsp.is_parallel_plan,
    qsp.is_forced_plan,
    toggle_forcing =
        CASE
            qsp.is_forced_plan
            WHEN 1
            THEN ''EXECUTE ' + REPLACE(CONVERT(nvarchar(max), @database_name_quoted), '''', '''''') + '.sys.sp_query_store_unforce_plan @query_id = '' + CONVERT(nvarchar(20), qsp.query_id) +  '', @plan_id = '' + CONVERT(nvarchar(20), qsp.plan_id) + '';''
            WHEN 0
            THEN ''EXECUTE ' + REPLACE(CONVERT(nvarchar(max), @database_name_quoted), '''', '''''') + '.sys.sp_query_store_force_plan @query_id = '' + CONVERT(nvarchar(20), qsp.query_id) +  '', @plan_id = '' + CONVERT(nvarchar(20), qsp.plan_id) + '';''
        END,
    qsp.is_natively_compiled,
    qsp.force_failure_count,
    qsp.last_force_failure_reason_desc,
    qsp.count_compiles,
    qsp.initial_compile_start_time,
    qsp.last_compile_start_time,
    qsp.last_execution_time,
    (qsp.avg_compile_duration / 1000.),
    (qsp.last_compile_duration / 1000.),';

IF
(
      @new = 0
  AND @sql_2022_views = 0
)
BEGIN
    SELECT
        @sql += N'
    NULL,
    NULL,
    NULL,
    NULL';
END;

IF
(
      @new = 1
  AND @sql_2022_views = 0
)
BEGIN
    SELECT
        @sql += N'
    qsp.plan_forcing_type_desc,
    NULL,
    NULL,
    NULL';
END;

IF
(
      @new = 1
  AND @sql_2022_views = 1
)
BEGIN
    SELECT
        @sql += N'
    qsp.plan_forcing_type_desc,
    qsp.has_compile_replay_script,
    qsp.is_optimized_plan_forcing_disabled,
    qsp.plan_type_desc';
END;

/*
In regression mode, #query_store_runtime_stats has a row per plan
and time period, so take each plan once. Duplicate plan rows here
multiply every row in the tables built from this one.

plan_id is unique in sys.query_store_plan, so this is a plain join.
The hash join reads the view once: an apply per plan read the
in-memory part of the view again for every plan, about 14 ms each
on a Query Store with 17,000 plans.
*/
SELECT
    @sql += N'
FROM
(
    SELECT DISTINCT
        qsrs.plan_id
    FROM #query_store_runtime_stats AS qsrs
    WHERE qsrs.database_id = @database_id
) AS qsrs
JOIN ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
  ON qsp.plan_id = qsrs.plan_id
OPTION(RECOMPILE, HASH JOIN/*sp_QuickieStore own statement*/);' + @nc10;

IF @debug = 1
BEGIN
    PRINT LEN(@sql);
    PRINT @sql;
END;

INSERT
    #query_store_plan
WITH
    (TABLOCK)
(
    database_id,
    plan_id,
    query_id,
    all_plan_ids,
    plan_group_id,
    engine_version,
    compatibility_level,
    query_plan_hash,
    query_plan,
    is_online_index_plan,
    is_trivial_plan,
    is_parallel_plan,
    is_forced_plan,
    toggle_forcing,
    is_natively_compiled,
    force_failure_count,
    last_force_failure_reason_desc,
    count_compiles,
    initial_compile_start_time,
    last_compile_start_time,
    last_execution_time,
    avg_compile_duration_ms,
    last_compile_duration_ms,
    plan_forcing_type_desc,
    has_compile_replay_script,
    is_optimized_plan_forcing_disabled,
    plan_type_desc
)
EXECUTE sys.sp_executesql
    @sql,
  N'@database_id integer',
    @database_id;

IF @troubleshoot_performance = 1
BEGIN
    SET STATISTICS XML OFF;

    EXECUTE sys.sp_executesql
        @troubleshoot_update,
      N'@current_table nvarchar(100)',
        @current_table;

    EXECUTE sys.sp_executesql
        @troubleshoot_info,
      N'@sql nvarchar(max),
        @current_table nvarchar(100)',
        @sql,
        @current_table;
END; /*End getting query plans*/

/*
all_plan_ids lists every plan of each query. A subquery per plan
in the insert above read sys.query_store_plan once per plan, about
20 ms each on a big Query Store, so read it once here instead.
The hash join keeps it to one read: with few plans in
#query_store_plan, a nested loops join reads the in-memory part
of sys.query_store_plan again for every plan it finds.
*/
SELECT
    @current_table = 'inserting #all_plan_ids',
    @sql = @isolation_level;

IF @troubleshoot_performance = 1
BEGIN
    EXECUTE sys.sp_executesql
        @troubleshoot_insert,
      N'@current_table nvarchar(100)',
        @current_table;

    SET STATISTICS XML ON;
END;

SELECT
    @sql += N'
SELECT
    qsp.query_id,
    qsp.plan_id
FROM ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
WHERE EXISTS
(
    SELECT
        1/0
    FROM #query_store_plan AS qsp2
    WHERE qsp2.query_id = qsp.query_id
    AND   qsp2.database_id = @database_id
)
OPTION(RECOMPILE, HASH JOIN/*sp_QuickieStore own statement*/);' + @nc10;

IF @debug = 1
BEGIN
    PRINT LEN(@sql);
    PRINT @sql;
END;

INSERT
    #all_plan_ids
WITH
    (TABLOCK)
(
    query_id,
    plan_id
)
EXECUTE sys.sp_executesql
    @sql,
  N'@database_id integer',
    @database_id;

IF @troubleshoot_performance = 1
BEGIN
    SET STATISTICS XML OFF;

    EXECUTE sys.sp_executesql
        @troubleshoot_update,
      N'@current_table nvarchar(100)',
        @current_table;

    EXECUTE sys.sp_executesql
        @troubleshoot_info,
      N'@sql nvarchar(max),
        @current_table nvarchar(100)',
        @sql,
        @current_table;
END;

SELECT
    @current_table = 'updating #query_store_plan all_plan_ids';

UPDATE
    qsp
SET
    qsp.all_plan_ids =
        STUFF
        (
            (
                SELECT
                    ', ' +
                    RTRIM(ap.plan_id)
                FROM #all_plan_ids AS ap
                WHERE ap.query_id = qsp.query_id
                ORDER BY
                    ap.plan_id
                FOR
                    XML
                    PATH(''),
                    TYPE
            ).value('./text()[1]', 'varchar(max)'),
            1,
            2,
            ''
        )
FROM #query_store_plan AS qsp
WHERE qsp.database_id = @database_id
OPTION(RECOMPILE/*sp_QuickieStore own statement*/); /*End getting all plan ids*/

/*
This gets some query information
*/
SELECT
    @current_table = 'inserting #query_store_query',
    @sql = @isolation_level;

IF @troubleshoot_performance = 1
BEGIN
    EXECUTE sys.sp_executesql
        @troubleshoot_insert,
      N'@current_table nvarchar(100)',
        @current_table;

    SET STATISTICS XML ON;
END;

/*
Parameter Sensitive Plan variants have object_id 0, so they show
the object of their parent query instead of Adhoc.

Joins instead of an apply and a subquery per query, so the hash
join reads each view once. Per query, nested loops read the
in-memory part of sys.query_store_query again, about 14 ms each
on a Query Store with 16,000 queries.
*/
SELECT
    @sql += N'
SELECT
    @database_id,
    qsq.query_id,
    qsq.query_text_id,
    qsq.context_settings_id,' +
    CASE
        WHEN @sql_2022_views = 1
        THEN N'
    object_id =
        ISNULL
        (
            qsqv.parent_object_id,
            qsq.object_id
        ),'
        ELSE N'
    qsq.object_id,'
    END + N'
    qsq.batch_sql_handle,
    qsq.query_hash,
    qsq.is_internal_query,
    qsq.query_parameterization_type_desc,
    qsq.initial_compile_start_time,
    qsq.last_compile_start_time,
    qsq.last_execution_time,
    qsq.last_compile_batch_sql_handle,
    qsq.last_compile_batch_offset_start,
    qsq.last_compile_batch_offset_end,
    qsq.count_compiles,
    (qsq.avg_compile_duration / 1000.),
    (qsq.last_compile_duration / 1000.),
    (qsq.avg_bind_duration / 1000.),
    (qsq.last_bind_duration / 1000.),
    (qsq.avg_bind_cpu_time / 1000.),
    (qsq.last_bind_cpu_time / 1000.),
    (qsq.avg_optimize_duration / 1000.),
    (qsq.last_optimize_duration / 1000.),
    (qsq.avg_optimize_cpu_time / 1000.),
    (qsq.last_optimize_cpu_time / 1000.),
    (qsq.avg_compile_memory_kb / 1024.),
    (qsq.last_compile_memory_kb / 1024.),
    (qsq.max_compile_memory_kb / 1024.),
    qsq.is_clouddb_internal_query
FROM
(
    SELECT
        qsq.*,
        n =
            ROW_NUMBER() OVER
            (
                PARTITION BY
                    qsq.query_id
                ORDER BY
                    qsq.last_execution_time DESC
            )
    FROM
    (
        /*
        A query with more than one plan would otherwise get a row per plan
        */
        SELECT DISTINCT
            qsp.query_id
        FROM #query_store_plan AS qsp
        WHERE qsp.database_id = @database_id
    ) AS qsp
    JOIN ' + @database_name_quoted + N'.sys.query_store_query AS qsq
      ON qsq.query_id = qsp.query_id
) AS qsq' +
    CASE
        WHEN @sql_2022_views = 1
        THEN N'
LEFT JOIN
(
    SELECT
        qsqv.query_variant_query_id,
        parent_object_id =
            MAX(qsq_parent.object_id)
    FROM ' + @database_name_quoted + N'.sys.query_store_query_variant AS qsqv
    JOIN ' + @database_name_quoted + N'.sys.query_store_query AS qsq_parent
      ON qsq_parent.query_id = qsqv.parent_query_id
    GROUP BY
        qsqv.query_variant_query_id
) AS qsqv
  ON qsqv.query_variant_query_id = qsq.query_id'
        ELSE N''
    END + N'
WHERE qsq.n = 1
OPTION(RECOMPILE, HASH JOIN/*sp_QuickieStore own statement*/);' + @nc10;

IF @debug = 1
BEGIN
    PRINT LEN(@sql);
    PRINT @sql;
END;

INSERT
    #query_store_query
WITH
    (TABLOCK)
(
    database_id,
    query_id,
    query_text_id,
    context_settings_id,
    object_id,
    batch_sql_handle,
    query_hash,
    is_internal_query,
    query_parameterization_type_desc,
    initial_compile_start_time,
    last_compile_start_time,
    last_execution_time,
    last_compile_batch_sql_handle,
    last_compile_batch_offset_start,
    last_compile_batch_offset_end,
    count_compiles,
    avg_compile_duration_ms,
    last_compile_duration_ms,
    avg_bind_duration_ms,
    last_bind_duration_ms,
    avg_bind_cpu_time_ms,
    last_bind_cpu_time_ms,
    avg_optimize_duration_ms,
    last_optimize_duration_ms,
    avg_optimize_cpu_time_ms,
    last_optimize_cpu_time_ms,
    avg_compile_memory_mb,
    last_compile_memory_mb,
    max_compile_memory_mb,
    is_clouddb_internal_query
)
EXECUTE sys.sp_executesql
    @sql,
  N'@database_id integer',
    @database_id;

IF @troubleshoot_performance = 1
BEGIN
    SET STATISTICS XML OFF;

    EXECUTE sys.sp_executesql
        @troubleshoot_update,
      N'@current_table nvarchar(100)',
        @current_table;

    EXECUTE sys.sp_executesql
        @troubleshoot_info,
      N'@sql nvarchar(max),
        @current_table nvarchar(100)',
        @sql,
        @current_table;
END; /*End getting query details*/


IF @include_query_hash_totals = 1
BEGIN
    SELECT
        @current_table = 'inserting #query_hash_totals for @include_query_hash_totals',
        @sql = @isolation_level;

    IF @troubleshoot_performance = 1
    BEGIN
        EXECUTE sys.sp_executesql
            @troubleshoot_insert,
          N'@current_table nvarchar(100)',
            @current_table;

        SET STATISTICS XML ON;
    END;

    /*
    The hash join reads sys.query_store_query once. Nested loops read
    its in-memory part again for every matching query, about 14 ms each.
    */
    SELECT
        @sql += N'
    SELECT
        @database_id,
        qsq.query_hash,
        SUM(qsrs.count_executions),
        SUM(qsrs.count_executions * qsrs.avg_duration) / 1000.,
        SUM(qsrs.count_executions * qsrs.avg_cpu_time) / 1000.,
        SUM(qsrs.count_executions * (qsrs.avg_logical_io_reads * 8.)) / 1024.,
        SUM(qsrs.count_executions * (qsrs.avg_physical_io_reads * 8.)) / 1024.,
        SUM(qsrs.count_executions * (qsrs.avg_logical_io_writes * 8.)) / 1024.,
        SUM(qsrs.count_executions * qsrs.avg_clr_time) / 1000.,
        SUM(qsrs.count_executions * (qsrs.avg_query_max_used_memory * 8.)) / 1024.,
        SUM(qsrs.count_executions * qsrs.avg_rowcount)' +
  CASE
      @new
      WHEN 1
      THEN N',
        SUM(qsrs.count_executions * qsrs.avg_num_physical_io_reads),
        SUM(qsrs.count_executions * qsrs.avg_log_bytes_used) / 1048576.,
        SUM(qsrs.count_executions * (qsrs.avg_tempdb_space_used * 8)) / 1024.'
      ELSE N',
        NULL,
        NULL,
        NULL'
  END +
  N',
        @from_regression_baseline
    FROM ' + @database_name_quoted + N'.sys.query_store_runtime_stats AS qsrs
    JOIN ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
      ON qsrs.plan_id = qsp.plan_id
    JOIN ' + @database_name_quoted + N'.sys.query_store_query AS qsq
      ON qsp.query_id = qsq.query_id
    WHERE EXISTS
    (
        SELECT
            1/0
        FROM #query_store_query AS qsq2
        WHERE qsq2.query_hash = qsq.query_hash
    )
    /*
    Without the date restriction these totals sum every runtime stats row
    in Query Store history for the hash, which sits next to window-scoped
    columns in the same output row and inflates by however long Query
    Store retention is. Matches the date semantics of the main where
    clause and the wait sort order joins.
    */
    AND qsrs.last_execution_time >= @start_date
    AND qsrs.first_execution_time < @end_date
    /* A row that overlaps both periods counts for the current one only */
    AND
    (
        @from_regression_baseline = ''No''
     OR NOT (qsrs.last_execution_time >= @current_start_date AND qsrs.first_execution_time < @current_end_date)
    )
    GROUP BY
        qsq.query_hash
    OPTION(RECOMPILE, HASH JOIN/*sp_QuickieStore own statement*/);
';

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    INSERT INTO
        #query_hash_totals
    WITH
        (TABLOCK)
    (
        database_id,
        query_hash,
        total_executions,
        total_duration_ms,
        total_cpu_time_ms,
        total_logical_reads_mb,
        total_physical_reads_mb,
        total_logical_writes_mb,
        total_clr_time_ms,
        total_memory_mb,
        total_rowcount,
        total_num_physical_io_reads,
        total_log_bytes_used_mb,
        total_tempdb_space_used_mb,
        from_regression_baseline
    )
    EXECUTE sys.sp_executesql
        @sql,
      N'@database_id integer,
        @start_date datetimeoffset(7),
        @end_date datetimeoffset(7),
        @from_regression_baseline varchar(3),
        @current_start_date datetimeoffset(7),
        @current_end_date datetimeoffset(7)',
        @database_id,
        @start_date,
        @end_date,
        'No',
        @start_date,
        @end_date;

    /* The baseline rows get their own totals, from the baseline's dates */
    IF @regression_mode = 1
    BEGIN
        INSERT INTO
            #query_hash_totals
        WITH
            (TABLOCK)
        (
            database_id,
            query_hash,
            total_executions,
            total_duration_ms,
            total_cpu_time_ms,
            total_logical_reads_mb,
            total_physical_reads_mb,
            total_logical_writes_mb,
            total_clr_time_ms,
            total_memory_mb,
            total_rowcount,
            total_num_physical_io_reads,
            total_log_bytes_used_mb,
            total_tempdb_space_used_mb,
            from_regression_baseline
        )
        EXECUTE sys.sp_executesql
            @sql,
          N'@database_id integer,
            @start_date datetimeoffset(7),
            @end_date datetimeoffset(7),
            @from_regression_baseline varchar(3),
            @current_start_date datetimeoffset(7),
            @current_end_date datetimeoffset(7)',
            @database_id,
            @regression_baseline_start_date,
            @regression_baseline_end_date,
            'Yes',
            @start_date,
            @end_date;
    END;

    IF @troubleshoot_performance = 1
    BEGIN
        SET STATISTICS XML OFF;

        EXECUTE sys.sp_executesql
            @troubleshoot_update,
          N'@current_table nvarchar(100)',
            @current_table;

        EXECUTE sys.sp_executesql
            @troubleshoot_info,
          N'@sql nvarchar(max),
            @current_table nvarchar(100)',
            @sql,
            @current_table;
    END;
END;


/*
This gets the query text for them!
*/
SELECT
    @current_table = 'inserting #query_store_query_text',
    @sql = @isolation_level;

IF @troubleshoot_performance = 1
BEGIN
    EXECUTE sys.sp_executesql
        @troubleshoot_insert,
      N'@current_table nvarchar(100)',
        @current_table;

    SET STATISTICS XML ON;
END;


/*
FOR XML cannot take half of a surrogate pair. Copy the texts of the result
that have one, and replace it in the copy.
A text without any surrogate costs one PATINDEX.
*/
SELECT
    @sql += N'
SELECT
    @database_id,
    qsqt.query_text_id,
    qsqt.query_sql_text
FROM
(
    SELECT DISTINCT
        qsq.query_text_id
    FROM #query_store_query AS qsq
    WHERE qsq.database_id = @database_id
) AS qsq
CROSS APPLY
(
    SELECT TOP (1)
        qsqt.*
    FROM ' + @database_name_quoted + N'.sys.query_store_query_text AS qsqt
    WHERE qsqt.query_text_id = qsq.query_text_id
) AS qsqt
CROSS APPLY
(
    SELECT
        query_sql_text =
            qsqt.query_sql_text COLLATE Latin1_General_BIN2
) AS t
WHERE CASE
          WHEN PATINDEX(@surrogate_any, t.query_sql_text) = 0
          THEN 0
          WHEN PATINDEX(@surrogate_high_unpaired, t.query_sql_text) > 0
          OR   PATINDEX(@surrogate_low_unpaired, t.query_sql_text) > 0
          OR   PATINDEX(@surrogate_high_at_end, t.query_sql_text) > 0
          OR   PATINDEX(@surrogate_low_at_start, t.query_sql_text) > 0
          THEN 1
          ELSE 0
      END = 1
OPTION(RECOMPILE/*sp_QuickieStore own statement*/);' + @nc10;

IF @debug = 1
BEGIN
    PRINT LEN(@sql);
    PRINT @sql;
END;

INSERT
    #query_text_repairs
WITH
    (TABLOCK)
(
    database_id,
    query_text_id,
    query_sql_text
)
EXECUTE sys.sp_executesql
    @sql,
  N'@database_id integer,
    @surrogate_any nvarchar(10),
    @surrogate_high_unpaired nvarchar(20),
    @surrogate_low_unpaired nvarchar(20),
    @surrogate_high_at_end nvarchar(10),
    @surrogate_low_at_start nvarchar(10)',
    @database_id,
    @surrogate_any,
    @surrogate_high_unpaired,
    @surrogate_low_unpaired,
    @surrogate_high_at_end,
    @surrogate_low_at_start;

IF ROWCOUNT_BIG() > 0
BEGIN
    SELECT
        @sql =
            REPLACE(@surrogate_repair_sql, N'{table}', N'#query_text_repairs');

    EXECUTE sys.sp_executesql
        @sql,
      N'@surrogate_any nvarchar(10),
        @surrogate_high_unpaired nvarchar(20),
        @surrogate_low_unpaired nvarchar(20),
        @surrogate_high_at_end nvarchar(10),
        @surrogate_low_at_start nvarchar(10)',
        @surrogate_any,
        @surrogate_high_unpaired,
        @surrogate_low_unpaired,
        @surrogate_high_at_end,
        @surrogate_low_at_start;

END;

SELECT
    @sql = @isolation_level;

SELECT
    @sql += N'
SELECT
    @database_id,
    qsqt.query_text_id,
    query_sql_text =
        (
             SELECT
                 [processing-instruction(query)] =
                     REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                     REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                     REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                         ISNULL(qtr.query_sql_text, qsqt.query_sql_text) COLLATE Latin1_General_BIN2,
                     NCHAR(31),N''?''),NCHAR(30),N''?''),NCHAR(29),N''?''),NCHAR(28),N''?''),NCHAR(27),N''?''),NCHAR(26),N''?''),NCHAR(25),N''?''),NCHAR(24),N''?''),NCHAR(23),N''?''),NCHAR(22),N''?''),
                     NCHAR(21),N''?''),NCHAR(20),N''?''),NCHAR(19),N''?''),NCHAR(18),N''?''),NCHAR(17),N''?''),NCHAR(16),N''?''),NCHAR(15),N''?''),NCHAR(14),N''?''),NCHAR(12),N''?''),
                     NCHAR(11),N''?''),NCHAR(8),N''?''),NCHAR(7),N''?''),NCHAR(6),N''?''),NCHAR(5),N''?''),NCHAR(4),N''?''),NCHAR(3),N''?''),NCHAR(2),N''?''),NCHAR(1),N''?''),NCHAR(0),N''''),
                     NCHAR(65534),N''?''),NCHAR(65535),N''?''), N''?>'', N''? >'')
             FOR XML
                 PATH(''''),
                 TYPE
        ),
    qsqt.statement_sql_handle,
    qsqt.is_part_of_encrypted_module,
    qsqt.has_restricted_text
FROM
(
    /*
    Queries can share a query text, so take each text once
    */
    SELECT DISTINCT
        qsq.query_text_id
    FROM #query_store_query AS qsq
    WHERE qsq.database_id = @database_id
) AS qsq
CROSS APPLY
(
    SELECT TOP (1)
        qsqt.*
    FROM ' + @database_name_quoted + N'.sys.query_store_query_text AS qsqt
    WHERE qsqt.query_text_id = qsq.query_text_id
) AS qsqt
LEFT JOIN #query_text_repairs AS qtr
  ON  qtr.database_id = @database_id
  AND qtr.query_text_id = qsqt.query_text_id
OPTION(RECOMPILE/*sp_QuickieStore own statement*/);' + @nc10;

IF @debug = 1
BEGIN
    PRINT LEN(@sql);
    PRINT @sql;
END;

INSERT
    #query_store_query_text
WITH
    (TABLOCK)
(
    database_id,
    query_text_id,
    query_sql_text,
    statement_sql_handle,
    is_part_of_encrypted_module,
    has_restricted_text
)
EXECUTE sys.sp_executesql
    @sql,
  N'@database_id integer',
    @database_id;

IF @troubleshoot_performance = 1
BEGIN
    SET STATISTICS XML OFF;

    EXECUTE sys.sp_executesql
        @troubleshoot_update,
      N'@current_table nvarchar(100)',
        @current_table;

    EXECUTE sys.sp_executesql
        @troubleshoot_info,
      N'@sql nvarchar(max),
        @current_table nvarchar(100)',
        @sql,
        @current_table;
END; /*End getting query text*/

/*
Here we try to get some data from the "plan cache"
that isn't available in Query Store :(

The hash join reads sys.dm_exec_query_stats once. With few query
texts, nested loops read the whole plan cache again for every text.
*/
SELECT
    @sql = N'',
    @current_table = 'inserting #dm_exec_query_stats';

IF @troubleshoot_performance = 1
BEGIN
    EXECUTE sys.sp_executesql
        @troubleshoot_insert,
      N'@current_table nvarchar(100)',
        @current_table;

    SET STATISTICS XML ON;
END;

/*
Only the plan cache entries of this database: the same text in another database
has the same statement_sql_handle. The plan attributes are read only for the
entries that match a text of the result. An ad hoc or prepared statement has the
database where it ran as its dbid.
Without the permission the read fails the whole run, so it is skipped. Azure
SQL Database has other rules, so there it is tried.
*/
IF @server_state = 1
OR @engine = 5
BEGIN
    BEGIN TRY
        /* The entries for the texts of the result, whatever their database */
        SELECT
            deqs.statement_sql_handle,
            deqs.query_hash,
            deqs.plan_handle,
            deqs.last_execution_time,
            deqs.total_grant_kb,
            deqs.last_grant_kb,
            deqs.min_grant_kb,
            deqs.max_grant_kb,
            deqs.total_used_grant_kb,
            deqs.last_used_grant_kb,
            deqs.min_used_grant_kb,
            deqs.max_used_grant_kb,
            deqs.total_ideal_grant_kb,
            deqs.last_ideal_grant_kb,
            deqs.min_ideal_grant_kb,
            deqs.max_ideal_grant_kb,
            deqs.total_reserved_threads,
            deqs.last_reserved_threads,
            deqs.min_reserved_threads,
            deqs.max_reserved_threads,
            deqs.total_used_threads,
            deqs.last_used_threads,
            deqs.min_used_threads,
            deqs.max_used_threads
        INTO #plan_cache_matches
        FROM sys.dm_exec_query_stats AS deqs
        WHERE EXISTS
              (
                  SELECT
                      1/0
                  FROM #query_store_query_text AS qsqt
                  WHERE qsqt.statement_sql_handle = deqs.statement_sql_handle
                  AND   qsqt.database_id = @database_id
              )
        OPTION(RECOMPILE, HASH JOIN/*sp_QuickieStore own statement*/);

        INSERT
            #dm_exec_query_stats
        WITH
            (TABLOCK)
        (
            database_id,
            statement_sql_handle,
            query_hash,
            total_grant_mb,
            last_grant_mb,
            min_grant_mb,
            max_grant_mb,
            total_used_grant_mb,
            last_used_grant_mb,
            min_used_grant_mb,
            max_used_grant_mb,
            total_ideal_grant_mb,
            last_ideal_grant_mb,
            min_ideal_grant_mb,
            max_ideal_grant_mb,
            total_reserved_threads,
            last_reserved_threads,
            min_reserved_threads,
            max_reserved_threads,
            total_used_threads,
            last_used_threads,
            min_used_threads,
            max_used_threads
        )
        SELECT
            @database_id,
            deqs.statement_sql_handle,
            deqs.query_hash,
            SUM(deqs.total_grant_kb) / 1024.,
            NULLIF(MAX(CASE WHEN deqs.n = 1 THEN deqs.last_grant_kb ELSE -1 END), -1) / 1024.,
            MIN(deqs.min_grant_kb) / 1024.,
            MAX(deqs.max_grant_kb) / 1024.,
            SUM(deqs.total_used_grant_kb) / 1024.,
            NULLIF(MAX(CASE WHEN deqs.n = 1 THEN deqs.last_used_grant_kb ELSE -1 END), -1) / 1024.,
            MIN(deqs.min_used_grant_kb) / 1024.,
            MAX(deqs.max_used_grant_kb) / 1024.,
            SUM(deqs.total_ideal_grant_kb) / 1024.,
            NULLIF(MAX(CASE WHEN deqs.n = 1 THEN deqs.last_ideal_grant_kb ELSE -1 END), -1) / 1024.,
            MIN(deqs.min_ideal_grant_kb) / 1024.,
            MAX(deqs.max_ideal_grant_kb) / 1024.,
            SUM(deqs.total_reserved_threads),
            NULLIF(MAX(CASE WHEN deqs.n = 1 THEN deqs.last_reserved_threads ELSE -1 END), -1),
            MIN(deqs.min_reserved_threads),
            MAX(deqs.max_reserved_threads),
            SUM(deqs.total_used_threads),
            NULLIF(MAX(CASE WHEN deqs.n = 1 THEN deqs.last_used_threads ELSE -1 END), -1),
            MIN(deqs.min_used_threads),
            MAX(deqs.max_used_threads)
        FROM
        (
            SELECT
                deqs.statement_sql_handle,
                deqs.query_hash,
                deqs.total_grant_kb,
                deqs.last_grant_kb,
                deqs.min_grant_kb,
                deqs.max_grant_kb,
                deqs.total_used_grant_kb,
                deqs.last_used_grant_kb,
                deqs.min_used_grant_kb,
                deqs.max_used_grant_kb,
                deqs.total_ideal_grant_kb,
                deqs.last_ideal_grant_kb,
                deqs.min_ideal_grant_kb,
                deqs.max_ideal_grant_kb,
                deqs.total_reserved_threads,
                deqs.last_reserved_threads,
                deqs.min_reserved_threads,
                deqs.max_reserved_threads,
                deqs.total_used_threads,
                deqs.last_used_threads,
                deqs.min_used_threads,
                deqs.max_used_threads,
                n =
                    ROW_NUMBER() OVER
                    (
                        PARTITION BY
                            deqs.statement_sql_handle,
                            deqs.query_hash
                        ORDER BY
                            deqs.last_execution_time DESC
                    )
            FROM #plan_cache_matches AS deqs
            CROSS APPLY sys.dm_exec_plan_attributes(deqs.plan_handle) AS depa
            WHERE depa.attribute = N'dbid'
            AND   CONVERT(integer, depa.value) = @database_id
        ) AS deqs
        GROUP BY
            deqs.statement_sql_handle,
            deqs.query_hash
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);

        DROP TABLE #plan_cache_matches;
    END TRY
    BEGIN CATCH
        /* Permission errors only */
        IF ERROR_NUMBER() NOT IN (229, 262, 297, 300, 371)
        BEGIN
            THROW;
        END;

        SELECT
            @plan_cache_denied = 1;
    END CATCH;
END;
ELSE
BEGIN
    SELECT
        @plan_cache_denied = 1;
END;

IF  @plan_cache_denied = 1
AND @plan_cache_message = 0
BEGIN
    SELECT
        @plan_cache_message = 1;

    RAISERROR(N'The memory grant and thread numbers from the plan cache are missing. Reading sys.dm_exec_query_stats needs VIEW SERVER PERFORMANCE STATE (VIEW SERVER STATE before SQL Server 2022). On Azure SQL Database it needs VIEW DATABASE STATE, or the ##MS_ServerStateReader## role on Basic, S0, S1 and elastic pools.', 10, 1) WITH NOWAIT;
END;

SELECT
    @rc = ROWCOUNT_BIG();

IF @troubleshoot_performance = 1
BEGIN
    SET STATISTICS XML OFF;

    EXECUTE sys.sp_executesql
        @troubleshoot_update,
      N'@current_table nvarchar(100)',
        @current_table;

    EXECUTE sys.sp_executesql
        @troubleshoot_info,
      N'@sql nvarchar(max),
        @current_table nvarchar(100)',
        @sql,
        @current_table;
END; /*End getting runtime stats*/

/*
Check on settings, etc.
We do this first so we can see if wait stats capture mode is true more easily.
We do not truncate this table as part of the looping over databases.
Not truncating it makes it easier to show all set options when hitting multiple databases in expert mode.
*/
SELECT
    @current_table = 'inserting #database_query_store_options',
    @sql = @isolation_level;

IF @troubleshoot_performance = 1
BEGIN
    EXECUTE sys.sp_executesql
        @troubleshoot_insert,
      N'@current_table nvarchar(100)',
        @current_table;

    SET STATISTICS XML ON;
END;

SELECT
    @sql += N'
SELECT
    @database_id,
    dqso.desired_state_desc,
    dqso.actual_state_desc,
    readonly_reason =
        CASE
            WHEN dqso.readonly_reason = 0
            THEN ''None''
            ELSE ISNULL
                 (
                     NULLIF
                     (
                         STUFF
                         (
                             CASE
                                 WHEN (dqso.readonly_reason & 1) = 1
                                 THEN ''; Database is read-only''
                                 ELSE ''''
                             END +
                             CASE
                                 WHEN (dqso.readonly_reason & 2) = 2
                                 THEN ''; Database in single user mode''
                                 ELSE ''''
                             END +
                             CASE
                                 WHEN (dqso.readonly_reason & 4) = 4
                                 THEN ''; Database is in emergency mode''
                                 ELSE ''''
                             END +
                             CASE
                                 WHEN (dqso.readonly_reason & 8) = 8
                                 THEN ''; Database is AG secondary''
                                 ELSE ''''
                             END +
                             CASE
                                 WHEN (dqso.readonly_reason & 65536) = 65536
                                 THEN ''; Reached max size: '' +
                                      FORMAT(dqso.current_storage_size_mb, ''N0'') +
                                      '' of '' +
                                      FORMAT(dqso.max_storage_size_mb, ''N0'') +
                                      ''.''
                                 ELSE ''''
                             END +
                             CASE
                                 WHEN (dqso.readonly_reason & 131072) = 131072
                                 THEN ''; The number of different statements in Query Store has reached the internal memory limit''
                                 ELSE ''''
                             END +
                             CASE
                                 WHEN (dqso.readonly_reason & 262144) = 262144
                                 THEN ''; Size of in-memory items waiting to be persisted on disk has reached the internal memory limit''
                                 ELSE ''''
                             END +
                             CASE
                                 WHEN (dqso.readonly_reason & 524288) = 524288
                                 THEN ''; Database has reached disk size limit''
                                 ELSE ''''
                             END +
                             CASE
                                 WHEN (dqso.readonly_reason & ~983055) <> 0
                                 THEN ''; Unknown reason: '' +
                                      CONVERT(varchar(11), dqso.readonly_reason & ~983055)
                                 ELSE ''''
                             END,
                             1,
                             2,
                             ''''
                         ),
                         ''''
                     ),
                     ''Unknown reason: '' +
                     CONVERT(varchar(11), dqso.readonly_reason)
                 )
        END,
    dqso.current_storage_size_mb,
    dqso.flush_interval_seconds,
    dqso.interval_length_minutes,
    dqso.max_storage_size_mb,
    dqso.stale_query_threshold_days,
    dqso.max_plans_per_query,
    dqso.query_capture_mode_desc,'
    +
    CASE
        WHEN
        (
             @product_version > 14
          OR @azure = 1
        )
        THEN N'
    dqso.capture_policy_execution_count,
    dqso.capture_policy_total_compile_cpu_time_ms,
    dqso.capture_policy_total_execution_cpu_time_ms,
    dqso.capture_policy_stale_threshold_hours,'
        ELSE N'
    NULL,
    NULL,
    NULL,
    NULL,'
    END
    + N'
    dqso.size_based_cleanup_mode_desc,'
    +
    CASE
        WHEN
        (
              @product_version = 13
          AND @azure = 0
        )
        THEN N'
    NULL'
        ELSE N'
    dqso.wait_stats_capture_mode_desc'
    END
    + N'
FROM ' + CONVERT(nvarchar(max), @database_name_quoted) + N'.sys.database_query_store_options AS dqso
OPTION(RECOMPILE/*sp_QuickieStore own statement*/);' + @nc10;

IF @debug = 1
BEGIN
    PRINT LEN(@sql);
    PRINT @sql;
END;

INSERT
    #database_query_store_options
WITH
    (TABLOCK)
(
    database_id,
    desired_state_desc,
    actual_state_desc,
    readonly_reason,
    current_storage_size_mb,
    flush_interval_seconds,
    interval_length_minutes,
    max_storage_size_mb,
    stale_query_threshold_days,
    max_plans_per_query,
    query_capture_mode_desc,
    capture_policy_execution_count,
    capture_policy_total_compile_cpu_time_ms,
    capture_policy_total_execution_cpu_time_ms,
    capture_policy_stale_threshold_hours,
    size_based_cleanup_mode_desc,
    wait_stats_capture_mode_desc
)
EXECUTE sys.sp_executesql
    @sql,
  N'@database_id integer',
    @database_id;

IF @troubleshoot_performance = 1
BEGIN
    SET STATISTICS XML OFF;

    EXECUTE sys.sp_executesql
        @troubleshoot_update,
      N'@current_table nvarchar(100)',
        @current_table;

    EXECUTE sys.sp_executesql
        @troubleshoot_info,
      N'@sql nvarchar(max),
        @current_table nvarchar(100)',
        @sql,
        @current_table;
END; /*End getting query store settings*/

/*
If wait stats are available, we'll grab them here
*/
IF
(
    @new = 1
    /*
    Recall that we do not care about the edge case of a database holding
    wait stats despite capturing wait stats being turned off.
    */
    AND @database_id IN
        (
            SELECT
                dqso.database_id
            FROM #database_query_store_options AS dqso
            WHERE dqso.wait_stats_capture_mode_desc = N'ON'
            AND   dqso.database_id = @database_id
        )
)
BEGIN
    SELECT
        @current_table = 'inserting #query_store_wait_stats',
        @sql = @isolation_level;

    IF @troubleshoot_performance = 1
    BEGIN
        EXECUTE sys.sp_executesql
            @troubleshoot_insert,
          N'@current_table nvarchar(100)',
            @current_table;

        SET STATISTICS XML ON;
    END;

    SELECT
        @sql += N'
SELECT
    @database_id,
    qsws_with_lasts.plan_id,
    qsws_with_lasts.wait_category_desc,
    total_query_wait_time_ms =
        SUM(qsws_with_lasts.total_query_wait_time_ms),
    /*
    Weighted like the runtime stats averages. Query Store computes
    avg_query_wait_time_ms as the total of the interval divided by some number
    of executions, so total / avg recovers the count Query Store itself
    averaged over in that interval. That is not always all the
    executions in the interval: it can be 1, or only the
    executions that had this wait.
    SUM(total) / SUM(total / avg) combines the averages Query Store computed.
    AVG() of the interval averages gave a quiet interval the same weight
    as a busy one.
    */
    avg_query_wait_time_ms =
        SUM(qsws_with_lasts.total_query_wait_time_ms) /
        NULLIF
        (
            SUM(qsws_with_lasts.total_query_wait_time_ms / NULLIF(qsws_with_lasts.avg_query_wait_time_ms, 0)),
            0
        ),
    last_query_wait_time_ms =
        MAX(qsws_with_lasts.partitioned_last_query_wait_time_ms),
    min_query_wait_time_ms =
        MIN(qsws_with_lasts.min_query_wait_time_ms),
    max_query_wait_time_ms =
        MAX(qsws_with_lasts.max_query_wait_time_ms),
    qsws_with_lasts.from_regression_baseline,
    last_runtime_stats_interval_id =
        MAX(qsws_with_lasts.runtime_stats_interval_id)
FROM
(
    SELECT
        qsws.*,
        from_regression_baseline =
            qsrs_plans.from_regression_baseline,
        /*
        We need this here to make sure that PARTITION BY runs before GROUP BY.
        If it were after GROUP BY, then we would be dealing with already aggregated data.
        In regression mode, each time period gets its own last value.
        The last value comes from the row whose runtime stats row has the
        latest last_execution_time, whatever its execution type, as for
        the runtime stats above. A tie goes to the later interval.
        */
        partitioned_last_query_wait_time_ms =
            LAST_VALUE(qsws.last_query_wait_time_ms) OVER
            (
                PARTITION BY
                    qsws.plan_id,
                    qsrs_plans.from_regression_baseline,
                    qsws.wait_category_desc
                ORDER BY
                    qsws.runtime_last_execution_time ASC,
                    qsws.runtime_stats_interval_id ASC
                ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING
            )
    FROM #query_store_runtime_stats AS qsrs_plans
    CROSS APPLY
    (
        /*
        Pull every wait category for the runtime stats rows that
        #query_store_runtime_stats aggregated for this plan. The EXISTS
        uses the same where clause, so waits cover the same time window,
        execution types, and filters as every other metric, not just the
        latest interval that the plan ran in. In regression mode, each
        plan has one row per time period, and each row takes only its own
        period''s waits. Waits with no time are skipped. Filtering on
        min_query_wait_time_ms > 0 here used to drop real waits: Query
        Store can report a minimum of 0 for a wait category that has wait
        time in the interval. A TOP (5)
        ORDER BY avg_query_wait_time_ms DESC here used to drop every wait
        category past the fifth. Query Store keeps a small, fixed set of
        wait categories, so pulling all of them does not blow up the
        row count.
        */';

    /*
    A separate statement, not + inside the literal above: the pieces of one
    expression are each shorter than 4000 characters, so their sum would be
    cut to nvarchar(4000) before it ever reached @sql.
    */
    SELECT
        @sql += N'
        SELECT
            qsws.*,
            runtime_last_execution_time =
                (
                    SELECT
                        MAX(qsrs_last.last_execution_time)
                    FROM ' + @database_name_quoted + N'.sys.query_store_runtime_stats AS qsrs_last
                    WHERE qsrs_last.plan_id = qsws.plan_id
                    AND   qsrs_last.runtime_stats_interval_id = qsws.runtime_stats_interval_id
                    AND   qsrs_last.execution_type = qsws.execution_type
                )
        FROM ' + @database_name_quoted + N'.sys.query_store_wait_stats AS qsws
        WHERE qsws.plan_id = qsrs_plans.plan_id
        AND   qsws.wait_category > 0
        AND   qsws.total_query_wait_time_ms > 0
        AND   EXISTS
              (
                  SELECT
                      1/0
                  FROM ' + @database_name_quoted + N'.sys.query_store_runtime_stats AS qsrs
                  WHERE qsrs.plan_id = qsws.plan_id
                  AND   qsrs.runtime_stats_interval_id = qsws.runtime_stats_interval_id
                  AND   qsrs.execution_type = qsws.execution_type
                  ';

    SELECT
        @sql +=
            CASE
                WHEN @regression_mode = 1
                THEN N'AND ( ( 1 = 1
                  ' + @regression_where_clause + N' )
                  OR
                  ( 1 = 1
                  ' + @where_clause + N' ) )
                  AND   CASE
                              WHEN qsrs.last_execution_time >= @start_date
                              AND  qsrs.first_execution_time < @end_date
                              THEN ''No''
                              ELSE ''Yes''
                          END = qsrs_plans.from_regression_baseline'
                ELSE @where_clause
            END;

    SELECT
        @sql += N'
              )
    ) AS qsws
    WHERE qsrs_plans.database_id = @database_id
) AS qsws_with_lasts
GROUP BY
    qsws_with_lasts.plan_id,
    qsws_with_lasts.wait_category_desc,
    qsws_with_lasts.from_regression_baseline
OPTION(RECOMPILE/*sp_QuickieStore own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    INSERT
        #query_store_wait_stats
    WITH
        (TABLOCK)
    (
        database_id,
        plan_id,
        wait_category_desc,
        total_query_wait_time_ms,
        avg_query_wait_time_ms,
        last_query_wait_time_ms,
        min_query_wait_time_ms,
        max_query_wait_time_ms,
        from_regression_baseline,
        last_runtime_stats_interval_id
    )
    EXECUTE sys.sp_executesql
        @sql,
        @parameters,
        @top,
        @start_date,
        @end_date,
        @execution_count,
        @duration_ms,
        @execution_type_desc,
        @database_id,
        @queries_top,
        @work_start_utc,
        @work_end_utc,
        @regression_baseline_start_date,
        @regression_baseline_end_date;

    IF @troubleshoot_performance = 1
    BEGIN
        SET STATISTICS XML OFF;

        EXECUTE sys.sp_executesql
            @troubleshoot_update,
          N'@current_table nvarchar(100)',
            @current_table;

        EXECUTE sys.sp_executesql
            @troubleshoot_info,
          N'@sql nvarchar(max),
            @current_table nvarchar(100)',
            @sql,
            @current_table;
    END;
END; /*End getting wait stats*/

/*
If tuning recommendations are available, we'll grab them here
*/
IF
(
    @new = 1
AND @expert_mode = 1
)
BEGIN
    SELECT
        @current_table = 'inserting #tuning_recommendations',
        @sql = @isolation_level;

    IF @troubleshoot_performance = 1
    BEGIN
        EXECUTE sys.sp_executesql
            @troubleshoot_insert,
          N'@current_table nvarchar(100)',
            @current_table;

        SET STATISTICS XML ON;
    END;

    /* The OPENJSON query doesn't work on pre-2017 compatibility levels. */
    SELECT
        @sql += N'
SELECT
    @database_id,
    plan_force_flat.score,
    plan_force_flat.last_refresh,
    plan_force_flat.regressed_plan_id,
    plan_force_flat.recommended_plan_id
FROM
(
    SELECT
        plan_force_json.score,
        plan_force_json.last_refresh,
        regressed_plan_id =
            TRY_CAST
            (
                LTRIM
                (
                    SUBSTRING
                    (
                        plan_force_json.detail,
                        CHARINDEX(''regressedPlanId: '', plan_force_json.detail) + LEN(''regressedPlanId: ''),
                        IIF
                        (
                            CHARINDEX('','', plan_force_json.detail, CHARINDEX(''regressedPlanId: '', plan_force_json.detail) + LEN('','')) = 0,
                            LEN(plan_force_json.detail),
                            CHARINDEX('','', plan_force_json.detail, CHARINDEX(''regressedPlanId: '', plan_force_json.detail) + LEN('',''))
                        )
                        - LEN(''regressedPlanId: '') - CHARINDEX(''regressedPlanId: '', plan_force_json.detail)
                    )
                ) AS bigint
            ),
        recommended_plan_id =
            TRY_CAST
            (
                LTRIM
                (
                    SUBSTRING
                    (
                        plan_force_json.detail,
                        CHARINDEX(''recommendedPlanId: '', plan_force_json.detail) + LEN(''recommendedPlanId: ''),
                        IIF
                        (
                            CHARINDEX('','', plan_force_json.detail, CHARINDEX(''recommendedPlanId: '', plan_force_json.detail) + LEN('','')) = 0,
                            LEN(plan_force_json.detail),
                            CHARINDEX('','', plan_force_json.detail, CHARINDEX(''recommendedPlanId: '', plan_force_json.detail) + LEN('',''))
                        )
                        - LEN(''recommendedPlanId: '') - CHARINDEX(''recommendedPlanId: '', plan_force_json.detail)
                    )
                ) AS bigint
            )
    FROM
    (
        SELECT
            tr.score,
            tr.last_refresh,
            detail =
            (
                SELECT
                    REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                        tr.details,
                    ''{'', ''''), ''}'', ''''), ''"'', ''''), '':'', '': ''), ''planForceDetails: '', ''''), '','', '', '')
            )
        FROM ' + @database_name_quoted + N'.sys.dm_db_tuning_recommendations AS tr
    ) AS plan_force_json
) AS plan_force_flat
WHERE EXISTS
      (
          SELECT
              1/0
          FROM #query_store_plan AS qsp
          WHERE plan_force_flat.regressed_plan_id = qsp.plan_id
          AND   qsp.database_id = @database_id
      )
OPTION(RECOMPILE/*sp_QuickieStore own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    INSERT
        #tuning_recommendations
    WITH
        (TABLOCK)
    (
        database_id,
        score,
        last_refresh,
        regressed_plan_id,
        recommended_plan_id
    )
    EXECUTE sys.sp_executesql
        @sql,
      N'@database_id integer',
        @database_id;

    IF @troubleshoot_performance = 1
    BEGIN
        SET STATISTICS XML OFF;

        EXECUTE sys.sp_executesql
            @troubleshoot_update,
          N'@current_table nvarchar(100)',
            @current_table;

        EXECUTE sys.sp_executesql
            @troubleshoot_info,
          N'@sql nvarchar(max),
            @current_table nvarchar(100)',
            @sql,
            @current_table;
    END;
END; /*End getting tuning recommendations*/

/*
This gets context info and settings
*/
SELECT
    @current_table = 'inserting #query_context_settings',
    @sql = @isolation_level;

IF @troubleshoot_performance = 1
BEGIN
    EXECUTE sys.sp_executesql
        @troubleshoot_insert,
      N'@current_table nvarchar(100)',
        @current_table;

    SET STATISTICS XML ON;
END;

SELECT
    @sql += N'
SELECT
    @database_id,
    context_settings_id,
    set_options,
    language_id,
    date_format,
    date_first,
    status,
    required_cursor_options,
    acceptable_cursor_options,
    merge_action_type,
    default_schema_id,
    is_replication_specific,
    is_contained
FROM ' + @database_name_quoted + N'.sys.query_context_settings AS qcs
WHERE EXISTS
      (
          SELECT
              1/0
          FROM #query_store_runtime_stats AS qsrs
          JOIN #query_store_plan AS qsp
            ON  qsrs.plan_id = qsp.plan_id
            AND qsrs.database_id = qsp.database_id
          JOIN #query_store_query AS qsq
            ON  qsp.query_id = qsq.query_id
            AND qsp.database_id = qsq.database_id
          WHERE qsq.context_settings_id = qcs.context_settings_id
      )
OPTION(RECOMPILE/*sp_QuickieStore own statement*/);' + @nc10;

INSERT
    #query_context_settings
WITH
    (TABLOCK)
(
    database_id,
    context_settings_id,
    set_options,
    language_id,
    date_format,
    date_first,
    status,
    required_cursor_options,
    acceptable_cursor_options,
    merge_action_type,
    default_schema_id,
    is_replication_specific,
    is_contained
)
EXECUTE sys.sp_executesql
    @sql,
  N'@database_id integer',
    @database_id;

IF @troubleshoot_performance = 1
BEGIN
    SET STATISTICS XML OFF;

    EXECUTE sys.sp_executesql
        @troubleshoot_update,
      N'@current_table nvarchar(100)',
        @current_table;

    EXECUTE sys.sp_executesql
        @troubleshoot_info,
      N'@sql nvarchar(max),
        @current_table nvarchar(100)',
        @sql,
        @current_table;
END; /*End getting context settings*/

/*
Update things to get the context settings for each query
*/
SELECT
    @current_table = 'updating context_settings in #query_store_runtime_stats';

UPDATE
    qsrs
SET
    qsrs.context_settings =
        SUBSTRING
        (
            CASE
                WHEN
                    CONVERT
                    (
                        integer,
                        qcs.set_options
                    ) & 1 = 1
                THEN ', ANSI_PADDING'
                ELSE ''
            END +
            CASE
                WHEN
                    CONVERT
                    (
                        integer,
                        qcs.set_options
                    ) & 8 = 8
                THEN ', CONCAT_NULL_YIELDS_NULL'
                ELSE ''
            END +
            CASE
                WHEN
                    CONVERT
                    (
                        integer,
                        qcs.set_options
                    ) & 16 = 16
                THEN ', ANSI_WARNINGS'
                ELSE ''
            END +
            CASE
                WHEN
                    CONVERT
                    (
                        integer,
                        qcs.set_options
                    ) & 32 = 32
                THEN ', ANSI_NULLS'
                ELSE ''
            END +
            CASE
                WHEN
                    CONVERT
                    (
                        integer,
                        qcs.set_options
                    ) & 64 = 64
                THEN ', QUOTED_IDENTIFIER'
                ELSE ''
            END +
            CASE
                WHEN
                    CONVERT
                    (
                        integer,
                        qcs.set_options
                    ) & 4096 = 4096
                THEN ', ARITH_ABORT'
                ELSE ''
            END +
            CASE
                WHEN
                    CONVERT
                    (
                        integer,
                        qcs.set_options
                    ) & 8192 = 8192
                THEN ', NUMERIC_ROUNDABORT'
                ELSE ''
            END,
            2,
            256
        )
FROM #query_store_runtime_stats AS qsrs
JOIN #query_store_plan AS qsp
  ON  qsrs.plan_id = qsp.plan_id
  AND qsrs.database_id = qsp.database_id
JOIN #query_store_query AS qsq
  ON  qsp.query_id = qsq.query_id
  AND qsp.database_id = qsq.database_id
JOIN #query_context_settings AS qcs
  ON  qsq.context_settings_id = qcs.context_settings_id
  AND qsq.database_id = qcs.database_id
OPTION(RECOMPILE/*sp_QuickieStore own statement*/);

IF @sql_2022_views = 1
BEGIN
    /*query_store_plan_feedback*/
    SELECT
        @current_table = 'inserting #query_store_plan_feedback',
        @sql = @isolation_level;

    IF @troubleshoot_performance = 1
    BEGIN
        EXECUTE sys.sp_executesql
            @troubleshoot_insert,
          N'@current_table nvarchar(100)',
            @current_table;

        SET STATISTICS XML ON;
    END;

    /*
    The hash join reads the in-memory part of the view once. Nested
    loops read it again for every feedback row, about 14 ms each.
    */
    SELECT
        @sql += N'
SELECT
    @database_id,
    qspf.plan_feedback_id,
    qspf.plan_id,
    qspf.feature_desc,
    qspf.feedback_data,
    qspf.state_desc,
    qspf.create_time,
    qspf.last_updated_time
FROM ' + @database_name_quoted + N'.sys.query_store_plan_feedback AS qspf
WHERE EXISTS
      (
          SELECT
              1/0
          FROM #query_store_plan AS qsp
          WHERE qspf.plan_id = qsp.plan_id
          AND   qsp.database_id = @database_id
      )
OPTION(RECOMPILE, HASH JOIN/*sp_QuickieStore own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    INSERT
        #query_store_plan_feedback
    WITH
        (TABLOCK)
    (
        database_id,
        plan_feedback_id,
        plan_id,
        feature_desc,
        feedback_data,
        state_desc,
        create_time,
        last_updated_time
    )
    EXECUTE sys.sp_executesql
        @sql,
      N'@database_id integer',
        @database_id;

    IF @troubleshoot_performance = 1
    BEGIN
        SET STATISTICS XML OFF;

        EXECUTE sys.sp_executesql
            @troubleshoot_update,
          N'@current_table nvarchar(100)',
            @current_table;

        EXECUTE sys.sp_executesql
            @troubleshoot_info,
          N'@sql nvarchar(max),
            @current_table nvarchar(100)',
            @sql,
            @current_table;
    END;

    /*query_store_query_variant*/
    SELECT
        @current_table = 'inserting #query_store_query_variant',
        @sql = @isolation_level;

    IF @troubleshoot_performance = 1
    BEGIN
        EXECUTE sys.sp_executesql
            @troubleshoot_insert,
          N'@current_table nvarchar(100)',
            @current_table;

        SET STATISTICS XML ON;
    END;

    SELECT
        @sql += N'
SELECT
    @database_id,
    qsqv.query_variant_query_id,
    qsqv.parent_query_id,
    qsqv.dispatcher_plan_id
FROM ' + @database_name_quoted + N'.sys.query_store_query_variant AS qsqv
WHERE EXISTS
      (
          SELECT
              1/0
          FROM #query_store_plan AS qsp
          WHERE qsqv.query_variant_query_id = qsp.query_id
          AND   qsp.database_id = @database_id
      )
OPTION(RECOMPILE/*sp_QuickieStore own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    INSERT
        #query_store_query_variant
    WITH
        (TABLOCK)
    (
        database_id,
        query_variant_query_id,
        parent_query_id,
        dispatcher_plan_id
    )
    EXECUTE sys.sp_executesql
        @sql,
      N'@database_id integer',
        @database_id;

    IF @troubleshoot_performance = 1
    BEGIN
        SET STATISTICS XML OFF;

        EXECUTE sys.sp_executesql
            @troubleshoot_update,
          N'@current_table nvarchar(100)',
            @current_table;

        EXECUTE sys.sp_executesql
            @troubleshoot_info,
          N'@sql nvarchar(max),
            @current_table nvarchar(100)',
            @sql,
            @current_table;
    END;

    /*query_store_query_hints*/
    SELECT
        @current_table = 'inserting #query_store_query_hints',
        @sql = @isolation_level;

    IF @troubleshoot_performance = 1
    BEGIN
        EXECUTE sys.sp_executesql
            @troubleshoot_insert,
          N'@current_table nvarchar(100)',
            @current_table;

        SET STATISTICS XML ON;
    END;

    SELECT
        @sql += N'
SELECT
    @database_id,
    qsqh.query_hint_id,
    qsqh.query_id,
    qsqh.query_hint_text,
    qsqh.last_query_hint_failure_reason_desc,
    qsqh.query_hint_failure_count,
    qsqh.source_desc
FROM ' + @database_name_quoted + N'.sys.query_store_query_hints AS qsqh
WHERE EXISTS
      (
          SELECT
              1/0
          FROM #query_store_plan AS qsp
          WHERE qsqh.query_id = qsp.query_id
          AND   qsp.database_id = @database_id
      )
OR    EXISTS
      (
          /* Hints on the parents of the variants in the results */
          SELECT
              1/0
          FROM #query_store_query_variant AS qsqv
          WHERE qsqv.parent_query_id = qsqh.query_id
          AND   qsqv.database_id = @database_id
      )
OPTION(RECOMPILE/*sp_QuickieStore own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    INSERT
        #query_store_query_hints
    WITH
        (TABLOCK)
    (
        database_id,
        query_hint_id,
        query_id,
        query_hint_text,
        last_query_hint_failure_reason_desc,
        query_hint_failure_count,
        source_desc
    )
    EXECUTE sys.sp_executesql
        @sql,
      N'@database_id integer',
        @database_id;

    IF @troubleshoot_performance = 1
    BEGIN
        SET STATISTICS XML OFF;

        EXECUTE sys.sp_executesql
            @troubleshoot_update,
          N'@current_table nvarchar(100)',
            @current_table;

        EXECUTE sys.sp_executesql
            @troubleshoot_info,
          N'@sql nvarchar(max),
            @current_table nvarchar(100)',
            @sql,
            @current_table;
    END;

    IF @ags_present = 1
    BEGIN
        /*query_store_plan_forcing_locations*/
        SELECT
            @current_table = 'inserting #query_store_plan_forcing_locations',
            @sql = @isolation_level;

        IF @troubleshoot_performance = 1
        BEGIN
            EXECUTE sys.sp_executesql
                @troubleshoot_insert,
              N'@current_table nvarchar(100)',
                @current_table;

            SET STATISTICS XML ON;
        END;

        SELECT
            @sql += N'
SELECT
    @database_id,
    qspfl.plan_forcing_location_id,
    qspfl.query_id,
    qspfl.plan_id,
    qspfl.replica_group_id
FROM ' + @database_name_quoted + N'.sys.query_store_plan_forcing_locations AS qspfl
WHERE EXISTS
      (
          SELECT
              1/0
          FROM #query_store_plan AS qsp
          WHERE qspfl.query_id = qsp.query_id
          AND   qspfl.plan_id = qsp.plan_id
          AND   qsp.database_id = @database_id
      )
OPTION(RECOMPILE/*sp_QuickieStore own statement*/);' + @nc10;

        IF @debug = 1
        BEGIN
            PRINT LEN(@sql);
            PRINT @sql;
        END;

        INSERT
            #query_store_plan_forcing_locations
        WITH
            (TABLOCK)
        (
            database_id,
            plan_forcing_location_id,
            query_id,
            plan_id,
            replica_group_id
        )
        EXECUTE sys.sp_executesql
            @sql,
          N'@database_id integer',
            @database_id;

        IF @troubleshoot_performance = 1
        BEGIN
            SET STATISTICS XML OFF;

            EXECUTE sys.sp_executesql
                @troubleshoot_update,
              N'@current_table nvarchar(100)',
                @current_table;

            EXECUTE sys.sp_executesql
                @troubleshoot_info,
              N'@sql nvarchar(max),
                @current_table nvarchar(100)',
                @sql,
                @current_table;
        END;

        /*query_store_replicas*/
        SELECT
            @current_table = 'inserting #query_store_replicas',
            @sql = @isolation_level;

        IF @troubleshoot_performance = 1
        BEGIN
            EXECUTE sys.sp_executesql
                @troubleshoot_insert,
              N'@current_table nvarchar(100)',
                @current_table;

            SET STATISTICS XML ON;
        END;

        SELECT
            @sql += N'
SELECT
    @database_id,
    qsr.replica_group_id,
    qsr.role_type,
    qsr.replica_name
FROM ' + @database_name_quoted + N'.sys.query_store_replicas AS qsr
WHERE EXISTS
      (
          SELECT
              1/0
          FROM #query_store_plan_forcing_locations AS qspfl
          WHERE qspfl.replica_group_id = qsr.replica_group_id
          AND   qspfl.database_id = @database_id
      )
OPTION(RECOMPILE/*sp_QuickieStore own statement*/);' + @nc10;

        IF @debug = 1
        BEGIN
            PRINT LEN(@sql);
            PRINT @sql;
        END;

        INSERT
            #query_store_replicas
        WITH
            (TABLOCK)
        (
            database_id,
            replica_group_id,
            role_type,
            replica_name
        )
        EXECUTE sys.sp_executesql
            @sql,
          N'@database_id integer',
            @database_id;

        IF @troubleshoot_performance = 1
        BEGIN
            SET STATISTICS XML OFF;

            EXECUTE sys.sp_executesql
                @troubleshoot_update,
              N'@current_table nvarchar(100)',
                @current_table;

            EXECUTE sys.sp_executesql
                @troubleshoot_info,
              N'@sql nvarchar(max),
                @current_table nvarchar(100)',
                @sql,
                @current_table;
        END;
    END; /*End AG queries*/

    /*database_automatic_tuning_configurations*/
    SELECT
        @current_table = 'inserting #database_automatic_tuning_configurations',
        @sql = @isolation_level;

    IF @troubleshoot_performance = 1
    BEGIN
        EXECUTE sys.sp_executesql
            @troubleshoot_insert,
          N'@current_table nvarchar(100)',
            @current_table;

        SET STATISTICS XML ON;
    END;

    SELECT
        @sql += N'
SELECT
    @database_id,
    datc.[option],
    datc.option_value,
    datc.[type],
    type_value =
        CONVERT
        (
            nvarchar(120),
            datc.type_value
        ),
    datc.details,
    datc.[state]
FROM ' + @database_name_quoted + N'.sys.database_automatic_tuning_configurations AS datc
WHERE EXISTS
      (
          SELECT
              1/0
          FROM #query_store_plan AS qsp
          WHERE TRY_CAST(datc.type_value AS bigint) = qsp.query_id
          AND   qsp.database_id = @database_id
      )
OPTION(RECOMPILE/*sp_QuickieStore own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    INSERT
        #database_automatic_tuning_configurations
    WITH
        (TABLOCK)
    (
        database_id,
        [option],
        option_value,
        [type],
        type_value,
        details,
        [state]
    )
    EXECUTE sys.sp_executesql
        @sql,
      N'@database_id integer',
        @database_id;

    IF @troubleshoot_performance = 1
    BEGIN
        SET STATISTICS XML OFF;

        EXECUTE sys.sp_executesql
            @troubleshoot_update,
          N'@current_table nvarchar(100)',
            @current_table;

        EXECUTE sys.sp_executesql
            @troubleshoot_info,
          N'@sql nvarchar(max),
            @current_table nvarchar(100)',
            @sql,
            @current_table;
    END;
END; /*End SQL 2022 views*/

FETCH NEXT
FROM @database_cursor
INTO @database_name;
END;

/*
This is where we start returning results
*/
IF EXISTS
   (
      SELECT
          1/0
      FROM #query_store_runtime_stats AS qsrs
   )
BEGIN
    SELECT
        @sql = @isolation_level,
        @current_table = 'selecting final results';

    /* Force raw numeric output when logging to tables */
    IF @log_to_table = 1
    BEGIN
        SELECT
            @format_output = 0,
            @fo = 0;
    END;

    /* Build column list for INSERT when logging */
    IF @log_to_table = 1
    BEGIN
        /* Build list of @ColumnDefinitions column names (excluding n) */
        SELECT
            @insert_column_list =
            (
                SELECT
                    N', ' + cd.column_name
                FROM @ColumnDefinitions AS cd
                WHERE (@expert_mode = 1 OR cd.expert_only = 0)
                AND
                (
                    cd.is_conditional = 0
                    OR
                    (
                       cd.is_conditional = 1
                       AND cd.condition_param IS NOT NULL
                       AND CASE
                               WHEN cd.condition_param = N'sql_2022_views'
                               THEN @sql_2022_views
                               WHEN cd.condition_param = N'new'
                               THEN @new
                               WHEN cd.condition_param = N'regression_mode'
                               THEN @regression_mode
                               WHEN cd.condition_param = N'include_query_hash_totals'
                               THEN @include_query_hash_totals
                               WHEN cd.condition_param = N'new_with_hash_totals'
                               THEN CASE
                                        WHEN @new = 1
                                        AND  @include_query_hash_totals = 1
                                        THEN 1
                                        ELSE 0
                                    END
                               ELSE 0
                           END = cd.condition_value
                    )
                )
                AND cd.column_id <> 2000 /* exclude n */
                ORDER BY
                    cd.column_id
                FOR XML
                    PATH(''),
                    TYPE
            ).value('.', 'nvarchar(max)');

        /* Build full column list: prefix columns + dynamic columns */
        SET @insert_column_list =
            N'source, database_name, query_id, plan_id, all_plan_ids, ' +
            N'query_plan_hash, query_hash, statement_sql_handle, ' +
            N'execution_type_desc, object_name, query_sql_text, query_plan, compatibility_level' +
            @insert_column_list;
    END;

    SELECT
        @sql +=
        CONVERT
        (
            nvarchar(max),
        CASE
            WHEN @log_to_table = 1
            THEN N'
INSERT INTO ' + @log_table_runtime_stats + N' (' + @insert_column_list + N')
SELECT
    x.' + REPLACE(@insert_column_list, N', ', N', x.') + N'
FROM
('
            ELSE N'
SELECT
    x.*
FROM
('
        END + N'
    SELECT
        source = ''runtime_stats'',
        database_name = DB_NAME(qsrs.database_id),
        qsp.query_id,
        qsrs.plan_id,
        qsp.all_plan_ids,' +
        CASE
            WHEN @log_to_table = 1
            OR   @include_plan_hashes IS NOT NULL
            OR   @ignore_plan_hashes IS NOT NULL
            OR   @sort_order = 'plan count by hashes'
            OR   @expert_mode = 1
            THEN N'
        qsp.query_plan_hash,'
            ELSE N''
        END +
        CASE
            WHEN @log_to_table = 1
            OR   @include_query_hashes IS NOT NULL
            OR   @ignore_query_hashes IS NOT NULL
            OR   @sort_order = 'plan count by hashes'
            OR   @include_query_hash_totals = 1
            THEN N'
        qsq.query_hash,'
            ELSE N''
        END +
        CASE
            WHEN @log_to_table = 1
            OR   @include_sql_handles IS NOT NULL
            OR   @ignore_sql_handles IS NOT NULL
            THEN N'
        qsqt.statement_sql_handle,'
            ELSE N''
        END + N'
        qsrs.execution_type_desc,
        qsq.object_name,
        qsqt.query_sql_text,
        query_plan =
             CASE
                 WHEN qpx.query_plan_xml IS NOT NULL
                 THEN qpx.query_plan_xml
                 WHEN qpx.query_plan_xml IS NULL
                 THEN
                     (
                         SELECT
                             [processing-instruction(query_plan)] =
                                 N''-- '' + NCHAR(13) + NCHAR(10) +
                                 N''-- This is a huge query plan.'' + NCHAR(13) + NCHAR(10) +
                                 N''-- Remove the headers and footers, save it as a .sqlplan file, and re-open it.'' + NCHAR(13) + NCHAR(10) +
                                 NCHAR(13) + NCHAR(10) +
                                 REPLACE(qsp.query_plan, N''<RelOp'', NCHAR(13) + NCHAR(10) + N''<RelOp'') +
                                 NCHAR(13) + NCHAR(10) COLLATE Latin1_General_Bin2
                         FOR XML
                             PATH(N''''),
                             TYPE
                     )
             END,
        qsp.compatibility_level,
'
        );

    /* Build column list according to mode (expert vs. non-expert) and format_output */
    SELECT
        @column_sql =
        (
            SELECT
                CASE
                    /* Non-formatted columns */
                    WHEN @format_output = 0
                    THEN
                            N'
                        ' +
                        cd.column_name +
                        N' = ' +
                        cd.column_source +
                        N','
                        /* Formatted columns with FORMAT function */
                        ELSE
                            N'
                        ' +
                        cd.column_name +
                        N' = ' +
                        CASE
                            WHEN cd.format_pattern IS NOT NULL
                            THEN N'FORMAT(' +
                                 cd.column_source +
                                 N', ''' +
                                 cd.format_pattern +
                                 N''')'
                            ELSE cd.column_source
                        END +
                        N','
                END
            FROM @ColumnDefinitions AS cd
            WHERE (@expert_mode = 1 OR cd.expert_only = 0) /* Only include expert columns in expert mode */
            AND
            (
                cd.is_conditional = 0  /* Either non-conditional columns */
                OR /* Or conditional columns where the condition is met */
                (
                   cd.is_conditional = 1
                   AND cd.condition_param IS NOT NULL
                   AND CASE
                           WHEN cd.condition_param = N'sql_2022_views'
                           THEN @sql_2022_views
                           WHEN cd.condition_param = N'new'
                           THEN @new
                           WHEN cd.condition_param = N'regression_mode'
                           THEN @regression_mode
                           WHEN cd.condition_param = N'include_query_hash_totals'
                           THEN @include_query_hash_totals
                           WHEN cd.condition_param = N'new_with_hash_totals'
                           THEN CASE
                                    WHEN @new = 1
                                    AND  @include_query_hash_totals = 1
                                    THEN 1
                                    ELSE 0
                                END
                           ELSE 0
                       END = cd.condition_value
                )
            )
            ORDER BY
                cd.column_id
            FOR
                XML
                PATH(''),
                TYPE
        ).value('.', 'nvarchar(max)');

    /* Remove the trailing comma */
    IF LEN(@column_sql) > 0
    BEGIN
        SET @column_sql =
            LEFT
            (
                @column_sql,
                LEN(@column_sql) - 1
            );
    END;

    /* Append the column SQL to the main SQL */
    SELECT
        @sql += @column_sql;

    /*
    Add on the from and stuff
    */
    SELECT
        @sql +=
    CONVERT
    (
        nvarchar(max),
        N'
    FROM #query_store_runtime_stats AS qsrs'
    );

    /*
    Bolt on any sort-helping tables.
    */
    IF @regression_mode = 1
    BEGIN
        SELECT
            @sql += N'
        JOIN #regression_changes AS regression
          ON  qsrs.plan_id = regression.plan_id
          AND qsrs.database_id = regression.database_id';
    END;

    IF @sort_order = 'plan count by hashes'
    BEGIN
        SELECT
            @sql += N'
        JOIN #plan_ids_with_query_hashes AS hashes
          ON  qsrs.plan_id = hashes.plan_id
          AND qsrs.database_id = hashes.database_id';
    END;

    IF @sort_order_is_a_wait = 1
    BEGIN
        SELECT
            @sql +=
                CASE
                    WHEN @regression_mode = 1
                    THEN N'
        LEFT JOIN #plan_ids_with_total_waits AS waits'
                    ELSE N'
        JOIN #plan_ids_with_total_waits AS waits'
                END + N'
          ON  qsrs.plan_id = waits.plan_id
          AND qsrs.database_id = waits.database_id';

        IF @regression_mode = 1
        BEGIN
            SELECT
                @sql += N'
        AND qsrs.from_regression_baseline = waits.from_regression_baseline';
        END;
    END;

/*Get more stuff, like query plans and query text*/
SELECT
    @sql +=
    CONVERT
    (
        nvarchar(max),
        N'
    CROSS APPLY
    (
        SELECT
            x.*
        FROM
        (
            SELECT
                qsp.*,
                pn =
                    ROW_NUMBER() OVER
                    (
                        PARTITION BY
                            qsp.query_plan_hash
                        ORDER BY
                            qsp.last_execution_time DESC
                    )
            FROM #query_store_plan AS qsp
            WHERE qsp.plan_id = qsrs.plan_id
            AND   qsp.database_id = qsrs.database_id
        ) AS x
        WHERE x.pn = 1
    ) AS qsp
    CROSS APPLY
    (
        /* One xml conversion per plan; the query_plan CASE reuses it, not a TRY_CAST in each branch */
        SELECT
            query_plan_xml =
                TRY_CAST(qsp.query_plan AS xml)
    ) AS qpx
    CROSS APPLY
    (
        SELECT TOP (1)
            qsqt.*
        FROM #query_store_query AS qsq
        JOIN #query_store_query_text AS qsqt
          ON  qsqt.query_text_id = qsq.query_text_id
          AND qsqt.database_id = qsq.database_id
        WHERE qsq.query_id = qsp.query_id
        AND   qsq.database_id = qsp.database_id
        ORDER BY
            qsq.last_execution_time DESC
    ) AS qsqt
    CROSS APPLY
    (
        SELECT TOP (1)
            qsq.*
        FROM #query_store_query AS qsq
        WHERE qsq.query_id = qsp.query_id
        AND   qsq.database_id = qsp.database_id
        ORDER BY
            qsq.last_execution_time DESC
    ) AS qsq'
    );

    /*
    Get wait stats and tuning recommendations if we can
    */
    IF
    (
        @new = 1
    )
    BEGIN
        SELECT
            @sql +=
        CONVERT
        (
            nvarchar(max),
            N'
    CROSS APPLY
    (
        SELECT TOP (1)
            top_waits =
                STUFF
                (
                    (
                       SELECT TOP (5)
                            '', '' +
                            qsws.wait_category_desc +
                            '' ('' + ' +
                            CASE
                                @format_output
                                WHEN 0
                                THEN N'
                            CONVERT
                            (
                                varchar(20),
                                SUM(qsws.total_query_wait_time_ms)
                            ) + '
                                 ELSE N'
                            FORMAT
                            (
                                SUM(qsws.total_query_wait_time_ms),
                                ''N0''
                            ) + '
                            END + N' '' ms)''
                       FROM #query_store_wait_stats AS qsws
                       WHERE qsws.plan_id = qsrs.plan_id
                       AND   qsws.database_id = qsrs.database_id' +
                            CASE
                                WHEN @regression_mode = 1
                                THEN N'
                       AND   qsws.from_regression_baseline = qsrs.from_regression_baseline'
                                ELSE N''
                            END + N'
                       GROUP BY
                           qsws.wait_category_desc
                       ORDER BY
                           SUM(qsws.total_query_wait_time_ms) DESC,
                           qsws.wait_category_desc
                       FOR XML
                           PATH(''''),
                           TYPE
                    ).value(''./text()[1]'', ''varchar(max)''),
                    1,
                    2,
                    ''''
                )
    ) AS w'
    );
    END; /*End wait stats query*/

    /*
    Get tuning recommendations if we can
    */
    IF
    (
        @new = 1
    AND @expert_mode = 1
    )
    BEGIN
        SELECT
            @sql +=
        CONVERT
        (
            nvarchar(max),
            N'
    OUTER APPLY
    (
        SELECT TOP (1)
            plan_force_recommendation_status =
                N''Considered regressed from plan_id '' +
                CONVERT(nvarchar(20), qstr.recommended_plan_id) +
                N''. That plan may not be the best plan, but it is scored '' +
                CONVERT(nvarchar(20), qstr.score) +
                N'' out of 100 for being better than this plan.''
        FROM #tuning_recommendations AS qstr
        WHERE qstr.regressed_plan_id = qsrs.plan_id
        AND   qstr.database_id = qsrs.database_id
        ORDER BY
            qstr.last_refresh DESC
    ) AS tr'
        );
    END; /*End tuning recommendations query*/

    /*Strap on the query hash totals table*/
    IF @include_query_hash_totals = 1
    BEGIN
        SELECT
            @sql += N'
    JOIN #query_hash_totals AS qht
      ON  qsq.query_hash = qht.query_hash
      AND qsq.database_id = qht.database_id' +
            CASE
                WHEN @regression_mode = 1
                THEN N'
      AND qsrs.from_regression_baseline = qht.from_regression_baseline'
                ELSE N''
            END;
    END;

    SELECT
        @sql +=
    CONVERT
    (
        nvarchar(max),
        N'
) AS x
/*
The columns of x are formatted when @format_output = 1, and then they do not
sort by their value. sv has the value itself, once per database and plan.
*/
LEFT JOIN
(
    SELECT
        s.database_id,
        s.plan_id,
        sort_value =
            ' +
    CASE
        /* The lowest float stands in for NULL, so that MAX sees no NULL */
        WHEN @regression_mode = 1
        THEN N'NULLIF(MAX(ISNULL(s.change_since_regression_time_period, -1.79E+308)), -1.79E+308)'
        ELSE N'MAX(' +
    CASE
        WHEN @sort_order = 'plan count by hashes'
        THEN N's.plan_hash_count_for_query_hash'
        WHEN @sort_order_is_a_wait = 1
        THEN N's.total_query_wait_time_ms'
        ELSE
            N's.' +
            CASE @sort_order
                 WHEN 'cpu' THEN N'avg_cpu_time_ms'
                 WHEN 'logical reads' THEN N'avg_logical_io_reads_mb'
                 WHEN 'physical reads' THEN N'avg_physical_io_reads_mb'
                 WHEN 'writes' THEN N'avg_logical_io_writes_mb'
                 WHEN 'duration' THEN N'avg_duration_ms'
                 WHEN 'memory' THEN N'avg_query_max_used_memory_mb'
                 WHEN 'log' THEN N'avg_log_bytes_used_mb'
                 WHEN 'tempdb' THEN N'avg_tempdb_space_used_mb'
                 WHEN 'executions' THEN N'count_executions'
                 WHEN 'recent' THEN N'last_execution_time'
                 WHEN 'rows' THEN N'avg_rowcount'
                 WHEN 'total cpu' THEN N'total_cpu_time_ms'
                 WHEN 'total logical reads' THEN N'total_logical_io_reads_mb'
                 WHEN 'total physical reads' THEN N'total_physical_io_reads_mb'
                 WHEN 'total writes' THEN N'total_logical_io_writes_mb'
                 WHEN 'total duration' THEN N'total_duration_ms'
                 WHEN 'total memory' THEN N'total_query_max_used_memory_mb'
                 WHEN 'total log' THEN N'total_log_bytes_used_mb'
                 WHEN 'total tempdb' THEN N'total_tempdb_space_used_mb'
                 WHEN 'total rows' THEN N'total_rowcount'
                 ELSE N'avg_cpu_time_ms'
            END
    END + N')'
    END +
    CASE
        WHEN @regression_mode = 1
        THEN N',
        from_zero_value =
            NULLIF(MAX(CASE WHEN s.change_since_regression_time_period IS NULL THEN ISNULL(s.current_metric_average, -1.79E+308) ELSE -1.79E+308 END), -1.79E+308)'
        ELSE N''
    END + N'
    FROM ' +
    CASE
        WHEN @regression_mode = 1
        THEN N'#regression_changes'
        WHEN @sort_order = 'plan count by hashes'
        THEN N'#plan_ids_with_query_hashes'
        WHEN @sort_order_is_a_wait = 1
        THEN N'#plan_ids_with_total_waits'
        ELSE N'#query_store_runtime_stats'
    END + N' AS s
    GROUP BY
        s.database_id,
        s.plan_id
) AS sv
  ON  sv.plan_id = x.plan_id
  AND sv.database_id = DB_ID(x.database_name)
' + CASE WHEN @regression_mode = 1 THEN N'' ELSE N'WHERE x.n = 1 ' END
+ N'
ORDER BY
    ' +
    CASE
        WHEN @regression_mode = 1
        AND  @regression_direction IN ('improved', 'better')
        /* A NULL change is a change from 0: last here, first for regressed, largest first */
        THEN N'CASE WHEN sv.sort_value IS NULL THEN 1 ELSE 0 END,
    sv.sort_value ASC,
    sv.from_zero_value DESC,
    x.query_hash_from_regression_checking,
    x.from_regression_baseline_time_period'
        WHEN @regression_mode = 1
        AND  @regression_direction IN ('regressed', 'worse')
        THEN N'CASE WHEN sv.sort_value IS NULL THEN 0 ELSE 1 END,
    sv.sort_value DESC,
    sv.from_zero_value DESC,
    x.query_hash_from_regression_checking,
    x.from_regression_baseline_time_period'
        WHEN @regression_mode = 1
        AND  @regression_direction IN ('magnitude', 'absolute')
        THEN N'ABS(sv.sort_value) DESC,
    x.query_hash_from_regression_checking,
    x.from_regression_baseline_time_period'
        WHEN @sort_order = 'plan count by hashes'
        THEN N'sv.sort_value DESC,
    x.query_hash_from_hash_counting'
        ELSE N'sv.sort_value'
    END
             /* database_name and plan_id break ties, so a rerun returns the same order */
             + N' DESC,
    x.database_name,
    x.plan_id
OPTION(RECOMPILE/*sp_QuickieStore own statement*/);' + @nc10
    );

    IF @debug = 1
    BEGIN
        /*
        PRINT truncates at 4000 chars for nvarchar/8000 for varchar, so
        long @sql needs to be chunked. SUBSTRING's third argument is
        length, not end-position — the previous calls had 4001/8000,
        8001/12000, 12001/16000 which tiled *lengths* against *starts*
        and produced massively overlapping windows (each chunk dumped
        8k/12k/16k chars from its start, not the intended 4k). The
        first chunk also started at 0, which SUBSTRING treats as "one
        before position 1" — only 3,999 chars came out. Fixed both.
        */
        PRINT LEN(@sql);
        PRINT SUBSTRING(@sql,     1, 4000);
        PRINT SUBSTRING(@sql,  4001, 4000);
        PRINT SUBSTRING(@sql,  8001, 4000);
        PRINT SUBSTRING(@sql, 12001, 4000);
    END;

    EXECUTE sys.sp_executesql
        @sql,
      N'@utc_offset_string nvarchar(6),
        @timezone sysname',
        @utc_offset_string,
        @timezone;

END; /*End runtime stats main query*/
ELSE
BEGIN
    IF @log_to_table = 0
    BEGIN
        SELECT
            result =
                '#query_store_runtime_stats is empty';
    END;
END;

/*
Return special things: plan feedback, query hints, query variants, query text, wait stats, and query store options
This section handles all expert mode and special output formats
Format numeric values based on @format_output
*/
IF
(
    @expert_mode = 1
  OR @log_to_table = 1 /* logging must populate every secondary table regardless of expert mode; each section's display and empty-message paths below are guarded by @log_to_table = 0, so opening these gates during a logging run emits no result sets */
  OR
  (
       @only_queries_with_hints = 1
    OR @only_queries_with_feedback = 1
    OR @only_queries_with_variants = 1
  )
)
BEGIN
    /*
    SQL 2022+ features: plan feedback, query hints, and query variants
    */
    IF @sql_2022_views = 1
    BEGIN
        /*
        Handle query_store_plan_feedback
        */
        IF @expert_mode = 1
        OR @only_queries_with_feedback = 1
        OR @log_to_table = 1
        BEGIN
            IF EXISTS
               (
                   SELECT
                       1/0
                   FROM #query_store_plan_feedback AS qspf
               )
            BEGIN
                SELECT
                    @current_table = 'selecting plan feedback';

                /*
                Use dynamic SQL to handle formatting differences based on @format_output
                */
                SELECT
                    @sql = @isolation_level;

                SELECT
                    @sql += N'
                SELECT
                    database_name =
                        DB_NAME(qspf.database_id),
                    qspf.plan_feedback_id,
                    qspf.plan_id,
                    qspf.feature_desc,
                    qspf.feedback_data,
                    qspf.state_desc,
                    create_time =
                        CASE
                            WHEN @timezone IS NULL
                            THEN
                                SWITCHOFFSET
                                (
                                    qspf.create_time,
                                    @utc_offset_string
                                )
                            WHEN @timezone IS NOT NULL
                            THEN qspf.create_time AT TIME ZONE @timezone
                        END,
                    create_time_utc =
                        qspf.create_time,
                    last_updated_time =
                        CASE
                            WHEN @timezone IS NULL
                            THEN
                                SWITCHOFFSET
                                (
                                    qspf.last_updated_time,
                                    @utc_offset_string
                                )
                            WHEN @timezone IS NOT NULL
                            THEN qspf.last_updated_time AT TIME ZONE @timezone
                        END,
                    last_updated_time_utc =
                        qspf.last_updated_time
                FROM #query_store_plan_feedback AS qspf
                ORDER BY
                    qspf.plan_id,
                    qspf.plan_feedback_id,
                    qspf.database_id
                OPTION(RECOMPILE/*sp_QuickieStore own statement*/);' + @nc10;

                IF @debug = 1
                BEGIN
                    PRINT LEN(@sql);
                    PRINT @sql;
                END;

                IF @log_to_table = 1
                BEGIN
                    SET @insert_sql =
                        @isolation_level +
                        N'INSERT INTO ' + @log_table_plan_feedback +
                        N' (database_name, plan_feedback_id, plan_id, feature_desc, feedback_data, state_desc, create_time, create_time_utc, last_updated_time, last_updated_time_utc) ' +
                        STUFF(@sql, 1, LEN(@isolation_level), N'');

                    IF @debug = 1
                    BEGIN
                        PRINT @insert_sql;
                    END;

                    EXECUTE sys.sp_executesql
                        @insert_sql,
                      N'@timezone sysname, @utc_offset_string nvarchar(6)',
                        @timezone, @utc_offset_string;
                END;

                IF @log_to_table = 0
                BEGIN
                    EXECUTE sys.sp_executesql
                        @sql,
                      N'@timezone sysname, @utc_offset_string nvarchar(6)',
                        @timezone, @utc_offset_string;
                END;
            END;
            ELSE IF @only_queries_with_feedback = 1
            AND @log_to_table = 0
            BEGIN
                SELECT
                    result = '#query_store_plan_feedback is empty';
            END;
        END; /*@only_queries_with_feedback*/

        IF @expert_mode = 1
        OR @only_queries_with_hints = 1
        OR @log_to_table = 1
        BEGIN
            IF EXISTS
               (
                   SELECT
                       1/0
                   FROM #query_store_query_hints AS qsqh
               )
            BEGIN
                SELECT
                    @current_table = 'selecting query hints';

                /*
                Use dynamic SQL to handle formatting differences based on @format_output
                */
                SELECT
                    @sql = @isolation_level;

                SELECT
                    @sql += N'
                SELECT
                    database_name =
                        DB_NAME(qsqh.database_id),
                    qsqh.query_hint_id,
                    qsqh.query_id,
                    qsqh.query_hint_text,
                    remove_hint =
                        ''EXECUTE '' + QUOTENAME(DB_NAME(qsqh.database_id)) + ''.sys.sp_query_store_clear_hints @query_id = '' + CONVERT(nvarchar(20), qsqh.query_id) + '';'',
                    qsqh.last_query_hint_failure_reason_desc,
                    query_hint_failure_count = ' +
                    CASE
                        WHEN @format_output = 1
                        THEN N'FORMAT(qsqh.query_hint_failure_count, ''N0'')'
                        ELSE N'qsqh.query_hint_failure_count'
                    END + N',
                    qsqh.source_desc
                FROM #query_store_query_hints AS qsqh
                ORDER BY
                    qsqh.query_id,
                    qsqh.query_hint_id,
                    qsqh.database_id
                OPTION(RECOMPILE/*sp_QuickieStore own statement*/);' + @nc10;

                IF @debug = 1
                BEGIN
                    PRINT LEN(@sql);
                    PRINT @sql;
                END;

                IF @log_to_table = 1
                BEGIN
                    SET @insert_sql =
                        @isolation_level +
                        N'INSERT INTO ' + @log_table_query_hints +
                        N' (database_name, query_hint_id, query_id, query_hint_text, remove_hint, last_query_hint_failure_reason_desc, query_hint_failure_count, source_desc) ' +
                        STUFF(@sql, 1, LEN(@isolation_level), N'');

                    IF @debug = 1
                    BEGIN
                        PRINT @insert_sql;
                    END;

                    EXECUTE sys.sp_executesql
                        @insert_sql;
                END;

                IF @log_to_table = 0
                BEGIN
                    EXECUTE sys.sp_executesql
                        @sql;
                END;
            END;
            ELSE IF @only_queries_with_hints = 1
            AND @log_to_table = 0
            BEGIN
                SELECT
                    result = '#query_store_query_hints is empty';
            END;
        END; /*@only_queries_with_hints*/

        IF @expert_mode = 1
        OR @only_queries_with_variants = 1
        OR @log_to_table = 1
        BEGIN
            IF EXISTS
               (
                   SELECT
                       1/0
                   FROM #query_store_query_variant AS qsqv
               )
            BEGIN
                SELECT
                    @current_table = 'selecting query variants';

                /*
                Use dynamic SQL to handle formatting differences based on @format_output
                */
                SELECT
                    @sql = @isolation_level;

                SELECT
                    @sql += N'
                SELECT
                    database_name =
                        DB_NAME(qsqv.database_id),
                    qsqv.query_variant_query_id,
                    qsqv.parent_query_id,
                    qsqv.dispatcher_plan_id
                FROM #query_store_query_variant AS qsqv
                ORDER BY
                    qsqv.parent_query_id,
                    qsqv.query_variant_query_id,
                    qsqv.database_id
                OPTION(RECOMPILE/*sp_QuickieStore own statement*/);' + @nc10;

                IF @debug = 1
                BEGIN
                    PRINT LEN(@sql);
                    PRINT @sql;
                END;

                IF @log_to_table = 1
                BEGIN
                    SET @insert_sql =
                        @isolation_level +
                        N'INSERT INTO ' + @log_table_query_variants +
                        N' (database_name, query_variant_query_id, parent_query_id, dispatcher_plan_id) ' +
                        STUFF(@sql, 1, LEN(@isolation_level), N'');

                    IF @debug = 1
                    BEGIN
                        PRINT @insert_sql;
                    END;

                    EXECUTE sys.sp_executesql
                        @insert_sql;
                END;

                IF @log_to_table = 0
                BEGIN
                    EXECUTE sys.sp_executesql
                        @sql;
                END;
            END;
            ELSE IF @only_queries_with_variants = 1
            AND @log_to_table = 0
            BEGIN
                SELECT
                    result = '#query_store_query_variant is empty';
            END;
        END; /*@only_queries_with_variants*/

        IF
        (
            @sql_2022_views = 1
        AND @ags_present = 1
        )
        BEGIN
            IF  @expert_mode = 1
            AND @log_to_table = 0
            BEGIN
                IF EXISTS
                (
                    SELECT
                        1/0
                    FROM #query_store_replicas AS qsr
                    JOIN #query_store_plan_forcing_locations AS qspfl
                      ON  qsr.replica_group_id = qspfl.replica_group_id
                      AND qsr.database_id = qspfl.database_id
                )
                BEGIN
                    SELECT
                        @current_table = 'selecting #query_store_replicas and #query_store_plan_forcing_locations';

                    SELECT
                        database_name =
                            DB_NAME(qsr.database_id),
                        qsr.replica_group_id,
                        qsr.role_type,
                        qsr.replica_name,
                        qspfl.plan_forcing_location_id,
                        qspfl.query_id,
                        qspfl.plan_id,
                        qspfl.replica_group_id
                    FROM #query_store_replicas AS qsr
                    JOIN #query_store_plan_forcing_locations AS qspfl
                      ON  qsr.replica_group_id = qspfl.replica_group_id
                      AND qsr.database_id = qspfl.database_id
                    ORDER BY
                        qsr.replica_group_id
                    OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
                END;
                ELSE
                BEGIN
                    SELECT
                        result = 'Availability Group information is empty';
                END;
            END;
        END; /*@ags_present*/

        IF  @expert_mode = 1
        AND @log_to_table = 0
        BEGIN
            IF EXISTS
               (
                   SELECT
                       1/0
                   FROM #database_automatic_tuning_configurations AS datc
               )
            BEGIN
                SELECT
                    @current_table = 'selecting #database_automatic_tuning_configurations';

                SELECT
                    database_name =
                        DB_NAME(datc.database_id),
                    datc.[option],
                    datc.option_value,
                    datc.[type],
                    datc.type_value,
                    datc.details,
                    datc.[state]
                FROM #database_automatic_tuning_configurations AS datc
                ORDER BY
                    datc.[option]
                OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
            END;
        END;
    END; /*End 2022 views*/

    IF @expert_mode = 1
    OR @log_to_table = 1
    BEGIN
        IF EXISTS
           (
              SELECT
                  1/0
              FROM #query_store_query AS qsq
           )
        BEGIN
            SELECT
                @current_table = 'selecting compilation stats';

            /*
            Use dynamic SQL to handle formatting differences based on @format_output
            */
            SELECT
                @sql = @isolation_level;

            SELECT
                @sql += N'
            SELECT
                ' +
            CASE
                WHEN @log_to_table = 1
                THEN N'x.source, x.database_name, x.query_id, x.object_name, x.query_text_id,' +
                     N' x.query_parameterization_type_desc,' +
                     N' x.initial_compile_start_time, x.initial_compile_start_time_utc,' +
                     N' x.last_compile_start_time, x.last_compile_start_time_utc,' +
                     N' x.last_execution_time, x.last_execution_time_utc,' +
                     N' x.count_compiles, x.avg_compile_duration_ms, x.total_compile_duration_ms, x.last_compile_duration_ms,' +
                     N' x.avg_bind_duration_ms, x.total_bind_duration_ms, x.last_bind_duration_ms,' +
                     N' x.avg_bind_cpu_time_ms, x.total_bind_cpu_time_ms, x.last_bind_cpu_time_ms,' +
                     N' x.avg_optimize_duration_ms, x.total_optimize_duration_ms, x.last_optimize_duration_ms,' +
                     N' x.avg_optimize_cpu_time_ms, x.total_optimize_cpu_time_ms, x.last_optimize_cpu_time_ms,' +
                     N' x.avg_compile_memory_mb, x.total_compile_memory_mb, x.last_compile_memory_mb, x.max_compile_memory_mb,' +
                     N' x.query_hash, x.batch_sql_handle, x.statement_sql_handle,' +
                     N' x.last_compile_batch_sql_handle, x.last_compile_batch_offset_start, x.last_compile_batch_offset_end'
                ELSE N'x.*'
            END + N'
            FROM
            (
                SELECT
                    source =
                        ''compilation_stats'',
                    database_name =
                        DB_NAME(qsq.database_id),
                    qsq.query_id,
                    qsq.object_name,
                    qsq.query_text_id,
                    qsq.query_parameterization_type_desc,
                    initial_compile_start_time =
                        CASE
                            WHEN @timezone IS NULL
                            THEN
                                SWITCHOFFSET
                                (
                                    qsq.initial_compile_start_time,
                                    @utc_offset_string
                                )
                            WHEN @timezone IS NOT NULL
                            THEN qsq.initial_compile_start_time AT TIME ZONE @timezone
                        END,
                    initial_compile_start_time_utc =
                        qsq.initial_compile_start_time,
                    last_compile_start_time =
                        CASE
                            WHEN @timezone IS NULL
                            THEN
                                SWITCHOFFSET
                                (
                                    qsq.last_compile_start_time,
                                    @utc_offset_string
                                )
                            WHEN @timezone IS NOT NULL
                            THEN qsq.last_compile_start_time AT TIME ZONE @timezone
                        END,
                    last_compile_start_time_utc =
                        qsq.last_compile_start_time,
                    last_execution_time =
                        CASE
                            WHEN @timezone IS NULL
                            THEN
                                SWITCHOFFSET
                                (
                                    qsq.last_execution_time,
                                    @utc_offset_string
                                )
                            WHEN @timezone IS NOT NULL
                            THEN qsq.last_execution_time AT TIME ZONE @timezone
                        END,
                    last_execution_time_utc =
                        qsq.last_execution_time,
                    count_compiles = ' +
                    CONVERT
                    (
                        nvarchar(max),
                        CASE
                            WHEN @format_output = 1
                            THEN N'FORMAT(qsq.count_compiles, ''N0'')'
                            ELSE N'qsq.count_compiles'
                        END + N',
                    avg_compile_duration_ms = ' +
                        CASE
                            WHEN @format_output = 1
                            THEN N'FORMAT(qsq.avg_compile_duration_ms, ''N0'')'
                            ELSE N'qsq.avg_compile_duration_ms'
                        END + N',
                    total_compile_duration_ms = ' +
                        CASE
                            WHEN @format_output = 1
                            THEN N'FORMAT(qsq.total_compile_duration_ms, ''N0'')'
                            ELSE N'qsq.total_compile_duration_ms'
                        END + N',
                    last_compile_duration_ms = ' +
                        CASE
                            WHEN @format_output = 1
                            THEN N'FORMAT(qsq.last_compile_duration_ms, ''N0'')'
                            ELSE N'qsq.last_compile_duration_ms'
                        END + N',
                    avg_bind_duration_ms = ' +
                        CASE
                            WHEN @format_output = 1
                            THEN N'FORMAT(qsq.avg_bind_duration_ms, ''N0'')'
                            ELSE N'qsq.avg_bind_duration_ms'
                        END + N',
                    total_bind_duration_ms = ' +
                        CASE
                            WHEN @format_output = 1
                            THEN N'FORMAT(qsq.total_bind_duration_ms, ''N0'')'
                            ELSE N'qsq.total_bind_duration_ms'
                        END + N',
                    last_bind_duration_ms = ' +
                        CASE
                            WHEN @format_output = 1
                            THEN N'FORMAT(qsq.last_bind_duration_ms, ''N0'')'
                            ELSE N'qsq.last_bind_duration_ms'
                        END + N',
                    avg_bind_cpu_time_ms = ' +
                        CASE
                            WHEN @format_output = 1
                            THEN N'FORMAT(qsq.avg_bind_cpu_time_ms, ''N0'')'
                            ELSE N'qsq.avg_bind_cpu_time_ms'
                        END + N',
                    total_bind_cpu_time_ms = ' +
                        CASE
                            WHEN @format_output = 1
                            THEN N'FORMAT(qsq.total_bind_cpu_time_ms, ''N0'')'
                            ELSE N'qsq.total_bind_cpu_time_ms'
                        END + N',
                    last_bind_cpu_time_ms = ' +
                        CASE
                            WHEN @format_output = 1
                            THEN N'FORMAT(qsq.last_bind_cpu_time_ms, ''N0'')'
                            ELSE N'qsq.last_bind_cpu_time_ms'
                        END + N',
                    avg_optimize_duration_ms = ' +
                        CASE
                            WHEN @format_output = 1
                            THEN N'FORMAT(qsq.avg_optimize_duration_ms, ''N0'')'
                            ELSE N'qsq.avg_optimize_duration_ms'
                        END + N',
                    total_optimize_duration_ms = ' +
                        CASE
                            WHEN @format_output = 1
                            THEN N'FORMAT(qsq.total_optimize_duration_ms, ''N0'')'
                            ELSE N'qsq.total_optimize_duration_ms'
                        END + N',
                    last_optimize_duration_ms = ' +
                        CASE
                            WHEN @format_output = 1
                            THEN N'FORMAT(qsq.last_optimize_duration_ms, ''N0'')'
                            ELSE N'qsq.last_optimize_duration_ms'
                        END + N',
                    avg_optimize_cpu_time_ms = ' +
                        CASE
                            WHEN @format_output = 1
                            THEN N'FORMAT(qsq.avg_optimize_cpu_time_ms, ''N0'')'
                            ELSE N'qsq.avg_optimize_cpu_time_ms'
                        END + N',
                    total_optimize_cpu_time_ms = ' +
                        CASE
                            WHEN @format_output = 1
                            THEN N'FORMAT(qsq.total_optimize_cpu_time_ms, ''N0'')'
                            ELSE N'qsq.total_optimize_cpu_time_ms'
                        END + N',
                    last_optimize_cpu_time_ms = ' +
                        CASE
                            WHEN @format_output = 1
                            THEN N'FORMAT(qsq.last_optimize_cpu_time_ms, ''N0'')'
                            ELSE N'qsq.last_optimize_cpu_time_ms'
                        END + N',
                    avg_compile_memory_mb = ' +
                        CASE
                            WHEN @format_output = 1
                            THEN N'FORMAT(qsq.avg_compile_memory_mb, ''N0'')'
                            ELSE N'qsq.avg_compile_memory_mb'
                        END + N',
                    total_compile_memory_mb = ' +
                        CASE
                            WHEN @format_output = 1
                            THEN N'FORMAT(qsq.total_compile_memory_mb, ''N0'')'
                            ELSE N'qsq.total_compile_memory_mb'
                        END + N',
                    last_compile_memory_mb = ' +
                        CASE
                            WHEN @format_output = 1
                            THEN N'FORMAT(qsq.last_compile_memory_mb, ''N0'')'
                            ELSE N'qsq.last_compile_memory_mb'
                        END + N',
                    max_compile_memory_mb = ' +
                        CASE
                            WHEN @format_output = 1
                            THEN N'FORMAT(qsq.max_compile_memory_mb, ''N0'')'
                            ELSE N'qsq.max_compile_memory_mb'
                        END
                   ) + N',
                    qsq.query_hash,
                    qsq.batch_sql_handle,
                    qsqt.statement_sql_handle,
                    qsq.last_compile_batch_sql_handle,
                    qsq.last_compile_batch_offset_start,
                    qsq.last_compile_batch_offset_end,
                    ROW_NUMBER() OVER
                    (
                        PARTITION BY
                            qsq.database_id,
                            qsq.query_id,
                            qsq.query_text_id
                        ORDER BY
                            qsq.query_id
                    ) AS n
                FROM #query_store_query AS qsq
                CROSS APPLY
                (
                    SELECT TOP (1)
                        qsqt.*
                    FROM #query_store_query_text AS qsqt
                    WHERE qsqt.query_text_id = qsq.query_text_id
                    AND   qsqt.database_id = qsq.database_id
                ) AS qsqt
            ) AS x
            WHERE x.n = 1
            ORDER BY
                x.query_id
            OPTION(RECOMPILE/*sp_QuickieStore own statement*/);' + @nc10;

            IF @debug = 1
            BEGIN
                PRINT LEN(@sql);
                PRINT @sql;
            END;

            IF @log_to_table = 1
            BEGIN
                SET @insert_sql =
                    @isolation_level +
                    N'INSERT INTO ' + @log_table_compilation_stats +
                    N' (source, database_name, query_id, object_name, query_text_id,' +
                    N' query_parameterization_type_desc,' +
                    N' initial_compile_start_time, initial_compile_start_time_utc,' +
                    N' last_compile_start_time, last_compile_start_time_utc,' +
                    N' last_execution_time, last_execution_time_utc,' +
                    N' count_compiles, avg_compile_duration_ms, total_compile_duration_ms, last_compile_duration_ms,' +
                    N' avg_bind_duration_ms, total_bind_duration_ms, last_bind_duration_ms,' +
                    N' avg_bind_cpu_time_ms, total_bind_cpu_time_ms, last_bind_cpu_time_ms,' +
                    N' avg_optimize_duration_ms, total_optimize_duration_ms, last_optimize_duration_ms,' +
                    N' avg_optimize_cpu_time_ms, total_optimize_cpu_time_ms, last_optimize_cpu_time_ms,' +
                    N' avg_compile_memory_mb, total_compile_memory_mb, last_compile_memory_mb, max_compile_memory_mb,' +
                    N' query_hash, batch_sql_handle, statement_sql_handle,' +
                    N' last_compile_batch_sql_handle, last_compile_batch_offset_start, last_compile_batch_offset_end) ' +
                    STUFF(@sql, 1, LEN(@isolation_level), N'');

                IF @debug = 1
                BEGIN
                    PRINT @insert_sql;
                END;

                EXECUTE sys.sp_executesql
                    @insert_sql,
                  N'@timezone sysname, @utc_offset_string nvarchar(6)',
                    @timezone, @utc_offset_string;
            END;

            IF @log_to_table = 0
            BEGIN
                EXECUTE sys.sp_executesql
                    @sql,
                  N'@timezone sysname, @utc_offset_string nvarchar(6)',
                    @timezone, @utc_offset_string;
            END;

        END; /*End compilation query section*/
        ELSE
        BEGIN
            IF @log_to_table = 0
            BEGIN
                SELECT
                    result =
                        '#query_store_query is empty';
            END;
        END;
    END; /*compilation stats*/

    IF @expert_mode = 1
    OR @log_to_table = 1
    BEGIN
        /*
        @rc only holds the last database's row count, so look for grant
        or thread numbers from any database
        */
        IF EXISTS
        (
            SELECT
                1/0
            FROM #dm_exec_query_stats AS qsqt
            WHERE qsqt.total_grant_mb IS NOT NULL
            OR    qsqt.total_reserved_threads IS NOT NULL
        )
        BEGIN
            SELECT
                @current_table = 'selecting resource stats',
                @sql = @isolation_level;

            SELECT
                @sql +=
            CONVERT
            (
                nvarchar(max),
                N'
            SELECT
                source =
                    ''resource_stats'',
                database_name =
                    DB_NAME(qsq.database_id),
                qsq.query_id,
                qsq.object_name,
                total_grant_mb = '
                +
                CONVERT
                (
                    nvarchar(max),
                    CASE
                        WHEN @format_output = 1
                        THEN N'FORMAT(qsqt.total_grant_mb, ''N0'')'
                        ELSE N'qsqt.total_grant_mb'
                    END
                    + N',
                last_grant_mb = '
                    +
                    CASE
                        WHEN @format_output = 1
                        THEN N'FORMAT(qsqt.last_grant_mb, ''N0'')'
                        ELSE N'qsqt.last_grant_mb'
                    END
                    + N',
                min_grant_mb = '
                    +
                    CASE
                        WHEN @format_output = 1
                        THEN N'FORMAT(qsqt.min_grant_mb, ''N0'')'
                        ELSE N'qsqt.min_grant_mb'
                    END
                    + N',
                max_grant_mb = '
                    +
                    CASE
                        WHEN @format_output = 1
                        THEN N'FORMAT(qsqt.max_grant_mb, ''N0'')'
                        ELSE N'qsqt.max_grant_mb'
                    END
                    + N',
                total_used_grant_mb = '
                    +
                    CASE
                        WHEN @format_output = 1
                        THEN N'FORMAT(qsqt.total_used_grant_mb, ''N0'')'
                        ELSE N'qsqt.total_used_grant_mb'
                    END
                    + N',
                last_used_grant_mb = '
                    +
                    CASE
                        WHEN @format_output = 1
                        THEN N'FORMAT(qsqt.last_used_grant_mb, ''N0'')'
                        ELSE N'qsqt.last_used_grant_mb'
                    END
                    + N',
                min_used_grant_mb = '
                    +
                    CASE
                        WHEN @format_output = 1
                        THEN N'FORMAT(qsqt.min_used_grant_mb, ''N0'')'
                        ELSE N'qsqt.min_used_grant_mb'
                    END
                    + N',
                max_used_grant_mb = '
                    +
                    CASE
                        WHEN @format_output = 1
                        THEN N'FORMAT(qsqt.max_used_grant_mb, ''N0'')'
                        ELSE N'qsqt.max_used_grant_mb'
                    END
                    + N',
                total_ideal_grant_mb = '
                    +
                    CASE
                        WHEN @format_output = 1
                        THEN N'FORMAT(qsqt.total_ideal_grant_mb, ''N0'')'
                        ELSE N'qsqt.total_ideal_grant_mb'
                    END
                    + N',
                last_ideal_grant_mb = '
                    +
                    CASE
                        WHEN @format_output = 1
                        THEN N'FORMAT(qsqt.last_ideal_grant_mb, ''N0'')'
                        ELSE N'qsqt.last_ideal_grant_mb'
                    END
                    + N',
                min_ideal_grant_mb = '
                    +
                    CASE
                        WHEN @format_output = 1
                        THEN N'FORMAT(qsqt.min_ideal_grant_mb, ''N0'')'
                        ELSE N'qsqt.min_ideal_grant_mb'
                    END
                    + N',
                max_ideal_grant_mb = '
                    +
                    CASE
                        WHEN @format_output = 1
                        THEN N'FORMAT(qsqt.max_ideal_grant_mb, ''N0'')'
                        ELSE N'qsqt.max_ideal_grant_mb'
                    END
                    + N',
                total_reserved_threads = '
                    +
                    CASE
                        WHEN @format_output = 1
                        THEN N'FORMAT(qsqt.total_reserved_threads, ''N0'')'
                        ELSE N'qsqt.total_reserved_threads'
                    END
                    + N',
                last_reserved_threads = '
                    +
                    CASE
                        WHEN @format_output = 1
                        THEN N'FORMAT(qsqt.last_reserved_threads, ''N0'')'
                        ELSE N'qsqt.last_reserved_threads'
                    END
                    + N',
                min_reserved_threads = '
                    +
                    CASE
                        WHEN @format_output = 1
                        THEN N'FORMAT(qsqt.min_reserved_threads, ''N0'')'
                        ELSE N'qsqt.min_reserved_threads'
                    END
                    + N',
                max_reserved_threads = '
                    +
                    CASE
                        WHEN @format_output = 1
                        THEN N'FORMAT(qsqt.max_reserved_threads, ''N0'')'
                        ELSE N'qsqt.max_reserved_threads'
                    END
                    + N',
                total_used_threads = '
                    +
                    CASE
                        WHEN @format_output = 1
                        THEN N'FORMAT(qsqt.total_used_threads, ''N0'')'
                        ELSE N'qsqt.total_used_threads'
                    END
                    + N',
                last_used_threads = '
                    +
                    CASE
                        WHEN @format_output = 1
                        THEN N'FORMAT(qsqt.last_used_threads, ''N0'')'
                        ELSE N'qsqt.last_used_threads'
                    END
                    + N',
                min_used_threads = '
                    +
                    CASE
                        WHEN @format_output = 1
                        THEN N'FORMAT(qsqt.min_used_threads, ''N0'')'
                        ELSE N'qsqt.min_used_threads'
                    END
                    + N',
                max_used_threads = '
                    +
                    CASE
                        WHEN @format_output = 1
                        THEN N'FORMAT(qsqt.max_used_threads, ''N0'')'
                        ELSE N'qsqt.max_used_threads'
                    END
                ) + N'
            FROM #query_store_query AS qsq
            JOIN #query_store_query_text AS t
              ON  qsq.query_text_id = t.query_text_id
              AND qsq.database_id = t.database_id
            /* qsqt: the plan cache numbers of the text, for this query_hash */
            JOIN #dm_exec_query_stats AS qsqt
              ON  qsqt.database_id = t.database_id
              AND qsqt.statement_sql_handle = t.statement_sql_handle
              AND qsqt.query_hash = qsq.query_hash
            WHERE
            (
                qsqt.total_grant_mb IS NOT NULL
            OR qsqt.total_reserved_threads IS NOT NULL
            )
            ORDER BY
                qsq.query_id
            OPTION(RECOMPILE/*sp_QuickieStore own statement*/);' + @nc10
            );

            IF @debug = 1
            BEGIN
                PRINT LEN(@sql);
                PRINT @sql;
            END;

            IF @log_to_table = 1
            BEGIN
                SET @insert_sql =
                    @isolation_level +
                    N'INSERT INTO ' + @log_table_resource_stats +
                    N' (source, database_name, query_id, object_name,' +
                    N' total_grant_mb, last_grant_mb, min_grant_mb, max_grant_mb,' +
                    N' total_used_grant_mb, last_used_grant_mb, min_used_grant_mb, max_used_grant_mb,' +
                    N' total_ideal_grant_mb, last_ideal_grant_mb, min_ideal_grant_mb, max_ideal_grant_mb,' +
                    N' total_reserved_threads, last_reserved_threads, min_reserved_threads, max_reserved_threads,' +
                    N' total_used_threads, last_used_threads, min_used_threads, max_used_threads) ' +
                    STUFF(@sql, 1, LEN(@isolation_level), N'');

                IF @debug = 1
                BEGIN
                    PRINT @insert_sql;
                END;

                EXECUTE sys.sp_executesql
                    @insert_sql;
            END;

            IF @log_to_table = 0
            BEGIN
                EXECUTE sys.sp_executesql
                    @sql;
            END;

        END; /*End resource stats query*/
        ELSE
        BEGIN
            IF @log_to_table = 0
            BEGIN
                SELECT
                    result =
                        '#dm_exec_query_stats is empty';
            END;
        END;
    END; /*End resource stats*/

    IF @new = 1
    BEGIN
        IF @expert_mode = 1
        OR @log_to_table = 1
        BEGIN
            IF EXISTS
            (
                SELECT
                    1/0
                FROM #query_store_wait_stats AS qsws
            )
            BEGIN
                /*
                Wait stats by query
                */
                SELECT
                    @current_table = 'selecting wait stats by query',
                    @sql = @isolation_level;

                SELECT
                    @sql +=
                CONVERT
                (
                    nvarchar(max),
                    N'
                SELECT
                    source =
                        ''query_store_wait_stats_by_query'',
                    database_name =
                        DB_NAME(qsws.database_id),
                    qsws.plan_id,' +
                    /*
                    In regression mode, each plan has a row per time period.
                    The logging insert below names this column in the same
                    place, under the same condition.
                    */
                    CASE
                        WHEN @regression_mode = 1
                        THEN N'
                    from_regression_baseline_time_period =
                        qsws.from_regression_baseline,'
                        ELSE N''
                    END + N'
                    x.object_name,
                    qsws.wait_category_desc,
                    total_query_wait_time_ms = '
                    +
                    CONVERT
                    (
                        nvarchar(max),
                    CASE
                        WHEN @format_output = 1
                        THEN N'FORMAT(qsws.total_query_wait_time_ms, ''N0'')'
                        ELSE N'qsws.total_query_wait_time_ms'
                    END
                    + N',
                    total_query_duration_ms = '
                    +
                    CASE
                        WHEN @format_output = 1
                        THEN N'FORMAT(x.total_duration_ms, ''N0'')'
                        ELSE N'x.total_duration_ms'
                    END
                    + N',
                    avg_query_wait_time_ms = '
                    +
                    CASE
                        WHEN @format_output = 1
                        THEN N'FORMAT(qsws.avg_query_wait_time_ms, ''N0'')'
                        ELSE N'qsws.avg_query_wait_time_ms'
                    END
                    + N',
                    avg_query_duration_ms = '
                    +
                    CASE
                        WHEN @format_output = 1
                        THEN N'FORMAT(x.avg_duration_ms, ''N0'')'
                        ELSE N'x.avg_duration_ms'
                    END
                    + N',
                    last_query_wait_time_ms = '
                    +
                    CASE
                        WHEN @format_output = 1
                        THEN N'FORMAT(qsws.last_query_wait_time_ms, ''N0'')'
                        ELSE N'qsws.last_query_wait_time_ms'
                    END
                    + N',
                    last_query_duration_ms = '
                    +
                    CASE
                        WHEN @format_output = 1
                        THEN N'FORMAT(x.last_duration_ms, ''N0'')'
                        ELSE N'x.last_duration_ms'
                    END
                    + N',
                    min_query_wait_time_ms = '
                    +
                    CASE
                        WHEN @format_output = 1
                        THEN N'FORMAT(qsws.min_query_wait_time_ms, ''N0'')'
                        ELSE N'qsws.min_query_wait_time_ms'
                    END
                    + N',
                    min_query_duration_ms = '
                    +
                    CASE
                        WHEN @format_output = 1
                        THEN N'FORMAT(x.min_duration_ms, ''N0'')'
                        ELSE N'x.min_duration_ms'
                    END
                    + N',
                    max_query_wait_time_ms = '
                    +
                    CASE
                        WHEN @format_output = 1
                        THEN N'FORMAT(qsws.max_query_wait_time_ms, ''N0'')'
                        ELSE N'qsws.max_query_wait_time_ms'
                    END
                    + N',
                    max_query_duration_ms = '
                    +
                    CASE
                        WHEN @format_output = 1
                        THEN N'FORMAT(x.max_duration_ms, ''N0'')'
                        ELSE N'x.max_duration_ms'
                    END
                    ) + N'
                FROM #query_store_wait_stats AS qsws
                CROSS APPLY
                (
                    SELECT
                        qsrs.avg_duration_ms,
                        qsrs.last_duration_ms,
                        qsrs.min_duration_ms,
                        qsrs.max_duration_ms,
                        qsrs.total_duration_ms,
                        qsq.object_name
                    FROM #query_store_runtime_stats AS qsrs
                    JOIN #query_store_plan AS qsp
                      ON  qsrs.plan_id = qsp.plan_id
                      AND qsrs.database_id = qsp.database_id
                    JOIN #query_store_query AS qsq
                      ON  qsp.query_id = qsq.query_id
                      AND qsp.database_id = qsq.database_id
                    WHERE qsws.plan_id = qsrs.plan_id
                    AND   qsws.database_id = qsrs.database_id' +
                    CASE
                        WHEN @regression_mode = 1
                        THEN N'
                    AND   qsws.from_regression_baseline = qsrs.from_regression_baseline'
                        ELSE N''
                    END + N'
                ) AS x
                ORDER BY
                    qsws.plan_id,
                    qsws.total_query_wait_time_ms DESC
                OPTION(RECOMPILE/*sp_QuickieStore own statement*/);' + @nc10
                );

                IF @debug = 1
                BEGIN
                    PRINT LEN(@sql);
                    PRINT @sql;
                END;

                IF @log_to_table = 1
                BEGIN
                    SET @insert_sql =
                        @isolation_level +
                        N'INSERT INTO ' + @log_table_wait_stats_by_query +
                        N' (source, database_name, plan_id,' +
                        CASE
                            WHEN @regression_mode = 1
                            THEN N' from_regression_baseline_time_period,'
                            ELSE N''
                        END +
                        N' object_name, wait_category_desc,' +
                        N' total_query_wait_time_ms, total_query_duration_ms,' +
                        N' avg_query_wait_time_ms, avg_query_duration_ms,' +
                        N' last_query_wait_time_ms, last_query_duration_ms,' +
                        N' min_query_wait_time_ms, min_query_duration_ms,' +
                        N' max_query_wait_time_ms, max_query_duration_ms) ' +
                        STUFF(@sql, 1, LEN(@isolation_level), N'');

                    IF @debug = 1
                    BEGIN
                        PRINT @insert_sql;
                    END;

                    EXECUTE sys.sp_executesql
                        @insert_sql;
                END;

                IF @log_to_table = 0
                BEGIN
                    EXECUTE sys.sp_executesql
                        @sql;
                END;

                /*
                Wait stats in total
                */
                SELECT
                    @current_table = 'selecting wait stats in total',
                    @sql = @isolation_level;

                SELECT
                    @sql +=
                CONVERT
                (
                    nvarchar(max),
                    N'
                SELECT
                    source =
                        ''query_store_wait_stats_total'',
                    database_name =
                        DB_NAME(w.database_id),' +
                    /*
                    In regression mode, each time period gets its own totals.
                    The logging insert below names this column in the same
                    place, under the same condition.
                    */
                    CASE
                        WHEN @regression_mode = 1
                        THEN N'
                    from_regression_baseline_time_period =
                        w.from_regression_baseline,'
                        ELSE N''
                    END + N'
                    w.wait_category_desc,
                    total_query_wait_time_ms = '
                    +
                    CONVERT
                    (
                        nvarchar(max),
                    CASE
                        WHEN @format_output = 1
                        THEN N'FORMAT(SUM(w.total_query_wait_time_ms), ''N0'')'
                        ELSE N'SUM(w.total_query_wait_time_ms)'
                    END
                    + N',
                    total_query_duration_ms = '
                    +
                    CASE
                        WHEN @format_output = 1
                        THEN N'FORMAT(SUM(w.total_duration_ms), ''N0'')'
                        ELSE N'SUM(w.total_duration_ms)'
                    END
                    + N',
                    avg_query_wait_time_ms = '
                    +
                    CASE
                        WHEN @format_output = 1
                        THEN N'FORMAT(SUM(w.total_query_wait_time_ms) / NULLIF(SUM(w.total_query_wait_time_ms / NULLIF(w.avg_query_wait_time_ms, 0)), 0), ''N0'')'
                        ELSE N'SUM(w.total_query_wait_time_ms) / NULLIF(SUM(w.total_query_wait_time_ms / NULLIF(w.avg_query_wait_time_ms, 0)), 0)'
                    END
                    + N',
                    avg_query_duration_ms = '
                    +
                    CASE
                        WHEN @format_output = 1
                        THEN N'FORMAT(SUM(w.total_duration_ms) / NULLIF(SUM(w.count_executions), 0), ''N0'')'
                        ELSE N'SUM(w.total_duration_ms) / NULLIF(SUM(w.count_executions), 0)'
                    END
                    + N',
                    last_query_wait_time_ms = '
                    +
                    CASE
                        WHEN @format_output = 1
                        THEN N'FORMAT(MAX(w.latest_last_query_wait_time_ms), ''N0'')'
                        ELSE N'MAX(w.latest_last_query_wait_time_ms)'
                    END
                    + N',
                    last_query_duration_ms = '
                    +
                    CASE
                        WHEN @format_output = 1
                        THEN N'FORMAT(MAX(w.latest_last_duration_ms), ''N0'')'
                        ELSE N'MAX(w.latest_last_duration_ms)'
                    END
                    + N',
                    min_query_wait_time_ms = '
                    +
                    CASE
                        WHEN @format_output = 1
                        THEN N'FORMAT(MIN(w.min_query_wait_time_ms), ''N0'')'
                        ELSE N'MIN(w.min_query_wait_time_ms)'
                    END
                    + N',
                    min_query_duration_ms = '
                    +
                    CASE
                        WHEN @format_output = 1
                        THEN N'FORMAT(MIN(w.min_duration_ms), ''N0'')'
                        ELSE N'MIN(w.min_duration_ms)'
                    END
                    + N',
                    max_query_wait_time_ms = '
                    +
                    CASE
                        WHEN @format_output = 1
                        THEN N'FORMAT(MAX(w.max_query_wait_time_ms), ''N0'')'
                        ELSE N'MAX(w.max_query_wait_time_ms)'
                    END
                    + N',
                    max_query_duration_ms = '
                    +
                    CASE
                        WHEN @format_output = 1
                        THEN N'FORMAT(MAX(w.max_duration_ms), ''N0'')'
                        ELSE N'MAX(w.max_duration_ms)'
                    END
                    ) + N'
                FROM
                (
                    /*
                    One row per plan and wait category, with the plan''s
                    runtime stats. Totals add up, and averages are weighted
                    by executions: the wait average is total wait divided by
                    the executions behind it (total / avg, since the average
                    wait is the total over an execution count), and the
                    duration average is total duration divided by
                    executions. Minimums and maximums take the lowest and
                    highest.
                    Last values come from the plan with the latest wait
                    in the category. The windows run before GROUP BY,
                    so they see each plan''s row.
                    */
                    SELECT
                        qsws.database_id,
                        qsws.wait_category_desc,
                        qsws.from_regression_baseline,
                        qsws.total_query_wait_time_ms,
                        qsws.avg_query_wait_time_ms,
                        qsws.min_query_wait_time_ms,
                        qsws.max_query_wait_time_ms,
                        x.total_duration_ms,
                        x.count_executions,
                        x.min_duration_ms,
                        x.max_duration_ms,
                        latest_last_query_wait_time_ms =
                            LAST_VALUE(qsws.last_query_wait_time_ms) OVER
                            (
                                PARTITION BY
                                    qsws.database_id,
                                    qsws.wait_category_desc' +
                                    CASE
                                        WHEN @regression_mode = 1
                                        THEN N',
                                    qsws.from_regression_baseline'
                                        ELSE N''
                                    END + N'
                                ORDER BY
                                    qsws.last_runtime_stats_interval_id ASC,
                                    x.last_execution_time ASC,
                                    qsws.plan_id ASC
                                ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING
                            ),
                        latest_last_duration_ms =
                            LAST_VALUE(x.last_duration_ms) OVER
                            (
                                PARTITION BY
                                    qsws.database_id,
                                    qsws.wait_category_desc' +
                                    CASE
                                        WHEN @regression_mode = 1
                                        THEN N',
                                    qsws.from_regression_baseline'
                                        ELSE N''
                                    END + N'
                                ORDER BY
                                    qsws.last_runtime_stats_interval_id ASC,
                                    x.last_execution_time ASC,
                                    qsws.plan_id ASC
                                ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING
                            )
                    FROM #query_store_wait_stats AS qsws
                    CROSS APPLY
                    (
                        /*
                        The same joins as wait stats by query, so the
                        totals cover the same rows that it shows
                        */
                        SELECT
                            qsrs.avg_duration_ms,
                            qsrs.last_duration_ms,
                            qsrs.min_duration_ms,
                            qsrs.max_duration_ms,
                            qsrs.total_duration_ms,
                            qsrs.count_executions,
                            qsrs.last_execution_time
                        FROM #query_store_runtime_stats AS qsrs
                        JOIN #query_store_plan AS qsp
                          ON  qsrs.plan_id = qsp.plan_id
                          AND qsrs.database_id = qsp.database_id
                        JOIN #query_store_query AS qsq
                          ON  qsp.query_id = qsq.query_id
                          AND qsp.database_id = qsq.database_id
                        WHERE qsws.plan_id = qsrs.plan_id
                        AND   qsws.database_id = qsrs.database_id' +
                        CASE
                            WHEN @regression_mode = 1
                            THEN N'
                        AND   qsws.from_regression_baseline = qsrs.from_regression_baseline'
                            ELSE N''
                        END + N'
                    ) AS x
                ) AS w
                GROUP BY
                    w.database_id,
                    w.wait_category_desc' +
                    CASE
                        WHEN @regression_mode = 1
                        THEN N',
                    w.from_regression_baseline'
                        ELSE N''
                    END + N'
                ORDER BY
                    SUM(w.total_query_wait_time_ms) DESC
                OPTION(RECOMPILE/*sp_QuickieStore own statement*/);' + @nc10
                );

                IF @debug = 1
                BEGIN
                    PRINT LEN(@sql);
                    PRINT @sql;
                END;

                IF @log_to_table = 1
                BEGIN
                    SET @insert_sql =
                        @isolation_level +
                        N'INSERT INTO ' + @log_table_wait_stats_total +
                        N' (source, database_name,' +
                        CASE
                            WHEN @regression_mode = 1
                            THEN N' from_regression_baseline_time_period,'
                            ELSE N''
                        END +
                        N' wait_category_desc,' +
                        N' total_query_wait_time_ms, total_query_duration_ms,' +
                        N' avg_query_wait_time_ms, avg_query_duration_ms,' +
                        N' last_query_wait_time_ms, last_query_duration_ms,' +
                        N' min_query_wait_time_ms, min_query_duration_ms,' +
                        N' max_query_wait_time_ms, max_query_duration_ms) ' +
                        STUFF(@sql, 1, LEN(@isolation_level), N'');

                    IF @debug = 1
                    BEGIN
                        PRINT @insert_sql;
                    END;

                    EXECUTE sys.sp_executesql
                        @insert_sql;
                END;

                IF @log_to_table = 0
                BEGIN
                    EXECUTE sys.sp_executesql
                        @sql;
                END;
            END;
            ELSE
            BEGIN
                IF @log_to_table = 0
                BEGIN
                SELECT
                    result =
                        '#query_store_wait_stats is empty' +
                        CASE
                            WHEN
                            (
                                  @product_version = 13
                              AND @azure = 0
                            )
                            THEN ' because it''s not available < 2017'
                            WHEN EXISTS
                                 (
                                     SELECT
                                         1/0
                                     FROM #database_query_store_options AS dqso
                                     WHERE dqso.wait_stats_capture_mode_desc <> N'ON'
                                 )
                            AND EXISTS
                                (
                                    SELECT
                                        1/0
                                    FROM #database_query_store_options AS dqso
                                    WHERE dqso.wait_stats_capture_mode_desc = N'ON'
                                )
                            THEN ' because we ignore wait stats if you have disabled capturing them in your Query Store options and everywhere that had it enabled had no data'
                            WHEN EXISTS
                                 (
                                     SELECT
                                         1/0
                                     FROM #database_query_store_options AS dqso
                                     WHERE dqso.wait_stats_capture_mode_desc <> N'ON'
                                 )
                            THEN ' because we ignore wait stats if you have disabled capturing them in your Query Store options'
                            ELSE ' for the queries in the results'
                        END;
                END;
            END;
        END;
    END; /*End wait stats queries*/

    IF @expert_mode = 1
    OR @log_to_table = 1
    BEGIN
        SELECT
            @current_table = 'selecting query store options',
            @sql = @isolation_level;

        SELECT
            @sql +=
        CONVERT
        (
            nvarchar(max),
            N'
        SELECT
            source =
                ''query_store_options'',
            database_name =
                DB_NAME(dqso.database_id),
            dqso.desired_state_desc,
            dqso.actual_state_desc,
            dqso.readonly_reason,
            dqso.current_storage_size_mb,
            dqso.flush_interval_seconds,
            dqso.interval_length_minutes,
            dqso.max_storage_size_mb,
            dqso.stale_query_threshold_days,
            dqso.max_plans_per_query,
            dqso.query_capture_mode_desc,'
            +
            CASE
                WHEN
                (
                    @azure = 1
                OR @product_version > 13
                )
                THEN N'
            dqso.wait_stats_capture_mode_desc,'
                ELSE N''
            END
            +
            CASE
                WHEN
                (
                    @azure = 1
                OR @product_version > 14
                )
                THEN N'
            dqso.capture_policy_execution_count,
            dqso.capture_policy_total_compile_cpu_time_ms,
            dqso.capture_policy_total_execution_cpu_time_ms,
            dqso.capture_policy_stale_threshold_hours,'
                ELSE N''
            END
        );

        SELECT
            @sql +=
        CONVERT
        (
            nvarchar(max),
            N'
            dqso.size_based_cleanup_mode_desc
        FROM #database_query_store_options AS dqso
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);' + @nc10
        );

        IF @debug = 1
        BEGIN
            PRINT LEN(@sql);
            PRINT @sql;
        END;

        IF @log_to_table = 1
        BEGIN
            /* Build column list matching the SELECT */
            SET @insert_column_list =
                N'source, database_name, desired_state_desc, actual_state_desc,' +
                N' readonly_reason, current_storage_size_mb, flush_interval_seconds,' +
                N' interval_length_minutes, max_storage_size_mb, stale_query_threshold_days,' +
                N' max_plans_per_query, query_capture_mode_desc,' +
                CASE
                    WHEN @azure = 1 OR @product_version > 13
                    THEN N' wait_stats_capture_mode_desc,'
                    ELSE N''
                END +
                CASE
                    WHEN @azure = 1 OR @product_version > 14
                    THEN N' capture_policy_execution_count, capture_policy_total_compile_cpu_time_ms,' +
                         N' capture_policy_total_execution_cpu_time_ms, capture_policy_stale_threshold_hours,'
                    ELSE N''
                END +
                N' size_based_cleanup_mode_desc';

            SET @insert_sql =
                @isolation_level +
                N'INSERT INTO ' + @log_table_query_store_options +
                N' (' + @insert_column_list + N') ' +
                STUFF(@sql, 1, LEN(@isolation_level), N'');

            IF @debug = 1
            BEGIN
                PRINT @insert_sql;
            END;

            EXECUTE sys.sp_executesql
                @insert_sql;
        END;

        IF @log_to_table = 0
        BEGIN
            EXECUTE sys.sp_executesql
                @sql;
        END;
    END;
END; /*End Expert Mode*/

/*
Plan parsing: convert each plan once, shred it once, then run the
rules as plain T-SQL over the shredded rows. Nothing here runs unless
@plan_parsing = 1. The thresholds are starting values, change them here.

The inserts into the plan parsing temp tables below use WITH (TABLOCK), as the style guide
requires, and MAXDOP 1. TABLOCK lets an insert go parallel, and for these small inserts the
parallel startup alone cost about 200 ms per statement (measured), which was most of the cost of
the passes that return few or no rows. MAXDOP 1 in the query hint keeps them serial.
(The INSERT ... EXECUTE for the database scoped MAXDOP has no query hint, so it only has TABLOCK.)
*/
IF  @plan_parsing = 1
AND @log_to_table = 0
BEGIN
    DECLARE
        @pp_cpu_ms float = 1000, /*rules 2 and 7: average CPU (ms) a plan must reach*/
        @pp_duration_ms float = 1000, /*rule 7: average duration (ms) a plan must reach*/
        @pp_execs_per_day float = 1000, /*rule 7: executions per day a plan must reach*/
        @pp_min_window_minutes integer = 1440, /*rule 7: shortest window (minutes) used to turn executions into executions per day*/
        @pp_scan_rows float = 1000000, /*rules 9 and 18: table rows a scan must cover*/
        @pp_wide_dml_indexes integer = 5, /*rule 16: indexes one statement must maintain*/
        @pp_compile_ms float = 1000, /*rule 19: average compile duration (ms)*/
        @pp_mi_max_keys integer = 4, /*rule 7: key columns past which the request is flagged*/
        @pp_mi_max_includes integer = 5, /*rule 7: included columns past which the request is flagged*/
        @pp_text_chars integer = 300, /*predicate text is cut to this many characters in findings*/
        @pp_node_ids_shown integer = 3, /*node ids listed before "and N more"*/
        @pp_findings_shown integer = 3, /*findings and object names joined into one row before "and N more"*/
        @pp_window_minutes integer,
        @pp_window_end datetimeoffset(7),
        @pp_workdays bigint = 0,
        @pp_engine_edition integer = CONVERT(integer, SERVERPROPERTY('EngineEdition')),
        @pp_server_maxdop integer,
        @pp_schedulers integer,
        @pp_rg_maxdop_1 bit = 0,
        @pp_has_anti_join bit = 0,
        @pp_has_lasj bit = 0,
        @pp_has_merge_join bit = 0,
        @pp_has_top bit = 0,
        @pp_has_lookup bit = 0,
        @pp_has_eager_index_spool bit = 0,
        @pp_has_nested_loops bit = 0,
        @pp_has_expr_filter bit = 0,
        @pp_troubleshoot_sql nvarchar(max) = N'(static statements of the plan parsing section, no dynamic SQL)',
        @pp_sql nvarchar(max) = N'',
        @pp_print_start integer = 1,
        @pp_database_cursor CURSOR,
        @pp_database_id integer,
        @pp_database_name_quoted nvarchar(258);

    /*
    With @workdays = 1 the runtime stats only cover weekdays, Monday to Friday in server local time
    (the same test the @workdays filter uses), so rule 7 divides by the weekdays in the window:
    executions per work day. The window is @start_date up to, not including, @end_date.
    @start_date and @end_date are UTC here, set from the local dates with the offset in effect on
    each date, so they are turned back into local dates with the same time zone. Today's offset
    would shift local midnight an hour across a daylight saving change and could add a weekday (#1003).
    */
    IF @workdays = 1
    BEGIN
        SELECT
            @pp_workdays =
                (wd.days_total / 7) * 5 +
                (
                    SELECT
                        COUNT_BIG(*)
                    FROM
                    (
                        VALUES
                            (0),
                            (1),
                            (2),
                            (3),
                            (4),
                            (5)
                    ) AS k (n)
                    WHERE k.n < wd.days_total % 7
                    AND   (wd.first_weekday + k.n) % 7 < 5
                )
        FROM
        (
            SELECT
                days_total =
                    DATEDIFF(DAY, ld.first_day, ld.last_day) + 1,
                first_weekday =
                    DATEDIFF(DAY, 0, ld.first_day) % 7
            FROM
            (
                SELECT
                    first_day =
                        CONVERT
                        (
                            date,
                            CASE
                                WHEN @server_time_zone IS NOT NULL
                                THEN CONVERT(datetime2(7), @start_date AT TIME ZONE @server_time_zone)
                                ELSE DATEADD(MINUTE, -@utc_minutes_difference, CONVERT(datetime2(7), @start_date))
                            END
                        ),
                    last_day =
                        CONVERT
                        (
                            date,
                            DATEADD
                            (
                                MICROSECOND,
                                -1,
                                CASE
                                    WHEN @server_time_zone IS NOT NULL
                                    THEN CONVERT(datetime2(7), @end_date AT TIME ZONE @server_time_zone)
                                    ELSE DATEADD(MINUTE, -@utc_minutes_difference, CONVERT(datetime2(7), @end_date))
                                END
                            )
                        )
            ) AS ld
        ) AS wd;
    END;

    /*
    The default @end_date is tomorrow at midnight, but no runtime stats exist past now,
    so the window ends at the earlier of @end_date and now. Otherwise the default window
    counts a day that has not happened yet and executions per day come out low.
    @start_date and @end_date are UTC here. No LEAST before SQL Server 2022.
    */
    SELECT
        @current_table = 'plan parsing: converting plans to xml',
        @pp_window_end =
            CASE
                WHEN @end_date > SYSUTCDATETIME()
                THEN SYSUTCDATETIME()
                ELSE @end_date
            END;

    SELECT
        @pp_window_minutes =
            CASE
                WHEN @workdays = 1
                AND  @pp_workdays * 1440 < @pp_min_window_minutes
                THEN @pp_min_window_minutes
                WHEN @workdays = 1
                THEN @pp_workdays * 1440
                WHEN DATEDIFF(MINUTE, @start_date, @pp_window_end) < @pp_min_window_minutes
                THEN @pp_min_window_minutes
                ELSE DATEDIFF(MINUTE, @start_date, @pp_window_end)
            END;

    IF @troubleshoot_performance = 1
    BEGIN
        EXECUTE sys.sp_executesql
            @troubleshoot_insert,
          N'@current_table nvarchar(100)',
            @current_table;

        SET STATISTICS XML ON;
    END;

    /*
    Convert each plan to xml once. A plan that has no text, and a plan that will not
    convert (more than 128 levels of nesting), are told apart so rule 0 can say which
    */
    INSERT
        #plan_parsing_xml
    WITH
        (TABLOCK)
    (
        database_id,
        plan_id,
        plan_xml,
        plan_state
    )
    SELECT
        qsp.database_id,
        qsp.plan_id,
        px.plan_xml,
        plan_state =
            CASE
                WHEN qsp.query_plan IS NULL
                THEN 1
                WHEN px.plan_xml IS NULL
                THEN 2
                ELSE 0
            END
    FROM #query_store_plan AS qsp
    CROSS APPLY
    (
        SELECT
            plan_xml = TRY_CAST(qsp.query_plan AS xml)
    ) AS px
    OPTION(RECOMPILE, MAXDOP 1/*sp_QuickieStore own statement*/);

    IF @troubleshoot_performance = 1
    BEGIN
        SET STATISTICS XML OFF;

        EXECUTE sys.sp_executesql
            @troubleshoot_update,
          N'@current_table nvarchar(100)',
            @current_table;

        EXECUTE sys.sp_executesql
            @troubleshoot_info,
          N'@sql nvarchar(max),
            @current_table nvarchar(100)',
            @pp_troubleshoot_sql,
            @current_table;
    END;

    /*
    One row per plan with the Query Store numbers the rules use.
    Averages are weighted by executions across the runtime stats rows.
    The one hint flag reads the Query Store hints table, which holds only the hint option itself.
    */
    SELECT
        @current_table = 'plan parsing: collecting plan facts';

    IF @troubleshoot_performance = 1
    BEGIN
        EXECUTE sys.sp_executesql
            @troubleshoot_insert,
          N'@current_table nvarchar(100)',
            @current_table;

        SET STATISTICS XML ON;
    END;

    INSERT
        #plan_facts
    WITH
        (TABLOCK)
    (
        database_id,
        plan_id,
        query_id,
        plan_state,
        compatibility_level,
        avg_compile_duration_ms,
        count_executions,
        avg_cpu_ms,
        avg_duration_ms,
        max_dop,
        executions_per_day,
        qs_hint_maxdop_2,
        not_in_text
    )
    SELECT
        ppx.database_id,
        ppx.plan_id,
        qsp.query_id,
        ppx.plan_state,
        qsp.compatibility_level,
        qsp.avg_compile_duration_ms,
        rs.count_executions,
        rs.avg_cpu_ms,
        rs.avg_duration_ms,
        rs.max_dop,
        executions_per_day =
            rs.count_executions * 1440.0 / @pp_window_minutes,
        qs_hint_maxdop_2 =
            CASE
                WHEN EXISTS
                     (
                         SELECT
                             1/0
                         FROM #query_store_query_hints AS qsqh
                         WHERE qsqh.database_id = qsp.database_id
                         AND
                         (
                              qsqh.query_id = qsp.query_id
                              /* A hint on a Parameter Sensitive Plan parent applies to its variants */
                           OR EXISTS
                              (
                                  SELECT
                                      1/0
                                  FROM #query_store_query_variant AS qsqv
                                  WHERE qsqv.query_variant_query_id = qsp.query_id
                                  AND   qsqv.database_id = qsp.database_id
                                  AND   qsqv.parent_query_id = qsqh.query_id
                              )
                         )
                         AND   UPPER(qsqh.query_hint_text) + N' ' LIKE N'%MAXDOP 2[^0-9]%'
                     )
                THEN 1
                ELSE 0
            END,
        /* read from the query text later, for the plans that have the shape rule 5 needs */
        not_in_text = 0
    FROM #plan_parsing_xml AS ppx
    JOIN #query_store_plan AS qsp
      ON  qsp.database_id = ppx.database_id
      AND qsp.plan_id = ppx.plan_id
    LEFT JOIN
    (
        SELECT
            qsrs.database_id,
            qsrs.plan_id,
            count_executions =
                SUM(qsrs.count_executions),
            avg_cpu_ms =
                SUM(qsrs.avg_cpu_time_ms * qsrs.count_executions) /
                    NULLIF(SUM(qsrs.count_executions), 0),
            avg_duration_ms =
                SUM(qsrs.avg_duration_ms * qsrs.count_executions) /
                    NULLIF(SUM(qsrs.count_executions), 0),
            max_dop =
                MAX(qsrs.max_dop)
        FROM #query_store_runtime_stats AS qsrs
        GROUP BY
            qsrs.database_id,
            qsrs.plan_id
    ) AS rs
      ON  rs.database_id = qsp.database_id
      AND rs.plan_id = qsp.plan_id
    OPTION(RECOMPILE, MAXDOP 1/*sp_QuickieStore own statement*/);

    IF @troubleshoot_performance = 1
    BEGIN
        SET STATISTICS XML OFF;

        EXECUTE sys.sp_executesql
            @troubleshoot_update,
          N'@current_table nvarchar(100)',
            @current_table;

        EXECUTE sys.sp_executesql
            @troubleshoot_info,
          N'@sql nvarchar(max),
            @current_table nvarchar(100)',
            @pp_troubleshoot_sql,
            @current_table;
    END;

    /*
    Shred the statements: one row per QueryPlan. A StmtSimple has one, a StmtCursor has one per phase
    (populate, fetch, refresh), and the IF condition of a StmtCond has one. Rule 0 only fires for a
    plan that has none. qp_id counts the QueryPlans of a statement; each is copied out on its own
    so the passes below read one QueryPlan at a time.
    The statement kind comes from local-name() and each kind reads only its own path to its QueryPlans:
    a self:: test on every statement, the three paths on every statement and a trip up to the parent
    for OperationType each read the whole plan again.
    */
    SELECT
        @current_table = 'plan parsing: shredding statements';

    IF @troubleshoot_performance = 1
    BEGIN
        EXECUTE sys.sp_executesql
            @troubleshoot_insert,
          N'@current_table nvarchar(100)',
            @current_table;

        SET STATISTICS XML ON;
    END;

    WITH XMLNAMESPACES
    (
        DEFAULT N'http://schemas.microsoft.com/sqlserver/2004/07/showplan'
    )
    INSERT
        #plan_statements
    WITH
        (TABLOCK)
    (
        database_id,
        plan_id,
        stmt_id,
        qp_id,
        stmt_type,
        plan_guide_name,
        operation_type,
        non_parallel_reason,
        qp_xml
    )
    SELECT
        ppx.database_id,
        ppx.plan_id,
        stmt_id =
            ISNULL(sv.stmt_id, 0),
        qp_id =
            ROW_NUMBER() OVER
            (
                PARTITION BY
                    ppx.database_id,
                    ppx.plan_id,
                    ISNULL(sv.stmt_id, 0)
                ORDER BY
                    qv.operation_type
            ),
        sv.stmt_type,
        sv.plan_guide_name,
        qv.operation_type,
        qv.non_parallel_reason,
        qv.qp_xml
    FROM #plan_parsing_xml AS ppx
    CROSS APPLY ppx.plan_xml.nodes(N'//Statements/*') AS s (stmt)
    CROSS APPLY
    (
        /* Read each attribute once; each .value() call is its own XML reader */
        SELECT
            stmt_kind =
                s.stmt.value(N'local-name(.)', N'nvarchar(60)'),
            stmt_id =
                s.stmt.value(N'(@StatementId)[1]', N'integer'),
            stmt_type =
                s.stmt.value(N'(@StatementType)[1]', N'nvarchar(60)'),
            plan_guide_name =
                s.stmt.value(N'(@PlanGuideName)[1]', N'nvarchar(400)')
    ) AS sv
    CROSS APPLY
    (
        SELECT
            operation_type =
                CONVERT(nvarchar(60), NULL),
            non_parallel_reason =
                q.qp.value(N'(@NonParallelPlanReason)[1]', N'nvarchar(200)'),
            qp_xml =
                q.qp.query(N'.')
        FROM s.stmt.nodes(N'QueryPlan') AS q (qp)
        WHERE sv.stmt_kind = N'StmtSimple'

        UNION ALL

        SELECT
            operation_type =
                CONVERT(nvarchar(60), NULL),
            non_parallel_reason =
                q.qp.value(N'(@NonParallelPlanReason)[1]', N'nvarchar(200)'),
            qp_xml =
                q.qp.query(N'.')
        FROM s.stmt.nodes(N'Condition/QueryPlan') AS q (qp)
        WHERE sv.stmt_kind = N'StmtCond'

        UNION ALL

        SELECT
            operation_type =
                o.op.value(N'(@OperationType)[1]', N'nvarchar(60)'),
            non_parallel_reason =
                q.qp.value(N'(@NonParallelPlanReason)[1]', N'nvarchar(200)'),
            qp_xml =
                q.qp.query(N'.')
        FROM s.stmt.nodes(N'CursorPlan/Operation') AS o (op)
        CROSS APPLY o.op.nodes(N'QueryPlan') AS q (qp)
        WHERE sv.stmt_kind = N'StmtCursor'
    ) AS qv
    WHERE ppx.plan_state = 0
    OPTION(RECOMPILE, MAXDOP 1/*sp_QuickieStore own statement*/);

    IF @troubleshoot_performance = 1
    BEGIN
        SET STATISTICS XML OFF;

        EXECUTE sys.sp_executesql
            @troubleshoot_update,
          N'@current_table nvarchar(100)',
            @current_table;

        EXECUTE sys.sp_executesql
            @troubleshoot_info,
          N'@sql nvarchar(max),
            @current_table nvarchar(100)',
            @pp_troubleshoot_sql,
            @current_table;
    END;

    /*
    Shred the operators. Reading every property of every operator is slow
    (a child path or a trip up to the parent costs far more than an attribute),
    so the first pass reads only attributes. The properties that need a path are read in
    small passes that only visit the operators they are about.
    */
    SELECT
        @current_table = 'plan parsing: shredding operators';

    IF @troubleshoot_performance = 1
    BEGIN
        EXECUTE sys.sp_executesql
            @troubleshoot_insert,
          N'@current_table nvarchar(100)',
            @current_table;

        SET STATISTICS XML ON;
    END;

    WITH XMLNAMESPACES
    (
        DEFAULT N'http://schemas.microsoft.com/sqlserver/2004/07/showplan'
    )
    INSERT
        #plan_operators
    WITH
        (TABLOCK)
    (
        database_id,
        plan_id,
        stmt_id,
        qp_id,
        node_id,
        physical_op,
        logical_op,
        est_rows,
        table_cardinality,
        exec_mode,
        is_bulk_load
    )
    SELECT
        ps.database_id,
        ps.plan_id,
        ps.stmt_id,
        ps.qp_id,
        ov.node_id,
        ov.physical_op,
        ov.logical_op,
        ov.est_rows,
        tc.table_cardinality,
        ov.exec_mode,
        bl.is_bulk_load
    FROM #plan_statements AS ps
    CROSS APPLY ps.qp_xml.nodes(N'.//RelOp') AS r (rel)
    CROSS APPLY
    (
        /* Read each attribute once; each .value() call is its own XML reader */
        SELECT
            node_id =
                r.rel.value(N'(@NodeId)[1]', N'integer'),
            physical_op =
                r.rel.value(N'(@PhysicalOp)[1]', N'nvarchar(60)'),
            logical_op =
                r.rel.value(N'(@LogicalOp)[1]', N'nvarchar(60)'),
            est_rows =
                r.rel.value(N'(@EstimateRows)[1]', N'float'),
            exec_mode =
                r.rel.value(N'(@EstimatedExecutionMode)[1]', N'nvarchar(10)')
    ) AS ov
    /*
    An attribute the operator does not have makes .value() read the operator's whole subtree,
    so TableCardinality is only read from the scans, seeks and lookups that carry it
    */
    OUTER APPLY
    (
        SELECT
            table_cardinality =
                r.rel.value(N'(@TableCardinality)[1]', N'float')
        WHERE ov.physical_op LIKE N'%Scan%'
        OR    ov.physical_op LIKE N'%Seek%'
        OR    ov.physical_op LIKE N'%Lookup%'
    ) AS tc
    /* BULK INSERT, bcp and OPENROWSET(BULK ...) read their file as a Remote Scan on STREAM, with no remote source */
    OUTER APPLY
    (
        SELECT
            is_bulk_load =
                r.rel.exist(N'RemoteScan[@RemoteObject = "STREAM"][empty(@RemoteSource)]')
        WHERE ov.physical_op = N'Remote Scan'
    ) AS bl
    OPTION(RECOMPILE, MAXDOP 1/*sp_QuickieStore own statement*/);

    CREATE CLUSTERED INDEX
        c
    ON #plan_operators
    (
        database_id,
        plan_id,
        stmt_id,
        qp_id,
        node_id
    );

    /*
    Objects: one row per object under an operator (a wide DML operator lists one per index).
    The objects are read from their operator, not the other way round: a trip up to the
    parent (../../@NodeId) from every Object cost more than the rest of this pass.
    */
    WITH XMLNAMESPACES
    (
        DEFAULT N'http://schemas.microsoft.com/sqlserver/2004/07/showplan'
    )
    INSERT
        #plan_objects
    WITH
        (TABLOCK)
    (
        database_id,
        plan_id,
        stmt_id,
        qp_id,
        node_id,
        obj_database,
        obj_schema,
        obj_table,
        obj_index,
        obj_storage,
        obj_alias
    )
    SELECT
        ps.database_id,
        ps.plan_id,
        ps.stmt_id,
        ps.qp_id,
        rv.node_id,
        obv.obj_database,
        obv.obj_schema,
        obv.obj_table,
        obv.obj_index,
        obv.obj_storage,
        obv.obj_alias
    FROM #plan_statements AS ps
    CROSS APPLY ps.qp_xml.nodes(N'.//RelOp[*/Object]') AS r (rel)
    CROSS APPLY
    (
        SELECT
            node_id =
                r.rel.value(N'(@NodeId)[1]', N'integer')
    ) AS rv
    CROSS APPLY r.rel.nodes(N'*/Object') AS ob (obj)
    CROSS APPLY
    (
        SELECT
            obj_database =
                ob.obj.value(N'(@Database)[1]', N'nvarchar(258)'),
            obj_schema =
                ob.obj.value(N'(@Schema)[1]', N'nvarchar(258)'),
            obj_table =
                ob.obj.value(N'(@Table)[1]', N'nvarchar(258)'),
            obj_index =
                ob.obj.value(N'(@Index)[1]', N'nvarchar(258)'),
            obj_storage =
                ob.obj.value(N'(@Storage)[1]', N'nvarchar(60)'),
            obj_alias =
                ob.obj.value(N'(@Alias)[1]', N'nvarchar(258)')
    ) AS obv
    WHERE rv.node_id IS NOT NULL
    OPTION(RECOMPILE, MAXDOP 1/*sp_QuickieStore own statement*/);

    /*
    Give each operator the first object it touches
    */
    UPDATE
        po
    SET
        po.obj_database = po2.obj_database,
        po.obj_schema = po2.obj_schema,
        po.obj_table = po2.obj_table,
        po.obj_index = po2.obj_index,
        po.obj_storage = po2.obj_storage,
        po.obj_alias = po2.obj_alias
    FROM #plan_operators AS po
    CROSS APPLY
    (
        SELECT TOP (1)
            pob.*
        FROM #plan_objects AS pob
        WHERE pob.database_id = po.database_id
        AND   pob.plan_id = po.plan_id
        AND   pob.stmt_id = po.stmt_id
        AND   pob.qp_id = po.qp_id
        AND   pob.node_id = po.node_id
        ORDER BY
            pob.obj_index
    ) AS po2
    OPTION(RECOMPILE/*sp_QuickieStore own statement*/);

    /*
    Mark the scans: row store scans only, not columnstore, and not the system objects in schema sys
    */
    UPDATE
        po
    SET
        po.is_scan = 1
    FROM #plan_operators AS po
    WHERE po.physical_op IN (N'Clustered Index Scan', N'Index Scan', N'Table Scan')
    AND   ISNULL(po.obj_storage, N'') <> N'ColumnStore'
    AND   ISNULL(po.obj_schema, N'') <> N'[sys]'
    OPTION(RECOMPILE/*sp_QuickieStore own statement*/);

    /*
    Which operators the plans have at all. The procedure is WITH RECOMPILE, so every statement
    below compiles on every call, and the xml statements take 20 to 120 ms each to compile.
    A pass or a rule that reads an operator no plan has cannot return a row, so it is skipped.
    */
    SELECT
        @pp_has_anti_join =
            ISNULL(MAX(CASE WHEN po.logical_op IN (N'Left Anti Semi Join', N'Right Anti Semi Join') THEN 1 ELSE 0 END), 0),
        @pp_has_lasj =
            ISNULL(MAX(CASE WHEN po.logical_op = N'Left Anti Semi Join' THEN 1 ELSE 0 END), 0),
        @pp_has_merge_join =
            ISNULL(MAX(CASE WHEN po.physical_op = N'Merge Join' THEN 1 ELSE 0 END), 0),
        @pp_has_top =
            ISNULL(MAX(CASE WHEN po.physical_op = N'Top' OR po.logical_op = N'TopN Sort' THEN 1 ELSE 0 END), 0),
        @pp_has_eager_index_spool =
            ISNULL(MAX(CASE WHEN po.physical_op = N'Index Spool' AND po.logical_op = N'Eager Spool' THEN 1 ELSE 0 END), 0),
        @pp_has_nested_loops =
            ISNULL(MAX(CASE WHEN po.physical_op = N'Nested Loops' THEN 1 ELSE 0 END), 0)
    FROM #plan_operators AS po
    OPTION(RECOMPILE/*sp_QuickieStore own statement*/);

    /*
    Parents and children: one row per operator under an operator.
    The first child has child_ordinal 1 (NodeIds count up in plan order, so the children sort by NodeId).
    Listing the children of an operator reads its whole subtree, so this is the most expensive pass.
    Only the statements a rule reads edges for are opened: a Top or TopN Sort (rule 12), an anti semi
    join (rule 5), a table variable scan estimated at one row (rule 14), and a large scan in a plan
    with a Nested Loops join (rule 18). A new rule that reads #plan_edges has to be added here.
    */
    WITH XMLNAMESPACES
    (
        DEFAULT N'http://schemas.microsoft.com/sqlserver/2004/07/showplan'
    )
    INSERT
        #plan_edges
    WITH
        (TABLOCK)
    (
        database_id,
        plan_id,
        stmt_id,
        qp_id,
        parent_node_id,
        child_node_id,
        child_ordinal
    )
    SELECT
        ps.database_id,
        ps.plan_id,
        ps.stmt_id,
        ps.qp_id,
        pv.parent_node_id,
        cv.child_node_id,
        child_ordinal =
            ROW_NUMBER() OVER
            (
                PARTITION BY
                    ps.database_id,
                    ps.plan_id,
                    ps.stmt_id,
                    ps.qp_id,
                    pv.parent_node_id
                ORDER BY
                    cv.child_node_id
            )
    FROM
    (
        SELECT
            ps0.*
        FROM #plan_statements AS ps0
        WHERE EXISTS
              (
                  SELECT
                      1/0
                  FROM #plan_operators AS eo
                  WHERE eo.database_id = ps0.database_id
                  AND   eo.plan_id = ps0.plan_id
                  AND   eo.stmt_id = ps0.stmt_id
                  AND   eo.qp_id = ps0.qp_id
                  AND
                  (
                       eo.physical_op = N'Top'
                    OR eo.logical_op IN (N'TopN Sort', N'Left Anti Semi Join')
                    OR
                      (
                          eo.is_scan = 1
                      AND LEFT(eo.obj_table, 2) = N'[@'
                      AND eo.est_rows = 1
                      )
                  )
              )
        OR
        (
            EXISTS
            (
                SELECT
                    1/0
                FROM #plan_operators AS eo
                WHERE eo.database_id = ps0.database_id
                AND   eo.plan_id = ps0.plan_id
                AND   eo.stmt_id = ps0.stmt_id
                AND   eo.qp_id = ps0.qp_id
                AND   eo.is_scan = 1
                AND   eo.table_cardinality >= @pp_scan_rows
            )
        AND EXISTS
            (
                SELECT
                    1/0
                FROM #plan_operators AS eo
                WHERE eo.database_id = ps0.database_id
                AND   eo.plan_id = ps0.plan_id
                AND   eo.stmt_id = ps0.stmt_id
                AND   eo.qp_id = ps0.qp_id
                AND   eo.physical_op = N'Nested Loops'
            )
        )
    ) AS ps
    CROSS APPLY ps.qp_xml.nodes(N'.//RelOp[*/RelOp]') AS p (rel)
    CROSS APPLY
    (
        SELECT
            parent_node_id =
                p.rel.value(N'(@NodeId)[1]', N'integer')
    ) AS pv
    CROSS APPLY p.rel.nodes(N'*/RelOp') AS c (rel)
    CROSS APPLY
    (
        SELECT
            child_node_id =
                c.rel.value(N'(@NodeId)[1]', N'integer')
    ) AS cv
    OPTION(RECOMPILE, MAXDOP 1/*sp_QuickieStore own statement*/);

    CREATE CLUSTERED INDEX
        c
    ON #plan_edges
    (
        database_id,
        plan_id,
        stmt_id,
        qp_id,
        parent_node_id,
        child_node_id
    );

    /*
    Predicates: only for the operators the rules look at (scans, filters, anti semi joins) that have one.
    The operator is picked with attribute tests, which are cheap. Each predicate is copied out once into
    a small xml column; the text and the flags are then read from that copy, not from the whole plan.
    Two things cost more than the rest of the pass, so they are not done here: a test for the predicate
    in the path (the copy is made anyway, and an empty copy is dropped instead), and a read of
    StartupExpression from operators that are not a Filter (a missing attribute reads the whole subtree).
    */
    WITH XMLNAMESPACES
    (
        DEFAULT N'http://schemas.microsoft.com/sqlserver/2004/07/showplan'
    )
    INSERT
        #plan_predicates
    WITH
        (TABLOCK)
    (
        database_id,
        plan_id,
        stmt_id,
        qp_id,
        node_id,
        startup_expr,
        pred_xml
    )
    SELECT
        ps.database_id,
        ps.plan_id,
        ps.stmt_id,
        ps.qp_id,
        pv.node_id,
        su.startup_expr,
        pq.pred_xml
    FROM #plan_statements AS ps
    CROSS APPLY ps.qp_xml.nodes
    (
        N'.//RelOp[@PhysicalOp = ("Clustered Index Scan", "Index Scan", "Table Scan", "Filter") or @LogicalOp = "Left Anti Semi Join"]'
    ) AS r (rel)
    CROSS APPLY
    (
        SELECT
            node_id =
                r.rel.value(N'(@NodeId)[1]', N'integer'),
            physical_op =
                r.rel.value(N'(@PhysicalOp)[1]', N'nvarchar(60)')
    ) AS pv
    CROSS APPLY
    (
        SELECT
            pred_xml =
                r.rel.query(N'*/*[self::Predicate or self::ProbeResidual]')
    ) AS pq
    OUTER APPLY
    (
        SELECT
            startup_expr =
                r.rel.value(N'(Filter/@StartupExpression)[1]', N'bit')
        WHERE pv.physical_op = N'Filter'
    ) AS su
    WHERE pq.pred_xml.exist(N'*') = 1
    OPTION(RECOMPILE, MAXDOP 1/*sp_QuickieStore own statement*/);

    /*
    The flags look for a function, an implicit conversion, a CASE or COALESCE around a column,
    or a LIKE that starts with a wildcard. Only columns of a real table count: a column
    reference with no database (a system view) or in schema sys is left out. A table variable
    column has no database either, but it is a real table, so a table name that starts with @ counts.
    The function, conversion and CASE flags also want a column of the object the operator reads
    (same database, schema, table and alias): on the inner side of a join the predicate can wrap
    another table's column, which does not stop a seek. A Filter reads no object, so its flags are 0.
    pred_expr_col marks a predicate that reads a column another operator computed (an Expr, not a
    parameter or variable, and not the bitmap a PROBE reads): a Filter on it cannot move down to a scan.
    */
    WITH XMLNAMESPACES
    (
        DEFAULT N'http://schemas.microsoft.com/sqlserver/2004/07/showplan'
    )
    UPDATE
        pp
    SET
        pp.pred_text =
            pt.pred_text,
        pp.pred_intrinsic =
            pp.pred_xml.exist(N'Predicate//Intrinsic[lower-case(@FunctionName) != "like"][lower-case(@FunctionName) != "probe"][.//ColumnReference[@Table = sql:column("so.obj_table") or @Table = sql:column("so.obj_table_variable")][@Alias = sql:column("so.obj_alias") or empty(@Alias) and sql:column("so.obj_alias") = ""][empty(@Schema) or @Schema = sql:column("so.obj_schema")][empty(@Database) or @Database = sql:column("so.obj_database")][@Database or substring(@Table, 1, 1) = "@" or substring(@Table, 1, 1) = "#" or substring(@Table, 1, 2) = "[@"][not(@Schema = "[sys]")]]'),
        pp.pred_convert =
            pp.pred_xml.exist(N'Predicate//Convert[@Implicit = "1"][.//ColumnReference[@Table = sql:column("so.obj_table") or @Table = sql:column("so.obj_table_variable")][@Alias = sql:column("so.obj_alias") or empty(@Alias) and sql:column("so.obj_alias") = ""][empty(@Schema) or @Schema = sql:column("so.obj_schema")][empty(@Database) or @Database = sql:column("so.obj_database")][@Database or substring(@Table, 1, 1) = "@" or substring(@Table, 1, 1) = "#" or substring(@Table, 1, 2) = "[@"][not(@Schema = "[sys]")]]'),
        pp.pred_if =
            pp.pred_xml.exist(N'Predicate//IF[.//ColumnReference[@Table = sql:column("so.obj_table") or @Table = sql:column("so.obj_table_variable")][@Alias = sql:column("so.obj_alias") or empty(@Alias) and sql:column("so.obj_alias") = ""][empty(@Schema) or @Schema = sql:column("so.obj_schema")][empty(@Database) or @Database = sql:column("so.obj_database")][@Database or substring(@Table, 1, 1) = "@" or substring(@Table, 1, 1) = "#" or substring(@Table, 1, 2) = "[@"][not(@Schema = "[sys]")]]'),
        /* a constant pattern, or one that starts with a % literal and goes on with a variable or column */
        pp.pred_like_lead =
            CASE
                WHEN pp.pred_xml.exist(N'Predicate//Intrinsic[@FunctionName = "like"][ScalarOperator[2]/Const[substring(@ConstValue, 1, 3) = "N''%" or substring(@ConstValue, 1, 2) = "''%"]]') = 1
                OR   pt.pred_text LIKE N'% like ''[%]%'
                OR   pt.pred_text LIKE N'% like N''[%]%'
                OR   pt.pred_text LIKE N'% like concat(''[%]%'
                OR   pt.pred_text LIKE N'% like concat(N''[%]%'
                OR   lv.like_value LIKE N'''[%]%'
                OR   lv.like_value LIKE N'N''[%]%'
                OR   lv.like_value LIKE N'concat(''[%]%'
                OR   lv.like_value LIKE N'concat(N''[%]%'
                THEN 1
                ELSE 0
            END,
        /* CAST, CONVERT or TRY_CAST written in the query: conversions that can still seek are taken out below */
        pp.pred_cast =
            pp.pred_xml.exist(N'Predicate//Convert[@Implicit = "0"][.//ColumnReference[@Table = sql:column("so.obj_table") or @Table = sql:column("so.obj_table_variable")][@Alias = sql:column("so.obj_alias") or empty(@Alias) and sql:column("so.obj_alias") = ""][empty(@Schema) or @Schema = sql:column("so.obj_schema")][empty(@Database) or @Database = sql:column("so.obj_database")][@Database or substring(@Table, 1, 1) = "@" or substring(@Table, 1, 1) = "#" or substring(@Table, 1, 2) = "[@"][not(@Schema = "[sys]")]]'),
        pp.pred_base_col =
            pp.pred_xml.exist(N'Predicate//ColumnReference[@Table][@Database or substring(@Table, 1, 1) = "@" or substring(@Table, 1, 1) = "#" or substring(@Table, 1, 2) = "[@"][not(@Schema = "[sys]")]'),
        pp.pred_expr_col =
            pp.pred_xml.exist(N'Predicate//ColumnReference[not(@Table)][not(substring(@Column, 1, 1) = "@")][not(substring(@Column, 1, 10) = "Opt_Bitmap")]'),
        /* the whole predicate is a bitmap probe, or every part of its top level AND is one */
        pp.pred_bitmap_only =
            pp.pred_xml.exist(N'Predicate/ScalarOperator[Intrinsic[@FunctionName = "PROBE"] or Logical[@Operation = "AND"] and empty(Logical/ScalarOperator[empty(Intrinsic[@FunctionName = "PROBE"])])]')
    FROM #plan_predicates AS pp
    JOIN #plan_operators AS po
      ON  po.database_id = pp.database_id
      AND po.plan_id = pp.plan_id
      AND po.stmt_id = pp.stmt_id
      AND po.qp_id = pp.qp_id
      AND po.node_id = pp.node_id
    CROSS APPLY
    (
        SELECT
            pred_text =
                pp.pred_xml.value(N'(*/ScalarOperator/@ScalarString)[1]', N'nvarchar(4000)')
    ) AS pt
    CROSS APPLY
    (
        SELECT
            convert_at = CHARINDEX(N' like CONVERT_IMPLICIT(', pt.pred_text)
    ) AS lc
    CROSS APPLY
    (
        /* the pattern inside the conversion that SQL Server put around it */
        SELECT
            like_value =
                CASE
                    WHEN lc.convert_at > 0
                    THEN SUBSTRING(pt.pred_text, CHARINDEX(N',', pt.pred_text, lc.convert_at) + 1, 4000)
                END
    ) AS lv
    CROSS APPLY
    (
        SELECT
            obj_database = ISNULL(po.obj_database, N''),
            obj_schema = ISNULL(po.obj_schema, N''),
            obj_table = ISNULL(po.obj_table, N''),
            /* A column of a table variable names it without the brackets the object has */
            obj_table_variable =
                CASE
                    WHEN po.obj_table LIKE N'[[][@#]%'
                    THEN SUBSTRING(po.obj_table, 2, LEN(po.obj_table) - 2)
                    ELSE N''
                END,
            obj_alias = ISNULL(po.obj_alias, N'')
    ) AS so
    OPTION(RECOMPILE/*sp_QuickieStore own statement*/);

    UPDATE
        po
    SET
        po.startup_expr = ISNULL(pp.startup_expr, 0),
        po.pred_text = pp.pred_text,
        po.pred_intrinsic = pp.pred_intrinsic,
        po.pred_convert = pp.pred_convert,
        po.pred_if = pp.pred_if,
        po.pred_like_lead = pp.pred_like_lead,
        po.pred_base_col = pp.pred_base_col,
        po.pred_expr_col = pp.pred_expr_col,
        po.pred_bitmap_only = pp.pred_bitmap_only,
        po.pred_cast = pp.pred_cast
    FROM #plan_operators AS po
    JOIN #plan_predicates AS pp
      ON  pp.database_id = po.database_id
      AND pp.plan_id = po.plan_id
      AND pp.stmt_id = po.stmt_id
      AND pp.qp_id = po.qp_id
      AND pp.node_id = po.node_id
    WHERE pp.pred_text IS NOT NULL
    OPTION(RECOMPILE/*sp_QuickieStore own statement*/);

    /*
    LIKE with a pattern that SQL Server computed somewhere else in the plan (an Expr):
    it starts with a wildcard when the text of the Expr starts with a % literal
    */
    WITH XMLNAMESPACES
    (
        DEFAULT N'http://schemas.microsoft.com/sqlserver/2004/07/showplan'
    )
    UPDATE
        po
    SET
        po.pred_like_lead = 1
    FROM #plan_operators AS po
    JOIN #plan_statements AS ps
      ON  ps.database_id = po.database_id
      AND ps.plan_id = po.plan_id
      AND ps.stmt_id = po.stmt_id
      AND ps.qp_id = po.qp_id
    CROSS APPLY
    (
        SELECT
            expr_start =
                CASE
                    WHEN CHARINDEX(N' like [Expr', po.pred_text) > 0
                    THEN CHARINDEX(N' like [Expr', po.pred_text) + 7
                    /* past the ,[ of like CONVERT_IMPLICIT(type,[Expr */
                    ELSE CHARINDEX(N',', po.pred_text, CHARINDEX(N' like CONVERT_IMPLICIT(', po.pred_text)) + 2
                END
    ) AS a
    CROSS APPLY
    (
        SELECT
            expr_name =
                SUBSTRING(po.pred_text, a.expr_start, NULLIF(CHARINDEX(N']', po.pred_text, a.expr_start), 0) - a.expr_start)
    ) AS x
    WHERE po.is_scan = 1
    AND   po.pred_like_lead = 0
    AND
    (
         po.pred_text LIKE N'% like [[]Expr[0-9]%]%'
      OR po.pred_text LIKE N'% like CONVERT[_]IMPLICIT(%,[[]Expr[0-9]%]%'
    )
    AND   ps.qp_xml.exist(N'.//DefinedValue[ColumnReference/@Column = sql:column("x.expr_name")]/ScalarOperator[substring(@ScalarString, 1, 2) = "''%" or substring(@ScalarString, 1, 3) = "N''%" or substring(@ScalarString, 1, 17) = "CONVERT_IMPLICIT(" and (contains(@ScalarString, "),''%") or contains(@ScalarString, "),N''%"))]') = 1
    OPTION(RECOMPILE/*sp_QuickieStore own statement*/);

    /*
    A written CAST, CONVERT or TRY_CAST does not stop a seek for every pair of types, such as
    datetime to date or int to bigint. The plan has no column types, so they are read from the database.
    With @get_all_databases = 1 the plans come from many databases, so each one is read in turn.
    */
    SET @pp_database_cursor =
        CURSOR
        LOCAL
        STATIC
        FORWARD_ONLY
        READ_ONLY
    FOR
    SELECT DISTINCT
        po.database_id
    FROM #plan_operators AS po
    WHERE po.is_scan = 1
    AND   po.pred_cast = 1;

    OPEN @pp_database_cursor;

    FETCH NEXT
    FROM @pp_database_cursor
    INTO @pp_database_id;

    WHILE @@FETCH_STATUS = 0
    BEGIN
        SELECT
            @pp_database_name_quoted = QUOTENAME(DB_NAME(@pp_database_id));

        SELECT
            @pp_sql = CONVERT(nvarchar(max), N'') +
            N'
WITH XMLNAMESPACES
(
    DEFAULT N''http://schemas.microsoft.com/sqlserver/2004/07/showplan''
)
UPDATE
    po
SET
    po.pred_cast = 0
FROM #plan_operators AS po
JOIN #plan_predicates AS pp
  ON  pp.database_id = po.database_id
  AND pp.plan_id = po.plan_id
  AND pp.stmt_id = po.stmt_id
  AND pp.qp_id = po.qp_id
  AND pp.node_id = po.node_id
CROSS APPLY
(
    SELECT
        obj_database = ISNULL(po.obj_database, N''''),
        obj_schema = ISNULL(po.obj_schema, N''''),
        obj_table = ISNULL(po.obj_table, N''''),
        obj_table_variable =
            CASE
                WHEN po.obj_table LIKE N''[[][@#]%''
                THEN SUBSTRING(po.obj_table, 2, LEN(po.obj_table) - 2)
                ELSE N''''
            END,
        obj_alias = ISNULL(po.obj_alias, N'''')
) AS so
WHERE po.database_id = @database_id
AND   po.is_scan = 1
AND   po.pred_cast = 1
AND   NOT EXISTS
      (
          SELECT
              1/0
          FROM pp.pred_xml.nodes(N''Predicate//Convert[@Implicit = "0"]'') AS c (n)
          CROSS APPLY
          (
              SELECT
                  target_type = c.n.value(N''@DataType'', N''nvarchar(128)''),
                  target_bytes = c.n.value(N''@Length'', N''integer''),
                  /* NULL when the conversion is around an expression, which cannot seek */
                  column_name = c.n.value(N''(ScalarOperator/Identifier/ColumnReference/@Column)[1]'', N''nvarchar(128)'')
          ) AS v
          LEFT JOIN ' + @pp_database_name_quoted + N'.sys.columns AS sc
            /* OBJECT_ID opens the database in the name, so only the one being read is asked for */
            ON  sc.object_id =
                    OBJECT_ID
                    (
                        CASE
                            WHEN PARSENAME(po.obj_database, 1) COLLATE Latin1_General_BIN2 = DB_NAME(@database_id) COLLATE Latin1_General_BIN2
                            THEN po.obj_database + N''.'' + po.obj_schema + N''.'' + po.obj_table
                        END
                    )
            AND sc.name COLLATE Latin1_General_BIN2 = v.column_name
          LEFT JOIN ' + @pp_database_name_quoted + N'.sys.types AS t
            ON t.user_type_id = sc.system_type_id
          CROSS APPLY
          (
              SELECT
                  source_type = ISNULL(t.name COLLATE Latin1_General_BIN2, N'''')
          ) AS st
          WHERE c.n.exist(N''.//ColumnReference[@Table = sql:column("so.obj_table") or @Table = sql:column("so.obj_table_variable")][@Alias = sql:column("so.obj_alias") or empty(@Alias) and sql:column("so.obj_alias") = ""][empty(@Schema) or @Schema = sql:column("so.obj_schema")][empty(@Database) or @Database = sql:column("so.obj_database")][@Database or substring(@Table, 1, 1) = "@" or substring(@Table, 1, 1) = "#" or substring(@Table, 1, 2) = "[@"][not(@Schema = "[sys]")]'') = 1
          AND
          (
               v.column_name IS NULL
            OR NOT
               (
                   /* the pairs SQL Server can still seek through */
                   (
                       st.source_type IN (N''tinyint'', N''smallint'', N''int'', N''bigint'', N''decimal'', N''numeric'', N''money'', N''smallmoney'', N''float'', N''real'', N''bit'')
                   AND v.target_type IN (N''tinyint'', N''smallint'', N''int'', N''bigint'', N''decimal'', N''numeric'', N''money'', N''smallmoney'', N''float'', N''real'')
                   )
                OR (
                       st.source_type IN (N''date'', N''datetime'', N''datetime2'', N''smalldatetime'')
                   AND v.target_type IN (N''date'', N''datetime'', N''datetime2'', N''smalldatetime'', N''datetimeoffset'')
                   )
                OR (
                       st.source_type = v.target_type
                   AND v.target_type IN (N''datetimeoffset'', N''time'', N''bit'')
                   )
                   /* the same type and length as the column */
                OR (
                       st.source_type = v.target_type
                   AND ISNULL(v.target_bytes, sc.max_length) = sc.max_length
                   )
                OR (
                       st.source_type IN (N''char'', N''varchar'')
                   AND ISNULL(sc.collation_name, N'''') NOT LIKE N''SQL[_]%''
                   AND v.target_type IN (N''nchar'', N''nvarchar'')
                   AND v.target_bytes >= 2 * sc.max_length
                   )
                   /* a column of a temp table or table variable: only char and varchar never seek */
                OR (
                       st.source_type = N''''
                   AND v.target_type NOT IN (N''char'', N''varchar'')
                   )
               )
          )
      )
OPTION(RECOMPILE/*sp_QuickieStore own statement*/);';

        IF @debug = 1
        BEGIN
            /* PRINT cuts off at 4,000 characters for nvarchar, so print in chunks */
            PRINT LEN(@pp_sql);

            SELECT
                @pp_print_start = 1;

            WHILE @pp_print_start <= LEN(@pp_sql)
            BEGIN
                PRINT SUBSTRING(@pp_sql, @pp_print_start, 4000);

                SELECT
                    @pp_print_start += 4000;
            END;

            /* the MAXDOP query below prints in chunks too */
            SELECT
                @pp_print_start = 1;
        END;

        EXECUTE sys.sp_executesql
            @pp_sql,
          N'@database_id integer',
            @pp_database_id;

        FETCH NEXT
        FROM @pp_database_cursor
        INTO @pp_database_id;
    END;

    /*
    Rule 8 traces the computed values (Exprs) a Filter reads. Only the statements with a Filter whose
    predicate reads one are opened. Each part of the predicate (a condition of a top level AND, or the
    whole predicate) is read from the predicate copy, with the Exprs it reads. Each Expr the statement
    defines is read with where it comes from: an Aggregate (Stream Aggregate, Hash Match aggregate,
    Window Aggregate) or a Sequence (Sequence Project) in its definition, a table column in it, and the
    Exprs it is built from, so a Compute Scalar chain can be followed to its source.
    */
    SELECT
        @pp_has_expr_filter =
            CASE
                WHEN EXISTS
                     (
                         SELECT
                             1/0
                         FROM #plan_operators AS po
                         WHERE po.physical_op = N'Filter'
                         AND   po.startup_expr = 0
                         AND   po.pred_expr_col = 1
                     )
                THEN 1
                ELSE 0
            END;

    IF @pp_has_expr_filter = 1
    BEGIN
        WITH XMLNAMESPACES
        (
            DEFAULT N'http://schemas.microsoft.com/sqlserver/2004/07/showplan'
        )
        INSERT
            #plan_filter_parts
        WITH
            (TABLOCK)
        (
            database_id,
            plan_id,
            stmt_id,
            qp_id,
            node_id,
            part_ord,
            part_base_col,
            part_xml
        )
        SELECT
            pp.database_id,
            pp.plan_id,
            pp.stmt_id,
            pp.qp_id,
            pp.node_id,
            part_ord =
                ROW_NUMBER() OVER
                (
                    PARTITION BY
                        pp.database_id,
                        pp.plan_id,
                        pp.stmt_id,
                        pp.qp_id,
                        pp.node_id
                    ORDER BY
                        (SELECT NULL)
                ),
            part_base_col =
                pt.part.exist(N'.//ColumnReference[@Table][@Database or substring(@Table, 1, 1) = "@" or substring(@Table, 1, 1) = "#" or substring(@Table, 1, 2) = "[@"][not(@Schema = "[sys]")]'),
            part_xml =
                pt.part.query(N'.')
        FROM #plan_predicates AS pp
        JOIN #plan_operators AS po
          ON  po.database_id = pp.database_id
          AND po.plan_id = pp.plan_id
          AND po.stmt_id = pp.stmt_id
          AND po.qp_id = pp.qp_id
          AND po.node_id = pp.node_id
        CROSS APPLY pp.pred_xml.nodes
        (
            N'(Predicate/ScalarOperator[Logical/@Operation = "AND"]/Logical/ScalarOperator, Predicate/ScalarOperator[not(Logical/@Operation = "AND")])'
        ) AS pt (part)
        WHERE po.physical_op = N'Filter'
        AND   po.startup_expr = 0
        AND   po.pred_expr_col = 1
        OPTION(RECOMPILE, MAXDOP 1/*sp_QuickieStore own statement*/);

        WITH XMLNAMESPACES
        (
            DEFAULT N'http://schemas.microsoft.com/sqlserver/2004/07/showplan'
        )
        INSERT
            #plan_filter_part_exprs
        WITH
            (TABLOCK)
        (
            database_id,
            plan_id,
            stmt_id,
            qp_id,
            node_id,
            part_ord,
            expr_name
        )
        SELECT DISTINCT
            fp.database_id,
            fp.plan_id,
            fp.stmt_id,
            fp.qp_id,
            fp.node_id,
            fp.part_ord,
            expr_name =
                c.col.value(N'(@Column)[1]', N'sysname')
        FROM #plan_filter_parts AS fp
        CROSS APPLY fp.part_xml.nodes(N'.//ColumnReference[not(@Table)][not(substring(@Column, 1, 1) = "@")][not(substring(@Column, 1, 10) = "Opt_Bitmap")]') AS c (col)
        OPTION(RECOMPILE, MAXDOP 1/*sp_QuickieStore own statement*/);

        WITH XMLNAMESPACES
        (
            DEFAULT N'http://schemas.microsoft.com/sqlserver/2004/07/showplan'
        )
        INSERT
            #plan_expr_defs
        WITH
            (TABLOCK)
        (
            database_id,
            plan_id,
            stmt_id,
            qp_id,
            expr_name,
            is_agg,
            has_base,
            def_xml
        )
        SELECT
            ps.database_id,
            ps.plan_id,
            ps.stmt_id,
            ps.qp_id,
            expr_name = NULL,
            is_agg = 0,
            has_base = 0,
            def_xml = d.def.query(N'.')
        FROM
        (
            SELECT
                ps0.*
            FROM #plan_statements AS ps0
            WHERE EXISTS
                  (
                      SELECT
                          1/0
                      FROM #plan_filter_parts AS fp
                      WHERE fp.database_id = ps0.database_id
                      AND   fp.plan_id = ps0.plan_id
                      AND   fp.stmt_id = ps0.stmt_id
                      AND   fp.qp_id = ps0.qp_id
                  )
        ) AS ps
        CROSS APPLY ps.qp_xml.nodes(N'.//DefinedValue[ScalarOperator]') AS d (def)
        OPTION(RECOMPILE, MAXDOP 1/*sp_QuickieStore own statement*/);

        /*
        The name and the flags are read from the small copies: the same reads on the plans cost several times as much
        */
        WITH XMLNAMESPACES
        (
            DEFAULT N'http://schemas.microsoft.com/sqlserver/2004/07/showplan'
        )
        UPDATE
            xd
        SET
            xd.expr_name =
                xd.def_xml.value(N'(DefinedValue/ColumnReference/@Column)[1]', N'sysname'),
            xd.is_agg =
                xd.def_xml.exist(N'(DefinedValue/ScalarOperator/Aggregate, DefinedValue/ScalarOperator/Sequence)'),
            xd.has_base =
                xd.def_xml.exist(N'DefinedValue/ScalarOperator//ColumnReference[@Table][@Database or substring(@Table, 1, 1) = "@" or substring(@Table, 1, 1) = "#" or substring(@Table, 1, 2) = "[@"][not(@Schema = "[sys]")]')
        FROM #plan_expr_defs AS xd
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);

        DELETE
            xd
        FROM #plan_expr_defs AS xd
        WHERE xd.expr_name IS NULL
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);

        /*
        A join can output an Expr that no DefinedValue defines: the probe result of a semi join (Nested Loops
        names it in ProbeColumn and an empty DefinedValue; Merge Join only lists it in its OutputList).
        A batch mode Window Aggregate does the same for COUNT_BIG(*) OVER (...): its DefinedValues are empty.
        Only that operator can make such an Expr, so it counts as a result of the operator, like an aggregate:
        a Filter on it cannot run earlier.
        An Expr that an input RelOp also outputs is only passed through (a Constant Scan or Concatenation
        outputs the UnionNNNN columns of VALUES and UNION ALL without a DefinedValue), so it does not count.
        */
        WITH XMLNAMESPACES
        (
            DEFAULT N'http://schemas.microsoft.com/sqlserver/2004/07/showplan'
        )
        INSERT
            #plan_expr_defs
        WITH
            (TABLOCK)
        (
            database_id,
            plan_id,
            stmt_id,
            qp_id,
            expr_name,
            is_agg,
            has_base,
            def_xml
        )
        SELECT DISTINCT
            ps.database_id,
            ps.plan_id,
            ps.stmt_id,
            ps.qp_id,
            cn.expr_name,
            is_agg = 1,
            has_base = 0,
            def_xml = NULL
        FROM
        (
            SELECT
                ps0.*
            FROM #plan_statements AS ps0
            WHERE EXISTS
                  (
                      SELECT
                          1/0
                      FROM #plan_filter_parts AS fp
                      WHERE fp.database_id = ps0.database_id
                      AND   fp.plan_id = ps0.plan_id
                      AND   fp.stmt_id = ps0.stmt_id
                      AND   fp.qp_id = ps0.qp_id
                  )
            AND   EXISTS
                  (
                      SELECT
                          1/0
                      FROM #plan_operators AS jo
                      WHERE jo.database_id = ps0.database_id
                      AND   jo.plan_id = ps0.plan_id
                      AND   jo.stmt_id = ps0.stmt_id
                      AND   jo.qp_id = ps0.qp_id
                      AND   jo.physical_op IN (N'Nested Loops', N'Merge Join', N'Hash Match', N'Adaptive Join', N'Window Aggregate')
                  )
        ) AS ps
        CROSS APPLY ps.qp_xml.nodes(N'.//RelOp[@PhysicalOp = "Nested Loops" or @PhysicalOp = "Merge Join" or @PhysicalOp = "Hash Match" or @PhysicalOp = "Adaptive Join" or @PhysicalOp = "Window Aggregate"]') AS r (rel)
        CROSS APPLY r.rel.nodes(N'OutputList/ColumnReference[not(@Table)]') AS c (col)
        CROSS APPLY
        (
            SELECT
                expr_name =
                    c.col.value(N'(@Column)[1]', N'sysname')
        ) AS cn
        WHERE NOT EXISTS
              (
                  SELECT
                      1/0
                  FROM #plan_expr_defs AS xd
                  WHERE xd.database_id = ps.database_id
                  AND   xd.plan_id = ps.plan_id
                  AND   xd.stmt_id = ps.stmt_id
                  AND   xd.qp_id = ps.qp_id
                  AND   xd.expr_name = cn.expr_name
              )
        AND   r.rel.exist(N'*/RelOp/OutputList/ColumnReference[not(@Table)][@Column = sql:column("cn.expr_name")]') = 0
        OPTION(RECOMPILE, MAXDOP 1/*sp_QuickieStore own statement*/);

        WITH XMLNAMESPACES
        (
            DEFAULT N'http://schemas.microsoft.com/sqlserver/2004/07/showplan'
        )
        INSERT
            #plan_expr_refs
        WITH
            (TABLOCK)
        (
            database_id,
            plan_id,
            stmt_id,
            qp_id,
            expr_name,
            ref_name
        )
        SELECT DISTINCT
            xd.database_id,
            xd.plan_id,
            xd.stmt_id,
            xd.qp_id,
            xd.expr_name,
            ref_name =
                c.col.value(N'(@Column)[1]', N'sysname')
        FROM #plan_expr_defs AS xd
        CROSS APPLY xd.def_xml.nodes(N'DefinedValue/ScalarOperator//ColumnReference[not(@Table)][not(substring(@Column, 1, 1) = "@")][not(substring(@Column, 1, 10) = "Opt_Bitmap")]') AS c (col)
        /* an operator can pass an Expr on as itself ([Expr1018] = [Expr1018]); that is not a source */
        WHERE c.col.value(N'(@Column)[1]', N'sysname') <> xd.expr_name
        OPTION(RECOMPILE, MAXDOP 1/*sp_QuickieStore own statement*/);

        /*
        Follow the chains: an Expr built from an aggregate or window Expr is one too, and an Expr built
        from a table column (or from such an Expr) is a base Expr. The depth stops a runaway chain.
        */
        WITH
            chain
        (
            database_id,
            plan_id,
            stmt_id,
            qp_id,
            expr_name,
            expr_source,
            depth
        ) AS
        (
            SELECT DISTINCT
                xd.database_id,
                xd.plan_id,
                xd.stmt_id,
                xd.qp_id,
                xd.expr_name,
                expr_source =
                    CONVERT(varchar(4), 'agg'),
                depth = 0
            FROM #plan_expr_defs AS xd
            WHERE xd.is_agg = 1

            UNION ALL

            SELECT DISTINCT
                xd.database_id,
                xd.plan_id,
                xd.stmt_id,
                xd.qp_id,
                xd.expr_name,
                expr_source =
                    CONVERT(varchar(4), 'base'),
                depth = 0
            FROM #plan_expr_defs AS xd
            WHERE xd.has_base = 1

            UNION ALL

            SELECT
                er.database_id,
                er.plan_id,
                er.stmt_id,
                er.qp_id,
                er.expr_name,
                c.expr_source,
                depth = c.depth + 1
            FROM chain AS c
            JOIN #plan_expr_refs AS er
              ON  er.database_id = c.database_id
              AND er.plan_id = c.plan_id
              AND er.stmt_id = c.stmt_id
              AND er.qp_id = c.qp_id
              AND er.ref_name = c.expr_name
            WHERE c.depth < 32
        )
        INSERT
            #plan_expr_class
        WITH
            (TABLOCK)
        (
            database_id,
            plan_id,
            stmt_id,
            qp_id,
            expr_name,
            expr_source
        )
        SELECT DISTINCT
            c.database_id,
            c.plan_id,
            c.stmt_id,
            c.qp_id,
            c.expr_name,
            c.expr_source
        FROM chain AS c
        OPTION(RECOMPILE, MAXRECURSION 0, MAXDOP 1/*sp_QuickieStore own statement*/);

        /*
        A part reads an aggregate or window result when one of its Exprs is an agg Expr: it can only be
        checked after that operator. Any other part that reads a table column, directly or through
        an Expr, could have been checked earlier, so rule 8 counts it.
        */
        WITH XMLNAMESPACES
        (
            DEFAULT N'http://schemas.microsoft.com/sqlserver/2004/07/showplan'
        )
        UPDATE
            fp
        SET
            fp.part_agg =
                CASE
                    WHEN EXISTS
                         (
                             SELECT
                                 1/0
                             FROM #plan_filter_part_exprs AS fe
                             JOIN #plan_expr_class AS ec
                               ON  ec.database_id = fe.database_id
                               AND ec.plan_id = fe.plan_id
                               AND ec.stmt_id = fe.stmt_id
                               AND ec.qp_id = fe.qp_id
                               AND ec.expr_name = fe.expr_name
                               AND ec.expr_source = 'agg'
                             WHERE fe.database_id = fp.database_id
                             AND   fe.plan_id = fp.plan_id
                             AND   fe.stmt_id = fp.stmt_id
                             AND   fe.qp_id = fp.qp_id
                             AND   fe.node_id = fp.node_id
                             AND   fe.part_ord = fp.part_ord
                         )
                    THEN 1
                    ELSE 0
                END,
            fp.part_flag =
                CASE
                    WHEN EXISTS
                         (
                             SELECT
                                 1/0
                             FROM #plan_filter_part_exprs AS fe
                             JOIN #plan_expr_class AS ec
                               ON  ec.database_id = fe.database_id
                               AND ec.plan_id = fe.plan_id
                               AND ec.stmt_id = fe.stmt_id
                               AND ec.qp_id = fe.qp_id
                               AND ec.expr_name = fe.expr_name
                               AND ec.expr_source = 'agg'
                             WHERE fe.database_id = fp.database_id
                             AND   fe.plan_id = fp.plan_id
                             AND   fe.stmt_id = fp.stmt_id
                             AND   fe.qp_id = fp.qp_id
                             AND   fe.node_id = fp.node_id
                             AND   fe.part_ord = fp.part_ord
                         )
                    THEN 0
                    /* a bitmap probe is the optimizer's own filter, as in the PROBE-only test */
                    WHEN fp.part_xml.exist(N'ScalarOperator/Intrinsic[@FunctionName = "PROBE"]') = 1
                    THEN 0
                    WHEN fp.part_base_col = 1
                    THEN 1
                    WHEN EXISTS
                         (
                             SELECT
                                 1/0
                             FROM #plan_filter_part_exprs AS fe
                             JOIN #plan_expr_class AS ec
                               ON  ec.database_id = fe.database_id
                               AND ec.plan_id = fe.plan_id
                               AND ec.stmt_id = fe.stmt_id
                               AND ec.qp_id = fe.qp_id
                               AND ec.expr_name = fe.expr_name
                               AND ec.expr_source = 'base'
                             WHERE fe.database_id = fp.database_id
                             AND   fe.plan_id = fp.plan_id
                             AND   fe.stmt_id = fp.stmt_id
                             AND   fe.qp_id = fp.qp_id
                             AND   fe.node_id = fp.node_id
                             AND   fe.part_ord = fp.part_ord
                         )
                    THEN 1
                    ELSE 0
                END
        FROM #plan_filter_parts AS fp
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);

        /*
        A wide (per index) UPDATE or MERGE plan has a Filter the optimizer adds to test whether the index key
        changed (an Expr built from the old and the new value). It reads the rows a Split makes: the Split itself,
        a Table Spool over the Split, or the second Table Spool that reads that spool (its PrimaryNodeId).
        That check has no earlier place, so it does not count. Only the statements with a Split are opened.
        */
        WITH XMLNAMESPACES
        (
            DEFAULT N'http://schemas.microsoft.com/sqlserver/2004/07/showplan'
        )
        UPDATE
            fp
        SET
            fp.part_flag = 0
        FROM #plan_filter_parts AS fp
        JOIN #plan_statements AS ps
          ON  ps.database_id = fp.database_id
          AND ps.plan_id = fp.plan_id
          AND ps.stmt_id = fp.stmt_id
          AND ps.qp_id = fp.qp_id
        WHERE fp.part_flag = 1
        AND   EXISTS
              (
                  SELECT
                      1/0
                  FROM #plan_operators AS so
                  WHERE so.database_id = fp.database_id
                  AND   so.plan_id = fp.plan_id
                  AND   so.stmt_id = fp.stmt_id
                  AND   so.qp_id = fp.qp_id
                  AND   so.physical_op = N'Split'
              )
        AND   ps.qp_xml.exist
              (
                  N'.//RelOp[@PhysicalOp = "Filter"][@NodeId = sql:column("fp.node_id")]/Filter/RelOp
                      [
                          @PhysicalOp = "Split"
                       or (
                              @PhysicalOp = "Table Spool"
                          and (
                                  Spool/RelOp/@PhysicalOp = "Split"
                               or Spool/@PrimaryNodeId = //RelOp[@PhysicalOp = "Table Spool"][Spool/RelOp/@PhysicalOp = "Split"]/@NodeId
                              )
                          )
                      ]'
              ) = 1
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
    END;

    /*
    The NOT IN rule. A column that an operator tests with IS NULL, read from the predicate copies
    that mention IS NULL; and the columns the anti semi joins compare for equality (hash keys,
    merge join columns, or an equality in the predicate). The equality pass only opens the
    statements that have an anti semi join.
    */
    WITH XMLNAMESPACES
    (
        DEFAULT N'http://schemas.microsoft.com/sqlserver/2004/07/showplan'
    )
    INSERT
        #plan_anti_cols
    WITH
        (TABLOCK)
    (
        database_id,
        plan_id,
        stmt_id,
        qp_id,
        node_id,
        col_kind,
        col_ref
    )
    SELECT
        pp.database_id,
        pp.plan_id,
        pp.stmt_id,
        pp.qp_id,
        pp.node_id,
        col_kind = 'isnull',
        cv.col_ref
    FROM #plan_predicates AS pp
    CROSS APPLY pp.pred_xml.nodes(N'*//Compare[@CompareOp = "IS"][ScalarOperator[2]/Const[@ConstValue = "NULL"]]/ScalarOperator[1]/Identifier/ColumnReference[@Column]') AS c (col)
    CROSS APPLY
    (
        SELECT
            col_ref =
                ISNULL(c.col.value(N'(@Database)[1]', N'nvarchar(258)') + N'.', N'') +
                ISNULL(c.col.value(N'(@Schema)[1]', N'nvarchar(258)') + N'.', N'') +
                ISNULL(c.col.value(N'(@Table)[1]', N'nvarchar(258)') + N'.', N'') +
                QUOTENAME(c.col.value(N'(@Column)[1]', N'sysname'))
    ) AS cv
    WHERE pp.pred_text LIKE N'%IS NULL%'
    AND   cv.col_ref IS NOT NULL
    OPTION(RECOMPILE, MAXDOP 1/*sp_QuickieStore own statement*/);

    IF @pp_has_anti_join = 1
    BEGIN
        WITH XMLNAMESPACES
        (
            DEFAULT N'http://schemas.microsoft.com/sqlserver/2004/07/showplan'
        )
        INSERT
            #plan_anti_cols
        WITH
            (TABLOCK)
        (
            database_id,
            plan_id,
            stmt_id,
            qp_id,
            node_id,
            col_kind,
            col_ref
        )
        SELECT
            ps.database_id,
            ps.plan_id,
            ps.stmt_id,
            ps.qp_id,
            av.node_id,
            col_kind = 'eq',
            cv.col_ref
        FROM
        (
            SELECT
                ps0.*
            FROM #plan_statements AS ps0
            WHERE EXISTS
                  (
                      SELECT
                          1/0
                      FROM #plan_operators AS aj
                      WHERE aj.database_id = ps0.database_id
                      AND   aj.plan_id = ps0.plan_id
                      AND   aj.stmt_id = ps0.stmt_id
                      AND   aj.qp_id = ps0.qp_id
                      AND   aj.logical_op IN (N'Left Anti Semi Join', N'Right Anti Semi Join')
                  )
        ) AS ps
        CROSS APPLY ps.qp_xml.nodes(N'.//RelOp[@LogicalOp = "Left Anti Semi Join" or @LogicalOp = "Right Anti Semi Join"]') AS r (rel)
        CROSS APPLY
        (
            SELECT
                node_id =
                    r.rel.value(N'(@NodeId)[1]', N'integer')
        ) AS av
        CROSS APPLY r.rel.nodes
        (
            N'(*/*[self::HashKeysBuild or self::HashKeysProbe or self::InnerSideJoinColumns or self::OuterSideJoinColumns]//ColumnReference[@Column],
               */*[self::Predicate or self::ProbeResidual or self::Residual]//Compare[@CompareOp = "EQ"]/ScalarOperator//ColumnReference[@Column])'
        ) AS c (col)
        CROSS APPLY
        (
            SELECT
                col_ref =
                    ISNULL(c.col.value(N'(@Database)[1]', N'nvarchar(258)') + N'.', N'') +
                    ISNULL(c.col.value(N'(@Schema)[1]', N'nvarchar(258)') + N'.', N'') +
                    ISNULL(c.col.value(N'(@Table)[1]', N'nvarchar(258)') + N'.', N'') +
                    QUOTENAME(c.col.value(N'(@Column)[1]', N'sysname'))
        ) AS cv
        WHERE cv.col_ref IS NOT NULL
        OPTION(RECOMPILE, MAXDOP 1/*sp_QuickieStore own statement*/);
    END;

    /*
    The IS NULL test of a NOT IN is often an index seek: the seek's residual Predicate, or a seek key
    on the column with the value NULL. A merge join anti semi join keeps its test in Residual. The
    equality of a correlated NOT IN can also sit in a seek's Predicate. Only plans with an anti semi
    join are read, so most plans are never opened for this.
    */
    IF @pp_has_lasj = 1
    BEGIN
        WITH XMLNAMESPACES
        (
            DEFAULT N'http://schemas.microsoft.com/sqlserver/2004/07/showplan'
        )
        INSERT
            #plan_anti_cols
        WITH
            (TABLOCK)
        (
            database_id,
            plan_id,
            stmt_id,
            qp_id,
            node_id,
            col_kind,
            col_ref
        )
        SELECT
            ps.database_id,
            ps.plan_id,
            ps.stmt_id,
            ps.qp_id,
            sv.node_id,
            col_kind = 'isnull',
            cv.col_ref
        FROM
        (
            SELECT
                ps0.*
            FROM #plan_statements AS ps0
            WHERE EXISTS
                  (
                      SELECT
                          1/0
                      FROM #plan_operators AS aj
                      WHERE aj.database_id = ps0.database_id
                      AND   aj.plan_id = ps0.plan_id
                      AND   aj.stmt_id = ps0.stmt_id
                      AND   aj.qp_id = ps0.qp_id
                      AND   aj.logical_op = N'Left Anti Semi Join'
                  )
        ) AS ps
        CROSS APPLY ps.qp_xml.nodes(N'.//RelOp[@PhysicalOp = "Index Seek" or @PhysicalOp = "Clustered Index Seek" or @LogicalOp = "Left Anti Semi Join"]') AS r (rel)
        CROSS APPLY
        (
            SELECT
                node_id =
                    r.rel.value(N'(@NodeId)[1]', N'integer')
        ) AS sv
        CROSS APPLY r.rel.nodes
        (
            N'(*/*[self::Predicate or self::Residual]//Compare[@CompareOp = "IS"][ScalarOperator[2]/Const[@ConstValue = "NULL"]]/ScalarOperator[1]/Identifier/ColumnReference[@Column],
               */SeekPredicates//Prefix[@ScanType = "EQ"][RangeExpressions/ScalarOperator[1]/Const[@ConstValue = "NULL"]]/RangeColumns/ColumnReference[1][@Column],
               */SeekPredicates//Prefix[@ScanType = "EQ"][RangeExpressions/ScalarOperator[2]/Const[@ConstValue = "NULL"]]/RangeColumns/ColumnReference[2][@Column])'
        ) AS c (col)
        CROSS APPLY
        (
            SELECT
                col_ref =
                    ISNULL(c.col.value(N'(@Database)[1]', N'nvarchar(258)') + N'.', N'') +
                    ISNULL(c.col.value(N'(@Schema)[1]', N'nvarchar(258)') + N'.', N'') +
                    ISNULL(c.col.value(N'(@Table)[1]', N'nvarchar(258)') + N'.', N'') +
                    QUOTENAME(c.col.value(N'(@Column)[1]', N'sysname'))
        ) AS cv
        WHERE cv.col_ref IS NOT NULL
        OPTION(RECOMPILE, MAXDOP 1/*sp_QuickieStore own statement*/);
    END;

    IF @pp_has_lasj = 1
    BEGIN
        WITH XMLNAMESPACES
        (
            DEFAULT N'http://schemas.microsoft.com/sqlserver/2004/07/showplan'
        )
        INSERT
            #plan_anti_cols
        WITH
            (TABLOCK)
        (
            database_id,
            plan_id,
            stmt_id,
            qp_id,
            node_id,
            col_kind,
            col_ref
        )
        SELECT
            ps.database_id,
            ps.plan_id,
            ps.stmt_id,
            ps.qp_id,
            sv.node_id,
            col_kind = 'eq',
            cv.col_ref
        FROM
        (
            SELECT
                ps0.*
            FROM #plan_statements AS ps0
            WHERE EXISTS
                  (
                      SELECT
                          1/0
                      FROM #plan_operators AS aj
                      WHERE aj.database_id = ps0.database_id
                      AND   aj.plan_id = ps0.plan_id
                      AND   aj.stmt_id = ps0.stmt_id
                      AND   aj.qp_id = ps0.qp_id
                      AND   aj.logical_op = N'Left Anti Semi Join'
                  )
        ) AS ps
        CROSS APPLY ps.qp_xml.nodes(N'.//RelOp[@PhysicalOp = "Index Seek" or @PhysicalOp = "Clustered Index Seek"][*/Predicate]') AS r (rel)
        CROSS APPLY
        (
            SELECT
                node_id =
                    r.rel.value(N'(@NodeId)[1]', N'integer')
        ) AS sv
        CROSS APPLY r.rel.nodes
        (
            N'*/Predicate//Compare[@CompareOp = "EQ"]/ScalarOperator//ColumnReference[@Column]'
        ) AS c (col)
        CROSS APPLY
        (
            SELECT
                col_ref =
                    ISNULL(c.col.value(N'(@Database)[1]', N'nvarchar(258)') + N'.', N'') +
                    ISNULL(c.col.value(N'(@Schema)[1]', N'nvarchar(258)') + N'.', N'') +
                    ISNULL(c.col.value(N'(@Table)[1]', N'nvarchar(258)') + N'.', N'') +
                    QUOTENAME(c.col.value(N'(@Column)[1]', N'sysname'))
        ) AS cv
        WHERE cv.col_ref IS NOT NULL
        OPTION(RECOMPILE, MAXDOP 1/*sp_QuickieStore own statement*/);
    END;

    /*
    Lookups, many-to-many merge joins, Top (1) operators and eager index spools:
    found by the operator element or an attribute, so only the operators that matter are read.
    Every pass reads the whole of each plan it opens, so the merge join and Top passes only open
    the statements that have that operator in #plan_operators.
    */
    WITH XMLNAMESPACES
    (
        DEFAULT N'http://schemas.microsoft.com/sqlserver/2004/07/showplan'
    )
    INSERT
        #plan_specials
    WITH
        (TABLOCK)
    (
        database_id,
        plan_id,
        stmt_id,
        qp_id,
        node_id,
        special,
        pred_text,
        fetch_xml,
        pred_xml,
        obj_alias
    )
    SELECT
        ps.database_id,
        ps.plan_id,
        ps.stmt_id,
        ps.qp_id,
        lv.node_id,
        special = 'lookup',
        lv.pred_text,
        lv.fetch_xml,
        lv.pred_xml,
        lv.obj_alias
    FROM #plan_statements AS ps
    CROSS APPLY ps.qp_xml.nodes(N'.//IndexScan[@Lookup = "1"]') AS l (lk)
    CROSS APPLY
    (
        SELECT
            node_id =
                l.lk.value(N'(../@NodeId)[1]', N'integer'),
            pred_text =
                l.lk.value(N'(Predicate/ScalarOperator/@ScalarString)[1]', N'nvarchar(4000)'),
            fetch_xml =
                l.lk.query(N'DefinedValues'),
            pred_xml =
                l.lk.query(N'Predicate'),
            obj_alias =
                l.lk.value(N'(Object/@Alias)[1]', N'nvarchar(258)')
    ) AS lv
    OPTION(RECOMPILE, MAXDOP 1/*sp_QuickieStore own statement*/);

    SELECT
        @pp_has_lookup =
            CASE
                WHEN EXISTS
                     (
                         SELECT
                             1/0
                         FROM #plan_specials AS psp
                         WHERE psp.special = 'lookup'
                     )
                THEN 1
                ELSE 0
            END;

    IF @pp_has_merge_join = 1
    BEGIN
        WITH XMLNAMESPACES
        (
            DEFAULT N'http://schemas.microsoft.com/sqlserver/2004/07/showplan'
        )
        INSERT
            #plan_specials
        WITH
            (TABLOCK)
        (
            database_id,
            plan_id,
            stmt_id,
            qp_id,
            node_id,
            special
        )
        SELECT
            ps.database_id,
            ps.plan_id,
            ps.stmt_id,
            ps.qp_id,
            mv.node_id,
            special = 'm2m'
        FROM
        (
            SELECT
                ps0.*
            FROM #plan_statements AS ps0
            WHERE EXISTS
                  (
                      SELECT
                          1/0
                      FROM #plan_operators AS mj
                      WHERE mj.database_id = ps0.database_id
                      AND   mj.plan_id = ps0.plan_id
                      AND   mj.stmt_id = ps0.stmt_id
                      AND   mj.qp_id = ps0.qp_id
                      AND   mj.physical_op = N'Merge Join'
                  )
        ) AS ps
        CROSS APPLY ps.qp_xml.nodes(N'.//Merge[@ManyToMany = "1"]') AS m (mg)
        CROSS APPLY
        (
            SELECT
                node_id =
                    m.mg.value(N'(../@NodeId)[1]', N'integer')
        ) AS mv
        /* Leave out a join that reads system tables (schema sys) and no other table: nobody can index those */
        WHERE m.mg.exist(N'.//Object[@Schema = "[sys]"]') = 0
        OR    m.mg.exist(N'.//Object[@Database or substring(@Table, 1, 1) = "@" or substring(@Table, 1, 1) = "#" or substring(@Table, 1, 2) = "[@" or substring(@Table, 1, 2) = "[#"][not(@Schema = "[sys]")]') = 1
        OPTION(RECOMPILE, MAXDOP 1/*sp_QuickieStore own statement*/);
    END;

    IF @pp_has_top = 1
    BEGIN
        WITH XMLNAMESPACES
        (
            DEFAULT N'http://schemas.microsoft.com/sqlserver/2004/07/showplan'
        )
        INSERT
            #plan_specials
        WITH
            (TABLOCK)
        (
            database_id,
            plan_id,
            stmt_id,
            qp_id,
            node_id,
            special
        )
        SELECT
            ps.database_id,
            ps.plan_id,
            ps.stmt_id,
            ps.qp_id,
            tv.node_id,
            special = 'top1'
        FROM
        (
            SELECT
                ps0.*
            FROM #plan_statements AS ps0
            WHERE EXISTS
                  (
                      SELECT
                          1/0
                      FROM #plan_operators AS tp
                      WHERE tp.database_id = ps0.database_id
                      AND   tp.plan_id = ps0.plan_id
                      AND   tp.stmt_id = ps0.stmt_id
                      AND   tp.qp_id = ps0.qp_id
                      AND   tp.physical_op = N'Top'
                  )
        ) AS ps
        CROSS APPLY ps.qp_xml.nodes(N'.//RelOp[@PhysicalOp = "Top"][Top/TopExpression/ScalarOperator/Const[@ConstValue = "(1)" or @ConstValue = "1"]]') AS t (rel)
        CROSS APPLY
        (
            SELECT
                node_id =
                    t.rel.value(N'(@NodeId)[1]', N'integer')
        ) AS tv
        OPTION(RECOMPILE, MAXDOP 1/*sp_QuickieStore own statement*/);
    END;

    /*
    Columns, one row each, so the lists are built from rows and not from the text of an xml value:
    the columns a lookup fetches and the columns its own predicate reads, and the seek and output
    columns of an eager index spool. The order of the rows (col_ord) is the order in the plan.
    The lookup columns are read from the small copies the lookup pass kept, not from the plans.
    The spool passes only open the statements that have an eager index spool.
    */
    IF @pp_has_lookup = 1
    BEGIN
        WITH XMLNAMESPACES
        (
            DEFAULT N'http://schemas.microsoft.com/sqlserver/2004/07/showplan'
        )
        INSERT
            #plan_columns
        WITH
            (TABLOCK)
        (
            database_id,
            plan_id,
            stmt_id,
            qp_id,
            node_id,
            col_role,
            is_equality,
            col_ord,
            col_database,
            col_schema,
            col_table,
            col_name
        )
        SELECT
            psp.database_id,
            psp.plan_id,
            psp.stmt_id,
            psp.qp_id,
            psp.node_id,
            col_role = 'fetch',
            is_equality = 0,
            col_ord =
                ROW_NUMBER() OVER
                (
                    PARTITION BY
                        psp.database_id,
                        psp.plan_id,
                        psp.stmt_id,
                        psp.qp_id,
                        psp.node_id
                    ORDER BY
                        (SELECT NULL)
                ),
            cv.col_database,
            cv.col_schema,
            cv.col_table,
            cv.col_name
        FROM #plan_specials AS psp
        CROSS APPLY psp.fetch_xml.nodes(N'DefinedValues/DefinedValue/ColumnReference[@Table][@Column]') AS c (col)
        CROSS APPLY
        (
            SELECT
                col_database =
                    c.col.value(N'(@Database)[1]', N'nvarchar(258)'),
                col_schema =
                    c.col.value(N'(@Schema)[1]', N'nvarchar(258)'),
                col_table =
                    c.col.value(N'(@Table)[1]', N'nvarchar(258)'),
                col_name =
                    c.col.value(N'(@Column)[1]', N'sysname')
        ) AS cv
        WHERE psp.special = 'lookup'
        OPTION(RECOMPILE, MAXDOP 1/*sp_QuickieStore own statement*/);

        WITH XMLNAMESPACES
        (
            DEFAULT N'http://schemas.microsoft.com/sqlserver/2004/07/showplan'
        )
        INSERT
            #plan_columns
        WITH
            (TABLOCK)
        (
            database_id,
            plan_id,
            stmt_id,
            qp_id,
            node_id,
            col_role,
            is_equality,
            col_ord,
            col_database,
            col_schema,
            col_table,
            col_name
        )
        SELECT
            psp.database_id,
            psp.plan_id,
            psp.stmt_id,
            psp.qp_id,
            psp.node_id,
            col_role = 'lkpred',
            is_equality = 0,
            col_ord =
                ROW_NUMBER() OVER
                (
                    PARTITION BY
                        psp.database_id,
                        psp.plan_id,
                        psp.stmt_id,
                        psp.qp_id,
                        psp.node_id
                    ORDER BY
                        (SELECT NULL)
                ),
            cv.col_database,
            cv.col_schema,
            cv.col_table,
            cv.col_name
        FROM #plan_specials AS psp
        CROSS APPLY psp.pred_xml.nodes(N'Predicate//ColumnReference[@Table][@Column]') AS c (col)
        CROSS APPLY
        (
            SELECT
                col_database =
                    c.col.value(N'(@Database)[1]', N'nvarchar(258)'),
                col_schema =
                    c.col.value(N'(@Schema)[1]', N'nvarchar(258)'),
                col_table =
                    c.col.value(N'(@Table)[1]', N'nvarchar(258)'),
                col_name =
                    c.col.value(N'(@Column)[1]', N'sysname'),
                col_alias =
                    c.col.value(N'(@Alias)[1]', N'nvarchar(258)')
        ) AS cv
        WHERE psp.special = 'lookup'
        AND   ISNULL(cv.col_alias, N'') = ISNULL(psp.obj_alias, N'')
        OPTION(RECOMPILE, MAXDOP 1/*sp_QuickieStore own statement*/);
    END;

    IF @pp_has_eager_index_spool = 1
    BEGIN
        WITH XMLNAMESPACES
        (
            DEFAULT N'http://schemas.microsoft.com/sqlserver/2004/07/showplan'
        )
        INSERT
            #plan_columns
        WITH
            (TABLOCK)
        (
            database_id,
            plan_id,
            stmt_id,
            qp_id,
            node_id,
            col_role,
            is_equality,
            col_ord,
            col_database,
            col_schema,
            col_table,
            col_name
        )
        SELECT
            ps.database_id,
            ps.plan_id,
            ps.stmt_id,
            ps.qp_id,
            sv.node_id,
            col_role = 'seek',
            is_equality =
                c.col.exist(N'../../self::Prefix'),
            col_ord =
                ROW_NUMBER() OVER
                (
                    PARTITION BY
                        ps.database_id,
                        ps.plan_id,
                        ps.stmt_id,
                        ps.qp_id,
                        sv.node_id
                    ORDER BY
                        (SELECT NULL)
                ),
            cv.col_database,
            cv.col_schema,
            cv.col_table,
            cv.col_name
        FROM
        (
            SELECT
                ps0.*
            FROM #plan_statements AS ps0
            WHERE EXISTS
                  (
                      SELECT
                          1/0
                      FROM #plan_operators AS sp
                      WHERE sp.database_id = ps0.database_id
                      AND   sp.plan_id = ps0.plan_id
                      AND   sp.stmt_id = ps0.stmt_id
                      AND   sp.qp_id = ps0.qp_id
                      AND   sp.physical_op = N'Index Spool'
                      AND   sp.logical_op = N'Eager Spool'
                  )
        ) AS ps
        CROSS APPLY ps.qp_xml.nodes(N'.//RelOp[@PhysicalOp = "Index Spool"][@LogicalOp = "Eager Spool"]') AS r (rel)
        CROSS APPLY
        (
            SELECT
                node_id =
                    r.rel.value(N'(@NodeId)[1]', N'integer')
        ) AS sv
        CROSS APPLY r.rel.nodes(N'Spool/SeekPredicateNew/SeekKeys/*/RangeColumns/ColumnReference[@Table][@Column]') AS c (col)
        CROSS APPLY
        (
            SELECT
                col_database =
                    c.col.value(N'(@Database)[1]', N'nvarchar(258)'),
                col_schema =
                    c.col.value(N'(@Schema)[1]', N'nvarchar(258)'),
                col_table =
                    c.col.value(N'(@Table)[1]', N'nvarchar(258)'),
                col_name =
                    c.col.value(N'(@Column)[1]', N'sysname')
        ) AS cv
        OPTION(RECOMPILE, MAXDOP 1/*sp_QuickieStore own statement*/);
    END;

    IF @pp_has_eager_index_spool = 1
    BEGIN
        WITH XMLNAMESPACES
        (
            DEFAULT N'http://schemas.microsoft.com/sqlserver/2004/07/showplan'
        )
        INSERT
            #plan_columns
        WITH
            (TABLOCK)
        (
            database_id,
            plan_id,
            stmt_id,
            qp_id,
            node_id,
            col_role,
            is_equality,
            col_ord,
            col_database,
            col_schema,
            col_table,
            col_name
        )
        SELECT
            ps.database_id,
            ps.plan_id,
            ps.stmt_id,
            ps.qp_id,
            sv.node_id,
            col_role = 'output',
            is_equality = 0,
            col_ord =
                ROW_NUMBER() OVER
                (
                    PARTITION BY
                        ps.database_id,
                        ps.plan_id,
                        ps.stmt_id,
                        ps.qp_id,
                        sv.node_id
                    ORDER BY
                        (SELECT NULL)
                ),
            cv.col_database,
            cv.col_schema,
            cv.col_table,
            cv.col_name
        FROM
        (
            SELECT
                ps0.*
            FROM #plan_statements AS ps0
            WHERE EXISTS
                  (
                      SELECT
                          1/0
                      FROM #plan_operators AS sp
                      WHERE sp.database_id = ps0.database_id
                      AND   sp.plan_id = ps0.plan_id
                      AND   sp.stmt_id = ps0.stmt_id
                      AND   sp.qp_id = ps0.qp_id
                      AND   sp.physical_op = N'Index Spool'
                      AND   sp.logical_op = N'Eager Spool'
                  )
        ) AS ps
        CROSS APPLY ps.qp_xml.nodes(N'.//RelOp[@PhysicalOp = "Index Spool"][@LogicalOp = "Eager Spool"]') AS r (rel)
        CROSS APPLY
        (
            SELECT
                node_id =
                    r.rel.value(N'(@NodeId)[1]', N'integer')
        ) AS sv
        CROSS APPLY r.rel.nodes(N'OutputList/ColumnReference[@Table][@Column]') AS c (col)
        CROSS APPLY
        (
            SELECT
                col_database =
                    c.col.value(N'(@Database)[1]', N'nvarchar(258)'),
                col_schema =
                    c.col.value(N'(@Schema)[1]', N'nvarchar(258)'),
                col_table =
                    c.col.value(N'(@Table)[1]', N'nvarchar(258)'),
                col_name =
                    c.col.value(N'(@Column)[1]', N'sysname')
        ) AS cv
        OPTION(RECOMPILE, MAXDOP 1/*sp_QuickieStore own statement*/);
    END;

    /*
    A computed column in the spool's output (Expr1004 = LEN(w)) has no table. The columns it is computed
    from are read below the spool, so the index covers them. They are listed after the plain output columns.
    */
    IF @pp_has_eager_index_spool = 1
    BEGIN
        WITH XMLNAMESPACES
        (
            DEFAULT N'http://schemas.microsoft.com/sqlserver/2004/07/showplan'
        )
        INSERT
            #plan_columns
        WITH
            (TABLOCK)
        (
            database_id,
            plan_id,
            stmt_id,
            qp_id,
            node_id,
            col_role,
            is_equality,
            col_ord,
            col_database,
            col_schema,
            col_table,
            col_name
        )
        SELECT
            ps.database_id,
            ps.plan_id,
            ps.stmt_id,
            ps.qp_id,
            sv.node_id,
            col_role = 'output',
            is_equality = 0,
            col_ord =
                1000 +
                ROW_NUMBER() OVER
                (
                    PARTITION BY
                        ps.database_id,
                        ps.plan_id,
                        ps.stmt_id,
                        ps.qp_id,
                        sv.node_id
                    ORDER BY
                        (SELECT NULL)
                ),
            cv.col_database,
            cv.col_schema,
            cv.col_table,
            cv.col_name
        FROM
        (
            SELECT
                ps0.*
            FROM #plan_statements AS ps0
            WHERE EXISTS
                  (
                      SELECT
                          1/0
                      FROM #plan_operators AS sp
                      WHERE sp.database_id = ps0.database_id
                      AND   sp.plan_id = ps0.plan_id
                      AND   sp.stmt_id = ps0.stmt_id
                      AND   sp.qp_id = ps0.qp_id
                      AND   sp.physical_op = N'Index Spool'
                      AND   sp.logical_op = N'Eager Spool'
                  )
        ) AS ps
        CROSS APPLY ps.qp_xml.nodes(N'.//RelOp[@PhysicalOp = "Index Spool"][@LogicalOp = "Eager Spool"][OutputList/ColumnReference[not(@Table)]]') AS r (rel)
        CROSS APPLY
        (
            SELECT
                node_id =
                    r.rel.value(N'(@NodeId)[1]', N'integer')
        ) AS sv
        CROSS APPLY r.rel.nodes(N'.//RelOp[@PhysicalOp = "Compute Scalar"]/ComputeScalar/DefinedValues/DefinedValue/ScalarOperator//ColumnReference[@Table][@Column]') AS c (col)
        CROSS APPLY
        (
            SELECT
                col_database =
                    c.col.value(N'(@Database)[1]', N'nvarchar(258)'),
                col_schema =
                    c.col.value(N'(@Schema)[1]', N'nvarchar(258)'),
                col_table =
                    c.col.value(N'(@Table)[1]', N'nvarchar(258)'),
                col_name =
                    c.col.value(N'(@Column)[1]', N'sysname')
        ) AS cv
        OPTION(RECOMPILE, MAXDOP 1/*sp_QuickieStore own statement*/);
    END;

    UPDATE
        po
    SET
        po.is_lookup = 1,
        po.pred_text = psp.pred_text
    FROM #plan_operators AS po
    JOIN #plan_specials AS psp
      ON  psp.database_id = po.database_id
      AND psp.plan_id = po.plan_id
      AND psp.stmt_id = po.stmt_id
      AND psp.qp_id = po.qp_id
      AND psp.node_id = po.node_id
      AND psp.special = 'lookup'
    OPTION(RECOMPILE/*sp_QuickieStore own statement*/);

    UPDATE
        po
    SET
        po.many_to_many = 1
    FROM #plan_operators AS po
    JOIN #plan_specials AS psp
      ON  psp.database_id = po.database_id
      AND psp.plan_id = po.plan_id
      AND psp.stmt_id = po.stmt_id
      AND psp.qp_id = po.qp_id
      AND psp.node_id = po.node_id
      AND psp.special = 'm2m'
    OPTION(RECOMPILE/*sp_QuickieStore own statement*/);

    UPDATE
        po
    SET
        po.top_one = 1
    FROM #plan_operators AS po
    JOIN #plan_specials AS psp
      ON  psp.database_id = po.database_id
      AND psp.plan_id = po.plan_id
      AND psp.stmt_id = po.stmt_id
      AND psp.qp_id = po.qp_id
      AND psp.node_id = po.node_id
      AND psp.special = 'top1'
    OPTION(RECOMPILE/*sp_QuickieStore own statement*/);

    /*
    Relations: where a scan sits (its parent and its grandparent)
    and what sits under a Top or TopN Sort. Only the scans and Top operators the rules can use
    are listed, and the parents and children come from the edges.
    */
    INSERT
        #plan_relations
    WITH
        (TABLOCK)
    (
        database_id,
        plan_id,
        stmt_id,
        qp_id,
        node_id,
        parent_node_id,
        parent_op,
        gp_node_id,
        gp_op,
        child_1_id,
        child_1_op,
        gchild_1_id
    )
    SELECT
        po.database_id,
        po.plan_id,
        po.stmt_id,
        po.qp_id,
        po.node_id,
        parent_node_id = e1.parent_node_id,
        parent_op = pa.physical_op,
        gp_node_id = e3.parent_node_id,
        gp_op = gp.physical_op,
        child_1_id = c1.child_node_id,
        child_1_op = co.physical_op,
        gchild_1_id = g1.child_node_id
    FROM #plan_operators AS po
    LEFT JOIN #plan_edges AS e1
      ON  e1.database_id = po.database_id
      AND e1.plan_id = po.plan_id
      AND e1.stmt_id = po.stmt_id
      AND e1.qp_id = po.qp_id
      AND e1.child_node_id = po.node_id
    LEFT JOIN #plan_operators AS pa
      ON  pa.database_id = e1.database_id
      AND pa.plan_id = e1.plan_id
      AND pa.stmt_id = e1.stmt_id
      AND pa.qp_id = e1.qp_id
      AND pa.node_id = e1.parent_node_id
    LEFT JOIN #plan_edges AS e3
      ON  e3.database_id = e1.database_id
      AND e3.plan_id = e1.plan_id
      AND e3.stmt_id = e1.stmt_id
      AND e3.qp_id = e1.qp_id
      AND e3.child_node_id = e1.parent_node_id
    LEFT JOIN #plan_operators AS gp
      ON  gp.database_id = e3.database_id
      AND gp.plan_id = e3.plan_id
      AND gp.stmt_id = e3.stmt_id
      AND gp.qp_id = e3.qp_id
      AND gp.node_id = e3.parent_node_id
    LEFT JOIN #plan_edges AS c1
      ON  c1.database_id = po.database_id
      AND c1.plan_id = po.plan_id
      AND c1.stmt_id = po.stmt_id
      AND c1.qp_id = po.qp_id
      AND c1.parent_node_id = po.node_id
      AND c1.child_ordinal = 1
    LEFT JOIN #plan_operators AS co
      ON  co.database_id = c1.database_id
      AND co.plan_id = c1.plan_id
      AND co.stmt_id = c1.stmt_id
      AND co.qp_id = c1.qp_id
      AND co.node_id = c1.child_node_id
    LEFT JOIN #plan_edges AS g1
      ON  g1.database_id = c1.database_id
      AND g1.plan_id = c1.plan_id
      AND g1.stmt_id = c1.stmt_id
      AND g1.qp_id = c1.qp_id
      AND g1.parent_node_id = c1.child_node_id
      AND g1.child_ordinal = 1
    WHERE
    (
        po.is_scan = 1
    AND
        (
             po.table_cardinality >= @pp_scan_rows
          OR (LEFT(po.obj_table, 2) = N'[@' AND po.est_rows = 1)
        )
    )
    OR    po.physical_op = N'Top'
    OR    po.logical_op = N'TopN Sort'
    OPTION(RECOMPILE, MAXDOP 1/*sp_QuickieStore own statement*/);

    IF @troubleshoot_performance = 1
    BEGIN
        SET STATISTICS XML OFF;

        EXECUTE sys.sp_executesql
            @troubleshoot_update,
          N'@current_table nvarchar(100)',
            @current_table;

        EXECUTE sys.sp_executesql
            @troubleshoot_info,
          N'@sql nvarchar(max),
            @current_table nvarchar(100)',
            @pp_troubleshoot_sql,
            @current_table;
    END;

    /*
    Shred the warnings and the scalar functions the plan calls.
    The convert warning belongs to the statement, so it has no node id.
    */
    SELECT
        @current_table = 'plan parsing: shredding warnings';

    IF @troubleshoot_performance = 1
    BEGIN
        EXECUTE sys.sp_executesql
            @troubleshoot_insert,
          N'@current_table nvarchar(100)',
            @current_table;

        SET STATISTICS XML ON;
    END;

    WITH XMLNAMESPACES
    (
        DEFAULT N'http://schemas.microsoft.com/sqlserver/2004/07/showplan'
    )
    INSERT
        #plan_warnings
    WITH
        (TABLOCK)
    (
        database_id,
        plan_id,
        stmt_id,
        qp_id,
        warning_type,
        detail
    )
    SELECT
        ps.database_id,
        ps.plan_id,
        ps.stmt_id,
        ps.qp_id,
        warning_type = 'convert',
        detail =
            w.warn.value(N'(@Expression)[1]', N'nvarchar(4000)')
    FROM #plan_statements AS ps
    CROSS APPLY ps.qp_xml.nodes(N'.//PlanAffectingConvert[@ConvertIssue = "Seek Plan"]') AS w (warn)
    OPTION(RECOMPILE, MAXDOP 1/*sp_QuickieStore own statement*/);

    WITH XMLNAMESPACES
    (
        DEFAULT N'http://schemas.microsoft.com/sqlserver/2004/07/showplan'
    )
    INSERT
        #plan_warnings
    WITH
        (TABLOCK)
    (
        database_id,
        plan_id,
        stmt_id,
        qp_id,
        warning_type,
        detail
    )
    SELECT
        ps.database_id,
        ps.plan_id,
        ps.stmt_id,
        ps.qp_id,
        warning_type = 'udf',
        detail =
            uv.function_name +
            CASE
                WHEN uv.is_clr = 1
                THEN N' (CLR)'
                ELSE N''
            END
    FROM #plan_statements AS ps
    CROSS APPLY ps.qp_xml.nodes(N'.//UserDefinedFunction') AS u (udf)
    CROSS APPLY
    (
        SELECT
            function_name =
                u.udf.value(N'(@FunctionName)[1]', N'nvarchar(776)'),
            is_clr =
                u.udf.value(N'(@IsClrFunction)[1]', N'bit')
    ) AS uv
    OPTION(RECOMPILE, MAXDOP 1/*sp_QuickieStore own statement*/);

    IF @troubleshoot_performance = 1
    BEGIN
        SET STATISTICS XML OFF;

        EXECUTE sys.sp_executesql
            @troubleshoot_update,
          N'@current_table nvarchar(100)',
            @current_table;

        EXECUTE sys.sp_executesql
            @troubleshoot_info,
          N'@sql nvarchar(max),
            @current_table nvarchar(100)',
            @pp_troubleshoot_sql,
            @current_table;
    END;

    /*
    Shred the missing index requests: one row per request, columns as lists
    */
    SELECT
        @current_table = 'plan parsing: shredding missing indexes';

    IF @troubleshoot_performance = 1
    BEGIN
        EXECUTE sys.sp_executesql
            @troubleshoot_insert,
          N'@current_table nvarchar(100)',
            @current_table;

        SET STATISTICS XML ON;
    END;

    WITH XMLNAMESPACES
    (
        DEFAULT N'http://schemas.microsoft.com/sqlserver/2004/07/showplan'
    )
    INSERT
        #plan_missing_indexes
    WITH
        (TABLOCK)
    (
        database_id,
        plan_id,
        stmt_id,
        qp_id,
        impact,
        mi_database,
        mi_schema,
        mi_table,
        equality_cols,
        inequality_cols,
        include_cols,
        n_equality,
        n_inequality,
        n_include
    )
    SELECT
        ps.database_id,
        ps.plan_id,
        ps.stmt_id,
        ps.qp_id,
        mv.impact,
        mv.mi_database,
        mv.mi_schema,
        mv.mi_table,
        mv.equality_cols,
        mv.inequality_cols,
        mv.include_cols,
        mv.n_equality,
        mv.n_inequality,
        mv.n_include
    FROM #plan_statements AS ps
    CROSS APPLY ps.qp_xml.nodes(N'QueryPlan/MissingIndexes/MissingIndexGroup') AS g (grp)
    CROSS APPLY g.grp.nodes(N'MissingIndex') AS m (mi)
    CROSS APPLY
    (
        SELECT
            impact =
                g.grp.value(N'(@Impact)[1]', N'float'),
            mi_database =
                m.mi.value(N'(@Database)[1]', N'nvarchar(258)'),
            mi_schema =
                m.mi.value(N'(@Schema)[1]', N'nvarchar(258)'),
            mi_table =
                m.mi.value(N'(@Table)[1]', N'nvarchar(258)'),
            /* .value() turns the entities in the serialized text back into &, < and > */
            equality_cols =
                ISNULL(STUFF(m.mi.query(N'for $c in ColumnGroup[@Usage = "EQUALITY"]/Column return <c>{concat(", ", string($c/@Name))}</c>').value(N'.', N'nvarchar(max)'), 1, 2, N''), N''),
            inequality_cols =
                ISNULL(STUFF(m.mi.query(N'for $c in ColumnGroup[@Usage = "INEQUALITY"]/Column return <c>{concat(", ", string($c/@Name))}</c>').value(N'.', N'nvarchar(max)'), 1, 2, N''), N''),
            include_cols =
                ISNULL(STUFF(m.mi.query(N'for $c in ColumnGroup[@Usage = "INCLUDE"]/Column return <c>{concat(", ", string($c/@Name))}</c>').value(N'.', N'nvarchar(max)'), 1, 2, N''), N''),
            n_equality =
                m.mi.value(N'count(ColumnGroup[@Usage = "EQUALITY"]/Column)', N'integer'),
            n_inequality =
                m.mi.value(N'count(ColumnGroup[@Usage = "INEQUALITY"]/Column)', N'integer'),
            n_include =
                m.mi.value(N'count(ColumnGroup[@Usage = "INCLUDE"]/Column)', N'integer')
    ) AS mv
    OPTION(RECOMPILE, MAXDOP 1/*sp_QuickieStore own statement*/);

    IF @troubleshoot_performance = 1
    BEGIN
        SET STATISTICS XML OFF;

        EXECUTE sys.sp_executesql
            @troubleshoot_update,
          N'@current_table nvarchar(100)',
            @current_table;

        EXECUTE sys.sp_executesql
            @troubleshoot_info,
          N'@sql nvarchar(max),
            @current_table nvarchar(100)',
            @pp_troubleshoot_sql,
            @current_table;
    END;

    /*
    The MAXDOP settings. A plan that is serial because of MaxDOPSetToOne, and a plan that ran at DOP 2,
    are only the plan's own doing when the server and database settings do not explain them.
    Resource Governor can also set a MAXDOP for a workload group: when it is on and a group has
    max_dop 1, there is no way to tell which group the query ran in, so the serial plan rule skips MaxDOPSetToOne.
    */
    SELECT
        @current_table = 'plan parsing: reading MAXDOP settings';

    IF @troubleshoot_performance = 1
    BEGIN
        EXECUTE sys.sp_executesql
            @troubleshoot_insert,
          N'@current_table nvarchar(100)',
            @current_table;

        SET STATISTICS XML ON;
    END;

    SELECT
        @pp_server_maxdop = CONVERT(integer, c.value_in_use)
    FROM sys.configurations AS c
    WHERE c.name = N'max degree of parallelism';

    /*
    Rule 17 needs the schedulers the server can use: a batch mode plan cannot run above that,
    whatever MAXDOP says, so on a 2 core server DOP 2 is not the Standard Edition cap.
    */
    IF  @pp_engine_edition = 2
    AND @server_state = 1
    BEGIN
        SELECT
            @pp_schedulers = COUNT_BIG(*)
        FROM sys.dm_os_schedulers AS dos
        WHERE dos.status = N'VISIBLE ONLINE';
    END;

    IF @pp_engine_edition <> 5
    BEGIN
        BEGIN TRY
            EXECUTE sys.sp_executesql
                N'
                SELECT
                    @rg_maxdop_1 =
                        CASE
                            WHEN EXISTS
                                 (
                                     SELECT
                                         1/0
                                     FROM sys.resource_governor_configuration AS rgc
                                     WHERE rgc.is_enabled = 1
                                 )
                            AND  EXISTS
                                 (
                                     SELECT
                                         1/0
                                     FROM sys.resource_governor_workload_groups AS wg
                                     WHERE wg.max_dop = 1
                                 )
                            THEN 1
                            ELSE 0
                        END /*sp_QuickieStore own statement*/;
                ',
                N'@rg_maxdop_1 bit OUTPUT',
                @rg_maxdop_1 = @pp_rg_maxdop_1 OUTPUT;
        END TRY
        BEGIN CATCH
            /* Not allowed to read it: treat it as off */
            SELECT
                @pp_rg_maxdop_1 = 0;
        END CATCH;
    END;

    SELECT
        @pp_sql =
            STUFF
            (
                (
                    SELECT
                        N' UNION ALL SELECT /*sp_QuickieStore own statement*/ database_id = ' + CONVERT(nvarchar(20), cd.database_id) +
                        N', maxdop = CONVERT(integer, dsc.value) FROM ' + QUOTENAME(DB_NAME(cd.database_id)) +
                        N'.sys.database_scoped_configurations AS dsc WHERE dsc.name = N''MAXDOP'''
                    FROM
                    (
                        SELECT DISTINCT
                            pf.database_id
                        FROM #plan_facts AS pf
                        WHERE EXISTS
                              (
                                  SELECT
                                      1/0
                                  FROM #plan_statements AS ps
                                  WHERE ps.database_id = pf.database_id
                                  AND   ps.plan_id = pf.plan_id
                                  AND   ps.non_parallel_reason = N'MaxDOPSetToOne'
                              )
                        OR
                        (
                            @pp_engine_edition = 2
                        AND pf.max_dop = 2
                        )
                    ) AS cd
                    FOR
                        XML
                        PATH(N''),
                        TYPE
                ).value(N'./text()[1]', N'nvarchar(max)'),
                1,
                11,
                N''
            );

    IF  @debug = 1
    AND @pp_sql IS NOT NULL
    BEGIN
        /*
        PRINT cuts off at 4,000 characters for nvarchar, so a long @pp_sql is printed in chunks.
        SUBSTRING's third argument is a length, not an end position.
        */
        PRINT LEN(@pp_sql);

        WHILE @pp_print_start <= LEN(@pp_sql)
        BEGIN
            PRINT SUBSTRING(@pp_sql, @pp_print_start, 4000);

            SELECT
                @pp_print_start += 4000;
        END;
    END;

    IF @pp_sql IS NOT NULL
    BEGIN
        INSERT
            #plan_database_maxdop
        WITH
            (TABLOCK)
        (
            database_id,
            maxdop
        )
        EXECUTE sys.sp_executesql
            @pp_sql;
    END;

    IF @troubleshoot_performance = 1
    BEGIN
        SET STATISTICS XML OFF;

        EXECUTE sys.sp_executesql
            @troubleshoot_update,
          N'@current_table nvarchar(100)',
            @current_table;

        EXECUTE sys.sp_executesql
            @troubleshoot_info,
          N'@sql nvarchar(max),
            @current_table nvarchar(100)',
            @pp_sql,
            @current_table;
    END;

    /*
    The rules. Each one is an INSERT into #plan_findings, one row per plan and operator
    (or one per plan for plan level rules); the output step folds them to one row per plan and rule.
    */
    SELECT
        @current_table = 'plan parsing: running the rules';

    IF @troubleshoot_performance = 1
    BEGIN
        EXECUTE sys.sp_executesql
            @troubleshoot_insert,
          N'@current_table nvarchar(100)',
            @current_table;

        SET STATISTICS XML ON;
    END;

    /*
    Rule 0: plan not checked
    No plan text, a plan that would not convert to xml, or a plan with no QueryPlan the checks read
    */
    INSERT
        #plan_findings
    WITH
        (TABLOCK)
    (
        database_id,
        plan_id,
        query_id,
        rule_id,
        rule_name,
        finding
    )
    SELECT
        pf.database_id,
        pf.plan_id,
        pf.query_id,
        rule_id = 0,
        rule_name = 'plan not checked',
        finding =
            CASE pf.plan_state
                WHEN 1
                THEN N'Query Store has no plan text for this plan, so no plan checks ran.'
                WHEN 2
                THEN N'The plan text would not convert to xml (plans nested more than 128 levels deep will not), so no plan checks ran.'
                ELSE N'The plan converted to xml but has no QueryPlan in it, so no plan checks ran.'
            END
    FROM #plan_facts AS pf
    WHERE pf.plan_state <> 0
    OR    NOT EXISTS
          (
              SELECT
                  1/0
              FROM #plan_statements AS ps
              WHERE ps.database_id = pf.database_id
              AND   ps.plan_id = pf.plan_id
          )
    OPTION(RECOMPILE, MAXDOP 1/*sp_QuickieStore own statement*/);

    /*
    Rule 1: eager index spool
    The finding is the index the spool is building on the fly, scripted.
    The key is the spool's seek columns (equality first, each column once) and the
    INCLUDE is its other output columns of the same table; computed columns are left out.
    Spools over system tables (schema sys) are left out.
    */
    IF @pp_has_eager_index_spool = 1
    BEGIN
        INSERT
            #plan_findings
        WITH
            (TABLOCK)
        (
            database_id,
            plan_id,
            query_id,
            rule_id,
            rule_name,
            stmt_id,
            qp_id,
            node_id,
            object_name,
            finding
        )
        SELECT
            pf.database_id,
            pf.plan_id,
            pf.query_id,
            rule_id = 1,
            rule_name = 'eager index spool',
            po.stmt_id,
            po.qp_id,
            po.node_id,
            object_name = st.table_name,
            finding =
                CASE
                    /*
                    A table variable cannot take CREATE INDEX: the index goes in its DECLARE.
                    Before SQL Server 2019 the inline index cannot take INCLUDE (Msg 102), and the include
                    columns cannot go in the key (a max column fails with Msg 1919, a long one fails on
                    insert with Msg 1946). So there the inline index lists the seek columns only, and the
                    temp table alternative is a separate CREATE INDEX ... INCLUDE. A table-valued parameter
                    looks the same in the plan, and its index goes in its table type.
                    */
                    WHEN LEFT(sk.col_table, 1) = N'@'
                    OR   LEFT(sk.col_table, 2) = N'[@'
                    THEN
                        N'The optimizer builds a temporary index on the table variable ' + st.table_name +
                        N' every time this runs. A table variable cannot take CREATE INDEX: declare it with the index, INDEX ' +
                        QUOTENAME(N'ix_' + LEFT(REPLACE(REPLACE(REPLACE(sk.col_table, N'[', N''), N']', N''), N'@', N'') COLLATE Latin1_General_BIN2, 119 - CASE WHEN UNICODE(SUBSTRING(REPLACE(REPLACE(REPLACE(sk.col_table, N'[', N''), N']', N''), N'@', N'') COLLATE Latin1_General_BIN2, 119, 1)) BETWEEN 55296 AND 56319 THEN 1 ELSE 0 END) + N'_spool') +
                        N' (' + ISNULL(kl.key_list, N'<seek columns>') + N')' +
                        CASE
                            WHEN il.include_list IS NOT NULL
                            AND  NOT (@product_version < 15 AND @azure = 0)
                            THEN N' INCLUDE (' + il.include_list + N')'
                            ELSE N''
                        END +
                        N' in its DECLARE (or in its table type, for a table-valued parameter)' +
                        CASE
                            WHEN il.include_list IS NOT NULL
                            AND  @product_version < 15
                            AND  @azure = 0
                            THEN
                                N'. That index covers the seek columns only, because an inline index cannot INCLUDE before SQL Server 2019. To cover the other columns, use a temp table and CREATE INDEX ' +
                                QUOTENAME(N'ix_' + LEFT(REPLACE(REPLACE(REPLACE(sk.col_table, N'[', N''), N']', N''), N'@', N'') COLLATE Latin1_General_BIN2, 119 - CASE WHEN UNICODE(SUBSTRING(REPLACE(REPLACE(REPLACE(sk.col_table, N'[', N''), N']', N''), N'@', N'') COLLATE Latin1_General_BIN2, 119, 1)) BETWEEN 55296 AND 56319 THEN 1 ELSE 0 END) + N'_spool') +
                                N' ON ' + QUOTENAME(N'#' + REPLACE(REPLACE(REPLACE(sk.col_table, N'[', N''), N']', N''), N'@', N'')) +
                                N' (' + ISNULL(kl.key_list, N'<seek columns>') + N') INCLUDE (' + il.include_list + N');'
                            ELSE N', or use a temp table with that index.'
                        END
                    ELSE
                        N'The optimizer builds a temporary index on ' + ISNULL(st.table_name, N'a table') +
                        N' every time this runs. Create the index instead: CREATE INDEX ' +
                        QUOTENAME(N'ix_' + LEFT(REPLACE(REPLACE(ISNULL(sk.col_table, N'[table]'), N'[', N''), N']', N'') COLLATE Latin1_General_BIN2, 119 - CASE WHEN UNICODE(SUBSTRING(REPLACE(REPLACE(ISNULL(sk.col_table, N'[table]'), N'[', N''), N']', N'') COLLATE Latin1_General_BIN2, 119, 1)) BETWEEN 55296 AND 56319 THEN 1 ELSE 0 END) + N'_spool') +
                        N' ON ' + ISNULL(st.table_name, N'<table>') + N' (' + ISNULL(kl.key_list, N'<seek columns>') + N')' +
                        CASE
                            WHEN il.include_list IS NOT NULL
                            THEN N' INCLUDE (' + il.include_list + N')'
                            ELSE N''
                        END + N';'
                END
        FROM #plan_operators AS po
        JOIN #plan_facts AS pf
          ON  pf.database_id = po.database_id
          AND pf.plan_id = po.plan_id
        OUTER APPLY
        (
            SELECT TOP (1)
                pc.col_database,
                pc.col_schema,
                pc.col_table
            FROM #plan_columns AS pc
            WHERE pc.database_id = po.database_id
            AND   pc.plan_id = po.plan_id
            AND   pc.stmt_id = po.stmt_id
            AND   pc.qp_id = po.qp_id
            AND   pc.node_id = po.node_id
            AND   pc.col_role = 'seek'
            ORDER BY
                pc.col_ord
        ) AS sk
        CROSS APPLY
        (
            SELECT
                table_name =
                    ISNULL(sk.col_database + N'.', N'') +
                    ISNULL(sk.col_schema + N'.', N'') +
                    sk.col_table
        ) AS st
        CROSS APPLY
        (
            SELECT
                key_list =
                    STUFF
                    (
                        (
                            SELECT
                                N', ' + QUOTENAME(k.col_name)
                            FROM
                            (
                                SELECT
                                    pc.col_name,
                                    key_rank =
                                        MIN
                                        (
                                            CASE
                                                WHEN pc.is_equality = 1
                                                THEN 0
                                                ELSE 1
                                            END
                                        ),
                                    key_ord =
                                        MIN(pc.col_ord)
                                FROM #plan_columns AS pc
                                WHERE pc.database_id = po.database_id
                                AND   pc.plan_id = po.plan_id
                                AND   pc.stmt_id = po.stmt_id
                                AND   pc.qp_id = po.qp_id
                                AND   pc.node_id = po.node_id
                                AND   pc.col_role = 'seek'
                                GROUP BY
                                    pc.col_name
                            ) AS k
                            ORDER BY
                                k.key_rank,
                                k.key_ord
                            FOR
                                XML
                                PATH(N''),
                                TYPE
                        ).value(N'./text()[1]', N'nvarchar(max)'),
                        1,
                        2,
                        N''
                    )
        ) AS kl
        CROSS APPLY
        (
            SELECT
                include_list =
                    STUFF
                    (
                        (
                            SELECT
                                N', ' + QUOTENAME(i.col_name)
                            FROM
                            (
                                SELECT
                                    pc.col_name,
                                    include_ord =
                                        MIN(pc.col_ord)
                                FROM #plan_columns AS pc
                                WHERE pc.database_id = po.database_id
                                AND   pc.plan_id = po.plan_id
                                AND   pc.stmt_id = po.stmt_id
                                AND   pc.qp_id = po.qp_id
                                AND   pc.node_id = po.node_id
                                AND   pc.col_role = 'output'
                                AND   pc.col_table = sk.col_table
                                AND   ISNULL(pc.col_schema, N'') = ISNULL(sk.col_schema, N'')
                                AND   NOT EXISTS
                                      (
                                          SELECT
                                              1/0
                                          FROM #plan_columns AS pk
                                          WHERE pk.database_id = pc.database_id
                                          AND   pk.plan_id = pc.plan_id
                                          AND   pk.stmt_id = pc.stmt_id
                                          AND   pk.qp_id = pc.qp_id
                                          AND   pk.node_id = pc.node_id
                                          AND   pk.col_role = 'seek'
                                          AND   pk.col_name = pc.col_name
                                      )
                                GROUP BY
                                    pc.col_name
                            ) AS i
                            ORDER BY
                                i.include_ord
                            FOR
                                XML
                                PATH(N''),
                                TYPE
                        ).value(N'./text()[1]', N'nvarchar(max)'),
                        1,
                        2,
                        N''
                    )
        ) AS il
        /*
        No seek column names a table: take the schema from the first output column that has one,
        or from the first object below the spool (NodeIds count up in plan order)
        */
        OUTER APPLY
        (
            SELECT TOP (1)
                src.table_schema
            FROM
            (
                SELECT
                    source_rank = 1,
                    source_ord = pc.col_ord,
                    table_schema = pc.col_schema
                FROM #plan_columns AS pc
                WHERE pc.database_id = po.database_id
                AND   pc.plan_id = po.plan_id
                AND   pc.stmt_id = po.stmt_id
                AND   pc.qp_id = po.qp_id
                AND   pc.node_id = po.node_id
                AND   pc.col_role = 'output'

                UNION ALL

                SELECT
                    source_rank = 2,
                    source_ord = below.node_id,
                    table_schema = below.obj_schema
                FROM #plan_operators AS below
                WHERE below.database_id = po.database_id
                AND   below.plan_id = po.plan_id
                AND   below.stmt_id = po.stmt_id
                AND   below.qp_id = po.qp_id
                AND   below.node_id > po.node_id
                AND   below.obj_table IS NOT NULL
            ) AS src
            WHERE sk.col_table IS NULL
            ORDER BY
                src.source_rank,
                src.source_ord
        ) AS ch
        WHERE po.physical_op = N'Index Spool'
        AND   po.logical_op = N'Eager Spool'
        /* Nobody can create an index on a system table */
        AND   ISNULL
              (
                  CASE
                      WHEN sk.col_table IS NOT NULL
                      THEN sk.col_schema
                      ELSE ch.table_schema
                  END,
                  N''
              ) <> N'[sys]'
        /* The table functions behind the DMVs have no database or schema in the plan */
        AND   NOT
              (
                  sk.col_table IS NOT NULL
              AND sk.col_database IS NULL
              AND sk.col_schema IS NULL
              AND REPLACE(sk.col_table, N'[', N'') NOT LIKE N'[@#]%'
              )
        OPTION(RECOMPILE, MAXDOP 1/*sp_QuickieStore own statement*/);
    END;

    /*
    Rule 2: serial plan
    The reasons that cannot be acted on are left out. A plan that calls a T-SQL scalar UDF is left to rule 3,
    whatever reason it gives (SQL Server 2019 and earlier say CouldNotGenerateValidParallelPlan for it). CLR scalar
    functions do not force a serial plan, so they do not send the plan to rule 3.
    A cursor has a QueryPlan for each phase. Its fetch and refresh steps always say
    NonParallelizableIntrinsicFunction (the cursor's own machinery), so only the populate step is read.
    MaxDOPSetToOne only counts when the effective MAXDOP is not 1 (a database scoped MAXDOP above 0 wins,
    otherwise the server setting; the same rule 17 uses) and no Resource Governor workload group has max_dop 1:
    then the MAXDOP 1 came from the query, a Query Store hint or a plan guide,
    unless a setting was 1 when the plan compiled. The plan does not say, so the finding says so.
    */
    INSERT
        #plan_findings
    WITH
        (TABLOCK)
    (
        database_id,
        plan_id,
        query_id,
        rule_id,
        rule_name,
        finding
    )
    SELECT
        pf.database_id,
        pf.plan_id,
        pf.query_id,
        rule_id = 2,
        rule_name = 'serial plan',
        finding =
            N'The plan is serial (NonParallelPlanReason: ' + ps.non_parallel_reason +
            N') and averages ' + FORMAT(pf.avg_cpu_ms, 'N0') + N' ms of CPU. ' +
            CASE ps.non_parallel_reason
                WHEN N'MaxDOPSetToOne'
                THEN N'The effective MAXDOP (the database setting when it is set, otherwise the server setting) is not 1 now, so unless MAXDOP was 1 when the plan compiled, MAXDOP 1 was asked for in the query, a Query Store hint or a plan guide.'
                WHEN N'NonParallelizableIntrinsicFunction'
                THEN N'The query uses an intrinsic function that cannot run in parallel.'
                WHEN N'CouldNotGenerateValidParallelPlan'
                THEN N'SQL Server could not build a valid parallel plan for this query.'
                ELSE N'Look at what the reason names and whether it can be changed.'
            END
    FROM #plan_statements AS ps
    JOIN #plan_facts AS pf
      ON  pf.database_id = ps.database_id
      AND pf.plan_id = ps.plan_id
    LEFT JOIN #plan_database_maxdop AS dm
      ON dm.database_id = ps.database_id
    CROSS APPLY
    (
        SELECT
            effective_maxdop =
                CASE
                    WHEN ISNULL(dm.maxdop, 0) > 0
                    THEN dm.maxdop
                    ELSE ISNULL(@pp_server_maxdop, 0)
                END
    ) AS em
    WHERE ps.non_parallel_reason IS NOT NULL
    AND   (ps.operation_type IS NULL OR ps.operation_type = N'PopulateQuery')
    AND   ps.non_parallel_reason NOT IN
          (
              N'EstimatedDOPIsOne',
              N'NoParallelPlansInDesktopOrExpressEdition',
              N'NoParallelCreateIndexInNonEnterpriseEdition',
              N'TSQLUserDefinedFunctionsNotParallelizable'
          )
    AND   pf.avg_cpu_ms >= @pp_cpu_ms
    AND   NOT EXISTS
          (
              SELECT
                  1/0
              FROM #plan_warnings AS pw
              WHERE pw.database_id = ps.database_id
              AND   pw.plan_id = ps.plan_id
              AND   pw.warning_type = 'udf'
              AND   pw.detail NOT LIKE N'% (CLR)'
          )
    AND
    (
         ps.non_parallel_reason <> N'MaxDOPSetToOne'
      OR
        (
            em.effective_maxdop <> 1
        AND @pp_rg_maxdop_1 = 0
        )
    )
    OPTION(RECOMPILE, MAXDOP 1/*sp_QuickieStore own statement*/);

    /*
    Rule 3: scalar UDF
    Inlined functions do not appear in the plan, so what shows here was not inlined.
    The finding only says the functions force a serial plan when the plan gives the UDF reason:
    TSQLUserDefinedFunctionsNotParallelizable, or CouldNotGenerateValidParallelPlan on SQL Server 2019
    and earlier, which is what those versions report for a T-SQL scalar UDF.
    */
    INSERT
        #plan_findings
    WITH
        (TABLOCK)
    (
        database_id,
        plan_id,
        query_id,
        rule_id,
        rule_name,
        finding
    )
    SELECT
        pf.database_id,
        pf.plan_id,
        pf.query_id,
        rule_id = 3,
        rule_name = 'scalar UDF',
        finding =
            N'The plan calls ' + fn.function_names +
            N'. These run once per row' +
            CASE
                WHEN EXISTS
                     (
                         SELECT
                             1/0
                         FROM #plan_statements AS ps
                         WHERE ps.database_id = pf.database_id
                         AND   ps.plan_id = pf.plan_id
                         AND   (ps.operation_type IS NULL OR ps.operation_type = N'PopulateQuery')
                         AND
                         (
                              ps.non_parallel_reason = N'TSQLUserDefinedFunctionsNotParallelizable'
                           OR
                             (
                                 ps.non_parallel_reason = N'CouldNotGenerateValidParallelPlan'
                             AND @product_version < 16
                             AND @azure = 0
                             )
                         )
                     )
                AND  EXISTS
                     (
                         SELECT
                             1/0
                         FROM #plan_warnings AS pw
                         WHERE pw.database_id = pf.database_id
                         AND   pw.plan_id = pf.plan_id
                         AND   pw.warning_type = 'udf'
                         AND   pw.detail NOT LIKE N'% (CLR)'
                     )
                THEN N' and force a serial plan (the plan gives that as its NonParallelPlanReason).'
                ELSE N'.'
            END
    FROM #plan_facts AS pf
    CROSS APPLY
    (
        SELECT
            function_names =
                STUFF
                (
                    (
                        SELECT
                            N', ' + pw.detail
                        FROM #plan_warnings AS pw
                        WHERE pw.database_id = pf.database_id
                        AND   pw.plan_id = pf.plan_id
                        AND   pw.warning_type = 'udf'
                        GROUP BY
                            pw.detail
                        ORDER BY
                            pw.detail
                        FOR
                            XML
                            PATH(N''),
                            TYPE
                    ).value(N'./text()[1]', N'nvarchar(max)'),
                    1,
                    2,
                    N''
                )
    ) AS fn
    WHERE fn.function_names IS NOT NULL
    OPTION(RECOMPILE, MAXDOP 1/*sp_QuickieStore own statement*/);

    /*
    Rule 4: lookup with predicate
    The columns to add are the ones the lookup fetches and the ones of its own table that its predicate reads:
    with both in the index, the seek needs no lookup. In a self-join the predicate can also read the other
    alias of the same table, which is an outer row value, so the predicate columns are matched on the alias too. Lookups into system tables (schema sys) are left out.
    */
    INSERT
        #plan_findings
    WITH
        (TABLOCK)
    (
        database_id,
        plan_id,
        query_id,
        rule_id,
        rule_name,
        stmt_id,
        qp_id,
        node_id,
        object_name,
        finding
    )
    SELECT
        pf.database_id,
        pf.plan_id,
        pf.query_id,
        rule_id = 4,
        rule_name = 'lookup with predicate',
        po.stmt_id,
        po.qp_id,
        po.node_id,
        object_name = tn.table_name,
        finding =
            N'The lookup into ' + ISNULL(tn.table_name, N'a table') + N' applies its own predicate: ' +
            LEFT(po.pred_text COLLATE Latin1_General_BIN2, @pp_text_chars - CASE WHEN UNICODE(SUBSTRING(po.pred_text COLLATE Latin1_General_BIN2, @pp_text_chars, 1)) BETWEEN 55296 AND 56319 THEN 1 ELSE 0 END) +
            CASE
                WHEN LEN(po.pred_text COLLATE Latin1_General_BIN2) > @pp_text_chars
                THEN N'...'
                ELSE N''
            END +
            N'. Rows are fetched before they are filtered. ' +
            CASE
                WHEN fl.fetch_list IS NOT NULL
                AND  pl.pred_list IS NOT NULL
                THEN N'It fetches ' + fl.fetch_list + N' and filters on ' + pl.pred_list
                WHEN fl.fetch_list IS NOT NULL
                THEN N'It fetches ' + fl.fetch_list
                WHEN pl.pred_list IS NOT NULL
                THEN N'It fetches no other columns and filters on ' + pl.pred_list
                ELSE N'It fetches <columns not listed>'
            END +
            N': add them to the index the seek uses as INCLUDE (or key) columns. The number of lookups swings with the parameter values, so this is also a parameter sensitivity risk.'
    FROM #plan_operators AS po
    JOIN #plan_facts AS pf
      ON  pf.database_id = po.database_id
      AND pf.plan_id = po.plan_id
    CROSS APPLY
    (
        SELECT
            table_name =
                ISNULL(po.obj_database + N'.', N'') +
                ISNULL(po.obj_schema + N'.', N'') +
                po.obj_table
    ) AS tn
    CROSS APPLY
    (
        SELECT
            fetch_list =
                STUFF
                (
                    (
                        SELECT
                            N', ' + QUOTENAME(f.col_name)
                        FROM
                        (
                            SELECT
                                pc.col_name,
                                fetch_ord =
                                    MIN(pc.col_ord)
                            FROM #plan_columns AS pc
                            WHERE pc.database_id = po.database_id
                            AND   pc.plan_id = po.plan_id
                            AND   pc.stmt_id = po.stmt_id
                            AND   pc.qp_id = po.qp_id
                            AND   pc.node_id = po.node_id
                            AND   pc.col_role = 'fetch'
                            GROUP BY
                                pc.col_name
                        ) AS f
                        ORDER BY
                            f.fetch_ord
                        FOR
                            XML
                            PATH(N''),
                            TYPE
                    ).value(N'./text()[1]', N'nvarchar(max)'),
                    1,
                    2,
                    N''
                )
    ) AS fl
    CROSS APPLY
    (
        SELECT
            pred_list =
                STUFF
                (
                    (
                        SELECT
                            N', ' + QUOTENAME(k.col_name)
                        FROM
                        (
                            SELECT
                                pc.col_name,
                                pred_ord =
                                    MIN(pc.col_ord)
                            FROM #plan_columns AS pc
                            WHERE pc.database_id = po.database_id
                            AND   pc.plan_id = po.plan_id
                            AND   pc.stmt_id = po.stmt_id
                            AND   pc.qp_id = po.qp_id
                            AND   pc.node_id = po.node_id
                            AND   pc.col_role = 'lkpred'
                            AND   pc.col_table = po.obj_table
                            AND   ISNULL(pc.col_schema, N'') = ISNULL(po.obj_schema, N'')
                            AND   ISNULL(pc.col_database, N'') = ISNULL(po.obj_database, N'')
                            AND   NOT EXISTS
                                  (
                                      SELECT
                                          1/0
                                      FROM #plan_columns AS pf2
                                      WHERE pf2.database_id = pc.database_id
                                      AND   pf2.plan_id = pc.plan_id
                                      AND   pf2.stmt_id = pc.stmt_id
                                      AND   pf2.qp_id = pc.qp_id
                                      AND   pf2.node_id = pc.node_id
                                      AND   pf2.col_role = 'fetch'
                                      AND   pf2.col_name = pc.col_name
                                  )
                            GROUP BY
                                pc.col_name
                        ) AS k
                        ORDER BY
                            k.pred_ord
                        FOR
                            XML
                            PATH(N''),
                            TYPE
                    ).value(N'./text()[1]', N'nvarchar(max)'),
                    1,
                    2,
                    N''
                )
    ) AS pl
    WHERE
    (
         po.is_lookup = 1
      OR po.physical_op = N'RID Lookup'
    )
    AND   po.pred_text IS NOT NULL
    AND   ISNULL(po.obj_schema, N'') <> N'[sys]'
    OPTION(RECOMPILE, MAXDOP 1/*sp_QuickieStore own statement*/);

    /*
    Rule 5: NOT IN on nullable column
    The optimizer only adds the IS NULL handling when it cannot prove the column is NOT NULL.
    The handling is a Left Anti Semi Join; the IS NULL test is in its own predicate, or in the
    predicate or seek of an operator in its inner (second) branch, and it is on a column that an
    anti semi join in the plan compares with = (hash keys, merge columns or an equality in the
    predicate). An IS NULL on any other column, or a column compared with < or >, does not count.
    The query text must also have NOT IN or <> ALL: a hand-written wildcard such as
    NOT EXISTS (... WHERE t.v = o.v OR t.v IS NULL) puts the same shape in the plan as a
    correlated NOT IN, so the shape alone cannot tell them apart. The text test is a gate on the
    shape, not the proof: it can match a comment, but only a plan that already has the shape gets there.
    */
    IF @pp_has_lasj = 1
    BEGIN
        UPDATE
            pf
        SET
            pf.not_in_text = 1
        FROM #plan_facts AS pf
        WHERE EXISTS
              (
                  SELECT
                      1/0
                  FROM #plan_anti_cols AS nl
                  JOIN #plan_anti_cols AS eq
                    ON  eq.database_id = nl.database_id
                    AND eq.plan_id = nl.plan_id
                    AND eq.stmt_id = nl.stmt_id
                    AND eq.qp_id = nl.qp_id
                    AND eq.col_ref = nl.col_ref
                    AND eq.col_kind = 'eq'
                  WHERE nl.database_id = pf.database_id
                  AND   nl.plan_id = pf.plan_id
                  AND   nl.col_kind = 'isnull'
              )
        AND   EXISTS
              (
                  SELECT
                      1/0
                  FROM #query_store_query AS qsq
                  JOIN #query_store_query_text AS qsqt
                    ON  qsqt.database_id = qsq.database_id
                    AND qsqt.query_text_id = qsq.query_text_id
                  CROSS APPLY
                  (
                      /* the text without white space: any run of it can sit between the words */
                      SELECT
                          query_text =
                              REPLACE(REPLACE(REPLACE(REPLACE(
                                  CONVERT(nvarchar(max), qsqt.query_sql_text) COLLATE Latin1_General_100_BIN2,
                                  N' ', N''), NCHAR(9), N''), NCHAR(10), N''), NCHAR(13), N'') COLLATE Latin1_General_100_CI_AS
                  ) AS qt
                  WHERE qsq.database_id = pf.database_id
                  AND   qsq.query_id = pf.query_id
                  AND
                  (
                       /* the list, or a comment before it */
                       qt.query_text LIKE N'%NOTIN[(]%'
                    OR qt.query_text LIKE N'%NOTIN/*%'
                    OR qt.query_text LIKE N'%NOTIN--%'
                    OR qt.query_text LIKE N'%<>ALL[(]%'
                    OR qt.query_text LIKE N'%<>ALL/*%'
                    OR qt.query_text LIKE N'%<>ALL--%'
                    OR qt.query_text LIKE N'%!=ALL[(]%'
                    OR qt.query_text LIKE N'%!=ALL/*%'
                    OR qt.query_text LIKE N'%!=ALL--%'
                  )
              )
        OPTION(RECOMPILE, MAXDOP 1/*sp_QuickieStore own statement*/);

        WITH inner_nodes AS
        (
            SELECT
                lj.database_id,
                lj.plan_id,
                lj.stmt_id,
                lj.qp_id,
                lasj_node_id = lj.node_id,
                node_id = lj.node_id,
                is_inner = CONVERT(bit, 0)
            FROM #plan_operators AS lj
            WHERE lj.logical_op = N'Left Anti Semi Join'

            UNION ALL

            SELECT
                lj.database_id,
                lj.plan_id,
                lj.stmt_id,
                lj.qp_id,
                lasj_node_id = lj.node_id,
                node_id = e.child_node_id,
                is_inner = CONVERT(bit, 1)
            FROM #plan_operators AS lj
            JOIN #plan_edges AS e
              ON  e.database_id = lj.database_id
              AND e.plan_id = lj.plan_id
              AND e.stmt_id = lj.stmt_id
              AND e.qp_id = lj.qp_id
              AND e.parent_node_id = lj.node_id
              AND e.child_ordinal = 2
            WHERE lj.logical_op = N'Left Anti Semi Join'

            UNION ALL

            SELECT
                i.database_id,
                i.plan_id,
                i.stmt_id,
                i.qp_id,
                i.lasj_node_id,
                node_id = e.child_node_id,
                is_inner = CONVERT(bit, 1)
            FROM inner_nodes AS i
            JOIN #plan_edges AS e
              ON  e.database_id = i.database_id
              AND e.plan_id = i.plan_id
              AND e.stmt_id = i.stmt_id
              AND e.qp_id = i.qp_id
              AND e.parent_node_id = i.node_id
            WHERE i.is_inner = 1
        )
        INSERT
            #plan_findings
        WITH
            (TABLOCK)
        (
            database_id,
            plan_id,
            query_id,
            rule_id,
            rule_name,
            stmt_id,
            qp_id,
            node_id,
            finding
        )
        SELECT
            pf.database_id,
            pf.plan_id,
            pf.query_id,
            rule_id = 5,
            rule_name = 'NOT IN on nullable column',
            stmt_id = i.stmt_id,
            qp_id = i.qp_id,
            node_id =
                MIN(i.lasj_node_id),
            finding =
                N'The plan has an anti join that handles NULLs: it tests ' + nl.col_ref +
                N' IS NULL, and that column is one the anti join compares. The optimizer only adds that handling when it cannot prove ' +
                N'the column is NOT NULL, as with NOT IN over a nullable column. Rewrite with NOT EXISTS, or make the column NOT NULL.'
        FROM inner_nodes AS i
        JOIN #plan_anti_cols AS nl
          ON  nl.database_id = i.database_id
          AND nl.plan_id = i.plan_id
          AND nl.stmt_id = i.stmt_id
          AND nl.qp_id = i.qp_id
          AND nl.node_id = i.node_id
          AND nl.col_kind = 'isnull'
        JOIN #plan_facts AS pf
          ON  pf.database_id = i.database_id
          AND pf.plan_id = i.plan_id
        WHERE pf.not_in_text = 1
        AND   EXISTS
              (
                  SELECT
                      1/0
                  FROM #plan_anti_cols AS eq
                  WHERE eq.database_id = nl.database_id
                  AND   eq.plan_id = nl.plan_id
                  AND   eq.stmt_id = nl.stmt_id
                  AND   eq.qp_id = nl.qp_id
                  AND   eq.col_kind = 'eq'
                  AND   eq.col_ref = nl.col_ref
              )
        GROUP BY
            pf.database_id,
            pf.plan_id,
            pf.query_id,
            i.stmt_id,
            i.qp_id,
            nl.col_ref
        OPTION(RECOMPILE, MAXRECURSION 0, MAXDOP 1/*sp_QuickieStore own statement*/);
    END;

    /*
    Rule 6: implicit conversion prevents seek
    A warning is left out when a conversion in it is around a column of a system table (schema sys)
    and none is around any other column: nobody can change that data type.
    */
    INSERT
        #plan_findings
    WITH
        (TABLOCK)
    (
        database_id,
        plan_id,
        query_id,
        rule_id,
        rule_name,
        stmt_id,
        qp_id,
        node_id,
        finding
    )
    SELECT
        pf.database_id,
        pf.plan_id,
        pf.query_id,
        rule_id = 6,
        rule_name = 'implicit conversion prevents seek',
        pw.stmt_id,
        pw.qp_id,
        pw.node_id,
        finding =
            CASE
                WHEN wc.is_written = 0
                THEN N'An implicit conversion keeps SQL Server from using an index seek: '
                ELSE N'A conversion written in the query (CAST or CONVERT) is around the column and keeps SQL Server from using an index seek: '
            END +
            LEFT(pw.detail COLLATE Latin1_General_BIN2, @pp_text_chars - CASE WHEN UNICODE(SUBSTRING(pw.detail COLLATE Latin1_General_BIN2, @pp_text_chars, 1)) BETWEEN 55296 AND 56319 THEN 1 ELSE 0 END) +
            CASE
                WHEN LEN(pw.detail COLLATE Latin1_General_BIN2) > @pp_text_chars
                THEN N'...'
                ELSE N''
            END +
            CASE
                WHEN wc.is_written = 0
                THEN N'. Make the data types of the column and the value match.'
                ELSE N'. Compare the bare column with a value or a range instead.'
            END
    FROM #plan_warnings AS pw
    JOIN #plan_facts AS pf
      ON  pf.database_id = pw.database_id
      AND pf.plan_id = pw.plan_id
    CROSS APPLY
    (
        SELECT
            at =
                ISNULL
                (
                    NULLIF(CHARINDEX(N'CONVERT(', pw.detail), 0),
                    CHARINDEX(N'TRY_CAST(', pw.detail)
                )
    ) AS ex
    CROSS APPLY
    (
        /*
        Written: there is no implicit conversion, or the written one is around a column. Its first
        [name] is then not a variable or a parameter, which is what an auto parameterized value is,
        and no implicit conversion sits between the written one and that name.
        */
        SELECT
            is_written =
                CASE
                    WHEN CHARINDEX(N'CONVERT_IMPLICIT(', pw.detail) = 0
                    THEN 1
                    WHEN ex.at > 0
                    AND  SUBSTRING(pw.detail, NULLIF(CHARINDEX(N'[', pw.detail, ex.at), 0) + 1, 1) <> N'@'
                    AND  ISNULL(NULLIF(CHARINDEX(N'CONVERT_IMPLICIT(', pw.detail, ex.at), 0), 2147483647) > CHARINDEX(N'[', pw.detail, ex.at)
                    THEN 1
                    ELSE 0
                END
    ) AS wc
    CROSS APPLY
    (
        /*
        The first [name] after each conversion is its column: [database].[schema].[table].[column],
        or [alias].[column] when the table has an alias. An alias counts as a system table
        when every object with that alias in the statement is one.
        */
        SELECT
            system_columns =
                ISNULL(SUM(CASE WHEN cn.is_system = 1 THEN 1 ELSE 0 END), 0),
            other_columns =
                ISNULL(SUM(CASE WHEN cn.is_system = 0 AND cn.name_text NOT LIKE N'[[]@%' AND cn.name_text NOT LIKE N'[[]Expr[0-9]%' THEN 1 ELSE 0 END), 0)
        FROM
        (
            SELECT TOP (LEN(pw.detail))
                n =
                    ROW_NUMBER() OVER
                    (
                        ORDER BY
                            1/0
                    )
            FROM sys.all_columns AS ac
            WHERE EXISTS
                  (
                      SELECT
                          1/0
                      FROM #plan_objects AS pob
                      WHERE pob.database_id = pw.database_id
                      AND   pob.plan_id = pw.plan_id
                      AND   pob.stmt_id = pw.stmt_id
                      AND   pob.qp_id = pw.qp_id
                      AND   pob.obj_schema = N'[sys]'
                  )
        ) AS p
        CROSS APPLY
        (
            SELECT
                name_text =
                    SUBSTRING(pw.detail, NULLIF(CHARINDEX(N'[', pw.detail, p.n), 0), 600)
        ) AS nt
        CROSS APPLY
        (
            SELECT
                first_end =
                    CHARINDEX(N'].[', nt.name_text)
        ) AS fe
        CROSS APPLY
        (
            SELECT
                nt.name_text,
                is_system =
                    CASE
                        WHEN fe.first_end = 0
                        THEN 0
                        WHEN SUBSTRING(nt.name_text, fe.first_end, 9) = N'].[sys].['
                        THEN 1
                        /* Three or more parts, and the second one is not sys */
                        WHEN SUBSTRING(nt.name_text, CHARINDEX(N']', nt.name_text, fe.first_end + 1), 3) = N'].['
                        THEN 0
                        WHEN
                        (
                            SELECT
                                MIN(CASE WHEN pob.obj_schema = N'[sys]' THEN 1 ELSE 0 END)
                            FROM #plan_objects AS pob
                            WHERE pob.database_id = pw.database_id
                            AND   pob.plan_id = pw.plan_id
                            AND   pob.stmt_id = pw.stmt_id
                            AND   pob.qp_id = pw.qp_id
                            AND   pob.obj_alias = LEFT(nt.name_text, fe.first_end)
                        ) = 1
                        THEN 1
                        ELSE 0
                    END
        ) AS cn
        WHERE cn.name_text IS NOT NULL
        AND
        (
             SUBSTRING(pw.detail, p.n, 17) = N'CONVERT_IMPLICIT('
          OR SUBSTRING(pw.detail, p.n, 8) = N'CONVERT('
          OR SUBSTRING(pw.detail, p.n, 9) = N'TRY_CAST('
        )
    ) AS cc
    WHERE pw.warning_type = 'convert'
    AND NOT
    (
        cc.system_columns > 0
    AND cc.other_columns = 0
    )
    OPTION(RECOMPILE, MAXDOP 1/*sp_QuickieStore own statement*/);

    /*
    Rule 7: missing index request
    Only for plans that are expensive or run a lot, by Query Store's numbers.
    Requests on system tables (schema sys) are left out.
    */
    INSERT
        #plan_findings
    WITH
        (TABLOCK)
    (
        database_id,
        plan_id,
        query_id,
        rule_id,
        rule_name,
        object_name,
        finding
    )
    SELECT
        pf.database_id,
        pf.plan_id,
        pf.query_id,
        rule_id = 7,
        rule_name = 'missing index request',
        object_name = tn.table_name,
        finding =
            N'Missing index request on ' + ISNULL(tn.table_name, N'a table') +
            N' (estimated impact ' + ISNULL(CONVERT(nvarchar(30), CONVERT(decimal(38,1), pmi.impact)), N'?') + N'%): CREATE INDEX [ix_missing] ON ' +
            ISNULL(tn.table_name, N'<table>') + N' (' +
            ISNULL
            (
                NULLIF
                (
                    pmi.equality_cols +
                    CASE
                        WHEN pmi.equality_cols <> N''
                        AND  pmi.inequality_cols <> N''
                        THEN N', '
                        ELSE N''
                    END +
                    pmi.inequality_cols,
                    N''
                ),
                N'<none>'
            ) + N')' +
            CASE
                WHEN pmi.include_cols <> N''
                THEN N' INCLUDE (' + pmi.include_cols + N')'
                ELSE N''
            END + N';' +
            CASE
                WHEN pmi.n_equality + pmi.n_inequality > @pp_mi_max_keys
                THEN N' It has ' + CONVERT(nvarchar(20), pmi.n_equality + pmi.n_inequality) + N' key columns, which is a lot.'
                ELSE N''
            END +
            CASE
                WHEN pmi.n_include > @pp_mi_max_includes
                THEN N' It has ' + CONVERT(nvarchar(20), pmi.n_include) + N' included columns, which is a lot.'
                ELSE N''
            END +
            CASE
                WHEN pmi.requests_on_table > 1
                THEN N' The plan has ' + CONVERT(nvarchar(20), pmi.requests_on_table) + N' requests for this table: look at them together.'
                ELSE N''
            END
    FROM
    (
        SELECT
            m.*,
            requests_on_table =
                COUNT_BIG(*) OVER
                (
                    PARTITION BY
                        m.database_id,
                        m.plan_id,
                        m.mi_database,
                        m.mi_schema,
                        m.mi_table
                )
        FROM #plan_missing_indexes AS m
    ) AS pmi
    JOIN #plan_facts AS pf
      ON  pf.database_id = pmi.database_id
      AND pf.plan_id = pmi.plan_id
    CROSS APPLY
    (
        SELECT
            table_name =
                ISNULL(pmi.mi_database + N'.', N'') +
                ISNULL(pmi.mi_schema + N'.', N'') +
                pmi.mi_table
    ) AS tn
    WHERE
    (
         pf.avg_cpu_ms >= @pp_cpu_ms
      OR pf.avg_duration_ms >= @pp_duration_ms
      OR pf.executions_per_day >= @pp_execs_per_day
    )
    AND   ISNULL(pmi.mi_schema, N'') <> N'[sys]'
    OPTION(RECOMPILE, MAXDOP 1/*sp_QuickieStore own statement*/);

    /*
    Rule 8: late filter
    A Filter operator whose predicate reads a table column could have filtered earlier, in the scan or seek.
    A Filter that only probes a bitmap (pred_bitmap_only, as in rule 9) is the optimizer's own and is left out.
    A predicate that reads a computed value (an Expr) is checked part by part (the conditions of a
    top level AND). A part that reads an aggregate or window function result, directly or through a
    Compute Scalar chain, can only be checked here, so it does not count. Any other part that reads a
    table column, directly or through a Compute Scalar, counts. The plan has no text for each part, so
    the finding shows the whole predicate and says when part of it reads an aggregate or window result.
    */
    INSERT
        #plan_findings
    WITH
        (TABLOCK)
    (
        database_id,
        plan_id,
        query_id,
        rule_id,
        rule_name,
        stmt_id,
        qp_id,
        node_id,
        finding
    )
    SELECT
        pf.database_id,
        pf.plan_id,
        pf.query_id,
        rule_id = 8,
        rule_name = 'late filter',
        po.stmt_id,
        po.qp_id,
        po.node_id,
        finding =
            N'A Filter operator applies a predicate on table columns after the rows were read: ' +
            LEFT(po.pred_text COLLATE Latin1_General_BIN2, @pp_text_chars - CASE WHEN UNICODE(SUBSTRING(po.pred_text COLLATE Latin1_General_BIN2, @pp_text_chars, 1)) BETWEEN 55296 AND 56319 THEN 1 ELSE 0 END) +
            CASE
                WHEN LEN(po.pred_text COLLATE Latin1_General_BIN2) > @pp_text_chars
                THEN N'...'
                ELSE N''
            END +
            CASE
                WHEN fc.agg_parts > 0
                THEN N' (part of the predicate reads an aggregate or window function result, which only exists here; the table column part could filter earlier)'
                ELSE N''
            END +
            N'. Rows were read, joined or computed before they were thrown away; look for a way to filter earlier.'
    FROM #plan_operators AS po
    JOIN #plan_facts AS pf
      ON  pf.database_id = po.database_id
      AND pf.plan_id = po.plan_id
    CROSS APPLY
    (
        SELECT
            flag_parts =
                ISNULL(SUM(CASE WHEN fp.part_flag = 1 THEN 1 ELSE 0 END), 0),
            agg_parts =
                ISNULL(SUM(CASE WHEN fp.part_agg = 1 THEN 1 ELSE 0 END), 0)
        FROM #plan_filter_parts AS fp
        WHERE fp.database_id = po.database_id
        AND   fp.plan_id = po.plan_id
        AND   fp.stmt_id = po.stmt_id
        AND   fp.qp_id = po.qp_id
        AND   fp.node_id = po.node_id
    ) AS fc
    WHERE po.physical_op = N'Filter'
    AND   po.startup_expr = 0
    AND   po.pred_text IS NOT NULL
    AND   ISNULL(po.pred_bitmap_only, 0) = 0
    AND
    (
        (
            ISNULL(po.pred_expr_col, 0) = 0
        AND po.pred_base_col = 1
        )
     OR
        (
            po.pred_expr_col = 1
        AND fc.flag_parts > 0
        )
    )
    OPTION(RECOMPILE, MAXDOP 1/*sp_QuickieStore own statement*/);

    /*
    Rule 9: scan with residual predicate
    A predicate that only probes a bitmap is not residual
    */
    INSERT
        #plan_findings
    WITH
        (TABLOCK)
    (
        database_id,
        plan_id,
        query_id,
        rule_id,
        rule_name,
        stmt_id,
        qp_id,
        node_id,
        object_name,
        finding
    )
    SELECT
        pf.database_id,
        pf.plan_id,
        pf.query_id,
        rule_id = 9,
        rule_name = 'scan with residual predicate',
        po.stmt_id,
        po.qp_id,
        po.node_id,
        object_name = tn.table_name,
        finding =
            N'The scan of ' + ISNULL(tn.table_name, N'a table') + N' (' + FORMAT(po.table_cardinality, 'N0') +
            N' rows) applies a predicate to every row it reads: ' +
            LEFT(po.pred_text COLLATE Latin1_General_BIN2, @pp_text_chars - CASE WHEN UNICODE(SUBSTRING(po.pred_text COLLATE Latin1_General_BIN2, @pp_text_chars, 1)) BETWEEN 55296 AND 56319 THEN 1 ELSE 0 END) +
            CASE
                WHEN LEN(po.pred_text COLLATE Latin1_General_BIN2) > @pp_text_chars
                THEN N'...'
                ELSE N''
            END +
            CASE
                WHEN po.pred_intrinsic = 1
                OR   po.pred_convert = 1
                OR   po.pred_if = 1
                OR   po.pred_like_lead = 1
                OR   po.pred_cast = 1
                THEN N'. The part that rule 10 flags has to be rewritten before an index can seek on it' +
                     CASE
                         WHEN po.pred_convert = 1
                         THEN N'; a char or varchar column with a Windows collation can still seek when compared with nvarchar.'
                         ELSE N'.'
                     END
                ELSE N'. An index on the predicate columns would let it seek.'
            END
    FROM #plan_operators AS po
    JOIN #plan_facts AS pf
      ON  pf.database_id = po.database_id
      AND pf.plan_id = po.plan_id
    CROSS APPLY
    (
        SELECT
            table_name =
                ISNULL(po.obj_database + N'.', N'') +
                ISNULL(po.obj_schema + N'.', N'') +
                po.obj_table
    ) AS tn
    WHERE po.is_scan = 1
    AND   po.pred_text IS NOT NULL
    AND   po.table_cardinality >= @pp_scan_rows
    AND   ISNULL(po.pred_bitmap_only, 0) = 0
    OPTION(RECOMPILE, MAXDOP 1/*sp_QuickieStore own statement*/);

    /*
    Rule 10: non-SARGable predicate
    Read from the predicate in the plan: a function, a conversion (implicit, or written and unable to seek), a CASE or COALESCE around a column,
    or a LIKE that starts with %
    */
    INSERT
        #plan_findings
    WITH
        (TABLOCK)
    (
        database_id,
        plan_id,
        query_id,
        rule_id,
        rule_name,
        stmt_id,
        qp_id,
        node_id,
        object_name,
        finding
    )
    SELECT
        pf.database_id,
        pf.plan_id,
        pf.query_id,
        rule_id = 10,
        rule_name = 'non-SARGable predicate',
        po.stmt_id,
        po.qp_id,
        po.node_id,
        object_name = tn.table_name,
        finding =
            N'The scan of ' + ISNULL(tn.table_name, N'a table') + N' has a predicate that cannot use an index seek (' +
            STUFF
            (
                CASE
                    WHEN po.pred_intrinsic = 1
                    THEN N', a function wraps a column'
                    ELSE N''
                END +
                CASE
                    WHEN po.pred_convert = 1
                    THEN N', an implicit conversion wraps a column'
                    ELSE N''
                END +
                CASE
                    WHEN po.pred_cast = 1
                    THEN N', an explicit conversion (CAST or CONVERT) wraps a column'
                    ELSE N''
                END +
                CASE
                    WHEN po.pred_if = 1
                    THEN N', a CASE or COALESCE wraps a column'
                    ELSE N''
                END +
                CASE
                    WHEN po.pred_like_lead = 1
                    THEN N', LIKE starts with a wildcard'
                    ELSE N''
                END,
                1,
                2,
                N''
            ) + N'): ' +
            LEFT(po.pred_text COLLATE Latin1_General_BIN2, @pp_text_chars - CASE WHEN UNICODE(SUBSTRING(po.pred_text COLLATE Latin1_General_BIN2, @pp_text_chars, 1)) BETWEEN 55296 AND 56319 THEN 1 ELSE 0 END) +
            CASE
                WHEN LEN(po.pred_text COLLATE Latin1_General_BIN2) > @pp_text_chars
                THEN N'...'
                ELSE N''
            END +
            CASE
                WHEN po.pred_convert = 1
                THEN N'; a char or varchar column with a Windows collation can still seek when compared with nvarchar.'
                ELSE N''
            END
    FROM #plan_operators AS po
    JOIN #plan_facts AS pf
      ON  pf.database_id = po.database_id
      AND pf.plan_id = po.plan_id
    CROSS APPLY
    (
        SELECT
            table_name =
                ISNULL(po.obj_database + N'.', N'') +
                ISNULL(po.obj_schema + N'.', N'') +
                po.obj_table
    ) AS tn
    WHERE po.is_scan = 1
    AND   po.pred_text IS NOT NULL
    AND
    (
         po.pred_intrinsic = 1
      OR po.pred_convert = 1
      OR po.pred_if = 1
      OR po.pred_like_lead = 1
      OR po.pred_cast = 1
    )
    OPTION(RECOMPILE, MAXDOP 1/*sp_QuickieStore own statement*/);

    /*
    Rule 11: table-valued function
    A table-valued function operator with a schema is a function you wrote
    (built in functions have none); inline functions are expanded and do not show up.
    A CLR function and a multi-statement T-SQL function look the same in the plan.
    The ones that SQL Server ships (schema sys) are left out
    */
    INSERT
        #plan_findings
    WITH
        (TABLOCK)
    (
        database_id,
        plan_id,
        query_id,
        rule_id,
        rule_name,
        stmt_id,
        qp_id,
        node_id,
        object_name,
        finding
    )
    SELECT
        pf.database_id,
        pf.plan_id,
        pf.query_id,
        rule_id = 11,
        rule_name = 'table-valued function',
        po.stmt_id,
        po.qp_id,
        po.node_id,
        object_name = tn.table_name,
        finding =
            N'The plan calls the table-valued function ' + ISNULL(tn.table_name, N'') +
            N', which the optimizer cannot see into and usually guesses at row counts for. If it is a T-SQL function, an inline one is usually the fix.'
    FROM #plan_operators AS po
    JOIN #plan_facts AS pf
      ON  pf.database_id = po.database_id
      AND pf.plan_id = po.plan_id
    CROSS APPLY
    (
        SELECT
            table_name =
                ISNULL(po.obj_database + N'.', N'') +
                ISNULL(po.obj_schema + N'.', N'') +
                po.obj_table
    ) AS tn
    WHERE po.physical_op = N'Table-valued function'
    AND   po.obj_schema <> N'[sys]'
    OPTION(RECOMPILE, MAXDOP 1/*sp_QuickieStore own statement*/);

    /*
    Rule 12: TOP over scan
    A TopN Sort over a scan, or a Top over a scan that filters; the scan may sit under a Compute Scalar or Parallelism.
    A Top (1) is skipped: the optimizer adds one for EXISTS and for the NOT IN null check, and a plain unordered TOP (1) does not count.
    */
    IF @pp_has_top = 1
    BEGIN
        INSERT
            #plan_findings
        WITH
            (TABLOCK)
        (
            database_id,
            plan_id,
            query_id,
            rule_id,
            rule_name,
            stmt_id,
            qp_id,
            node_id,
            object_name,
            finding
        )
        SELECT
            pf.database_id,
            pf.plan_id,
            pf.query_id,
            rule_id = 12,
            rule_name = 'TOP over scan',
            top_op.stmt_id,
            top_op.qp_id,
            top_op.node_id,
            object_name = tn.table_name,
            finding =
                N'A ' +
                CASE
                    WHEN top_op.logical_op = N'TopN Sort'
                    THEN N'TopN Sort'
                    ELSE N'Top'
                END +
                N' sits over a scan of ' + ISNULL(tn.table_name, N'a table') +
                CASE
                    WHEN top_op.logical_op = N'TopN Sort'
                    THEN N': the whole table is read and sorted to find the top rows. An index in the ORDER BY order lets it read only the rows it needs.'
                    ELSE N' that filters rows (' + LEFT(sc.pred_text COLLATE Latin1_General_BIN2, @pp_text_chars - CASE WHEN UNICODE(SUBSTRING(sc.pred_text COLLATE Latin1_General_BIN2, @pp_text_chars, 1)) BETWEEN 55296 AND 56319 THEN 1 ELSE 0 END) +
                         CASE
                             WHEN LEN(sc.pred_text COLLATE Latin1_General_BIN2) > @pp_text_chars
                             THEN N'...'
                             ELSE N''
                         END +
                         N'): the scan can read a lot of the table before it finds enough matching rows. An index on the filter columns helps.'
                END
        FROM #plan_operators AS top_op
        JOIN #plan_facts AS pf
          ON  pf.database_id = top_op.database_id
          AND pf.plan_id = top_op.plan_id
        JOIN #plan_relations AS rl
          ON  rl.database_id = top_op.database_id
          AND rl.plan_id = top_op.plan_id
          AND rl.stmt_id = top_op.stmt_id
          AND rl.qp_id = top_op.qp_id
          AND rl.node_id = top_op.node_id
        JOIN #plan_operators AS c1
          ON  c1.database_id = top_op.database_id
          AND c1.plan_id = top_op.plan_id
          AND c1.stmt_id = top_op.stmt_id
          AND c1.qp_id = top_op.qp_id
          AND c1.node_id = rl.child_1_id
        LEFT JOIN #plan_operators AS c2
          ON  c2.database_id = c1.database_id
          AND c2.plan_id = c1.plan_id
          AND c2.stmt_id = c1.stmt_id
          AND c2.qp_id = c1.qp_id
          AND c2.node_id = rl.gchild_1_id
          AND c1.physical_op IN (N'Compute Scalar', N'Parallelism')
        CROSS APPLY
        (
            SELECT
                is_scan =
                    CASE
                        WHEN c1.is_scan = 1
                        THEN c1.is_scan
                        ELSE c2.is_scan
                    END,
                pred_text =
                    CASE
                        WHEN c1.is_scan = 1
                        THEN c1.pred_text
                        ELSE c2.pred_text
                    END,
                obj_database =
                    CASE
                        WHEN c1.is_scan = 1
                        THEN c1.obj_database
                        ELSE c2.obj_database
                    END,
                obj_schema =
                    CASE
                        WHEN c1.is_scan = 1
                        THEN c1.obj_schema
                        ELSE c2.obj_schema
                    END,
                obj_table =
                    CASE
                        WHEN c1.is_scan = 1
                        THEN c1.obj_table
                        ELSE c2.obj_table
                    END
        ) AS sc
        CROSS APPLY
        (
            SELECT
                table_name =
                    ISNULL(sc.obj_database + N'.', N'') +
                    ISNULL(sc.obj_schema + N'.', N'') +
                    sc.obj_table
        ) AS tn
        WHERE
        (
             top_op.logical_op = N'TopN Sort'
          OR
            (
                top_op.physical_op = N'Top'
            AND ISNULL(top_op.top_one, 0) = 0
            )
        )
        AND   sc.is_scan = 1
        AND
        (
             top_op.logical_op = N'TopN Sort'
          OR sc.pred_text IS NOT NULL
        )
        OPTION(RECOMPILE, MAXDOP 1/*sp_QuickieStore own statement*/);
    END;

    /*
    Rule 13: many-to-many merge join
    The m2m pass leaves out the ones that only read system tables.
    */
    IF @pp_has_merge_join = 1
    BEGIN
        INSERT
            #plan_findings
        WITH
            (TABLOCK)
        (
            database_id,
            plan_id,
            query_id,
            rule_id,
            rule_name,
            stmt_id,
            qp_id,
            node_id,
            finding
        )
        SELECT
            pf.database_id,
            pf.plan_id,
            pf.query_id,
            rule_id = 13,
            rule_name = 'many-to-many merge join',
            po.stmt_id,
            po.qp_id,
            po.node_id,
            finding =
                N'A Merge Join is many-to-many: neither input is unique on the join columns, so SQL Server keeps the duplicate rows in a worktable in tempdb. Unique indexes or a different join may avoid it.'
        FROM #plan_operators AS po
        JOIN #plan_facts AS pf
          ON  pf.database_id = po.database_id
          AND pf.plan_id = po.plan_id
        WHERE po.physical_op = N'Merge Join'
        AND   po.many_to_many = 1
        OPTION(RECOMPILE, MAXDOP 1/*sp_QuickieStore own statement*/);
    END;

    /*
    Rule 14: table variable
    A scan of a table variable estimated at one row, feeding a join, below compatibility level 150.
    Table valued parameters look the same.
    */
    INSERT
        #plan_findings
    WITH
        (TABLOCK)
    (
        database_id,
        plan_id,
        query_id,
        rule_id,
        rule_name,
        stmt_id,
        qp_id,
        node_id,
        object_name,
        finding
    )
    SELECT
        pf.database_id,
        pf.plan_id,
        pf.query_id,
        rule_id = 14,
        rule_name = 'table variable',
        po.stmt_id,
        po.qp_id,
        po.node_id,
        object_name = po.obj_table,
        finding =
            N'The plan scans the table variable ' + po.obj_table +
            N' with an estimate of 1 row, at compatibility level ' + CONVERT(nvarchar(20), pf.compatibility_level) +
            N', and joins it. Table variables below level 150 get a fixed one row guess however many rows they hold; a temp table gets real statistics. Table valued parameters look the same here.'
    FROM #plan_operators AS po
    JOIN #plan_facts AS pf
      ON  pf.database_id = po.database_id
      AND pf.plan_id = po.plan_id
    JOIN #plan_relations AS rl
      ON  rl.database_id = po.database_id
      AND rl.plan_id = po.plan_id
      AND rl.stmt_id = po.stmt_id
      AND rl.qp_id = po.qp_id
      AND rl.node_id = po.node_id
    WHERE po.is_scan = 1
    AND   LEFT(po.obj_table, 2) = N'[@'
    AND   po.est_rows = 1
    AND   pf.compatibility_level < 150
    AND
    (
         rl.parent_op IN (N'Nested Loops', N'Hash Match', N'Merge Join')
      OR
        (
            rl.parent_op IN (N'Compute Scalar', N'Sort', N'Filter', N'Parallelism')
        AND rl.gp_op IN (N'Nested Loops', N'Hash Match', N'Merge Join')
        )
    )
    OPTION(RECOMPILE, MAXDOP 1/*sp_QuickieStore own statement*/);

    /*
    Rule 15: remote query
    */
    INSERT
        #plan_findings
    WITH
        (TABLOCK)
    (
        database_id,
        plan_id,
        query_id,
        rule_id,
        rule_name,
        stmt_id,
        qp_id,
        node_id,
        object_name,
        finding
    )
    SELECT
        pf.database_id,
        pf.plan_id,
        pf.query_id,
        rule_id = 15,
        rule_name = 'remote query',
        po.stmt_id,
        po.qp_id,
        po.node_id,
        object_name = po.obj_table,
        finding =
            N'The plan has a ' + po.physical_op + N' operator: part of the query runs on a linked server, where the optimizer has few statistics and cannot always push predicates down.'
    FROM #plan_operators AS po
    JOIN #plan_facts AS pf
      ON  pf.database_id = po.database_id
      AND pf.plan_id = po.plan_id
    WHERE po.physical_op IN
          (
              N'Remote Query',
              N'Remote Scan',
              N'Remote Index Scan',
              N'Remote Index Seek',
              N'Remote Insert',
              N'Remote Update',
              N'Remote Delete'
          )
    /* A bulk load is local */
    AND   ISNULL(po.is_bulk_load, 0) = 0
    OPTION(RECOMPILE, MAXDOP 1/*sp_QuickieStore own statement*/);

    /*
    Rule 16: wide DML
    One INSERT, UPDATE, DELETE or MERGE statement that maintains many indexes.
    An object with no table name is not one of yours: a cursor worktable ([CWT_PrimaryKey]) is left out,
    and so are system tables (schema sys). The XML and spatial indexes of your own tables are stored
    in internal tables in schema sys, so those count.
    */
    INSERT
        #plan_dml_indexes
    WITH
        (TABLOCK)
    (
        database_id,
        plan_id,
        stmt_id,
        obj_schema,
        obj_table,
        obj_index
    )
    SELECT
        pob.database_id,
        pob.plan_id,
        pob.stmt_id,
        pob.obj_schema,
        pob.obj_table,
        pob.obj_index
    FROM #plan_objects AS pob
    JOIN #plan_operators AS po
      ON  po.database_id = pob.database_id
      AND po.plan_id = pob.plan_id
      AND po.stmt_id = pob.stmt_id
      AND po.qp_id = pob.qp_id
      AND po.node_id = pob.node_id
    WHERE pob.obj_index IS NOT NULL
    AND   pob.obj_table IS NOT NULL
    AND
    (
         ISNULL(pob.obj_schema, N'') <> N'[sys]'
      OR pob.obj_table LIKE N'[[]xml[_]index[_]nodes[_]%'
      OR pob.obj_table LIKE N'[[]extended[_]index[_]%'
    )
    AND
    (
         po.physical_op LIKE N'%Insert'
      OR po.physical_op LIKE N'%Update'
      OR po.physical_op LIKE N'%Delete'
      OR po.physical_op LIKE N'%Merge'
    )
    AND   po.physical_op NOT LIKE N'Remote%'
    GROUP BY
        pob.database_id,
        pob.plan_id,
        pob.stmt_id,
        pob.obj_schema,
        pob.obj_table,
        pob.obj_index
    OPTION(RECOMPILE, MAXDOP 1/*sp_QuickieStore own statement*/);

    INSERT
        #plan_findings
    WITH
        (TABLOCK)
    (
        database_id,
        plan_id,
        query_id,
        rule_id,
        rule_name,
        object_name,
        finding
    )
    SELECT
        pf.database_id,
        pf.plan_id,
        pf.query_id,
        rule_id = 16,
        rule_name = 'wide DML',
        object_name =
            CASE
                WHEN dm.min_table = dm.max_table
                THEN dm.min_table
            END,
        finding =
            N'One ' + ISNULL(dm.stmt_type, N'DML') + N' statement maintains ' + CONVERT(nvarchar(20), dm.index_count) +
            N' indexes (' + dm.index_names + N'). Every row written is written once per index; check that each index earns its cost.'
    FROM
    (
        SELECT
            d.database_id,
            d.plan_id,
            d.stmt_id,
            stmt_type = MAX(ps.stmt_type),
            index_count = COUNT_BIG(*),
            min_table = MIN(d.obj_table),
            max_table = MAX(d.obj_table),
            index_names =
                STUFF
                (
                    (
                        SELECT
                            N', ' + d2.obj_index
                        FROM #plan_dml_indexes AS d2
                        WHERE d2.database_id = d.database_id
                        AND   d2.plan_id = d.plan_id
                        AND   d2.stmt_id = d.stmt_id
                        ORDER BY
                            d2.obj_index
                        FOR
                            XML
                            PATH(N''),
                            TYPE
                    ).value(N'./text()[1]', N'nvarchar(max)'),
                    1,
                    2,
                    N''
                )
        FROM #plan_dml_indexes AS d
        LEFT JOIN #plan_statements AS ps
          ON  ps.database_id = d.database_id
          AND ps.plan_id = d.plan_id
          AND ps.stmt_id = d.stmt_id
        GROUP BY
            d.database_id,
            d.plan_id,
            d.stmt_id
        HAVING
            COUNT_BIG(*) >= @pp_wide_dml_indexes
    ) AS dm
    JOIN #plan_facts AS pf
      ON  pf.database_id = dm.database_id
      AND pf.plan_id = dm.plan_id
    OPTION(RECOMPILE, MAXDOP 1/*sp_QuickieStore own statement*/);

    /*
    Rule 17: Standard Edition batch mode DOP 2
    Standard Edition caps batch mode at DOP 2. The plan used batch mode, Query Store saw DOP 2,
    and the effective MAXDOP (server, database scoped) is 0 or higher than 2, and the server has more than
    2 visible online schedulers to give it (MAXDOP 0 or above the scheduler count means all schedulers):
    then the cap is what did it.
    No Query Store hint and no plan guide asked for MAXDOP 2. The MAXDOP settings were read above.
    A MAXDOP 2 written in the query text cannot be told apart, so the finding says "likely".
    */
    IF @pp_engine_edition = 2
    BEGIN
        INSERT
            #plan_findings
        WITH
            (TABLOCK)
        (
            database_id,
            plan_id,
            query_id,
            rule_id,
            rule_name,
            finding
        )
        SELECT
            pf.database_id,
            pf.plan_id,
            pf.query_id,
            rule_id = 17,
            rule_name = 'Standard Edition batch mode DOP 2',
            finding =
                N'The plan uses batch mode and ran at DOP 2, and this is Standard Edition, which limits batch mode to DOP 2. Effective MAXDOP is ' +
                CASE
                    WHEN em.effective_maxdop = 0
                    THEN N'0 (all cores)'
                    ELSE CONVERT(nvarchar(20), em.effective_maxdop)
                END +
                N' and the server has ' + CONVERT(nvarchar(20), @pp_schedulers) +
                N' visible online schedulers, so the cap is the likely cause. Row mode plans can use more; whether that is better depends on the query.'
        FROM #plan_facts AS pf
        LEFT JOIN #plan_database_maxdop AS dm
          ON dm.database_id = pf.database_id
        CROSS APPLY
        (
            SELECT
                effective_maxdop =
                    CASE
                        WHEN ISNULL(dm.maxdop, 0) > 0
                        THEN dm.maxdop
                        ELSE ISNULL(@pp_server_maxdop, 0)
                    END
        ) AS em
        CROSS APPLY
        (
            SELECT
                usable_dop =
                    CASE
                        WHEN em.effective_maxdop = 0
                        OR   em.effective_maxdop > @pp_schedulers
                        THEN @pp_schedulers
                        ELSE em.effective_maxdop
                    END
        ) AS ud
        WHERE pf.max_dop = 2
        AND   @pp_schedulers IS NOT NULL
        AND   pf.qs_hint_maxdop_2 = 0
        AND   NOT EXISTS
              (
                  SELECT
                      1/0
                  FROM #plan_statements AS ps
                  WHERE ps.database_id = pf.database_id
                  AND   ps.plan_id = pf.plan_id
                  AND   ps.plan_guide_name IS NOT NULL
              )
        AND   ud.usable_dop > 2
        AND   EXISTS
              (
                  SELECT
                      1/0
                  FROM #plan_operators AS po
                  WHERE po.database_id = pf.database_id
                  AND   po.plan_id = pf.plan_id
                  AND   po.exec_mode = N'Batch'
              )
        OPTION(RECOMPILE, MAXDOP 1/*sp_QuickieStore own statement*/);
    END;

    /*
    Rule 18: scan on inner side of nested loops
    The scan is the inner (second) child of a Nested Loops join, directly or under a chain of compute
    scalars, lazy spools, Top, Sort, aggregates, Filter, Segment and Parallelism. The chain is walked up
    from the scan until it reaches a Nested Loops. Any other operator stops it, so does an eager spool
    (rule 1 covers that: the scan runs once and the spool is read for each outer row) and a Row Count
    Spool (it only counts rows, it does not replay the scan).
    */
    IF @pp_has_nested_loops = 1
    BEGIN
        WITH climb AS
        (
            SELECT
                po.database_id,
                po.plan_id,
                po.stmt_id,
                po.qp_id,
                scan_node_id = po.node_id,
                cur_node_id = po.node_id,
                /* only compute scalars so far, and a Top directly above the scan */
                is_direct = CONVERT(bit, 1),
                under_top = CONVERT(bit, 0)
            FROM #plan_operators AS po
            WHERE po.is_scan = 1
            AND   po.table_cardinality >= @pp_scan_rows

            UNION ALL

            SELECT
                c.database_id,
                c.plan_id,
                c.stmt_id,
                c.qp_id,
                c.scan_node_id,
                cur_node_id = e.parent_node_id,
                is_direct =
                    CONVERT
                    (
                        bit,
                        CASE
                            WHEN c.is_direct = 1
                            AND  pa.physical_op = N'Compute Scalar'
                            THEN 1
                            ELSE 0
                        END
                    ),
                under_top =
                    CONVERT
                    (
                        bit,
                        CASE
                            WHEN c.is_direct = 1
                            AND  pa.physical_op = N'Top'
                            THEN 1
                            ELSE c.under_top
                        END
                    )
            FROM climb AS c
            JOIN #plan_edges AS e
              ON  e.database_id = c.database_id
              AND e.plan_id = c.plan_id
              AND e.stmt_id = c.stmt_id
              AND e.qp_id = c.qp_id
              AND e.child_node_id = c.cur_node_id
            JOIN #plan_operators AS pa
              ON  pa.database_id = e.database_id
              AND pa.plan_id = e.plan_id
              AND pa.stmt_id = e.stmt_id
              AND pa.qp_id = e.qp_id
              AND pa.node_id = e.parent_node_id
            WHERE pa.physical_op IN (N'Compute Scalar', N'Top', N'Sort', N'Stream Aggregate', N'Filter', N'Segment', N'Parallelism')
            OR
            (
                    pa.physical_op = N'Hash Match'
                AND pa.logical_op IN (N'Aggregate', N'Partial Aggregate', N'Flow Distinct')
            )
            OR
            (
                    pa.physical_op IN (N'Table Spool', N'Index Spool')
                AND pa.logical_op = N'Lazy Spool'
            )
        )
        INSERT
            #plan_findings
        WITH
            (TABLOCK)
        (
            database_id,
            plan_id,
            query_id,
            rule_id,
            rule_name,
            stmt_id,
            qp_id,
            node_id,
            object_name,
            finding
        )
        SELECT
            pf.database_id,
            pf.plan_id,
            pf.query_id,
            rule_id = 18,
            rule_name = 'scan on inner side of nested loops',
            po.stmt_id,
            po.qp_id,
            po.node_id,
            object_name = tn.table_name,
            finding =
                N'The scan of ' + ISNULL(tn.table_name, N'a table') + N' (' + FORMAT(po.table_cardinality, 'N0') +
                N' rows) is on the inner side of a Nested Loops join, so it can run again for each row from the outer side. The plan cannot show how many times it ran: if the outer side returns more than a few rows, an index on the join columns lets it seek instead.'
        FROM climb AS c
        JOIN #plan_edges AS e
          ON  e.database_id = c.database_id
          AND e.plan_id = c.plan_id
          AND e.stmt_id = c.stmt_id
          AND e.qp_id = c.qp_id
          AND e.child_node_id = c.cur_node_id
          AND e.child_ordinal = 2
        JOIN #plan_operators AS nl
          ON  nl.database_id = e.database_id
          AND nl.plan_id = e.plan_id
          AND nl.stmt_id = e.stmt_id
          AND nl.qp_id = e.qp_id
          AND nl.node_id = e.parent_node_id
          AND nl.physical_op = N'Nested Loops'
        JOIN #plan_operators AS po
          ON  po.database_id = c.database_id
          AND po.plan_id = c.plan_id
          AND po.stmt_id = c.stmt_id
          AND po.qp_id = c.qp_id
          AND po.node_id = c.scan_node_id
        JOIN #plan_facts AS pf
          ON  pf.database_id = po.database_id
          AND pf.plan_id = po.plan_id
        CROSS APPLY
        (
            SELECT
                table_name =
                    ISNULL(po.obj_database + N'.', N'') +
                    ISNULL(po.obj_schema + N'.', N'') +
                    po.obj_table
        ) AS tn
        /* a Top over a scan with no predicate reads one row each time, as in the empty set check of NOT IN */
        WHERE NOT (c.under_top = 1 AND po.pred_text IS NULL)
        OPTION(RECOMPILE, MAXRECURSION 0, MAXDOP 1/*sp_QuickieStore own statement*/);
    END;

    /*
    Rule 19: long compile
    */
    INSERT
        #plan_findings
    WITH
        (TABLOCK)
    (
        database_id,
        plan_id,
        query_id,
        rule_id,
        rule_name,
        finding
    )
    SELECT
        pf.database_id,
        pf.plan_id,
        pf.query_id,
        rule_id = 19,
        rule_name = 'long compile',
        finding =
            N'The plan takes ' + FORMAT(pf.avg_compile_duration_ms, 'N0') +
            N' ms on average to compile. Every recompile pays that again: check why it recompiles, and whether the query can be simpler.'
    FROM #plan_facts AS pf
    WHERE pf.avg_compile_duration_ms >= @pp_compile_ms
    OPTION(RECOMPILE, MAXDOP 1/*sp_QuickieStore own statement*/);

    IF @troubleshoot_performance = 1
    BEGIN
        SET STATISTICS XML OFF;

        EXECUTE sys.sp_executesql
            @troubleshoot_update,
          N'@current_table nvarchar(100)',
            @current_table;

        EXECUTE sys.sp_executesql
            @troubleshoot_info,
          N'@sql nvarchar(max),
            @current_table nvarchar(100)',
            @pp_troubleshoot_sql,
            @current_table;
    END;

    /*
    Return the findings: one row per plan and rule. The first few findings are joined, and the object
    names and node ids (lowest node ids first) are listed the same way, each with "and N more" when
    there are more. A finding with no node id still counts toward the findings. Identical finding
    texts count once. A cursor has a QueryPlan for each phase and each numbers its operators from 0,
    so a node id from a cursor phase is listed with the phase: "3 (fetch), 3 (populate)".
    */
    SELECT
        @current_table = 'plan parsing: returning findings';

    IF @troubleshoot_performance = 1
    BEGIN
        EXECUTE sys.sp_executesql
            @troubleshoot_insert,
          N'@current_table nvarchar(100)',
            @current_table;

        SET STATISTICS XML ON;
    END;

    UPDATE
        pfi
    SET
        pfi.phase =
            CASE ps.operation_type
                WHEN N'PopulateQuery'
                THEN 'populate'
                WHEN N'FetchQuery'
                THEN 'fetch'
                WHEN N'RefreshQuery'
                THEN 'refresh'
            END
    FROM #plan_findings AS pfi
    JOIN #plan_statements AS ps
      ON  ps.database_id = pfi.database_id
      AND ps.plan_id = pfi.plan_id
      AND ps.stmt_id = pfi.stmt_id
      AND ps.qp_id = pfi.qp_id
    WHERE ps.operation_type IS NOT NULL
    OPTION(RECOMPILE/*sp_QuickieStore own statement*/);

    SELECT
        database_name = DB_NAME(fg.database_id),
        fg.query_id,
        fg.plan_id,
        fg.rule_id,
        fg.rule_name,
        finding =
            fx.finding +
            CASE
                WHEN fg.finding_count > @pp_findings_shown
                THEN N' | and ' + CONVERT(nvarchar(20), fg.finding_count - @pp_findings_shown) + N' more'
                ELSE N''
            END,
        object_name =
            ox.object_names +
            CASE
                WHEN fg.object_count > @pp_findings_shown
                THEN N' and ' + CONVERT(nvarchar(20), fg.object_count - @pp_findings_shown) + N' more'
                ELSE N''
            END,
        node_ids =
            nx.node_ids +
            CASE
                WHEN fg.node_count > @pp_node_ids_shown
                THEN N' and ' + CONVERT(nvarchar(20), fg.node_count - @pp_node_ids_shown) + N' more'
                ELSE N''
            END
    FROM
    (
        SELECT
            pfi.database_id,
            pfi.plan_id,
            pfi.query_id,
            pfi.rule_id,
            pfi.rule_name,
            finding_count =
                COUNT_BIG(DISTINCT pfi.finding),
            /*
            The two counts skip the findings with no object or no node id before they count,
            so the aggregate never sees a NULL (that sent "Null value is eliminated" to the client)
            */
            object_count =
                (
                    SELECT
                        COUNT_BIG(DISTINCT f4.object_name)
                    FROM #plan_findings AS f4
                    WHERE f4.database_id = pfi.database_id
                    AND   f4.plan_id = pfi.plan_id
                    AND   f4.rule_id = pfi.rule_id
                    AND   f4.object_name IS NOT NULL
                ),
            node_count =
                (
                    SELECT
                        COUNT_BIG(DISTINCT CONVERT(varchar(30), ISNULL(f5.stmt_id, 0)) + '.' + CONVERT(varchar(30), ISNULL(f5.qp_id, 0)) + '.' + CONVERT(varchar(30), f5.node_id))
                    FROM #plan_findings AS f5
                    WHERE f5.database_id = pfi.database_id
                    AND   f5.plan_id = pfi.plan_id
                    AND   f5.rule_id = pfi.rule_id
                    AND   f5.node_id IS NOT NULL
                )
        FROM #plan_findings AS pfi
        GROUP BY
            pfi.database_id,
            pfi.plan_id,
            pfi.query_id,
            pfi.rule_id,
            pfi.rule_name
    ) AS fg
    CROSS APPLY
    (
        SELECT
            finding =
                STUFF
                (
                    (
                        SELECT TOP (@pp_findings_shown)
                            N' | ' + f1.finding
                        FROM
                        (
                            SELECT
                                f0.finding,
                                /* the lowest node id, NULL when the finding has none, without a NULL reaching MIN */
                                node_id =
                                    NULLIF(MIN(ISNULL(f0.node_id, 2147483647)), 2147483647),
                                finding_id =
                                    MIN(f0.finding_id)
                            FROM #plan_findings AS f0
                            WHERE f0.database_id = fg.database_id
                            AND   f0.plan_id = fg.plan_id
                            AND   f0.rule_id = fg.rule_id
                            GROUP BY
                                f0.finding
                        ) AS f1
                        ORDER BY
                            f1.node_id,
                            f1.finding_id
                        FOR
                            XML
                            PATH(N''),
                            TYPE
                    ).value(N'./text()[1]', N'nvarchar(max)'),
                    1,
                    3,
                    N''
                )
    ) AS fx
    CROSS APPLY
    (
        SELECT
            object_names =
                STUFF
                (
                    (
                        SELECT TOP (@pp_findings_shown)
                            N', ' + o1.object_name
                        FROM
                        (
                            SELECT
                                f2.object_name,
                                first_finding_id =
                                    MIN(f2.finding_id)
                            FROM #plan_findings AS f2
                            WHERE f2.database_id = fg.database_id
                            AND   f2.plan_id = fg.plan_id
                            AND   f2.rule_id = fg.rule_id
                            AND   f2.object_name IS NOT NULL
                            GROUP BY
                                f2.object_name
                        ) AS o1
                        ORDER BY
                            o1.first_finding_id
                        FOR
                            XML
                            PATH(N''),
                            TYPE
                    ).value(N'./text()[1]', N'nvarchar(max)'),
                    1,
                    2,
                    N''
                )
    ) AS ox
    CROSS APPLY
    (
        SELECT
            node_ids =
                STUFF
                (
                    (
                        SELECT TOP (@pp_node_ids_shown)
                            N', ' + CONVERT(nvarchar(20), n1.node_id) +
                            ISNULL(N' (' + n1.phase + N')', N'')
                        FROM
                        (
                            SELECT DISTINCT
                                f3.stmt_id,
                                f3.qp_id,
                                f3.node_id,
                                f3.phase
                            FROM #plan_findings AS f3
                            WHERE f3.database_id = fg.database_id
                            AND   f3.plan_id = fg.plan_id
                            AND   f3.rule_id = fg.rule_id
                            AND   f3.node_id IS NOT NULL
                        ) AS n1
                        ORDER BY
                            n1.node_id,
                            n1.stmt_id,
                            n1.qp_id
                        FOR
                            XML
                            PATH(N''),
                            TYPE
                    ).value(N'./text()[1]', N'nvarchar(max)'),
                    1,
                    2,
                    N''
                )
    ) AS nx
    ORDER BY
        fg.database_id,
        fg.query_id,
        fg.plan_id,
        fg.rule_id
    OPTION(RECOMPILE/*sp_QuickieStore own statement*/);

    IF @troubleshoot_performance = 1
    BEGIN
        SET STATISTICS XML OFF;

        EXECUTE sys.sp_executesql
            @troubleshoot_update,
          N'@current_table nvarchar(100)',
            @current_table;

        EXECUTE sys.sp_executesql
            @troubleshoot_info,
          N'@sql nvarchar(max),
            @current_table nvarchar(100)',
            @pp_troubleshoot_sql,
            @current_table;
    END;

END; /*End plan parsing*/

/*
@query_store_trouble is reset for each database, so decide from the rows
collected across all of them
*/
IF
(
    @log_to_table = 0
AND EXISTS
    (
        SELECT
            1/0
        FROM #query_store_trouble AS qst
    )
)
BEGIN
    SELECT
        query_store_trouble =
             'Query Store may be in a disagreeable state',
        database_name =
            DB_NAME(qst.database_id),
        qst.desired_state_desc,
        qst.actual_state_desc,
        qst.readonly_reason,
        qst.current_storage_size_mb,
        qst.flush_interval_seconds,
        qst.interval_length_minutes,
        qst.max_storage_size_mb,
        qst.stale_query_threshold_days,
        qst.max_plans_per_query,
        qst.query_capture_mode_desc,
        qst.size_based_cleanup_mode_desc
    FROM #query_store_trouble AS qst
    OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
END;

/*
Return help table, unless told not to
*/
IF
(
    @hide_help_table <> 1
AND @log_to_table = 0
)
BEGIN
    /*
    The dates the queries used, shown with their offset the way the high
    impact results show start_date
    */
    DECLARE
        @period_start datetimeoffset(7) =
            SWITCHOFFSET(@start_date, ISNULL(@utc_offset_string, RIGHT(SYSDATETIMEOFFSET(), 6))),
        @period_end datetimeoffset(7) =
            SWITCHOFFSET(@end_date, ISNULL(@utc_offset_string, RIGHT(SYSDATETIMEOFFSET(), 6)));

    /* An invalid @timezone gets here when every database was skipped */
    IF EXISTS
    (
        SELECT
            1/0
        FROM sys.time_zone_info AS tzi
        WHERE tzi.name = @timezone
    )
    BEGIN
        SELECT
            @period_start = @start_date AT TIME ZONE @timezone,
            @period_end = @end_date AT TIME ZONE @timezone;
    END;

    SELECT
        x.all_done,
        x.period,
        x.databases,
        x.support,
        x.help,
        x.problems,
        x.performance,
        x.version_and_date,
        x.thanks
    FROM
    (
        SELECT
            sort =
                1,
            period =
                N'query store data for period ' +
                CONVERT(nvarchar(19), @period_start, 21) +
                N' ' +
                DATENAME(TZOFFSET, @period_start) +
                N' through ' +
                CONVERT(nvarchar(19), @period_end, 21) +
                N' ' +
                DATENAME(TZOFFSET, @period_end),
            all_done =
                'brought to you by darling data!',
            databases =
                N'processed: ' +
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
                                    WHERE NOT EXISTS
                                    (
                                        SELECT
                                            1/0
                                        FROM #requested_but_skipped_databases AS rbs
                                        WHERE rbs.database_name = d.database_name
                                    )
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
            support =
                'for support, head over to github',
            help =
                'for local help, use @help = 1',
            problems =
                'to debug issues, use @debug = 1;',
            performance =
                'if this runs slowly, use to get query plans',
            version_and_date =
                N'version: ' + CONVERT(nvarchar(10), @version),
            thanks =
                'thanks for using sp_QuickieStore!'

        UNION ALL

        SELECT
            sort =
                2,
            period =
                N'query store data for period ' +
                CONVERT(nvarchar(19), @period_start, 21) +
                N' ' +
                DATENAME(TZOFFSET, @period_start) +
                N' through ' +
                CONVERT(nvarchar(19), @period_end, 21) +
                N' ' +
                DATENAME(TZOFFSET, @period_end),
            all_done =
                'https://www.erikdarling.com/',
            databases =
                N'skipped: ' +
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
            support =
                'https://code.erikdarling.com',
            help =
                'EXECUTE sp_QuickieStore @help = 1;',
            problems =
                'EXECUTE sp_QuickieStore @debug = 1;',
            performance =
                'EXECUTE sp_QuickieStore @troubleshoot_performance = 1;',
            version_and_date =
                N'version date: ' + CONVERT(nvarchar(10), @version_date, 23),
            thanks =
                'i hope you find it useful, or whatever'
    ) AS x
    ORDER BY
        x.sort;
END; /*End hide_help_table <> 1 */

END TRY

/*Error handling!*/
BEGIN CATCH
    /*
    Keep the error: the debug section below runs more queries, and with @debug = 1
    the error is raised again once the dumps are done
    */
    SELECT
        @error_number = ERROR_NUMBER(),
        @error_severity = ERROR_SEVERITY(),
        @error_state = ERROR_STATE(),
        @error_line = ERROR_LINE(),
        @error_message = ERROR_MESSAGE();

    /*
    Where the error happened and the message
    */
    IF @current_table IS NOT NULL
    BEGIN
        RAISERROR('current dynamic activity', 10, 1) WITH NOWAIT;
        RAISERROR('error while %s with @expert mode = %i and format_output = %i', 10, 1, @current_table, @em, @fo) WITH NOWAIT;
    END;

    /*
    Query that caused the error
    */
    IF @sql IS NOT NULL
    BEGIN
        RAISERROR('current dynamic sql:', 10, 1) WITH NOWAIT;
        RAISERROR('%s', 10, 1, @sql) WITH NOWAIT;
    END;

    IF @debug = 1
    BEGIN
        GOTO DEBUG;
    END;
    IF @debug = 0
    BEGIN;
        THROW;
    END;
END CATCH;

/*
Debug elements!
*/
DEBUG:
IF @debug = 1
BEGIN
    SELECT
        parameter_type =
            'procedure_parameters',
        database_name =
            @database_name,
        sort_order =
            @sort_order,
        [top] =
            @top,
        start_date =
            @start_date,
        end_date =
            @end_date,
        timezone =
            @timezone,
        execution_count =
            @execution_count,
        duration_ms =
            @duration_ms,
        execution_type_desc =
            @execution_type_desc,
        procedure_schema =
            @procedure_schema,
        procedure_name =
            @procedure_name,
        include_plan_ids =
            @include_plan_ids,
        include_query_ids =
            @include_query_ids,
        include_query_hashes =
            @include_query_hashes,
        include_plan_hashes =
            @include_plan_hashes,
        include_sql_handles =
            @include_sql_handles,
        ignore_plan_ids =
            @ignore_plan_ids,
        ignore_query_ids =
            @ignore_query_ids,
        ignore_query_hashes =
            @ignore_query_hashes,
        ignore_plan_hashes =
            @ignore_plan_hashes,
        ignore_sql_handles =
            @ignore_sql_handles,
        query_text_search =
            @query_text_search,
        query_text_search_not =
            @query_text_search_not,
        escape_brackets =
            @escape_brackets,
        escape_character =
            @escape_character,
        only_query_with_hints =
            @only_queries_with_hints,
        only_query_with_feedback =
            @only_queries_with_feedback,
        only_query_with_variants =
            @only_queries_with_variants,
        only_queries_with_forced_plans =
            @only_queries_with_forced_plans,
        only_queries_with_forced_plan_failures =
            @only_queries_with_forced_plan_failures,
        wait_filter =
            @wait_filter,
        query_type =
            @query_type,
        expert_mode =
            @expert_mode,
        hide_help_table =
            @hide_help_table,
        format_output =
            @format_output,
        get_all_databases =
            @get_all_databases,
        include_databases =
            @include_databases,
        exclude_databases =
            @exclude_databases,
        workdays =
            @workdays,
        work_start =
            @work_start,
        work_end =
            @work_end,
        regression_baseline_start_date =
            @regression_baseline_start_date,
        regression_baseline_end_date =
            @regression_baseline_end_date,
        regression_comparator =
            @regression_comparator,
        regression_direction =
            @regression_direction,
        include_query_hash_totals =
            @include_query_hash_totals,
        include_maintenance =
            @include_maintenance,
        find_high_impact =
            @find_high_impact,
        primary_window =
            @primary_window,
        find_parameter_sensitive =
            @find_parameter_sensitive,
        plan_parsing =
            @plan_parsing,
        help =
            @help,
        debug =
            @debug,
        troubleshoot_performance =
            @troubleshoot_performance,
        log_to_table =
            @log_to_table,
        log_database_name =
            @log_database_name,
        log_schema_name =
            @log_schema_name,
        log_table_name_prefix =
            @log_table_name_prefix,
        log_retention_days =
            @log_retention_days,
        version =
            @version,
        version_date =
            @version_date;

    SELECT
        parameter_type =
            'declared_variables',
        azure =
            @azure,
        engine =
            @engine,
        product_version =
            @product_version,
        database_id =
            @database_id,
        database_name_quoted =
            @database_name_quoted,
        procedure_name_quoted =
            @procedure_name_quoted,
        collation =
            @collation,
        new =
            @new,
        sql =
            @sql,
         len_sql =
             LEN(@sql),
        isolation_level =
            @isolation_level,
        parameters =
            @parameters,
        queries_top =
            @queries_top,
        nc10 =
            @nc10,
        where_clause =
            @where_clause,
        regression_where_clause =
            @regression_where_clause,
        procedure_exists =
            @procedure_exists,
        query_store_exists =
            @query_store_exists,
        query_store_trouble =
            @query_store_trouble,
        query_store_waits_enabled =
            @query_store_waits_enabled,
        sort_order_is_a_wait =
            @sort_order_is_a_wait,
        sql_2022_views =
            @sql_2022_views,
        ags_present =
            @ags_present,
        string_split_ints =
            @string_split_ints,
        string_split_strings =
            @string_split_strings,
        current_table =
            @current_table,
        troubleshoot_insert =
            @troubleshoot_insert,
        troubleshoot_update =
            @troubleshoot_update,
        troubleshoot_info =
            @troubleshoot_info,
        rc =
            @rc,
       em =
           @em,
       fo =
          @fo,
       start_date_original =
           @start_date_original,
       end_date_original =
           @end_date_original,
       regression_baseline_start_date_original =
           @regression_baseline_start_date_original,
       regression_baseline_end_date_original =
           @regression_baseline_end_date_original,
       regression_mode =
           @regression_mode,
       timezone =
           @timezone,
       utc_minutes_difference =
           @utc_minutes_difference,
       utc_offset_string =
           @utc_offset_string,
       df =
           @df,
       work_start_utc =
           @work_start_utc,
       work_end_utc =
           @work_end_utc,
       column_sql =
           @column_sql,
       param_name =
           @param_name,
       param_value =
           @param_value,
       temp_table =
           @temp_table,
       column_name =
           @column_name,
       data_type =
           @data_type,
       is_include =
           @is_include,
       requires_secondary_processing =
           @requires_secondary_processing,
       split_sql =
           @split_sql;

    SELECT
        table_name = '@ColumnDefinitions',
        cd.*
    FROM @ColumnDefinitions AS cd
    WHERE cd.column_id LIKE '%15'
    ORDER BY
        cd.column_id;

    SELECT
        table_name = '@FilterParameters',
        fp.*
    FROM @FilterParameters AS fp
    ORDER BY
        fp.parameter_name;

    /*
    An error before the temp tables were created has nothing to dump.
    Without this, the dumps fail with an invalid object name and hide the real error.
    */
    IF  @error_number IS NOT NULL
    AND OBJECT_ID(N'tempdb..#requested_but_skipped_databases') IS NULL
    BEGIN
        GOTO RAISE_SAVED_ERROR;
    END;

    IF EXISTS
       (
           SELECT
               1/0
           FROM #databases AS d
       )
    BEGIN
        SELECT
            table_name =
                '#databases',
            d.*
        FROM #databases AS d
        ORDER BY
            d.database_name
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
    END;
    ELSE
    BEGIN
        SELECT
            result =
                '#databases is empty';
    END;

    IF EXISTS
       (
           SELECT
               1/0
           FROM #include_databases AS id
       )
    BEGIN
        SELECT
            table_name =
                '#include_databases',
            id.*
        FROM #include_databases AS id
        ORDER BY
            id.database_name
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
    END;
    ELSE
    BEGIN
        SELECT
            result =
                '#include_databases is empty';
    END;

    IF EXISTS
       (
           SELECT
               1/0
           FROM #exclude_databases AS ed
       )
    BEGIN
        SELECT
            table_name =
                '#exclude_databases',
            ed.*
        FROM #exclude_databases AS ed
        ORDER BY
            ed.database_name
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
    END;
    ELSE
    BEGIN
        SELECT
            result =
                '#exclude_databases is empty';
    END;

    IF EXISTS
       (
           SELECT
               1/0
           FROM #requested_but_skipped_databases AS rsdb
       )
    BEGIN
        SELECT
            table_name =
                '#requested_but_skipped_databases',
            rsdb.*
        FROM #requested_but_skipped_databases AS rsdb
        ORDER BY
            rsdb.database_name
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
    END;
    ELSE
    BEGIN
        SELECT
            result =
                '#requested_but_skipped_databases is empty';
    END;

    IF  @find_high_impact = 0
    AND @find_parameter_sensitive = 0
    BEGIN
        IF EXISTS
           (
               SELECT
                   1/0
               FROM #distinct_plans AS dp
           )
        BEGIN
            SELECT
                table_name =
                    '#distinct_plans',
                dp.*
            FROM #distinct_plans AS dp
            ORDER BY
                dp.plan_id
            OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
        END;
        ELSE
        BEGIN
            SELECT
                result =
                    '#distinct_plans is empty';
        END;

        IF EXISTS
           (
               SELECT
                   1/0
               FROM #procedure_plans AS pp
           )
        BEGIN
            SELECT
                table_name =
                    '#procedure_plans',
                pp.*
            FROM #procedure_plans AS pp
            ORDER BY
                pp.plan_id
            OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
        END;
        ELSE
        BEGIN
            SELECT
                result =
                    '#procedure_plans is empty';
        END;

        IF EXISTS
           (
               SELECT
                   1/0
               FROM #procedure_object_ids AS poi
           )
        BEGIN
            SELECT
                table_name =
                    '#procedure_object_ids',
                poi.*
            FROM #procedure_object_ids AS poi
            ORDER BY
                poi.object_id
            OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
        END;
        ELSE
        BEGIN
            SELECT
                result =
                    '#procedure_object_ids is empty';
        END;

        IF EXISTS
           (
               SELECT
                   1/0
               FROM #query_types AS qt
           )
        BEGIN
            SELECT
                table_name =
                    '#query_types',
                qt.*
            FROM #query_types AS qt
            ORDER BY
                qt.plan_id
            OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
        END;
        ELSE
        BEGIN
            SELECT
                result =
                    '#query_types is empty';
        END;
    END;

    IF EXISTS
       (
           SELECT
               1/0
           FROM #include_plan_ids AS ipi
       )
    BEGIN
        SELECT
            table_name =
                '#include_plan_ids',
            ipi.*
        FROM #include_plan_ids AS ipi
        ORDER BY
            ipi.plan_id
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
    END;
    ELSE
    BEGIN
        SELECT
            result =
                '#include_plan_ids is empty';
    END;

    IF EXISTS
       (
           SELECT
               1/0
           FROM #all_plan_ids AS api
       )
    BEGIN
        SELECT
            table_name =
                '#all_plan_ids',
            api.*
        FROM #all_plan_ids AS api
        ORDER BY
            api.plan_id
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
    END;
    ELSE
    BEGIN
        SELECT
            result =
                '#all_plan_ids is empty';
    END;

    IF EXISTS
       (
           SELECT
               1/0
           FROM #include_query_ids AS iqi
       )
    BEGIN
        SELECT
            table_name =
                '#include_query_ids',
            iqi.*
        FROM #include_query_ids AS iqi
        ORDER BY
            iqi.query_id
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
    END;
    ELSE
    BEGIN
        SELECT
            result =
                '#include_query_ids is empty';
    END;

    IF EXISTS
       (
           SELECT
               1/0
           FROM #include_query_hashes AS iqh
       )
    BEGIN
        SELECT
            table_name =
                '#include_query_hashes',
            iqh.*
        FROM #include_query_hashes AS iqh
        ORDER BY
            iqh.query_hash
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
    END;
    ELSE
    BEGIN
        SELECT
            result =
                '#include_query_hashes is empty';
    END;

    IF  @find_high_impact = 0
    AND @find_parameter_sensitive = 0
    BEGIN
        IF EXISTS
           (
               SELECT
                   1/0
               FROM #plan_ids_having_enough_executions AS plans
           )
        BEGIN
            SELECT
                table_name =
                    '#plan_ids_having_enough_executions',
                plans.*
            FROM #plan_ids_having_enough_executions AS plans
            ORDER BY
                plans.plan_id
            OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
        END;
        ELSE
        BEGIN
            SELECT
                result =
                    '#plan_ids_having_enough_executions is empty';
        END;

        IF EXISTS
           (
               SELECT
                   1/0
               FROM #plan_ids_having_enough_duration AS plans
           )
        BEGIN
            SELECT
                table_name =
                    '#plan_ids_having_enough_duration',
                plans.*
            FROM #plan_ids_having_enough_duration AS plans
            ORDER BY
                plans.plan_id
            OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
        END;
        ELSE
        BEGIN
            SELECT
                result =
                    '#plan_ids_having_enough_duration is empty';
        END;

        IF EXISTS
           (
               SELECT
                   1/0
               FROM #plan_ids_with_query_hashes AS hashes
           )
        BEGIN
            SELECT
                table_name =
                    '#plan_ids_with_query_hashes',
                hashes.*
            FROM #plan_ids_with_query_hashes AS hashes
            ORDER BY
                hashes.plan_id
            OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
        END;
        ELSE
        BEGIN
            SELECT
                result =
                    '#plan_ids_with_query_hashes is empty';
        END;

        IF EXISTS
           (
               SELECT
                   1/0
               FROM #plan_ids_with_total_waits AS waits
           )
        BEGIN
            SELECT
                table_name =
                    '#plan_ids_with_total_waits',
                waits.*
            FROM #plan_ids_with_total_waits AS waits
            ORDER BY
                waits.plan_id
            OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
        END;
        ELSE
        BEGIN
            SELECT
                result =
                    '#plan_ids_with_total_waits is empty';
        END;

        IF EXISTS
           (
               SELECT
                   1/0
               FROM #regression_baseline_runtime_stats AS runtime_stats_baseline
           )
        BEGIN
            SELECT
                table_name =
                    '#regression_baseline_runtime_stats',
                runtime_stats_baseline.*
            FROM #regression_baseline_runtime_stats AS runtime_stats_baseline
            ORDER BY
               runtime_stats_baseline.query_hash
            OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
        END;
        ELSE
        BEGIN
            SELECT
                result =
                    '#regression_baseline_runtime_stats is empty';
        END;

        IF EXISTS
           (
               SELECT
                   1/0
               FROM #regression_current_runtime_stats AS runtime_stats_current
           )
        BEGIN
            SELECT
                table_name =
                    '#regression_current_runtime_stats',
                runtime_stats_current.*
            FROM #regression_current_runtime_stats AS runtime_stats_current
            ORDER BY
               runtime_stats_current.query_hash
            OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
        END;
        ELSE
        BEGIN
            SELECT
                result =
                    '#regression_current_runtime_stats is empty';
        END;

        IF EXISTS
           (
               SELECT
                   1/0
               FROM #regression_changes AS changes
           )
        BEGIN
            SELECT
                table_name =
                    '#regression_changes',
                changes.*
            FROM #regression_changes AS changes
            ORDER BY
               changes.plan_id
            OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
        END;
        ELSE
        BEGIN
            SELECT
                result =
                    '#regression_changes is empty';
        END;
    END;

    IF EXISTS
       (
           SELECT
               1/0
           FROM #include_plan_hashes AS iph
       )
    BEGIN
        SELECT
            table_name =
                '#include_plan_hashes',
            iph.*
        FROM #include_plan_hashes AS iph
        ORDER BY
            iph.plan_hash
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
    END;
    ELSE
    BEGIN
        SELECT
            result =
                '#include_plan_hashes is empty';
    END;

    IF EXISTS
       (
           SELECT
               1/0
           FROM #include_sql_handles AS ish
       )
    BEGIN
        SELECT
            table_name =
                '#include_sql_handles',
            ish.*
        FROM #include_sql_handles AS ish
        ORDER BY
            ish.sql_handle
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
    END;
    ELSE
    BEGIN
        SELECT
            result =
                '#include_sql_handles is empty';
    END;

    IF EXISTS
       (
           SELECT
               1/0
           FROM #ignore_plan_ids AS ipi
       )
    BEGIN
        SELECT
            table_name =
                '#ignore_plan_ids',
            ipi.*
        FROM #ignore_plan_ids AS ipi
        ORDER BY
            ipi.plan_id
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
    END;
    ELSE
    BEGIN
        SELECT
            result =
                '#ignore_plan_ids is empty';
    END;

    IF EXISTS
       (
           SELECT
               1/0
           FROM #ignore_query_ids AS iqi
       )
    BEGIN
        SELECT
            table_name =
                '#ignore_query_ids',
            iqi.*
        FROM #ignore_query_ids AS iqi
        ORDER BY
            iqi.query_id
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
    END;
    ELSE
    BEGIN
        SELECT
            result =
                '#ignore_query_ids is empty';
    END;

    IF EXISTS
       (
           SELECT
               1/0
           FROM #ignore_query_hashes AS iqh
       )
    BEGIN
        SELECT
            table_name =
                '#ignore_query_hashes',
            iqh.*
        FROM #ignore_query_hashes AS iqh
        ORDER BY
            iqh.query_hash
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
    END;
    ELSE
    BEGIN
        SELECT
            result =
                '#ignore_query_hashes is empty';
    END;

    IF EXISTS
       (
           SELECT
               1/0
           FROM #ignore_plan_hashes AS iph
       )
    BEGIN
        SELECT
            table_name =
                '#ignore_plan_hashes',
            iph.*
        FROM #ignore_plan_hashes AS iph
        ORDER BY
            iph.plan_hash
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
    END;
    ELSE
    BEGIN
        SELECT
            result =
                '#ignore_plan_hashes is empty';
    END;

    IF EXISTS
       (
           SELECT
               1/0
           FROM #ignore_sql_handles AS ish
       )
    BEGIN
        SELECT
            table_name =
                '#ignore_sql_handles',
            ish.*
        FROM #ignore_sql_handles AS ish
        ORDER BY
            ish.sql_handle
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
    END;
    ELSE
    BEGIN
        SELECT
            result =
                '#ignore_sql_handles is empty';
    END;

    IF EXISTS
       (
          SELECT
              1/0
          FROM #query_text_search AS qst
       )
    BEGIN
        SELECT
            table_name =
                '#query_text_search',
            qst.*
        FROM #query_text_search AS qst
        ORDER BY
            qst.plan_id
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
    END;
    ELSE
    BEGIN
        SELECT
            result =
                '#query_text_search is empty';
    END;

    IF EXISTS
       (
          SELECT
              1/0
          FROM #wait_filter AS wf
       )
    BEGIN
        SELECT
            table_name =
                '#wait_filter',
            wf.*
        FROM #wait_filter AS wf
        ORDER BY
            wf.plan_id
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
    END;
    ELSE
    BEGIN
        SELECT
            result =
                '#wait_filter is empty';
    END;

    IF EXISTS
       (
          SELECT
              1/0
          FROM #maintenance_plans AS mp
       )
    BEGIN
        SELECT
            table_name =
                '#maintenance_plans',
            mp.*
        FROM #maintenance_plans AS mp
        ORDER BY
            mp.plan_id
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
    END;
    ELSE
    BEGIN
        SELECT
            result =
                '#maintenance_plans is empty';
    END;

    IF EXISTS
       (
          SELECT
              1/0
          FROM #database_query_store_options AS qst
       )
    BEGIN
        SELECT
            table_name =
                '#database_query_store_options',
            dqso.*
        FROM #database_query_store_options AS dqso
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
    END;
    ELSE
    BEGIN
        SELECT
            result =
                '#database_query_store_options is empty';
    END;

    IF EXISTS
       (
          SELECT
              1/0
          FROM #query_store_trouble AS qst
       )
    BEGIN
        SELECT
            table_name =
                '#query_store_trouble',
            qst.*
        FROM #query_store_trouble AS qst
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
    END;
    ELSE
    BEGIN
        SELECT
            result =
                '#query_store_trouble is empty';
    END;

    IF  @find_high_impact = 0
    AND @find_parameter_sensitive = 0
    BEGIN

    IF EXISTS
       (
          SELECT
              1/0
          FROM #query_store_plan AS qsp
       )
    BEGIN
        SELECT
            table_name =
                '#query_store_plan',
            qsp.*
        FROM #query_store_plan AS qsp
        ORDER BY
            qsp.plan_id, qsp.query_id
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
    END;
    ELSE
    BEGIN
        SELECT
            result =
                '#query_store_plan is empty';
    END;

    IF @plan_parsing = 1
    BEGIN
        SELECT
            table_name =
                '#plan_parsing_xml',
            ppx.database_id,
            ppx.plan_id,
            ppx.plan_state
        FROM #plan_parsing_xml AS ppx
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);

        SELECT
            table_name =
                '#plan_facts',
            pf.*
        FROM #plan_facts AS pf
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);

        SELECT
            table_name =
                '#plan_statements',
            ps.database_id,
            ps.plan_id,
            ps.stmt_id,
            ps.qp_id,
            ps.stmt_type,
            ps.plan_guide_name,
            ps.operation_type,
            ps.non_parallel_reason
        FROM #plan_statements AS ps
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);

        SELECT
            table_name =
                '#plan_operators',
            po.*
        FROM #plan_operators AS po
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);

        SELECT
            table_name =
                '#plan_objects',
            pob.*
        FROM #plan_objects AS pob
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);

        SELECT
            table_name =
                '#plan_predicates',
            pp.database_id,
            pp.plan_id,
            pp.stmt_id,
            pp.qp_id,
            pp.node_id,
            pp.startup_expr,
            pp.pred_text,
            pp.pred_intrinsic,
            pp.pred_convert,
            pp.pred_if,
            pp.pred_like_lead,
            pp.pred_base_col,
            pp.pred_expr_col,
            pp.pred_bitmap_only,
            pp.pred_cast
        FROM #plan_predicates AS pp
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);

        SELECT
            table_name =
                '#plan_specials',
            psp.database_id,
            psp.plan_id,
            psp.stmt_id,
            psp.qp_id,
            psp.node_id,
            psp.special,
            psp.pred_text
        FROM #plan_specials AS psp
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);

        SELECT
            table_name =
                '#plan_columns',
            pc.*
        FROM #plan_columns AS pc
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);

        SELECT
            table_name =
                '#plan_edges',
            pe.*
        FROM #plan_edges AS pe
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);

        SELECT
            table_name =
                '#plan_anti_cols',
            pac.*
        FROM #plan_anti_cols AS pac
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);

        SELECT
            table_name =
                '#plan_filter_parts',
            fp.database_id,
            fp.plan_id,
            fp.stmt_id,
            fp.qp_id,
            fp.node_id,
            fp.part_ord,
            fp.part_base_col,
            fp.part_agg,
            fp.part_flag
        FROM #plan_filter_parts AS fp
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);

        SELECT
            table_name =
                '#plan_filter_part_exprs',
            fe.*
        FROM #plan_filter_part_exprs AS fe
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);

        SELECT
            table_name =
                '#plan_expr_defs',
            xd.database_id,
            xd.plan_id,
            xd.stmt_id,
            xd.qp_id,
            xd.expr_name,
            xd.is_agg,
            xd.has_base
        FROM #plan_expr_defs AS xd
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);

        SELECT
            table_name =
                '#plan_expr_refs',
            er.*
        FROM #plan_expr_refs AS er
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);

        SELECT
            table_name =
                '#plan_expr_class',
            ec.*
        FROM #plan_expr_class AS ec
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);

        SELECT
            table_name =
                '#plan_relations',
            prl.*
        FROM #plan_relations AS prl
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);

        SELECT
            table_name =
                '#plan_warnings',
            pw.*
        FROM #plan_warnings AS pw
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);

        SELECT
            table_name =
                '#plan_missing_indexes',
            pmi.*
        FROM #plan_missing_indexes AS pmi
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);

        SELECT
            table_name =
                '#plan_database_maxdop',
            pdm.*
        FROM #plan_database_maxdop AS pdm
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);

        SELECT
            table_name =
                '#plan_dml_indexes',
            pdi.*
        FROM #plan_dml_indexes AS pdi
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);

        SELECT
            table_name =
                '#plan_findings',
            pfi.*
        FROM #plan_findings AS pfi
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
    END;

    IF EXISTS
       (
          SELECT
              1/0
          FROM #query_store_query AS qsq
       )
    BEGIN
        SELECT
            table_name =
                '#query_store_query',
            qsq.*
        FROM #query_store_query AS qsq
        ORDER BY
            qsq.query_id,
            qsq.query_text_id
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
    END;
    ELSE
    BEGIN
        SELECT
            result =
                '#query_store_query is empty';
    END;

    IF EXISTS
       (
          SELECT
              1/0
          FROM #query_store_query_text AS qsqt
       )
    BEGIN
        SELECT
            table_name =
                '#query_store_query_text',
            qsqt.*
        FROM #query_store_query_text AS qsqt
        ORDER BY
            qsqt.query_text_id
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
    END;
    ELSE
    BEGIN
        SELECT
            result =
                '#query_store_query_text is empty';
    END;

    IF EXISTS
       (
          SELECT
              1/0
          FROM #dm_exec_query_stats AS deqs
       )
    BEGIN
        SELECT
            table_name =
                '#dm_exec_query_stats ',
            deqs.*
        FROM #dm_exec_query_stats AS deqs
        ORDER BY
            deqs.statement_sql_handle
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
    END;
    ELSE
    BEGIN
        SELECT
            result =
                '#dm_exec_query_stats is empty';
    END;

    IF EXISTS
       (
          SELECT
              1/0
          FROM #query_store_runtime_stats AS qsrs
       )
    BEGIN
        SELECT
            table_name =
                '#query_store_runtime_stats',
            qsrs.*
        FROM #query_store_runtime_stats AS qsrs
        ORDER BY
            qsrs.plan_id
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
    END;
    ELSE
    BEGIN
        SELECT
            result =
                '#query_store_runtime_stats is empty';
    END;

    IF
      (
          @new = 1
          AND EXISTS
              (
                 SELECT
                     1/0
                 FROM #query_store_wait_stats AS qsws
              )
      )
    BEGIN
        SELECT
            table_name =
                '#query_store_wait_stats',
            qsws.*
        FROM #query_store_wait_stats AS qsws
        ORDER BY
            qsws.plan_id
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
    END;
    ELSE
    BEGIN
        SELECT
            result =
                '#query_store_wait_stats is empty' +
                CASE
                    WHEN (
                              @product_version = 13
                          AND @azure = 0
                         )
                    THEN ' because it''s not available < 2017'
                    WHEN EXISTS
                         (
                             SELECT
                                 1/0
                             FROM #database_query_store_options AS dqso
                             WHERE dqso.wait_stats_capture_mode_desc <> N'ON'
                         )
                    AND EXISTS
                        (
                            SELECT
                                1/0
                            FROM #database_query_store_options AS dqso
                            WHERE dqso.wait_stats_capture_mode_desc = N'ON'
                        )
                    THEN ' because we ignore wait stats if you have disabled capturing them in your Query Store options and everywhere that had it enabled had no data'
                    WHEN EXISTS
                         (
                             SELECT
                                 1/0
                             FROM #database_query_store_options AS dqso
                             WHERE dqso.wait_stats_capture_mode_desc <> N'ON'
                         )
                    THEN ' because we ignore wait stats if you have disabled capturing them in your Query Store options'
                    ELSE ' for the queries in the results'
                END;
    END;

    IF EXISTS
       (
          SELECT
              1/0
          FROM #tuning_recommendations AS qstr
       )
    BEGIN
        SELECT
            table_name =
                '#tuning_recommendations',
            qstr.*
        FROM #tuning_recommendations AS qstr
        ORDER BY
            qstr.regressed_plan_id
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
    END;
    ELSE
    BEGIN
        SELECT
            result =
                '#tuning_recommendations is empty';
    END;

    IF EXISTS
       (
          SELECT
              1/0
          FROM #query_context_settings AS qcs
       )
    BEGIN
        SELECT
            table_name =
                '#query_context_settings',
            qcs.*
        FROM #query_context_settings AS qcs
        ORDER BY
            qcs.context_settings_id
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
    END;
    ELSE
    BEGIN
        SELECT
            result =
                '#query_context_settings is empty';
    END;

    IF @sql_2022_views = 1
    BEGIN
        IF EXISTS
           (
              SELECT
                  1/0
              FROM #query_store_plan_feedback AS qspf
           )
        BEGIN
            SELECT
                table_name =
                    '#query_store_plan_feedback',
                qspf.*
            FROM #query_store_plan_feedback AS qspf
            ORDER BY
                qspf.plan_feedback_id
            OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
        END;
        ELSE
        BEGIN
            SELECT
                result =
                    '#query_store_plan_feedback is empty';
        END;

        IF EXISTS
           (
              SELECT
                  1/0
              FROM #query_store_query_hints AS qsqh
           )
        BEGIN
            SELECT
                table_name =
                    '#query_store_query_hints',
                qsqh.*
            FROM #query_store_query_hints AS qsqh
            ORDER BY
                qsqh.query_hint_id
            OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
        END;
        ELSE
        BEGIN
            SELECT
                result =
                    '#query_store_query_hints is empty';
        END;

        IF EXISTS
           (
              SELECT
                  1/0
              FROM #query_store_query_variant AS qsqv
           )
        BEGIN
            SELECT
                table_name =
                    '#query_store_query_variant',
                qsqv.*
            FROM #query_store_query_variant AS qsqv
            ORDER BY
                qsqv.query_variant_query_id
            OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
        END;
        ELSE
        BEGIN
            SELECT
                result =
                    '#query_store_query_variant is empty';
        END;

        IF @ags_present = 1
        BEGIN
            IF EXISTS
               (
                  SELECT
                      1/0
                  FROM #query_store_replicas AS qsr
               )
            BEGIN
                SELECT
                    table_name =
                        '#query_store_replicas',
                    qsr.*
                FROM #query_store_replicas AS qsr
                ORDER BY
                    qsr.replica_group_id
                OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
            END;
            ELSE
            BEGIN
                SELECT
                    result =
                        '#query_store_replicas is empty';
            END;

            IF EXISTS
               (
                  SELECT
                      1/0
                  FROM #query_store_plan_forcing_locations AS qspfl
               )
            BEGIN
                SELECT
                    table_name =
                        '#query_store_plan_forcing_locations',
                    qspfl.*
                FROM #query_store_plan_forcing_locations AS qspfl
                ORDER BY
                    qspfl.plan_forcing_location_id
                OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
            END;
            ELSE
            BEGIN
                SELECT
                    result =
                        '#query_store_plan_forcing_locations is empty';
            END;
        END;

        IF EXISTS
           (
              SELECT
                  1/0
              FROM #database_automatic_tuning_configurations AS datc
           )
        BEGIN
            SELECT
                table_name =
                    '#database_automatic_tuning_configurations',
                datc.*
            FROM #database_automatic_tuning_configurations AS datc
            ORDER BY
                datc.[option]
            OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
        END;
        ELSE
        BEGIN
            SELECT
                result =
                    '#database_automatic_tuning_configurations is empty';
        END;

        IF EXISTS
           (
              SELECT
                  1/0
              FROM #only_queries_with_hints AS oqwh
           )
        BEGIN
            SELECT
                table_name =
                    '#only_queries_with_hints',
                oqwh.*
            FROM #only_queries_with_hints AS oqwh
            ORDER BY
                oqwh.plan_id
            OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
        END;
        ELSE
        BEGIN
            SELECT
                result =
                    '#only_queries_with_hints is empty';
        END;

        IF EXISTS
           (
              SELECT
                  1/0
              FROM #only_queries_with_feedback AS oqwf
           )
        BEGIN
            SELECT
                table_name =
                    '#only_queries_with_feedback',
                oqwf.*
            FROM #only_queries_with_feedback AS oqwf
            ORDER BY
                oqwf.plan_id
            OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
        END;
        ELSE
        BEGIN
            SELECT
                result =
                    '#only_queries_with_feedback is empty';
        END;

        IF EXISTS
           (
              SELECT
                  1/0
              FROM #only_queries_with_variants AS oqwv
           )
        BEGIN
            SELECT
                table_name =
                    '#only_queries_with_variants',
                oqwv.*
            FROM #only_queries_with_variants AS oqwv
            ORDER BY
                oqwv.plan_id
            OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
        END;
        ELSE
        BEGIN
            SELECT
                result =
                    '#only_queries_with_variants is empty';
        END;
    END;

    IF EXISTS
       (
          SELECT
              1/0
          FROM #forced_plans_failures AS fpf
       )
    BEGIN
        SELECT
            table_name =
                '#forced_plans_failures',
            fpf.*
        FROM #forced_plans_failures AS fpf
        ORDER BY
            fpf.plan_id
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
    END;
    ELSE
    BEGIN
        SELECT
            result =
                '#forced_plans_failures is empty';
    END;

    END; /*End @find_high_impact = 0 for query store tables*/

    IF EXISTS
       (
          SELECT
              1/0
          FROM #troubleshoot_performance AS tp
       )
    BEGIN
        SELECT
            table_name =
                '#troubleshoot_performance',
            tp.*
        FROM #troubleshoot_performance AS tp
        ORDER BY
            tp.id
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
    END;
    ELSE
    BEGIN
        SELECT
            result =
                '#troubleshoot_performance is empty';
    END;

    IF  @find_high_impact = 0
    AND @find_parameter_sensitive = 0
    BEGIN
    IF EXISTS
       (
          SELECT
              1/0
          FROM #query_hash_totals AS qht
       )
    BEGIN
        SELECT
            table_name =
                '#query_hash_totals',
            qht.*
        FROM #query_hash_totals AS qht
        ORDER BY
            qht.database_id
        OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
    END;
    ELSE
    BEGIN
        SELECT
            result =
                '#query_hash_totals is empty';
    END;
    END; /*End @find_high_impact = 0 for query hash totals*/

    IF  @find_high_impact = 1
    AND OBJECT_ID('tempdb..#hi_intervals') IS NOT NULL
    BEGIN
        IF EXISTS
           (
              SELECT
                  1/0
              FROM #hi_intervals AS hi
           )
        BEGIN
            SELECT
                table_name =
                    '#hi_intervals',
                hi.*
            FROM #hi_intervals AS hi
            ORDER BY
                hi.runtime_stats_interval_id
            OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
        END;
        ELSE
        BEGIN
            SELECT
                result =
                    '#hi_intervals is empty';
        END;

        IF EXISTS
           (
              SELECT
                  1/0
              FROM #hi_plan_stats AS ps
           )
        BEGIN
            SELECT
                table_name =
                    '#hi_plan_stats',
                ps.*
            FROM #hi_plan_stats AS ps
            ORDER BY
                ps.plan_id
            OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
        END;
        ELSE
        BEGIN
            SELECT
                result =
                    '#hi_plan_stats is empty';
        END;

        IF EXISTS
           (
              SELECT
                  1/0
              FROM #hi_query_stats AS qs
           )
        BEGIN
            SELECT
                table_name =
                    '#hi_query_stats',
                qs.*
            FROM #hi_query_stats AS qs
            ORDER BY
                qs.query_hash
            OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
        END;
        ELSE
        BEGIN
            SELECT
                result =
                    '#hi_query_stats is empty';
        END;

        /*
        #hi_scored is created partway through the high impact steps, so an error before that has no table to dump
        */
        IF OBJECT_ID(N'tempdb..#hi_scored') IS NULL
        BEGIN
            SELECT
                result =
                    '#hi_scored was not created yet';
        END;
        ELSE IF EXISTS
           (
              SELECT
                  1/0
              FROM #hi_scored AS s
           )
        BEGIN
            SELECT
                table_name =
                    '#hi_scored',
                s.*
            FROM #hi_scored AS s
            ORDER BY
                s.query_hash
            OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
        END;
        ELSE
        BEGIN
            SELECT
                result =
                    '#hi_scored is empty';
        END;

        IF EXISTS
           (
              SELECT
                  1/0
              FROM #hi_interesting AS i
           )
        BEGIN
            SELECT
                table_name =
                    '#hi_interesting',
                i.*
            FROM #hi_interesting AS i
            ORDER BY
                i.query_hash
            OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
        END;
        ELSE
        BEGIN
            SELECT
                result =
                    '#hi_interesting is empty';
        END;

        IF EXISTS
           (
              SELECT
                  1/0
              FROM #hi_representative_text AS rt
           )
        BEGIN
            SELECT
                table_name =
                    '#hi_representative_text',
                rt.*
            FROM #hi_representative_text AS rt
            ORDER BY
                rt.query_hash,
                rt.rn
            OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
        END;
        ELSE
        BEGIN
            SELECT
                result =
                    '#hi_representative_text is empty';
        END;

        IF EXISTS
           (
              SELECT
                  1/0
              FROM #hi_time_buckets AS tb
           )
        BEGIN
            SELECT
                table_name =
                    '#hi_time_buckets',
                tb.*
            FROM #hi_time_buckets AS tb
            ORDER BY
                tb.query_hash,
                tb.time_bucket
            OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
        END;
        ELSE
        BEGIN
            SELECT
                result =
                    '#hi_time_buckets is empty';
        END;

        IF EXISTS
           (
              SELECT
                  1/0
              FROM #hi_primary_window AS pw
           )
        BEGIN
            SELECT
                table_name =
                    '#hi_primary_window',
                pw.*
            FROM #hi_primary_window AS pw
            ORDER BY
                pw.query_hash
            OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
        END;
        ELSE
        BEGIN
            SELECT
                result =
                    '#hi_primary_window is empty';
        END;

        IF EXISTS
           (
              SELECT
                  1/0
              FROM #hi_query_waits AS qw
           )
        BEGIN
            SELECT
                table_name =
                    '#hi_query_waits',
                qw.*
            FROM #hi_query_waits AS qw
            ORDER BY
                qw.query_hash
            OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
        END;
        ELSE
        BEGIN
            SELECT
                result =
                    '#hi_query_waits is empty';
        END;

        IF EXISTS
           (
              SELECT
                  1/0
              FROM #hi_wait_staging AS ws
           )
        BEGIN
            SELECT
                table_name =
                    '#hi_wait_staging',
                ws.*
            FROM #hi_wait_staging AS ws
            ORDER BY
                ws.query_hash,
                ws.rn
            OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
        END;
        ELSE
        BEGIN
            SELECT
                result =
                    '#hi_wait_staging is empty';
        END;

        IF EXISTS
           (
              SELECT
                  1/0
              FROM #hi_query_identifiers AS qi
           )
        BEGIN
            SELECT
                table_name =
                    '#hi_query_identifiers',
                qi.*
            FROM #hi_query_identifiers AS qi
            ORDER BY
                qi.query_hash
            OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
        END;
        ELSE
        BEGIN
            SELECT
                result =
                    '#hi_query_identifiers is empty';
        END;

        IF EXISTS
           (
              SELECT
                  1/0
              FROM #hi_id_staging_queries AS isq
           )
        BEGIN
            SELECT
                table_name =
                    '#hi_id_staging_queries',
                isq.*
            FROM #hi_id_staging_queries AS isq
            ORDER BY
                isq.query_hash,
                isq.query_id
            OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
        END;
        ELSE
        BEGIN
            SELECT
                result =
                    '#hi_id_staging_queries is empty';
        END;

        IF EXISTS
           (
              SELECT
                  1/0
              FROM #hi_id_staging_plans AS isp
           )
        BEGIN
            SELECT
                table_name =
                    '#hi_id_staging_plans',
                isp.*
            FROM #hi_id_staging_plans AS isp
            ORDER BY
                isp.query_hash,
                isp.plan_id
            OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
        END;
        ELSE
        BEGIN
            SELECT
                result =
                    '#hi_id_staging_plans is empty';
        END;

        IF EXISTS
           (
              SELECT
                  1/0
              FROM #hi_id_staging_objects AS iso
           )
        BEGIN
            SELECT
                table_name =
                    '#hi_id_staging_objects',
                iso.*
            FROM #hi_id_staging_objects AS iso
            ORDER BY
                iso.query_hash,
                iso.object_id
            OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
        END;
        ELSE
        BEGIN
            SELECT
                result =
                    '#hi_id_staging_objects is empty';
        END;

        IF EXISTS
           (
              SELECT
                  1/0
              FROM #hi_output AS o
           )
        BEGIN
            SELECT
                table_name =
                    '#hi_output',
                o.*
            FROM #hi_output AS o
            ORDER BY
                o.query_hash
            OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
        END;
        ELSE
        BEGIN
            SELECT
                result =
                    '#hi_output is empty';
        END;

        IF EXISTS
           (
              SELECT
                  1/0
              FROM #hi_plans AS hp
           )
        BEGIN
            SELECT
                table_name =
                    '#hi_plans',
                hp.*
            FROM #hi_plans AS hp
            ORDER BY
                hp.query_hash
            OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
        END;
        ELSE
        BEGIN
            SELECT
                result =
                    '#hi_plans is empty';
        END;
    END;

    IF  @find_parameter_sensitive = 1
    AND OBJECT_ID('tempdb..#ps_intervals') IS NOT NULL
    BEGIN
        IF EXISTS
           (
              SELECT
                  1/0
              FROM #ps_intervals AS pi
           )
        BEGIN
            SELECT
                table_name =
                    '#ps_intervals',
                pi.*
            FROM #ps_intervals AS pi
            ORDER BY
                pi.runtime_stats_interval_id
            OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
        END;
        ELSE
        BEGIN
            SELECT
                result =
                    '#ps_intervals is empty';
        END;

        IF EXISTS
           (
              SELECT
                  1/0
              FROM #ps_shape_stats AS ps
           )
        BEGIN
            SELECT
                table_name =
                    '#ps_shape_stats',
                ps.*
            FROM #ps_shape_stats AS ps
            ORDER BY
                ps.query_hash,
                ps.query_plan_hash
            OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
        END;
        ELSE
        BEGIN
            SELECT
                result =
                    '#ps_shape_stats is empty';
        END;

        IF EXISTS
           (
              SELECT
                  1/0
              FROM #ps_query_rollup AS qr
           )
        BEGIN
            SELECT
                table_name =
                    '#ps_query_rollup',
                qr.*
            FROM #ps_query_rollup AS qr
            ORDER BY
                qr.query_hash
            OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
        END;
        ELSE
        BEGIN
            SELECT
                result =
                    '#ps_query_rollup is empty';
        END;

        IF EXISTS
           (
              SELECT
                  1/0
              FROM #ps_interesting AS i
           )
        BEGIN
            SELECT
                table_name =
                    '#ps_interesting',
                i.*
            FROM #ps_interesting AS i
            ORDER BY
                i.query_hash,
                i.query_plan_hash
            OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
        END;
        ELSE
        BEGIN
            SELECT
                result =
                    '#ps_interesting is empty';
        END;

        IF EXISTS
           (
              SELECT
                  1/0
              FROM #ps_id_staging AS s
           )
        BEGIN
            SELECT
                table_name =
                    '#ps_id_staging',
                s.*
            FROM #ps_id_staging AS s
            ORDER BY
                s.query_hash,
                s.query_plan_hash,
                s.plan_id
            OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
        END;
        ELSE
        BEGIN
            SELECT
                result =
                    '#ps_id_staging is empty';
        END;

        IF EXISTS
           (
              SELECT
                  1/0
              FROM #ps_representative_text AS rt
           )
        BEGIN
            SELECT
                table_name =
                    '#ps_representative_text',
                rt.*
            FROM #ps_representative_text AS rt
            ORDER BY
                rt.query_hash,
                rt.query_plan_hash
            OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
        END;
        ELSE
        BEGIN
            SELECT
                result =
                    '#ps_representative_text is empty';
        END;

        IF EXISTS
           (
              SELECT
                  1/0
              FROM #ps_object_staging AS os
           )
        BEGIN
            SELECT
                table_name =
                    '#ps_object_staging',
                os.*
            FROM #ps_object_staging AS os
            ORDER BY
                os.query_hash,
                os.query_plan_hash
            OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
        END;
        ELSE
        BEGIN
            SELECT
                result =
                    '#ps_object_staging is empty';
        END;

        IF EXISTS
           (
              SELECT
                  1/0
              FROM #ps_wait_staging AS ws
           )
        BEGIN
            SELECT
                table_name =
                    '#ps_wait_staging',
                ws.*
            FROM #ps_wait_staging AS ws
            ORDER BY
                ws.query_hash,
                ws.query_plan_hash,
                ws.rn
            OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
        END;
        ELSE
        BEGIN
            SELECT
                result =
                    '#ps_wait_staging is empty';
        END;

        IF EXISTS
           (
              SELECT
                  1/0
              FROM #ps_shape_waits AS sw
           )
        BEGIN
            SELECT
                table_name =
                    '#ps_shape_waits',
                sw.*
            FROM #ps_shape_waits AS sw
            ORDER BY
                sw.query_hash,
                sw.query_plan_hash
            OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
        END;
        ELSE
        BEGIN
            SELECT
                result =
                    '#ps_shape_waits is empty';
        END;

        IF EXISTS
           (
              SELECT
                  1/0
              FROM #ps_variant_flags AS vf
           )
        BEGIN
            SELECT
                table_name =
                    '#ps_variant_flags',
                vf.*
            FROM #ps_variant_flags AS vf
            ORDER BY
                vf.query_hash,
                vf.query_plan_hash
            OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
        END;
        ELSE
        BEGIN
            SELECT
                result =
                    '#ps_variant_flags is empty';
        END;

        IF EXISTS
           (
              SELECT
                  1/0
              FROM #ps_identifiers AS qi
           )
        BEGIN
            SELECT
                table_name =
                    '#ps_identifiers',
                qi.*
            FROM #ps_identifiers AS qi
            ORDER BY
                qi.query_hash,
                qi.query_plan_hash
            OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
        END;
        ELSE
        BEGIN
            SELECT
                result =
                    '#ps_identifiers is empty';
        END;

        IF EXISTS
           (
              SELECT
                  1/0
              FROM #ps_output AS o
           )
        BEGIN
            SELECT
                table_name =
                    '#ps_output',
                o.*
            FROM #ps_output AS o
            ORDER BY
                o.query_hash,
                o.query_plan_hash
            OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
        END;
        ELSE
        BEGIN
            SELECT
                result =
                    '#ps_output is empty';
        END;

        IF EXISTS
           (
              SELECT
                  1/0
              FROM #ps_plans AS pp
           )
        BEGIN
            SELECT
                table_name =
                    '#ps_plans',
                pp.*
            FROM #ps_plans AS pp
            ORDER BY
                pp.query_hash,
                pp.query_plan_hash
            OPTION(RECOMPILE/*sp_QuickieStore own statement*/);
        END;
        ELSE
        BEGIN
            SELECT
                result =
                    '#ps_plans is empty';
        END;
    END;

    /*
    The CATCH block saved the error so the dumps could run first. Raise it now so the caller sees it.
    THROW treats % in the message as a format code, so this is RAISERROR with the message passed as an argument.
    An error that RAISERROR made (number 50000) keeps its message. A system error cannot be raised under
    its own number, so the original number, severity and line go into the message text.
    */
    RAISE_SAVED_ERROR:
    IF @error_number = 50000
    BEGIN
        RAISERROR('%s', @error_severity, @error_state, @error_message);
    END;

    IF @error_number <> 50000
    BEGIN
        RAISERROR
        (
            N'Msg %i, Level %i, State %i, Line %i: %s',
            @error_severity,
            @error_state,
            @error_number,
            @error_severity,
            @error_state,
            @error_line,
            @error_message
        );
    END;

    RETURN; /*Stop doing anything, I guess*/
END; /*End debug*/
RETURN; /*Yeah sure why not?*/
END;/*Final End*/
GO
