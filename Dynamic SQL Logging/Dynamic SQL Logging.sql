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

Stored procedure to be used for logging performance information from dynamic SQL

Copyright (c) 2027 Darling Data, LLC
https://www.erikdarling.com/

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"),
to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense,
and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM,
DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE
USE OR OTHER DEALINGS IN THE SOFTWARE.

*/

/*
A logging table from an older version does not have
the columns that identify the request, so add them.
*/
IF  OBJECT_ID(N'dbo.dynamic_sql_logger', N'U') IS NOT NULL
AND COL_LENGTH(N'dbo.dynamic_sql_logger', N'request_id') IS NULL
BEGIN
    ALTER TABLE
        dbo.dynamic_sql_logger
    ADD
        request_id integer NULL,
        start_time datetime NULL;
END;
GO

CREATE OR ALTER PROCEDURE
    dbo.logging
(
    @spid integer,
    @sql nvarchar(MAX),
    @query_plan xml,
    @guid_in uniqueidentifier,
    @guid_out uniqueidentifier OUTPUT
)
WITH RECOMPILE
AS
BEGIN
SET STATISTICS XML OFF;
SET NOCOUNT ON;
SET XACT_ABORT OFF;
SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;

/*variables for the variable gods*/
DECLARE
    @run_hash uniqueidentifier = NEWID();

IF NOT EXISTS
(
    SELECT
        1/0
    FROM sys.tables AS t
    WHERE t.name = N'dynamic_sql_logger'
    AND   t.schema_id = SCHEMA_ID(N'dbo')
)
BEGIN
    CREATE TABLE
        dbo.dynamic_sql_logger
    (
        run_hash uniqueidentifier,
        run_date datetime2,
        user_name sysname,
        cpu_time_ms decimal(18,2),
        total_elapsed_time_ms decimal(18,2),
        physical_reads_mb decimal(18,2),
        logical_reads_mb decimal(18,2),
        writes_mb decimal(18,2),
        statement_text nvarchar(MAX),
        execution_text nvarchar(MAX),
        query_plan xml,
        is_final bit DEFAULT 0,
        request_id integer NULL,
        start_time datetime NULL,
      CONSTRAINT loggerino
      PRIMARY KEY (run_hash)
    );
END;

/*first pass to collect initial metrics*/
IF @guid_in IS NULL
BEGIN
    INSERT
        dbo.dynamic_sql_logger
    (
        run_hash,
        run_date,
        user_name,
        cpu_time_ms,
        total_elapsed_time_ms,
        physical_reads_mb,
        logical_reads_mb,
        writes_mb,
        statement_text,
        execution_text,
        request_id,
        start_time
    )
    SELECT TOP (1)
        @run_hash,
        SYSDATETIME(),
        SUSER_NAME(),
        r.cpu_time,
        r.total_elapsed_time,
        physical_reads_mb =
            (r.reads * 8.) / 1024.,
        logical_reads_mb =
            (r.logical_reads * 8.) / 1024.,
        writes_mb =
            (r.writes * 8.) / 1024.,
        @sql AS statement_text,
        execution_text =
            (
                SELECT
                    deib.event_info
                FROM sys.dm_exec_input_buffer(@spid, r.request_id) AS deib
            ),
        r.request_id,
        r.start_time
    FROM sys.dm_exec_requests AS r
    WHERE r.session_id = @spid
    /*a session can have several requests, so take the calling one if it is there*/
    ORDER BY
        CASE
            WHEN r.session_id = @@SPID
            AND  r.request_id = CURRENT_REQUEST_ID()
            THEN 0
            ELSE 1
        END,
        r.start_time
    OPTION(RECOMPILE);

    SET @guid_out = @run_hash;
    RETURN;
END;

/*
Second pass to update metrics with final values.
The counters are per request, so both calls must see the same request.
*/
IF @guid_in IS NOT NULL
BEGIN
    UPDATE l
        SET
            l.cpu_time_ms =
                r.cpu_time - l.cpu_time_ms,
            l.total_elapsed_time_ms =
                r.total_elapsed_time - l.total_elapsed_time_ms,
            l.physical_reads_mb =
                ((r.reads * 8.) / 1024.) - l.physical_reads_mb,
            l.logical_reads_mb =
                ((r.logical_reads * 8.) / 1024.) - l.logical_reads_mb,
            l.writes_mb =
                ((r.writes * 8.) / 1024.) - l.writes_mb,
            l.query_plan =
                @query_plan,
            l.is_final =
                CONVERT(bit, 1)
    FROM dbo.dynamic_sql_logger AS l
    JOIN sys.dm_exec_requests AS r
      ON  r.request_id = l.request_id
      AND r.start_time = l.start_time
    WHERE l.run_hash = @guid_in
    AND   r.session_id = @spid
    OPTION(RECOMPILE);

    IF ROWCOUNT_BIG() = 0
    BEGIN
        RAISERROR('The request that the first call measured was not found, so no final values were logged. The row keeps its first values and is_final = 0. Make both calls to dbo.logging in the same batch.', 0, 1) WITH NOWAIT;
    END;

    RETURN;
END;
END;
