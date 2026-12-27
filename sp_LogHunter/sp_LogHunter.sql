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
██╗      ██████╗  ██████╗
██║     ██╔═══██╗██╔════╝
██║     ██║   ██║██║  ███╗
██║     ██║   ██║██║   ██║
███████╗╚██████╔╝╚██████╔╝
╚══════╝ ╚═════╝  ╚═════╝

██╗  ██╗██╗   ██╗███╗   ██╗████████╗███████╗██████╗
██║  ██║██║   ██║████╗  ██║╚══██╔══╝██╔════╝██╔══██╗
███████║██║   ██║██╔██╗ ██║   ██║   █████╗  ██████╔╝
██╔══██║██║   ██║██║╚██╗██║   ██║   ██╔══╝  ██╔══██╗
██║  ██║╚██████╔╝██║ ╚████║   ██║   ███████╗██║  ██║
╚═╝  ╚═╝ ╚═════╝ ╚═╝  ╚═══╝   ╚═╝   ╚══════╝╚═╝  ╚═╝

Copyright 2027 Darling Data, LLC
https://www.erikdarling.com/

For usage and licensing details, run:
EXECUTE sp_LogHunter
    @help = 1;

For working through errors:
EXECUTE sp_LogHunter
    @debug = 1;

For support, head over to GitHub:
https://code.erikdarling.com

EXECUTE sp_LogHunter;

*/

IF OBJECT_ID(N'dbo.sp_LogHunter', N'P') IS NULL
   BEGIN
       EXECUTE (N'CREATE PROCEDURE dbo.sp_LogHunter AS RETURN 138;');
   END;
GO

ALTER PROCEDURE
    dbo.sp_LogHunter
(
    @days_back integer = -7, /*How many days back you want to look in the error logs*/
    @start_date datetime = NULL, /*If you want to search a specific time frame*/
    @end_date datetime = NULL, /*If you want to search a specific time frame*/
    @custom_message nvarchar(4000) = NULL, /*If there's something you specifically want to search for*/
    @custom_message_only bit = 0, /*If you only want to search for this specific thing*/
    @first_log_only bit = 0, /*If you only want to search the first log file*/
    @language_id integer = 1033, /*If you want to use a language other than English*/
    @help bit = 0, /*Get help*/
    @debug bit = 0, /*Prints messages and selects from temp tables*/
    @version varchar(30) = NULL OUTPUT,
    @version_date datetime = NULL OUTPUT
)
WITH RECOMPILE
AS
SET STATISTICS XML OFF;
SET NOCOUNT ON;
SET XACT_ABORT ON;
SET IMPLICIT_TRANSACTIONS OFF; /*a caller with it on would be left with an open transaction*/
SET TRANSACTION ISOLATION LEVEL READ UNCOMMITTED;
SET DATEFORMAT MDY;
/*A row limit set by the caller would cut the list of searches and the log rows*/
SET ROWCOUNT 0;

BEGIN
    SELECT
        @version = '4.0',
        @version_date = '20270101';

    IF @help = 1
    BEGIN
        SELECT
            introduction =
                'hi, i''m sp_LogHunter!' UNION ALL
        SELECT  'you can use me to look through your error logs for bad stuff' UNION ALL
        SELECT  'all scripts and documentation are available here: https://code.erikdarling.com' UNION ALL
        SELECT  'from your loving sql server consultant, erik darling: https://erikdarling.com';

        SELECT
            parameter_name =
                ap.name,
            data_type = t.name,
            description =
                CASE ap.name
                     WHEN N'@days_back' THEN 'how many days back you want to search the logs'
                     WHEN N'@start_date' THEN 'if you want to search a specific time frame'
                     WHEN N'@end_date' THEN 'if you want to search a specific time frame'
                     WHEN N'@custom_message' THEN 'if you want to search for a custom string. the built-in noise filter never removes the lines it finds'
                     WHEN N'@custom_message_only' THEN 'only search for the custom string'
                     WHEN N'@first_log_only' THEN 'only search through the first error log'
                     WHEN N'@language_id' THEN 'does not translate the search strings; they are English literals. Use @custom_message on non-English servers'
                     WHEN N'@help' THEN 'how you got here'
                     WHEN N'@debug' THEN 'dumps raw temp table contents'
                     WHEN N'@version' THEN 'OUTPUT; for support'
                     WHEN N'@version_date' THEN 'OUTPUT; for support'
                END,
            valid_inputs =
                CASE ap.name
                     WHEN N'@days_back' THEN 'an integer; will be converted to a negative number automatically'
                     WHEN N'@start_date' THEN 'a datetime value'
                     WHEN N'@end_date' THEN 'a datetime value'
                     WHEN N'@custom_message' THEN 'something specific you want to search for. no wildcards or substitutions.'
                     WHEN N'@custom_message_only' THEN 'NULL, 0, 1'
                     WHEN N'@first_log_only' THEN 'NULL, 0, 1'
                     WHEN N'@language_id' THEN '1033; anything else only triggers a warning, because the search strings stay English'
                     WHEN N'@help' THEN 'NULL, 0, 1'
                     WHEN N'@debug' THEN 'NULL, 0, 1'
                     WHEN N'@version' THEN 'OUTPUT; for support'
                     WHEN N'@version_date' THEN 'OUTPUT; for support'
                END,
            defaults =
                CASE ap.name
                     WHEN N'@days_back' THEN '-7'
                     WHEN N'@start_date' THEN 'NULL'
                     WHEN N'@end_date' THEN 'NULL'
                     WHEN N'@custom_message' THEN 'NULL'
                     WHEN N'@custom_message_only' THEN '0'
                     WHEN N'@first_log_only' THEN '0'
                     WHEN N'@language_id' THEN '1033'
                     WHEN N'@help' THEN '0'
                     WHEN N'@debug' THEN '0'
                     WHEN N'@version' THEN 'none; OUTPUT'
                     WHEN N'@version_date' THEN 'none; OUTPUT'
                END
        FROM sys.all_parameters AS ap
        JOIN sys.all_objects AS o
          ON ap.object_id = o.object_id
        JOIN sys.types AS t
          ON  ap.system_type_id = t.system_type_id
          AND ap.user_type_id = t.user_type_id
        WHERE o.name = N'sp_LogHunter'
        ORDER BY
            ap.parameter_id
        OPTION(RECOMPILE);

        SELECT
            mit_license_yo = 'i am MIT licensed, so like, do whatever'

        UNION ALL

        SELECT
            mit_license_yo = 'see printed messages for full license';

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

    /*Check if we're unfortunate*/
    IF
    (
        SELECT
            CONVERT
            (
                integer,
                SERVERPROPERTY('EngineEdition')
            )
    ) = 5
    BEGIN
       RAISERROR(N'This will not run on Azure SQL DB because it''s horrible.', 11, 1) WITH NOWAIT;
       RETURN;
    END;

    /*
    Don't test for sysadmin here. An account can hold EXECUTE on
    xp_readerrorlog without being one, and IS_SRVROLEMEMBER answers
    no while the procedure runs fine. Ask about the permission we
    actually need instead.
    */
    IF
    (
        SELECT
            can_read =
                ISNULL
                (
                    HAS_PERMS_BY_NAME
                    (
                        N'master.dbo.xp_readerrorlog',
                        N'OBJECT',
                        N'EXECUTE'
                    ),
                    0
                )
    ) = 0
    AND OBJECT_ID(N'rdsadmin.dbo.rds_read_error_log', N'P') IS NULL
    BEGIN
       RAISERROR(N'Current user does not have EXECUTE permission on xp_readerrorlog, so we can''t read the error log', 11, 1) WITH NOWAIT;
       RETURN;
    END;

    /*Validate the language id*/
    IF NOT EXISTS
    (
        SELECT
            1/0
        FROM sys.messages AS m
        WHERE m.language_id = @language_id
    )
    BEGIN
       RAISERROR(N'%i is not a valid language_id in sys.messages.', 11, 1, @language_id) WITH NOWAIT;
       RETURN;
    END;

    /*
    Say so, rather than pretending. @language_id is validated and then
    never used: every search string below is an English literal matched
    against the error log's raw text, so pointing this at a non-English
    server finds nothing and says nothing about why. Warn instead of
    quietly handing back an empty result set that reads like good news.
    */
    IF @language_id <> 1033
    BEGIN
        RAISERROR(N'The search strings are English literals, so @language_id = %i will not translate them. Expect few or no results on a non-English server; use @custom_message to search in your own language.', 10, 1, @language_id) WITH NOWAIT;
    END;

    /*Fix days back a little bit*/
    IF @days_back = 0
    BEGIN
        SELECT
            @days_back = -1;
    END;

    IF @days_back > 0
    BEGIN
        SELECT
            @days_back *= -1;
    END;

    /*
    A NULL @days_back with no date range is fatal, and silently so: it
    makes DATEADD return NULL, so the search has no start date and no line
    is ever inside it. The procedure finds nothing, and reports a clean
    bill of health on a server that may be on fire. Put it back on the documented default.
    */
    IF  @days_back IS NULL
    AND @start_date IS NULL
    AND @end_date IS NULL
    BEGIN
        SELECT
            @days_back = -7;
    END;

    /*
    Clamp before DATEADD sees it. An absurd @days_back (a caller reaching
    for "everything") overflows the datetime range and kills the run with
    an arithmetic error instead of just searching every log we have.
    */
    IF @days_back < -36500
    BEGIN
        SELECT
            @days_back = -36500;
    END;

    /*Fix custom message only if NULL*/
    IF @custom_message_only IS NULL
    BEGIN
        SELECT
            @custom_message_only = 0;
    END;

    /*
    @custom_message_only = 1 means "skip the canned search strings and
    look only for the user-supplied @custom_message". Without a message
    to search for, the run would read nothing and find nothing.
    Reject the combination up front.
    */
    IF @custom_message_only = 1
    AND (@custom_message IS NULL OR LEN(@custom_message) = 0)
    BEGIN
        RAISERROR(N'@custom_message_only = 1 requires a non-empty @custom_message. Provide a search string or set @custom_message_only = 0.', 11, 1) WITH NOWAIT;
        RETURN;
    END;

    /*Fix @end_date*/
    IF  @start_date IS NOT NULL
    AND @end_date IS NULL
    BEGIN
        SELECT
             @end_date = SYSDATETIME();

        IF @start_date > @end_date
        BEGIN
            RAISERROR(N'@start_date is in the future.', 11, 1) WITH NOWAIT;
            RETURN;
        END;
    END;

    /*Fix @start_date*/
    IF  @start_date IS NULL
    AND @end_date IS NOT NULL
    BEGIN
        SELECT
             @start_date = DATEADD(DAY, -7, @end_date);
    END;

    /*
    Reject a reversed date range up front. Without this, xp_readerrorlog
    silently returns zero rows for a start date after the end date - the
    exact "looks like a clean bill of health but never actually searched"
    failure mode this proc's own comments guard against everywhere else.
    */
    IF  @start_date IS NOT NULL
    AND @end_date IS NOT NULL
    AND @start_date > @end_date
    BEGIN
        RAISERROR(N'@start_date must be earlier than @end_date.', 11, 1) WITH NOWAIT;
        RETURN;
    END;

    /*
    Retire @days_back once we are in date-range mode, and do it HERE —
    after the two fixups above, not before them.

    One supplied date is enough to be in date-range mode, because a
    caller who supplies only one gets the other filled in just above.
    If @days_back survived at its -7 default past this point, the log
    file pruner below would delete every archive older than a week — so
    searching for an incident from three months ago would quietly throw
    away the only file that contained it and return nothing.
    */
    IF  @days_back IS NOT NULL
    AND
    (
         @start_date IS NOT NULL
      OR @end_date IS NOT NULL
    )
    BEGIN
        SELECT
            @days_back = NULL;
    END;

    /*Debuggo*/
    IF @debug = 1
    BEGIN
        SELECT
            days_back = @days_back,
            start_date = @start_date,
            end_date = @end_date;
    END;

    /*variables for the variable gods*/
    DECLARE
        @c nvarchar(4000) /*the read in readable form, for #errors and @debug*/,
        @l_log integer /*log file to read*/,
        @text nvarchar(4000) /*text to filter the read by, NULL for every line*/,
        @from nvarchar(30) /*start of the read*/,
        @to nvarchar(30) /*end of the read*/,
        @last_id integer = 0 /*highest #raw id before the current read*/,
        @first_read_id integer = NULL /*highest #raw id after the first of two reads on Linux*/,
        @reads CURSOR,
        @is_linux bit =
            CASE
                WHEN SERVERPROPERTY(N'PathSeparator') = N'/'
                THEN 1
                ELSE 0
            END,
        @window_start datetime =
            ISNULL(@start_date, CONVERT(date, DATEADD(DAY, @days_back, SYSDATETIME()))),
        @window_end datetime =
            ISNULL(@end_date, CONVERT(date, DATEADD(DAY, 1, SYSDATETIME()))),
        /*If using RDS, need to call a different procedure*/
        @read_procedure nvarchar(100) =
            CASE
                WHEN OBJECT_ID(N'rdsadmin.dbo.rds_read_error_log', N'P') IS NOT NULL
                THEN N'rdsadmin.dbo.rds_read_error_log'
                ELSE N'master.dbo.xp_readerrorlog'
            END;

    /*temp tables for holding temporary things*/
    CREATE TABLE
        #raw
    (
        /*Files are read oldest first, so id is the order of the log*/
        id integer
           IDENTITY
           PRIMARY KEY CLUSTERED,
        log_date datetime NULL,
        process_info nvarchar(100) NULL,
        text nvarchar(4000) NULL,
        /*Binary comparison of upper case text is much faster than a case-insensitive one*/
        upper_text AS
            UPPER(text COLLATE Latin1_General_100_CI_AS) COLLATE Latin1_General_100_BIN2 PERSISTED,
        /*
        Only set for the first line of an error, "Error: n, Severity: s, State: t.",
        which has its text on the next line. In terse mode the text follows on
        the same line, so that is an ordinary line.
        */
        severity AS
            CASE
                WHEN text LIKE N'Error: [0-9]%, Severity: [0-9]%, State: [0-9]%.'
                AND  text NOT LIKE N'Error: %, Severity: %, State: %[^0-9]%.'
                THEN TRY_CONVERT(integer, REPLACE(SUBSTRING(text, CHARINDEX(N'Severity: ', text) + 10, 2), N',', N''))
            END
    );

    /*Lines that the read from the end of a file adds, newest first*/
    CREATE TABLE
        #tail
    (
        id integer
           IDENTITY
           PRIMARY KEY CLUSTERED,
        log_date datetime NULL,
        process_info nvarchar(100) NULL,
        text nvarchar(4000) NULL
    );

    CREATE TABLE
        #error_log
    (
        id integer
           PRIMARY KEY CLUSTERED,
        log_date datetime NULL,
        process_info nvarchar(100) NULL,
        text nvarchar(4000) NULL,
        /*
        1 for a row that has the caller's @custom_message in it. The noise
        filter below never removes these: the caller asked for that text by
        name, so a built-in "dumb message" pattern must not hide it.
        */
        is_custom bit NOT NULL,
        /*1 for a row that the built-in searches want, until the noise filter says no*/
        is_canned bit NOT NULL,
        severity integer NULL,
        /*The other line of the same error, for its first line and for its text*/
        pair_id integer NULL
    );

    CREATE TABLE
        #enum
    (
        archive integer
          PRIMARY KEY CLUSTERED,
        /*
        datetime, not date. sp_enumerrorlogs reports each archive's last
        write with a time component; truncating it to midnight made an
        archive that ended this afternoon compare as if it had ended at
        00:00, so the window bound below could rule out a file that
        actually reaches into the window.
        */
        log_date datetime,
        log_size bigint
    );

    CREATE TABLE
        #search
    (
        id integer
           IDENTITY
           PRIMARY KEY CLUSTERED,
        search_string nvarchar(4000) NOT NULL,
        upper_string AS
            UPPER(search_string COLLATE Latin1_General_100_CI_AS) COLLATE Latin1_General_100_BIN2 PERSISTED,
        /*1 for the searches that look at least 90 days back*/
        is_canary bit NOT NULL
    );

    CREATE TABLE
        #errors
    (
        id integer
           PRIMARY KEY CLUSTERED
           IDENTITY,
        command nvarchar(4000) NOT NULL,
        error_message nvarchar(4000) NULL
    );

    /*
    With XACT_ABORT ON, any error dooms the caller's transaction, and then
    the CATCH blocks for the log files can't write to a temp table.
    */
    SET XACT_ABORT OFF;

    /*get all the error logs*/
    BEGIN TRY
        INSERT
            #enum
        (
            archive,
            log_date,
            log_size
        )
        EXECUTE sys.sp_enumerrorlogs;
    END TRY
    BEGIN CATCH
        /*
        27219: sp_enumerrorlogs needs VIEW SERVER STATE or membership in
        securityadmin, which EXECUTE on xp_readerrorlog does not imply.
        SQL Server 2022 and later also accept VIEW ANY ERROR LOG, which
        grants less. Read the current log rather than failing outright,
        since xp_readerrorlog can do that much.
        */
        IF ERROR_NUMBER() = 27219
        BEGIN
            INSERT
                #enum
            (
                archive,
                log_date,
                log_size
            )
            VALUES
            (
                0,
                SYSDATETIME(),
                0
            );

            DECLARE
                @log_permission nvarchar(60) = N'VIEW SERVER STATE' /*smallest permission that lists the archives*/;

            IF EXISTS
            (
                SELECT
                    1/0
                FROM sys.fn_builtin_permissions(N'SERVER') AS p
                WHERE p.permission_name = N'VIEW ANY ERROR LOG'
            )
            BEGIN
                SELECT
                    @log_permission = N'VIEW ANY ERROR LOG';
            END;

            RAISERROR(N'Archived error logs need the %s permission. Reading the current log only.', 0, 1, @log_permission) WITH NOWAIT;
        END
        ELSE
        BEGIN
            ;THROW;
        END;
    END CATCH;

    SET XACT_ABORT ON;

    IF @debug = 1 BEGIN SELECT table_name = '#enum before delete', e.* FROM #enum AS e; END;

    /*filter out log files we won't use, if @days_back is set*/
    IF @days_back IS NOT NULL
    BEGIN
        DELETE
            e WITH(TABLOCKX)
        FROM #enum AS e
        /*
        sp_enumerrorlogs can report an archive's last write too early, for
        two reasons. It cuts the time down to the minute. And it uses the
        current UTC offset, so after the clocks go back, a log that ended
        in summer time is reported one hour before its last line. 61
        minutes cover both. An archive that is kept for nothing costs one
        read, which filters by date.

        The search below starts at midnight @days_back days ago, so compare
        against that date, not against now minus the days: an archive that
        rolled between midnight and the current time of day still holds
        entries inside the search window.
        */
        WHERE DATEADD(MINUTE, 61, e.log_date) < CONVERT(date, DATEADD(DAY, @days_back, SYSDATETIME()))
        AND   e.archive > 0
        OPTION(RECOMPILE);
    END;

    /*
    Filter out log files we won't use, if @start_date and @end_date are set.

    Only the START of the window can rule a log file out, and that is the
    whole subtlety here. sp_enumerrorlogs reports each archive's LAST
    write, not its first, so a file stamped "March 10" holds entries
    reaching back to whenever the previous archive ended. Excluding
    anything stamped AFTER @end_date would throw away precisely the file
    that straddles the end of the window, i.e. the one most likely to
    contain the incident being investigated.

    A file whose last write predates the window truly cannot contain it,
    so that is the only safe exclusion. Keeping the newer files costs a
    little extra reading and nothing else: xp_readerrorlog filters by
    date again on the way out, so no out-of-window rows survive.
    */
    IF  @start_date IS NOT NULL
    AND @end_date IS NOT NULL
    BEGIN
        DELETE
            e WITH(TABLOCKX)
        FROM #enum AS e
        /*
        A file's last write is where it ENDS; where it STARTS is the last
        write of the archive before it (the one rotated out to make room).
        Archives count upward into the past, so that is the next-higher
        number. The oldest file has no predecessor and reaches back
        indefinitely, which a NULL here handles by never matching.
        */
        OUTER APPLY
        (
            SELECT TOP (1)
                starts_at = e2.log_date
            FROM #enum AS e2
            WHERE e2.archive > e.archive
            ORDER BY
                e2.archive
        ) AS prior
        WHERE e.archive > 0
        AND
        (
              /*
              Ended before we started looking, with the same 61 minutes
              as above.
              */
              DATEADD(MINUTE, 61, e.log_date) < @start_date
              /*
              Or did not begin until after we stopped. In summer time, a log
              that ended in winter time is reported one hour too late. The
              cut to the minute only makes it earlier, so 60 is enough here.
              */
           OR DATEADD(MINUTE, -60, prior.starts_at) > @end_date
        )
        OPTION(RECOMPILE);
    END;

    /*
    Maybe you only want the first one anyway. Archive 0 IS the current
    log, so "archive > 0" is the predicate that keeps exactly one file.
    */
    IF @first_log_only = 1
    BEGIN
        DELETE
            e WITH(TABLOCKX)
        FROM #enum AS e
        WHERE e.archive > 0
        OPTION(RECOMPILE);
    END;

    IF @debug = 1 BEGIN SELECT table_name = '#enum after delete', e.* FROM #enum AS e; END;

    /*
    insert some canary values for things that we should always hit. look a little further back for these,
    but only in the files that can reach into the window. SQL Server writes the version line at the top of
    every new log, so older files add little.
    */
    INSERT
        #search
    (
        search_string,
        is_canary
    )
    SELECT
        x.search_string,
        is_canary = 1
    FROM
    (
        VALUES
            (N'Microsoft SQL Server'),
            (N'detected'),
            (N'SQL Server has encountered'),
            (N'Warning: Enterprise Server/CAL license used for this instance')
    ) AS x (search_string)
    WHERE @custom_message_only = 0
    OPTION(RECOMPILE);

    /*these are the search strings we currently care about*/
    INSERT
        #search
    (
        search_string,
        is_canary
    )
    SELECT
        v.search_string,
        is_canary = 0
    FROM
    (
        VALUES
            ('error'), ('corrupt'), ('insufficient'), ('DBCC CHECKDB'), ('Attempt to fetch logical page'), ('Total Log Writer threads'),
            ('Wait for redo catchup for the database'), ('Restart the server to resolve this problem'), ('running low'), ('unexpected'),
            ('fail'), ('contact'), ('incorrect'), ('allocate'), ('allocation'), ('Timeout occurred'), ('memory manager'), ('operating system'),
            ('cannot obtain a LOCK resource'), ('Server halted'), ('spawn'), ('BobMgr'), ('Sort is retrying the read'), ('service'),
            ('resumed'), ('repair the database'), ('buffer'), ('I/O Completion Port'), ('assert'), ('integrity'), ('latch'), ('SQL Server is exiting'),
            ('SQL Server is unable to run'), ('suspect'), ('restore the database'), ('checkpoint'), ('version store is full'), ('Setting database option'),
            ('Perform a restore if necessary'), ('Autogrow of file'), ('Bringing down database'), ('hot add'), ('Server shut down'),
            ('stack'), ('inconsistency.'), ('invalid'), ('time out occurred'), ('The transaction log for database'), ('The virtual log file sequence'),
            ('Cannot accept virtual log file sequence'), ('The transaction in database'), ('Shutting down'), ('thread pool'), ('debug'), ('resolving'),
            ('Cannot load the Query Store metadata'), ('Cannot acquire'), ('SQL Server evaluation period has expired'), ('terminat'), ('currently busy'),
            ('SQL Server has been configured for lightweight pooling'), ('IOCP'), ('Not enough memory for the configured number of locks'),
            ('The tempdb database data files are not configured with the same initial size and autogrowth settings'), ('The SQL Server image'), ('affinity'),
            ('SQL Server is starting'), ('Ignoring trace flag '), ('20 physical cores'), ('No free space'), ('Warning ******************'),
            ('SQL Server should be restarted'), ('Server name is'), ('Could not connect'), ('yielding'), ('worker thread'), ('A new connection was rejected'),
            ('A significant part of sql server process memory has been paged out'), ('Dispatcher'), ('I/O requests taking longer than'), ('killed'),
            ('SQL Server could not start'), ('SQL Server cannot start'), ('System Manufacturer:'), ('columnstore'), ('timed out'), ('inconsistent'),
            ('flushcache'), ('Recovery for availability database'),
            ('log shipping'), ('user-specified certificate'), ('has expired'), ('has been suspended'), ('timeout has occurred'), ('out of memory'),
            ('Could not load the DLL'), ('minimal configuration'), ('is unavailable because'), ('deferred transactions'), ('connection has been lost'),
            ('safe boot mode'), ('BEGIN TRANSACTION'), ('Long Sync IO'), ('shutdown has been initiated'), ('SQL Server shutdown due to'),
            ('Deadlock encountered'), ('deadlock-list'), ('deadlock victim'), ('sidelist aborted'), ('Execution aborted'),
            ('DBCC TRACEON'), ('DBCC TRACEOFF'), ('single-user mode'), ('Lock request time out')
    ) AS v (search_string)
    WHERE @custom_message_only = 0
    OPTION(RECOMPILE);

    IF @debug = 1
    BEGIN
        SELECT table_name = '#search', s.* FROM #search AS s;
    END;

    /*
    Read each file once, and search the lines afterwards. A read for every
    search is very slow on Linux. Two cases use the filter of the read
    instead, because it is far cheaper than fetching every line:
     * the canary searches, for the time before the window
     * @custom_message_only = 1

    The order must be ASC: with DESC, SQL Server on Linux leaves out the
    first line of each file, which is the version. But on Linux a line with an
    emoji in it can end a read early, with no error. So there a second read goes
    from the end of the file back to the last line that the first one found. If
    that one ends early too, the lines between the two reads are missing, and
    #errors says so.
    */
    SET @reads =
        CURSOR
        LOCAL
        STATIC
        READ_ONLY
    FOR
    SELECT
        e.archive,
        r.search_string,
        date_from = CONVERT(nvarchar(30), r.date_from, 121),
        date_to = CONVERT(nvarchar(30), r.date_to, 121)
    FROM #enum AS e
    CROSS JOIN
    (
        SELECT
            s.search_string,
            date_from = CONVERT(datetime, CONVERT(date, DATEADD(DAY, -90, SYSDATETIME()))),
            date_to = DATEADD(MILLISECOND, -3, @window_start)
        FROM #search AS s
        WHERE s.is_canary = 1
        AND   @days_back > -90

        UNION ALL

        SELECT
            search_string = CASE WHEN @custom_message_only = 1 THEN @custom_message END,
            date_from = @window_start,
            date_to = @window_end
    ) AS r
    ORDER BY
        e.archive DESC,
        r.date_from
    OPTION(RECOMPILE);

    OPEN @reads;

    FETCH NEXT
    FROM @reads
    INTO @l_log, @text, @from, @to;

    /*As above: a read that fails must not doom the caller's transaction*/
    SET XACT_ABORT OFF;

    WHILE @@FETCH_STATUS = 0
    BEGIN
        SELECT
            @c =
                N'EXECUTE ' +
                @read_procedure +
                N' ' +
                CONVERT(nvarchar(11), @l_log) +
                N', 1, ' +
                ISNULL(N'N''' + REPLACE(@text, N'''', N'''''') + N'''', N'NULL') +
                N', NULL, N''' +
                @from +
                N''', N''' +
                @to +
                N''', N''ASC'';';

        IF @debug = 1 BEGIN RAISERROR('@c: %s', 0, 1, @c) WITH NOWAIT; END;

        SELECT
            @last_id = ISNULL(MAX(r.id), 0)
        FROM #raw AS r;

        TRUNCATE TABLE
            #tail;

        BEGIN TRY
            /*The arguments must be nvarchar: an extended procedure does not convert them*/
            INSERT
                #raw
            (
                log_date,
                process_info,
                text
            )
            EXECUTE @read_procedure
                @l_log,
                1,
                @text,
                NULL,
                @from,
                @to,
                N'ASC';

            IF @is_linux = 1
            BEGIN
                /*The last line with the latest time: the clock can be set back after it*/
                SELECT
                    @first_read_id = NULL;

                SELECT TOP (1)
                    @from = ISNULL(CONVERT(nvarchar(30), r.log_date, 121), @from),
                    @first_read_id = r.id
                FROM #raw AS r
                WHERE r.id > @last_id
                ORDER BY
                    r.log_date DESC,
                    r.id DESC;

                INSERT
                    #tail
                (
                    log_date,
                    process_info,
                    text
                )
                EXECUTE @read_procedure
                    @l_log,
                    1,
                    @text,
                    NULL,
                    @from,
                    @to,
                    N'DESC';

                INSERT
                    #raw
                (
                    log_date,
                    process_info,
                    text
                )
                SELECT
                    t.log_date,
                    t.process_info,
                    t.text
                FROM #tail AS t
                WHERE NOT EXISTS
                (
                    SELECT
                        1/0
                    FROM #raw AS r
                    WHERE r.id > @last_id
                    AND   r.log_date = t.log_date
                    AND   r.process_info = t.process_info
                    /*Only the first read ends the last line of a log with a line feed*/
                    AND   REPLACE(r.text, NCHAR(10), N'') = REPLACE(t.text, NCHAR(10), N'')
                )
                ORDER BY
                    t.id DESC
                OPTION(RECOMPILE);

                /*
                The second read starts at the latest time in the first one, so it
                finds that line again, unless it ended early too. If
                only the second read found lines, the first one ended before them.
                */
                INSERT
                    #errors
                (
                    command,
                    error_message
                )
                SELECT
                    @c,
                    N'Lines can be missing from ' +
                    @from +
                    N' to ' +
                    CONVERT(nvarchar(30), MIN(t.log_date), 121) +
                    N'. On Linux, a line with an emoji can end a read of the log early.'
                FROM #tail AS t
                HAVING
                    COUNT_BIG(*) > 0
                AND NOT EXISTS
                    (
                        SELECT
                            1/0
                        FROM #raw AS r
                        JOIN #tail AS t2
                          ON  t2.log_date = r.log_date
                          AND t2.process_info = r.process_info
                          AND REPLACE(t2.text, NCHAR(10), N'') = REPLACE(r.text, NCHAR(10), N'')
                        WHERE r.id = @first_read_id
                    )
                OPTION(RECOMPILE);
            END;
        END TRY
        BEGIN CATCH
            /*Nothing can be written in a doomed transaction, so give the caller the real error*/
            IF XACT_STATE() = -1
            BEGIN
                ;THROW;
            END;

            /*Insert any reads that throw an error here, and why they failed*/
            INSERT
                #errors
            (
                command,
                error_message
            )
            VALUES
            (
                @c,
                ERROR_MESSAGE()
            );
        END CATCH;

        FETCH NEXT
        FROM @reads
        INTO @l_log, @text, @from, @to;
    END;

    SET XACT_ABORT ON;

    /*
    Keep the lines that a search finds. The two lines of an error have the same
    log_date and process_info, and other sessions can write between them.
    */
    IF @debug = 1 BEGIN RAISERROR('Searching the log lines', 0, 1) WITH NOWAIT; END;

    WITH
        pairs AS
    (
        SELECT
            r.id,
            r.severity,
            next_id = LEAD(r.id) OVER (PARTITION BY r.log_date, r.process_info ORDER BY r.id),
            next_severity = LEAD(r.severity) OVER (PARTITION BY r.log_date, r.process_info ORDER BY r.id),
            prior_id = LAG(r.id) OVER (PARTITION BY r.log_date, r.process_info ORDER BY r.id),
            prior_severity = LAG(r.severity) OVER (PARTITION BY r.log_date, r.process_info ORDER BY r.id)
        FROM #raw AS r
    )
    INSERT
        #error_log
    (
        id,
        log_date,
        process_info,
        text,
        is_custom,
        is_canned,
        severity,
        pair_id
    )
    SELECT
        r.id,
        r.log_date,
        r.process_info,
        r.text,
        f.is_custom,
        f.is_canned,
        p.severity,
        pair_id =
            CASE
                WHEN p.severity IS NOT NULL AND p.next_severity IS NULL THEN p.next_id
                WHEN p.severity IS NULL AND p.prior_severity IS NOT NULL THEN p.prior_id
            END
    FROM #raw AS r
    JOIN pairs AS p
      ON p.id = r.id
    CROSS APPLY
    (
        SELECT
            is_custom =
                CASE
                    /*The read has already searched for it*/
                    WHEN @custom_message_only = 1
                    THEN 1
                    /*This collation finds what the filter of xp_readerrorlog finds*/
                    WHEN r.log_date >= @window_start
                    AND  CHARINDEX(@custom_message COLLATE Latin1_General_100_CI_AS_KS, r.text) > 0
                    THEN 1
                    ELSE 0
                END,
            is_canned =
                CASE
                    /*The text of a severe error comes back, whatever it says*/
                    WHEN p.severity IS NULL
                    AND  p.prior_severity >= 19
                    THEN 1
                    WHEN EXISTS
                         (
                             SELECT
                                 1/0
                             FROM #search AS s
                             WHERE CHARINDEX(s.upper_string, r.upper_text) > 0
                         )
                    THEN 1
                    ELSE 0
                END
    ) AS f
    WHERE f.is_custom = 1
    OR    f.is_canned = 1
    OPTION(RECOMPILE);

    /*
    @custom_message finds one line of an error, and the other one belongs to it
    */
    UPDATE
        el
    SET
        el.is_custom = 1
    FROM #error_log AS el
    JOIN #error_log AS p
      ON p.id = el.pair_id
    WHERE p.is_custom = 1
    AND   el.is_custom = 0
    OPTION(RECOMPILE);

    INSERT
        #error_log
    (
        id,
        log_date,
        process_info,
        text,
        is_custom,
        is_canned,
        severity,
        pair_id
    )
    SELECT
        r.id,
        r.log_date,
        r.process_info,
        r.text,
        is_custom = 1,
        is_canned = 0,
        r.severity,
        pair_id = el.id
    FROM #error_log AS el
    JOIN #raw AS r
      ON r.id = el.pair_id
    WHERE el.is_custom = 1
    AND   NOT EXISTS
    (
        SELECT
            1/0
        FROM #error_log AS e
        WHERE e.id = r.id
    )
    OPTION(RECOMPILE);

    /*
    get rid of some messages we don't care about.

    A row the caller's @custom_message search found stays, even when it matches
    a pattern below: searching for 'Login failed' must return the login failures,
    not nothing.
    */
    IF @debug = 1 BEGIN RAISERROR('Delete dumb messages', 0, 1) WITH NOWAIT; END;

    UPDATE
        el
    SET
        el.is_canned = 0
    FROM #error_log AS el
    WHERE
    (
        el.text LIKE N'DBCC TRACEON 3604%'
        OR    el.text LIKE N'DBCC TRACEOFF 3604%'
        OR    el.text LIKE N'This instance of SQL Server has been using a process ID of%'
        OR    el.text LIKE N'Could not connect because the maximum number of ''1'' dedicated administrator connections already exists%'
        OR    el.text LIKE N'Login failed%'
        OR    el.text LIKE N'Backup(%'
        OR    el.text LIKE N'[[]INFO]%'
        OR    el.text LIKE N'[[]DISK_SPACE_TO_RESERVE_PROPERTY]%'
        OR    el.text LIKE N'[[]CFabricCommonUtils::GetFabricPropertyInternalWithRef]%'
        OR    el.text LIKE N'CHECKDB for database % finished without errors%'
        /*Not with "found 10 errors" or "repaired 10 errors". A repair in emergency mode has a text before DBCC, and stays*/
        OR    el.text LIKE N'DBCC CHECK% found 0 errors and repaired 0 errors.%'
        /*Every new log file starts with these*/
        OR    el.text LIKE N'Attempting to cycle error log.%'
        OR    el.text LIKE N'The error log has been reinitialized.%'
        OR    el.text LIKE N'The service account is ''%''. This is an informational message; no user action is required.%'
        OR    el.text LIKE N'Logging SQL Server messages in file ''%'
        OR    el.text LIKE N'Parallel redo is shutdown for database%'
        /*SQL Server puts this sentence on some lines about real trouble too, so keep those*/
        OR
        (
                  el.text LIKE N'%This is an informational message only. No user action is required.%'
            AND   el.text NOT LIKE N'%SQL Server is terminating%'
            AND   el.text NOT LIKE N'%SQL Server shutdown due to%'
            AND   el.text NOT LIKE N'%is changing roles from%'
            AND   el.text NOT LIKE N'%Windows Server Failover Clustering service has become unavailable%'
            AND   el.text NOT LIKE N'%Windows Server Failover Clustering node is no longer online%'
            AND   el.text NOT LIKE N'%service was started using /forcequorum%'
            AND   el.text NOT LIKE N'%The local replica of availability group%is going offline%'
            AND   el.text NOT LIKE N'%failed to read the persisted configuration%'
            AND   el.text NOT LIKE N'%failed to validate the integrity of the availability group configuration%'
            AND   el.text NOT LIKE N'%The resource state is not consistent with the availability group state%'
            AND   el.text NOT LIKE N'%Availability Groups connection with%database terminated for%'
            AND   el.text NOT LIKE N'%has detected a missing log block%'
            AND   el.text NOT LIKE N'%checkpoint thread%encountered an unrecoverable error%'
            AND   el.text NOT LIKE N'%The connection has been lost with Microsoft Distributed Transaction Coordinator%'
            AND   el.text NOT LIKE N'%for inconsistencies failed due to exception%'
        )
        OR    el.text LIKE N'Using dynamic lock allocation.%This is an informational message only.  No user action is required.%'
        OR    el.text LIKE N'Using ''xpstar.dll''%'
        /*Bare lines of the 1222 deadlock output, found by the search for "stack". The last line of a log can end in a line break*/
        OR    LTRIM(RTRIM(REPLACE(REPLACE(REPLACE(el.text, NCHAR(9), N' '), NCHAR(13), N' '), NCHAR(10), N' '))) IN (N'executionStack', N'stackFrames')
        OR    el.text LIKE N'%Service Principal Name (SPN)%'
        OR    el.text LIKE N'Service Broker manager has started.%'
        OR    el.text LIKE N'Parallel redo is started for database%'
        OR    el.text LIKE N'Starting up database%'
        OR    el.text LIKE N'Buffer pool extension is already disabled%'
        OR    el.text LIKE N'Buffer Pool: Allocating % bytes for % hashPages.'
        OR    el.text LIKE N'The client was unable to reuse a session with%'
        OR    el.text LIKE N'SSPI%'
        /*Errors in terse mode*/
        OR    (el.severity IS NULL AND el.text LIKE N'Error: 18456,%')
        OR    (el.severity IS NULL AND el.text LIKE N'Error: [0-9]%, Severity: [0-9],%')
        OR    (el.severity IS NULL AND el.text LIKE N'Error: [0-9]%, Severity: 10,%')
        OR    el.text LIKE N'Login succeeded for user%'
        OR    el.text LIKE N'%query notification%'
        OR    el.text IN
              (
                  N'The Database Mirroring endpoint is in disabled or stopped state.',
                  N'The Service Broker endpoint is in disabled or stopped state.'
              )
    )
    OPTION(RECOMPILE);

    /*
    A snapshot backup writes that I/O is frozen, that it was resumed, and on SQL
    Server 2022 and later a third line. They go when I/O was resumed within 2
    seconds. Writes wait during a freeze, and a long one is often a sign of a bad
    snapshot setup, so one that took longer or has no resume stays, with its
    other lines. A resume without a freeze stays too: the freeze was before the
    window, so nothing says how long it took.

    The id is the order of the log. The time is not, when the clock is set back.
    */
    WITH
        snapshot_lines AS
    (
        SELECT
            el.id,
            el.log_date,
            l.line_type,
            database_name =
                CASE l.line_type
                    WHEN 'freeze'
                    THEN SUBSTRING
                         (
                             el.text,
                             LEN(N'I/O is frozen on database ?'),
                             CHARINDEX(N'. No user action is required. However, if I/O is not resumed', el.text) -
                             LEN(N'I/O is frozen on database ?')
                         )
                    WHEN 'resume'
                    THEN SUBSTRING
                         (
                             el.text,
                             LEN(N'I/O was resumed on database ?'),
                             CHARINDEX(N'. No user action is required.', el.text) -
                             LEN(N'I/O was resumed on database ?')
                         )
                    WHEN 'session'
                    THEN SUBSTRING
                         (
                             el.text,
                             LEN(N'Database ''?'),
                             CHARINDEX(N''' originally suspended for snapshot backup in session ', el.text) -
                             LEN(N'Database ''?')
                         )
                /*Both lines have the same spelling of the name, so names that differ in case are two databases*/
                END COLLATE Latin1_General_100_BIN2
        FROM #error_log AS el
        CROSS APPLY
        (
            SELECT
                line_type =
                    CASE
                        WHEN el.text LIKE N'I/O is frozen on database %. No user action is required. However, if I/O is not resumed%'
                        THEN 'freeze'
                        WHEN el.text LIKE N'I/O was resumed on database %. No user action is required.%'
                        THEN 'resume'
                        WHEN el.text LIKE N'Database ''%'' originally suspended for snapshot backup in session % successfully resumed in session %'
                        THEN 'session'
                    END
        ) AS l
        WHERE l.line_type IS NOT NULL
    ),
        snapshots AS
    (
        SELECT
            sl.id,
            sl.log_date,
            sl.line_type,
            sl.database_name,
            /*The last freeze of the database up to this line, 0 when there is none*/
            freeze_id =
                MAX(CASE WHEN sl.line_type = 'freeze' THEN sl.id ELSE 0 END) OVER
                (
                    PARTITION BY
                        sl.database_name
                    ORDER BY
                        sl.id
                    ROWS UNBOUNDED PRECEDING
                )
        FROM snapshot_lines AS sl
    ),
        snapshot_times AS
    (
        SELECT
            s.id,
            s.freeze_id,
            /*The two dates that no line can have keep NULLs out of the aggregates*/
            freeze_date =
                NULLIF
                (
                    MAX(CASE WHEN s.line_type = 'freeze' THEN s.log_date ELSE CONVERT(datetime, '17530101') END) OVER
                    (
                        PARTITION BY
                            s.database_name,
                            s.freeze_id
                    ),
                    CONVERT(datetime, '17530101')
                ),
            resume_date =
                NULLIF
                (
                    MIN(CASE WHEN s.line_type = 'resume' THEN s.log_date ELSE CONVERT(datetime, '99991231') END) OVER
                    (
                        PARTITION BY
                            s.database_name,
                            s.freeze_id
                    ),
                    CONVERT(datetime, '99991231')
                )
        FROM snapshots AS s
    )
    UPDATE
        el
    SET
        el.is_canned = 0
    FROM #error_log AS el
    JOIN snapshot_times AS st
      ON st.id = el.id
    /*Not DATEDIFF, which counts the seconds that start in between*/
    WHERE st.resume_date <= DATEADD(SECOND, 2, st.freeze_date)
    /*The clock was set back during the freeze, so its length is not known*/
    AND   st.resume_date >= st.freeze_date
    OPTION(RECOMPILE);

    /*
    The first line of an error says nothing on its own, so it goes when its text
    is not wanted. The built-in searches find every first line ("error").
    Severity 19 and up stays when the log holds no text for it.
    */
    DELETE
        el WITH(TABLOCKX)
    FROM #error_log AS el
    LEFT JOIN #error_log AS t
      ON t.id = el.pair_id
    WHERE el.is_custom = 0
    AND
    (
         el.is_canned = 0
      OR
         (
             el.severity IS NOT NULL
             AND ISNULL(t.is_canned, CASE WHEN el.severity >= 19 THEN 1 ELSE 0 END) = 0
         )
    )
    OPTION(RECOMPILE);

    /*
    Return the search results, without duplicates. The two lines of an error are
    one unit here: they are compared together, and they stay side by side.
    */
    SELECT
        table_name =
            '#error_log',
        el.log_date,
        el.process_info,
        el.text
    FROM
    (
        SELECT
            el.id,
            el.log_date,
            el.process_info,
            el.text,
            unit_id =
                CASE
                    WHEN p.id > el.id
                    THEN p.id
                    ELSE el.id
                END,
            n =
                ROW_NUMBER() OVER
                (
                    PARTITION BY
                        el.log_date,
                        el.process_info,
                        el.text,
                        p.text
                    ORDER BY
                        el.id
                )
        FROM #error_log AS el
        LEFT JOIN #error_log AS p
          ON p.id = el.pair_id
    ) AS el
    WHERE el.n = 1
    ORDER BY
        el.log_date DESC,
        el.unit_id DESC,
        el.id DESC
    OPTION(RECOMPILE);

    /*If we hit any errors, show which searches failed here*/
    IF EXISTS
    (
        SELECT
            1/0
        FROM #errors AS e
    )
    BEGIN
        SELECT
            table_name =
                '#errors',
            e.*
        FROM #errors AS e
        ORDER BY
            e.id
        OPTION(RECOMPILE);
    END;
END;
GO
