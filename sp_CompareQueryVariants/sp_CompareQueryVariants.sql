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

Copyright 2026 Darling Data, LLC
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
    EXECUTE (N'CREATE PROCEDURE dbo.sp_CompareQueryVariants AS RETURN 138;');
GO

ALTER PROCEDURE
    dbo.sp_CompareQueryVariants
(
    @runs integer = 3, /*timed runs per variant, after the untimed one*/
    @result_columns nvarchar(max) = NULL, /*only when the original can't be described, e.g. it uses temp tables: N'user_id integer NULL, display_name nvarchar(40) NULL'*/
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
SET XACT_ABORT OFF;

/*Version*/
SELECT
    @version = '1.12',
    @version_date = '20261213';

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
    SELECT '' UNION ALL
    SELECT 'run me on a test copy of the database, never on production:' UNION ALL
    SELECT 'i execute the text in #variants as you, with your permissions, and every variant runs @runs + 1 times' UNION ALL
    SELECT 'i never clear the buffer pool or the plan cache, so the first untimed run warms the cache for the timed runs' UNION ALL
    SELECT 'do not call me inside a transaction you want to keep: a variant that errors rolls back the open transaction' UNION ALL
    SELECT '' UNION ALL
    SELECT 'how i compare results:' UNION ALL
    SELECT 'every variant''s rows are compared to the original''s with EXCEPT in both directions, plus a count of each distinct row, so duplicates count' UNION ALL
    SELECT 'strings are compared in a binary collation with their length in bytes, so case, accents and trailing spaces count' UNION ALL
    SELECT 'column names and the order of the rows do not count; columns are compared by position' UNION ALL
    SELECT 'a variant''s columns are converted to the types of the original''s columns when its rows are captured, so a narrower type can hide a difference' UNION ALL
    SELECT '' UNION ALL
    SELECT 'how i check myself:' UNION ALL
    SELECT 'after the original runs, i compare its results to a copy with one row removed, and to a copy with one row added' UNION ALL
    SELECT 'the comparison has to report both as different. control_caught says if it did' UNION ALL
    SELECT 'if it did not, results_match says untrusted, and you should not believe any match' UNION ALL
    SELECT 'if the original returns no rows, there is nothing to remove, and control_caught says could not run' UNION ALL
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
                WHEN N'@result_columns' THEN 'a column list for a table definition, e.g. N''user_id integer NULL, display_name nvarchar(40) NULL'''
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
                WHEN N'@help' THEN '0'
                WHEN N'@debug' THEN '0'
                WHEN N'@version' THEN 'none; OUTPUT'
                WHEN N'@version_date' THEN 'none; OUTPUT'
                ELSE 'not documented'
            END
    FROM sys.all_parameters AS ap
    INNER JOIN sys.all_objects AS o
      ON ap.object_id = o.object_id
    INNER JOIN sys.types AS t
      ON  ap.system_type_id = t.system_type_id
      AND ap.user_type_id = t.user_type_id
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
            ('results_match', 'original for the original; yes if the results are identical to the original''s; NO if they differ; error if the variant failed; untrusted if the comparison check failed (see control_caught)'),
            ('control_caught', 'yes if the comparison reported a removed row and an added row as different; NO if it did not, and no match can be trusted; could not run if the original returned no rows'),
            ('result_rows', 'rows the untimed run returned'),
            ('missing_rows', 'distinct rows in the original that are not in the variant'),
            ('extra_rows', 'distinct rows in the variant that are not in the original'),
            ('counts_differ', 'distinct rows that appear a different number of times in the variant, which finds duplicates that EXCEPT cannot'),
            ('cpu_ms_avg', 'average CPU time of the timed runs, in milliseconds'),
            ('cpu_ms_min', 'lowest CPU time of the timed runs'),
            ('cpu_ms_median', 'median CPU time of the timed runs'),
            ('cpu_ms_max', 'highest CPU time of the timed runs'),
            ('duration_ms_avg', 'average elapsed time of the timed runs, in milliseconds'),
            ('duration_ms_min', 'lowest elapsed time of the timed runs'),
            ('duration_ms_median', 'median elapsed time of the timed runs'),
            ('duration_ms_max', 'highest elapsed time of the timed runs'),
            ('duration_vs_original', 'average elapsed time divided by the original''s; under 1 is faster'),
            ('error_message', 'the error, when results_match is error')
    ) AS rc (result_column, description);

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

Copyright 2026 Darling Data, LLC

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
    @describe_error nvarchar(4000) = NULL,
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
                            WHEN d.system_type_name = N'xml'
                            THEN N'nvarchar(max)'
                            WHEN d.system_type_name = N'text'
                            THEN N'varchar(max)'
                            WHEN d.system_type_name = N'ntext'
                            THEN N'nvarchar(max)'
                            WHEN d.system_type_name = N'image'
                            THEN N'varbinary(max)'
                            ELSE d.system_type_name
                        END +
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

IF @debug = 1
BEGIN
    PRINT @sql;
END;

EXECUTE sys.sp_executesql
    @sql;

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
98 sql_variant, 240 the CLR types (hierarchyid, geometry,
geography), which get compared as bytes.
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
                        WHEN c.system_type_id = 98
                        THEN QUOTENAME(c.name) + N', ' +
                             N'h' + CONVERT(nvarchar(10), c.column_id) + N'_text = CASE WHEN SQL_VARIANT_PROPERTY(' + QUOTENAME(c.name) + N', ''BaseType'') IN (''varchar'', ''char'', ''nvarchar'', ''nchar'') THEN CONVERT(nvarchar(max), ' + QUOTENAME(c.name) + N') COLLATE Latin1_General_100_BIN2 END, ' +
                             N'h' + CONVERT(nvarchar(10), c.column_id) + N'_bytes = DATALENGTH(' + QUOTENAME(c.name) + N')'
                        WHEN c.system_type_id = 240
                        THEN N'CONVERT(varbinary(max), ' + QUOTENAME(c.name) + N')'
                        ELSE QUOTENAME(c.name)
                    END
                FROM tempdb.sys.columns AS c
                WHERE c.object_id = OBJECT_ID(N'tempdb..#cqv_original_results')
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
                        WHEN c.system_type_id IN (167, 175, 231, 239)
                        THEN N', h' + CONVERT(nvarchar(10), c.column_id) + N'_bytes'
                        WHEN c.system_type_id = 98
                        THEN N', h' + CONVERT(nvarchar(10), c.column_id) + N'_text, h' + CONVERT(nvarchar(10), c.column_id) + N'_bytes'
                        ELSE N''
                    END
                FROM tempdb.sys.columns AS c
                WHERE c.object_id = OBJECT_ID(N'tempdb..#cqv_original_results')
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
    FROM (SELECT ' + @compare_select + N' FROM #cqv_original_results) AS o

    EXCEPT

    SELECT
        ' + @compare_names + N'
    FROM (SELECT ' + @compare_select + N' FROM #cqv_variant_results) AS v
) AS x;

SELECT
    @extra_rows = COUNT_BIG(*)
FROM
(
    SELECT
        ' + @compare_names + N'
    FROM (SELECT ' + @compare_select + N' FROM #cqv_variant_results) AS v

    EXCEPT

    SELECT
        ' + @compare_names + N'
    FROM (SELECT ' + @compare_select + N' FROM #cqv_original_results) AS o
) AS x;

SELECT
    @counts_differ = COUNT_BIG(*)
FROM
(
    SELECT
        ' + @compare_names + N',
        row_count = COUNT_BIG(*)
    FROM (SELECT ' + @compare_select + N' FROM #cqv_original_results) AS o
    GROUP BY
        ' + @compare_names + N'

    EXCEPT

    SELECT
        ' + @compare_names + N',
        row_count = COUNT_BIG(*)
    FROM (SELECT ' + @compare_select + N' FROM #cqv_variant_results) AS v
    GROUP BY
        ' + @compare_names + N'
) AS x;';

IF @debug = 1
BEGIN
    PRINT @compare_sql;
END;

CREATE TABLE
    #cqv_results
(
    variant_id integer NOT NULL,
    variant_name nvarchar(100) NOT NULL,
    results_match varchar(10) NULL,
    result_rows bigint NULL,
    missing_rows bigint NULL,
    extra_rows bigint NULL,
    counts_differ bigint NULL,
    error_message nvarchar(4000) NULL
);

CREATE TABLE
    #cqv_timings
(
    variant_id integer NOT NULL,
    run integer NOT NULL,
    cpu_ms bigint NOT NULL,
    duration_ms bigint NOT NULL
);

SET @variant_cursor =
    CURSOR
    LOCAL
    FAST_FORWARD
FOR
SELECT
    v.variant_id,
    v.variant_name,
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
        @counts_differ = NULL;

    BEGIN TRY
        /*
        The untimed run: results go where the comparison can see them
        */
        TRUNCATE TABLE #cqv_variant_results;

        IF @variant_id = @original_id
        BEGIN
            INSERT
                #cqv_original_results
            EXECUTE sys.sp_executesql
                @variant_sql;

            SELECT
                @original_rows = COUNT_BIG(*)
            FROM #cqv_original_results AS o;

            SET @result_rows = @original_rows;

            /*
            The positive control (#970). A comparison that checks nothing
            reports every variant as a match, so before any variant is
            compared, the comparison has to find two differences it
            was told to find: a copy of the original's results with
            one row removed, and a copy with one row added. The added
            row is a duplicate, which EXCEPT can't see, so that
            one only passes when the counts work. Anything that goes
            wrong while running the checks counts as not caught.
            */
            IF @original_rows = 0
            BEGIN
                SET @control_caught = 'could not run';
            END;
            ELSE
            BEGIN
                BEGIN TRY
                    SET @sql = N'
INSERT #cqv_variant_results SELECT * FROM #cqv_original_results;
DELETE TOP (1) cv FROM #cqv_variant_results AS cv;';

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

                    SET @sql = N'
INSERT #cqv_variant_results SELECT * FROM #cqv_original_results;
INSERT #cqv_variant_results SELECT TOP (1) * FROM #cqv_original_results;';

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

                    SET @control_caught =
                        CASE
                            WHEN @control_removed_caught = 1
                            AND  @control_added_caught = 1
                            THEN 'yes'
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
                    RAISERROR(N'The check on the comparison failed, so no match from this run can be trusted. %s', 10, 1, @control_error) WITH NOWAIT;
                END;

                SELECT
                    @missing_rows = NULL,
                    @extra_rows = NULL,
                    @counts_differ = NULL;

                TRUNCATE TABLE #cqv_variant_results;
            END;

            IF @original_rows = 0
            BEGIN
                RAISERROR(N'The original returned no rows, so the check on the comparison could not run.', 10, 1) WITH NOWAIT;
            END;
        END;
        ELSE
        BEGIN
            INSERT
                #cqv_variant_results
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
        END;

        INSERT INTO
            #cqv_results
        (
            variant_id,
            variant_name,
            results_match,
            result_rows,
            missing_rows,
            extra_rows,
            counts_differ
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
                THEN 'yes'
                ELSE 'NO'
            END,
            @result_rows,
            @missing_rows,
            @extra_rows,
            @counts_differ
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

            INSERT
                #cqv_variant_results
            EXECUTE sys.sp_executesql
                @variant_sql;

            SET @end_time = SYSDATETIME();

            SELECT
                @cpu_after = der.cpu_time
            FROM sys.dm_exec_requests AS der
            WHERE der.session_id = @@SPID;

            INSERT INTO
                #cqv_timings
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
                DATEDIFF_BIG(MILLISECOND, @start_time, @end_time)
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
        (
            variant_id,
            variant_name,
            results_match,
            error_message
        )
        VALUES
        (
            @variant_id,
            @variant_name,
            'error',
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
        t.variant_id,
        AVG(t.cpu_ms),
        MIN(t.cpu_ms),
        MAX(t.cpu_ms),
        AVG(t.duration_ms),
        MIN(t.duration_ms),
        MAX(t.duration_ms)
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
        t.variant_id,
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
    control_caught = @control_caught,
    r.result_rows,
    r.missing_rows,
    r.extra_rows,
    r.counts_differ,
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
