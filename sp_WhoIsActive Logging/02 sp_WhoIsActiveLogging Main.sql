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

This will log sp_WhoIsActive to a table.
It will create a new table every day to do this,
so you don't have a gigantic table to sift through
forever and ever, or until your drive fills up.

If you need to get or update sp_WhoIsActive:
https://github.com/amachanic/sp_whoisactive
(C) 2007-2024, Adam Machanic

If you get an error message that @get_memory_info
isn't a valid parameter, that's a pretty good
sign that you need to update sp_WhoIsActive

*/

IF OBJECT_ID('dbo.sp_WhoIsActiveLogging_Main') IS NULL
   BEGIN
       EXECUTE ('CREATE PROCEDURE dbo.sp_WhoIsActiveLogging_Main AS RETURN 138;');
   END;
GO

ALTER PROCEDURE
    dbo.sp_WhoIsActiveLogging_Main
(
    @RetentionPeriod int = 10
)
AS
BEGIN
    /*
    SQL Agent has some weird settings.
    This sets them to the correct ones.
    */
    SET
        NOCOUNT,
        XACT_ABORT,
        ANSI_NULLS,
        ANSI_PADDING,
        ANSI_WARNINGS,
        ARITHABORT,
        CONCAT_NULL_YIELDS_NULL,
        QUOTED_IDENTIFIER
    ON;

    SET NUMERIC_ROUNDABORT OFF;

    /*
    The tables, the views, and retention all use the database that this procedure is in.
    A copy in master can be run from any other database, where the views would not find the tables.
    */
    IF ISNULL(OBJECT_ID(QUOTENAME(DB_NAME()) + N'.dbo.sp_WhoIsActiveLogging_Main'), 0) <> @@PROCID
    BEGIN
        DECLARE
            @current_database sysname = DB_NAME();

        RAISERROR('The copy of dbo.sp_WhoIsActiveLogging_Main in master was run from database %s. Nothing was logged. Run it from master. To log to another database instead, drop the copies of the sp_WhoIsActiveLogging procedures in master and install them in that database.', 16, 1, @current_database) WITH NOWAIT;
        RETURN;
    END;

    /*
    Variables we know and love.

    If you have weird date settings you might need to change the replace character below.
    */
    DECLARE
        @destination_table sysname =
            N'WhoIsActive_' +
            REPLACE
            (
                CONVERT
                (
                    date,
                    GETDATE()
                ),
                N'-',
                N''
            ),
        @destination_schema sysname =
            N'dbo',
        @destination_database sysname =
            DB_NAME(),
        @parameters nvarchar(MAX)  =
            N'@destination_table sysname',
        @schema nvarchar(MAX) =
            N'';

    /*
    Some assembly required
    */
    SELECT
        @destination_table =
            QUOTENAME(@destination_database) +
            N'.' +
            QUOTENAME(@destination_schema) +
            N'.' +
            QUOTENAME(@destination_table);

    /*
    Create the table for logging.
    */
    IF OBJECT_ID(@destination_table) IS NULL
    BEGIN

        EXECUTE dbo.sp_WhoIsActive
            @get_transaction_info = 1,
            @get_outer_command = 1,
            @get_plans = 1,
            @get_task_info = 2,
            @get_additional_info = 1,
            @find_block_leaders = 1,
            @get_memory_info = 1,
            @return_schema = 1,
            @schema = @schema OUTPUT;

        SELECT
            @schema =
                REPLACE
                (
                    @schema,
                    N'<table_name>',
                    @destination_table
                );

        EXECUTE sys.sp_executesql
            @schema;

    END;

    /*
    This logs to the table.
    */
    EXECUTE dbo.sp_WhoIsActive
        @get_transaction_info = 1,
        @get_outer_command = 1,
        @get_plans = 1,
        @get_task_info = 2,
        @get_additional_info = 1,
        @find_block_leaders = 1,
        @get_memory_info = 1,
        @destination_table = @destination_table;

    /*Execute this to prune tables*/
    EXECUTE dbo.sp_WhoIsActiveLogging_Retention
        @RetentionPeriod = @RetentionPeriod;

    /*Execute this to create views*/
    EXECUTE dbo.sp_WhoIsActiveLogging_CreateViews;
END;
GO
