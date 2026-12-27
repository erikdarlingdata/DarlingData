<img src="https://erikdarling.com/wp-content/uploads/2025/08/darling-data-logo_RGB.jpg" width="300px" />

# sp_PressureDetector

Is your client/server relationship on the rocks? Are queries timing out, dragging along, or causing CPU fans to spin out of control?

All you need to do is hit F5 to get information about:
* Wait stats since startup
* Database file size, stall, and activity
* tempdb configuration details
* Memory consumers
* Low memory indicators
* Memory configuration and allocation
* Current query memory grants, along with other execution details
* CPU configuration and retained utilization details; SQL Server on Linux reports no idle time, so other process and total CPU are left empty there
* Thread count and current usage 
* Any current THREADPOOL waits (best observed with the DAC)
* Currently executing queries, along with other execution details
* Blocking chains with lead blockers (@troubleshoot_blocking = 1)
* Optional logging to permanent tables (@log_to_table = 1)

Permissions: VIEW SERVER STATE (on SQL Server 2022 and later, VIEW SERVER PERFORMANCE STATE is enough), and VIEW ANY DEFINITION for file names and database size.

In the blocking chains, `used_memory` is a number of 8 KB pages: the memory granted to a running request, or the session's memory when it has no active request (a sleeping session).

The two lists of running queries give up on a query text or plan that waits on a lock, for example when an open transaction altered the procedure that a request is running. The request is still listed or logged, with NULL there, and a message says how many. In a result window, an incomplete list can come before the full one. A request that runs an encrypted module is listed with no text.

`used_threads` counts the tasks of user sessions. Availability groups take workers from the same `max worker threads` pool, but no view tells those apart from other system workers, so on a server with availability groups `available_threads` can be too high.

In the `_CPUEvents` log table, `sample_time` is the server's local time and `sample_time_utc` is the same moment in UTC, which decides what was already logged. The column is added to an existing table on the next run. If that is not possible, a message says why.

## Install with sqlcmd

You can install the procedure with sqlcmd instead of opening the .sql file. The target database must already exist. Run this from this folder:

```
sqlcmd -S {sql-server} -i install-pressure-detector.sql -v TargetDB="{target-database}" -C
```

Add your own login options, such as -E for Windows authentication. The -C option trusts the server certificate.

## Parameters

|       parameter_name       | data_type |                                  description                                   |                     valid_inputs                     |   defaults   |
|----------------------------|-----------|--------------------------------------------------------------------------------|------------------------------------------------------|--------------|
| @what_to_check             | varchar   | areas to check for pressure                                                    | "all", "cpu", and "memory"                           | all          |
| @skip_queries              | bit       | if you want to skip looking at running queries                                 | 0 or 1                                               | 0            |
| @skip_plan_xml             | bit       | if you want to skip getting plan XML                                           | 0 or 1                                               | 0            |
| @minimum_disk_latency_ms   | smallint  | low bound for reporting disk latency                                           | a reasonable number of milliseconds for disk latency | 100          |
| @cpu_utilization_threshold | smallint  | low bound for reporting high cpu utilization                                    | a reasonable cpu utilization percentage               | 50           |
| @skip_waits                | bit       | skips waits when you do not need them on every run                             | 0 or 1                                               | 0            |
| @skip_perfmon              | bit       | skips perfmon counters when you do not need them on every run                  | 0 or 1                                               | 0            |
| @sample_seconds            | tinyint   | take a sample of your server's metrics                                         | a valid tinyint: 0-255                               | 0            |
| @log_to_table              | bit       | enable logging to permanent tables instead of returning results. Ignores @what_to_check, @sample_seconds and the @skip_* parameters, and logs all CPU utilization (treats @cpu_utilization_threshold as 0) | 0 or 1                                               | 0            |
| @log_database_name         | sysname   | database to store logging tables                                               | valid database name                                  | NULL (current database) |
| @log_schema_name           | sysname   | schema to store logging tables                                                 | valid schema name                                    | NULL (dbo)   |
| @log_table_name_prefix     | sysname   | prefix for all logging tables                                                  | any valid identifier, 112 characters or fewer        | 'PressureDetector' |
| @log_retention_days        | integer   | Number of days to keep logs, 0 = keep indefinitely                             | integer                                              | 30           |
| @troubleshoot_blocking       | bit       | show blocking chains instead of pressure analysis; @log_to_table, @sample_seconds and @what_to_check are ignored                | 0 or 1                                               | 0            |
| @help                      | bit       | how you got here                                                               | 0 or 1                                               | 0            |
| @debug                     | bit       | prints dynamic sql, displays parameter and variable values, and table contents | 0 or 1                                               | 0            |
| @version                   | varchar   | OUTPUT; for support                                                            | none                                                 | none; OUTPUT |
| @version_date              | datetime  | OUTPUT; for support                                                            | none                                                 | none; OUTPUT |

If a table with the name of a log table already exists and does not have the columns of one, the run stops with an error and changes nothing. Rename that table, or use another @log_table_name_prefix or @log_schema_name.

## Examples

```sql
-- Basic execution to check all pressure types
EXECUTE dbo.sp_PressureDetector;

-- Check only CPU pressure
EXECUTE dbo.sp_PressureDetector
    @what_to_check = 'cpu';

-- Check only memory pressure
EXECUTE dbo.sp_PressureDetector
    @what_to_check = 'memory';

-- Skip looking at executing queries
EXECUTE dbo.sp_PressureDetector
    @skip_queries = 1;

-- Take a 10-second sample of server metrics
EXECUTE dbo.sp_PressureDetector
    @sample_seconds = 10;

-- Log results to a table
EXECUTE dbo.sp_PressureDetector
    @log_to_table = 1,
    @log_database_name = 'DBA',
    @log_schema_name = 'dbo';

-- Show blocking chains with lead blockers instead of pressure analysis
EXECUTE dbo.sp_PressureDetector
    @troubleshoot_blocking = 1;
```

## Resources
* [Video walkthrough](https://www.erikdarling.com/sp_pressuredetector/)