<img src="https://erikdarling.com/wp-content/uploads/2025/08/darling-data-logo_RGB.jpg" width="300px" />

# sp_LogHunter

The SQL Server error log can have a lot of good information in it about what's going on, whether it's right or wrong.

The problem is that it's hard to know *what* to look for, and what else was going on once you filter it.

It's another notoriously bad Microsoft GUI, just like Query Store and Extended Events.

I created sp_LogHunter to search through your error logs for the important stuff, with some configurability for you, and return everything ordered by log entry time, newest first. When SQL Server writes an error on two lines (`Error: n, Severity: s, State: t.` and its text), the two lines stay together, with the text on top. If `@custom_message` finds one of them, you get both. The exception is `@custom_message_only = 1`, which returns only the lines with your text in them.

On Linux, a line with an emoji in it can end a read of the log early. sp_LogHunter then reads the log from the other end too. If the two reads do not meet, lines can be missing, and the `#errors` result says between which times. One case is not reported: the read from the other end finds no line at all.

It helps you give you a fuller, better picture of any bad stuff happening.

## Requirements

sp_LogHunter needs EXECUTE permission on `master.dbo.xp_readerrorlog`, or `rdsadmin.dbo.rds_read_error_log` if that procedure exists. It does not need sysadmin. To read archived error logs, the login needs `VIEW SERVER STATE`, or membership in the securityadmin fixed server role. On SQL Server 2022 and later, `VIEW ANY ERROR LOG` is enough. Without one of these, sp_LogHunter reads only the current error log and prints a message. It does not run on Azure SQL Database.

## Lines it leaves out

sp_LogHunter leaves out many lines that say nothing is wrong. `@custom_message` always finds them. Among them are:

* The lines of a snapshot backup (`I/O is frozen on database`, `I/O was resumed on database`, and `originally suspended for snapshot backup`), when I/O on that database was resumed within 2 seconds. If it took longer, or if the log has no resume, the lines stay. Writes wait during a freeze, and a long one is often a sign that the snapshots are not set up well. A resume without a freeze in the time you search stays too.
* The lines that start a new error log file. The version and the system manufacturer stay.
* `DBCC CHECKDB` and similar checks that `found 0 errors and repaired 0 errors`.
* `DBCC TRACEON` and `DBCC TRACEOFF` of trace flag 3604. Other trace flags stay.
* Error 18056, `The client was unable to reuse a session with SPID n`: a pooled connection that could not be reused. Its severity is 20, and other errors of severity 19 and higher come back unless their text is also known noise, such as a failed SSPI handshake.

## Deadlocks

If trace flag 1204 or 1222 writes deadlocks to the error log, sp_LogHunter returns the lines that show that a deadlock happened, and not most of its details. Search for those with `@custom_message`.

## Parameters

|    parameter_name    | data_type |                  description                   |                                 valid_inputs                                 |   defaults   |
|----------------------|-----------|------------------------------------------------|------------------------------------------------------------------------------|--------------|
| @days_back           | integer   | how many days back you want to search the logs. Not used when @start_date or @end_date is given | an integer. It is converted to a negative number automatically. 0 is treated as -1 | -7           |
| @start_date          | datetime  | if you want to search a specific time frame    | a datetime value. Must not be later than @end_date                           | NULL         |
| @end_date            | datetime  | if you want to search a specific time frame    | a datetime value. Must not be earlier than @start_date                       | NULL         |
| @custom_message      | nvarchar  | if you want to search for a custom string. The built-in noise filter never removes the lines it finds | something specific you want to search for. no wildcards or substitutions.      | NULL         |
| @custom_message_only | bit       | only search for the custom string              | NULL, 0, 1. NULL is treated as 0. 1 requires a non-empty @custom_message     | 0            |
| @first_log_only      | bit       | only search through the first error log        | NULL, 0, 1                                                                   | 0            |
| @language_id         | integer   | does not translate the search strings, which are English literals. Use @custom_message on non-English servers | SELECT DISTINCT m.language_id FROM sys.messages AS m ORDER BY m.language_id. Any value other than 1033 only triggers a warning | 1033         |
| @help                | bit       | how you got here                               | NULL, 0, 1                                                                   | 0            |
| @debug               | bit       | dumps raw temp table contents                  | NULL, 0, 1                                                                   | 0            |
| @version             | varchar   | OUTPUT; for support                            | OUTPUT; for support                                                          | none; OUTPUT |
| @version_date        | datetime  | OUTPUT; for support                            | OUTPUT; for support                                                          | none; OUTPUT |

## Examples

```sql
-- Basic execution to search the last 7 days of error logs
EXECUTE dbo.sp_LogHunter;

-- Search logs for the last 30 days
EXECUTE dbo.sp_LogHunter
    @days_back = -30;

-- Search a specific time period
EXECUTE dbo.sp_LogHunter
    @start_date = '2025-01-01 00:00:00',
    @end_date = '2025-01-02 00:00:00';

-- Search for a specific custom message
EXECUTE dbo.sp_LogHunter
    @custom_message = 'login failed';

-- Only search for the custom message, ignore other errors
EXECUTE dbo.sp_LogHunter
    @custom_message = 'login failed',
    @custom_message_only = 1;

-- Only search the current error log
EXECUTE dbo.sp_LogHunter
    @first_log_only = 1;
```

## Resources
* [YouTube introduction](https://youtu.be/L_yJ6zPjHfs)