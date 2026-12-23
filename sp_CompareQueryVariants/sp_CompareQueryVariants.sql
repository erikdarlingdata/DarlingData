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
    @check_waits bit = 1, /*1 returns a second result set with the waits of each timed run; 0 turns it off*/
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
    SELECT 'the CPU and elapsed times include storing the rows in a temp table, which is the same work for every variant,' UNION ALL
    SELECT 'so with a large result duration_vs_original is closer to 1 than it would be for the queries alone' UNION ALL
    SELECT 'do not call me inside a transaction: a variant that errors rolls back the open transaction, and my work tables with it, so i refuse to run' UNION ALL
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
    SELECT 'how i report waits, unless you set @check_waits = 0:' UNION ALL
    SELECT 'right before and after every timed run, i read sys.dm_exec_session_wait_stats for my own session, and keep the difference for each wait type' UNION ALL
    SELECT 'after the results table, i return a second result set: one row per variant and wait type, in milliseconds, never as a percentage of the duration' UNION ALL
    SELECT 'parallel queries can wait on every thread at once, so the waits of a run can add up to more than its elapsed time' UNION ALL
    SELECT 'signal_ms_avg is the part of the wait spent runnable and waiting for a CPU: SOS_SCHEDULER_YIELD and a high signal time point at CPU pressure that is not the query''s' UNION ALL
    SELECT 'to spot interference, look at wait_ms_min and wait_ms_max and at wait_ms_by_run: a lock wait (LCK_M_*) that shows in one run only came from outside the variant' UNION ALL
    SELECT 'waits that are idle or background types (XE_*, BROKER_*, SLEEP_SYSTEMTASK and the like) are left out; SLEEP_TASK is not, because a sort that spills can wait on it' UNION ALL
    SELECT 'my own TRUNCATE, temp table insert and DMV reads add a few small waits to every variant alike, so compare variants to each other' UNION ALL
    SELECT 'i only read my own session''s waits, which a login can see without VIEW SERVER STATE; if the read fails anyway, the second result set is empty, a message says why, and the run is not affected' UNION ALL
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
                WHEN N'@check_waits' THEN 'return a second result set with the waits of each timed run, for each variant; 0 turns it off'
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
            ('results_match', 'original for the original; yes if the results and their types are identical to the original''s; types differ if the values match but the types do not (see type_differences); order differs if the rows match but not in order (only with @check_order = 1; see order_matches); NO if the values differ; error if the variant failed, or its rows do not fit the original''s columns (see type_differences for the second); untrusted if the comparison check failed (see control_caught)'),
            ('types_match', 'original for the original; yes if the variant''s result column types are the same as the original''s; NO if they differ; not checked if the variant could not be described or failed (see type_differences); if it was not described, results_match comes from the values alone'),
            ('type_differences', 'the columns whose types differ, e.g. c2: int in the original, decimal(10,2) here; or why the types were not checked, or that the original''s own types were not'),
            ('order_matches', 'original for the original; with @check_order = 1: yes if the rows come back in the same order as the original''s, NO if they do not, not checked if the values differ or the variant failed; not checked for every variant when @check_order = 0'),
            ('control_caught', 'yes if the comparison reported a removed row, an added row, and a changed value as different (and, with @check_order = 1, a changed order); NO if it did not, and no match can be trusted; could not run if the original returned no rows, only NULLs, or (with @check_order = 1) only identical rows'),
            ('original_repeats', 'yes if the original returned the same rows in its last timed run as in its untimed one; NO if it did not, so a NO for a rewrite may not be the rewrite''s fault; not checked if the comparison failed (a message says why); the order of the rows is not part of it, also with @check_order = 1'),
            ('result_rows', 'rows the untimed run returned'),
            ('missing_rows', 'distinct rows in the original that are not in the variant'),
            ('extra_rows', 'distinct rows in the variant that are not in the original'),
            ('counts_differ', 'distinct rows of the original that appear a different number of times in the variant, or not at all, which finds duplicates that EXCEPT cannot; a row that only the variant has is in extra_rows'),
            ('difference_summary', 'when results_match is NO or order differs: how many rows are missing and extra, and, where it can be found, which columns you can ignore to make all rows match; the columns are not looked for when more than 100,000 rows differ or the result has more than 100 columns; NULL otherwise'),
            ('difference_sample', 'with it, as JSON: at most three missing and three extra rows, or three rows with their number of copies, or the first row that is in another place; values are cut to 100 characters, and binary is shown as hex'),
            ('cpu_ms_avg', 'average CPU time of the timed runs, in milliseconds (SQL Server reports CPU time in whole milliseconds); includes storing the rows in a temp table'),
            ('cpu_ms_min', 'lowest CPU time of the timed runs'),
            ('cpu_ms_median', 'median CPU time of the timed runs'),
            ('cpu_ms_max', 'highest CPU time of the timed runs'),
            ('duration_ms_avg', 'average elapsed time of the timed runs, in milliseconds, with fractions; includes storing the rows in a temp table'),
            ('duration_ms_min', 'lowest elapsed time of the timed runs'),
            ('duration_ms_median', 'median elapsed time of the timed runs'),
            ('duration_ms_max', 'highest elapsed time of the timed runs'),
            ('duration_vs_original', 'average elapsed time divided by the original''s; under 1 is faster; with a large result it is closer to 1 than for the queries alone, because both times include storing the rows'),
            ('error_message', 'the error, when results_match is error'),
            ('waits: variant_id, variant_name', 'second result set, unless @check_waits = 0: the variant the waits belong to'),
            ('waits: wait_type', 'the wait type; every variant that ran has a row for every wait type that any variant waited on, with 0 where it did not wait'),
            ('waits: runs_with_wait', 'how many of the timed runs waited on it'),
            ('waits: wait_ms_avg, wait_ms_min, wait_ms_max', 'milliseconds waited per timed run, runs without the wait counted as 0; summed over every thread, so a parallel query can wait longer than it ran'),
            ('waits: signal_ms_avg', 'average milliseconds of the wait spent runnable, waiting for a CPU'),
            ('waits: waiting_tasks_avg', 'average number of waits per timed run'),
            ('waits: wait_ms_by_run', 'the milliseconds waited in each timed run, as run=ms, e.g. 1=0, 2=1500, 3=0')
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
    SELECT N'to leave out the second result set with the waits of each timed run' UNION ALL
    SELECT REPLICATE(N'-', 100) UNION ALL
    SELECT N'EXECUTE dbo.sp_CompareQueryVariants @check_waits = 0;' UNION ALL
    SELECT REPLICATE(N'-', 100) UNION ALL
    SELECT N'if the original uses a temp table, the columns of its results can''t be worked out, so list them' UNION ALL
    SELECT REPLICATE(N'-', 100) UNION ALL
    SELECT N'EXECUTE dbo.sp_CompareQueryVariants @result_columns = N''Id integer NULL, DisplayName nvarchar(40) NULL'';' UNION ALL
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
FROM sys.dm_exec_describe_first_result_set(@variant_sql, NULL, 0) AS d;';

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
    error_message nvarchar(4000) NULL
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
    variant_id integer NOT NULL,
    run integer NOT NULL,
    cpu_ms bigint NOT NULL,
    duration_ms decimal(19, 3) NOT NULL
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
    stop the comparison: the waits result comes back empty, and a message says why.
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

        RAISERROR(N'Couldn''t read sys.dm_exec_session_wait_stats, so the waits result will be empty: %s The comparison and the timings are not affected. Set @check_waits = 0 to skip the waits.', 0, 1, @wait_error) WITH NOWAIT;
    END CATCH;
END;

DECLARE
    @original_repeats varchar(11) = 'not checked',
    @repeat_rows bigint = NULL,
    @repeat_missing_rows bigint = NULL,
    @repeat_extra_rows bigint = NULL,
    @repeat_counts_differ bigint = NULL,
    @repeat_error nvarchar(2000) = NULL;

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
                @variant_sql;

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
                @variant_sql;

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
        WHERE r.variant_id = @variant_id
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
                                         N' WHEN SQL_VARIANT_PROPERTY(' + v.part + N', ''BaseType'') IN (''float'', ''real'') THEN CONVERT(nvarchar(max), CONVERT(float, ' + v.part + N'), 3)' +
                                         N' WHEN SQL_VARIANT_PROPERTY(' + v.part + N', ''BaseType'') IN (''date'', ''time'', ''datetime'', ''smalldatetime'', ''datetime2'', ''datetimeoffset'') THEN CONVERT(nvarchar(max), ' + v.part + N', 121)' +
                                         N' ELSE CONVERT(nvarchar(max), ' + v.part + N') END + N'' ('' + CONVERT(nvarchar(128), SQL_VARIANT_PROPERTY(' + v.part + N', ''BaseType'')) + N'')'')'
                                    WHEN c.user_type_id IN (128, 129, 130)
                                    THEN N'CONVERT(nvarchar(max), CONVERT(' + TYPE_NAME(c.user_type_id) + N', ' + v.part + N'))'
                                    WHEN c.system_type_id IN (165, 173, 240)
                                    THEN N'CONVERT(nvarchar(max), SUBSTRING(' + v.part + N', 1, 60), 1)'
                                    WHEN c.system_type_id IN (59, 62)
                                    THEN N'CONVERT(nvarchar(max), ' + v.part + N', 3)'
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
            WHERE r.variant_id = @variant_id;

            TRUNCATE TABLE #cqv_diff;
        END;

        /*
        The timed runs. Everything lands in #cqv_variant_results,
        the original included, so every variant pays the same
        cost for the insert. CPU comes from this session's own
        request, and the clock is read in the same batch.
        */
        SET @run = 1;

        WHILE @run <= @runs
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

            SET @start_time = SYSDATETIME();

            INSERT INTO
                #cqv_variant_results
            WITH
                (TABLOCK)
            EXECUTE sys.sp_executesql
                @run_sql,
                N'@variant_sql nvarchar(max)',
                @variant_sql;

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
                    variant_id,
                    run,
                    wait_type,
                    waiting_tasks_count,
                    wait_time_ms,
                    signal_wait_time_ms
                )
                SELECT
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
                variant_id,
                run,
                cpu_ms,
                duration_ms
            )
            VALUES
            (
                @variant_id,
                @run,
                @cpu_after - @cpu_before,
                DATEDIFF_BIG(MICROSECOND, @start_time, @end_time) / 1000.0
            );

            SET @run += 1;
        END;

        /*
        The original's last timed run is still in #cqv_variant_results. If it is
        not the same as the untimed one, a rewrite that is right can't match
        either. It goes through the comparison that the variants get.
        */
        IF @variant_id = @original_id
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

            THROW;
        END;

        DELETE
            r
        FROM #cqv_results AS r
        WHERE r.variant_id = @variant_id;

        DELETE
            t
        FROM #cqv_timings AS t
        WHERE t.variant_id = @variant_id;

        DELETE
            w
        FROM #cqv_waits AS w
        WHERE w.variant_id = @variant_id;

        INSERT INTO
            #cqv_results
        WITH
            (TABLOCK)
        (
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

    FETCH NEXT
    FROM @variant_cursor
    INTO
        @variant_id,
        @variant_name,
        @variant_sql;
END;

/*
The table you actually read
*/
WITH
    timing_summary
(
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
        variant_id = t.variant_id,
        cpu_ms_avg = CONVERT(decimal(19, 2), AVG(t.cpu_ms * 1.0)),
        cpu_ms_min = MIN(t.cpu_ms),
        cpu_ms_max = MAX(t.cpu_ms),
        duration_ms_avg = CONVERT(decimal(19, 2), AVG(t.duration_ms)),
        duration_ms_min = MIN(t.duration_ms),
        duration_ms_max = MAX(t.duration_ms)
    FROM #cqv_timings AS t
    GROUP BY
        t.variant_id
),
    timing_median
(
    variant_id,
    cpu_ms_median,
    duration_ms_median
) AS
(
    SELECT DISTINCT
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
                        t.variant_id
                )
            )
    FROM #cqv_timings AS t
)
SELECT
    r.variant_id,
    r.variant_name,
    r.results_match,
    r.types_match,
    r.type_differences,
    control_caught = @control_caught,
    original_repeats = @original_repeats,
    r.result_rows,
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
    r.error_message
FROM #cqv_results AS r
LEFT JOIN timing_summary AS ts
  ON ts.variant_id = r.variant_id
LEFT JOIN timing_median AS tm
  ON tm.variant_id = r.variant_id
LEFT JOIN timing_summary AS o
  ON o.variant_id = @original_id
ORDER BY
    r.variant_id
OPTION(RECOMPILE);

/*
The waits, a second result set, after the one above so that nothing
that reads the first one changes. Every variant that ran gets a row for
every wait type that any variant waited on, with zeros where it did not,
so that a wait that one variant has and another does not is easy to see.
Each timed run counts, runs with no wait as zero, so the minimum and the
average mean something. wait_ms_by_run says which run had which wait.
When the DMV could not be read there are no rows, and the message
printed up top says why.
*/
IF @check_waits = 1
BEGIN
    WITH
        wait_types
    (
        wait_type
    ) AS
    (
        SELECT DISTINCT
            w.wait_type
        FROM #cqv_waits AS w
    ),
        wait_runs
    (
        variant_id,
        run,
        wait_type,
        waiting_tasks_count,
        wait_time_ms,
        signal_wait_time_ms
    ) AS
    (
        SELECT
            t.variant_id,
            t.run,
            wt.wait_type,
            waiting_tasks_count = ISNULL(w.waiting_tasks_count, 0),
            wait_time_ms = ISNULL(w.wait_time_ms, 0),
            signal_wait_time_ms = ISNULL(w.signal_wait_time_ms, 0)
        FROM #cqv_timings AS t
        CROSS JOIN wait_types AS wt
        LEFT JOIN #cqv_waits AS w
          ON  w.variant_id = t.variant_id
          AND w.run = t.run
          AND w.wait_type = wt.wait_type
    )
    SELECT
        r.variant_id,
        r.variant_name,
        wr.wait_type,
        runs_with_wait =
            SUM
            (
                CASE
                    WHEN wr.wait_time_ms > 0
                    THEN 1
                    ELSE 0
                END
            ),
        wait_ms_avg = CONVERT(decimal(19, 2), AVG(wr.wait_time_ms * 1.0)),
        wait_ms_min = MIN(wr.wait_time_ms),
        wait_ms_max = MAX(wr.wait_time_ms),
        signal_ms_avg = CONVERT(decimal(19, 2), AVG(wr.signal_wait_time_ms * 1.0)),
        waiting_tasks_avg = CONVERT(decimal(19, 2), AVG(wr.waiting_tasks_count * 1.0)),
        wait_ms_by_run =
            STUFF
            (
                (
                    SELECT
                        N', ' +
                        CONVERT(nvarchar(11), br.run) +
                        N'=' +
                        CONVERT(nvarchar(20), br.wait_time_ms)
                    FROM wait_runs AS br
                    WHERE br.variant_id = wr.variant_id
                    AND   br.wait_type = wr.wait_type
                    ORDER BY
                        br.run
                    FOR
                        XML
                        PATH(N''),
                        TYPE
                ).value('(./text())[1]', 'nvarchar(max)'),
                1,
                2,
                N''
            )
    FROM wait_runs AS wr
    JOIN #cqv_results AS r
      ON r.variant_id = wr.variant_id
    GROUP BY
        r.variant_id,
        r.variant_name,
        wr.variant_id,
        wr.wait_type
    ORDER BY
        wr.wait_type,
        r.variant_id
    OPTION(RECOMPILE);
END;

END; /*Final end*/
GO
