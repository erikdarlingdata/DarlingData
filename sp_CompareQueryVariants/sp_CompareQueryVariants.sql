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
 ██████╗ ██████╗ ███╗   ███╗██████╗  █████╗ ██████╗ ███████╗
██╔════╝██╔═══██╗████╗ ████║██╔══██╗██╔══██╗██╔══██╗██╔════╝
██║     ██║   ██║██╔████╔██║██████╔╝███████║██████╔╝█████╗
██║     ██║   ██║██║╚██╔╝██║██╔═══╝ ██╔══██║██╔══██╗██╔══╝
╚██████╗╚██████╔╝██║ ╚═╝ ██║██║     ██║  ██║██║  ██║███████╗
 ╚═════╝ ╚═════╝ ╚═╝     ╚═╝╚═╝     ╚═╝  ╚═╝╚═╝  ╚═╝╚══════╝

 ██████╗ ██╗   ██╗███████╗██████╗ ██╗   ██╗
██╔═══██╗██║   ██║██╔════╝██╔══██╗╚██╗ ██╔╝
██║   ██║██║   ██║█████╗  ██████╔╝ ╚████╔╝
██║▄▄ ██║██║   ██║██╔══╝  ██╔══██╗  ╚██╔╝
╚██████╔╝╚██████╔╝███████╗██║  ██║   ██║
 ╚══▀▀═╝  ╚═════╝ ╚══════╝╚═╝  ╚═╝   ╚═╝

██╗   ██╗ █████╗ ██████╗ ██╗ █████╗ ███╗   ██╗████████╗███████╗
██║   ██║██╔══██╗██╔══██╗██║██╔══██╗████╗  ██║╚══██╔══╝██╔════╝
██║   ██║███████║██████╔╝██║███████║██╔██╗ ██║   ██║   ███████╗
╚██╗ ██╔╝██╔══██║██╔══██╗██║██╔══██║██║╚██╗██║   ██║   ╚════██║
 ╚████╔╝ ██║  ██║██║  ██║██║██║  ██║██║ ╚████║   ██║   ███████║
  ╚═══╝  ╚═╝  ╚═╝╚═╝  ╚═╝╚═╝╚═╝  ╚═╝╚═╝  ╚═══╝   ╚═╝   ╚══════╝

Copyright 2027 Darling Data, LLC
https://www.erikdarling.com/

For usage and licensing details, run:
EXECUTE sp_CompareQueryVariants
    @help = 1;

For working through errors:
EXECUTE sp_CompareQueryVariants
    @debug = 1;

For support, head over to GitHub:
https://code.erikdarling.com

*/

IF OBJECT_ID(N'dbo.sp_CompareQueryVariants', N'P') IS NULL
BEGIN
    EXECUTE (N'CREATE PROCEDURE dbo.sp_CompareQueryVariants AS RETURN 138;');
END;
GO

ALTER PROCEDURE
    dbo.sp_CompareQueryVariants
(
    @runs integer = 3, /*timed runs per variant, after the untimed one*/
    @result_columns nvarchar(max) = NULL, /*only when the original can't be described, e.g. it uses temp tables: N'user_id integer NULL, display_name nvarchar(40) NULL'*/
    @check_order bit = 0, /*1 also checks that a variant's rows come back in the same order as the original's*/
    @check_waits bit = 1, /*1 reads the waits of each timed run, for top_waits; 0 turns it off*/
    @help bit = 0, /*return available parameter details, etc.*/
    @debug bit = 0, /*prints the generated table definition and comparison statement*/
    @version varchar(30) = NULL OUTPUT, /*OUTPUT; for support*/
    @version_date datetime = NULL OUTPUT /*OUTPUT; for support*/
)
WITH
    RECOMPILE
AS
BEGIN
/*
No isolation level is set here on purpose. The variants run in this session,
so a SET TRANSACTION ISOLATION LEVEL in this procedure would change what the
variants do, and what they cost.
*/
SET STATISTICS XML OFF;
SET NOCOUNT ON;
/*
ANSI_PADDING comes from the caller's session. OFF trims trailing spaces from
the values the capture columns hold, and the XML methods below fail with it
OFF, so it is set ON for the whole procedure (#970).
*/
SET ANSI_PADDING ON;
/*
These come from the caller's session too. ROWCOUNT and TEXTSIZE cut the
results that get compared, STATISTICS PROFILE stops the describe function,
and the XML methods below fail with the wrong value of the other three (#1180).
*/
SET ROWCOUNT 0;
SET TEXTSIZE -1;
SET STATISTICS PROFILE OFF;
SET ANSI_WARNINGS ON;
SET CONCAT_NULL_YIELDS_NULL ON;
SET NUMERIC_ROUNDABORT OFF;
/*
XACT_ABORT stays OFF so that a variant that fails can be caught,
and the loop can go on to the next variant.
*/
SET XACT_ABORT OFF;
/*
A caller with IMPLICIT_TRANSACTIONS ON would have every SELECT below open a
transaction that holds the work tables, and the first variant that errors
rolls them all back. The SET at the top of the file applies when the
procedure is created, not when it runs, so it is set here too.
*/
SET IMPLICIT_TRANSACTIONS OFF;

/*Version*/
SELECT
    @version = '1.0',
    @version_date = '20270101';

/*Help*/
IF @help = 1
BEGIN
    /*Introduction*/
    SELECT
        introduction =
           'hi, i''m sp_CompareQueryVariants!' UNION ALL
    SELECT 'you got me from https://code.erikdarling.com' UNION ALL
    SELECT 'i run a query and its rewrites, and tell you if the rewrites return the same results, and how fast each one is' UNION ALL
    SELECT '' UNION ALL
    SELECT 'how to use me:' UNION ALL
    SELECT '1. create #variants: variant_id integer, variant_name nvarchar(100), variant_sql nvarchar(max)' UNION ALL
    SELECT '2. put the original query in the row with the lowest variant_id, and each rewrite in its own row' UNION ALL
    SELECT '3. run me from the database the queries belong to; every variant runs in the database you call me from, at its compatibility level' UNION ALL
    SELECT '   call me as dbo.sp_CompareQueryVariants: a call as master.dbo.sp_CompareQueryVariants runs every variant in master' UNION ALL
    SELECT '' UNION ALL
    SELECT 'run me on a test copy of the database, never on production:' UNION ALL
    SELECT 'i execute the text in #variants as you, with your permissions, and every variant runs @runs + 1 times' UNION ALL
    SELECT 'i never clear the buffer pool or the plan cache, so the first untimed run warms the cache for the timed runs' UNION ALL
    SELECT 'the timed runs go in rounds: each round runs every variant once, and starts with another one' UNION ALL
    SELECT 'CPU and duration come from the plan cache, in microseconds, when every timed run of every variant is in it; otherwise all of them come from the clock and the session, and a message says why' UNION ALL
    SELECT 'the times include handing over the rows, and from the clock also storing them in a temp table, which is the same work for every variant,' UNION ALL
    SELECT 'so with a large result duration_vs_original is closer to 1 than it would be for the queries alone' UNION ALL
    SELECT 'do not call me inside a transaction: a variant that errors rolls back the open transaction, and my work tables with it, so i refuse to run' UNION ALL
    SELECT '' UNION ALL
    SELECT 'to test queries that use parameters, create two more tables:' UNION ALL
    SELECT '#parameters: parameter_name sysname, data_type nvarchar(256), with a row for each parameter that the variants use, and find_values_in nvarchar(1000) if you want me to look for values' UNION ALL
    SELECT '#parameter_sets: set_id integer, parameter_name sysname, parameter_value nvarchar(max), with a value for every parameter in every set; not needed when every parameter has a find_values_in' UNION ALL
    SELECT 'values are text that converts to the data type: dates like 2026-12-31 23:59:59.123, binary like 0x01AB' UNION ALL
    SELECT 'every set is a complete test of its own, and every variant gets a new plan for it, compiled for the values of that set' UNION ALL
    SELECT '' UNION ALL
    SELECT 'how i compare results:' UNION ALL
    SELECT 'every variant''s rows are compared to the original''s with EXCEPT in both directions, plus a count of each distinct row, so duplicates count' UNION ALL
    SELECT 'strings are compared in a binary collation with their length in bytes, so case, accents and trailing spaces count' UNION ALL
    SELECT 'xml columns are captured as xml and compared as their text in a binary collation, with the length of that text in bytes' UNION ALL
    SELECT 'json columns are compared the same way; vector columns too, along with the text of the vector converted to json, which shows more digits of large values' UNION ALL
    SELECT 'a client that is not told about json and vector sees both as nvarchar(max) or varchar(max): pass them as json or vector(n) in @result_columns to compare them as what they are' UNION ALL
    SELECT 'sql_variant values are compared with their base type, precision, scale and max length, and a datetimeoffset with its offset, so int 1 and smallmoney 1 are different' UNION ALL
    SELECT 'binary and varbinary values are compared with their length too, because EXCEPT ignores trailing zero bytes' UNION ALL
    SELECT 'datetimeoffset values are compared with their offset too, because EXCEPT compares them as a moment in UTC, so 10:00 +00:00 and 11:00 +01:00 are different' UNION ALL
    SELECT 'column names do not count; columns are compared by position' UNION ALL
    SELECT 'the order of the rows does not count either, unless you set @check_order = 1 (see how i check the order)' UNION ALL
    SELECT 'string columns are captured in the collation they have in the original, so characters outside tempdb''s code page are not lost' UNION ALL
    SELECT 'rowversion and timestamp columns are captured as binary(8), because a rowversion column can''t be inserted into' UNION ALL
    SELECT 'a variant''s columns are converted to the types of the original''s columns when its rows are captured, so a narrower type can hide a difference' UNION ALL
    SELECT 'if the types in @result_columns are not the ones that the original returns, i use the original''s own and print a message; if the original can''t be described, the list is all i have' UNION ALL
    SELECT '' UNION ALL
    SELECT 'how i check the order, only with @check_order = 1:' UNION ALL
    SELECT 'every row is numbered as it arrives, and after the rows match as a set, row 1 is compared to row 1, row 2 to row 2, and so on, on the same compared values' UNION ALL
    SELECT 'order_matches says if the order is the same: yes, NO, or not checked; a variant whose rows match but not in order gets order differs in results_match' UNION ALL
    SELECT 'what this can tell you: the variant returned the rows in the same sequence as the original did on this run' UNION ALL
    SELECT 'what it cannot tell you: if the original''s ORDER BY has ties (two rows equal on every sort column), the order of those rows can change from run to run,' UNION ALL
    SELECT 'and a correct rewrite can be reported as order differs; if the original has no ORDER BY, its order is not guaranteed either' UNION ALL
    SELECT 'a variant with no ORDER BY can match by luck: i do not read the query text, only the order the rows came back in' UNION ALL
    SELECT 'only use it when the original''s ORDER BY is unique, e.g. it ends in a key column' UNION ALL
    SELECT 'rows are numbered by an identity column, and SQL Server documents that order only for INSERT ... SELECT ... ORDER BY, not for INSERT ... EXECUTE, which is how i read the results' UNION ALL
    SELECT '' UNION ALL
    SELECT 'how i check types:' UNION ALL
    SELECT 'because that conversion can hide a difference (1.5 stored as 1), i also describe the result columns of every variant with sys.dm_exec_describe_first_result_set' UNION ALL
    SELECT 'and compare them to the original''s by position, with the full type name: int vs bigint, decimal(10,2) vs decimal(10,4), datetime2(3) vs datetime2(7), float vs real' UNION ALL
    SELECT 'text, ntext and image are mapped to varchar(max), nvarchar(max) and varbinary(max) first, the way the original''s columns are' UNION ALL
    SELECT 'numeric and decimal are the same type, so both are shown as decimal; precision and scale still have to match' UNION ALL
    SELECT 'char and varchar columns are also compared by code page, so a variant in Polish_CI_AS against an original in Latin1_General_CI_AS is reported: characters the original''s code page lacks are lost on the way in' UNION ALL
    SELECT 'types_match says if the types are the same: yes, NO, or not checked' UNION ALL
    SELECT 'if the rows match after conversion but the types differ, results_match says types differ, never yes' UNION ALL
    SELECT 'if a variant can''t be described (for example it creates and reads its own temp table), types_match says not checked, type_differences says why,' UNION ALL
    SELECT 'and results_match keeps its answer from the values alone, so a match on a not checked variant could still hide a type difference' UNION ALL
    SELECT '' UNION ALL
    SELECT 'how i check myself:' UNION ALL
    SELECT 'after the original runs, i compare its results to a copy with one row removed, a copy with one row added, and a copy with one value set to NULL' UNION ALL
    SELECT 'the comparison has to report all three as different. control_caught says if it did' UNION ALL
    SELECT 'if it did not, results_match says untrusted, and you should not believe any match' UNION ALL
    SELECT 'if the original returns no rows, there is nothing to remove, and control_caught says could not run' UNION ALL
    SELECT 'if every value in the original is NULL, there is no value to change, and control_caught says could not run' UNION ALL
    SELECT 'with @check_order = 1 there is a fourth check: a copy of the original''s rows with the first row moved to the end must be reported as a different order' UNION ALL
    SELECT 'if every row in the original is the same, there is no order to change, and control_caught says could not run' UNION ALL
    SELECT 'i also compare the rows of the original''s last timed run to those of its untimed run, and original_repeats says if they are the same; the order of the rows is not part of that check' UNION ALL
    SELECT 'if they are not, a NO for a rewrite may not be the rewrite''s fault: GETDATE(), NEWID(), TOP without a unique order, a parallel SUM of a float, or a statement that changes data' UNION ALL
    SELECT '' UNION ALL
    SELECT 'the second result set has one row per variant and timed run: CPU, duration, memory, DOP, threads and waits' UNION ALL
    SELECT 'the waits are the difference in sys.dm_exec_session_wait_stats for my own session, right before and after the run; @check_waits = 0 turns that off' UNION ALL
    SELECT 'parallel queries can wait on every thread at once, so the waits of a run can add up to more than its elapsed time' UNION ALL
    SELECT 'a lock wait (LCK_M_*) is always listed: it means another session was in the way, so do not trust the time of that run' UNION ALL
    SELECT 'waits that are idle or background types (XE_*, BROKER_*, SLEEP_SYSTEMTASK and the like) are left out; SLEEP_TASK is not, because a sort that spills can wait on it' UNION ALL
    SELECT 'my own TRUNCATE, temp table insert and DMV reads add a few small waits to every variant alike, so compare variants to each other' UNION ALL
    SELECT 'memory, DOP, threads and plans come from the plan cache, which needs VIEW SERVER STATE; without it they are NULL, a message says why, and the rest still works' UNION ALL
    SELECT 'to get actual plans, on SQL Server 2019 and later, turn on LAST_QUERY_PLAN_STATS in the database yourself; i never change a setting' UNION ALL
    SELECT 'with it off, SQL Server 2022 and later can still keep an actual plan for some queries, so plan_type can differ between variants' UNION ALL
    SELECT '' UNION ALL
    SELECT 'how i find parameter values, only when #parameters has a find_values_in:' UNION ALL
    SELECT 'find_values_in names a column, such as dbo.Posts.OwnerUserId, or with a database in front; i read its histogram and the table' UNION ALL
    SELECT 'i pick a value above the last histogram step, one below the first, the most common one, a rare one, and NULL if the column allows it' UNION ALL
    SELECT 'the other parameters get their values from a real row with that value if they are in the same table, or else their most common value, or the one in your first set' UNION ALL
    SELECT 'the last result set shows what i picked, and the optimizer''s row estimate next to the real number of rows' UNION ALL
    SELECT 'my queries can make SQL Server update stale statistics by itself, and then a message says so' UNION ALL
    SELECT '' UNION ALL
    SELECT 'from your loving sql server consultant, erik darling: https://erikdarling.com';

    /*Parameters*/
    SELECT
        parameter_name = ap.name,
        data_type = t.name,
        description =
            CASE
                ap.name
                WHEN N'@runs' THEN 'timed runs per variant, after the untimed one'
                WHEN N'@result_columns' THEN 'only when the original can''t be described, e.g. it uses temp tables; list the types that it returns, because a narrower one hides differences'
                WHEN N'@check_order' THEN 'also check that the rows come back in the same order as the original''s; needs a unique ORDER BY in the original'
                WHEN N'@check_waits' THEN 'read the waits of each timed run, for top_waits in both result sets; 0 turns it off, and top_waits is NULL'
                WHEN N'@help' THEN 'how you got here'
                WHEN N'@debug' THEN 'prints the generated table definition and comparison statement'
                WHEN N'@version' THEN 'OUTPUT; for support'
                WHEN N'@version_date' THEN 'OUTPUT; for support'
                ELSE 'not documented'
            END,
        valid_inputs =
            CASE
                ap.name
                WHEN N'@runs' THEN 'an integer between 1 and 20'
                WHEN N'@result_columns' THEN 'a column list for a table definition, e.g. N''user_id integer NULL, display_name nvarchar(40) NULL'' (every column has to allow NULL; decimal without a length is decimal(18, 0))'
                WHEN N'@check_order' THEN '0 or 1; NULL is treated as 0'
                WHEN N'@check_waits' THEN '0 or 1; NULL is treated as 1'
                WHEN N'@help' THEN '0 or 1'
                WHEN N'@debug' THEN '0 or 1'
                WHEN N'@version' THEN 'none; OUTPUT'
                WHEN N'@version_date' THEN 'none; OUTPUT'
                ELSE 'not documented'
            END,
        defaults =
            CASE
                ap.name
                WHEN N'@runs' THEN '3'
                WHEN N'@result_columns' THEN 'NULL; worked out from the original query if NULL'
                WHEN N'@check_order' THEN '0'
                WHEN N'@check_waits' THEN '1'
                WHEN N'@help' THEN '0'
                WHEN N'@debug' THEN '0'
                WHEN N'@version' THEN 'none; OUTPUT'
                WHEN N'@version_date' THEN 'none; OUTPUT'
                ELSE 'not documented'
            END
    FROM sys.all_parameters AS ap
    JOIN sys.all_objects AS o
      ON o.object_id = ap.object_id
    JOIN sys.types AS t
      ON  t.system_type_id = ap.system_type_id
      AND t.user_type_id = ap.user_type_id
    WHERE o.object_id = @@PROCID
    ORDER BY
        ap.parameter_id
    OPTION(RECOMPILE);

    /*Result columns*/
    SELECT
        result_column = rc.result_column,
        description = rc.description
    FROM
    (
        VALUES
            ('variant_id', 'the variant_id from #variants'),
            ('variant_name', 'the variant_name from #variants'),
            ('set_id, parameter_set', 'only with #parameters: the number of the set of values, in the order they ran, and its name and values, each cut to 100 characters'),
            ('results_match', 'original for the original; yes if the results and their types are identical to the original''s; types differ if the values match but the types do not (see type_differences); order differs if the rows match but not in order (only with @check_order = 1; see order_matches); NO if the values differ; error if the variant failed, or its rows do not fit the original''s columns (see type_differences for the second); untrusted if the comparison check failed (see control_caught)'),
            ('types_match', 'original for the original; yes if the variant''s result column types are the same as the original''s; NO if they differ; not checked if the variant could not be described or failed (see type_differences); if it was not described, results_match comes from the values alone'),
            ('type_differences', 'the columns whose types differ, e.g. c2: int in the original, decimal(10,2) here; or why the types were not checked, or that the original''s own types were not'),
            ('order_matches', 'original for the original; with @check_order = 1: yes if the rows come back in the same order as the original''s, NO if they do not, not checked if the values differ or the variant failed; not checked for every variant when @check_order = 0'),
            ('control_caught', 'yes if the comparison reported a removed row, an added row, and a changed value as different (and, with @check_order = 1, a changed order); NO if it did not, and no match can be trusted; could not run if the original returned no rows, only NULLs, or (with @check_order = 1) only identical rows'),
            ('original_repeats', 'yes if the original returned the same rows in its last timed run as in its untimed one; NO if it did not, so a NO for a rewrite may not be the rewrite''s fault; not checked if the comparison failed (a message says why); the order of the rows is not part of it, also with @check_order = 1'),
            ('result_rows', 'rows the untimed run returned'),
            ('estimated_rows', 'only with #parameters: how many rows the optimizer expected the statement to return, from the plan of the last timed run; NULL when there is no plan, or the variant has more than one statement'),
            ('missing_rows', 'distinct rows in the original that are not in the variant'),
            ('extra_rows', 'distinct rows in the variant that are not in the original'),
            ('counts_differ', 'distinct rows of the original that appear a different number of times in the variant, or not at all, which finds duplicates that EXCEPT cannot; a row that only the variant has is in extra_rows'),
            ('difference_summary', 'when results_match is NO or order differs: how many rows are missing and extra, and, where it can be found, which columns you can ignore to make all rows match; the columns are not looked for when more than 100,000 rows differ or the result has more than 100 columns; NULL otherwise'),
            ('difference_sample', 'with it, as JSON: at most three missing and three extra rows, or three rows with their number of copies, or the first row that is in another place; values are cut to 100 characters, and binary is shown as hex'),
            ('cpu_ms_avg', 'average CPU time of the timed runs, in whole milliseconds per run; from the plan cache or the session (see the introduction)'),
            ('cpu_ms_min', 'lowest CPU time of the timed runs'),
            ('cpu_ms_median', 'median CPU time of the timed runs'),
            ('cpu_ms_max', 'highest CPU time of the timed runs'),
            ('duration_ms_avg', 'average elapsed time of the timed runs, in milliseconds, with fractions; from the plan cache or the clock (see the introduction)'),
            ('duration_ms_min', 'lowest elapsed time of the timed runs'),
            ('duration_ms_median', 'median elapsed time of the timed runs'),
            ('duration_ms_max', 'highest elapsed time of the timed runs'),
            ('duration_vs_original', 'average elapsed time divided by the original''s; under 1 is faster; with a large result it is closer to 1 than for the queries alone, because both times include work on the rows'),
            ('memory_granted_mb, memory_used_mb', 'highest memory grant of the timed runs, and the highest part of one that was used; NULL when the variant is not in the plan cache'),
            ('dop, threads', 'highest degree of parallelism and number of parallel threads used of the timed runs; threads is 0 for a serial plan'),
            ('top_waits', 'the three largest waits, as an average for each timed run; NULL when there were none, or with @check_waits = 0'),
            ('query_plan', 'the plan of the last timed run'),
            ('plan_type', 'actual, estimated, or why there is no plan'),
            ('error_message', 'the error, when results_match is error'),
            ('runs: variant_id, variant_name, run', 'second result set: one row for each timed run of each variant that did not fail'),
            ('runs: set_id', 'only with #parameters: the set of values'),
            ('runs: run_order', 'when it ran: 1 is the first timed run of the whole test'),
            ('runs: cpu_ms, duration_ms', 'CPU and elapsed time of the run'),
            ('runs: memory_granted_mb, memory_used_mb, dop, threads', 'the same as above, for the run'),
            ('runs: top_waits', 'the three largest waits of the run of a millisecond or more, and every lock wait (LCK_*)'),
            ('found values: set_id, parameter_name, parameter_value, picked', 'last result set, only when #parameters has a find_values_in: one row for each value that was found, why it was picked, and the set it is in; sets with the same values are one set'),
            ('found values: column_name', 'the find_values_in of the parameter'),
            ('found values: statistics_name, statistics_updated, rows_modified_since', 'the statistics that were read, when they were updated, and the changes since then; NULL when the values come from the table'),
            ('found values: first_histogram_step, last_histogram_step', 'the lowest and the highest value in the histogram'),
            ('found values: estimated_rows, actual_rows', 'the rows that the optimizer expects for column = value, and the rows there are; estimated_rows is NULL when the plan cache can''t be read')
    ) AS rc (result_column, description);

    /*Example calls*/
    SELECT
        example_calls = N'EXAMPLE CALLS' UNION ALL
    SELECT N'create #variants first, with the original in the row with the lowest variant_id and each rewrite in its own row' UNION ALL
    SELECT N'to compare the rewrites to the original, with the default of 3 timed runs each' UNION ALL
    SELECT REPLICATE(N'-', 100) UNION ALL
    SELECT N'EXECUTE dbo.sp_CompareQueryVariants;' UNION ALL
    SELECT REPLICATE(N'-', 100) UNION ALL
    SELECT N'to set the number of timed runs per variant' UNION ALL
    SELECT REPLICATE(N'-', 100) UNION ALL
    SELECT N'EXECUTE dbo.sp_CompareQueryVariants @runs = 5;' UNION ALL
    SELECT REPLICATE(N'-', 100) UNION ALL
    SELECT N'to also check that the rows come back in the same order as the original''s (the original needs a unique ORDER BY)' UNION ALL
    SELECT REPLICATE(N'-', 100) UNION ALL
    SELECT N'EXECUTE dbo.sp_CompareQueryVariants @check_order = 1;' UNION ALL
    SELECT REPLICATE(N'-', 100) UNION ALL
    SELECT N'to leave out the waits (top_waits is NULL)' UNION ALL
    SELECT REPLICATE(N'-', 100) UNION ALL
    SELECT N'EXECUTE dbo.sp_CompareQueryVariants @check_waits = 0;' UNION ALL
    SELECT REPLICATE(N'-', 100) UNION ALL
    SELECT N'if the original uses a temp table, the columns of its results can''t be worked out, so list them' UNION ALL
    SELECT REPLICATE(N'-', 100) UNION ALL
    SELECT N'EXECUTE dbo.sp_CompareQueryVariants @result_columns = N''Id integer NULL, DisplayName nvarchar(40) NULL'';' UNION ALL
    SELECT REPLICATE(N'-', 100) UNION ALL
    SELECT N'to test variants that use @owner with two values, create these before the call' UNION ALL
    SELECT REPLICATE(N'-', 100) UNION ALL
    SELECT N'CREATE TABLE #parameters (parameter_name sysname NOT NULL, data_type nvarchar(256) NOT NULL);' UNION ALL
    SELECT N'INSERT #parameters VALUES (N''@owner'', N''integer'');' UNION ALL
    SELECT N'CREATE TABLE #parameter_sets (set_id integer NOT NULL, parameter_name sysname NOT NULL, parameter_value nvarchar(max) NULL);' UNION ALL
    SELECT N'INSERT #parameter_sets VALUES (1, N''@owner'', N''22656''), (2, N''@owner'', N''0'');' UNION ALL
    SELECT N'EXECUTE dbo.sp_CompareQueryVariants;' UNION ALL
    SELECT REPLICATE(N'-', 100);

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
END;

/*Variables*/
DECLARE
    @sql nvarchar(max) = N'',
    @compare_select nvarchar(max) = N'',
    @compare_names nvarchar(max) = N'',
    @compare_sql nvarchar(max) = N'',
    @counts_sql nvarchar(max) = N'',
    @column_list nvarchar(max) = N'',
    @types_hidden bit = 0,
    @capture_error nvarchar(4000) = NULL,
    @control_copy_sql nvarchar(max) = N'',
    @control_change_sql nvarchar(max) = N'',
    @control_changed bit = 0,
    @control_changed_caught bit = NULL,
    @control_order_caught bit = NULL,
    @order_sql nvarchar(max) = N'',
    @order_distinct_sql nvarchar(max) = N'',
    @order_differs bigint = NULL,
    @order_distinct bigint = NULL,
    @order_matches varchar(11) = 'not checked',
    @describe_error nvarchar(4000) = NULL,
    @not_null_column sysname = NULL,
    @type_error nvarchar(4000) = NULL,
    @original_type_error nvarchar(4000) = NULL,
    @types_match varchar(11) = NULL,
    @type_differences nvarchar(max) = NULL,
    @variant_id integer = 0,
    @variant_name nvarchar(100) = N'',
    @variant_sql nvarchar(max) = N'',
    @original_id integer = NULL,
    @original_sql nvarchar(max) = NULL,
    @original_rows bigint = NULL,
    @result_rows bigint = NULL,
    @missing_rows bigint = NULL,
    @extra_rows bigint = NULL,
    @counts_differ bigint = NULL,
    @control_caught varchar(15) = 'NO',
    @control_removed_caught bit = 0,
    @control_added_caught bit = 0,
    @control_error nvarchar(4000) = NULL,
    @run integer = 0,
    @cpu_before bigint = 0,
    @cpu_after bigint = 0,
    @start_time datetime2(7) = SYSDATETIME(),
    @end_time datetime2(7) = SYSDATETIME(),
    @waits_readable bit = 0,
    @wait_error nvarchar(4000) = NULL,
    @variant_cursor CURSOR;

/*
Check the inputs before doing anything
*/
/*
A variant that errors rolls back the open transaction, which would also
roll back this procedure's own work tables, so there is nothing safe to
do but refuse (#970).
*/
IF @@TRANCOUNT > 0
BEGIN
    RAISERROR(N'Don''t call me inside a transaction. A variant that errors rolls the transaction back, and my work tables with it. Commit or roll back first.', 11, 1) WITH NOWAIT;
    RETURN;
END;

IF OBJECT_ID(N'tempdb..#variants') IS NULL
BEGIN
    RAISERROR(N'Create #variants first: variant_id integer, variant_name nvarchar(100), variant_sql nvarchar(max). The lowest variant_id is the original.', 11, 1) WITH NOWAIT;
    RETURN;
END;

IF
(
    SELECT
        COUNT_BIG(*)
    FROM tempdb.sys.columns AS c
    WHERE c.object_id = OBJECT_ID(N'tempdb..#variants')
    AND   c.name IN (N'variant_id', N'variant_name', N'variant_sql')
) <> 3
BEGIN
    RAISERROR(N'#variants needs the columns variant_id integer, variant_name nvarchar(100), and variant_sql nvarchar(max).', 11, 1) WITH NOWAIT;
    RETURN;
END;

IF @runs IS NULL
OR @runs NOT BETWEEN 1 AND 20
BEGIN
    RAISERROR(N'@runs has to be between 1 and 20.', 11, 1) WITH NOWAIT;
    RETURN;
END;

/*
NULL is the same as off.
*/
SET @check_order = ISNULL(@check_order, 0);

/*
NULL is the same as the default, which is on.
*/
SET @check_waits = ISNULL(@check_waits, 1);

/*
Two rows with the lowest variant_id would both run as the
original and double its results, so every variant_id has to be
there, and different from the others (#970).
*/
IF EXISTS
(
    SELECT
        1/0
    FROM #variants AS v
    WHERE v.variant_id IS NULL
)
BEGIN
    RAISERROR(N'Every row in #variants needs a variant_id, and at least one is NULL.', 11, 1) WITH NOWAIT;
    RETURN;
END;

/*
The column can have another type than integer. A value that changes when it
is converted would run as another variant, so it is refused. An empty string
or a sign converts to 0, so there has to be a digit too (#1180).
*/
IF EXISTS
(
    SELECT
        1/0
    FROM #variants AS v
    WHERE 1 =
        CASE
            WHEN TRY_CONVERT(integer, v.variant_id) IS NULL
            THEN 1
            WHEN TRY_CONVERT(integer, v.variant_id) <> v.variant_id
            THEN 1
            WHEN CONVERT(nvarchar(4000), v.variant_id) NOT LIKE N'%[0-9]%'
            THEN 1
            ELSE 0
        END
)
BEGIN
    RAISERROR(N'Every variant_id in #variants has to be an integer, and at least one is not, or is too big for one.', 11, 1) WITH NOWAIT;
    RETURN;
END;

IF EXISTS
(
    SELECT
        1/0
    FROM #variants AS v
    GROUP BY
        TRY_CONVERT(integer, v.variant_id)
    HAVING
        COUNT_BIG(*) > 1
)
BEGIN
    RAISERROR(N'variant_id has to be different in every row of #variants. The lowest one is the original, and two rows with it would both run as the original.', 11, 1) WITH NOWAIT;
    RETURN;
END;

SELECT TOP (1)
    @original_id = TRY_CONVERT(integer, v.variant_id),
    @original_sql = v.variant_sql
FROM #variants AS v
ORDER BY
    TRY_CONVERT(integer, v.variant_id);

IF @original_sql IS NULL
BEGIN
    RAISERROR(N'#variants is empty, or the original has no SQL in it.', 11, 1) WITH NOWAIT;
    RETURN;
END;

/*
Dynamic SQL runs at the compatibility level of the database that holds the
procedure, so from master a variant would get master's level. USE puts it
at the level of the calling database. Azure SQL Database has no USE, and
the procedure is in the calling database there.
*/
DECLARE
    @use_sql nvarchar(max) =
        CASE
            WHEN CONVERT(integer, SERVERPROPERTY('EngineEdition')) = 5
            THEN N''
            ELSE N'USE ' + QUOTENAME(DB_NAME()) + N';'
        END,
    @use_error nvarchar(4000) = NULL,
    @run_sql nvarchar(max) = N'',
    @describe_sql nvarchar(max) = N'';

/*
A session with an application role can't run USE, not even for the database
it is in. There the variants run without it.
*/
BEGIN TRY
    EXECUTE sys.sp_executesql
        @use_sql;
END TRY
BEGIN CATCH
    SELECT
        @use_sql = N'',
        @use_error = ERROR_MESSAGE();

    RAISERROR(N'The variants run at the compatibility level of the database I am installed in, because this session can''t run USE: %s', 0, 1, @use_error) WITH NOWAIT;
END CATCH;

/*
Parameters. #parameters lists what the variants use, and #parameter_sets the
values to test them with. Everything is checked here, before anything runs.
*/
DECLARE
    @has_parameters bit =
        CASE
            WHEN OBJECT_ID(N'tempdb..#parameters') IS NULL
            THEN 0
            ELSE 1
        END,
    @parameter_declaration nvarchar(max) = N'',
    @describe_parameters nvarchar(max) = N'NULL',
    @parameter_count integer = 0,
    @parameter_ordinal integer = 0,
    @parameter_name sysname = NULL,
    @parameter_type nvarchar(256) = NULL,
    @parameter_base_type nvarchar(256) = NULL,
    @parameter_value nvarchar(max) = NULL,
    @parameter_error nvarchar(1500) = NULL,
    @parameter_fits bit = 1,
    @parameter_set nvarchar(max) = N'',
    @parameter_variables nvarchar(max) = N'',
    @parameter_arguments nvarchar(max) = N'',
    @value_start nvarchar(300) = NULL,
    @value_end nvarchar(10) = NULL,
    @value_sql nvarchar(max) = N'',
    @supplied_id integer = NULL,
    @set_id integer = 0,
    @set_count integer = 0,
    @original_failed bit = 0;

/*
value_start and value_end go around the text of a value, and make an
expression of the parameter's type
*/
CREATE TABLE
    #cqv_parameters
(
    parameter_ordinal integer NOT NULL,
    parameter_name sysname NULL,
    data_type nvarchar(256) NULL,
    find_values_in nvarchar(1000) NULL,
    base_type nvarchar(256) NULL,
    value_start nvarchar(300) NULL,
    value_end nvarchar(10) NULL
);

CREATE TABLE
    #cqv_supplied
(
    set_id integer NULL,
    parameter_name sysname NULL,
    parameter_value nvarchar(max) NULL
);

/*
The sets that run, numbered 1, 2, 3, and a value in each for every parameter.
Dates are style 121 text, binary is style 1, float and real are style 3.
*/
CREATE TABLE
    #cqv_sets
(
    set_id integer NOT NULL PRIMARY KEY,
    set_name nvarchar(400) NOT NULL
);

CREATE TABLE
    #cqv_set_values
(
    set_id integer NOT NULL,
    parameter_name sysname NOT NULL,
    parameter_value nvarchar(max) NULL
);

CREATE TABLE
    #cqv_set_labels
(
    set_id integer NOT NULL,
    parameter_set nvarchar(max) NOT NULL
);

IF @has_parameters = 0
BEGIN
    INSERT INTO
        #cqv_sets
    WITH
        (TABLOCK)
    (
        set_id,
        set_name
    )
    VALUES
    (
        1,
        N''
    );
END;
ELSE
BEGIN
    IF
    (
        SELECT
            COUNT_BIG(*)
        FROM tempdb.sys.columns AS c
        WHERE c.object_id = OBJECT_ID(N'tempdb..#parameters')
        AND   c.name IN (N'parameter_name', N'data_type')
    ) <> 2
    BEGIN
        RAISERROR(N'#parameters needs the columns parameter_name sysname and data_type nvarchar(256). find_values_in nvarchar(1000) is optional.', 11, 1) WITH NOWAIT;
        RETURN;
    END;

    /*
    find_values_in can be left out, so this has to be dynamic
    */
    SET @sql = N'
SELECT
    parameter_ordinal =
        ROW_NUMBER() OVER
        (
            ORDER BY
                p.parameter_name
        ),
    p.parameter_name,
    p.data_type,
    find_values_in = ' +
        CASE
            WHEN EXISTS
            (
                SELECT
                    1/0
                FROM tempdb.sys.columns AS c
                WHERE c.object_id = OBJECT_ID(N'tempdb..#parameters')
                AND   c.name = N'find_values_in'
            )
            THEN N'p.find_values_in'
            ELSE N'NULL'
        END + N'
FROM #parameters AS p;';

    INSERT INTO
        #cqv_parameters
    WITH
        (TABLOCK)
    (
        parameter_ordinal,
        parameter_name,
        data_type,
        find_values_in
    )
    EXECUTE sys.sp_executesql
        @sql;

    SELECT
        @parameter_count = COUNT_BIG(*)
    FROM #cqv_parameters AS p;

    IF @parameter_count = 0
    BEGIN
        RAISERROR(N'#parameters is empty. Add a row for each parameter that the variants use, or drop the table.', 11, 1) WITH NOWAIT;
        RETURN;
    END;

    IF EXISTS
    (
        SELECT
            1/0
        FROM #cqv_parameters AS p
        WHERE p.parameter_name IS NULL
        OR    p.data_type IS NULL
    )
    BEGIN
        RAISERROR(N'Every row in #parameters needs a parameter_name and a data_type, and at least one is NULL.', 11, 1) WITH NOWAIT;
        RETURN;
    END;

    /*
    Only a plain name gets into the declaration
    */
    SELECT TOP (1)
        @parameter_name = p.parameter_name
    FROM #cqv_parameters AS p
    WHERE p.parameter_name NOT LIKE N'@_%'
    OR    p.parameter_name LIKE N'@@%'
    OR    p.parameter_name LIKE N'%]%'
    OR    p.parameter_name COLLATE Latin1_General_100_BIN2 LIKE
              N'%[- ,;:()=''"/*+.[' + NCHAR(9) + NCHAR(10) + NCHAR(13) + NCHAR(160) + N']%'
    ORDER BY
        p.parameter_ordinal;

    IF @parameter_name IS NOT NULL
    BEGIN
        RAISERROR(N'%s in #parameters is not a parameter name. It has to start with one @, like @owner.', 11, 1, @parameter_name) WITH NOWAIT;
        RETURN;
    END;

    SELECT TOP (1)
        @parameter_name = p.parameter_name
    FROM #cqv_parameters AS p
    GROUP BY
        p.parameter_name
    HAVING
        COUNT_BIG(*) > 1;

    IF @parameter_name IS NOT NULL
    BEGIN
        RAISERROR(N'%s is in #parameters more than once.', 11, 1, @parameter_name) WITH NOWAIT;
        RETURN;
    END;

    /*
    Types. SQL Server describes a variable of the type, in the calling database,
    which also gives the type behind an alias type.
    */
    WHILE @parameter_ordinal < @parameter_count
    BEGIN
        SET @parameter_ordinal += 1;

        SELECT
            @parameter_name = p.parameter_name,
            @parameter_type = p.data_type,
            @parameter_base_type = NULL,
            @parameter_error = NULL
        FROM #cqv_parameters AS p
        WHERE p.parameter_ordinal = @parameter_ordinal;

        IF @parameter_type LIKE N'%[-=;@''"/*]%'
        BEGIN
            SET @parameter_error = N'It has to be the name of a type and nothing else.';
        END;
        ELSE
        BEGIN
            SELECT
                @sql = @use_sql + N'
SELECT TOP (1)
    @base_type = d.system_type_name,
    @error = LEFT(d.error_message, 1500)
FROM sys.dm_exec_describe_first_result_set(@declare_sql, NULL, 0) AS d;',
                @value_sql = N'DECLARE ' + @parameter_name + N' ' + @parameter_type + N'; SELECT c = ' + @parameter_name + N';';

            EXECUTE sys.sp_executesql
                @sql,
                N'@declare_sql nvarchar(max), @base_type nvarchar(256) OUTPUT, @error nvarchar(1500) OUTPUT',
                @value_sql,
                @parameter_base_type OUTPUT,
                @parameter_error OUTPUT;
        END;

        IF @parameter_error IS NOT NULL
        BEGIN
            RAISERROR(N'Can''t use the data type %s of %s. Table types, OUTPUT and cursor parameters are not supported. %s', 11, 1, @parameter_type, @parameter_name, @parameter_error) WITH NOWAIT;
            RETURN;
        END;

        /*
        A CLR type has no name here, and takes its text without CONVERT
        */
        UPDATE
            p
        SET
            p.base_type = @parameter_base_type,
            p.value_start =
                CASE
                    WHEN @parameter_base_type IS NULL
                    THEN N'N'''
                    WHEN @parameter_base_type = N'timestamp'
                    THEN N'CONVERT(binary(8), N'''
                    ELSE N'CONVERT(' + @parameter_base_type + N', N'''
                END,
            p.value_end =
                CASE
                    WHEN @parameter_base_type IS NULL
                    THEN N''''
                    WHEN @parameter_base_type LIKE N'%date%'
                    OR   @parameter_base_type LIKE N'time(%'
                    THEN N''', 121)'
                    WHEN @parameter_base_type LIKE N'%binary%'
                    OR   @parameter_base_type = N'timestamp'
                    THEN N''', 1)'
                    ELSE N''')'
                END
        FROM #cqv_parameters AS p
        WHERE p.parameter_ordinal = @parameter_ordinal;

        SET @parameter_declaration +=
            CASE
                WHEN @parameter_ordinal > 1
                THEN N', '
                ELSE N''
            END +
            @parameter_name +
            N' ' +
            @parameter_type;
    END;

    SET @describe_parameters = N'N''' + @parameter_declaration + N'''';

    /*
    The caller's sets
    */
    IF OBJECT_ID(N'tempdb..#parameter_sets') IS NOT NULL
    BEGIN
        IF
        (
            SELECT
                COUNT_BIG(*)
            FROM tempdb.sys.columns AS c
            WHERE c.object_id = OBJECT_ID(N'tempdb..#parameter_sets')
            AND   c.name IN (N'set_id', N'parameter_name', N'parameter_value')
        ) <> 3
        BEGIN
            RAISERROR(N'#parameter_sets needs the columns set_id integer, parameter_name sysname, and parameter_value nvarchar(max).', 11, 1) WITH NOWAIT;
            RETURN;
        END;

        /*
        Dynamic, so that a table without these columns gets the message above
        */
        INSERT INTO
            #cqv_supplied
        WITH
            (TABLOCK)
        (
            set_id,
            parameter_name,
            parameter_value
        )
        EXECUTE sys.sp_executesql
            N'
SELECT
    TRY_CONVERT(integer, ps.set_id),
    ps.parameter_name,
    ps.parameter_value
FROM #parameter_sets AS ps;';

        IF EXISTS
        (
            SELECT
                1/0
            FROM #cqv_supplied AS cs
            WHERE cs.set_id IS NULL
            OR    cs.parameter_name IS NULL
        )
        BEGIN
            RAISERROR(N'Every row in #parameter_sets needs a set_id that is an integer, and a parameter_name.', 11, 1) WITH NOWAIT;
            RETURN;
        END;

        SELECT
            @parameter_name = NULL,
            @supplied_id = NULL;

        SELECT TOP (1)
            @supplied_id = cs.set_id,
            @parameter_name = cs.parameter_name
        FROM #cqv_supplied AS cs
        WHERE NOT EXISTS
        (
            SELECT
                1/0
            FROM #cqv_parameters AS p
            WHERE p.parameter_name = cs.parameter_name
        )
        ORDER BY
            cs.set_id,
            cs.parameter_name;

        IF @supplied_id IS NOT NULL
        BEGIN
            RAISERROR(N'Set %i in #parameter_sets has a value for %s, which is not in #parameters.', 11, 1, @supplied_id, @parameter_name) WITH NOWAIT;
            RETURN;
        END;

        SELECT TOP (1)
            @supplied_id = cs.set_id,
            @parameter_name = cs.parameter_name
        FROM #cqv_supplied AS cs
        GROUP BY
            cs.set_id,
            cs.parameter_name
        HAVING
            COUNT_BIG(*) > 1
        ORDER BY
            cs.set_id,
            cs.parameter_name;

        IF @supplied_id IS NOT NULL
        BEGIN
            RAISERROR(N'Set %i in #parameter_sets has more than one value for %s.', 11, 1, @supplied_id, @parameter_name) WITH NOWAIT;
            RETURN;
        END;

        SELECT TOP (1)
            @supplied_id = s.set_id,
            @parameter_name = p.parameter_name
        FROM
        (
            SELECT DISTINCT
                cs.set_id
            FROM #cqv_supplied AS cs
        ) AS s
        CROSS JOIN #cqv_parameters AS p
        WHERE NOT EXISTS
        (
            SELECT
                1/0
            FROM #cqv_supplied AS cs
            WHERE cs.set_id = s.set_id
            AND   cs.parameter_name = p.parameter_name
        )
        ORDER BY
            s.set_id,
            p.parameter_ordinal;

        IF @supplied_id IS NOT NULL
        BEGIN
            RAISERROR(N'Set %i in #parameter_sets has no value for %s. Add a row for it; its value can be NULL.', 11, 1, @supplied_id, @parameter_name) WITH NOWAIT;
            RETURN;
        END;

        /*
        Values. A number or a date from an empty string would be 0 or 1900, and
        text or binary that is too long would be cut, so both are refused.
        */
        SET @variant_cursor =
            CURSOR
            LOCAL
            STATIC
            READ_ONLY
            FORWARD_ONLY
        FOR
        SELECT
            cs.set_id,
            p.parameter_name,
            p.data_type,
            p.base_type,
            p.value_start,
            p.value_end,
            cs.parameter_value
        FROM #cqv_supplied AS cs
        JOIN #cqv_parameters AS p
          ON p.parameter_name = cs.parameter_name
        WHERE cs.parameter_value IS NOT NULL
        ORDER BY
            cs.set_id,
            p.parameter_ordinal;

        OPEN @variant_cursor;

        WHILE 1 = 1
        BEGIN
            FETCH NEXT
            FROM @variant_cursor
            INTO
                @supplied_id,
                @parameter_name,
                @parameter_type,
                @parameter_base_type,
                @value_start,
                @value_end,
                @parameter_value;

            IF @@FETCH_STATUS <> 0
            BEGIN
                BREAK;
            END;

            SELECT
                @parameter_fits = 1,
                @parameter_error = NULL;

            IF  @parameter_value = N''
            AND @parameter_base_type NOT LIKE N'%char%'
            AND @parameter_base_type NOT IN (N'xml', N'sql_variant')
            BEGIN
                SET @parameter_error = N'It is an empty string.';
            END;
            ELSE
            BEGIN
                SET @sql = @use_sql + N'
DECLARE
    @converted ' + @parameter_type + N' = ' + @value_start + REPLACE(@parameter_value, N'''', N'''''') + @value_end + N';' +
                    CASE
                        WHEN @parameter_base_type LIKE N'%char(%'
                        AND  @parameter_base_type NOT LIKE N'%(max)'
                        THEN N'
IF CONVERT(nvarchar(max), @converted) COLLATE Latin1_General_100_BIN2 <> @value
BEGIN
    SET @fits = 0;
END;'
                        WHEN @parameter_base_type LIKE N'%binary(%'
                        THEN N'
IF CONVERT(varbinary(max), @converted) <> CONVERT(varbinary(max), @value, 1)
BEGIN
    SET @fits = 0;
END;'
                        ELSE N''
                    END;

                BEGIN TRY
                    EXECUTE sys.sp_executesql
                        @sql,
                        N'@value nvarchar(max), @fits bit OUTPUT',
                        @parameter_value,
                        @parameter_fits OUTPUT;

                    IF @parameter_fits = 0
                    BEGIN
                        SET @parameter_error = N'It does not fit, or has characters that the type does not have.';
                    END;
                END TRY
                BEGIN CATCH
                    SET @parameter_error = LEFT(ERROR_MESSAGE(), 1500);
                END CATCH;
            END;

            IF @parameter_error IS NOT NULL
            BEGIN
                RAISERROR(N'The value of %s in set %i of #parameter_sets does not convert to %s. %s', 11, 1, @parameter_name, @supplied_id, @parameter_type, @parameter_error) WITH NOWAIT;
                RETURN;
            END;
        END;

        INSERT INTO
            #cqv_sets
        WITH
            (TABLOCK)
        (
            set_id,
            set_name
        )
        SELECT
            set_id =
                ROW_NUMBER() OVER
                (
                    ORDER BY
                        cs.set_id
                ),
            set_name = N'supplied ' + CONVERT(nvarchar(11), cs.set_id)
        FROM #cqv_supplied AS cs
        GROUP BY
            cs.set_id;

        INSERT INTO
            #cqv_set_values
        WITH
            (TABLOCK)
        (
            set_id,
            parameter_name,
            parameter_value
        )
        SELECT
            set_id =
                DENSE_RANK() OVER
                (
                    ORDER BY
                        cs.set_id
                ),
            p.parameter_name,
            cs.parameter_value
        FROM #cqv_supplied AS cs
        JOIN #cqv_parameters AS p
          ON p.parameter_name = cs.parameter_name;
    END;
END;

SET @run_sql = @use_sql + N'
EXECUTE sys.sp_executesql
    @variant_sql;';

SET @describe_sql = @use_sql + N'
TRUNCATE TABLE #cqv_described;

INSERT INTO
    #cqv_described
WITH
    (TABLOCK)
(
    column_ordinal,
    is_hidden,
    column_name,
    system_type_name,
    collation_name,
    error_message
)
SELECT
    d.column_ordinal,
    d.is_hidden,
    d.name,
    d.system_type_name,
    d.collation_name,
    d.error_message
FROM sys.dm_exec_describe_first_result_set(@variant_sql, ' + @describe_parameters + N', 0) AS d;';

CREATE TABLE
    #cqv_described
(
    column_ordinal integer NULL,
    is_hidden bit NULL,
    column_name sysname NULL,
    system_type_name nvarchar(256) NULL,
    collation_name sysname NULL,
    error_message nvarchar(4000) NULL
);

/*
A list in @result_columns is only needed when the original can't be described.
When it can, its own types are the right ones: the original's rows are converted
to the listed types without a message, so a narrower one hides differences.
The list is still checked first, by building a table from it. A list that can't
build one, or has a NOT NULL column, is left alone and reported further down.
*/
DECLARE
    @list_passed bit =
        CASE
            WHEN @result_columns IS NULL
            THEN 0
            ELSE 1
        END,
    @list_usable bit = 0,
    @list_note nvarchar(4000) = NULL,
    @list_differences nvarchar(max) = NULL,
    @described_columns nvarchar(max) = NULL;

CREATE TABLE
    #cqv_listed_shape
(
    harness_placeholder bit NULL
);

CREATE TABLE
    #cqv_described_shape
(
    harness_placeholder bit NULL
);

CREATE TABLE
    #cqv_listed_types
(
    column_ordinal integer NOT NULL,
    column_name sysname NULL,
    system_type_name nvarchar(256) NULL,
    collation_name sysname NULL,
    is_json_or_vector bit NOT NULL
);

CREATE TABLE
    #cqv_described_types
(
    column_ordinal integer NOT NULL,
    system_type_name nvarchar(256) NULL,
    collation_name sysname NULL,
    error_message nvarchar(4000) NULL
);

IF @list_passed = 1
BEGIN
    BEGIN TRY
        SET @sql = N'
ALTER TABLE #cqv_listed_shape ADD ' + @result_columns + N';
ALTER TABLE #cqv_listed_shape DROP COLUMN harness_placeholder;';

        EXECUTE sys.sp_executesql
            @sql;

        /*
        A rowversion column (189) is NOT NULL unless the list says otherwise
        */
        IF NOT EXISTS
        (
            SELECT
                1/0
            FROM tempdb.sys.columns AS c
            WHERE c.object_id = OBJECT_ID(N'tempdb..#cqv_listed_shape')
            AND   c.is_nullable = 0
            AND   c.system_type_id <> 189
        )
        BEGIN
            SET @list_usable = 1;
        END;
    END TRY
    BEGIN CATCH
        SET @list_usable = 0;
    END CATCH;
END;

IF @list_usable = 1
BEGIN
    EXECUTE sys.sp_executesql
        @describe_sql,
        N'@variant_sql nvarchar(max)',
        @original_sql;

    INSERT INTO
        #cqv_described_types
    WITH
        (TABLOCK)
    (
        column_ordinal,
        system_type_name,
        collation_name,
        error_message
    )
    SELECT
        d.column_ordinal,
        system_type_name =
            CASE
                WHEN d.system_type_name = N'text'
                THEN N'varchar(max)'
                WHEN d.system_type_name = N'ntext'
                THEN N'nvarchar(max)'
                WHEN d.system_type_name = N'image'
                THEN N'varbinary(max)'
                WHEN d.system_type_name = N'timestamp'
                THEN N'binary(8)'
                WHEN d.system_type_name LIKE N'numeric(%'
                THEN STUFF(d.system_type_name, 1, 7, N'decimal')
                ELSE d.system_type_name
            END,
        d.collation_name,
        d.error_message
    FROM #cqv_described AS d
    WHERE d.is_hidden = 0
    OR    d.error_message IS NOT NULL;

    IF NOT EXISTS
    (
        SELECT
            1/0
        FROM #cqv_described_types AS dt
    )
    OR EXISTS
    (
        SELECT
            1/0
        FROM #cqv_described_types AS dt
        WHERE dt.error_message IS NOT NULL
        OR    dt.system_type_name IS NULL
    )
    BEGIN
        SET @list_note = N'the original could not be described, so its types are the ones in @result_columns, and they were not checked';
    END;
    ELSE
    BEGIN
        INSERT INTO
            #cqv_listed_types
        WITH
            (TABLOCK)
        (
            column_ordinal,
            column_name,
            system_type_name,
            collation_name,
            is_json_or_vector
        )
        SELECT
            d.column_ordinal,
            d.name,
            system_type_name =
                CASE
                    WHEN d.system_type_name LIKE N'numeric(%'
                    THEN STUFF(d.system_type_name, 1, 7, N'decimal')
                    ELSE d.system_type_name
                END,
            d.collation_name,
            is_json_or_vector = 0
        FROM sys.dm_exec_describe_first_result_set(N'SELECT * FROM #cqv_listed_shape', NULL, 0) AS d
        WHERE d.is_hidden = 0;

        /*
        json (244) and vector (user_type_id 255) can be described as nvarchar(max)
        or varchar(max), so their names come from the table itself. The vector
        columns of sys.columns exist from SQL Server 2025, like the type.
        */
        UPDATE
            lt
        SET
            lt.is_json_or_vector = 1,
            lt.system_type_name =
                CASE
                    WHEN c.system_type_id = 244
                    THEN N'json'
                    ELSE lt.system_type_name
                END
        FROM #cqv_listed_types AS lt
        JOIN tempdb.sys.columns AS c
          ON c.name = lt.column_name COLLATE Latin1_General_100_BIN2
        WHERE c.object_id = OBJECT_ID(N'tempdb..#cqv_listed_shape')
        AND
        (
             c.system_type_id = 244
          OR c.user_type_id = 255
        );

        IF EXISTS
        (
            SELECT
                1/0
            FROM tempdb.sys.columns AS c
            WHERE c.object_id = OBJECT_ID(N'tempdb..#cqv_listed_shape')
            AND   c.user_type_id = 255
        )
        BEGIN
            EXECUTE sys.sp_executesql
                N'
UPDATE
    lt
SET
    lt.system_type_name =
        N''vector('' +
        CONVERT(nvarchar(10), c.vector_dimensions) +
        CASE
            WHEN c.vector_base_type_desc = N''float32''
            THEN N''''
            ELSE N'', '' + c.vector_base_type_desc
        END +
        N'')''
FROM #cqv_listed_types AS lt
JOIN tempdb.sys.columns AS c
  ON c.name = lt.column_name COLLATE Latin1_General_100_BIN2
WHERE c.object_id = OBJECT_ID(N''tempdb..#cqv_listed_shape'')
AND   c.user_type_id = 255;';
        END;

        /*
        A json or vector column in the list stays when the original's column is
        described as the string type that such a column can be described as.
        */
        UPDATE
            dt
        SET
            dt.system_type_name = lt.system_type_name,
            dt.collation_name = NULL
        FROM #cqv_described_types AS dt
        JOIN #cqv_listed_types AS lt
          ON lt.column_ordinal = dt.column_ordinal
        WHERE lt.is_json_or_vector = 1
        AND   dt.system_type_name IN (N'nvarchar(max)', N'varchar(max)');

        SELECT
            @list_differences =
                STUFF
                (
                    (
                        SELECT
                            N'; ' +
                            ISNULL(lt.column_name, N'c' + CONVERT(nvarchar(10), dt.column_ordinal)) +
                            N': ' +
                            CASE
                                WHEN lt.column_ordinal IS NULL
                                THEN N'not in the list, ' + dt.system_type_name + N' in the original'
                                WHEN dt.column_ordinal IS NULL
                                THEN lt.system_type_name + N' in the list, not in the original'
                                WHEN lt.system_type_name = dt.system_type_name
                                THEN lt.system_type_name + N' in both, but code page ' +
                                     CONVERT(nvarchar(10), COLLATIONPROPERTY(lt.collation_name, N'CodePage')) +
                                     N' in the list, ' +
                                     CONVERT(nvarchar(10), COLLATIONPROPERTY(dt.collation_name, N'CodePage')) +
                                     N' in the original'
                                ELSE lt.system_type_name + N' in the list, ' + dt.system_type_name + N' in the original'
                            END
                        FROM #cqv_listed_types AS lt
                        FULL JOIN #cqv_described_types AS dt
                          ON dt.column_ordinal = lt.column_ordinal
                        WHERE lt.column_ordinal IS NULL
                        OR    dt.column_ordinal IS NULL
                        OR    lt.system_type_name <> dt.system_type_name
                        OR
                        (
                            (
                                lt.system_type_name LIKE N'char(%'
                                OR  lt.system_type_name LIKE N'varchar(%'
                            )
                            AND COLLATIONPROPERTY(lt.collation_name, N'CodePage') <> COLLATIONPROPERTY(dt.collation_name, N'CodePage')
                        )
                        ORDER BY
                            ISNULL(lt.column_ordinal, dt.column_ordinal)
                        FOR
                            XML
                            PATH(N''),
                            TYPE
                    ).value('(./text())[1]', 'nvarchar(max)'),
                    1,
                    2,
                    N''
                );
    END;
END;

IF @list_differences IS NOT NULL
BEGIN
    SELECT
        @described_columns =
            STUFF
            (
                (
                    SELECT
                        N', ' +
                        QUOTENAME(N'c' + CONVERT(nvarchar(10), dt.column_ordinal)) +
                        N' ' +
                        dt.system_type_name +
                        ISNULL(N' COLLATE ' + dt.collation_name, N'') +
                        N' NULL'
                    FROM #cqv_described_types AS dt
                    ORDER BY
                        dt.column_ordinal
                    FOR
                        XML
                        PATH(N''),
                        TYPE
                ).value('(./text())[1]', 'nvarchar(max)'),
                1,
                2,
                N''
            );

    /*
    The original's types may not fit in a table (wide char columns), where
    the listed ones do. Then the list stays, and the results say so.
    */
    BEGIN TRY
        SET @sql = N'
ALTER TABLE #cqv_described_shape ADD ' + @described_columns + N';';

        EXECUTE sys.sp_executesql
            @sql;

        SELECT
            @result_columns = @described_columns,
            @list_differences = LEFT(@list_differences, 1500);

        RAISERROR(N'@result_columns does not list the types that the original returns, so the original''s own types are used instead. %s', 0, 1, @list_differences) WITH NOWAIT;
    END TRY
    BEGIN CATCH
        SET @list_note = N'the original''s own types do not fit in a table, so the ones in @result_columns are used, and they differ from what the original returns';
    END CATCH;
END;

/*
Work out the shape of the results from the original.
Columns get positional names (c1, c2, ...) because
the comparison is positional anyway, and because
the same alias on two columns is easy to do by accident.
*/
IF @result_columns IS NULL
BEGIN
    EXECUTE sys.sp_executesql
        @describe_sql,
        N'@variant_sql nvarchar(max)',
        @original_sql;

    SELECT TOP (1)
        @describe_error = d.error_message
    FROM #cqv_described AS d
    WHERE d.error_message IS NOT NULL;

    IF @describe_error IS NOT NULL
    BEGIN
        RAISERROR(N'Couldn''t work out the result shape of the original: %s Pass the columns in @result_columns instead.', 11, 1, @describe_error) WITH NOWAIT;
        RETURN;
    END;

    SELECT
        @result_columns =
            STUFF
            (
                (
                    SELECT
                        N', ' +
                        QUOTENAME(N'c' + CONVERT(nvarchar(10), d.column_ordinal)) +
                        N' ' +
                        CASE
                            WHEN d.system_type_name = N'text'
                            THEN N'varchar(max)'
                            WHEN d.system_type_name = N'ntext'
                            THEN N'nvarchar(max)'
                            WHEN d.system_type_name = N'image'
                            THEN N'varbinary(max)'
                            WHEN d.system_type_name = N'timestamp'
                            THEN N'binary(8)'
                            ELSE d.system_type_name
                        END +
                        /*
                        The capture column keeps the column's own collation. Without it
                        the column takes tempdb's, and characters outside tempdb's code
                        page turn into something else on the way in (#970).
                        */
                        ISNULL(N' COLLATE ' + d.collation_name, N'') +
                        N' NULL'
                    FROM #cqv_described AS d
                    WHERE d.is_hidden = 0
                    ORDER BY
                        d.column_ordinal
                    FOR
                        XML
                        PATH(N''),
                        TYPE
                ).value('(./text())[1]', 'nvarchar(max)'),
                1,
                2,
                N''
            );
END;

IF @result_columns IS NULL
BEGIN
    RAISERROR(N'The original returns no columns. Pass the columns in @result_columns instead.', 11, 1) WITH NOWAIT;
    RETURN;
END;

/*
PRINT stops at 4,000 characters, so @debug prints in pieces. A piece ends at
the last line break in it, or after the last comma if one line is longer (#1180).
*/
DECLARE
    @print_text nvarchar(max) = N'Result columns: ' + @result_columns,
    @print_sql nvarchar(max) = N'
DECLARE
    @piece nvarchar(4000) = N'''',
    @cut integer = 0;

WHILE DATALENGTH(@text) > 8000
BEGIN
    SELECT
        @piece = SUBSTRING(@text, 1, 4000);

    SELECT
        @cut =
            COALESCE
            (
                NULLIF(CHARINDEX(NCHAR(10), REVERSE(@piece)), 0),
                NULLIF(CHARINDEX(N'' ,'', REVERSE(@piece)), 0),
                0
            );

    /*
    The line break or the space at the cut is not printed: PRINT ends the line
    */
    PRINT SUBSTRING(@piece, 1, 4000 - @cut);

    SELECT
        @text = SUBSTRING(@text, 4001 - @cut + SIGN(@cut), DATALENGTH(@text));
END;

PRINT @text;';

IF @debug = 1
BEGIN
    EXECUTE sys.sp_executesql
        @print_sql,
        N'@text nvarchar(max)',
        @print_text;
END;

/*
Three tables with that shape: one for the original's
results, one that every other variant takes turns in,
and (further down) the results table you read.
Dynamic SQL can alter a temp table created out here,
which is the whole trick. The names start with cqv_
so they can't collide with temp tables in your queries.
*/
CREATE TABLE
    #cqv_original_results
(
    harness_placeholder bit NULL
);

CREATE TABLE
    #cqv_variant_results
(
    harness_placeholder bit NULL
);

SET @sql = N'
ALTER TABLE #cqv_original_results ADD ' + @result_columns + N';
ALTER TABLE #cqv_original_results DROP COLUMN harness_placeholder;
ALTER TABLE #cqv_variant_results ADD ' + @result_columns + N';
ALTER TABLE #cqv_variant_results DROP COLUMN harness_placeholder;';

/*
With @check_order on, each capture table also numbers its rows as they
arrive. It is the last column, named cqv_arrival, and every read of the
capture tables' columns below leaves it out, so it is never compared as
data, inserted into, or checked for NULL. An INSERT ... EXECUTE with no
column list skips an identity column, so the inserts need no change.
*/
IF @check_order = 1
BEGIN
    SET @sql +=
        N'
ALTER TABLE #cqv_original_results ADD cqv_arrival bigint IDENTITY(1, 1) NOT NULL;
ALTER TABLE #cqv_variant_results ADD cqv_arrival bigint IDENTITY(1, 1) NOT NULL;';
END;

IF @debug = 1
BEGIN
    EXECUTE sys.sp_executesql
        @print_sql,
        N'@text nvarchar(max)',
        @sql;
END;

/*
A row that is too wide (Msg 1701) ends the batch unless it is caught, and
then the message below is never printed.
*/
BEGIN TRY
    EXECUTE sys.sp_executesql
        @sql;
END TRY
BEGIN CATCH
    DECLARE
        @build_error nvarchar(2000) = ERROR_MESSAGE();

    RAISERROR(N'%s', 0, 1, @build_error) WITH NOWAIT;
END CATCH;

/*
If the ALTER failed (a typo in a type, an empty list), the tables still hold
only the placeholder bit column. Carrying on would capture a one-column result
into that bit column, and every non-zero number would compare as 1.
*/
IF COL_LENGTH(N'tempdb..#cqv_original_results', N'harness_placeholder') IS NOT NULL
OR COL_LENGTH(N'tempdb..#cqv_variant_results', N'harness_placeholder') IS NOT NULL
BEGIN
    IF @list_passed = 1
    BEGIN
        RAISERROR(N'Couldn''t build the capture tables from the result columns. Check @result_columns: it has to be a column list for a table definition, e.g. N''user_id integer NULL, display_name nvarchar(40) NULL''.', 11, 1) WITH NOWAIT;
    END;
    ELSE
    BEGIN
        RAISERROR(N'Couldn''t build the capture tables: the original''s rows are too wide, or have too many columns, for a table. A table holds up to 1,023 of the original''s columns, and about 8,060 bytes in a row. Return fewer or narrower columns.', 11, 1) WITH NOWAIT;
    END;

    RETURN;
END;

/*
The comparison can't use text, ntext or image, and nothing can be inserted
into a rowversion column. A described original has these mapped already.
*/
DECLARE
    @unusable_column sysname = NULL,
    @unusable_type sysname = NULL,
    @usable_type sysname = NULL;

SELECT TOP (1)
    @unusable_column = c.name,
    @unusable_type =
        CASE c.system_type_id
            WHEN 35 THEN N'text'
            WHEN 99 THEN N'ntext'
            WHEN 34 THEN N'image'
            ELSE N'rowversion'
        END,
    @usable_type =
        CASE c.system_type_id
            WHEN 35 THEN N'varchar(max)'
            WHEN 99 THEN N'nvarchar(max)'
            WHEN 34 THEN N'varbinary(max)'
            ELSE N'binary(8)'
        END
FROM tempdb.sys.columns AS c
WHERE c.object_id = OBJECT_ID(N'tempdb..#cqv_original_results')
AND   c.system_type_id IN (34, 35, 99, 189)
ORDER BY
    c.column_id;

IF @unusable_column IS NOT NULL
BEGIN
    RAISERROR(N'Column %s in @result_columns is %s, which can''t be captured and compared. Use %s for it instead.', 11, 1, @unusable_column, @unusable_type, @usable_type) WITH NOWAIT;
    RETURN;
END;

/*
The control sets a value to NULL, so a NOT NULL capture column would make
it fail and every run would come back untrusted.
*/
SELECT TOP (1)
    @not_null_column = c.name
FROM tempdb.sys.columns AS c
WHERE c.object_id = OBJECT_ID(N'tempdb..#cqv_original_results')
AND   c.is_nullable = 0
AND   c.name <> N'cqv_arrival'
ORDER BY
    c.column_id;

IF @not_null_column IS NOT NULL
BEGIN
    RAISERROR(N'Column %s in @result_columns is NOT NULL. Every column has to allow NULL, because the check on the comparison sets a value to NULL.', 11, 1, @not_null_column) WITH NOWAIT;
    RETURN;
END;

/*
The types of the original's columns, in the format the
describe function uses for a variant's, so the two compare
exactly. They come from #cqv_original_results whether the
original's columns were described or came from @result_columns,
and the describe function can read a temp table that
the procedure created (#970).
*/
CREATE TABLE
    #cqv_original_types
(
    column_ordinal integer NOT NULL,
    system_type_name nvarchar(256) NULL,
    collation_name sysname NULL,
    error_message nvarchar(4000) NULL
);

CREATE TABLE
    #cqv_variant_types
(
    column_ordinal integer NOT NULL,
    system_type_name nvarchar(256) NULL,
    collation_name sysname NULL,
    error_message nvarchar(4000) NULL
);

INSERT INTO
    #cqv_original_types
WITH
    (TABLOCK)
(
    column_ordinal,
    system_type_name,
    collation_name,
    error_message
)
SELECT
    d.column_ordinal,
    /*
    numeric and decimal are two names for one type
    */
    system_type_name =
        CASE
            WHEN d.system_type_name LIKE N'numeric(%'
            THEN STUFF(d.system_type_name, 1, 7, N'decimal')
            ELSE d.system_type_name
        END,
    d.collation_name,
    d.error_message
FROM sys.dm_exec_describe_first_result_set(N'SELECT * FROM #cqv_original_results', NULL, 0) AS d
WHERE
(
    d.is_hidden = 0
    AND ISNULL(d.name, N'') <> N'cqv_arrival'
)
OR    d.error_message IS NOT NULL;

SELECT TOP (1)
    @original_type_error =
        N'the original''s result types could not be read: ' +
        ot.error_message
FROM #cqv_original_types AS ot
WHERE ot.error_message IS NOT NULL
ORDER BY
    ot.column_ordinal;

/*
A client that is not told about json and vector (244 is json, 255 is the
vector user_type_id) gets them described as nvarchar(max) or
varchar(max), depending on the client, for the
original and for the variants alike. No column of the describe function
shows the real type then, so a variant's json or vector column can't be
told apart from that, and its types are not reported as matching.
*/
IF EXISTS
(
    SELECT
        1/0
    FROM tempdb.sys.columns AS c
    WHERE c.object_id = OBJECT_ID(N'tempdb..#cqv_original_results')
    AND
    (
         c.system_type_id = 244
      OR c.user_type_id = 255
    )
)
AND NOT EXISTS
(
    SELECT
        1/0
    FROM #cqv_original_types AS ot
    WHERE ot.system_type_name = N'json'
    OR    ot.system_type_name LIKE N'vector%'
)
BEGIN
    SET @types_hidden = 1;
END;

/*
What the comparison looks at. Temp tables get tempdb's
collation, which usually ignores case, so UPPER() on a
column would still "match". String columns get compared
as nvarchar with a binary collation, and with their length
in bytes, because = ignores trailing spaces under every
collation. The nvarchar is sized from the column's max_length,
because short strings compare much faster that way than as
nvarchar(max). sql_variant columns keep their own comparison,
plus the same exact-string one. Every column gets a new
name (h1, h1_bytes, ...), so nothing can collide.
167 varchar, 175 char, 231 nvarchar and sysname, 239 nchar,
98 sql_variant, 241 xml and 244 json, which get compared as their text in
the same way (EXCEPT and GROUP BY can't take either), 255 the vector
user_type_id (its system_type_id is varbinary's, so it is tested first):
they can't take vector either, and its text keeps only 8 significant
digits, so the text of it converted to json, with 10 decimal places, is
compared as well. 240 the CLR types
(hierarchyid, geometry, geography), which get compared as bytes. EXCEPT ignores trailing
zero bytes in binary and varbinary, so those get their length too
(165 varbinary, 173 binary), and it compares datetimeoffset as a
moment in UTC, so 43 gets its offset (#970), and so does one in a sql_variant.
*/
SELECT
    @compare_select =
        STUFF
        (
            (
                SELECT
                    N', h' + CONVERT(nvarchar(10), c.column_id) + N' = ' +
                    CASE
                        WHEN c.user_type_id = 255
                        THEN N'CONVERT(nvarchar(max), ' + QUOTENAME(c.name) + N') COLLATE Latin1_General_100_BIN2, ' +
                             N'h' + CONVERT(nvarchar(10), c.column_id) + N'_bytes = DATALENGTH(CONVERT(nvarchar(max), ' + QUOTENAME(c.name) + N')), ' +
                             N'h' + CONVERT(nvarchar(10), c.column_id) + N'_json = CONVERT(nvarchar(max), CONVERT(json, ' + QUOTENAME(c.name) + N')) COLLATE Latin1_General_100_BIN2'
                        WHEN c.system_type_id IN (167, 175, 231, 239)
                        THEN N'CONVERT(' +
                             CASE
                                 WHEN c.system_type_id IN (167, 175)
                                 AND  c.max_length BETWEEN 1 AND 4000
                                 THEN N'nvarchar(' + CONVERT(nvarchar(10), c.max_length) + N')'
                                 WHEN c.system_type_id IN (231, 239)
                                 AND  c.max_length > 0
                                 THEN N'nvarchar(' + CONVERT(nvarchar(10), c.max_length / 2) + N')'
                                 ELSE N'nvarchar(max)'
                             END +
                             N', ' + QUOTENAME(c.name) + N') COLLATE Latin1_General_100_BIN2, ' +
                             N'h' + CONVERT(nvarchar(10), c.column_id) + N'_bytes = DATALENGTH(' + QUOTENAME(c.name) + N')'
                        WHEN c.system_type_id IN (241, 244)
                        THEN N'CONVERT(nvarchar(max), ' + QUOTENAME(c.name) + N') COLLATE Latin1_General_100_BIN2, ' +
                             N'h' + CONVERT(nvarchar(10), c.column_id) + N'_bytes = DATALENGTH(CONVERT(nvarchar(max), ' + QUOTENAME(c.name) + N'))'
                        WHEN c.system_type_id = 98
                        THEN QUOTENAME(c.name) + N', ' +
                             N'h' + CONVERT(nvarchar(10), c.column_id) + N'_text = CASE WHEN SQL_VARIANT_PROPERTY(' + QUOTENAME(c.name) + N', ''BaseType'') IN (''varchar'', ''char'', ''nvarchar'', ''nchar'') THEN CONVERT(nvarchar(max), ' + QUOTENAME(c.name) + N') COLLATE Latin1_General_100_BIN2 END, ' +
                             N'h' + CONVERT(nvarchar(10), c.column_id) + N'_bytes = DATALENGTH(' + QUOTENAME(c.name) + N'), ' +
                             N'h' + CONVERT(nvarchar(10), c.column_id) + N'_props = REPLACE(CONVERT(nvarchar(200), SQL_VARIANT_PROPERTY(' + QUOTENAME(c.name) + N', ''BaseType'')), N''numeric'', N''decimal'') + N''|'' + CONVERT(nvarchar(200), SQL_VARIANT_PROPERTY(' + QUOTENAME(c.name) + N', ''Precision'')) + N''|'' + CONVERT(nvarchar(200), SQL_VARIANT_PROPERTY(' + QUOTENAME(c.name) + N', ''Scale'')) + N''|'' + CONVERT(nvarchar(200), SQL_VARIANT_PROPERTY(' + QUOTENAME(c.name) + N', ''MaxLength'')) + CASE WHEN SQL_VARIANT_PROPERTY(' + QUOTENAME(c.name) + N', ''BaseType'') = ''datetimeoffset'' THEN N''|'' + CONVERT(nvarchar(10), DATEPART(TZOFFSET, CONVERT(datetimeoffset(7), ' + QUOTENAME(c.name) + N'))) ELSE N'''' END'
                        WHEN c.system_type_id = 240
                        THEN N'CONVERT(varbinary(max), ' + QUOTENAME(c.name) + N'), ' +
                             N'h' + CONVERT(nvarchar(10), c.column_id) + N'_bytes = DATALENGTH(' + QUOTENAME(c.name) + N')'
                        WHEN c.system_type_id IN (165, 173)
                        THEN QUOTENAME(c.name) + N', ' +
                             N'h' + CONVERT(nvarchar(10), c.column_id) + N'_bytes = DATALENGTH(' + QUOTENAME(c.name) + N')'
                        WHEN c.system_type_id = 43
                        THEN QUOTENAME(c.name) + N', ' +
                             N'h' + CONVERT(nvarchar(10), c.column_id) + N'_offset = DATEPART(TZOFFSET, ' + QUOTENAME(c.name) + N')'
                        ELSE QUOTENAME(c.name)
                    END
                FROM tempdb.sys.columns AS c
                WHERE c.object_id = OBJECT_ID(N'tempdb..#cqv_original_results')
                AND   c.name <> N'cqv_arrival'
                ORDER BY
                    c.column_id
                FOR
                    XML
                    PATH(N''),
                    TYPE
            ).value('(./text())[1]', 'nvarchar(max)'),
            1,
            2,
            N''
        ),
    @compare_names =
        STUFF
        (
            (
                SELECT
                    N', h' + CONVERT(nvarchar(10), c.column_id) +
                    CASE
                        WHEN c.user_type_id = 255
                        THEN N', h' + CONVERT(nvarchar(10), c.column_id) + N'_bytes, h' + CONVERT(nvarchar(10), c.column_id) + N'_json'
                        WHEN c.system_type_id IN (167, 175, 231, 239, 241, 244)
                        THEN N', h' + CONVERT(nvarchar(10), c.column_id) + N'_bytes'
                        WHEN c.system_type_id = 98
                        THEN N', h' + CONVERT(nvarchar(10), c.column_id) + N'_text, h' + CONVERT(nvarchar(10), c.column_id) + N'_bytes, h' + CONVERT(nvarchar(10), c.column_id) + N'_props'
                        WHEN c.system_type_id IN (165, 173, 240)
                        THEN N', h' + CONVERT(nvarchar(10), c.column_id) + N'_bytes'
                        WHEN c.system_type_id = 43
                        THEN N', h' + CONVERT(nvarchar(10), c.column_id) + N'_offset'
                        ELSE N''
                    END
                FROM tempdb.sys.columns AS c
                WHERE c.object_id = OBJECT_ID(N'tempdb..#cqv_original_results')
                AND   c.name <> N'cqv_arrival'
                ORDER BY
                    c.column_id
                FOR
                    XML
                    PATH(N''),
                    TYPE
            ).value('(./text())[1]', 'nvarchar(max)'),
            1,
            2,
            N''
        ),
    @column_list =
        STUFF
        (
            (
                SELECT
                    N', ' + QUOTENAME(c.name)
                FROM tempdb.sys.columns AS c
                WHERE c.object_id = OBJECT_ID(N'tempdb..#cqv_original_results')
                AND   c.name <> N'cqv_arrival'
                ORDER BY
                    c.column_id
                FOR
                    XML
                    PATH(N''),
                    TYPE
            ).value('(./text())[1]', 'nvarchar(max)'),
            1,
            2,
            N''
        );

/*
The statements the checks on the comparison use. Naming the columns
instead of SELECT * keeps them right if the table ever has more in it.
The change statement sets one value in one row to NULL, in the first
column that has any value in it, and says if it found one to change.
*/
SELECT
    @control_copy_sql = N'
INSERT INTO
    #cqv_variant_results
WITH
    (TABLOCK)
(
    ' + @column_list + N'
)
SELECT ' + @column_list + N'
FROM #cqv_original_results AS o;',
    @control_change_sql =
        N'
SET @control_changed = 0;' +
        (
            SELECT
                N'
IF @control_changed = 0
BEGIN
    UPDATE TOP (1)
        cv
    SET
        cv.' + QUOTENAME(c.name) + N' = NULL
    FROM #cqv_variant_results AS cv
    WHERE cv.' + QUOTENAME(c.name) + N' IS NOT NULL;

    IF ROWCOUNT_BIG() > 0
    BEGIN
        SET @control_changed = 1;
    END;
END;'
            FROM tempdb.sys.columns AS c
            WHERE c.object_id = OBJECT_ID(N'tempdb..#cqv_original_results')
            AND   c.name <> N'cqv_arrival'
            ORDER BY
                c.column_id
            FOR
                XML
                PATH(N''),
                TYPE
        ).value('(./text())[1]', 'nvarchar(max)');

/*
EXCEPT in both directions finds rows that are missing or extra.
It can't see duplicates, because EXCEPT works on distinct rows.
Grouping with a count first fixes that: a row that shows up
twice in one and once in the other makes the counts differ.
Both sides go through @compare_select first, so strings
compare exactly: case, accents, and trailing spaces count.
This one batch compares the original's results to whatever
is in #cqv_variant_results. The variants and the checks on the
comparison itself all go through it, so a check can't pass
by using a different comparison than the one variants get.
The counts statement is also kept by itself, for those checks.
*/
SET @compare_sql = N'
SELECT
    @missing_rows = COUNT_BIG(*)
FROM
(
    SELECT
        ' + @compare_names + N'
    FROM
    (
        SELECT
            ' + @compare_select + N'
        FROM #cqv_original_results AS ro
    ) AS o

    EXCEPT

    SELECT
        ' + @compare_names + N'
    FROM
    (
        SELECT
            ' + @compare_select + N'
        FROM #cqv_variant_results AS rv
    ) AS v
) AS x;

SELECT
    @extra_rows = COUNT_BIG(*)
FROM
(
    SELECT
        ' + @compare_names + N'
    FROM
    (
        SELECT
            ' + @compare_select + N'
        FROM #cqv_variant_results AS rv
    ) AS v

    EXCEPT

    SELECT
        ' + @compare_names + N'
    FROM
    (
        SELECT
            ' + @compare_select + N'
        FROM #cqv_original_results AS ro
    ) AS o
) AS x;

';

SET @counts_sql = N'
SELECT
    @counts_differ = COUNT_BIG(*)
FROM
(
    SELECT
        ' + @compare_names + N',
        row_count = COUNT_BIG(*)
    FROM
    (
        SELECT
            ' + @compare_select + N'
        FROM #cqv_original_results AS ro
    ) AS o
    GROUP BY
        ' + @compare_names + N'

    EXCEPT

    SELECT
        ' + @compare_names + N',
        row_count = COUNT_BIG(*)
    FROM
    (
        SELECT
            ' + @compare_select + N'
        FROM #cqv_variant_results AS rv
    ) AS v
    GROUP BY
        ' + @compare_names + N'
) AS x;';

SET @compare_sql += @counts_sql;

IF @debug = 1
BEGIN
    EXECUTE sys.sp_executesql
        @print_sql,
        N'@text nvarchar(max)',
        @compare_sql;
END;

/*
The order check. It only runs for a variant whose rows already match the
original's as a set, with the same row count, so position n in the
variant is compared to position n in the original, on the same compared
values as above. The positions are the two cqv_arrival columns, and an
EXCEPT with the position in it finds every row that is not in the same
place. The second statement counts the distinct rows in the original,
which the check on the order needs: if every row is the same, no
reordering can be seen.
*/
IF @check_order = 1
BEGIN
    SELECT
        @order_sql = N'
SELECT
    @order_differs = COUNT_BIG(*),
    @order_first = MIN(x.cqv_arrival)
FROM
(
    SELECT
        cqv_arrival, ' + @compare_names + N'
    FROM
    (
        SELECT
            cqv_arrival,
            ' + @compare_select + N'
        FROM #cqv_original_results AS ro
    ) AS o

    EXCEPT

    SELECT
        cqv_arrival, ' + @compare_names + N'
    FROM
    (
        SELECT
            cqv_arrival,
            ' + @compare_select + N'
        FROM #cqv_variant_results AS rv
    ) AS v
) AS x;',
        @order_distinct_sql = N'
SELECT
    @order_distinct = COUNT_BIG(*)
FROM
(
    SELECT DISTINCT
        ' + @compare_names + N'
    FROM
    (
        SELECT
            ' + @compare_select + N'
        FROM #cqv_original_results AS ro
    ) AS o
) AS x;';

    IF @debug = 1
    BEGIN
        EXECUTE sys.sp_executesql
            @print_sql,
            N'@text nvarchar(max)',
            @order_sql;

        EXECUTE sys.sp_executesql
            @print_sql,
            N'@text nvarchar(max)',
            @order_distinct_sql;
    END;
END;

CREATE TABLE
    #cqv_results
(
    set_id integer NOT NULL,
    variant_id integer NOT NULL,
    variant_name nvarchar(100) NOT NULL,
    results_match varchar(15) NULL,
    types_match varchar(11) NULL,
    type_differences nvarchar(max) NULL,
    result_rows bigint NULL,
    missing_rows bigint NULL,
    extra_rows bigint NULL,
    counts_differ bigint NULL,
    difference_summary nvarchar(4000) NULL,
    difference_sample nvarchar(max) NULL,
    order_matches varchar(11) NULL,
    error_message nvarchar(4000) NULL,
    control_caught varchar(15) NULL,
    original_repeats varchar(11) NULL
);

/*
What difference_summary and difference_sample are made from. #cqv_diff holds
every distinct row that has another number of copies on the two sides, as the
compared values (h1, h1_bytes, ...), so the search for the columns never reads
the full results. Its columns are added for the first variant that needs them.
*/
DECLARE
    @difference_summary nvarchar(4000) = NULL,
    @difference_sample nvarchar(max) = NULL,
    @difference_sql nvarchar(max) = N'',
    @difference_source nvarchar(max) = N'',
    @difference_columns nvarchar(max) = N'',
    @difference_sort nvarchar(max) = N'',
    @difference_names nvarchar(max) = NULL,
    @difference_verdict varchar(15) = NULL,
    @difference_found bit = NULL,
    @difference_small bit = 0,
    @difference_ordinal integer = 0,
    @difference_pass integer = 1,
    @difference_differs nvarchar(max) = NULL,
    @difference_column_count integer = 0,
    @difference_value_columns integer = 0,
    @difference_rows bigint = 0,
    @difference_copies bigint = 0,
    @difference_row_limit bigint = 100000,
    @difference_column_limit integer = 100,
    @difference_work_limit bigint = 50000000,
    @order_first bigint = NULL;

CREATE TABLE
    #cqv_diff
(
    original_copies bigint NOT NULL,
    variant_copies bigint NOT NULL,
    harness_placeholder bit NULL
);

CREATE TABLE
    #cqv_diff_columns
(
    column_ordinal integer NOT NULL,
    column_id integer NOT NULL,
    display_name nvarchar(128) NOT NULL,
    display_value nvarchar(max) NOT NULL,
    values_differ bit NOT NULL,
    can_ignore bit NOT NULL
);

CREATE TABLE
    #cqv_diff_parts
(
    part_ordinal integer NOT NULL,
    part_name sysname NOT NULL,
    column_id integer NOT NULL,
    part_type nvarchar(400) NOT NULL
);

CREATE TABLE
    #cqv_original_names
(
    column_ordinal integer NOT NULL,
    column_name sysname NULL
);

/*
The original's own column names, before a variant is described over them
*/
INSERT INTO
    #cqv_original_names
WITH
    (TABLOCK)
(
    column_ordinal,
    column_name
)
SELECT
    d.column_ordinal,
    d.column_name
FROM #cqv_described AS d
WHERE d.is_hidden = 0
AND   d.error_message IS NULL
AND   d.column_ordinal IS NOT NULL;

CREATE TABLE
    #cqv_timings
(
    set_id integer NOT NULL,
    variant_id integer NOT NULL,
    run integer NOT NULL,
    cpu_ms bigint NOT NULL,
    duration_ms decimal(19, 3) NOT NULL,
    run_order integer NOT NULL,
    cache_cpu_ms decimal(19, 3) NULL,
    cache_duration_ms decimal(19, 3) NULL,
    is_partial bit NOT NULL,
    memory_granted_mb decimal(19, 2) NULL,
    memory_used_mb decimal(19, 2) NULL,
    dop bigint NULL,
    threads bigint NULL
);

/*
Waits. sys.dm_exec_session_wait_stats counts from the start of the session,
so each timed run is bracketed by two copies of it, and the difference goes
in #cqv_waits with the variant and the run it belongs to. A wait type that
did not add any milliseconds is not stored, so a run with no waits has no rows.
*/
CREATE TABLE
    #cqv_waits_before
(
    wait_type nvarchar(60) NOT NULL,
    waiting_tasks_count bigint NOT NULL,
    wait_time_ms bigint NOT NULL,
    signal_wait_time_ms bigint NOT NULL
);

CREATE TABLE
    #cqv_waits_after
(
    wait_type nvarchar(60) NOT NULL,
    waiting_tasks_count bigint NOT NULL,
    wait_time_ms bigint NOT NULL,
    signal_wait_time_ms bigint NOT NULL
);

CREATE TABLE
    #cqv_waits
(
    set_id integer NOT NULL,
    variant_id integer NOT NULL,
    run integer NOT NULL,
    wait_type nvarchar(60) NOT NULL,
    waiting_tasks_count bigint NOT NULL,
    wait_time_ms bigint NOT NULL,
    signal_wait_time_ms bigint NOT NULL
);

/*
Idle and background wait types, as LIKE patterns. A session's own waits seldom
include them, but an idle or listening wait says nothing about a variant.
The idle SLEEP waits are listed by name, because SLEEP_TASK is a real wait of
a query, e.g. of a batch mode sort that spills (#1180).
Everything else stays, ASYNC_NETWORK_IO included (the rows go to a temp table,
so it should not show up), and so does WAITFOR, because a variant can use it.
*/
CREATE TABLE
    #cqv_ignored_waits
(
    wait_pattern nvarchar(60) NOT NULL
);

IF @check_waits = 1
BEGIN
    INSERT INTO
        #cqv_ignored_waits
    WITH
        (TABLOCK)
    (
        wait_pattern
    )
    VALUES
        (N'SLEEP[_]BPOOL[_]FLUSH'),
        (N'SLEEP[_]DBSTARTUP'),
        (N'SLEEP[_]DCOMSTARTUP'),
        (N'SLEEP[_]MASTERDBREADY'),
        (N'SLEEP[_]MASTERMDREADY'),
        (N'SLEEP[_]MASTERUPGRADED'),
        (N'SLEEP[_]MSDBSTARTUP'),
        (N'SLEEP[_]SYSTEMTASK'),
        (N'SLEEP[_]TEMPDBSTARTUP'),
        (N'XE[_]%'),
        (N'BROKER[_]%'),
        (N'SQLTRACE[_]%'),
        (N'QDS[_]%'),
        (N'CHECKPOINT[_]QUEUE'),
        (N'DIRTY[_]PAGE[_]POLL'),
        (N'DISPATCHER[_]QUEUE[_]SEMAPHORE'),
        (N'FT[_]IFTS[_]SCHEDULER[_]IDLE[_]WAIT'),
        (N'HADR[_]CLUSAPI[_]CALL'),
        (N'HADR[_]FILESTREAM[_]IOMGR[_]IOCOMPLETION'),
        (N'HADR[_]LOGCAPTURE[_]WAIT'),
        (N'HADR[_]NOTIFICATION[_]DEQUEUE'),
        (N'HADR[_]TIMER[_]TASK'),
        (N'HADR[_]WORK[_]QUEUE'),
        (N'LAZYWRITER[_]SLEEP'),
        (N'LOGMGR[_]QUEUE'),
        (N'ONDEMAND[_]TASK[_]QUEUE'),
        (N'PWAIT[_]ALL[_]COMPONENTS[_]INITIALIZED'),
        (N'REQUEST[_]FOR[_]DEADLOCK[_]SEARCH'),
        (N'SERVER[_]IDLE[_]CHECK'),
        (N'SP[_]SERVER[_]DIAGNOSTICS[_]SLEEP'),
        (N'WAITFOR[_]TASKSHUTDOWN'),
        (N'WAIT[_]XTP[_]%'),
        (N'XTP[_]PREEMPTIVE[_]TASK');

    /*
    Read the DMV once before any variant runs. A login without VIEW SERVER STATE
    still sees its own session, but if the read fails for any reason, that must not
    stop the comparison: top_waits stays NULL, and a message says why.
    */
    BEGIN TRY
        INSERT INTO
            #cqv_waits_before
        WITH
            (TABLOCK)
        (
            wait_type,
            waiting_tasks_count,
            wait_time_ms,
            signal_wait_time_ms
        )
        SELECT
            dews.wait_type,
            dews.waiting_tasks_count,
            dews.wait_time_ms,
            dews.signal_wait_time_ms
        FROM sys.dm_exec_session_wait_stats AS dews
        WHERE dews.session_id = @@SPID;

        SET @waits_readable = 1;
    END TRY
    BEGIN CATCH
        SET @wait_error = ERROR_MESSAGE();

        RAISERROR(N'Couldn''t read sys.dm_exec_session_wait_stats, so top_waits is NULL: %s The comparison and the timings are not affected. Set @check_waits = 0 to skip the waits.', 0, 1, @wait_error) WITH NOWAIT;
    END CATCH;
END;

/*
The plan cache has each statement's own time in microseconds, its memory
grant, DOP and threads. A variant is found there by a tag at the end of its
text, after its last statement, so the text of the statements stays the same.
*/
DECLARE
    @tag nvarchar(60) = N'',
    @tagged_sql nvarchar(max) = N'',
    @tag_sql nvarchar(max) = @use_sql + N'
SELECT
    @syntax_error = COUNT_BIG(*)
FROM sys.dm_exec_describe_first_result_set(@variant_sql, ' + @describe_parameters + N', 0) AS d
WHERE d.error_severity = 15;

SELECT
    @plan_guides = COUNT_BIG(*)
FROM sys.plan_guides AS pg
WHERE pg.scope_type = 2
AND   pg.is_disabled = 0
AND   REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(ISNULL(pg.scope_batch, pg.query_text), N'' '', N''''), NCHAR(9), N''''), NCHAR(13), N''''), NCHAR(10), N''''), N'';'', N'''') =
      REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(@variant_sql, N'' '', N''''), NCHAR(9), N''''), NCHAR(13), N''''), NCHAR(10), N''''), N'';'', N'''');',
    @plan_guides bigint = 0,
    @syntax_error bigint = 0,
    @runnable integer = 0,
    @position integer = 0,
    @run_order integer = 0,
    @searched_since datetime2(7) = NULL,
    @plan_handle varbinary(64) = NULL,
    @is_parameterized bit = 0,
    @shell_searched bit = 0,
    @cache_readable bit = 1,
    @cache_error nvarchar(4000) = NULL,
    @batch_text nvarchar(max) = NULL,
    @statement_start integer = NULL,
    @statement_end integer = NULL,
    @comment_start bigint = 0,
    @comment_end bigint = 0,
    @query_plan xml = NULL,
    @plan_type varchar(40) = NULL,
    @clock_id integer = NULL,
    @clock_reason nvarchar(400) = NULL,
    @clock_set nvarchar(20) = N'',
    @shell_again bit = 0;

/*
Find out before the first variant if the plan cache can be read
*/
BEGIN TRY
    SELECT TOP (1)
        @searched_since = deqs.last_execution_time
    FROM sys.dm_exec_query_stats AS deqs;
END TRY
BEGIN CATCH
    SELECT
        @cache_readable = 0,
        @cache_error = ERROR_MESSAGE();

    RAISERROR(N'Couldn''t read the plan cache, so CPU and duration come from the clock and the session, and there are no plans, memory grants, DOP or threads: %s', 0, 1, @cache_error) WITH NOWAIT;
END CATCH;

CREATE TABLE
    #cqv_tagged
(
    set_id integer NOT NULL,
    variant_id integer NOT NULL,
    variant_name nvarchar(100) NOT NULL,
    variant_sql nvarchar(max) NULL,
    tag nvarchar(60) NOT NULL,
    started datetime2(7) NOT NULL,
    run_position integer NULL,
    plan_handle varbinary(64) NULL,
    is_parameterized bit NOT NULL DEFAULT 0,
    shell_searched bit NOT NULL DEFAULT 0,
    is_recompile bit NOT NULL,
    has_plan_guide bit NOT NULL,
    query_plan xml NULL,
    plan_type varchar(40) NULL,
    estimated_rows float NULL
);

CREATE TABLE
    #cqv_handles
(
    plan_handle varbinary(64) NOT NULL,
    sql_handle varbinary(64) NOT NULL
);

/*
The statements of a variant as they were after its last run, and as they are
now. The difference is what the run in between did, also for a statement in
a loop, where the last_ columns only have the last pass.
*/
CREATE TABLE
    #cqv_statements_before
(
    variant_id integer NOT NULL,
    plan_handle varbinary(64) NOT NULL,
    sql_handle varbinary(64) NOT NULL,
    statement_start_offset integer NOT NULL,
    statement_end_offset integer NOT NULL,
    plan_generation_num bigint NOT NULL,
    creation_time datetime NOT NULL,
    execution_count bigint NOT NULL,
    total_worker_time bigint NOT NULL,
    total_elapsed_time bigint NOT NULL
);

CREATE TABLE
    #cqv_statements_after
(
    plan_handle varbinary(64) NOT NULL,
    sql_handle varbinary(64) NOT NULL,
    statement_start_offset integer NOT NULL,
    statement_end_offset integer NOT NULL,
    plan_generation_num bigint NOT NULL,
    creation_time datetime NOT NULL,
    execution_count bigint NOT NULL,
    total_worker_time bigint NOT NULL,
    total_elapsed_time bigint NOT NULL,
    last_grant_kb bigint NULL,
    last_used_grant_kb bigint NULL,
    last_dop bigint NULL,
    last_used_threads bigint NULL,
    is_new bit NOT NULL
);

/*
Find parameter values in the statistics, for each row of #parameters with a
find_values_in. This adds the found sets to #cqv_sets and #cqv_set_values,
after the ones that the caller supplied.
*/
DECLARE
    @find_values bit = 0,
    @find_sql nvarchar(max) = N'',
    @find_execute nvarchar(300) = N'',
    @find_error nvarchar(2000) = NULL,
    @find_parameter sysname = N'',
    @find_type nvarchar(256) = N'',
    @find_in nvarchar(1000) = N'',
    @find_database sysname = NULL,
    @find_name nvarchar(600) = NULL,
    @find_column sysname = NULL,
    @find_object_id integer = NULL,
    @find_table nvarchar(800) = NULL,
    @find_statistics_id integer = NULL,
    @find_statistics sysname = NULL,
    @find_updated datetime2(7) = NULL,
    @find_filtered bit = 0,
    @find_steps bigint = 0,
    @find_lost bigint = 0,
    @find_value nvarchar(max) = NULL,
    @find_picked nvarchar(100) = N'',
    @find_warning nvarchar(400) = NULL,
    @find_candidate integer = 0,
    @find_rows bigint = NULL,
    @find_handle varbinary(64) = NULL,
    @find_estimate decimal(19, 2) = NULL,
    @find_plan_error nvarchar(2000) = NULL,
    @find_cursor CURSOR;

/*
The parameters, and what the catalog says about their columns. text_style and
column_style are the CONVERT styles that keep every digit of a type.
*/
CREATE TABLE
    #cqv_find
(
    parameter_name sysname NOT NULL,
    data_type nvarchar(256) NULL,
    find_values_in nvarchar(1000) NULL,
    declared_type nvarchar(256) NULL,
    text_style nvarchar(3) NULL,
    as_text nvarchar(2000) NULL,
    database_name sysname NULL,
    object_id integer NULL,
    table_name nvarchar(800) NULL,
    table_rows bigint NULL,
    is_view bit NULL,
    column_name sysname NULL,
    column_type nvarchar(256) NULL,
    column_style nvarchar(3) NULL,
    column_collation sysname NULL,
    column_bytes smallint NULL,
    is_nullable bit NULL,
    has_index bit NULL,
    can_read bit NULL,
    statistics_id integer NULL,
    statistics_name sysname NULL,
    statistics_updated datetime2(7) NULL,
    rows_modified_since bigint NULL,
    first_histogram_step nvarchar(max) NULL,
    last_histogram_step nvarchar(max) NULL
);

CREATE TABLE
    #cqv_find_steps
(
    parameter_name sysname NOT NULL,
    step_number integer NOT NULL,
    range_high_key sql_variant NULL,
    equal_rows float NULL
);

/*
What was picked for each parameter, and what the other parameters have in one
real row with that value
*/
CREATE TABLE
    #cqv_find_picks
(
    parameter_name sysname NOT NULL,
    pick_order integer NOT NULL,
    picked nvarchar(100) NOT NULL,
    parameter_value nvarchar(max) NULL,
    is_lost bit NOT NULL
);

CREATE TABLE
    #cqv_find_row_values
(
    picked_parameter sysname NOT NULL,
    pick_order integer NOT NULL,
    parameter_name sysname NOT NULL,
    parameter_value nvarchar(max) NULL
);

/*
One row for each picked value. Two of them can have the same set.
*/
CREATE TABLE
    #cqv_find_candidates
(
    candidate_id integer NOT NULL PRIMARY KEY,
    parameter_name sysname NOT NULL,
    pick_order integer NOT NULL,
    picked nvarchar(100) NOT NULL,
    parameter_value nvarchar(max) NULL,
    set_id integer NULL,
    estimated_rows decimal(19, 2) NULL,
    actual_rows bigint NULL
);

CREATE TABLE
    #cqv_find_values
(
    candidate_id integer NOT NULL,
    parameter_name sysname NOT NULL,
    parameter_value nvarchar(max) NULL,
    is_missing bit NOT NULL
);

/*
The caller's table can come without find_values_in, so only dynamic SQL names it
*/
IF COL_LENGTH(N'tempdb..#parameters', N'find_values_in') IS NOT NULL
BEGIN
    EXECUTE sys.sp_executesql
        N'
INSERT INTO
    #cqv_find
(
    parameter_name,
    data_type,
    find_values_in
)
SELECT
    p.parameter_name,
    p.data_type,
    p.find_values_in
FROM #parameters AS p;';

    IF EXISTS
    (
        SELECT
            1/0
        FROM #cqv_find AS f
        WHERE f.find_values_in IS NOT NULL
    )
    BEGIN
        SET @find_values = 1;
    END;
END;

IF @find_values = 1
BEGIN
    RAISERROR(N'Finding parameter values.', 0, 1) WITH NOWAIT;

    /*
    Read all of the statistics before any query reads the tables: a query can
    make SQL Server update stale statistics, and then the case is gone.
    */
    SET @find_cursor =
        CURSOR
        LOCAL
        STATIC
    FOR
    SELECT
        f.parameter_name,
        f.data_type,
        f.find_values_in
    FROM #cqv_find AS f
    WHERE f.find_values_in IS NOT NULL
    ORDER BY
        f.parameter_name;

    OPEN @find_cursor;

    FETCH NEXT
    FROM @find_cursor
    INTO
        @find_parameter,
        @find_type,
        @find_in;

    WHILE @@FETCH_STATUS = 0
    BEGIN
        SELECT
            @find_error = NULL,
            @find_object_id = NULL,
            @find_table = NULL,
            @find_statistics_id = NULL,
            @find_filtered = 0,
            @find_steps = 0,
            @find_column = PARSENAME(@find_in, 1),
            @find_name =
                ISNULL(QUOTENAME(PARSENAME(@find_in, 3)) + N'.', N'') +
                QUOTENAME(PARSENAME(@find_in, 2)),
            @find_database = ISNULL(PARSENAME(@find_in, 4), DB_NAME());

        IF @find_column IS NULL
        OR @find_name IS NULL
        BEGIN
            RAISERROR(N'find_values_in for %s has to name a table and a column, such as dbo.Posts.OwnerUserId or StackOverflow.dbo.Posts.OwnerUserId. It is: %s', 11, 1, @find_parameter, @find_in) WITH NOWAIT;
            RETURN;
        END;

        BEGIN TRY
            /*
            The describe function turns an alias type into the type it stands for
            */
            SET @find_sql = @use_sql + N'
UPDATE
    f
SET
    f.declared_type = d.system_type_name
FROM #cqv_find AS f
CROSS JOIN sys.dm_exec_describe_first_result_set(N''SELECT p = @p;'', N''@p '' + @data_type, 0) AS d
WHERE f.parameter_name = @parameter_name;';

            EXECUTE sys.sp_executesql
                @find_sql,
                N'@parameter_name sysname, @data_type nvarchar(256)',
                @find_parameter,
                @find_type;

            SET @find_execute = QUOTENAME(@find_database) + N'.sys.sp_executesql';

            EXECUTE @find_execute
                N'
SELECT
    @object_id = o.object_id,
    @table_name =
        QUOTENAME(DB_NAME()) +
        N''.'' +
        QUOTENAME(s.name) +
        N''.'' +
        QUOTENAME(o.name)
FROM sys.objects AS o
JOIN sys.schemas AS s
  ON s.schema_id = o.schema_id
WHERE o.object_id = OBJECT_ID(@name)
AND   o.type IN (''U'', ''V'');

UPDATE
    f
SET
    f.database_name = DB_NAME(),
    f.object_id = c.object_id,
    f.table_name = @table_name,
    f.table_rows =
    (
        SELECT
            SUM(p.rows)
        FROM sys.partitions AS p
        WHERE p.object_id = c.object_id
        AND   p.index_id IN (0, 1)
    ),
    f.is_view = OBJECTPROPERTY(c.object_id, N''IsView''),
    f.column_name = c.name,
    f.column_type =
        CASE
            WHEN c.user_type_id = 255
            THEN N''vector''
            WHEN c.system_type_id = 189
            THEN N''binary(8)''
            WHEN c.system_type_id IN (106, 108)
            THEN N''decimal('' + CONVERT(nvarchar(3), c.precision) + N'', '' + CONVERT(nvarchar(3), c.scale) + N'')''
            WHEN c.system_type_id IN (41, 42, 43)
            THEN TYPE_NAME(c.system_type_id) + N''('' + CONVERT(nvarchar(3), c.scale) + N'')''
            WHEN c.system_type_id IN (165, 167, 173, 175, 231, 239)
            THEN TYPE_NAME(c.system_type_id) +
                 N''('' +
                 CASE
                     WHEN c.max_length = -1
                     THEN N''max''
                     WHEN c.system_type_id IN (231, 239)
                     THEN CONVERT(nvarchar(5), c.max_length / 2)
                     ELSE CONVERT(nvarchar(5), c.max_length)
                 END +
                 N'')''
            ELSE ISNULL(TYPE_NAME(c.system_type_id), TYPE_NAME(c.user_type_id))
        END,
    f.column_collation = c.collation_name,
    f.column_bytes = c.max_length,
    f.is_nullable = c.is_nullable,
    f.has_index =
        CASE
            WHEN EXISTS
                 (
                     SELECT
                         1/0
                     FROM sys.index_columns AS ic
                     JOIN sys.indexes AS i
                       ON  i.object_id = ic.object_id
                       AND i.index_id = ic.index_id
                     WHERE ic.object_id = c.object_id
                     AND   ic.column_id = c.column_id
                     AND   ic.key_ordinal = 1
                     AND   i.type IN (1, 2)
                     AND   i.has_filter = 0
                     AND   i.is_disabled = 0
                 )
            THEN 1
            ELSE 0
        END,
    f.can_read = HAS_PERMS_BY_NAME(@table_name, N''OBJECT'', N''SELECT'', QUOTENAME(c.name), N''COLUMN''),
    f.statistics_id = st.stats_id,
    f.statistics_name = st.name,
    f.statistics_updated = st.last_updated,
    f.rows_modified_since = st.modification_counter
FROM #cqv_find AS f
JOIN sys.columns AS c
  ON  c.object_id = @object_id
  AND c.name = @column_name
OUTER APPLY
(
    SELECT TOP (1)
        s.stats_id,
        s.name,
        sp.last_updated,
        sp.modification_counter
    FROM sys.stats AS s
    JOIN sys.stats_columns AS sc
      ON  sc.object_id = s.object_id
      AND sc.stats_id = s.stats_id
      AND sc.stats_column_id = 1
    OUTER APPLY sys.dm_db_stats_properties(s.object_id, s.stats_id) AS sp
    WHERE s.object_id = c.object_id
    AND   sc.column_id = c.column_id
    AND   s.has_filter = 0
    ORDER BY
        sp.rows_sampled * 1.0 / NULLIF(sp.rows, 0) DESC,
        sp.last_updated DESC,
        s.stats_id
) AS st
WHERE f.parameter_name = @parameter_name;

SELECT
    @is_filtered = 1
FROM sys.stats AS s
JOIN sys.stats_columns AS sc
  ON  sc.object_id = s.object_id
  AND sc.stats_id = s.stats_id
  AND sc.stats_column_id = 1
JOIN sys.columns AS c
  ON  c.object_id = sc.object_id
  AND c.column_id = sc.column_id
WHERE s.object_id = @object_id
AND   c.name = @column_name
AND   s.has_filter = 1;',
                N'@name nvarchar(600), @column_name sysname, @parameter_name sysname, @object_id integer OUTPUT, @table_name nvarchar(800) OUTPUT, @is_filtered bit OUTPUT',
                @find_name,
                @find_column,
                @find_parameter,
                @find_object_id OUTPUT,
                @find_table OUTPUT,
                @find_filtered OUTPUT;

            SELECT
                @find_statistics_id = f.statistics_id,
                @find_statistics = f.statistics_name,
                @find_error =
                    CASE
                        WHEN f.declared_type IS NULL
                        THEN N'I don''t know the type ' + ISNULL(f.data_type, N'NULL') + N'.'
                        WHEN f.object_id IS NULL
                        THEN N'there is no such table or view with that column, or you may not see it. A synonym does not work here.'
                        WHEN ISNULL(f.can_read, 0) = 0
                        THEN N'you may not read that column.'
                        WHEN LEFT(f.column_type, CHARINDEX(N'(', f.column_type + N'(') - 1) NOT IN
                             (
                                 N'bigint', N'binary', N'bit', N'char', N'date', N'datetime', N'datetime2', N'datetimeoffset', N'decimal',
                                 N'float', N'int', N'money', N'nchar', N'nvarchar', N'real', N'smalldatetime', N'smallint', N'smallmoney',
                                 N'time', N'tinyint', N'uniqueidentifier', N'varbinary', N'varchar'
                             )
                        THEN N'I can''t look for values in a column of type ' + f.column_type + N'.'
                    END
            FROM #cqv_find AS f
            WHERE f.parameter_name = @find_parameter;

            /*
            SQL Server 2016 has this function from SP1 CU2
            */
            IF  @find_error IS NULL
            AND @find_statistics_id IS NOT NULL
            AND OBJECT_ID(N'sys.dm_db_stats_histogram') IS NOT NULL
            BEGIN
                EXECUTE @find_execute
                    N'
INSERT INTO
    #cqv_find_steps
(
    parameter_name,
    step_number,
    range_high_key,
    equal_rows
)
SELECT
    @parameter_name,
    h.step_number,
    h.range_high_key,
    h.equal_rows
FROM sys.dm_db_stats_histogram(@object_id, @statistics_id) AS h
WHERE h.range_high_key IS NOT NULL;

SET @steps = ROWCOUNT_BIG();',
                    N'@parameter_name sysname, @object_id integer, @statistics_id integer, @steps bigint OUTPUT',
                    @find_parameter,
                    @find_object_id,
                    @find_statistics_id,
                    @find_steps OUTPUT;
            END;
        END TRY
        BEGIN CATCH
            SET @find_error = ERROR_MESSAGE();
        END CATCH;

        IF @find_error IS NOT NULL
        BEGIN
            RAISERROR(N'I can''t find values for %s in %s: %s', 11, 1, @find_parameter, @find_in, @find_error) WITH NOWAIT;
            RETURN;
        END;

        IF @find_steps = 0
        BEGIN
            SET @find_error =
                CASE
                    WHEN OBJECT_ID(N'sys.dm_db_stats_histogram') IS NULL
                    THEN N'this version of SQL Server has no sys.dm_db_stats_histogram'
                    WHEN @find_statistics_id IS NOT NULL
                    THEN N'the statistics ' + @find_statistics + N' have no values in them'
                    WHEN @find_filtered = 1
                    THEN N'the column has only filtered statistics'
                    ELSE N'the column has no statistics'
                END;

            RAISERROR(N'The values for %s come from the table %s itself, because %s.', 0, 1, @find_parameter, @find_table, @find_error) WITH NOWAIT;
        END;

        FETCH NEXT
        FROM @find_cursor
        INTO
            @find_parameter,
            @find_type,
            @find_in;
    END;

    CLOSE @find_cursor;

    UPDATE
        f
    SET
        f.text_style =
            CASE
                WHEN f.declared_type LIKE N'date%'
                OR   f.declared_type LIKE N'time(%'
                OR   f.declared_type = N'smalldatetime'
                THEN N'121'
                WHEN f.declared_type LIKE N'%binary(%'
                OR   f.declared_type = N'timestamp'
                THEN N'1'
                WHEN f.declared_type IN (N'float', N'real')
                THEN N'3'
                WHEN f.declared_type LIKE N'%money'
                THEN N'2'
                ELSE N'0'
            END,
        f.column_style =
            CASE
                WHEN f.column_type LIKE N'date%'
                OR   f.column_type LIKE N'time(%'
                OR   f.column_type = N'smalldatetime'
                THEN N'121'
                WHEN f.column_type LIKE N'%binary(%'
                THEN N'1'
                WHEN f.column_type IN (N'float', N'real')
                THEN N'3'
                WHEN f.column_type LIKE N'%money'
                THEN N'2'
                ELSE N'0'
            END
    FROM #cqv_find AS f;

    /*
    A column's value as the text of the parameter's type. A string parameter
    that is shorter than the column would cut the value, and a cut value is
    another value.
    */
    UPDATE
        f
    SET
        f.as_text =
            /*nvarchar(max) fails for a negative float (Msg 8115)*/
            CASE
                WHEN f.text_style = N'3'
                THEN N'CONVERT(nvarchar(60), '
                ELSE N'CONVERT(nvarchar(max), '
            END +
            CASE
                WHEN f.declared_type LIKE N'%char(%'
                AND  f.column_type LIKE N'%char(%'
                THEN N'CASE WHEN CONVERT(' + f.declared_type + N', <value>) = <value> THEN CONVERT(' + f.declared_type + N', <value>) END'
                WHEN f.declared_type LIKE N'%char(max)'
                AND  f.column_style = N'3'
                THEN N'TRY_CONVERT(' + f.declared_type + N', CONVERT(nvarchar(60), <value>, 3))'
                WHEN f.declared_type LIKE N'%char(%'
                THEN N'TRY_CONVERT(' + f.declared_type + N', <value>, ' + f.column_style + N')'
                /*Style 121 is not allowed from datetimeoffset to another date type*/
                WHEN f.column_type LIKE N'datetimeoffset%'
                AND  f.declared_type NOT LIKE N'datetimeoffset%'
                AND  f.text_style = N'121'
                THEN N'TRY_CONVERT(' + f.declared_type + N', <value>)'
                ELSE N'TRY_CONVERT(' + f.declared_type + N', <value>, ' + f.text_style + N')'
            END +
            N', ' +
            f.text_style +
            N')'
    FROM #cqv_find AS f;

    /*
    Pick the values, one parameter at a time
    */
    OPEN @find_cursor;

    FETCH NEXT
    FROM @find_cursor
    INTO
        @find_parameter,
        @find_type,
        @find_in;

    WHILE @@FETCH_STATUS = 0
    BEGIN
        RAISERROR(N'Looking for values for %s in %s', 0, 1, @find_parameter, @find_in) WITH NOWAIT;

        /*
        The values stay in the column's own type and collation until they are
        picked, so that they compare the way that the column does.
        */
        SELECT
            @find_sql = CONVERT(nvarchar(max), N'') + N'
CREATE TABLE
    #cqv_find_keys
(
    step_number integer NOT NULL,
    v ' + f.column_type + ISNULL(N' COLLATE ' + f.column_collation, N'') + N' NOT NULL,
    equal_rows float NULL
);

CREATE TABLE
    #cqv_find_typed
(
    pick_order integer NOT NULL,
    picked nvarchar(100) NOT NULL,
    v ' + f.column_type + ISNULL(N' COLLATE ' + f.column_collation, N'') + N' NULL
);

INSERT INTO
    #cqv_find_keys
(
    step_number,
    v,
    equal_rows
)
SELECT
    fs.step_number,
    CONVERT(' +
            /*
            A sql_variant that is converted to varchar gets the database's code page
            */
            CASE
                WHEN f.column_type LIKE N'char(%'
                OR   f.column_type LIKE N'varchar(%'
                THEN N'nvarchar(4000)'
                WHEN f.column_type LIKE N'%(max)'
                THEN REPLACE(f.column_type, N'max', N'4000')
                ELSE f.column_type
            END + N', fs.range_high_key),
    fs.equal_rows
FROM #cqv_find_steps AS fs
WHERE fs.parameter_name = @parameter_name;

IF EXISTS
(
    SELECT
        1/0
    FROM #cqv_find_keys AS k
)
BEGIN
    SELECT TOP (1)
        @first_step = CONVERT(nvarchar(' + CASE WHEN f.column_style = N'3' THEN N'60' ELSE N'max' END + N'), k.v, ' + f.column_style + N')
    FROM #cqv_find_keys AS k
    ORDER BY
        k.step_number;

    SELECT TOP (1)
        @last_step = CONVERT(nvarchar(' + CASE WHEN f.column_style = N'3' THEN N'60' ELSE N'max' END + N'), k.v, ' + f.column_style + N')
    FROM #cqv_find_keys AS k
    ORDER BY
        k.step_number DESC;

    INSERT INTO
        #cqv_find_typed
    (
        pick_order,
        picked,
        v
    )
    SELECT TOP (1)
        1,
        N''above the last histogram step'',
        t.' + QUOTENAME(f.column_name) + N'
    FROM ' + f.table_name + N' AS t
    WHERE t.' + QUOTENAME(f.column_name) + N' >
    (
        SELECT TOP (1)
            k.v
        FROM #cqv_find_keys AS k
        ORDER BY
            k.step_number DESC
    )
    GROUP BY
        t.' + QUOTENAME(f.column_name) + N'
    ORDER BY
        COUNT_BIG(*) DESC,
        t.' + QUOTENAME(f.column_name) + N' DESC;
' +
            CASE
                WHEN m.made_up IS NULL
                THEN N''
                ELSE N'
    /*
    The highest value of a type has nothing above it: then the convert returns
    NULL, or the addition fails
    */
    IF ROWCOUNT_BIG() = 0
    BEGIN TRY
        INSERT INTO
            #cqv_find_typed
        (
            pick_order,
            picked,
            v
        )
        SELECT
            1,
            N''above the last histogram step, not in the table'',
            x.v
        FROM
        (
            SELECT TOP (1)
                k.v
            FROM #cqv_find_keys AS k
            ORDER BY
                k.step_number DESC
        ) AS k
        CROSS APPLY
        (
            SELECT
                v = TRY_CONVERT(' + f.column_type + N', ' + m.made_up + N')
        ) AS x
        WHERE x.v > k.v;
    END TRY
    BEGIN CATCH
        /*Then there is no such value to try*/
    END CATCH;
'
            END + N'
    INSERT INTO
        #cqv_find_typed
    (
        pick_order,
        picked,
        v
    )
    SELECT TOP (1)
        2,
        N''below the first histogram step'',
        t.' + QUOTENAME(f.column_name) + N'
    FROM ' + f.table_name + N' AS t
    WHERE t.' + QUOTENAME(f.column_name) + N' <
    (
        SELECT TOP (1)
            k.v
        FROM #cqv_find_keys AS k
        ORDER BY
            k.step_number
    )
    GROUP BY
        t.' + QUOTENAME(f.column_name) + N'
    ORDER BY
        COUNT_BIG(*) DESC,
        t.' + QUOTENAME(f.column_name) + N';

    INSERT INTO
        #cqv_find_typed
    (
        pick_order,
        picked,
        v
    )
    SELECT TOP (1)
        3,
        N''most common'',
        k.v
    FROM #cqv_find_keys AS k
    ORDER BY
        k.equal_rows DESC,
        k.step_number;

    /*
    Without an index, a hash join reads the table once instead of once for
    each step
    */
    INSERT INTO
        #cqv_find_typed
    (
        pick_order,
        picked,
        v
    )
    SELECT TOP (1)
        4,
        N''rare'',
        k.v
    FROM #cqv_find_keys AS k
    WHERE k.equal_rows >= 1
    AND   EXISTS
    (
        SELECT
            1/0
        FROM ' + f.table_name + N' AS t
        WHERE t.' + QUOTENAME(f.column_name) + N' = k.v
    )
    ORDER BY
        k.equal_rows,
        k.step_number' +
            CASE
                WHEN f.has_index = 1
                THEN N''
                ELSE N'
    OPTION(HASH JOIN)'
            END + N';
END;
ELSE
BEGIN
    INSERT INTO
        #cqv_find_typed
    (
        pick_order,
        picked,
        v
    )
    SELECT TOP (1)
        3,
        N''most common'',
        t.' + QUOTENAME(f.column_name) + N'
    FROM ' + f.table_name + N' AS t' + m.sample + N'
    WHERE t.' + QUOTENAME(f.column_name) + N' IS NOT NULL
    GROUP BY
        t.' + QUOTENAME(f.column_name) + N'
    ORDER BY
        COUNT_BIG(*) DESC,
        t.' + QUOTENAME(f.column_name) + N';

    INSERT INTO
        #cqv_find_typed
    (
        pick_order,
        picked,
        v
    )
    SELECT TOP (1)
        4,
        N''rare'',
        t.' + QUOTENAME(f.column_name) + N'
    FROM ' + f.table_name + N' AS t' + m.sample + N'
    WHERE t.' + QUOTENAME(f.column_name) + N' IS NOT NULL
    GROUP BY
        t.' + QUOTENAME(f.column_name) + N'
    ORDER BY
        COUNT_BIG(*),
        t.' + QUOTENAME(f.column_name) + N';
END;
' +
            CASE
                WHEN f.is_nullable = 1
                THEN N'
INSERT INTO
    #cqv_find_typed
(
    pick_order,
    picked,
    v
)
VALUES
(
    5,
    N''NULL'',
    NULL
);
'
                ELSE N''
            END + N'
INSERT INTO
    #cqv_find_picks
(
    parameter_name,
    pick_order,
    picked,
    parameter_value,
    is_lost
)
SELECT
    @parameter_name,
    ft.pick_order,
    ft.picked,
    x.parameter_value,
    is_lost =
        CASE
            WHEN x.parameter_value IS NULL
            AND  ft.v IS NOT NULL
            THEN 1
            ELSE 0
        END
FROM #cqv_find_typed AS ft
CROSS APPLY
(
    SELECT
        parameter_value = ' + REPLACE(f.as_text, N'<value>', N'ft.v') + N'
) AS x;
' +
            ISNULL
            (
                N'
INSERT INTO
    #cqv_find_row_values
(
    picked_parameter,
    pick_order,
    parameter_name,
    parameter_value
)
SELECT
    @parameter_name,
    ft.pick_order,
    x.parameter_name,
    x.parameter_value
FROM #cqv_find_typed AS ft
CROSS APPLY
(
    SELECT TOP (1)' +
                STUFF(o.row_columns, 1, 1, N'') + N'
    FROM ' + f.table_name + N' AS t
    WHERE EXISTS
    (
        SELECT
            t.' + QUOTENAME(f.column_name) + N'

        INTERSECT

        SELECT
            ft.v
    )
) AS r
CROSS APPLY
(
    VALUES' +
                STUFF(o.row_values, 1, 1, N'') + N'
) AS x (parameter_name, parameter_value, is_null)
WHERE x.parameter_value IS NOT NULL
OR    x.is_null = 1;',
                N''
            )
        FROM #cqv_find AS f
        CROSS APPLY
        (
            SELECT
                made_up =
                    CASE
                        WHEN f.column_type IN (N'bigint', N'bit', N'float', N'int', N'money', N'real', N'smallint', N'smallmoney', N'tinyint')
                        OR   f.column_type LIKE N'decimal(%'
                        THEN N'k.v + 1'
                        WHEN f.column_type LIKE N'date%'
                        OR   f.column_type = N'smalldatetime'
                        THEN N'DATEADD(DAY, 1, k.v)'
                        WHEN f.column_type LIKE N'%char(max)'
                        THEN N'RTRIM(k.v) + N''z'''
                        WHEN f.column_type LIKE N'%char(%'
                        THEN N'CASE WHEN DATALENGTH(RTRIM(k.v)) + ' +
                             CASE
                                 WHEN f.column_type LIKE N'n%'
                                 THEN N'2'
                                 ELSE N'1'
                             END +
                             N' <= ' +
                             CONVERT(nvarchar(5), f.column_bytes) +
                             N' THEN RTRIM(k.v) + N''z'' END'
                    END,
                sample =
                    CASE
                        WHEN f.is_view = 0
                        AND  f.table_rows > 1000000
                        THEN N' TABLESAMPLE (1000000 ROWS)'
                        ELSE N''
                    END
        ) AS m
        CROSS APPLY
        (
            SELECT
                row_columns =
                (
                    SELECT
                        N',
        ' + QUOTENAME(f2.parameter_name) + N' = t.' + QUOTENAME(f2.column_name)
                    FROM #cqv_find AS f2
                    WHERE f2.object_id = f.object_id
                    AND   f2.database_name = f.database_name
                    AND   f2.parameter_name <> f.parameter_name
                    ORDER BY
                        f2.parameter_name
                    FOR
                        XML
                        PATH(N''),
                        TYPE
                ).value('(./text())[1]', 'nvarchar(max)'),
                row_values =
                (
                    SELECT
                        N',
        (N' + QUOTENAME(f2.parameter_name, N'''') +
                        N', ' + REPLACE(f2.as_text, N'<value>', N'r.' + QUOTENAME(f2.parameter_name)) + N', CASE WHEN r.' + QUOTENAME(f2.parameter_name) + N' IS NULL THEN 1 ELSE 0 END)'
                    FROM #cqv_find AS f2
                    WHERE f2.object_id = f.object_id
                    AND   f2.database_name = f.database_name
                    AND   f2.parameter_name <> f.parameter_name
                    ORDER BY
                        f2.parameter_name
                    FOR
                        XML
                        PATH(N''),
                        TYPE
                ).value('(./text())[1]', 'nvarchar(max)')
        ) AS o
        WHERE f.parameter_name = @find_parameter;

        IF @debug = 1
        BEGIN
            EXECUTE sys.sp_executesql
                @print_sql,
                N'@text nvarchar(max)',
                @find_sql;
        END;

        BEGIN TRY
            DECLARE
                @find_first_step nvarchar(max) = NULL,
                @find_last_step nvarchar(max) = NULL;

            EXECUTE sys.sp_executesql
                @find_sql,
                N'@parameter_name sysname, @first_step nvarchar(max) OUTPUT, @last_step nvarchar(max) OUTPUT',
                @find_parameter,
                @find_first_step OUTPUT,
                @find_last_step OUTPUT;

            UPDATE
                f
            SET
                f.first_histogram_step = @find_first_step,
                f.last_histogram_step = @find_last_step
            FROM #cqv_find AS f
            WHERE f.parameter_name = @find_parameter;
        END TRY
        BEGIN CATCH
            SET @find_error = ERROR_MESSAGE();

            RAISERROR(N'I can''t find values for %s in %s: %s', 11, 1, @find_parameter, @find_in, @find_error) WITH NOWAIT;
            RETURN;
        END CATCH;

        SELECT
            @find_lost = COUNT_BIG(*)
        FROM #cqv_find_picks AS fp
        WHERE fp.parameter_name = @find_parameter
        AND   fp.is_lost = 1;

        IF @find_lost > 0
        BEGIN
            RAISERROR(N'I left out %I64d of the values for %s, because they do not fit in %s.', 0, 1, @find_lost, @find_parameter, @find_type) WITH NOWAIT;

            DELETE
                fp
            FROM #cqv_find_picks AS fp
            WHERE fp.parameter_name = @find_parameter
            AND   fp.is_lost = 1;
        END;

        IF NOT EXISTS
        (
            SELECT
                1/0
            FROM #cqv_find_picks AS fp
            WHERE fp.parameter_name = @find_parameter
        )
        BEGIN
            RAISERROR(N'I found no values for %s in %s.', 0, 1, @find_parameter, @find_in) WITH NOWAIT;
        END;

        FETCH NEXT
        FROM @find_cursor
        INTO
            @find_parameter,
            @find_type,
            @find_in;
    END;

    /*
    Each value of a parameter once, under the first name that it was picked for
    */
    INSERT INTO
        #cqv_find_candidates
    (
        candidate_id,
        parameter_name,
        pick_order,
        picked,
        parameter_value
    )
    SELECT
        candidate_id =
            ROW_NUMBER() OVER
            (
                ORDER BY
                    fp.parameter_name,
                    fp.pick_order
            ),
        fp.parameter_name,
        fp.pick_order,
        fp.picked,
        fp.parameter_value
    FROM
    (
        SELECT
            fp.*,
            n =
                ROW_NUMBER() OVER
                (
                    PARTITION BY
                        fp.parameter_name,
                        CONVERT(varbinary(max), fp.parameter_value)
                    ORDER BY
                        fp.pick_order
                )
        FROM #cqv_find_picks AS fp
    ) AS fp
    WHERE fp.n = 1;

    /*
    The other parameters of a set: from a real row, then their most common
    value, then another one that was found, then the caller's first set
    */
    INSERT INTO
        #cqv_find_values
    (
        candidate_id,
        parameter_name,
        parameter_value,
        is_missing
    )
    SELECT
        fc.candidate_id,
        f.parameter_name,
        v.parameter_value,
        is_missing =
            CASE
                WHEN v.source_order IS NULL
                THEN 1
                ELSE 0
            END
    FROM #cqv_find_candidates AS fc
    CROSS JOIN #cqv_find AS f
    OUTER APPLY
    (
        SELECT TOP (1)
            x.source_order,
            x.parameter_value
        FROM
        (
            SELECT
                source_order = 0,
                fc.parameter_value
            WHERE f.parameter_name = fc.parameter_name

            UNION ALL

            SELECT
                source_order = 1,
                rv.parameter_value
            FROM #cqv_find_row_values AS rv
            WHERE rv.picked_parameter = fc.parameter_name
            AND   rv.pick_order = fc.pick_order
            AND   rv.parameter_name = f.parameter_name

            UNION ALL

            SELECT
                source_order =
                    CASE
                        WHEN fp.pick_order = 3
                        THEN 2
                        ELSE 2 + fp.pick_order
                    END,
                fp.parameter_value
            FROM #cqv_find_picks AS fp
            WHERE fp.parameter_name = f.parameter_name

            UNION ALL

            SELECT
                source_order = 10,
                sv.parameter_value
            FROM #cqv_set_values AS sv
            WHERE sv.set_id = 1
            AND   sv.parameter_name = f.parameter_name
        ) AS x
        ORDER BY
            x.source_order
    ) AS v;

    IF NOT EXISTS
    (
        SELECT
            1/0
        FROM #cqv_find_candidates AS fc
    )
    AND NOT EXISTS
    (
        SELECT
            1/0
        FROM #cqv_sets AS cs
    )
    BEGIN
        RAISERROR(N'There are no parameter values to test with: I found none, and #parameter_sets has none.', 11, 1) WITH NOWAIT;
        RETURN;
    END;

    SET @find_parameter = NULL;

    SELECT TOP (1)
        @find_parameter = fv.parameter_name
    FROM #cqv_find_values AS fv
    WHERE fv.is_missing = 1
    ORDER BY
        fv.parameter_name;

    IF @find_parameter IS NOT NULL
    BEGIN
        RAISERROR(N'I have no value for %s to go with the values that I found. Give it a find_values_in with rows in the table, or a value in the first set of #parameter_sets.', 11, 1, @find_parameter) WITH NOWAIT;
        RETURN;
    END;

    /*
    Sets with the same values run once. The hashes stand in for the values,
    because a value can hold any character, also one that separates two.
    */
    WITH
        all_values
    (
        set_id,
        candidate_id,
        parameter_name,
        value_hash
    ) AS
    (
        SELECT
            sv.set_id,
            candidate_id = 0,
            sv.parameter_name,
            value_hash = ISNULL(CONVERT(nvarchar(66), HASHBYTES('SHA2_256', CONVERT(varbinary(max), sv.parameter_value)), 1), N'NULL')
        FROM #cqv_set_values AS sv

        UNION ALL

        SELECT
            set_id = 0,
            fv.candidate_id,
            fv.parameter_name,
            value_hash = ISNULL(CONVERT(nvarchar(66), HASHBYTES('SHA2_256', CONVERT(varbinary(max), fv.parameter_value)), 1), N'NULL')
        FROM #cqv_find_values AS fv
    )
    SELECT
        s.set_id,
        s.candidate_id,
        set_hash =
            HASHBYTES
            (
                'SHA2_256',
                (
                    SELECT
                        N',' + av.value_hash
                    FROM all_values AS av
                    WHERE av.set_id = s.set_id
                    AND   av.candidate_id = s.candidate_id
                    ORDER BY
                        av.parameter_name
                    FOR
                        XML
                        PATH(N'')
                )
            )
    INTO #cqv_find_hashes
    FROM
    (
        SELECT DISTINCT
            av.set_id,
            av.candidate_id
        FROM all_values AS av
    ) AS s;

    UPDATE
        fc
    SET
        fc.set_id = n.set_id
    FROM #cqv_find_candidates AS fc
    JOIN #cqv_find_hashes AS fh
      ON fh.candidate_id = fc.candidate_id
    JOIN
    (
        SELECT
            g.set_hash,
            set_id =
                CASE
                    WHEN g.supplied_id > 0
                    THEN g.supplied_id
                    ELSE
                        ISNULL
                        (
                            (
                                SELECT
                                    MAX(cs.set_id)
                                FROM #cqv_sets AS cs
                            ),
                            0
                        ) +
                        ROW_NUMBER() OVER
                        (
                            PARTITION BY
                                CASE
                                    WHEN g.supplied_id = 0
                                    THEN 1
                                    ELSE 0
                                END
                            ORDER BY
                                g.first_candidate
                        )
                END
        FROM
        (
            SELECT
                fh.set_hash,
                supplied_id = MAX(fh.set_id),
                first_candidate = MIN(fh.candidate_id)
            FROM #cqv_find_hashes AS fh
            GROUP BY
                fh.set_hash
        ) AS g
    ) AS n
      ON n.set_hash = fh.set_hash;

    INSERT INTO
        #cqv_set_values
    (
        set_id,
        parameter_name,
        parameter_value
    )
    SELECT
        s.set_id,
        fv.parameter_name,
        fv.parameter_value
    FROM
    (
        SELECT
            fc.set_id,
            candidate_id = MIN(fc.candidate_id)
        FROM #cqv_find_candidates AS fc
        WHERE NOT EXISTS
        (
            SELECT
                1/0
            FROM #cqv_sets AS cs
            WHERE cs.set_id = fc.set_id
        )
        GROUP BY
            fc.set_id
    ) AS s
    JOIN #cqv_find_values AS fv
      ON fv.candidate_id = s.candidate_id;

    INSERT INTO
        #cqv_sets
    (
        set_id,
        set_name
    )
    SELECT
        s.set_id,
        set_name = s.parameter_name + N': ' + s.picked
    FROM
    (
        SELECT
            fc.*,
            n =
                ROW_NUMBER() OVER
                (
                    PARTITION BY
                        fc.set_id
                    ORDER BY
                        fc.candidate_id
                )
        FROM #cqv_find_candidates AS fc
    ) AS s
    WHERE s.n = 1
    AND   NOT EXISTS
    (
        SELECT
            1/0
        FROM #cqv_sets AS cs
        WHERE cs.set_id = s.set_id
    );

    /*
    What the optimizer guesses for each value, and how many rows there are. The
    GUID gives each query a text and so a compile of its own, with the value
    sniffed. The first query never runs. It is compiled with the batch, and its
    estimate is that of the predicate. The second one counts, and can go parallel.
    */
    SET @find_cursor =
        CURSOR
        LOCAL
        STATIC
    FOR
    SELECT
        fc.candidate_id,
        fc.parameter_name,
        fc.parameter_value,
        fc.picked,
        find_warning =
            CASE
                WHEN fc.parameter_value IS NULL
                OR   fc.picked LIKE N'%not in the table'
                THEN NULL
                WHEN REPLACE(f.column_type, N' ', N'') <> REPLACE(f.declared_type, N' ', N'')
                THEN N'A ' + f.column_type + N' can change when it is converted to ' + f.declared_type + N'. Give the parameter the type of the column.'
                WHEN f.column_type LIKE N'%char(%'
                OR   f.column_type LIKE N'%binary(%'
                THEN N'Statistics keep only the first part of a long value.'
                ELSE N'The rows may have changed since the statistics were updated.'
            END,
        find_sql =
            @use_sql + N'
DECLARE
    @p ' + f.declared_type + N' = CONVERT(' + f.declared_type + N', @value, ' + f.text_style + N');

EXECUTE sys.sp_executesql
    @statement,
    N''@p ' + f.declared_type + N', @rows bigint OUTPUT, @handle varbinary(64) OUTPUT'',
    @p,
    @rows OUTPUT,
    @handle OUTPUT;',
        statement_sql = N'/*sp_CompareQueryVariants ' + CONVERT(nvarchar(36), NEWID()) + N'*/
DECLARE
    @row bit;

IF @rows = -1
BEGIN
    SELECT
        @row = @row
    FROM ' + w.from_where + N';
END;

SELECT
    @rows = COUNT_BIG(*)
FROM ' + w.from_where + N';

SELECT
    @handle = der.plan_handle
FROM sys.dm_exec_requests AS der
WHERE der.session_id = @@SPID;'
    FROM #cqv_find_candidates AS fc
    JOIN #cqv_find AS f
      ON f.parameter_name = fc.parameter_name
    CROSS APPLY
    (
        SELECT
            from_where =
                f.table_name + N' AS t
WHERE t.' + QUOTENAME(f.column_name) +
                CASE
                    WHEN fc.parameter_value IS NULL
                    THEN N' IS NULL'
                    ELSE N' = @p'
                END
    ) AS w
    ORDER BY
        fc.candidate_id;

    OPEN @find_cursor;

    FETCH NEXT
    FROM @find_cursor
    INTO
        @find_candidate,
        @find_parameter,
        @find_value,
        @find_picked,
        @find_warning,
        @find_sql,
        @sql;

    WHILE @@FETCH_STATUS = 0
    BEGIN
        SELECT
            @find_rows = NULL,
            @find_handle = NULL,
            @find_estimate = NULL;

        RAISERROR(N'Counting the rows for %s: %s', 0, 1, @find_parameter, @find_picked) WITH NOWAIT;

        BEGIN TRY
            EXECUTE sys.sp_executesql
                @find_sql,
                N'@value nvarchar(max), @statement nvarchar(max), @rows bigint OUTPUT, @handle varbinary(64) OUTPUT',
                @find_value,
                @sql,
                @find_rows OUTPUT,
                @find_handle OUTPUT;
        END TRY
        BEGIN CATCH
            SET @find_error = ERROR_MESSAGE();

            RAISERROR(N'I can''t count the rows for a value of %s: %s', 0, 1, @find_parameter, @find_error) WITH NOWAIT;
        END CATCH;

        /*
        The plan needs VIEW SERVER STATE. The rest works without it.
        */
        IF  @find_handle IS NOT NULL
        AND @find_plan_error IS NULL
        BEGIN
            BEGIN TRY
                WITH
                    XMLNAMESPACES
                (
                    DEFAULT 'http://schemas.microsoft.com/sqlserver/2004/07/showplan'
                )
                SELECT
                    @find_estimate =
                        TRY_CONVERT
                        (
                            decimal(19, 2),
                            x.query_plan.value('(//StmtSimple/@StatementEstRows)[1]', 'float')
                        )
                FROM sys.dm_exec_text_query_plan(@find_handle, 0, -1) AS detqp
                CROSS APPLY
                (
                    SELECT
                        query_plan = TRY_CONVERT(xml, detqp.query_plan)
                ) AS x;
            END TRY
            BEGIN CATCH
                SET @find_plan_error = ERROR_MESSAGE();

                RAISERROR(N'estimated_rows is NULL for the found values, because I can''t read the plan cache: %s', 0, 1, @find_plan_error) WITH NOWAIT;
            END CATCH;
        END;

        /*
        A value from the table that has no rows there is not that value anymore
        */
        IF  @find_rows = 0
        AND @find_warning IS NOT NULL
        BEGIN
            RAISERROR(N'The value for %s that is called "%s" has no rows in the table. %s', 0, 1, @find_parameter, @find_picked, @find_warning) WITH NOWAIT;
        END;

        UPDATE
            fc
        SET
            fc.estimated_rows = @find_estimate,
            fc.actual_rows = @find_rows
        FROM #cqv_find_candidates AS fc
        WHERE fc.candidate_id = @find_candidate;

        FETCH NEXT
        FROM @find_cursor
        INTO
            @find_candidate,
            @find_parameter,
            @find_value,
            @find_picked,
            @find_warning,
            @find_sql,
            @sql;
    END;

    IF @debug = 1
    BEGIN
        SELECT
            cs.set_id,
            cs.set_name
        FROM #cqv_sets AS cs
        ORDER BY
            cs.set_id;

        SELECT
            sv.set_id,
            sv.parameter_name,
            sv.parameter_value
        FROM #cqv_set_values AS sv
        ORDER BY
            sv.set_id,
            sv.parameter_name;
    END;
END; /*End of finding parameter values*/

SELECT
    @set_count = COUNT_BIG(*)
FROM #cqv_sets AS s;

IF @set_count = 0
BEGIN
    RAISERROR(N'There are no values to test. Put them in #parameter_sets: set_id integer, parameter_name sysname, parameter_value nvarchar(max). Or name a column in find_values_in of #parameters, and I look for values in it.', 11, 1) WITH NOWAIT;
    RETURN;
END;

DECLARE
    @original_repeats varchar(11) = 'not checked',
    @repeat_rows bigint = NULL,
    @repeat_missing_rows bigint = NULL,
    @repeat_extra_rows bigint = NULL,
    @repeat_counts_differ bigint = NULL,
    @repeat_error nvarchar(2000) = NULL;

/*
Every set of values is a complete test of its own, with its own tags, so with
its own plans. Without #parameters there is one set, and it has no values.
Everything down to the end of the timed rounds is in this loop, not indented.
*/
WHILE @set_id < @set_count
BEGIN
SET @set_id += 1;

TRUNCATE TABLE #cqv_original_results;
TRUNCATE TABLE #cqv_statements_before;

SELECT
    @original_failed = 0,
    @original_rows = NULL,
    @control_caught = 'NO',
    @control_removed_caught = 0,
    @control_added_caught = 0,
    @control_changed = 0,
    @control_changed_caught = NULL,
    @control_order_caught = NULL,
    @control_error = NULL,
    @order_distinct = NULL,
    @original_repeats = 'not checked',
    @repeat_rows = NULL,
    @repeat_missing_rows = NULL,
    @repeat_extra_rows = NULL,
    @repeat_counts_differ = NULL,
    @repeat_error = NULL;

/*
The values are variables of the batch around the variant, so the variant gets
real parameters, and the optimizer sees what is in them
*/
IF @has_parameters = 1
BEGIN
    SELECT
        @parameter_ordinal = 0,
        @parameter_variables = N'',
        @parameter_arguments = N'';

    SELECT
        @parameter_set = s.set_name + N': '
    FROM #cqv_sets AS s
    WHERE s.set_id = @set_id;

    WHILE @parameter_ordinal < @parameter_count
    BEGIN
        SET @parameter_ordinal += 1;

        SELECT
            @parameter_variables +=
                CASE
                    WHEN @parameter_ordinal > 1
                    THEN N','
                    ELSE N''
                END + N'
    @cqv_p' + CONVERT(nvarchar(10), @parameter_ordinal) + N' ' + p.data_type + N' = ' +
                ISNULL(p.value_start + REPLACE(sv.parameter_value, N'''', N'''''') + p.value_end, N'NULL'),
            @parameter_arguments += N',
    @cqv_p' + CONVERT(nvarchar(10), @parameter_ordinal),
            @parameter_set +=
                CASE
                    WHEN @parameter_ordinal > 1
                    THEN N', '
                    ELSE N''
                END +
                p.parameter_name +
                N' = ' +
                ISNULL(LEFT(sv.parameter_value, 100), N'NULL')
        FROM #cqv_parameters AS p
        JOIN #cqv_set_values AS sv
          ON  sv.parameter_name = p.parameter_name
          AND sv.set_id = @set_id
        WHERE p.parameter_ordinal = @parameter_ordinal;
    END;

    SET @run_sql = @use_sql + N'
DECLARE' + @parameter_variables + N';

EXECUTE sys.sp_executesql
    @variant_sql,
    N''' + @parameter_declaration + N'''' + @parameter_arguments + N';';

    INSERT INTO
        #cqv_set_labels
    WITH
        (TABLOCK)
    (
        set_id,
        parameter_set
    )
    VALUES
    (
        @set_id,
        @parameter_set
    );

    SET @parameter_set = LEFT(@parameter_set, 1500);

    RAISERROR(N'Set %i of %i, %s', 0, 1, @set_id, @set_count, @parameter_set) WITH NOWAIT;
END;

SET @variant_cursor =
    CURSOR
    LOCAL
    FAST_FORWARD
FOR
SELECT
    variant_id = TRY_CONVERT(integer, v.variant_id),
    variant_name = ISNULL(v.variant_name, N''),
    v.variant_sql
FROM #variants AS v
ORDER BY
    TRY_CONVERT(integer, v.variant_id);

OPEN @variant_cursor;

FETCH NEXT
FROM @variant_cursor
INTO
    @variant_id,
    @variant_name,
    @variant_sql;

WHILE @@FETCH_STATUS = 0
BEGIN
    RAISERROR(N'Running variant %i: %s', 0, 1, @variant_id, @variant_name) WITH NOWAIT;

    /*
    Text with a syntax error gets no tag, because its error message can quote
    the end of the text. It fails anyway. A plan guide for the text needs the
    exact text of the batch, so that gets no tag either. A tag has no use when
    the plan cache can't be read, and such a login often can't see plan guides.
    With parameters it does have one: it gives every set a plan of its own.
    */
    SELECT
        @syntax_error = 0,
        @plan_guides = 0;

    EXECUTE sys.sp_executesql
        @tag_sql,
        N'@variant_sql nvarchar(max), @syntax_error bigint OUTPUT, @plan_guides bigint OUTPUT',
        @variant_sql,
        @syntax_error OUTPUT,
        @plan_guides OUTPUT;

    /*
    Without a tag the sets would share a plan, so there a plan guide is not used
    */
    IF  @has_parameters = 1
    AND @plan_guides > 0
    BEGIN
        SET @plan_guides = 0;

        RAISERROR(N'Variant %i has a plan guide, and it is not used: every set needs a plan of its own, and that changes the text.', 0, 1, @variant_id) WITH NOWAIT;
    END;

    SET @tag = N'/*cqv ' + CONVERT(nvarchar(36), NEWID()) + N'*/';

    SET @tagged_sql =
        CASE
            WHEN @syntax_error > 0
            OR   @plan_guides > 0
            OR  (
                      @cache_readable = 0
                  AND @has_parameters = 0
                )
            THEN @variant_sql
            ELSE @variant_sql + NCHAR(13) + NCHAR(10) + @tag
        END;

    INSERT INTO
        #cqv_tagged
    WITH
        (TABLOCK)
    (
        set_id,
        variant_id,
        variant_name,
        variant_sql,
        tag,
        started,
        is_recompile,
        has_plan_guide
    )
    VALUES
    (
        @set_id,
        @variant_id,
        @variant_name,
        @tagged_sql,
        @tag,
        SYSDATETIME(),
        0,
        CASE
            WHEN @plan_guides > 0
            THEN 1
            ELSE 0
        END
    );

    SELECT
        @result_rows = NULL,
        @missing_rows = NULL,
        @extra_rows = NULL,
        @counts_differ = NULL,
        @order_differs = NULL,
        @order_matches = 'not checked',
        @types_match = 'not checked',
        @type_differences = NULL;

    BEGIN TRY
        /*
        The untimed run: results go where the comparison can see them
        */
        TRUNCATE TABLE #cqv_variant_results;

        IF @variant_id = @original_id
        BEGIN
            INSERT INTO
                #cqv_original_results
            WITH
                (TABLOCK)
            EXECUTE sys.sp_executesql
                @run_sql,
                N'@variant_sql nvarchar(max)',
                @tagged_sql;

            SELECT
                @original_rows = COUNT_BIG(*)
            FROM #cqv_original_results AS o;

            SET @result_rows = @original_rows;

            /*
            The positive control (#970). A comparison that checks nothing
            reports every variant as a match, so before any variant is
            compared, the comparison has to find three differences it
            was told to find: a copy of the original's results with
            one row removed, a copy with one row added, and a copy with
            one value changed. The added row is a duplicate, which
            EXCEPT can't see, so that one only passes when the counts
            work. Anything that goes
            wrong while running the checks counts as not caught.

            A check is caught when any of the three statements sees it.
            The counts one runs first, and the whole comparison only if
            it did not. The added row can only be seen by the counts.
            */
            IF @original_rows = 0
            BEGIN
                SET @control_caught = 'could not run';
            END;
            ELSE
            BEGIN
                BEGIN TRY
                    SET @sql = @control_copy_sql + N'
DELETE TOP (1)
    cv
FROM #cqv_variant_results AS cv;';

                    EXECUTE sys.sp_executesql
                        @sql;

                    EXECUTE sys.sp_executesql
                        @counts_sql,
                        N'@counts_differ bigint OUTPUT',
                        @counts_differ OUTPUT;

                    SELECT
                        @control_removed_caught =
                            CASE
                                WHEN @counts_differ > 0
                                THEN 1
                                ELSE 0
                            END;

                    IF @control_removed_caught = 0
                    BEGIN
                        EXECUTE sys.sp_executesql
                            @compare_sql,
                            N'@missing_rows bigint OUTPUT, @extra_rows bigint OUTPUT, @counts_differ bigint OUTPUT',
                            @missing_rows OUTPUT,
                            @extra_rows OUTPUT,
                            @counts_differ OUTPUT;

                        SELECT
                            @control_removed_caught =
                                CASE
                                    WHEN @missing_rows > 0
                                    OR   @extra_rows > 0
                                    OR   @counts_differ > 0
                                    THEN 1
                                    ELSE 0
                                END;
                    END;

                    TRUNCATE TABLE #cqv_variant_results;

                    SET @sql = @control_copy_sql + N'
INSERT INTO
    #cqv_variant_results
WITH
    (TABLOCK)
(
    ' + @column_list + N'
)
SELECT TOP (1) ' + @column_list + N'
FROM #cqv_original_results AS o;';

                    EXECUTE sys.sp_executesql
                        @sql;

                    EXECUTE sys.sp_executesql
                        @counts_sql,
                        N'@counts_differ bigint OUTPUT',
                        @counts_differ OUTPUT;

                    SELECT
                        @control_added_caught =
                            CASE
                                WHEN @counts_differ > 0
                                THEN 1
                                ELSE 0
                            END;

                    TRUNCATE TABLE #cqv_variant_results;

                    /*
                    The third check changes a value and leaves the row count alone.
                    A comparison that only counted rows would pass the first two.
                    If every value in the original is NULL there is nothing to
                    change, and this part could not run.
                    */
                    SET @sql = @control_copy_sql + @control_change_sql;

                    EXECUTE sys.sp_executesql
                        @sql,
                        N'@control_changed bit OUTPUT',
                        @control_changed OUTPUT;

                    IF @control_changed = 1
                    BEGIN
                        EXECUTE sys.sp_executesql
                            @counts_sql,
                            N'@counts_differ bigint OUTPUT',
                            @counts_differ OUTPUT;

                        SELECT
                            @control_changed_caught =
                                CASE
                                    WHEN @counts_differ > 0
                                    THEN 1
                                    ELSE 0
                                END;

                        IF @control_changed_caught = 0
                        BEGIN
                            EXECUTE sys.sp_executesql
                                @compare_sql,
                                N'@missing_rows bigint OUTPUT, @extra_rows bigint OUTPUT, @counts_differ bigint OUTPUT',
                                @missing_rows OUTPUT,
                                @extra_rows OUTPUT,
                                @counts_differ OUTPUT;

                            SELECT
                                @control_changed_caught =
                                    CASE
                                        WHEN @missing_rows > 0
                                        OR   @extra_rows > 0
                                        OR   @counts_differ > 0
                                        THEN 1
                                        ELSE 0
                                    END;
                        END;
                    END;

                    /*
                    The fourth check, only with @check_order = 1: the same rows
                    with the first one moved to the end. A copy of the original
                    in its own order would match, so this one has to be reported
                    as a different order. When every row is the same, moving one
                    changes nothing, and this check could not run. The
                    INSERT ... SELECT ... ORDER BY is the one case where SQL
                    Server documents the identity order.
                    */
                    IF @check_order = 1
                    BEGIN
                        TRUNCATE TABLE #cqv_variant_results;

                        SET @sql = N'
INSERT INTO
    #cqv_variant_results
WITH
    (TABLOCK)
(
    ' + @column_list + N'
)
SELECT ' + @column_list + N'
FROM #cqv_original_results AS o
ORDER BY
    CASE
        WHEN o.cqv_arrival =
        (
            SELECT
                MIN(o2.cqv_arrival)
            FROM #cqv_original_results AS o2
        )
        THEN 1
        ELSE 0
    END,
    o.cqv_arrival;';

                        EXECUTE sys.sp_executesql
                            @sql;

                        EXECUTE sys.sp_executesql
                            @order_sql,
                            N'@order_differs bigint OUTPUT, @order_first bigint OUTPUT',
                            @order_differs OUTPUT,
                            @order_first OUTPUT;

                        EXECUTE sys.sp_executesql
                            @order_distinct_sql,
                            N'@order_distinct bigint OUTPUT',
                            @order_distinct OUTPUT;

                        SELECT
                            @control_order_caught =
                                CASE
                                    WHEN @order_differs > 0
                                    THEN 1
                                    WHEN @order_distinct > 1
                                    THEN 0
                                    ELSE NULL
                                END;

                        TRUNCATE TABLE #cqv_variant_results;
                    END;

                    SET @control_caught =
                        CASE
                            WHEN @control_removed_caught = 1
                            AND  @control_added_caught = 1
                            AND  @control_changed_caught = 1
                            AND  ISNULL(@control_order_caught, 1 - @check_order) = 1
                            THEN 'yes'
                            WHEN @control_removed_caught = 1
                            AND  @control_added_caught = 1
                            AND  ISNULL(@control_changed_caught, 1) = 1
                            AND  ISNULL(@control_order_caught, 1) = 1
                            THEN 'could not run'
                            ELSE 'NO'
                        END;
                END TRY
                BEGIN CATCH
                    SELECT
                        @control_caught = 'NO',
                        @control_error = ERROR_MESSAGE();
                END CATCH;

                IF @control_caught = 'NO'
                BEGIN
                    SET @control_error = ISNULL(@control_error, N'the comparison did not report the difference');

                    RAISERROR(N'The check on the comparison failed, so no match from this run can be trusted. %s', 10, 1, @control_error) WITH NOWAIT;
                END;

                SELECT
                    @missing_rows = NULL,
                    @extra_rows = NULL,
                    @counts_differ = NULL,
                    @order_differs = NULL;

                TRUNCATE TABLE #cqv_variant_results;
            END;

            IF @original_rows = 0
            BEGIN
                RAISERROR(N'The original returned no rows, so the check on the comparison could not run.', 10, 1) WITH NOWAIT;
            END;
        END;
        ELSE
        BEGIN
            /*
            The type check (#970). The insert below converts the variant's
            columns to the original's types, which can hide a difference:
            1.5 becomes 1 in an integer column. So the variant's own types
            are described here, mapped the way the original's were, and
            compared by position. A variant that can't be described is
            reported as not checked, with the reason, and keeps its answer
            from the values.
            */
            TRUNCATE TABLE #cqv_variant_types;

            SET @type_error = @original_type_error;

            EXECUTE sys.sp_executesql
                @describe_sql,
                N'@variant_sql nvarchar(max)',
                @variant_sql;

            INSERT INTO
                #cqv_variant_types
            WITH
                (TABLOCK)
            (
                column_ordinal,
                system_type_name,
                collation_name,
                error_message
            )
            SELECT
                d.column_ordinal,
                system_type_name =
                    CASE
                        WHEN d.system_type_name = N'text'
                        THEN N'varchar(max)'
                        WHEN d.system_type_name = N'ntext'
                        THEN N'nvarchar(max)'
                        WHEN d.system_type_name = N'image'
                        THEN N'varbinary(max)'
                        WHEN d.system_type_name = N'timestamp'
                        THEN N'binary(8)'
                        WHEN d.system_type_name LIKE N'numeric(%'
                        THEN STUFF(d.system_type_name, 1, 7, N'decimal')
                        ELSE d.system_type_name
                    END,
                d.collation_name,
                d.error_message
            FROM #cqv_described AS d
            WHERE d.is_hidden = 0
            OR    d.error_message IS NOT NULL;

            SELECT TOP (1)
                @type_error = vt.error_message
            FROM #cqv_variant_types AS vt
            WHERE vt.error_message IS NOT NULL
            ORDER BY
                vt.column_ordinal;

            IF @type_error IS NOT NULL
            BEGIN
                SELECT
                    @types_match = 'not checked',
                    @type_differences = @type_error;
            END;
            ELSE
            BEGIN
                SELECT
                    @type_differences =
                        STUFF
                        (
                            (
                                SELECT
                                    N'; c' +
                                    CONVERT(nvarchar(10), ISNULL(ot.column_ordinal, vt.column_ordinal)) +
                                    N': ' +
                                    CASE
                                        WHEN ot.column_ordinal IS NULL
                                        THEN N'not in the original, ' + vt.system_type_name + N' here'
                                        WHEN vt.column_ordinal IS NULL
                                        THEN ot.system_type_name + N' in the original, not here'
                                        WHEN ot.system_type_name = vt.system_type_name
                                        THEN ot.system_type_name + N' in both, but code page ' +
                                             CONVERT(nvarchar(10), COLLATIONPROPERTY(ot.collation_name, N'CodePage')) +
                                             N' in the original, ' +
                                             CONVERT(nvarchar(10), COLLATIONPROPERTY(vt.collation_name, N'CodePage')) +
                                             N' here'
                                        ELSE ot.system_type_name + N' in the original, ' + vt.system_type_name + N' here'
                                    END
                                FROM #cqv_original_types AS ot
                                FULL JOIN #cqv_variant_types AS vt
                                  ON vt.column_ordinal = ot.column_ordinal
                                WHERE ot.column_ordinal IS NULL
                                OR    vt.column_ordinal IS NULL
                                OR    ot.system_type_name <> vt.system_type_name
                                /*
                                The same char or varchar type in a different code page:
                                the capture converts the variant's text to the original's
                                code page, and characters it doesn't have turn into
                                something else, which can make two different values match.
                                Collation names are not compared: they differ for harmless
                                reasons, and nchar and nvarchar are not code page bound.
                                */
                                OR
                                (
                                    ot.system_type_name = vt.system_type_name
                                    AND
                                    (
                                        ot.system_type_name LIKE N'char(%'
                                        OR  ot.system_type_name LIKE N'varchar(%'
                                    )
                                    AND COLLATIONPROPERTY(ot.collation_name, N'CodePage') <> COLLATIONPROPERTY(vt.collation_name, N'CodePage')
                                )
                                ORDER BY
                                    ISNULL(ot.column_ordinal, vt.column_ordinal)
                                FOR
                                    XML
                                    PATH(N''),
                                    TYPE
                            ).value('(./text())[1]', 'nvarchar(max)'),
                            1,
                            2,
                            N''
                        );

                SET @types_match =
                    CASE
                        WHEN @type_differences IS NOT NULL
                        THEN 'NO'
                        WHEN @types_hidden = 1
                        THEN 'not checked'
                        ELSE 'yes'
                    END;

                IF @types_match = 'not checked'
                BEGIN
                    SET @type_differences = N'the original has a json or vector column, and this client is not told about those types: the server describes them as nvarchar(max) or varchar(max), so they can''t be told apart from that';
                END;

                IF @types_match = 'yes'
                BEGIN
                    SET @type_differences = @list_note;
                END;
            END;

            INSERT INTO
                #cqv_variant_results
            WITH
                (TABLOCK)
            EXECUTE sys.sp_executesql
                @run_sql,
                N'@variant_sql nvarchar(max)',
                @tagged_sql;

            SELECT
                @result_rows = COUNT_BIG(*)
            FROM #cqv_variant_results AS vr;

            EXECUTE sys.sp_executesql
                @compare_sql,
                N'@missing_rows bigint OUTPUT, @extra_rows bigint OUTPUT, @counts_differ bigint OUTPUT',
                @missing_rows OUTPUT,
                @extra_rows OUTPUT,
                @counts_differ OUTPUT;

            /*
            Same rows as a set, same row count: now the order
            */
            IF  @check_order = 1
            AND @missing_rows = 0
            AND @extra_rows = 0
            AND @counts_differ = 0
            AND @result_rows = @original_rows
            BEGIN
                EXECUTE sys.sp_executesql
                    @order_sql,
                    N'@order_differs bigint OUTPUT, @order_first bigint OUTPUT',
                    @order_differs OUTPUT,
                    @order_first OUTPUT;

                SET @order_matches =
                    CASE
                        WHEN @order_differs = 0
                        THEN 'yes'
                        ELSE 'NO'
                    END;
            END;
        END;

        INSERT INTO
            #cqv_results
        WITH
            (TABLOCK)
        (
            set_id,
            variant_id,
            variant_name,
            results_match,
            types_match,
            type_differences,
            result_rows,
            missing_rows,
            extra_rows,
            counts_differ,
            order_matches
        )
        VALUES
        (
            @set_id,
            @variant_id,
            @variant_name,
            CASE
                WHEN @variant_id = @original_id
                THEN 'original'
                WHEN @control_caught = 'NO'
                THEN 'untrusted'
                WHEN @missing_rows = 0
                AND  @extra_rows = 0
                AND  @counts_differ = 0
                AND  @result_rows = @original_rows
                AND  @types_match = 'NO'
                THEN 'types differ'
                WHEN @missing_rows = 0
                AND  @extra_rows = 0
                AND  @counts_differ = 0
                AND  @result_rows = @original_rows
                AND  @order_matches = 'NO'
                THEN 'order differs'
                WHEN @missing_rows = 0
                AND  @extra_rows = 0
                AND  @counts_differ = 0
                AND  @result_rows = @original_rows
                THEN 'yes'
                ELSE 'NO'
            END,
            CASE
                WHEN @variant_id = @original_id
                THEN 'original'
                ELSE @types_match
            END,
            @type_differences,
            @result_rows,
            @missing_rows,
            @extra_rows,
            @counts_differ,
            CASE
                WHEN @variant_id = @original_id
                THEN 'original'
                ELSE @order_matches
            END
        );

        /*
        What the difference is. Nothing in here can change the verdict,
        which is in #cqv_results already.
        */
        SELECT
            @difference_summary = NULL,
            @difference_sample = NULL,
            @difference_verdict = NULL;

        SELECT
            @difference_verdict = r.results_match
        FROM #cqv_results AS r
        WHERE r.set_id = @set_id
        AND   r.variant_id = @variant_id
        AND   r.results_match IN ('NO', 'order differs');

        IF @difference_verdict IS NOT NULL
        BEGIN
            BEGIN TRY
                /*
                Rows that both sides have, with another number of copies
                */
                SELECT
                    @difference_copies = @counts_differ - @missing_rows,
                    @difference_summary =
                        CASE
                            WHEN @difference_verdict = 'order differs'
                            THEN N'The same rows. The order differs from row ' +
                                 CONVERT(nvarchar(20), @order_first) +
                                 N' on.'
                            WHEN @missing_rows = 0
                            AND  @extra_rows = 0
                            THEN N'The same distinct rows, but ' +
                                 CONVERT(nvarchar(20), @counts_differ) +
                                 CASE
                                     WHEN @counts_differ = 1
                                     THEN N' of them comes'
                                     ELSE N' of them come'
                                 END +
                                 N' back a different number of times.'
                            ELSE CASE
                                     WHEN @missing_rows > 0
                                     THEN CONVERT(nvarchar(20), @missing_rows) +
                                          CASE
                                              WHEN @missing_rows = 1
                                              THEN N' row missing'
                                              ELSE N' rows missing'
                                          END
                                     ELSE N''
                                 END +
                                 CASE
                                     WHEN @missing_rows > 0
                                     AND  @extra_rows > 0
                                     THEN N', ' + CONVERT(nvarchar(20), @extra_rows) + N' extra'
                                     WHEN @extra_rows > 0
                                     THEN CONVERT(nvarchar(20), @extra_rows) +
                                          CASE
                                              WHEN @extra_rows = 1
                                              THEN N' row extra'
                                              ELSE N' rows extra'
                                          END
                                     ELSE N''
                                 END +
                                 N'.' +
                                 CASE
                                     WHEN @counts_differ = @missing_rows + 1
                                     THEN N' 1 other row comes back a different number of times.'
                                     WHEN @counts_differ > @missing_rows
                                     THEN N' ' +
                                          CONVERT(nvarchar(20), @counts_differ - @missing_rows) +
                                          N' other rows come back a different number of times.'
                                     ELSE N''
                                 END
                        END;

                /*
                The columns, their names for people, and how a value is shown.
                A name that is there twice, or that the sample uses itself,
                gets its position too.
                */
                IF COL_LENGTH(N'tempdb..#cqv_diff', N'harness_placeholder') IS NOT NULL
                BEGIN
                    TRUNCATE TABLE #cqv_diff_columns;
                    TRUNCATE TABLE #cqv_diff_parts;

                    INSERT INTO
                        #cqv_diff_columns
                    WITH
                        (TABLOCK)
                    (
                        column_ordinal,
                        column_id,
                        display_name,
                        display_value,
                        values_differ,
                        can_ignore
                    )
                    SELECT
                        c.column_ordinal,
                        c.column_id,
                        display_name =
                            COALESCE
                            (
                                NULLIF(n.column_name, N''),
                                CASE
                                    WHEN @list_passed = 1
                                    AND  (@described_columns IS NULL OR @described_columns <> @result_columns)
                                    THEN c.name
                                END,
                                N'column ' + CONVERT(nvarchar(10), c.column_ordinal)
                            ),
                        /*
                        FOR JSON doesn't take every type. Text is cut to 100
                        characters, and the numbers stay numbers. float and real
                        (62, 59) show 17 digits, or a small difference is lost.
                        */
                        display_value =
                            CASE
                                WHEN c.user_type_id <> 255
                                AND  c.system_type_id IN (36, 48, 52, 56, 60, 104, 106, 108, 122, 127)
                                THEN v.part
                                ELSE N'CASE WHEN DATALENGTH(' + s.shown + N') > 200 THEN LEFT(' + s.shown + N', 97) + N''...'' ELSE ' + s.shown + N' END'
                            END,
                        values_differ = 0,
                        can_ignore = 0
                    FROM
                    (
                        SELECT
                            tc.column_id,
                            tc.name,
                            tc.system_type_id,
                            tc.user_type_id,
                            column_ordinal =
                                CONVERT
                                (
                                    integer,
                                    ROW_NUMBER() OVER
                                    (
                                        ORDER BY
                                            tc.column_id
                                    )
                                )
                        FROM tempdb.sys.columns AS tc
                        WHERE tc.object_id = OBJECT_ID(N'tempdb..#cqv_original_results')
                        AND   tc.name <> N'cqv_arrival'
                    ) AS c
                    LEFT JOIN #cqv_original_names AS n
                      ON n.column_ordinal = c.column_ordinal
                    CROSS APPLY
                    (
                        SELECT
                            part = N'x.h' + CONVERT(nvarchar(10), c.column_id)
                    ) AS v
                    CROSS APPLY
                    (
                        SELECT
                            shown =
                                CASE
                                    WHEN c.user_type_id = 255
                                    OR   c.system_type_id IN (167, 175, 231, 239, 241, 244)
                                    THEN v.part
                                    WHEN c.system_type_id = 98
                                    THEN N'(CASE WHEN SQL_VARIANT_PROPERTY(' + v.part + N', ''BaseType'') IN (''binary'', ''varbinary'') THEN CONVERT(nvarchar(max), SUBSTRING(CONVERT(varbinary(8000), ' + v.part + N'), 1, 60), 1)' +
                                         N' WHEN SQL_VARIANT_PROPERTY(' + v.part + N', ''BaseType'') IN (''float'', ''real'') THEN CONVERT(nvarchar(60), CONVERT(float, ' + v.part + N'), 3)' +
                                         N' WHEN SQL_VARIANT_PROPERTY(' + v.part + N', ''BaseType'') IN (''date'', ''time'', ''datetime'', ''smalldatetime'', ''datetime2'', ''datetimeoffset'') THEN CONVERT(nvarchar(max), ' + v.part + N', 121)' +
                                         N' ELSE CONVERT(nvarchar(max), ' + v.part + N') END + N'' ('' + CONVERT(nvarchar(128), SQL_VARIANT_PROPERTY(' + v.part + N', ''BaseType'')) + N'')'')'
                                    WHEN c.user_type_id IN (128, 129, 130)
                                    THEN N'CONVERT(nvarchar(max), CONVERT(' + TYPE_NAME(c.user_type_id) + N', ' + v.part + N'))'
                                    WHEN c.system_type_id IN (165, 173, 240)
                                    THEN N'CONVERT(nvarchar(max), SUBSTRING(' + v.part + N', 1, 60), 1)'
                                    WHEN c.system_type_id IN (59, 62)
                                    THEN N'CONVERT(nvarchar(60), ' + v.part + N', 3)' /*nvarchar(max) fails for a negative number (Msg 8115)*/
                                    WHEN c.system_type_id IN (40, 41, 42, 43, 58, 61)
                                    THEN N'CONVERT(nvarchar(max), ' + v.part + N', 121)'
                                    ELSE N'CONVERT(nvarchar(max), ' + v.part + N')'
                                END
                    ) AS s;

                    UPDATE
                        dc
                    SET
                        dc.display_name =
                            LEFT(dc.display_name, 100) +
                            N' (column ' +
                            CONVERT(nvarchar(10), dc.column_ordinal) +
                            N')'
                    FROM #cqv_diff_columns AS dc
                    WHERE dc.display_name IN (N'side', N'row', N'original_copies', N'variant_copies')
                    OR EXISTS
                    (
                        SELECT
                            1/0
                        FROM #cqv_diff_columns AS dc2
                        WHERE dc2.display_name = dc.display_name
                        AND   dc2.column_ordinal <> dc.column_ordinal
                    );

                    SELECT
                        @difference_column_count = COUNT_BIG(*)
                    FROM #cqv_diff_columns AS dc;

                    /*
                    The shape of #cqv_diff, only when the columns are looked for
                    */
                    IF @difference_column_count <= @difference_column_limit
                    BEGIN
                        INSERT INTO
                            #cqv_diff_parts
                        WITH
                            (TABLOCK)
                        (
                            part_ordinal,
                            part_name,
                            column_id,
                            part_type
                        )
                        SELECT
                            d.column_ordinal,
                            d.name,
                            column_id = CONVERT(integer, SUBSTRING(d.name, 2, CHARINDEX(N'_', d.name + N'_') - 2)),
                            part_type = d.system_type_name + ISNULL(N' COLLATE ' + d.collation_name, N'') + N' NULL'
                        FROM sys.dm_exec_describe_first_result_set(N'SELECT ' + @compare_select + N' FROM #cqv_original_results AS ro', NULL, 0) AS d;

                        SELECT
                            @difference_sql =
                                N'ALTER TABLE #cqv_diff ADD ' +
                                STUFF
                                (
                                    (
                                        SELECT
                                            N', ' + dp.part_name + N' ' + dp.part_type
                                        FROM #cqv_diff_parts AS dp
                                        ORDER BY
                                            dp.part_ordinal
                                        FOR
                                            XML
                                            PATH(N''),
                                            TYPE
                                    ).value('(./text())[1]', 'nvarchar(max)'),
                                    1,
                                    2,
                                    N''
                                ) +
                                N'; ALTER TABLE #cqv_diff DROP COLUMN harness_placeholder;';

                        EXECUTE sys.sp_executesql
                            @difference_sql;
                    END;
                END;

                SELECT
                    @difference_columns =
                        (
                            SELECT
                                N',
        ' + QUOTENAME(dc.display_name) + N' = ' + dc.display_value
                            FROM #cqv_diff_columns AS dc
                            ORDER BY
                                dc.column_ordinal
                            FOR
                                XML
                                PATH(N''),
                                TYPE
                        ).value('(./text())[1]', 'nvarchar(max)');

                IF @difference_verdict = 'order differs'
                BEGIN
                    SET @difference_sql = N'
SET @difference_sample =
(
    SELECT
        x.side,
        x.[row]' + @difference_columns + N'
    FROM
    (
        SELECT
            side = N''original'',
            [row] = ro.cqv_arrival,
            ' + @compare_select + N'
        FROM #cqv_original_results AS ro
        WHERE ro.cqv_arrival = @order_first

        UNION ALL

        SELECT
            side = N''variant'',
            [row] = rv.cqv_arrival,
            ' + @compare_select + N'
        FROM #cqv_variant_results AS rv
        WHERE rv.cqv_arrival = @order_first
    ) AS x
    ORDER BY
        x.side
    FOR
        JSON
        AUTO,
        INCLUDE_NULL_VALUES
);';
                END;
                ELSE
                BEGIN
                    /*
                    Grouping both sides together, with a count for each, treats
                    NULLs as equal and keeps the copies, like the comparison.
                    */
                    SELECT
                        @difference_sort = N'(SELECT NULL)',
                        @difference_source = N'
        SELECT
            original_copies = SUM(b.in_original),
            variant_copies = SUM(b.in_variant),
            ' + @compare_names + N'
        FROM
        (
            SELECT
                in_original = CONVERT(bigint, 1),
                in_variant = CONVERT(bigint, 0),
                ' + @compare_select + N'
            FROM #cqv_original_results AS ro

            UNION ALL

            SELECT
                in_original = CONVERT(bigint, 0),
                in_variant = CONVERT(bigint, 1),
                ' + @compare_select + N'
            FROM #cqv_variant_results AS rv
        ) AS b
        GROUP BY
            ' + @compare_names + N'
        HAVING
            SUM(b.in_original) <> SUM(b.in_variant)',
                        @difference_small =
                            CASE
                                WHEN @missing_rows <= @difference_row_limit
                                AND  @extra_rows <= @difference_row_limit
                                AND  @difference_copies <= @difference_row_limit
                                AND  @difference_column_count <= @difference_column_limit
                                THEN 1
                                ELSE 0
                            END;

                    IF @difference_small = 1
                    BEGIN
                        SET @difference_sql = N'
TRUNCATE TABLE #cqv_diff;

INSERT INTO
    #cqv_diff
WITH
    (TABLOCK)
(
    original_copies,
    variant_copies,
    ' + @compare_names + N'
)' + @difference_source + N';

SET @difference_rows = ROWCOUNT_BIG();';

                        EXECUTE sys.sp_executesql
                            @difference_sql,
                            N'@difference_rows bigint OUTPUT',
                            @difference_rows OUTPUT;

                        SELECT
                            @difference_source = N'
        SELECT
            cd.*
        FROM #cqv_diff AS cd',
                            @difference_sort = @compare_names;
                    END;

                    UPDATE
                        dc
                    SET
                        dc.values_differ = 0,
                        dc.can_ignore = 0
                    FROM #cqv_diff_columns AS dc;

                    /*
                    With another number of rows, the rest can't be equal
                    whichever columns are left out.
                    */
                    IF  @result_rows <> @original_rows
                    AND @missing_rows > 0
                    AND @extra_rows > 0
                    BEGIN
                        SET @difference_summary += N' The number of rows differs too, so I did not look for the columns.';
                    END;

                    IF  @result_rows = @original_rows
                    AND @missing_rows + @extra_rows > 0
                    AND @difference_column_count > 1
                    BEGIN
                        IF @difference_column_count > @difference_column_limit
                        BEGIN
                            SET @difference_summary += N' I did not look for the columns, because there are more than 100.';
                        END;
                        ELSE IF @difference_small = 0
                        BEGIN
                            SET @difference_summary += N' I did not look for the columns, because more than 100,000 rows differ.';
                        END;
                        ELSE
                        BEGIN
                            /*
                            Which columns have other values. The first pass reads
                            #cqv_diff once: when the checksums of a column don't add
                            up to the same number, its values differ. Equal sums prove
                            nothing, so if the rest is not equal without those
                            columns, the second pass groups by every other column.
                            float, real and sql_variant (62, 59, 98) are left to that
                            pass, because equal values (0 and -0) can have another
                            checksum.
                            */
                            SET @difference_pass = 1;

                            WHILE @difference_pass <= 2
                            BEGIN
                                IF @difference_pass = 1
                                BEGIN
                                    SELECT
                                        @difference_sql = N'
SELECT
    @difference_differs = N'',''' +
                                            ISNULL
                                            (
                                                (
                                                    SELECT
                                                        N' +
        CASE WHEN SUM(CONVERT(bigint, CHECKSUM(' +
                                                        STUFF
                                                        (
                                                            (
                                                                SELECT
                                                                    N', cd.' + dp.part_name
                                                                FROM #cqv_diff_parts AS dp
                                                                WHERE dp.column_id = dc.column_id
                                                                ORDER BY
                                                                    dp.part_ordinal
                                                                FOR
                                                                    XML
                                                                    PATH(N''),
                                                                    TYPE
                                                            ).value('(./text())[1]', 'nvarchar(max)'),
                                                            1,
                                                            2,
                                                            N''
                                                        ) +
                                                        N')) * (cd.original_copies - cd.variant_copies)) <> 0 THEN N''' +
                                                        CONVERT(nvarchar(10), dc.column_ordinal) +
                                                        N','' ELSE N'''' END'
                                                    FROM #cqv_diff_columns AS dc
                                                    JOIN tempdb.sys.columns AS c
                                                      ON c.column_id = dc.column_id
                                                    WHERE c.object_id = OBJECT_ID(N'tempdb..#cqv_original_results')
                                                    AND   c.system_type_id NOT IN (59, 62, 98)
                                                    ORDER BY
                                                        dc.column_ordinal
                                                    FOR
                                                        XML
                                                        PATH(N''),
                                                        TYPE
                                                ).value('(./text())[1]', 'nvarchar(max)'),
                                                N''
                                            ) + N'
FROM #cqv_diff AS cd;';

                                    EXECUTE sys.sp_executesql
                                        @difference_sql,
                                        N'@difference_differs nvarchar(max) OUTPUT',
                                        @difference_differs OUTPUT;

                                    UPDATE
                                        dc
                                    SET
                                        dc.values_differ = 1
                                    FROM #cqv_diff_columns AS dc
                                    WHERE CHARINDEX(N',' + CONVERT(nvarchar(10), dc.column_ordinal) + N',', @difference_differs) > 0;
                                END;
                                ELSE
                                BEGIN
                                    SELECT
                                        @difference_ordinal = ISNULL(MIN(dc.column_ordinal), @difference_column_count + 1)
                                    FROM #cqv_diff_columns AS dc
                                    WHERE dc.values_differ = 0;

                                    WHILE @difference_ordinal <= @difference_column_count
                                    BEGIN
                                        SELECT
                                            @difference_sql = N'
        SET @difference_found = 0;

        IF EXISTS
        (
            SELECT
                1/0
            FROM #cqv_diff AS cd
            GROUP BY
                ' +
                                                STUFF
                                                (
                                                    (
                                                        SELECT
                                                            N', cd.' + dp.part_name
                                                        FROM #cqv_diff_parts AS dp
                                                        JOIN #cqv_diff_columns AS dc
                                                          ON dc.column_id = dp.column_id
                                                        WHERE dc.column_ordinal = @difference_ordinal
                                                        ORDER BY
                                                            dp.part_ordinal
                                                        FOR
                                                            XML
                                                            PATH(N''),
                                                            TYPE
                                                    ).value('(./text())[1]', 'nvarchar(max)'),
                                                    1,
                                                    2,
                                                    N''
                                                ) + N'
            HAVING
                SUM(cd.original_copies) <> SUM(cd.variant_copies)
        )
        BEGIN
            SET @difference_found = 1;
        END;';

                                        EXECUTE sys.sp_executesql
                                            @difference_sql,
                                            N'@difference_found bit OUTPUT',
                                            @difference_found OUTPUT;

                                        UPDATE
                                            dc
                                        SET
                                            dc.values_differ = @difference_found
                                        FROM #cqv_diff_columns AS dc
                                        WHERE dc.column_ordinal = @difference_ordinal;

                                        SELECT
                                            @difference_ordinal = ISNULL(MIN(dc.column_ordinal), @difference_column_count + 1)
                                        FROM #cqv_diff_columns AS dc
                                        WHERE dc.column_ordinal > @difference_ordinal
                                        AND   dc.values_differ = 0;
                                    END;
                                END;

                                SELECT
                                    @difference_value_columns = COUNT_BIG(*)
                                FROM #cqv_diff_columns AS dc
                                WHERE dc.values_differ = 1;

                                /*
                                Leave out the columns with other values, all at once, or
                                every column in turn when no column has other values:
                                then values moved between rows.
                                */
                                SET @difference_ordinal =
                                    CASE
                                        WHEN @difference_value_columns = @difference_column_count
                                        THEN @difference_column_count + 1
                                        WHEN @difference_value_columns = 0
                                        AND  @difference_pass = 1
                                        THEN @difference_column_count + 1
                                        WHEN @difference_value_columns = 0
                                        AND  @difference_rows * @difference_column_count * @difference_column_count > @difference_work_limit
                                        THEN @difference_column_count + 1
                                        WHEN @difference_value_columns > 0
                                        THEN @difference_column_count
                                        ELSE 1
                                    END;

                                WHILE @difference_ordinal <= @difference_column_count
                                BEGIN
                                    SELECT
                                        @difference_sql = N'
    SET @difference_found = 1;

    IF EXISTS
    (
        SELECT
            1/0
        FROM #cqv_diff AS cd
        GROUP BY
            ' +
                                            STUFF
                                            (
                                                (
                                                    SELECT
                                                        N', cd.' + dp.part_name
                                                    FROM #cqv_diff_parts AS dp
                                                    JOIN #cqv_diff_columns AS dc
                                                      ON dc.column_id = dp.column_id
                                                    WHERE dc.values_differ = 0
                                                    AND
                                                    (
                                                         @difference_value_columns > 0
                                                      OR dc.column_ordinal <> @difference_ordinal
                                                    )
                                                    ORDER BY
                                                        dp.part_ordinal
                                                    FOR
                                                        XML
                                                        PATH(N''),
                                                        TYPE
                                                ).value('(./text())[1]', 'nvarchar(max)'),
                                                1,
                                                2,
                                                N''
                                            ) + N'
        HAVING
            SUM(cd.original_copies) <> SUM(cd.variant_copies)
    )
    BEGIN
        SET @difference_found = 0;
    END;';

                                    EXECUTE sys.sp_executesql
                                        @difference_sql,
                                        N'@difference_found bit OUTPUT',
                                        @difference_found OUTPUT;

                                    UPDATE
                                        dc
                                    SET
                                        dc.can_ignore = 1
                                    FROM #cqv_diff_columns AS dc
                                    WHERE @difference_found = 1
                                    AND
                                    (
                                         dc.values_differ = 1
                                      OR
                                      (
                                          @difference_value_columns = 0
                                          AND dc.column_ordinal = @difference_ordinal
                                      )
                                    );

                                    SET @difference_ordinal += 1;
                                END;

                                SET @difference_pass =
                                    CASE
                                        WHEN @difference_value_columns = @difference_column_count
                                        OR EXISTS
                                        (
                                            SELECT
                                                1/0
                                            FROM #cqv_diff_columns AS dc
                                            WHERE dc.can_ignore = 1
                                        )
                                        THEN 3
                                        ELSE @difference_pass + 1
                                    END;
                            END;

                            /*
                            The names, at most five: the columns that can be left
                            out, or else the ones with other values.
                            */
                            SELECT
                                @difference_found = ISNULL(MAX(CONVERT(integer, dc.can_ignore)), 0)
                            FROM #cqv_diff_columns AS dc;

                            SELECT
                                @difference_ordinal = COUNT_BIG(*)
                            FROM #cqv_diff_columns AS dc
                            WHERE (@difference_found = 1 AND dc.can_ignore = 1)
                            OR    (@difference_found = 0 AND dc.values_differ = 1);

                            SELECT
                                @difference_names =
                                    STUFF
                                    (
                                        (
                                            SELECT TOP (5)
                                                CASE
                                                    WHEN @difference_value_columns = 0
                                                    THEN N' or '
                                                    ELSE N', '
                                                END +
                                                dc.display_name
                                            FROM #cqv_diff_columns AS dc
                                            WHERE (@difference_found = 1 AND dc.can_ignore = 1)
                                            OR    (@difference_found = 0 AND dc.values_differ = 1)
                                            ORDER BY
                                                dc.column_ordinal
                                            FOR
                                                XML
                                                PATH(N''),
                                                TYPE
                                        ).value('(./text())[1]', 'nvarchar(max)'),
                                        1,
                                        CASE
                                            WHEN @difference_value_columns = 0
                                            THEN 4
                                            ELSE 2
                                        END,
                                        N''
                                    ) +
                                    CASE
                                        WHEN @difference_ordinal > 5
                                        THEN CASE
                                                 WHEN @difference_value_columns = 0
                                                 THEN N' or one of '
                                                 ELSE N' and '
                                             END +
                                             CONVERT(nvarchar(10), @difference_ordinal - 5) +
                                             N' more'
                                        ELSE N''
                                    END;

                            SET @difference_summary +=
                                CASE
                                    WHEN @difference_found = 1
                                    THEN N' All rows match if you ignore ' + @difference_names + N'.'
                                    WHEN @difference_value_columns = 0
                                    AND  @difference_rows * @difference_column_count * @difference_column_count > @difference_work_limit
                                    THEN N' Every column has the same values, but in other rows. There are too many to look for a column to ignore.'
                                    WHEN @difference_value_columns = 0
                                    THEN N' Every column has the same values, but in other rows.'
                                    WHEN @difference_value_columns = @difference_column_count
                                    THEN N' Several columns differ.'
                                    WHEN @difference_value_columns = 1
                                    THEN N' Several columns differ. Only ' + @difference_names + N' has other values, and values moved between rows too.'
                                    ELSE N' Several columns differ: ' + @difference_names + N'.'
                                END;

                            /*
                            Sorted by the other columns first, a missing row and its
                            extra partner are at the same place in the sample.
                            */
                            IF @difference_found = 1
                            BEGIN
                                SELECT TOP (1)
                                    @difference_ordinal = dc.column_ordinal
                                FROM #cqv_diff_columns AS dc
                                WHERE dc.can_ignore = 1
                                ORDER BY
                                    dc.column_ordinal;

                                SELECT
                                    @difference_sort =
                                        STUFF
                                        (
                                            (
                                                SELECT
                                                    N', ' + dp.part_name
                                                FROM #cqv_diff_parts AS dp
                                                JOIN #cqv_diff_columns AS dc
                                                  ON dc.column_id = dp.column_id
                                                ORDER BY
                                                    CASE
                                                        WHEN dc.values_differ = 1
                                                        OR
                                                        (
                                                            @difference_value_columns = 0
                                                            AND dc.column_ordinal = @difference_ordinal
                                                        )
                                                        THEN 1
                                                        ELSE 0
                                                    END,
                                                    dp.part_ordinal
                                                FOR
                                                    XML
                                                    PATH(N''),
                                                    TYPE
                                            ).value('(./text())[1]', 'nvarchar(max)'),
                                            1,
                                            2,
                                            N''
                                        );
                            END;
                        END;
                    END;

                    SET @difference_sql = N'
SET @difference_sample =
(
    SELECT
        ' +
                        CASE
                            WHEN @missing_rows + @extra_rows > 0
                            THEN N'x.side'
                            ELSE N'x.original_copies,
        x.variant_copies'
                        END +
                        @difference_columns + N'
    FROM
    (' +
                        STUFF
                        (
                            (
                                SELECT
                                    N'

        UNION ALL
' + N'
        SELECT
            t.*
        FROM
        (
            SELECT TOP (3)
                side = N''' + s.side + N''',
                side_order = ' + CONVERT(nvarchar(10), s.side_order) + N',
                side_row = ROW_NUMBER() OVER (ORDER BY ' + @difference_sort + N'),
                d.*
            FROM
            (' + @difference_source + N'
            ) AS d
            WHERE ' + s.side_filter + N'
            ORDER BY
                side_row
        ) AS t'
                                FROM
                                (
                                    VALUES
                                        (1, N'missing', N'd.variant_copies = 0', @missing_rows),
                                        (2, N'extra', N'd.original_copies = 0', @extra_rows),
                                        (3, N'copies', N'd.original_copies > 0 AND d.variant_copies > 0', CASE WHEN @missing_rows + @extra_rows = 0 THEN @counts_differ ELSE 0 END)
                                ) AS s (side_order, side, side_filter, side_rows)
                                WHERE s.side_rows > 0
                                ORDER BY
                                    s.side_order
                                FOR
                                    XML
                                    PATH(N''),
                                    TYPE
                            ).value('(./text())[1]', 'nvarchar(max)'),
                            1,
                            LEN(N'

        UNION ALL'),
                            N''
                        ) + N'
    ) AS x
    ORDER BY
        x.side_order,
        x.side_row
    FOR
        JSON
        AUTO,
        INCLUDE_NULL_VALUES
);';
                END;

                IF @debug = 1
                BEGIN
                    EXECUTE sys.sp_executesql
                        @print_sql,
                        N'@text nvarchar(max)',
                        @difference_sql;
                END;

                EXECUTE sys.sp_executesql
                    @difference_sql,
                    N'@order_first bigint, @difference_sample nvarchar(max) OUTPUT',
                    @order_first,
                    @difference_sample OUTPUT;
            END TRY
            BEGIN CATCH
                SELECT
                    @difference_sample = NULL,
                    @difference_summary =
                        LEFT
                        (
                            ISNULL(@difference_summary + N' ', N'') +
                            N'The difference could not be described: ' +
                            ERROR_MESSAGE(),
                            4000
                        );
            END CATCH;

            UPDATE
                r
            SET
                r.difference_summary = @difference_summary,
                r.difference_sample = @difference_sample
            FROM #cqv_results AS r
            WHERE r.set_id = @set_id
            AND   r.variant_id = @variant_id;

            TRUNCATE TABLE #cqv_diff;
        END;
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0
        BEGIN
            ROLLBACK;
        END;

        /*
        A variant that errors gets reported, and the rest still run. Type
        differences found before the error stay: rows that do not fit the
        original's columns fail here too, and the differences say why.
        An original that errors means there's nothing to compare to.
        */
        IF @variant_id = @original_id
        BEGIN
            /*
            A client that is not told about json gets a json column described
            as nvarchar(max) or varchar(max), so that is what the capture column
            is, and json does not convert to it on its own (Msg 257).
            */
            IF  ERROR_NUMBER() = 257
            AND ERROR_MESSAGE() LIKE N'%json%varchar%'
            BEGIN
                SET @capture_error = ERROR_MESSAGE();

                RAISERROR(N'The original returns a json column that could not be captured: the column it goes into is nvarchar(max) or varchar(max), which is what the server calls a json column for a client that is not told about the json type. Pass the columns in @result_columns, with that column as json, e.g. N''id integer NULL, document json NULL''. The error was: %s', 11, 1, @capture_error) WITH NOWAIT;
                RETURN;
            END;

            IF @has_parameters = 0
            BEGIN
                THROW;
            END;

            SELECT
                @original_failed = 1,
                @control_caught = 'could not run';
        END;

        DELETE
            r
        FROM #cqv_results AS r
        WHERE r.set_id = @set_id
        AND   r.variant_id = @variant_id;

        DELETE
            t
        FROM #cqv_timings AS t
        WHERE t.set_id = @set_id
        AND   t.variant_id = @variant_id;

        DELETE
            w
        FROM #cqv_waits AS w
        WHERE w.set_id = @set_id
        AND   w.variant_id = @variant_id;

        INSERT INTO
            #cqv_results
        WITH
            (TABLOCK)
        (
            set_id,
            variant_id,
            variant_name,
            results_match,
            types_match,
            type_differences,
            order_matches,
            error_message
        )
        VALUES
        (
            @set_id,
            @variant_id,
            @variant_name,
            'error',
            CASE
                WHEN @types_match = 'NO'
                THEN 'NO'
                ELSE 'not checked'
            END,
            CASE
                WHEN @types_match = 'NO'
                THEN @type_differences
                ELSE N'the variant failed, see error_message'
            END,
            'not checked',
            ERROR_MESSAGE()
        );
    END CATCH;

    IF @original_failed = 1
    BEGIN
        BREAK;
    END;

    FETCH NEXT
    FROM @variant_cursor
    INTO
        @variant_id,
        @variant_name,
        @variant_sql;
END;

/*
The timed runs, in rounds: each round runs every variant that did not fail
once, and starts with another one, so a busy moment on the server does not
hit one variant only. Round 0 runs nothing. It reads what the plan cache has
for the untimed runs, so that the first timed run can be told apart from them.
*/
UPDATE
    ct
SET
    ct.run_position = x.run_position
FROM #cqv_tagged AS ct
JOIN
(
    SELECT
        r.variant_id,
        run_position =
            ROW_NUMBER() OVER
            (
                ORDER BY
                    r.variant_id
            )
    FROM #cqv_results AS r
    WHERE r.set_id = @set_id
    AND   r.results_match <> 'error'
) AS x
  ON x.variant_id = ct.variant_id
WHERE ct.set_id = @set_id;

SELECT
    @runnable = COUNT_BIG(*)
FROM #cqv_tagged AS ct
WHERE ct.set_id = @set_id
AND   ct.run_position IS NOT NULL;

/*
No rounds for a set that the original failed for
*/
SET @run =
    CASE
        WHEN @original_failed = 1
        THEN @runs + 1
        ELSE 0
    END;

WHILE @run <= @runs
BEGIN
    IF @run > 0
    BEGIN
        RAISERROR(N'Timed round %i of %i', 0, 1, @run, @runs) WITH NOWAIT;
    END;

    SET @position = 0;

    WHILE @position < @runnable
    BEGIN
        SET @variant_id = NULL;

        SELECT
            @variant_id = ct.variant_id,
            @variant_name = ct.variant_name,
            @tagged_sql = ct.variant_sql,
            @tag = ct.tag,
            @plan_handle = ct.plan_handle,
            @is_parameterized = ct.is_parameterized,
            @shell_searched = ct.shell_searched,
            @searched_since = ct.started
        FROM #cqv_tagged AS ct
        WHERE ct.set_id = @set_id
        AND   ct.run_position = (@run + @runnable - 1 + @position) % @runnable + 1
        AND   NOT EXISTS
        (
            SELECT
                1/0
            FROM #cqv_results AS r
            WHERE r.set_id = ct.set_id
            AND   r.variant_id = ct.variant_id
            AND   r.results_match = 'error'
        );

        SET @position += 1;

        /*
        It failed in an earlier round
        */
        IF @variant_id IS NULL
        BEGIN
            CONTINUE;
        END;

        BEGIN TRY
            /*
            Another query can use a parameterized plan too, so read its numbers
            again right before the run. When the plan was compiled again, an
            earlier variant can have the new one already, so read those too.
            */
            IF  @run > 0
            AND @is_parameterized = 1
            AND @cache_readable = 1
            BEGIN
                BEGIN TRY
                    DELETE
                        sb
                    FROM #cqv_statements_before AS sb
                    WHERE sb.variant_id = @variant_id;

                    INSERT INTO
                        #cqv_statements_before
                    WITH
                        (TABLOCK)
                    (
                        variant_id,
                        plan_handle,
                        sql_handle,
                        statement_start_offset,
                        statement_end_offset,
                        plan_generation_num,
                        creation_time,
                        execution_count,
                        total_worker_time,
                        total_elapsed_time
                    )
                    SELECT
                        @variant_id,
                        deqs.plan_handle,
                        deqs.sql_handle,
                        deqs.statement_start_offset,
                        deqs.statement_end_offset,
                        deqs.plan_generation_num,
                        deqs.creation_time,
                        deqs.execution_count,
                        deqs.total_worker_time,
                        deqs.total_elapsed_time
                    FROM sys.dm_exec_query_stats AS deqs
                    WHERE EXISTS
                    (
                        SELECT
                            1/0
                        FROM #cqv_tagged AS ct
                        WHERE ct.plan_handle = deqs.plan_handle
                        AND   ct.is_parameterized = 1
                    );
                END TRY
                BEGIN CATCH
                    SET @cache_error = ERROR_MESSAGE();
                END CATCH;
            END;

            /*
            Everything lands in #cqv_variant_results, the original included,
            so every variant pays the same cost for the insert. CPU comes from
            this session's own request, and the clock is read in the same batch.
            */
            IF @run > 0
            BEGIN
                TRUNCATE TABLE #cqv_variant_results;

                /*
                The waits before the run. Outside the clock, next to the CPU read.
                */
                IF @waits_readable = 1
                BEGIN
                    TRUNCATE TABLE #cqv_waits_before;

                    INSERT INTO
                        #cqv_waits_before
                    WITH
                        (TABLOCK)
                    (
                        wait_type,
                        waiting_tasks_count,
                        wait_time_ms,
                        signal_wait_time_ms
                    )
                    SELECT
                        dews.wait_type,
                        dews.waiting_tasks_count,
                        dews.wait_time_ms,
                        dews.signal_wait_time_ms
                    FROM sys.dm_exec_session_wait_stats AS dews
                    WHERE dews.session_id = @@SPID;
                END;

                SELECT
                    @cpu_before = der.cpu_time
                FROM sys.dm_exec_requests AS der
                WHERE der.session_id = @@SPID;

                SET @run_order += 1;
                SET @start_time = SYSDATETIME();

                INSERT INTO
                    #cqv_variant_results
                WITH
                    (TABLOCK)
                EXECUTE sys.sp_executesql
                    @run_sql,
                    N'@variant_sql nvarchar(max)',
                    @tagged_sql;

                SET @end_time = SYSDATETIME();

                SELECT
                    @cpu_after = der.cpu_time
                FROM sys.dm_exec_requests AS der
                WHERE der.session_id = @@SPID;

                /*
                The waits after the run, and the difference per wait type,
                kept with the variant and the run. Idle types are left out.
                */
                IF @waits_readable = 1
                BEGIN
                    TRUNCATE TABLE #cqv_waits_after;

                    INSERT INTO
                        #cqv_waits_after
                    WITH
                        (TABLOCK)
                    (
                        wait_type,
                        waiting_tasks_count,
                        wait_time_ms,
                        signal_wait_time_ms
                    )
                    SELECT
                        dews.wait_type,
                        dews.waiting_tasks_count,
                        dews.wait_time_ms,
                        dews.signal_wait_time_ms
                    FROM sys.dm_exec_session_wait_stats AS dews
                    WHERE dews.session_id = @@SPID;

                    INSERT INTO
                        #cqv_waits
                    WITH
                        (TABLOCK)
                    (
                        set_id,
                        variant_id,
                        run,
                        wait_type,
                        waiting_tasks_count,
                        wait_time_ms,
                        signal_wait_time_ms
                    )
                    SELECT
                        @set_id,
                        @variant_id,
                        @run,
                        wa.wait_type,
                        waiting_tasks_count = wa.waiting_tasks_count - ISNULL(wb.waiting_tasks_count, 0),
                        wait_time_ms = wa.wait_time_ms - ISNULL(wb.wait_time_ms, 0),
                        signal_wait_time_ms = wa.signal_wait_time_ms - ISNULL(wb.signal_wait_time_ms, 0)
                    FROM #cqv_waits_after AS wa
                    LEFT JOIN #cqv_waits_before AS wb
                      ON wb.wait_type = wa.wait_type
                    WHERE wa.wait_time_ms > ISNULL(wb.wait_time_ms, 0)
                    AND NOT EXISTS
                    (
                        SELECT
                            1/0
                        FROM #cqv_ignored_waits AS iw
                        WHERE wa.wait_type LIKE iw.wait_pattern
                    );
                END;

                INSERT INTO
                    #cqv_timings
                WITH
                    (TABLOCK)
                (
                    set_id,
                    variant_id,
                    run,
                    cpu_ms,
                    duration_ms,
                    run_order,
                    is_partial
                )
                VALUES
                (
                    @set_id,
                    @variant_id,
                    @run,
                    @cpu_after - @cpu_before,
                    DATEDIFF_BIG(MICROSECOND, @start_time, @end_time) / 1000.0,
                    @run_order,
                    0
                );
            END;

            /*
            What the plan cache says about the run, outside the clock
            */
            IF @cache_readable = 1
            BEGIN
                BEGIN TRY
                    TRUNCATE TABLE #cqv_statements_after;

                    /*
                    The first pass reads the plan that the last run used. If that
                    one did not run this time, the second pass looks for the tag
                    in the text of the plans that ran since this run started.
                    */
                    IF @run > 0
                    BEGIN
                        SET @searched_since = @start_time;
                    END;

                    SET @shell_again = 0;

                    WHILE 1 = 1
                    BEGIN
                        IF @plan_handle IS NULL
                        BEGIN
                            TRUNCATE TABLE #cqv_handles;
                            TRUNCATE TABLE #cqv_statements_after;

                            INSERT INTO
                                #cqv_handles
                            WITH
                                (TABLOCK)
                            (
                                plan_handle,
                                sql_handle
                            )
                            SELECT DISTINCT
                                deqs.plan_handle,
                                deqs.sql_handle
                            FROM sys.dm_exec_query_stats AS deqs
                            WHERE deqs.last_execution_time >= DATEADD(SECOND, -1, @searched_since);

                            SELECT TOP (1)
                                @plan_handle = h.plan_handle
                            FROM #cqv_handles AS h
                            CROSS APPLY sys.dm_exec_sql_text(h.sql_handle) AS dest
                            WHERE RIGHT(dest.text, LEN(@tag)) = @tag COLLATE Latin1_General_100_BIN2;

                            /*
                            SQL Server can replace the values of a query with parameters.
                            The numbers are then with the parameterized plan, and the text
                            with the tag only has a shell that points to it. This reads the
                            text of every ad hoc plan, so it is done once for a variant. A
                            batch with more statements is left out: its sum can't be checked.

                            A parameter sensitive plan (SQL Server 2022 and later) is much
                            the same. The text with the tag has a plan that only picks one
                            of a few others, and those have a text without the tag. The one
                            that ran last is the one that this run used.
                            */
                            IF  @plan_handle IS NULL
                            AND @shell_searched = 0
                            BEGIN
                                SET @shell_searched = 1;

                                TRUNCATE TABLE #cqv_handles;

                                INSERT INTO
                                    #cqv_handles
                                WITH
                                    (TABLOCK)
                                (
                                    plan_handle,
                                    sql_handle
                                )
                                SELECT TOP (1)
                                    decp.plan_handle,
                                    decp.plan_handle
                                FROM sys.dm_exec_cached_plans AS decp
                                CROSS APPLY sys.dm_exec_sql_text(decp.plan_handle) AS dest
                                WHERE decp.objtype IN (N'Adhoc', N'Prepared')
                                AND   RIGHT(dest.text, LEN(@tag)) = @tag COLLATE Latin1_General_100_BIN2;

                                WITH
                                    XMLNAMESPACES
                                (
                                    DEFAULT 'http://schemas.microsoft.com/sqlserver/2004/07/showplan'
                                )
                                SELECT
                                    @plan_handle =
                                        CONVERT
                                        (
                                            varbinary(64),
                                            deqp.query_plan.value('(//StmtSimple/@ParameterizedPlanHandle)[1]', 'varchar(130)'),
                                            1
                                        )
                                FROM #cqv_handles AS h
                                CROSS APPLY sys.dm_exec_query_plan(h.plan_handle) AS deqp
                                WHERE deqp.query_plan.value('count(//Statements/*)', 'integer') = 1;

                                IF @plan_handle IS NULL
                                BEGIN
                                    WITH
                                        XMLNAMESPACES
                                    (
                                        DEFAULT 'http://schemas.microsoft.com/sqlserver/2004/07/showplan'
                                    )
                                    SELECT TOP (1)
                                        @plan_handle = deqs.plan_handle
                                    FROM #cqv_handles AS h
                                    CROSS APPLY sys.dm_exec_query_plan(h.plan_handle) AS deqp
                                    JOIN sys.dm_exec_query_stats AS deqs
                                      ON deqs.query_hash =
                                         CONVERT
                                         (
                                             binary(8),
                                             deqp.query_plan.value('(//StmtSimple[@StatementType="MULTIPLE PLAN"]/@QueryHash)[1]', 'varchar(20)'),
                                             1
                                         )
                                    CROSS APPLY sys.dm_exec_sql_text(deqs.sql_handle) AS dest
                                    WHERE deqp.query_plan.value('count(//Statements/*)', 'integer') = 1
                                    AND   deqs.last_execution_time >= DATEADD(SECOND, -1, @searched_since)
                                    AND   dest.text LIKE N'%PLAN PER VALUE%'
                                    ORDER BY
                                        deqs.last_execution_time DESC;
                                END;

                                IF @plan_handle IS NOT NULL
                                BEGIN
                                    SET @is_parameterized = 1;
                                END;
                            END;

                            IF @plan_handle IS NULL
                            BEGIN
                                BREAK;
                            END;

                            SET @searched_since = NULL;
                        END;

                        INSERT INTO
                            #cqv_statements_after
                        WITH
                            (TABLOCK)
                        (
                            plan_handle,
                            sql_handle,
                            statement_start_offset,
                            statement_end_offset,
                            plan_generation_num,
                            creation_time,
                            execution_count,
                            total_worker_time,
                            total_elapsed_time,
                            last_grant_kb,
                            last_used_grant_kb,
                            last_dop,
                            last_used_threads,
                            is_new
                        )
                        SELECT
                            deqs.plan_handle,
                            deqs.sql_handle,
                            deqs.statement_start_offset,
                            deqs.statement_end_offset,
                            deqs.plan_generation_num,
                            deqs.creation_time,
                            deqs.execution_count,
                            deqs.total_worker_time,
                            deqs.total_elapsed_time,
                            deqs.last_grant_kb,
                            deqs.last_used_grant_kb,
                            deqs.last_dop,
                            deqs.last_used_threads,
                            is_new = 1
                        FROM sys.dm_exec_query_stats AS deqs
                        WHERE deqs.plan_handle = @plan_handle;

                        /*
                        Take off what the statement had before this run. One that
                        did not run this time goes.
                        */
                        UPDATE
                            sa
                        SET
                            sa.is_new =
                                CASE
                                    WHEN sa.execution_count > sb.execution_count
                                    THEN 1
                                    ELSE 0
                                END,
                            sa.total_worker_time = sa.total_worker_time - sb.total_worker_time,
                            sa.total_elapsed_time = sa.total_elapsed_time - sb.total_elapsed_time
                        FROM #cqv_statements_after AS sa
                        JOIN #cqv_statements_before AS sb
                          ON  sb.variant_id = @variant_id
                          AND sb.plan_handle = sa.plan_handle
                          AND sb.sql_handle = sa.sql_handle
                          AND sb.statement_start_offset = sa.statement_start_offset
                          AND sb.statement_end_offset = sa.statement_end_offset
                          AND sb.plan_generation_num = sa.plan_generation_num
                          AND sb.creation_time = sa.creation_time;

                        /*
                        The parameterized plan left the cache: look for the new one, once
                        */
                        IF  @is_parameterized = 1
                        AND @shell_again = 0
                        AND NOT EXISTS
                        (
                            SELECT
                                1/0
                            FROM #cqv_statements_after AS sa
                        )
                        BEGIN
                            SELECT
                                @plan_handle = NULL,
                                @is_parameterized = 0,
                                @shell_searched = 0,
                                @shell_again = 1,
                                @searched_since = CASE WHEN @run > 0 THEN @start_time ELSE @searched_since END;

                            CONTINUE;
                        END;

                        /*
                        One more execution is this run. More than that means that
                        another session ran the same plan, and the numbers are mixed.
                        */
                        IF @is_parameterized = 1
                        BEGIN
                            UPDATE
                                sa
                            SET
                                sa.is_new = 0
                            FROM #cqv_statements_after AS sa
                            LEFT JOIN #cqv_statements_before AS sb
                              ON  sb.variant_id = @variant_id
                              AND sb.plan_handle = sa.plan_handle
                              AND sb.sql_handle = sa.sql_handle
                              AND sb.statement_start_offset = sa.statement_start_offset
                              AND sb.statement_end_offset = sa.statement_end_offset
                              AND sb.plan_generation_num = sa.plan_generation_num
                              AND sb.creation_time = sa.creation_time
                            WHERE sa.execution_count - ISNULL(sb.execution_count, 0) <> 1;
                        END;

                        IF EXISTS
                        (
                            SELECT
                                1/0
                            FROM #cqv_statements_after AS sa
                            WHERE sa.is_new = 1
                        )
                        OR @searched_since IS NULL
                        OR @is_parameterized = 1
                        BEGIN
                            BREAK;
                        END;

                        SET @plan_handle = NULL;
                    END;

                    UPDATE
                        ct
                    SET
                        ct.plan_handle = @plan_handle,
                        ct.is_parameterized = @is_parameterized,
                        ct.shell_searched = @shell_searched
                    FROM #cqv_tagged AS ct
                    WHERE ct.set_id = @set_id
                    AND   ct.variant_id = @variant_id;

                    IF @run > 0
                    BEGIN
                        UPDATE
                            t
                        SET
                            t.cache_cpu_ms = x.cpu_ms,
                            t.cache_duration_ms = x.duration_ms,
                            t.memory_granted_mb = x.memory_granted_mb,
                            t.memory_used_mb = x.memory_used_mb,
                            t.dop = x.dop,
                            t.threads = x.threads
                        FROM #cqv_timings AS t
                        CROSS JOIN
                        (
                            SELECT
                                cpu_ms = SUM(sa.total_worker_time) / 1000.0,
                                duration_ms = SUM(sa.total_elapsed_time) / 1000.0,
                                memory_granted_mb = MAX(sa.last_grant_kb) / 1024.0,
                                memory_used_mb = MAX(sa.last_used_grant_kb) / 1024.0,
                                dop = MAX(sa.last_dop),
                                threads = MAX(sa.last_used_threads)
                            FROM #cqv_statements_after AS sa
                            WHERE sa.is_new = 1
                        ) AS x
                        WHERE t.set_id = @set_id
                        AND   t.variant_id = @variant_id
                        AND   t.run = @run;

                        /*
                        A statement with no row, such as WAITFOR, EXECUTE or one with
                        a RECOMPILE hint, would be missing from the sum. So take the
                        statements that have a row out of the text, then the comments,
                        and see if what is left does any work.
                        */
                        SET @batch_text = NULL;

                        SELECT TOP (1)
                            @batch_text = dest.text
                        FROM #cqv_statements_after AS sa
                        CROSS APPLY sys.dm_exec_sql_text(sa.sql_handle) AS dest
                        WHERE sa.is_new = 1;

                        SET @statement_start = 2147483647;

                        WHILE @batch_text IS NOT NULL
                        BEGIN
                            SET @statement_end = NULL;

                            SELECT TOP (1)
                                @statement_end = sa.statement_end_offset,
                                @statement_start = sa.statement_start_offset
                            FROM #cqv_statements_after AS sa
                            WHERE sa.is_new = 1
                            AND   sa.statement_start_offset < @statement_start
                            ORDER BY
                                sa.statement_start_offset DESC;

                            IF @statement_end IS NULL
                            BEGIN
                                BREAK;
                            END;

                            SET @batch_text =
                                STUFF
                                (
                                    @batch_text,
                                    @statement_start / 2 + 1,
                                    CASE
                                        WHEN @statement_end = -1
                                        THEN DATALENGTH(@batch_text) / 2
                                        ELSE (@statement_end - @statement_start) / 2 + 1
                                    END,
                                    N' '
                                );
                        END;

                        /*
                        The text starts with the declaration, and a parameter can be named @index_id
                        */
                        IF @has_parameters = 1
                        BEGIN
                            SET @batch_text = STUFF(@batch_text, 1, DATALENGTH(@parameter_declaration) / 2 + 2, N' ');
                        END;

                        WHILE @batch_text LIKE N'%/*%*/%'
                        OR    @batch_text LIKE N'%--%'
                        BEGIN
                            SET @comment_start = PATINDEX(N'%/*%*/%', @batch_text);
                            SET @comment_end = CHARINDEX(N'--', @batch_text);

                            IF @comment_start = 0
                            OR @comment_end BETWEEN 1 AND @comment_start
                            BEGIN
                                SET @comment_start = @comment_end;
                                SET @comment_end = CHARINDEX(NCHAR(10), @batch_text + NCHAR(10), @comment_start);
                            END;
                            ELSE
                            BEGIN
                                SET @comment_end = CHARINDEX(N'*/', @batch_text, @comment_start + 2) + 1;
                            END;

                            SET @batch_text = STUFF(@batch_text, @comment_start, @comment_end - @comment_start + 1, N' ');
                        END;

                        /*
                        Whole words only, not the name of a variable or a table
                        */
                        SET @batch_text = N' ' + UPPER(@batch_text) + N' ';

                        UPDATE
                            t
                        SET
                            t.is_partial = 1
                        FROM #cqv_timings AS t
                        WHERE t.set_id = @set_id
                        AND   t.variant_id = @variant_id
                        AND   t.run = @run
                        AND
                        (
                              @batch_text LIKE N'%[^A-Z0-9_@#$]SELECT[^A-Z0-9_@#$]%'
                           OR @batch_text LIKE N'%[^A-Z0-9_@#$]INSERT[^A-Z0-9_@#$]%'
                           OR @batch_text LIKE N'%[^A-Z0-9_@#$]UPDATE[^A-Z0-9_@#$]%'
                           OR @batch_text LIKE N'%[^A-Z0-9_@#$]DELETE[^A-Z0-9_@#$]%'
                           OR @batch_text LIKE N'%[^A-Z0-9_@#$]MERGE[^A-Z0-9_@#$]%'
                           OR @batch_text LIKE N'%[^A-Z0-9_@#$]EXEC[^A-Z0-9_@#$]%'
                           OR @batch_text LIKE N'%[^A-Z0-9_@#$]EXECUTE[^A-Z0-9_@#$]%'
                           OR @batch_text LIKE N'%[^A-Z0-9_@#$]WAITFOR[^A-Z0-9_@#$]%'
                           OR @batch_text LIKE N'%[^A-Z0-9_@#$]INDEX[^A-Z0-9_@#$]%'
                        );
                    END;

                    DELETE
                        sb
                    FROM #cqv_statements_before AS sb
                    WHERE sb.variant_id = @variant_id;

                    IF @plan_handle IS NOT NULL
                    BEGIN
                        INSERT INTO
                            #cqv_statements_before
                        WITH
                            (TABLOCK)
                        (
                            variant_id,
                            plan_handle,
                            sql_handle,
                            statement_start_offset,
                            statement_end_offset,
                            plan_generation_num,
                            creation_time,
                            execution_count,
                            total_worker_time,
                            total_elapsed_time
                        )
                        SELECT
                            @variant_id,
                            deqs.plan_handle,
                            deqs.sql_handle,
                            deqs.statement_start_offset,
                            deqs.statement_end_offset,
                            deqs.plan_generation_num,
                            deqs.creation_time,
                            deqs.execution_count,
                            deqs.total_worker_time,
                            deqs.total_elapsed_time
                        FROM sys.dm_exec_query_stats AS deqs
                        WHERE deqs.plan_handle = @plan_handle;
                    END;
                END TRY
                BEGIN CATCH
                    SELECT
                        @cache_readable = 0,
                        @cache_error = ERROR_MESSAGE();

                    RAISERROR(N'Couldn''t read the plan cache, so CPU and duration come from the clock and the session, and there are no plans, memory grants, DOP or threads: %s', 0, 1, @cache_error) WITH NOWAIT;
                END CATCH;
            END;

            /*
            The plan, after the last run
            */
            IF  @run = @runs
            AND @cache_readable = 1
            AND @plan_handle IS NOT NULL
            BEGIN
                SELECT
                    @query_plan = NULL,
                    @plan_type = NULL;

                /*
                The actual plan, SQL Server 2019 and later, when the database keeps it
                */
                IF OBJECT_ID(N'sys.dm_exec_query_plan_stats') IS NOT NULL
                BEGIN
                    BEGIN TRY
                        EXECUTE sys.sp_executesql
                            N'
SELECT
    @query_plan = deqps.query_plan
FROM sys.dm_exec_query_plan_stats(@plan_handle) AS deqps;',
                            N'@plan_handle varbinary(64), @query_plan xml OUTPUT',
                            @plan_handle,
                            @query_plan OUTPUT;
                    END TRY
                    BEGIN CATCH
                        SET @query_plan = NULL;
                    END CATCH;

                    IF @query_plan.exist('//*:RunTimeInformation') = 1
                    BEGIN
                        SET @plan_type = 'actual';
                    END;
                END;

                IF @plan_type IS NULL
                BEGIN
                    BEGIN TRY
                        SET @query_plan = NULL;

                        SELECT
                            @query_plan = deqp.query_plan
                        FROM sys.dm_exec_query_plan(@plan_handle) AS deqp;

                        /*
                        A plan that is too deep for xml is NULL there, but has text
                        */
                        SELECT
                            @plan_type =
                                CASE
                                    WHEN @query_plan IS NOT NULL
                                    THEN 'estimated'
                                    WHEN EXISTS
                                    (
                                        SELECT
                                            1/0
                                        FROM sys.dm_exec_text_query_plan(@plan_handle, 0, -1) AS detqp
                                        WHERE detqp.query_plan IS NOT NULL
                                    )
                                    THEN 'none: too deep for xml'
                                END;
                    END TRY
                    BEGIN CATCH
                        SELECT
                            @query_plan = NULL,
                            @plan_type = 'none: can''t read the plan';
                    END CATCH;
                END;

                UPDATE
                    ct
                SET
                    ct.query_plan = @query_plan,
                    ct.plan_type = @plan_type
                FROM #cqv_tagged AS ct
                WHERE ct.set_id = @set_id
                AND   ct.variant_id = @variant_id;
            END;

            /*
            The original's last timed run is still in #cqv_variant_results. If it is
            not the same as the untimed one, a rewrite that is right can't match
            either. It goes through the comparison that the variants get.
            */
            IF  @variant_id = @original_id
            AND @run = @runs
            BEGIN
                BEGIN TRY
                    SELECT
                        @repeat_rows = COUNT_BIG(*)
                    FROM #cqv_variant_results AS vr;

                    EXECUTE sys.sp_executesql
                        @counts_sql,
                        N'@counts_differ bigint OUTPUT',
                        @repeat_counts_differ OUTPUT;

                    IF  @repeat_rows = @original_rows
                    AND @repeat_counts_differ = 0
                    BEGIN
                        EXECUTE sys.sp_executesql
                            @compare_sql,
                            N'@missing_rows bigint OUTPUT, @extra_rows bigint OUTPUT, @counts_differ bigint OUTPUT',
                            @repeat_missing_rows OUTPUT,
                            @repeat_extra_rows OUTPUT,
                            @repeat_counts_differ OUTPUT;
                    END;

                    SET @original_repeats =
                        CASE
                            WHEN @control_caught = 'NO'
                            THEN 'not checked'
                            WHEN @repeat_rows = @original_rows
                            AND  @repeat_missing_rows = 0
                            AND  @repeat_extra_rows = 0
                            AND  @repeat_counts_differ = 0
                            THEN 'yes'
                            ELSE 'NO'
                        END;

                    IF @original_repeats = 'not checked'
                    BEGIN
                        RAISERROR(N'Didn''t check if the original returns the same rows when it runs again, because the check on the comparison failed.', 0, 1) WITH NOWAIT;
                    END;
                END TRY
                BEGIN CATCH
                    SELECT
                        @original_repeats = 'not checked',
                        @repeat_error = ERROR_MESSAGE();

                    RAISERROR(N'Couldn''t check if the original returns the same rows when it runs again: %s', 0, 1, @repeat_error) WITH NOWAIT;
                END CATCH;

                IF @original_repeats = 'NO'
                BEGIN
                    RAISERROR(N'The original did not return the same rows when it ran again, so a NO for a rewrite may not be the rewrite''s fault. The usual causes are GETDATE(), NEWID(), TOP without a unique order, a parallel SUM of a float, or a statement that changes data.', 0, 1) WITH NOWAIT;
                END;
            END;
        END TRY
        BEGIN CATCH
            IF @@TRANCOUNT > 0
            BEGIN
                ROLLBACK;
            END;

            /*
            The same report as for a variant that fails in its untimed run
            */
            IF @variant_id = @original_id
            BEGIN
                IF @has_parameters = 0
                BEGIN
                    THROW;
                END;

                /*
                These values end both loops of the rounds
                */
                SELECT
                    @original_failed = 1,
                    @position = @runnable,
                    @run = @runs;
            END;

            SELECT
                @types_match = r.types_match,
                @type_differences = r.type_differences
            FROM #cqv_results AS r
            WHERE r.set_id = @set_id
            AND   r.variant_id = @variant_id;

            DELETE
                r
            FROM #cqv_results AS r
            WHERE r.set_id = @set_id
            AND   r.variant_id = @variant_id;

            DELETE
                t
            FROM #cqv_timings AS t
            WHERE t.set_id = @set_id
            AND   t.variant_id = @variant_id;

            DELETE
                w
            FROM #cqv_waits AS w
            WHERE w.set_id = @set_id
            AND   w.variant_id = @variant_id;

            INSERT INTO
                #cqv_results
            WITH
                (TABLOCK)
            (
                set_id,
                variant_id,
                variant_name,
                results_match,
                types_match,
                type_differences,
                order_matches,
                error_message
            )
            VALUES
            (
                @set_id,
                @variant_id,
                @variant_name,
                'error',
                CASE
                    WHEN @types_match = 'NO'
                    THEN 'NO'
                    ELSE 'not checked'
                END,
                CASE
                    WHEN @types_match = 'NO'
                    THEN @type_differences
                    ELSE N'the variant failed, see error_message'
                END,
                'not checked',
                ERROR_MESSAGE()
            );
        END CATCH;
    END;

    SET @run += 1;
END;

/*
An original that failed for this set: nothing in the set can be compared
*/
IF @original_failed = 1
BEGIN
    DELETE
        r
    FROM #cqv_results AS r
    WHERE r.set_id = @set_id
    AND   r.variant_id <> @original_id;

    DELETE
        t
    FROM #cqv_timings AS t
    WHERE t.set_id = @set_id;

    DELETE
        w
    FROM #cqv_waits AS w
    WHERE w.set_id = @set_id;

    INSERT INTO
        #cqv_results
    WITH
        (TABLOCK)
    (
        set_id,
        variant_id,
        variant_name,
        results_match,
        types_match,
        type_differences,
        order_matches,
        error_message
    )
    SELECT
        @set_id,
        TRY_CONVERT(integer, v.variant_id),
        ISNULL(v.variant_name, N''),
        'error',
        'not checked',
        N'the variant was not compared, see error_message',
        'not checked',
        N'The original failed for this set, so there is nothing to compare to.'
    FROM #variants AS v
    WHERE TRY_CONVERT(integer, v.variant_id) <> @original_id;
END;

UPDATE
    r
SET
    r.control_caught = @control_caught,
    r.original_repeats = @original_repeats
FROM #cqv_results AS r
WHERE r.set_id = @set_id;
END; /*Every set of values*/

IF @has_parameters = 1
BEGIN
    UPDATE
        ct
    SET
        ct.estimated_rows = ct.query_plan.value('(/*:ShowPlanXML/*:BatchSequence/*:Batch/*:Statements/*/@StatementEstRows)[1]', 'float')
    FROM #cqv_tagged AS ct
    WHERE ct.query_plan.value('count(/*:ShowPlanXML/*:BatchSequence/*:Batch/*:Statements/*)', 'integer') = 1;
END;

/*
A RECOMPILE hint is only given as the reason when the text ends in it, and
it is not in a comment
*/
UPDATE
    ct
SET
    ct.is_recompile = 1
FROM #cqv_tagged AS ct
CROSS APPLY
(
    SELECT
        body = UPPER(REPLACE(ct.variant_sql, NCHAR(13) + NCHAR(10) + ct.tag, N''))
) AS b
CROSS APPLY
(
    SELECT
        hint_length = CHARINDEX(N'NOITPO', REVERSE(b.body)) + 5
) AS h
CROSS APPLY
(
    SELECT
        before_hint = REVERSE(SUBSTRING(REVERSE(b.body), h.hint_length + 1, DATALENGTH(b.body) / 2)),
        hint =
            REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                RIGHT(b.body, h.hint_length),
                N' ', N''), NCHAR(9), N''), NCHAR(13), N''), NCHAR(10), N''), N';', N'')
) AS s
WHERE h.hint_length > 5
AND   s.hint LIKE N'OPTION(%RECOMPILE%)'
AND   s.hint NOT LIKE N'%--%'
AND   s.hint NOT LIKE N'%/*%'
AND   LEFT(REVERSE(s.before_hint), CHARINDEX(NCHAR(10), REVERSE(s.before_hint) + NCHAR(10))) NOT LIKE N'%--%';

UPDATE
    ct
SET
    ct.plan_type =
        CASE
            WHEN @cache_readable = 0
            THEN 'none: can''t read the plan cache'
            WHEN ct.has_plan_guide = 1
            THEN 'none: has a plan guide'
            WHEN ct.is_recompile = 1
            THEN 'none: OPTION(RECOMPILE)'
            ELSE 'none: not in the plan cache'
        END
FROM #cqv_tagged AS ct
WHERE ct.plan_type IS NULL;

/*
Times from two sources can't be compared, so either every timed run has its
time from the plan cache, or none has
*/
IF @cache_readable = 1
BEGIN
    SELECT TOP (1)
        @clock_id = t.variant_id,
        @clock_set =
            CASE
                WHEN @has_parameters = 1
                THEN N' in set ' + CONVERT(nvarchar(11), t.set_id)
                ELSE N''
            END,
        @clock_reason =
            CASE
                WHEN t.is_partial = 1
                THEN N'has a statement that the plan cache has no time for, such as a delay, a procedure call or a parameter sensitive plan'
                WHEN ct.has_plan_guide = 1
                THEN N'has a plan guide, so I can''t mark its text to find it in the plan cache'
                WHEN ct.is_recompile = 1
                THEN N'is not in the plan cache, because of OPTION(RECOMPILE)'
                WHEN ct.is_parameterized = 1
                THEN N'shares its plan with other queries, or that plan was compiled again, and the numbers of one of its runs can''t be told apart'
                WHEN ct.shell_searched = 1
                THEN N'is not in the plan cache. That is so for a query without a table, for a variant that is only an EXECUTE, and for a batch where SQL Server replaced values with parameters'
                ELSE N'is not in the plan cache'
            END
    FROM #cqv_timings AS t
    JOIN #cqv_tagged AS ct
      ON  ct.variant_id = t.variant_id
      AND ct.set_id = t.set_id
    WHERE t.cache_duration_ms IS NULL
    OR    t.is_partial = 1
    ORDER BY
        t.set_id,
        t.variant_id,
        t.run;

    IF @clock_id IS NULL
    BEGIN
        UPDATE
            t
        SET
            t.cpu_ms = ROUND(t.cache_cpu_ms, 0),
            t.duration_ms = t.cache_duration_ms
        FROM #cqv_timings AS t;
    END;
    ELSE
    BEGIN
        RAISERROR(N'CPU and duration come from the clock and the session for every variant, not from the plan cache: variant %i%s %s.', 0, 1, @clock_id, @clock_set, @clock_reason) WITH NOWAIT;
    END;
END;

/*
The table you actually read. It goes through a temp table, because the columns
about the sets are only there with #parameters.
*/
WITH
    timing_summary
(
    set_id,
    variant_id,
    cpu_ms_avg,
    cpu_ms_min,
    cpu_ms_max,
    duration_ms_avg,
    duration_ms_min,
    duration_ms_max
) AS
(
    SELECT
        set_id = t.set_id,
        variant_id = t.variant_id,
        cpu_ms_avg = CONVERT(decimal(19, 2), AVG(t.cpu_ms * 1.0)),
        cpu_ms_min = MIN(t.cpu_ms),
        cpu_ms_max = MAX(t.cpu_ms),
        duration_ms_avg = CONVERT(decimal(19, 2), AVG(t.duration_ms)),
        duration_ms_min = MIN(t.duration_ms),
        duration_ms_max = MAX(t.duration_ms)
    FROM #cqv_timings AS t
    GROUP BY
        t.set_id,
        t.variant_id
),
    timing_median
(
    set_id,
    variant_id,
    cpu_ms_median,
    duration_ms_median
) AS
(
    SELECT DISTINCT
        set_id = t.set_id,
        variant_id = t.variant_id,
        cpu_ms_median =
            CONVERT
            (
                decimal(19, 2),
                PERCENTILE_CONT(0.5) WITHIN GROUP
                (
                    ORDER BY
                        t.cpu_ms
                ) OVER
                (
                    PARTITION BY
                        t.set_id,
                        t.variant_id
                )
            ),
        duration_ms_median =
            CONVERT
            (
                decimal(19, 2),
                PERCENTILE_CONT(0.5) WITHIN GROUP
                (
                    ORDER BY
                        t.duration_ms
                ) OVER
                (
                    PARTITION BY
                        t.set_id,
                        t.variant_id
                )
            )
    FROM #cqv_timings AS t
)
SELECT
    r.variant_id,
    r.variant_name,
    r.set_id,
    sl.parameter_set,
    r.results_match,
    r.types_match,
    r.type_differences,
    r.control_caught,
    r.original_repeats,
    r.result_rows,
    estimated_rows =
        CASE
            WHEN r.results_match <> 'error'
            THEN ct.estimated_rows
        END,
    r.missing_rows,
    r.extra_rows,
    r.counts_differ,
    r.difference_summary,
    r.difference_sample,
    r.order_matches,
    ts.cpu_ms_avg,
    ts.cpu_ms_min,
    tm.cpu_ms_median,
    ts.cpu_ms_max,
    ts.duration_ms_avg,
    ts.duration_ms_min,
    tm.duration_ms_median,
    ts.duration_ms_max,
    duration_vs_original =
        CONVERT
        (
            decimal(9, 2),
            ts.duration_ms_avg * 1.0 /
            NULLIF(o.duration_ms_avg, 0)
        ),
    rs.memory_granted_mb,
    rs.memory_used_mb,
    rs.dop,
    rs.threads,
    top_waits =
        STUFF
        (
            (
                SELECT TOP (3)
                    N', ' +
                    w.wait_type +
                    N' ' +
                    CONVERT(nvarchar(20), CONVERT(bigint, ROUND(SUM(w.wait_time_ms) * 1.0 / @runs, 0))) +
                    N' ms'
                FROM #cqv_waits AS w
                WHERE w.set_id = r.set_id
                AND   w.variant_id = r.variant_id
                GROUP BY
                    w.wait_type
                HAVING
                    ROUND(SUM(w.wait_time_ms) * 1.0 / @runs, 0) >= 1
                ORDER BY
                    SUM(w.wait_time_ms) DESC,
                    w.wait_type
                FOR
                    XML
                    PATH(N''),
                    TYPE
            ).value('(./text())[1]', 'nvarchar(max)'),
            1,
            2,
            N''
        ),
    query_plan =
        CASE
            WHEN r.results_match <> 'error'
            THEN ct.query_plan
        END,
    plan_type =
        CASE
            WHEN r.results_match <> 'error'
            THEN ct.plan_type
        END,
    r.error_message
INTO #cqv_report
FROM #cqv_results AS r
LEFT JOIN #cqv_set_labels AS sl
  ON sl.set_id = r.set_id
LEFT JOIN timing_summary AS ts
  ON  ts.variant_id = r.variant_id
  AND ts.set_id = r.set_id
LEFT JOIN timing_median AS tm
  ON  tm.variant_id = r.variant_id
  AND tm.set_id = r.set_id
LEFT JOIN timing_summary AS o
  ON  o.variant_id = @original_id
  AND o.set_id = r.set_id
LEFT JOIN #cqv_tagged AS ct
  ON  ct.variant_id = r.variant_id
  AND ct.set_id = r.set_id
OUTER APPLY
(
    SELECT
        /*Without the ISNULL, SQL Server warns about NULLs that are not the variant's*/
        memory_granted_mb = NULLIF(MAX(ISNULL(t.memory_granted_mb, -1)), -1),
        memory_used_mb = NULLIF(MAX(ISNULL(t.memory_used_mb, -1)), -1),
        dop = NULLIF(MAX(ISNULL(t.dop, -1)), -1),
        threads = NULLIF(MAX(ISNULL(t.threads, -1)), -1)
    FROM #cqv_timings AS t
    WHERE t.set_id = r.set_id
    AND   t.variant_id = r.variant_id
) AS rs
OPTION(RECOMPILE);

SET @sql = N'
SELECT
    r.variant_id,
    r.variant_name,' +
    CASE
        WHEN @has_parameters = 1
        THEN N'
    r.set_id,
    r.parameter_set,'
        ELSE N''
    END + N'
    r.results_match,
    r.types_match,
    r.type_differences,
    r.control_caught,
    r.original_repeats,
    r.result_rows,' +
    CASE
        WHEN @has_parameters = 1
        THEN N'
    r.estimated_rows,'
        ELSE N''
    END + N'
    r.missing_rows,
    r.extra_rows,
    r.counts_differ,
    r.difference_summary,
    r.difference_sample,
    r.order_matches,
    r.cpu_ms_avg,
    r.cpu_ms_min,
    r.cpu_ms_median,
    r.cpu_ms_max,
    r.duration_ms_avg,
    r.duration_ms_min,
    r.duration_ms_median,
    r.duration_ms_max,
    r.duration_vs_original,
    r.memory_granted_mb,
    r.memory_used_mb,
    r.dop,
    r.threads,
    r.top_waits,
    r.query_plan,
    r.plan_type,
    r.error_message
FROM #cqv_report AS r
ORDER BY
    r.variant_id,
    r.set_id;';

EXECUTE sys.sp_executesql
    @sql;

/*
The second result set: one row for each timed run of each variant. A lock
wait is always there, also when it is not one of the largest three, because
it means that another session was in the way.
*/
SELECT
    r.variant_id,
    r.variant_name,
    r.set_id,
    t.run,
    t.run_order,
    t.cpu_ms,
    t.duration_ms,
    t.memory_granted_mb,
    t.memory_used_mb,
    t.dop,
    t.threads,
    top_waits =
        STUFF
        (
            (
                SELECT
                    N', ' +
                    w.wait_type +
                    N' ' +
                    CONVERT(nvarchar(20), w.wait_time_ms) +
                    N' ms'
                FROM
                (
                    SELECT
                        wr.wait_type,
                        wr.wait_time_ms,
                        n =
                            ROW_NUMBER() OVER
                            (
                                ORDER BY
                                    wr.wait_time_ms DESC,
                                    wr.wait_type
                            )
                    FROM #cqv_waits AS wr
                    WHERE wr.set_id = t.set_id
                    AND   wr.variant_id = t.variant_id
                    AND   wr.run = t.run
                ) AS w
                WHERE w.n <= 3
                OR    w.wait_type LIKE N'LCK[_]%'
                ORDER BY
                    w.n
                FOR
                    XML
                    PATH(N''),
                    TYPE
            ).value('(./text())[1]', 'nvarchar(max)'),
            1,
            2,
            N''
        )
INTO #cqv_report_runs
FROM #cqv_timings AS t
JOIN #cqv_results AS r
  ON  r.variant_id = t.variant_id
  AND r.set_id = t.set_id
OPTION(RECOMPILE);

SET @sql = N'
SELECT
    r.variant_id,
    r.variant_name,' +
    CASE
        WHEN @has_parameters = 1
        THEN N'
    r.set_id,'
        ELSE N''
    END + N'
    r.run,
    r.run_order,
    r.cpu_ms,
    r.duration_ms,
    r.memory_granted_mb,
    r.memory_used_mb,
    r.dop,
    r.threads,
    r.top_waits
FROM #cqv_report_runs AS r
ORDER BY
    r.variant_id,
    r.set_id,
    r.run;';

EXECUTE sys.sp_executesql
    @sql;

IF @has_parameters = 0
BEGIN
    RETURN;
END;

/*
One message for each rewrite, about all sets. A set that the original failed
for, or that the check on the comparison failed for, says nothing about it.
*/
DECLARE
    @compared_sets integer = 0,
    @same_sets integer = 0,
    @type_sets integer = 0,
    @order_sets integer = 0,
    @set_message nvarchar(2000) = N'';

CREATE TABLE
    #cqv_set_answers
(
    variant_id integer NOT NULL,
    set_id integer NOT NULL,
    answer varchar(12) NOT NULL
);

INSERT INTO
    #cqv_set_answers
WITH
    (TABLOCK)
(
    variant_id,
    set_id,
    answer
)
SELECT
    r.variant_id,
    r.set_id,
    answer =
        CASE
            WHEN r.results_match = 'untrusted'
            OR   o.results_match = 'error'
            THEN 'not compared'
            WHEN r.results_match IN ('yes', 'types differ', 'order differs')
            THEN 'same'
            ELSE 'not the same'
        END
FROM #cqv_results AS r
JOIN #cqv_results AS o
  ON  o.set_id = r.set_id
  AND o.variant_id = @original_id
WHERE r.variant_id <> @original_id;

SET @variant_id = NULL;

WHILE 1 = 1
BEGIN
    SELECT
        @variant_id = MIN(sa.variant_id)
    FROM #cqv_set_answers AS sa
    WHERE sa.variant_id > @variant_id
    OR    @variant_id IS NULL;

    IF @variant_id IS NULL
    BEGIN
        BREAK;
    END;

    SELECT
        @compared_sets = SUM(CASE WHEN sa.answer <> 'not compared' THEN 1 ELSE 0 END),
        @same_sets = SUM(CASE WHEN sa.answer = 'same' THEN 1 ELSE 0 END)
    FROM #cqv_set_answers AS sa
    WHERE sa.variant_id = @variant_id;

    SELECT
        @type_sets = ISNULL(SUM(CASE WHEN r.results_match = 'types differ' THEN 1 ELSE 0 END), 0),
        @order_sets = ISNULL(SUM(CASE WHEN r.results_match = 'order differs' THEN 1 ELSE 0 END), 0)
    FROM #cqv_results AS r
    WHERE r.variant_id = @variant_id;

    SET @set_message =
        N'Variant ' +
        CONVERT(nvarchar(11), @variant_id) +
        CASE
            WHEN @compared_sets = 0
            THEN N' was not compared for any set.'
            WHEN @same_sets = @compared_sets
            AND  @compared_sets = 1
            THEN N' returned the same rows for 1 set.'
            WHEN @same_sets = @compared_sets
            THEN N' returned the same rows for all ' + CONVERT(nvarchar(11), @compared_sets) + N' sets.'
            ELSE N' did not return the same rows for ' +
                 CONVERT(nvarchar(11), @compared_sets - @same_sets) +
                 N' of ' +
                 CONVERT(nvarchar(11), @compared_sets) +
                 N' sets: ' +
                 LEFT
                 (
                     STUFF
                     (
                         (
                             SELECT
                                 N', ' + CONVERT(nvarchar(11), sa.set_id)
                             FROM #cqv_set_answers AS sa
                             WHERE sa.variant_id = @variant_id
                             AND   sa.answer = 'not the same'
                             ORDER BY
                                 sa.set_id
                             FOR
                                 XML
                                 PATH(N'')
                         ),
                         1,
                         2,
                         N''
                     ),
                     700
                 ) +
                 N'.'
        END +
        CASE
            WHEN @type_sets > 0
            THEN N' The types differ, see type_differences. Sets: ' +
                 LEFT
                 (
                     STUFF
                     (
                         (
                             SELECT
                                 N', ' + CONVERT(nvarchar(11), r.set_id)
                             FROM #cqv_results AS r
                             WHERE r.variant_id = @variant_id
                             AND   r.results_match = 'types differ'
                             ORDER BY
                                 r.set_id
                             FOR
                                 XML
                                 PATH(N'')
                         ),
                         1,
                         2,
                         N''
                     ),
                     200
                 ) +
                 N'.'
            ELSE N''
        END +
        CASE
            WHEN @order_sets > 0
            THEN N' The order differs, see order_matches. Sets: ' +
                 LEFT
                 (
                     STUFF
                     (
                         (
                             SELECT
                                 N', ' + CONVERT(nvarchar(11), r.set_id)
                             FROM #cqv_results AS r
                             WHERE r.variant_id = @variant_id
                             AND   r.results_match = 'order differs'
                             ORDER BY
                                 r.set_id
                             FOR
                                 XML
                                 PATH(N'')
                         ),
                         1,
                         2,
                         N''
                     ),
                     200
                 ) +
                 N'.'
            ELSE N''
        END +
        CASE
            WHEN @compared_sets BETWEEN 1 AND @set_count - 1
            THEN N' Not compared: ' +
                 LEFT
                 (
                     STUFF
                     (
                         (
                             SELECT
                                 N', ' + CONVERT(nvarchar(11), sa.set_id)
                             FROM #cqv_set_answers AS sa
                             WHERE sa.variant_id = @variant_id
                             AND   sa.answer = 'not compared'
                             ORDER BY
                                 sa.set_id
                             FOR
                                 XML
                                 PATH(N'')
                         ),
                         1,
                         2,
                         N''
                     ),
                     700
                 ) +
                 N'.'
            ELSE N''
        END;

    RAISERROR(N'%s', 0, 1, @set_message) WITH NOWAIT;
END;

/*
The last result set, only when values were looked for: what was found, and how
far the optimizer's guess is from the table
*/
IF @find_values = 1
BEGIN
    SET @find_cursor =
        CURSOR
        LOCAL
        STATIC
    FOR
    SELECT
        find_execute = QUOTENAME(f.database_name) + N'.sys.sp_executesql',
        f.object_id,
        f.table_name,
        f.statistics_id,
        f.statistics_name,
        f.statistics_updated
    FROM #cqv_find AS f
    WHERE f.statistics_id IS NOT NULL
    GROUP BY
        f.database_name,
        f.object_id,
        f.table_name,
        f.statistics_id,
        f.statistics_name,
        f.statistics_updated;

    OPEN @find_cursor;

    FETCH NEXT
    FROM @find_cursor
    INTO
        @find_execute,
        @find_object_id,
        @find_table,
        @find_statistics_id,
        @find_statistics,
        @find_updated;

    WHILE @@FETCH_STATUS = 0
    BEGIN
        SET @find_rows = 0;

        BEGIN TRY
            EXECUTE @find_execute
                N'
SELECT
    @changed = COUNT_BIG(*)
FROM sys.dm_db_stats_properties(@object_id, @statistics_id) AS sp
WHERE sp.last_updated > @updated
OR
(
      sp.last_updated IS NOT NULL
  AND @updated IS NULL
);',
                N'@object_id integer, @statistics_id integer, @updated datetime2(7), @changed bigint OUTPUT',
                @find_object_id,
                @find_statistics_id,
                @find_updated,
                @find_rows OUTPUT;
        END TRY
        BEGIN CATCH
            SET @find_error = ERROR_MESSAGE();

            RAISERROR(N'I can''t tell if the statistics %s on %s changed during the test: %s', 0, 1, @find_statistics, @find_table, @find_error) WITH NOWAIT;
        END CATCH;

        IF @find_rows > 0
        BEGIN
            RAISERROR(N'The statistics %s on %s changed during the test. I picked the values from the old ones, and the estimates can come from the new ones.', 0, 1, @find_statistics, @find_table) WITH NOWAIT;
        END;

        FETCH NEXT
        FROM @find_cursor
        INTO
            @find_execute,
            @find_object_id,
            @find_table,
            @find_statistics_id,
            @find_statistics,
            @find_updated;
    END;

    SELECT
        fc.set_id,
        fc.parameter_name,
        fc.parameter_value,
        fc.picked,
        column_name = f.find_values_in,
        f.statistics_name,
        f.statistics_updated,
        f.rows_modified_since,
        f.first_histogram_step,
        f.last_histogram_step,
        fc.estimated_rows,
        fc.actual_rows
    FROM #cqv_find_candidates AS fc
    JOIN #cqv_find AS f
      ON f.parameter_name = fc.parameter_name
    ORDER BY
        fc.set_id,
        fc.candidate_id
    OPTION(RECOMPILE);
END;

END; /*Final end*/
GO
