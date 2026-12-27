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
 ██████╗ ██╗   ██╗██╗ ██████╗██╗  ██╗██╗███████╗ ██████╗ █████╗  ██████╗██╗  ██╗███████╗
██╔═══██╗██║   ██║██║██╔════╝██║ ██╔╝██║██╔════╝██╔════╝██╔══██╗██╔════╝██║  ██║██╔════╝
██║   ██║██║   ██║██║██║     █████╔╝ ██║█████╗  ██║     ███████║██║     ███████║█████╗
██║▄▄ ██║██║   ██║██║██║     ██╔═██╗ ██║██╔══╝  ██║     ██╔══██║██║     ██╔══██║██╔══╝
╚██████╔╝╚██████╔╝██║╚██████╗██║  ██╗██║███████╗╚██████╗██║  ██║╚██████╗██║  ██║███████╗
 ╚══▀▀═╝  ╚═════╝ ╚═╝ ╚═════╝╚═╝  ╚═╝╚═╝╚══════╝ ╚═════╝╚═╝  ╚═╝ ╚═════╝╚═╝  ╚═╝╚══════╝

sp_QuickieCache: The plan cache companion to sp_QuickieStore.

Copyright 2027 Darling Data, LLC
https://www.erikdarling.com/

For usage and licensing details, run:
EXECUTE sp_QuickieCache
    @help = 1;

For working through errors:
EXECUTE sp_QuickieCache
    @debug = 1;

For support, head over to GitHub:
https://code.erikdarling.com

Uses the Pareto principle to find the vital few queries consuming
disproportionate resources across statements, procedures, functions,
and triggers. Scores across 7 dimensions using PERCENT_RANK and
surfaces queries with impact_score >= @impact_threshold, and those with
20% or more of the CPU or of the physical reads.

Data sources:
 * sys.dm_exec_query_stats      (statements)
 * sys.dm_exec_procedure_stats  (stored procedures)
 * sys.dm_exec_function_stats   (scalar/table-valued functions)
 * sys.dm_exec_trigger_stats    (triggers)

Memory grant columns need SQL Server 2016 or later.
Spill columns need SQL Server 2016 SP2 or 2017 CU3, or later.
*/

IF OBJECT_ID(N'dbo.sp_QuickieCache', N'P') IS NULL
BEGIN
    EXECUTE(N'CREATE PROCEDURE dbo.sp_QuickieCache AS RETURN 138;');
END;
GO

ALTER PROCEDURE
    dbo.sp_QuickieCache
(
    @top bigint = 10, /*candidates per metric dimension before dedup*/
    @sort_order varchar(20) = 'cpu', /*secondary sort after impact_score: cpu, duration, reads, writes, memory, spills, executions*/
    @database_name sysname = NULL, /*filter to a specific database*/
    @start_date datetime = NULL, /*only include plans created after this date*/
    @end_date datetime = NULL, /*only include plans created before this date*/
    @minimum_execution_count bigint = 2, /*noise floor for single-exec queries*/
    @ignore_system_databases bit = 1, /*exclude master, model, msdb, tempdb, and rdsadmin on Amazon RDS, unless @database_name names one*/
    @impact_threshold decimal(3, 2) = 0.50, /*minimum impact_score to surface (0.00-1.00)*/
    @find_single_use_plans bit = 0, /*show single-use plans consuming the most memory*/
    @find_duplicate_plans bit = 0, /*show query hashes with multiple cached plans*/
    @debug bit = 0, /*print diagnostics*/
    @help bit = 0, /*display parameter help*/
    @version varchar(30) = NULL OUTPUT, /*OUTPUT; for support*/
    @version_date datetime = NULL OUTPUT /*OUTPUT; for support*/
)
WITH RECOMPILE
AS
BEGIN
    SET NOCOUNT ON;
    SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

    /*
    Settings of the caller that change the answer: ROWCOUNT cuts off the
    collection statements, and NUMERIC_ROUNDABORT fails the decimal
    conversions. Both go back to the caller's value when the procedure ends.
    */
    SET ROWCOUNT 0;
    SET NUMERIC_ROUNDABORT OFF;
    SET IMPLICIT_TRANSACTIONS OFF; /*a caller with it on would be left with an open transaction*/

    SELECT
        @version = '2.0',
        @version_date = '20270101';

    /*
    ╔══════════════════════════════════════════════════╗
    ║  Help section                                    ║
    ╚══════════════════════════════════════════════════╝
    */
    IF @help = 1
    BEGIN
        /*
        Introduction
        */
        SELECT
            introduction =
                'hi, i''m sp_QuickieCache!' UNION ALL
        SELECT 'you got me from https://code.erikdarling.com' UNION ALL
        SELECT 'i analyze the plan cache to find the vital few queries consuming disproportionate resources' UNION ALL
        SELECT 'think of me as the plan cache companion to sp_QuickieStore' UNION ALL
        SELECT 'i score queries across 7 dimensions using Pareto (80/20) analysis' UNION ALL
        SELECT 'from your loving sql server consultant, erik darling: https://erikdarling.com';

        /*
        Parameters
        */
        SELECT
            parameter_name =
                ap.name,
            data_type =
                t.name,
            description =
                CASE ap.name
                    WHEN N'@top'
                    THEN N'candidates per metric dimension before dedup'
                    WHEN N'@sort_order'
                    THEN N'secondary sort after impact_score'
                    WHEN N'@database_name'
                    THEN N'filter to a specific database'
                    WHEN N'@start_date'
                    THEN N'only include plans created after this date'
                    WHEN N'@end_date'
                    THEN N'only include plans created before this date'
                    WHEN N'@minimum_execution_count'
                    THEN N'minimum execution count to include a query, or a query hash in the duplicate plans list'
                    WHEN N'@ignore_system_databases'
                    THEN N'exclude system databases (master, model, msdb, tempdb, and rdsadmin on Amazon RDS), unless @database_name names one'
                    WHEN N'@impact_threshold'
                    THEN N'minimum impact_score to surface in results; a large CPU or reads share is listed anyway'
                    WHEN N'@find_single_use_plans'
                    THEN N'show single-use plans consuming the most memory (with @find_duplicate_plans = 1 as well, both lists return)'
                    WHEN N'@find_duplicate_plans'
                    THEN N'show query hashes with multiple cached plans (with @find_single_use_plans = 1 as well, both lists return)'
                    WHEN N'@debug'
                    THEN N'print diagnostic information'
                    WHEN N'@help'
                    THEN N'how you got here'
                    WHEN N'@version'
                    THEN N'OUTPUT; for support'
                    WHEN N'@version_date'
                    THEN N'OUTPUT; for support'
                    ELSE N''
                END,
            valid_inputs =
                CASE ap.name
                    WHEN N'@top'
                    THEN N'a positive integer'
                    WHEN N'@sort_order'
                    THEN N'cpu, duration, reads, writes, memory, spills, executions'
                    WHEN N'@database_name'
                    THEN N'a valid database name'
                    WHEN N'@start_date'
                    THEN N'a valid datetime'
                    WHEN N'@end_date'
                    THEN N'a valid datetime'
                    WHEN N'@minimum_execution_count'
                    THEN N'a positive integer'
                    WHEN N'@ignore_system_databases'
                    THEN N'0 or 1'
                    WHEN N'@impact_threshold'
                    THEN N'0.00 to 1.00'
                    WHEN N'@find_single_use_plans'
                    THEN N'0 or 1'
                    WHEN N'@find_duplicate_plans'
                    THEN N'0 or 1'
                    WHEN N'@debug'
                    THEN N'0 or 1'
                    WHEN N'@help'
                    THEN N'0 or 1'
                    WHEN N'@version'
                    THEN N'none; OUTPUT'
                    WHEN N'@version_date'
                    THEN N'none; OUTPUT'
                    ELSE N''
                END,
            defaults =
                CASE ap.name
                    WHEN N'@top'
                    THEN N'10'
                    WHEN N'@sort_order'
                    THEN N'cpu'
                    WHEN N'@database_name'
                    THEN N'NULL'
                    WHEN N'@start_date'
                    THEN N'NULL'
                    WHEN N'@end_date'
                    THEN N'NULL'
                    WHEN N'@minimum_execution_count'
                    THEN N'2'
                    WHEN N'@ignore_system_databases'
                    THEN N'1'
                    WHEN N'@impact_threshold'
                    THEN N'0.50'
                    WHEN N'@find_single_use_plans'
                    THEN N'0'
                    WHEN N'@find_duplicate_plans'
                    THEN N'0'
                    WHEN N'@debug'
                    THEN N'0'
                    WHEN N'@help'
                    THEN N'0'
                    WHEN N'@version'
                    THEN N'none; OUTPUT'
                    WHEN N'@version_date'
                    THEN N'none; OUTPUT'
                    ELSE N''
                END
        FROM sys.all_parameters AS ap
        JOIN sys.all_objects AS o
          ON ap.object_id = o.object_id
        JOIN sys.types AS t
          ON  ap.system_type_id = t.system_type_id
          AND ap.user_type_id = t.user_type_id
        WHERE o.name = N'sp_QuickieCache'
        ORDER BY
            ap.parameter_id
        OPTION(MAXDOP 1, RECOMPILE);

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

    /*
    Some parameters can't be NULL
    */
    SELECT
        @top =
            ISNULL(@top, 10),
        @sort_order =
            ISNULL(@sort_order, 'cpu'),
        @minimum_execution_count =
            ISNULL(@minimum_execution_count, 2),
        @ignore_system_databases =
            ISNULL(@ignore_system_databases, 1),
        @impact_threshold =
            ISNULL(@impact_threshold, 0.50),
        @find_single_use_plans =
            ISNULL(@find_single_use_plans, 0),
        @find_duplicate_plans =
            ISNULL(@find_duplicate_plans, 0),
        @debug =
            ISNULL(@debug, 0);

    /*
    ╔══════════════════════════════════════════════════╗
    ║  Version detection                               ║
    ╚══════════════════════════════════════════════════╝
    */
    DECLARE
        @has_spills bit = 0,
        @has_memory_grants bit = 0,
        @database_id integer = NULL,
        /* Amazon RDS keeps its own code in rdsadmin; -1 is no database */
        @rdsadmin_database_id integer = ISNULL(DB_ID(N'rdsadmin'), -1);

    IF EXISTS
    (
        SELECT
            1/0
        FROM sys.all_columns AS ac
        WHERE ac.object_id = OBJECT_ID(N'sys.dm_exec_query_stats')
        AND   ac.name = N'total_spills'
    )
    BEGIN
        SELECT
            @has_spills = 1;
    END;

    IF EXISTS
    (
        SELECT
            1/0
        FROM sys.all_columns AS ac
        WHERE ac.object_id = OBJECT_ID(N'sys.dm_exec_query_stats')
        AND   ac.name = N'min_grant_kb'
    )
    BEGIN
        SELECT
            @has_memory_grants = 1;
    END;

    IF @debug = 1
    BEGIN
        DECLARE
            @debug_msg nvarchar(4000) = N'';

        SELECT
            @debug_msg =
                N'Has spill columns: ' + CONVERT(nvarchar(1), @has_spills) +
                N', Has memory grant columns: ' + CONVERT(nvarchar(1), @has_memory_grants);

        RAISERROR(N'%s', 0, 1, @debug_msg) WITH NOWAIT;
    END;

    /*
    ╔══════════════════════════════════════════════════╗
    ║  Parameter validation                            ║
    ╚══════════════════════════════════════════════════╝
    */
    IF @database_name IS NOT NULL
    BEGIN
        SELECT
            @database_id = DB_ID(@database_name);

        IF @database_id IS NULL
        BEGIN
            RAISERROR(N'Database [%s] does not exist on this server.', 16, 1, @database_name) WITH NOWAIT;
            RETURN;
        END;

        /*
        A system database named in @database_name
        is searched even with @ignore_system_databases = 1
        */
        IF @database_id <= 4
        OR @database_id = @rdsadmin_database_id
        BEGIN
            SELECT
                @ignore_system_databases = 0;
        END;
    END;

    IF @impact_threshold < 0.0
    OR @impact_threshold > 1.0
    BEGIN
        RAISERROR(N'@impact_threshold must be between 0.00 and 1.00.', 16, 1) WITH NOWAIT;
        RETURN;
    END;

    IF @top < 1
    BEGIN
        RAISERROR(N'@top must be at least 1.', 16, 1) WITH NOWAIT;
        RETURN;
    END;

    IF @start_date >= @end_date
    BEGIN
        RAISERROR(N'@start_date must be before @end_date.', 16, 1) WITH NOWAIT;
        RETURN;
    END;

    SELECT
        @sort_order = LOWER(LTRIM(RTRIM(@sort_order)));

    IF @sort_order NOT IN
       (
           'cpu', 'duration', 'reads', 'writes',
           'memory', 'spills', 'executions'
       )
    BEGIN
        RAISERROR(N'@sort_order must be one of: cpu, duration, reads, writes, memory, spills, executions.', 16, 1) WITH NOWAIT;
        RETURN;
    END;

    /*
    Query text that FOR XML refuses with error 6841: U+FFFE, U+FFFF, and
    half of a surrogate pair (half an emoji). Used with a binary collation
    by both lists and by the query results.
    */
    DECLARE
        @nonchar_any nvarchar(10) =
            N'%[' + CONVERT(nchar(1), 0xFEFF) + CONVERT(nchar(1), 0xFFFF) + N']%',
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
            N'[' + CONVERT(nchar(1), 0x00DC) + N'-' + CONVERT(nchar(1), 0xFFDF) + N']%';

    /*
    The texts that a list shows, and the code that makes them safe for
    FOR XML. Each list fills the table with what it shows, then runs it.
    */
    CREATE TABLE
        #quickie_cache_list_texts
    (
        list_key integer NULL,
        plan_handle varbinary(64) NULL,
        query_text nvarchar(max) COLLATE Latin1_General_BIN2 NULL
    );

    /*
    The plans that a list shows. TRY_CAST is written once, into this table:
    a CASE that tests and then returns it converts a large plan each time.
    plan_text is read first, so a lock never makes a plan convert twice.
    A plan that is not here as XML is NULL, and the list shows its text.
    */
    CREATE TABLE
        #quickie_cache_list_plans
    (
        id integer IDENTITY PRIMARY KEY,
        list_key integer NULL,
        plan_handle varbinary(64) NULL,
        statement_start_offset integer NOT NULL,
        statement_end_offset integer NOT NULL,
        plan_text nvarchar(max) NULL,
        query_plan xml NULL,
        is_read bit NULL
    );

    /* The name of each module, read once */
    CREATE TABLE
        #quickie_cache_object_names
    (
        id integer IDENTITY PRIMARY KEY,
        database_id integer NOT NULL,
        object_id integer NOT NULL,
        schema_name nvarchar(128) COLLATE DATABASE_DEFAULT NULL,
        object_name nvarchar(128) COLLATE DATABASE_DEFAULT NULL,
        is_read bit NULL,
        full_name AS
            CASE
                WHEN is_read = 0
                THEN N'object_id ' +
                     CONVERT(nvarchar(11), object_id) +
                     N' (a schema change holds a lock on it, so its name was not read)'
                ELSE ISNULL
                     (
                         QUOTENAME(schema_name) +
                         N'.' +
                         QUOTENAME(object_name),
                         N'object_id ' +
                         CONVERT(nvarchar(11), object_id) +
                         N' (no permission to see its name, or it was dropped)'
                     )
            END,
        UNIQUE (database_id, object_id)
    );

    /*
    The modules whose name could not be read. An open ALTER TABLE locks the
    table's triggers, and the text of a trigger waits for that lock too.
    */
    CREATE TABLE
        #quickie_cache_locked_modules
    (
        sql_handle varbinary(64) NOT NULL PRIMARY KEY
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
        @read_plans nvarchar(max) = N'',
        @read_names nvarchar(max) = N'',
        @read_synonyms nvarchar(max) = N'',
        @unread_plans bigint = 0,
        @unread_message nvarchar(400) =
            N'%I64d query plan(s) could not be read and are left out: another session is changing the schema of a table that they use. Run this again when that is done.';

    SELECT
        @read_plans =
            REPLACE(REPLACE(REPLACE(@bounded_read,
            N'{set}', N't.plan_text = qp.query_plan'),
            N'{from}', N'#quickie_cache_list_plans AS t
        OUTER APPLY sys.dm_exec_text_query_plan
        (
            t.plan_handle,
            t.statement_start_offset,
            t.statement_end_offset
        ) AS qp'),
            N'{table}', N'#quickie_cache_list_plans') + N'

    UPDATE
        t
    SET
        t.query_plan = TRY_CAST(t.plan_text AS xml)
    FROM #quickie_cache_list_plans AS t
    OPTION(RECOMPILE, MAXDOP 1);

    SELECT
        @unread_plans = COUNT_BIG(*)
    FROM #quickie_cache_list_plans AS t
    WHERE t.is_read = 0;';

    SELECT
        @read_names =
            REPLACE(REPLACE(REPLACE(@bounded_read,
            N'{set}', N't.schema_name = OBJECT_SCHEMA_NAME(t.object_id, t.database_id),
            t.object_name = OBJECT_NAME(t.object_id, t.database_id)'),
            N'{from}', N'#quickie_cache_object_names AS t'),
            N'{table}', N'#quickie_cache_object_names');

    SELECT
        @read_synonyms =
            REPLACE(REPLACE(REPLACE(@bounded_read,
            N'{set}', N't.is_synonym =
                CASE
                    WHEN OBJECT_ID
                         (
                             QUOTENAME(DB_NAME(t.caller_database_id)) +
                             N''.'' +
                             QUOTENAME(n.schema_name) +
                             N''.'' +
                             QUOTENAME(n.object_name),
                             N''SN''
                         ) IS NOT NULL
                    THEN 1
                    ELSE 0
                END'),
            N'{from}', N'#quickie_cache_called_synonyms AS t
        JOIN #quickie_cache_object_names AS n
          ON  n.database_id = t.database_id
          AND n.object_id = t.object_id'),
            N'{table}', N'#quickie_cache_called_synonyms');

    DECLARE
        @clean_texts nvarchar(max) = N'
    DECLARE
        @rounds integer = 0,
        @rows bigint = 1;

    /* One bad character of each text becomes ? in each round */
    WHILE @rows > 0
    AND   @rounds < 50
    BEGIN
        UPDATE
            lt
        SET
            lt.query_text = STUFF(lt.query_text, b.position, 1, N''?'')
        FROM #quickie_cache_list_texts AS lt
        CROSS APPLY
        (
            SELECT
                has_surrogate = PATINDEX(@surrogate_any, lt.query_text)
        ) AS h
        CROSS APPLY
        (
            SELECT
                position = MIN(v.position)
            FROM
            (
                VALUES
                    (NULLIF(PATINDEX(@nonchar_any, lt.query_text), 0)),
                    (CASE WHEN h.has_surrogate > 0 THEN NULLIF(PATINDEX(@surrogate_high_unpaired, lt.query_text), 0) END),
                    (CASE WHEN h.has_surrogate > 0 THEN NULLIF(PATINDEX(@surrogate_low_unpaired, lt.query_text), 0) + 1 END),
                    (CASE WHEN h.has_surrogate > 0 THEN NULLIF(PATINDEX(@surrogate_high_at_end, lt.query_text), 0) END),
                    (CASE WHEN h.has_surrogate > 0 THEN NULLIF(PATINDEX(@surrogate_low_at_start, lt.query_text), 0) END)
            ) AS v (position)
            WHERE v.position IS NOT NULL
        ) AS b
        WHERE b.position IS NOT NULL
        OPTION(RECOMPILE, MAXDOP 1);

        SELECT
            @rows = ROWCOUNT_BIG(),
            @rounds += 1;
    END;

    /* A text that still has bad characters is rebuilt from the hex of its characters */
    IF @rows > 0
    BEGIN
        UPDATE
            lt
        SET
            lt.query_text =
                CONVERT
                (
                    nvarchar(max),
                    CONVERT
                    (
                        varbinary(max),
                        (
                            SELECT
                                CASE
                                    WHEN u.this_unit = 0
                                    THEN ''''
                                    /* control characters, U+FFFE and U+FFFF */
                                    WHEN u.this_unit IN (1, 2, 3, 4, 5, 6, 7, 8, 11, 12, 14, 15, 16, 17, 18, 19, 20, 21,
                                        22, 23, 24, 25, 26, 27, 28, 29, 30, 31, 65534, 65535)
                                    THEN ''3F00''
                                    /* a high half with no low half after it */
                                    WHEN u.this_unit BETWEEN 55296 AND 56319
                                    AND  ISNULL(u.next_unit, 0) NOT BETWEEN 56320 AND 57343
                                    THEN ''3F00''
                                    /* a low half with no high half before it */
                                    WHEN u.this_unit BETWEEN 56320 AND 57343
                                    AND  ISNULL(u.previous_unit, 0) NOT BETWEEN 55296 AND 56319
                                    THEN ''3F00''
                                    ELSE CONVERT(char(4), CONVERT(binary(2), SUBSTRING(lt.query_text, n.n, 1)), 2)
                                END
                            FROM
                            (
                                SELECT TOP (DATALENGTH(lt.query_text) / 2)
                                    n =
                                        ROW_NUMBER() OVER
                                            (
                                                ORDER BY
                                                    1/0
                                            )
                                /* up to 16 million characters, with no catalog views in the plan */
                                FROM (VALUES (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0)) AS v1 (x)
                                CROSS JOIN (VALUES (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0)) AS v2 (x)
                                CROSS JOIN (VALUES (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0)) AS v3 (x)
                                CROSS JOIN (VALUES (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0)) AS v4 (x)
                                CROSS JOIN (VALUES (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0)) AS v5 (x)
                                CROSS JOIN (VALUES (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0), (0)) AS v6 (x)
                            ) AS n
                            CROSS APPLY
                            (
                                SELECT
                                    previous_unit = UNICODE(SUBSTRING(lt.query_text, n.n - 1, 1)),
                                    this_unit = UNICODE(SUBSTRING(lt.query_text, n.n, 1)),
                                    next_unit = UNICODE(SUBSTRING(lt.query_text, n.n + 1, 1))
                            ) AS u
                            ORDER BY
                                n.n
                            FOR
                                XML
                                PATH('''')
                        ),
                        2
                    )
                )
        FROM #quickie_cache_list_texts AS lt
        WHERE PATINDEX(@nonchar_any, lt.query_text) > 0
        OR    PATINDEX(@surrogate_high_unpaired, lt.query_text) > 0
        OR    PATINDEX(@surrogate_low_unpaired, lt.query_text) > 0
        OR    PATINDEX(@surrogate_high_at_end, lt.query_text) > 0
        OR    PATINDEX(@surrogate_low_at_start, lt.query_text) > 0
        OPTION(RECOMPILE, MAXDOP 1);
    END;

    /* Control characters, and the mark that ends the XML instruction. ?? would make a new mark out of ?>> */
    UPDATE
        lt
    SET
        lt.query_text =
            REPLACE
            (
                REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                    lt.query_text,
                NCHAR(31),N''?''),NCHAR(30),N''?''),NCHAR(29),N''?''),NCHAR(28),N''?''),NCHAR(27),N''?''),NCHAR(26),N''?''),NCHAR(25),N''?''),NCHAR(24),N''?''),NCHAR(23),N''?''),NCHAR(22),N''?''),
                NCHAR(21),N''?''),NCHAR(20),N''?''),NCHAR(19),N''?''),NCHAR(18),N''?''),NCHAR(17),N''?''),NCHAR(16),N''?''),NCHAR(15),N''?''),NCHAR(14),N''?''),NCHAR(12),N''?''),
                NCHAR(11),N''?''),NCHAR(8),N''?''),NCHAR(7),N''?''),NCHAR(6),N''?''),NCHAR(5),N''?''),NCHAR(4),N''?''),NCHAR(3),N''?''),NCHAR(2),N''?''),NCHAR(1),N''?''),NCHAR(0),N''''),
                N''?>'',
                N''? >''
            )
    FROM #quickie_cache_list_texts AS lt
    OPTION(RECOMPILE, MAXDOP 1);',
        @clean_texts_parameters nvarchar(400) = N'
        @nonchar_any nvarchar(10),
        @surrogate_any nvarchar(10),
        @surrogate_high_unpaired nvarchar(20),
        @surrogate_low_unpaired nvarchar(20),
        @surrogate_high_at_end nvarchar(10),
        @surrogate_low_at_start nvarchar(10)';

    /*
    ╔══════════════════════════════════════════════════╗
    ║  Single-use plans mode                           ║
    ╚══════════════════════════════════════════════════╝

    Shows the largest single-use plans by cached size,
    sorted by memory consumption descending.
    */
    IF @find_single_use_plans = 1
    BEGIN
        /*
        One row per single-use plan.

        This used to read sys.dm_exec_query_stats and keep the rows with
        execution_count = 1. Those rows are statements, not plans: an ad
        hoc batch of 24 statements that ran once came back as 24 rows with
        the same plan_handle, size, and text, so @top = 50 could show two
        plans. A plan is single-use when sys.dm_exec_cached_plans has
        usecounts = 1 for it, so the plans come from there. The health
        check counts the same plans, but only those with execution stats.
        Each DMV is read once:
        the statements of those plans only supply the compile and
        execution times and the hashes of the first statement.
        */
        CREATE TABLE
            #quickie_cache_single_use_plans
        (
            plan_handle varbinary(64) NOT NULL PRIMARY KEY,
            database_id integer NULL,
            size_in_bytes integer NOT NULL
        );

        CREATE TABLE
            #quickie_cache_single_use_statements
        (
            plan_handle varbinary(64) NOT NULL PRIMARY KEY,
            sql_handle varbinary(64) NULL,
            query_hash binary(8) NULL,
            query_plan_hash binary(8) NULL,
            creation_time datetime NULL,
            last_execution_time datetime NULL
        );

        INSERT
            #quickie_cache_single_use_plans
        WITH
            (TABLOCK)
        (
            plan_handle,
            database_id,
            size_in_bytes
        )
        SELECT
            cp.plan_handle,
            database_id =
                CONVERT(integer, pa.value),
            cp.size_in_bytes
        FROM sys.dm_exec_cached_plans AS cp
        CROSS APPLY
        (
            SELECT TOP (1)
                value = CONVERT(integer, pa.value)
            FROM sys.dm_exec_plan_attributes(cp.plan_handle) AS pa
            WHERE pa.attribute = N'dbid'
        ) AS pa
        WHERE cp.cacheobjtype = N'Compiled Plan'
        AND   cp.objtype IN (N'Adhoc', N'Prepared')
        AND   cp.usecounts = 1
        AND   (@ignore_system_databases = 0 OR ISNULL(CONVERT(integer, pa.value), 0) NOT IN (1, 2, 3, 4, @rdsadmin_database_id))
        AND   ISNULL(CONVERT(integer, pa.value), 0) < 32761
        AND   (@database_id IS NULL OR CONVERT(integer, pa.value) = @database_id)
        OPTION(RECOMPILE, MAXDOP 1);

        INSERT
            #quickie_cache_single_use_statements
        WITH
            (TABLOCK)
        (
            plan_handle,
            sql_handle,
            query_hash,
            query_plan_hash,
            creation_time,
            last_execution_time
        )
        SELECT
            x.plan_handle,
            x.sql_handle,
            x.query_hash,
            x.query_plan_hash,
            x.creation_time,
            x.last_execution_time
        FROM
        (
            SELECT
                qs.plan_handle,
                qs.sql_handle,
                qs.query_hash,
                qs.query_plan_hash,
                creation_time =
                    MIN(qs.creation_time) OVER
                    (
                        PARTITION BY
                            qs.plan_handle
                    ),
                last_execution_time =
                    MAX(qs.last_execution_time) OVER
                    (
                        PARTITION BY
                            qs.plan_handle
                    ),
                n =
                    ROW_NUMBER() OVER
                    (
                        PARTITION BY
                            qs.plan_handle
                        ORDER BY
                            qs.statement_start_offset
                    )
            FROM sys.dm_exec_query_stats AS qs
            WHERE EXISTS
            (
                SELECT
                    1/0
                FROM #quickie_cache_single_use_plans AS sup
                WHERE sup.plan_handle = qs.plan_handle
            )
        ) AS x
        WHERE x.n = 1
        OPTION(RECOMPILE, MAXDOP 1);

        /* The texts of the plans that the list shows */
        INSERT
            #quickie_cache_list_texts
        WITH
            (TABLOCK)
        (
            plan_handle,
            query_text
        )
        SELECT TOP (@top)
            sup.plan_handle,
            st.text
        FROM #quickie_cache_single_use_plans AS sup
        LEFT JOIN #quickie_cache_single_use_statements AS sus
          ON sus.plan_handle = sup.plan_handle
        OUTER APPLY sys.dm_exec_sql_text(sup.plan_handle) AS st
        WHERE (@start_date IS NULL OR sus.creation_time >= @start_date)
        AND   (@end_date   IS NULL OR sus.creation_time <  @end_date)
        ORDER BY
            sup.size_in_bytes DESC
        OPTION(RECOMPILE, MAXDOP 1);

        EXECUTE sys.sp_executesql
            @clean_texts,
            @clean_texts_parameters,
            @nonchar_any,
            @surrogate_any,
            @surrogate_high_unpaired,
            @surrogate_low_unpaired,
            @surrogate_high_at_end,
            @surrogate_low_at_start;

        INSERT
            #quickie_cache_list_plans
        WITH
            (TABLOCK)
        (
            plan_handle,
            statement_start_offset,
            statement_end_offset
        )
        SELECT
            lt.plan_handle,
            0,
            -1
        FROM #quickie_cache_list_texts AS lt
        OPTION(RECOMPILE, MAXDOP 1);

        EXECUTE sys.sp_executesql
            @read_plans,
            N'@unread_plans bigint OUTPUT',
            @unread_plans OUTPUT;

        IF @unread_plans > 0
        BEGIN
            RAISERROR(@unread_message, 10, 1, @unread_plans) WITH NOWAIT;
        END;

        SELECT TOP (@top)
            database_name =
                DB_NAME(sup.database_id),
            sus.creation_time,
            sus.last_execution_time,
            plan_age =
                CASE
                    WHEN ages.plan_age_minutes >= 1440
                    THEN CONVERT(varchar(10), ages.plan_age_minutes / 1440) + 'd '
                    ELSE N''
                END +
                CONVERT(varchar(10), (ages.plan_age_minutes / 60) % 24) + 'h ' +
                CONVERT(varchar(10), ages.plan_age_minutes % 60) + 'm',
            time_since_last_execution =
                CASE
                    WHEN ages.idle_minutes >= 1440
                    THEN CONVERT(varchar(10), ages.idle_minutes / 1440) + 'd '
                    ELSE N''
                END +
                CONVERT(varchar(10), (ages.idle_minutes / 60) % 24) + 'h ' +
                CONVERT(varchar(10), ages.idle_minutes % 60) + 'm',
            cached_plan_size_kb =
                sup.size_in_bytes / 1024,
            clear_plan_command =
                N'DBCC FREEPROCCACHE (' +
                CONVERT
                (
                    nvarchar(max),
                    sup.plan_handle,
                    1
                ) + N');',
            query_text =
                (
                    SELECT
                        [processing-instruction(query)] =
                            lt.query_text
                    FOR
                        XML
                        PATH(N''),
                        TYPE
                ),
            query_plan =
                CASE
                    WHEN lp.query_plan IS NOT NULL
                    THEN lp.query_plan
                    ELSE
                    (
                        SELECT
                            [processing-instruction(query_plan)] =
                                N'-- ' + NCHAR(13) + NCHAR(10) +
                                N'-- This is a huge query plan.' + NCHAR(13) + NCHAR(10) +
                                N'-- Remove the headers and footers, save it as a .sqlplan file, and re-open it.' + NCHAR(13) + NCHAR(10) +
                                NCHAR(13) + NCHAR(10) +
                                REPLACE(lp.plan_text, N'<RelOp', NCHAR(13) + NCHAR(10) + N'<RelOp') +
                                NCHAR(13) + NCHAR(10) COLLATE Latin1_General_Bin2
                        FOR
                            XML
                            PATH(N''),
                            TYPE
                    )
                END,
            sus.query_hash,
            sus.query_plan_hash,
            sus.sql_handle,
            sup.plan_handle
        FROM #quickie_cache_single_use_plans AS sup
        /*
        A batch that only calls a procedure has a cached plan and no
        query stats. The health check counts it, so list it too, with
        no times or hashes. Its text comes from the plan handle.
        */
        LEFT JOIN #quickie_cache_single_use_statements AS sus
          ON sus.plan_handle = sup.plan_handle
        JOIN #quickie_cache_list_texts AS lt
          ON lt.plan_handle = sup.plan_handle
        /*
        One elapsed-minutes figure per age, taken from a seconds
        DATEDIFF, then split into days, hours and minutes. DATEDIFF
        counts boundaries crossed, so taking the day, hour and minute
        parts as three separate DATEDIFFs added a day or an hour to any
        age that crossed midnight or the top of an hour.
        */
        CROSS APPLY
        (
            SELECT
                plan_age_minutes =
                    DATEDIFF(SECOND, sus.creation_time, GETDATE()) / 60,
                idle_minutes =
                    DATEDIFF(SECOND, sus.last_execution_time, GETDATE()) / 60
        ) AS ages
        JOIN #quickie_cache_list_plans AS lp
          ON lp.plan_handle = sup.plan_handle
        /* Honor @start_date / @end_date the same as the statement /
           procedure / function / trigger paths below — the filters
           were documented as applying to all modes, but this
           @find_single_use_plans branch silently ignored them before. */
        WHERE (@start_date IS NULL OR sus.creation_time >= @start_date)
        AND   (@end_date   IS NULL OR sus.creation_time <  @end_date)
        ORDER BY
            sup.size_in_bytes DESC
        OPTION(RECOMPILE, MAXDOP 1);

        /*
        With @find_duplicate_plans = 1 as well, fall through so the
        duplicate plans list returns after this one; this used to RETURN
        here and the second list never ran, with no message.
        */
        IF @find_duplicate_plans = 0
        BEGIN
            RETURN;
        END;
    END;

    /*
    ╔══════════════════════════════════════════════════╗
    ║  Duplicate plans mode                            ║
    ╚══════════════════════════════════════════════════╝

    Shows query hashes that have been compiled into
    multiple cached plans, sorted by plan count descending.

    Grouped by database, query_hash and object rather than query_hash alone.
    The same query text can hash identically across unrelated databases,
    and procedures, functions and triggers can share a statement. Their
    plans are not duplicates of each other. An sql_handle that starts with
    0x03 belongs to an object and is the same for all of its plans; ad hoc
    and prepared handles count as one group.
    */
    IF @find_duplicate_plans = 1
    BEGIN
        /* Find the triggers whose text can't be read now */
        INSERT
            #quickie_cache_object_names
        WITH
            (TABLOCK)
        (
            database_id,
            object_id
        )
        SELECT DISTINCT
            os.database_id,
            os.object_id
        FROM sys.dm_exec_trigger_stats AS os
        WHERE os.database_id < 32761
        AND   os.database_id = ISNULL(@database_id, os.database_id)
        OPTION(RECOMPILE, MAXDOP 1);

        IF ROWCOUNT_BIG() > 0
        BEGIN
            EXECUTE sys.sp_executesql
                @read_names;
        END;

        IF EXISTS
        (
            SELECT
                1/0
            FROM #quickie_cache_object_names AS n
            WHERE n.is_read = 0
        )
        BEGIN
            INSERT
                #quickie_cache_locked_modules
            WITH
                (TABLOCK)
            (
                sql_handle
            )
            SELECT DISTINCT
                os.sql_handle
            FROM sys.dm_exec_trigger_stats AS os
            JOIN #quickie_cache_object_names AS n
              ON  n.database_id = os.database_id
              AND n.object_id = os.object_id
            WHERE n.is_read = 0
            OPTION(RECOMPILE, MAXDOP 1);
        END;

        /*
        One read of the DMV, without the texts: at 10 KB for each statement
        they are most of what a sort or a spool would write to tempdb.
        */
        CREATE TABLE
            #quickie_cache_duplicate_statements
        (
            query_hash binary(8) NOT NULL,
            database_id integer NULL,
            module_handle varbinary(64) NULL,
            plan_handle varbinary(64) NOT NULL,
            sql_handle varbinary(64) NOT NULL,
            statement_start_offset integer NOT NULL,
            statement_end_offset integer NOT NULL,
            execution_count bigint NOT NULL,
            total_worker_time bigint NOT NULL,
            total_elapsed_time bigint NOT NULL,
            total_logical_reads bigint NOT NULL,
            total_logical_writes bigint NOT NULL,
            total_physical_reads bigint NOT NULL,
            total_rows bigint NULL,
            min_rows bigint NULL,
            max_rows bigint NULL,
            creation_time datetime NULL,
            size_in_bytes integer NOT NULL,
            INDEX c CLUSTERED (query_hash, database_id)
        );

        INSERT
            #quickie_cache_duplicate_statements
        WITH
            (TABLOCK)
        (
            query_hash,
            database_id,
            module_handle,
            plan_handle,
            sql_handle,
            statement_start_offset,
            statement_end_offset,
            execution_count,
            total_worker_time,
            total_elapsed_time,
            total_logical_reads,
            total_logical_writes,
            total_physical_reads,
            total_rows,
            min_rows,
            max_rows,
            creation_time,
            size_in_bytes
        )
        SELECT
            qs.query_hash,
            pa.value,
            module_handle =
                CASE
                    WHEN SUBSTRING(qs.sql_handle, 1, 1) = 0x03
                    THEN qs.sql_handle
                END,
            qs.plan_handle,
            qs.sql_handle,
            qs.statement_start_offset,
            qs.statement_end_offset,
            qs.execution_count,
            qs.total_worker_time,
            qs.total_elapsed_time,
            qs.total_logical_reads,
            qs.total_logical_writes,
            qs.total_physical_reads,
            qs.total_rows,
            qs.min_rows,
            qs.max_rows,
            qs.creation_time,
            cp.size_in_bytes
        FROM sys.dm_exec_query_stats AS qs
        JOIN sys.dm_exec_cached_plans AS cp
          ON cp.plan_handle = qs.plan_handle
        CROSS APPLY
        (
            SELECT TOP (1)
                value = CONVERT(integer, pa.value)
            FROM sys.dm_exec_plan_attributes(qs.plan_handle) AS pa
            WHERE pa.attribute = N'dbid'
        ) AS pa
        WHERE qs.query_hash <> 0x0000000000000000
        /*
        Honor @start_date / @end_date the same as the single-use-plans /
        statement / procedure / function / trigger paths - this mode
        was missed when those were fixed to stop silently ignoring them.
        */
        AND   (@start_date IS NULL OR qs.creation_time >= @start_date)
        AND   (@end_date   IS NULL OR qs.creation_time <  @end_date)
        AND   (@ignore_system_databases = 0 OR ISNULL(pa.value, 0) NOT IN (1, 2, 3, 4, @rdsadmin_database_id))
        AND   ISNULL(pa.value, 0) < 32761
        AND   (@database_id IS NULL OR pa.value = @database_id)
        /* A statement whose text is gone has nothing to show */
        AND
        (
              EXISTS
              (
                  SELECT
                      1/0
                  FROM sys.dm_exec_sql_text
                  (
                      (
                          SELECT
                              qs.sql_handle
                          WHERE NOT EXISTS
                          (
                              SELECT
                                  1/0
                              FROM #quickie_cache_locked_modules AS lm
                              WHERE lm.sql_handle = qs.sql_handle
                          )
                      )
                  ) AS st
              )
           OR EXISTS
              (
                  SELECT
                      1/0
                  FROM #quickie_cache_locked_modules AS lm
                  WHERE lm.sql_handle = qs.sql_handle
              )
        )
        OPTION(RECOMPILE, MAXDOP 1);

        SELECT
            d.*,
            list_key =
                IDENTITY(integer, 1, 1)
        INTO #quickie_cache_duplicate_rows
        FROM
        (
            /*
            FORMAT returns nvarchar(4000). At that size the sort of the last
            SELECT asks for far more memory than it uses.
            */
            SELECT TOP (@top)
                database_name =
                    DB_NAME(qs.database_id),
                qs.query_hash,
                qs.database_id,
                qs.module_handle,
                plan_count =
                    CONVERT(nvarchar(40), FORMAT(COUNT_BIG(DISTINCT qs.plan_handle), N'N0')),
                total_executions =
                    CONVERT(nvarchar(40), FORMAT(SUM(qs.execution_count), N'N0')),
                total_cpu_ms =
                    CONVERT(nvarchar(40), FORMAT(SUM(qs.total_worker_time) / 1000.0, N'N3')),
                total_duration_ms =
                    CONVERT(nvarchar(40), FORMAT(SUM(qs.total_elapsed_time) / 1000.0, N'N3')),
                total_logical_reads =
                    CONVERT(nvarchar(40), FORMAT(SUM(qs.total_logical_reads), N'N0')),
                total_logical_writes =
                    CONVERT(nvarchar(40), FORMAT(SUM(qs.total_logical_writes), N'N0')),
                total_physical_reads =
                    CONVERT(nvarchar(40), FORMAT(SUM(qs.total_physical_reads), N'N0')),
                total_rows =
                    CONVERT(nvarchar(40), FORMAT(SUM(qs.total_rows), N'N0')),
                min_rows =
                    CONVERT(nvarchar(40), FORMAT(MIN(qs.min_rows), N'N0')),
                max_rows =
                    CONVERT(nvarchar(40), FORMAT(MAX(qs.max_rows), N'N0')),
                /*
                size_in_bytes is an integer, so SUM() over it overflows
                past 2 GB for one group. It is also a per-plan value on a
                statement-grained row: a plan holding the same query_hash
                in two statements would be added twice, so only the first
                statement row of each (query_hash, plan) pair counts it.
                */
                total_cached_size_mb =
                    CONVERT
                    (
                        nvarchar(40),
                        FORMAT
                        (
                            SUM
                            (
                                CASE
                                    WHEN qs.plan_row = 1
                                    THEN CONVERT(bigint, qs.size_in_bytes)
                                    ELSE 0
                                END
                            ) / 1048576.0,
                            N'N2'
                        )
                    ),
                oldest_plan =
                    MIN(qs.creation_time),
                newest_plan =
                    MAX(qs.creation_time),
                sort_plan_count =
                    COUNT_BIG(DISTINCT qs.plan_handle),
                sort_cpu =
                    SUM(qs.total_worker_time)
            FROM
            (
                SELECT
                    ds.*,
                    /*
                    Numbers the statement rows of one plan inside one
                    query hash, after the date filters, so the size of
                    the plan is counted on exactly one surviving row.
                    */
                    plan_row =
                        ROW_NUMBER() OVER
                        (
                            PARTITION BY
                                ds.query_hash,
                                ds.plan_handle
                            ORDER BY
                                ds.statement_start_offset,
                                ds.statement_end_offset
                        )
                FROM #quickie_cache_duplicate_statements AS ds
            ) AS qs
            GROUP BY
                qs.query_hash,
                qs.database_id,
                qs.module_handle
            HAVING
                COUNT_BIG(DISTINCT qs.plan_handle) > 1
            AND SUM(qs.execution_count) >= @minimum_execution_count
            ORDER BY
                COUNT_BIG(DISTINCT qs.plan_handle) DESC,
                SUM(qs.total_worker_time) DESC
        ) AS d
        OPTION(RECOMPILE, MAXDOP 1);

        /* The single-use list may have filled it */
        TRUNCATE TABLE #quickie_cache_list_texts;

        INSERT
            #quickie_cache_list_texts
        WITH
            (TABLOCK)
        (
            list_key,
            query_text
        )
        SELECT
            d.list_key,
            query_text =
                CASE
                    WHEN t.sample_query_text IS NULL
                    AND  EXISTS
                         (
                             SELECT
                                 1/0
                             FROM #quickie_cache_duplicate_statements AS ds
                             JOIN #quickie_cache_locked_modules AS lm
                               ON lm.sql_handle = ds.sql_handle
                             WHERE ds.query_hash = d.query_hash
                             AND   ISNULL(ds.database_id, -1) = ISNULL(d.database_id, -1)
                             AND   ISNULL(ds.module_handle, 0x) = ISNULL(d.module_handle, 0x)
                         )
                    THEN N'The text was not read: a schema change holds a lock on its module.'
                    ELSE t.sample_query_text
                END
        FROM #quickie_cache_duplicate_rows AS d
        CROSS APPLY
        (
            /*
            The statement, not the batch: MAX(st.text) gave every hash
            from the same multi-statement batch the same sample text.
            */
            SELECT
                sample_query_text =
                    NULLIF
                    (
                        MAX
                        (
                            /* The text of an encrypted module is NULL */
                            ISNULL
                            (
                                SUBSTRING
                                (
                                    st.text,
                                    (ds.statement_start_offset / 2) + 1,
                                    (
                                        CASE ds.statement_end_offset
                                            WHEN -1
                                            THEN DATALENGTH(st.text)
                                            ELSE ds.statement_end_offset
                                        END - ds.statement_start_offset
                                    ) / 2 + 1
                                ),
                                N''
                            )
                        ),
                        N''
                    )
            FROM #quickie_cache_duplicate_statements AS ds
            CROSS APPLY sys.dm_exec_sql_text
            (
                (
                    SELECT
                        ds.sql_handle
                    WHERE NOT EXISTS
                    (
                        SELECT
                            1/0
                        FROM #quickie_cache_locked_modules AS lm
                        WHERE lm.sql_handle = ds.sql_handle
                    )
                )
            ) AS st
            WHERE ds.query_hash = d.query_hash
            AND   ISNULL(ds.database_id, -1) = ISNULL(d.database_id, -1)
            AND   ISNULL(ds.module_handle, 0x) = ISNULL(d.module_handle, 0x)
        ) AS t
        OPTION(RECOMPILE, MAXDOP 1);

        EXECUTE sys.sp_executesql
            @clean_texts,
            @clean_texts_parameters,
            @nonchar_any,
            @surrogate_any,
            @surrogate_high_unpaired,
            @surrogate_low_unpaired,
            @surrogate_high_at_end,
            @surrogate_low_at_start;

        SELECT
            d.database_name,
            d.query_hash,
            d.plan_count,
            d.total_executions,
            d.total_cpu_ms,
            d.total_duration_ms,
            d.total_logical_reads,
            d.total_logical_writes,
            d.total_physical_reads,
            d.total_rows,
            d.min_rows,
            d.max_rows,
            d.total_cached_size_mb,
            d.oldest_plan,
            d.newest_plan,
            sample_query_text =
                (
                    SELECT
                        [processing-instruction(query)] =
                            lt.query_text
                    FOR
                        XML
                        PATH(N''),
                        TYPE
                )
        FROM #quickie_cache_duplicate_rows AS d
        JOIN #quickie_cache_list_texts AS lt
          ON lt.list_key = d.list_key
        ORDER BY
            d.sort_plan_count DESC,
            d.sort_cpu DESC
        OPTION(RECOMPILE, MAXDOP 1);

        RETURN;
    END;

    /*
    ╔══════════════════════════════════════════════════╗
    ║  Step 0: Materialize the query stats DMV         ║
    ╚══════════════════════════════════════════════════╝

    sys.dm_exec_query_stats is a streaming view over the plan cache,
    not a table. There is nothing in it to seek, so every reference to
    it is a full scan of the cache stores, and the optimizer costs it
    with a fixed row guess no matter how many plans are really cached.

    Every consumer below used to read it directly: one full cache scan
    for the plan age distribution, one for the duplicate hash summary,
    two more for the duplicate plan detail, one for the statement
    aggregation, and then — worst of all — a correlated CROSS APPLY
    back into it to pick each collected hash's sample handles. Nothing
    in the DMV is seekable, so that apply nested-loops: the optimizer
    spools the whole thing and then rewinds, refilters, and re-sorts
    every cached statement once per collected query_hash. The work grew
    with (hashes × cached statements) rather than with the cache.

    Read it once into a temp table instead: one pass over the cache,
    one sys.dm_exec_plan_attributes call per row, and every query below
    then runs against real cardinality and real statistics.

    Only the database filters are applied here, because they are the
    only ones every consumer shares. The query_hash, date, and
    execution count filters stay with the queries that want them; the
    health checks deliberately measure the whole cache rather than the
    filtered slice of it.

    The memory grant and spill columns are the only reason any of this
    needs dynamic SQL. Version-gating them once, here, is what lets
    every query below be static: on versions without them we store
    NULL, so SUM() and MAX() produce the same zeros and NULLs that the
    old version-gated column lists produced by omitting them.
    */
    DECLARE
        @sql nvarchar(max) = N'';

    CREATE TABLE
        #quickie_cache_dm_exec_query_stats
    (
        database_id integer NULL,
        query_hash binary(8) NULL,
        query_plan_hash binary(8) NULL,
        plan_handle varbinary(64) NULL,
        sql_handle varbinary(64) NULL,
        statement_start_offset integer NULL,
        statement_end_offset integer NULL,
        plan_generation_num bigint NULL,
        execution_count bigint NULL,
        total_worker_time bigint NULL,
        total_elapsed_time bigint NULL,
        total_logical_reads bigint NULL,
        total_logical_writes bigint NULL,
        total_physical_reads bigint NULL,
        total_rows bigint NULL,
        min_rows bigint NULL,
        max_rows bigint NULL,
        min_worker_time bigint NULL,
        max_worker_time bigint NULL,
        min_physical_reads bigint NULL,
        max_physical_reads bigint NULL,
        min_elapsed_time bigint NULL,
        max_elapsed_time bigint NULL,
        max_dop bigint NULL,
        total_grant_kb bigint NULL,
        total_used_grant_kb bigint NULL,
        max_grant_kb bigint NULL,
        max_used_grant_kb bigint NULL,
        total_spills bigint NULL,
        max_spills bigint NULL,
        creation_time datetime NULL,
        last_execution_time datetime NULL
    );

    SELECT
        @sql = N'
INSERT
    #quickie_cache_dm_exec_query_stats
WITH
    (TABLOCK)
(
    database_id,
    query_hash,
    query_plan_hash,
    plan_handle,
    sql_handle,
    statement_start_offset,
    statement_end_offset,
    plan_generation_num,
    execution_count,
    total_worker_time,
    total_elapsed_time,
    total_logical_reads,
    total_logical_writes,
    total_physical_reads,
    total_rows,
    min_rows,
    max_rows,
    min_worker_time,
    max_worker_time,
    min_physical_reads,
    max_physical_reads,
    min_elapsed_time,
    max_elapsed_time,
    max_dop,
    total_grant_kb,
    total_used_grant_kb,
    max_grant_kb,
    max_used_grant_kb,
    total_spills,
    max_spills,
    creation_time,
    last_execution_time
)
SELECT
    database_id =
        CONVERT(integer, pa.value),
    qs.query_hash,
    qs.query_plan_hash,
    qs.plan_handle,
    qs.sql_handle,
    qs.statement_start_offset,
    qs.statement_end_offset,
    qs.plan_generation_num,
    qs.execution_count,
    qs.total_worker_time,
    qs.total_elapsed_time,
    qs.total_logical_reads,
    qs.total_logical_writes,
    qs.total_physical_reads,
    qs.total_rows,
    qs.min_rows,
    qs.max_rows,
    qs.min_worker_time,
    qs.max_worker_time,
    qs.min_physical_reads,
    qs.max_physical_reads,
    qs.min_elapsed_time,
    qs.max_elapsed_time,
    qs.max_dop,' +
    CASE
        WHEN @has_memory_grants = 1
        THEN N'
    total_grant_kb = ISNULL(qs.total_grant_kb, 0),
    total_used_grant_kb = ISNULL(qs.total_used_grant_kb, 0),
    max_grant_kb = ISNULL(qs.max_grant_kb, 0),
    max_used_grant_kb = ISNULL(qs.max_used_grant_kb, 0),'
        ELSE N'
    total_grant_kb = NULL,
    total_used_grant_kb = NULL,
    max_grant_kb = NULL,
    max_used_grant_kb = NULL,'
    END +
    CASE
        WHEN @has_spills = 1
        THEN N'
    total_spills = ISNULL(qs.total_spills, 0),
    max_spills = ISNULL(qs.max_spills, 0),'
        ELSE N'
    total_spills = NULL,
    max_spills = NULL,'
    END + N'
    qs.creation_time,
    qs.last_execution_time
FROM sys.dm_exec_query_stats AS qs
CROSS APPLY
(
    SELECT TOP (1)
        value = CONVERT(integer, pa.value)
    FROM sys.dm_exec_plan_attributes(qs.plan_handle) AS pa
    WHERE pa.attribute = N''dbid''
) AS pa
WHERE ISNULL(CONVERT(integer, pa.value), 0) < 32761' +
    CASE
        WHEN @ignore_system_databases = 1
        THEN N'
AND   ISNULL(CONVERT(integer, pa.value), 0) NOT IN (1, 2, 3, 4, @rdsadmin_database_id)'
        ELSE N''
    END +
    CASE
        WHEN @database_id IS NOT NULL
        THEN N'
AND   CONVERT(integer, pa.value) = @database_id'
        ELSE N''
    END + N'
OPTION(RECOMPILE, MAXDOP 1);';

    IF @debug = 1
    BEGIN
        RAISERROR(N'Plan cache materialization SQL:', 0, 1) WITH NOWAIT;

        /*
        RAISERROR cuts a %s argument off at 2047 characters,
        so this one is printed in pieces of 4000
        */
        DECLARE
            @print_start integer = 1;

        WHILE @print_start <= LEN(@sql)
        BEGIN
            PRINT SUBSTRING(@sql, @print_start, 4000);

            SELECT
                @print_start += 4000;
        END;
    END;

    EXECUTE sys.sp_executesql
        @sql,
        N'@database_id integer, @rdsadmin_database_id integer',
        @database_id,
        @rdsadmin_database_id;

    IF @debug = 1
    BEGIN
        DECLARE
            @dmv_rows bigint;

        SELECT
            @dmv_rows = COUNT_BIG(*)
        FROM #quickie_cache_dm_exec_query_stats AS s;

        RAISERROR(N'Plan cache rows materialized: %I64d', 0, 1, @dmv_rows) WITH NOWAIT;
    END;

    /*
    ╔══════════════════════════════════════════════════╗
    ║  Plan cache health analysis                      ║
    ╚══════════════════════════════════════════════════╝

    Context-level checks about the overall plan cache state,
    independent of individual query analysis.
    */
    CREATE TABLE
        #quickie_cache_plan_cache_health
    (
        id integer NOT NULL IDENTITY(1, 1),
        finding_group nvarchar(100) NOT NULL,
        finding nvarchar(200) NOT NULL,
        database_name sysname NULL,
        priority integer NOT NULL,
        details nvarchar(max) NULL
    );

    /*
    Plan creation time distribution:
    What % of plans were created in the last 24h / 4h / 1h?
    High percentages suggest plan cache instability or memory pressure.

    @total_cached_plans is the true compiled-plan count from
    sys.dm_exec_cached_plans — the number the user actually sees in the
    cache — so the finding reconciles with what they observe. The age
    buckets are computed at plan grain (DISTINCT plan_handle) from
    #quickie_cache_dm_exec_query_stats, the only source with per-plan compile
    times. Counting raw query_stats rows (statement grain) inflated
    every number, because a multi-statement plan contributes one row
    per statement; @total_plans is now distinct plans with execution
    stats, the consistent denominator for the recency percentages.

    The database filters were already applied when #quickie_cache_dm_exec_query_stats
    was populated, so there is nothing left to filter here. The date
    filters are deliberately NOT applied: this measures the health of
    the whole cache, not of the slice the caller asked to analyze.
    */
    DECLARE
        @total_plans bigint = 0,
        @total_cached_plans bigint = 0,
        @plans_24h bigint = 0,
        @plans_4h bigint = 0,
        @plans_1h bigint = 0,
        @pct_24h decimal(5, 2) = 0,
        @pct_4h decimal(5, 2) = 0,
        @pct_1h decimal(5, 2) = 0,
        @oldest_plan_date datetime = NULL,
        @total_stubs bigint = 0,
        @cached_plans_text nvarchar(200) = N'';

    /*
    With optimize for ad hoc workloads the cache also holds stubs.
    Some of them have execution stats, so stubs are counted here.
    */
    SELECT
        @total_cached_plans = COUNT_BIG(*),
        @total_stubs =
            ISNULL
            (
                SUM
                (
                    CASE
                        WHEN cp.cacheobjtype = N'Compiled Plan Stub'
                        THEN 1
                        ELSE 0
                    END
                ),
                0
            )
    FROM sys.dm_exec_cached_plans AS cp
    CROSS APPLY
    (
        SELECT TOP (1)
            value = CONVERT(integer, pa.value)
        FROM sys.dm_exec_plan_attributes(cp.plan_handle) AS pa
        WHERE pa.attribute = N'dbid'
    ) AS pa
    WHERE cp.cacheobjtype IN (N'Compiled Plan', N'Compiled Plan Stub')
    AND   pa.value IS NOT NULL
    AND   (@ignore_system_databases = 0 OR CONVERT(integer, pa.value) NOT IN (1, 2, 3, 4, @rdsadmin_database_id))
    AND   CONVERT(integer, pa.value) < 32761
    AND   (@database_id IS NULL OR CONVERT(integer, pa.value) = @database_id)
    OPTION(RECOMPILE);

    SELECT
        @cached_plans_text =
            FORMAT(@total_cached_plans, N'N0') +
            N' cached compiled plans' +
            CASE
                WHEN @total_stubs > 0
                THEN N' (' + FORMAT(@total_stubs, N'N0') + N' of them stubs)'
                ELSE N''
            END;

    /*
    One row per plan with execution stats, for the plan age
    and for the single-use plans.
    */
    CREATE TABLE
        #quickie_cache_health_plans
    (
        plan_handle varbinary(64) NULL,
        newest_compile datetime NULL,
        oldest_compile datetime NULL
    );

    INSERT
        #quickie_cache_health_plans
    WITH
        (TABLOCK)
    (
        plan_handle,
        newest_compile,
        oldest_compile
    )
    SELECT
        s.plan_handle,
        newest_compile = MAX(s.creation_time),
        oldest_compile = MIN(s.creation_time)
    FROM #quickie_cache_dm_exec_query_stats AS s
    GROUP BY
        s.plan_handle
    OPTION(RECOMPILE);

    /*
    The buckets are counted by first collapsing the statement-grained
    rows down to one row per plan, then adding up the plans that fall in
    each window.

    The obvious way to write this is
    COUNT_BIG(DISTINCT CASE WHEN ... THEN plan_handle END), and that is
    what it used to be. Every plan OUTSIDE the window makes that CASE
    return NULL, COUNT ignores it, and SQL Server says so: "Null value
    is eliminated by an aggregate or other SET operation" — printed on
    every run against any cache holding plans older than an hour, which
    is every real cache. Counting 1s and 0s over a pre-deduplicated set
    gets the same answers without ever handing an aggregate a NULL.

    Bucket on the NEWEST compile, and ONLY on the newest compile.

    creation_time is a property of the STATEMENT, not of the plan: when
    a single statement inside a batch recompiles, it restamps its own
    creation_time (and its own plan_generation_num) while the batch
    keeps its plan_handle. So rows sharing a plan_handle routinely carry
    different creation_times — days apart, on a cache with any recompile
    activity at all.

    That makes the choice of MIN vs MAX load-bearing rather than
    cosmetic. COUNT_BIG(DISTINCT CASE ...) counted a plan as recent if
    ANY of its rows landed in the window, which is MAX semantics.
    Collapsing on MIN instead would ask whether the plan's OLDEST
    statement is recent, silently under-reporting every bucket and
    letting a cache that churns through statement-level recompiles —
    exactly what this check exists to catch — report as healthy.

    @oldest_plan_date still wants the true minimum, so #quickie_cache_health_plans
    carries both ends.
    */
    /*
    Each window is "compiled at or after now minus N hours". The buckets
    used to compare DATEDIFF(HOUR, ...) <= N, which counts clock-hour
    boundaries crossed, so a plan compiled 24 hours 59 minutes ago could
    land in the 24 hour bucket (and one 1 h 59 m ago in the 1 hour one).
    */
    SELECT
        @total_plans = COUNT_BIG(*),
        @plans_24h =
            ISNULL
            (
                SUM
                (
                    CASE
                        WHEN p.newest_compile >= DATEADD(HOUR, -24, GETDATE())
                        THEN 1
                        ELSE 0
                    END
                ),
                0
            ),
        @plans_4h =
            ISNULL
            (
                SUM
                (
                    CASE
                        WHEN p.newest_compile >= DATEADD(HOUR, -4, GETDATE())
                        THEN 1
                        ELSE 0
                    END
                ),
                0
            ),
        @plans_1h =
            ISNULL
            (
                SUM
                (
                    CASE
                        WHEN p.newest_compile >= DATEADD(HOUR, -1, GETDATE())
                        THEN 1
                        ELSE 0
                    END
                ),
                0
            ),
        @oldest_plan_date = MIN(p.oldest_compile)
    FROM #quickie_cache_health_plans AS p
    OPTION(RECOMPILE);

    IF @total_plans > 0
    BEGIN
        SELECT
            @pct_24h = @plans_24h * 100.0 / @total_plans,
            @pct_4h = @plans_4h * 100.0 / @total_plans,
            @pct_1h = @plans_1h * 100.0 / @total_plans;
    END;

    IF @pct_24h > 75
    BEGIN
        INSERT
            #quickie_cache_plan_cache_health
        (
            finding_group,
            finding,
            priority,
            details
        )
        VALUES
        (
            N'Plan Cache Instability',
            N'Most plans are recent',
            CASE
                WHEN @total_plans >= 50
                THEN 1
                ELSE 254
            END,
            N'Of ' + @cached_plans_text +
            N', ' + FORMAT(@total_plans, N'N0') +
            N' have execution stats; of those, ' +
            CONVERT(nvarchar(10), @pct_24h) + N'% were compiled in the last 24 hours, ' +
            CONVERT(nvarchar(10), @pct_4h) + N'% in the last 4 hours, ' +
            CONVERT(nvarchar(10), @pct_1h) + N'% in the last 1 hour. ' +
            N'This may indicate memory pressure, frequent recompiles, or plan cache flushes. ' +
            N'Oldest cached plan: ' + CONVERT(nvarchar(30), @oldest_plan_date, 120) + N'.' +
            CASE
                WHEN @total_plans < 50
                THEN N' Only ' + FORMAT(@total_plans, N'N0') + N' plans, so this says little.'
                ELSE N''
            END
        );
    END;
    /*
    An empty cache (every plan filtered out, or none with execution
    stats) has no oldest plan date, and the healthy row's details came
    back NULL because a NULL date nulls the whole concatenation.
    */
    ELSE IF @total_plans = 0
    BEGIN
        INSERT
            #quickie_cache_plan_cache_health
        (
            finding_group,
            finding,
            priority,
            details
        )
        VALUES
        (
            N'Plan Cache Stability',
            N'No cached plans with execution stats to measure',
            254,
            N'Of ' + @cached_plans_text +
            N', none have execution stats, so there is no plan age to report.'
        );
    END;
    ELSE
    BEGIN
        INSERT
            #quickie_cache_plan_cache_health
        (
            finding_group,
            finding,
            priority,
            details
        )
        VALUES
        (
            N'Plan Cache Stability',
            N'Plan age distribution looks healthy',
            254,
            N'Of ' + @cached_plans_text +
            N', ' + FORMAT(@total_plans, N'N0') +
            N' have execution stats; of those, ' +
            CONVERT(nvarchar(10), @pct_24h) + N'% were compiled in the last 24 hours, ' +
            CONVERT(nvarchar(10), @pct_4h) + N'% in the last 4 hours, ' +
            CONVERT(nvarchar(10), @pct_1h) + N'% in the last 1 hour. ' +
            N'Oldest cached plan: ' + CONVERT(nvarchar(30), @oldest_plan_date, 120) + N'.'
        );
    END;

    /*
    Single-use plan bloat per database:
    A high percentage of single-use adhoc/prepared plans suggests an
    unparameterized ad hoc workload that bloats the plan cache and may
    benefit from Forced Parameterization. Only surfaces databases where
    single-use plans exceed 10% of that database's cached compiled plans.

    Sourced from sys.dm_exec_cached_plans on purpose, NOT
    sys.dm_exec_query_stats. query_stats is statement-grained and only
    contains plans that have executed and are still cached, so its
    per-database counts are a small, misleading slice of the cache
    (e.g. "27 of 27 plans" on a server whose cache actually holds
    100k+ plans). dm_exec_cached_plans IS the plan cache the user sees,
    and usecounts = 1 on an Adhoc/Prepared compiled plan is the
    canonical single-use plan signal. total_count is every cached
    compiled plan for the database (the denominator the user counts),
    so the percentage reconciles with what they observe.

    A single-use plan counts only when it has execution stats. With
    parameterization, each query text leaves a small Adhoc plan that
    only points to the parameterized plan, and it has none. Stubs are
    left out: optimize for ad hoc workloads is already the answer.
    */
    CREATE TABLE
        #quickie_cache_single_use_databases
    (
        database_id integer NOT NULL,
        total_count bigint NOT NULL,
        single_use_count bigint NOT NULL,
        other_count bigint NOT NULL,
        single_use_pct decimal(5, 2) NOT NULL
    );

    INSERT
        #quickie_cache_single_use_databases
    WITH
        (TABLOCK)
    (
        database_id,
        total_count,
        single_use_count,
        other_count,
        single_use_pct
    )
    SELECT
        database_id =
            CONVERT(integer, pa.value),
        total_count =
            COUNT_BIG(*),
        single_use_count =
            SUM
            (
                CASE
                    WHEN cp.usecounts = 1
                    AND  cp.objtype IN (N'Adhoc', N'Prepared')
                    AND  hp.plan_handle IS NOT NULL
                    THEN 1
                    ELSE 0
                END
            ),
        other_count =
            SUM
            (
                CASE
                    WHEN cp.usecounts = 1
                    AND  cp.objtype IN (N'Adhoc', N'Prepared')
                    AND  hp.plan_handle IS NULL
                    THEN 1
                    ELSE 0
                END
            ),
        single_use_pct =
            CONVERT
            (
                decimal(5, 2),
                SUM
                (
                    CASE
                        WHEN cp.usecounts = 1
                        AND  cp.objtype IN (N'Adhoc', N'Prepared')
                        AND  hp.plan_handle IS NOT NULL
                        THEN 1
                        ELSE 0
                    END
                ) * 100.0 / COUNT_BIG(*)
            )
    FROM sys.dm_exec_cached_plans AS cp
    CROSS APPLY
    (
        SELECT TOP (1)
            value = CONVERT(integer, pa.value)
        FROM sys.dm_exec_plan_attributes(cp.plan_handle) AS pa
        WHERE pa.attribute = N'dbid'
    ) AS pa
    LEFT JOIN #quickie_cache_health_plans AS hp
      ON hp.plan_handle = cp.plan_handle
    WHERE cp.cacheobjtype = N'Compiled Plan'
    AND   pa.value IS NOT NULL
    AND   (@ignore_system_databases = 0 OR CONVERT(integer, pa.value) NOT IN (1, 2, 3, 4, @rdsadmin_database_id))
    AND   CONVERT(integer, pa.value) < 32761
    AND   (@database_id IS NULL OR CONVERT(integer, pa.value) = @database_id)
    GROUP BY
        pa.value
    OPTION(RECOMPILE);

    /*
    The five worst databases, severe first. Severe needs at least 50
    single-use plans.
    */
    INSERT
        #quickie_cache_plan_cache_health
    (
        finding_group,
        finding,
        database_name,
        priority,
        details
    )
    SELECT TOP (5)
        finding_group =
            CASE
                WHEN v.is_severe = 1
                THEN N'Single-Use Plan Bloat'
                ELSE N'Single-Use Plans'
            END,
        finding =
            CASE
                WHEN v.is_severe = 1
                THEN N'Excessive single-use plans in cache'
                ELSE N'Notable single-use plan percentage'
            END,
        database_name = DB_NAME(x.database_id),
        priority =
            CASE
                WHEN v.is_severe = 1
                THEN 1
                ELSE 254
            END,
        details =
            FORMAT(x.single_use_count, N'N0') +
            N' of ' + FORMAT(x.total_count, N'N0') +
            N' cached plans (' +
            CONVERT(nvarchar(10), x.single_use_pct) +
            N'%) are single-use adhoc or prepared plans. Consider Forced Parameterization if these are unparameterized ad hoc queries.' +
            CASE
                WHEN x.other_count > 0
                THEN N' ' + FORMAT(x.other_count, N'N0') +
                     N' more have no execution stats: most often SQL Server already parameterized them, or they only call a procedure.'
                ELSE N''
            END
    FROM #quickie_cache_single_use_databases AS x
    CROSS APPLY
    (
        SELECT
            is_severe =
                CASE
                    WHEN x.single_use_pct > 75
                    AND  x.single_use_count >= 50
                    THEN 1
                    ELSE 0
                END
    ) AS v
    WHERE x.single_use_pct > 10
    ORDER BY
        v.is_severe DESC,
        x.single_use_count DESC,
        x.database_id
    OPTION(RECOMPILE);

    /*
    One row for the databases over the limit that are not shown.
    */
    INSERT
        #quickie_cache_plan_cache_health
    (
        finding_group,
        finding,
        priority,
        details
    )
    SELECT TOP (1)
        finding_group = N'Single-Use Plans',
        finding = N'More databases with single-use plans',
        priority = 254,
        details =
            FORMAT(COUNT_BIG(*) OVER (), N'N0') +
            N' more databases are over the limit and not shown. The highest percentage among them is ' +
            CONVERT(nvarchar(10), x.single_use_pct) + N'%, in ' +
            ISNULL(DB_NAME(x.database_id), N'database id ' + CONVERT(nvarchar(11), x.database_id)) +
            N'. Use @database_name to see one of them.'
    FROM
    (
        SELECT
            s.database_id,
            s.single_use_pct,
            n =
                ROW_NUMBER() OVER
                (
                    ORDER BY
                        CASE
                            WHEN s.single_use_pct > 75
                            AND  s.single_use_count >= 50
                            THEN 1
                            ELSE 0
                        END DESC,
                        s.single_use_count DESC,
                        s.database_id
                )
        FROM #quickie_cache_single_use_databases AS s
        WHERE s.single_use_pct > 10
    ) AS x
    WHERE x.n > 5
    ORDER BY
        x.single_use_pct DESC
    OPTION(RECOMPILE);

    /*
    Duplicate plan hashes:
    Same query_hash compiled into multiple plans suggests
    SET option differences or parameterization issues.

    Each database is judged on its own plans: the plans in its
    duplicated hashes, as a percentage of its plans with execution
    stats. A percentage for the whole server called a database with a
    few duplicates severe because of another database, and left out a
    database that was mostly duplicates.

    Each plan is counted once. A plan holds one hash per statement, so
    adding up the plan count of every hash counted a batch of 120
    statements 120 times.

    A hash qualifies when it has more than 5 plans of one object in one
    database. Procedures, functions and triggers that share a statement
    are not duplicates. Their sql_handle starts with 0x03 and is the
    same for all plans of the object; all other plans are one group.
    That includes Parameter Sensitive Plan variants, which have 0x02
    handles even when they come from different procedures.

    A hash with more than 5 plans for each of at most 5 sql_handles is copies of
    one text (or of a few), compiled again for other sessions. Parameters
    cannot merge those, so they get their own finding, and never priority 1.
    */
    CREATE TABLE
        #quickie_cache_duplicate_plans
    (
        database_id integer NOT NULL,
        is_same_text bit NOT NULL,
        duplicate_hashes bigint NOT NULL,
        duplicate_plans bigint NOT NULL,
        pct_duplicate decimal(5, 2) NOT NULL
    );

    INSERT
        #quickie_cache_duplicate_plans
    WITH
        (TABLOCK)
    (
        database_id,
        is_same_text,
        duplicate_hashes,
        duplicate_plans,
        pct_duplicate
    )
    SELECT
        d.database_id,
        d.is_same_text,
        d.duplicate_hashes,
        d.duplicate_plans,
        pct_duplicate =
            d.duplicate_plans * 100.0 / p.total_plans
    FROM
    (
        SELECT
            s.database_id,
            x.is_same_text,
            duplicate_hashes = COUNT_BIG(DISTINCT s.query_hash),
            duplicate_plans = COUNT_BIG(DISTINCT s.plan_handle)
        FROM
        (
            SELECT
                p.database_id,
                p.query_hash,
                p.object_handle,
                /* Many texts are literals, even when each one has many plans */
                is_same_text =
                    CASE
                        WHEN COUNT_BIG(*) > COUNT_BIG(DISTINCT p.sql_handle) * 5
                        AND  COUNT_BIG(DISTINCT p.sql_handle) <= 5
                        THEN 1
                        ELSE 0
                    END
            FROM
            (
                /* One row for each plan of a hash */
                SELECT
                    s.database_id,
                    s.query_hash,
                    o.object_handle,
                    s.plan_handle,
                    sql_handle = MIN(s.sql_handle)
                FROM #quickie_cache_dm_exec_query_stats AS s
                CROSS APPLY
                (
                    SELECT
                        object_handle =
                            CASE
                                WHEN SUBSTRING(s.sql_handle, 1, 1) = 0x03
                                THEN s.sql_handle
                                ELSE 0x00
                            END
                ) AS o
                WHERE s.query_hash <> 0x0000000000000000
                GROUP BY
                    s.database_id,
                    s.query_hash,
                    o.object_handle,
                    s.plan_handle
            ) AS p
            GROUP BY
                p.database_id,
                p.query_hash,
                p.object_handle
            HAVING
                COUNT_BIG(*) > 5
        ) AS x
        JOIN #quickie_cache_dm_exec_query_stats AS s
          ON  s.database_id = x.database_id
          AND s.query_hash = x.query_hash
          AND x.object_handle =
                  CASE
                      WHEN SUBSTRING(s.sql_handle, 1, 1) = 0x03
                      THEN s.sql_handle
                      ELSE 0x00
                  END
        GROUP BY
            s.database_id,
            x.is_same_text
    ) AS d
    JOIN
    (
        SELECT
            s.database_id,
            total_plans = COUNT_BIG(DISTINCT s.plan_handle)
        FROM #quickie_cache_dm_exec_query_stats AS s
        GROUP BY
            s.database_id
    ) AS p
      ON p.database_id = d.database_id
    OPTION(RECOMPILE);

    /*
    The five worst databases for each kind, severe first. Severe needs at
    least 50 duplicate plans of many texts.
    */
    INSERT
        #quickie_cache_plan_cache_health
    (
        finding_group,
        finding,
        database_name,
        priority,
        details
    )
    SELECT
        finding_group =
            CASE
                WHEN x.is_severe = 1
                THEN N'Severe Plan Duplication'
                ELSE N'Plan Duplication'
            END,
        finding =
            CASE
                WHEN x.is_same_text = 1
                THEN N'Duplicate plans of the same query text'
                WHEN x.is_severe = 1
                THEN N'Massive duplicate plan compilation'
                ELSE N'Notable duplicate plan compilation'
            END,
        database_name = DB_NAME(x.database_id),
        priority =
            CASE
                WHEN x.is_severe = 1
                THEN 1
                ELSE 254
            END,
        details =
            FORMAT(x.duplicate_hashes, N'N0') +
            N' query hashes with more than 5 plans in this database, totaling ' +
            FORMAT(x.duplicate_plans, N'N0') + N' plans (' +
            CONVERT(nvarchar(10), x.pct_duplicate) +
            N'% of its plans with execution stats). ' +
            CASE
                WHEN x.is_same_text = 1
                THEN N'These are copies of the same query text, compiled again for different sessions. ' +
                     N'Likely causes: different SET options, a temp table made in an earlier batch, or a different default schema. ' +
                     N'Forced Parameterization does not help.'
                ELSE N'Most likely unparameterized queries. SET option differences between sessions can also cause this. Consider Forced Parameterization.'
            END
    FROM
    (
        SELECT
            dp.*,
            v.is_severe,
            n =
                ROW_NUMBER() OVER
                (
                    PARTITION BY
                        dp.is_same_text
                    ORDER BY
                        v.is_severe DESC,
                        dp.duplicate_plans DESC,
                        dp.database_id
                )
        FROM #quickie_cache_duplicate_plans AS dp
        CROSS APPLY
        (
            SELECT
                is_severe =
                    CASE
                        WHEN dp.is_same_text = 0
                        AND  dp.pct_duplicate > 75
                        AND  dp.duplicate_plans >= 50
                        THEN 1
                        ELSE 0
                    END
        ) AS v
        WHERE dp.pct_duplicate > 5
    ) AS x
    WHERE x.n <= 5
    ORDER BY
        x.is_same_text,
        x.n
    OPTION(RECOMPILE);

    /*
    One row for each kind for the databases over the limit that are not shown.
    */
    INSERT
        #quickie_cache_plan_cache_health
    (
        finding_group,
        finding,
        priority,
        details
    )
    SELECT
        finding_group = N'Plan Duplication',
        finding =
            CASE
                WHEN y.is_same_text = 1
                THEN N'More databases with duplicate plans of the same query text'
                ELSE N'More databases with duplicate plans'
            END,
        priority = 254,
        details =
            FORMAT(y.databases, N'N0') +
            N' more databases are over the limit and not shown. The highest percentage among them is ' +
            CONVERT(nvarchar(10), y.pct_duplicate) + N'%, in ' +
            ISNULL(DB_NAME(y.database_id), N'database id ' + CONVERT(nvarchar(11), y.database_id)) +
            N'. Use @database_name to see one of them.'
    FROM
    (
        SELECT
            x.database_id,
            x.is_same_text,
            x.pct_duplicate,
            databases =
                COUNT_BIG(*) OVER
                (
                    PARTITION BY
                        x.is_same_text
                ),
            highest =
                ROW_NUMBER() OVER
                (
                    PARTITION BY
                        x.is_same_text
                    ORDER BY
                        x.pct_duplicate DESC,
                        x.n
                )
        FROM
        (
            SELECT
                dp.database_id,
                dp.is_same_text,
                dp.pct_duplicate,
                n =
                    ROW_NUMBER() OVER
                    (
                        PARTITION BY
                            dp.is_same_text
                        ORDER BY
                            CASE
                                WHEN dp.is_same_text = 0
                                AND  dp.pct_duplicate > 75
                                AND  dp.duplicate_plans >= 50
                                THEN 1
                                ELSE 0
                            END DESC,
                            dp.duplicate_plans DESC,
                            dp.database_id
                    )
            FROM #quickie_cache_duplicate_plans AS dp
            WHERE dp.pct_duplicate > 5
        ) AS x
        WHERE x.n > 5
    ) AS y
    WHERE y.highest = 1
    ORDER BY
        y.is_same_text
    OPTION(RECOMPILE);

    /*
    USERSTORE_TOKENPERM memory pressure:
    When the token/permission cache consumes >= 10% of buffer pool,
    it can starve the plan cache and cause churn.
    */
    DECLARE
        @buffer_pool_mb decimal(18, 2) = 0,
        @tokenperm_mb decimal(18, 2) = 0;

    SELECT
        @buffer_pool_mb =
            SUM
            (
                CASE
                    WHEN mc.type = N'MEMORYCLERK_SQLBUFFERPOOL'
                    THEN mc.pages_kb / 1024.0
                    ELSE 0
                END
            ),
        @tokenperm_mb =
            SUM
            (
                CASE
                    WHEN mc.type = N'USERSTORE_TOKENPERM'
                    THEN mc.pages_kb / 1024.0
                    ELSE 0
                END
            )
    FROM sys.dm_os_memory_clerks AS mc
    WHERE mc.type IN (N'MEMORYCLERK_SQLBUFFERPOOL', N'USERSTORE_TOKENPERM')
    OPTION(RECOMPILE);

    IF @buffer_pool_mb > 0
    AND @tokenperm_mb > 2048
    AND (@tokenperm_mb / @buffer_pool_mb) * 100.0 >= 10.0
    BEGIN
        INSERT
            #quickie_cache_plan_cache_health
        (
            finding_group,
            finding,
            priority,
            details
        )
        VALUES
        (
            N'Memory Pressure',
            N'Large USERSTORE_TOKENPERM cache',
            10,
            N'USERSTORE_TOKENPERM is ' +
            FORMAT(CONVERT(bigint, @tokenperm_mb), N'N0') +
            N' MB (' +
            CONVERT
            (
                nvarchar(10),
                CONVERT(decimal(5, 1), (@tokenperm_mb / @buffer_pool_mb) * 100.0)
            ) +
            N'% of the ' +
            FORMAT(CONVERT(bigint, @buffer_pool_mb), N'N0') +
            N' MB buffer pool). ' +
            N'This can starve the plan cache and cause plan churn. ' +
            N'See KB4053569 or consider trace flag 4618/4610.'
        );
    END;

    IF @debug = 1
    BEGIN
        SELECT
            @debug_msg =
                N'Plan cache health: ' + CONVERT(nvarchar(20), @total_cached_plans) +
                N' cached compiled plans (' + CONVERT(nvarchar(20), @total_stubs) +
                N' stubs), ' + CONVERT(nvarchar(20), @total_plans) +
                N' with stats, ' + CONVERT(nvarchar(10), @pct_24h) +
                N'% < 24h, ' + CONVERT(nvarchar(10), @pct_4h) +
                N'% < 4h, ' + CONVERT(nvarchar(10), @pct_1h) + N'% < 1h';
        RAISERROR(N'%s', 0, 1, @debug_msg) WITH NOWAIT;

        SELECT
            @debug_msg =
                N'Duplicates, highest database: ' +
                CONVERT(nvarchar(10), ISNULL(MAX(dp.pct_duplicate), 0)) + N'%'
        FROM #quickie_cache_duplicate_plans AS dp;

        RAISERROR(N'%s', 0, 1, @debug_msg) WITH NOWAIT;

        SELECT
            @debug_msg =
                N'TokenPerm: ' + CONVERT(nvarchar(20), @tokenperm_mb) +
                N' MB, Buffer pool: ' + CONVERT(nvarchar(20), @buffer_pool_mb) + N' MB';
        RAISERROR(N'%s', 0, 1, @debug_msg) WITH NOWAIT;
    END;

    /*
    ╔══════════════════════════════════════════════════╗
    ║  Create staging table                            ║
    ╚══════════════════════════════════════════════════╝

    All four stat DMVs feed into this single table.
    Statements group by database_id + query_hash; procedures,
    functions, and triggers group by database_id + object_id.

    object_name holds [schema].[object], which can be longer
    than a sysname: each QUOTENAME can return 258 characters.
    */
    DECLARE
        @has_procedure_spills bit = 0,
        @has_trigger_spills bit = 0,
        @object_sql nvarchar(max) = N'';

    CREATE TABLE
        #quickie_cache_query_stats
    (
        id integer NOT NULL IDENTITY(1, 1),
        query_type varchar(20) NOT NULL,
        database_id integer NULL,
        database_name sysname NULL,
        object_id integer NULL,
        object_name nvarchar(517) NULL,
        query_hash binary(8) NULL,
        plan_count integer NOT NULL DEFAULT 0,
        plan_shape_count integer NULL,
        total_executions bigint NOT NULL DEFAULT 0,
        total_cpu_ms decimal(38, 2) NOT NULL DEFAULT 0,
        total_duration_ms decimal(38, 2) NOT NULL DEFAULT 0,
        total_logical_reads bigint NOT NULL DEFAULT 0,
        total_logical_writes bigint NOT NULL DEFAULT 0,
        total_physical_reads bigint NOT NULL DEFAULT 0,
        total_rows bigint NOT NULL DEFAULT 0,
        total_grant_mb decimal(38, 2) NOT NULL DEFAULT 0,
        total_used_grant_mb decimal(38, 2) NOT NULL DEFAULT 0,
        total_spills bigint NOT NULL DEFAULT 0,
        max_grant_mb decimal(38, 2) NULL,
        max_used_grant_mb decimal(38, 2) NULL,
        max_spills bigint NULL,
        max_dop integer NULL,
        min_rows bigint NULL,
        max_rows bigint NULL,
        min_cpu_ms decimal(38, 2) NULL,
        max_cpu_ms decimal(38, 2) NULL,
        min_physical_reads bigint NULL,
        max_physical_reads bigint NULL,
        min_duration_ms decimal(38, 2) NULL,
        max_duration_ms decimal(38, 2) NULL,
        oldest_plan_creation datetime NULL,
        newest_plan_creation datetime NULL,
        last_execution_time datetime NULL,
        sample_sql_handle varbinary(64) NULL,
        sample_plan_handle varbinary(64) NULL,
        sample_statement_start integer NULL,
        sample_statement_end integer NULL
    );

    /*
    ╔══════════════════════════════════════════════════╗
    ║  Step 1a: Collect statement-level stats          ║
    ║  (read once, then grouped by hash)               ║
    ╚══════════════════════════════════════════════════╝

    A group is one query_hash in one database. The same statement text
    hashes the same in every database it runs in, so grouping on
    query_hash alone added up, say, the same query in three regional
    databases into one row, labeled with whichever database had the
    most executed plan, and reported one plan per database as plan
    instability. @find_duplicate_plans groups the same way.

    Two things happen here, and they are deliberately kept apart.

    "totals" rolls the hash group up. "winner" picks the single plan
    that represents it — the one with the most CPU — and that one row
    supplies the database, both handles, and both offsets, so the text,
    the offsets, and the plan always describe the same plan instead of
    being MAX()'d independently out of different ones.

    The winner could instead be folded into the aggregate as
    MAX(CASE WHEN n = 1 THEN ... END). Don't. Every row that isn't the
    winner feeds a NULL into those MAX()es, and SQL Server answers with
    "Null value is eliminated by an aggregate or other SET operation" on
    every run. Joining to the winner asks the same question without ever
    handing an aggregate a NULL. The object path in Step 1b does the
    same thing for the same reason.

    Reading #quickie_cache_dm_exec_query_stats twice — once for totals, once for the
    winner — is safe precisely BECAUSE it is a temp table. It holds
    still between the two reads. Do not repoint either side of this join
    at sys.dm_exec_query_stats directly: a DMV gets no statement-level
    snapshot, so the two sides would see two different plan caches and
    the inner join would silently drop any hash that got evicted in
    between.

    This all used to be a second pass — an UPDATE that CROSS APPLY'd
    sys.dm_exec_query_stats per collected query_hash to go find those
    handles. Nothing in the DMV is seekable, so the apply nested-loops
    over it: spool the whole cache, then rewind, refilter, and re-sort
    it once per hash. It also carried none of the database or date
    predicates, so with @database_name set it could hand back the
    handles of a plan from a database the caller had explicitly
    filtered out, and then show its text and its plan.
    */
    INSERT
        #quickie_cache_query_stats
    WITH
        (TABLOCK)
    (
        query_type,
        database_id,
        database_name,
        query_hash,
        plan_count,
        plan_shape_count,
        total_executions,
        total_cpu_ms,
        total_duration_ms,
        total_logical_reads,
        total_logical_writes,
        total_physical_reads,
        total_rows,
        total_grant_mb,
        total_used_grant_mb,
        total_spills,
        max_grant_mb,
        max_used_grant_mb,
        max_spills,
        max_dop,
        min_rows,
        max_rows,
        min_cpu_ms,
        max_cpu_ms,
        min_physical_reads,
        max_physical_reads,
        min_duration_ms,
        max_duration_ms,
        oldest_plan_creation,
        newest_plan_creation,
        last_execution_time,
        sample_sql_handle,
        sample_plan_handle,
        sample_statement_start,
        sample_statement_end
    )
    SELECT
        query_type = 'Statement',
        database_id = totals.database_id,
        database_name = DB_NAME(totals.database_id),
        query_hash = totals.query_hash,
        plan_count = totals.plan_count,
        plan_shape_count = totals.plan_shape_count,
        total_executions = totals.total_executions,
        total_cpu_ms = totals.total_cpu_ms,
        total_duration_ms = totals.total_duration_ms,
        total_logical_reads = totals.total_logical_reads,
        total_logical_writes = totals.total_logical_writes,
        total_physical_reads = totals.total_physical_reads,
        total_rows = totals.total_rows,
        total_grant_mb = totals.total_grant_mb,
        total_used_grant_mb = totals.total_used_grant_mb,
        total_spills = totals.total_spills,
        max_grant_mb = totals.max_grant_mb,
        max_used_grant_mb = totals.max_used_grant_mb,
        max_spills = totals.max_spills,
        max_dop = totals.max_dop,
        min_rows = totals.min_rows,
        max_rows = totals.max_rows,
        min_cpu_ms = totals.min_cpu_ms,
        max_cpu_ms = totals.max_cpu_ms,
        min_physical_reads = totals.min_physical_reads,
        max_physical_reads = totals.max_physical_reads,
        min_duration_ms = totals.min_duration_ms,
        max_duration_ms = totals.max_duration_ms,
        oldest_plan_creation = totals.oldest_plan_creation,
        newest_plan_creation = totals.newest_plan_creation,
        last_execution_time = totals.last_execution_time,
        sample_sql_handle = winner.sql_handle,
        sample_plan_handle = winner.plan_handle,
        sample_statement_start = winner.statement_start_offset,
        sample_statement_end = winner.statement_end_offset
    FROM
    (
        SELECT
            s.database_id,
            s.query_hash,
            plan_count = COUNT_BIG(DISTINCT s.plan_handle),
            /*
            A plan hash of all zeroes is a statement with no real plan, not a
            plan shape. Count it out by subtracting it, not with a CASE that
            hands back NULL: that would raise the "null value is eliminated
            by an aggregate" warning whenever a zero hash is present.
            */
            plan_shape_count =
                COUNT_BIG(DISTINCT s.query_plan_hash) -
                MAX(CASE WHEN s.query_plan_hash = 0x0000000000000000 THEN 1 ELSE 0 END),
            total_executions = SUM(s.execution_count),
            total_cpu_ms = SUM(s.total_worker_time) / 1000.0,
            total_duration_ms = SUM(s.total_elapsed_time) / 1000.0,
            total_logical_reads = SUM(s.total_logical_reads),
            total_logical_writes = SUM(s.total_logical_writes),
            total_physical_reads = SUM(s.total_physical_reads),
            total_rows = SUM(s.total_rows),
            /*
            On versions without the memory grant and spill columns these
            are NULL for every row, and the CASE hands back the same 0s
            and NULLs the old version-gated column lists produced by
            omitting them: the totals are NOT NULL columns that defaulted
            to 0, the maxes are nullable and stayed NULL.

            The ISNULL inside each aggregate is not decoration. Without
            it, SUM() and MAX() would skip NULLs on those versions and
            SQL Server would warn about it on every run. Feeding them
            zeros keeps them quiet, and the CASE — not the aggregate —
            decides whether the answer is a value or a NULL.

            The totals add up total_grant_kb and total_used_grant_kb.
            They used to add up max_grant_kb, the largest single grant of
            each plan, which is not a total of anything: the grant total,
            the average grant, and the memory share all came out low.
            */
            total_grant_mb =
                CASE
                    WHEN @has_memory_grants = 1
                    THEN SUM(ISNULL(s.total_grant_kb, 0)) / 1024.0
                    ELSE 0
                END,
            total_used_grant_mb =
                CASE
                    WHEN @has_memory_grants = 1
                    THEN SUM(ISNULL(s.total_used_grant_kb, 0)) / 1024.0
                    ELSE 0
                END,
            total_spills =
                CASE
                    WHEN @has_spills = 1
                    THEN SUM(ISNULL(s.total_spills, 0))
                    ELSE 0
                END,
            max_grant_mb =
                CASE
                    WHEN @has_memory_grants = 1
                    THEN MAX(ISNULL(s.max_grant_kb, 0)) / 1024.0
                END,
            max_used_grant_mb =
                CASE
                    WHEN @has_memory_grants = 1
                    THEN MAX(ISNULL(s.max_used_grant_kb, 0)) / 1024.0
                END,
            max_spills =
                CASE
                    WHEN @has_spills = 1
                    THEN MAX(ISNULL(s.max_spills, 0))
                END,
            max_dop = MAX(s.max_dop),
            min_rows = MIN(s.min_rows),
            max_rows = MAX(s.max_rows),
            min_cpu_ms = MIN(s.min_worker_time) / 1000.0,
            max_cpu_ms = MAX(s.max_worker_time) / 1000.0,
            min_physical_reads = MIN(s.min_physical_reads),
            max_physical_reads = MAX(s.max_physical_reads),
            min_duration_ms = MIN(s.min_elapsed_time) / 1000.0,
            max_duration_ms = MAX(s.max_elapsed_time) / 1000.0,
            oldest_plan_creation = MIN(s.creation_time),
            newest_plan_creation = MAX(s.creation_time),
            last_execution_time = MAX(s.last_execution_time)
        FROM #quickie_cache_dm_exec_query_stats AS s
        /* @minimum_execution_count is enforced ONLY in the HAVING
           SUM(execution_count) below — applying it per-row here
           filtered out individual plans whose single-plan execution_count
           was below the floor but whose group total was above it
           (think: a recompile-heavy query with many plans each run a
           few times that add up to a lot). Same reasoning applies to
           the procedure / function / trigger paths further down.
           The database filters were already applied when
           #quickie_cache_dm_exec_query_stats was populated. */
        WHERE s.query_hash <> 0x0000000000000000
        AND   s.creation_time >= ISNULL(@start_date, s.creation_time)
        AND   s.creation_time < ISNULL(@end_date, DATEADD(DAY, 1, s.creation_time))
        GROUP BY
            s.database_id,
            s.query_hash
        HAVING
            SUM(s.execution_count) >= @minimum_execution_count
    ) AS totals
    JOIN
    (
        SELECT
            s.query_hash,
            s.database_id,
            s.sql_handle,
            s.plan_handle,
            s.statement_start_offset,
            s.statement_end_offset,
            /*
            Ranked after the WHERE clause, so the winner is the plan with
            the most CPU among the rows the caller actually asked for,
            not in the entire cache. The filters
            below have to stay in step with the ones above, or the winner
            could come from a row the totals never counted.
            */
            n =
                ROW_NUMBER() OVER
                (
                    PARTITION BY
                        s.database_id,
                        s.query_hash
                    ORDER BY
                        s.total_worker_time DESC,
                        s.execution_count DESC,
                        s.sql_handle,
                        s.statement_start_offset,
                        s.plan_handle
                )
        FROM #quickie_cache_dm_exec_query_stats AS s
        WHERE s.query_hash <> 0x0000000000000000
        AND   s.creation_time >= ISNULL(@start_date, s.creation_time)
        AND   s.creation_time < ISNULL(@end_date, DATEADD(DAY, 1, s.creation_time))
    ) AS winner
      ON  winner.database_id = totals.database_id
      AND winner.query_hash = totals.query_hash
      AND winner.n = 1
    OPTION(RECOMPILE, MAXDOP 1);

    IF @debug = 1
    BEGIN
        DECLARE
            @stmt_count bigint;

        SELECT
            @stmt_count = COUNT_BIG(*)
        FROM #quickie_cache_query_stats AS qs
        WHERE qs.query_type = 'Statement';

        RAISERROR(N'Statement query_hash groups collected: %I64d', 0, 1, @stmt_count) WITH NOWAIT;
    END;

    /*
    ╔══════════════════════════════════════════════════╗
    ║  Step 1b: Collect object-level stats             ║
    ║  (procedures, functions, and triggers)           ║
    ╚══════════════════════════════════════════════════╝

    These three DMVs are materialized for the same reason
    sys.dm_exec_query_stats is, plus one that is specific to the
    totals + winner shape below.

    A DMV is not a table and gets no statement-level snapshot. Reading
    one twice in a single statement is two independent reads of live
    plan cache memory, and the optimizer does exactly that here: the
    totals side and the winner side each get their own scan operator.
    If a plan is evicted between the two reads — on a churning cache,
    which is the situation this proc exists to diagnose — the object
    appears in totals, is missing from winner, and the inner join drops
    it from the report entirely. No error, no warning, just a
    stored procedure that quietly stops existing.

    A temp table can be read twice safely, because it holds still. So
    read each DMV exactly once, up front, and let both sides of the
    join work from the same snapshot.

    The three DMVs are shaped identically across every column used here,
    so one staging table and one aggregate serve all of them; query_type
    keeps them apart. The row filters are applied on the way in, which
    is also why the totals and winner queries below need no WHERE clause
    of their own — there is no pair of predicate lists that can drift
    apart.
    */
    CREATE TABLE
        #quickie_cache_dm_exec_object_stats
    (
        query_type varchar(20) NOT NULL,
        database_id integer NULL,
        object_id integer NULL,
        plan_handle varbinary(64) NULL,
        sql_handle varbinary(64) NULL,
        execution_count bigint NULL,
        total_worker_time bigint NULL,
        total_elapsed_time bigint NULL,
        total_logical_reads bigint NULL,
        total_logical_writes bigint NULL,
        total_physical_reads bigint NULL,
        min_worker_time bigint NULL,
        max_worker_time bigint NULL,
        min_elapsed_time bigint NULL,
        max_elapsed_time bigint NULL,
        min_physical_reads bigint NULL,
        max_physical_reads bigint NULL,
        total_spills bigint NULL,
        min_spills bigint NULL,
        max_spills bigint NULL,
        cached_time datetime NULL,
        last_execution_time datetime NULL
    );

    /* The spill columns came with a service pack, view by view */
    IF EXISTS
    (
        SELECT
            1/0
        FROM sys.all_columns AS ac
        WHERE ac.object_id = OBJECT_ID(N'sys.dm_exec_procedure_stats')
        AND   ac.name = N'total_spills'
    )
    BEGIN
        SELECT
            @has_procedure_spills = 1;
    END;

    IF EXISTS
    (
        SELECT
            1/0
        FROM sys.all_columns AS ac
        WHERE ac.object_id = OBJECT_ID(N'sys.dm_exec_trigger_stats')
        AND   ac.name = N'total_spills'
    )
    BEGIN
        SELECT
            @has_trigger_spills = 1;
    END;

    /*
    @minimum_execution_count is enforced ONLY in the HAVING
    SUM(execution_count) below, never as a per-row filter here —
    applying it per row would drop individual plans whose single-plan
    execution_count was below the floor but whose group total was above
    it (a recompile-heavy object with many plans, each run a few times,
    that add up to a lot). Same reasoning as the statement path.
    */
    /*
    One INSERT for the three views. {spills} is NULLs where a view has
    no spill columns. No date filter here: a statement takes its name
    from these rows also when the dates leave the object itself out.
    */
    SELECT
        @object_sql = N'
INSERT
    #quickie_cache_dm_exec_object_stats
WITH
    (TABLOCK)
(
    query_type,
    database_id,
    object_id,
    plan_handle,
    sql_handle,
    execution_count,
    total_worker_time,
    total_elapsed_time,
    total_logical_reads,
    total_logical_writes,
    total_physical_reads,
    min_worker_time,
    max_worker_time,
    min_elapsed_time,
    max_elapsed_time,
    min_physical_reads,
    max_physical_reads,
    total_spills,
    min_spills,
    max_spills,
    cached_time,
    last_execution_time
)
SELECT
    query_type = @query_type,
    os.database_id,
    os.object_id,
    os.plan_handle,
    os.sql_handle,
    os.execution_count,
    os.total_worker_time,
    os.total_elapsed_time,
    os.total_logical_reads,
    os.total_logical_writes,
    os.total_physical_reads,
    os.min_worker_time,
    os.max_worker_time,
    os.min_elapsed_time,
    os.max_elapsed_time,
    os.min_physical_reads,
    os.max_physical_reads,
    {spills},
    os.cached_time,
    os.last_execution_time
FROM {view} AS os
WHERE os.database_id > CASE WHEN @ignore_system_databases = 1 THEN 4 ELSE 0 END
AND   (@ignore_system_databases = 0 OR os.database_id <> @rdsadmin_database_id)
AND   os.database_id < 32761
AND   os.database_id = ISNULL(@database_id, os.database_id)
OPTION(RECOMPILE, MAXDOP 1);';

    SELECT
        @sql = REPLACE(REPLACE(@object_sql, N'{view}', N'sys.dm_exec_procedure_stats'), N'{spills}',
            CASE
                WHEN @has_procedure_spills = 1
                THEN N'os.total_spills, os.min_spills, os.max_spills'
                ELSE N'NULL, NULL, NULL'
            END);

    IF @debug = 1
    BEGIN
        RAISERROR(N'Procedure stats materialization SQL:', 0, 1) WITH NOWAIT;
        RAISERROR(N'%s', 0, 1, @sql) WITH NOWAIT;
    END;

    EXECUTE sys.sp_executesql
        @sql,
        N'@query_type varchar(20), @database_id integer, @ignore_system_databases bit, @rdsadmin_database_id integer',
        'Procedure',
        @database_id,
        @ignore_system_databases,
        @rdsadmin_database_id;

    /*
    sys.dm_exec_function_stats is available starting SQL Server 2016, so
    look for it first. It has no spill columns.
    */
    IF EXISTS
    (
        SELECT
            1/0
        FROM sys.all_objects AS ao
        WHERE ao.name = N'dm_exec_function_stats'
        AND   ao.schema_id = SCHEMA_ID(N'sys')
    )
    BEGIN
        SELECT
            @sql = REPLACE(REPLACE(@object_sql, N'{view}', N'sys.dm_exec_function_stats'), N'{spills}',
                N'NULL, NULL, NULL');

        IF @debug = 1
        BEGIN
            RAISERROR(N'Function stats materialization SQL:', 0, 1) WITH NOWAIT;
            RAISERROR(N'%s', 0, 1, @sql) WITH NOWAIT;
        END;

        EXECUTE sys.sp_executesql
            @sql,
            N'@query_type varchar(20), @database_id integer, @ignore_system_databases bit, @rdsadmin_database_id integer',
            'Function',
            @database_id,
            @ignore_system_databases,
            @rdsadmin_database_id;
    END;

    SELECT
        @sql = REPLACE(REPLACE(@object_sql, N'{view}', N'sys.dm_exec_trigger_stats'), N'{spills}',
            CASE
                WHEN @has_trigger_spills = 1
                THEN N'os.total_spills, os.min_spills, os.max_spills'
                ELSE N'NULL, NULL, NULL'
            END);

    IF @debug = 1
    BEGIN
        RAISERROR(N'Trigger stats materialization SQL:', 0, 1) WITH NOWAIT;
        RAISERROR(N'%s', 0, 1, @sql) WITH NOWAIT;
    END;

    EXECUTE sys.sp_executesql
        @sql,
        N'@query_type varchar(20), @database_id integer, @ignore_system_databases bit, @rdsadmin_database_id integer',
        'Trigger',
        @database_id,
        @ignore_system_databases,
        @rdsadmin_database_id;

    INSERT
        #quickie_cache_object_names
    WITH
        (TABLOCK)
    (
        database_id,
        object_id
    )
    SELECT DISTINCT
        os.database_id,
        os.object_id
    FROM #quickie_cache_dm_exec_object_stats AS os
    OPTION(RECOMPILE, MAXDOP 1);

    IF ROWCOUNT_BIG() > 0
    BEGIN
        EXECUTE sys.sp_executesql
            @read_names;
    END;

    IF EXISTS
    (
        SELECT
            1/0
        FROM #quickie_cache_object_names AS n
        WHERE n.is_read = 0
    )
    BEGIN
        INSERT
            #quickie_cache_locked_modules
        WITH
            (TABLOCK)
        (
            sql_handle
        )
        SELECT DISTINCT
            os.sql_handle
        FROM #quickie_cache_dm_exec_object_stats AS os
        JOIN #quickie_cache_object_names AS n
          ON  n.database_id = os.database_id
          AND n.object_id = os.object_id
        WHERE n.is_read = 0
        OPTION(RECOMPILE, MAXDOP 1);
    END;

    /*
    Name the statement rows of procedures, functions, and triggers. The
    row's sql_handle is that of the plan it shows.
    */
    UPDATE
        qs
    SET
        qs.object_name = n.full_name
    FROM #quickie_cache_query_stats AS qs
    JOIN #quickie_cache_dm_exec_object_stats AS o
      ON o.sql_handle = qs.sample_sql_handle
    JOIN #quickie_cache_object_names AS n
      ON  n.database_id = o.database_id
      AND n.object_id = o.object_id
    WHERE qs.query_type = 'Statement'
    OPTION(RECOMPILE, MAXDOP 1);

    /*
    The object of each sql_handle, taken before the date filter. The
    step before the diagnostics reads it.
    */
    CREATE TABLE
        #quickie_cache_object_handles
    (
        sql_handle varbinary(64) NULL,
        object_id integer NULL
    );

    INSERT
        #quickie_cache_object_handles
    WITH
        (TABLOCK)
    (
        sql_handle,
        object_id
    )
    SELECT DISTINCT
        os.sql_handle,
        os.object_id
    FROM #quickie_cache_dm_exec_object_stats AS os
    OPTION(RECOMPILE, MAXDOP 1);

    /* Now the date filter for the object rows */
    DELETE
        os
    FROM #quickie_cache_dm_exec_object_stats AS os
    WHERE os.cached_time < @start_date
    OR    os.cached_time >= @end_date
    OPTION(RECOMPILE, MAXDOP 1);

    /*
    One aggregate for all three object types. Same shape as the
    statement path: totals rolls the object up, winner picks the plan
    with the most CPU to represent it, and both handles come from that
    one row so the text and the plan always describe the same plan.
    */
    INSERT
        #quickie_cache_query_stats
    WITH
        (TABLOCK)
    (
        query_type,
        database_id,
        database_name,
        object_id,
        object_name,
        plan_count,
        total_executions,
        total_cpu_ms,
        total_duration_ms,
        total_logical_reads,
        total_logical_writes,
        total_physical_reads,
        total_spills,
        max_spills,
        min_cpu_ms,
        max_cpu_ms,
        min_physical_reads,
        max_physical_reads,
        min_duration_ms,
        max_duration_ms,
        oldest_plan_creation,
        newest_plan_creation,
        last_execution_time,
        sample_sql_handle,
        sample_plan_handle
    )
    SELECT
        query_type = totals.query_type,
        database_id = totals.database_id,
        database_name = DB_NAME(totals.database_id),
        object_id = totals.object_id,
        object_name = n.full_name,
        plan_count = totals.plan_count,
        total_executions = totals.total_executions,
        total_cpu_ms = totals.total_cpu_ms,
        total_duration_ms = totals.total_duration_ms,
        total_logical_reads = totals.total_logical_reads,
        total_logical_writes = totals.total_logical_writes,
        total_physical_reads = totals.total_physical_reads,
        total_spills = totals.total_spills,
        max_spills = totals.max_spills,
        min_cpu_ms = totals.min_cpu_ms,
        max_cpu_ms = totals.max_cpu_ms,
        min_physical_reads = totals.min_physical_reads,
        max_physical_reads = totals.max_physical_reads,
        min_duration_ms = totals.min_duration_ms,
        max_duration_ms = totals.max_duration_ms,
        oldest_plan_creation = totals.oldest_plan_creation,
        newest_plan_creation = totals.newest_plan_creation,
        last_execution_time = totals.last_execution_time,
        sample_sql_handle = winner.sql_handle,
        sample_plan_handle = winner.plan_handle
    FROM
    (
        SELECT
            os.query_type,
            os.database_id,
            os.object_id,
            plan_count = COUNT_BIG(DISTINCT os.plan_handle),
            total_executions = SUM(os.execution_count),
            total_cpu_ms = SUM(os.total_worker_time) / 1000.0,
            total_duration_ms = SUM(os.total_elapsed_time) / 1000.0,
            total_logical_reads = SUM(os.total_logical_reads),
            total_logical_writes = SUM(os.total_logical_writes),
            total_physical_reads = SUM(os.total_physical_reads),
            total_spills = SUM(ISNULL(os.total_spills, 0)),
            max_spills = MAX(ISNULL(os.max_spills, 0)),
            min_cpu_ms = MIN(os.min_worker_time) / 1000.0,
            max_cpu_ms = MAX(os.max_worker_time) / 1000.0,
            min_physical_reads = MIN(os.min_physical_reads),
            max_physical_reads = MAX(os.max_physical_reads),
            min_duration_ms = MIN(os.min_elapsed_time) / 1000.0,
            max_duration_ms = MAX(os.max_elapsed_time) / 1000.0,
            oldest_plan_creation = MIN(os.cached_time),
            newest_plan_creation = MAX(os.cached_time),
            last_execution_time = MAX(os.last_execution_time)
        FROM #quickie_cache_dm_exec_object_stats AS os
        GROUP BY
            os.query_type,
            os.database_id,
            os.object_id
        HAVING
            SUM(os.execution_count) >= @minimum_execution_count
    ) AS totals
    JOIN
    (
        SELECT
            os.query_type,
            os.database_id,
            os.object_id,
            os.sql_handle,
            os.plan_handle,
            n =
                ROW_NUMBER() OVER
                (
                    PARTITION BY
                        os.query_type,
                        os.database_id,
                        os.object_id
                    ORDER BY
                        os.total_worker_time DESC,
                        os.execution_count DESC,
                        os.sql_handle,
                        os.plan_handle
                )
        FROM #quickie_cache_dm_exec_object_stats AS os
    ) AS winner
      ON  winner.query_type = totals.query_type
      AND winner.database_id = totals.database_id
      AND winner.object_id = totals.object_id
      AND winner.n = 1
    JOIN #quickie_cache_object_names AS n
      ON  n.database_id = totals.database_id
      AND n.object_id = totals.object_id
    OPTION(RECOMPILE, MAXDOP 1);

    IF @debug = 1
    BEGIN
        DECLARE
            @proc_count bigint,
            @func_count bigint,
            @trig_count bigint;

        /*
        ISNULL because SUM over ZERO rows returns NULL, not 0 — the
        ELSE 0 only guards against NULL inputs, not against #quickie_cache_query_stats
        being empty, which it is whenever the filters match nothing.
        Without this these print "(null)" where the three separate
        COUNT_BIG(*) reads they replaced printed "0".
        */
        SELECT
            @proc_count =
                ISNULL(SUM(CASE WHEN qs.query_type = 'Procedure' THEN 1 ELSE 0 END), 0),
            @func_count =
                ISNULL(SUM(CASE WHEN qs.query_type = 'Function' THEN 1 ELSE 0 END), 0),
            @trig_count =
                ISNULL(SUM(CASE WHEN qs.query_type = 'Trigger' THEN 1 ELSE 0 END), 0)
        FROM #quickie_cache_query_stats AS qs;

        RAISERROR(N'Procedure objects collected: %I64d', 0, 1, @proc_count) WITH NOWAIT;
        RAISERROR(N'Function objects collected: %I64d', 0, 1, @func_count) WITH NOWAIT;
        RAISERROR(N'Trigger objects collected: %I64d', 0, 1, @trig_count) WITH NOWAIT;
    END;

    /*
    Bail out early if nothing to analyze
    */
    IF NOT EXISTS
    (
        SELECT
            1/0
        FROM #quickie_cache_query_stats
    )
    BEGIN
        RAISERROR(N'No queries found in the plan cache matching the filter criteria.', 10, 1) WITH NOWAIT;

        /*
        The health checks measure the whole cache, not the filtered
        queries, so they still have something to say
        */
        SELECT
            pch.finding_group,
            pch.finding,
            pch.database_name,
            pch.priority,
            pch.details
        FROM #quickie_cache_plan_cache_health AS pch
        ORDER BY
            pch.priority,
            pch.finding_group,
            pch.id
        OPTION(RECOMPILE);

        RETURN;
    END;

    /*
    ╔══════════════════════════════════════════════════╗
    ║  Statement work                                  ║
    ╚══════════════════════════════════════════════════╝

    One row per cached statement. The workload totals and the captured
    percentages both come from these rows, so work is counted once:
    object totals overlap, because a procedure's total includes the
    procedures that it calls.

    Every statement the date filters allow is here, including those run
    fewer times than @minimum_execution_count, and so is every statement
    of a collected procedure, function, or trigger.

    A statement of a function or trigger, and a procedure run by
    INSERT ... EXECUTE, also runs inside its caller's statement. Only the
    work that a cached caller is shown to hold is taken from these rows,
    further down.

    The cache keeps only the last execution of a statement that
    recompiles each time. For a statement of an object with
    plan_generation_num > 1, the missing executions are estimated at its
    average: the object's executions less the statement's, or, for a
    statement with the word RECOMPILE and one cached execution, one run
    for each earlier plan generation after the first. The estimates of
    one object plan are held to the difference between the object's total
    and its cached statements. Grants and spills have no object total to
    hold them to, so they get no estimate.
    */
    CREATE TABLE
        #quickie_cache_statement_work
    (
        database_id integer NULL,
        query_hash binary(8) NULL,
        plan_handle varbinary(64) NULL,
        sql_handle varbinary(64) NULL,
        statement_start_offset integer NULL,
        statement_end_offset integer NULL,
        in_date_range bit NOT NULL,
        execution_count bigint NOT NULL,
        worker_time bigint NOT NULL,
        elapsed_time bigint NOT NULL,
        physical_reads bigint NOT NULL,
        logical_writes bigint NOT NULL,
        grant_kb bigint NOT NULL,
        spills bigint NOT NULL
    );

    /* The statements that may get an estimate by plan generation */
    CREATE TABLE
        #quickie_cache_recompile_statements
    (
        plan_handle varbinary(64) NULL,
        sql_handle varbinary(64) NULL,
        statement_start_offset integer NULL
    );

    INSERT
        #quickie_cache_recompile_statements
    WITH
        (TABLOCK)
    (
        plan_handle,
        sql_handle,
        statement_start_offset
    )
    SELECT
        c.plan_handle,
        c.sql_handle,
        c.statement_start_offset
    FROM
    (
        SELECT TOP (1000)
            s.plan_handle,
            s.sql_handle,
            s.statement_start_offset,
            s.statement_end_offset
        FROM #quickie_cache_dm_exec_query_stats AS s
        JOIN
        (
            SELECT
                os.plan_handle,
                os.sql_handle,
                execution_count = SUM(os.execution_count)
            FROM #quickie_cache_dm_exec_object_stats AS os
            GROUP BY
                os.plan_handle,
                os.sql_handle
        ) AS op
          ON  op.plan_handle = s.plan_handle
          AND op.sql_handle = s.sql_handle
        WHERE s.plan_generation_num > 1
        AND
        (
             s.execution_count < op.execution_count
          OR
          (
                  s.execution_count = 1
              AND s.plan_generation_num > 2
          )
        )
        ORDER BY
            s.total_worker_time * 1.0E0 * op.execution_count DESC
    ) AS c
    CROSS APPLY sys.dm_exec_sql_text
    (
        (
            SELECT
                c.sql_handle
            WHERE NOT EXISTS
            (
                SELECT
                    1/0
                FROM #quickie_cache_locked_modules AS lm
                WHERE lm.sql_handle = c.sql_handle
            )
        )
    ) AS st
    CROSS APPLY
    (
        /* The statement's last offset, and its last 4,000 characters, where a hint is */
        SELECT
            last_offset =
                CASE c.statement_end_offset
                    WHEN -1
                    THEN DATALENGTH(st.text)
                    ELSE c.statement_end_offset
                END
    ) AS o
    WHERE UPPER
          (
              N' ' +
              SUBSTRING
              (
                  st.text,
                  CASE
                      WHEN o.last_offset - c.statement_start_offset > 7998
                      THEN (o.last_offset - 7998) / 2 + 1
                      ELSE (c.statement_start_offset / 2) + 1
                  END,
                  CASE
                      WHEN o.last_offset - c.statement_start_offset > 7998
                      THEN 4000
                      ELSE (o.last_offset - c.statement_start_offset) / 2 + 1
                  END
              ) +
              N' ' COLLATE Latin1_General_100_BIN2
          ) LIKE N'%[^A-Z0-9_@#$]RECOMPILE[^A-Z0-9_@#$]%'
    OPTION(RECOMPILE);

    WITH
        object_plans AS
    (
        SELECT
            os.plan_handle,
            os.sql_handle,
            execution_count = SUM(os.execution_count),
            total_worker_time = SUM(os.total_worker_time),
            total_elapsed_time = SUM(os.total_elapsed_time),
            total_physical_reads = SUM(os.total_physical_reads),
            total_logical_writes = SUM(os.total_logical_writes)
        FROM #quickie_cache_dm_exec_object_stats AS os
        GROUP BY
            os.plan_handle,
            os.sql_handle
    ),
        statements AS
    (
        SELECT
            s.database_id,
            s.query_hash,
            s.plan_handle,
            s.sql_handle,
            s.statement_start_offset,
            s.statement_end_offset,
            in_date_range =
                CASE
                    WHEN s.creation_time >= ISNULL(@start_date, s.creation_time)
                    AND  s.creation_time < ISNULL(@end_date, DATEADD(DAY, 1, s.creation_time))
                    THEN 1
                    ELSE 0
                END,
            in_object =
                CASE
                    WHEN op.plan_handle IS NOT NULL
                    THEN 1
                    ELSE 0
                END,
            s.execution_count,
            s.total_worker_time,
            s.total_elapsed_time,
            s.total_physical_reads,
            s.total_logical_writes,
            total_grant_kb = ISNULL(s.total_grant_kb, 0),
            total_spills = ISNULL(s.total_spills, 0),
            missing_executions =
                CASE
                    WHEN op.plan_handle IS NULL
                    OR   s.plan_generation_num <= 1
                    THEN 0
                    WHEN s.execution_count = 1
                    AND  EXISTS
                         (
                             SELECT
                                 1/0
                             FROM #quickie_cache_recompile_statements AS rs
                             WHERE rs.plan_handle = s.plan_handle
                             AND   rs.sql_handle = s.sql_handle
                             AND   rs.statement_start_offset = s.statement_start_offset
                         )
                    THEN
                        CASE
                            WHEN s.plan_generation_num > 2
                            THEN s.plan_generation_num - 2
                            ELSE 0
                        END
                    WHEN s.execution_count < op.execution_count
                    THEN op.execution_count - s.execution_count
                    ELSE 0
                END,
            worker_time_gap =
                ISNULL(op.total_worker_time, 0) -
                SUM(s.total_worker_time) OVER
                (
                    PARTITION BY
                        s.plan_handle,
                        s.sql_handle
                ),
            elapsed_time_gap =
                ISNULL(op.total_elapsed_time, 0) -
                SUM(s.total_elapsed_time) OVER
                (
                    PARTITION BY
                        s.plan_handle,
                        s.sql_handle
                ),
            physical_reads_gap =
                ISNULL(op.total_physical_reads, 0) -
                SUM(s.total_physical_reads) OVER
                (
                    PARTITION BY
                        s.plan_handle,
                        s.sql_handle
                ),
            logical_writes_gap =
                ISNULL(op.total_logical_writes, 0) -
                SUM(s.total_logical_writes) OVER
                (
                    PARTITION BY
                        s.plan_handle,
                        s.sql_handle
                )
        FROM #quickie_cache_dm_exec_query_stats AS s
        LEFT JOIN object_plans AS op
          ON  op.plan_handle = s.plan_handle
          AND op.sql_handle = s.sql_handle
    ),
        estimates AS
    (
        SELECT
            st.*,
            worker_time_estimate =
                ISNULL(st.total_worker_time * 1.0E0 / NULLIF(st.execution_count, 0) * st.missing_executions, 0),
            elapsed_time_estimate =
                ISNULL(st.total_elapsed_time * 1.0E0 / NULLIF(st.execution_count, 0) * st.missing_executions, 0),
            physical_reads_estimate =
                ISNULL(st.total_physical_reads * 1.0E0 / NULLIF(st.execution_count, 0) * st.missing_executions, 0),
            logical_writes_estimate =
                ISNULL(st.total_logical_writes * 1.0E0 / NULLIF(st.execution_count, 0) * st.missing_executions, 0)
        FROM statements AS st
    ),
        estimate_sums AS
    (
        SELECT
            e.*,
            worker_time_estimates =
                SUM(e.worker_time_estimate) OVER
                (
                    PARTITION BY
                        e.plan_handle,
                        e.sql_handle
                ),
            elapsed_time_estimates =
                SUM(e.elapsed_time_estimate) OVER
                (
                    PARTITION BY
                        e.plan_handle,
                        e.sql_handle
                ),
            physical_reads_estimates =
                SUM(e.physical_reads_estimate) OVER
                (
                    PARTITION BY
                        e.plan_handle,
                        e.sql_handle
                ),
            logical_writes_estimates =
                SUM(e.logical_writes_estimate) OVER
                (
                    PARTITION BY
                        e.plan_handle,
                        e.sql_handle
                )
        FROM estimates AS e
    )
    INSERT
        #quickie_cache_statement_work
    WITH
        (TABLOCK)
    (
        database_id,
        query_hash,
        plan_handle,
        sql_handle,
        statement_start_offset,
        statement_end_offset,
        in_date_range,
        execution_count,
        worker_time,
        elapsed_time,
        physical_reads,
        logical_writes,
        grant_kb,
        spills
    )
    SELECT
        es.database_id,
        es.query_hash,
        es.plan_handle,
        es.sql_handle,
        es.statement_start_offset,
        es.statement_end_offset,
        es.in_date_range,
        es.execution_count,
        worker_time =
            es.total_worker_time +
            CASE
                WHEN es.worker_time_gap <= 0
                OR   es.worker_time_estimates <= 0
                THEN 0
                WHEN es.worker_time_estimates > es.worker_time_gap
                THEN es.worker_time_estimate * es.worker_time_gap / es.worker_time_estimates
                ELSE es.worker_time_estimate
            END,
        elapsed_time =
            es.total_elapsed_time +
            CASE
                WHEN es.elapsed_time_gap <= 0
                OR   es.elapsed_time_estimates <= 0
                THEN 0
                WHEN es.elapsed_time_estimates > es.elapsed_time_gap
                THEN es.elapsed_time_estimate * es.elapsed_time_gap / es.elapsed_time_estimates
                ELSE es.elapsed_time_estimate
            END,
        physical_reads =
            es.total_physical_reads +
            CASE
                WHEN es.physical_reads_gap <= 0
                OR   es.physical_reads_estimates <= 0
                THEN 0
                WHEN es.physical_reads_estimates > es.physical_reads_gap
                THEN es.physical_reads_estimate * es.physical_reads_gap / es.physical_reads_estimates
                ELSE es.physical_reads_estimate
            END,
        logical_writes =
            es.total_logical_writes +
            CASE
                WHEN es.logical_writes_gap <= 0
                OR   es.logical_writes_estimates <= 0
                THEN 0
                WHEN es.logical_writes_estimates > es.logical_writes_gap
                THEN es.logical_writes_estimate * es.logical_writes_gap / es.logical_writes_estimates
                ELSE es.logical_writes_estimate
            END,
        es.total_grant_kb,
        es.total_spills
    FROM estimate_sums AS es
    WHERE es.in_date_range = 1
    OR    es.in_object = 1
    OPTION(RECOMPILE);

    /*
    Take from a function, trigger, or procedure what a cached caller is
    shown to hold. A caller is a statement of another batch or object
    that names it: a function's name has to be followed by a parenthesis,
    a procedure's name has to come after INSERT and EXEC, and a trigger's
    caller is a data change that names the trigger's table or view. The
    text must be able to reach the module: a name with another schema is not
    a call of it, and from another database the name has to come with the
    module's database. A name alone counts in the module's own database,
    but not for a scalar function, which is always called with a schema. Only
    the first 4,000 characters of a caller are read. For a trigger or a
    procedure one caller holds at most an average run for each of its own
    runs. Without such a caller, as with a view or SET, the work counts by
    itself. One heavy query that calls a function once, beside SET that
    calls it often, is taken to hold that work too: the DMVs don't show
    the split. Grants, spills, and executions are kept.
    */
    CREATE TABLE
        #quickie_cache_held_objects
    (
        sql_handle varbinary(64) NOT NULL,
        worker_time bigint NOT NULL,
        elapsed_time bigint NOT NULL,
        physical_reads bigint NOT NULL,
        logical_writes bigint NOT NULL,
        database_id integer NULL,
        object_id integer NULL,
        database_name nvarchar(128) COLLATE Latin1_General_100_BIN2 NULL,
        schema_name nvarchar(128) COLLATE Latin1_General_100_BIN2 NULL,
        object_name nvarchar(128) COLLATE Latin1_General_100_BIN2 NULL,
        database_schema_pattern nvarchar(1200) COLLATE Latin1_General_100_BIN2 NULL,
        database_pattern nvarchar(1200) COLLATE Latin1_General_100_BIN2 NULL,
        schema_pattern nvarchar(1200) COLLATE Latin1_General_100_BIN2 NULL,
        name_pattern nvarchar(1200) COLLATE Latin1_General_100_BIN2 NULL,
        is_procedure bit NOT NULL,
        is_trigger bit NOT NULL,
        is_scalar_function bit NOT NULL,
        average_worker_time float NULL,
        average_elapsed_time float NULL,
        average_physical_reads float NULL,
        average_logical_writes float NULL
    );

    WITH
        handles AS
    (
        SELECT
            w.sql_handle,
            worker_time = SUM(w.worker_time),
            elapsed_time = SUM(w.elapsed_time),
            physical_reads = SUM(w.physical_reads),
            logical_writes = SUM(w.logical_writes),
            a.all_worker_time,
            a.all_elapsed_time,
            a.all_physical_reads,
            a.all_logical_writes
        FROM #quickie_cache_statement_work AS w
        CROSS JOIN
        (
            /* Totals over every statement, read apart so only objects are grouped */
            SELECT
                all_worker_time = SUM(w.worker_time),
                all_elapsed_time = SUM(w.elapsed_time),
                all_physical_reads = SUM(w.physical_reads),
                all_logical_writes = SUM(w.logical_writes)
            FROM #quickie_cache_statement_work AS w
        ) AS a
        WHERE SUBSTRING(w.sql_handle, 1, 1) = 0x03
        GROUP BY
            w.sql_handle,
            a.all_worker_time,
            a.all_elapsed_time,
            a.all_physical_reads,
            a.all_logical_writes
    ),
        large_objects AS
    (
        SELECT TOP (20)
            h.*
        FROM handles AS h
        WHERE
        (
             (h.worker_time > 0 AND h.worker_time >= h.all_worker_time / 100.0)
          OR (h.elapsed_time > 0 AND h.elapsed_time >= h.all_elapsed_time / 100.0)
          OR (h.physical_reads > 0 AND h.physical_reads >= h.all_physical_reads / 100.0)
          OR (h.logical_writes > 0 AND h.logical_writes >= h.all_logical_writes / 100.0)
        )
        ORDER BY
            h.worker_time DESC
    )
    INSERT
        #quickie_cache_held_objects
    WITH
        (TABLOCK)
    (
        sql_handle,
        worker_time,
        elapsed_time,
        physical_reads,
        logical_writes,
        database_id,
        object_id,
        database_name,
        is_procedure,
        is_trigger,
        is_scalar_function,
        average_worker_time,
        average_elapsed_time,
        average_physical_reads,
        average_logical_writes
    )
    SELECT
        l.sql_handle,
        l.worker_time,
        l.elapsed_time,
        l.physical_reads,
        l.logical_writes,
        st.dbid,
        st.objectid,
        database_name = UPPER(DB_NAME(st.dbid) COLLATE Latin1_General_100_BIN2),
        is_procedure =
            CASE
                WHEN ps.executions IS NOT NULL
                THEN 1
                ELSE 0
            END,
        is_trigger =
            CASE
                WHEN ts.executions IS NOT NULL
                THEN 1
                ELSE 0
            END,
        /* The function stats hold no table functions */
        is_scalar_function =
            CASE
                WHEN EXISTS
                     (
                         SELECT
                             1/0
                         FROM #quickie_cache_dm_exec_object_stats AS os
                         WHERE os.sql_handle = l.sql_handle
                         AND   os.query_type = 'Function'
                     )
                THEN 1
                ELSE 0
            END,
        average_worker_time = ISNULL(ps.worker_time, ts.worker_time),
        average_elapsed_time = ISNULL(ps.elapsed_time, ts.elapsed_time),
        average_physical_reads = ISNULL(ps.physical_reads, ts.physical_reads),
        average_logical_writes = ISNULL(ps.logical_writes, ts.logical_writes)
    FROM large_objects AS l
    CROSS APPLY sys.dm_exec_sql_text
    (
        (
            SELECT
                l.sql_handle
            WHERE NOT EXISTS
            (
                SELECT
                    1/0
                FROM #quickie_cache_locked_modules AS lm
                WHERE lm.sql_handle = l.sql_handle
            )
        )
    ) AS st
    OUTER APPLY
    (
        SELECT
            executions = SUM(x.execution_count),
            worker_time = SUM(x.total_worker_time) * 1.0E0 / NULLIF(SUM(x.execution_count), 0),
            elapsed_time = SUM(x.total_elapsed_time) * 1.0E0 / NULLIF(SUM(x.execution_count), 0),
            physical_reads = SUM(x.total_physical_reads) * 1.0E0 / NULLIF(SUM(x.execution_count), 0),
            logical_writes = SUM(x.total_logical_writes) * 1.0E0 / NULLIF(SUM(x.execution_count), 0)
        FROM sys.dm_exec_procedure_stats AS x
        WHERE x.sql_handle = l.sql_handle
    ) AS ps
    OUTER APPLY
    (
        SELECT
            executions = SUM(x.execution_count),
            worker_time = SUM(x.total_worker_time) * 1.0E0 / NULLIF(SUM(x.execution_count), 0),
            elapsed_time = SUM(x.total_elapsed_time) * 1.0E0 / NULLIF(SUM(x.execution_count), 0),
            physical_reads = SUM(x.total_physical_reads) * 1.0E0 / NULLIF(SUM(x.execution_count), 0),
            logical_writes = SUM(x.total_logical_writes) * 1.0E0 / NULLIF(SUM(x.execution_count), 0)
        FROM sys.dm_exec_trigger_stats AS x
        WHERE x.sql_handle = l.sql_handle
    ) AS ts
    OPTION(RECOMPILE);

    /* A table function is not in the stats of the objects */
    INSERT
        #quickie_cache_object_names
    WITH
        (TABLOCK)
    (
        database_id,
        object_id
    )
    SELECT DISTINCT
        ho.database_id,
        ho.object_id
    FROM #quickie_cache_held_objects AS ho
    WHERE ho.database_id IS NOT NULL
    AND   ho.object_id IS NOT NULL
    AND   NOT EXISTS
          (
              SELECT
                  1/0
              FROM #quickie_cache_object_names AS n
              WHERE n.database_id = ho.database_id
              AND   n.object_id = ho.object_id
          )
    OPTION(RECOMPILE, MAXDOP 1);

    IF ROWCOUNT_BIG() > 0
    BEGIN
        EXECUTE sys.sp_executesql
            @read_names;
    END;

    /* A trigger is named by its table, read further down */
    UPDATE
        ho
    SET
        ho.schema_name = UPPER(n.schema_name COLLATE Latin1_General_100_BIN2),
        ho.object_name = UPPER(n.object_name COLLATE Latin1_General_100_BIN2)
    FROM #quickie_cache_held_objects AS ho
    JOIN #quickie_cache_object_names AS n
      ON  n.database_id = ho.database_id
      AND n.object_id = ho.object_id
    WHERE ho.is_trigger = 0
    OPTION(RECOMPILE);

    IF EXISTS
    (
        SELECT
            1/0
        FROM #quickie_cache_held_objects AS ho
    )
    BEGIN
        CREATE TABLE
            #quickie_cache_callers
        (
            sql_handle varbinary(64) NULL,
            database_id integer NULL,
            worker_time bigint NOT NULL,
            elapsed_time bigint NOT NULL,
            physical_reads bigint NOT NULL,
            logical_writes bigint NOT NULL,
            execution_count bigint NOT NULL,
            statement_text nvarchar(4000) COLLATE Latin1_General_100_BIN2 NULL,
            use_text nvarchar(402) COLLATE Latin1_General_100_BIN2 NULL,
            exec_position integer NOT NULL DEFAULT 0,
            is_data_change bit NOT NULL DEFAULT 0
        );

        INSERT
            #quickie_cache_callers
        WITH
            (TABLOCK)
        (
            sql_handle,
            database_id,
            worker_time,
            elapsed_time,
            physical_reads,
            logical_writes,
            execution_count,
            statement_text,
            use_text
        )
        SELECT
            c.sql_handle,
            c.database_id,
            c.worker_time,
            c.elapsed_time,
            c.physical_reads,
            c.logical_writes,
            c.execution_count,
            z.statement_text,
            /*
            What follows the last USE before the statement, with room for a
            long name in brackets. USE HINT and USE PLAN name no database.
            */
            use_text =
                CASE
                    WHEN SUBSTRING(c.sql_handle, 1, 1) <> 0x02
                    THEN NULL
                    WHEN N' ' + SUBSTRING(st.text, 1, c.statement_start_offset / 2) COLLATE Latin1_General_100_CI_AS
                           LIKE N'%[^A-Z0-9_@#$]USE[^A-Z0-9_@#$]%'
                    THEN
                    (
                        SELECT
                            REVERSE(RIGHT(LEFT(r.batch_text, PATINDEX(N'%[^A-Za-z0-9_@#$][Ee][Ss][Uu][^A-Za-z0-9_@#$]%', r.batch_text)), 400))
                        FROM
                        (
                            /* Binary, and the hints only when there is one: that is much cheaper */
                            SELECT
                                batch_text =
                                    REVERSE
                                    (
                                        CASE
                                            WHEN a.batch_text LIKE N'%[Uu][Ss][Ee] [HhPp][IiLl][NnAa][TtNn]%'
                                            THEN REPLACE(REPLACE(
                                                     a.batch_text COLLATE Latin1_General_100_CI_AS,
                                                 N'USE HINT', N' '), N'USE PLAN', N' ') COLLATE Latin1_General_100_BIN2
                                            ELSE a.batch_text
                                        END
                                    )
                            FROM
                            (
                                SELECT
                                    batch_text = (N' ' + SUBSTRING(st.text, 1, c.statement_start_offset / 2)) COLLATE Latin1_General_100_BIN2
                            ) AS a
                        ) AS r
                    )
                END
        FROM
        (
            SELECT TOP (1000)
                w.sql_handle,
                w.database_id,
                w.statement_start_offset,
                w.statement_end_offset,
                w.worker_time,
                w.elapsed_time,
                w.physical_reads,
                w.logical_writes,
                w.execution_count
            FROM #quickie_cache_statement_work AS w
            ORDER BY
                w.worker_time DESC
        ) AS c
        CROSS APPLY sys.dm_exec_sql_text
        (
            (
                SELECT
                    c.sql_handle
                WHERE NOT EXISTS
                (
                    SELECT
                        1/0
                    FROM #quickie_cache_locked_modules AS lm
                    WHERE lm.sql_handle = c.sql_handle
                )
            )
        ) AS st
        CROSS APPLY
        (
            SELECT
                characters =
                (
                    CASE c.statement_end_offset
                        WHEN -1
                        THEN DATALENGTH(st.text)
                        ELSE c.statement_end_offset
                    END - c.statement_start_offset
                ) / 2 + 1
        ) AS n
        CROSS APPLY
        (
            SELECT
                statement_text =
                    UPPER
                    (
                        N' ' +
                        SUBSTRING
                        (
                            st.text,
                            (c.statement_start_offset / 2) + 1,
                            CASE
                                WHEN n.characters > 3998
                                THEN 3998
                                ELSE n.characters
                            END
                        ) +
                        N' ' COLLATE Latin1_General_100_BIN2
                    )
        ) AS x
        /*
        One way to write a name: brackets, quotes, tabs, and line ends
        become spaces, runs of spaces become one, and no space is left
        around a dot or before a parenthesis.
        */
        CROSS APPLY
        (
            SELECT
                statement_text =
                    REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                        x.statement_text,
                    N'[', N' '), N']', N' '), N'"', N' '), NCHAR(9), N' '), NCHAR(10), N' '), NCHAR(13), N' ')
        ) AS y
        CROSS APPLY
        (
            SELECT
                statement_text =
                    REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                        y.statement_text,
                    N' ', N' ' + NCHAR(1)), NCHAR(1) + N' ', N''), NCHAR(1), N''),
                    N' .', N'.'), N'. ', N'.'), N' (', N'(')
        ) AS z
        OPTION(RECOMPILE);

        /*
        After USE in a batch, the plan still has the database the batch started
        in. A word after USE that is not a database changes nothing.
        */
        UPDATE
            c
        SET
            c.database_id = ISNULL(DB_ID(d.database_name), c.database_id)
        FROM #quickie_cache_callers AS c
        CROSS APPLY
        (
            SELECT
                name_text =
                    LTRIM(REPLACE(REPLACE(REPLACE(REPLACE(
                        c.use_text,
                    NCHAR(9), N' '), NCHAR(10), N' '), NCHAR(13), N' '), N']]', NCHAR(1))) + N' '
        ) AS u
        CROSS APPLY
        (
            SELECT
                database_name =
                    CASE
                        WHEN u.name_text LIKE N'[[]%]%'
                        THEN REPLACE(SUBSTRING(u.name_text, 2, CHARINDEX(N']', u.name_text) - 2), NCHAR(1), N']')
                        WHEN u.name_text LIKE N'"%"%'
                        THEN SUBSTRING(u.name_text, 2, CHARINDEX(N'"', u.name_text, 2) - 2)
                        WHEN u.name_text LIKE N'_%[- ;/]%'
                        THEN LEFT(u.name_text, PATINDEX(N'%[- ;/]%', u.name_text) - 1)
                    END
        ) AS d
        WHERE c.use_text IS NOT NULL
        OPTION(RECOMPILE);

        /* The words of each caller, found once and from the stored text */
        UPDATE
            c
        SET
            c.exec_position =
                CASE
                    WHEN i.insert_position > 0
                    THEN ISNULL
                         (
                             NULLIF(PATINDEX(N'%[^A-Z0-9_@#$]EXEC%', SUBSTRING(c.statement_text, i.insert_position + 7, 4000)), 0) +
                             i.insert_position + 6,
                             0
                         )
                    ELSE 0
                END,
            c.is_data_change =
                CASE
                    WHEN i.insert_position > 0
                    OR   CASE
                             WHEN CHARINDEX(N'UPDATE', c.statement_text) = 0
                             THEN 0
                             WHEN c.statement_text LIKE N'%[^A-Z0-9_@#$]UPDATE[^A-Z0-9_@#$]%'
                             THEN 1
                         END = 1
                    OR   CASE
                             WHEN CHARINDEX(N'DELETE', c.statement_text) = 0
                             THEN 0
                             WHEN c.statement_text LIKE N'%[^A-Z0-9_@#$]DELETE[^A-Z0-9_@#$]%'
                             THEN 1
                         END = 1
                    OR   CASE
                             WHEN CHARINDEX(N'MERGE', c.statement_text) = 0
                             THEN 0
                             WHEN c.statement_text LIKE N'%[^A-Z0-9_@#$]MERGE[^A-Z0-9_@#$]%'
                             THEN 1
                         END = 1
                    THEN 1
                    ELSE 0
                END
        FROM #quickie_cache_callers AS c
        CROSS APPLY
        (
            SELECT
                insert_position =
                    CASE
                        WHEN CHARINDEX(N'INSERT', c.statement_text) > 0
                        THEN PATINDEX(N'%[^A-Z0-9_@#$]INSERT[^A-Z0-9_@#$]%', c.statement_text)
                        ELSE 0
                    END
        ) AS i
        OPTION(RECOMPILE);

        /* A trigger's table or view, from its own database */
        DECLARE
            @trigger_database_name sysname,
            @trigger_object_id integer,
            @trigger_schema_name sysname,
            @trigger_table_name sysname,
            @trigger_sql nvarchar(max),
            @triggers CURSOR;

        SET @triggers =
            CURSOR
            LOCAL
            FAST_FORWARD
        FOR
        SELECT
            DB_NAME(ho.database_id),
            ho.object_id
        FROM #quickie_cache_held_objects AS ho
        WHERE ho.is_trigger = 1
        AND   HAS_DBACCESS(DB_NAME(ho.database_id)) = 1;

        OPEN @triggers;

        FETCH NEXT
        FROM @triggers
        INTO
            @trigger_database_name,
            @trigger_object_id;

        WHILE @@FETCH_STATUS = 0
        BEGIN
            SELECT
                @trigger_schema_name = NULL,
                @trigger_table_name = NULL,
                @trigger_sql = N'
                SELECT
                    @trigger_schema_name = s.name,
                    @trigger_table_name = o.name
                FROM ' + QUOTENAME(@trigger_database_name) + N'.sys.triggers AS t
                JOIN ' + QUOTENAME(@trigger_database_name) + N'.sys.objects AS o
                  ON o.object_id = t.parent_id
                JOIN ' + QUOTENAME(@trigger_database_name) + N'.sys.schemas AS s
                  ON s.schema_id = o.schema_id
                WHERE t.object_id = @trigger_object_id;';

            BEGIN TRY
                EXECUTE sys.sp_executesql
                    @trigger_sql,
                    N'@trigger_object_id integer, @trigger_schema_name sysname OUTPUT, @trigger_table_name sysname OUTPUT',
                    @trigger_object_id,
                    @trigger_schema_name OUTPUT,
                    @trigger_table_name OUTPUT;
            END TRY
            BEGIN CATCH
                IF @debug = 1
                BEGIN
                    RAISERROR(N'A trigger''s table could not be read: its work counts by itself.', 0, 1) WITH NOWAIT;
                END;
            END CATCH;

            UPDATE
                ho
            SET
                ho.schema_name = UPPER(@trigger_schema_name COLLATE Latin1_General_100_BIN2),
                ho.object_name = UPPER(@trigger_table_name COLLATE Latin1_General_100_BIN2)
            FROM #quickie_cache_held_objects AS ho
            WHERE ho.is_trigger = 1
            AND   ho.object_id = @trigger_object_id
            AND   DB_NAME(ho.database_id) = @trigger_database_name
            OPTION(RECOMPILE);

            FETCH NEXT
            FROM @triggers
            INTO
                @trigger_database_name,
                @trigger_object_id;
        END;

        /* The names in the form of the texts */
        UPDATE
            ho
        SET
            ho.database_name =
                LTRIM(RTRIM(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                    ho.database_name,
                N'[', N' '), N']', N' '), N'"', N' '),
                N' ', N' ' + NCHAR(1)), NCHAR(1) + N' ', N''), NCHAR(1), N''),
                N' .', N'.'), N'. ', N'.'))),
            ho.schema_name =
                LTRIM(RTRIM(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                    ho.schema_name,
                N'[', N' '), N']', N' '), N'"', N' '),
                N' ', N' ' + NCHAR(1)), NCHAR(1) + N' ', N''), NCHAR(1), N''),
                N' .', N'.'), N'. ', N'.'))),
            ho.object_name =
                LTRIM(RTRIM(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                    ho.object_name,
                N'[', N' '), N']', N' '), N'"', N' '),
                N' ', N' ' + NCHAR(1)), NCHAR(1) + N' ', N''), NCHAR(1), N''),
                N' .', N'.'), N'. ', N'.')))
        FROM #quickie_cache_held_objects AS ho
        OPTION(RECOMPILE);

        /*
        The four ways to write the name: d.s.o, d..o, s.o, and o. A dot
        before one of them means that it has another qualifier in front.
        A dot after it means that it names a schema or a column's table.
        A name without its schema says nothing when another schema of the
        database has a cached module with that name.
        */
        UPDATE
            ho
        SET
            ho.database_schema_pattern = p.name_start + n.database_name + N'.' + n.schema_name + N'.' + n.object_name + p.name_end,
            ho.database_pattern =
                CASE
                    WHEN ho.is_scalar_function = 0
                    AND  s.is_shared = 0
                    THEN p.name_start + n.database_name + N'..' + n.object_name + p.name_end
                END,
            ho.schema_pattern = p.name_start + n.schema_name + N'.' + n.object_name + p.name_end,
            ho.name_pattern =
                CASE
                    WHEN ho.is_scalar_function = 0
                    AND  s.is_shared = 0
                    THEN p.name_start + n.object_name + p.name_end
                END
        FROM #quickie_cache_held_objects AS ho
        CROSS APPLY
        (
            SELECT
                is_shared =
                    CASE
                        /* A trigger has the name of its table here */
                        WHEN ho.is_trigger = 0
                        AND  EXISTS
                             (
                                 SELECT
                                     1/0
                                 FROM #quickie_cache_object_names AS n1
                                 JOIN #quickie_cache_object_names AS n2
                                   ON  n2.database_id = n1.database_id
                                   AND UPPER(n2.object_name COLLATE Latin1_General_100_BIN2) = UPPER(n1.object_name COLLATE Latin1_General_100_BIN2)
                                   AND UPPER(n2.schema_name COLLATE Latin1_General_100_BIN2) <> UPPER(n1.schema_name COLLATE Latin1_General_100_BIN2)
                                 WHERE n1.database_id = ho.database_id
                                 AND   n1.object_id = ho.object_id
                             )
                        THEN 1
                        ELSE 0
                    END
        ) AS s
        CROSS APPLY
        (
            SELECT
                database_name = REPLACE(REPLACE(ho.database_name, N'%', N'[%]'), N'_', N'[_]'),
                schema_name = REPLACE(REPLACE(ho.schema_name, N'%', N'[%]'), N'_', N'[_]'),
                object_name = REPLACE(REPLACE(ho.object_name, N'%', N'[%]'), N'_', N'[_]')
        ) AS n
        CROSS APPLY
        (
            SELECT
                name_start = N'%[^A-Z0-9_@#$.]',
                name_end =
                    CASE
                        WHEN ho.is_procedure = 1
                        OR   ho.is_trigger = 1
                        THEN N'[^A-Z0-9_@#$.]%'
                        ELSE N'(%'
                    END
        ) AS p
        OPTION(RECOMPILE);

        /* Names that can be a synonym in the caller's database */
        CREATE TABLE
            #quickie_cache_called_synonyms
        (
            id integer IDENTITY PRIMARY KEY,
            caller_database_id integer NOT NULL,
            database_id integer NOT NULL,
            object_id integer NOT NULL,
            is_synonym bit NULL,
            is_read bit NULL
        );

        INSERT
            #quickie_cache_called_synonyms
        WITH
            (TABLOCK)
        (
            caller_database_id,
            database_id,
            object_id
        )
        SELECT DISTINCT
            c.database_id,
            ho.database_id,
            ho.object_id
        FROM #quickie_cache_held_objects AS ho
        JOIN #quickie_cache_callers AS c
          ON c.database_id <> ho.database_id
        WHERE CHARINDEX(ho.object_name, c.statement_text) > 0
        OPTION(RECOMPILE);

        IF ROWCOUNT_BIG() > 0
        BEGIN
            EXECUTE sys.sp_executesql
                @read_synonyms;
        END;

        /* What each object keeps of its work, one measure at a time */
        WITH
            held AS
        (
            SELECT
                ho.sql_handle,
                worker_time =
                    SUM
                    (
                        CASE
                            WHEN c.worker_time > ho.average_worker_time * c.execution_count
                            THEN ho.average_worker_time * c.execution_count
                            ELSE c.worker_time
                        END
                    ) / NULLIF(MAX(ho.worker_time), 0),
                elapsed_time =
                    SUM
                    (
                        CASE
                            WHEN c.elapsed_time > ho.average_elapsed_time * c.execution_count
                            THEN ho.average_elapsed_time * c.execution_count
                            ELSE c.elapsed_time
                        END
                    ) / NULLIF(MAX(ho.elapsed_time), 0),
                physical_reads =
                    SUM
                    (
                        CASE
                            WHEN c.physical_reads > ho.average_physical_reads * c.execution_count
                            THEN ho.average_physical_reads * c.execution_count
                            ELSE c.physical_reads * 1.0E0
                        END
                    ) / NULLIF(MAX(ho.physical_reads), 0),
                logical_writes =
                    SUM
                    (
                        CASE
                            WHEN c.logical_writes > ho.average_logical_writes * c.execution_count
                            THEN ho.average_logical_writes * c.execution_count
                            ELSE c.logical_writes * 1.0E0
                        END
                    ) / NULLIF(MAX(ho.logical_writes), 0)
            FROM #quickie_cache_held_objects AS ho
            JOIN #quickie_cache_callers AS c
              ON c.sql_handle <> ho.sql_handle
            CROSS APPLY
            (
                /* A procedure's name counts only after EXEC */
                SELECT
                    search_text =
                        CASE
                            WHEN ho.is_procedure = 1
                            THEN SUBSTRING(c.statement_text, c.exec_position + 5, 4000)
                            ELSE c.statement_text
                        END
            ) AS x
            WHERE
                /* CHARINDEX first: it is much cheaper than LIKE */
                CASE
                    WHEN ISNULL(CHARINDEX(ho.object_name, c.statement_text), 0) = 0
                    THEN 0
                    WHEN ho.is_trigger = 1
                    AND  c.is_data_change = 0
                    THEN 0
                    WHEN ho.is_procedure = 1
                    AND  c.exec_position = 0
                    THEN 0
                    /*
                    A name without its database counts from the same database, or
                    when a synonym in the caller's database has that name
                    */
                    WHEN CASE
                             WHEN x.search_text LIKE ho.schema_pattern
                             OR   x.search_text LIKE ho.name_pattern
                             THEN
                                 CASE
                                     WHEN c.database_id = ho.database_id
                                     THEN 1
                                     WHEN EXISTS
                                          (
                                              SELECT
                                                  1/0
                                              FROM #quickie_cache_called_synonyms AS cs
                                              WHERE cs.caller_database_id = c.database_id
                                              AND   cs.database_id = ho.database_id
                                              AND   cs.object_id = ho.object_id
                                              AND   cs.is_synonym = 1
                                          )
                                     THEN 1
                                 END
                         END = 1
                    THEN 1
                    WHEN x.search_text LIKE ho.database_schema_pattern
                    OR   x.search_text LIKE ho.database_pattern
                    THEN 1
                    ELSE 0
                END = 1
            GROUP BY
                ho.sql_handle
        )
        UPDATE
            w
        SET
            w.worker_time =
                w.worker_time *
                CASE
                    WHEN h.worker_time >= 1
                    THEN 0
                    ELSE 1.0E0 - ISNULL(h.worker_time, 0)
                END,
            w.elapsed_time =
                w.elapsed_time *
                CASE
                    WHEN h.elapsed_time >= 1
                    THEN 0
                    ELSE 1.0E0 - ISNULL(h.elapsed_time, 0)
                END,
            w.physical_reads =
                w.physical_reads *
                CASE
                    WHEN h.physical_reads >= 1
                    THEN 0
                    ELSE 1.0E0 - ISNULL(h.physical_reads, 0)
                END,
            w.logical_writes =
                w.logical_writes *
                CASE
                    WHEN h.logical_writes >= 1
                    THEN 0
                    ELSE 1.0E0 - ISNULL(h.logical_writes, 0)
                END
        FROM #quickie_cache_statement_work AS w
        JOIN held AS h
          ON h.sql_handle = w.sql_handle
        OPTION(RECOMPILE);
    END;

    /*
    ╔══════════════════════════════════════════════════╗
    ║  Compute workload totals for share calculations  ║
    ╚══════════════════════════════════════════════════╝
    */
    DECLARE
        @total_cpu_ms decimal(38, 2) = 0,
        @total_duration_ms decimal(38, 2) = 0,
        @total_physical_reads bigint = 0,
        @total_logical_writes bigint = 0,
        @total_grant_mb decimal(38, 2) = 0,
        @total_spills bigint = 0,
        @total_executions bigint = 0,
        @total_entries bigint = 0,
        @statement_rows bigint = 0;

    SELECT
        @total_entries = COUNT_BIG(*)
    FROM #quickie_cache_query_stats AS qs
    OPTION(RECOMPILE);

    /*
    The totals come from statement rows only. An object row and its
    statement rows hold the same work, so adding up both counted it
    twice and made every share too small.
    */
    SELECT
        @statement_rows = COUNT_BIG(*),
        @total_cpu_ms = ISNULL(SUM(w.worker_time), 0) / 1000.0,
        @total_duration_ms = ISNULL(SUM(w.elapsed_time), 0) / 1000.0,
        @total_physical_reads = ISNULL(SUM(w.physical_reads), 0),
        @total_logical_writes = ISNULL(SUM(w.logical_writes), 0),
        @total_grant_mb = ISNULL(SUM(w.grant_kb), 0) / 1024.0,
        @total_spills = ISNULL(SUM(w.spills), 0),
        @total_executions = ISNULL(SUM(w.execution_count), 0)
    FROM #quickie_cache_statement_work AS w
    OPTION(RECOMPILE);

    /*
    When there are no statement rows at all, the totals fall back to
    the object rows, so those still get shares that mean something
    */
    IF @statement_rows = 0
    BEGIN
        SELECT
            @total_cpu_ms = SUM(qs.total_cpu_ms),
            @total_duration_ms = SUM(qs.total_duration_ms),
            @total_physical_reads = SUM(qs.total_physical_reads),
            @total_logical_writes = SUM(qs.total_logical_writes),
            @total_grant_mb = SUM(qs.total_grant_mb),
            @total_spills = SUM(qs.total_spills),
            @total_executions = SUM(qs.total_executions)
        FROM #quickie_cache_query_stats AS qs
        OPTION(RECOMPILE);
    END;

    /*
    The elapsed time of a module also has time that no cached statement
    holds: WAITFOR, a restore, a call into a database that is left out.
    A module with more elapsed time than all the cached statements together
    surely has such time. Its duration share is then the time in its own
    cached statements and in those of the modules that its text names, and
    that theirs name. CPU that those statements don't hold was time at work
    too, in dynamic SQL for example, so it is added.
    */
    CREATE TABLE
        #quickie_cache_outside_time
    (
        id integer NOT NULL,
        held_duration_ms decimal(38, 2) NOT NULL
    );

    CREATE TABLE
        #quickie_cache_module_calls
    (
        id integer NOT NULL,
        database_id integer NOT NULL,
        object_id integer NOT NULL,
        call_level integer NOT NULL
    );

    IF @statement_rows > 0
    BEGIN
        INSERT
            #quickie_cache_module_calls
        WITH
            (TABLOCK)
        (
            id,
            database_id,
            object_id,
            call_level
        )
        SELECT
            qs.id,
            qs.database_id,
            qs.object_id,
            call_level = 0
        FROM #quickie_cache_query_stats AS qs
        WHERE qs.query_type <> 'Statement'
        AND   qs.total_duration_ms > @total_duration_ms
        OPTION(RECOMPILE);
    END;

    IF EXISTS
    (
        SELECT
            1/0
        FROM #quickie_cache_module_calls AS mc
    )
    BEGIN
        DECLARE
            @call_level integer = 0,
            @call_rows bigint = 1;

        /* The modules with the most elapsed time, the only ones worth finding */
        CREATE TABLE
            #quickie_cache_called_modules
        (
            database_id integer NOT NULL,
            object_id integer NOT NULL,
            database_name nvarchar(128) COLLATE Latin1_General_100_BIN2 NOT NULL,
            object_name nvarchar(128) COLLATE Latin1_General_100_BIN2 NOT NULL,
            schema_pattern nvarchar(1200) COLLATE Latin1_General_100_BIN2 NOT NULL,
            /* NULL when another schema has a cached module with that name */
            name_pattern nvarchar(600) COLLATE Latin1_General_100_BIN2 NULL
        );

        INSERT
            #quickie_cache_called_modules
        WITH
            (TABLOCK)
        (
            database_id,
            object_id,
            database_name,
            object_name,
            schema_pattern,
            name_pattern
        )
        SELECT TOP (200)
            os.database_id,
            os.object_id,
            n.database_name,
            n.object_name,
            schema_pattern =
                N'%[^A-Z0-9_@#$]' + p.schema_name + N'.' + p.object_name + N'[^A-Z0-9_@#$.]%',
            name_pattern =
                CASE
                    WHEN NOT EXISTS
                         (
                             SELECT
                                 1/0
                             FROM #quickie_cache_object_names AS n2
                             WHERE n2.database_id = os.database_id
                             AND   UPPER(n2.object_name COLLATE Latin1_General_100_BIN2) = UPPER(names.object_name COLLATE Latin1_General_100_BIN2)
                             AND   UPPER(n2.schema_name COLLATE Latin1_General_100_BIN2) <> UPPER(names.schema_name COLLATE Latin1_General_100_BIN2)
                         )
                    THEN N'%[^A-Z0-9_@#$.]' + p.object_name + N'[^A-Z0-9_@#$.]%'
                END
        FROM
        (
            SELECT
                os.database_id,
                os.object_id,
                total_elapsed_time = SUM(os.total_elapsed_time)
            FROM #quickie_cache_dm_exec_object_stats AS os
            GROUP BY
                os.database_id,
                os.object_id
        ) AS os
        JOIN #quickie_cache_object_names AS names
          ON  names.database_id = os.database_id
          AND names.object_id = os.object_id
        CROSS APPLY
        (
            SELECT
                database_name = UPPER(DB_NAME(os.database_id) COLLATE Latin1_General_100_BIN2),
                /* The names in the form of the texts */
                schema_name =
                    LTRIM(RTRIM(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                        UPPER(names.schema_name COLLATE Latin1_General_100_BIN2),
                    N'[', N' '), N']', N' '), N'"', N' '),
                    N' ', N' ' + NCHAR(1)), NCHAR(1) + N' ', N''), NCHAR(1), N''),
                    N' .', N'.'), N'. ', N'.'))),
                object_name =
                    LTRIM(RTRIM(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                        UPPER(names.object_name COLLATE Latin1_General_100_BIN2),
                    N'[', N' '), N']', N' '), N'"', N' '),
                    N' ', N' ' + NCHAR(1)), NCHAR(1) + N' ', N''), NCHAR(1), N''),
                    N' .', N'.'), N'. ', N'.')))
        ) AS n
        CROSS APPLY
        (
            SELECT
                schema_name = REPLACE(REPLACE(n.schema_name, N'%', N'[%]'), N'_', N'[_]'),
                object_name = REPLACE(REPLACE(n.object_name, N'%', N'[%]'), N'_', N'[_]')
        ) AS p
        WHERE n.object_name IS NOT NULL
        AND   n.schema_name IS NOT NULL
        AND   n.database_name IS NOT NULL
        ORDER BY
            os.total_elapsed_time DESC
        OPTION(RECOMPILE);

        /* The texts of the modules of one call level */
        CREATE TABLE
            #quickie_cache_module_texts
        (
            database_id integer NOT NULL,
            object_id integer NOT NULL,
            module_text nvarchar(max) COLLATE Latin1_General_100_BIN2 NULL
        );

        WHILE @call_rows > 0
        AND   @call_level < 32
        BEGIN
            TRUNCATE TABLE
                #quickie_cache_module_texts;

            INSERT
                #quickie_cache_module_texts
            WITH
                (TABLOCK)
            (
                database_id,
                object_id,
                module_text
            )
            SELECT
                mc.database_id,
                mc.object_id,
                y.module_text
            FROM
            (
                SELECT DISTINCT
                    mc.database_id,
                    mc.object_id
                FROM #quickie_cache_module_calls AS mc
                WHERE mc.call_level = @call_level
            ) AS mc
            CROSS APPLY
            (
                SELECT TOP (1)
                    os.sql_handle
                FROM #quickie_cache_dm_exec_object_stats AS os
                WHERE os.database_id = mc.database_id
                AND   os.object_id = mc.object_id
                ORDER BY
                    os.cached_time DESC
            ) AS h
            CROSS APPLY sys.dm_exec_sql_text
            (
                (
                    SELECT
                        h.sql_handle
                    WHERE NOT EXISTS
                    (
                        SELECT
                            1/0
                        FROM #quickie_cache_locked_modules AS lm
                        WHERE lm.sql_handle = h.sql_handle
                    )
                )
            ) AS st
            /* One way to write a name, as in the search for the callers of an object */
            CROSS APPLY
            (
                SELECT
                    module_text =
                        REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                            UPPER(N' ' + st.text + N' ' COLLATE Latin1_General_100_BIN2),
                        N'[', N' '), N']', N' '), N'"', N' '), NCHAR(9), N' '), NCHAR(10), N' '), NCHAR(13), N' ')
            ) AS w
            CROSS APPLY
            (
                SELECT
                    module_text =
                        REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                            w.module_text,
                        N' ', N' ' + NCHAR(1)), NCHAR(1) + N' ', N''), NCHAR(1), N''),
                        N' .', N'.'), N'. ', N'.')
            ) AS y
            OPTION(RECOMPILE);

            /* The header holds the module's own name, which is not a call */
            UPDATE
                mt
            SET
                mt.module_text =
                    N' ' +
                    SUBSTRING
                    (
                        mt.module_text,
                        hs.header_start + ns.name_start - 1 + LEN(own.object_name),
                        LEN(mt.module_text)
                    ) +
                    N' '
            FROM #quickie_cache_module_texts AS mt
            JOIN #quickie_cache_called_modules AS own
              ON  own.database_id = mt.database_id
              AND own.object_id = mt.object_id
            CROSS APPLY
            (
                SELECT
                    header_start = MIN(v.position)
                FROM
                (
                    VALUES
                        (NULLIF(PATINDEX(N'%[^A-Z0-9_@#$]CREATE PROC%', mt.module_text), 0)),
                        (NULLIF(PATINDEX(N'%[^A-Z0-9_@#$]CREATE FUNCTION %', mt.module_text), 0)),
                        (NULLIF(PATINDEX(N'%[^A-Z0-9_@#$]CREATE TRIGGER %', mt.module_text), 0)),
                        (NULLIF(PATINDEX(N'%[^A-Z0-9_@#$]CREATE OR ALTER %', mt.module_text), 0))
                ) AS v (position)
            ) AS hs
            CROSS APPLY
            (
                SELECT
                    name_start = CHARINDEX(own.object_name, SUBSTRING(mt.module_text, hs.header_start, 300))
            ) AS ns
            WHERE ns.name_start > 0
            OPTION(RECOMPILE);

            INSERT
                #quickie_cache_module_calls
            WITH
                (TABLOCK)
            (
                id,
                database_id,
                object_id,
                call_level
            )
            SELECT DISTINCT
                mc.id,
                cm.database_id,
                cm.object_id,
                call_level = @call_level + 1
            FROM #quickie_cache_module_calls AS mc
            JOIN #quickie_cache_module_texts AS x
              ON  x.database_id = mc.database_id
              AND x.object_id = mc.object_id
            JOIN #quickie_cache_called_modules AS cm
              /*
              CHARINDEX first: it is much cheaper than LIKE.
              A module in another database only counts when the text names
              that database: many databases can have the same procedure.
              */
              ON CASE
                     WHEN CHARINDEX(cm.object_name, x.module_text) = 0
                     THEN 0
                     WHEN cm.database_id <> mc.database_id
                     AND  CHARINDEX(cm.database_name, x.module_text) = 0
                     THEN 0
                     WHEN x.module_text LIKE cm.schema_pattern
                     OR   x.module_text LIKE cm.name_pattern
                     THEN 1
                     ELSE 0
                 END = 1
            WHERE mc.call_level = @call_level
            AND   NOT EXISTS
                  (
                      SELECT
                          1/0
                      FROM #quickie_cache_module_calls AS mc2
                      WHERE mc2.id = mc.id
                      AND   mc2.database_id = cm.database_id
                      AND   mc2.object_id = cm.object_id
                  )
            OPTION(RECOMPILE);

            SELECT
                @call_rows = ROWCOUNT_BIG(),
                @call_level += 1;
        END;

        INSERT
            #quickie_cache_outside_time
        WITH
            (TABLOCK)
        (
            id,
            held_duration_ms
        )
        SELECT
            mc.id,
            held_duration_ms =
                SUM(ISNULL(w.elapsed_time, 0)) / 1000.0 +
                CASE
                    WHEN MAX(qs.total_cpu_ms) > SUM(ISNULL(w.worker_time, 0)) / 1000.0
                    THEN MAX(qs.total_cpu_ms) - SUM(ISNULL(w.worker_time, 0)) / 1000.0
                    ELSE 0
                END
        FROM
        (
            /* A plan counts once for each module over the total */
            SELECT DISTINCT
                mc.id,
                os.plan_handle,
                os.sql_handle
            FROM #quickie_cache_module_calls AS mc
            JOIN #quickie_cache_dm_exec_object_stats AS os
              ON  os.database_id = mc.database_id
              AND os.object_id = mc.object_id
        ) AS mc
        JOIN #quickie_cache_query_stats AS qs
          ON qs.id = mc.id
        LEFT JOIN #quickie_cache_statement_work AS w
          ON  w.plan_handle = mc.plan_handle
          AND w.sql_handle = mc.sql_handle
        GROUP BY
            mc.id
        OPTION(RECOMPILE);
    END;

    IF @debug = 1
    BEGIN
        SELECT
            @debug_msg =
                N'Workload totals — CPU: ' + CONVERT(nvarchar(20), @total_cpu_ms) +
                N' ms, Physical Reads: ' + CONVERT(nvarchar(20), @total_physical_reads) +
                N', Executions: ' + CONVERT(nvarchar(20), @total_executions) +
                N', Entries: ' + CONVERT(nvarchar(20), @total_entries);
        RAISERROR(N'%s', 0, 1, @debug_msg) WITH NOWAIT;
    END;

    /*
    ╔══════════════════════════════════════════════════╗
    ║  Step 2: Select interesting candidates           ║
    ║  (Top N per metric, then deduplicate)            ║
    ╚══════════════════════════════════════════════════╝
    */
    CREATE TABLE
        #quickie_cache_candidates
    (
        id integer NOT NULL
    );

    /*
    Union of top N by each metric dimension
    */
    INSERT
        #quickie_cache_candidates
    WITH
        (TABLOCK)
    (
        id
    )
    SELECT DISTINCT
        x.id
    FROM
    (
        SELECT TOP (@top)
            qs.id
        FROM #quickie_cache_query_stats AS qs
        ORDER BY
            qs.total_cpu_ms DESC,
            qs.id

        UNION

        SELECT TOP (@top)
            qs.id
        FROM #quickie_cache_query_stats AS qs
        ORDER BY
            qs.total_duration_ms DESC,
            qs.id

        UNION

        SELECT TOP (@top)
            qs.id
        FROM #quickie_cache_query_stats AS qs
        WHERE qs.total_physical_reads > 0
        ORDER BY
            qs.total_physical_reads DESC,
            qs.id

        UNION

        SELECT TOP (@top)
            qs.id
        FROM #quickie_cache_query_stats AS qs
        WHERE qs.total_logical_writes > 0
        ORDER BY
            qs.total_logical_writes DESC,
            qs.id

        UNION

        SELECT TOP (@top)
            qs.id
        FROM #quickie_cache_query_stats AS qs
        WHERE qs.total_grant_mb > 0
        ORDER BY
            qs.total_grant_mb DESC,
            qs.id

        UNION

        SELECT TOP (@top)
            qs.id
        FROM #quickie_cache_query_stats AS qs
        WHERE qs.total_spills > 0
        ORDER BY
            qs.total_spills DESC,
            qs.id

        UNION

        SELECT TOP (@top)
            qs.id
        FROM #quickie_cache_query_stats AS qs
        ORDER BY
            qs.total_executions DESC,
            qs.id

        UNION

        /* A large share of the workload is listed whatever its score */
        SELECT
            qs.id
        FROM #quickie_cache_query_stats AS qs
        WHERE (@total_cpu_ms > 0 AND qs.total_cpu_ms >= @total_cpu_ms * 0.195)
        OR    (@total_physical_reads >= 10000 AND qs.total_physical_reads >= @total_physical_reads * 0.195)
    ) AS x
    OPTION(RECOMPILE);

    IF @debug = 1
    BEGIN
        DECLARE
            @candidate_count bigint;

        SELECT
            @candidate_count = COUNT_BIG(*)
        FROM #quickie_cache_candidates;

        RAISERROR(N'Unique candidates: %I64d', 0, 1, @candidate_count) WITH NOWAIT;
    END;

    /*
    ╔══════════════════════════════════════════════════╗
    ║  Step 3: Score with PERCENT_RANK                 ║
    ║  Only active if query >= 0.1% of total resource  ║
    ╚══════════════════════════════════════════════════╝
    */
    CREATE TABLE
        #quickie_cache_scored
    (
        id integer NOT NULL,
        query_type varchar(20) NOT NULL,
        database_id integer NULL,
        database_name sysname NULL,
        object_id integer NULL,
        object_name nvarchar(517) NULL,
        object_count integer NULL,
        query_hash binary(8) NULL,
        plan_count integer NOT NULL,
        plan_shape_count integer NULL,
        total_executions bigint NOT NULL,
        total_cpu_ms decimal(38, 2) NOT NULL,
        total_duration_ms decimal(38, 2) NOT NULL,
        total_physical_reads bigint NOT NULL,
        total_logical_writes bigint NOT NULL,
        /* NULL where the DMV of the row has no number */
        total_rows bigint NULL,
        total_grant_mb decimal(38, 2) NULL,
        total_used_grant_mb decimal(38, 2) NULL,
        max_grant_mb decimal(38, 2) NULL,
        max_used_grant_mb decimal(38, 2) NULL,
        total_spills bigint NULL,
        max_spills bigint NULL,
        max_dop integer NULL,
        min_rows bigint NULL,
        max_rows bigint NULL,
        min_cpu_ms decimal(38, 2) NULL,
        max_cpu_ms decimal(38, 2) NULL,
        min_physical_reads bigint NULL,
        max_physical_reads bigint NULL,
        min_duration_ms decimal(38, 2) NULL,
        max_duration_ms decimal(38, 2) NULL,

        /* resource shares */
        cpu_share decimal(5, 2) NULL,
        duration_share decimal(5, 2) NULL,
        reads_share decimal(5, 2) NULL,
        writes_share decimal(5, 2) NULL,
        grant_share decimal(5, 2) NULL,
        spills_share decimal(5, 2) NULL,
        executions_share decimal(5, 2) NULL,

        /* percentile ranks */
        cpu_pctl decimal(5, 4) NULL,
        duration_pctl decimal(5, 4) NULL,
        reads_pctl decimal(5, 4) NULL,
        writes_pctl decimal(5, 4) NULL,
        grant_pctl decimal(5, 4) NULL,
        spills_pctl decimal(5, 4) NULL,
        executions_pctl decimal(5, 4) NULL,

        /* composite score */
        impact_score decimal(5, 2) NULL,
        surfaced bit NOT NULL DEFAULT 0,
        high_signals nvarchar(500) NULL,
        diagnostics nvarchar(max) NULL,

        /* resource rollup */
        resource_metrics xml NULL,

        /* plan metadata */
        oldest_plan_creation datetime NULL,
        newest_plan_creation datetime NULL,
        last_execution_time datetime NULL,
        sample_sql_handle varbinary(64) NULL,
        sample_plan_handle varbinary(64) NULL,
        sample_statement_start integer NULL,
        sample_statement_end integer NULL
    );

    /*
    The percentile is PERCENT_RANK over every row in #quickie_cache_query_stats:
    (rows with a smaller value) / (rows - 1). Only rows with 0.1% or more of a
    measure's total get one, and every other row has a smaller value than all
    of those, so the other rows are counted rather than sorted. That keeps the
    sort, and its memory grant, small.
    */
    DECLARE
        @ranked_rows bigint;

    SELECT
        @ranked_rows = COUNT_BIG(*)
    FROM #quickie_cache_query_stats AS qs
    OPTION(RECOMPILE);

    WITH
        qualified AS
    (
        SELECT
            qs.id,
            measure = 1,
            value = CONVERT(decimal(38, 2), qs.total_cpu_ms)
        FROM #quickie_cache_query_stats AS qs
        WHERE @total_cpu_ms > 0
        AND   qs.total_cpu_ms >= @total_cpu_ms * 0.0009
        AND   qs.total_cpu_ms * 1.0 / NULLIF(@total_cpu_ms, 0) >= 0.001

        UNION ALL

        SELECT
            qs.id,
            measure = 2,
            value = CONVERT(decimal(38, 2), qs.total_duration_ms)
        FROM #quickie_cache_query_stats AS qs
        WHERE @total_duration_ms > 0
        AND   qs.total_duration_ms >= @total_duration_ms * 0.0009
        AND   qs.total_duration_ms * 1.0 / NULLIF(@total_duration_ms, 0) >= 0.001

        UNION ALL

        SELECT
            qs.id,
            measure = 3,
            value = CONVERT(decimal(38, 2), qs.total_physical_reads)
        FROM #quickie_cache_query_stats AS qs
        WHERE @total_physical_reads > 0
        AND   qs.total_physical_reads >= @total_physical_reads * 0.0009
        AND   qs.total_physical_reads * 1.0 / NULLIF(@total_physical_reads, 0) >= 0.001

        UNION ALL

        SELECT
            qs.id,
            measure = 4,
            value = CONVERT(decimal(38, 2), qs.total_logical_writes)
        FROM #quickie_cache_query_stats AS qs
        WHERE @total_logical_writes > 0
        AND   qs.total_logical_writes >= @total_logical_writes * 0.0009
        AND   qs.total_logical_writes * 1.0 / NULLIF(@total_logical_writes, 0) >= 0.001

        UNION ALL

        SELECT
            qs.id,
            measure = 5,
            value = CONVERT(decimal(38, 2), qs.total_grant_mb)
        FROM #quickie_cache_query_stats AS qs
        WHERE @total_grant_mb > 0
        AND   qs.total_grant_mb >= @total_grant_mb * 0.0009
        AND   qs.total_grant_mb * 1.0 / NULLIF(@total_grant_mb, 0) >= 0.001

        UNION ALL

        SELECT
            qs.id,
            measure = 6,
            value = CONVERT(decimal(38, 2), qs.total_spills)
        FROM #quickie_cache_query_stats AS qs
        WHERE @total_spills > 0
        AND   qs.total_spills >= @total_spills * 0.0009
        AND   qs.total_spills * 1.0 / NULLIF(@total_spills, 0) >= 0.001

        UNION ALL

        SELECT
            qs.id,
            measure = 7,
            value = CONVERT(decimal(38, 2), qs.total_executions)
        FROM #quickie_cache_query_stats AS qs
        WHERE @total_executions > 0
        AND   qs.total_executions >= @total_executions * 0.0009
        AND   qs.total_executions * 1.0 / NULLIF(@total_executions, 0) >= 0.001
    ),
        measure_ranks AS
    (
        SELECT
            q.id,
            q.measure,
            pctl =
                CASE
                    WHEN @total_entries = 1
                    THEN 1
                    ELSE
                        ISNULL
                        (
                            CONVERT
                            (
                                float,
                                @ranked_rows -
                                COUNT_BIG(*) OVER
                                (
                                    PARTITION BY
                                        q.measure
                                ) +
                                RANK() OVER
                                (
                                    PARTITION BY
                                        q.measure
                                    ORDER BY
                                        q.value
                                ) - 1
                            ) / NULLIF(@ranked_rows - 1, 0),
                            0
                        )
                END
        FROM qualified AS q
    ),
        percentiles AS
    (
        SELECT
            r.id,
            cpu_pctl =
                NULLIF(MAX(CASE WHEN r.measure = 1 THEN r.pctl ELSE -1 END), -1),
            duration_pctl =
                NULLIF(MAX(CASE WHEN r.measure = 2 THEN r.pctl ELSE -1 END), -1),
            reads_pctl =
                NULLIF(MAX(CASE WHEN r.measure = 3 THEN r.pctl ELSE -1 END), -1),
            writes_pctl =
                NULLIF(MAX(CASE WHEN r.measure = 4 THEN r.pctl ELSE -1 END), -1),
            grant_pctl =
                NULLIF(MAX(CASE WHEN r.measure = 5 THEN r.pctl ELSE -1 END), -1),
            spills_pctl =
                NULLIF(MAX(CASE WHEN r.measure = 6 THEN r.pctl ELSE -1 END), -1),
            executions_pctl =
                NULLIF(MAX(CASE WHEN r.measure = 7 THEN r.pctl ELSE -1 END), -1)
        FROM measure_ranks AS r
        GROUP BY
            r.id
    ),
        ranked AS
    (
        SELECT
            qs.*,
            spills_known =
                CASE qs.query_type
                    WHEN 'Statement' THEN @has_spills
                    WHEN 'Procedure' THEN @has_procedure_spills
                    WHEN 'Trigger' THEN @has_trigger_spills
                    ELSE 0
                END,
            p.cpu_pctl,
            p.duration_pctl,
            p.reads_pctl,
            p.writes_pctl,
            p.grant_pctl,
            p.spills_pctl,
            p.executions_pctl
        FROM #quickie_cache_query_stats AS qs
        LEFT JOIN percentiles AS p
          ON p.id = qs.id
    )
    INSERT
        #quickie_cache_scored
    WITH
        (TABLOCK)
    (
        id,
        query_type,
        database_id,
        database_name,
        object_id,
        object_name,
        query_hash,
        plan_count,
        plan_shape_count,
        total_executions,
        total_cpu_ms,
        total_duration_ms,
        total_physical_reads,
        total_logical_writes,
        total_rows,
        total_grant_mb,
        total_used_grant_mb,
        max_grant_mb,
        max_used_grant_mb,
        total_spills,
        max_spills,
        max_dop,
        min_rows,
        max_rows,
        min_cpu_ms,
        max_cpu_ms,
        min_physical_reads,
        max_physical_reads,
        min_duration_ms,
        max_duration_ms,
        cpu_share,
        duration_share,
        reads_share,
        writes_share,
        grant_share,
        spills_share,
        executions_share,
        cpu_pctl,
        duration_pctl,
        reads_pctl,
        writes_pctl,
        grant_pctl,
        spills_pctl,
        executions_pctl,
        resource_metrics,
        oldest_plan_creation,
        newest_plan_creation,
        last_execution_time,
        sample_sql_handle,
        sample_plan_handle,
        sample_statement_start,
        sample_statement_end
    )
    SELECT
        id = r.id,
        query_type = r.query_type,
        database_id = r.database_id,
        database_name = r.database_name,
        object_id = r.object_id,
        object_name = r.object_name,
        query_hash = r.query_hash,
        plan_count = r.plan_count,
        plan_shape_count = r.plan_shape_count,
        total_executions = r.total_executions,
        total_cpu_ms = r.total_cpu_ms,
        total_duration_ms = r.total_duration_ms,
        total_physical_reads = r.total_physical_reads,
        total_logical_writes = r.total_logical_writes,
        total_rows =
            CASE
                WHEN r.query_type = 'Statement'
                THEN r.total_rows
            END,
        total_grant_mb =
            CASE
                WHEN r.query_type = 'Statement'
                THEN r.total_grant_mb
            END,
        total_used_grant_mb =
            CASE
                WHEN r.query_type = 'Statement'
                THEN r.total_used_grant_mb
            END,
        max_grant_mb = r.max_grant_mb,
        max_used_grant_mb = r.max_used_grant_mb,
        total_spills =
            CASE
                WHEN r.spills_known = 1
                THEN r.total_spills
            END,
        max_spills =
            CASE
                WHEN r.spills_known = 1
                THEN r.max_spills
            END,
        max_dop = r.max_dop,
        min_rows = r.min_rows,
        max_rows = r.max_rows,
        min_cpu_ms = r.min_cpu_ms,
        max_cpu_ms = r.max_cpu_ms,
        min_physical_reads = r.min_physical_reads,
        max_physical_reads = r.max_physical_reads,
        min_duration_ms = r.min_duration_ms,
        max_duration_ms = r.max_duration_ms,

        /*
        Resource shares, as a % of the statement-level workload totals.
        An object row is measured against those totals too, and an
        object can call into a database the filters left out, so a
        share is held at 100 rather than overflowing decimal(5, 2).
        The duration of an object with more time than all the statements
        together is the time that statements hold.
        */
        cpu_share =
            CASE
                WHEN @total_cpu_ms > 0
                AND  r.total_cpu_ms >= @total_cpu_ms
                THEN 100.00
                WHEN @total_cpu_ms > 0
                THEN CONVERT(decimal(5, 2), r.total_cpu_ms * 100.0 / @total_cpu_ms)
                ELSE 0
            END,
        duration_share =
            CASE
                WHEN @total_duration_ms > 0
                AND  ISNULL(ot.held_duration_ms, r.total_duration_ms) >= @total_duration_ms
                THEN 100.00
                WHEN @total_duration_ms > 0
                THEN CONVERT(decimal(5, 2), ISNULL(ot.held_duration_ms, r.total_duration_ms) * 100.0 / @total_duration_ms)
                ELSE 0
            END,
        reads_share =
            CASE
                WHEN @total_physical_reads > 0
                AND  r.total_physical_reads >= @total_physical_reads
                THEN 100.00
                WHEN @total_physical_reads > 0
                THEN CONVERT(decimal(5, 2), r.total_physical_reads * 100.0 / @total_physical_reads)
                ELSE 0
            END,
        writes_share =
            CASE
                WHEN @total_logical_writes > 0
                AND  r.total_logical_writes >= @total_logical_writes
                THEN 100.00
                WHEN @total_logical_writes > 0
                THEN CONVERT(decimal(5, 2), r.total_logical_writes * 100.0 / @total_logical_writes)
                ELSE 0
            END,
        grant_share =
            CASE
                WHEN r.query_type <> 'Statement'
                THEN NULL
                WHEN @total_grant_mb > 0
                AND  r.total_grant_mb >= @total_grant_mb
                THEN 100.00
                WHEN @total_grant_mb > 0
                THEN CONVERT(decimal(5, 2), r.total_grant_mb * 100.0 / @total_grant_mb)
                ELSE 0
            END,
        spills_share =
            CASE
                WHEN r.spills_known = 0
                THEN NULL
                WHEN @total_spills > 0
                AND  r.total_spills >= @total_spills
                THEN 100.00
                WHEN @total_spills > 0
                THEN CONVERT(decimal(5, 2), r.total_spills * 100.0 / @total_spills)
                ELSE 0
            END,
        executions_share =
            CASE
                WHEN @total_executions > 0
                AND  r.total_executions >= @total_executions
                THEN 100.00
                WHEN @total_executions > 0
                THEN CONVERT(decimal(5, 2), r.total_executions * 100.0 / @total_executions)
                ELSE 0
            END,

        /*
        Already ranked in the CTE above, over the full workload, before the
        #quickie_cache_candidates filter below narrowed the rows down.
        */
        cpu_pctl = r.cpu_pctl,
        duration_pctl = r.duration_pctl,
        reads_pctl = r.reads_pctl,
        writes_pctl = r.writes_pctl,
        grant_pctl = r.grant_pctl,
        spills_pctl = r.spills_pctl,
        executions_pctl = r.executions_pctl,

        resource_metrics =
        (
            SELECT
                [cpu/@total_ms]              = r.total_cpu_ms,
                [cpu/@avg_ms]                = r.total_cpu_ms / NULLIF(r.total_executions, 0),
                [cpu/@min_ms]                = r.min_cpu_ms,
                [cpu/@max_ms]                = r.max_cpu_ms,
                [duration/@total_ms]         = r.total_duration_ms,
                [duration/@avg_ms]           = r.total_duration_ms / NULLIF(r.total_executions, 0),
                [duration/@min_ms]           = r.min_duration_ms,
                [duration/@max_ms]           = r.max_duration_ms,
                [physical_reads/@total]      = r.total_physical_reads,
                [physical_reads/@avg]        = CONVERT(decimal(38, 2), r.total_physical_reads) / NULLIF(r.total_executions, 0),
                [physical_reads/@min]        = r.min_physical_reads,
                [physical_reads/@max]        = r.max_physical_reads,
                [logical_writes/@total]      = r.total_logical_writes,
                [logical_writes/@avg]        = CONVERT(decimal(38, 2), r.total_logical_writes) / NULLIF(r.total_executions, 0),
                [rows/@total]                = CASE WHEN r.query_type = 'Statement' THEN r.total_rows END,
                [rows/@avg]                  = CASE WHEN r.query_type = 'Statement' THEN CONVERT(decimal(38, 2), r.total_rows) / NULLIF(r.total_executions, 0) END,
                [rows/@min]                  = r.min_rows,
                [rows/@max]                  = r.max_rows,
                [grant/@total_mb]            = CASE WHEN r.query_type = 'Statement' THEN r.total_grant_mb END,
                [grant/@avg_mb]              = CASE WHEN r.query_type = 'Statement' THEN r.total_grant_mb / NULLIF(r.total_executions, 0) END,
                [grant/@max_mb]              = r.max_grant_mb,
                [used_grant/@total_mb]       = CASE WHEN r.query_type = 'Statement' THEN r.total_used_grant_mb END,
                [used_grant/@avg_mb]         = CASE WHEN r.query_type = 'Statement' THEN r.total_used_grant_mb / NULLIF(r.total_executions, 0) END,
                [used_grant/@max_mb]         = r.max_used_grant_mb,
                [spills/@total]              = CASE WHEN r.spills_known = 1 THEN r.total_spills END,
                [spills/@avg]                = CASE WHEN r.spills_known = 1 THEN CONVERT(decimal(38, 2), r.total_spills) / NULLIF(r.total_executions, 0) END,
                [spills/@max]                = CASE WHEN r.spills_known = 1 THEN r.max_spills END,
                [executions/@total]          = r.total_executions,
                [parallelism/@max_dop]       = r.max_dop
            FOR
                XML
                PATH(N'metrics'),
                TYPE
        ),

        oldest_plan_creation = r.oldest_plan_creation,
        newest_plan_creation = r.newest_plan_creation,
        last_execution_time = r.last_execution_time,
        sample_sql_handle = r.sample_sql_handle,
        sample_plan_handle = r.sample_plan_handle,
        sample_statement_start = r.sample_statement_start,
        sample_statement_end = r.sample_statement_end
    FROM ranked AS r
    LEFT JOIN #quickie_cache_outside_time AS ot
      ON ot.id = r.id
    WHERE EXISTS
    (
        SELECT
            1/0
        FROM #quickie_cache_candidates AS c
        WHERE c.id = r.id
    )
    OPTION(RECOMPILE);

    /*
    ╔══════════════════════════════════════════════════╗
    ║  Step 4: Compute impact_score and high_signals   ║
    ╚══════════════════════════════════════════════════╝

    impact_score = average of non-NULL percentile ranks.
    high_signals = dimensions >= 80th percentile.
    */
    UPDATE
        s
    SET
        s.impact_score =
            CONVERT
            (
                decimal(5, 2),
                (
                    ISNULL(s.cpu_pctl, 0) +
                    ISNULL(s.duration_pctl, 0) +
                    ISNULL(s.reads_pctl, 0) +
                    ISNULL(s.writes_pctl, 0) +
                    ISNULL(s.grant_pctl, 0) +
                    ISNULL(s.spills_pctl, 0) +
                    ISNULL(s.executions_pctl, 0)
                ) /
                NULLIF
                (
                    CASE WHEN s.cpu_pctl        IS NOT NULL THEN 1 ELSE 0 END +
                    CASE WHEN s.duration_pctl   IS NOT NULL THEN 1 ELSE 0 END +
                    CASE WHEN s.reads_pctl      IS NOT NULL THEN 1 ELSE 0 END +
                    CASE WHEN s.writes_pctl     IS NOT NULL THEN 1 ELSE 0 END +
                    CASE WHEN s.grant_pctl      IS NOT NULL THEN 1 ELSE 0 END +
                    CASE WHEN s.spills_pctl     IS NOT NULL THEN 1 ELSE 0 END +
                    CASE WHEN s.executions_pctl IS NOT NULL THEN 1 ELSE 0 END,
                    0
                )
            ),
        s.high_signals =
            CASE WHEN s.cpu_pctl        >= 0.80 THEN N'cpu, '        ELSE N'' END +
            CASE WHEN s.duration_pctl   >= 0.80 THEN N'duration, '   ELSE N'' END +
            CASE WHEN s.reads_pctl      >= 0.80 THEN N'physical reads, ' ELSE N'' END +
            CASE WHEN s.writes_pctl     >= 0.80 THEN N'writes, '     ELSE N'' END +
            CASE WHEN s.grant_pctl      >= 0.80 THEN N'memory, '     ELSE N'' END +
            CASE WHEN s.spills_pctl     >= 0.80 THEN N'spills, '     ELSE N'' END +
            CASE WHEN s.executions_pctl >= 0.80 THEN N'executions, ' ELSE N'' END
    FROM #quickie_cache_scored AS s
    OPTION(RECOMPILE);

    /*
    Trim trailing comma from high_signals
    */
    UPDATE
        s
    SET
        s.high_signals =
            CASE
                WHEN s.high_signals = N''
                THEN NULL
                ELSE LEFT(s.high_signals, LEN(s.high_signals) - 1)
            END
    FROM #quickie_cache_scored AS s
    OPTION(RECOMPILE);

    /*
    A row surfaces on its score, or on 20% or more of the CPU, or of the
    physical reads when there are 10,000 pages of them or more
    */
    UPDATE
        s
    SET
        s.surfaced = 1
    FROM #quickie_cache_scored AS s
    WHERE s.impact_score >= @impact_threshold
    OR    s.cpu_share >= 20.0
    OR
    (
          @total_physical_reads >= 10000
      AND s.reads_share >= 20.0
    )
    OPTION(RECOMPILE);

    /*
    The objects of the statement rows that result set 2 shows, one row
    for each place a statement is in the cache.
    */
    CREATE TABLE
        #quickie_cache_shown_statements
    (
        database_id integer NULL,
        query_hash binary(8) NULL,
        sql_handle varbinary(64) NULL,
        statement_start_offset integer NULL,
        statement_end_offset integer NULL,
        object_id integer NULL
    );

    INSERT
        #quickie_cache_shown_statements
    WITH
        (TABLOCK)
    (
        database_id,
        query_hash,
        sql_handle,
        statement_start_offset,
        statement_end_offset
    )
    SELECT DISTINCT
        w.database_id,
        w.query_hash,
        w.sql_handle,
        w.statement_start_offset,
        w.statement_end_offset
    FROM #quickie_cache_statement_work AS w
    JOIN #quickie_cache_scored AS s
      ON  s.database_id = w.database_id
      AND s.query_hash = w.query_hash
    WHERE w.in_date_range = 1
    AND   s.query_type = 'Statement'
    AND   s.surfaced = 1
    OPTION(RECOMPILE, MAXDOP 1);

    UPDATE
        ss
    SET
        ss.object_id = o.object_id
    FROM #quickie_cache_shown_statements AS ss
    JOIN #quickie_cache_object_handles AS o
      ON o.sql_handle = ss.sql_handle
    OPTION(RECOMPILE, MAXDOP 1);

    /*
    The stats of the objects hold no table functions, but the plan of a
    module's statement has the object. Reading that waits for no lock.
    */
    UPDATE
        ss
    SET
        ss.object_id = CONVERT(integer, pa.value)
    FROM #quickie_cache_shown_statements AS ss
    JOIN
    (
        SELECT
            w.sql_handle,
            plan_handle = MAX(w.plan_handle)
        FROM #quickie_cache_statement_work AS w
        WHERE w.in_date_range = 1
        GROUP BY
            w.sql_handle
    ) AS p
      ON p.sql_handle = ss.sql_handle
    CROSS APPLY sys.dm_exec_plan_attributes(p.plan_handle) AS pa
    WHERE ss.object_id IS NULL
    AND   SUBSTRING(ss.sql_handle, 1, 1) = 0x03
    AND   pa.attribute = N'objectid'
    OPTION(RECOMPILE, MAXDOP 1);

    /*
    A Parameter Sensitive Plan variant has its own sql_handle, so no
    object row matches it. SQL Server names the object in a hint that it
    adds to the statement's last OPTION clause, or in a new one:
    option (PLAN PER VALUE(ObjectID = 1, QueryVariantID = 2, ...)))
    OPTION (PLAN PER VALUE(ObjectID = 1, ...), MAXDOP 1)
    Only that place counts, so a query that mentions the words does not.
    */
    UPDATE
        ss
    SET
        ss.object_id =
            TRY_CAST
            (
                /* 23 is the length of (PLANPERVALUE(ObjectID= */
                LEFT
                (
                    SUBSTRING(h.hint, 24, 11),
                    CHARINDEX(N',', SUBSTRING(h.hint, 24, 11) + N',') - 1
                ) AS integer
            )
    FROM #quickie_cache_shown_statements AS ss
    CROSS APPLY sys.dm_exec_sql_text
    (
        (
            SELECT
                ss.sql_handle
            WHERE NOT EXISTS
            (
                SELECT
                    1/0
                FROM #quickie_cache_locked_modules AS lm
                WHERE lm.sql_handle = ss.sql_handle
            )
        )
    ) AS st
    CROSS APPLY
    (
        SELECT
            text =
                SUBSTRING
                (
                    st.text,
                    ss.statement_start_offset / 2 + 1,
                    (
                        CASE ss.statement_end_offset
                            WHEN -1
                            THEN DATALENGTH(st.text)
                            ELSE ss.statement_end_offset
                        END - ss.statement_start_offset
                    ) / 2 + 1
                ) COLLATE Latin1_General_BIN2
    ) AS o
    CROSS APPLY
    (
        /*
        The statement with no white space or semicolons. That is slow for
        a long one, and the hint cannot be there without its second name.
        */
        SELECT
            text =
                CASE
                    WHEN CHARINDEX(N'QueryVariantID', o.text) > 0
                    THEN REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(o.text,
                         N' ', N''), NCHAR(9), N''), NCHAR(10), N''), NCHAR(13), N''), N';', N'')
                END
    ) AS q
    CROSS APPLY
    (
        /* What follows the last OPTION */
        SELECT
            hint =
                RIGHT
                (
                    q.text,
                    CHARINDEX(N'NOITPO', REVERSE(UPPER(q.text))) - 1
                )
        WHERE CHARINDEX(N'NOITPO', REVERSE(UPPER(q.text))) > 0
    ) AS h
    WHERE ss.object_id IS NULL
    AND   h.hint LIKE N'(PLANPERVALUE(ObjectID=%,QueryVariantID=%)'
    OPTION(RECOMPILE, MAXDOP 1);

    INSERT
        #quickie_cache_object_names
    WITH
        (TABLOCK)
    (
        database_id,
        object_id
    )
    SELECT DISTINCT
        ss.database_id,
        ss.object_id
    FROM #quickie_cache_shown_statements AS ss
    WHERE ss.object_id > 0
    AND   ss.database_id IS NOT NULL
    AND   NOT EXISTS
          (
              SELECT
                  1/0
              FROM #quickie_cache_object_names AS n
              WHERE n.database_id = ss.database_id
              AND   n.object_id = ss.object_id
          )
    OPTION(RECOMPILE, MAXDOP 1);

    IF ROWCOUNT_BIG() > 0
    BEGIN
        EXECUTE sys.sp_executesql
            @read_names;
    END;

    /* The text of a function whose name is locked would wait too */
    INSERT
        #quickie_cache_locked_modules
    WITH
        (TABLOCK)
    (
        sql_handle
    )
    SELECT DISTINCT
        ss.sql_handle
    FROM #quickie_cache_shown_statements AS ss
    JOIN #quickie_cache_object_names AS n
      ON  n.database_id = ss.database_id
      AND n.object_id = ss.object_id
    WHERE n.is_read = 0
    AND   NOT EXISTS
          (
              SELECT
                  1/0
              FROM #quickie_cache_locked_modules AS lm
              WHERE lm.sql_handle = ss.sql_handle
          )
    OPTION(RECOMPILE, MAXDOP 1);

    /* Name the rows that show a variant or a statement of a table function */
    UPDATE
        s
    SET
        s.object_name = n.full_name
    FROM #quickie_cache_scored AS s
    JOIN #quickie_cache_shown_statements AS ss
      ON  ss.sql_handle = s.sample_sql_handle
      AND ss.statement_start_offset = s.sample_statement_start
      AND ss.statement_end_offset = s.sample_statement_end
      AND ss.database_id = s.database_id
    JOIN #quickie_cache_object_names AS n
      ON  n.database_id = ss.database_id
      AND n.object_id = ss.object_id
    WHERE s.query_type = 'Statement'
    AND   s.object_name IS NULL
    AND   ss.object_id > 0
    OPTION(RECOMPILE, MAXDOP 1);

    UPDATE
        s
    SET
        s.object_count = x.object_count
    FROM #quickie_cache_scored AS s
    JOIN
    (
        SELECT
            ss.database_id,
            ss.query_hash,
            object_count = COUNT_BIG(DISTINCT ss.object_id)
        FROM #quickie_cache_shown_statements AS ss
        WHERE ss.object_id > 0
        GROUP BY
            ss.database_id,
            ss.query_hash
    ) AS x
      ON  x.database_id = s.database_id
      AND x.query_hash = s.query_hash
    WHERE s.query_type = 'Statement'
    OPTION(RECOMPILE, MAXDOP 1);

    /*
    ╔══════════════════════════════════════════════════╗
    ║  Step 5: Diagnostic heuristics                   ║
    ╚══════════════════════════════════════════════════╝
    */
    UPDATE
        s
    SET
        s.diagnostics =
            /*
            Wait-bound: duration >> cpu indicates blocking, locks, I/O waits.
            The ratio has no upper bound (a procedure that waits for minutes
            on microseconds of CPU), so the text is as wide as the largest
            decimal(38, 1) value, 40 characters with the sign and the point.
            A ratio that did not fit the old nvarchar(10) raised error 8115,
            the whole UPDATE rolled back, and every row lost its diagnostics.
            */
            CASE
                WHEN s.total_cpu_ms > 0
                AND  s.total_duration_ms / s.total_cpu_ms > 5.0
                THEN N'Wait-bound (duration ' +
                     CONVERT
                     (
                         nvarchar(40),
                         CONVERT(decimal(38, 1), s.total_duration_ms / s.total_cpu_ms)
                     ) +
                     N'x CPU); '
                ELSE N''
            END +
            /*
            Plan instability: the same query compiled into more than one
            plan shape. Statements count distinct non-zero query_plan_hash values:
            plan handles also multiply for one shape (different SET options,
            or a plan that was evicted and compiled again), which is not
            instability. Procedures, functions, and triggers have no plan
            hash in their stats DMVs, so they keep counting plan handles.
            */
            CASE
                WHEN ISNULL(s.plan_shape_count, s.plan_count) > 1
                THEN N'Plan instability (' +
                     CONVERT(nvarchar(10), ISNULL(s.plan_shape_count, s.plan_count)) +
                     CASE
                         WHEN s.plan_shape_count IS NOT NULL
                         THEN N' plan shapes); '
                         ELSE N' plans); '
                     END
                ELSE N''
            END +
            /* Plans of this statement in more than one object */
            CASE
                WHEN s.object_count > 1
                AND  s.object_name IS NOT NULL
                THEN N'In ' +
                     CONVERT(nvarchar(10), s.object_count) +
                     N' objects (the one with the most CPU is shown); '
                /* The plan shown is of no object */
                WHEN s.object_count > 1
                THEN N'Also in ' +
                     CONVERT(nvarchar(10), s.object_count) +
                     N' objects; '
                ELSE N''
            END +
            /*
            Row count variance: huge gap between min and max rows
            suggests parameter sensitivity or data skew
            */
            CASE
                WHEN s.min_rows IS NOT NULL
                AND  s.max_rows IS NOT NULL
                /* A minimum of 0 rows divides as 1 */
                AND  s.max_rows * 1.0 /
                     CASE WHEN s.min_rows = 0 THEN 1 ELSE s.min_rows END >= 100.0
                THEN N'Row count variance (' +
                     FORMAT(s.min_rows, N'N0') +
                     N' to ' +
                     FORMAT(s.max_rows, N'N0') +
                     N'); '
                ELSE N''
            END +
            /*
            Parameter sniffing: execution_count > 3 and either
            CPU or reads have > 30% variance between min and avg.
            Uses the same heuristic as sp_BlitzCache.

            The CPU branch needs an average of at least 1 ms: the figures
            print as whole milliseconds, and sub-millisecond queries came
            out as "CPU 0-0 ms, avg 0 ms", variance with nothing to show.
            */
            CASE
                WHEN s.total_executions > 3
                AND  s.min_cpu_ms IS NOT NULL
                AND  s.max_cpu_ms IS NOT NULL
                AND  s.total_cpu_ms / s.total_executions >= 1.0
                AND
                (
                    s.min_cpu_ms < (s.total_cpu_ms / s.total_executions) * 0.70
                    OR s.max_cpu_ms > (s.total_cpu_ms / s.total_executions) * 1.30
                )
                THEN N'Parameter sniffing (CPU ' +
                     FORMAT(CONVERT(bigint, s.min_cpu_ms), N'N0') +
                     N'-' +
                     FORMAT(CONVERT(bigint, s.max_cpu_ms), N'N0') +
                     N' ms, avg ' +
                     FORMAT(CONVERT(bigint, s.total_cpu_ms / s.total_executions), N'N0') +
                     N' ms); '
                WHEN s.total_executions > 3
                AND  s.min_physical_reads IS NOT NULL
                AND  s.max_physical_reads IS NOT NULL
                AND  s.total_physical_reads / s.total_executions > 1000
                AND
                (
                    s.min_physical_reads < (s.total_physical_reads / s.total_executions) * 0.70
                    OR s.max_physical_reads > (s.total_physical_reads / s.total_executions) * 1.30
                )
                THEN N'Parameter sniffing (physical reads ' +
                     FORMAT(s.min_physical_reads, N'N0') +
                     N'-' +
                     FORMAT(s.max_physical_reads, N'N0') +
                     N', avg ' +
                     FORMAT(s.total_physical_reads / s.total_executions, N'N0') +
                     N'); '
                ELSE N''
            END +
            /*
            Wasteful memory grant: large grant with < 10% utilization over
            all the executions, so one run that used its grant does not
            hide the others
            */
            CASE
                WHEN s.max_grant_mb > 1.0
                AND  s.total_used_grant_mb * 1.0 /
                     NULLIF(s.total_grant_mb, 0) < 0.10
                THEN N'Wasteful grant (' +
                     FORMAT(s.total_grant_mb, N'N0') +
                     N' MB granted, ' +
                     CONVERT
                     (
                         nvarchar(10),
                         CONVERT
                         (
                             decimal(5, 1),
                             s.total_used_grant_mb * 100.0 /
                             NULLIF(s.total_grant_mb, 0)
                         )
                     ) +
                     N'% used); '
                ELSE N''
            END +
            /*
            Spilling queries
            */
            CASE
                WHEN ISNULL(s.total_spills, 0) > 0
                THEN N'Spills (' +
                     FORMAT(s.total_spills, N'N0') +
                     N' total); '
                ELSE N''
            END +
            /*
            Parallel plans with high DOP
            */
            CASE
                WHEN ISNULL(s.max_dop, 0) > 1
                THEN N'Parallel (max DOP ' +
                     CONVERT(nvarchar(10), s.max_dop) +
                     N'); '
                ELSE N''
            END +
            /*
            Rare but expensive: <= 10 executions but big resource share
            */
            CASE
                WHEN s.total_executions <= 10
                AND
                (
                    s.cpu_share >= 5.0
                    OR s.reads_share >= 5.0
                    OR s.grant_share >= 5.0
                )
                THEN N'Rare but expensive (' +
                     CONVERT(nvarchar(20), s.total_executions) +
                     N' execs); '
                ELSE N''
            END +
            /*
            Frequently executed: > 100 executions per minute
            */
            CASE
                WHEN s.total_executions * 60.0 / a.age_seconds > 100.0
                THEN N'High frequency (' +
                     FORMAT(CONVERT(bigint, s.total_executions * 60.0 / a.age_seconds), N'N0') +
                     N'/min); '
                ELSE N''
            END
    FROM #quickie_cache_scored AS s
    CROSS APPLY
    (
        /*
        Age in seconds, at least 60. Whole days and then the rest of the
        day, because DATEDIFF(SECOND) overflows after 68 years.
        */
        SELECT
            age_seconds =
                CASE
                    WHEN d.days * 86400.0 +
                         DATEDIFF(SECOND, DATEADD(DAY, d.days, s.oldest_plan_creation), d.now) < 60
                    THEN 60
                    ELSE d.days * 86400.0 +
                         DATEDIFF(SECOND, DATEADD(DAY, d.days, s.oldest_plan_creation), d.now)
                END
        FROM
        (
            SELECT
                now = GETDATE(),
                days = DATEDIFF(DAY, s.oldest_plan_creation, GETDATE())
        ) AS d
    ) AS a
    OPTION(RECOMPILE);

    /*
    Trim trailing semicolons from diagnostics
    */
    UPDATE
        s
    SET
        s.diagnostics =
            CASE
                WHEN s.diagnostics = N''
                THEN NULL
                ELSE LEFT(s.diagnostics, LEN(s.diagnostics) - 1)
            END
    FROM #quickie_cache_scored AS s
    OPTION(RECOMPILE);

    /*
    ╔══════════════════════════════════════════════════╗
    ║  Result set 1: Workload profile summary            ║
    ╚══════════════════════════════════════════════════╝
    */
    DECLARE
        @surfaced_count bigint = 0,
        @surfaced_cpu_pct decimal(5, 2) = 0,
        @surfaced_reads_pct decimal(5, 2) = 0,
        @surfaced_duration_pct decimal(5, 2) = 0,
        @surfaced_grant_pct decimal(5, 2) = 0,
        @surfaced_writes_pct decimal(5, 2) = 0,
        @hidden_cpu_pct decimal(5, 2) = 0,
        @hidden_note nvarchar(200) = N'',
        @profile_floor decimal(5, 2) = 0,
        @profile_measures nvarchar(200) = N'';

    /* A row under the threshold says why it is listed */
    UPDATE
        s
    SET
        s.diagnostics =
            N'Listed for its share (under @impact_threshold)' +
            ISNULL(N'; ' + s.diagnostics, N'')
    FROM #quickie_cache_scored AS s
    WHERE s.surfaced = 1
    AND   ISNULL(s.impact_score, 0) < @impact_threshold
    OPTION(RECOMPILE);

    SELECT
        @surfaced_count = COUNT_BIG(*)
    FROM #quickie_cache_scored AS s
    WHERE s.surfaced = 1
    OPTION(RECOMPILE);

    /*
    The captured percentages are the work of each cached statement that
    surfaced, or that belongs to a surfaced procedure, function, or
    trigger, counted once. Adding up the shares of the surfaced rows
    counted a called procedure again inside its caller.
    */
    IF @statement_rows > 0
    BEGIN
        SELECT
            @surfaced_cpu_pct =
                CASE
                    WHEN @total_cpu_ms > 0
                    AND  ISNULL(SUM(w.worker_time), 0) / 1000.0 >= @total_cpu_ms
                    THEN 100
                    WHEN @total_cpu_ms > 0
                    THEN ISNULL(SUM(w.worker_time), 0) / 1000.0 * 100.0 / @total_cpu_ms
                    ELSE 0
                END,
            @surfaced_reads_pct =
                CASE
                    WHEN @total_physical_reads > 0
                    AND  ISNULL(SUM(w.physical_reads), 0) >= @total_physical_reads
                    THEN 100
                    WHEN @total_physical_reads > 0
                    THEN ISNULL(SUM(w.physical_reads), 0) * 100.0 / @total_physical_reads
                    ELSE 0
                END,
            @surfaced_duration_pct =
                CASE
                    WHEN @total_duration_ms > 0
                    AND  ISNULL(SUM(w.elapsed_time), 0) / 1000.0 >= @total_duration_ms
                    THEN 100
                    WHEN @total_duration_ms > 0
                    THEN ISNULL(SUM(w.elapsed_time), 0) / 1000.0 * 100.0 / @total_duration_ms
                    ELSE 0
                END,
            @surfaced_grant_pct =
                CASE
                    WHEN @total_grant_mb > 0
                    AND  ISNULL(SUM(w.grant_kb), 0) / 1024.0 >= @total_grant_mb
                    THEN 100
                    WHEN @total_grant_mb > 0
                    THEN ISNULL(SUM(w.grant_kb), 0) / 1024.0 * 100.0 / @total_grant_mb
                    ELSE 0
                END,
            @surfaced_writes_pct =
                CASE
                    WHEN @total_logical_writes > 0
                    AND  ISNULL(SUM(w.logical_writes), 0) >= @total_logical_writes
                    THEN 100
                    WHEN @total_logical_writes > 0
                    THEN ISNULL(SUM(w.logical_writes), 0) * 100.0 / @total_logical_writes
                    ELSE 0
                END
        FROM #quickie_cache_statement_work AS w
        WHERE
        (
                w.in_date_range = 1
            AND EXISTS
                (
                    SELECT
                        1/0
                    FROM #quickie_cache_scored AS s
                    WHERE s.query_type = 'Statement'
                    AND   s.database_id = w.database_id
                    AND   s.query_hash = w.query_hash
                    AND   s.surfaced = 1
                )
        )
        OR EXISTS
        (
            SELECT
                1/0
            FROM #quickie_cache_scored AS s
            JOIN #quickie_cache_dm_exec_object_stats AS os
              ON  os.query_type = s.query_type
              AND os.database_id = s.database_id
              AND os.object_id = s.object_id
            WHERE os.plan_handle = w.plan_handle
            AND   os.sql_handle = w.sql_handle
            AND   s.surfaced = 1
        )
        OPTION(RECOMPILE);
    END;
    ELSE
    BEGIN
        /* No statement rows: add up the object rows, held at 100 */
        SELECT
            @surfaced_cpu_pct =
                CASE
                    WHEN ISNULL(SUM(s.cpu_share), 0) > 100
                    THEN 100
                    ELSE ISNULL(SUM(s.cpu_share), 0)
                END,
            @surfaced_reads_pct =
                CASE
                    WHEN ISNULL(SUM(s.reads_share), 0) > 100
                    THEN 100
                    ELSE ISNULL(SUM(s.reads_share), 0)
                END,
            @surfaced_duration_pct =
                CASE
                    WHEN ISNULL(SUM(s.duration_share), 0) > 100
                    THEN 100
                    ELSE ISNULL(SUM(s.duration_share), 0)
                END,
            @surfaced_grant_pct =
                CASE
                    WHEN ISNULL(SUM(ISNULL(s.grant_share, 0)), 0) > 100
                    THEN 100
                    ELSE ISNULL(SUM(ISNULL(s.grant_share, 0)), 0)
                END,
            @surfaced_writes_pct =
                CASE
                    WHEN ISNULL(SUM(ISNULL(s.writes_share, 0)), 0) > 100
                    THEN 100
                    ELSE ISNULL(SUM(ISNULL(s.writes_share, 0)), 0)
                END
        FROM #quickie_cache_scored AS s
        WHERE s.surfaced = 1
        OPTION(RECOMPILE);
    END;

    /* What one surfaced row holds is captured, so no percentage is under its share */
    SELECT
        @surfaced_cpu_pct =
            CASE
                WHEN MAX(s.cpu_share) > @surfaced_cpu_pct
                THEN MAX(s.cpu_share)
                ELSE @surfaced_cpu_pct
            END,
        @surfaced_reads_pct =
            CASE
                WHEN MAX(s.reads_share) > @surfaced_reads_pct
                THEN MAX(s.reads_share)
                ELSE @surfaced_reads_pct
            END,
        @surfaced_duration_pct =
            CASE
                WHEN MAX(s.duration_share) > @surfaced_duration_pct
                THEN MAX(s.duration_share)
                ELSE @surfaced_duration_pct
            END,
        @surfaced_grant_pct =
            CASE
                WHEN MAX(ISNULL(s.grant_share, 0)) > @surfaced_grant_pct
                THEN MAX(ISNULL(s.grant_share, 0))
                ELSE @surfaced_grant_pct
            END,
        @surfaced_writes_pct =
            CASE
                WHEN MAX(s.writes_share) > @surfaced_writes_pct
                THEN MAX(s.writes_share)
                ELSE @surfaced_writes_pct
            END
    FROM #quickie_cache_scored AS s
    WHERE s.surfaced = 1
    OPTION(RECOMPILE);

    /*
    The CPU of statements that @minimum_execution_count left out, and that
    no listed procedure, function, or trigger holds
    */
    WITH
        hidden AS
    (
        SELECT
            worker_time = SUM(w.worker_time)
        FROM #quickie_cache_statement_work AS w
        WHERE w.in_date_range = 1
        AND   NOT EXISTS
              (
                  SELECT
                      1/0
                  FROM #quickie_cache_dm_exec_object_stats AS os
                  JOIN #quickie_cache_query_stats AS qs
                    ON  qs.query_type = os.query_type
                    AND qs.database_id = os.database_id
                    AND qs.object_id = os.object_id
                  WHERE os.plan_handle = w.plan_handle
                  AND   os.sql_handle = w.sql_handle
              )
        GROUP BY
            w.database_id,
            w.query_hash
        HAVING
            SUM(w.execution_count) < @minimum_execution_count
    )
    SELECT
        @hidden_cpu_pct =
            CASE
                WHEN @total_cpu_ms > 0
                AND  ISNULL(SUM(h.worker_time), 0) / 1000.0 >= @total_cpu_ms
                THEN 100
                WHEN @total_cpu_ms > 0
                THEN ISNULL(SUM(h.worker_time), 0) / 1000.0 * 100.0 / @total_cpu_ms
                ELSE 0
            END
    FROM hidden AS h
    OPTION(RECOMPILE);

    IF @hidden_cpu_pct >= 25.0
    BEGIN
        SELECT
            @hidden_note =
                CONVERT(nvarchar(10), CONVERT(integer, @hidden_cpu_pct)) +
                N'% of the CPU is in queries that ran fewer than ' +
                CONVERT(nvarchar(20), @minimum_execution_count) +
                N' times: lower @minimum_execution_count to see them.';
    END;

    /*
    The profile: reads and writes count from 10,000 pages, grants from 100 MB
    */
    SELECT
        @profile_floor =
            CASE
                WHEN MAX(m.pct) >= 50.0
                THEN 50.0
                WHEN MAX(m.pct) >= 25.0
                THEN 25.0
                ELSE 0
            END
    FROM
    (
        VALUES
            (@surfaced_cpu_pct),
            (@surfaced_duration_pct),
            (CASE WHEN @total_physical_reads >= 10000 THEN @surfaced_reads_pct ELSE 0 END),
            (CASE WHEN @total_logical_writes >= 10000 THEN @surfaced_writes_pct ELSE 0 END),
            (CASE WHEN @total_grant_mb >= 100 THEN @surfaced_grant_pct ELSE 0 END)
    ) AS m (pct)
    OPTION(RECOMPILE);

    IF @profile_floor > 0
    BEGIN
        SELECT
            @profile_measures =
                N' (' +
                STUFF
                (
                    CASE WHEN @surfaced_cpu_pct >= @profile_floor THEN N', CPU' ELSE N'' END +
                    CASE WHEN @surfaced_duration_pct >= @profile_floor THEN N', duration' ELSE N'' END +
                    CASE WHEN @total_physical_reads >= 10000 AND @surfaced_reads_pct >= @profile_floor THEN N', reads' ELSE N'' END +
                    CASE WHEN @total_logical_writes >= 10000 AND @surfaced_writes_pct >= @profile_floor THEN N', writes' ELSE N'' END +
                    CASE WHEN @total_grant_mb >= 100 AND @surfaced_grant_pct >= @profile_floor THEN N', memory grants' ELSE N'' END,
                    1,
                    2,
                    N''
                ) +
                N')';
    END;

    SELECT
        total_plan_cache_entries = @total_entries,
        surfaced_entries = @surfaced_count,
        cpu_captured_pct = @surfaced_cpu_pct,
        reads_captured_pct = @surfaced_reads_pct,
        duration_captured_pct = @surfaced_duration_pct,
        grant_captured_pct = @surfaced_grant_pct,
        workload_profile =
            CASE
                WHEN @profile_floor = 50.0
                THEN N'Concentrated — a few queries dominate resource usage' + @profile_measures
                WHEN @profile_floor = 25.0
                THEN N'Moderate — some clear outliers but workload is spread' + @profile_measures
                WHEN @hidden_note <> N''
                THEN N'Unclear — much of the CPU is in queries that ran fewer times than @minimum_execution_count'
                ELSE N'Flat — resource usage is distributed across many queries'
            END,
        recommendation =
            CASE
                WHEN @surfaced_count = 0
                THEN N'No high-impact queries found. Try lowering @impact_threshold or @minimum_execution_count.'
                WHEN @profile_floor = 50.0
                THEN N'Concentrated workload. Tuning the surfaced queries will have outsized impact.'
                WHEN @profile_floor = 25.0
                THEN N'Moderate concentration. Focus on queries with the highest impact_score first.'
                WHEN @hidden_note <> N''
                THEN N''
                ELSE N'Flat workload. Individual query tuning has limited ROI. Consider systemic improvements (indexing strategy, caching, architecture).'
            END +
            CASE
                WHEN @hidden_note = N''
                THEN N''
                WHEN @surfaced_count > 0
                AND  @profile_floor = 0
                THEN @hidden_note
                ELSE N' ' + @hidden_note
            END;

    /*
    ╔══════════════════════════════════════════════════╗
    ║  Result set 2: High-impact queries               ║
    ╚══════════════════════════════════════════════════╝
    */
    /* The texts of the queries that are shown: one statement, or the object */
    TRUNCATE TABLE #quickie_cache_list_texts;

    INSERT
        #quickie_cache_list_texts
    WITH
        (TABLOCK)
    (
        list_key,
        query_text
    )
    SELECT
        s.id,
        CASE
            WHEN s.query_type = 'Statement'
            THEN SUBSTRING
                 (
                     st.text,
                     (s.sample_statement_start / 2) + 1,
                     (
                         CASE s.sample_statement_end
                             WHEN -1
                             THEN DATALENGTH(st.text)
                             ELSE s.sample_statement_end
                         END - s.sample_statement_start
                     ) / 2 + 1
                 )
            ELSE st.text
        END
    FROM #quickie_cache_scored AS s
    OUTER APPLY sys.dm_exec_sql_text
    (
        (
            SELECT
                s.sample_sql_handle
            WHERE NOT EXISTS
            (
                SELECT
                    1/0
                FROM #quickie_cache_locked_modules AS lm
                WHERE lm.sql_handle = s.sample_sql_handle
            )
        )
    ) AS st
    WHERE s.surfaced = 1
    OPTION(RECOMPILE, MAXDOP 1);

    EXECUTE sys.sp_executesql
        @clean_texts,
        @clean_texts_parameters,
        @nonchar_any,
        @surrogate_any,
        @surrogate_high_unpaired,
        @surrogate_low_unpaired,
        @surrogate_high_at_end,
        @surrogate_low_at_start;

    INSERT
        #quickie_cache_list_plans
    WITH
        (TABLOCK)
    (
        list_key,
        plan_handle,
        statement_start_offset,
        statement_end_offset
    )
    SELECT
        s.id,
        s.sample_plan_handle,
        ISNULL(s.sample_statement_start, 0),
        ISNULL(s.sample_statement_end, -1)
    FROM #quickie_cache_scored AS s
    WHERE s.surfaced = 1
    OPTION(RECOMPILE, MAXDOP 1);

    EXECUTE sys.sp_executesql
        @read_plans,
        N'@unread_plans bigint OUTPUT',
        @unread_plans OUTPUT;

    IF @unread_plans > 0
    BEGIN
        RAISERROR(@unread_message, 10, 1, @unread_plans) WITH NOWAIT;
    END;

    SELECT
        s.database_name,
        s.query_type,
        s.object_name,
        query_text =
            (
                SELECT
                    [processing-instruction(query)] =
                        lt.query_text
                FOR
                    XML
                    PATH(N''),
                    TYPE
            ),
        query_plan =
            CASE
                WHEN lp.query_plan IS NOT NULL
                THEN lp.query_plan
                ELSE
                (
                    SELECT
                        [processing-instruction(query_plan)] =
                            N'-- ' + NCHAR(13) + NCHAR(10) +
                            N'-- This is a huge query plan.' + NCHAR(13) + NCHAR(10) +
                            N'-- Remove the headers and footers, save it as a .sqlplan file, and re-open it.' + NCHAR(13) + NCHAR(10) +
                            NCHAR(13) + NCHAR(10) +
                            REPLACE(lp.plan_text, N'<RelOp', NCHAR(13) + NCHAR(10) + N'<RelOp') +
                            NCHAR(13) + NCHAR(10) COLLATE Latin1_General_Bin2
                    FOR
                        XML
                        PATH(N''),
                        TYPE
                )
            END,
        s.query_hash,
        s.plan_count,
        s.impact_score,
        s.high_signals,
        s.total_executions,
        s.cpu_share,
        s.duration_share,
        s.reads_share,
        s.writes_share,
        s.grant_share,
        s.spills_share,
        s.executions_share,
        s.diagnostics,
        s.resource_metrics,
        s.oldest_plan_creation,
        s.last_execution_time,
        s.sample_sql_handle,
        s.sample_plan_handle
    FROM #quickie_cache_scored AS s
    JOIN #quickie_cache_list_texts AS lt
      ON lt.list_key = s.id
    JOIN #quickie_cache_list_plans AS lp
      ON lp.list_key = s.id
    WHERE s.surfaced = 1
    ORDER BY
        s.impact_score DESC,
        CASE @sort_order
            WHEN 'cpu'        THEN s.cpu_share
            WHEN 'duration'   THEN s.duration_share
            WHEN 'reads'      THEN s.reads_share
            WHEN 'writes'     THEN s.writes_share
            WHEN 'memory'     THEN s.grant_share
            WHEN 'spills'     THEN s.spills_share
            WHEN 'executions' THEN s.executions_share
        END DESC,
        s.id
    OPTION(RECOMPILE);

    /*
    ╔══════════════════════════════════════════════════╗
    ║  Result set 3: Plan cache health findings        ║
    ╚══════════════════════════════════════════════════╝
    */
    SELECT
        pch.finding_group,
        pch.finding,
        pch.database_name,
        pch.priority,
        pch.details
    FROM #quickie_cache_plan_cache_health AS pch
    ORDER BY
        pch.priority,
        pch.finding_group,
        pch.id
    OPTION(RECOMPILE);

END;
GO
