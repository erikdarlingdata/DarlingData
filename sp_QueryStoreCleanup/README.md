<img src="https://erikdarling.com/wp-content/uploads/2025/08/darling-data-logo_RGB.jpg" width="300px" />

# sp_QueryStoreCleanup

Query Store is great, but it collects a lot of noise. System DMV queries, index maintenance, statistics updates, and other background operations all pile up as duplicate entries, wasting space and making it harder to find the queries you actually care about.

This procedure identifies and removes duplicate and noisy queries from Query Store in any database on your server. It uses text pattern matching and hash-based deduplication to find the junk, and removes it using `sp_query_store_remove_query`.

By default, it targets system queries (`FROM sys.` and `FROM [sys].`), maintenance operations (index rebuilds, statistics updates, DBCC commands, etc.), and removes all copies of duplicated query and plan hashes. You can customize what to target, how to deduplicate, and whether to just report or actually remove.

Queries with forced plans, including a plan forced for a secondary replica group, are always protected from removal. On SQL Server 2022 or later, the same protection applies to a query with a Query Store hint, and when a parameter sensitive parent or any of its variants is protected, the whole family is. A protected query never counts as a copy, so a query whose only twin is protected is not a duplicate. During a long removal, SQL Server refuses a query whose plan was forced or whose hint was set after the list was built, and the procedure counts it as skipped. It also checks each variant for a hint on its parent and a forced dispatcher plan.

On SQL Server 2022 or later, a parameter sensitive plan (PSP) parent query cannot be removed while any of its variant queries remain. The procedure removes parents after their variants, and leaves out a parent that has a variant not on the removal list, instead of failing on it. A parent whose variants are all on the list is added to it, when it matches the text filter and passes the age limit.

## Parameters

| parameter_name | data_type | description | valid_inputs | defaults |
|---|---|---|---|---|
| @database_name | sysname | the database to clean query store in. The default is the current database, but with a three-part call (`tools.dbo.sp_QueryStoreCleanup`) that is the database that holds the procedure, so it is best to pass this | a database name with query store enabled | NULL; current database if NULL |
| @cleanup_targets | varchar(100) | what to target for cleanup | all or none alone, or a comma-separated list of system, maintenance (or maint), custom | all |
| @custom_query_filter | nvarchar(1024) | custom LIKE pattern for query text filtering; also applied when @cleanup_targets = all | a valid LIKE pattern | NULL |
| @dedupe_by | varchar(50) | deduplication strategy | all, query_hash, plan_hash, none | all |
| @min_age_days | integer | only remove queries whose last execution is older than this many days. The query and its plans are all checked. A compile counts as a run. A value above 36500 counts as 36500. One variant that is too new when the list is built keeps its whole family. A query that runs again during a removal is skipped, but the other variants of its family can already be gone | a positive integer | NULL; no age filter |
| @report_only | bit | report what would be removed without removing (see Report Mode). NULL is treated as 1. Removing queries (`@report_only = 0`) needs `ALTER` permission on the database; without it the procedure stops with one error. See Query Store States | 0 or 1 | 0 |
| @sort_direction | varchar(10) | removal order by query_id; see Splitting a Long Removal | ASC, DESC | ASC |
| @compact_tables | bit | afterwards, compact Query Store's internal tables; see Compacting Query Store's Tables. NULL is treated as 0. Compacting also needs `sysadmin`, or `db_owner` or `db_ddladmin` in the database | 0 or 1 | 0 |
| @debug | bit | prints dynamic sql and diagnostics | 0 or 1 | 0 |
| @help | bit | how you got here | 0 or 1 | 0 |
| @version | varchar(30) | OUTPUT; for support | none; OUTPUT | none; OUTPUT |
| @version_date | datetime | OUTPUT; for support | none; OUTPUT | none; OUTPUT |

### Cleanup Targets

The `@cleanup_targets` parameter controls which queries are identified by text pattern matching:

| Value | What It Matches |
|---|---|
| `system` | Queries containing `FROM sys.` or `FROM [sys].`, with any mix of spaces, tabs and line breaks after `FROM`. A system view that only comes after a `JOIN` or a comma does not match. A user query that reads a system view in a subquery matches too, so look at a report first (`@report_only = 1`) |
| `maintenance` (or `maint`) | Index operations (`ALTER INDEX`, `CREATE INDEX`, `ALTER TABLE`), statistics operations (`UPDATE STATISTICS`, `CREATE STATISTICS`, `SELECT StatMan`), DBCC commands, and parameterized maintenance queries (`@_msparam`). Apart from `SELECT StatMan`, these look at the first 200 characters of the text, and extra spaces, tabs or line breaks between the words still match. A statement with a comment between those words (`ALTER /* x */ TABLE`) is not matched, except `CREATE INDEX`, which allows any words in between. A comment in front of the statement does not matter, because Query Store does not store it. An `ALTER TABLE` that adds a persisted computed column is matched too: SQL Server stores it as `(Dummy int)ALTER TABLE ...` |
| `custom` | Uses your `@custom_query_filter` as a `LIKE` on the query text. It is slower than the built-in targets: about 1.1 to 1.2 seconds for 24,000 query texts on SQL Server 2022 |
| `all` | system + maintenance combined; also applies `@custom_query_filter` if provided |
| `none` | No text filtering; deduplication is purely hash-based across all queries |

`all` and `none` stand alone. Combine the others with commas; spaces and blank items are ignored. An item that is not in this table raises an error that names it, and so does `all` or `none` together with other items.

### Deduplication Strategy

The `@dedupe_by` parameter controls how duplicates are identified after text filtering:

| Value | Behavior |
|---|---|
| `query_hash` | Find queries with duplicate `query_hash` values (same query compiled multiple times) |
| `plan_hash` | Find queries with duplicate `query_plan_hash` values (different queries producing identical plans) |
| `all` | Both query_hash and plan_hash |
| `none` | Skip hash deduplication entirely; send all text-matched queries directly to removal |

**Note:** Hash deduplication removes all copies of duplicated hashes, not all-but-one. This is intentional, as the queries targeted are noise that will be recaptured by Query Store if they execute again. The exception is a parameter sensitive or optional parameter query. When its variants or its parent are removed, it is not captured again until its plan is compiled again. `sp_recompile` on a table of the query does that. The procedure prints a line that says so.

On SQL Server 2022 or later, a parameter sensitive plan (PSP) query, or an optional parameter plan query (SQL Server 2025), has one variant query per plan, each with its own `query_id` and the same `query_hash`. The variants of one parent count as one query, so a family of variants is not a duplicate of itself. It is still a duplicate when another query shares its hash, and then its variants are removed too.

Query Store's own cleanup can remove all the variants and leave the parent behind, with no history of its own. With `all` or `query_hash`, such a parent is removed when any other query shares its `query_hash`, but it never makes that other query a duplicate.

With a text filter, deduplication only looks at queries that match the filter, and only removes those. A query that does not match is never removed, even when it shares a hash with one that does. With `@cleanup_targets = 'none'` there is no text filter, so every copy of a duplicated hash is removed.

### Splitting a Long Removal

`sp_query_store_remove_query` removes one query at a time, and removals serialize on a lock, so a big cleanup can run for hours. Two sessions working one list from opposite ends finish sooner: in testing on a Query Store with about 800,000 queries, two sessions removed about 1.4 times as many queries a second as one. More than two sessions added nothing.

Run the same command in two sessions at the same time, one with `@sort_direction = 'ASC'` and one with `@sort_direction = 'DESC'`. Before each removal, the procedure checks that the query on its list still exists, and it skips any query the other session already removed. Two sessions in the same order gain nothing, because they keep trying to remove the same queries.

## Query Store States

| State | Removal | Compaction |
|---|---|---|
| `READ_WRITE` | runs | runs |
| `READ_ONLY` because Query Store is full or low on memory | runs, with a message that says why. Query Store does not go back to `READ_WRITE` before there is room | runs |
| `READ_ONLY` because `OPERATION_MODE` was set to `READ_ONLY` | refused. Set it to `READ_WRITE` first | runs, without a removal |
| Read-only database, snapshot, or secondary replica | refused. On a secondary, use the primary | refused |
| `ERROR` | refused | refused |

A report (`@report_only = 1`) runs in every state but `ERROR`.

The procedure prints the name of the database that it cleans or reports on.

Inside an open transaction, `@compact_tables = 1` is refused, and a removal prints a warning, since a rollback brings the queries back.

## Report Mode

`@report_only = 1` removes nothing. A NULL `@report_only` counts as 1, so it never removes.

A report also runs when a removal would be refused, and prints a message that says so. See Query Store States.

It returns two result sets:

1. One summary row for the whole removal list: the number of queries, distinct query hashes, query texts, plans and plan hashes, how many queries belong to modules, the oldest and newest last execution, and the share of all Query Store queries.
2. One row per query_hash, biggest first: the same counts for that hash, the module name when exactly one module has the hash (`object_name`), the number of modules that have it (`modules`) and how many of its queries belong to them (`queries_in_modules`), the oldest and newest last execution, and a sample query_id with the first 200 characters of its text.

With `@compact_tables = 1`, a third result set lists the Query Store indexes and their sizes. See Compacting Query Store's Tables.

Add `@debug = 1` to also list every query_id on the removal list.

## Compacting Query Store's Tables

Removing many queries leaves Query Store's internal tables (`sys.plan_persist_*`) holding the pages those queries lived on, part empty. `@compact_tables = 1` compacts each of their indexes with `DBCC INDEXDEFRAG` after the removal, smallest table first. `ALTER INDEX` cannot see these tables outside the dedicated admin connection, but `DBCC INDEXDEFRAG` can, by `object_id` and `index_id`.

- It runs online, one index at a time, as many small transactions. Cancelling keeps the work already done.
- Every page it moves is logged. In an availability group, that log goes to every secondary, so run it at a quiet time after a big removal.
- It gives space back inside Query Store, which lowers `current_storage_size_mb`. It does not shrink the data file.
- It runs even when there is nothing to remove. With `@cleanup_targets = 'none'` and `@dedupe_by = 'none'` it only compacts.
- It runs when Query Store is READ_ONLY. After it hits `MAX_STORAGE_SIZE_MB`, the removal runs first. When `OPERATION_MODE` was set to `READ_ONLY`, only the compaction runs. The procedure still checks the other parameters first, and a bad value raises an error.
- It needs `ALTER` on the database, and `sysadmin`, or `db_owner` or `db_ddladmin` in that database. It cannot run in a transaction.
- The last line says how many indexes failed, if any.
- Space freed inside LOB pages (plan XML and query text) can stay reserved to the table after compaction. Query Store reuses it for new plans and texts, but `current_storage_size_mb` may not drop by all of it.
- In report mode it lists the indexes and their sizes without compacting them.

It returns one row per index. Each row has the table name, the index id, the size before and after, the space saved, and the seconds it took. Sizes are in MB.

## Examples

```sql
-- Default: remove all system + maintenance duplicates from the current database
-- (it is best to pass @database_name)
EXECUTE dbo.sp_QueryStoreCleanup;

-- Target a specific database
EXECUTE dbo.sp_QueryStoreCleanup
    @database_name = N'StackOverflow2013';

-- Report what would be removed without removing anything
EXECUTE dbo.sp_QueryStoreCleanup
    @database_name = N'YourDatabase',
    @report_only = 1;

-- Only clean up system DMV queries
EXECUTE dbo.sp_QueryStoreCleanup
    @database_name = N'YourDatabase',
    @cleanup_targets = 'system';

-- Only clean up maintenance operations (index rebuilds, stats updates, DBCC, etc.)
EXECUTE dbo.sp_QueryStoreCleanup
    @database_name = N'YourDatabase',
    @cleanup_targets = 'maint';

-- Remove all text-matched queries without hash deduplication
EXECUTE dbo.sp_QueryStoreCleanup
    @database_name = N'YourDatabase',
    @cleanup_targets = 'system',
    @dedupe_by = 'none';

-- Use a custom text filter to find specific query patterns
EXECUTE dbo.sp_QueryStoreCleanup
    @database_name = N'YourDatabase',
    @cleanup_targets = 'custom',
    @custom_query_filter = N'%some_noisy_query%';

-- Only remove queries that haven't executed in the last 30 days
EXECUTE dbo.sp_QueryStoreCleanup
    @database_name = N'YourDatabase',
    @min_age_days = 30;

-- Split a long removal: run these two at the same time, in separate sessions
EXECUTE dbo.sp_QueryStoreCleanup
    @database_name = N'YourDatabase',
    @cleanup_targets = 'custom',
    @custom_query_filter = N'%some_noisy_query%',
    @dedupe_by = 'none',
    @sort_direction = 'ASC';

EXECUTE dbo.sp_QueryStoreCleanup
    @database_name = N'YourDatabase',
    @cleanup_targets = 'custom',
    @custom_query_filter = N'%some_noisy_query%',
    @dedupe_by = 'none',
    @sort_direction = 'DESC';

-- Debug mode to see the generated dynamic SQL
EXECUTE dbo.sp_QueryStoreCleanup
    @database_name = N'YourDatabase',
    @debug = 1;
```

Copyright 2027 Darling Data, LLC
Released under MIT license
