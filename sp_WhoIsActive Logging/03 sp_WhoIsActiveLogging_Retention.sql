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

This will set delete tables older than a defined retention period, with  default of 10 days.

If you need to get or update sp_WhoIsActive:
https://github.com/amachanic/sp_whoisactive
(C) 2007-2024, Adam Machanic

*/

/*
SQL Agent has some weird settings.
This sets them to the correct ones.
*/

IF OBJECT_ID('dbo.sp_WhoIsActiveLogging_Retention') IS NULL
   BEGIN
       EXECUTE ('CREATE PROCEDURE dbo.sp_WhoIsActiveLogging_Retention AS RETURN 138;');
   END;
GO

ALTER PROCEDURE
    dbo.sp_WhoIsActiveLogging_Retention
(
    @RetentionPeriod integer = 10
)
AS
BEGIN
    SET STATISTICS XML OFF;
    SET NOCOUNT ON;
    SET XACT_ABORT OFF;
    SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

    /*
    A retention of 0 or less puts the cutoff at or after right now,
    so every logging table, including today's, would be dropped.
    Stop with an error instead of guessing what was meant.
    */
    IF @RetentionPeriod < 1
    BEGIN
        RAISERROR('@RetentionPeriod must be 1 or more days. You passed: %d. Nothing was dropped.', 16, 1, @RetentionPeriod) WITH NOWAIT;
        RETURN;
    END;

    /*
    Only dbo.WhoIsActive_YYYYMMDD tables are dropped, by the day in the name.
    A day before the cutoff date has no samples inside the retention period.
    */
    DECLARE
        @cutoff_date date = DATEADD(DAY, (@RetentionPeriod * -1), SYSDATETIME());

    IF EXISTS
    (
        SELECT
            1/0
        FROM sys.tables AS t
        WHERE t.schema_id = SCHEMA_ID(N'dbo')
        AND   t.name LIKE N'WhoIsActive[_][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]'
        AND   TRY_CONVERT(date, RIGHT(t.name, 8), 112) < @cutoff_date
    )
    BEGIN
        DECLARE
            @dsql nvarchar(MAX) = N'';

        SELECT
            @dsql +=
        (
            SELECT TOP (9223372036854775807)
                [text()] =
                    N'DROP TABLE ' +
                    QUOTENAME(SCHEMA_NAME(t.schema_id)) +
                    N'.' +
                    QUOTENAME(t.name) +
                    N';'
            FROM sys.tables AS t
            WHERE t.schema_id = SCHEMA_ID(N'dbo')
            AND   t.name LIKE N'WhoIsActive[_][0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]'
            AND   TRY_CONVERT(date, RIGHT(t.name, 8), 112) < @cutoff_date
            ORDER BY
                t.create_date DESC
            FOR XML
                PATH(N''),
                TYPE
        ).value
             (
                 './text()[1]',
                 'nvarchar(max)'
             );

        EXECUTE sys.sp_executesql
            @dsql;

        /*
        The views still read from the dropped tables, so refresh them.
        */
        IF EXISTS
        (
            SELECT
                1/0
            FROM sys.procedures AS p
            WHERE p.name = N'sp_WhoIsActiveLogging_CreateViews'
            AND   p.schema_id = SCHEMA_ID(N'dbo')
        )
        BEGIN
            EXECUTE dbo.sp_WhoIsActiveLogging_CreateViews;
        END;
    END;
END;
GO
