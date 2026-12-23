# sp_CompareQueryVariants Tests

`sp_CompareQueryVariants` runs a query and its rewrites and says whether the rewrites return the same results. The bug that matters is a wrong `yes` in `results_match`: someone ships a rewrite that returns different data. So the cases here try to make the procedure say `yes` when it should not, and check that a real match still says `yes`.

**Run the suite before and after any change to `sp_CompareQueryVariants.sql`.**

```
python run_tests.py --server SQL2022 --password <sa password>
```

The procedure has to be installed in `master`, as the SQL Tests workflow leaves it. The harness needs only Python's standard library and a `sqlcmd`. `SQLCMD_BIN` names the binary (default `sqlcmd`) and `SQLCMD_CONN_ARGS` holds extra connection arguments, such as `-C -N disable`. `--only` runs the cases whose name contains the text, and `--verbose` prints every passing assertion.

## What is here

| File | What it does |
| --- | --- |
| `run_tests.py` | Creates a scratch database (`cqv_test_db`), runs each case from it, asserts on the rows the procedure returns, and drops the database even when a case fails. |

## Cases

Each case builds `#variants`, runs the procedure, and asserts on its output.

| Case | What it asserts |
| --- | --- |
| identical variant | `yes`, with no missing, extra or differing rows |
| whitespace-only variant | `yes` |
| variant missing one row | `NO` |
| variant with one extra duplicate row | `NO`, found by `counts_differ` while `missing_rows` and `extra_rows` stay 0 |
| differs only in case | `NO` |
| differs only in a trailing space | `NO` |
| differs only in a numeric value | `NO` |
| a variant that errors | the error is reported, and a later variant still runs and matches |
| original that uses a temp table | with `@result_columns`, matches and mismatches are reported; without it, the procedure refuses and says to pass the columns |
| positive control | `control_caught` is `yes` in every row of every case that returns rows (a removed row, an added duplicate row, and a changed value are each reported as different) |
| original with zero rows | `control_caught` is `could not run`, an empty variant matches, a variant with a row does not |
| medians | present for CPU and elapsed time, and between the minimum and maximum |
| CPU time | non-zero for a CPU-heavy variant |
| waits | `top_waits` has the `WAITFOR` of a variant; with `@check_waits = 0` it is NULL |
| database context | a variant that reads a table that exists only in the calling database runs, and `DB_NAME()` in a variant is the calling database |
| level: a calling database at 120, with the procedure in `master` | variants and the original run and are described at 120: `STRING_SPLIT` is refused, and `datetime` against `datetime2` follows the old rule; a database at the server's level gets the server's |
| level: other callers | `master`, `tempdb`, a database name with a space, a quote and `]`, the procedure in the database itself, a user without login, an application role (which gets a message, because it can't run `USE`) |
| level: a variant with its own `USE`, and one that reads the caller's temp table | both run as written |
| decimal 1.5 against an integer, a wider type, a different decimal scale | `results_match` is `types differ` (never `yes`), `types_match` is `NO`, and `type_differences` names the column and both types |
| different values and different types | stays `NO` |
| a variant that can't be described (it creates its own temp table) | `types_match` is `not checked`, the reason is in `type_differences`, and `results_match` keeps its answer from the values |
| matching cases | `types_match` is `yes` |
| duplicate lowest `variant_id` | the procedure refuses with a message |
| NULL `variant_name` | the run completes and reports the rows |
| called inside a transaction | the procedure refuses with a message |
| `datetimeoffset` with the same moment and a different offset, `varbinary` with a trailing zero byte | `NO` |
| a `rowversion` column in the original | runs and matches itself |
| Polish collation `varchar` against its ASCII-folded text | `NO` (the characters survive the capture) |
| `ANSI_PADDING OFF` in the caller's session | runs, and a trailing space still counts |
| an original with only NULLs | `control_caught` is `could not run` |
| `numeric` against `decimal`, described, from `@result_columns` and inside `sql_variant` | the same precision and scale is `yes`; another scale is not |
| `json` and `vector` rewrites (SQL Server 2025, skipped elsewhere) | equal values are `yes`, different ones `NO`, vectors that differ past 8 digits included; `control_caught` is `yes` |
| `json` without `@result_columns` | the procedure stops and says to pass the column as `json` (the harness's `sqlcmd` is not told about the type) |
| short string columns (`varchar`, `char`, `nvarchar`, `nchar`, `sysname`) | case, accent, trailing space, and NULL against the empty string are each `NO` |
| full-length and over-4000 string columns | a change to only the last character is `NO` |
| UTF-8 `varchar` full of 4-byte characters (SQL Server 2019 and later, skipped elsewhere) | equal is `yes`, another last character `NO` |
| an original that returns other rows when it runs again (`NEWID()`, more copies of a row, new rows) | `original_repeats` is `NO` and a message says so; `yes` for one that repeats, `not checked` when the comparison fails |
| `@result_columns` with other types than the original's (narrower, `decimal` without a length, longer, another number of columns, another code page) | the original's own types are used and a message names the columns; a rewrite with other values is never `yes`, a copy is `yes`; a list that differs only in names stays; `json` and `vector` stay (SQL Server 2025) |
| `@result_columns` when the original can't be described, or its types do not fit in a table | the list is used, and `type_differences` says that the types were not checked |
| a rewrite whose rows do not fit the original's columns | `error`, with `types_match` `NO` and the columns in `type_differences` |
| `text`, `ntext`, `image`, `rowversion` in `@result_columns` | the procedure stops and names the type to use, or replaces it when the original can be described |
| `datetimeoffset` in a `sql_variant` with another offset | `NO` |
| an original too wide, or with too many columns, for a table | the message does not name `@result_columns` |
| diff: one value, one or two columns, all columns, case, a trailing space, NULL against the empty string, swapped values | `difference_summary` names the columns, and `difference_sample` has the missing and the extra rows |
| diff: only missing or extra rows, duplicates, another number of rows, another order | the summary says just that, and the sample shows the rows |
| diff: columns without a name, with the same name, with `]`, quotes or a dot in it, named `side`, or from `@result_columns` | the names in both columns are right |
| diff: `varchar(max)`, `xml`, `sql_variant`, `varbinary`, `float`, `geometry` | each is shown as text, cut to 100 characters, and binary as hex |
| diff: more than 100 columns, more than 100,000 rows | the counts and a sample, and the summary says that the columns were not looked for |
| diff: an error while the difference is described | `results_match` stays `NO`, and the summary has the reason |
| session: `ROWCOUNT`, `TEXTSIZE`, `ANSI_WARNINGS`, `CONCAT_NULL_YIELDS_NULL`, `NUMERIC_ROUNDABORT` and `STATISTICS PROFILE` in the caller's session | the comparison is right whatever they are, and the session has its own values back after the run |
| session: a `variant_id` that is not an integer (1.5, 3000000000, text, an empty string) | the procedure refuses with a message; '1' and '01' are the same id |
| session: a `bigint`, `smallint`, `decimal` or string `variant_id` column with integers in it | runs, and 2 comes before 10 |
| session: `SLEEP_TASK` | not in the list of idle waits, and not in the output of a plain query |
| session: `@debug = 1` with 150 columns | every statement is printed whole, and a long line is cut after a comma |
| session: `@help = 1` from another database, and with the procedure in two schemas (in `cqv_test_session`) | each parameter is listed once |
| params: sets of values (in `cqv_test_params`) | one row for each variant and set; a rewrite that is wrong for one set is `NO` there only; a set without rows; values of 13 types and NULL arrive as they are; a common and a rare value of a skewed column each get their own plan and `estimated_rows` |
| params: failures | a variant that fails for one set runs in the others; an original that fails, in an untimed or a timed run, only takes its own set; a plan guide is not used, with a message |
| params: input errors, and no `#parameters` | each error has its message and nothing runs; the column names are the old ones without `#parameters` |
| runs: text that is not closed, or ends in a comment | the error message does not have the tag, and the comment does not hide it |
| runs: the rest (in `cqv_test_runs`, with a table of its own) | a parallel and a serial variant have times from the plan cache, a grant, DOP, threads and a plan (an actual one on SQL Server 2019 and later); every pass of a loop counts; `OPTION(RECOMPILE)` and `WAITFOR` send all times to the clock with a message; a lock of another session is in the run that had it; a variant that fails in its second timed run is an error and the others go on; 3 variants in 4 rounds run in the right order; a one-row lookup and a query under `PARAMETERIZATION FORCED` get their times from the parameterized plan, but not when another session runs it at the same moment; a plan too deep for xml; a plan guide still applies; `@check_waits = 0`; a login without `VIEW SERVER STATE` |
| find: the picked values (in `cqv_test_find`), for `integer`, `bigint`, `decimal`, `date`, `datetime2`, `varchar`, `nvarchar` and `uniqueidentifier` columns | the value above the last step and the one below the first, with their estimated and real rows; a made-up value when there are no rows above; the most common one, a rare one, and NULL only when the column allows it |
| find: the sets | the second parameter comes from the row that has the first value, or is its most common value; equal sets are one set; the caller's sets come first |
| find: no statistics, only filtered ones, an empty table, another database, a name with a space, a dot, a quote and a bracket | values from the table and a message, or a message and no run |
| find: a wrong name or type, a login that may not read the table, the column, the database or the plan cache | the procedure stops with a message; without the plan cache only `estimated_rows` is NULL |
| find: statistics that SQL Server updates during the test | a message says so |
| `@help = 1` and the version outputs | help works and describes the result columns, `@version` comes back |
| no cache clearing | the procedure source has no `DBCC DROPCLEANBUFFERS`, `FREEPROCCACHE` and the like |

## Does the harness catch a broken comparison?

Break the comparison in a scratch copy of the procedure, install it in `master`, and run the harness: the matching cases have to fail. Breaks that were tried:

* Make the count of each distinct row (the third statement of `@compare_sql`) always return 0: `control_caught` becomes `NO`, every `results_match` becomes `untrusted`, and the match and duplicate-row cases fail.
* Replace `COLLATE Latin1_General_100_BIN2` with a case-insensitive collation: the case-only variant reports `yes`, and its case fails.
* Multiply `DATALENGTH` by 0: the trailing-space variant reports `yes`, and its case fails.
* Make the type comparison never find a difference (`ot.system_type_name <> vt.system_type_name` replaced by `1 = 0`): the decimal 1.5 variant reports `results_match = yes`, and its case fails.
* Leave the first column out of the compare list: `control_caught` becomes `NO` and every `results_match` becomes `untrusted`, because the changed-value check no longer sees its change.

Reinstall the real procedure afterward.
