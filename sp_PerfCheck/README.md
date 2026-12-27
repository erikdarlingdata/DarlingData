# sp_PerfCheck: SQL Server Performance Health Check

`sp_PerfCheck` is a comprehensive SQL Server performance diagnostic tool that quickly identifies configuration issues, capacity problems, and performance bottlenecks at both server and database levels.

## Features

- Fast, lightweight server-level health check
- Database-specific checks for all accessible user databases
- Identifies misconfigurations impacting performance
- Detects resource pressure signals (CPU, memory, I/O)
- Analyzes wait statistics to identify bottlenecks
- Finds suboptimal database settings
- Works with SQL Server 2016+, Azure SQL DB, Azure SQL Managed Instance, and AWS RDS

## Requirements

- SQL Server 2016 SP2 or newer
- VIEW SERVER STATE permissions for full functionality. On SQL Server 2022 and later, VIEW SERVER PERFORMANCE STATE and VIEW SERVER SECURITY STATE together are enough too. A login without it still gets both result sets, with "Information unavailable" rows for what it cannot read and one row (check 9992) that names the server checks that did not run
- VIEW ANY DEFINITION to see the names, locations and sizes of database files
- Database access permissions for database-level checks

## Parameters

| Parameter | Data Type | Default | Description |
|-----------|-----------|---------|-------------|
| @database_name | sysname | NULL | Specific database to check; NULL checks all accessible user databases. Database snapshots are checked only when named here. On Azure SQL Database only the database of the connection can be checked, and any other name is an error |
| @slow_read_ms | decimal(10, 2) | 20.0 | Flag data-file reads slower than this many ms (High at 5x this value) |
| @slow_write_ms | decimal(10, 2) | 20.0 | Flag data-file writes slower than this many ms (High at 5x this value) |
| @significant_wait_threshold_pct | decimal(38, 2) | 10.0 | Minimum percent of uptime for a wait to be reported |
| @wait_high_pct | decimal(38, 2) | 50.0 | A resource wait at or above this percent of uptime is High priority |
| @wait_medium_pct | decimal(38, 2) | 20.0 | A resource wait at or above this percent of uptime is Medium priority |
| @memory_grant_warning | integer | 100 | Forced memory grants at or above this cumulative count are Medium |
| @memory_grant_critical | integer | 10000 | Forced memory grants at or above this cumulative count are High |
| @memory_grant_timeout_warning | decimal(38, 2) | 10.0 | Memory grant timeouts above this cumulative count are Medium |
| @memory_grant_timeout_critical | decimal(38, 2) | 100.0 | Memory grant timeouts above this cumulative count are High |
| @help | bit | 0 | Displays help information |
| @debug | bit | 0 | Print diagnostic messages and intermediate query results |
| @version | varchar(30) | NULL OUTPUT | Returns version number |
| @version_date | datetime | NULL OUTPUT | Returns version date |

The wait percentages are measured against server uptime and are deliberately wide
(`decimal(38, 2)`): cumulative wait time across all schedulers routinely exceeds
100% of wall-clock uptime on a many-core server. When the wait statistics were
cleared after the server started, the percentages are measured against the time
since then, and the server information has a `Wait Statistics Cleared` row that says
about how long ago that was.

Any of the threshold parameters left NULL or set to a negative number falls back
to its default, so you can override only the ones you care about.

## Usage

```sql
/* Basic check on all databases */
EXECUTE dbo.sp_PerfCheck;

/* Check a specific database only */
EXECUTE dbo.sp_PerfCheck
    @database_name = 'YourDatabaseName';

/* Loosen the storage thresholds for a busy, latency-tolerant system */
EXECUTE dbo.sp_PerfCheck
    @slow_read_ms = 50.0,
    @slow_write_ms = 50.0;

/* Run with debug information */
EXECUTE dbo.sp_PerfCheck
    @debug = 1;
```

## Priority System

All findings are assigned a priority level indicating severity and urgency:

| Priority | Label | Meaning |
|----------|-------|---------|
| 10 | **Critical** | Server instability: crashes, offline resources, pending configuration changes |
| 20 | **High** | Active performance degradation: severe I/O latency, memory pressure, high deadlock rates |
| 30 | **Medium** | Moderate impact or risky configuration that will likely cause problems |
| 40 | **Low** | Best practice recommendations that improve reliability |
| 50 | **Informational** | Awareness items and non-default settings that may be intentional |

Results include a `priority_label` column for readability and are sorted by priority (lowest number first).

## Performance Checks

### Server Configuration

| Check | Finding | Priority | Description |
|-------|---------|----------|-------------|
| 1001 | Min Server Memory Too Close To Max | Low (40) | Min server memory >= 90% of max server memory |
| 1002 | Max Server Memory Too Close To Physical Memory | High (20) | Max server memory >= 95% of physical memory, starving the OS |
| 1003 | MAXDOP Not Configured | Low (40) | Default MAXDOP (0) on a server with more than 8 logical processors |
| 1004 | Cost Threshold for Parallelism Too Low | High (20) / Low (40) | Fires below 50; High when still at or under the default of 5. Not raised when MAXDOP is 1 |
| 1005 | Priority Boost Enabled | High (20) | Dangerous setting affecting Windows scheduling |
| 1006 | Lightweight Pooling Enabled | Low (40) | Fiber mode rarely beneficial |
| 1007 | Configuration Pending Reconfigure | Critical (10) | Server not running its intended configuration; says whether a reconfigure or a restart is needed |
| 1008 | Affinity Mask Configured | Informational (50) | Manual CPU binding |
| 1009 | Affinity I/O Mask Configured | Informational (50) | Manual I/O CPU binding |
| 1010 | Affinity64 Mask Configured | Informational (50) | CPU binding for processors 33-64 |
| 1011 | Affinity64 I/O Mask Configured | Informational (50) | I/O binding for processors 33-64 |
| 1012 | Notable Global Trace Flag | High (20) / Medium (30) / Low (40) | Interprets notable global trace flags; see below |

Check 1012 reports on global trace flags 1211, 1224, 3608, 3609, 834, 4199, 8048,
1117, 1118, and 2371, with an explanation of what each one does and whether it is
still needed on modern versions. Flags 1211, 3608, and 3609 are High; 1224 and 834
are Medium; the rest are Low. The complete list of enabled global trace flags is
reported in the server information result set, so benign flags are visible
without being raised as findings. Azure SQL Database, Azure SQL Managed Instance
and AWS RDS have no trace flag row and no check 1012.

### TempDB Configuration

| Check | Finding | Priority | Description |
|-------|---------|----------|-------------|
| 2001 | Single TempDB Data File | Medium (30) | Single file causes allocation contention. Not raised with one logical processor |
| 2002 | Odd Number of TempDB Files | Informational (50) | File count not optimal for CPU count. Not raised for a single file |
| 2003 | More TempDB Files Than CPUs | Informational (50) | More data files than logical processors |
| 2004 | Uneven TempDB Data File Sizes | Low (40) | Data files vary in size by more than 10% |
| 2005 | Mixed TempDB Autogrowth Settings | Low (40) | Data files do not all grow the same way: percent and fixed growth, different sizes, or growth off for some files |
| 2006 | Percentage Auto-Growth Setting in TempDB | Low (40) | Percentage-based growth in TempDB data or log files |
| 2010 | Possible TempDB Allocation Contention | Medium (30) | Cumulative PAGELATCH waits are 1% or more of uptime (or of the time since the wait statistics were cleared), with fewer than 8 data files and no more files than logical processors. The wait stats are server-wide, so the waits can be in any database |

### Storage Performance

| Check | Finding | Priority | Description |
|-------|---------|----------|-------------|
| 3001 | Slow Read Latency | High (20) / Medium (30) | Medium above @slow_read_ms (20 ms default), High above 5x that (100 ms default) |
| 3002 | Slow Write Latency | High (20) / Medium (30) | Medium above @slow_write_ms (20 ms default), High above 5x that (100 ms default) |
| 3003 | Multiple Slow Files on Storage Location | High (20) / Medium (30) | More than one slow file sharing a drive or mounted volume (on Linux, a directory). High when the average latency of all files there is above the lower of @slow_read_ms and @slow_write_ms |

Checks 3001, 3002 and 3003 only count files as slow with more than 1,000 reads or writes.
A barely-used file cannot trip them on a handful of slow samples. Check 3003
reports the total stall over the total I/O for all files of the storage location.

Without `VIEW ANY DEFINITION`, SQL Server hides the names and locations of database
files. Checks 3001 and 3002 then name a file by its id, check 3003 leaves it out, the
total database size is unknown, and an Informational row (9996) says so.

### Server Health

| Check | Finding | Priority | Description |
|-------|---------|----------|-------------|
| 4001 | Offline CPU Schedulers | Critical (10) | CPUs offline, reducing processing power |
| 4101 | Memory-Starved Queries: Forced Grants | High (20) / Medium (30) / Low (40) | Graduated on @memory_grant_critical (10000) and @memory_grant_warning (100), from the total of all resource semaphores |
| 4102 | Memory Dumps Detected In Last 90 Days | Critical (10) / Medium (30) | Server crashing in the last 90 days. Medium when SQL Server gives no date for the dumps (seen on Linux), because they may be old |
| 4103 | Memory-Starved Queries: Grant Timeouts | High (20) / Medium (30) / Low (40) | Graduated on @memory_grant_timeout_critical (100.0) and @memory_grant_timeout_warning (10.0), from the total of all resource semaphores |
| 4104 | Large Security Token Cache | High (20) / Medium (30) / Low (40) | Over 5 GB = High, over 2 GB = Medium, fires at 1 GB. The size is the total of all memory nodes |
| 4105 | Lock Pages in Memory Not Enabled | Low (40) | Best practice for Windows servers with 32 GB or more of RAM (fires from 31.5 GB, because Windows often reports a little less than is installed) |
| 4106 | Instant File Initialization Disabled | Low (40) | Best practice for file creation and growth operations |

Checks 4105 and 4106 are on-premises only. Azure SQL Managed Instance and AWS RDS
do not expose the underlying Windows user rights, so flagging them there would be
unactionable. Check 4105 is also skipped on Linux. Where SQL Server does not list
its engine service (Linux before SQL Server 2025), the Instant File Initialization
row says "Not reported by this platform" and check 4106 cannot fire.

### Trace Events

| Check | Finding | Priority | Description |
|-------|---------|----------|-------------|
| 5000 | Inadequate permissions | Informational (50) | The current login does not have `ALTER TRACE`, so trace checks are skipped |
| 5001 | Slow Data File / Log File Auto Grow | Medium (30) / Low (40) | Log grows = Medium, data grows = Low |
| 5002 | Data File / Log File Auto Shrink | Low (40) | Harmful config actually executing |
| 5003 | Potentially Disruptive DBCC Commands | Medium (30) / Informational (50) | FREEPROCCACHE (whole cache or a pool), FREESYSTEMCACHE, DROPCLEANBUFFERS and WRITEPAGE = Medium. FREEPROCCACHE for a single plan handle and other commands = Informational |
| 5004 | Default Trace Not Readable | Informational (50) | Default trace is registered but its file cannot be read |
| 5004 | Default Trace Disabled | Informational (50) | The default trace is turned off, so checks 5001 through 5003 did not run |
| 5103 | High Number of Deadlocks | High (20) / Medium (30) | More than 50/day = High, more than 9/day = Medium. Needs more than 9 deadlocks in total since startup |

Checks 5001 through 5003 read the default trace and look back at most 7 days.
SQL Server keeps only a few trace files, so on a busy server they can cover much
less. The `Default Trace Covers` row in the server information says how far back
they go, for example `Last 16.5 hours`. When that is less than 7 days, the
`Slow Data File Autogrows` and `Slow Log File Autogrows` rows name that time instead
of 7 days. No row from these checks only means that nothing happened in that time.
Check 5004 tells a server that has nothing to report from a server where these
checks did not run. It appears when the default trace cannot be read, or when the
default trace is turned off. On Linux, the read can
fail while SQL Server writes to the file. The procedure tries six times, which can add
about 10 seconds, and then check 5004 says to run it again.

Check 5003 names a database when all commands in the row ran in that database, and
otherwise says how many databases they ran in. SQL Server 2016, 2017, and 2019 do not
record the database of a DBCC command. There the row has no database name, and it
appears with `@database_name` too, whichever database the commands ran in.

### Resource Performance

| Check | Finding | Priority | Description |
|-------|---------|----------|-------------|
| 6001 | Per-category wait findings | High (20) / Medium (30) / Low (40) | Top 10 waits by percent of uptime, from a fixed list of wait types; see below |
| 6002 | High Stolen Memory Percentage | High (20) / Medium (30) / Low (40) | Stolen memory as a share of the memory that SQL Server can use (the larger of target and total server memory). Over 30% = High, over 15% = Medium |
| 6003 | Top Memory Consumer | Informational (50) | When 6002 fires: top 5 non-buffer-pool memory clerks using 1 GB or more |
| 6101 | High Signal Wait Ratio | High (20) / Medium (30) / Low (40) | CPU scheduler contention; 50% = High, 30% = Medium, fires at 25%. Needs signal waits of at least 1% of uptime (or of the time since the wait statistics were cleared) |
| 6102 | High SOS_SCHEDULER_YIELD Waits | High (20) / Medium (30) | CPU pressure from frequent yields; 50% (or `@wait_high_pct`, when that is lower) = High, fires at 25% |

Check 6001 looks only at a fixed list of wait types, picked because they mean
something for performance. A wait type that is not on the list, such as `LATCH_EX`,
is never reported, however large it is. The list is in `sp_PerfCheck.sql`:
search for "Insert important waits", and look at the `WHERE` clause of that query.

When check 6102 reports `SOS_SCHEDULER_YIELD`, check 6001 leaves that wait out.

Check 6001 does not emit a generic "high wait" finding. It names each finding by
what the wait means for the server: `Storage-Related Waits`, `Memory-Related Waits`,
`Lock / Blocking Waits`, `Page Latch Waits`, `Transaction Log Waits`,
`CPU / Scheduling Waits`, `Parallelism Waits`, `Query Execution Waits`,
`Network / Client Waits`, `Availability Group Waits`, `Azure SQL Throttling Waits`,
`Index Maintenance Waits`, `Statistics Update Waits`, or `Other Significant Waits`.
The specific wait type and its plain-English meaning go in `object_name`.

Server-wide wait stats do not say which database `Page Latch Waits` are in. They
can be allocation pages in tempdb, or hot pages in a user database such as inserts
at the end of an index. The resource of a current wait shows which one: it starts
with `2:` for tempdb.

Severity is calibrated by category rather than applied flat. Resource-pressure
waits (locking, memory, storage, page latch, transaction log, CPU) reach High at
`@wait_high_pct` of uptime, and Medium at `@wait_medium_pct`. Long waits need less:

| Average wait | Total wait time | Priority |
|--------------|-----------------|----------|
| 1 second or more | At least 60 seconds and 1% of uptime | High |
| 250 ms or more | At least 60 seconds and 1% of uptime | Medium |
| Over 1 second | At least 60 seconds, under 1% of uptime | Low |

After the wait statistics are cleared, the 1% is of the time since then. 1% is about
14 minutes of waiting a day. Without it, one long wait makes a server that has been
up for months look like it has a blocking problem.

Parallelism waits are usually a cost threshold or MAXDOP symptom, so they need
100% of uptime just to reach Medium. Everything else stays Low.

### Database Configuration

On Amazon RDS, a run on all databases leaves out `rdsadmin`, as it does the system
databases: only Amazon can change its settings.

| Check | Finding | Priority | Description |
|-------|---------|----------|-------------|
| 7001 | Auto-Shrink Enabled | Medium (30) | Actively harmful config |
| 7002 | Auto-Close Enabled | Low (40) | Causes connection delays |
| 7003 | Restricted Access Mode | High (20) | Database is not in MULTI_USER mode, so apps cannot connect |
| 7004 | Auto Create / Update Statistics Disabled | Medium (30) | Causes missing or stale statistics |
| 7006 | Query Store Not Enabled | Informational (50) | Missed opportunity. Not reported for a read-only database |
| 7008 | Delayed Durability | Medium (30) | Data loss risk on crash |
| 7009 | Accelerated Database Recovery Not Enabled With Snapshot Isolation | Low (40) | Recommendation for SI/RCSI databases; SQL Server 2019+ only. Not reported for system or read-only databases |
| 7010 | Ledger Feature Enabled | Informational (50) | Awareness of overhead |
| 7011 | Query Store State Mismatch | Medium (30) | Query Store is not in the state it was asked to be in, with each reason. Not reported when the only reason is that the database is read-only |
| 7012 | Query Store Suboptimal Configuration | Low (40) | Tuning recommendation, with one sentence for each problem. A stale query threshold of 0 days (time-based cleanup off) or 0 max plans per query (no limit) is not reported |
| 7020 | Non-Default Database Scoped Configuration | Informational (50) | Awareness. Includes a setting changed only for secondaries. See below for the settings it leaves out |

Check 7020 does not look at these settings: `IDENTITY_CACHE`, `ELEVATE_ONLINE`,
`ELEVATE_RESUMABLE`, `XTP_PROCEDURE_EXECUTION_STATISTICS`,
`XTP_QUERY_EXECUTION_STATISTICS`, `GLOBAL_TEMPORARY_TABLE_AUTO_DROP`,
`LIGHTWEIGHT_QUERY_PROFILING`, `VERBOSE_TRUNCATION_WARNINGS`,
`PAUSED_RESUMABLE_INDEX_ABORT_DURATION_MINUTES`,
`ASYNC_STATS_UPDATE_WAIT_AT_LOW_PRIORITY`, `LEDGER_DIGEST_STORAGE_ENDPOINT`,
`READABLE_SECONDARY_TEMPORARY_STATS_AUTO_CREATE`,
`READABLE_SECONDARY_TEMPORARY_STATS_AUTO_UPDATE`, `CE_FEEDBACK_FOR_EXPRESSIONS`,
and `PREVIEW_FEATURES`.

### Database File Settings

| Check | Finding | Priority | Description |
|-------|---------|----------|-------------|
| 7101 | Percentage Auto-Growth Setting on Data File | Low (40) | Reports growth percent and current file size |
| 7102 | Percentage Auto-Growth Setting on Log File | Medium (30) | Reports growth percent and current file size |
| 7103 | Non-Optimal Log File Growth Increment | Low (40) | Log file auto-growth is off, or the growth increment is over 64 MB. SQL Server 2022+, Azure SQL DB, or Azure MI |
| 7104 | Extremely Large Auto-Growth Setting | Low (40) | Fixed growth over 10 GB |

## Results Organization

Results are organized by check_id ranges:

- **1000-series**: Server configuration settings and global trace flags
- **2000-series**: TempDB configuration and contention
- **3000-series**: Storage performance (file-level I/O)
- **4000-series**: Server health (memory, CPU, stability)
- **5000-series**: Default trace events (auto-growth, auto-shrink, DBCC) and deadlocks
- **6000-series**: Resource performance (waits, CPU scheduling, memory)
- **7000-series**: Database configuration, with 7100-series covering database file settings

Findings in the `Errors` category are not health checks. They record that a
collection step could not run (missing permissions, an unreadable DMV) so that a
skipped check is never mistaken for a clean result.

One covers the server:

- **9992, Server Checks Skipped**: the login does not have the permissions for them. The
  details name the checks that did not run, and the GRANT that makes them run.

Two of them cover databases:

- **9994, Database Not Checked**: a user database was left out. Either it is not
  ONLINE (offline, restoring, and so on), the login is not able to open it, or an
  ALTER DATABASE or DROP DATABASE is waiting for exclusive use of it. The details give the reason.
  A row with no database name means that the login does not have VIEW ANY DATABASE,
  so some databases may be missing from the results. A database that could not be
  opened, or that was skipped for an ALTER DATABASE, still gets checks 7001 to 7004.
  A database that is restoring on purpose
  gets no row: a log shipping secondary, a database mirroring partner, or an
  availability group database. A database stuck in RESTORING that is none of those
  still gets the row. A caller who cannot read msdb's log shipping table still sees
  log shipping secondaries.
  To see a waiting ALTER DATABASE, the login needs VIEW SERVER STATE, or VIEW SERVER
  PERFORMANCE STATE on SQL Server 2022 and later. Without it, the run can wait until
  that command is done.
- **9993, Database Check Failed**: one per-database check raised an error for that
  database. The details give the error. The rest of that database's checks still run.

Results are returned in two result sets:

1. **Server Information**: General server metrics and configuration details
2. **Performance Check Results**: Specific findings sorted by priority, with a `priority_label` column for readability

## Documentation

Full documentation: [erikdarling.com/sp_perfcheck](https://erikdarling.com/sp_perfcheck/)

## Credits

sp_PerfCheck is developed and maintained by Erik Darling of Darling Data, LLC.

For more information, visit: [erikdarling.com](https://erikdarling.com)
