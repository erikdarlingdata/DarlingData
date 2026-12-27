<img src="https://erikdarling.com/wp-content/uploads/2025/08/darling-data-logo_RGB.jpg" width="300px" />

# sp_HealthParser

The system health extended event has been around for a while, hiding in the shadows, and collecting all sorts of crazy information about your SQL Server.

The problem is, hardly anyone ever looks at it, and when they do, they realize how awful the Extended Events GUI is. Or that if they want to dig deeper into anything, they're going to have to parse XML. 

This stored procedure takes all that pain away.

Note that it focuses on performance data, and does not output security details or most other non-performance related data. The one exception is severe errors (severity 16 and up, or 19 and up when @warnings_only = 1). Errors 17830 and 18056 are always left out.

Does not run on Azure SQL Database.

## Results

Typical result set will show you:
* Queries with significant waits
* Waits by count
* Waits by duration
* Potential I/O issues
* CPU task details (including pending task counts and the entry points of pending tasks)
* Memory conditions
* Memory broker notifications
* Memory node out-of-memory events
* Overall system health
* Scheduler monitor health
* Scheduler problems (deadlocked, non-yielding and stalled schedulers), only when there are any. They are not logged to a table with `@log_to_table = 1`
* Severe errors
* A limited version of the blocked process report
* XML deadlock report
* Query plans for queries involved in blocking and deadlocks (when available)

A blocked process report that shows no blocking is left out: the spid waits on itself, or no blocker is named and the wait is not for a lock.

A plan that another session's schema change has locked (an open `ALTER TABLE`, an offline index rebuild) is left empty after a short wait. The row stays, and a message counts those plans. A locked procedure shows its database and object ids in place of its name.

With `@database_name`, a blocking pair or a deadlock is shown whole when any of its sessions is in that database.

The blocking results name the batch times `last_batch_started` and `last_batch_completed`. The blocking logging table stores the same batch times (not transaction times) in `last_transaction_started` and `last_transaction_completed`, and does not have `blocking_spid`.

In the plan results, `query_text` is the input buffer for the outermost statement of a process. A statement inside a procedure or trigger that it called shows its own text. That text is empty when the module is encrypted.

The plan results name the database of an ad hoc or prepared plan in `plan_database_name`: a plan from another database than the process can be the plan of the same text there.

Waits by count and waits by duration show SQL Server's non-preemptive top waits only, and leave out its preemptive list. Waits by duration keeps only waits with an average of at least `@wait_duration_ms`. A wait with a large total and a short average shows in waits by count.

Queries with significant waits also shows waits with no query text when they are lock waits of a session other than session 0 (a background session, for example), or waits for a worker.

Potential I/O issues leaves out a snapshot that is CLEAN, with no long I/Os in its interval and no latch timeouts, unless its longest pending request took at least 100 ms.

In memory conditions, the columns with `page` in their name that do not end in `_gb` (`locked_pages_allocated`, `large_pages_allocated`, `pages_allocated`, `pages_reserved`, `pages_free`, `pages_in_use` and `page_alloc_potential`) are in KB, not in pages, in the results and in the log table.

When the window starts before the oldest `system_health` file that is left, a message gives the start time of that file. It does not appear when the session has fewer files than its `max_rollover_files`, because then no file was deleted yet. SQL Server 2016 can't count the files, so there it always appears.

With `@use_ring_buffer = 1`, and always on Azure SQL Managed Instance, a message gives the time of the oldest event in the ring buffer when the window starts before it.

## Parameters

|        parameter_name        |   data_type    |                             description                             |                             valid_inputs                              |    defaults     |
|------------------------------|----------------|---------------------------------------------------------------------|-----------------------------------------------------------------------|-----------------|
| @what_to_check               | varchar        | areas of system health to check                                     | all, waits, disk, cpu, memory, system, locking (also accepts wait, blocking, blocks, deadlock, deadlocks, lock, locks) | all             |
| @start_date                  | datetimeoffset | earliest date to show data for. A value without an offset (or with +00:00) is server local time, like the output. It is converted to UTC internally | a reasonable date                                                     | seven days before @end_date or now, whichever is earlier; a start after the end is an error |
| @end_date                    | datetimeoffset | latest date to show data for. A value without an offset (or with +00:00) is server local time, like the output. It is converted to UTC internally | a reasonable date                                                     | current date    |
| @warnings_only               | bit            | only show rows where a warning or error was reported (the blocked process report is not filtered). Memory broker rows count as a warning only when the notification is SHRINK. | NULL, 0, 1                                                            | 0               |
| @database_name               | sysname        | database name to show blocking events, deadlocks and their plans for| the name of a database                                                | NULL            |
| @wait_duration_ms            | bigint         | minimum wait duration. Also the minimum average for waits by duration, so waits with a large total and a short average show only in waits by count | the minimum duration of a wait for queries with interesting waits, and the minimum average wait for waits by duration | 500             |
| @wait_round_interval_minutes | bigint         | interval to round minutes to for wait stats                         | interval to round minutes to for top wait stats by count and duration | 60              |
| @skip_locks                  | bit            | skip the blocking and deadlocking section                           | 0 or 1                                                                | 0               |
| @skip_waits                  | bit            | skip the wait stats section                                         | 0 or 1                                                                | 0               |
| @pending_task_threshold      | integer        | minimum number of pending tasks to display. Snapshots with a deadlocked schedulers or unresolvable deadlock flag are always shown | a valid integer                                                       | 10              |
| @use_ring_buffer             | bit            | use ring_buffer target instead of file target for faster collection | 0 or 1                                                                | 0               |
| @log_to_table                | bit            | enable logging to permanent tables instead of returning results. Each logging table keeps the UTC time of every event in event_time_utc. Each run logs only the events newer than the newest one stored there, so a daylight saving change does not lose or repeat events. Tables made by older versions get the column on the next run. The two waits tables get a time bucket (@wait_round_interval_minutes) only when it is complete: it ended by @end_date and at least 2 minutes ago. The newest, still open bucket is logged by the next run, also when that run has its @start_date at the end of the bucket. For that, a run with existing tables starts the waits at the bucket that holds the time 2 minutes before @start_date. Their start date is rounded down to the bucket size, so the first bucket is logged too, with the events from the start date on | 0 or 1                                                                | 0               |
| @log_database_name           | sysname        | database to store logging tables                                    | valid database name                                                   | NULL (current database) |
| @log_schema_name             | sysname        | schema to store logging tables                                      | valid schema name                                                     | NULL (dbo)      |
| @log_table_name_prefix       | sysname        | prefix for all logging tables                                       | valid identifier, 111 characters or fewer                             | 'HealthParser'  |
| @log_retention_days          | integer        | Number of days to keep logs, 0 = keep indefinitely. A run against an empty log table does not start further back than this | integer                                                               | 30              |
| @debug                       | bit            | prints dynamic sql, selects from temp tables                        | 0 or 1                                                                | 0               |
| @help                        | bit            | how you got here                                                    | 0 or 1                                                                | 0               |
| @version                     | varchar        | OUTPUT; for support                                                 | none                                                                  | none; OUTPUT    |
| @version_date                | datetime       | OUTPUT; for support                                                 | none                                                                  | none; OUTPUT    |

If a table with the name of a log table already exists and does not have the columns of one, the run stops with an error and changes nothing. Rename that table, or use another @log_table_name_prefix or @log_schema_name. An empty scheduler issues table from an old version is made again. One with rows stays, and the run stops the same way.

In the memory broker log table, `new_target`, `overall` and the `currently_` and `previously_` columns are raw counts of 8 KB pages.

## Examples

```sql
-- Basic execution for all health checks
EXECUTE dbo.sp_HealthParser;

-- Check only memory-related issues
EXECUTE dbo.sp_HealthParser 
    @what_to_check = 'memory';

-- Look at health issues for a specific time period
EXECUTE dbo.sp_HealthParser
    @start_date = '2025-01-01 00:00:00',
    @end_date = '2025-01-02 00:00:00';

-- Show only health events with warnings
EXECUTE dbo.sp_HealthParser
    @warnings_only = 1;

-- Focus on blocking issues for a specific database
EXECUTE dbo.sp_HealthParser
    @what_to_check = 'locking',
    @database_name = 'YourDatabaseName';

-- Log results to table instead of returning result sets
EXECUTE dbo.sp_HealthParser
    @log_to_table = 1,
    @log_database_name = 'DBA',
    @log_schema_name = 'dbo',
    @log_table_name_prefix = 'HealthParser';
```

## Resources
* [YouTube introduction](https://youtu.be/1kH-aJcCVxs)