<img src="https://erikdarling.com/wp-content/uploads/2025/08/darling-data-logo_RGB.jpg" width="300px" />

# sp_QuickieCache

The plan cache companion to sp_QuickieStore.

While QuickieStore digs into Query Store data, QuickieCache uses the same Pareto (80/20) analysis approach against the plan cache DMVs to find the vital few queries consuming disproportionate resources.

## How It Works

1. **Collects** data from all four plan cache stat DMVs (`dm_exec_query_stats`, `dm_exec_procedure_stats`, `dm_exec_function_stats`, `dm_exec_trigger_stats`)
2. **Selects candidates** by taking the top N queries per metric dimension (CPU, duration, reads, writes, memory grants, spills, executions) and deduplicating
3. **Scores** each candidate with `PERCENT_RANK` across all 7 dimensions, only counting dimensions where the query consumes >= 0.1% of the total
4. **Surfaces** queries with an `impact_score` at or above the threshold, along with diagnostic signals

The `impact_score` is the average of the percentile ranks of the dimensions that count. A row with 20% or more of the CPU, or of the physical reads when there are 10,000 pages of them or more, is listed even when its score is under @impact_threshold, and its diagnostics start with "Listed for its share (under @impact_threshold)".

## Result Sets

1. **Workload profile summary**: concentration analysis (Concentrated / Moderate / Flat / Unclear) with recommendations
2. **High-impact queries**: Pareto-scored queries with resource shares and diagnostics
3. **Plan cache health findings**: plan age distribution, single-use plan bloat per database, duplicate plan detection per database, USERSTORE_TOKENPERM memory pressure

The profile is decided on CPU, duration, physical reads, logical writes, and memory grants: 50% or more captured in one of them is Concentrated, 25% or more is Moderate, and both name those measures. Reads and writes count from 10,000 pages, grants from 100 MB. When the profile would be Flat and 25% or more of the CPU is in queries that ran fewer times than @minimum_execution_count, it is Unclear. At 25% or more, every recommendation says so.

When no query matches the filters, only the health findings return.

When a row has more than one plan, its text, plan, and object name are those of the plan with the most CPU.

A database is reported for duplicate plans when more than 5% of its own plans with execution stats belong to query hashes with more than 5 plans in that database, and as severe, priority 1, above 75%. Plans of different procedures, functions or triggers that share a statement are not duplicates, except for Parameter Sensitive Plan variants, which all count as one group. Priority 1 and the severe finding names also need at least 50 plans: recent plans are judged on the plans with execution stats, the other two findings on the single-use or duplicate plans.

Query hashes with more than 5 plans for each distinct query text, and at most 5 texts, get their own finding, "Duplicate plans of the same query text", which is never priority 1. The same text was compiled again for different sessions: because of different SET options, a temp table made in an earlier batch, or a different default schema. Forced Parameterization does not help with those. Each of the two duplicate plan findings has its own plan count and percentage, and shows up to 5 databases.

With @find_single_use_plans = 1 or @find_duplicate_plans = 1, the procedure returns only that list and skips the three result sets above. The lists are the largest single-use ad hoc and prepared plans by cached size, or query hashes with more than one cached plan per database. With both set to 1, it returns both lists, single-use plans first. In the duplicate list, plans of different procedures, functions or triggers that share a statement are not duplicates of each other.

A single-use plan with no query stats, such as a batch that only calls a procedure, is listed with no times or hashes. @start_date and @end_date leave those plans out, because their compile time is unknown.

A plan, or the name or text of a trigger, that another session's schema change has locked (an open `ALTER TABLE`, an offline index rebuild) is left empty after a short wait. The row stays, and a message counts the plans that were left out.

## Shares and Captured Percentages

* The share columns (cpu_share and the rest) measure a row against the work of all cached statements in scope, including those run fewer times than @minimum_execution_count.
* A module's elapsed time also has time that no cached statement holds, such as WAITFOR, a restore, or work in a database that is left out. When a procedure, function, or trigger has more elapsed time than all the cached statements together, its duration_share is the time in its own cached statements and in those of the modules that it calls by name (with the database name, for one in another database, and with the schema, when two schemas have a cached module with that name). Of the dynamic SQL that it runs, only the CPU time is added. Its total duration, percentile rank, and Wait-bound label still use the whole elapsed time. Below that total, the DMVs don't show which part is outside the statements, so the share is the whole elapsed time.
* cpu_captured_pct, reads_captured_pct, duration_captured_pct, and grant_captured_pct are the work of each statement that surfaced or that belongs to a surfaced procedure, function, or trigger, counted once. A procedure that only calls others adds nothing of its own. A captured percentage is never under the largest share that one surfaced row has in that measure.
* A function's, trigger's, or INSERT ... EXECUTE procedure's work is also inside its caller's statement. The CPU, duration, read, and write that a cached caller is shown to hold is taken from the module's statements, so it counts once. A caller is found by the module's name in the text of the 1,000 statements with the most CPU (for a trigger, by any data change), and only the 20 largest modules with 1% or more of a measure are looked at. The text has to be able to reach the module: a name with another schema is no call of it, and from another database the name has to come with the module's database (`db.schema.name` or `db..name`), unless that database has a synonym with the module's schema and name. After USE in a batch, the calls count from the database that USE names. A name with no schema counts in the module's own database, but not when another schema there has a cached module with the same name, and not for a scalar function, which is always called with its schema. A function called through a view or with SET still counts by itself, and so does any module whose caller is not cached.
* The cache keeps only the last execution of a statement that recompiles each time. For such a statement in a procedure, function, or trigger, the work of the missing executions is estimated for CPU, duration, physical reads, and writes, and never exceeds what the object itself used. It is not estimated for ad hoc statements, memory grants, or spills. The row for the statement still shows only what the cache holds.

## Diagnostics Detected

* Parameter sniffing (CPU and reads variance > 30% from average)
* Plan instability (the same query compiled into more than one plan shape)
* Wait-bound queries (duration >> CPU)
* Wasteful memory grants (< 10% utilization)
* TempDB spills
* Row count variance
* Rare but expensive queries (few executions, high resource share)
* High frequency queries (> 100 executions/minute)

## Parameters

| parameter_name | data_type | description | default |
|---|---|---|---|
| @top | bigint | candidates per metric dimension before dedup | 10 |
| @sort_order | varchar | secondary sort after impact_score | cpu |
| @database_name | sysname | filter to a specific database | NULL |
| @start_date | datetime | only include plans created or cached on or after this date | NULL |
| @end_date | datetime | only include plans created or cached before this date; must be later than @start_date | NULL |
| @minimum_execution_count | bigint | minimum execution count to include a query, or a query hash in the duplicate plans list | 2 |
| @ignore_system_databases | bit | exclude system databases (master, model, msdb, tempdb, and rdsadmin on Amazon RDS), unless @database_name names one | 1 |
| @impact_threshold | decimal(3,2) | minimum impact_score to surface (a row with a large CPU or reads share is listed anyway) | 0.50 |
| @find_single_use_plans | bit | show single-use plans consuming the most memory (with @find_duplicate_plans = 1 as well, both lists return) | 0 |
| @find_duplicate_plans | bit | show query hashes with multiple cached plans (with @find_single_use_plans = 1 as well, both lists return) | 0 |
| @debug | bit | print diagnostic information | 0 |
| @help | bit | display parameter help | 0 |
| @version | varchar | OUTPUT; for support | none; OUTPUT |
| @version_date | datetime | OUTPUT; for support | none; OUTPUT |

## Examples

```sql
-- Basic execution
EXECUTE dbo.sp_QuickieCache;

-- Focus on a specific database
EXECUTE dbo.sp_QuickieCache
    @database_name = N'YourDatabase';

-- Only plans created or cached on or after a date
EXECUTE dbo.sp_QuickieCache
    @start_date = '20260403';

-- Lower the threshold to surface more queries
EXECUTE dbo.sp_QuickieCache
    @impact_threshold = 0.25,
    @top = 20;

-- Filter to a specific time window
EXECUTE dbo.sp_QuickieCache
    @start_date = '20260401',
    @end_date = '20260402';

-- Single-use plans that use the most memory (returns only that list)
EXECUTE dbo.sp_QuickieCache
    @find_single_use_plans = 1;

-- Query hashes with more than one cached plan (returns only that list)
EXECUTE dbo.sp_QuickieCache
    @find_duplicate_plans = 1;

-- Both lists: single-use plans first, then query hashes with more than one cached plan
EXECUTE dbo.sp_QuickieCache
    @find_single_use_plans = 1,
    @find_duplicate_plans = 1;
```

## Requirements

* SQL Server 2016 or later for memory grant analysis
* SQL Server 2016 SP2 or 2017 CU3, or later, for spill analysis
* Older versions will work but with reduced metric coverage

## Resources
* [sp_QuickieStore](https://github.com/erikdarlingdata/DarlingData/tree/main/sp_QuickieStore) - the Query Store companion
* [Blog](https://www.erikdarling.com)
