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
 ██████╗ ██╗   ██╗███████╗██████╗ ██╗   ██╗
██╔═══██╗██║   ██║██╔════╝██╔══██╗╚██╗ ██╔╝
██║   ██║██║   ██║█████╗  ██████╔╝ ╚████╔╝
██║▄▄ ██║██║   ██║██╔══╝  ██╔══██╗  ╚██╔╝
╚██████╔╝╚██████╔╝███████╗██║  ██║   ██║
 ╚══▀▀═╝  ╚═════╝ ╚══════╝╚═╝  ╚═╝   ╚═╝

██████╗ ███████╗██████╗ ██████╗  ██████╗
██╔══██╗██╔════╝██╔══██╗██╔══██╗██╔═══██╗
██████╔╝█████╗  ██████╔╝██████╔╝██║   ██║
██╔══██╗██╔══╝  ██╔═══╝ ██╔══██╗██║   ██║
██║  ██║███████╗██║     ██║  ██║╚██████╔╝
╚═╝  ╚═╝╚══════╝╚═╝     ╚═╝  ╚═╝ ╚═════╝

██████╗ ██╗   ██╗██╗██╗     ██████╗ ███████╗██████╗
██╔══██╗██║   ██║██║██║     ██╔══██╗██╔════╝██╔══██╗
██████╔╝██║   ██║██║██║     ██║  ██║█████╗  ██████╔╝
██╔══██╗██║   ██║██║██║     ██║  ██║██╔══╝  ██╔══██╗
██████╔╝╚██████╔╝██║███████╗██████╔╝███████╗██║  ██║
╚═════╝  ╚═════╝ ╚═╝╚══════╝╚═════╝ ╚══════╝╚═╝  ╚═╝

Copyright 2027 Darling Data, LLC
https://www.erikdarling.com/

For usage and licensing details, run:
EXECUTE sp_QueryReproBuilder
    @help = 1;

For working through errors:
EXECUTE sp_QueryReproBuilder
    @debug = 1;

For support, head over to GitHub:
https://code.erikdarling.com

*/

IF OBJECT_ID(N'dbo.sp_QueryReproBuilder', N'P') IS NULL
    EXECUTE (N'CREATE PROCEDURE dbo.sp_QueryReproBuilder AS RETURN 138;');
GO

ALTER PROCEDURE
    dbo.sp_QueryReproBuilder
(
    @database_name sysname = NULL, /*the name of the database you want to look at query store in*/
    @start_date datetimeoffset(7) = NULL, /*the begin date of your search; no offset (or +00:00) means server local time, any other offset is used as given; converted to UTC internally*/
    @end_date datetimeoffset(7) = NULL, /*the end date of your search; no offset (or +00:00) means server local time, any other offset is used as given; converted to UTC internally*/
    @include_plan_ids nvarchar(4000) = NULL, /*a list of plan ids to search for*/
    @include_query_ids nvarchar(4000) = NULL, /*a list of query ids to search for*/
    @include_query_hashes nvarchar(4000) = NULL, /*a list of query hashes to search for*/
    @include_plan_hashes nvarchar(4000) = NULL, /*a list of query plan hashes to search for*/
    @include_sql_handles nvarchar(4000) = NULL, /*a list of statement or batch sql handles to search for*/
    @ignore_plan_ids nvarchar(4000) = NULL, /*a list of plan ids to ignore*/
    @ignore_query_ids nvarchar(4000) = NULL, /*a list of query ids to ignore*/
    @ignore_query_hashes nvarchar(4000) = NULL, /*a list of query hashes to ignore*/
    @ignore_plan_hashes nvarchar(4000) = NULL, /*a list of query plan hashes to ignore*/
    @ignore_sql_handles nvarchar(4000) = NULL, /*a list of statement or batch sql handles to ignore*/
    @procedure_schema sysname = NULL, /*the schema of the procedure you're searching for*/
    @procedure_name sysname = NULL, /*the name of the programmable object you're searching for*/
    @query_text_search nvarchar(4000) = NULL, /*query text to search for; matched with LIKE, so % is always a wildcard, and _ [ ] are wildcards unless @escape_brackets = 1*/
    @query_text_search_not nvarchar(4000) = NULL, /*query text to exclude; matched with LIKE, so % is always a wildcard, and _ [ ] are wildcards unless @escape_brackets = 1*/
    @escape_brackets bit = 0, /*set to 1 to treat [, ], and _ as literal characters in the query text searches*/
    @escape_character nchar(1) = N'\', /*the escape character used when @escape_brackets = 1*/
    @top bigint = NULL, /*the number of plans you want to pull back, most recently executed first; NULL means 10, or every matching plan when an @include_ list or @procedure_name is given*/
    @include_maintenance bit = 0, /*set this bit to 1 to keep index and statistics maintenance plans in the result set*/
    @query_plan_xml xml = NULL, /*a single query plan XML to process directly, bypassing Query Store*/
    @help bit = 0, /*return available parameter details, etc.*/
    @debug bit = 0, /*prints dynamic sql, statement length, parameter and variable values, and raw temp table contents*/
    @version varchar(30) = NULL OUTPUT, /*OUTPUT; for support*/
    @version_date datetime = NULL OUTPUT /*OUTPUT; for support*/
)
WITH
    RECOMPILE
AS
BEGIN
SET STATISTICS XML OFF;
SET NOCOUNT ON;
SET XACT_ABORT OFF;
SET ROWCOUNT 0;
SET IMPLICIT_TRANSACTIONS OFF; /*a caller with it on would be left with an open transaction*/
SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

BEGIN TRY

/*Version*/
SELECT
    @version = '2.0',
    @version_date = '20270101';

/*Help*/
IF @help = 1
BEGIN
    /*Introduction*/
    SELECT
        introduction =
           'hi, i''m sp_QueryReproBuilder!' UNION ALL
    SELECT 'you got me from https://code.erikdarling.com' UNION ALL
    SELECT 'i help you build repro scripts from query store data' UNION ALL
    SELECT 'i extract query text and parameters from query plans' UNION ALL
    SELECT 'and set them up to run with sp_executesql' UNION ALL
    SELECT '' UNION ALL
    SELECT 'from your loving sql server consultant, erik darling: https://erikdarling.com';

    /*Parameters*/
    SELECT
        parameter_name = ap.name,
        data_type = t.name,
        description =
            CASE
                ap.name
                WHEN N'@database_name' THEN 'the name of the database you want to look at query store in'
                WHEN N'@start_date' THEN 'the begin date of your search; no offset (or +00:00) means server local time, any other offset is used as given; converted to UTC internally'
                WHEN N'@end_date' THEN 'the end date of your search; no offset (or +00:00) means server local time, any other offset is used as given; converted to UTC internally'
                WHEN N'@include_plan_ids' THEN 'a list of plan ids to search for'
                WHEN N'@include_query_ids' THEN 'a list of query ids to search for'
                WHEN N'@include_query_hashes' THEN 'a list of query hashes to search for'
                WHEN N'@include_plan_hashes' THEN 'a list of query plan hashes to search for'
                WHEN N'@include_sql_handles' THEN 'a list of sql handles to search for: a statement_sql_handle, or the sql_handle of a batch or module, as in sys.dm_exec_query_stats. Query Store keeps only the batch handle of the last compile of a query, so an older one matches nothing'
                WHEN N'@ignore_plan_ids' THEN 'a list of plan ids to ignore'
                WHEN N'@ignore_query_ids' THEN 'a list of query ids to ignore'
                WHEN N'@ignore_query_hashes' THEN 'a list of query hashes to ignore'
                WHEN N'@ignore_plan_hashes' THEN 'a list of query plan hashes to ignore'
                WHEN N'@ignore_sql_handles' THEN 'a list of sql handles to ignore: a statement_sql_handle, or the sql_handle of a batch or module, as in sys.dm_exec_query_stats. Query Store keeps only the batch handle of the last compile of a query, so an older one matches nothing'
                WHEN N'@procedure_schema' THEN 'the schema of the procedure you''re searching for'
                WHEN N'@procedure_name' THEN 'the name of the programmable object you''re searching for'
                WHEN N'@query_text_search' THEN 'query text to search for; matched with LIKE, so % is always a wildcard, and _ [ ] are wildcards unless you set @escape_brackets = 1'
                WHEN N'@query_text_search_not' THEN 'query text to exclude; matched with LIKE, so % is always a wildcard, and _ [ ] are wildcards unless you set @escape_brackets = 1'
                WHEN N'@escape_brackets' THEN 'set this bit to 1 to treat [, ], and _ as literals (not LIKE wildcards) in @query_text_search and @query_text_search_not'
                WHEN N'@escape_character' THEN 'the escape character for @escape_brackets, defaults to the SQL standard backslash'
                WHEN N'@top' THEN 'the number of plans you want to pull back, most recently executed first'
                WHEN N'@include_maintenance' THEN 'set this bit to 1 to keep index and statistics maintenance plans (index builds, statistics updates, StatMan, DBCC) in the result set'
                WHEN N'@query_plan_xml' THEN 'a single query plan XML to process directly, bypassing Query Store'
                WHEN N'@help' THEN 'how you got here'
                WHEN N'@debug' THEN 'prints dynamic sql, statement length, parameter and variable values'
                WHEN N'@version' THEN 'OUTPUT; for support'
                WHEN N'@version_date' THEN 'OUTPUT; for support'
                ELSE 'not documented'
            END,
        valid_inputs =
            CASE
                ap.name
                WHEN N'@database_name' THEN 'a database name with query store enabled'
                WHEN N'@start_date' THEN 'January 1, 1753, through December 31, 9999'
                WHEN N'@end_date' THEN 'January 1, 1753, through December 31, 9999'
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
                WHEN N'@procedure_schema' THEN 'a valid schema in your database'
                WHEN N'@procedure_name' THEN 'a valid programmable object in your database'
                WHEN N'@query_text_search' THEN 'a string; leading and trailing wildcards will be added if missing'
                WHEN N'@query_text_search_not' THEN 'a string; leading and trailing wildcards will be added if missing'
                WHEN N'@escape_brackets' THEN '0 or 1'
                WHEN N'@escape_character' THEN 'some escape character, SQL standard is backslash'
                WHEN N'@top' THEN 'a positive integer between 1 and 9,223,372,036,854,775,807'
                WHEN N'@include_maintenance' THEN '0 or 1'
                WHEN N'@query_plan_xml' THEN 'a valid ShowPlanXML document; when supplied, all Query Store filters are ignored'
                WHEN N'@help' THEN '0 or 1'
                WHEN N'@debug' THEN '0 or 1'
                WHEN N'@version' THEN 'none; OUTPUT'
                WHEN N'@version_date' THEN 'none; OUTPUT'
                ELSE 'not documented'
            END,
        defaults =
            CASE
                ap.name
                WHEN N'@database_name' THEN 'NULL; current database name if NULL'
                WHEN N'@start_date' THEN 'the last seven days, or the seven days before @end_date if you set only @end_date'
                WHEN N'@end_date' THEN 'NULL'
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
                WHEN N'@procedure_schema' THEN 'NULL; dbo if NULL and procedure name is not NULL'
                WHEN N'@procedure_name' THEN 'NULL'
                WHEN N'@query_text_search' THEN 'NULL'
                WHEN N'@query_text_search_not' THEN 'NULL'
                WHEN N'@escape_brackets' THEN '0'
                WHEN N'@escape_character' THEN '\'
                WHEN N'@top' THEN '10, or every matching plan when an @include_ list or @procedure_name is given'
                WHEN N'@include_maintenance' THEN '0'
                WHEN N'@query_plan_xml' THEN 'NULL'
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
    WHERE o.name = N'sp_QueryReproBuilder'
    ORDER BY
        ap.parameter_id
    OPTION(RECOMPILE);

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
    @sql nvarchar(MAX) = N'',
    @database_id integer,
    @database_name_quoted nvarchar(258) =
        QUOTENAME(@database_name),
    @text_search_column nvarchar(200),
    @text_search_open nvarchar(10),
    @text_search_close nvarchar(100),
    @query_store_exists bit = 'true',
    @procedure_name_quoted nvarchar(1024),
    @procedure_exists bit = 0,
    @isolation_level nvarchar(100) =
        N'SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;' +
        NCHAR(10),
    @nc10 nchar(1) = NCHAR(10),
    @start_date_original datetimeoffset(7),
    @end_date_original datetimeoffset(7),
    @utc_minutes_difference bigint,
    @server_time_zone sysname = NULL,
    @product_version integer,
    @azure bit = 0,
    @sql_2017 bit = 0,
    @sql_2022_views bit = 0,
    @procedure_variants_single nvarchar(max) = N'',
    @procedure_variants_wildcard nvarchar(max) = N'',
    @new bit = 0,
    @current_table nvarchar(100),
    @include_plans_seeded bit = 0,
    @match nvarchar(max) = N'',
    @psp_message nvarchar(max) = N'',
    @psp_line nvarchar(max) = N'',
    @list_parameter sysname = NULL,
    @list_item nvarchar(4000) = NULL,
    @list_is_binary bit = 0;

/*
Attempt at overloading procedure name so it can accept a schema.procedure or
db.schema.procedure pasted from the results of sp_QuickieStore or another run of
this procedure.
PARSENAME copes with bracketed ([dbo].[proc]) and unbracketed (dbo.proc) forms
alike; the old LIKE '[[]%].[[]%]' pattern only matched the fully bracketed
two-part form, so an unbracketed dbo.proc fell through and was later QUOTENAME'd
whole into a single mangled [dbo.proc] identifier that could never resolve.
This runs before the @database_name default below so a three-part paste can
supply its own database, matching sp_QuickieStore.
The blank string cleanup for these two parameters happens here rather than with
the rest of the parameters further down, because the parsing keys off
@procedure_schema being NULL.
*/
SELECT
    @procedure_schema =
        NULLIF(@procedure_schema, ''),
    @procedure_name =
        NULLIF(@procedure_name, '');

/*A plan passed in @query_plan_xml is the whole input: the filters do not apply*/
IF @query_plan_xml IS NOT NULL
BEGIN
    SELECT
        @procedure_schema = NULL,
        @procedure_name = NULL,
        @top = NULL;
END;

IF  @procedure_name IS NOT NULL
AND @procedure_schema IS NULL
AND PARSENAME(@procedure_name, 2) IS NOT NULL
BEGIN
    /*
    A three-part db.schema.proc paste: adopt its database when the caller didn't
    pass @database_name, rather than dropping it (which looked the procedure up
    in the wrong database) or refusing to split it (a false 'not found').
    An explicitly passed @database_name always wins.
    */
    IF  PARSENAME(@procedure_name, 3) IS NOT NULL
    AND @database_name IS NULL
    BEGIN
        SELECT
            @database_name = PARSENAME(@procedure_name, 3);
    END;

    SELECT
        @procedure_schema = PARSENAME(@procedure_name, 2),
        @procedure_name   = PARSENAME(@procedure_name, 1);
END;

/*
The database in a db..proc name, or in a three-part name given with
@procedure_schema. The name itself is read where it is looked up.
*/
IF  @database_name IS NULL
AND DB_ID(PARSENAME(@procedure_name, 3)) IS NOT NULL
AND
    (
        PARSENAME(@procedure_name, 2) IS NULL
     OR PARSENAME(@procedure_name, 2) = PARSENAME(@procedure_schema, 1)
    )
BEGIN
    SELECT
        @database_name = PARSENAME(@procedure_name, 3);
END;

/*
With @query_plan_xml and no @database_name, the database is the one the
objects in the plan are in, when there is exactly one, it can be used here,
and the statement names one of its tables or the current database is a system
database. Otherwise it is the current database: a synonym, view or function of
it can read a table of another one. Azure SQL Database cannot USE another
database, so there it is only reported.
*/
DECLARE
    @xml_database sysname,
    @xml_database_count integer,
    @xml_database_reason nvarchar(400),
    @xml_database_note nvarchar(1000),
    @xml_database_text nvarchar(max),
    @xml_database_named bit = 0,
    @xml_current_is_system bit = 0;

IF  @query_plan_xml IS NOT NULL
AND @database_name IS NULL
BEGIN
    SELECT
        @xml_database_count = COUNT_BIG(DISTINCT d.database_name),
        @xml_database = MIN(d.database_name)
    FROM
    (
        SELECT
            database_name =
                PARSENAME(o.n.value(N'@Database', N'nvarchar(258)'), 1)
        FROM @query_plan_xml.nodes
        (
            N'declare default element namespace "http://schemas.microsoft.com/sqlserver/2004/07/showplan";
              //Object[@Database]'
        ) AS o (n)
    ) AS d
    WHERE LOWER(d.database_name) NOT IN (N'master', N'model', N'msdb', N'tempdb', N'mssqlsystemresource')
    OPTION(RECOMPILE, MAXDOP 1);

    IF CONVERT(sysname, SERVERPROPERTY('EDITION')) = N'SQL Azure'
    BEGIN
        SELECT
            @xml_database_reason =
                CASE
                    WHEN @xml_database_count = 1
                    AND  @xml_database = DB_NAME()
                    THEN NULL
                    WHEN @xml_database_count = 1
                    THEN N'the plan is from database ' + REPLACE(@xml_database, N'*/', N'* /') +
                         N' and the current database is ' + REPLACE(DB_NAME(), N'*/', N'* /')
                    WHEN @xml_database_count = 0
                    THEN N'the plan names no user database'
                    ELSE N'the plan names more than one database'
                END;
    END;
    ELSE IF @xml_database_count = 1
    AND     HAS_DBACCESS(@xml_database) = 1
    BEGIN
        IF LOWER(DB_NAME()) IN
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
        BEGIN
            SELECT
                @xml_current_is_system = 1;
        END;

        IF  @xml_database <> DB_NAME()
        AND @xml_current_is_system = 0
        BEGIN
            /*The statement of the repro, padded so a name at either end is a word*/
            SELECT
                @xml_database_text =
                    N' ' +
                    UPPER
                    (
                        ISNULL
                        (
                            @query_plan_xml.value
                            (
                                N'declare default element namespace "http://schemas.microsoft.com/sqlserver/2004/07/showplan";
                                  (//StmtSimple[QueryPlan]/@StatementText)[1]',
                                N'nvarchar(max)'
                            ),
                            @query_plan_xml.value
                            (
                                N'declare default element namespace "http://schemas.microsoft.com/sqlserver/2004/07/showplan";
                                  (//StmtSimple/@StatementText)[1]',
                                N'nvarchar(max)'
                            )
                        )
                    ) +
                    N' ';

            /*A table of the plan as a whole word; brackets around it are not part of a word*/
            SELECT
                @xml_database_named = 1
            WHERE EXISTS
                  (
                      SELECT
                          1/0
                      FROM
                      (
                          SELECT DISTINCT
                              table_name =
                                  UPPER(PARSENAME(o.n.value(N'@Table', N'nvarchar(258)'), 1))
                          FROM @query_plan_xml.nodes
                          (
                              N'declare default element namespace "http://schemas.microsoft.com/sqlserver/2004/07/showplan";
                                //Object[@Database][@Table]'
                          ) AS o (n)
                          WHERE PARSENAME(o.n.value(N'@Database', N'nvarchar(258)'), 1) = @xml_database
                      ) AS t
                      WHERE @xml_database_text COLLATE Latin1_General_100_BIN2 LIKE
                            N'%[^A-Z0-9_@$#]' +
                            REPLACE(REPLACE(REPLACE(t.table_name, N'[', N'[[]'), N'%', N'[%]'), N'_', N'[_]') +
                            N'[^A-Z0-9_@$#]%'
                  )
            OPTION(RECOMPILE, MAXDOP 1);
        END;

        SELECT
            @database_name =
                CASE
                    WHEN @xml_current_is_system = 1
                    OR   @xml_database_named = 1
                    THEN @xml_database
                    ELSE DB_NAME()
                END;

        IF @xml_database <> DB_NAME()
        BEGIN
            SELECT
                @xml_database_note =
                    N'The plan is from database ' + REPLACE(@xml_database, N'*/', N'* /') +
                    N' and the current database is ' + REPLACE(DB_NAME(), N'*/', N'* /') +
                    CASE
                        WHEN @xml_current_is_system = 1
                        THEN N'. The script uses ' + REPLACE(@xml_database, N'*/', N'* /') +
                             N', because the current database is a system database. Change the USE line if the statement is run in another database.'
                        WHEN @xml_database_named = 1
                        THEN N'. The script uses ' + REPLACE(@xml_database, N'*/', N'* /') +
                             N', because the statement names a table of the plan. Change the USE line to ' + REPLACE(DB_NAME(), N'*/', N'* /') +
                             N' if that name is an object there.'
                        ELSE N'. The script uses ' + REPLACE(DB_NAME(), N'*/', N'* /') +
                             N', because the statement names no table of the plan, as with a synonym, view or function. Change the USE line to ' +
                             REPLACE(@xml_database, N'*/', N'* /') + N' if the objects that the statement names are there.'
                    END;
        END;
    END;
    ELSE
    BEGIN
        SELECT
            @xml_database_reason =
                CASE
                    WHEN @xml_database_count = 0
                    THEN N'the plan names no user database'
                    WHEN @xml_database_count = 1
                    AND  DB_ID(@xml_database) IS NULL
                    THEN N'the database the plan names, ' + REPLACE(@xml_database, N'*/', N'* /') + N', is not on this server'
                    WHEN @xml_database_count = 1
                    THEN N'the database the plan names, ' + REPLACE(@xml_database, N'*/', N'* /') +
                         N', can''t be used here (it is offline or restoring, or this login has no access to it)'
                    ELSE N'the plan names more than one database'
                END;
    END;
END;

/*Fix NULL @database_name*/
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
  )
BEGIN
    SELECT
        @database_name =
            DB_NAME();
END;


/*Initialize database variables*/
SELECT
    @database_id =
        DB_ID(@database_name),
    @database_name_quoted =
        QUOTENAME(@database_name);

/*Check the database (skipped when @query_plan_xml is supplied)*/
DECLARE
    @database_state nvarchar(60),
    @current_database sysname =
        DB_NAME();

IF @query_plan_xml IS NULL
BEGIN
    IF @database_name IS NULL
    BEGIN
        RAISERROR('Pass @database_name: the current database, %s, is a system or utility database that is not searched by default', 10, 1, @current_database) WITH NOWAIT;
        RETURN;
    END;

    IF @database_id IS NULL
    BEGIN
        RAISERROR('Database %s does not exist', 10, 1, @database_name) WITH NOWAIT;
        RETURN;
    END;

    /*A database closed by AUTO_CLOSE is ONLINE here, and the next read opens it*/
    SELECT
        @database_state = d.state_desc
    FROM sys.databases AS d
    WHERE d.database_id = @database_id
    OPTION(RECOMPILE);

    IF @database_state <> N'ONLINE'
    BEGIN
        RAISERROR('Database %s is not online, its state is %s', 10, 1, @database_name, @database_state) WITH NOWAIT;
        RETURN;
    END;

    IF HAS_DBACCESS(@database_name) = 0
    BEGIN
        RAISERROR('This login can''t open database %s: it has no access to it, or the database is in single user mode or not readable', 10, 1, @database_name) WITH NOWAIT;
        RETURN;
    END;
END;

/*Check for Azure and get SQL Server version*/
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
    @product_version =
        CONVERT
        (
            integer,
            SUBSTRING
            (
                CONVERT
                (
                    varchar(128),
                    SERVERPROPERTY('ProductVersion')
                ),
                1,
                CHARINDEX
                (
                    '.',
                    CONVERT
                    (
                        varchar(128),
                        SERVERPROPERTY('ProductVersion')
                    )
                ) - 1
            )
        );

/*Check for SQL Server 2017+ features (wait stats)*/
IF
(
    @product_version >= 14
 OR @azure = 1
)
BEGIN
    SELECT
        @sql_2017 = 1;
END;

/*Check for SQL Server 2019+ features*/
IF
(
    @product_version >= 15
 OR @azure = 1
)
BEGIN
    SELECT
        @new = 1;
END;

/*
See if our cool new 2022 views exist.
May have to tweak this if views aren't present in some cloudy situations.
*/
SELECT
    @sql_2022_views =
        CASE
            WHEN COUNT_BIG(*) = 5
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
OPTION(RECOMPILE);

/*Check database state (skipped when @query_plan_xml is supplied)*/
IF @query_plan_xml IS NULL
BEGIN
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
    OPTION(RECOMPILE/*sp_QueryReproBuilder own statement*/);
    ';

    EXECUTE sys.sp_executesql
        @sql,
      N'@query_store_exists bit OUTPUT',
        @query_store_exists OUTPUT;

    IF @query_store_exists = 0
    BEGIN
        RAISERROR('Query Store doesn''t seem to be enabled for database: %s', 10, 1, @database_name) WITH NOWAIT;
        RETURN;
    END;
END;

/*
With only @end_date given, search the seven days before it, the same
length as the default window, as in sp_QuickieStore. Leaving @start_date
at its default put it after an older @end_date, and the window was then
quietly moved to seven days after the default start. @start_date keeps
the offset of @end_date, so both are read the same way in the UTC
conversion below. In the first days of the datetimeoffset range there are
not seven days to take away, so none are (Msg 517).
*/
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
                CASE WHEN @end_date >= '00010109' THEN -7 ELSE 0 END,
                @end_date
            );
END;

/*
Initialize date variables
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
        ),
    @utc_minutes_difference =
        DATEDIFF
        (
            MINUTE,
            SYSDATETIME(),
            SYSUTCDATETIME()
        );

/*
Get the server's time zone name, so a local date is converted with the
UTC offset in effect on that date, not today's offset. Without it, a
July date read in winter was off by the daylight saving hour, and a
window across a daylight saving change had the wrong length (#1003).

CURRENT_TIMEZONE_ID() exists only on SQL Server 2022 and later and in
Azure, so it is called in dynamic SQL: in static code the procedure would
not compile on older versions. Older versions read the name from the
registry. When there is no name, @server_time_zone stays NULL and local
dates use the current UTC difference.
*/
IF
(
    @product_version >= 16
 OR @azure = 1
)
BEGIN
    EXECUTE sys.sp_executesql
        N'
        SELECT
            @server_time_zone =
                CURRENT_TIMEZONE_ID()
        OPTION(RECOMPILE/*sp_QueryReproBuilder own statement*/);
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
    AND   ISNULL(@no_daylight_saving, 0) = 0
    OPTION(RECOMPILE/*sp_QueryReproBuilder own statement*/);
END;

/*
Without the time zone, a date the caller gave can be an hour off. Say so once,
and only when it can matter: the date is in the past, Query Store existed, and a time zone with the server's offset now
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
                CASE
                    WHEN @start_date IS NOT NULL
                    AND  DATEPART(TZOFFSET, @start_date_original) = 0
                    THEN CONVERT(datetime2(7), @start_date_original)
                    ELSE NULL
                END

        UNION ALL

        SELECT
            local_date =
                CASE
                    WHEN @end_date IS NOT NULL
                    AND  DATEPART(TZOFFSET, @end_date_original) = 0
                    THEN CONVERT(datetime2(7), @end_date_original)
                    ELSE NULL
                END
    ) AS gd
    CROSS JOIN sys.time_zone_info AS tzi
    WHERE tzi.current_utc_offset = DATENAME(TZOFFSET, SYSDATETIMEOFFSET())
    AND   DATEPART
          (
              TZOFFSET,
              CASE
                  WHEN gd.local_date >= '20150101'
                  AND  gd.local_date < SYSDATETIME()
                  THEN gd.local_date
                  ELSE NULL
              END AT TIME ZONE tzi.name
          ) <> DATEPART(TZOFFSET, SYSDATETIMEOFFSET())
)
BEGIN
    RAISERROR('The time zone of the server is not known, so today''s UTC offset is used for local dates. A date on the other side of a daylight saving change can be an hour off. To avoid that, give the date with its UTC offset, like 2026-07-01 09:00 -07:00.', 10, 1) WITH NOWAIT;
END;

/*
Convert dates to UTC for filtering

A value without a time zone offset arrives as +00:00 and is taken as
local server time. With the server's time zone known, AT TIME ZONE gives
it the offset in effect on that date, then it is switched to +00:00. It
is converted to datetime2 first: AT TIME ZONE on a datetimeoffset would
treat it as a UTC time. A local time skipped by a daylight saving change
moves forward, and a repeated local time takes the offset from before the
change. Without the time zone, it is moved by the server's current UTC
difference. A value with an offset other than +00:00 is already an exact
point in time, and moving it again shifted the window by the server's UTC
difference a second time. Those are only switched to +00:00. An explicit
+00:00 cannot be told apart from no offset, so it is still taken as local
time. A time on the first or last day of the datetimeoffset range is not
moved: the UTC difference could push it out of the range.
*/
SELECT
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
            AND  DATEPART(TZOFFSET, @start_date) <> 0
            THEN SWITCHOFFSET(@start_date_original, N'+00:00')
            WHEN @start_date < '00010102'
            OR   @start_date >= '99991231'
            THEN @start_date_original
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
                    N'+00:00'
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
            AND  DATEPART(TZOFFSET, @end_date) <> 0
            THEN SWITCHOFFSET(@end_date_original, N'+00:00')
            WHEN @end_date < '00010102'
            OR   @end_date >= '99991231'
            THEN @end_date_original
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
                    N'+00:00'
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
Validate date range
*/
DECLARE
    @replaced_start_date nvarchar(19),
    @replaced_end_date nvarchar(19);

IF @start_date >= @end_date
BEGIN
    /*No days are added where seven would pass the end of the range*/
    SELECT
        @end_date =
            DATEADD
            (
                DAY,
                CASE WHEN @start_date < '99991224' THEN 7 ELSE 0 END,
                @start_date
            ),
        /*
        Same seven days as @end_date above, mirroring sp_QuickieStore:
        a different span here would record a window the queries did not
        actually use
        */
        @end_date_original =
            DATEADD
            (
                DAY,
                CASE WHEN @start_date < '99991224' THEN 7 ELSE 0 END,
                @start_date_original
            );

    /*A plan passed in @query_plan_xml is not searched for by date*/
    IF @query_plan_xml IS NULL
    BEGIN
        SELECT
            @replaced_start_date = CONVERT(nvarchar(19), @start_date, 121),
            @replaced_end_date = CONVERT(nvarchar(19), @end_date, 121);

        RAISERROR('@end_date is at or before @start_date (%s UTC). The end date used is %s UTC.', 10, 1, @replaced_start_date, @replaced_end_date) WITH NOWAIT;
    END;
END;

/*
@top limits the run to the most recently executed plans. Left NULL, it
becomes 10 as in sp_QuickieStore, unless an @include_ list or
@procedure_name names the plans or queries to build repros for: then every
matching plan comes back (see below, after the lists are cleaned up). Without a limit, a busy database
gives thousands of repros and hundreds of MB of output (14,930 repros,
797 MB, more than two minutes, on one test database).
*/
IF @top < 1
BEGIN
    RAISERROR('@top must be at least 1. Leave it NULL for 10 plans, or for every matching plan when an @include_ list or @procedure_name is given', 10, 1) WITH NOWAIT;
    RETURN;
END;

/*
NULLIF blank strings to NULL for consistent handling.
@procedure_schema and @procedure_name are cleaned up earlier, alongside the
procedure name parsing that depends on them.
*/
SELECT
    @include_plan_ids =
        NULLIF(@include_plan_ids, ''),
    @include_query_ids =
        NULLIF(@include_query_ids, ''),
    @include_query_hashes =
        NULLIF(@include_query_hashes, ''),
    @include_plan_hashes =
        NULLIF(@include_plan_hashes, ''),
    @include_sql_handles =
        NULLIF(@include_sql_handles, ''),
    @ignore_plan_ids =
        NULLIF(@ignore_plan_ids, ''),
    @ignore_query_ids =
        NULLIF(@ignore_query_ids, ''),
    @ignore_query_hashes =
        NULLIF(@ignore_query_hashes, ''),
    @ignore_plan_hashes =
        NULLIF(@ignore_plan_hashes, ''),
    @ignore_sql_handles =
        NULLIF(@ignore_sql_handles, ''),
    @query_text_search =
        NULLIF(@query_text_search, ''),
    @query_text_search_not =
        NULLIF(@query_text_search_not, ''),
    @escape_brackets =
        ISNULL(@escape_brackets, 0),
    @escape_character =
        ISNULL(@escape_character, N'\'),
    @include_maintenance =
        ISNULL(@include_maintenance, 0);

/*
Line breaks and tabs separate list items the way commas do, so a list
pasted one value per line works. The lists are split on commas only, and
an id next to a line break passed the check below and then failed to
convert to bigint with a bare Msg 8114. The empty items this leaves
between a comma and a line break are skipped, like any empty item.
*/
SELECT
    @include_plan_ids =
        REPLACE(REPLACE(REPLACE(@include_plan_ids, NCHAR(13), N','), NCHAR(10), N','), NCHAR(9), N','),
    @include_query_ids =
        REPLACE(REPLACE(REPLACE(@include_query_ids, NCHAR(13), N','), NCHAR(10), N','), NCHAR(9), N','),
    @include_query_hashes =
        REPLACE(REPLACE(REPLACE(@include_query_hashes, NCHAR(13), N','), NCHAR(10), N','), NCHAR(9), N','),
    @include_plan_hashes =
        REPLACE(REPLACE(REPLACE(@include_plan_hashes, NCHAR(13), N','), NCHAR(10), N','), NCHAR(9), N','),
    @include_sql_handles =
        REPLACE(REPLACE(REPLACE(@include_sql_handles, NCHAR(13), N','), NCHAR(10), N','), NCHAR(9), N','),
    @ignore_plan_ids =
        REPLACE(REPLACE(REPLACE(@ignore_plan_ids, NCHAR(13), N','), NCHAR(10), N','), NCHAR(9), N','),
    @ignore_query_ids =
        REPLACE(REPLACE(REPLACE(@ignore_query_ids, NCHAR(13), N','), NCHAR(10), N','), NCHAR(9), N','),
    @ignore_query_hashes =
        REPLACE(REPLACE(REPLACE(@ignore_query_hashes, NCHAR(13), N','), NCHAR(10), N','), NCHAR(9), N','),
    @ignore_plan_hashes =
        REPLACE(REPLACE(REPLACE(@ignore_plan_hashes, NCHAR(13), N','), NCHAR(10), N','), NCHAR(9), N','),
    @ignore_sql_handles =
        REPLACE(REPLACE(REPLACE(@ignore_sql_handles, NCHAR(13), N','), NCHAR(10), N','), NCHAR(9), N',');

/*
The default @top, once blank lists are NULL: 10 plans, unless an @include_
list or @procedure_name asks for specific plans or queries, which all come
back
*/
IF  @top IS NULL
AND @include_plan_ids IS NULL
AND @include_query_ids IS NULL
AND @include_query_hashes IS NULL
AND @include_plan_hashes IS NULL
AND @include_sql_handles IS NULL
AND @procedure_name IS NULL
BEGIN
    SELECT
        @top = 10;
END;

/*
Check the id, hash, and handle lists before they are used, so a typo gets a
message that names the parameter and the value instead of a bare Msg 8114
from a conversion inside dynamic SQL. Ids are whole numbers; hashes and
handles are hex that starts with 0x (CONVERT style 1 needs the 0x).
*/
IF @query_plan_xml IS NULL
BEGIN
    SELECT TOP (1)
        @list_parameter = l.parameter_name,
        @list_item =
            CASE
                WHEN l.list_value LIKE N'%[<&]%'
                THEN l.list_value
                ELSE i.item
            END,
        @list_is_binary = l.is_binary
    FROM
    (
        VALUES
            (N'@include_plan_ids', @include_plan_ids, 0),
            (N'@include_query_ids', @include_query_ids, 0),
            (N'@ignore_plan_ids', @ignore_plan_ids, 0),
            (N'@ignore_query_ids', @ignore_query_ids, 0),
            (N'@include_query_hashes', @include_query_hashes, 1),
            (N'@include_plan_hashes', @include_plan_hashes, 1),
            (N'@include_sql_handles', @include_sql_handles, 1),
            (N'@ignore_query_hashes', @ignore_query_hashes, 1),
            (N'@ignore_plan_hashes', @ignore_plan_hashes, 1),
            (N'@ignore_sql_handles', @ignore_sql_handles, 1)
    ) AS l (parameter_name, list_value, is_binary)
    CROSS APPLY
    (
        SELECT
            x =
                CASE
                    WHEN l.list_value NOT LIKE N'%[<&]%'
                    THEN CONVERT
                         (
                             xml,
                             N'<x>' +
                             REPLACE
                             (
                                 CONVERT(nvarchar(max), l.list_value),
                                 N',',
                                 N'</x><x>'
                             ) +
                             N'</x>'
                         )
                    ELSE CONVERT(xml, N'<x>?</x>')
                END
    ) AS a
    CROSS APPLY a.x.nodes(N'x') AS b (x)
    CROSS APPLY
    (
        SELECT
            item =
                LTRIM(RTRIM(ISNULL(b.x.value(N'(./text())[1]', N'nvarchar(4000)'), N'')))
    ) AS i
    WHERE l.list_value IS NOT NULL
    AND   i.item <> N''
    AND
    (
        l.list_value LIKE N'%[<&]%'
     OR
        (
            l.is_binary = 0
        AND
            (
                LEN(i.item) > 19
             OR i.item = N'-'
             OR i.item LIKE N'%[^0-9-]%'
             OR SUBSTRING(i.item, 2, 4000) LIKE N'%[^0-9]%'
            )
        )
     OR
        (
            l.is_binary = 1
        AND
            (
                i.item NOT LIKE N'0[xX]%'
             OR SUBSTRING(i.item, 3, 4000) LIKE N'%[^0-9a-fA-F]%'
             OR LEN(i.item) % 2 = 1
            )
        )
    )
    OPTION(RECOMPILE);

    IF @list_parameter IS NOT NULL
    BEGIN
        IF @list_is_binary = 0
        BEGIN
            RAISERROR('%s must be a comma separated list of whole numbers, like N''123, 456''. This is not one: %s', 10, 1, @list_parameter, @list_item) WITH NOWAIT;
        END;
        ELSE
        BEGIN
            RAISERROR('%s must be a comma separated list of hex values that start with 0x, like N''0x2D3C7F502BA2AEE9''. This is not one: %s', 10, 1, @list_parameter, @list_item) WITH NOWAIT;
        END;

        RETURN;
    END;
END;

/*Initialize procedure variables*/
IF @procedure_name IS NOT NULL
BEGIN
    DECLARE
        @schema_was_given bit =
            CASE
                WHEN @procedure_schema IS NULL
                THEN 0
                ELSE 1
            END,
        @name_schema sysname =
            PARSENAME(@procedure_name, 2),
        @name_part sysname =
            PARSENAME(@procedure_name, 1),
        @schema_part sysname,
        @name_as_given_found bit = 0,
        @view_definition bit = 1,
        @view_definition_note nvarchar(200) = N'',
        @schema_note nvarchar(200) = N'',
        @database_executesql nvarchar(300) =
            QUOTENAME(@database_name) + N'.sys.sp_executesql';

    IF @procedure_schema IS NULL
    BEGIN
        SELECT
            @procedure_schema = N'dbo';
    END;

    SELECT
        @schema_part =
            CASE
                WHEN PARSENAME(@procedure_schema, 2) IS NULL
                THEN ISNULL(PARSENAME(@procedure_schema, 1), @procedure_schema)
                ELSE @procedure_schema
            END;

    /*
    Brackets or a schema in the names: take the names as given when an object
    has them, and read them as quoted or two-part names when none does
    */
    IF  @query_plan_xml IS NULL
    AND @name_part IS NOT NULL
    AND
        (
            DATALENGTH(@name_part) <> DATALENGTH(@procedure_name)
         OR DATALENGTH(@schema_part) <> DATALENGTH(@procedure_schema)
        )
    BEGIN
        EXECUTE @database_executesql
            N'
SELECT
    @name_as_given_found = 1
FROM sys.objects AS o
JOIN sys.schemas AS s
  ON s.schema_id = o.schema_id
WHERE s.name = @procedure_schema
AND
    (
        o.name = @procedure_name
     OR
        (
            CHARINDEX(N''%'', @procedure_name) > 0
        AND o.name LIKE @procedure_name
        AND o.type IN (N''P'', N''FN'', N''TF'', N''IF'', N''TR'', N''PC'', N''FS'', N''FT'')
        )
    )
OPTION(RECOMPILE/*sp_QueryReproBuilder own statement*/);',
          N'@procedure_schema sysname,
            @procedure_name sysname,
            @name_as_given_found bit OUTPUT',
            @procedure_schema,
            @procedure_name,
            @name_as_given_found OUTPUT;

        IF @name_as_given_found = 0
        BEGIN
            IF  @schema_was_given = 1
            AND @name_schema <> @schema_part
            BEGIN
                RAISERROR('@procedure_name has the schema %s and @procedure_schema has %s: pass one of them', 10, 1, @name_schema, @schema_part) WITH NOWAIT;
                RETURN;
            END;

            SELECT
                @procedure_schema = ISNULL(@name_schema, @schema_part),
                @procedure_name = @name_part;
        END;
    END;

    /*Without VIEW DEFINITION a procedure that is there can look missing*/
    IF @query_plan_xml IS NULL
    BEGIN
        EXECUTE @database_executesql
            N'SELECT @view_definition = ISNULL(HAS_PERMS_BY_NAME(QUOTENAME(DB_NAME()), N''DATABASE'', N''VIEW DEFINITION''), 0) OPTION(RECOMPILE/*sp_QueryReproBuilder own statement*/);',
            N'@view_definition bit OUTPUT',
            @view_definition OUTPUT;

        IF @view_definition = 0
        BEGIN
            SELECT
                @view_definition_note = N'. It may also be there and this login not be allowed to see it: VIEW DEFINITION in that database fixes that';
        END;
    END;

    SELECT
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
            QUOTENAME(@procedure_name);

    /*Create temp table for procedure object IDs (needed before wildcard check)*/
    CREATE TABLE
        #procedure_object_ids
    (
        object_id bigint NOT NULL,
        INDEX object_id CLUSTERED (object_id)
    );

    /*
    Parameter Sensitive Plan variants are queries of their own with
    object_id 0, so the procedure filters also take the variants
    of the procedure's queries, found through their parent query.
    sys.query_store_query_variant exists on SQL Server 2022+ only.
    */
    IF @sql_2022_views = 1
    BEGIN
        SELECT
            @procedure_variants_single = N'
          UNION ALL
          SELECT
              qsqv.query_variant_query_id
          FROM ' + @database_name_quoted + N'.sys.query_store_query_variant AS qsqv
          JOIN ' + @database_name_quoted + N'.sys.query_store_query AS qsq_parent
            ON qsq_parent.query_id = qsqv.parent_query_id
          WHERE qsq_parent.object_id = OBJECT_ID(@procedure_name_quoted)',
            @procedure_variants_wildcard = N'
          UNION ALL
          SELECT
              qsqv.query_variant_query_id
          FROM ' + @database_name_quoted + N'.sys.query_store_query_variant AS qsqv
          JOIN ' + @database_name_quoted + N'.sys.query_store_query AS qsq_parent
            ON qsq_parent.query_id = qsqv.parent_query_id
          WHERE EXISTS
          (
              SELECT
                  1/0
              FROM #procedure_object_ids AS poi
              WHERE poi.object_id = qsq_parent.object_id
          )';
    END;

    /*Check if procedure exists in Query Store - wildcard procedure name*/
    IF CHARINDEX(N'%', @procedure_name) > 0
    BEGIN
        SELECT
            @sql = @isolation_level;

        SELECT
            @sql += N'
SELECT
    p.object_id
FROM ' + @database_name_quoted + N'.sys.objects AS p
JOIN ' + @database_name_quoted + N'.sys.schemas AS s
  ON s.schema_id = p.schema_id
WHERE s.name = @procedure_schema
AND   p.name LIKE @procedure_name
AND   p.type IN (N''P'', N''FN'', N''TF'', N''IF'', N''TR'', N''PC'', N''FS'', N''FT'')
OPTION(RECOMPILE/*sp_QueryReproBuilder own statement*/);' + @nc10;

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
            object_id
        )
        EXECUTE sys.sp_executesql
            @sql,
          N'@procedure_schema sysname,
            @procedure_name sysname',
            @procedure_schema,
            @procedure_name;

        /*Not ROWCOUNT_BIG(): its reads fail with Msg 4083 after a reconnect*/
        IF NOT EXISTS
        (
            SELECT
                1/0
            FROM #procedure_object_ids AS poi
        )
        BEGIN
            RAISERROR('No procedures matching %s were found in schema %s%s', 10, 1, @procedure_name, @procedure_schema, @view_definition_note) WITH NOWAIT;
            RETURN;
        END;

        /*Check if any of the matching procedures exist in Query Store*/
        SELECT
            @sql = @isolation_level;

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
                             WHERE qsq.object_id = p.object_id
                         )
                     )
                THEN 1
                ELSE 0
            END
) AS x
OPTION(RECOMPILE/*sp_QueryReproBuilder own statement*/);' + @nc10;

        IF @debug = 1
        BEGIN
            PRINT LEN(@sql);
            PRINT @sql;
        END;

        EXECUTE sys.sp_executesql
            @sql,
          N'@procedure_exists bit OUTPUT',
            @procedure_exists OUTPUT;

        IF @procedure_exists = 0
        BEGIN
            RAISERROR('The stored procedures matching %s do not appear to have any entries in Query Store for database %s
Check that you spelled everything correctly and you''re in the right database',
                       10, 1, @procedure_name, @database_name) WITH NOWAIT;
            RETURN;
        END;
    END;
    ELSE
    /*Check if procedure exists in Query Store - single procedure (no wildcards)*/
    BEGIN
        SELECT
            @sql = @isolation_level;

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
OPTION(RECOMPILE/*sp_QueryReproBuilder own statement*/);' + @nc10;

        IF @debug = 1
        BEGIN
            PRINT LEN(@sql);
            PRINT @sql;
        END;

        EXECUTE sys.sp_executesql
            @sql,
          N'@procedure_exists bit OUTPUT,
            @procedure_name_quoted nvarchar(1024)', /* nvarchar(1024), matching the variable's own declaration; binding it as sysname truncated the quoted 3-part name to 128 chars, so OBJECT_ID failed and a valid procedure was falsely rejected */
            @procedure_exists OUTPUT,
            @procedure_name_quoted;

        IF @procedure_exists = 0
        BEGIN
            /*The note is only for a name that OBJECT_ID does not find*/
            IF OBJECT_ID(@procedure_name_quoted) IS NOT NULL
            BEGIN
                SELECT
                    @view_definition_note = N'';
            END;

            /*A name found as given can have a dot in it, which is not a schema*/
            IF  @schema_was_given = 0
            AND
                (
                    @name_schema IS NULL
                 OR @name_as_given_found = 1
                )
            BEGIN
                SELECT
                    @schema_note =
                        NCHAR(10) +
                        N'No schema was given, so only dbo was searched. Use @procedure_schema or schema.name for another one';
            END;

            RAISERROR('The stored procedure %s in schema %s does not appear to have any entries in Query Store for database %s
Check that you spelled everything correctly and you''re in the right database%s%s',
                       10, 1, @procedure_name, @procedure_schema, @database_name, @view_definition_note, @schema_note) WITH NOWAIT;
            RETURN;
        END;
    END;
END;

/*
Create temp tables for filter parameters
*/
CREATE TABLE
    #include_plan_ids
(
    plan_id bigint NOT NULL,
    INDEX plan_id CLUSTERED (plan_id)
);


CREATE TABLE
    #include_query_ids
(
    query_id bigint NOT NULL,
    INDEX query_id CLUSTERED (query_id)
);

CREATE TABLE
    #ignore_plan_ids
(
    plan_id bigint NOT NULL,
    INDEX plan_id CLUSTERED (plan_id)
);

CREATE TABLE
    #ignore_query_ids
(
    query_id bigint NOT NULL,
    INDEX query_id CLUSTERED (query_id)
);

CREATE TABLE
    #include_query_hashes
(
    query_hash binary(8) NOT NULL,
    INDEX query_hash CLUSTERED (query_hash)
);

CREATE TABLE
    #include_plan_hashes
(
    plan_hash binary(8) NOT NULL,
    INDEX plan_hash CLUSTERED (plan_hash)
);

CREATE TABLE
    #include_sql_handles
(
    sql_handle varbinary(64) NOT NULL,
    INDEX sql_handle CLUSTERED (sql_handle)
);

CREATE TABLE
    #ignore_query_hashes
(
    query_hash binary(8) NOT NULL,
    INDEX query_hash CLUSTERED (query_hash)
);

CREATE TABLE
    #ignore_plan_hashes
(
    plan_hash binary(8) NOT NULL,
    INDEX plan_hash CLUSTERED (plan_hash)
);

CREATE TABLE
    #ignore_sql_handles
(
    sql_handle varbinary(64) NOT NULL,
    INDEX sql_handle CLUSTERED (sql_handle)
);

CREATE TABLE
    #query_text_search
(
    plan_id bigint NOT NULL,
    INDEX plan_id CLUSTERED (plan_id)
);


CREATE TABLE
    #query_text_search_not
(
    plan_id bigint NOT NULL,
    INDEX plan_id CLUSTERED (plan_id)
);

/*
Index and statistics maintenance plans to leave out, as sp_QuickieStore does
*/
CREATE TABLE
    #maintenance_plans
(
    plan_id bigint NOT NULL PRIMARY KEY CLUSTERED
);

/*
Create Query Store temp tables
*/
CREATE TABLE
    #query_store_runtime_stats
(
    database_id integer NOT NULL,
    runtime_stats_id bigint NOT NULL,
    plan_id bigint NOT NULL,
    INDEX plan_id CLUSTERED (plan_id),
    runtime_stats_interval_id bigint NOT NULL,
    execution_type_desc nvarchar(60) NULL,
    first_execution_time datetimeoffset(7) NULL,
    last_execution_time datetimeoffset(7) NULL,
    count_executions bigint NULL,
    executions_per_second AS
        CASE
            /*No times: a plan passed in @query_plan_xml*/
            WHEN first_execution_time IS NOT NULL
            THEN
                ISNULL
                (
                    count_executions * 1. /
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
                    0
                )
        END,
    avg_duration_ms float NULL,
    last_duration_ms float NULL,
    min_duration_ms float NULL,
    max_duration_ms float NULL,
    total_duration_ms AS
        (avg_duration_ms * count_executions),
    avg_cpu_time_ms float NULL,
    last_cpu_time_ms float NULL,
    min_cpu_time_ms float NULL,
    max_cpu_time_ms float NULL,
    total_cpu_time_ms AS
        (avg_cpu_time_ms * count_executions),
    avg_logical_io_reads_mb float NULL,
    last_logical_io_reads_mb float NULL,
    min_logical_io_reads_mb float NULL,
    max_logical_io_reads_mb float NULL,
    total_logical_io_reads_mb AS
        (avg_logical_io_reads_mb * count_executions),
    avg_logical_io_writes_mb float NULL,
    last_logical_io_writes_mb float NULL,
    min_logical_io_writes_mb float NULL,
    max_logical_io_writes_mb float NULL,
    total_logical_io_writes_mb AS
        (avg_logical_io_writes_mb * count_executions),
    avg_physical_io_reads_mb float NULL,
    last_physical_io_reads_mb float NULL,
    min_physical_io_reads_mb float NULL,
    max_physical_io_reads_mb float NULL,
    total_physical_io_reads_mb AS
        (avg_physical_io_reads_mb * count_executions),
    avg_clr_time_ms float NULL,
    last_clr_time_ms float NULL,
    min_clr_time_ms float NULL,
    max_clr_time_ms float NULL,
    total_clr_time_ms AS
        (avg_clr_time_ms * count_executions),
    last_dop bigint NULL,
    min_dop bigint NULL,
    max_dop bigint NULL,
    avg_query_max_used_memory_mb float NULL,
    last_query_max_used_memory_mb float NULL,
    min_query_max_used_memory_mb float NULL,
    max_query_max_used_memory_mb float NULL,
    total_query_max_used_memory_mb AS
        (avg_query_max_used_memory_mb * count_executions),
    avg_rowcount float NULL,
    last_rowcount bigint NULL,
    min_rowcount bigint NULL,
    max_rowcount bigint NULL,
    total_rowcount AS
        (avg_rowcount * count_executions),
    avg_num_physical_io_reads float NULL,
    last_num_physical_io_reads float NULL,
    min_num_physical_io_reads float NULL,
    max_num_physical_io_reads float NULL,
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
    context_settings nvarchar(256) NULL
);

CREATE TABLE
    #query_store_wait_stats
(
    database_id integer NOT NULL,
    plan_id bigint NOT NULL,
    INDEX plan_id CLUSTERED (plan_id),
    wait_category_desc nvarchar(60) NOT NULL,
    total_query_wait_time_ms bigint NOT NULL,
    avg_query_wait_time_ms float NULL,
    last_query_wait_time_ms bigint NOT NULL,
    min_query_wait_time_ms bigint NOT NULL,
    max_query_wait_time_ms bigint NOT NULL
);

CREATE TABLE
    #query_store_plan_feedback
(
    database_id integer NOT NULL,
    plan_feedback_id bigint NOT NULL,
    plan_id bigint NULL,
    INDEX plan_id CLUSTERED (plan_id),
    feature_desc nvarchar(120) NULL,
    feedback_data nvarchar(max) NULL,
    state_desc nvarchar(120) NULL,
    create_time datetimeoffset(7) NOT NULL,
    last_updated_time datetimeoffset(7) NULL
);

CREATE TABLE
    #query_store_query_hints
(
    database_id integer NOT NULL,
    query_hint_id bigint NOT NULL,
    query_id bigint NOT NULL,
    INDEX query_id CLUSTERED (query_id),
    query_hint_text nvarchar(max) NULL,
    last_query_hint_failure_reason_desc nvarchar(256) NULL,
    query_hint_failure_count bigint NOT NULL,
    source_desc nvarchar(256) NULL
);

CREATE TABLE
    #query_store_query_variant
(
    database_id integer NOT NULL,
    query_variant_query_id bigint NOT NULL,
    INDEX query_variant_query_id CLUSTERED (query_variant_query_id),
    parent_query_id bigint NOT NULL,
    dispatcher_plan_id bigint NOT NULL
);

CREATE TABLE
    #query_context_settings
(
    database_id integer NOT NULL,
    context_settings_id bigint NOT NULL,
    INDEX context_settings_id CLUSTERED (context_settings_id),
    set_options varbinary(8) NULL,
    language_id smallint NULL,
    date_format smallint NULL,
    date_first tinyint NULL,
    status varbinary(2) NULL,
    required_cursor_options integer NOT NULL,
    acceptable_cursor_options integer NOT NULL,
    merge_action_type smallint NOT NULL,
    default_schema_id integer NOT NULL,
    is_replication_specific bit NOT NULL,
    is_contained varbinary(1) NULL
);

CREATE TABLE
    #query_store_query
(
    database_id integer NOT NULL,
    query_id bigint NOT NULL,
    INDEX query_id CLUSTERED (query_id),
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
                AND  HAS_PERMS_BY_NAME(QUOTENAME(DB_NAME(database_id)), N'DATABASE', N'VIEW DEFINITION') = 1
                THEN N'Unknown object_id: ' +
                     RTRIM(object_id)
                WHEN object_id > 0
                THEN N'object_id ' +
                     RTRIM(object_id) +
                     N': this login can''t see its name (needs VIEW DEFINITION)'
                ELSE N'Adhoc'
            END
        ),
    query_hash binary(8) NOT NULL,
    initial_compile_start_time datetimeoffset(7) NOT NULL,
    last_compile_start_time datetimeoffset(7) NULL,
    last_execution_time datetimeoffset(7) NULL
);

CREATE TABLE
    #query_store_query_text
(
    database_id integer NOT NULL,
    query_text_id bigint NOT NULL,
    INDEX query_text_id CLUSTERED (query_text_id),
    query_sql_text nvarchar(max) NULL,
    query_sql_text_clickable xml NULL,
    statement_sql_handle varbinary(64) NULL,
    is_part_of_encrypted_module bit NOT NULL,
    has_restricted_text bit NOT NULL,
    has_control_characters bit NOT NULL DEFAULT 0,
    has_end_mark bit NOT NULL DEFAULT 0
);

/*
Query text upper-cased with its white space collapsed, for the temp table and
table variable checks. It is a table of its own, filled once, with a binary
collation. As a computed column of #query_store_query_text it was computed
again for every LIKE that read it, eight times per text in each check, and
a plain column there was stored off-row and searched under the column
collation.
*/
CREATE TABLE
    #query_text_normalized
(
    query_text_id bigint NOT NULL,
    query_sql_text_normalized nvarchar(max) COLLATE Latin1_General_100_BIN2 NULL,
    INDEX query_text_id CLUSTERED (query_text_id)
);

/*
Where the last PLAN PER VALUE( hint starts in the text of a parameter
sensitive plan variant query, and the text without that hint; only those
texts have a row
*/
CREATE TABLE
    #psp_hint_starts
(
    query_text_id bigint NOT NULL,
    hint_start bigint NOT NULL,
    query_sql_text nvarchar(max) NULL,
    INDEX query_text_id CLUSTERED (query_text_id)
);

/*
For each query text that starts with a (@...) declaration list: where the
list ends, found once by parenthesis depth, and where the statement starts.
In @query_plan_xml mode a text whose leading BEGIN is left out of the repro
has a row too. declaration_end is NULL when there is no list, or when its
end cannot be found.
*/
CREATE TABLE
    #repro_text_starts
(
    query_text_id bigint NOT NULL,
    declaration_end bigint NULL,
    text_start bigint NULL,
    declaration_failed bit NOT NULL DEFAULT 0,
    INDEX query_text_id CLUSTERED (query_text_id)
);

/*
The query texts that start like a declaration list, to read the plain lists
together. next_close is the ")" being looked at, previous_close the one
before it. list_xml is set only for a plain list, one item per parameter
*/
CREATE TABLE
    #plain_lists
(
    query_text_id bigint NOT NULL,
    query_sql_text nvarchar(max) NOT NULL,
    previous_close bigint NOT NULL,
    next_close bigint NOT NULL,
    list_xml xml NULL,
    INDEX query_text_id CLUSTERED (query_text_id)
);

/*
The parameters of each declaration list
*/
CREATE TABLE
    #declared_parameters
(
    query_text_id bigint NOT NULL,
    parameter_name sysname NULL,
    parameter_data_type sysname NULL,
    list_item nvarchar(4000) NULL, /*the parameter as written, plain lists only*/
    INDEX query_text_id CLUSTERED (query_text_id)
);

CREATE TABLE
    #query_store_plan
(
    database_id integer NOT NULL,
    plan_id bigint NOT NULL,
    query_id bigint NOT NULL,
    all_plan_ids varchar(max),
    plan_group_id bigint NULL,
    engine_version nvarchar(32) NULL,
    compatibility_level smallint NULL,
    query_plan_hash binary(8) NOT NULL,
    query_plan nvarchar(max) NULL,
    is_online_index_plan bit NOT NULL,
    is_trivial_plan bit NOT NULL,
    is_parallel_plan bit NOT NULL,
    is_forced_plan bit NOT NULL,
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
    /*What the warnings need to know about the plan, read from it once*/
    has_operators bit NOT NULL DEFAULT 0,
    has_temp_table bit NOT NULL DEFAULT 0,
    has_table_variable bit NOT NULL DEFAULT 0,
    has_trigger_table bit NOT NULL DEFAULT 0,
    INDEX plan_id_query_id CLUSTERED (plan_id, query_id)
);

/*
Every plan of the queries in #query_store_plan, to build all_plan_ids
*/
CREATE TABLE
    #all_plan_ids
(
    query_id bigint NOT NULL,
    plan_id bigint NOT NULL,
    INDEX query_id_plan_id UNIQUE CLUSTERED (query_id, plan_id)
);

/*
Each plan converted to xml once, by the too-large check. The embedded
constants and the final SELECT read it here instead of converting again.
NULL when the plan text can't be converted.
*/
CREATE TABLE
    #query_plan_xml
(
    plan_id bigint NOT NULL,
    query_plan_xml xml NULL,
    INDEX plan_id CLUSTERED (plan_id)
);

/*
#query_parameters and #reproduction_warnings are keyed in the order the
repro builder lists them (by parameter name, and by warning type), so its
FOR XML subqueries read each plan's rows in order. Keyed on plan_id only,
each subquery sorted its rows for every plan, carrying the nvarchar(max)
values and messages through the sort.
*/
CREATE TABLE
    #query_parameters
(
    plan_id bigint NOT NULL,
    parameter_name sysname NULL,
    INDEX plan_id_parameter_name CLUSTERED (plan_id, parameter_name),
    parameter_data_type nvarchar(300) NULL, /*a schema and a type name, both quoted, are longer than sysname*/
    parameter_compiled_value nvarchar(max) NULL
);

/*
Each plan's parameter values in the order the parameter_values column lists
them, numbered once, so the final SELECT reads them in order instead of
sorting every plan's nvarchar(max) values
*/
CREATE TABLE
    #parameter_values
(
    plan_id bigint NOT NULL,
    value_order bigint NOT NULL,
    parameter_compiled_value nvarchar(max) NULL,
    PRIMARY KEY CLUSTERED (plan_id, value_order)
);

CREATE TABLE
    #reproduction_warnings
(
    plan_id bigint NOT NULL,
    warning_type nvarchar(50) NULL,
    INDEX plan_id_warning_type CLUSTERED (plan_id, warning_type),
    warning_message nvarchar(max) NULL
);

CREATE TABLE
    #repro_queries
(
    plan_id bigint NOT NULL,
    query_id bigint NOT NULL,
    executable_query nvarchar(MAX) NULL,
    INDEX plan_id_query_id CLUSTERED (plan_id, query_id)
);

CREATE TABLE
    #embedded_constants
(
    plan_id bigint NOT NULL,
    INDEX plan_id CLUSTERED (plan_id),
    constant_value nvarchar(max) NULL
);

/*
Landing table for the raw parameter attributes shredded straight out of each
plan's ParameterList. Reading them once here, then cleaning the values in a
second pass over these plain-string columns, avoids re-parsing the plan XML
several times per parameter (see the note at the parameter-extraction step).
*/
CREATE TABLE
    #parameter_shred
(
    plan_id bigint NOT NULL,
    param_column sysname NULL,
    param_data_type sysname NULL,
    param_compiled_value nvarchar(max) NULL,
    param_runtime_value nvarchar(max) NULL
);

/*
Where each plan's last and first ParameterList start and end in the plan text,
and where the plan of its first statement ends
*/
CREATE TABLE
    #parameter_list_positions
(
    plan_id bigint NOT NULL,
    last_start bigint NULL,
    first_start bigint NULL,
    last_end bigint NULL,
    first_end bigint NULL,
    plan_end bigint NULL,
    INDEX plan_id CLUSTERED (plan_id)
);

/*
Each plan's last and first ParameterList as xml, so the parameter
extraction searches the plan text and converts each list only once.
*/
CREATE TABLE
    #parameter_lists
(
    plan_id bigint NOT NULL,
    last_parameter_list xml NULL,
    first_parameter_list xml NULL,
    INDEX plan_id CLUSTERED (plan_id)
);

/*
If @query_plan_xml was supplied, seed the repro pipeline with one synthetic
plan so the parser, warnings, and repro-builder can all run without Query
Store. Synthetic ids are -1 so they can't collide with real Query Store ids.
The Query Store population region below is gated on @query_plan_xml IS NULL
and is skipped entirely in this mode.
*/
IF @query_plan_xml IS NOT NULL
BEGIN
    DECLARE
        @synthetic_plan_id bigint = -1,
        @synthetic_query_id bigint = -1,
        @synthetic_query_text_id bigint = -1,
        @synthetic_context_settings_id bigint = -1,
        @synthetic_database_id integer = ISNULL(@database_id, -1),
        @synthetic_now datetimeoffset(7) = SYSDATETIMEOFFSET(),
        @synthetic_query_text nvarchar(max),
        @synthetic_statement_count integer,
        @synthetic_header_text nvarchar(100),
        @synthetic_context_settings nvarchar(256);

    /*NULL unless the plan is an actual plan and holds the number*/
    DECLARE
        @synthetic_executions bigint,
        @synthetic_elapsed_ms bigint,
        @synthetic_cpu_ms bigint,
        @synthetic_dop bigint,
        @synthetic_memory_mb float,
        @synthetic_rows bigint;

    SELECT
        @synthetic_executions = 1,
        @synthetic_elapsed_ms = q.n.value(N'(*:QueryTimeStats/@ElapsedTime)[1]', N'bigint'),
        @synthetic_cpu_ms = q.n.value(N'(*:QueryTimeStats/@CpuTime)[1]', N'bigint'),
        /*A serial plan can say 0; Query Store says 1*/
        @synthetic_dop =
            ISNULL(NULLIF(q.n.value(N'@DegreeOfParallelism', N'bigint'), 0), 1),
        @synthetic_memory_mb = q.n.value(N'(*:MemoryGrantInfo/@MaxUsedMemory)[1]', N'float') / 1024.,
        /*The rows of the top operator, over its threads*/
        @synthetic_rows =
            CASE
                WHEN q.n.exist(N'*:RelOp/*:RunTimeInformation/*:RunTimeCountersPerThread') = 1
                THEN q.n.value(N'sum(*:RelOp/*:RunTimeInformation/*:RunTimeCountersPerThread/@ActualRows)', N'float')
            END
    FROM @query_plan_xml.nodes
    (
        N'declare default element namespace "http://schemas.microsoft.com/sqlserver/2004/07/showplan";
          (//StmtSimple[QueryPlan])[1]/QueryPlan'
    ) AS q (n)
    WHERE q.n.exist(N'*:QueryTimeStats') = 1
    OR    q.n.exist(N'.//*:RunTimeInformation') = 1
    OPTION(RECOMPILE, MAXDOP 1);

    /*
    Extract the statement text from the plan XML. A cached plan of a
    procedure starts with statements that have no query plan: the
    CREATE PROCEDURE header, SET NOCOUNT ON, and so on. The repro needs the
    first statement that has a plan, the one the parameters belong to. Only
    a document with no statement that has a plan falls back to the first
    statement.
    */
    SELECT
        @synthetic_query_text =
            ISNULL
            (
                @query_plan_xml.value
                (
                    N'declare default element namespace "http://schemas.microsoft.com/sqlserver/2004/07/showplan";
                      (//StmtSimple[QueryPlan]/@StatementText)[1]',
                    N'nvarchar(max)'
                ),
                @query_plan_xml.value
                (
                    N'declare default element namespace "http://schemas.microsoft.com/sqlserver/2004/07/showplan";
                      (//StmtSimple/@StatementText)[1]',
                    N'nvarchar(max)'
                )
            ),
        @synthetic_statement_count =
            @query_plan_xml.value
            (
                N'declare default element namespace "http://schemas.microsoft.com/sqlserver/2004/07/showplan";
                  count(//StmtSimple[QueryPlan]) +
                  count(//StmtCond[Condition/QueryPlan]) +
                  count(//StmtCursor[CursorPlan/Operation/QueryPlan])',
                N'integer'
            );

    /*
    The SET options the plan was compiled under, in the same order and
    spelling the Query Store path writes them. Language, DATEFORMAT and
    DATEFIRST are not in a plan, so they are left out of the repro, and so
    is any option the plan does not carry.
    */
    SELECT
        @synthetic_context_settings =
            SUBSTRING
            (
                N', ANSI_PADDING ' +
                CASE o.n.value(N'@ANSI_PADDING', N'varchar(5)')
                     WHEN 'true' THEN N'ON'
                     WHEN 'false' THEN N'OFF'
                END +
                N', CONCAT_NULL_YIELDS_NULL ' +
                CASE o.n.value(N'@CONCAT_NULL_YIELDS_NULL', N'varchar(5)')
                     WHEN 'true' THEN N'ON'
                     WHEN 'false' THEN N'OFF'
                END +
                N', ANSI_WARNINGS ' +
                CASE o.n.value(N'@ANSI_WARNINGS', N'varchar(5)')
                     WHEN 'true' THEN N'ON'
                     WHEN 'false' THEN N'OFF'
                END +
                N', ANSI_NULLS ' +
                CASE o.n.value(N'@ANSI_NULLS', N'varchar(5)')
                     WHEN 'true' THEN N'ON'
                     WHEN 'false' THEN N'OFF'
                END +
                N', QUOTED_IDENTIFIER ' +
                CASE o.n.value(N'@QUOTED_IDENTIFIER', N'varchar(5)')
                     WHEN 'true' THEN N'ON'
                     WHEN 'false' THEN N'OFF'
                END +
                N', ARITHABORT ' +
                CASE o.n.value(N'@ARITHABORT', N'varchar(5)')
                     WHEN 'true' THEN N'ON'
                     WHEN 'false' THEN N'OFF'
                END +
                N', NUMERIC_ROUNDABORT ' +
                CASE o.n.value(N'@NUMERIC_ROUNDABORT', N'varchar(5)')
                     WHEN 'true' THEN N'ON'
                     WHEN 'false' THEN N'OFF'
                END,
                2,
                256
            )
    FROM @query_plan_xml.nodes
    (
        N'declare default element namespace "http://schemas.microsoft.com/sqlserver/2004/07/showplan";
          (//StmtSimple[QueryPlan])[1]/StatementSetOptions'
    ) AS o (n);

    /*
    No StmtSimple node means this isn't a ShowPlanXML document we can build a
    repro from (wrong XML entirely, or a plan shape with no simple statement,
    e.g. cursor-only). Stop here rather than silently seeding a blank query and
    handing the user an empty repro.
    */
    IF @synthetic_query_text IS NULL
    BEGIN
        RAISERROR('The supplied @query_plan_xml has no StmtSimple statement text
Pass a valid ShowPlanXML document (the output of an actual/estimated execution plan for a single statement)',
                   10, 1) WITH NOWAIT;
        RETURN;
    END;

    /*More than one statement has a plan: the repro is the first one only*/
    IF @synthetic_statement_count > 1
    BEGIN
        INSERT
            #reproduction_warnings
        WITH
            (TABLOCK)
        (
            plan_id,
            warning_type,
            warning_message
        )
        VALUES
        (
            @synthetic_plan_id,
            N'multiple statements in plan',
            N'The plan holds ' +
            RTRIM(@synthetic_statement_count) +
            N' statements that have a query plan. The repro is the first one that is not an IF or WHILE condition or a cursor, with its parameters. Pass the plan of a single statement for another.'
        );
    END;

    /*A dispatcher has no query plan, so the repro passes over it*/
    IF @query_plan_xml.exist
       (
           N'declare default element namespace "http://schemas.microsoft.com/sqlserver/2004/07/showplan";
             (//StmtSimple[QueryPlan or Dispatcher])[1][not(QueryPlan)]'
       ) = 1
    BEGIN
        INSERT
            #reproduction_warnings
        WITH
            (TABLOCK)
        (
            plan_id,
            warning_type,
            warning_message
        )
        VALUES
        (
            @synthetic_plan_id,
            N'dispatcher statement',
            N'A statement of this plan became a parameter sensitive plan dispatcher, which has no query plan of its own, so the script is not of that statement. To reproduce it, pass the plan of one of its variants.'
        );
    END;

    /*The database of the script is a guess, or is not here*/
    IF @xml_database_reason IS NOT NULL
    OR @xml_database_note IS NOT NULL
    OR (@database_name IS NOT NULL AND @database_id IS NULL)
    BEGIN
        INSERT
            #reproduction_warnings
        WITH
            (TABLOCK)
        (
            plan_id,
            warning_type,
            warning_message
        )
        VALUES
        (
            @synthetic_plan_id,
            N'database of the script',
            CASE
                WHEN @xml_database_note IS NOT NULL
                THEN @xml_database_note
                WHEN @xml_database_reason IS NULL
                THEN N'Database ' + @database_name + N' does not exist on this server. Change the USE line, or run the script in the right database.'
                ELSE N'@database_name was not given, and ' + @xml_database_reason + N'. ' +
                     CASE
                         WHEN @azure = 0
                         AND  @database_name IS NOT NULL
                         THEN N'The script uses the current database, ' + @database_name + N', which is a guess. Pass @database_name to set it.'
                         ELSE N'The script has no USE line: run it in the database the plan came from.'
                     END
            END
        );
    END;

    /*A plan holds only the first 3,999 characters of a statement*/
    IF DATALENGTH(@synthetic_query_text) / 2 >= 3999
    BEGIN
        INSERT
            #reproduction_warnings
        WITH
            (TABLOCK)
        (
            plan_id,
            warning_type,
            warning_message
        )
        VALUES
        (
            @synthetic_plan_id,
            N'cut statement text',
            N'The statement text in the plan is 3,999 characters or more, and a plan keeps no more than that, so the script can be cut off. It may fail, or run and return a wrong result. Take the full text from the source before running it.'
        );
    END;

    /*
    A header that is still attached to a statement that has a plan (a
    procedure with no statement before its first query) is not removed:
    where the header ends cannot be told safely, because of WITH EXECUTE AS
    and parameter defaults. Say so, as running the repro would try to create
    the object, not run the query.
    */
    SELECT
        @synthetic_header_text =
            LTRIM
            (
                REPLACE
                (
                    REPLACE
                    (
                        REPLACE
                        (
                            LEFT(@synthetic_query_text, 100),
                            NCHAR(13),
                            N' '
                        ),
                        NCHAR(10),
                        N' '
                    ),
                    NCHAR(9),
                    N' '
                )
            );

    /*A plan of CREATE OR ALTER starts CREATE   PROCEDURE: one space between words*/
    SELECT
        @synthetic_header_text =
            REPLACE
            (
                REPLACE
                (
                    REPLACE(@synthetic_header_text, N' ', N'<>'),
                    N'><',
                    N''
                ),
                N'<>',
                N' '
            );

    IF @synthetic_header_text COLLATE Latin1_General_100_CI_AS LIKE N'CREATE PROC%'
    OR @synthetic_header_text COLLATE Latin1_General_100_CI_AS LIKE N'CREATE FUNC%'
    OR @synthetic_header_text COLLATE Latin1_General_100_CI_AS LIKE N'CREATE TRIG%'
    OR @synthetic_header_text COLLATE Latin1_General_100_CI_AS LIKE N'ALTER PROC%'
    OR @synthetic_header_text COLLATE Latin1_General_100_CI_AS LIKE N'ALTER FUNC%'
    OR @synthetic_header_text COLLATE Latin1_General_100_CI_AS LIKE N'ALTER TRIG%'
    OR @synthetic_header_text COLLATE Latin1_General_100_CI_AS LIKE N'CREATE OR ALTER %'
    BEGIN
        INSERT
            #reproduction_warnings
        WITH
            (TABLOCK)
        (
            plan_id,
            warning_type,
            warning_message
        )
        VALUES
        (
            @synthetic_plan_id,
            N'object header in statement text',
            N'The statement text starts with the CREATE or ALTER header of a procedure, function, or trigger, so this repro would define the object, not run the query. Remove the header, up to the AS that starts the body, before running it.'
        );
    END;

    INSERT
        #query_store_plan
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
    VALUES
    (
        @synthetic_database_id,
        @synthetic_plan_id,
        @synthetic_query_id,
        CONVERT(varchar(max), @synthetic_plan_id),
        NULL,
        NULL,
        NULL,
        0x0000000000000000,
        CONVERT(nvarchar(max), @query_plan_xml),
        0,
        0,
        0,
        0,
        0,
        0,
        NULL,
        1,
        @synthetic_now,
        @synthetic_now,
        @synthetic_now,
        NULL,
        NULL,
        NULL,
        NULL,
        NULL,
        NULL
    );

    INSERT
        #query_store_query
    (
        database_id,
        query_id,
        query_text_id,
        context_settings_id,
        object_id,
        query_hash,
        initial_compile_start_time,
        last_compile_start_time,
        last_execution_time
    )
    VALUES
    (
        @synthetic_database_id,
        @synthetic_query_id,
        @synthetic_query_text_id,
        @synthetic_context_settings_id,
        NULL,
        0x0000000000000000,
        @synthetic_now,
        @synthetic_now,
        @synthetic_now
    );

    INSERT
        #query_store_query_text
    (
        database_id,
        query_text_id,
        query_sql_text,
        statement_sql_handle,
        is_part_of_encrypted_module,
        has_restricted_text
    )
    VALUES
    (
        @synthetic_database_id,
        @synthetic_query_text_id,
        @synthetic_query_text,
        NULL,
        0,
        0
    );

    INSERT
        #query_context_settings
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
    VALUES
    (
        @synthetic_database_id,
        @synthetic_context_settings_id,
        NULL,
        NULL,
        NULL,
        NULL,
        NULL,
        0,
        0,
        0,
        1,
        0,
        NULL
    );

    INSERT
        #query_store_runtime_stats
    (
        database_id,
        runtime_stats_id,
        plan_id,
        runtime_stats_interval_id,
        execution_type_desc,
        first_execution_time,
        last_execution_time,
        count_executions,
        avg_duration_ms,
        last_duration_ms,
        min_duration_ms,
        max_duration_ms,
        avg_cpu_time_ms,
        last_cpu_time_ms,
        min_cpu_time_ms,
        max_cpu_time_ms,
        avg_logical_io_reads_mb,
        last_logical_io_reads_mb,
        min_logical_io_reads_mb,
        max_logical_io_reads_mb,
        avg_logical_io_writes_mb,
        last_logical_io_writes_mb,
        min_logical_io_writes_mb,
        max_logical_io_writes_mb,
        avg_physical_io_reads_mb,
        last_physical_io_reads_mb,
        min_physical_io_reads_mb,
        max_physical_io_reads_mb,
        avg_clr_time_ms,
        last_clr_time_ms,
        min_clr_time_ms,
        max_clr_time_ms,
        last_dop,
        min_dop,
        max_dop,
        avg_query_max_used_memory_mb,
        last_query_max_used_memory_mb,
        min_query_max_used_memory_mb,
        max_query_max_used_memory_mb,
        avg_rowcount,
        last_rowcount,
        min_rowcount,
        max_rowcount,
        context_settings
    )
    VALUES
    (
        @synthetic_database_id,
        -1,
        @synthetic_plan_id,
        -1,
        CASE WHEN @synthetic_executions = 1 THEN N'Regular' END,
        NULL,
        NULL,
        @synthetic_executions,
        @synthetic_elapsed_ms,
        @synthetic_elapsed_ms,
        @synthetic_elapsed_ms,
        @synthetic_elapsed_ms,
        @synthetic_cpu_ms,
        @synthetic_cpu_ms,
        @synthetic_cpu_ms,
        @synthetic_cpu_ms,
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
        NULL,
        NULL,
        NULL,
        NULL,
        NULL,
        @synthetic_dop,
        @synthetic_dop,
        @synthetic_dop,
        @synthetic_memory_mb,
        @synthetic_memory_mb,
        @synthetic_memory_mb,
        @synthetic_memory_mb,
        @synthetic_rows,
        @synthetic_rows,
        @synthetic_rows,
        @synthetic_rows,
        @synthetic_context_settings
    );
END;

/*
Populate filter temp tables using XML-based string splitting for compatibility
(skipped when @query_plan_xml is supplied — synthetic rows were seeded above)
*/
IF @query_plan_xml IS NULL
BEGIN

/*
Each list is split by turning it into XML with REPLACE. The list is
CONVERTed to nvarchar(max) first: REPLACE on an nvarchar(4000) returns at
most 4000 characters, every comma grows by six, and a list of about 380
plan ids was cut off mid-element and failed with Msg 9400.
*/

/*
Resolve the include filters into #include_plan_ids.

Multiple include filters combine as an INTERSECTION: OR within a single filter's
comma-separated list, but AND across different filters. The first filter that is
supplied seeds #include_plan_ids with every plan id it matches; each later filter
then DELETEs any plan id it does not also match. This keeps results narrowed to
exactly what the caller asked for, instead of widening back out to every plan
(which is what unioning the filters would do).

@include_plan_ids is handled first, so when it is supplied it always seeds the
set with the literal plan ids requested. @match holds the per-filter predicate
(correlated to a sys.query_store_plan row aliased qsp) used for both seeding and
intersecting.

The statements here that read Query Store views use hash joins. With few
rows on the other side, nested loops read the in-memory part of the view
again for every row (about 15 ms each on one test database).
*/
IF @include_plan_ids IS NOT NULL
BEGIN
    SELECT
        @sql = @isolation_level;

    SELECT
        @sql += N'
    INSERT
        #include_plan_ids
    WITH
        (TABLOCK)
    (
        plan_id
    )
    SELECT
        ids.plan_id
    FROM
    (
        SELECT
            plan_id =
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
                            CONVERT(nvarchar(max), @include_plan_ids),
                            '','',
                            ''</x><x>''
                        ) +
                        ''</x>''
                    )
        ) AS ids
        CROSS APPLY ids.ids.nodes(''x'') AS x (x)
    ) AS ids
    WHERE ids.plan_id IS NOT NULL
    OPTION(RECOMPILE/*sp_QueryReproBuilder own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    EXECUTE sys.sp_executesql
        @sql,
        N'@include_plan_ids nvarchar(4000)',
        @include_plan_ids;

    SELECT
        @include_plans_seeded = 1;
END;

IF @include_query_ids IS NOT NULL
BEGIN
    SELECT
        @sql = @isolation_level;

    SELECT
        @sql += N'
    INSERT
        #include_query_ids
    WITH
        (TABLOCK)
    (
        query_id
    )
    SELECT
        ids.query_id
    FROM
    (
        SELECT
            query_id =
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
                            CONVERT(nvarchar(max), @include_query_ids),
                            '','',
                            ''</x><x>''
                        ) +
                        ''</x>''
                    )
        ) AS ids
        CROSS APPLY ids.ids.nodes(''x'') AS x (x)
    ) AS ids
    WHERE ids.query_id IS NOT NULL
    OPTION(RECOMPILE/*sp_QueryReproBuilder own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    EXECUTE sys.sp_executesql
        @sql,
        N'@include_query_ids nvarchar(4000)',
        @include_query_ids;

    /*
    Resolve these query ids into #include_plan_ids (seed or intersect).
    */
    SELECT
        @match = N'EXISTS
          (
              SELECT
                  1/0
              FROM #include_query_ids AS iqi
              WHERE iqi.query_id = qsp.query_id
          )';

    IF @include_plans_seeded = 0
    BEGIN
        SELECT
            @sql = @isolation_level;

        SELECT
            @sql += N'
    INSERT
        #include_plan_ids
    WITH
        (TABLOCK)
    (
        plan_id
    )
    SELECT DISTINCT
        qsp.plan_id
    FROM ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
    WHERE ' + @match + N'
    OPTION(RECOMPILE, HASH JOIN/*sp_QueryReproBuilder own statement*/);' + @nc10;

        IF @debug = 1
        BEGIN
            PRINT LEN(@sql);
            PRINT @sql;
        END;

        EXECUTE sys.sp_executesql
            @sql;

        SELECT
            @include_plans_seeded = 1;
    END;
    ELSE
    BEGIN
        SELECT
            @sql = @isolation_level;

        SELECT
            @sql += N'
    DELETE
        ipi
    FROM #include_plan_ids AS ipi
    WHERE NOT EXISTS
          (
              SELECT
                  1/0
              FROM ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
              WHERE qsp.plan_id = ipi.plan_id
              AND   ' + @match + N'
          )
    OPTION(RECOMPILE, HASH JOIN/*sp_QueryReproBuilder own statement*/);' + @nc10;

        IF @debug = 1
        BEGIN
            PRINT LEN(@sql);
            PRINT @sql;
        END;

        EXECUTE sys.sp_executesql
            @sql;
    END;
END;

/*
@include_query_hashes: match plans whose query has one of these query hashes.
*/
IF @include_query_hashes IS NOT NULL
BEGIN
    SELECT
        @sql = @isolation_level;

    SELECT
        @sql += N'
    INSERT
        #include_query_hashes
    WITH
        (TABLOCK)
    (
        query_hash
    )
    SELECT
        query_hash =
            CONVERT(binary(8), ids.query_hash_s, 1)
    FROM
    (
        SELECT
            query_hash_s =
                NULLIF
                (
                    LTRIM
                    (
                        RTRIM
                        (
                            x.x.value
                            (
                                ''(./text())[1]'',
                                ''varchar(131)''
                            )
                        )
                    ),
                    ''''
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
                            CONVERT(nvarchar(max), @include_query_hashes),
                            '','',
                            ''</x><x>''
                        ) +
                        ''</x>''
                    )
        ) AS ids
        CROSS APPLY ids.ids.nodes(''x'') AS x (x)
    ) AS ids
    WHERE ids.query_hash_s IS NOT NULL
    OPTION(RECOMPILE/*sp_QueryReproBuilder own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    EXECUTE sys.sp_executesql
        @sql,
        N'@include_query_hashes nvarchar(4000)',
        @include_query_hashes;

    SELECT
        @match = N'EXISTS
          (
              SELECT
                  1/0
              FROM ' + @database_name_quoted + N'.sys.query_store_query AS qsq
              WHERE qsq.query_id = qsp.query_id
              AND   EXISTS
                    (
                        SELECT
                            1/0
                        FROM #include_query_hashes AS iqh
                        WHERE iqh.query_hash = qsq.query_hash
                    )
          )';

    IF @include_plans_seeded = 0
    BEGIN
        SELECT
            @sql = @isolation_level;

        SELECT
            @sql += N'
    INSERT
        #include_plan_ids
    WITH
        (TABLOCK)
    (
        plan_id
    )
    SELECT DISTINCT
        qsp.plan_id
    FROM ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
    WHERE ' + @match + N'
    OPTION(RECOMPILE, HASH JOIN/*sp_QueryReproBuilder own statement*/);' + @nc10;

        IF @debug = 1
        BEGIN
            PRINT LEN(@sql);
            PRINT @sql;
        END;

        EXECUTE sys.sp_executesql
            @sql;

        SELECT
            @include_plans_seeded = 1;
    END;
    ELSE
    BEGIN
        SELECT
            @sql = @isolation_level;

        SELECT
            @sql += N'
    DELETE
        ipi
    FROM #include_plan_ids AS ipi
    WHERE NOT EXISTS
          (
              SELECT
                  1/0
              FROM ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
              WHERE qsp.plan_id = ipi.plan_id
              AND   ' + @match + N'
          )
    OPTION(RECOMPILE, HASH JOIN/*sp_QueryReproBuilder own statement*/);' + @nc10;

        IF @debug = 1
        BEGIN
            PRINT LEN(@sql);
            PRINT @sql;
        END;

        EXECUTE sys.sp_executesql
            @sql;
    END;
END;

/*
@include_plan_hashes: match plans with one of these query plan hashes.
*/
IF @include_plan_hashes IS NOT NULL
BEGIN
    SELECT
        @sql = @isolation_level;

    SELECT
        @sql += N'
    INSERT
        #include_plan_hashes
    WITH
        (TABLOCK)
    (
        plan_hash
    )
    SELECT
        plan_hash =
            CONVERT(binary(8), ids.plan_hash_s, 1)
    FROM
    (
        SELECT
            plan_hash_s =
                NULLIF
                (
                    LTRIM
                    (
                        RTRIM
                        (
                            x.x.value
                            (
                                ''(./text())[1]'',
                                ''varchar(131)''
                            )
                        )
                    ),
                    ''''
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
                            CONVERT(nvarchar(max), @include_plan_hashes),
                            '','',
                            ''</x><x>''
                        ) +
                        ''</x>''
                    )
        ) AS ids
        CROSS APPLY ids.ids.nodes(''x'') AS x (x)
    ) AS ids
    WHERE ids.plan_hash_s IS NOT NULL
    OPTION(RECOMPILE/*sp_QueryReproBuilder own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    EXECUTE sys.sp_executesql
        @sql,
        N'@include_plan_hashes nvarchar(4000)',
        @include_plan_hashes;

    SELECT
        @match = N'EXISTS
          (
              SELECT
                  1/0
              FROM #include_plan_hashes AS iph
              WHERE iph.plan_hash = qsp.query_plan_hash
          )';

    IF @include_plans_seeded = 0
    BEGIN
        SELECT
            @sql = @isolation_level;

        SELECT
            @sql += N'
    INSERT
        #include_plan_ids
    WITH
        (TABLOCK)
    (
        plan_id
    )
    SELECT DISTINCT
        qsp.plan_id
    FROM ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
    WHERE ' + @match + N'
    OPTION(RECOMPILE, HASH JOIN/*sp_QueryReproBuilder own statement*/);' + @nc10;

        IF @debug = 1
        BEGIN
            PRINT LEN(@sql);
            PRINT @sql;
        END;

        EXECUTE sys.sp_executesql
            @sql;

        SELECT
            @include_plans_seeded = 1;
    END;
    ELSE
    BEGIN
        SELECT
            @sql = @isolation_level;

        SELECT
            @sql += N'
    DELETE
        ipi
    FROM #include_plan_ids AS ipi
    WHERE NOT EXISTS
          (
              SELECT
                  1/0
              FROM ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
              WHERE qsp.plan_id = ipi.plan_id
              AND   ' + @match + N'
          )
    OPTION(RECOMPILE, HASH JOIN/*sp_QueryReproBuilder own statement*/);' + @nc10;

        IF @debug = 1
        BEGIN
            PRINT LEN(@sql);
            PRINT @sql;
        END;

        EXECUTE sys.sp_executesql
            @sql;
    END;
END;

/*
@include_sql_handles: match plans whose query text has one of these sql handles,
or whose query was last compiled in a batch or module that has one.
*/
IF @include_sql_handles IS NOT NULL
BEGIN
    SELECT
        @sql = @isolation_level;

    SELECT
        @sql += N'
    INSERT
        #include_sql_handles
    WITH
        (TABLOCK)
    (
        sql_handle
    )
    SELECT
        sql_handle =
            CONVERT(varbinary(64), ids.sql_handle_s, 1)
    FROM
    (
        SELECT
            sql_handle_s =
                NULLIF
                (
                    LTRIM
                    (
                        RTRIM
                        (
                            x.x.value
                            (
                                ''(./text())[1]'',
                                ''varchar(131)''
                            )
                        )
                    ),
                    ''''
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
                            CONVERT(nvarchar(max), @include_sql_handles),
                            '','',
                            ''</x><x>''
                        ) +
                        ''</x>''
                    )
        ) AS ids
        CROSS APPLY ids.ids.nodes(''x'') AS x (x)
    ) AS ids
    WHERE ids.sql_handle_s IS NOT NULL
    OPTION(RECOMPILE/*sp_QueryReproBuilder own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    EXECUTE sys.sp_executesql
        @sql,
        N'@include_sql_handles nvarchar(4000)',
        @include_sql_handles;

    SELECT
        @match = N'EXISTS
          (
              SELECT
                  1/0
              FROM
              (
                  SELECT
                      qsq.query_id
                  FROM ' + @database_name_quoted + N'.sys.query_store_query AS qsq
                  JOIN ' + @database_name_quoted + N'.sys.query_store_query_text AS qsqt
                    ON qsqt.query_text_id = qsq.query_text_id
                  JOIN #include_sql_handles AS ish
                    ON ish.sql_handle = qsqt.statement_sql_handle

                  UNION ALL

                  SELECT
                      qsq.query_id
                  FROM ' + @database_name_quoted + N'.sys.query_store_query AS qsq
                  JOIN #include_sql_handles AS ish
                    ON ish.sql_handle = qsq.last_compile_batch_sql_handle
              ) AS h
              WHERE h.query_id = qsp.query_id
          )';

    IF @include_plans_seeded = 0
    BEGIN
        SELECT
            @sql = @isolation_level;

        SELECT
            @sql += N'
    INSERT
        #include_plan_ids
    WITH
        (TABLOCK)
    (
        plan_id
    )
    SELECT DISTINCT
        qsp.plan_id
    FROM ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
    WHERE ' + @match + N'
    OPTION(RECOMPILE, HASH JOIN/*sp_QueryReproBuilder own statement*/);' + @nc10;

        IF @debug = 1
        BEGIN
            PRINT LEN(@sql);
            PRINT @sql;
        END;

        EXECUTE sys.sp_executesql
            @sql;

        SELECT
            @include_plans_seeded = 1;
    END;
    ELSE
    BEGIN
        SELECT
            @sql = @isolation_level;

        SELECT
            @sql += N'
    DELETE
        ipi
    FROM #include_plan_ids AS ipi
    WHERE NOT EXISTS
          (
              SELECT
                  1/0
              FROM ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
              WHERE qsp.plan_id = ipi.plan_id
              AND   ' + @match + N'
          )
    OPTION(RECOMPILE, HASH JOIN/*sp_QueryReproBuilder own statement*/);' + @nc10;

        IF @debug = 1
        BEGIN
            PRINT LEN(@sql);
            PRINT @sql;
        END;

        EXECUTE sys.sp_executesql
            @sql;
    END;
END;

IF @ignore_plan_ids IS NOT NULL
BEGIN
    SELECT
        @sql = @isolation_level;

    /*
    The shredded value must be qualified b.x, not x: inside the generated query,
    a.x is the whole <x>..</x> document and b.x is each per-node <x> from the
    CROSS APPLY. An unqualified x.value was ambiguous (error 209), so this ignore
    list silently failed to compile and never filtered anything.
    */
    SELECT
        @sql += N'
    INSERT
        #ignore_plan_ids
    WITH
        (TABLOCK)
    (
        plan_id
    )
    SELECT
        x.plan_id
    FROM
    (
        SELECT
            plan_id =
                b.x.value
                (
                    ''(./text())[1]'',
                    ''bigint''
                )
        FROM
        (
            SELECT
                x =
                    CONVERT
                    (
                        xml,
                        ''<x>'' +
                        REPLACE
                        (
                            CONVERT(nvarchar(max), @ignore_plan_ids),
                            '','',
                            ''</x><x>''
                        ) +
                        ''</x>''
                    )
        ) AS a
        CROSS APPLY a.x.nodes(''x'') AS b (x)
    ) AS x
    WHERE x.plan_id IS NOT NULL
    OPTION(RECOMPILE/*sp_QueryReproBuilder own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    EXECUTE sys.sp_executesql
        @sql,
        N'@ignore_plan_ids nvarchar(4000)',
        @ignore_plan_ids;
END;

IF @ignore_query_ids IS NOT NULL
BEGIN
    SELECT
        @sql = @isolation_level;

    /*
    Same b.x qualification as the @ignore_plan_ids block above: b.x is the
    per-node <x> from the CROSS APPLY, and leaving it unqualified was error 209.
    */
    SELECT
        @sql += N'
    INSERT
        #ignore_query_ids
    WITH
        (TABLOCK)
    (
        query_id
    )
    SELECT
        x.query_id
    FROM
    (
        SELECT
            query_id =
                b.x.value
                (
                    ''(./text())[1]'',
                    ''bigint''
                )
        FROM
        (
            SELECT
                x =
                    CONVERT
                    (
                        xml,
                        ''<x>'' +
                        REPLACE
                        (
                            CONVERT(nvarchar(max), @ignore_query_ids),
                            '','',
                            ''</x><x>''
                        ) +
                        ''</x>''
                    )
        ) AS a
        CROSS APPLY a.x.nodes(''x'') AS b (x)
    ) AS x
    WHERE x.query_id IS NOT NULL
    OPTION(RECOMPILE/*sp_QueryReproBuilder own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    EXECUTE sys.sp_executesql
        @sql,
        N'@ignore_query_ids nvarchar(4000)',
        @ignore_query_ids;

    /*Convert query IDs to plan IDs for filtering*/
    SELECT
        @sql = @isolation_level;

    SELECT
        @sql += N'
    INSERT
        #ignore_plan_ids
    WITH
        (TABLOCK)
    (
        plan_id
    )
    SELECT DISTINCT
        qsp.plan_id
    FROM ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
    WHERE EXISTS
          (
              SELECT
                  1/0
              FROM #ignore_query_ids AS iqi
              WHERE iqi.query_id = qsp.query_id
          )
    OPTION(RECOMPILE, HASH JOIN/*sp_QueryReproBuilder own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    EXECUTE sys.sp_executesql
        @sql;
END;

/*
Ignore filters union into #ignore_plan_ids. Unlike the include filters, exclusion
is correct as a union: "ignore plan Z AND all plans of query X AND all plans with
hash H" excludes plan Z, X's plans, and H's plans, which the single NOT EXISTS
against #ignore_plan_ids handles directly.
*/
IF @ignore_query_hashes IS NOT NULL
BEGIN
    SELECT
        @sql = @isolation_level;

    SELECT
        @sql += N'
    INSERT
        #ignore_query_hashes
    WITH
        (TABLOCK)
    (
        query_hash
    )
    SELECT
        query_hash =
            CONVERT(binary(8), ids.query_hash_s, 1)
    FROM
    (
        SELECT
            query_hash_s =
                NULLIF
                (
                    LTRIM
                    (
                        RTRIM
                        (
                            x.x.value
                            (
                                ''(./text())[1]'',
                                ''varchar(131)''
                            )
                        )
                    ),
                    ''''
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
                            CONVERT(nvarchar(max), @ignore_query_hashes),
                            '','',
                            ''</x><x>''
                        ) +
                        ''</x>''
                    )
        ) AS ids
        CROSS APPLY ids.ids.nodes(''x'') AS x (x)
    ) AS ids
    WHERE ids.query_hash_s IS NOT NULL
    OPTION(RECOMPILE/*sp_QueryReproBuilder own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    EXECUTE sys.sp_executesql
        @sql,
        N'@ignore_query_hashes nvarchar(4000)',
        @ignore_query_hashes;

    /*Convert query hashes to plan IDs for filtering*/
    SELECT
        @sql = @isolation_level;

    SELECT
        @sql += N'
    INSERT
        #ignore_plan_ids
    WITH
        (TABLOCK)
    (
        plan_id
    )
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
                        FROM #ignore_query_hashes AS iqh
                        WHERE iqh.query_hash = qsq.query_hash
                    )
          )
    OPTION(RECOMPILE, HASH JOIN/*sp_QueryReproBuilder own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    EXECUTE sys.sp_executesql
        @sql;
END;

IF @ignore_plan_hashes IS NOT NULL
BEGIN
    SELECT
        @sql = @isolation_level;

    SELECT
        @sql += N'
    INSERT
        #ignore_plan_hashes
    WITH
        (TABLOCK)
    (
        plan_hash
    )
    SELECT
        plan_hash =
            CONVERT(binary(8), ids.plan_hash_s, 1)
    FROM
    (
        SELECT
            plan_hash_s =
                NULLIF
                (
                    LTRIM
                    (
                        RTRIM
                        (
                            x.x.value
                            (
                                ''(./text())[1]'',
                                ''varchar(131)''
                            )
                        )
                    ),
                    ''''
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
                            CONVERT(nvarchar(max), @ignore_plan_hashes),
                            '','',
                            ''</x><x>''
                        ) +
                        ''</x>''
                    )
        ) AS ids
        CROSS APPLY ids.ids.nodes(''x'') AS x (x)
    ) AS ids
    WHERE ids.plan_hash_s IS NOT NULL
    OPTION(RECOMPILE/*sp_QueryReproBuilder own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    EXECUTE sys.sp_executesql
        @sql,
        N'@ignore_plan_hashes nvarchar(4000)',
        @ignore_plan_hashes;

    /*Convert plan hashes to plan IDs for filtering*/
    SELECT
        @sql = @isolation_level;

    SELECT
        @sql += N'
    INSERT
        #ignore_plan_ids
    WITH
        (TABLOCK)
    (
        plan_id
    )
    SELECT DISTINCT
        qsp.plan_id
    FROM ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
    WHERE EXISTS
          (
              SELECT
                  1/0
              FROM #ignore_plan_hashes AS iph
              WHERE iph.plan_hash = qsp.query_plan_hash
          )
    OPTION(RECOMPILE, HASH JOIN/*sp_QueryReproBuilder own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    EXECUTE sys.sp_executesql
        @sql;
END;

IF @ignore_sql_handles IS NOT NULL
BEGIN
    SELECT
        @sql = @isolation_level;

    SELECT
        @sql += N'
    INSERT
        #ignore_sql_handles
    WITH
        (TABLOCK)
    (
        sql_handle
    )
    SELECT
        sql_handle =
            CONVERT(varbinary(64), ids.sql_handle_s, 1)
    FROM
    (
        SELECT
            sql_handle_s =
                NULLIF
                (
                    LTRIM
                    (
                        RTRIM
                        (
                            x.x.value
                            (
                                ''(./text())[1]'',
                                ''varchar(131)''
                            )
                        )
                    ),
                    ''''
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
                            CONVERT(nvarchar(max), @ignore_sql_handles),
                            '','',
                            ''</x><x>''
                        ) +
                        ''</x>''
                    )
        ) AS ids
        CROSS APPLY ids.ids.nodes(''x'') AS x (x)
    ) AS ids
    WHERE ids.sql_handle_s IS NOT NULL
    OPTION(RECOMPILE/*sp_QueryReproBuilder own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    EXECUTE sys.sp_executesql
        @sql,
        N'@ignore_sql_handles nvarchar(4000)',
        @ignore_sql_handles;

    /*Convert sql handles, of a statement or of its batch or module, to plan IDs for filtering*/
    SELECT
        @sql = @isolation_level;

    SELECT
        @sql += N'
    INSERT
        #ignore_plan_ids
    WITH
        (TABLOCK)
    (
        plan_id
    )
    SELECT DISTINCT
        qsp.plan_id
    FROM ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
    WHERE EXISTS
          (
              SELECT
                  1/0
              FROM
              (
                  SELECT
                      qsq.query_id
                  FROM ' + @database_name_quoted + N'.sys.query_store_query AS qsq
                  JOIN ' + @database_name_quoted + N'.sys.query_store_query_text AS qsqt
                    ON qsqt.query_text_id = qsq.query_text_id
                  JOIN #ignore_sql_handles AS ish
                    ON ish.sql_handle = qsqt.statement_sql_handle

                  UNION ALL

                  SELECT
                      qsq.query_id
                  FROM ' + @database_name_quoted + N'.sys.query_store_query AS qsq
                  JOIN #ignore_sql_handles AS ish
                    ON ish.sql_handle = qsq.last_compile_batch_sql_handle
              ) AS h
              WHERE h.query_id = qsp.query_id
          )
    OPTION(RECOMPILE, HASH JOIN/*sp_QueryReproBuilder own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    EXECUTE sys.sp_executesql
        @sql;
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

/*Process @query_text_search parameter*/
IF @query_text_search IS NOT NULL
BEGIN
    /*Add leading wildcard if missing*/
    IF
    (
        LEFT
        (
            @query_text_search,
            1
        ) <> N'%'
    )
    BEGIN
        SELECT
            @query_text_search =
                N'%' + @query_text_search;
    END;

    /*Add trailing wildcard if missing*/
    IF
    (
        LEFT
        (
            REVERSE
            (
                @query_text_search
            ),
            1
        ) <> N'%'
    )
    BEGIN
        SELECT
            @query_text_search =
                @query_text_search + N'%';
    END;

    /*
    With @escape_brackets, [ ] and _ are literals. The escape character itself
    is doubled first, or LIKE reads it as escaping the next character. When it
    is [, ] or _ the doubling already escapes that character
    */
    IF @escape_brackets = 1
    BEGIN
        SELECT
            @query_text_search =
                REPLACE(REPLACE(REPLACE(REPLACE(
                    @query_text_search,
                @escape_character, @escape_character + @escape_character),
                N'[', CASE WHEN @escape_character = N'[' THEN N'[' ELSE @escape_character + N'[' END),
                N']', CASE WHEN @escape_character = N']' THEN N']' ELSE @escape_character + N']' END),
                N'_', CASE WHEN @escape_character = N'_' THEN N'_' ELSE @escape_character + N'_' END);
    END;

    /*Populate #query_text_search with plan IDs matching the search text*/
    SELECT
        @sql = @isolation_level;

    SELECT
        @sql += N'
    INSERT
        #query_text_search
    WITH
        (TABLOCK)
    (
        plan_id
    )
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

    /*Add procedure filter if specified - single procedure*/
    IF
    (
        @procedure_name IS NOT NULL
    AND @procedure_exists = 1
    AND CHARINDEX(N'%', @procedure_name) = 0
    )
    BEGIN
        SELECT
            @sql += N'
    AND   qsp.query_id IN
          (
              SELECT
                  qsq.query_id
              FROM ' + @database_name_quoted + N'.sys.query_store_query AS qsq
              WHERE qsq.object_id = OBJECT_ID(@procedure_name_quoted)' + @procedure_variants_single + N'
          )';
    END;

    /*Add procedure filter if specified - wildcard*/
    IF
    (
        @procedure_name IS NOT NULL
    AND @procedure_exists = 1
    AND CHARINDEX(N'%', @procedure_name) > 0
    )
    BEGIN
        SELECT
            @sql += N'
    AND   qsp.query_id IN
          (
              SELECT
                  qsq.query_id
              FROM ' + @database_name_quoted + N'.sys.query_store_query AS qsq
              WHERE EXISTS
              (
                  SELECT
                      1/0
                  FROM #procedure_object_ids AS poi
                  WHERE poi.object_id = qsq.object_id
              )' + @procedure_variants_wildcard + N'
          )';
    END;

    SELECT
        @sql += N'
    OPTION(RECOMPILE, HASH JOIN/*sp_QueryReproBuilder own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    EXECUTE sys.sp_executesql
        @sql,
      N'@query_text_search nvarchar(4000),
        @procedure_name_quoted nvarchar(1024)',
        @query_text_search,
        @procedure_name_quoted;
END;

/*Process @query_text_search_not parameter*/
IF @query_text_search_not IS NOT NULL
BEGIN
    /*Add leading wildcard if missing*/
    IF
    (
        LEFT
        (
            @query_text_search_not,
            1
        ) <> N'%'
    )
    BEGIN
        SELECT
            @query_text_search_not =
                N'%' + @query_text_search_not;
    END;

    /*Add trailing wildcard if missing*/
    IF
    (
        LEFT
        (
            REVERSE
            (
                @query_text_search_not
            ),
            1
        ) <> N'%'
    )
    BEGIN
        SELECT
            @query_text_search_not =
                @query_text_search_not + N'%';
    END;

    /*
    With @escape_brackets, [ ] and _ are literals. The escape character itself
    is doubled first, or LIKE reads it as escaping the next character. When it
    is [, ] or _ the doubling already escapes that character
    */
    IF @escape_brackets = 1
    BEGIN
        SELECT
            @query_text_search_not =
                REPLACE(REPLACE(REPLACE(REPLACE(
                    @query_text_search_not,
                @escape_character, @escape_character + @escape_character),
                N'[', CASE WHEN @escape_character = N'[' THEN N'[' ELSE @escape_character + N'[' END),
                N']', CASE WHEN @escape_character = N']' THEN N']' ELSE @escape_character + N']' END),
                N'_', CASE WHEN @escape_character = N'_' THEN N'_' ELSE @escape_character + N'_' END);
    END;

    /*Populate #query_text_search_not with plan IDs to exclude*/
    SELECT
        @sql = @isolation_level;

    SELECT
        @sql += N'
    INSERT
        #query_text_search_not
    WITH
        (TABLOCK)
    (
        plan_id
    )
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

    /*Add procedure filter if specified - single procedure*/
    IF
    (
        @procedure_name IS NOT NULL
    AND @procedure_exists = 1
    AND CHARINDEX(N'%', @procedure_name) = 0
    )
    BEGIN
        SELECT
            @sql += N'
    AND   qsp.query_id IN
          (
              SELECT
                  qsq.query_id
              FROM ' + @database_name_quoted + N'.sys.query_store_query AS qsq
              WHERE qsq.object_id = OBJECT_ID(@procedure_name_quoted)' + @procedure_variants_single + N'
          )';
    END;

    /*Add procedure filter if specified - wildcard*/
    IF
    (
        @procedure_name IS NOT NULL
    AND @procedure_exists = 1
    AND CHARINDEX(N'%', @procedure_name) > 0
    )
    BEGIN
        SELECT
            @sql += N'
    AND   qsp.query_id IN
          (
              SELECT
                  qsq.query_id
              FROM ' + @database_name_quoted + N'.sys.query_store_query AS qsq
              WHERE EXISTS
              (
                  SELECT
                      1/0
                  FROM #procedure_object_ids AS poi
                  WHERE poi.object_id = qsq.object_id
              )' + @procedure_variants_wildcard + N'
          )';
    END;

    SELECT
        @sql += N'
    OPTION(RECOMPILE, HASH JOIN/*sp_QueryReproBuilder own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    EXECUTE sys.sp_executesql
        @sql,
      N'@query_text_search_not nvarchar(4000),
        @procedure_name_quoted nvarchar(1024)',
        @query_text_search_not,
        @procedure_name_quoted;
END;

/*
Leave out index and statistics maintenance (index builds, online index
plans, statistics updates, StatMan, DBCC, WAITFOR and the like), with the
same patterns as sp_QuickieStore, so the most recent plans are the ones sp_QuickieStore's
'recent' sort shows. Only when no @include_ list or @procedure_name is
given and @include_maintenance is 0: plans and queries asked for by id,
hash, handle or procedure come back as before, and a StatMan query among
them still gets its warning.

The patterns are matched under a binary collation on upper-cased text. The
ones that only look at the start of the text test the first 40 characters,
which is not a max type; only the two that can match past the start look
at the whole text.

The procedure's own statements are left out here too: the dynamic SQL carries
a comment in its OPTION clause, which Query Store keeps in the text, and the
static statements belong to the procedure when it is in this database.
*/
IF
(
    @include_plan_ids IS NULL
AND @include_query_ids IS NULL
AND @include_query_hashes IS NULL
AND @include_plan_hashes IS NULL
AND @include_sql_handles IS NULL
AND @procedure_name IS NULL
AND @include_maintenance = 0
)
BEGIN
    SELECT
        @sql = @isolation_level,
        @current_table = N'inserting #maintenance_plans';

    SELECT
        @sql += N'
DECLARE
    @all_rows bigint = 9223372036854775807;

SELECT
    qsp.plan_id
FROM ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
WHERE qsp.is_online_index_plan = 1

UNION ALL

SELECT
    qsp.plan_id
FROM ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
WHERE qsp.is_online_index_plan = 0
AND   qsp.query_id IN
(
    SELECT
        qsq.query_id
    FROM ' + @database_name_quoted + N'.sys.query_store_query AS qsq
    JOIN
    (
    /*
    Each text is tested once here, before the join, and not once for each of
    its plans. The TOP keeps the row estimate, and so the memory grant, small,
    and the HASH JOIN hint keeps that estimate from picking a loop join.
    */
    SELECT TOP (@all_rows)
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
    OR    CHARINDEX(N''/*sp_QueryReproBuilder own statement*/'', qsqt.query_sql_text COLLATE Latin1_General_100_BIN2) > 0
    ) AS maintenance_texts
      ON maintenance_texts.query_text_id = qsq.query_text_id

    UNION ALL

    SELECT
        qsq.query_id
    FROM ' + @database_name_quoted + N'.sys.query_store_query AS qsq
    JOIN ' + @database_name_quoted + N'.sys.objects AS o
      ON o.object_id = qsq.object_id
    WHERE o.name = N''sp_QueryReproBuilder''
)
OPTION(RECOMPILE, HASH JOIN, OPTIMIZE FOR (@all_rows = 100)/*sp_QueryReproBuilder own statement*/);' + @nc10;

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

END;

/*
The filters on the runtime stats
*/
DECLARE
    @runtime_filters nvarchar(max) = N'',
    @runtime_date_filter nvarchar(max);

/*Add date filtering if specified*/
IF @start_date <= @end_date
BEGIN
    SELECT
        @runtime_filters += N'
    AND   qsrs.last_execution_time >= @start_date
    AND   qsrs.first_execution_time < @end_date';
END;

SELECT
    @runtime_date_filter = @runtime_filters;

/*Leave out maintenance plans, before the TOP, when no @include_ list or @procedure_name is given and @include_maintenance is 0*/
IF
(
    @include_plan_ids IS NULL
AND @include_query_ids IS NULL
AND @include_query_hashes IS NULL
AND @include_plan_hashes IS NULL
AND @include_sql_handles IS NULL
AND @procedure_name IS NULL
AND @include_maintenance = 0
)
BEGIN
    SELECT
        @runtime_filters += N'
    AND   NOT EXISTS
          (
              SELECT
                  1/0
              FROM #maintenance_plans AS mp
              WHERE mp.plan_id = qsrs.plan_id
          )';

    /*
    Run from inside the database, this run's own statements are stored there
    too, and the list above can miss them. So the statement that picks the
    plans looks for their mark, and for the procedure's object id, itself.
    */
    IF DB_ID() = @database_id
    BEGIN
        SELECT
            @runtime_filters += N'
    AND   qsrs.plan_id NOT IN
          (
              SELECT
                  own_plans.plan_id
              FROM ' + @database_name_quoted + N'.sys.query_store_plan AS own_plans
              JOIN ' + @database_name_quoted + N'.sys.query_store_query AS own_queries
                ON own_queries.query_id = own_plans.query_id
              WHERE own_queries.query_text_id IN
                    (
                        SELECT
                            own_texts.query_text_id
                        FROM ' + @database_name_quoted + N'.sys.query_store_query_text AS own_texts
                        WHERE CHARINDEX(N''/*sp_QueryReproBuilder own statement*/'', own_texts.query_sql_text COLLATE Latin1_General_100_BIN2) > 0
                    )
              OR    own_queries.object_id IN
                    (
                        SELECT
                            o.object_id
                        FROM ' + @database_name_quoted + N'.sys.objects AS o
                        WHERE o.name = N''sp_QueryReproBuilder''
                    )
          )';
    END;
END;

/*Add include plan IDs filter if specified*/
IF
(
    @include_plan_ids IS NOT NULL
 OR @include_query_ids IS NOT NULL
 OR @include_query_hashes IS NOT NULL
 OR @include_plan_hashes IS NOT NULL
 OR @include_sql_handles IS NOT NULL
)
BEGIN
    SELECT
        @runtime_filters += N'
    AND   EXISTS
          (
              SELECT
                  1/0
              FROM #include_plan_ids AS ipi
              WHERE ipi.plan_id = qsrs.plan_id
          )';
END;

/*Add ignore plan IDs filter if specified*/
IF
(
    @ignore_plan_ids IS NOT NULL
 OR @ignore_query_ids IS NOT NULL
 OR @ignore_query_hashes IS NOT NULL
 OR @ignore_plan_hashes IS NOT NULL
 OR @ignore_sql_handles IS NOT NULL
)
BEGIN
    SELECT
        @runtime_filters += N'
    AND   NOT EXISTS
          (
              SELECT
                  1/0
              FROM #ignore_plan_ids AS ipi
              WHERE ipi.plan_id = qsrs.plan_id
          )';
END;

/*Add query text search filter if specified*/
IF @query_text_search IS NOT NULL
BEGIN
    SELECT
        @runtime_filters += N'
    AND   EXISTS
          (
              SELECT
                  1/0
              FROM #query_text_search AS qts
              WHERE qts.plan_id = qsrs.plan_id
          )';
END;

/*Add query text exclusion filter if specified*/
IF @query_text_search_not IS NOT NULL
BEGIN
    SELECT
        @runtime_filters += N'
    AND   NOT EXISTS
          (
              SELECT
                  1/0
              FROM #query_text_search_not AS qtsn
              WHERE qtsn.plan_id = qsrs.plan_id
          )';
END;

/*Add procedure filter if specified - single procedure*/
IF
(
    @procedure_name IS NOT NULL
AND @procedure_exists = 1
AND CHARINDEX(N'%', @procedure_name) = 0
)
BEGIN
    SELECT
        @runtime_filters += N'
    AND   qsrs.plan_id IN
          (
              SELECT
                  qsp.plan_id
              FROM ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
              WHERE qsp.query_id IN
                    (
                        SELECT
                            qsq.query_id
                        FROM ' + @database_name_quoted + N'.sys.query_store_query AS qsq
                        WHERE qsq.object_id = OBJECT_ID(@procedure_name_quoted)' + @procedure_variants_single + N'
                    )
          )';
END;

/*Add procedure filter if specified - wildcard*/
IF
(
    @procedure_name IS NOT NULL
AND @procedure_exists = 1
AND CHARINDEX(N'%', @procedure_name) > 0
)
BEGIN
    SELECT
        @runtime_filters += N'
    AND   qsrs.plan_id IN
          (
              SELECT
                  qsp.plan_id
              FROM ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
              WHERE qsp.query_id IN
                    (
                        SELECT
                            qsq.query_id
                        FROM ' + @database_name_quoted + N'.sys.query_store_query AS qsq
                        WHERE EXISTS
                        (
                            SELECT
                                1/0
                            FROM #procedure_object_ids AS poi
                            WHERE poi.object_id = qsq.object_id
                        )' + @procedure_variants_wildcard + N'
                    )
          )';
END;

/*
Find the plans that TOP keeps first, from the only column the order needs, so
the windows and aggregates below read the rows of those plans and no others.
A run that names plans, queries, a procedure or a text reads few rows already.
*/
IF
(
    @top IS NOT NULL
AND @include_plan_ids IS NULL
AND @include_query_ids IS NULL
AND @include_query_hashes IS NULL
AND @include_plan_hashes IS NULL
AND @include_sql_handles IS NULL
AND @procedure_name IS NULL
AND @query_text_search IS NULL
)
BEGIN
    SELECT
        @current_table = N'inserting #top_plans';

    CREATE TABLE
        #top_plans
    (
        plan_id bigint NOT NULL PRIMARY KEY CLUSTERED
    );

    SELECT
        @sql = @isolation_level;

    SELECT
        @sql += N'
INSERT
    #top_plans
WITH
    (TABLOCK)
(
    plan_id
)
SELECT TOP (@top)
    qsrs.plan_id
FROM ' + @database_name_quoted + N'.sys.query_store_runtime_stats AS qsrs
WHERE EXISTS
      (
          SELECT
              1/0
          FROM ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
          WHERE qsp.plan_id = qsrs.plan_id
      )' +
    @runtime_filters + N'
GROUP BY
    qsrs.plan_id
ORDER BY
    MAX(qsrs.last_execution_time) DESC,
    qsrs.plan_id
OPTION(RECOMPILE, HASH JOIN/*sp_QueryReproBuilder own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT SUBSTRING(@sql, 1, 4000);
        PRINT SUBSTRING(@sql, 4001, 4000);
    END;

    EXECUTE sys.sp_executesql
        @sql,
      N'@start_date datetimeoffset(7),
        @end_date datetimeoffset(7),
        @procedure_name_quoted nvarchar(1024),
        @top bigint',
        @start_date,
        @end_date,
        @procedure_name_quoted,
        @top;

    SELECT
        @runtime_filters =
            @runtime_date_filter + N'
    AND   EXISTS
          (
              SELECT
                  1/0
              FROM #top_plans AS tp
              WHERE tp.plan_id = qsrs.plan_id
          )';
END;

/*
Populate #query_store_runtime_stats from sys.query_store_runtime_stats
This aggregates runtime stats for all filtered plan IDs

The averages are weighted by executions: the sum of avg x count_executions
over the intervals, divided by the sum of count_executions. AVG() of the
interval averages gave a quiet interval the same weight as a busy one, and
the total_ columns, which are avg x count_executions, came out wrong with
it. The last_, min_, and max_ columns are float because the values are
converted from microseconds and pages to ms and MB, and bigint cut them
to whole numbers (a 0.8 ms query showed 0).

This and the other statements below that read Query Store views use hash
joins, so each view is read once, not once per row of the other side.
*/
SELECT
    @sql = @isolation_level;

SELECT
    @sql += N'
INSERT
    #query_store_runtime_stats
WITH
    (TABLOCK)
(
    database_id,
    runtime_stats_id,
    plan_id,
    runtime_stats_interval_id,
    execution_type_desc,
    first_execution_time,
    last_execution_time,
    count_executions,
    avg_duration_ms,
    last_duration_ms,
    min_duration_ms,
    max_duration_ms,
    avg_cpu_time_ms,
    last_cpu_time_ms,
    min_cpu_time_ms,
    max_cpu_time_ms,
    avg_logical_io_reads_mb,
    last_logical_io_reads_mb,
    min_logical_io_reads_mb,
    max_logical_io_reads_mb,
    avg_logical_io_writes_mb,
    last_logical_io_writes_mb,
    min_logical_io_writes_mb,
    max_logical_io_writes_mb,
    avg_physical_io_reads_mb,
    last_physical_io_reads_mb,
    min_physical_io_reads_mb,
    max_physical_io_reads_mb,
    avg_clr_time_ms,
    last_clr_time_ms,
    min_clr_time_ms,
    max_clr_time_ms,
    last_dop,
    min_dop,
    max_dop,
    avg_query_max_used_memory_mb,
    last_query_max_used_memory_mb,
    min_query_max_used_memory_mb,
    max_query_max_used_memory_mb,
    avg_rowcount,
    last_rowcount,
    min_rowcount,
    max_rowcount,
    avg_num_physical_io_reads,
    last_num_physical_io_reads,
    min_num_physical_io_reads,
    max_num_physical_io_reads,
    avg_log_bytes_used_mb,
    last_log_bytes_used_mb,
    min_log_bytes_used_mb,
    max_log_bytes_used_mb,
    avg_tempdb_space_used_mb,
    last_tempdb_space_used_mb,
    min_tempdb_space_used_mb,
    max_tempdb_space_used_mb,
    context_settings
)
SELECT';

/*
A separate statement, not + inside the literal above: the pieces of one
expression are each shorter than 4000 characters, so their sum would be
cut to nvarchar(4000) before it ever reached @sql.
*/
IF @top IS NOT NULL
BEGIN
    SELECT
        @sql += N' TOP (@top)';
END;

SELECT
    @sql += N'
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
    SUM(qsrs_with_lasts.avg_duration * qsrs_with_lasts.count_executions) / NULLIF(SUM(qsrs_with_lasts.count_executions), 0) / 1000.,
    MAX((qsrs_with_lasts.partitioned_last_duration / 1000.)),
    MIN((qsrs_with_lasts.min_duration / 1000.)),
    MAX((qsrs_with_lasts.max_duration / 1000.)),
    SUM(qsrs_with_lasts.avg_cpu_time * qsrs_with_lasts.count_executions) / NULLIF(SUM(qsrs_with_lasts.count_executions), 0) / 1000.,
    MAX((qsrs_with_lasts.partitioned_last_cpu_time / 1000.)),
    MIN((qsrs_with_lasts.min_cpu_time / 1000.)),
    MAX((qsrs_with_lasts.max_cpu_time / 1000.)),
    SUM(qsrs_with_lasts.avg_logical_io_reads * qsrs_with_lasts.count_executions) / NULLIF(SUM(qsrs_with_lasts.count_executions), 0) * 8. / 1024.,
    MAX((qsrs_with_lasts.partitioned_last_logical_io_reads * 8.) / 1024.),
    MIN((qsrs_with_lasts.min_logical_io_reads * 8.) / 1024.),
    MAX((qsrs_with_lasts.max_logical_io_reads * 8.) / 1024.),
    SUM(qsrs_with_lasts.avg_logical_io_writes * qsrs_with_lasts.count_executions) / NULLIF(SUM(qsrs_with_lasts.count_executions), 0) * 8. / 1024.,
    MAX((qsrs_with_lasts.partitioned_last_logical_io_writes * 8.) / 1024.),
    MIN((qsrs_with_lasts.min_logical_io_writes * 8.) / 1024.),
    MAX((qsrs_with_lasts.max_logical_io_writes * 8.) / 1024.),
    SUM(qsrs_with_lasts.avg_physical_io_reads * qsrs_with_lasts.count_executions) / NULLIF(SUM(qsrs_with_lasts.count_executions), 0) * 8. / 1024.,
    MAX((qsrs_with_lasts.partitioned_last_physical_io_reads * 8.) / 1024.),
    MIN((qsrs_with_lasts.min_physical_io_reads * 8.) / 1024.),
    MAX((qsrs_with_lasts.max_physical_io_reads * 8.) / 1024.),
    SUM(qsrs_with_lasts.avg_clr_time * qsrs_with_lasts.count_executions) / NULLIF(SUM(qsrs_with_lasts.count_executions), 0) / 1000.,
    MAX((qsrs_with_lasts.partitioned_last_clr_time / 1000.)),
    MIN((qsrs_with_lasts.min_clr_time / 1000.)),
    MAX((qsrs_with_lasts.max_clr_time / 1000.)),
    MAX(qsrs_with_lasts.partitioned_last_dop),
    MIN(qsrs_with_lasts.min_dop),
    MAX(qsrs_with_lasts.max_dop),
    SUM(qsrs_with_lasts.avg_query_max_used_memory * qsrs_with_lasts.count_executions) / NULLIF(SUM(qsrs_with_lasts.count_executions), 0) * 8. / 1024.,
    MAX((qsrs_with_lasts.partitioned_last_query_max_used_memory * 8.) / 1024.),
    MIN((qsrs_with_lasts.min_query_max_used_memory * 8.) / 1024.),
    MAX((qsrs_with_lasts.max_query_max_used_memory * 8.) / 1024.),
    SUM(qsrs_with_lasts.avg_rowcount * qsrs_with_lasts.count_executions) / NULLIF(SUM(qsrs_with_lasts.count_executions), 0),
    MAX(qsrs_with_lasts.partitioned_last_rowcount),
    MIN(qsrs_with_lasts.min_rowcount),
    MAX(qsrs_with_lasts.max_rowcount),';

/*Add SQL 2017+ columns*/
IF @sql_2017 = 1
BEGIN
    SELECT @sql += N'
    /*
    The rows from before an upgrade to 2017 have NULL in these columns. The
    ISNULLs keep the warning about NULLs in an aggregate away.
    */
    /* num_physical_io_reads counts read operations, not pages, so it stays a count */
    SUM(ISNULL(qsrs_with_lasts.avg_num_physical_io_reads * qsrs_with_lasts.count_executions, 0)) / NULLIF(MAX(CASE WHEN qsrs_with_lasts.avg_num_physical_io_reads IS NULL THEN 0 ELSE 1 END), 0) / NULLIF(SUM(qsrs_with_lasts.count_executions), 0),
    NULLIF(MAX(ISNULL(qsrs_with_lasts.partitioned_last_num_physical_io_reads, -1)), -1),
    NULLIF(MIN(ISNULL(qsrs_with_lasts.min_num_physical_io_reads, 9223372036854775807)), 9223372036854775807),
    NULLIF(MAX(ISNULL(qsrs_with_lasts.max_num_physical_io_reads, -1)), -1),
    SUM(ISNULL(qsrs_with_lasts.avg_log_bytes_used * qsrs_with_lasts.count_executions, 0)) / NULLIF(MAX(CASE WHEN qsrs_with_lasts.avg_log_bytes_used IS NULL THEN 0 ELSE 1 END), 0) / NULLIF(SUM(qsrs_with_lasts.count_executions), 0) / 1000000.,
    NULLIF(MAX(ISNULL(qsrs_with_lasts.partitioned_last_log_bytes_used, -1)), -1) / 1000000.,
    NULLIF(MIN(ISNULL(qsrs_with_lasts.min_log_bytes_used, 9223372036854775807)), 9223372036854775807) / 1000000.,
    NULLIF(MAX(ISNULL(qsrs_with_lasts.max_log_bytes_used, -1)), -1) / 1000000.,
    SUM(ISNULL(qsrs_with_lasts.avg_tempdb_space_used * qsrs_with_lasts.count_executions, 0)) / NULLIF(MAX(CASE WHEN qsrs_with_lasts.avg_tempdb_space_used IS NULL THEN 0 ELSE 1 END), 0) / NULLIF(SUM(qsrs_with_lasts.count_executions), 0) * 8. / 1024.,
    NULLIF(MAX(ISNULL(qsrs_with_lasts.partitioned_last_tempdb_space_used, -1)), -1) * 8. / 1024.,
    NULLIF(MIN(ISNULL(qsrs_with_lasts.min_tempdb_space_used, 9223372036854775807)), 9223372036854775807) * 8. / 1024.,
    NULLIF(MAX(ISNULL(qsrs_with_lasts.max_tempdb_space_used, -1)), -1) * 8. / 1024.,';
END;
ELSE
BEGIN
    SELECT @sql += N'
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

SELECT @sql += N'
    context_settings = NULL
FROM
(
    SELECT
        qsrs.*,
        /*
        Last values come from the row with the latest last_execution_time,
        whatever its execution type, so an aborted or timed out run does
        not hide a newer regular run. The windows are not partitioned by
        execution type, and a tie on last_execution_time goes to the later
        interval. Every row of a plan carries the same value, so the MAX in
        the select list only picks it up.
        */
        partitioned_last_execution_time =
            LAST_VALUE(qsrs.last_execution_time) OVER
            (
                PARTITION BY
                    qsrs.plan_id
                ORDER BY
                    qsrs.last_execution_time ASC,
                    qsrs.runtime_stats_interval_id ASC
                ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING
            ),
        partitioned_last_duration =
            LAST_VALUE(qsrs.last_duration) OVER
            (
                PARTITION BY
                    qsrs.plan_id
                ORDER BY
                    qsrs.last_execution_time ASC,
                    qsrs.runtime_stats_interval_id ASC
                ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING
            ),
        partitioned_last_cpu_time =
            LAST_VALUE(qsrs.last_cpu_time) OVER
            (
                PARTITION BY
                    qsrs.plan_id
                ORDER BY
                    qsrs.last_execution_time ASC,
                    qsrs.runtime_stats_interval_id ASC
                ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING
            ),
        partitioned_last_logical_io_reads =
            LAST_VALUE(qsrs.last_logical_io_reads) OVER
            (
                PARTITION BY
                    qsrs.plan_id
                ORDER BY
                    qsrs.last_execution_time ASC,
                    qsrs.runtime_stats_interval_id ASC
                ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING
            ),
        partitioned_last_logical_io_writes =
            LAST_VALUE(qsrs.last_logical_io_writes) OVER
            (
                PARTITION BY
                    qsrs.plan_id
                ORDER BY
                    qsrs.last_execution_time ASC,
                    qsrs.runtime_stats_interval_id ASC
                ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING
            ),
        partitioned_last_physical_io_reads =
            LAST_VALUE(qsrs.last_physical_io_reads) OVER
            (
                PARTITION BY
                    qsrs.plan_id
                ORDER BY
                    qsrs.last_execution_time ASC,
                    qsrs.runtime_stats_interval_id ASC
                ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING
            ),
        partitioned_last_clr_time =
            LAST_VALUE(qsrs.last_clr_time) OVER
            (
                PARTITION BY
                    qsrs.plan_id
                ORDER BY
                    qsrs.last_execution_time ASC,
                    qsrs.runtime_stats_interval_id ASC
                ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING
            ),
        partitioned_last_dop =
            LAST_VALUE(qsrs.last_dop) OVER
            (
                PARTITION BY
                    qsrs.plan_id
                ORDER BY
                    qsrs.last_execution_time ASC,
                    qsrs.runtime_stats_interval_id ASC
                ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING
            ),
        partitioned_last_query_max_used_memory =
            LAST_VALUE(qsrs.last_query_max_used_memory) OVER
            (
                PARTITION BY
                    qsrs.plan_id
                ORDER BY
                    qsrs.last_execution_time ASC,
                    qsrs.runtime_stats_interval_id ASC
                ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING
            ),
        partitioned_last_rowcount =
            LAST_VALUE(qsrs.last_rowcount) OVER
            (
                PARTITION BY
                    qsrs.plan_id
                ORDER BY
                    qsrs.last_execution_time ASC,
                    qsrs.runtime_stats_interval_id ASC
                ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING
            ),';

/*Add SQL 2017+ windowing columns*/
IF @sql_2017 = 1
BEGIN
    SELECT @sql += N'
        partitioned_last_num_physical_io_reads =
            LAST_VALUE(qsrs.last_num_physical_io_reads) OVER
            (
                PARTITION BY
                    qsrs.plan_id
                ORDER BY
                    qsrs.last_execution_time ASC,
                    qsrs.runtime_stats_interval_id ASC
                ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING
            ),
        partitioned_last_log_bytes_used =
            LAST_VALUE(qsrs.last_log_bytes_used) OVER
            (
                PARTITION BY
                    qsrs.plan_id
                ORDER BY
                    qsrs.last_execution_time ASC,
                    qsrs.runtime_stats_interval_id ASC
                ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING
            ),
        partitioned_last_tempdb_space_used =
            LAST_VALUE(qsrs.last_tempdb_space_used) OVER
            (
                PARTITION BY
                    qsrs.plan_id
                ORDER BY
                    qsrs.last_execution_time ASC,
                    qsrs.runtime_stats_interval_id ASC
                ROWS BETWEEN UNBOUNDED PRECEDING AND UNBOUNDED FOLLOWING
            )';
END;
ELSE
BEGIN
    SELECT @sql += N'
        partitioned_last_num_physical_io_reads = NULL,
        partitioned_last_log_bytes_used = NULL,
        partitioned_last_tempdb_space_used = NULL';
END;

SELECT @sql += N'
    FROM ' + @database_name_quoted + N'.sys.query_store_runtime_stats AS qsrs
    WHERE EXISTS
          (
              SELECT
                  1/0
              FROM ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
              WHERE qsp.plan_id = qsrs.plan_id
          )';

/*When #top_plans is filled, it already has every filter but the dates*/
SELECT
    @sql += @runtime_filters;

SELECT @sql += N'
) AS qsrs_with_lasts
GROUP BY
    qsrs_with_lasts.plan_id
ORDER BY
    MAX(qsrs_with_lasts.partitioned_last_execution_time) DESC,
    qsrs_with_lasts.plan_id
OPTION(RECOMPILE, HASH JOIN/*sp_QueryReproBuilder own statement*/);' + @nc10;

IF @debug = 1
BEGIN
    PRINT LEN(@sql);
    /*PRINT stops at 4,000 characters*/
    PRINT SUBSTRING(@sql, 1, 4000);
    PRINT SUBSTRING(@sql, 4001, 4000);
    PRINT SUBSTRING(@sql, 8001, 4000);
    PRINT SUBSTRING(@sql, 12001, 4000);
    PRINT SUBSTRING(@sql, 16001, 4000);
END;

/*Execute the population query*/
EXECUTE sys.sp_executesql
    @sql,
  N'@database_id integer,
    @start_date datetimeoffset(7),
    @end_date datetimeoffset(7),
    @procedure_name_quoted nvarchar(1024),
    @top bigint',
    @database_id,
    @start_date,
    @end_date,
    @procedure_name_quoted,
    @top;

/*
Populate #query_store_plan from sys.query_store_plan
This will pull plan details for all filtered plan IDs
*/
SELECT
    @sql = @isolation_level;

SELECT
    @sql += N'
INSERT
    #query_store_plan
WITH
    (TABLOCK)
(
    database_id,
    plan_id,
    query_id,
    plan_group_id,
    engine_version,
    compatibility_level,
    query_plan_hash,
    query_plan,
    is_online_index_plan,
    is_trivial_plan,
    is_parallel_plan,
    is_forced_plan,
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
SELECT
    @database_id,
    qsp.plan_id,
    qsp.query_id,
    qsp.plan_group_id,
    qsp.engine_version,
    qsp.compatibility_level,
    qsp.query_plan_hash,
    qsp.query_plan,
    qsp.is_online_index_plan,
    qsp.is_trivial_plan,
    qsp.is_parallel_plan,
    qsp.is_forced_plan,
    qsp.is_natively_compiled,
    qsp.force_failure_count,
    qsp.last_force_failure_reason_desc,
    qsp.count_compiles,
    qsp.initial_compile_start_time,
    qsp.last_compile_start_time,
    qsp.last_execution_time,
    (qsp.avg_compile_duration / 1000.),
    (qsp.last_compile_duration / 1000.),';

/*Add version-specific columns*/
IF @sql_2022_views = 1
BEGIN
    SELECT @sql += N'
    qsp.plan_forcing_type_desc,
    qsp.has_compile_replay_script,
    qsp.is_optimized_plan_forcing_disabled,
    qsp.plan_type_desc';
END;
ELSE IF @sql_2017 = 1
BEGIN
    SELECT @sql += N'
    qsp.plan_forcing_type_desc,
    NULL,
    NULL,
    NULL';
END;
ELSE
BEGIN
    SELECT @sql += N'
    NULL,
    NULL,
    NULL,
    NULL';
END;

/*Add FROM clause and filtering*/
SELECT
    @sql += N'
FROM ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
WHERE 1 = 1';

/*
Add date filtering if specified.

Keep the plans that have runtime stats in the window. This used to test
qsp.last_execution_time, which is the last time the plan ran at all, so a
plan that ran in a past window and again after @end_date was dropped, and
the window came back empty. #query_store_runtime_stats was filled with the
same filters and the per-interval window, so its plan ids are the answer.
*/
IF @start_date <= @end_date
BEGIN
    SELECT
        @sql += N'
AND   EXISTS
      (
          SELECT
              1/0
          FROM #query_store_runtime_stats AS qsrs
          WHERE qsrs.plan_id = qsp.plan_id
      )';
END;

/*Add include plan IDs filter if specified*/
IF
(
    @include_plan_ids IS NOT NULL
 OR @include_query_ids IS NOT NULL
 OR @include_query_hashes IS NOT NULL
 OR @include_plan_hashes IS NOT NULL
 OR @include_sql_handles IS NOT NULL
)
BEGIN
    SELECT
        @sql += N'
AND   EXISTS
      (
          SELECT
              1/0
          FROM #include_plan_ids AS ipi
          WHERE ipi.plan_id = qsp.plan_id
      )';
END;

/*Add ignore plan IDs filter if specified*/
IF
(
    @ignore_plan_ids IS NOT NULL
 OR @ignore_query_ids IS NOT NULL
 OR @ignore_query_hashes IS NOT NULL
 OR @ignore_plan_hashes IS NOT NULL
 OR @ignore_sql_handles IS NOT NULL
)
BEGIN
    SELECT
        @sql += N'
AND   NOT EXISTS
      (
          SELECT
              1/0
          FROM #ignore_plan_ids AS ipi
          WHERE ipi.plan_id = qsp.plan_id
      )';
END;

/*Add query text search filter if specified*/
IF @query_text_search IS NOT NULL
BEGIN
    SELECT
        @sql += N'
AND   EXISTS
      (
          SELECT
              1/0
          FROM #query_text_search AS qts
          WHERE qts.plan_id = qsp.plan_id
      )';
END;

/*Add query text exclusion filter if specified*/
IF @query_text_search_not IS NOT NULL
BEGIN
    SELECT
        @sql += N'
AND   NOT EXISTS
      (
          SELECT
              1/0
          FROM #query_text_search_not AS qtsn
          WHERE qtsn.plan_id = qsp.plan_id
      )';
END;

/*Add procedure filter if specified - single procedure*/
IF
(
    @procedure_name IS NOT NULL
AND @procedure_exists = 1
AND CHARINDEX(N'%', @procedure_name) = 0
)
BEGIN
    SELECT
        @sql += N'
AND   qsp.query_id IN
      (
          SELECT
              qsq.query_id
          FROM ' + @database_name_quoted + N'.sys.query_store_query AS qsq
          WHERE qsq.object_id = OBJECT_ID(@procedure_name_quoted)' + @procedure_variants_single + N'
      )';
END;

/*Add procedure filter if specified - wildcard*/
IF
(
    @procedure_name IS NOT NULL
AND @procedure_exists = 1
AND CHARINDEX(N'%', @procedure_name) > 0
)
BEGIN
    SELECT
        @sql += N'
AND   qsp.query_id IN
      (
          SELECT
              qsq.query_id
          FROM ' + @database_name_quoted + N'.sys.query_store_query AS qsq
          WHERE EXISTS
          (
              SELECT
                  1/0
              FROM #procedure_object_ids AS poi
              WHERE poi.object_id = qsq.object_id
          )' + @procedure_variants_wildcard + N'
      )';
END;

/*
Add final ORDER BY and options.

The hash joins keep each Query Store view to one read: with few plans in
#query_store_runtime_stats, nested loops read the in-memory part of
sys.query_store_plan again for every plan.
*/
SELECT
    @sql += N'
ORDER BY
    qsp.last_execution_time DESC
OPTION(RECOMPILE, HASH JOIN/*sp_QueryReproBuilder own statement*/);' + @nc10;

IF @debug = 1
BEGIN
    PRINT LEN(@sql);
    PRINT @sql;
END;

/*Execute the population query*/
EXECUTE sys.sp_executesql
    @sql,
  N'@database_id integer,
    @start_date datetimeoffset(7),
    @end_date datetimeoffset(7),
    @procedure_name_quoted nvarchar(1024)',
    @database_id,
    @start_date,
    @end_date,
    @procedure_name_quoted;

/*
all_plan_ids lists every plan of each query. A subquery per plan in the
insert above read sys.query_store_plan once per plan, and with few plans
it read the in-memory part of the view again each time (about 15 ms per
plan on one test database), so read it once here, with a hash join.
*/
SELECT
    @sql = @isolation_level,
    @current_table = N'inserting #all_plan_ids';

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
      )
OPTION(RECOMPILE, HASH JOIN/*sp_QueryReproBuilder own statement*/);' + @nc10;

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
    @sql;

/*
The plan ids are listed in numeric order, as sp_QuickieStore lists them
*/
SELECT
    @current_table = N'updating all_plan_ids in #query_store_plan';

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
                FOR XML
                    PATH(''),
                    TYPE
            ).value('./text()[1]', 'varchar(max)'),
            1,
            2,
            ''
        )
FROM #query_store_plan AS qsp
OPTION(RECOMPILE);

/*
Populate the #query_store_query table with query metadata
*/
SELECT
    @sql = @isolation_level,
    @current_table = N'inserting #query_store_query';

/*
Parameter Sensitive Plan variants have object_id 0, so they show
the object of their parent query instead of Adhoc.

Joins instead of a CROSS APPLY TOP (1) per query, so the hash joins can
read each Query Store view once: the apply read the in-memory part of
sys.query_store_query again for every query. The row number keeps the
latest row of a query, as the TOP (1) did.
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
            psp.parent_object_id,
            qsq.object_id
        ),'
        ELSE N'
    qsq.object_id,'
    END + N'
    qsq.query_hash,
    qsq.initial_compile_start_time,
    qsq.last_compile_start_time,
    qsq.last_execution_time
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
    FROM ' + @database_name_quoted + N'.sys.query_store_query AS qsq
    WHERE EXISTS
          (
              /*
              A query with more than one plan would otherwise get a row per plan
              */
              SELECT
                  1/0
              FROM #query_store_plan AS qsp
              WHERE qsp.query_id = qsq.query_id
              AND   qsp.database_id = @database_id
          )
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
    WHERE EXISTS
          (
              SELECT
                  1/0
              FROM #query_store_plan AS qsp
              WHERE qsp.query_id = qsqv.query_variant_query_id
              AND   qsp.database_id = @database_id
          )
    GROUP BY
        qsqv.query_variant_query_id
) AS psp
  ON psp.query_variant_query_id = qsq.query_id'
        ELSE N''
    END + N'
WHERE qsq.n = 1
OPTION(RECOMPILE, HASH JOIN/*sp_QueryReproBuilder own statement*/);' + @nc10;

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
    query_hash,
    initial_compile_start_time,
    last_compile_start_time,
    last_execution_time
)
EXECUTE sys.sp_executesql
    @sql,
  N'@database_id integer',
    @database_id;

/*
Populate the #query_store_query_text table with query text
*/
SELECT
    @sql = @isolation_level,
    @current_table = N'inserting #query_store_query_text';

SELECT
    @sql += N'
SELECT
    @database_id,
    qsqt.query_text_id,
    qsqt.query_sql_text,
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
OPTION(RECOMPILE/*sp_QueryReproBuilder own statement*/);' + @nc10;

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

/*
Populate the #query_context_settings table with context settings
*/
SELECT
    @sql = @isolation_level,
    @current_table = N'inserting #query_context_settings';

SELECT
    @sql += N'
SELECT
    @database_id,
    qcs.context_settings_id,
    qcs.set_options,
    qcs.language_id,
    qcs.date_format,
    qcs.date_first,
    qcs.status,
    qcs.required_cursor_options,
    qcs.acceptable_cursor_options,
    qcs.merge_action_type,
    qcs.default_schema_id,
    qcs.is_replication_specific,
    qcs.is_contained
FROM ' + @database_name_quoted + N'.sys.query_context_settings AS qcs
WHERE EXISTS
      (
          SELECT
              1/0
          FROM #query_store_query AS qsq
          WHERE qsq.context_settings_id = qcs.context_settings_id
      )
OPTION(RECOMPILE, HASH JOIN/*sp_QueryReproBuilder own statement*/);' + @nc10;

IF @debug = 1
BEGIN
    PRINT LEN(@sql);
    PRINT @sql;
END;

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

/*
Update things to get the context settings for each query.

Every option is written out as ON or OFF. Writing only the options that
were ON left the others to whatever the session running the repro had:
a query captured with ANSI_NULLS OFF ran under ANSI_NULLS ON and returned
different rows, and a query captured with ARITHABORT OFF (the default for
most drivers) compiled a plan of its own when run from SSMS, which sets
ARITHABORT ON.
*/
SELECT
    @current_table = N'updating context_settings in #query_store_runtime_stats';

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
                THEN ', ANSI_PADDING ON'
                ELSE ', ANSI_PADDING OFF'
            END +
            CASE
                WHEN
                    CONVERT
                    (
                        integer,
                        qcs.set_options
                    ) & 8 = 8
                THEN ', CONCAT_NULL_YIELDS_NULL ON'
                ELSE ', CONCAT_NULL_YIELDS_NULL OFF'
            END +
            CASE
                WHEN
                    CONVERT
                    (
                        integer,
                        qcs.set_options
                    ) & 16 = 16
                THEN ', ANSI_WARNINGS ON'
                ELSE ', ANSI_WARNINGS OFF'
            END +
            CASE
                WHEN
                    CONVERT
                    (
                        integer,
                        qcs.set_options
                    ) & 32 = 32
                THEN ', ANSI_NULLS ON'
                ELSE ', ANSI_NULLS OFF'
            END +
            CASE
                WHEN
                    CONVERT
                    (
                        integer,
                        qcs.set_options
                    ) & 64 = 64
                THEN ', QUOTED_IDENTIFIER ON'
                ELSE ', QUOTED_IDENTIFIER OFF'
            END +
            CASE
                WHEN
                    CONVERT
                    (
                        integer,
                        qcs.set_options
                    ) & 4096 = 4096
                THEN ', ARITHABORT ON'
                ELSE ', ARITHABORT OFF'
            END +
            CASE
                WHEN
                    CONVERT
                    (
                        integer,
                        qcs.set_options
                    ) & 8192 = 8192
                THEN ', NUMERIC_ROUNDABORT ON'
                ELSE ', NUMERIC_ROUNDABORT OFF'
            END +
            /*Only when it was on: a session has it off*/
            CASE
                WHEN
                    CONVERT
                    (
                        integer,
                        qcs.set_options
                    ) & 4 = 4
                THEN ', FORCEPLAN ON'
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
WHERE qcs.set_options IS NOT NULL
OPTION(RECOMPILE);

/*
Populate the #query_store_wait_stats table with wait statistics (SQL 2017+)
*/
IF @sql_2017 = 1
BEGIN
    SELECT
        @sql = @isolation_level,
        @current_table = N'inserting #query_store_wait_stats';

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
    An interval without this wait has no row here, so it adds nothing to the
    divisor.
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
        MAX(qsws_with_lasts.max_query_wait_time_ms)
FROM
(
    SELECT
        qsws.*,
        /*
        The last value comes from the row whose runtime stats row has the
        latest last_execution_time, whatever its execution type, as for
        the runtime stats above. A tie goes to the later interval.
        */
        partitioned_last_query_wait_time_ms =
            LAST_VALUE(qsws.last_query_wait_time_ms) OVER
            (
                PARTITION BY
                    qsws.plan_id,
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
        uses the same date filter, so waits cover the whole time window
        like every other metric, not just the latest interval that the
        plan ran in. Waits with no time are skipped. Filtering on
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
                  AND   qsrs.execution_type = qsws.execution_type';

    /*Same date filtering as #query_store_runtime_stats*/
    IF @start_date <= @end_date
    BEGIN
        SELECT
            @sql += N'
                  AND   qsrs.last_execution_time >= @start_date
                  AND   qsrs.first_execution_time < @end_date';
    END;

    SELECT
        @sql += N'
              )
    ) AS qsws
    WHERE qsrs_plans.database_id = @database_id
) AS qsws_with_lasts
GROUP BY
    qsws_with_lasts.plan_id,
    qsws_with_lasts.wait_category_desc
OPTION(RECOMPILE/*sp_QueryReproBuilder own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        /*PRINT stops at 4,000 characters*/
        PRINT SUBSTRING(@sql, 1, 4000);
        PRINT SUBSTRING(@sql, 4001, 4000);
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
        max_query_wait_time_ms
    )
    EXECUTE sys.sp_executesql
        @sql,
      N'@database_id integer,
        @start_date datetimeoffset(7),
        @end_date datetimeoffset(7)',
        @database_id,
        @start_date,
        @end_date;
END;

/*
Populate SQL 2022+ Query Store tables
*/
IF @sql_2022_views = 1
BEGIN
    /*
    Populate the #query_store_plan_feedback table
    */
    SELECT
        @sql = @isolation_level,
        @current_table = N'inserting #query_store_plan_feedback';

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
      )
OPTION(RECOMPILE, HASH JOIN/*sp_QueryReproBuilder own statement*/);' + @nc10;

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

    /*
    Populate the #query_store_query_variant table
    */
    SELECT
        @sql = @isolation_level,
        @current_table = N'inserting #query_store_query_variant';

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
      )
OPTION(RECOMPILE, HASH JOIN/*sp_QueryReproBuilder own statement*/);' + @nc10;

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

    /*
    A parameter sensitive plan (PSP) parent query has one plan, the
    dispatcher, and the dispatcher never runs: Query Store keeps no runtime
    stats for it, so asking for the parent query or its dispatcher plan came
    back empty with no reason given. When an include filter picked up a
    dispatcher plan, say so and name the variant queries to ask for instead.
    */
    IF @include_plans_seeded = 1
    BEGIN
        CREATE TABLE
            #psp_parents
        (
            parent_query_id bigint NOT NULL,
            dispatcher_plan_id bigint NOT NULL,
            query_variant_query_id bigint NOT NULL
        );

        SELECT
            @sql = @isolation_level,
            @current_table = N'checking for parameter sensitive plan parent queries';

        SELECT
            @sql += N'
SELECT
    qsqv.parent_query_id,
    qsqv.dispatcher_plan_id,
    qsqv.query_variant_query_id
FROM ' + @database_name_quoted + N'.sys.query_store_query_variant AS qsqv
WHERE EXISTS
      (
          SELECT
              1/0
          FROM #include_plan_ids AS ipi
          WHERE ipi.plan_id = qsqv.dispatcher_plan_id
      )
OPTION(RECOMPILE, HASH JOIN/*sp_QueryReproBuilder own statement*/);' + @nc10;

        IF @debug = 1
        BEGIN
            PRINT LEN(@sql);
            PRINT @sql;
        END;

        INSERT
            #psp_parents
        WITH
            (TABLOCK)
        (
            parent_query_id,
            dispatcher_plan_id,
            query_variant_query_id
        )
        EXECUTE sys.sp_executesql
            @sql;

        IF EXISTS
        (
            SELECT
                1/0
            FROM #psp_parents AS pp
        )
        BEGIN
            SELECT
                @psp_message =
                    STUFF
                    (
                        (
                            SELECT
                                NCHAR(10) +
                                N'Query ' +
                                RTRIM(pp.parent_query_id) +
                                N' is a parameter sensitive plan parent. Its dispatcher plan ' +
                                RTRIM(pp.dispatcher_plan_id) +
                                N' does not run, so Query Store has no runtime stats and no repro for it. Use its variant queries: @include_query_ids = N''' +
                                STUFF
                                (
                                    (
                                        SELECT
                                            N',' +
                                            RTRIM(pv.query_variant_query_id)
                                        FROM #psp_parents AS pv
                                        WHERE pv.parent_query_id = pp.parent_query_id
                                        ORDER BY
                                            pv.query_variant_query_id
                                        FOR XML
                                            PATH(N''),
                                            TYPE
                                    ).value(N'./text()[1]', N'nvarchar(max)'),
                                    1,
                                    1,
                                    N''
                                ) +
                                N''''
                            FROM
                            (
                                SELECT DISTINCT
                                    p.parent_query_id,
                                    p.dispatcher_plan_id
                                FROM #psp_parents AS p
                            ) AS pp
                            ORDER BY
                                pp.parent_query_id
                            FOR XML
                                PATH(N''),
                                TYPE
                        ).value(N'./text()[1]', N'nvarchar(max)'),
                        1,
                        1,
                        N''
                    );

            /*One message for each parent: RAISERROR stops at 2,047 characters*/
            WHILE LEN(@psp_message) > 0
            BEGIN
                SELECT
                    @psp_line =
                        LEFT(@psp_message, CHARINDEX(NCHAR(10), @psp_message + NCHAR(10)) - 1),
                    @psp_message =
                        STUFF(@psp_message, 1, LEN(@psp_line) + 1, N'');

                RAISERROR(N'%s', 10, 1, @psp_line) WITH NOWAIT;
            END;
        END;
    END;

    /*
    Populate the #query_store_query_hints table
    */
    SELECT
        @sql = @isolation_level,
        @current_table = N'inserting #query_store_query_hints';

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
      )
OPTION(RECOMPILE, HASH JOIN/*sp_QueryReproBuilder own statement*/);' + @nc10;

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
END;

/*
Ids from the lists that Query Store has, with no runtime stats in the window.
The views are read only when an id from a list came back with no row.
*/
IF
(
    @include_plan_ids IS NOT NULL
AND EXISTS
    (
        SELECT
            1/0
        FROM #include_plan_ids AS ipi
        WHERE NOT EXISTS
              (
                  SELECT
                      1/0
                  FROM #query_store_runtime_stats AS qsrs
                  WHERE qsrs.plan_id = ipi.plan_id
              )
    )
)
OR
(
    @include_query_ids IS NOT NULL
AND EXISTS
    (
        SELECT
            1/0
        FROM #include_query_ids AS iqi
        WHERE NOT EXISTS
              (
                  SELECT
                      1/0
                  FROM #query_store_plan AS qsp
                  WHERE qsp.query_id = iqi.query_id
              )
    )
)
BEGIN
    CREATE TABLE
        #ids_without_stats
    (
        id_type nvarchar(10) NOT NULL,
        id bigint NOT NULL
    );

    SELECT
        @sql = @isolation_level,
        @current_table = N'checking for ids without runtime stats';

    IF @include_plan_ids IS NOT NULL
    BEGIN
        SELECT
            @sql += N'
SELECT DISTINCT
    id_type = N''plan'',
    id = qsp.plan_id
FROM ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
JOIN #include_plan_ids AS ipi
  ON ipi.plan_id = qsp.plan_id
WHERE NOT EXISTS
      (
          SELECT
              1/0
          FROM ' + @database_name_quoted + N'.sys.query_store_runtime_stats AS qsrs
          WHERE qsrs.plan_id = qsp.plan_id' + @runtime_date_filter + N'
      )' +
            /*A dispatcher plan has a message of its own above*/
            CASE
                WHEN @sql_2022_views = 1
                THEN N'
AND   NOT EXISTS
      (
          SELECT
              1/0
          FROM ' + @database_name_quoted + N'.sys.query_store_query_variant AS qsqv
          WHERE qsqv.dispatcher_plan_id = qsp.plan_id
      )'
                ELSE N''
            END;
    END;

    IF  @include_plan_ids IS NOT NULL
    AND @include_query_ids IS NOT NULL
    BEGIN
        SELECT
            @sql += N'

UNION ALL
';
    END;

    IF @include_query_ids IS NOT NULL
    BEGIN
        SELECT
            @sql += N'
SELECT DISTINCT
    id_type = N''query'',
    id = qsq.query_id
FROM ' + @database_name_quoted + N'.sys.query_store_query AS qsq
JOIN #include_query_ids AS iqi
  ON iqi.query_id = qsq.query_id
WHERE NOT EXISTS
      (
          SELECT
              1/0
          FROM ' + @database_name_quoted + N'.sys.query_store_plan AS qsp
          JOIN ' + @database_name_quoted + N'.sys.query_store_runtime_stats AS qsrs
            ON qsrs.plan_id = qsp.plan_id
          WHERE qsp.query_id = qsq.query_id' + @runtime_date_filter + N'
      )' +
            CASE
                WHEN @sql_2022_views = 1
                THEN N'
AND   NOT EXISTS
      (
          SELECT
              1/0
          FROM ' + @database_name_quoted + N'.sys.query_store_query_variant AS qsqv
          WHERE qsqv.parent_query_id = qsq.query_id
      )'
                ELSE N''
            END;
    END;

    SELECT
        @sql += N'
OPTION(RECOMPILE, HASH JOIN/*sp_QueryReproBuilder own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    INSERT
        #ids_without_stats
    WITH
        (TABLOCK)
    (
        id_type,
        id
    )
    EXECUTE sys.sp_executesql
        @sql,
      N'@start_date datetimeoffset(7),
        @end_date datetimeoffset(7)',
        @start_date,
        @end_date;

    DECLARE
        @ids_without_stats nvarchar(max) =
            STUFF
            (
                (
                    SELECT
                        N', ' +
                        iws.id_type +
                        N' ' +
                        RTRIM(iws.id)
                    FROM #ids_without_stats AS iws
                    ORDER BY
                        iws.id_type,
                        iws.id
                    FOR XML
                        PATH(N''),
                        TYPE
                ).value(N'./text()[1]', N'nvarchar(max)'),
                1,
                2,
                N''
            ),
        @window_start nvarchar(20) =
            CONVERT(nvarchar(16), @start_date, 120),
        @window_end nvarchar(20) =
            CONVERT(nvarchar(16), @end_date, 120);

    IF @ids_without_stats IS NOT NULL
    BEGIN
        /*The ids are last: RAISERROR stops at 2,047 characters*/
        RAISERROR('These ids are in Query Store for database %s, but have no runtime stats from %s to %s UTC, so there is no script for them. They did not run in that time, or Query Store removed the stats: %s', 10, 1, @database_name, @window_start, @window_end, @ids_without_stats) WITH NOWAIT;
    END;
END;

END; /*end of @query_plan_xml IS NULL Query Store population gate*/

/*
XML cannot hold the control characters 0x00 to 0x1F other than tab, line
feed, and carriage return. One of them in any query text in the window made
the FOR XML below fail with Msg 6841, and the whole run failed with it.
Replace them with ? and drop NCHAR(0), the way sp_QuickieCache does, and
flag the text so its plans get a warning: a string literal that held one
no longer matches the original.
*/
SELECT
    @current_table = N'replacing control characters in #query_store_query_text';

UPDATE
    qsqt
SET
    qsqt.query_sql_text = x.query_sql_text,
    qsqt.has_control_characters = 1
FROM #query_store_query_text AS qsqt
CROSS APPLY
(
    SELECT
        query_sql_text =
            REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
            REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
            REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
            REPLACE(REPLACE(
                qsqt.query_sql_text COLLATE Latin1_General_BIN2,
            NCHAR(65534),N'?'),NCHAR(65535),N'?'),
            NCHAR(31),N'?'),NCHAR(30),N'?'),NCHAR(29),N'?'),NCHAR(28),N'?'),NCHAR(27),N'?'),NCHAR(26),N'?'),NCHAR(25),N'?'),NCHAR(24),N'?'),NCHAR(23),N'?'),NCHAR(22),N'?'),
            NCHAR(21),N'?'),NCHAR(20),N'?'),NCHAR(19),N'?'),NCHAR(18),N'?'),NCHAR(17),N'?'),NCHAR(16),N'?'),NCHAR(15),N'?'),NCHAR(14),N'?'),NCHAR(12),N'?'),
            NCHAR(11),N'?'),NCHAR(8),N'?'),NCHAR(7),N'?'),NCHAR(6),N'?'),NCHAR(5),N'?'),NCHAR(4),N'?'),NCHAR(3),N'?'),NCHAR(2),N'?'),NCHAR(1),N'?'),NCHAR(0),N'')
) AS x
/*
One pattern search finds the texts that hold one of these characters, so
the REPLACE chain runs only for them. Comparing the replaced text with
the original ran all 29 REPLACEs over every text first.
*/
WHERE PATINDEX
      (
          N'%[' + NCHAR(1) + N'-' + NCHAR(8) + NCHAR(11) + NCHAR(12) + NCHAR(14) + N'-' + NCHAR(31) + NCHAR(65534) + NCHAR(65535) + N']%',
          qsqt.query_sql_text COLLATE Latin1_General_BIN2
      ) > 0
OR    CHARINDEX(NCHAR(0), qsqt.query_sql_text COLLATE Latin1_General_BIN2) > 0
OPTION(RECOMPILE);

/*
Half of a surrogate pair (a text cut in the middle of an emoji) fails FOR XML
the same way. A text that has one is rebuilt from the hex of its characters,
with ? for the half. Whole pairs stay.
*/
UPDATE
    qsqt
SET
    qsqt.query_sql_text =
        CONVERT
        (
            nvarchar(max),
            CONVERT
            (
                varbinary(max),
                (
                    SELECT
                        CASE
                            WHEN u.this_unit BETWEEN 55296 AND 56319
                            AND  ISNULL(u.next_unit, 0) NOT BETWEEN 56320 AND 57343
                            THEN '3F00'
                            WHEN u.this_unit BETWEEN 56320 AND 57343
                            AND  ISNULL(u.previous_unit, 0) NOT BETWEEN 55296 AND 56319
                            THEN '3F00'
                            ELSE CONVERT(char(4), CONVERT(binary(2), SUBSTRING(qsqt.query_sql_text COLLATE Latin1_General_BIN2, n.n, 1)), 2)
                        END
                    FROM
                    (
                        SELECT TOP (DATALENGTH(qsqt.query_sql_text) / 2)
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
                            previous_unit =
                                UNICODE(SUBSTRING(qsqt.query_sql_text COLLATE Latin1_General_BIN2, n.n - 1, 1)),
                            this_unit =
                                UNICODE(SUBSTRING(qsqt.query_sql_text COLLATE Latin1_General_BIN2, n.n, 1)),
                            next_unit =
                                UNICODE(SUBSTRING(qsqt.query_sql_text COLLATE Latin1_General_BIN2, n.n + 1, 1))
                    ) AS u
                    ORDER BY
                        n.n
                    FOR
                        XML
                        PATH('')
                ),
                2
            )
        ),
    qsqt.has_control_characters = 1
FROM #query_store_query_text AS qsqt
WHERE PATINDEX(N'%[' + NCHAR(55296) + N'-' + NCHAR(57343) + N']%', qsqt.query_sql_text COLLATE Latin1_General_BIN2) > 0
AND
(
     PATINDEX(N'%[' + NCHAR(55296) + N'-' + NCHAR(56319) + N'][^' + NCHAR(56320) + N'-' + NCHAR(57343) + N']%', qsqt.query_sql_text COLLATE Latin1_General_BIN2) > 0
  OR PATINDEX(N'%[^' + NCHAR(55296) + N'-' + NCHAR(56319) + N'][' + NCHAR(56320) + N'-' + NCHAR(57343) + N']%', qsqt.query_sql_text COLLATE Latin1_General_BIN2) > 0
  OR PATINDEX(N'%[' + NCHAR(55296) + N'-' + NCHAR(56319) + N']', qsqt.query_sql_text COLLATE Latin1_General_BIN2) > 0
  OR PATINDEX(N'[' + NCHAR(56320) + N'-' + NCHAR(57343) + N']%', qsqt.query_sql_text COLLATE Latin1_General_BIN2) > 0
)
OPTION(RECOMPILE);

/*
?> ends the processing instruction that makes the text clickable. Last, since
the ? written above can make one.
*/
UPDATE
    qsqt
SET
    qsqt.query_sql_text =
        REPLACE(qsqt.query_sql_text COLLATE Latin1_General_BIN2, N'?>', N'? >'),
    qsqt.has_end_mark = 1
FROM #query_store_query_text AS qsqt
WHERE CHARINDEX(N'?>', qsqt.query_sql_text COLLATE Latin1_General_BIN2) > 0
OPTION(RECOMPILE);

/*
Positions in a @query_plan_xml statement are found in this variable, so it
takes the same replacements as the stored text
*/
IF @query_plan_xml IS NOT NULL
BEGIN
    SELECT
        @synthetic_query_text = qsqt.query_sql_text
    FROM #query_store_query_text AS qsqt
    OPTION(RECOMPILE);
END;

/*
Populate the clickable XML column
*/
SELECT
    @current_table = N'populating query_sql_text_clickable in #query_store_query_text';

UPDATE qsqt
SET qsqt.query_sql_text_clickable =
    (
        SELECT
            [processing-instruction(_)] =
                qsqt.query_sql_text
        FOR XML
            PATH(N''),
            TYPE
    )
FROM #query_store_query_text AS qsqt
OPTION(RECOMPILE);

/*
Extract parameters from query plans
Uses substring extraction for performance,
avoids casting the full plan to XML

The statement's own ParameterList is the last one in its QueryPlan, after
the operator tree. Some operators (table-valued functions, XML readers)
carry a ParameterList of their own earlier in the plan, and reading the
first one picked up that decoy: it holds no parameters, so the real ones
were lost and the repro fell back to ? values. Read the last ParameterList,
and only for plans where it holds no parameters, the first one.

A document can hold more than one statement, such as a multi-statement plan
passed in @query_plan_xml. The repro uses the first statement's text, so both
lists are the ones found before the first closing QueryPlan tag, not the last
ParameterList of the whole document, which belongs to the last statement.

A plan passed in @query_plan_xml can have the plan of an IF or WHILE condition
or a cursor before that statement, so it is not searched as text: its
ParameterList is read from the QueryPlan of the statement the text came from.
*/
SELECT
    @current_table = N'extracting parameters from query plans';

/*
Find where each plan's last and first ParameterList start and end, then
convert each list to xml once and shred them from #parameter_lists.
Shredding straight from the expression ran the search of the plan text
and the conversion again for the .nodes() call and for each .value()
call. The positions are stored first because one statement that found
and used them searched the plan text again for each use.

Each search of the plan text is its own statement, and its result is stored
before the next one uses it. In one statement the optimizer copied each
search into every expression that used it, so a plan's text was scanned
again for each use. The last list is found by reversing only the text from
the first list to the end of the first statement, not the whole plan.
*/
INSERT
    #parameter_list_positions
WITH
    (TABLOCK)
(
    plan_id,
    first_start
)
SELECT
    qsp.plan_id,
    fs.first_start
FROM #query_store_plan AS qsp
CROSS APPLY
(
    /*
    Plan xml tags have one spelling, so a binary search finds the same text, much faster than the column collation.
    */
    SELECT
        first_start =
            CHARINDEX(N'<ParameterList>', qsp.query_plan COLLATE Latin1_General_100_BIN2)
) AS fs
WHERE fs.first_start > 0
AND   @query_plan_xml IS NULL
OPTION(RECOMPILE);

/*
Only the text up to the first closing QueryPlan tag counts: that is the
first statement's plan, and the statement text is the first statement's too
*/
UPDATE
    plp
SET
    plp.plan_end =
        ISNULL
        (
            NULLIF
            (
                CHARINDEX(N'</QueryPlan>', qsp.query_plan COLLATE Latin1_General_100_BIN2),
                0
            ) + LEN(N'</QueryPlan>') - 1,
            DATALENGTH(qsp.query_plan) / 2
        )
FROM #parameter_list_positions AS plp
JOIN #query_store_plan AS qsp
  ON qsp.plan_id = plp.plan_id
OPTION(RECOMPILE);

DELETE
    plp
FROM #parameter_list_positions AS plp
WHERE plp.first_start + LEN(N'<ParameterList>') - 1 > plp.plan_end
OPTION(RECOMPILE);

UPDATE
    plp
SET
    plp.last_start =
        plp.plan_end -
        CHARINDEX
        (
            REVERSE(N'<ParameterList>'),
            REVERSE
            (
                SUBSTRING
                (
                    qsp.query_plan COLLATE Latin1_General_100_BIN2,
                    plp.first_start,
                    plp.plan_end - plp.first_start + 1
                )
            )
        ) -
        LEN(N'<ParameterList>') + 2
FROM #parameter_list_positions AS plp
JOIN #query_store_plan AS qsp
  ON qsp.plan_id = plp.plan_id
OPTION(RECOMPILE);

UPDATE
    plp
SET
    plp.last_end =
        CHARINDEX(N'</ParameterList>', qpb.query_plan, plp.last_start),
    plp.first_end =
        CHARINDEX(N'</ParameterList>', qpb.query_plan, plp.first_start)
FROM #parameter_list_positions AS plp
JOIN #query_store_plan AS qsp
  ON qsp.plan_id = plp.plan_id
CROSS APPLY
(
    SELECT
        query_plan =
            qsp.query_plan COLLATE Latin1_General_100_BIN2
) AS qpb
OPTION(RECOMPILE);

/*
The positions above come from a binary collation, so the cut has to use the
same one: under an _SC or UTF8 collation a supplementary character would
otherwise shift the cut.
*/
INSERT
    #parameter_lists
WITH
    (TABLOCK)
(
    plan_id,
    last_parameter_list,
    first_parameter_list
)
SELECT
    plp.plan_id,
    last_parameter_list =
        CASE
            WHEN plp.last_end > 0
            THEN TRY_CAST
                 (
                     SUBSTRING
                     (
                         qsp.query_plan COLLATE Latin1_General_100_BIN2,
                         plp.last_start,
                         plp.last_end + LEN(N'</ParameterList>') - plp.last_start
                     ) AS xml
                 )
        END,
    /*
    Most plans have one list, so their first list is their last one. It is
    only read when the last one holds no parameters, and then it holds
    none either, so it is converted only when it is a different list.
    */
    first_parameter_list =
        CASE
            WHEN plp.first_start < plp.last_start
            AND  plp.first_end > 0
            THEN TRY_CAST
                 (
                     SUBSTRING
                     (
                         qsp.query_plan COLLATE Latin1_General_100_BIN2,
                         plp.first_start,
                         plp.first_end + LEN(N'</ParameterList>') - plp.first_start
                     ) AS xml
                 )
        END
FROM #parameter_list_positions AS plp
JOIN #query_store_plan AS qsp
  ON qsp.plan_id = plp.plan_id
OPTION(RECOMPILE);

/*
Serial on purpose: the XML readers are costed high, so this went parallel,
and the parallel plan spent up to 2.7 s waiting on latches and exchanges
to shred lists that take 15 to 160 ms on one thread
*/
IF @query_plan_xml IS NOT NULL
BEGIN
    INSERT
        #parameter_shred
    WITH
        (TABLOCK)
    (
        plan_id,
        param_column,
        param_data_type,
        param_compiled_value,
        param_runtime_value
    )
    SELECT
        plan_id = @synthetic_plan_id,
        param_column =
            cr.c.value(N'@Column', N'sysname'),
        param_data_type =
            cr.c.value(N'@ParameterDataType', N'sysname'),
        param_compiled_value =
            cr.c.value(N'@ParameterCompiledValue', N'nvarchar(max)'),
        param_runtime_value =
            cr.c.value(N'@ParameterRuntimeValue', N'nvarchar(max)')
    FROM @query_plan_xml.nodes
    (
        N'declare default element namespace "http://schemas.microsoft.com/sqlserver/2004/07/showplan";
          (//StmtSimple[QueryPlan])[1]/QueryPlan//ParameterList/ColumnReference'
    ) AS cr (c)
    OPTION(RECOMPILE);
END;

INSERT
    #parameter_shred
WITH
    (TABLOCK)
(
    plan_id,
    param_column,
    param_data_type,
    param_compiled_value
)
SELECT
    pl.plan_id,
    param_column =
        cr.c.value(N'@Column', N'sysname'),
    param_data_type =
        cr.c.value(N'@ParameterDataType', N'sysname'),
    param_compiled_value =
        cr.c.value(N'@ParameterCompiledValue', N'nvarchar(max)')
FROM #parameter_lists AS pl
CROSS APPLY pl.last_parameter_list.nodes(N'/ParameterList/ColumnReference') AS cr (c)
OPTION(RECOMPILE, MAXDOP 1);

INSERT
    #parameter_shred
WITH
    (TABLOCK)
(
    plan_id,
    param_column,
    param_data_type,
    param_compiled_value
)
SELECT
    pl.plan_id,
    param_column =
        cr.c.value(N'@Column', N'sysname'),
    param_data_type =
        cr.c.value(N'@ParameterDataType', N'sysname'),
    param_compiled_value =
        cr.c.value(N'@ParameterCompiledValue', N'nvarchar(max)')
FROM #parameter_lists AS pl
CROSS APPLY pl.first_parameter_list.nodes(N'/ParameterList/ColumnReference') AS cr (c)
WHERE NOT EXISTS
      (
          SELECT
              1/0
          FROM #parameter_shred AS ps
          WHERE ps.plan_id = pl.plan_id
      )
OPTION(RECOMPILE);

/*
Clean the parameter values in a second pass over the materialized columns.

The earlier version read cr.c.value(N'@ParameterCompiledValue') four times in
this one statement, plus @Column and @ParameterDataType - nine .value() calls on
the same node. Against untyped XML the optimizer builds a separate XML Reader
table-valued function per call, ten of them stacked in nested-loop joins, and
each one re-parses the plan from scratch. That made this the procedure's single
largest cost on many-plan workloads (measured 13x slower on 500 plans than the
shred-once form below). Reading each attribute once into #parameter_shred and
applying the cleanup here on plain strings produces identical values.
*/
INSERT
    #query_parameters
WITH
    (TABLOCK)
(
    plan_id,
    parameter_name,
    parameter_data_type,
    parameter_compiled_value
)
SELECT
    ps.plan_id,
    parameter_name =
        LTRIM(RTRIM(ps.param_column)),
    parameter_data_type =
        LTRIM(RTRIM(ps.param_data_type)),
    parameter_compiled_value =
        CASE
            /*Neither a compiled nor a runtime value: never NULL, which is a value*/
            WHEN v.value IS NULL
            THEN N'?'
            /*
            SQL Server could not put the value in the plan: a value too long
            to convert (or encrypted), or an image, written as unreadable text
            */
            WHEN v.value LIKE N'Showplan: failed to convert%'
            AND  ps.param_data_type <> N'sql_variant'
            THEN N'?'
            WHEN ps.param_data_type = N'image'
            AND  v.value COLLATE Latin1_General_100_BIN2 <> N'NULL'
            THEN N'?'
            /*A vector is written bare, and a long one is cut before its closing bracket*/
            WHEN ps.param_data_type LIKE N'vector%'
            AND  v.value COLLATE Latin1_General_100_BIN2 <> N'NULL'
            THEN
                CASE
                    WHEN v.value LIKE N'[[]%]'
                    THEN N'N''' +
                         v.value +
                         N''''
                    ELSE N'?'
                END
            /*
            CLR types (geography, geometry, hierarchyid, and any other
            schema-qualified type) and sql_variant: the plan writes the bare
            text of the value, such as POINT (1 1), /1/2/ or Jan  5 2026 10:00AM.
            Pasted into the value list of sp_executesql that is a syntax
            error, or for sql_variant a number where a string was, so the
            value goes in as an N'...' string. A CLR value is written bare, so
            its quotes are doubled here. A sql_variant string is written with
            its quotes already doubled, so it is only wrapped; doubling it again
            would bind a different value.
            The engine parses the string into the type. This comes first so a
            value with parentheses is not taken apart below. A NULL stays NULL.
            */
            WHEN v.value COLLATE Latin1_General_100_BIN2 <> N'NULL'
            AND  ps.param_data_type = N'sql_variant'
            THEN N'N''' +
                 v.value +
                 N''''
            WHEN v.value COLLATE Latin1_General_100_BIN2 <> N'NULL'
            AND  ps.param_data_type LIKE N'%.%'
            THEN N'N''' +
                 REPLACE(v.value, N'''', N'''''') +
                 N''''
            /*Strip parentheses from values like (13)*/
            WHEN v.value LIKE N'(%)'
            THEN SUBSTRING
                 (
                     v.value,
                     2,
                     LEN(v.value) - 2
                 )
            /*Strip guid wrapper from values like {guid'...'}*/
            WHEN v.value LIKE N'{guid''%''}'
            THEN N'''' +
                 SUBSTRING
                 (
                     v.value,
                     7,
                     LEN(v.value) - 8
                 ) +
                 N''''
            /*
            The plan stores datetime and smalldatetime values as
            'yyyy-mm-dd hh:mi:ss.mmm'. The repro also sets the original
            DATEFORMAT and LANGUAGE, and under dmy (British, French, and
            others) those two types read that string as yyyy-dd-mm:
            '2026-01-05' binds as May 1, and '2026-01-13' fails with Msg 8114.
            A T in place of the space makes it ISO 8601, which every
            DATEFORMAT reads the same way. date, datetime2, and
            datetimeoffset ignore DATEFORMAT for this form, so they stay as is.
            */
            WHEN ps.param_data_type IN (N'datetime', N'smalldatetime')
            AND  v.value LIKE N'''[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9] [0-9][0-9]:%'''
            THEN STUFF(v.value, 12, 1, N'T')
            ELSE v.value
        END
FROM #parameter_shred AS ps
CROSS APPLY
(
    /*
    A parameter that was not sniffed has only a runtime value.
    T-SQL drops a backslash before a line break, and a line feed with it, so
    the backslash is doubled, and a CR LF or LF after it too
    */
    SELECT
        value =
            REPLACE
            (
                REPLACE
                (
                    REPLACE
                    (
                        ISNULL(ps.param_compiled_value, ps.param_runtime_value) COLLATE Latin1_General_100_BIN2,
                        N'\' + NCHAR(13),
                        N'\\' + NCHAR(13)
                    ),
                    N'\\' + NCHAR(13) + NCHAR(10),
                    N'\\' + NCHAR(13) + NCHAR(10) + NCHAR(13) + NCHAR(10)
                ),
                N'\' + NCHAR(10),
                N'\\' + NCHAR(10) + NCHAR(10)
            )
) AS v
OPTION(RECOMPILE);

INSERT
    #reproduction_warnings
WITH
    (TABLOCK)
(
    plan_id,
    warning_type,
    warning_message
)
SELECT DISTINCT
    ps.plan_id,
    warning_type = N'runtime parameter value',
    warning_message =
        N'The plan has no compiled value for ' +
        LTRIM(RTRIM(ps.param_column)) +
        N', so the repro uses its runtime value, from the execution the plan was captured from.'
FROM #parameter_shred AS ps
WHERE ps.param_compiled_value IS NULL
AND   ps.param_runtime_value IS NOT NULL
OPTION(RECOMPILE);

/*
Read the declaration list of each parameterized query text, once per text.
The end of the list is the parenthesis that closes the first one, so a
declaration such as decimal(18,2) does not end it, and only a comma at that
depth separates two parameters. Quoted and bracketed text is taken whole,
comments become a space, and tabs and line breaks outside quotes become
spaces. The walk jumps from one of those characters to the next.

A list that cannot be read in full gets a warning, never an error.

That walk is slow over thousands of texts, so the plain lists, which are most
of what Query Store holds, are read together first: no quote, bracket,
comment, default, XML character, tab or line break. The walk reads the rest,
and any plain list with an item that is not a name and a type.
*/
SELECT
    @current_table = N'reading parameter declaration lists';

INSERT
    #plain_lists
WITH
    (TABLOCK)
(
    query_text_id,
    query_sql_text,
    previous_close,
    next_close
)
SELECT
    qsqt.query_text_id,
    qsqt.query_sql_text,
    previous_close = 1,
    next_close =
        CHARINDEX(N')', qsqt.query_sql_text COLLATE Latin1_General_100_BIN2)
FROM #query_store_query_text AS qsqt
WHERE qsqt.query_sql_text LIKE N'(@%'
OPTION(RECOMPILE);

/*
In a plain list only a type, as in decimal(18,2), opens a second
parenthesis, so the list ends at the first ")" with no "(" since the ")"
before it. Each pass moves the other texts on by one ")". A list with no end
has a next_close of 0. The NULLIFs keep that out of the SUBSTRING lengths,
which can be worked out before the test for it
*/
/*Not @@ROWCOUNT: its reads fail with Msg 4083 after a reconnect*/
WHILE EXISTS
(
    SELECT
        1/0
    FROM #plain_lists AS pl
    WHERE pl.next_close > 0
    AND   CHARINDEX
          (
              N'(',
              SUBSTRING(pl.query_sql_text, pl.previous_close + 1, NULLIF(pl.next_close, 0) - pl.previous_close - 1)
          ) > 0
)
BEGIN
    UPDATE
        pl
    SET
        pl.previous_close = pl.next_close,
        pl.next_close =
            CHARINDEX(N')', pl.query_sql_text COLLATE Latin1_General_100_BIN2, pl.next_close + 1)
    FROM #plain_lists AS pl
    WHERE pl.next_close > 0
    AND   CHARINDEX
          (
              N'(',
              SUBSTRING(pl.query_sql_text, pl.previous_close + 1, NULLIF(pl.next_close, 0) - pl.previous_close - 1)
          ) > 0
    OPTION(RECOMPILE);
END;

/*
Anything that could hide a parenthesis or a comma starts before it, so it
is inside the list found above, and that list is left to the walk
*/
UPDATE
    pl
SET
    pl.list_xml =
        TRY_CAST
        (
            N'<p>' +
            REPLACE(REPLACE(l.list, N', @', N',@'), N',@', N'</p><p>@') +
            N'</p>' AS xml
        )
FROM #plain_lists AS pl
CROSS APPLY
(
    SELECT
        list =
            SUBSTRING(pl.query_sql_text, 2, NULLIF(pl.next_close, 0) - 2)
) AS l
WHERE pl.next_close > 0
AND   PATINDEX
      (
          N'%[''"=<>&[' + NCHAR(9) + NCHAR(10) + NCHAR(13) + N']%',
          l.list COLLATE Latin1_General_100_BIN2
      ) = 0
AND   CHARINDEX(N'--', l.list) = 0
AND   CHARINDEX(N'/*', l.list) = 0
OPTION(RECOMPILE);

/*
One row per item. Each item is read from the XML into a column first: as an
expression, every later use of it would read the XML again
*/
INSERT
    #declared_parameters
WITH
    (TABLOCK)
(
    query_text_id,
    list_item
)
SELECT
    pl.query_text_id,
    list_item =
        LTRIM(RTRIM(p.c.value(N'(./text())[1]', N'nvarchar(4000)')))
FROM #plain_lists AS pl
CROSS APPLY pl.list_xml.nodes(N'/p') AS p (c)
OPTION(RECOMPILE);

/*
An item that is not a name and a type keeps a NULL name. The binary
collation and nvarchar(4000) make this several times faster
*/
UPDATE
    dp
SET
    dp.parameter_name =
        CASE
            WHEN n.parameter_name LIKE N'@%'
            AND  t.parameter_data_type <> N''
            AND  CHARINDEX(N'@', t.parameter_data_type COLLATE Latin1_General_100_BIN2) = 0
            AND  DATALENGTH(n.parameter_name) <= 256
            AND  DATALENGTH(t.parameter_data_type) <= 256
            THEN n.parameter_name
        END,
    dp.parameter_data_type =
        CASE
            WHEN DATALENGTH(t.parameter_data_type) <= 256
            THEN t.parameter_data_type
        END
FROM #declared_parameters AS dp
CROSS APPLY
(
    SELECT
        name_end =
            NULLIF(CHARINDEX(N' ', dp.list_item COLLATE Latin1_General_100_BIN2), 0)
) AS s
CROSS APPLY
(
    SELECT
        parameter_name =
            SUBSTRING(dp.list_item, 1, s.name_end - 1),
        after_name =
            LTRIM(SUBSTRING(dp.list_item, s.name_end + 1, 4000))
) AS n
CROSS APPLY
(
    SELECT
        parameter_data_type =
            CASE
                WHEN SUBSTRING(n.after_name, 1, 3) COLLATE Latin1_General_100_CI_AS = N'AS '
                THEN LTRIM(STUFF(n.after_name, 1, 3, N''))
                ELSE n.after_name
            END
) AS t
OPTION(RECOMPILE);

INSERT
    #repro_text_starts
WITH
    (TABLOCK)
(
    query_text_id,
    declaration_end,
    text_start,
    declaration_failed
)
SELECT
    pl.query_text_id,
    declaration_end = pl.next_close,
    text_start = pl.next_close + 1,
    declaration_failed = 0
FROM #plain_lists AS pl
WHERE pl.list_xml IS NOT NULL
AND   NOT EXISTS
(
    SELECT
        1/0
    FROM #declared_parameters AS dp
    WHERE dp.query_text_id = pl.query_text_id
    AND   dp.parameter_name IS NULL
)
OPTION(RECOMPILE);

/*The lists left to the walk keep nothing from here*/
DELETE
    dp
FROM #declared_parameters AS dp
WHERE NOT EXISTS
(
    SELECT
        1/0
    FROM #repro_text_starts AS rts
    WHERE rts.query_text_id = dp.query_text_id
)
OPTION(RECOMPILE);

DECLARE
    @declaration_text_id bigint,
    @declaration_sql nvarchar(max),
    @declaration_length bigint,
    @declaration_position bigint,
    @declaration_close bigint,
    @declaration_found bigint,
    @declaration_chunk nvarchar(4000),
    @declaration_character nchar(1),
    @declaration_depth integer,
    @declaration_end bigint,
    @declaration_item nvarchar(max),
    @declaration_name nvarchar(max),
    @declaration_type nvarchar(max),
    @declaration_space bigint,
    @declaration_failed bit,
    @is_declaration bit,
    @declaration_cursor CURSOR;

SET @declaration_cursor =
    CURSOR
    LOCAL
    FAST_FORWARD
FOR
SELECT
    qsqt.query_text_id,
    qsqt.query_sql_text
FROM #query_store_query_text AS qsqt
WHERE qsqt.query_sql_text LIKE N'(%'
AND   NOT EXISTS
(
    SELECT
        1/0
    FROM #repro_text_starts AS rts
    WHERE rts.query_text_id = qsqt.query_text_id
);

OPEN @declaration_cursor;

FETCH NEXT
FROM @declaration_cursor
INTO
    @declaration_text_id,
    @declaration_sql;

WHILE @@FETCH_STATUS = 0
BEGIN
    SELECT
        @declaration_length = DATALENGTH(@declaration_sql) / 2,
        @declaration_position = 2,
        @declaration_depth = 1,
        @declaration_end = NULL,
        @declaration_item = N'',
        @declaration_failed = 0,
        @is_declaration = NULL;

    WHILE @declaration_position <= @declaration_length
    AND   @declaration_end IS NULL
    AND   ISNULL(@is_declaration, 1) = 1
    BEGIN
        SELECT
            @declaration_chunk =
                SUBSTRING(@declaration_sql COLLATE Latin1_General_100_BIN2, @declaration_position, 4000);

        SELECT
            @declaration_found =
                PATINDEX(N'%[-()''",/[]%', @declaration_chunk COLLATE Latin1_General_100_BIN2);

        /*The plain text before the next of those characters*/
        SELECT
            @declaration_item +=
                REPLACE
                (
                    REPLACE
                    (
                        REPLACE
                        (
                            CASE
                                WHEN @declaration_found = 0
                                THEN @declaration_chunk
                                ELSE SUBSTRING(@declaration_chunk, 1, @declaration_found - 1)
                            END,
                            NCHAR(9),
                            N' '
                        ),
                        NCHAR(10),
                        N' '
                    ),
                    NCHAR(13),
                    N' '
                );

        SELECT
            @declaration_position +=
                CASE
                    WHEN @declaration_found = 0
                    THEN DATALENGTH(@declaration_chunk) / 2
                    ELSE @declaration_found - 1
                END,
            @declaration_character =
                CASE
                    WHEN @declaration_found = 0
                    THEN NULL
                    ELSE SUBSTRING(@declaration_chunk, @declaration_found, 1)
                END,
            /*It is a declaration list only if its first word is a parameter*/
            @is_declaration =
                CASE
                    WHEN @is_declaration IS NULL
                    AND  LTRIM(@declaration_item) <> N''
                    THEN
                        CASE
                            WHEN LEFT(LTRIM(@declaration_item), 1) = N'@'
                            THEN 1
                            ELSE 0
                        END
                    ELSE @is_declaration
                END;

        IF  @declaration_character IN (N'-', N'/')
        AND SUBSTRING(@declaration_sql, @declaration_position, 2) IN (N'--', N'/*')
        BEGIN
            SELECT
                @declaration_close =
                    CASE
                        WHEN @declaration_character = N'/'
                        THEN NULLIF(CHARINDEX(N'*/', @declaration_sql COLLATE Latin1_General_100_BIN2, @declaration_position + 2), 0) + 2
                        ELSE NULLIF(CHARINDEX(NCHAR(10), @declaration_sql COLLATE Latin1_General_100_BIN2, @declaration_position + 2), 0) + 1
                    END;

            SELECT
                @declaration_item += N' ',
                @declaration_position = ISNULL(@declaration_close, @declaration_length + 1);

            CONTINUE;
        END;

        IF @declaration_character IS NULL
        BEGIN
            CONTINUE;
        END;

        /*Anything else before the first parameter: not a declaration list*/
        IF @is_declaration IS NULL
        BEGIN
            SELECT
                @is_declaration = 0;

            CONTINUE;
        END;

        IF @declaration_character IN (N'''', N'"', N'[')
        BEGIN
            SELECT
                @declaration_close =
                    CHARINDEX
                    (
                        CASE
                            WHEN @declaration_character = N'['
                            THEN N']'
                            ELSE @declaration_character
                        END,
                        @declaration_sql COLLATE Latin1_General_100_BIN2,
                        @declaration_position + 1
                    );

            IF @declaration_close = 0
            BEGIN
                SELECT
                    @declaration_position = @declaration_length + 1;
            END;
            ELSE
            BEGIN
                SELECT
                    @declaration_item +=
                        SUBSTRING
                        (
                            @declaration_sql COLLATE Latin1_General_100_BIN2,
                            @declaration_position,
                            @declaration_close - @declaration_position + 1
                        ),
                    @declaration_position = @declaration_close + 1;
            END;

            CONTINUE;
        END;

        IF  @declaration_depth = 1
        AND @declaration_character IN (N',', N')')
        BEGIN
            /*One whole parameter: @name [AS] type [= default] [OUTPUT]*/
            SELECT
                @declaration_item = LTRIM(RTRIM(@declaration_item));

            SELECT
                @declaration_item =
                    CASE
                        WHEN CHARINDEX(N'=', @declaration_item) > 0
                        THEN RTRIM(SUBSTRING(@declaration_item, 1, CHARINDEX(N'=', @declaration_item) - 1))
                        ELSE @declaration_item
                    END;

            SELECT
                @declaration_space = CHARINDEX(N' ', @declaration_item);

            SELECT
                @declaration_name =
                    CASE
                        WHEN @declaration_space > 0
                        THEN SUBSTRING(@declaration_item, 1, @declaration_space - 1)
                    END,
                @declaration_type =
                    CASE
                        WHEN @declaration_space > 0
                        THEN LTRIM(SUBSTRING(@declaration_item, @declaration_space + 1, DATALENGTH(@declaration_item) / 2))
                    END;

            IF @declaration_type COLLATE Latin1_General_100_CI_AS LIKE N'AS %'
            BEGIN
                SELECT
                    @declaration_type = LTRIM(STUFF(@declaration_type, 1, 3, N''));
            END;

            IF  @declaration_name LIKE N'@%'
            AND @declaration_type <> N''
            AND DATALENGTH(@declaration_name) <= 256
            AND DATALENGTH(@declaration_type) <= 256
            BEGIN
                INSERT
                    #declared_parameters
                WITH
                    (TABLOCK)
                (
                    query_text_id,
                    parameter_name,
                    parameter_data_type
                )
                VALUES
                (
                    @declaration_text_id,
                    @declaration_name,
                    @declaration_type
                );
            END;
            ELSE
            BEGIN
                SELECT
                    @declaration_failed = 1;
            END;

            SELECT
                @declaration_item = N'',
                @declaration_end =
                    CASE
                        WHEN @declaration_character = N')'
                        THEN @declaration_position
                    END,
                @declaration_position += 1;

            CONTINUE;
        END;

        SELECT
            @declaration_depth +=
                CASE @declaration_character
                     WHEN N'(' THEN 1
                     WHEN N')' THEN -1
                     ELSE 0
                END,
            @declaration_item += @declaration_character,
            @declaration_position += 1;
    END;

    IF @is_declaration = 1
    BEGIN
        INSERT
            #repro_text_starts
        WITH
            (TABLOCK)
        (
            query_text_id,
            declaration_end,
            text_start,
            declaration_failed
        )
        VALUES
        (
            @declaration_text_id,
            @declaration_end,
            @declaration_end + 1,
            CASE
                WHEN @declaration_end IS NULL
                THEN 1
                ELSE @declaration_failed
            END
        );
    END;

    FETCH NEXT
    FROM @declaration_cursor
    INTO
        @declaration_text_id,
        @declaration_sql;
END;

/*
A cached plan's statement text can start with the BEGIN of a block, with the
END of the block before it, or with ELSE. Running it fails, so the repro
starts after them. BEGIN TRANSACTION, END CONVERSATION and the other
statements that start with those words stay. Query Store keeps none of these
*/
IF @query_plan_xml IS NOT NULL
BEGIN
    DECLARE
        @rest_at_end nvarchar(max),
        @block_word bit = 0;

    DECLARE
        @rest nvarchar(max),
        @rest_at_begin nvarchar(max),
        @rest_length bigint,
        @skip bigint;

    DECLARE
        @comment_depth integer,
        @comment_at bigint,
        @comment_open bigint,
        @comment_close bigint;

    SELECT
        @rest =
            SUBSTRING
            (
                @synthetic_query_text,
                ISNULL
                (
                    (
                        SELECT
                            rts.text_start
                        FROM #repro_text_starts AS rts
                        WHERE rts.query_text_id = @synthetic_query_text_id
                    ),
                    1
                ),
                DATALENGTH(@synthetic_query_text) / 2
            ),
        @skip = 1;

    SELECT
        @rest_length = DATALENGTH(@rest) / 2;

    WHILE @skip > 0
    BEGIN
        /*Comments nest: find where the outer one ends, 1 when it does not*/
        IF @rest LIKE N'/*%'
        BEGIN
            SELECT
                @comment_depth = 1,
                @comment_at = 3;

            WHILE @comment_depth > 0
            BEGIN
                SELECT
                    @comment_open = CHARINDEX(N'/*', @rest, @comment_at),
                    @comment_close = CHARINDEX(N'*/', @rest, @comment_at);

                IF @comment_close = 0
                BEGIN
                    SELECT
                        @comment_at = 1;

                    BREAK;
                END;

                SELECT
                    @comment_depth +=
                        CASE
                            WHEN @comment_open > 0
                            AND  @comment_open < @comment_close
                            THEN 1
                            ELSE -1
                        END,
                    @comment_at =
                        CASE
                            WHEN @comment_open > 0
                            AND  @comment_open < @comment_close
                            THEN @comment_open + 2
                            ELSE @comment_close + 2
                        END;
            END;
        END;

        SELECT
            @skip =
                CASE
                    WHEN UNICODE(@rest) IN (9, 10, 13, 32)
                    THEN 1
                    /*The semicolon after END or ELSE*/
                    WHEN UNICODE(@rest) = 59
                    AND  (@block_word = 1 OR @rest_at_end IS NOT NULL)
                    THEN 1
                    WHEN @rest LIKE N'--%'
                    THEN ISNULL(NULLIF(CHARINDEX(NCHAR(10), @rest), 0), 0)
                    WHEN @rest LIKE N'/*%'
                    THEN @comment_at - 1
                    ELSE 0
                END;

        /*A word: the one after BEGIN decides whether that BEGIN goes*/
        IF @skip = 0
        BEGIN
            IF @rest_at_begin IS NOT NULL
            BEGIN
                IF @rest COLLATE Latin1_General_100_CI_AS + N' ' LIKE N'TRY[^a-z0-9_]%'
                BEGIN
                    SELECT
                        @skip = 3,
                        @rest_at_begin = NULL,
                        @block_word = 1;
                END;
                ELSE IF @rest COLLATE Latin1_General_100_CI_AS + N' ' LIKE N'CATCH[^a-z0-9_]%'
                BEGIN
                    SELECT
                        @skip = 5,
                        @rest_at_begin = NULL,
                        @block_word = 1;
                END;
                ELSE IF @rest COLLATE Latin1_General_100_CI_AS + N' ' LIKE N'TRAN[^a-z0-9_]%'
                     OR @rest COLLATE Latin1_General_100_CI_AS + N' ' LIKE N'TRANSACTION[^a-z0-9_]%'
                     OR @rest COLLATE Latin1_General_100_CI_AS + N' ' LIKE N'DISTRIBUTED[^a-z0-9_]%'
                     OR @rest COLLATE Latin1_General_100_CI_AS + N' ' LIKE N'DIALOG[^a-z0-9_]%'
                     OR @rest COLLATE Latin1_General_100_CI_AS + N' ' LIKE N'CONVERSATION[^a-z0-9_]%'
                     OR @rest COLLATE Latin1_General_100_CI_AS + N' ' LIKE N'ATOMIC[^a-z0-9_]%'
                BEGIN
                    SELECT
                        @rest = @rest_at_begin,
                        @rest_at_begin = NULL;

                    BREAK;
                END;
                ELSE
                BEGIN
                    SELECT
                        @rest_at_begin = NULL,
                        @block_word = 1;
                END;
            END;

            /*The word after END: TRY and CATCH go with it*/
            IF  @skip = 0
            AND @rest_at_end IS NOT NULL
            BEGIN
                IF @rest COLLATE Latin1_General_100_CI_AS + N' ' LIKE N'CONVERSATION[^a-z0-9_]%'
                BEGIN
                    SELECT
                        @rest = @rest_at_end;

                    BREAK;
                END;

                SELECT
                    @skip =
                        CASE
                            WHEN @rest COLLATE Latin1_General_100_CI_AS + N' ' LIKE N'TRY[^a-z0-9_]%'
                            THEN 3
                            WHEN @rest COLLATE Latin1_General_100_CI_AS + N' ' LIKE N'CATCH[^a-z0-9_]%'
                            THEN 5
                            ELSE 0
                        END,
                    @rest_at_end = NULL,
                    @block_word = 1;
            END;

            IF  @skip = 0
            AND @rest COLLATE Latin1_General_100_CI_AS + N' ' LIKE N'BEGIN[^a-z0-9_]%'
            BEGIN
                SELECT
                    @rest_at_begin = @rest,
                    @skip = 5;
            END;
            ELSE IF  @skip = 0
                 AND @rest COLLATE Latin1_General_100_CI_AS + N' ' LIKE N'END[^a-z0-9_]%'
            BEGIN
                SELECT
                    @rest_at_end = @rest,
                    @skip = 3;
            END;
            ELSE IF  @skip = 0
                 AND @rest COLLATE Latin1_General_100_CI_AS + N' ' LIKE N'ELSE[^a-z0-9_]%'
            BEGIN
                SELECT
                    @block_word = 1,
                    @skip = 4;
            END;
        END;

        SELECT
            @rest = STUFF(@rest, 1, @skip, N'')
        WHERE @skip > 0;
    END;

    /*Only a text that lost BEGIN, END or ELSE changes*/
    IF  @rest <> N''
    AND DATALENGTH(@rest) / 2 < @rest_length
    AND @block_word = 1
    BEGIN
        UPDATE
            rts
        SET
            rts.text_start = DATALENGTH(@synthetic_query_text) / 2 - DATALENGTH(@rest) / 2 + 1
        FROM #repro_text_starts AS rts
        WHERE rts.query_text_id = @synthetic_query_text_id;

        /*Not ROWCOUNT_BIG(): after a reconnect it raises Msg 4083*/
        IF NOT EXISTS
        (
            SELECT
                1/0
            FROM #repro_text_starts AS rts
            WHERE rts.query_text_id = @synthetic_query_text_id
        )
        BEGIN
            INSERT
                #repro_text_starts
            WITH
                (TABLOCK)
            (
                query_text_id,
                text_start
            )
            VALUES
            (
                @synthetic_query_text_id,
                DATALENGTH(@synthetic_query_text) / 2 - DATALENGTH(@rest) / 2 + 1
            );
        END;
    END;
END;

INSERT
    #reproduction_warnings
WITH
    (TABLOCK)
(
    plan_id,
    warning_type,
    warning_message
)
SELECT DISTINCT
    qsp.plan_id,
    warning_type = N'unreadable parameter declarations',
    warning_message =
        N'The parameter declaration list in the query text could not be read in full. ' +
        N'Check the declarations and the statement in the repro by hand before running it.'
FROM #query_store_plan AS qsp
JOIN #query_store_query AS qsq
  ON qsp.query_id = qsq.query_id
JOIN #repro_text_starts AS rts
  ON rts.query_text_id = qsq.query_text_id
WHERE rts.declaration_failed = 1
OPTION(RECOMPILE);

/*
Plans from early SQL Server 2016 builds have no parameter types, so take them
from the query text. A value that needs its type to be read becomes ?
*/
UPDATE
    qp
SET
    qp.parameter_data_type = dp.parameter_data_type,
    qp.parameter_compiled_value =
        CASE
            WHEN qp.parameter_compiled_value COLLATE Latin1_General_100_BIN2 = N'NULL'
            THEN qp.parameter_compiled_value
            WHEN dp.parameter_data_type IN (N'sql_variant', N'image')
            OR   dp.parameter_data_type LIKE N'%.%'
            OR   dp.parameter_data_type IN (N'geography', N'geometry', N'hierarchyid')
            OR   qp.parameter_compiled_value LIKE N'Showplan: failed to convert%'
            THEN N'?'
            WHEN dp.parameter_data_type IN (N'datetime', N'smalldatetime')
            AND  qp.parameter_compiled_value LIKE N'''[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9] [0-9][0-9]:%'''
            THEN STUFF(qp.parameter_compiled_value, 12, 1, N'T')
            ELSE qp.parameter_compiled_value
        END
FROM #query_parameters AS qp
JOIN #query_store_plan AS qsp
  ON qsp.plan_id = qp.plan_id
JOIN #query_store_query AS qsq
  ON qsq.query_id = qsp.query_id
JOIN #declared_parameters AS dp
  ON  dp.query_text_id = qsq.query_text_id
  AND dp.parameter_name = qp.parameter_name
WHERE qp.parameter_data_type IS NULL
OPTION(RECOMPILE);

/*
Fill in parameters declared in query text
but missing from the plan's ParameterList.
Uses ? as compiled value so the query cannot
be accidentally executed with incorrect values.
*/
SELECT
    @current_table = N'filling in missing parameters from query text';

INSERT
    #query_parameters
WITH
    (TABLOCK)
(
    plan_id,
    parameter_name,
    parameter_data_type,
    parameter_compiled_value
)
SELECT DISTINCT
    qsp.plan_id,
    dp.parameter_name,
    dp.parameter_data_type,
    parameter_compiled_value =
        N'?'
FROM #query_store_plan AS qsp
JOIN #query_store_query AS qsq
  ON qsp.query_id = qsq.query_id
JOIN #declared_parameters AS dp
  ON dp.query_text_id = qsq.query_text_id
WHERE NOT EXISTS
(
    SELECT
        1/0
    FROM #query_parameters AS qp
    WHERE qp.plan_id = qsp.plan_id
    AND   qp.parameter_name = dp.parameter_name
)
OPTION(RECOMPILE);

/*
Warn when parameters have no value in the plan
*/
INSERT
    #reproduction_warnings
WITH
    (TABLOCK)
(
    plan_id,
    warning_type,
    warning_message
)
SELECT DISTINCT
    qp.plan_id,
    warning_type = N'missing parameter values',
    warning_message =
        N'Some parameters have no value in the plan: they were not found in the plan ParameterList, or it has no value for them. ' +
        N'Their values are set to ? and must be filled in manually before executing.'
FROM #query_parameters AS qp
WHERE qp.parameter_compiled_value = N'?'
OPTION(RECOMPILE);

/*
Warn when a compiled value was probably cut off.

Plan XML keeps only the first 256 characters of a string value and the
first 127 bytes of a binary value. A value of exactly that size, for a
parameter whose type can hold more, was most likely longer, and the repro
would run with the shorter value without saying so.
*/
SELECT
    @current_table = N'checking for truncated parameter values';

INSERT
    #reproduction_warnings
WITH
    (TABLOCK)
(
    plan_id,
    warning_type,
    warning_message
)
SELECT DISTINCT
    qp.plan_id,
    warning_type = N'truncated parameter value',
    warning_message =
        N'The value of ' +
        qp.parameter_name +
        N' is as long as a plan keeps (256 characters, or 127 bytes for binary types) and its type can hold more, ' +
        N'so it was probably cut off. The repro runs with the shorter value.'
FROM #query_parameters AS qp
CROSS APPLY
(
    SELECT
        type_length =
            CASE
                WHEN qp.parameter_data_type LIKE N'%(max)'
                THEN 2147483647
                WHEN qp.parameter_data_type LIKE N'%(%)'
                THEN TRY_CAST
                     (
                         SUBSTRING
                         (
                             qp.parameter_data_type,
                             CHARINDEX(N'(', qp.parameter_data_type) + 1,
                             CHARINDEX(N')', qp.parameter_data_type) - CHARINDEX(N'(', qp.parameter_data_type) - 1
                         ) AS integer
                     )
            END,
        value_start =
            CASE
                WHEN qp.parameter_compiled_value LIKE N'N''%'
                THEN 3
                ELSE 2
            END
) AS t
WHERE
(
    (
        (
            qp.parameter_data_type LIKE N'%char(%'
        AND t.type_length > 256
        )
        OR qp.parameter_data_type IN (N'text', N'ntext', N'xml', N'sql_variant', N'json')
    )
AND qp.parameter_compiled_value LIKE N'%'''
AND DATALENGTH
    (
        /*Count the value as it was, without the doubled backslashes*/
        REPLACE(REPLACE(REPLACE(REPLACE(
            SUBSTRING
            (
                qp.parameter_compiled_value COLLATE Latin1_General_100_BIN2,
                t.value_start,
                CASE
                    WHEN DATALENGTH(qp.parameter_compiled_value) / 2 > t.value_start
                    THEN DATALENGTH(qp.parameter_compiled_value) / 2 - t.value_start
                    ELSE 0
                END
            ),
            N'''''', N''''),
            N'\\' + NCHAR(13) + NCHAR(10) + NCHAR(13) + NCHAR(10), N'\' + NCHAR(13) + NCHAR(10)),
            N'\\' + NCHAR(13), N'\' + NCHAR(13)),
            N'\\' + NCHAR(10) + NCHAR(10), N'\' + NCHAR(10))
    ) / 2 = 256
)
OR
(
    qp.parameter_data_type LIKE N'%binary(%'
AND qp.parameter_compiled_value LIKE N'0x%'
AND t.type_length > 127
AND DATALENGTH(qp.parameter_compiled_value) / 2 = 256
)
OPTION(RECOMPILE);

/*
Say why a value that the plan holds in no usable form became ?
*/
INSERT
    #reproduction_warnings
WITH
    (TABLOCK)
(
    plan_id,
    warning_type,
    warning_message
)
SELECT DISTINCT
    ps.plan_id,
    warning_type = N'parameter value not in plan',
    warning_message =
        N'The plan does not hold the value of ' +
        LTRIM(RTRIM(ps.param_column)) +
        CASE
            WHEN v.value LIKE N'Showplan: failed to convert%'
            AND  ps.param_data_type <> N'sql_variant'
            THEN N': it is too long for the plan, or it is encrypted.'
            WHEN ps.param_data_type = N'image'
            THEN N': SQL Server cannot write an image value in a plan.'
            ELSE N': the vector value was cut off.'
        END +
        N' Type it in where the repro has ?.'
FROM #parameter_shred AS ps
CROSS APPLY
(
    SELECT
        value =
            ISNULL(ps.param_compiled_value, ps.param_runtime_value)
) AS v
WHERE v.value COLLATE Latin1_General_100_BIN2 <> N'NULL'
AND
(
    (v.value LIKE N'Showplan: failed to convert%' AND ps.param_data_type <> N'sql_variant')
OR  ps.param_data_type = N'image'
OR  (
        ps.param_data_type LIKE N'vector%'
    AND v.value NOT LIKE N'[[]%]'
    )
)
OPTION(RECOMPILE);

/*
Warn when a quoted value lost something the plan does not keep.

A geography or geometry value is written as text with no SRID, so the repro
binds it with the type default (4326 for geography, 0 for geometry). A
sql_variant value is written with no base type, so the repro binds it as
nvarchar: an int or a datetime in a sql_variant column or compare behaves
differently from the same text. Only values that were quoted are named; a
NULL, or a ? for a missing value, binds as is.
*/
SELECT
    @current_table = N'checking for spatial and sql_variant parameter values';

INSERT
    #reproduction_warnings
WITH
    (TABLOCK)
(
    plan_id,
    warning_type,
    warning_message
)
SELECT DISTINCT
    qp.plan_id,
    warning_type = N'spatial parameter SRID',
    warning_message =
        N'The value of ' +
        qp.parameter_name +
        N' is a ' +
        qp.parameter_data_type +
        N' value, and the plan does not record its SRID. The repro binds it with the type default ' +
        N'(4326 for geography, 0 for geometry). If the original used another, set the SRID by hand.'
FROM #query_parameters AS qp
WHERE qp.parameter_data_type IN (N'sys.geography', N'sys.geometry')
AND   qp.parameter_compiled_value LIKE N'N''%'
OPTION(RECOMPILE);

INSERT
    #reproduction_warnings
WITH
    (TABLOCK)
(
    plan_id,
    warning_type,
    warning_message
)
SELECT DISTINCT
    qp.plan_id,
    warning_type = N'sql_variant parameter',
    warning_message =
        N'The value of ' +
        qp.parameter_name +
        N' is a sql_variant value, and the plan does not record the base type of the value. ' +
        N'The repro binds it as nvarchar. If the original was another type, such as int or datetime, change it by hand.'
FROM #query_parameters AS qp
WHERE qp.parameter_data_type = N'sql_variant'
AND   qp.parameter_compiled_value LIKE N'N''%'
OPTION(RECOMPILE);

/*
Check for plans too large to cast to XML.

The conversion is the test, so its result is kept: the embedded constants
and the final SELECT read the xml from #query_plan_xml. Each of them
converted every plan again before, which cost as much as this check.
*/
SELECT
    @current_table = N'checking for plans too large to cast to XML';

INSERT
    #query_plan_xml
WITH
    (TABLOCK)
(
    plan_id,
    query_plan_xml
)
SELECT
    qsp.plan_id,
    query_plan_xml =
        TRY_CAST(qsp.query_plan AS xml)
FROM #query_store_plan AS qsp
OPTION(RECOMPILE);

INSERT
    #reproduction_warnings
WITH
    (TABLOCK)
(
    plan_id,
    warning_type,
    warning_message
)
SELECT DISTINCT
    qpx.plan_id,
    warning_type = N'plan too large for XML parsing',
    warning_message =
        N'Query plan could not be cast to XML (likely too large). ' +
        N'Parameters and embedded constants cannot be extracted using XQuery. ' +
        N'Manual review of plan text required.'
FROM #query_plan_xml AS qpx
WHERE qpx.query_plan_xml IS NULL
OPTION(RECOMPILE);

/*
Detect OPTION(RECOMPILE) usage and extract embedded constants
*/
SELECT
    @current_table = N'checking for OPTION(RECOMPILE) and extracting embedded constants';

INSERT
    #reproduction_warnings
WITH
    (TABLOCK)
(
    plan_id,
    warning_type,
    warning_message
)
SELECT DISTINCT
    qsp.plan_id,
    warning_type = N'parameter embedding optimization',
    warning_message =
        N'Query uses OPTION(RECOMPILE) with parameter embedding optimization. ' +
        N'Literal values are embedded throughout the plan instead of using parameters. ' +
        N'Parameter alignment may be incomplete. Review embedded constants and original query text.'
FROM #query_store_plan AS qsp
JOIN #query_store_query AS qsq
  ON qsp.query_id = qsq.query_id
JOIN #query_store_query_text AS qsqt
  ON qsq.query_text_id = qsqt.query_text_id
WHERE qsqt.query_sql_text COLLATE Latin1_General_100_CI_AS LIKE N'%OPTION%(%RECOMPILE%)%'
OPTION(RECOMPILE);

/*
Extract embedded constants from plans with OPTION(RECOMPILE)
For plans that can be cast to XML, use XQuery

The plans are the ones the warning above just found with the same LIKE,
so they are read from its rows instead of searching every query text again
*/
SELECT
    @current_table = N'extracting embedded constants from plans';

DECLARE
    @all_rows bigint = 9223372036854775807;

INSERT
    #embedded_constants
WITH
    (TABLOCK)
(
    plan_id,
    constant_value
)
SELECT DISTINCT
    x.plan_id,
    constant_value =
        CASE
            WHEN cv.const_value LIKE N'(%)'
            THEN SUBSTRING
                 (
                     cv.const_value,
                     2,
                     LEN(cv.const_value) - 2
                 )
            ELSE LTRIM(RTRIM(cv.const_value))
        END
FROM
(
    SELECT TOP (@all_rows)
        rw.plan_id,
        qpx.query_plan_xml
    FROM #reproduction_warnings AS rw
    JOIN #query_plan_xml AS qpx
      ON qpx.plan_id = rw.plan_id
    WHERE rw.warning_type = N'parameter embedding optimization'
) AS x
CROSS APPLY
(
    /*A plan passed in @query_plan_xml: only the statement the script is for*/
    SELECT
        statement_xml =
            CASE
                WHEN @query_plan_xml IS NULL
                THEN x.query_plan_xml
                ELSE x.query_plan_xml.query
                     (
                         N'declare default element namespace "http://schemas.microsoft.com/sqlserver/2004/07/showplan";
                           (//StmtSimple[QueryPlan])[1]/QueryPlan'
                     )
            END
) AS st
CROSS APPLY
(
    /*Read the attribute once; each .value() call is its own XML reader*/
    SELECT TOP (@all_rows)
        const_value =
            c.const.value(N'@ConstValue', N'nvarchar(max)')
    FROM st.statement_xml.nodes
    (
        /*
        A table scan is a leaf, like the index operators. A filter is not, so only
        its own predicate is read, not the operators under it
        */
        N'declare namespace p="http://schemas.microsoft.com/sqlserver/2004/07/showplan";
          //p:IndexScan//p:Const,
          //p:TableScan//p:Const,
          //p:Filter/p:Predicate//p:Const'
    ) AS c (const)
) AS cv
/*
No IS NOT NULL test on the xml here: .nodes() returns no rows for NULL.
The TOPs and OPTIMIZE FOR keep the row estimates, and so the cost and the
memory grant, small, however many plans there are.
*/
OPTION(RECOMPILE, MAXDOP 1, OPTIMIZE FOR (@all_rows = 1));

/*
Check for encrypted modules and restricted text
*/
SELECT
    @current_table = N'checking for encrypted modules and restricted text';

INSERT
    #reproduction_warnings
WITH
    (TABLOCK)
(
    plan_id,
    warning_type,
    warning_message
)
SELECT DISTINCT
    qsp.plan_id,
    warning_type =
        CASE
            WHEN qsqt.is_part_of_encrypted_module = 1
            THEN N'encrypted module'
            WHEN qsqt.has_restricted_text = 1
            THEN N'restricted text'
        END,
    warning_message =
        CASE
            WHEN qsqt.is_part_of_encrypted_module = 1
            THEN N'Query is part of an encrypted module. Full query text may not be available.'
            WHEN qsqt.has_restricted_text = 1
            THEN N'Query has restricted text. Full query text may not be available due to permissions or other restrictions.'
        END
FROM #query_store_plan AS qsp
JOIN #query_store_query AS qsq
  ON qsp.query_id = qsq.query_id
JOIN #query_store_query_text AS qsqt
  ON qsq.query_text_id = qsqt.query_text_id
WHERE qsqt.is_part_of_encrypted_module = 1
OR    qsqt.has_restricted_text = 1
OPTION(RECOMPILE);

/*
Check for dispatcher plans (parameter sensitive plan optimization)
If a plan is a dispatcher, warn and provide the variant query IDs.

The test is on the plan, not on its query. A parent query can have
regular plans next to its dispatcher, and keying on the parent query
skipped those runnable plans whenever one of its variants was in the
results too.
*/
IF @sql_2022_views = 1
BEGIN
    SELECT
        @current_table = N'checking for dispatcher plans';

    INSERT
        #reproduction_warnings
    WITH
        (TABLOCK)
    (
        plan_id,
        warning_type,
        warning_message
    )
    SELECT DISTINCT
        qsp.plan_id,
        warning_type = N'dispatcher plan',
        warning_message =
            N'This is a dispatcher plan for parameter sensitive plan optimization. ' +
            N'No executable query can be generated for dispatcher plans. ' +
            N'Use the following variant query IDs to generate repro scripts: ' +
            STUFF
            (
                (
                    SELECT
                        N', ' +
                        RTRIM(qsqv.query_variant_query_id)
                    FROM #query_store_query_variant AS qsqv
                    WHERE qsqv.dispatcher_plan_id = qsp.plan_id
                    ORDER BY
                        qsqv.query_variant_query_id
                    FOR XML
                        PATH(N''),
                        TYPE
                ).value(N'./text()[1]', N'nvarchar(max)'),
                1,
                2,
                N''
            )
    FROM #query_store_plan AS qsp
    WHERE EXISTS
          (
              SELECT
                  1/0
              FROM #query_store_query_variant AS qsqv
              WHERE qsqv.dispatcher_plan_id = qsp.plan_id
          )
    OPTION(RECOMPILE);
END;

/*
Checks of a plan passed as XML: whether it is a parameter sensitive plan
variant, whether it has a statement with a query plan, and whether its text
has variables that nothing declares.
*/
DECLARE
    @xml_variant bit = 0;

IF @query_plan_xml IS NOT NULL
BEGIN
    SELECT
        @current_table = N'checking the plan passed as XML';

    DECLARE
        @xml_text nvarchar(max),
        @xml_text_length bigint,
        @xml_hint_start bigint,
        @xml_at bigint = 1,
        @xml_next bigint,
        @xml_close bigint,
        @xml_character nchar(1),
        @xml_variable bit = 0,
        /*The declared names, and what the variable check last read*/
        @xml_declared nvarchar(max) = N'|',
        @xml_declare_list bit = 0,
        @xml_parentheses integer = 0,
        @xml_after bigint = 1,
        @xml_gap nvarchar(max),
        @xml_before nvarchar(max) = N'',
        @xml_name nvarchar(130);

    /*The statement of the repro, upper cased, without trailing blanks and semicolons*/
    SELECT
        @xml_text =
            UPPER
            (
                SUBSTRING
                (
                    @synthetic_query_text,
                    ISNULL
                    (
                        (
                            SELECT
                                rts.text_start
                            FROM #repro_text_starts AS rts
                            WHERE rts.query_text_id = @synthetic_query_text_id
                        ),
                        1
                    ),
                    DATALENGTH(@synthetic_query_text) / 2
                )
            ) COLLATE Latin1_General_100_BIN2;

    SELECT
        @xml_text_length =
            DATALENGTH(@xml_text) / 2 + 1 -
            PATINDEX
            (
                N'%[^ ;' + NCHAR(9) + NCHAR(10) + NCHAR(13) + N']%',
                REVERSE(@xml_text)
            );

    SELECT
        @xml_text = LEFT(@xml_text, @xml_text_length),
        @xml_hint_start =
            @xml_text_length -
            NULLIF(CHARINDEX(REVERSE(N'PLAN PER VALUE('), REVERSE(LEFT(@xml_text, @xml_text_length))), 0) -
            LEN(N'PLAN PER VALUE(') + 2;

    /*
    A variant: its plan says so, or its text ends in the hint. The words
    inside a string do not end a statement that way.
    */
    IF @query_plan_xml.exist
       (
           N'declare default element namespace "http://schemas.microsoft.com/sqlserver/2004/07/showplan";
             (//StmtSimple[QueryPlan])[1]/QueryPlan[@QueryVariantID]'
       ) = 1
    OR
    (
          @xml_hint_start > 8
      AND SUBSTRING(@xml_text, @xml_hint_start - 8, 8) = N'OPTION ('
      AND CHARINDEX(N'))', @xml_text, @xml_hint_start) = @xml_text_length - 2
      AND RIGHT(@xml_text, 3) = N')))'
    )
    BEGIN
        SELECT
            @xml_variant = 1;
    END;

    IF @query_plan_xml.exist
       (
           N'declare default element namespace "http://schemas.microsoft.com/sqlserver/2004/07/showplan";
             //StmtSimple[QueryPlan]'
       ) = 0
    BEGIN
        INSERT
            #reproduction_warnings
        WITH
            (TABLOCK)
        (
            plan_id,
            warning_type,
            warning_message
        )
        VALUES
        (
            @synthetic_plan_id,
            N'no usable plan',
            N'No statement in this plan document has a query plan that the script can use, so it holds the first statement. ' +
            ISNULL
            (
                N'The document has a cursor, ' +
                @query_plan_xml.value
                (
                    N'declare default element namespace "http://schemas.microsoft.com/sqlserver/2004/07/showplan";
                      (//StmtCursor/CursorPlan/@CursorName)[1]',
                    N'nvarchar(128)'
                ) +
                N', whose query is not in the script. ',
                N''
            ) +
            N'Pass the plan of the statement that you want to run.'
        );
    END;

    /*
    Without a parameter list, an @name outside strings, names and comments is
    a variable that the script does not declare. A header declares its own.
    */
    IF  NOT EXISTS
        (
            SELECT
                1/0
            FROM #query_parameters AS qp
            WHERE qp.plan_id = @synthetic_plan_id
        )
    AND NOT EXISTS
        (
            SELECT
                1/0
            FROM #reproduction_warnings AS rw
            WHERE rw.plan_id = @synthetic_plan_id
            AND   rw.warning_type = N'object header in statement text'
        )
    AND CHARINDEX(N'@', @xml_text) > 0
    BEGIN
        WHILE @xml_variable = 0
        BEGIN
            SELECT
                @xml_next =
                    PATINDEX
                    (
                        N'%[[''"@/(),;-]%',
                        SUBSTRING(@xml_text, @xml_at, @xml_text_length)
                    );

            IF @xml_next = 0
            BEGIN
                BREAK;
            END;

            SELECT
                @xml_at = @xml_at + @xml_next - 1;

            SELECT
                @xml_character = SUBSTRING(@xml_text, @xml_at, 1);

            /*The code before this position, comments and blanks left out*/
            SELECT
                @xml_gap =
                    RTRIM
                    (
                        REPLACE
                        (
                            REPLACE
                            (
                                REPLACE
                                (
                                    SUBSTRING(@xml_text, @xml_after, @xml_at - @xml_after),
                                    NCHAR(13),
                                    N' '
                                ),
                                NCHAR(10),
                                N' '
                            ),
                            NCHAR(9),
                            N' '
                        )
                    );

            IF @xml_gap <> N''
            BEGIN
                SELECT
                    @xml_before = @xml_gap;
            END;

            /*Where the string, name, comment or @name that starts here ends*/
            SELECT
                @xml_close =
                    CASE
                        WHEN @xml_character IN (N'''', N'"')
                        THEN CHARINDEX(@xml_character, @xml_text, @xml_at + 1)
                        WHEN @xml_character = N'['
                        THEN CHARINDEX(N']', @xml_text, @xml_at + 1)
                        WHEN SUBSTRING(@xml_text, @xml_at, 2) = N'--'
                        THEN CHARINDEX(NCHAR(10), @xml_text, @xml_at + 2)
                        WHEN SUBSTRING(@xml_text, @xml_at, 2) = N'/*'
                        THEN NULLIF(CHARINDEX(N'*/', @xml_text, @xml_at + 2), 0) + 1
                        WHEN SUBSTRING(@xml_text, @xml_at, 2) = N'@@'
                        THEN @xml_at + 1
                        ELSE @xml_at
                    END;

            IF  @xml_character = N'@'
            AND SUBSTRING(@xml_text, @xml_at + 1, 1) LIKE N'[A-Z0-9_#]'
            AND
            (
                 @xml_at = 1
              OR SUBSTRING(@xml_text, @xml_at - 1, 1) NOT LIKE N'[A-Z0-9_@$#.]'
            )
            BEGIN
                SELECT
                    @xml_name =
                        LEFT
                        (
                            SUBSTRING(@xml_text, @xml_at, 129),
                            PATINDEX(N'%[^A-Z0-9_@$#]%', SUBSTRING(@xml_text, @xml_at + 1, 128) + N' ')
                        );

                /*Declared: the name after DECLARE, or after a comma of its list*/
                IF N' ' + @xml_before LIKE N'%[^A-Z0-9_@$#]DECLARE'
                OR
                (
                      @xml_declare_list = 1
                  AND @xml_parentheses = 0
                  AND @xml_before LIKE N'%,'
                )
                BEGIN
                    SELECT
                        @xml_declared += @xml_name + N'|',
                        @xml_declare_list = 1;
                END;
                ELSE IF CHARINDEX(N'|' + @xml_name + N'|', @xml_declared) = 0
                BEGIN
                    SELECT
                        @xml_variable = 1;
                END;
            END;

            SELECT
                @xml_parentheses +=
                    CASE @xml_character
                        WHEN N'(' THEN 1
                        WHEN N')' THEN -1
                        ELSE 0
                    END,
                @xml_declare_list =
                    CASE
                        WHEN @xml_character = N';'
                        THEN 0
                        ELSE @xml_declare_list
                    END,
                /*A comment does not change what comes before the next name*/
                @xml_before =
                    CASE
                        WHEN SUBSTRING(@xml_text, @xml_at, 2) IN (N'--', N'/*')
                        THEN @xml_before
                        ELSE @xml_character
                    END;

            /*An unclosed string or comment runs to the end*/
            IF ISNULL(@xml_close, 0) < @xml_at
            BEGIN
                BREAK;
            END;

            SELECT
                @xml_at = @xml_close + 1,
                @xml_after = @xml_close + 1;
        END;

        IF @xml_variable = 1
        BEGIN
            INSERT
                #reproduction_warnings
            WITH
                (TABLOCK)
            (
                plan_id,
                warning_type,
                warning_message
            )
            VALUES
            (
                @synthetic_plan_id,
                N'local variables',
                N'The statement text has variables that the plan has no values for. Declare them by hand, with their values, before running the script.'
            );
        END;
    END;
END;

/*
A parameter sensitive plan variant query carries the hint that ties it to
its dispatcher in its text, as OPTION (PLAN PER VALUE(...)). That hint can't
be run (Msg 102), so the repro is built without it; see psp below.
*/
SELECT
    @current_table = N'checking for parameter sensitive plan variants';

/*
The search runs once per text here. The repro builder below used it in a
CROSS APPLY, and the optimizer copied it into every expression that used
the PSP-free text, so each text was searched about six times under the
column collation.

Only a query that is a parameter sensitive plan variant, with a row in
#query_store_query_variant or marked so above for a plan passed as XML, has
the hint taken out. A query whose own text
holds the characters PLAN PER VALUE( inside a string literal is left alone,
and where sys.query_store_query_variant does not exist (before SQL Server
2022) the table is empty and no text is changed.
*/
INSERT
    #psp_hint_starts
WITH
    (TABLOCK)
(
    query_text_id,
    hint_start
)
SELECT
    qsqt.query_text_id,
    hint_start =
        DATALENGTH(qsqt.query_sql_text) / 2 -
        CHARINDEX(REVERSE(N'PLAN PER VALUE('), REVERSE(qsqt.query_sql_text)) -
        LEN(N'PLAN PER VALUE(') + 2
FROM #query_store_query_text AS qsqt
WHERE CHARINDEX(N'PLAN PER VALUE(', qsqt.query_sql_text) > 0
AND
(
      @xml_variant = 1
   OR EXISTS
      (
          SELECT
              1/0
          FROM #query_store_query AS qsq
          JOIN #query_store_query_variant AS qsqv
            ON qsqv.query_variant_query_id = qsq.query_id
          WHERE qsq.query_text_id = qsqt.query_text_id
      )
)
OPTION(RECOMPILE);

/*
The text without the hint, for the repro. The hint is the last PLAN PER
VALUE( in the text and ends at the first )) after it, where its last
predicate_range closes. Query Store writes it either as its own clause,
" option (PLAN PER VALUE(...))", or first in the query's own OPTION
clause, "OPTION ( PLAN PER VALUE(...), LOOP JOIN)". This ran in the repro
builder for every plan, and every expression there that used the text
ran it again.
*/
UPDATE
    phs
SET
    phs.query_sql_text =
        CASE
            WHEN psp_hint.hint IS NULL
            THEN qsqt.query_sql_text
            ELSE
                REPLACE
                (
                    REPLACE
                    (
                        REPLACE
                        (
                            qsqt.query_sql_text,
                            N' option (' + psp_hint.hint + N')',
                            N''
                        ),
                        psp_hint.hint + N', ',
                        N''
                    ),
                    N', ' + psp_hint.hint,
                    N''
                )
        END
FROM #psp_hint_starts AS phs
JOIN #query_store_query_text AS qsqt
  ON qsqt.query_text_id = phs.query_text_id
CROSS APPLY
(
    SELECT
        hint =
            CASE
                WHEN phs.hint_start > 0
                AND  CHARINDEX(N'))', qsqt.query_sql_text, phs.hint_start) > 0
                THEN SUBSTRING
                     (
                         qsqt.query_sql_text,
                         phs.hint_start,
                         CHARINDEX(N'))', qsqt.query_sql_text, phs.hint_start) + 2 - phs.hint_start
                     )
            END
) AS psp_hint
OPTION(RECOMPILE);

INSERT
    #reproduction_warnings
WITH
    (TABLOCK)
(
    plan_id,
    warning_type,
    warning_message
)
SELECT DISTINCT
    qsp.plan_id,
    warning_type = N'PSP variant',
    warning_message =
        N'Query is a parameter sensitive plan variant' +
        ISNULL(N' of parent query ' + RTRIM(qsqv.parent_query_id), N'') +
        N'. The PLAN PER VALUE hint in its text cannot be run, so it was removed from the repro. ' +
        N'SQL Server picks the variant again when the repro runs.'
FROM #query_store_plan AS qsp
JOIN #query_store_query AS qsq
  ON qsp.query_id = qsq.query_id
JOIN #psp_hint_starts AS phs
  ON phs.query_text_id = qsq.query_text_id
LEFT JOIN #query_store_query_variant AS qsqv
  ON qsqv.query_variant_query_id = qsq.query_id
OPTION(RECOMPILE);

/*
Warn when control characters were replaced in the query text
*/
SELECT
    @current_table = N'checking for control characters in query text';

INSERT
    #reproduction_warnings
WITH
    (TABLOCK)
(
    plan_id,
    warning_type,
    warning_message
)
SELECT DISTINCT
    qsp.plan_id,
    warning_type = N'control characters',
    warning_message =
        N'Query text has control characters or other characters that XML cannot show. They were replaced with ? in the repro, ' +
        N'so a string literal that held one no longer matches the original.'
FROM #query_store_plan AS qsp
JOIN #query_store_query AS qsq
  ON qsp.query_id = qsq.query_id
JOIN #query_store_query_text AS qsqt
  ON qsq.query_text_id = qsqt.query_text_id
WHERE qsqt.has_control_characters = 1
OPTION(RECOMPILE);

/*
Warn on internal queries that only SQL Server itself can run: the StatMan
queries of a statistics update fail with Msg 195 ('StatMan' is not a
recognized built-in function name), and full-text population queries
fail with Msg 156 near 'fulltextkey'. A text that starts with (Dummy int) is
one that SQL Server runs itself while it changes a table.
*/
SELECT
    @current_table = N'checking for internal queries';

INSERT
    #reproduction_warnings
WITH
    (TABLOCK)
(
    plan_id,
    warning_type,
    warning_message
)
SELECT DISTINCT
    qsp.plan_id,
    warning_type = N'internal query',
    warning_message =
        CASE
            WHEN qsqt.query_sql_text LIKE N'%StatMan(%[_]MS[_]UPDSTATS[_]TBL%'
            THEN N'Query is an internal statistics update (StatMan). Only UPDATE STATISTICS or an automatic statistics update can run it, ' +
                 N'so the repro fails with Msg 195. To reproduce it, update the statistics on the table.'
            WHEN qsqt.query_sql_text LIKE N'(Dummy int)%'
            THEN N'Query is an internal statement that SQL Server runs itself while it changes a table. The repro fails with Msg 102, ' +
                 N'and without (Dummy int) it would change the table. To reproduce it, run the ALTER TABLE that started it on a copy of the table.'
            ELSE N'Query is an internal full-text index population query. Only the full-text engine can run it, ' +
                 N'so the repro fails with Msg 156.'
        END
FROM #query_store_plan AS qsp
JOIN #query_store_query AS qsq
  ON qsp.query_id = qsq.query_id
JOIN #query_store_query_text AS qsqt
  ON qsq.query_text_id = qsqt.query_text_id
WHERE qsqt.query_sql_text LIKE N'%StatMan(%[_]MS[_]UPDSTATS[_]TBL%'
OR    qsqt.query_sql_text LIKE N'%column fulltextkey%'
OR    qsqt.query_sql_text LIKE N'(Dummy int)%'
OPTION(RECOMPILE);

/*
Check for temp tables and table variables in query text
*/
SELECT
    @current_table = N'checking for temp tables and table variables';

INSERT
    #query_text_normalized
WITH
    (TABLOCK)
(
    query_text_id,
    query_sql_text_normalized
)
SELECT
    qsqt.query_text_id,
    query_sql_text_normalized =
        REPLACE
        (
            REPLACE
            (
                REPLACE
                (
                    REPLACE
                    (
                        REPLACE
                        (
                            REPLACE
                            (
                                UPPER(qsqt.query_sql_text) COLLATE Latin1_General_100_BIN2,
                                NCHAR(13),
                                N' '
                            ),
                            NCHAR(10),
                            N' '
                        ),
                        NCHAR(9),
                        N' '
                    ),
                    N' ',
                    NCHAR(1) + NCHAR(2)
                ),
                NCHAR(2) + NCHAR(1),
                N''
            ),
            NCHAR(1) + NCHAR(2),
            N' '
        )
FROM #query_store_query_text AS qsqt
OPTION(RECOMPILE);

/*
Plans can be megabytes, so each is searched here once, and only for names
that the text can hold. The text that comes with a plan in XML mode can be cut
off, so there the plan is always searched.
*/
UPDATE
    qsp
SET
    qsp.has_operators =
        CASE
            WHEN CHARINDEX(N'<RelOp ', qsp.query_plan COLLATE Latin1_General_100_BIN2) > 0
            THEN 1
            ELSE 0
        END,
    qsp.has_temp_table =
        CASE
            WHEN @query_plan_xml IS NULL
            AND  CHARINDEX(N'#', qtn.query_sql_text_normalized) = 0
            THEN 0
            WHEN CHARINDEX(N'Table="[#', qsp.query_plan COLLATE Latin1_General_100_BIN2) > 0
            THEN 1
            ELSE 0
        END,
    qsp.has_table_variable =
        CASE
            WHEN @query_plan_xml IS NULL
            AND  CHARINDEX(N'@', qtn.query_sql_text_normalized) = 0
            THEN 0
            WHEN CHARINDEX(N'Table="[@', qsp.query_plan COLLATE Latin1_General_100_BIN2) > 0
            THEN 1
            ELSE 0
        END,
    qsp.has_trigger_table =
        CASE
            WHEN @query_plan_xml IS NULL
            AND  CHARINDEX(N'INSERTED', qtn.query_sql_text_normalized) = 0
            AND  CHARINDEX(N'DELETED', qtn.query_sql_text_normalized) = 0
            THEN 0
            WHEN CHARINDEX(N'PhysicalOp="Inserted Scan"', qsp.query_plan COLLATE Latin1_General_100_BIN2) > 0
            OR   CHARINDEX(N'PhysicalOp="Deleted Scan"', qsp.query_plan COLLATE Latin1_General_100_BIN2) > 0
            OR   CHARINDEX(N'<Object Table="[inserted]"', qsp.query_plan COLLATE Latin1_General_100_BIN2) > 0
            OR   CHARINDEX(N'<Object Table="[deleted]"', qsp.query_plan COLLATE Latin1_General_100_BIN2) > 0
            THEN 1
            ELSE 0
        END
FROM #query_store_plan AS qsp
JOIN #query_store_query AS qsq
  ON qsq.query_id = qsp.query_id
JOIN #query_text_normalized AS qtn
  ON qtn.query_text_id = qsq.query_text_id
OPTION(RECOMPILE);

/*
Statements whose text does not run as Query Store keeps it. remaining is the
text from the first word of the statement, past white space and comments.
*/
SELECT
    @current_table = N'checking for statements that cannot run as written';

CREATE TABLE
    #statement_leads
(
    query_text_id bigint NOT NULL,
    remaining nvarchar(max) COLLATE Latin1_General_100_BIN2 NULL,
    statement_kind nvarchar(10) NULL
);

INSERT
    #statement_leads
WITH
    (TABLOCK)
(
    query_text_id,
    remaining
)
SELECT
    qsqt.query_text_id,
    remaining =
        SUBSTRING
        (
            ISNULL(phs.query_sql_text, qsqt.query_sql_text),
            ISNULL(rts.text_start, 1),
            DATALENGTH(ISNULL(phs.query_sql_text, qsqt.query_sql_text)) / 2
        )
FROM #query_store_query_text AS qsqt
LEFT JOIN #psp_hint_starts AS phs
  ON phs.query_text_id = qsqt.query_text_id
LEFT JOIN #repro_text_starts AS rts
  ON rts.query_text_id = qsqt.query_text_id
OPTION(RECOMPILE);

DECLARE
    @leads_stripped bigint = 1,
    @white_space nvarchar(10) = N' ' + NCHAR(9) + NCHAR(10) + NCHAR(13);

/*One run of white space or one comment per text each time around*/
WHILE @leads_stripped > 0
BEGIN
    SELECT
        @leads_stripped = 0;

    UPDATE
        sl
    SET
        /*Not ROWCOUNT_BIG(): its reads fail with Msg 4083 after a reconnect*/
        @leads_stripped = 1,
        sl.remaining = SUBSTRING(sl.remaining, x.skip + 1, DATALENGTH(sl.remaining) / 2)
    FROM #statement_leads AS sl
    CROSS APPLY
    (
        SELECT
            skip =
                CASE
                    WHEN sl.remaining LIKE N'[' + @white_space + N']%'
                    THEN PATINDEX(N'%[^' + @white_space + N']%', sl.remaining) - 1
                    WHEN sl.remaining LIKE N'--%'
                    THEN CHARINDEX(NCHAR(10), sl.remaining)
                    WHEN sl.remaining LIKE N'/*%'
                    THEN NULLIF(CHARINDEX(N'*/', sl.remaining, 3), 0) + 1
                END
    ) AS x
    WHERE x.skip > 0
    OPTION(RECOMPILE);
END;

/*
Names without a schema were read in the default schema of the query: that of
the user, or of the object for a statement of a procedure (-2). Only plans
where that is not dbo are read.
*/
SELECT
    @current_table = N'checking for names without a schema';

CREATE TABLE
    #default_schemas
(
    plan_id bigint NOT NULL,
    query_text_id bigint NOT NULL,
    schema_id integer NOT NULL,
    schema_name sysname NULL
);

INSERT
    #default_schemas
WITH
    (TABLOCK)
(
    plan_id,
    query_text_id,
    schema_id,
    schema_name
)
SELECT DISTINCT
    qsp.plan_id,
    qsq.query_text_id,
    qcs.default_schema_id,
    schema_name =
        CASE
            WHEN qcs.default_schema_id = -2
            THEN OBJECT_SCHEMA_NAME(qsq.object_id, qsq.database_id)
        END
FROM #query_store_plan AS qsp
JOIN #query_store_query AS qsq
  ON qsp.query_id = qsq.query_id
JOIN #query_context_settings AS qcs
  ON qsq.context_settings_id = qcs.context_settings_id
WHERE qcs.default_schema_id > 1
OR    qcs.default_schema_id = -2
OPTION(RECOMPILE);

IF EXISTS
(
    SELECT
        1/0
    FROM #default_schemas AS ds
    WHERE ds.schema_id > 1
)
BEGIN
    SELECT
        @sql = @isolation_level;

    SELECT
        @sql += N'
UPDATE
    ds
SET
    ds.schema_name = s.name
FROM #default_schemas AS ds
JOIN ' + @database_name_quoted + N'.sys.schemas AS s
  ON s.schema_id = ds.schema_id
OPTION(RECOMPILE/*sp_QueryReproBuilder own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    EXECUTE sys.sp_executesql
        @sql;
END;

DELETE
    ds
FROM #default_schemas AS ds
WHERE ds.schema_name IS NULL
OR    ds.schema_name = N'dbo'
OPTION(RECOMPILE);

CREATE TABLE
    #schema_tables
(
    query_text_id bigint NOT NULL,
    schema_name sysname NOT NULL,
    table_name sysname NOT NULL,
    table_pattern nvarchar(400) COLLATE Latin1_General_100_BIN2 NOT NULL,
    INDEX query_text_id CLUSTERED (query_text_id)
);

IF EXISTS
(
    SELECT
        1/0
    FROM #default_schemas AS ds
)
BEGIN
    /*
    The names that stand where a table can, found by cutting each text there
    once, that are tables, views, synonyms, or table functions of the default schema.
    One document for all texts.
    */
    DECLARE
        @table_pieces xml =
            TRY_CONVERT
            (
                xml,
                (
                    SELECT
                        N'<x i="' + c.id + N'">' +
                        REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                            qtn.query_sql_text_normalized,
                        N'&', N'&amp;'),
                        N'<', N'&lt;'),
                        N'>', N'&gt;'),
                        N'FROM ', c.cut),
                        N'JOIN ', c.cut),
                        N'INTO ', c.cut),
                        N'UPDATE ', c.cut),
                        N'DELETE ', c.cut),
                        N'MERGE ', c.cut),
                        N'USING ', c.cut),
                        N'INSERT ', c.cut),
                        N'TABLE ', c.cut),
                        N'APPLY ', c.cut) +
                        N'</x>'
                    FROM #query_text_normalized AS qtn
                    CROSS APPLY
                    (
                        SELECT
                            id = CONVERT(nvarchar(20), qtn.query_text_id),
                            cut = N'</x><x i="' + CONVERT(nvarchar(20), qtn.query_text_id) + N'">'
                    ) AS c
                    WHERE EXISTS
                    (
                        SELECT
                            1/0
                        FROM #default_schemas AS ds
                        WHERE ds.query_text_id = qtn.query_text_id
                    )
                    FOR XML
                        PATH(N''),
                        TYPE
                ).value(N'.', N'nvarchar(max)')
            );

    CREATE TABLE
        #table_words
    (
        query_text_id bigint NOT NULL,
        table_word nvarchar(300) COLLATE Latin1_General_100_BIN2 NULL
    );

    INSERT
        #table_words
    WITH
        (TABLOCK)
    (
        query_text_id,
        table_word
    )
    SELECT
        query_text_id = p.n.value(N'@i', N'bigint'),
        table_word =
            CASE
                WHEN w.word LIKE N'[[]%'
                THEN SUBSTRING(w.word, 2, CHARINDEX(N']', w.word + N']') - 2)
                WHEN w.word LIKE N'"%'
                THEN SUBSTRING(w.word, 2, CHARINDEX(N'"', w.word + N'"', 2) - 2)
                ELSE LEFT(w.word, PATINDEX(N'%[- ,();.<>=''"+*/]%', w.word + N' ') - 1)
            END
    FROM @table_pieces.nodes(N'/x') AS p (n)
    CROSS APPLY
    (
        SELECT
            word =
                p.n.value(N'(./text())[1]', N'nvarchar(300)') COLLATE Latin1_General_100_BIN2
    ) AS w
    WHERE w.word IS NOT NULL
    OPTION(RECOMPILE, MAXDOP 1);

    SELECT
        @sql = @isolation_level;

    SELECT
        @sql += N'
INSERT
    #schema_tables
WITH
    (TABLOCK)
(
    query_text_id,
    schema_name,
    table_name,
    table_pattern
)
SELECT DISTINCT
    tw.query_text_id,
    ds.schema_name,
    t.name,
    table_pattern =
        REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
            tw.table_word,
        N''['', N''''), N'']'', N''''), N''"'', N''''), N''_'', N''[_]''), N''%'', N''[%]'')
FROM #table_words AS tw
JOIN #default_schemas AS ds
  ON ds.query_text_id = tw.query_text_id
JOIN ' + @database_name_quoted + N'.sys.schemas AS s
  ON s.name = ds.schema_name COLLATE DATABASE_DEFAULT
JOIN ' + @database_name_quoted + N'.sys.objects AS t
  ON  t.schema_id = s.schema_id
  AND t.type IN (N''U'', N''V'', N''SN'', N''IF'', N''TF'', N''FT'')
  AND UPPER(t.name) COLLATE Latin1_General_100_BIN2 = tw.table_word
OPTION(RECOMPILE/*sp_QueryReproBuilder own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    EXECUTE sys.sp_executesql
        @sql;
END;

/*
Texts with an @name that their plan has no parameter for. The name can still
be in a string or a comment, so their code is read below.
*/
SELECT
    @current_table = N'checking for variables without a declaration';

DECLARE
    @case_sensitive bit =
        /*Variable names are compared as the server compares them*/
        CASE
            WHEN CONVERT(sysname, SERVERPROPERTY('Collation')) LIKE N'%[_]CI%'
            THEN 0
            ELSE 1
        END,
    /*What ends a name: a control character, a space or a sign other than # $ @ _*/
    @variable_end nvarchar(50) =
        N'%[' + NCHAR(1) + N'-"%-/:-?[-^`{-~' + NCHAR(160) + N']%';

CREATE TABLE
    #variable_texts
(
    query_text_id bigint NOT NULL PRIMARY KEY CLUSTERED
);

/*The XML of a text is stored, so that it is parsed once and not for each piece*/
CREATE TABLE
    #variable_xml
(
    query_text_id bigint NOT NULL,
    pieces xml NULL
);

CREATE TABLE
    #variable_names
(
    query_text_id bigint NOT NULL,
    compare_name nvarchar(131) COLLATE Latin1_General_100_BIN2 NOT NULL
);

/*Parameter names in the form that names are compared in, for a seek*/
CREATE TABLE
    #parameter_names
(
    plan_id bigint NOT NULL,
    compare_name nvarchar(128) COLLATE Latin1_General_100_BIN2 NOT NULL,
    PRIMARY KEY CLUSTERED (plan_id, compare_name)
);

IF @query_plan_xml IS NULL
BEGIN
    INSERT
        #variable_xml
    WITH
        (TABLOCK)
    (
        query_text_id,
        pieces
    )
    SELECT
        sl.query_text_id,
        pieces =
            TRY_CONVERT
            (
                xml,
                N'<a t="' +
                REPLACE(REPLACE(REPLACE(REPLACE(
                    sl.remaining,
                N'&', N'&amp;'),
                N'<', N'&lt;'),
                N'"', N'&quot;'),
                N'@', N'"/><a t="') +
                N'"/>'
            )
    FROM #statement_leads AS sl
    WHERE CHARINDEX(N'@', sl.remaining) > 0
    AND   NOT EXISTS
          (
              SELECT
                  1/0
              FROM #repro_text_starts AS rts
              WHERE rts.query_text_id = sl.query_text_id
              AND   rts.declaration_failed = 1
          )
    OPTION(RECOMPILE, MAXDOP 1);

    INSERT
        #variable_names
    WITH
        (TABLOCK)
    (
        query_text_id,
        compare_name
    )
    SELECT DISTINCT
        vx.query_text_id,
        v.compare_name
    FROM #variable_xml AS vx
    CROSS APPLY vx.pieces.nodes(N'/a[position() > 1]') AS p (n)
    CROSS APPLY
    (
        SELECT
            piece = p.n.value(N'@t', N'nvarchar(130)') COLLATE Latin1_General_100_BIN2 + N' '
    ) AS t
    CROSS APPLY
    (
        SELECT
            name = N'@' + LEFT(t.piece, PATINDEX(@variable_end, t.piece) - 1)
    ) AS n
    CROSS APPLY
    (
        SELECT
            compare_name =
                CASE
                    WHEN @case_sensitive = 1
                    THEN n.name
                    ELSE UPPER(n.name)
                END
    ) AS v
    WHERE n.name <> N'@'
    OPTION(RECOMPILE, MAXDOP 1);

    INSERT
        #parameter_names
    WITH
        (TABLOCK)
    (
        plan_id,
        compare_name
    )
    SELECT DISTINCT
        qp.plan_id,
        v.compare_name
    FROM #query_parameters AS qp
    CROSS APPLY
    (
        SELECT
            compare_name =
                CASE
                    WHEN @case_sensitive = 1
                    THEN qp.parameter_name COLLATE Latin1_General_100_BIN2
                    ELSE UPPER(qp.parameter_name COLLATE Latin1_General_100_BIN2)
                END
    ) AS v
    WHERE v.compare_name IS NOT NULL
    OPTION(RECOMPILE, MAXDOP 1);

    INSERT
        #variable_texts
    WITH
        (TABLOCK)
    (
        query_text_id
    )
    SELECT DISTINCT
        vn.query_text_id
    FROM #variable_names AS vn
    JOIN #query_store_query AS qsq
      ON qsq.query_text_id = vn.query_text_id
    JOIN #query_store_plan AS qsp
      ON qsp.query_id = qsq.query_id
    WHERE NOT EXISTS
    (
        SELECT
            1/0
        FROM #parameter_names AS pn
        WHERE pn.plan_id = qsp.plan_id
        AND   pn.compare_name = vn.compare_name
    )
    OPTION(RECOMPILE, MAXDOP 1);
END;

/*
A table that the optimizer took out of the plan is found in the text, and
words in strings and comments must not count. Only texts that need it are
read this way: a warning pattern matches and the plan does not answer it.
*/
CREATE TABLE
    #text_code
(
    query_text_id bigint NOT NULL,
    rest nvarchar(max) COLLATE Latin1_General_100_BIN2 NULL,
    code nvarchar(max) COLLATE Latin1_General_100_BIN2 NULL
);

INSERT
    #text_code
WITH
    (TABLOCK)
(
    query_text_id,
    rest,
    code
)
SELECT
    sl.query_text_id,
    /*]] is a ] inside a name: hide it, so a ] always ends a name*/
    rest = REPLACE(sl.remaining, N']]', N'__'),
    code = CONVERT(nvarchar(max), N'')
FROM #statement_leads AS sl
WHERE EXISTS
(
    SELECT
        1/0
    FROM #query_text_normalized AS qtn
    JOIN #query_store_query AS qsq
      ON qsq.query_text_id = qtn.query_text_id
    JOIN #query_store_plan AS qsp
      ON qsp.query_id = qsq.query_id
    CROSS APPLY
    (
        SELECT
            plan_is_statement =
                CASE
                    WHEN @query_plan_xml IS NULL
                    OR   @synthetic_statement_count = 1
                    THEN 1
                    ELSE 0
                END
    ) AS po
    WHERE qtn.query_text_id = sl.query_text_id
    AND
    (
         EXISTS
         (
             SELECT
                 1/0
             FROM #variable_texts AS vt
             WHERE vt.query_text_id = sl.query_text_id
         )
      OR CHARINDEX(N'CURRENT OF ', qtn.query_sql_text_normalized) > 0
      /*A value of the hint can hold a parenthesis or a parameter name*/
      OR
      (
              CHARINDEX(N'OPTIMIZE FOR', qtn.query_sql_text_normalized) > 0
          AND
          (
               qtn.query_sql_text_normalized LIKE N'%OPTIMIZE FOR (%'
            OR qtn.query_sql_text_normalized LIKE N'%OPTIMIZE FOR(%'
          )
          AND
          (
               CHARINDEX(N'''', sl.remaining) > 0
            OR CHARINDEX(N'--', sl.remaining) > 0
            OR CHARINDEX(N'/*', sl.remaining) > 0
          )
      )
      OR
      (
              CHARINDEX(N'CURSOR', qtn.query_sql_text_normalized) > 0
          AND
          (
               UPPER(LEFT(sl.remaining, 7)) = N'DECLARE'
            OR UPPER(LEFT(sl.remaining, 3)) = N'SET'
          )
      )
      OR
      (
              CHARINDEX(N' #', qtn.query_sql_text_normalized) > 0
          AND
          (
              qtn.query_sql_text_normalized LIKE N'% FROM #%'
           OR qtn.query_sql_text_normalized LIKE N'% JOIN #%'
           OR qtn.query_sql_text_normalized LIKE N'% INTO #%'
           OR qtn.query_sql_text_normalized LIKE N'%INSERT #%'
           OR qtn.query_sql_text_normalized LIKE N'%UPDATE #%'
           OR qtn.query_sql_text_normalized LIKE N'%DELETE #%'
           OR qtn.query_sql_text_normalized LIKE N'%MERGE #%'
          )
          AND
          (
               po.plan_is_statement = 0
            OR qsp.has_temp_table = 0
          )
      )
      OR
      (
              CHARINDEX(N' @', qtn.query_sql_text_normalized) > 0
          AND
          (
              qtn.query_sql_text_normalized LIKE N'% FROM @%'
           OR qtn.query_sql_text_normalized LIKE N'% JOIN @%'
           OR qtn.query_sql_text_normalized LIKE N'% INTO @%'
           OR qtn.query_sql_text_normalized LIKE N'%INSERT @%'
           OR qtn.query_sql_text_normalized LIKE N'%UPDATE @%'
           OR qtn.query_sql_text_normalized LIKE N'%DELETE @%'
           OR qtn.query_sql_text_normalized LIKE N'%MERGE @%'
          )
          AND
          (
               po.plan_is_statement = 0
            OR qsp.has_table_variable = 0
          )
      )
      OR
      (
              (
                   CHARINDEX(N' INSERTED', qtn.query_sql_text_normalized) > 0
                OR CHARINDEX(N' DELETED', qtn.query_sql_text_normalized) > 0
              )
          AND
          (
              qtn.query_sql_text_normalized + N' ' LIKE N'% FROM INSERTED[^A-Z0-9_.]%'
           OR qtn.query_sql_text_normalized + N' ' LIKE N'% FROM DELETED[^A-Z0-9_.]%'
           OR qtn.query_sql_text_normalized + N' ' LIKE N'% JOIN INSERTED[^A-Z0-9_.]%'
           OR qtn.query_sql_text_normalized + N' ' LIKE N'% JOIN DELETED[^A-Z0-9_.]%'
           OR
           (
                 (
                      po.plan_is_statement = 0
                   OR qsp.has_operators = 0
                 )
             AND
             (
                  qtn.query_sql_text_normalized + N' ' LIKE N'%, INSERTED[^A-Z0-9_.]%'
               OR qtn.query_sql_text_normalized + N' ' LIKE N'%, DELETED[^A-Z0-9_.]%'
             )
           )
          )
          AND
          (
               po.plan_is_statement = 0
            OR qsp.has_trigger_table = 0
          )
      )
    )
)
OPTION(RECOMPILE);

/*The same for a name found where a table can stand*/
IF EXISTS
(
    SELECT
        1/0
    FROM #schema_tables AS st
)
BEGIN
    INSERT
        #text_code
    WITH
        (TABLOCK)
    (
        query_text_id,
        rest,
        code
    )
    SELECT
        sl.query_text_id,
        rest = REPLACE(sl.remaining, N']]', N'__'),
        code = CONVERT(nvarchar(max), N'')
    FROM #statement_leads AS sl
    WHERE EXISTS
    (
        SELECT
            1/0
        FROM #schema_tables AS st
        WHERE st.query_text_id = sl.query_text_id
    )
    AND   NOT EXISTS
    (
        SELECT
            1/0
        FROM #text_code AS tc
        WHERE tc.query_text_id = sl.query_text_id
    )
    AND
    (
         CHARINDEX(N'''', sl.remaining) > 0
      OR CHARINDEX(N'--', sl.remaining) > 0
      OR CHARINDEX(N'/*', sl.remaining) > 0
    )
    OPTION(RECOMPILE);
END;

DECLARE
    @code_texts bigint =
    (
        SELECT
            COUNT_BIG(*)
        FROM #text_code AS tc
    ),
    @code_left bigint = 0,
    @code_passes integer = 0;

/*
One comment, string, or quoted name per text each time around. Comments
become a space and strings become empty. A bracketed name stays, so it only
takes a pass when it holds a quote or a comment mark. A text that is not
done in 300 passes is read whole. A compile costs more than a pass, so
the plan is kept.
*/
SELECT
    @code_left = @code_texts;

WHILE @code_left > 0
AND    @code_passes < 300
BEGIN
    UPDATE
        tc
    SET
        /*.WRITE changes the value in place, so a pass does not copy the text*/
        code.WRITE
        (
            CASE
                WHEN p.position = 0
                THEN tc.rest
                WHEN b.in_name = 1
                THEN LEFT(tc.rest, e.last_character)
                ELSE
                    LEFT(tc.rest, p.position - 1) +
                    CASE
                        WHEN t.token IN (N'--', N'/*')
                        THEN N' '
                        WHEN t.token = N''''
                        THEN N''''''
                        ELSE SUBSTRING(tc.rest, p.position, e.last_character - p.position + 1)
                    END
            END,
            NULL,
            0
        ),
        rest.WRITE
        (
            N'',
            0,
            CASE
                WHEN p.position = 0
                THEN DATALENGTH(tc.rest) / 2
                ELSE e.last_character
            END
        )
    FROM #text_code AS tc
    CROSS APPLY
    (
        /*The first quote or comment mark. Comment marks are only looked for up to the first quote*/
        SELECT
            position = ISNULL(MIN(v.position), 0)
        FROM
        (
            SELECT
                quote = PATINDEX(N'%[''"]%', tc.rest)
        ) AS q
        CROSS APPLY
        (
            VALUES
                (q.quote),
                (CHARINDEX(N'--', LEFT(tc.rest, ISNULL(NULLIF(q.quote, 0), 2147483647)))),
                (CHARINDEX(N'/*', LEFT(tc.rest, ISNULL(NULLIF(q.quote, 0), 2147483647))))
        ) AS v (position)
        WHERE v.position > 0
    ) AS p
    CROSS APPLY
    (
        /*Inside brackets when the last bracket before it is a [*/
        SELECT
            in_name =
                CASE
                    WHEN CHARINDEX(N'[', r.before) > 0
                    AND  CHARINDEX(N'[', r.before) < ISNULL(NULLIF(CHARINDEX(N']', r.before), 0), 2147483647)
                    THEN 1
                    ELSE 0
                END
        FROM
        (
            SELECT
                before =
                    REVERSE(LEFT(tc.rest, CASE WHEN p.position > 0 THEN p.position - 1 ELSE 0 END))
        ) AS r
    ) AS b
    CROSS APPLY
    (
        SELECT
            token =
                CASE
                    WHEN SUBSTRING(tc.rest, p.position, 2) IN (N'--', N'/*')
                    THEN SUBSTRING(tc.rest, p.position, 2)
                    ELSE SUBSTRING(tc.rest, p.position, 1)
                END
    ) AS t
    CROSS APPLY
    (
        /*Where the token or the name ends; the end of the text when it does not*/
        SELECT
            last_character =
                ISNULL
                (
                    NULLIF
                    (
                        CASE
                             WHEN b.in_name = 1 THEN CHARINDEX(N']', tc.rest, p.position)
                             WHEN t.token = N'--' THEN CHARINDEX(NCHAR(10), tc.rest, p.position)
                             WHEN t.token = N'/*' THEN ISNULL(NULLIF(CHARINDEX(N'*/', tc.rest, p.position + 2), 0) + 1, 0)
                             WHEN t.token = N'''' THEN CHARINDEX(N'''', tc.rest, p.position + 1)
                             ELSE CHARINDEX(N'"', tc.rest, p.position + 1)
                        END,
                        0
                    ),
                    DATALENGTH(tc.rest) / 2
                )
    ) AS e
    WHERE DATALENGTH(tc.rest) > 0
    OPTION(KEEPFIXED PLAN);

    SELECT
        @code_left = COUNT_BIG(*),
        @code_passes += 1
    FROM #text_code AS tc
    WHERE DATALENGTH(tc.rest) > 0
    OPTION(KEEPFIXED PLAN);
END;

/*No statement is compiled for a run with no text to read*/
IF @code_texts > 0
BEGIN
    /*Names in the strings of a text that is not done are not variables*/
    DELETE
        vt
    FROM #variable_texts AS vt
    JOIN #text_code AS tc
      ON tc.query_text_id = vt.query_text_id
    WHERE DATALENGTH(tc.rest) > 0
    OPTION(RECOMPILE);

    /*A text that is not done is read whole*/
    UPDATE
        tc
    SET
        tc.code = sl.remaining
    FROM #text_code AS tc
    JOIN #statement_leads AS sl
      ON sl.query_text_id = tc.query_text_id
    WHERE DATALENGTH(tc.rest) > 0
    OPTION(RECOMPILE);

    /*The patterns below read the text without them*/
    UPDATE
        qtn
    SET
        qtn.query_sql_text_normalized =
            REPLACE
            (
                REPLACE
                (
                    REPLACE
                    (
                        REPLACE
                        (
                            REPLACE
                            (
                                REPLACE
                                (
                                    N' ' + UPPER(tc.code) + N' ',
                                    NCHAR(13),
                                    N' '
                                ),
                                NCHAR(10),
                                N' '
                            ),
                            NCHAR(9),
                            N' '
                        ),
                        N' ',
                        NCHAR(1) + NCHAR(2)
                    ),
                    NCHAR(2) + NCHAR(1),
                    N''
                ),
                NCHAR(1) + NCHAR(2),
                N' '
            )
    FROM #query_text_normalized AS qtn
    JOIN #text_code AS tc
      ON tc.query_text_id = qtn.query_text_id
    OPTION(RECOMPILE);
END;

UPDATE
    sl
SET
    sl.statement_kind =
        CASE
            WHEN UPPER(LEFT(sl.remaining, 3)) LIKE N'IF[^A-Z0-9_]'
            THEN N'IF'
            WHEN UPPER(LEFT(sl.remaining, 6)) LIKE N'WHILE[^A-Z0-9_]'
            THEN N'WHILE'
            WHEN UPPER(LEFT(sl.remaining, 7)) LIKE N'RETURN[^A-Z0-9_]'
            THEN N'RETURN'
            /*A cursor name, unlike a variable, does not start with @*/
            WHEN qtn.query_sql_text_normalized LIKE N' DECLARE [^@]% CURSOR[^A-Z0-9_@#$]%'
            THEN N'CURSOR'
            WHEN qtn.query_sql_text_normalized LIKE N' SET @%= CURSOR[^A-Z0-9_@#$]%'
            OR   qtn.query_sql_text_normalized LIKE N' SET @%=CURSOR[^A-Z0-9_@#$]%'
            THEN N'CURSOR SET'
            WHEN qtn.query_sql_text_normalized LIKE N'% WHERE CURRENT OF %'
            THEN N'CURRENT OF'
        END
FROM #statement_leads AS sl
LEFT JOIN #query_text_normalized AS qtn
  ON qtn.query_text_id = sl.query_text_id
OPTION(RECOMPILE);

INSERT
    #reproduction_warnings
WITH
    (TABLOCK)
(
    plan_id,
    warning_type,
    warning_message
)
SELECT DISTINCT
    qsp.plan_id,
    warning_type = N'#temp table',
    warning_message = N'Query contains temp table(s) - reproduction may require temp table creation'
FROM #query_store_plan AS qsp
JOIN #query_store_query AS qsq
  ON qsp.query_id = qsq.query_id
JOIN #query_text_normalized AS qtn
  ON qtn.query_text_id = qsq.query_text_id
/*
The plan or the text: the optimizer can take a table out of the plan. In
XML mode the plan is the whole document, so it is only used with one
statement.
*/
WHERE
(
      (@query_plan_xml IS NULL OR @synthetic_statement_count = 1)
  AND qsp.has_temp_table = 1
)
OR qtn.query_sql_text_normalized LIKE N'% FROM #%'
OR qtn.query_sql_text_normalized LIKE N'% JOIN #%'
OR qtn.query_sql_text_normalized LIKE N'% INTO #%'
OR qtn.query_sql_text_normalized LIKE N'%INSERT #%'
OR qtn.query_sql_text_normalized LIKE N'%UPDATE #%'
OR qtn.query_sql_text_normalized LIKE N'%DELETE #%'
OR qtn.query_sql_text_normalized LIKE N'%MERGE #%'
OR qtn.query_sql_text_normalized LIKE N'%MERGE INTO #%'
/*Without the hint, each text can be matched against every plan before the join*/
OPTION(RECOMPILE, FORCE ORDER);

INSERT
    #reproduction_warnings
WITH
    (TABLOCK)
(
    plan_id,
    warning_type,
    warning_message
)
SELECT DISTINCT
    qsp.plan_id,
    warning_type = N'@table variable',
    warning_message = N'Query may contain table variable(s) - reproduction may require table variable creation'
FROM #query_store_plan AS qsp
JOIN #query_store_query AS qsq
  ON qsp.query_id = qsq.query_id
JOIN #query_text_normalized AS qtn
  ON qtn.query_text_id = qsq.query_text_id
/*
The plan or the text: the optimizer can take a table out of the plan. In
XML mode the plan is the whole document, so it is only used with one
statement.
*/
WHERE
(
      (@query_plan_xml IS NULL OR @synthetic_statement_count = 1)
  AND qsp.has_table_variable = 1
)
OR qtn.query_sql_text_normalized LIKE N'% FROM @%'
OR qtn.query_sql_text_normalized LIKE N'% JOIN @%'
OR qtn.query_sql_text_normalized LIKE N'% INTO @%'
OR qtn.query_sql_text_normalized LIKE N'%INSERT @%'
OR qtn.query_sql_text_normalized LIKE N'%UPDATE @%'
OR qtn.query_sql_text_normalized LIKE N'%DELETE @%'
OR qtn.query_sql_text_normalized LIKE N'%MERGE @%'
OR qtn.query_sql_text_normalized LIKE N'%MERGE INTO @%'
/*Without the hint, each text can be matched against every plan before the join*/
OPTION(RECOMPILE, FORCE ORDER);

INSERT
    #reproduction_warnings
WITH
    (TABLOCK)
(
    plan_id,
    warning_type,
    warning_message
)
SELECT DISTINCT
    qsp.plan_id,
    warning_type =
        CASE
            WHEN sl.statement_kind IN (N'CURSOR', N'CURSOR SET')
            THEN N'cursor declaration'
            WHEN sl.statement_kind = N'CURRENT OF'
            THEN N'WHERE CURRENT OF'
            WHEN sl.statement_kind = N'RETURN'
            THEN N'RETURN statement'
            ELSE N'IF or WHILE condition'
        END,
    warning_message =
        CASE
            WHEN sl.statement_kind = N'CURSOR'
            THEN N'The repro only declares the cursor. Run its SELECT by itself, or add OPEN and FETCH after the DECLARE.'
            WHEN sl.statement_kind = N'CURSOR SET'
            THEN N'This sets a cursor variable, which the repro does not declare. Run its SELECT by itself.'
            WHEN sl.statement_kind = N'CURRENT OF'
            THEN N'WHERE CURRENT OF needs an open cursor, which the repro does not have. Replace it with a filter on the row to change.'
            WHEN sl.statement_kind = N'RETURN'
            THEN N'The statement is a RETURN, so the repro uses SELECT in its place.'
            WHEN CHARINDEX(N'StatementType="COND', qsp.query_plan COLLATE Latin1_General_100_BIN2) > 0
            THEN N'Query Store keeps only the condition of this IF or WHILE, so the repro adds SELECT 1; after it.'
            ELSE N'This IF or WHILE may have no statement after its condition, so the repro may fail. Add SELECT 1; after the condition.'
        END
FROM #query_store_plan AS qsp
JOIN #query_store_query AS qsq
  ON qsp.query_id = qsq.query_id
JOIN #statement_leads AS sl
  ON sl.query_text_id = qsq.query_text_id
WHERE sl.statement_kind IS NOT NULL
OPTION(RECOMPILE);

/*
The plan scans those tables, or in an INSTEAD OF trigger reads them as
objects with no database. The text finds the ones the optimizer took out. A
CTE with such a name is not one of them.
*/
INSERT
    #reproduction_warnings
WITH
    (TABLOCK)
(
    plan_id,
    warning_type,
    warning_message
)
SELECT DISTINCT
    qsp.plan_id,
    warning_type = N'trigger tables',
    warning_message =
        N'The query reads inserted or deleted, which exist only inside a trigger, so the repro cannot run as it is. ' +
        N'Put the rows in a temp table and read that in their place.'
FROM #query_store_plan AS qsp
JOIN #query_store_query AS qsq
  ON qsp.query_id = qsq.query_id
JOIN #query_text_normalized AS qtn
  ON qtn.query_text_id = qsq.query_text_id
CROSS APPLY
(
    SELECT
        has_operators =
            CASE
                WHEN qsp.has_operators = 1
                AND  (@query_plan_xml IS NULL OR @synthetic_statement_count = 1)
                THEN 1
                ELSE 0
            END
) AS po
WHERE
(
      po.has_operators = 1
  AND qsp.has_trigger_table = 1
)
OR
(
          (
               qtn.query_sql_text_normalized + N' ' LIKE N'% FROM INSERTED[^A-Z0-9_.]%'
            OR qtn.query_sql_text_normalized + N' ' LIKE N'% JOIN INSERTED[^A-Z0-9_.]%'
            /*A column can have this name, so a comma only counts with no plan to ask*/
            OR
            (
                  po.has_operators = 0
              AND qtn.query_sql_text_normalized + N' ' LIKE N'%, INSERTED[^A-Z0-9_.]%'
            )
          )
      AND qtn.query_sql_text_normalized NOT LIKE N'%WITH INSERTED[ (]%'
      AND qtn.query_sql_text_normalized NOT LIKE N'%, INSERTED AS (%'
)
OR
(
          (
               qtn.query_sql_text_normalized + N' ' LIKE N'% FROM DELETED[^A-Z0-9_.]%'
            OR qtn.query_sql_text_normalized + N' ' LIKE N'% JOIN DELETED[^A-Z0-9_.]%'
            /*A column can have this name, so a comma only counts with no plan to ask*/
            OR
            (
                  po.has_operators = 0
              AND qtn.query_sql_text_normalized + N' ' LIKE N'%, DELETED[^A-Z0-9_.]%'
            )
          )
      AND qtn.query_sql_text_normalized NOT LIKE N'%WITH DELETED[ (]%'
      AND qtn.query_sql_text_normalized NOT LIKE N'%, DELETED AS (%'
)
/*Without the hint, each text can be matched against every plan before the join*/
OPTION(RECOMPILE, FORCE ORDER);

/*
Variables that the statement uses and the repro would not declare. Each text
is cut at every @, bracket, parenthesis and double quote; the pieces around a
name tell what it is.
*/
CREATE TABLE
    #undeclared_variables
(
    plan_id bigint NOT NULL,
    object_id bigint NULL,
    variable_name sysname COLLATE Latin1_General_100_BIN2 NOT NULL,
    parameter_data_type nvarchar(300) NULL
);

IF EXISTS
(
    SELECT
        1/0
    FROM #variable_texts AS vt
)
BEGIN
    SELECT
        @current_table = N'inserting #undeclared_variables';

    CREATE TABLE
        #code_pieces
    (
        query_text_id bigint NOT NULL,
        piece_number bigint NOT NULL,
        cut nchar(1) COLLATE Latin1_General_100_BIN2 NOT NULL,
        piece nvarchar(max) COLLATE Latin1_General_100_BIN2 NOT NULL,
        PRIMARY KEY CLUSTERED (query_text_id, piece_number)
    );

    /*Stored first, for the same reason as #variable_xml*/
    CREATE TABLE
        #code_xml
    (
        query_text_id bigint NOT NULL,
        pieces xml NULL
    );

    INSERT
        #code_xml
    WITH
        (TABLOCK)
    (
        query_text_id,
        pieces
    )
    SELECT
        tc.query_text_id,
        pieces =
            TRY_CONVERT
            (
                xml,
                /*The double quotes first: the elements have their own*/
                N'<a c=" " t="' +
                REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                    tc.code,
                N'&', N'&amp;'),
                N'<', N'&lt;'),
                N'"', N'"/><a c="&quot;" t="'),
                N'@', N'"/><a c="@" t="'),
                N'[', N'"/><a c="[" t="'),
                N']', N'"/><a c="]" t="'),
                N'(', N'"/><a c="(" t="'),
                N')', N'"/><a c=")" t="') +
                N'"/>'
            )
    FROM #text_code AS tc
    WHERE EXISTS
    (
        SELECT
            1/0
        FROM #variable_texts AS vt
        WHERE vt.query_text_id = tc.query_text_id
    )
    OPTION(RECOMPILE, MAXDOP 1);

    INSERT
        #code_pieces
    WITH
        (TABLOCK)
    (
        query_text_id,
        piece_number,
        cut,
        piece
    )
    SELECT
        cx.query_text_id,
        piece_number =
            ROW_NUMBER() OVER
            (
                PARTITION BY
                    cx.query_text_id
                ORDER BY
                    p.n
            ),
        cut = p.n.value(N'@c', N'nchar(1)'),
        piece = p.n.value(N'@t', N'nvarchar(max)')
    FROM #code_xml AS cx
    CROSS APPLY cx.pieces.nodes(N'/a') AS p (n)
    OPTION(RECOMPILE, MAXDOP 1);

    INSERT
        #undeclared_variables
    WITH
        (TABLOCK)
    (
        plan_id,
        object_id,
        variable_name
    )
    SELECT
        qsp.plan_id,
        object_id = MAX(qsq.object_id),
        variable_name = MIN(v.name)
    FROM
    (
        SELECT
            cp.query_text_id,
            cp.piece_number,
            cp.cut,
            cp.piece,
            previous_piece =
                LAG(cp.cut + cp.piece, 1, N' ') OVER
                (
                    PARTITION BY
                        cp.query_text_id
                    ORDER BY
                        cp.piece_number
                ),
            next_cut =
                LEAD(cp.cut, 1, N' ') OVER
                (
                    PARTITION BY
                        cp.query_text_id
                    ORDER BY
                        cp.piece_number
                ),
            starts_declare =
                MAX(CASE WHEN cp.piece_number = 1 AND UPPER(RTRIM(cp.piece)) = N'DECLARE' THEN 1 ELSE 0 END) OVER
                (
                    PARTITION BY
                        cp.query_text_id
                ),
            open_brackets =
                SUM(CASE cp.cut WHEN N'[' THEN 1 WHEN N']' THEN -1 ELSE 0 END) OVER
                (
                    PARTITION BY
                        cp.query_text_id
                    ORDER BY
                        cp.piece_number
                    ROWS UNBOUNDED PRECEDING
                ),
            double_quotes =
                SUM(CASE cp.cut WHEN N'"' THEN 1 ELSE 0 END) OVER
                (
                    PARTITION BY
                        cp.query_text_id
                    ORDER BY
                        cp.piece_number
                    ROWS UNBOUNDED PRECEDING
                ),
            open_parentheses =
                SUM(CASE cp.cut WHEN N'(' THEN 1 WHEN N')' THEN -1 ELSE 0 END) OVER
                (
                    PARTITION BY
                        cp.query_text_id
                    ORDER BY
                        cp.piece_number
                    ROWS UNBOUNDED PRECEDING
                ),
            /*EXECUTE in this piece or one before it*/
            execute_words =
                SUM
                (
                    CASE
                        WHEN cp.cut <> N'['
                        AND
                        (
                             N' ' + UPPER(cp.piece) + N' ' LIKE N'%[^A-Z0-9_@#$.]EXEC[^A-Z0-9_@#$.]%'
                          OR N' ' + UPPER(cp.piece) + N' ' LIKE N'%[^A-Z0-9_@#$.]EXECUTE[^A-Z0-9_@#$.]%'
                        )
                        THEN 1
                        ELSE 0
                    END
                ) OVER
                (
                    PARTITION BY
                        cp.query_text_id
                    ORDER BY
                        cp.piece_number
                    ROWS UNBOUNDED PRECEDING
                )
        FROM #code_pieces AS cp
    ) AS c
    CROSS APPLY
    (
        SELECT
            name_length = PATINDEX(@variable_end, LEFT(c.piece, 130) + N' ') - 1,
            before = N' ' + UPPER(RTRIM(RIGHT(c.previous_piece, 200)))
    ) AS l
    CROSS APPLY
    (
        SELECT
            name = N'@' + LEFT(c.piece, l.name_length),
            compare_name =
                CASE
                    WHEN @case_sensitive = 1
                    THEN N'@' + LEFT(c.piece, l.name_length)
                    ELSE UPPER(N'@' + LEFT(c.piece, l.name_length))
                END,
            after = LEFT(LTRIM(SUBSTRING(c.piece, l.name_length + 1, 200)), 1)
    ) AS v
    JOIN #query_store_query AS qsq
      ON qsq.query_text_id = c.query_text_id
    JOIN #query_store_plan AS qsp
      ON qsp.query_id = qsq.query_id
    WHERE c.cut = N'@'
    AND   c.open_brackets = 0
    AND   c.double_quotes % 2 = 0
    AND   l.name_length BETWEEN 1 AND 127
    /*@@ROWCOUNT, and an @ inside a longer name*/
    AND   RIGHT(c.previous_piece, 1) NOT LIKE N'[A-Za-z0-9_@#$]'
    AND   NOT (c.next_cut = N'@' AND l.name_length = DATALENGTH(c.piece) / 2)
    /*A name that the statement declares itself*/
    AND   NOT
          (
              c.starts_declare = 1
          AND c.open_parentheses = 0
          AND (l.before LIKE N'%,' OR l.before LIKE N'%DECLARE')
          )
    /*The name of a parameter: EXECUTE p @name = ..., but not EXECUTE @result = p*/
    AND   NOT
          (
              c.execute_words > 0
          AND v.after = N'='
          AND l.before NOT LIKE N'%[^A-Z0-9_@#$.]EXEC'
          AND l.before NOT LIKE N'%[^A-Z0-9_@#$.]EXECUTE'
          )
    /*A table variable has its own warning. @x.nodes() is not one*/
    AND   NOT
          (
              v.after <> N'.'
          AND
          (
               (
                    l.before LIKE N'%[^A-Z0-9_@#$]FROM'
                    /*IS DISTINCT FROM @x and TRIM(N'a' FROM @x) take a value*/
                AND l.before NOT LIKE N'%[^A-Z0-9_@#$]DISTINCT FROM'
                AND
                (
                     l.before NOT LIKE N' (%'
                  OR l.before LIKE N'%SELECT%'
                  OR l.before LIKE N'%DELETE%'
                )
               )
            OR l.before LIKE N'%[^A-Z0-9_@#$]JOIN'
            OR l.before LIKE N'%[^A-Z0-9_@#$]INTO'
            OR l.before LIKE N'%[^A-Z0-9_@#$]INSERT'
            OR l.before LIKE N'%[^A-Z0-9_@#$]UPDATE'
            OR l.before LIKE N'%[^A-Z0-9_@#$]DELETE'
            OR l.before LIKE N'%[^A-Z0-9_@#$]MERGE'
            OR l.before LIKE N'%[^A-Z0-9_@#$]USING'
          )
          )
    AND   NOT EXISTS
          (
              SELECT
                  1/0
              FROM #parameter_names AS pn
              WHERE pn.plan_id = qsp.plan_id
              AND   pn.compare_name = v.compare_name
          )
    GROUP BY
        qsp.plan_id,
        v.compare_name
    OPTION(RECOMPILE, MAXDOP 1);

    /*
    Table variables that the plan names. This reads the whole plan for each
    name, so it runs only for the names that are left.
    */
    DELETE
        uv
    FROM #undeclared_variables AS uv
    JOIN #query_store_plan AS qsp
      ON qsp.plan_id = uv.plan_id
    WHERE CASE
              WHEN qsp.has_table_variable = 0
              THEN 0
              ELSE
                  CHARINDEX
                  (
                      N'TABLE="[' + UPPER(uv.variable_name) + N']"',
                      UPPER(qsp.query_plan) COLLATE Latin1_General_100_BIN2
                  )
          END > 0
    OPTION(RECOMPILE, MAXDOP 1);
END;

/*
The ones that are parameters of the module get a declaration with the type
from the module. A local variable's type is not known.
*/
IF EXISTS
(
    SELECT
        1/0
    FROM #undeclared_variables AS uv
)
BEGIN
    SELECT
        @sql = @isolation_level;

    SELECT
        @sql += N'
UPDATE
    uv
SET
    uv.parameter_data_type =
        CASE
            WHEN t.is_table_type = 1
            THEN QUOTENAME(s.name) + N''.'' + QUOTENAME(t.name) + N'' READONLY''
            WHEN t.is_user_defined = 1
            THEN QUOTENAME(s.name) + N''.'' + QUOTENAME(t.name)
            WHEN t.name IN (N''varchar'', N''char'', N''varbinary'', N''binary'', N''nvarchar'', N''nchar'')
            THEN t.name + N''('' +
                 CASE
                     WHEN p.max_length = -1
                     THEN N''max''
                     WHEN t.name IN (N''nvarchar'', N''nchar'')
                     THEN CONVERT(nvarchar(11), p.max_length / 2)
                     ELSE CONVERT(nvarchar(11), p.max_length)
                 END + N'')''
            WHEN t.name IN (N''decimal'', N''numeric'')
            THEN t.name + N''('' + CONVERT(nvarchar(11), p.precision) + N'','' + CONVERT(nvarchar(11), p.scale) + N'')''
            WHEN t.name IN (N''datetime2'', N''datetimeoffset'', N''time'')
            THEN t.name + N''('' + CONVERT(nvarchar(11), p.scale) + N'')''
            /*A header of 8 bytes, then 4 bytes a dimension*/
            WHEN t.name = N''vector''
            THEN t.name + N''('' + CONVERT(nvarchar(11), (p.max_length - 8) / 4) + N'')''
            ELSE t.name
        END
FROM #undeclared_variables AS uv
JOIN ' + @database_name_quoted + N'.sys.parameters AS p
  ON  p.object_id = uv.object_id
  AND
  (
       p.name COLLATE Latin1_General_100_BIN2 = uv.variable_name
    OR
    (
         @case_sensitive = 0
     AND UPPER(p.name) COLLATE Latin1_General_100_BIN2 = UPPER(uv.variable_name)
    )
  )
JOIN ' + @database_name_quoted + N'.sys.types AS t
  ON t.user_type_id = p.user_type_id
JOIN ' + @database_name_quoted + N'.sys.schemas AS s
  ON s.schema_id = t.schema_id
WHERE p.is_cursor_ref = 0
OPTION(RECOMPILE/*sp_QueryReproBuilder own statement*/);' + @nc10;

    IF @debug = 1
    BEGIN
        PRINT LEN(@sql);
        PRINT @sql;
    END;

    EXECUTE sys.sp_executesql
        @sql,
      N'@case_sensitive bit',
        @case_sensitive;

    INSERT
        #query_parameters
    WITH
        (TABLOCK)
    (
        plan_id,
        parameter_name,
        parameter_data_type,
        parameter_compiled_value
    )
    SELECT
        uv.plan_id,
        uv.variable_name,
        uv.parameter_data_type,
        parameter_compiled_value = N'?'
    FROM #undeclared_variables AS uv
    WHERE uv.parameter_data_type IS NOT NULL
    OPTION(RECOMPILE);

    INSERT
        #reproduction_warnings
    WITH
        (TABLOCK)
    (
        plan_id,
        warning_type,
        warning_message
    )
    SELECT
        u.plan_id,
        warning_type =
            CASE
                WHEN u.is_parameter = 1
                THEN N'parameters not in plan'
                ELSE N'undeclared variables'
            END,
        warning_message =
            CASE
                WHEN u.is_parameter = 1
                THEN N'The statement uses parameters of its module that the plan does not list: ' +
                     n.names +
                     N'. The repro declares them with their types from the module. ' +
                     N'Their values are set to ? and must be filled in manually before executing.'
                ELSE N'The statement uses variables that the script does not declare: ' +
                     n.names +
                     N'. The plan does not have their types, so declare them by hand, with their values, before running the script.'
            END
    FROM
    (
        SELECT DISTINCT
            uv.plan_id,
            is_parameter =
                CASE
                    WHEN uv.parameter_data_type IS NOT NULL
                    THEN 1
                    ELSE 0
                END
        FROM #undeclared_variables AS uv
    ) AS u
    CROSS APPLY
    (
        SELECT
            names =
                STUFF
                (
                    (
                        SELECT
                            N', ' +
                            uv.variable_name
                        FROM #undeclared_variables AS uv
                        WHERE uv.plan_id = u.plan_id
                        AND
                        (
                             (u.is_parameter = 1 AND uv.parameter_data_type IS NOT NULL)
                          OR (u.is_parameter = 0 AND uv.parameter_data_type IS NULL)
                        )
                        ORDER BY
                            uv.variable_name
                        FOR XML
                            PATH(N''),
                            TYPE
                    ).value(N'./text()[1]', N'nvarchar(max)'),
                    1,
                    2,
                    N''
                )
    ) AS n
    OPTION(RECOMPILE);
END;

DECLARE
    @module_cursor cursor,
    @module_id bigint,
    @module_loaded bigint = 0,
    @module_name sysname,
    @module_upper nvarchar(max),
    @module_search nvarchar(max),
    @name_search sysname,
    @name_length integer,
    @name_at bigint,
    @has_operator bit,
    @after_clean nvarchar(40),
    @near_name nvarchar(40),
    @before_name nvarchar(1000),
    @before_clean nvarchar(1000),
    @reversed nvarchar(1000),
    @window_at integer,
    @window_length integer,
    @token_at integer,
    @token_end integer,
    @token nvarchar(2),
    @open_text bit,
    @steps integer,
    @after_select nvarchar(1000),
    @after_exec nvarchar(1000),
    @after_into nvarchar(1000),
    @after_fetch nvarchar(1000);

/*
With OPTIMIZE FOR (@p = value), the plan's compiled value is the hint's
*/
SELECT
    @current_table = N'checking for OPTIMIZE FOR values';

CREATE TABLE
    #optimize_for_hints
(
    query_text_id bigint NOT NULL,
    hint_text nvarchar(max) COLLATE Latin1_General_100_BIN2 NOT NULL
);

INSERT
    #optimize_for_hints
WITH
    (TABLOCK)
(
    query_text_id,
    hint_text
)
SELECT
    qtn.query_text_id,
    hint_text =
        /*The hint's parentheses; its string values are blank here*/
        REPLACE(LEFT(h.hint, CHARINDEX(N')', h.hint + N')')), N' =', N'=')
FROM #query_text_normalized AS qtn
CROSS APPLY
(
    SELECT
        hint =
            SUBSTRING
            (
                qtn.query_sql_text_normalized,
                NULLIF(CHARINDEX(N'OPTIMIZE FOR', qtn.query_sql_text_normalized), 0),
                DATALENGTH(qtn.query_sql_text_normalized) / 2
            )
) AS h
WHERE h.hint LIKE N'OPTIMIZE FOR (%'
OR    h.hint LIKE N'OPTIMIZE FOR(%'
OPTION(RECOMPILE);

INSERT
    #reproduction_warnings
WITH
    (TABLOCK)
(
    plan_id,
    warning_type,
    warning_message
)
SELECT DISTINCT
    qp.plan_id,
    warning_type = N'OPTIMIZE FOR value',
    warning_message =
        N'The value of ' +
        qp.parameter_name +
        N' in the repro is the one in the OPTIMIZE FOR hint. ' +
        N'Query Store does not keep the one that the query ran with.'
FROM #query_parameters AS qp
JOIN #query_store_plan AS qsp
  ON qsp.plan_id = qp.plan_id
JOIN #query_store_query AS qsq
  ON qsq.query_id = qsp.query_id
JOIN #optimize_for_hints AS ofh
  ON ofh.query_text_id = qsq.query_text_id
WHERE CHARINDEX(UPPER(qp.parameter_name) COLLATE Latin1_General_100_BIN2 + N'=', ofh.hint_text) > 0
AND   qp.parameter_compiled_value <> N'?'
OPTION(RECOMPILE);

/*
The plan has the value from the call. A module that assigns to its parameter
may have run the statement with another one. A module over 1 MB of text is
left out. Each module is read into a variable once and searched for each name.
A plan passed in @query_plan_xml has no module: its statements are read instead
*/
IF EXISTS
(
    SELECT
        1/0
    FROM #query_parameters AS qp
    WHERE qp.parameter_compiled_value <> N'?'
)
BEGIN
    SELECT
        @current_table = N'checking for parameters that a module changes';

    CREATE TABLE
        #module_texts
    (
        object_id bigint NOT NULL PRIMARY KEY CLUSTERED,
        definition nvarchar(max) NOT NULL
    );

    /*
    The parameters to look for in each module, and WHILE: an assignment in a
    loop comes before the next pass of a statement above it
    */
    CREATE TABLE
        #module_names
    (
        object_id bigint NOT NULL,
        name sysname NOT NULL
    );

    IF @query_plan_xml IS NULL
    BEGIN
        SELECT
            @sql = @isolation_level;

        SELECT
            @sql += N'
        INSERT
            #module_texts
        WITH
            (TABLOCK)
        (
            object_id,
            definition
        )
        SELECT
            sm.object_id,
            sm.definition
        FROM ' + @database_name_quoted + N'.sys.sql_modules AS sm
        WHERE DATALENGTH(sm.definition) <= 2097152
        AND   EXISTS
              (
                  SELECT
                      1/0
                  FROM #query_store_query AS qsq
                  JOIN #query_store_plan AS qsp
                    ON qsp.query_id = qsq.query_id
                  JOIN #query_parameters AS qp
                    ON qp.plan_id = qsp.plan_id
                  WHERE qsq.object_id = sm.object_id
                  AND   qp.parameter_compiled_value <> N''?''
              )
        OPTION(RECOMPILE/*sp_QueryReproBuilder own statement*/);' + @nc10;

        IF @debug = 1
        BEGIN
            PRINT LEN(@sql);
            PRINT @sql;
        END;

        EXECUTE sys.sp_executesql
            @sql;

        /*
        Modules with a definition that this login can't see. With VIEW DEFINITION
        in the database, a module that is not there was dropped
        */
        CREATE TABLE
            #hidden_modules
        (
            module_name nvarchar(600) NOT NULL
        );

        SELECT
            @sql = @isolation_level;

        SELECT
            @sql += N'
        INSERT
            #hidden_modules
        WITH
            (TABLOCK)
        (
            module_name
        )
        SELECT DISTINCT
            module_name =
                ISNULL
                (
                    QUOTENAME(OBJECT_SCHEMA_NAME(qsq.object_id, qsq.database_id)) +
                    N''.'' +
                    QUOTENAME(OBJECT_NAME(qsq.object_id, qsq.database_id)),
                    N''object_id '' +
                    CONVERT(nvarchar(20), qsq.object_id)
                )
        FROM #query_store_query AS qsq
        JOIN #query_store_plan AS qsp
          ON qsp.query_id = qsq.query_id
        JOIN #query_parameters AS qp
          ON qp.plan_id = qsp.plan_id
        JOIN #query_store_query_text AS qsqt
          ON qsqt.query_text_id = qsq.query_text_id
        LEFT JOIN ' + @database_name_quoted + N'.sys.sql_modules AS sm
          ON sm.object_id = qsq.object_id
        WHERE qsq.object_id > 0
        AND   qp.parameter_compiled_value <> N''?''
        AND   qsqt.is_part_of_encrypted_module = 0
        AND   sm.definition IS NULL
        AND
        (
             sm.object_id IS NOT NULL
          OR ISNULL(HAS_PERMS_BY_NAME(@database_name_quoted, N''DATABASE'', N''VIEW DEFINITION''), 0) = 0
        )
        OPTION(RECOMPILE/*sp_QueryReproBuilder own statement*/);' + @nc10;

        IF @debug = 1
        BEGIN
            PRINT LEN(@sql);
            PRINT @sql;
        END;

        EXECUTE sys.sp_executesql
            @sql,
            N'@database_name_quoted nvarchar(258)',
            @database_name_quoted;

        DECLARE
            @hidden_module nvarchar(600),
            @hidden_cursor cursor;

        SET @hidden_cursor =
            CURSOR
            LOCAL
            FAST_FORWARD
        FOR
        SELECT
            hm.module_name
        FROM #hidden_modules AS hm
        ORDER BY
            hm.module_name;

        OPEN @hidden_cursor;

        FETCH NEXT
        FROM @hidden_cursor
        INTO @hidden_module;

        WHILE @@FETCH_STATUS = 0
        BEGIN
            RAISERROR('%s: not checked for parameters that it changes, because this login can''t see its definition. A parameter value in its scripts may not be the one that the query ran with. VIEW DEFINITION on it, or in the database, fixes that', 10, 1, @hidden_module) WITH NOWAIT;

            FETCH NEXT
            FROM @hidden_cursor
            INTO @hidden_module;
        END;

        INSERT
            #module_names
        WITH
            (TABLOCK)
        (
            object_id,
            name
        )
        SELECT
            qsq.object_id,
            qp.parameter_name
        FROM #query_store_query AS qsq
        JOIN #query_store_plan AS qsp
          ON qsp.query_id = qsq.query_id
        JOIN #query_parameters AS qp
          ON qp.plan_id = qsp.plan_id
        WHERE qp.parameter_compiled_value <> N'?'
        AND   EXISTS
              (
                  SELECT
                      1/0
                  FROM #module_texts AS mt
                  WHERE mt.object_id = qsq.object_id
              )

        UNION

        SELECT
            mt.object_id,
            N'WHILE'
        FROM #module_texts AS mt
        OPTION(RECOMPILE);
    END;
    ELSE
    BEGIN
        /*
        The batch, procedure or function that holds the statement of the script,
        with its statements only. A called procedure has variables of its own
        */
        DECLARE
            @plan_scope xml = @query_plan_xml;

        SET @plan_scope.modify
        (
            N'declare default element namespace "http://schemas.microsoft.com/sqlserver/2004/07/showplan";
              delete //QueryPlan/*'
        );

        SELECT
            @plan_scope =
                @plan_scope.query
                (
                    N'declare default element namespace "http://schemas.microsoft.com/sqlserver/2004/07/showplan";
                      (//*[local-name(.) = "Batch" or local-name(.) = "StoredProc" or local-name(.) = "UDF"]
                          [(.//StmtSimple/QueryPlan)[1] is (//StmtSimple/QueryPlan)[1]])[last()]'
                );

        SET @plan_scope.modify
        (
            N'declare default element namespace "http://schemas.microsoft.com/sqlserver/2004/07/showplan";
              delete /*//*[local-name(.) = "StoredProc" or local-name(.) = "UDF"]'
        );

        /*
        The statements before it, and all of a WHILE loop that it is in. A text
        that is cut off can end inside a name, so the last name gets a _
        */
        INSERT
            #module_texts
        WITH
            (TABLOCK)
        (
            object_id,
            definition
        )
        SELECT
            object_id =
                ROW_NUMBER() OVER
                (
                    ORDER BY
                        (SELECT NULL)
                ),
            definition =
                st.statement_text +
                CASE
                    WHEN DATALENGTH(st.statement_text) / 2 >= 3999
                    THEN N'_'
                    ELSE N''
                END
        FROM
        (
            SELECT
                statement_text =
                    s.n.value(N'@StatementText', N'nvarchar(max)')
            FROM @plan_scope.nodes
            (
                N'declare default element namespace "http://schemas.microsoft.com/sqlserver/2004/07/showplan";
                  //*[local-name(.) = "StmtSimple" or local-name(.) = "StmtCursor"]
                     [not(QueryPlan)]
                     [. << (//StmtSimple/QueryPlan)[1]]'
            ) AS s (n)

            UNION

            SELECT
                statement_text =
                    s.n.value(N'@StatementText', N'nvarchar(max)')
            FROM @plan_scope.nodes
            (
                N'declare default element namespace "http://schemas.microsoft.com/sqlserver/2004/07/showplan";
                  //StmtCond[upper-case(substring(@StatementText, 1, 5)) = "WHILE"]
                            [(Then//StmtSimple/QueryPlan)[1] is (//StmtSimple/QueryPlan)[1]]
                  /Then//*[local-name(.) = "StmtSimple" or local-name(.) = "StmtCursor"]'
            ) AS s (n)
        ) AS st
        WHERE CHARINDEX(N'@', st.statement_text) > 0
        OPTION(RECOMPILE, MAXDOP 1);

        /*A runtime value is the one that the statement ran with*/
        INSERT
            #module_names
        WITH
            (TABLOCK)
        (
            object_id,
            name
        )
        SELECT
            mt.object_id,
            qp.parameter_name
        FROM #module_texts AS mt
        JOIN #query_parameters AS qp
          ON CHARINDEX
             (
                 UPPER(qp.parameter_name) COLLATE Latin1_General_100_BIN2,
                 UPPER(mt.definition) COLLATE Latin1_General_100_BIN2
             ) > 0
        WHERE qp.parameter_compiled_value <> N'?'
        AND   EXISTS
              (
                  SELECT
                      1/0
                  FROM #parameter_shred AS ps
                  WHERE LTRIM(RTRIM(ps.param_column)) = qp.parameter_name
                  AND   ps.param_compiled_value IS NOT NULL
              )
        OPTION(RECOMPILE);
    END;

    /* The first place in a module that assigns to a name (or says WHILE) */
    CREATE TABLE
        #module_assignments
    (
        object_id bigint NOT NULL,
        name sysname NOT NULL,
        found_at bigint NOT NULL
    );

    SET @module_cursor =
        CURSOR
        LOCAL
        FAST_FORWARD
    FOR
    SELECT
        mn.object_id,
        mn.name
    FROM #module_names AS mn
    ORDER BY
        mn.object_id
    OPTION(RECOMPILE);

    OPEN @module_cursor;

    FETCH NEXT
    FROM @module_cursor
    INTO
        @module_id,
        @module_name;

    WHILE @@FETCH_STATUS = 0
    BEGIN
        IF @module_id <> @module_loaded
        BEGIN
            SELECT
                @module_upper =
                    UPPER(mt.definition) COLLATE Latin1_General_100_BIN2,
                @module_loaded = mt.object_id
            FROM #module_texts AS mt
            WHERE mt.object_id = @module_id;
        END;

        SELECT
            @name_search =
                CASE
                    WHEN @case_sensitive = 1
                    AND  @module_name <> N'WHILE'
                    THEN @module_name
                    ELSE UPPER(@module_name)
                END,
            @name_length = DATALENGTH(@module_name) / 2;

        /* Picked once per name: a CASE at each search would copy the module */
        IF  @case_sensitive = 1
        AND @module_name <> N'WHILE'
        BEGIN
            SELECT
                @module_search =
                    mt.definition COLLATE Latin1_General_100_BIN2
            FROM #module_texts AS mt
            WHERE mt.object_id = @module_id;
        END;
        ELSE
        BEGIN
            SELECT
                @module_search = @module_upper;
        END;

        SELECT
            @name_at = CHARINDEX(@name_search COLLATE Latin1_General_100_BIN2, @module_search);

        WHILE @name_at > 0
        BEGIN
            /* What follows the name and what comes just before it */
            SELECT
                @after_clean =
                    LTRIM(REPLACE(REPLACE(REPLACE(
                        SUBSTRING(@module_upper COLLATE Latin1_General_100_BIN2, @name_at + @name_length, 40),
                        NCHAR(13), N' '), NCHAR(10), N' '), NCHAR(9), N' ')),
                @near_name =
                    RTRIM(REPLACE(REPLACE(REPLACE(
                        SUBSTRING(@module_upper COLLATE Latin1_General_100_BIN2, CASE WHEN @name_at > 40 THEN @name_at - 40 ELSE 1 END, CASE WHEN @name_at > 40 THEN 40 ELSE @name_at - 1 END),
                        NCHAR(13), N' '), NCHAR(10), N' '), NCHAR(9), N' '));

            SELECT
                @has_operator =
                    CASE
                        WHEN @after_clean LIKE N'=%'
                        OR   @after_clean LIKE N'[-+*/%&|^]=%'
                        THEN 1
                        ELSE 0
                    END;

            /* A whole name, in a place that could be an assignment */
            IF  SUBSTRING(@module_upper COLLATE Latin1_General_100_BIN2, @name_at + @name_length, 1) NOT LIKE N'[A-Z0-9_@#$]'
            AND SUBSTRING(@module_upper COLLATE Latin1_General_100_BIN2, @name_at - 1, CASE WHEN @name_at > 1 THEN 1 ELSE 0 END) NOT LIKE N'[A-Z0-9_@#$]'
            AND
            (
                @module_name = N'WHILE'
             /* Only after what can start an assignment: not IF @p =, not AND @p = */
             OR (
                    @has_operator = 1
                AND (
                        @near_name LIKE N'%SET'
                     OR @near_name LIKE N'%SELECT'
                     OR @near_name LIKE N'%DISTINCT'
                     OR @near_name LIKE N'%[,)0-9]'
                     /* After a comment, or first on its line */
                     OR @near_name LIKE N'%*/'
                     OR PATINDEX
                        (
                            N'%[^ ' + NCHAR(9) + NCHAR(13) + N']%',
                            REVERSE(SUBSTRING(@module_upper COLLATE Latin1_General_100_BIN2, CASE WHEN @name_at > 40 THEN @name_at - 40 ELSE 1 END, CASE WHEN @name_at > 40 THEN 40 ELSE @name_at - 1 END))
                        ) = CHARINDEX(NCHAR(10), REVERSE(SUBSTRING(@module_upper COLLATE Latin1_General_100_BIN2, CASE WHEN @name_at > 40 THEN @name_at - 40 ELSE 1 END, CASE WHEN @name_at > 40 THEN 40 ELSE @name_at - 1 END)))
                    )
                )
             OR @after_clean LIKE N'OUT%'
             OR @near_name LIKE N'%INTO'
             OR @near_name LIKE N'%,'
            )
            BEGIN
                /*
                The text before the name, with each comment as a space and each
                string empty. A string or comment still open at its end holds the name
                */
                SELECT
                    @before_name =
                        SUBSTRING
                        (
                            @module_upper COLLATE Latin1_General_100_BIN2,
                            CASE WHEN @name_at > 1000 THEN @name_at - 1000 ELSE 1 END,
                            CASE WHEN @name_at > 1000 THEN 1000 ELSE @name_at - 1 END
                        ),
                    @before_clean = N'',
                    @open_text = 0,
                    @steps = 0;

                SELECT
                    @window_length = DATALENGTH(@before_name) / 2,
                    @window_at = 1;

                /* A cut window starts on a new line, and after a comment it starts in */
                IF @name_at > 1001
                BEGIN
                    SELECT
                        @window_at = CHARINDEX(NCHAR(10), @before_name COLLATE Latin1_General_100_BIN2) + 1;

                    SELECT
                        @token_end = CHARINDEX(N'*/', @before_name COLLATE Latin1_General_100_BIN2, @window_at),
                        @token_at = CHARINDEX(N'/*', @before_name COLLATE Latin1_General_100_BIN2, @window_at);

                    IF  @token_end > 0
                    AND (@token_at = 0 OR @token_end < @token_at)
                    BEGIN
                        SELECT
                            @window_at = @token_end + 2;
                    END;
                END;

                WHILE @window_at <= @window_length
                AND   @steps < 1000
                BEGIN
                    SELECT
                        @steps += 1,
                        @token_at =
                            PATINDEX
                            (
                                N'%[-''"[/]%',
                                SUBSTRING(@before_name COLLATE Latin1_General_100_BIN2, @window_at, 1000)
                            );

                    IF @token_at = 0
                    BEGIN
                        SELECT
                            @before_clean += SUBSTRING(@before_name COLLATE Latin1_General_100_BIN2, @window_at, 1000);

                        BREAK;
                    END;

                    SELECT
                        @before_clean += SUBSTRING(@before_name COLLATE Latin1_General_100_BIN2, @window_at, @token_at - 1),
                        @token_at += @window_at - 1;

                    SELECT
                        @token = SUBSTRING(@before_name COLLATE Latin1_General_100_BIN2, @token_at, 2);

                    /* A minus or a slash that starts no comment */
                    IF  LEFT(@token, 1) IN (N'-', N'/')
                    AND @token NOT IN (N'--', N'/*')
                    BEGIN
                        SELECT
                            @before_clean += LEFT(@token, 1),
                            @window_at = @token_at + 1;

                        CONTINUE;
                    END;

                    SELECT
                        @token_end =
                            CHARINDEX
                            (
                                CASE
                                    WHEN @token = N'--' THEN NCHAR(10)
                                    WHEN @token = N'/*' THEN N'*/'
                                    WHEN LEFT(@token, 1) = N'[' THEN N']'
                                    ELSE LEFT(@token, 1)
                                END,
                                @before_name COLLATE Latin1_General_100_BIN2,
                                @token_at + CASE WHEN @token IN (N'--', N'/*') THEN 2 ELSE 1 END
                            );

                    IF @token_end = 0
                    BEGIN
                        SELECT
                            @open_text = 1;

                        BREAK;
                    END;

                    SELECT
                        @before_clean +=
                            CASE
                                WHEN @token IN (N'--', N'/*') THEN N' '
                                WHEN LEFT(@token, 1) = N'''' THEN N''''''
                                ELSE N'[]'
                            END,
                        /* The line break after a -- comment stays */
                        @window_at =
                            @token_end +
                            CASE
                                WHEN @token = N'--' THEN 0
                                WHEN @token = N'/*' THEN 2
                                ELSE 1
                            END;
                END;

                IF @open_text = 0
                BEGIN
                    /* One space for any white space, none beside a comma */
                    SELECT
                        @before_clean =
                            REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                                @before_clean,
                                NCHAR(13), N' '),
                                NCHAR(10), N' '),
                                NCHAR(9), N' '),
                                N' ', NCHAR(1) + NCHAR(2)),
                                NCHAR(2) + NCHAR(1), N''),
                                NCHAR(1) + NCHAR(2), N' '),
                                N' ,', N','),
                                N', ', N',');

                    SELECT
                        @reversed = REVERSE(@before_clean);

                    /* The text after the last SELECT, EXEC, INTO, and FETCH */
                    SELECT
                        @after_select = RIGHT(@before_clean, NULLIF(CHARINDEX(REVERSE(N'SELECT '), @reversed), 0) - 1),
                        @after_exec = RIGHT(@before_clean, NULLIF(CHARINDEX(REVERSE(N'EXEC'), @reversed), 0) - 1),
                        @after_into = RIGHT(@before_clean, NULLIF(CHARINDEX(REVERSE(N'INTO '), @reversed), 0) - 1),
                        @after_fetch = RIGHT(@before_clean, NULLIF(CHARINDEX(REVERSE(N'FETCH '), @reversed), 0) - 1);

                    /* A keyword is a whole word, not part of a name such as @executed */
                    IF  @module_name = N'WHILE'
                    OR  (@has_operator = 1 AND N' ' + @before_clean LIKE N'%[^A-Z0-9_@#$]SET ')
                    /* SELECT @p =, with DISTINCT or TOP */
                    OR  (
                            @has_operator = 1
                        AND (
                                @before_clean LIKE N'%SELECT '
                             OR @after_select = N'DISTINCT '
                             OR (@after_select LIKE N'TOP%[)0-9] ' AND @after_select NOT LIKE N'%[,=]%')
                            )
                        )
                    /* A later name of such a list */
                    OR  (
                            @has_operator = 1
                        AND @before_clean LIKE N'%,'
                        AND (@after_select LIKE N'@%' OR @after_select LIKE N'TOP%@%' OR @after_select LIKE N'DISTINCT @%')
                        AND N' ' + @after_select + N' ' NOT LIKE N'%[^A-Z0-9_@#$]FROM[^A-Z0-9_@#$]%'
                        AND N' ' + @after_select + N' ' NOT LIKE N'%[^A-Z0-9_@#$]WHERE[^A-Z0-9_@#$]%'
                        AND N' ' + @after_select + N' ' NOT LIKE N'%[^A-Z0-9_@#$]SET[^A-Z0-9_@#$]%'
                        AND N' ' + @after_select + N' ' NOT LIKE N'%[^A-Z0-9_@#$]EXEC[^A-Z0-9_@#$]%'
                        AND N' ' + @after_select + N' ' NOT LIKE N'%[^A-Z0-9_@#$]EXECUTE[^A-Z0-9_@#$]%'
                        AND @after_select NOT LIKE N'%;%'
                        )
                    /* EXECUTE ... @p OUTPUT */
                    OR  (
                            (@after_clean LIKE N'OUTPUT%' OR @after_clean LIKE N'OUT[^A-Z0-9_]%' OR @after_clean = N'OUT')
                        AND N' ' + @after_exec + N' ' NOT LIKE N'%[^A-Z0-9_@#$]MERGE[^A-Z0-9_@#$]%'
                        AND N' ' + @after_exec + N' ' NOT LIKE N'%[^A-Z0-9_@#$]SELECT[^A-Z0-9_@#$]%'
                        AND N' ' + @after_exec + N' ' NOT LIKE N'%[^A-Z0-9_@#$]SET[^A-Z0-9_@#$]%'
                        AND N' ' + @after_exec + N' ' NOT LIKE N'%[^A-Z0-9_@#$]UPDATE[^A-Z0-9_@#$]%'
                        AND N' ' + @after_exec + N' ' NOT LIKE N'%[^A-Z0-9_@#$]INSERT[^A-Z0-9_@#$]%'
                        AND N' ' + @after_exec + N' ' NOT LIKE N'%[^A-Z0-9_@#$]DELETE[^A-Z0-9_@#$]%'
                        )
                    /* FETCH ... INTO @p */
                    OR  (
                            @has_operator = 0
                        AND @after_into NOT LIKE N'%[^@A-Z0-9_#$,]%'
                        AND @after_fetch LIKE N'%INTO %'
                        AND @after_fetch NOT LIKE N'%;%'
                        )
                    BEGIN
                        INSERT
                            #module_assignments
                        (
                            object_id,
                            name,
                            found_at
                        )
                        VALUES
                        (
                            @module_id,
                            @module_name,
                            @name_at
                        );

                        BREAK;
                    END;
                END;
            END;

            SELECT
                @name_at = CHARINDEX(@name_search COLLATE Latin1_General_100_BIN2, @module_search, @name_at + 1);
        END;

        FETCH NEXT
        FROM @module_cursor
        INTO
            @module_id,
            @module_name;
    END;

    IF @query_plan_xml IS NULL
    BEGIN
        /*
        Where each statement starts in its module, from Query Store, and only
        where the module still has the statement there
        */
        CREATE TABLE
            #statement_positions
        (
            query_id bigint NOT NULL,
            statement_at bigint NOT NULL
        );

        SELECT
            @sql = @isolation_level;

        SELECT
            @sql += N'
        INSERT
            #statement_positions
        WITH
            (TABLOCK)
        (
            query_id,
            statement_at
        )
        SELECT
            qsq.query_id,
            statement_at =
                q.last_compile_batch_offset_start / 2 + 1
        FROM #query_store_query AS qsq
        JOIN ' + @database_name_quoted + N'.sys.query_store_query AS q
          ON q.query_id = qsq.query_id
        WHERE EXISTS
              (
                  SELECT
                      1/0
                  FROM #module_assignments AS ma
                  WHERE ma.object_id = qsq.object_id
                  AND   ma.name <> N''WHILE''
              )
        OPTION(RECOMPILE/*sp_QueryReproBuilder own statement*/);' + @nc10;

        IF @debug = 1
        BEGIN
            PRINT LEN(@sql);
            PRINT @sql;
        END;

        EXECUTE sys.sp_executesql
            @sql;

        /* The texts are compared apart, so no sort or hash holds them */
        DELETE
            sp
        FROM #statement_positions AS sp
        WHERE NOT EXISTS
              (
                  SELECT
                      1/0
                  FROM #query_store_query AS qsq
                  JOIN #query_store_query_text AS qsqt
                    ON qsqt.query_text_id = qsq.query_text_id
                  LEFT JOIN #repro_text_starts AS rts
                    ON rts.query_text_id = qsq.query_text_id
                  JOIN #module_texts AS mt
                    ON mt.object_id = qsq.object_id
                  CROSS APPLY
                  (
                      SELECT
                          statement_start =
                              SUBSTRING(qsqt.query_sql_text COLLATE Latin1_General_100_BIN2, ISNULL(rts.text_start, 1), 100)
                  ) AS p
                  WHERE qsq.query_id = sp.query_id
                  AND   SUBSTRING(mt.definition COLLATE Latin1_General_100_BIN2, sp.statement_at, DATALENGTH(p.statement_start) / 2) =
                        p.statement_start
              )
        OPTION(LOOP JOIN, RECOMPILE);

        /*
        No warning when the statement starts before the first assignment and
        before any WHILE
        */
        INSERT
            #reproduction_warnings
        WITH
            (TABLOCK)
        (
            plan_id,
            warning_type,
            warning_message
        )
        SELECT DISTINCT
            qp.plan_id,
            warning_type = N'changed parameter value',
            warning_message =
                N'The procedure assigns a value to ' +
                qp.parameter_name +
                N', so the query may have run with another value than the one here.'
        FROM #query_parameters AS qp
        JOIN #query_store_plan AS qsp
          ON qsp.plan_id = qp.plan_id
        JOIN #query_store_query AS qsq
          ON qsq.query_id = qsp.query_id
        JOIN #module_assignments AS ma
          ON  ma.object_id = qsq.object_id
          AND ma.name = qp.parameter_name
        JOIN #statement_positions AS sp
          ON sp.query_id = qsq.query_id
        LEFT JOIN #module_assignments AS w
          ON  w.object_id = qsq.object_id
          AND w.name = N'WHILE'
        WHERE qp.parameter_compiled_value <> N'?'
        AND
        (
            sp.statement_at > ma.found_at
         OR sp.statement_at > w.found_at
        )
        OPTION(RECOMPILE);
    END;
    ELSE
    BEGIN
        INSERT
            #reproduction_warnings
        WITH
            (TABLOCK)
        (
            plan_id,
            warning_type,
            warning_message
        )
        SELECT DISTINCT
            plan_id = @synthetic_plan_id,
            warning_type = N'changed parameter value',
            warning_message =
                N'A statement in the plan assigns a value to ' +
                ma.name +
                N', so the query may have run with another value than the one here.'
        FROM #module_assignments AS ma
        OPTION(RECOMPILE);
    END;
END;

/*
Notes on what the script does not carry over
*/
SELECT
    @current_table = N'checking for ?> in query text and SET ROWCOUNT';

INSERT
    #reproduction_warnings
WITH
    (TABLOCK)
(
    plan_id,
    warning_type,
    warning_message
)
SELECT DISTINCT
    qsp.plan_id,
    warning_type = N'end mark',
    warning_message =
        N'The query text or a parameter value has a question mark followed by >, which would end the clickable XML. It was written as ? > in the repro, ' +
        N'so a string literal that held one no longer matches the original.'
FROM #query_store_plan AS qsp
JOIN #query_store_query AS qsq
  ON qsp.query_id = qsq.query_id
JOIN #query_store_query_text AS qsqt
  ON qsq.query_text_id = qsqt.query_text_id
WHERE qsqt.has_end_mark = 1
/*A literal that simple parameterization took out of the text is a value here*/
OR    EXISTS
      (
          SELECT
              1/0
          FROM #query_parameters AS qp
          WHERE qp.plan_id = qsp.plan_id
          AND   CHARINDEX(N'?>', qp.parameter_compiled_value COLLATE Latin1_General_BIN2) > 0
      )
OPTION(RECOMPILE);

INSERT
    #reproduction_warnings
WITH
    (TABLOCK)
(
    plan_id,
    warning_type,
    warning_message
)
SELECT DISTINCT
    qsp.plan_id,
    warning_type = N'rowcount',
    warning_message =
        N'The query ran under SET ROWCOUNT. Query Store does not keep the number, so the repro returns all rows: ' +
        N'add SET ROWCOUNT n before the query.'
FROM #query_store_plan AS qsp
JOIN #query_store_query AS qsq
  ON qsp.query_id = qsq.query_id
JOIN #query_context_settings AS qcs
  ON qsq.context_settings_id = qcs.context_settings_id
WHERE CONVERT(integer, qcs.set_options) & 262144 = 262144
OPTION(RECOMPILE);

/*
Query Store hints, plan guides, and forced plans
*/
SELECT
    @current_table = N'checking for hints, plan guides, and forced plans';

CREATE TABLE
    #plan_extras
(
    plan_id bigint NOT NULL,
    query_id bigint NOT NULL,
    database_id integer NOT NULL,
    hint_start bigint NOT NULL,
    guide_start bigint NOT NULL,
    template_start bigint NOT NULL,
    is_forced_plan bit NOT NULL
);

/*
The attributes are on the statement, so only the text before its QueryPlan is
searched. Those of a @query_plan_xml with more statements may be another one's.
*/
INSERT
    #plan_extras
WITH
    (TABLOCK)
(
    plan_id,
    query_id,
    database_id,
    hint_start,
    guide_start,
    template_start,
    is_forced_plan
)
SELECT
    qsp.plan_id,
    qsp.query_id,
    qsp.database_id,
    s.hint_start,
    s.guide_start,
    s.template_start,
    qsp.is_forced_plan
FROM #query_store_plan AS qsp
CROSS APPLY
(
    SELECT
        statement_start =
            CASE
                WHEN @query_plan_xml IS NULL
                OR   @synthetic_statement_count = 1
                THEN
                    LEFT
                    (
                        qsp.query_plan,
                        ISNULL
                        (
                            NULLIF(CHARINDEX(N'<QueryPlan', qsp.query_plan COLLATE Latin1_General_100_BIN2), 0),
                            2147483647
                        )
                    )
                ELSE N''
            END
) AS st
CROSS APPLY
(
    SELECT
        hint_start =
            ISNULL(CHARINDEX(N' QueryStoreStatementHintText="', st.statement_start COLLATE Latin1_General_100_BIN2), 0),
        guide_start =
            ISNULL(CHARINDEX(N' PlanGuideName="', st.statement_start COLLATE Latin1_General_100_BIN2), 0),
        template_start =
            ISNULL(CHARINDEX(N' TemplatePlanGuideName="', st.statement_start COLLATE Latin1_General_100_BIN2), 0)
) AS s
WHERE qsp.is_forced_plan = 1
OR    s.hint_start > 0
OR    s.guide_start > 0
OR    s.template_start > 0
OR    EXISTS
      (
          SELECT
              1/0
          FROM #query_store_query_hints AS qsqh
          WHERE qsqh.query_id = qsp.query_id
          AND   qsqh.database_id = qsp.database_id
      )
OPTION(RECOMPILE, MAXDOP 1);

/*
Whether the repro gets them too depends on its text, its parameters, its
batch, and the settings of the session, so the note is always given
*/
INSERT
    #reproduction_warnings
WITH
    (TABLOCK)
(
    plan_id,
    warning_type,
    warning_message
)
SELECT
    pe.plan_id,
    warning_type = N'hints and plan guides',
    warning_message =
        N'The original had ' +
        STUFF
        (
            ISNULL
            (
                N'; the Query Store hint ' +
                REPLACE(REPLACE(g.hint_text, N'*/', N'* /'), N'?>', N'? >'),
                N''
            ) +
            ISNULL
            (
                N'; the plan guide ' +
                REPLACE(REPLACE(g.guide_name, N'*/', N'* /'), N'?>', N'? >'),
                N''
            ) +
            ISNULL
            (
                N'; the template plan guide ' +
                REPLACE(REPLACE(g.template_name, N'*/', N'* /'), N'?>', N'? >'),
                N''
            ) +
            CASE
                WHEN pe.is_forced_plan = 1
                THEN N'; a plan forced in Query Store'
                ELSE N''
            END,
            1,
            2,
            N''
        ) +
        N'. The repro gets it only when SQL Server sees it as the same query with the same settings. ' +
        N'Compare the plans, and add the hints by hand in an OPTION clause if they are missing.'
FROM #plan_extras AS pe
JOIN #query_store_plan AS qsp
  ON qsp.plan_id = pe.plan_id
CROSS APPLY
(
    SELECT
        hint_text =
            ISNULL
            (
                (
                    SELECT TOP (1)
                        qsqh.query_hint_text
                    FROM #query_store_query_hints AS qsqh
                    WHERE qsqh.query_id = pe.query_id
                    AND   qsqh.database_id = pe.database_id
                    ORDER BY
                        qsqh.query_hint_id DESC
                ),
                CASE
                    WHEN pe.hint_start > 0
                    THEN
                        CONVERT
                        (
                            xml,
                            N'<a v="' +
                            SUBSTRING
                            (
                                qsp.query_plan,
                                pe.hint_start + 30,
                                CHARINDEX(N'"', qsp.query_plan, pe.hint_start + 30) - pe.hint_start - 30
                            ) +
                            N'"/>'
                        ).value(N'(/a/@v)[1]', N'nvarchar(max)')
                END
            ),
        guide_name =
            CASE
                WHEN pe.guide_start > 0
                THEN
                    CONVERT
                    (
                        xml,
                        N'<a v="' +
                        SUBSTRING
                        (
                            qsp.query_plan,
                            pe.guide_start + 16,
                            CHARINDEX(N'"', qsp.query_plan, pe.guide_start + 16) - pe.guide_start - 16
                        ) +
                        N'"/>'
                    ).value(N'(/a/@v)[1]', N'nvarchar(max)')
            END,
        template_name =
            CASE
                WHEN pe.template_start > 0
                THEN
                    CONVERT
                    (
                        xml,
                        N'<a v="' +
                        SUBSTRING
                        (
                            qsp.query_plan,
                            pe.template_start + 24,
                            CHARINDEX(N'"', qsp.query_plan, pe.template_start + 24) - pe.template_start - 24
                        ) +
                        N'"/>'
                    ).value(N'(/a/@v)[1]', N'nvarchar(max)')
            END
) AS g
WHERE pe.is_forced_plan = 1
OR    g.hint_text IS NOT NULL
OR    pe.guide_start > 0
OR    pe.template_start > 0
OPTION(RECOMPILE, MAXDOP 1);

IF EXISTS
(
    SELECT
        1/0
    FROM #schema_tables AS st
)
BEGIN
    /*
    The texts are without comments and strings now. Brackets, quotes, and the
    spaces around dots, commas, and parentheses go too.
    */
    SELECT
        @current_table = N'checking for names without a schema';

    CREATE TABLE
        #schema_texts
    (
        query_text_id bigint NOT NULL,
        search_text nvarchar(max) COLLATE Latin1_General_100_BIN2 NULL,
        from_text nvarchar(max) COLLATE Latin1_General_100_BIN2 NULL,
        INDEX query_text_id CLUSTERED (query_text_id)
    );

    INSERT
        #schema_texts
    WITH
        (TABLOCK)
    (
        query_text_id,
        search_text
    )
    SELECT
        qtn.query_text_id,
        search_text =
            N' ' +
            REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                qtn.query_sql_text_normalized,
            N'[', N''),
            N']', N''),
            N'"', N''),
            N' .', N'.'),
            N'. ', N'.'),
            N' (', N'('),
            N'( ', N'('),
            N' ,', N','),
            N', ', N','),
            N'DISTINCT FROM ', N'') +
            N' '
    FROM #query_text_normalized AS qtn
    WHERE EXISTS
    (
        SELECT
            1/0
        FROM #schema_tables AS st
        WHERE st.query_text_id = qtn.query_text_id
    )
    OPTION(RECOMPILE);

    DECLARE
        /*Not a character of a name, or a dot*/
        @name_end nvarchar(40) = N'[^A-Z0-9_.#@$' + NCHAR(170) + N'-' + NCHAR(65535) + N']';

    /*
    The target of an UPDATE or DELETE can be a name or an alias of its FROM
    clause, but not one of a subquery. As XML, each pair of parentheses is an
    element, so the subqueries come out in one step.
    */
    CREATE TABLE
        #target_texts
    (
        query_text_id bigint NOT NULL,
        text_xml xml NULL
    );

    INSERT
        #target_texts
    WITH
        (TABLOCK)
    (
        query_text_id,
        text_xml
    )
    SELECT
        stx.query_text_id,
        text_xml =
            TRY_CONVERT
            (
                xml,
                N'<p>' +
                REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                    stx.search_text,
                N'&', N'&amp;'),
                N'<', N'&lt;'),
                N'>', N'&gt;'),
                N'(', N' <p>('),
                N')', N')</p> ') +
                N'</p>'
            )
    FROM #schema_texts AS stx
    WHERE EXISTS
    (
        SELECT
            1/0
        FROM #schema_tables AS st
        WHERE st.query_text_id = stx.query_text_id
        AND
        (
             stx.search_text LIKE N'%' + @name_end + N'UPDATE ' + st.table_pattern + @name_end + N'%'
          OR stx.search_text LIKE N'%' + @name_end + N'DELETE ' + st.table_pattern + @name_end + N'%'
        )
    )
    OPTION(RECOMPILE, MAXDOP 1);

    UPDATE
        tt
    SET
        text_xml.modify(N'delete //p[substring((./text())[1], 1, 7) = "(SELECT"]')
    FROM #target_texts AS tt
    WHERE tt.text_xml IS NOT NULL
    OPTION(RECOMPILE, MAXDOP 1);

    /*A text that XML can't hold is read whole*/
    UPDATE
        stx
    SET
        stx.from_text =
            CASE
                WHEN tt.text_xml IS NULL
                THEN stx.search_text
                WHEN f.from_at = 0
                THEN N''
                ELSE SUBSTRING(o.outer_text, f.from_at, CHARINDEX(N' WHERE ', o.outer_text + N' WHERE ', f.from_at) - f.from_at) + N' '
            END
    FROM #schema_texts AS stx
    JOIN #target_texts AS tt
      ON tt.query_text_id = stx.query_text_id
    CROSS APPLY
    (
        SELECT
            outer_text =
                tt.text_xml.value(N'.', N'nvarchar(max)') COLLATE Latin1_General_100_BIN2
    ) AS o
    CROSS APPLY
    (
        SELECT
            from_at = CHARINDEX(N' FROM ', o.outer_text)
    ) AS f
    OPTION(RECOMPILE, MAXDOP 1);

    INSERT
        #reproduction_warnings
    WITH
        (TABLOCK)
    (
        plan_id,
        warning_type,
        warning_message
    )
    SELECT
        ds.plan_id,
        warning_type = N'default schema',
        warning_message =
            N'Names without a schema were read in schema ' +
            /*REPLACE returns nvarchar(4000), and the grant follows the type*/
            CONVERT(nvarchar(260), REPLACE(REPLACE(REPLACE(REPLACE(ds.schema_name, N'*/', N'* /'), N'?>', N'? >'), NCHAR(65534), N'?'), NCHAR(65535), N'?')) +
            N'. The repro does not set that: write the schema in front of them, or run it as a user with that default schema.'
    FROM #default_schemas AS ds
    WHERE EXISTS
    (
        SELECT
            1/0
        FROM #schema_tables AS st
        JOIN #schema_texts AS stx
          ON stx.query_text_id = st.query_text_id
        WHERE st.query_text_id = ds.query_text_id
        AND   st.schema_name = ds.schema_name
        AND
        (
             stx.search_text LIKE N'%' + @name_end + N'FROM ' + st.table_pattern + @name_end + N'%'
          OR stx.search_text LIKE N'%' + @name_end + N'JOIN ' + st.table_pattern + @name_end + N'%'
          OR stx.search_text LIKE N'%' + @name_end + N'APPLY ' + st.table_pattern + @name_end + N'%'
          OR stx.search_text LIKE N'%' + @name_end + N'INTO ' + st.table_pattern + @name_end + N'%'
          OR stx.search_text LIKE N'%' + @name_end + N'MERGE ' + st.table_pattern + @name_end + N'%'
          OR stx.search_text LIKE N'%' + @name_end + N'USING ' + st.table_pattern + @name_end + N'%'
          OR stx.search_text LIKE N'%' + @name_end + N'INSERT ' + st.table_pattern + @name_end + N'%'
          OR stx.search_text LIKE N'%' + @name_end + N'TRUNCATE TABLE ' + st.table_pattern + @name_end + N'%'
          OR
          (
               (
                    stx.search_text LIKE N'%' + @name_end + N'UPDATE ' + st.table_pattern + @name_end + N'%'
                 OR stx.search_text LIKE N'%' + @name_end + N'DELETE ' + st.table_pattern + @name_end + N'%'
               )
               /*These can name a table or an alias of the FROM clause*/
               AND stx.from_text NOT LIKE N'%' + @name_end + N'AS ' + st.table_pattern + @name_end + N'%'
               AND stx.from_text NOT LIKE N'%.' + st.table_pattern + @name_end + N'%'
          )
        )
        /*Not a common table expression*/
        AND stx.search_text NOT LIKE N'%' + @name_end + N'WITH ' + st.table_pattern + N' AS(%'
        AND stx.search_text NOT LIKE N'%' + @name_end + N'WITH ' + st.table_pattern + N'(%'
        AND stx.search_text NOT LIKE N'%,' + st.table_pattern + N' AS(%'
        AND stx.search_text NOT LIKE N'%,' + st.table_pattern + N'(%)%AS(%'
    )
    OPTION(RECOMPILE, MAXDOP 1);
END;

/*
Note the plans whose declarations come from the plan, not the query text
(see has_plan_parameters in the repro builder below)
*/
SELECT
    @current_table = N'checking for parameters without declarations in the query text';

INSERT
    #reproduction_warnings
WITH
    (TABLOCK)
(
    plan_id,
    warning_type,
    warning_message
)
SELECT DISTINCT
    qsp.plan_id,
    warning_type = N'declarations from plan',
    warning_message =
        N'Query text has no parameter declarations (a statement from a procedure, function, trigger, or batch). ' +
        N'The repro declares the parameters in the plan ParameterList. Local variables are not in it and must be declared by hand.'
FROM #query_store_plan AS qsp
JOIN #query_store_query AS qsq
  ON qsp.query_id = qsq.query_id
JOIN #query_store_query_text AS qsqt
  ON qsq.query_text_id = qsqt.query_text_id
WHERE NOT EXISTS
      (
          SELECT
              1/0
          FROM #repro_text_starts AS rts
          WHERE rts.query_text_id = qsqt.query_text_id
          AND   (rts.declaration_end IS NOT NULL OR rts.declaration_failed = 1)
      )
AND   EXISTS
      (
          SELECT
              1/0
          FROM #query_parameters AS qp
          WHERE qp.plan_id = qsp.plan_id
          /*Not one that came from the module*/
          AND   NOT EXISTS
                (
                    SELECT
                        1/0
                    FROM #undeclared_variables AS uv
                    WHERE uv.plan_id = qp.plan_id
                    AND   uv.variable_name = qp.parameter_name COLLATE Latin1_General_100_BIN2
                )
      )
AND   NOT EXISTS
      (
          SELECT
              1/0
          FROM #query_parameters AS qp
          WHERE qp.plan_id = qsp.plan_id
          AND
          (
               qp.parameter_name NOT LIKE N'@%'
            OR qp.parameter_data_type IS NULL
            OR qp.parameter_compiled_value IS NULL
          )
      )
OPTION(RECOMPILE);

/*
Build reproduction queries with sp_executesql
*/
SELECT
    @current_table = N'building reproduction queries';

INSERT
    #repro_queries
WITH
    (TABLOCK)
(
    plan_id,
    query_id,
    executable_query
)
SELECT
    qsp.plan_id,
    qsp.query_id,
    executable_query =
        (
            SELECT
                N'/*' + NCHAR(10) +
                N'Query ID: ' +
                RTRIM(qsp.query_id) + NCHAR(10) +
                N'Plan ID: ' + RTRIM(qsp.plan_id) + NCHAR(10) +
                ISNULL(
                    (
                        SELECT
                            N'Warnings:' + NCHAR(10) +
                            STUFF
                            (
                                (
                                    SELECT
                                        NCHAR(10) +
                                        N' - ' +
                                        rw.warning_message
                                    FROM #reproduction_warnings AS rw
                                    WHERE rw.plan_id = qsp.plan_id
                                    ORDER BY
                                        rw.warning_type
                                    FOR XML
                                        PATH(N''),
                                        TYPE
                                ).value(N'./text()[1]', N'nvarchar(max)'),
                                1,
                                0,
                                N''
                            ) + NCHAR(10)
                    ),
                    N''
                ) +
                N'*/' +
                NCHAR(10) +
                CASE
                    WHEN @azure = 0
                    AND  @database_name IS NOT NULL
                    THEN
                        N'USE ' +
                        QUOTENAME(@database_name) +
                        N';'
                    ELSE N''
                END +
                NCHAR(10) +
                CASE
                    WHEN qsrs.context_settings IS NULL
                    OR   qsrs.context_settings = N''
                    THEN N''
                    ELSE
                        N'SET' +
                        REPLACE(qsrs.context_settings, N', ', N';' + NCHAR(10) + N'SET ') +
                        N';' +
                        NCHAR(10)
                END +
                /*
                Quoted, because some language names have spaces and
                parentheses in them: Português (Brasil), norsk (bokmål).
                */
                ISNULL
                (
                    N'SET LANGUAGE ' +
                    QUOTENAME(lang.name) +
                    N';' +
                    NCHAR(10),
                    N''
                ) +
                ISNULL
                (
                    N'SET DATEFORMAT ' +
                    CASE
                        WHEN qcs.date_format IS NULL
                        THEN NULL
                        ELSE
                            CASE qcs.date_format
                                 WHEN 1 THEN N'mdy'
                                 WHEN 2 THEN N'dmy'
                                 WHEN 3 THEN N'ymd'
                                 WHEN 4 THEN N'ydm'
                                 WHEN 5 THEN N'myd'
                                 WHEN 6 THEN N'dym'
                                 ELSE N'mdy'
                            END
                    END +
                    N';' +
                    NCHAR(10),
                    N''
                ) +
                ISNULL
                (
                    N'SET DATEFIRST ' +
                    RTRIM(qcs.date_first) +
                    N';' +
                    NCHAR(10),
                    N''
                ) +
                NCHAR(10) +
                /*
                A statement from a procedure, function, trigger, or batch has
                no (@...) declaration list in its text, but its plan still
                lists the parameters it compiled for. Run it raw and it fails
                with Msg 137, so it goes through sp_executesql with the
                declarations rebuilt from the plan, when every entry there
                is a typed @parameter.
                */
                CASE
                    WHEN rts.declaration_end IS NOT NULL
                    /*A list with no end is left in the text as it is*/
                    OR   (pd.has_plan_parameters = 1 AND ISNULL(rts.declaration_failed, 0) = 0)
                    THEN
                        N'EXECUTE sys.sp_executesql' +
                        NCHAR(10) +
                        N'    N''' +
                        /*
                        Under a binary collation only the quote character
                        itself is doubled. A width insensitive column
                        collation (the tempdb default can be one) also
                        doubled a full-width apostrophe (NCHAR(65287)) into
                        two plain quotes, which changed the string literal
                        in the repro.
                        */
                        /*
                        A backslash before a line break joins the two lines
                        in a literal. Two of each give the text back.
                        */
                        REPLACE
                        (
                            REPLACE
                            (
                                REPLACE
                                (
                                    repro_text.query_text COLLATE Latin1_General_100_BIN2,
                                    N'''',
                                    N''''''
                                ),
                                N'\' + NCHAR(13) + NCHAR(10),
                                N'\\' + NCHAR(13) + NCHAR(10) + NCHAR(13) + NCHAR(10)
                            ),
                            N'\' + NCHAR(10),
                            N'\\' + NCHAR(10) + NCHAR(10)
                        ) +
                        N''',' +
                        NCHAR(10) +
                        CASE
                            WHEN EXISTS
                                 (
                                     SELECT
                                         1/0
                                     FROM #query_parameters AS qp
                                     WHERE qp.plan_id = qsp.plan_id
                                 )
                            THEN
                                N'N''' +
                                STUFF
                                (
                                    (
                                        SELECT
                                            N', ' +
                                            qp.parameter_name +
                                            N' ' +
                                            qp.parameter_data_type
                                        FROM #query_parameters AS qp
                                        WHERE qp.plan_id = qsp.plan_id
                                        ORDER BY
                                            qp.parameter_name
                                        FOR XML
                                            PATH(N''),
                                            TYPE
                                    ).value(N'./text()[1]', N'nvarchar(max)'),
                                    1,
                                    2,
                                    N''
                                ) +
                                N''',' +
                                NCHAR(10) +
                                STUFF
                                (
                                    (
                                        SELECT
                                            N', ' +
                                            ISNULL
                                            (
                                                qp.parameter_compiled_value,
                                                N'NULL'
                                            )
                                        FROM #query_parameters AS qp
                                        WHERE qp.plan_id = qsp.plan_id
                                        ORDER BY
                                            qp.parameter_name
                                        FOR XML
                                            PATH(N''),
                                            TYPE
                                    ).value(N'./text()[1]', N'nvarchar(max)'),
                                    1,
                                    2,
                                    N''
                                ) +
                                N';' +
                                NCHAR(10)
                            ELSE
                                N'N'''';' +
                                NCHAR(10)
                        END
                    ELSE
                        repro_text.query_text +
                        NCHAR(10)
                END +
                CASE
                    WHEN CHARINDEX(N'FORCEPLAN ON', qsrs.context_settings) > 0
                    THEN N';SET FORCEPLAN OFF;' + NCHAR(10)
                    ELSE N''
                END
        )
FROM #query_store_plan AS qsp
JOIN #query_store_query AS qsq
  ON qsp.query_id = qsq.query_id
JOIN #query_store_query_text AS qsqt
  ON qsq.query_text_id = qsqt.query_text_id
/*
The text without its PSP hint, and where its statement starts, were found
once per text above
*/
LEFT JOIN #psp_hint_starts AS phs
  ON phs.query_text_id = qsqt.query_text_id
LEFT JOIN #repro_text_starts AS rts
  ON rts.query_text_id = qsqt.query_text_id
LEFT JOIN #statement_leads AS sl
  ON sl.query_text_id = qsqt.query_text_id
CROSS APPLY
(
    SELECT
        query_sql_text =
            ISNULL(phs.query_sql_text, qsqt.query_sql_text)
) AS psp
CROSS APPLY
(
    SELECT
        query_text_cleaned =
            CASE
                WHEN rts.text_start IS NOT NULL
                THEN
                    LTRIM
                    (
                        SUBSTRING
                        (
                            psp.query_sql_text,
                            rts.text_start,
                            LEN(psp.query_sql_text)
                        )
                    )
                ELSE psp.query_sql_text
            END
) AS clean_query
CROSS APPLY
(
    /*Where the statement's first word is in the cleaned text*/
    SELECT
        word_start =
            DATALENGTH(clean_query.query_text_cleaned) / 2 -
            DATALENGTH(sl.remaining) / 2 + 1
) AS ws
CROSS APPLY
(
    SELECT
        query_text =
            CASE
                WHEN sl.statement_kind = N'RETURN'
                THEN STUFF(clean_query.query_text_cleaned, ws.word_start, 6, N'SELECT')
                WHEN sl.statement_kind IN (N'IF', N'WHILE')
                AND  CHARINDEX(N'StatementType="COND', qsp.query_plan COLLATE Latin1_General_100_BIN2) > 0
                THEN
                    CASE
                        WHEN sl.statement_kind = N'WHILE'
                        THEN STUFF(clean_query.query_text_cleaned, ws.word_start, 5, N'IF')
                        ELSE clean_query.query_text_cleaned
                    END +
                    NCHAR(10) +
                    N'SELECT 1;'
                ELSE clean_query.query_text_cleaned
            END
) AS repro_text
CROSS APPLY
(
    SELECT
        has_plan_parameters =
            CASE
                WHEN EXISTS
                     (
                         SELECT
                             1/0
                         FROM #query_parameters AS qp
                         WHERE qp.plan_id = qsp.plan_id
                     )
                AND  NOT EXISTS
                     (
                         SELECT
                             1/0
                         FROM #query_parameters AS qp
                         WHERE qp.plan_id = qsp.plan_id
                         AND
                         (
                              qp.parameter_name NOT LIKE N'@%'
                           OR qp.parameter_data_type IS NULL
                           OR qp.parameter_compiled_value IS NULL
                         )
                     )
                THEN 1
                ELSE 0
            END
) AS pd
JOIN #query_store_runtime_stats AS qsrs
  ON qsp.plan_id = qsrs.plan_id
JOIN #query_context_settings AS qcs
  ON qsq.context_settings_id = qcs.context_settings_id
LEFT JOIN sys.syslanguages AS lang
  ON qcs.language_id = lang.langid
WHERE NOT EXISTS
      (
          SELECT
              1/0
          FROM #query_store_query_variant AS qsqv
          WHERE qsqv.dispatcher_plan_id = qsp.plan_id
      )
OPTION(RECOMPILE);


/*
Number each plan's parameter values in value order for the parameter_values
column. The parameter name breaks ties, so values that sort the same come
out in one order every run.
*/
SELECT
    @current_table = N'numbering parameter values';

INSERT
    #parameter_values
WITH
    (TABLOCK)
(
    plan_id,
    value_order,
    parameter_compiled_value
)
SELECT
    qp.plan_id,
    value_order =
        ROW_NUMBER() OVER
        (
            PARTITION BY
                qp.plan_id
            ORDER BY
                qp.parameter_compiled_value,
                qp.parameter_name
        ),
    qp.parameter_compiled_value
FROM #query_parameters AS qp
OPTION(RECOMPILE);

/*
Match sp_QuickieStore: when nothing landed in the search window there is no
repro to build, so tell the caller which table came back empty instead of
returning a silent, unexplained empty result set.
*/
IF EXISTS
(
    SELECT
        1/0
    FROM #repro_queries AS rq
)
BEGIN
SELECT
    table_name =
        N'results',
    database_name =
        /*A @database_name that is not here has no id: show the name given*/
        ISNULL(DB_NAME(qsrs.database_id), @database_name),
    executable_query =
        (
            SELECT
                [processing-instruction(_)] =
                    REPLACE(rq.executable_query COLLATE Latin1_General_BIN2, N'?>', N'? >')
            FOR XML
                PATH(N''),
                TYPE
        ),
    parameter_values =
        ISNULL
        (
            STUFF
            (
                (
                    SELECT
                        N', ' +
                        pv.parameter_compiled_value
                    FROM #parameter_values AS pv
                    WHERE pv.plan_id = rq.plan_id
                    ORDER BY
                        pv.value_order
                    FOR XML
                        PATH(N''),
                        TYPE
                ).value(N'./text()[1]', N'nvarchar(max)'),
                1,
                2,
                N''
            ),
        N'N/A'
    ),
    embedded_constants =
        ISNULL
        (
            STUFF
            (
                (
                    SELECT
                        N', ' +
                        ec.constant_value
                    FROM #embedded_constants AS ec
                    WHERE ec.plan_id = rq.plan_id
                    ORDER BY
                        ec.constant_value
                    FOR XML
                        PATH(N''),
                        TYPE
                ).value(N'./text()[1]', N'nvarchar(max)'),
                1,
                2,
                N''
            ),
        N'N/A'
    ),
    rq.query_id,
    rq.plan_id,
    qsp.all_plan_ids,
    qsp.compatibility_level,
    qsq.object_name,
    qsqt.query_sql_text_clickable,
    /*
    The too-large check above converted every plan and kept the xml, so the
    plan is not converted again here. NULL means it could not be converted.
    */
    query_plan =
         CASE
             WHEN qpx.query_plan_xml IS NOT NULL
             THEN qpx.query_plan_xml
             ELSE
                 (
                     SELECT
                         [processing-instruction(query_plan)] =
                             N'-- ' + NCHAR(13) + NCHAR(10) +
                             N'-- This is a huge query plan.' + NCHAR(13) + NCHAR(10) +
                             N'-- Remove the headers and footers, save it as a .sqlplan file, and re-open it.' + NCHAR(13) + NCHAR(10) +
                             NCHAR(13) + NCHAR(10) +
                             REPLACE(qsp.query_plan, N'<RelOp', NCHAR(13) + NCHAR(10) + N'<RelOp') +
                             NCHAR(13) + NCHAR(10) COLLATE Latin1_General_Bin2
                     FOR XML
                         PATH(N''),
                         TYPE
                 )
         END,
    qsrs.execution_type_desc,
    qsrs.first_execution_time,
    qsrs.last_execution_time,
    qsws.waits,
    qsrs.count_executions,
    qsrs.executions_per_second,
    qsrs.avg_duration_ms,
    qsrs.min_duration_ms,
    qsrs.max_duration_ms,
    qsrs.total_duration_ms,
    qsrs.last_duration_ms,
    qsrs.avg_cpu_time_ms,
    qsrs.min_cpu_time_ms,
    qsrs.max_cpu_time_ms,
    qsrs.total_cpu_time_ms,
    qsrs.last_cpu_time_ms,
    qsrs.last_dop,
    qsrs.min_dop,
    qsrs.max_dop,
    qsrs.avg_query_max_used_memory_mb,
    qsrs.last_query_max_used_memory_mb,
    qsrs.min_query_max_used_memory_mb,
    qsrs.max_query_max_used_memory_mb,
    qsrs.total_query_max_used_memory_mb,
    qsrs.avg_rowcount,
    qsrs.min_rowcount,
    qsrs.max_rowcount,
    qsrs.total_rowcount,
    qsrs.last_rowcount,
    qsrs.avg_num_physical_io_reads,
    qsrs.min_num_physical_io_reads,
    qsrs.max_num_physical_io_reads,
    qsrs.total_num_physical_io_reads,
    qsrs.last_num_physical_io_reads,
    qsrs.avg_logical_io_reads_mb,
    qsrs.min_logical_io_reads_mb,
    qsrs.max_logical_io_reads_mb,
    qsrs.total_logical_io_reads_mb,
    qsrs.last_logical_io_reads_mb,
    qsrs.avg_logical_io_writes_mb,
    qsrs.min_logical_io_writes_mb,
    qsrs.max_logical_io_writes_mb,
    qsrs.total_logical_io_writes_mb,
    qsrs.last_logical_io_writes_mb,
    qsrs.avg_physical_io_reads_mb,
    qsrs.min_physical_io_reads_mb,
    qsrs.max_physical_io_reads_mb,
    qsrs.total_physical_io_reads_mb,
    qsrs.last_physical_io_reads_mb
FROM
(
    /*
    #repro_queries has one row per plan and query: each table it is built
    from has one row per key. A DISTINCT here sorted the nvarchar(max)
    repro text along with the keys; the row number works on the keys only.
    With one row per key there is no tie for the ORDER BY to break.
    */
    SELECT
        rq.plan_id,
        rq.query_id,
        rq.executable_query,
        n =
            ROW_NUMBER() OVER
            (
                PARTITION BY
                    rq.plan_id,
                    rq.query_id
                ORDER BY
                    rq.plan_id
            )
    FROM #repro_queries AS rq
) AS rq
CROSS APPLY
(
  SELECT TOP (1)
      qsrs.*
  FROM #query_store_runtime_stats AS qsrs
  WHERE qsrs.plan_id = rq.plan_id
  ORDER BY
      qsrs.plan_id DESC
) AS qsrs
CROSS APPLY
(
  SELECT TOP (1)
      qsp.*
  FROM #query_store_plan AS qsp
  WHERE qsp.plan_id = rq.plan_id
  AND   qsp.query_id = rq.query_id
  ORDER BY
      qsp.plan_id DESC,
      qsp.query_id DESC
) AS qsp
CROSS APPLY
(
  SELECT TOP (1)
      qsq.*
  FROM #query_store_query AS qsq
  WHERE qsq.query_id = rq.query_id
  ORDER BY
      qsq.query_id DESC
) AS qsq
CROSS APPLY
(
  SELECT TOP (1)
      qsqt.*
  FROM  #query_store_query_text AS qsqt
  WHERE qsqt.query_text_id = qsq.query_text_id
  ORDER BY
      qsqt.query_text_id DESC
) AS qsqt
OUTER APPLY
(
    SELECT TOP (1)
        qpx.query_plan_xml
    FROM #query_plan_xml AS qpx
    WHERE qpx.plan_id = rq.plan_id
) AS qpx
OUTER APPLY
(
    SELECT
        qsws.plan_id,
        qsws.wait_category_desc,
        TotalWaitTime = SUM(qsws.total_query_wait_time_ms),
        AverageWaitTime = AVG(qsws.avg_query_wait_time_ms),
        MinimumWaitTime = MIN(qsws.min_query_wait_time_ms),
        MaximumWaitTime = MAX(qsws.max_query_wait_time_ms)
    FROM #query_store_wait_stats AS qsws
    WHERE qsws.plan_id = rq.plan_id
    GROUP BY
        qsws.plan_id,
        qsws.wait_category_desc
    ORDER BY
        TotalWaitTime DESC
    FOR
        XML
        PATH('waits'),
        TYPE
) AS qsws (waits)
WHERE rq.n = 1
ORDER BY
    qsrs.last_execution_time DESC
OPTION(RECOMPILE);
END;
ELSE
BEGIN
    SELECT
        result =
            N'#repro_queries is empty';
END;

END TRY

BEGIN CATCH
    IF @current_table IS NOT NULL
    BEGIN
        RAISERROR('error while %s', 10, 1, @current_table) WITH NOWAIT;
    END;

    IF @sql IS NOT NULL
    BEGIN
        RAISERROR('current dynamic sql:', 10, 1) WITH NOWAIT;
        RAISERROR('%s', 10, 1, @sql) WITH NOWAIT;
    END;

    /*
    No ROLLBACK here on purpose. This procedure only reads Query Store and builds
    strings - it opens no transaction of its own (there is no BEGIN TRANSACTION
    anywhere in it), so a ROLLBACK could only ever unwind the CALLER's
    transaction. That is the standard error-handling template misapplied to a
    read-only procedure: on any internal error it would silently destroy work the
    caller was in the middle of. It also broke INSERT ... EXECUTE against this
    proc, where the ROLLBACK raised Msg 3915 instead of surfacing the real error.
    sp_QuickieStore, which this was built from, carries no ROLLBACK either.
    */
    THROW;
END CATCH;

IF @debug = 1
BEGIN
    /*
    Debug result sets for temp tables
    */
    SELECT
        table_name =
            N'#query_store_runtime_stats',
        qsrs.*
    FROM #query_store_runtime_stats AS qsrs
    ORDER BY
        qsrs.plan_id
    OPTION(RECOMPILE);

    SELECT
        table_name =
            N'#parameter_shred',
        ps.*
    FROM #parameter_shred AS ps
    ORDER BY
        ps.plan_id
    OPTION(RECOMPILE);

    SELECT
        table_name =
            N'#query_store_plan',
        qsp.*
    FROM #query_store_plan AS qsp
    ORDER BY
        qsp.plan_id
    OPTION(RECOMPILE);

    SELECT
        table_name =
            N'#query_store_query_text',
        qsqt.*
    FROM #query_store_query_text AS qsqt
    ORDER BY
        qsqt.query_text_id
    OPTION(RECOMPILE);

    SELECT
        table_name =
            N'#query_store_query',
        qsq.*
    FROM #query_store_query AS qsq
    ORDER BY
        qsq.query_id
    OPTION(RECOMPILE);

    SELECT
        table_name =
            N'#query_context_settings',
        qcs.*
    FROM #query_context_settings AS qcs
    ORDER BY
        qcs.context_settings_id
    OPTION(RECOMPILE);

    SELECT
        table_name =
            N'#query_store_wait_stats',
        qsws.*
    FROM #query_store_wait_stats AS qsws
    ORDER BY
        qsws.plan_id
    OPTION(RECOMPILE);

    SELECT
        table_name =
            N'#query_store_plan_feedback',
        qspf.*
    FROM #query_store_plan_feedback AS qspf
    ORDER BY
        qspf.plan_feedback_id
    OPTION(RECOMPILE);

    SELECT
        table_name =
            N'#query_store_query_variant',
        qsqv.*
    FROM #query_store_query_variant AS qsqv
    ORDER BY
        qsqv.query_variant_query_id
    OPTION(RECOMPILE);

    SELECT
        table_name =
            N'#query_store_query_hints',
        qsqh.*
    FROM #query_store_query_hints AS qsqh
    ORDER BY
        qsqh.query_hint_id
    OPTION(RECOMPILE);

    SELECT
        table_name =
            N'#query_parameters',
        qp.*
    FROM #query_parameters AS qp
    ORDER BY
        qp.plan_id,
        qp.parameter_name
    OPTION(RECOMPILE);

    SELECT
        table_name =
            N'#reproduction_warnings',
        rw.*
    FROM #reproduction_warnings AS rw
    ORDER BY
        rw.plan_id,
        rw.warning_type
    OPTION(RECOMPILE);

    SELECT
        table_name =
            N'#repro_queries',
        rq.*
    FROM #repro_queries AS rq
    ORDER BY
        rq.plan_id
    OPTION(RECOMPILE);

    SELECT
        table_name =
            N'#embedded_constants',
        ec.*
    FROM #embedded_constants AS ec
    ORDER BY
        ec.plan_id,
        ec.constant_value
    OPTION(RECOMPILE);

    SELECT
        table_name =
            N'#all_plan_ids',
        ap.*
    FROM #all_plan_ids AS ap
    ORDER BY
        ap.query_id,
        ap.plan_id
    OPTION(RECOMPILE);

    SELECT
        table_name =
            N'#query_plan_xml',
        qpx.*
    FROM #query_plan_xml AS qpx
    ORDER BY
        qpx.plan_id
    OPTION(RECOMPILE);

    SELECT
        table_name =
            N'#query_text_normalized',
        qtn.*
    FROM #query_text_normalized AS qtn
    ORDER BY
        qtn.query_text_id
    OPTION(RECOMPILE);

    SELECT
        table_name =
            N'#psp_hint_starts',
        phs.*
    FROM #psp_hint_starts AS phs
    ORDER BY
        phs.query_text_id
    OPTION(RECOMPILE);

    SELECT
        table_name =
            N'#declared_parameters',
        dp.*
    FROM #declared_parameters AS dp
    ORDER BY
        dp.query_text_id,
        dp.parameter_name
    OPTION(RECOMPILE);

    SELECT
        table_name =
            N'#maintenance_plans',
        mp.*
    FROM #maintenance_plans AS mp
    ORDER BY
        mp.plan_id
    OPTION(RECOMPILE);

    SELECT
        table_name =
            N'#repro_text_starts',
        rts.*
    FROM #repro_text_starts AS rts
    ORDER BY
        rts.query_text_id
    OPTION(RECOMPILE);

    SELECT
        table_name =
            N'#plain_lists',
        pl.*
    FROM #plain_lists AS pl
    ORDER BY
        pl.query_text_id
    OPTION(RECOMPILE);

    SELECT
        table_name =
            N'#parameter_values',
        pv.*
    FROM #parameter_values AS pv
    ORDER BY
        pv.plan_id,
        pv.value_order
    OPTION(RECOMPILE);
END;

END; /*Final end*/
