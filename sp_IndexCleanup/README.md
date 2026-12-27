<img src="https://erikdarling.com/wp-content/uploads/2025/08/darling-data-logo_RGB.jpg" width="300px" />

# sp_IndexCleanup

## Overview

This stored procedure helps identify unused and duplicate indexes in your SQL Server databases that could be candidates for removal. It analyzes index usage statistics and can generate scripts for removing unnecessary indexes. It also finds uncompressed indexes that are candidates for page compression.

**IMPORTANT: This is currently a BETA VERSION.** It needs extensive testing in real environments with real indexes to address several issues:
* Data collection accuracy
* Deduping logic
* Result correctness
* Edge cases

## Warning

Misuse of this procedure can potentially harm your database. If you run this, only use the output to validate result correctness. **Do not run any of the output scripts without thorough review and testing**, as doing so may be harmful to your database performance.

The procedure requires SQL Server 2012 (11.0) or later due to the use of FORMAT and CONCAT functions.

## Parameters

| Parameter Name | Data Type | Default Value | Description |
|----------------|-----------|---------------|-------------|
| @database_name | sysname | NULL | The name of the database you wish to analyze. Defaults to the current database when that is a user database |
| @schema_name | sysname | NULL | The schema name to filter indexes by - limits analysis to tables in the specified schema when used without @table_name |
| @table_name | sysname | NULL | The table or view name to filter indexes by. The schema defaults to dbo if @schema_name is NULL |
| @min_reads | bigint | 0 | Minimum reads for an index to be deduped. Applied per index. An index clears by meeting this or @min_writes. Does not affect unused-index detection or compression |
| @min_writes | bigint | 0 | Minimum writes for an index to be deduped. Applied per index. An index clears by meeting this or @min_reads. Does not affect unused-index detection or compression |
| @min_size_gb | decimal(10,2) | 0 | Minimum size in GB for a table to be analyzed. The size is the whole table, all of its indexes together |
| @min_rows | bigint | 0 | Minimum number of rows for a table to be analyzed |
| @dedupe_only | bit | 0 | When set to 1, only performs index deduplication but does not mark unused indexes for removal |
| @scripts_only | bit | 0 | When set to 1, returns only the script result set. The summary report and the additional findings result sets (UDF references, filtered indexes missing included columns, databases with no qualifying objects) are skipped, so you always get exactly one result set back. Meant for collecting scripts from many servers automatically |
| @get_all_databases | bit | 0 | When set to 1, analyzes all eligible databases on the server. Not supported on Azure SQL Database: the procedure raises an error, so pass @database_name instead |
| @include_databases | nvarchar(max) | NULL | Comma-separated list of databases to include (used with @get_all_databases = 1) |
| @exclude_databases | nvarchar(max) | NULL | Comma-separated list of databases to exclude (used with @get_all_databases = 1) |
| @sort_order | varchar(20) | default | Controls final result ordering: default groups by script type within each database, object groups all rows for the same index together (Key Subset disables sort under their replacement index) |
| @help | bit | 0 | Displays help information |
| @debug | bit | 0 | Prints debug information during execution |
| @version | varchar(20) | NULL | OUTPUT parameter that returns the version number of the procedure |
| @version_date | datetime | NULL | OUTPUT parameter that returns the date this version was released |

## Usage Examples

```sql
-- Basic usage to analyze all indexes in a database
EXECUTE dbo.sp_IndexCleanup
    @database_name = 'YourDatabase';

-- Analyze a specific table with debug information
EXECUTE dbo.sp_IndexCleanup
    @database_name = 'YourDatabase',
    @table_name = 'YourTable',
    @debug = 1;

-- Only perform deduplication without marking unused indexes for removal
EXECUTE dbo.sp_IndexCleanup
    @database_name = 'YourDatabase',
    @dedupe_only = 1;

-- Return only the script result set, for collecting scripts from many servers
EXECUTE dbo.sp_IndexCleanup
    @database_name = 'YourDatabase',
    @scripts_only = 1;

-- Analyze tables in a specific schema only
EXECUTE dbo.sp_IndexCleanup
    @database_name = 'YourDatabase',
    @schema_name = 'YourSchema';

-- Filter indexes by minimum usage thresholds
EXECUTE dbo.sp_IndexCleanup
    @database_name = 'YourDatabase',
    @min_reads = 100,
    @min_writes = 10;

-- Analyze all user databases on the server
EXECUTE dbo.sp_IndexCleanup
    @get_all_databases = 1,
    @debug = 1;

-- Analyze only specific databases
EXECUTE dbo.sp_IndexCleanup
    @get_all_databases = 1,
    @include_databases = 'Database1,Database2,Database3';

-- Analyze all databases except specific ones
EXECUTE dbo.sp_IndexCleanup
    @get_all_databases = 1,
    @exclude_databases = 'ReportServer,TempDB2';

-- Show help information
EXECUTE dbo.sp_IndexCleanup
    @help = 1;
```

## Notes

- You cannot use `INSERT ... EXECUTE` with this procedure. The procedure uses `INSERT ... EXECUTE` itself, and SQL Server does not allow it to be nested (Msg 8164).
- Some logins cannot see every foreign key. If so, the procedure prints a message and adds a note to `usage_since_reason`. Check the foreign keys before you run a DISABLE script.
- A login without `VIEW DEFINITION` cannot see the filter of a filtered index. Such an index is never merged, disabled or made unique, and no other index gives way to it. It gets a `KEPT - FILTER NOT VISIBLE` row, and its `original_index_definition` has a placeholder in the `WHERE` clause, so that script does not run. Grant `VIEW DEFINITION` and run the procedure again.
- In a case-sensitive database, names that differ by case only are different columns, indexes and tables, whatever the collation of the server is.
- Index usage statistics start over when SQL Server restarts. They also start over when a database is restored or created.
- The `DATABASE` row in the summary shows `usage_since` and `usage_since_reason`. `usage_since` is the latest of the server start, the last restore of the database in `msdb.dbo.restorehistory`, and the `create_date` of the database. `usage_since_reason` says which of those it was.
- The restore date needs `SELECT` on `msdb.dbo.restorehistory`. The `public` role has it by default. Without it, the procedure prints a message and adds a note to `usage_since_reason`. A recent restore can then make the usage data younger than it looks, so check unused index suggestions before you run them.
- A nonclustered index on a table with a clustered rowstore index always holds the clustering key columns. A filter column that is one of them is not reported as missing.
- Uptime and usage windows are counted in whole 24-hour days, rounded down.
- If the usage window of a database is 7 days or less, Rule 1 (unused indexes) is skipped for that database only. Its `DATABASE` row says so.
- Rule 1 is also skipped for a database that has AUTO_CLOSE on, because SQL Server empties the usage stats each time that database closes. It is also skipped for a database on an availability group replica that is not the primary. The usage stats on that replica only cover reads on that replica. The `DATABASE` row gives the reason.
- SQL Server can also empty the usage stats without moving the window. This happens on an availability group failover, a `READ_COMMITTED_SNAPSHOT` change, a `READ_ONLY` change, a revert to a database snapshot, and OFFLINE and then ONLINE. The procedure cannot detect these, because `sys.databases` does not record them. It looks at the oldest use recorded for the user tables of the database. If that use is 7 days old or less while the window is longer, or if no use is recorded, the Unused Index rows and the `DATABASE` row carry a warning. A quiet database can get this warning with nothing wrong. So can a database whose used tables are all touched every day, because SQL Server keeps only the latest use of each index.
- If the server started 7 days ago or less, `@dedupe_only` is turned on automatically for every database. This prevents removing unused indexes with insufficient usage data.
- Unused Index rows carry a warning while server uptime or the database usage window is under 14 days. Index usage stats are not representative over a short window.
- A table or view that was created 7 days ago or less gets no Unused Index rows. From 7 to 14 days its rows carry a warning.
- An index that was built in the last 7 days also gets no Unused Index row, if it has no usage row, or if the table has a disabled nonclustered index with the same first key column. The statistics date shows when it was built. A statistics update moves that date too, so the date alone never skips an index.
- These skipped indexes still take part in the duplicate and subset rules.
- A row carries one warning. The order is: table age, emptied usage stats, server uptime or usage window.
- A MERGE script rebuilds the index, and that empties its usage numbers. Wait before you run the procedure again.
- `daily_write_ops_saved`, `daily_lock_waits_saved` and `daily_latch_waits_saved` on TABLE rows divide by the usage window of the database, not by server uptime. A window under one day divides by 1, so those columns show the count so far.
- On an availability group primary with readable secondaries, the `DATABASE` row notes that reads on the secondaries are not counted.
- Online index operations need Enterprise, Azure SQL DB or Managed Instance. Compression needs those, or Standard edition on SQL Server 2016 or later. SQL Server 2016 and 2017 cannot rebuild an index online on a table with a clustered columnstore index, so the scripts write `ONLINE = OFF` for those tables there.
- The merge, compression, rebuild and filtered index scripts start with `SET QUOTED_IDENTIFIER ON;`. Without it they fail on some tables, for example those with filtered indexes, and SQL Agent has it off.
- If a MERGE script fails, do not run the DISABLE and DROP CONSTRAINT scripts that name its index as their target. The columns or the uniqueness of the index that they remove would be lost.
- A row that is page compressed can hold less than 8060 bytes. An index whose fixed-length columns are too wide for it gets no compression script, and a MERGE script for it leaves compression out. If the merged row would not fit even without compression, or the index is already compressed, the indexes are not merged.
- An index with a partition on a read-only filegroup is never merged or disabled. Only its partitions on writable filegroups get compression scripts.
- Indexes are paired as duplicates, key subsets or constraint replacements only when both are not partitioned, or both use the same partition scheme and partitioning column.
- A nonunique index with no filter gives way to a unique constraint or a nonclustered primary key when its keys are the first keys of the constraint, or all of them, in the same order and sort direction. The rule is Key Subset when the constraint has more keys and Key Duplicate when the keys are the same. A unique constraint on the same keys is a target only when a foreign key uses it or another unique constraint on those keys. Otherwise the index replaces the constraint, as before. The constraint can't take included columns, so it must already have every column of the index. The clustered index key columns count as part of both. If a column is missing, the index gets no such row. The constraint itself never gets a script from this. Its own row lists the indexes it supersedes, also for a primary key that is already compressed. A unique index on the same keys as a primary key gets no advice. A constraint that the same run drops is never the target, and a clustered primary key never is.
- A DISABLE or DROP CONSTRAINT row gets a warning in `additional_info` when an INDEX or FORCESEEK hint in a module or plan guide may name the index, or a forced Query Store plan of the same database names it. Hints are matched by index name only, not by table. A name elsewhere in a module does not count, unless a hint in that module is built from parts after the parenthesis, uses an index id or cannot be read cleanly, or the module uses `REPLACE` and its hint names something that is not an index. Then the name anywhere in that module gives the warning.
- The hint and forced plan check is not complete. No warning does not mean that no hint or forced plan uses the index. The check cannot see hints in application code, most dynamic SQL built from parts, encrypted modules, other databases, what runs or is forced on readable secondaries, or anything that the login cannot read.
- It is recommended to have a recent backup before making any index changes
- The merge, compression and rebuild scripts set `FILLFACTOR = 100` on purpose, whatever the index's own fill factor was. The `original_index_definition` column shows the index's own options (data compression, fill factor and `PAD_INDEX`).
- The multi-database processing feature (@get_all_databases) analyzes each database sequentially for better performance and resource management
- @get_all_databases is not supported on Azure SQL Database. The procedure raises an error there, so pass @database_name instead
- With @get_all_databases, the system databases (master, model, msdb, tempdb) and rdsadmin are excluded. A system database that you name in @database_name is analyzed.
- System-versioned temporal tables are analyzed. Their history tables are not.
- Memory-optimized tables are never analyzed. With `@table_name` set to one, the output says so.
- Indexes on graph tables that use a graph column (`$node_id`, `$from_id` or `$to_id`) are never merged or disabled as duplicates. SQL Server does not let a script name those columns. They can still be reported as unused.
- The key index of a full-text index is never merged or disabled as a duplicate. The full-text index depends on it.
- When using @get_all_databases, results for all databases are combined in a single result set
- The compression savings on TABLE, DATABASE and SUMMARY rows are a fixed range: 20 to 60 percent of the reserved size of what can be compressed. Nothing is measured, so the real savings can be outside it. `sys.sp_estimate_data_compression_savings` gives a better number for one table.
- The index_count column on TABLE, DATABASE and SUMMARY rows counts only analyzed indexes: the nonclustered indexes, plus each clustered index and nonclustered primary key that is not compressed yet and can be. Heaps, xml indexes and similar are not counted. The SUMMARY value is the sum of the DATABASE values.

Copyright 2027 Darling Data, LLC  
Released under MIT license