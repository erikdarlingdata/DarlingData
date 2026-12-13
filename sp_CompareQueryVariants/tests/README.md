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
| positive control | `control_caught` is `yes` in every row of every case that returns rows |
| original with zero rows | `control_caught` is `could not run`, an empty variant matches, a variant with a row does not |
| medians | present for CPU and elapsed time, and between the minimum and maximum |
| CPU time | non-zero for a CPU-heavy variant |
| database context | a variant that reads a table that exists only in the calling database runs, and `DB_NAME()` in a variant is the calling database |
| `@help = 1` and the version outputs | help works and describes the result columns, `@version` comes back |
| no cache clearing | the procedure source has no `DBCC DROPCLEANBUFFERS`, `FREEPROCCACHE` and the like |

## Does the harness catch a broken comparison?

Break the comparison in a scratch copy of the procedure, install it in `master`, and run the harness: the matching cases have to fail. Three breaks that were tried:

* Make the count of each distinct row (the third statement of `@compare_sql`) always return 0: `control_caught` becomes `NO`, every `results_match` becomes `untrusted`, and the match and duplicate-row cases fail.
* Replace `COLLATE Latin1_General_100_BIN2` with a case-insensitive collation: the case-only variant reports `yes`, and its case fails.
* Multiply `DATALENGTH` by 0: the trailing-space variant reports `yes`, and its case fails.

Reinstall the real procedure afterward.
