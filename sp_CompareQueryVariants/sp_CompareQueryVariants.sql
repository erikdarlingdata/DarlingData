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
    SELECT '3. run me from the database the queries belong to; every variant runs in the database you call me from' UNION ALL
    SELECT '   call me as dbo.sp_CompareQueryVariants: a call as master.dbo.sp_CompareQueryVariants runs every variant in master' UNION ALL
    SELECT '' UNION ALL
    SELECT 'run me on a test copy of the database, never on production:' UNION ALL
    SELECT 'i execute the text in #variants as you, with your permissions, and every variant runs @runs + 1 times' UNION ALL
    SELECT 'i never clear the buffer pool or the plan cache, so the first untimed run warms the cache for the timed runs' UNION ALL
    SELECT 'do not call me inside a transaction: a variant that errors rolls back the open transaction, and my work tables with it, so i refuse to run' UNION ALL
    SELECT '' UNION ALL
    SELECT 'how i compare results:' UNION ALL
    SELECT 'every variant''s rows are compared to the original''s with EXCEPT in both directions, plus a count of each distinct row, so duplicates count' UNION ALL
    SELECT 'strings are compared in a binary collation with their length in bytes, so case, accents and trailing spaces count' UNION ALL
    SELECT 'xml columns are captured as xml and compared as their text in a binary collation, with the length of that text in bytes' UNION ALL
    SELECT 'sql_variant values are compared with their base type, precision, scale and max length, so int 1 and smallmoney 1 are different' UNION ALL
    SELECT 'binary and varbinary values are compared with their length too, because EXCEPT ignores trailing zero bytes' UNION ALL
    SELECT 'datetimeoffset values are compared with their offset too, because EXCEPT compares them as a moment in UTC, so 10:00 +00:00 and 11:00 +01:00 are different' UNION ALL
    SELECT 'column names do not count; columns are compared by position' UNION ALL
    SELECT 'the order of the rows does not count either, unless you set @check_order = 1 (see how i check the order)' UNION ALL
    SELECT 'string columns are captured in the collation they have in the original, so characters outside tempdb''s code page are not lost' UNION ALL
    SELECT 'rowversion and timestamp columns are captured as binary(8), because a rowversion column can''t be inserted into' UNION ALL
    SELECT 'a variant''s columns are converted to the types of the original''s columns when its rows are captured, so a narrower type can hide a difference' UNION ALL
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
                WHEN N'@result_columns' THEN 'only when the original can''t be described, e.g. it uses temp tables'
                WHEN N'@check_order' THEN 'also check that the rows come back in the same order as the original''s; needs a unique ORDER BY in the original'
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
                WHEN N'@result_columns' THEN 'a column list for a table definition, e.g. N''user_id integer NULL, display_name nvarchar(40) NULL'' (every column has to allow NULL)'
                WHEN N'@check_order' THEN '0 or 1; NULL is treated as 0'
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
    WHERE o.name = N'sp_CompareQueryVariants'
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
            ('results_match', 'original for the original; yes if the results and their types are identical to the original''s; types differ if the values match but the types do not (see type_differences); order differs if the rows match but not in order (only with @check_order = 1; see order_matches); NO if the values differ; error if the variant failed; untrusted if the comparison check failed (see control_caught)'),
            ('types_match', 'original for the original; yes if the variant''s result column types are the same as the original''s; NO if they differ; not checked if the variant could not be described (see type_differences), in which case results_match comes from the values alone'),
            ('type_differences', 'the columns whose types differ, e.g. c2: int in the original, decimal(10,2) here; or why the types were not checked'),
            ('order_matches', 'original for the original; with @check_order = 1: yes if the rows come back in the same order as the original''s, NO if they do not, not checked if the values differ or the variant failed; not checked for every variant when @check_order = 0'),
            ('control_caught', 'yes if the comparison reported a removed row, an added row, and a changed value as different (and, with @check_order = 1, a changed order); NO if it did not, and no match can be trusted; could not run if the original returned no rows, only NULLs, or (with @check_order = 1) only identical rows'),
            ('result_rows', 'rows the untimed run returned'),
            ('missing_rows', 'distinct rows in the original that are not in the variant'),
            ('extra_rows', 'distinct rows in the variant that are not in the original'),
            ('counts_differ', 'distinct rows that appear a different number of times in the variant, which finds duplicates that EXCEPT cannot'),
            ('cpu_ms_avg', 'average CPU time of the timed runs, in milliseconds (SQL Server reports CPU time in whole milliseconds)'),
            ('cpu_ms_min', 'lowest CPU time of the timed runs'),
            ('cpu_ms_median', 'median CPU time of the timed runs'),
            ('cpu_ms_max', 'highest CPU time of the timed runs'),
            ('duration_ms_avg', 'average elapsed time of the timed runs, in milliseconds, with fractions'),
            ('duration_ms_min', 'lowest elapsed time of the timed runs'),
            ('duration_ms_median', 'median elapsed time of the timed runs'),
            ('duration_ms_max', 'highest elapsed time of the timed runs'),
            ('duration_vs_original', 'average elapsed time divided by the original''s; under 1 is faster'),
            ('error_message', 'the error, when results_match is error')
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
    @column_list nvarchar(max) = N'',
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

IF EXISTS
(
    SELECT
        1/0
    FROM #variants AS v
    GROUP BY
        v.variant_id
    HAVING
        COUNT_BIG(*) > 1
)
BEGIN
    RAISERROR(N'variant_id has to be different in every row of #variants. The lowest one is the original, and two rows with it would both run as the original.', 11, 1) WITH NOWAIT;
    RETURN;
END;

SELECT TOP (1)
    @original_id = v.variant_id,
    @original_sql = v.variant_sql
FROM #variants AS v
ORDER BY
    v.variant_id;

IF @original_sql IS NULL
BEGIN
    RAISERROR(N'#variants is empty, or the original has no SQL in it.', 11, 1) WITH NOWAIT;
    RETURN;
END;

/*
Work out the shape of the results from the original.
Columns get positional names (c1, c2, ...) because
the comparison is positional anyway, and because
the same alias on two columns is easy to do by accident.
*/
IF @result_columns IS NULL
BEGIN
    SELECT TOP (1)
        @describe_error = d.error_message
    FROM sys.dm_exec_describe_first_result_set(@original_sql, NULL, 0) AS d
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
                    FROM sys.dm_exec_describe_first_result_set(@original_sql, NULL, 0) AS d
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

IF @debug = 1
BEGIN
    RAISERROR(N'Result columns: %s', 0, 1, @result_columns) WITH NOWAIT;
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
    PRINT @sql;
END;

EXECUTE sys.sp_executesql
    @sql;

/*
If the ALTER failed (a typo in a type, an empty list), the tables still hold
only the placeholder bit column. Carrying on would capture a one-column result
into that bit column, and every non-zero number would compare as 1.
*/
IF COL_LENGTH(N'tempdb..#cqv_original_results', N'harness_placeholder') IS NOT NULL
OR COL_LENGTH(N'tempdb..#cqv_variant_results', N'harness_placeholder') IS NOT NULL
BEGIN
    RAISERROR(N'Couldn''t build the capture tables from the result columns. Check @result_columns: it has to be a column list for a table definition, e.g. N''user_id integer NULL, display_name nvarchar(40) NULL''.', 11, 1) WITH NOWAIT;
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
    d.system_type_name,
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
What the comparison looks at. Temp tables get tempdb's
collation, which usually ignores case, so UPPER() on a
column would still "match". String columns get compared
as nvarchar with a binary collation, and with their length
in bytes, because = ignores trailing spaces under every
collation. sql_variant columns keep their own comparison,
plus the same exact-string one. Every column gets a new
name (h1, h1_bytes, ...), so nothing can collide.
167 varchar, 175 char, 231 nvarchar and sysname, 239 nchar,
98 sql_variant, 241 xml, which gets compared as its text in
the same way (EXCEPT and GROUP BY can't take xml), 240 the CLR types
(hierarchyid, geometry, geography), which get compared as bytes. EXCEPT ignores trailing
zero bytes in binary and varbinary, so those get their length too
(165 varbinary, 173 binary), and it compares datetimeoffset as a
moment in UTC, so 43 gets its offset (#970).
*/
SELECT
    @compare_select =
        STUFF
        (
            (
                SELECT
                    N', h' + CONVERT(nvarchar(10), c.column_id) + N' = ' +
                    CASE
                        WHEN c.system_type_id IN (167, 175, 231, 239)
                        THEN N'CONVERT(nvarchar(max), ' + QUOTENAME(c.name) + N') COLLATE Latin1_General_100_BIN2, ' +
                             N'h' + CONVERT(nvarchar(10), c.column_id) + N'_bytes = DATALENGTH(' + QUOTENAME(c.name) + N')'
                        WHEN c.system_type_id = 241
                        THEN N'CONVERT(nvarchar(max), ' + QUOTENAME(c.name) + N') COLLATE Latin1_General_100_BIN2, ' +
                             N'h' + CONVERT(nvarchar(10), c.column_id) + N'_bytes = DATALENGTH(CONVERT(nvarchar(max), ' + QUOTENAME(c.name) + N'))'
                        WHEN c.system_type_id = 98
                        THEN QUOTENAME(c.name) + N', ' +
                             N'h' + CONVERT(nvarchar(10), c.column_id) + N'_text = CASE WHEN SQL_VARIANT_PROPERTY(' + QUOTENAME(c.name) + N', ''BaseType'') IN (''varchar'', ''char'', ''nvarchar'', ''nchar'') THEN CONVERT(nvarchar(max), ' + QUOTENAME(c.name) + N') COLLATE Latin1_General_100_BIN2 END, ' +
                             N'h' + CONVERT(nvarchar(10), c.column_id) + N'_bytes = DATALENGTH(' + QUOTENAME(c.name) + N'), ' +
                             N'h' + CONVERT(nvarchar(10), c.column_id) + N'_props = CONVERT(nvarchar(200), SQL_VARIANT_PROPERTY(' + QUOTENAME(c.name) + N', ''BaseType'')) + N''|'' + CONVERT(nvarchar(200), SQL_VARIANT_PROPERTY(' + QUOTENAME(c.name) + N', ''Precision'')) + N''|'' + CONVERT(nvarchar(200), SQL_VARIANT_PROPERTY(' + QUOTENAME(c.name) + N', ''Scale'')) + N''|'' + CONVERT(nvarchar(200), SQL_VARIANT_PROPERTY(' + QUOTENAME(c.name) + N', ''MaxLength''))'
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
                        WHEN c.system_type_id IN (167, 175, 231, 239, 241)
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
This one statement compares the original's results to whatever
is in #cqv_variant_results. The variants and the checks on the
comparison itself all go through it, so a check can't pass
by using a different comparison than the one variants get.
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

IF @debug = 1
BEGIN
    PRINT @compare_sql;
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
    @order_differs = COUNT_BIG(*)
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
        PRINT @order_sql;
        PRINT @order_distinct_sql;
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
    order_matches varchar(11) NULL,
    error_message nvarchar(4000) NULL
);

CREATE TABLE
    #cqv_timings
(
    variant_id integer NOT NULL,
    run integer NOT NULL,
    cpu_ms bigint NOT NULL,
    duration_ms decimal(19, 3) NOT NULL
);

SET @variant_cursor =
    CURSOR
    LOCAL
    FAST_FORWARD
FOR
SELECT
    v.variant_id,
    variant_name = ISNULL(v.variant_name, N''),
    v.variant_sql
FROM #variants AS v
ORDER BY
    v.variant_id;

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
                        @compare_sql,
                        N'@missing_rows bigint OUTPUT, @extra_rows bigint OUTPUT, @counts_differ bigint OUTPUT',
                        @missing_rows OUTPUT,
                        @extra_rows OUTPUT,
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
                            N'@order_differs bigint OUTPUT',
                            @order_differs OUTPUT;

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
                        ELSE d.system_type_name
                    END,
                d.collation_name,
                d.error_message
            FROM sys.dm_exec_describe_first_result_set(@variant_sql, NULL, 0) AS d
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
                        WHEN @type_differences IS NULL
                        THEN 'yes'
                        ELSE 'NO'
                    END;
            END;

            INSERT INTO
                #cqv_variant_results
            WITH
                (TABLOCK)
            EXECUTE sys.sp_executesql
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
                    N'@order_differs bigint OUTPUT',
                    @order_differs OUTPUT;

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
        The timed runs. Everything lands in #cqv_variant_results,
        the original included, so every variant pays the same
        cost for the insert. CPU comes from this session's own
        request, and the clock is read in the same batch.
        */
        SET @run = 1;

        WHILE @run <= @runs
        BEGIN
            TRUNCATE TABLE #cqv_variant_results;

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
                @variant_sql;

            SET @end_time = SYSDATETIME();

            SELECT
                @cpu_after = der.cpu_time
            FROM sys.dm_exec_requests AS der
            WHERE der.session_id = @@SPID;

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
    END TRY
    BEGIN CATCH
        IF @@TRANCOUNT > 0
        BEGIN
            ROLLBACK;
        END;

        /*
        A variant that errors gets reported, and the rest still run.
        An original that errors means there's nothing to compare to.
        */
        IF @variant_id = @original_id
        BEGIN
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
            'not checked',
            N'the variant failed, see error_message',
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
    r.result_rows,
    r.missing_rows,
    r.extra_rows,
    r.counts_differ,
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

END; /*Final end*/
GO
