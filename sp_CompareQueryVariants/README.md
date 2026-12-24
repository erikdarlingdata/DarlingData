<img src="https://erikdarling.com/wp-content/uploads/2025/08/darling-data-logo_RGB.jpg" width="300px" />

# sp_CompareQueryVariants

This procedure runs a query and its rewrites, tells you whether each rewrite returns exactly the same results as the original, and times them.

You put the original query and one or more rewrites in a temp table called `#variants`, and run the procedure from the database the queries belong to. For each variant it:
* runs the query once, untimed, and captures the results;
* checks the results against the original's: `EXCEPT` in both directions, plus a count of each distinct row, so duplicate rows count. Strings are compared in a binary collation along with their length in bytes, so case, accents and trailing spaces count;
* runs it `@runs` more times, timed, in rounds: each round runs every variant once, and starts with another one, so a busy moment on the server does not hit one variant only;
* returns one row per variant: whether the results match, the CPU and elapsed time (average, minimum, median and maximum), memory, DOP, the largest waits, the query plan, and the error if it failed;
* returns one row for each timed run in a second result set (see "The timed runs").

**Run it on a test copy of the database, never on production.** It executes the text in `#variants` as you, with your permissions, and runs every variant `@runs + 1` times. A rewrite that modifies data modifies it that many times. The procedure never clears the buffer pool or the plan cache, so the first untimed run warms the cache for the timed runs.

**Where the times come from.** When every timed run of every variant that did not fail has its row in the plan cache (`sys.dm_exec_query_stats`), CPU and duration come from there, in microseconds. If one does not, all of them come from the clock and the session's CPU time, because times from two sources can't be compared, and a message says which variant and why. The clock moves in steps of about 15.6 ms on some servers. These go to the clock:

* a query with `OPTION(RECOMPILE)`, which leaves no row;
* a query without a table;
* a batch of several statements, or with `IF`, where SQL Server replaced values with parameters;
* a query that shares its parameterized plan, or its parameter sensitive plan, with another session that runs it at the same moment, because the numbers are then mixed;
* a batch of more than one statement where one has a parameter sensitive plan;
* a variant with a statement that has no row of its own, such as `WAITFOR` or `EXECUTE`;
* a query with a plan guide of type `SQL` for its text: see "The tag";
* everything, for a login that can't read the plan cache (`VIEW SERVER STATE`, or `VIEW SERVER PERFORMANCE STATE` on SQL Server 2022 and later).

**The times include work on the rows.** From the plan cache, the time has the work of reading the rows and handing them over, but not all of the work of storing them in a temp table. From the clock it has all of it, and compile time too. That work is the same for every variant, so with a large result `duration_vs_original` is closer to 1 than it would be for the queries alone.

**The tag.** To find a variant in the plan cache, the procedure adds a line with a comment such as `/*cqv <guid>*/` at the end of its text, after the last statement. The text of the statement in the plan stays the same. SQL Server can replace the values of a query with parameters (a simple lookup such as `WHERE t.id = 1`, or most queries in a database with `PARAMETERIZATION FORCED`). The procedure then follows the tagged text to the parameterized plan, and shows that plan. It does the same for a parameter sensitive plan (SQL Server 2022 and later, compatibility level 160 and higher), where the tagged text only has a plan that picks one of a few others. Text with a syntax error, or with a `SQL` plan guide, gets no tag, so its error message and the guide stay as they are. A login that can read the plan cache but can't see plan guides (they need `VIEW DEFINITION` in the database) gets a tag, and then the guide is not used. A login that can't read the plan cache gets a tag only with `#parameters`, because the tag also gives every set its own plan.

**Memory can change from run to run.** With memory grant feedback, SQL Server changes the grant of a plan after its first run, so one variant can have 50 MB in one run and 350 MB in the next. When its plan leaves the cache, it starts again. Look at the second result before you blame a variant for its grant.

## The check on the comparison

A comparison that checks nothing reports every rewrite as a match. So after the original runs, the procedure compares its results to a copy with one row removed, a copy with one row added (a duplicate, which `EXCEPT` cannot see by itself), and a copy with one value set to NULL (which a comparison that only counted rows would miss). The comparison has to report all three as different. With `@check_order = 1` there is a fourth: a copy of the original's rows with the first row moved to the end, which has to be reported as a different order. The `control_caught` column says whether it did:

* `yes`: every difference was found. A `yes` in `results_match` can be believed.
* `NO`: the comparison missed one of them, or failed while checking. `results_match` says `untrusted` for every rewrite, and a message is printed.
* `could not run`: the original returned no rows, so there was nothing to remove, or every value in it is NULL, so there was no value to change, or (with `@check_order = 1`) every row in it is the same, so there was no order to change. A rewrite that returns rows is still reported as different, but the comparison was not checked.

## Does the original return the same rows twice?

A query that does not return the same rows every time gets `NO` for every rewrite, a copy of itself included. So the procedure also compares the rows of the original's last timed run to those of its untimed run, with the same comparison. The `original_repeats` column has the answer, the same in every row:

* `yes`: the rows were the same both times.
* `NO`: they were not, and a message is printed. A `NO` in `results_match` may not be the rewrite's fault. The usual causes are `GETDATE()`, `NEWID()`, `TOP` without a unique order, a parallel `SUM` or `AVG` of a `float` (the last digits depend on the order of the additions), or a statement that changes data.
* `not checked`: the comparison failed, and a message says why.

`results_match` means the same whatever `original_repeats` says. The order of the rows is not part of this check.

## The check on the order

By default the order of the rows does not count: a rewrite that returns the right rows in a different order is reported as a match. That is wrong for a query that feeds a paged grid, a "top N" screen or a report. With `@check_order = 1` the procedure numbers each row as it arrives, for the original and for every rewrite. After a rewrite's rows match the original's as a set, it compares row 1 to row 1, row 2 to row 2, and so on, on the same compared values as above.

* `order_matches` is `yes` or `NO`, and `original` for the original. It is `not checked` when `@check_order` is 0, when the rewrite's values differ (its order means nothing then), and when the rewrite failed.
* If the rows match as a set but not in order, `results_match` says `order differs`. A rewrite whose values differ stays `NO`. A rewrite that has both different types and a different order says `types differ`, and `order_matches` still says `NO`.
* The check compares the sequence of rows as they came back. It does not know what the original's `ORDER BY` is. If that `ORDER BY` has ties (two rows that are equal on every sort column), SQL Server can return the tied rows in a different order from one run to the next, and a correct rewrite can be reported as `order differs`. If the original has no `ORDER BY`, its order is not guaranteed at all. Only turn the check on when the original's `ORDER BY` is unique, for example when it ends in a key column.
* A rewrite with no `ORDER BY` can match by luck, because the procedure reads the order the rows came back in on this run, not the text of the query.
* The numbering is an `IDENTITY` column on the capture tables. SQL Server documents the identity order only for `INSERT ... SELECT ... ORDER BY`, not for `INSERT ... EXECUTE`, which is how the rows are read. In practice the rows are numbered in the order they come back (tested with ordered result sets of 200,000 rows, in both directions), but that is observed behavior, not a guarantee. The fourth check on the comparison uses `INSERT ... SELECT ... ORDER BY`, so it proves the comparison can see an order change, not that `INSERT ... EXECUTE` numbers the rows in arrival order.
* The order is checked once, on the untimed run.

## The check on the types

The rows of each variant are captured into a table that has the original's column types, and that conversion can hide a difference: an original that returns the integer `1` and a rewrite that returns the decimal `1.5` are both stored as `1`. So for each rewrite the procedure also describes its result columns with `sys.dm_exec_describe_first_result_set`, maps `text`, `ntext`, `image` and `timestamp` the way the original's columns are mapped (`varchar(max)`, `nvarchar(max)`, `varbinary(max)`, `binary(8)`), and compares them to the original's by position, using the full type name, so `decimal(10,2)` and `decimal(10,4)` differ (`numeric` and `decimal` are one type, shown as `decimal`), and so do `int` and `bigint`, `float` and `real`, or `datetime2(3)` and `datetime2(7)`. The original's types are read from the capture table. They are the types that the original returns, or, when it can't be described, the ones in `@result_columns`.

* `types_match` is `yes` or `NO`, or `not checked` when the variant can't be described, for example because it creates and reads its own temp table. `type_differences` lists the columns that differ (`c2: int in the original, decimal(10,2) here`), or says why the types were not checked.
* If the original can't be described, its types are the ones in `@result_columns`, and nothing checks that it returns them. `types_match` can still be `yes`, and `type_differences` then says that the original's types were not checked.
* A rewrite whose rows do not fit the original's columns (a longer string, a larger number, another number of columns) is an `error` in `results_match`, because the rows can't be captured. `types_match` is `NO`, and `type_differences` names the columns. `ISNULL` to `COALESCE` is a common cause.
* If the values match after conversion but the types differ, `results_match` says `types differ`, never `yes`. A variant whose values differ stays `NO`.
* If a variant is `not checked`, `results_match` comes from the values alone, so a match could still hide a type difference. Look at the types yourself.

## What is compared

* `xml` columns are captured as `xml` and compared as their text in a binary collation, along with the length of that text in bytes.
* `json` columns (SQL Server 2025) are compared as their text in a binary collation, along with the length of that text.
* `vector` columns (SQL Server 2025) are compared as their text and as the text of the vector converted to `json`. The plain text keeps 8 significant digits, so two different values can read the same; the `json` form keeps 10 decimal places. Two values below about 0.001 that differ only past the 8th significant digit can still match.
* `numeric` and `decimal` with the same precision and scale are the same type, also inside `sql_variant`.
* `sql_variant` values are compared with their base type, precision, scale and maximum length, so `int` `1` and `smallmoney` `1` are different. A `datetimeoffset` in one is also compared with its offset. A string in one is also compared with its collation, so the same text in another collation is different, which is not so in a string column.
* A login that sees masked data (dynamic data masking, without `UNMASK`) compares the masks, not the values. Two different values with the same mask match, so run the procedure as a login that sees the data.
* `binary` and `varbinary` values are compared with their length, because `EXCEPT` ignores trailing zero bytes.
* `datetimeoffset` values are compared with their offset, because `EXCEPT` compares them as a moment in UTC, so `10:00 +00:00` and `11:00 +01:00` are different.
* String columns are captured in the collation they have in the original, so characters outside `tempdb`'s code page are not lost.
* `rowversion` columns are captured as `binary(8)`.
* When the original can't be described, a `char` or `varchar` column listed in `@result_columns` without a `COLLATE` clause takes `tempdb`'s collation, so a rewrite in another code page is reported as a type difference. Put `COLLATE` in `@result_columns` to choose.
* `char` and `varchar` columns are also compared by code page. A rewrite whose column uses a different code page than the original's (`Polish_CI_AS` against `Latin1_General_CI_AS`) has types that differ, because characters the original's code page lacks are lost when the rewrite's rows are captured. Two collations in the same code page are not reported.

## json and vector with a client that does not know them

The server tells a client that does not know the `json` or `vector` type that such a column is `nvarchar(max)` or `varchar(max)`, and nothing in the describe function shows the real type. go-sqlcmd (it sees `nvarchar(max)`) and ODBC Driver 18 (`varchar(max)`) are such clients. With such a client:

* An original with a `json` column can't be captured without `@result_columns`: the procedure stops and says to pass the column as `json`.
* An original with a `vector` column runs without `@result_columns`, but the column is captured as that string type: it is compared as the 8-digit text only, and a rewrite that returns that text as the same string type is not told apart. Pass it as `vector(n)` in `@result_columns` to compare it as a vector.
* With `json` or `vector` in `@result_columns`, `types_match` says `not checked` for a rewrite with no other type difference, because its types can't be told apart from that string type.
* Don't compare an `nvarchar(max)` rewrite against a `vector` column. On SQL Server 2025, `INSERT ... EXECUTE` of an `nvarchar(max)` value into a `vector` column ends the session with an internal error (Msg 596), which the procedure can't catch. This is true for every client.

## Parameters

| parameter_name  | data_type     | description                                                                  | valid_inputs                                                                            | defaults                                        |
|-----------------|---------------|------------------------------------------------------------------------------|-----------------------------------------------------------------------------------------|-------------------------------------------------|
| @runs           | integer       | timed runs per variant, after the untimed one                                | an integer between 1 and 20                                                             | 3                                               |
| @result_columns | nvarchar(max) | only when the original can't be described, e.g. it uses temp tables; list the types that it returns | a column list for a table definition, e.g. N'user_id integer NULL, display_name nvarchar(40) NULL' (every column has to allow NULL; `decimal` without a length is `decimal(18, 0)`) | NULL; worked out from the original query if NULL |
| @check_order    | bit           | also check that the rows come back in the same order as the original's; needs a unique ORDER BY in the original | 0 or 1; NULL is treated as 0 | 0 |
| @check_waits    | bit           | read the waits of each timed run, for `top_waits` in both result sets; 0 turns it off, and `top_waits` is NULL | 0 or 1; NULL is treated as 1 | 1 |
| @help           | bit           | return available parameter details, etc.                                     | 0 or 1                                                                                  | 0                                               |
| @debug          | bit           | prints the generated table definition and comparison statement               | 0 or 1                                                                                  | 0                                               |
| @version        | varchar(30)   | OUTPUT; for support                                                          | none; OUTPUT                                                                            | none; OUTPUT                                    |
| @version_date   | datetime      | OUTPUT; for support                                                          | none; OUTPUT                                                                            | none; OUTPUT                                    |

## The #variants table

| column       | data_type     | description                                                       |
|--------------|---------------|-------------------------------------------------------------------|
| variant_id   | integer       | the lowest variant_id is the original; the rest are compared to it |
| variant_name | nvarchar(100) | a label for the result                                            |
| variant_sql  | nvarchar(max) | the query to run, as a single statement that returns one result set |

## Queries with parameters

To test variants that use parameters, create two more temp tables before the call. Without `#parameters` nothing in this section applies.

* `#parameters (parameter_name sysname, data_type nvarchar(256), find_values_in nvarchar(1000))`: one row for each parameter that the variants use. `find_values_in` can be NULL or left out: see "Finding values to test".
* `#parameter_sets (set_id integer, parameter_name sysname, parameter_value nvarchar(max))`: the values to test with. You can leave this table out when every parameter has a `find_values_in`. Every set needs a row for every parameter. The value can be NULL.

```sql
CREATE TABLE
    #parameters
(
    parameter_name sysname NOT NULL,
    data_type nvarchar(256) NOT NULL
);

INSERT INTO
    #parameters
(
    parameter_name,
    data_type
)
VALUES
    (N'@owner', N'integer'),
    (N'@since', N'date');

CREATE TABLE
    #parameter_sets
(
    set_id integer NOT NULL,
    parameter_name sysname NOT NULL,
    parameter_value nvarchar(max) NULL
);

INSERT INTO
    #parameter_sets
(
    set_id,
    parameter_name,
    parameter_value
)
VALUES
    (1, N'@owner', N'22656'),
    (1, N'@since', N'2013-01-01'),
    (2, N'@owner', N'0'),
    (2, N'@since', NULL);
```

* The variants get real parameters, through `sys.sp_executesql`, so the optimizer sees the values.
* Every set is a complete test of its own: the untimed runs, the comparison, the check on the comparison, and the timed runs. Every variant gets a new plan for every set, so a plan that was compiled for one value is not used for another. There are two exceptions. A stored procedure that a variant calls uses the plan that it has in the cache. And with a parameter sensitive plan (SQL Server 2022 and later, compatibility level 160 and higher), SQL Server keeps one plan for each range of row counts, and values in the same range share it, as they do in production. A plan that was in the cache before the test is used too.
* Values are text that converts to the data type. Write dates and times as `2026-12-31 23:59:59.123`, and binary as `0x01AB`. Text and binary that do not fit in the type are refused. A number with too many decimals is rounded, as SQL Server does.
* An alias type of the calling database works. Table types, `OUTPUT` and cursor parameters are not supported.
* A variant that fails for one set still runs for the others. If the original fails for a set, every variant has `error` for that set, and the other sets still run.
* A plan guide for the text of a variant is not used, because every set needs a text of its own, and a message says so.
* At the end there is a message for each rewrite: `Variant 2 returned the same rows for all 7 sets.` or `Variant 2 did not return the same rows for 2 of 7 sets: 3, 5.` The numbers are the ones in the `set_id` column. Sets that could not be compared are not counted, and are listed.

The first result set then has one row for each variant and set, ordered by `variant_id` and `set_id`, and three more columns. The second one has `set_id` after `variant_name`.

| Column | What it is |
| --- | --- |
| set_id | the number of the set: 1, 2, 3, in the order of the `set_id` in `#parameter_sets`, and then the found ones |
| parameter_set | the name and the values of the set, each value cut to 100 characters: `supplied 1: @owner = 22656, @since = NULL` |
| estimated_rows | after `result_rows`: how many rows the optimizer expected the statement to return, from the plan of the last timed run; NULL when there is no plan, or the variant has more than one statement |

### Finding values to test

A rewrite can be right and fast for one value of a parameter, and slow for another. The procedure can look for the values that are worth a test. Name a column that the parameter is compared to in `find_values_in`:

```sql
CREATE TABLE
    #parameters
(
    parameter_name sysname NOT NULL,
    data_type nvarchar(256) NOT NULL,
    find_values_in nvarchar(1000) NULL
);

INSERT INTO
    #parameters
(
    parameter_name,
    data_type,
    find_values_in
)
VALUES
    (N'@owner', N'integer', N'StackOverflow2013.dbo.Posts.OwnerUserId');
```

The name is `table.column`, with a schema and a database in front if you want. Put brackets around a part that has a dot or a space in it. The procedure reads the statistics that start with that column (the ones without a filter, with the highest sample) and picks these values, each one once:

| picked | value |
|--------|-------|
| above the last histogram step | the value over the highest one in the histogram that has the most rows. New rows in a table with an ascending key are here, and the optimizer often expects far fewer rows than there are |
| above the last histogram step, not in the table | when the table has no such rows: a made-up value just above it. Not for `uniqueidentifier`, `time` and `binary` columns, or when the type has no higher value |
| below the first histogram step | the same at the other end, only when the table has such rows |
| most common | the histogram step with the most equal rows |
| rare | the step with the fewest, whose value is still in the table |
| NULL | when the column allows NULL |

Each value makes a set with a value for every parameter. The other parameters get theirs from a real row that has the picked value, when their columns are in the same table. Otherwise they get their most common value. A parameter without a `find_values_in` gets its value from your first set in `#parameter_sets`. Sets with the same values are one set. Your own sets come first.

The last result set shows what was found, and is only there when a parameter has a `find_values_in`:

| column | description |
|--------|-------------|
| set_id | the set that the value is in; two values can share one |
| parameter_name, parameter_value, picked | the value, as text, and why it was picked |
| column_name | the `find_values_in` of the parameter |
| statistics_name, statistics_updated, rows_modified_since | the statistics that were read, when they were updated, and the changes to the column since then |
| first_histogram_step, last_histogram_step | the lowest and the highest value in the histogram |
| estimated_rows | the rows that the optimizer expects for `column = value`, from a plan that was compiled for this value; NULL when the login can't read the plan cache |
| actual_rows | the rows there are |

* A column with no statistics, or only filtered ones, gets its most common and a rare value from the table itself, and a message says so. For a table of over a million rows they come from a sample. The same goes for SQL Server 2016 before SP1 CU2, which has no `sys.dm_db_stats_histogram`.
* The procedure never updates or creates statistics itself, but SQL Server can: the first query that filters on a column with stale statistics updates them, when auto update is on. The histogram is read before that. The estimates and your variants can then use the new statistics, and a message says that they changed. To keep them, create the statistics with `NORECOMPUTE` on your test copy.
* Without an index on the column, each parameter takes several scans of its table.
* You need `SELECT` permission on the columns.

## Example

Does the rewrite of a `NOT IN` into a `NOT EXISTS` return the same rows, and is it faster? Run this in the database you want to test, with the procedure installed in `master` (or in that database):

```sql
CREATE TABLE
    #variants
(
    variant_id integer NOT NULL,
    variant_name nvarchar(100) NOT NULL,
    variant_sql nvarchar(max) NOT NULL
);

INSERT INTO
    #variants
(
    variant_id,
    variant_name,
    variant_sql
)
VALUES
(
    1,
    N'original: NOT IN',
    N'
SELECT
    u.Id,
    u.DisplayName
FROM dbo.Users AS u
WHERE u.Id NOT IN
(
    SELECT
        p.OwnerUserId
    FROM dbo.Posts AS p
    WHERE p.OwnerUserId IS NOT NULL
);'
),
(
    2,
    N'rewrite: NOT EXISTS',
    N'
SELECT
    u.Id,
    u.DisplayName
FROM dbo.Users AS u
WHERE NOT EXISTS
(
    SELECT
        1/0
    FROM dbo.Posts AS p
    WHERE p.OwnerUserId = u.Id
);'
);

EXECUTE dbo.sp_CompareQueryVariants
    @runs = 3;
```

If the original uses a temp table, the procedure can't work out the columns of its results, so list them:

```sql
EXECUTE dbo.sp_CompareQueryVariants
    @result_columns = N'Id integer NULL, DisplayName nvarchar(40) NULL';
```

List the types that the query returns. The original's rows are converted to the listed types without a message, so a narrower type hides differences: with `integer` for a column that returns 1.5, a rewrite that returns 1 matches. `decimal` without a length is `decimal(18, 0)`, which drops the decimals.

If the original can be described and the list has other types, the procedure uses the original's own types and prints a message that names the columns. A `json` or `vector` column in the list stays when the original's column is described as `nvarchar(max)` or `varchar(max)` (see "json and vector with a client that does not know them"). The list also stays when the original's own types do not fit in a table, and `type_differences` says so. `text`, `ntext`, `image` and `rowversion` can't be used in a list that stays: use `varchar(max)`, `nvarchar(max)`, `varbinary(max)` and `binary(8)`.

## Output

The first result set has one row per variant, in `variant_id` order (the timed runs come in a second result set: see "The timed runs"):

| column               | description                                                                                                                     |
|----------------------|---------------------------------------------------------------------------------------------------------------------------------|
| variant_id           | the variant_id from `#variants`                                                                                                 |
| variant_name         | the variant_name from `#variants`                                                                                               |
| results_match        | `original` for the original; `yes` if the results and their types are identical to the original's; `types differ` if the values match but the types do not; `order differs` if the rows match but not in order (only with `@check_order = 1`); `NO` if the values differ; `error` if the variant failed, or its rows do not fit the original's columns (see `type_differences` for the second); `untrusted` if the check on the comparison failed |
| types_match          | `original` for the original; `yes`, `NO` or `not checked`: see "The check on the types"                                           |
| type_differences     | the columns whose types differ, or why the types were not checked, or that the original's own types were not                    |
| control_caught       | `yes`, `NO` or `could not run`: see above                                                                                       |
| original_repeats     | `yes`, `NO` or `not checked`: see "Does the original return the same rows twice?"                                                |
| result_rows          | rows the untimed run returned                                                                                                   |
| missing_rows         | distinct rows in the original that are not in the variant                                                                       |
| extra_rows           | distinct rows in the variant that are not in the original                                                                       |
| counts_differ        | distinct rows of the original that appear a different number of times in the variant, or not at all, which finds duplicates; a row that only the variant has is in `extra_rows` |
| difference_summary   | what the difference is, in words, when `results_match` is `NO` or `order differs`; NULL otherwise: see "What the difference is" |
| difference_sample    | a few of the rows that differ, as JSON; NULL when `difference_summary` is                                                       |
| order_matches        | `original` for the original; `yes`, `NO` or `not checked`: see "The check on the order"                                         |
| cpu_ms_avg, cpu_ms_min, cpu_ms_median, cpu_ms_max | CPU time of the timed runs, in whole milliseconds per run: see "Where the times come from"        |
| duration_ms_avg, duration_ms_min, duration_ms_median, duration_ms_max | elapsed time of the timed runs, in milliseconds: see "Where the times come from" |
| duration_vs_original | average elapsed time divided by the original's; under 1 is faster; closer to 1 than for the queries alone when the result is large |
| memory_granted_mb, memory_used_mb | highest memory grant of the timed runs, and the highest part of one that was used; NULL when the variant is not in the plan cache |
| dop, threads         | highest degree of parallelism, and number of parallel threads used, of the timed runs; `threads` is 0 for a serial plan |
| top_waits            | the three largest waits, as an average for each timed run, for example `CXPACKET 1204 ms, IO_COMPLETION 310 ms`; NULL when there were none |
| query_plan           | the plan after the last timed run |
| plan_type            | `actual`, `estimated`, or why there is no plan, for example `none: OPTION(RECOMPILE)`, `none: too deep for xml` or `none: not in the plan cache` |
| error_message        | the error, when `results_match` is `error`                                                                                      |

To get the actual plan of every variant, use SQL Server 2019 or later, with `LAST_QUERY_PLAN_STATS` on in the database. The procedure does not turn it on: `ALTER DATABASE SCOPED CONFIGURATION SET LAST_QUERY_PLAN_STATS = ON;`

With the setting off, SQL Server 2022 and later can still keep the actual plan of some queries. Some variants can then have `actual`, and others in the same call `estimated`.

## What the difference is

When a rewrite gets `NO` or `order differs`, two columns say what is different, with the column names of the original (`column 2` for one without a name, and `Score (column 3)` when a name is there twice):

* `difference_summary` has the number of distinct rows that are missing and extra, and, where it can be found, the columns to look at: `12 rows missing, 12 extra. All rows match if you ignore Score.` For duplicates it says how many rows come back a different number of times, and for the order the first row that is in another place.
* `difference_sample` has at most three missing and three extra rows, as JSON: `[{"side":"missing","Id":2,"Score":20},{"side":"extra","Id":2,"Score":21}]`. When columns were named, both sides are sorted by the other columns, so a missing row and its extra partner are usually at the same place. For duplicates each row has `original_copies` and `variant_copies`, and for the order you get the row at that place on both sides. Values are cut to 100 characters, and binary is shown as hex.

The columns are not looked for when more than 100,000 rows are missing or extra, when the result has more than 100 columns, or when the number of rows differs too. The summary says so. If the difference can't be described, the summary has the reason, and the `NO` stays.

## The timed runs

The second result set has one row for each timed run of each variant that did not fail, ordered by variant and run. The untimed run is not in it.

| column            | description                                                                                       |
|-------------------|---------------------------------------------------------------------------------------------------|
| variant_id        | the variant_id from `#variants`                                                                   |
| variant_name      | the variant_name from `#variants`                                                                 |
| run               | the number of the round                                                                           |
| run_order         | when it ran: 1 is the first timed run of the whole test                                           |
| cpu_ms            | CPU time of the run                                                                               |
| duration_ms       | elapsed time of the run                                                                           |
| memory_granted_mb, memory_used_mb, dop, threads | the same as in the first result set, for the run                    |
| top_waits         | the three largest waits of the run of a millisecond or more, and every lock wait (`LCK_*`); NULL when there were none |

A variant with more than one statement gets the sum of their times, and the highest grant, DOP and threads.

The waits are the difference in `sys.dm_exec_session_wait_stats` for the procedure's own session, right before and after the run. A lock wait in one run and not in the others came from outside: another session was in the way. The time of a run like that is not worth comparing, so run the test again.

Notes on the waits:

* The waits are in milliseconds, never a percentage of the duration. A parallel query waits on every thread at once, so `CXPACKET` and `CXCONSUMER` can add up to more than the elapsed time.
* A wait that did not add up to a whole millisecond in a run is not shown. Idle and background types (`XE_*`, `BROKER_*`, `SQLTRACE_*`, `QDS_*`, `WAIT_XTP_*`, `SLEEP_SYSTEMTASK` and a few like them) are left out. `SLEEP_TASK` is not left out, because a query can wait on it, for example in a batch mode sort that spills. `ASYNC_NETWORK_IO` is not left out, but the rows go to a temp table, so it should not appear, and `WAITFOR` is not left out either, because a variant can use it.
* The procedure's own work between the two reads (the `TRUNCATE` of the capture table, the `INSERT` into the temp table, and the DMV reads themselves) adds a few small waits, such as `MEMORY_ALLOCATION_EXT` or `SOS_SCHEDULER_YIELD`. They are the same for every variant, so compare the variants to each other, and look at the large waits.
* Microsoft documents `VIEW SERVER STATE` (`VIEW SERVER PERFORMANCE STATE` on SQL Server 2022 and later) for `sys.dm_exec_session_wait_stats`. The read is wrapped in `TRY ... CATCH`: if it fails, `top_waits` is NULL, a message says why, and the comparison and the timings are not affected. (On SQL Server 2016 and 2022 a login with that permission denied could still read its own session's waits, which is all the procedure reads, so in practice the message is a safety net.)
* `@check_waits = 0` skips the reads, and `top_waits` is NULL.

## Notes

* Every variant runs in the database you call the procedure from, at the compatibility level of that database, even when the procedure is installed in `master`. The exception is a session with an application role: it can't run `USE`, so its variants run at the level of the database that holds the procedure, and a message says so. Call it as `dbo.sp_CompareQueryVariants`. A call as `master.dbo.sp_CompareQueryVariants` runs every variant in `master`.
* If the database you call it from has its own `dbo.sp_CompareQueryVariants`, that one runs, not the one in `master`. On a copy where other people or agents can create procedures, check for one before you trust the results.
* Columns are compared by position, not by name, and the order of the rows does not count unless you set `@check_order = 1`.
* A variant's columns are converted to the types of the original's columns when its rows are captured, so a narrower type could hide a difference (1.5 stored as 1). The procedure checks the types itself: see "The check on the types" above. A variant it can't describe is reported as `not checked`, and its answer comes from the values alone.
* A variant that fails is reported with its error, and the others still run. If the original fails, the procedure stops with that error.
* Each variant has to be a single statement that returns one result set. The procedure reads the results with `INSERT ... EXECUTE`, so a variant that does `INSERT ... EXECUTE` itself fails.
* A variant that calls procedures has fewer nesting levels left than when you run it yourself: SQL Server allows 32, and the procedure uses a few of them.
* Don't compare statements that change data, such as `DELETE ... OUTPUT`: nothing is undone between the runs, so every run after the first works on changed data, and both the answer and the times are wrong.
* A stored procedure that sets the `SNAPSHOT` isolation level inside itself fails as a variant (error 3951), because `INSERT ... EXECUTE` has already opened a transaction.
* Don't call it inside a transaction. A variant that errors rolls the transaction back, and the procedure's work tables with it, so the procedure refuses to run when `@@TRANCOUNT` is above zero.
* Every `variant_id` in `#variants` has to be filled in, an integer, and different from the others. The lowest one is the original. A column of another type works when every value in it is an integer.
* A NULL `variant_name` is reported as an empty name.
* CPU time is in whole milliseconds, and the clock may tick in steps of 15.6 ms when the times come from it, so a very fast query can still show 0, and `duration_vs_original` is NULL when the original's average is 0.
* A variant that returns two result sets of the same shape gets them merged by `INSERT ... EXECUTE`. Return one result set.
* The procedure stops with an error when `@result_columns` cannot build the capture tables (a typo in a type, an empty list) or has a `NOT NULL` column.
* The rows have to fit in a table: up to 1,023 columns, and about 8,060 bytes in a row. Wide `char`, `nchar` and `binary` columns count in full, so a join of two tables with such columns can be too wide. The comparison has the same row limit and adds a length to each string, so a query with some 280 string columns or more can be captured and then fail to compare: `control_caught` is `NO`. Return fewer or narrower columns.
* A query that ends in `FOR JSON` or `FOR XML` cannot be captured, because it does not return a normal result set. For `FOR JSON`, wrap it so the JSON comes back as a column: `SELECT j = (SELECT ... FOR JSON PATH);`.
* The procedure needs a database at compatibility level 110 or higher. At level 100 it fails when you install it.
* The procedure turns `IMPLICIT_TRANSACTIONS` off for its own run, and your session's setting comes back when it finishes.
* The variants run with `ROWCOUNT 0`, `TEXTSIZE -1`, `STATISTICS PROFILE OFF`, `ANSI_PADDING ON`, `ANSI_WARNINGS ON`, `CONCAT_NULL_YIELDS_NULL ON` and `NUMERIC_ROUNDABORT OFF`, whatever your session has, and your session's settings come back when the procedure finishes.
* The procedure works on SQL Server 2016 and later.

## Tests

See [tests/README.md](tests/README.md). The harness runs in the SQL Tests workflow on SQL Server 2017 through 2025.
