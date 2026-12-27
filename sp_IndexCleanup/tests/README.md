# sp_IndexCleanup Tests

Two kinds of thing live here: an automated suite that asserts, and fixture
scripts that set up realistic scenarios for you to inspect by hand.

**Run the automated suite before and after any change to `sp_IndexCleanup.sql`.**
Compiling proves nothing about behavior. The procedure's whole output is
generated DDL, and a script that looks right but cannot execute is worse than no
script at all -- the paired `DISABLE` still runs.

## Automated

| Script | What it does |
| --- | --- |
| `run_tests.py` | Runs `adversarial_test.sql`, parses the output and checks it by rule group. It also builds scratch databases for the groups that need their own. Group 28 covers the ways to write a hint and the plans that name an index. Group 29 covers names that differ by case only, in a case-sensitive database (the server has to be case-insensitive for the old bugs to show), and a login that cannot see filters. |
| `adversarial_test.sql` | Builds synthetic `test_ic_*` tables covering unique constraints, sort directions, filters, include merges, indexed views, heaps, and rule interactions. Self-cleaning. Driven by `run_tests.py`; run it directly only to eyeball output. |
| `fixture_cases_test.py` | Drives `fixtures_more_dupe_indexes.sql` and asserts the `Expected:` comments in it -- cases 1 through 8d -- against the real `Users` table. **Also executes every generated MERGE/DISABLE script** inside a rolled-back transaction. ~2 minutes. |
| `rule_coverage_test.py` | Synthetic fixtures in `Crap`, `CrapA`, `CrapB` and the `ic_win_*` scratch databases (Group A-Window). Covers Rule 1 (or the uptime guard, see below) and the `@min_reads`/`@min_writes` screen. Also covers scripts that succeed but are wrong, the multi-database loop, script generation, compression and the per-database usage window. Fast. Its Group P (`coverage_cases.py`) runs every printed script in a scratch database and checks that each index is still covered. |
| `no_access_test.py` | Creates a login with no user-database access and asserts the `HAS_DBACCESS` preflight returns instead of spinning at 100% CPU forever (PerformanceMonitor #915). Also asserts a plain user without SELECT on `sys.sql_expression_dependencies` still gets analyzed, with only UDF detection skipped (#1002). Drops the login and scratch database afterward. |

```
cd sp_IndexCleanup/tests
python run_tests.py --server SQL2022
python fixture_cases_test.py --server SQL2022
python rule_coverage_test.py --server SQL2022
python no_access_test.py --server SQL2022
```

All take `--server` and `--password` (default `SQL2022` / the standard local sa
password). Expect `345` or `346`, `30`, `185`, and `10` passed. `rule_coverage_test.py`
asserts `182` on a server up more than 7 days, where Group A checks Rule 1
instead of the uptime guard (see below).

### The execute check is the one that earns its keep

`fixture_cases_test.py` runs every generated script for real, each in its own
`BEGIN TRANSACTION ... ROLLBACK`. That is not belt-and-braces -- it is the check
that catches this procedure's characteristic bug.

Every defect found in it so far has had the same shape: **a merge script that
cannot execute, paired with a `DISABLE` that can**, so the loser's covering
column disappears with nothing absorbing it. Compiling does not catch it. Reading
the output does not catch it. Only running the script does.

Pointed at the build from before those fixes, this suite goes red on exactly
those bugs, including `Msg 1907 - Cannot recreate index ... does not match the
constraint being enforced by the existing index` surfacing purely from the
execute check. `SET PARSEONLY ON` would sail straight past it: 1907 is a semantic
error, not a syntax one.

### Uptime guard: unused-index detection cannot run on a fresh instance

`sp_IndexCleanup` auto-enables `@dedupe_only` when server uptime is <= 7 days,
which skips Rule 1 entirely. That is deliberate -- usage stats are meaningless on
a just-restarted server -- and it is not overridable by parameter.

The practical consequence: **on a freshly restarted instance, unused-index
detection will look broken when it is not.** Run with `@debug = 1` and you will
see the procedure say so: `Server uptime is less than 7 days. Automatically
enabling @dedupe_only mode.` Check that before concluding Rule 1 is broken.

`rule_coverage_test.py` handles this by asserting whichever is true: on a
long-uptime instance it asserts Rule 1 flags the unused index; on a fresh one it
asserts the guard fired and suppressed it. It never silently skips, and it proves
the index was analyzed and genuinely has zero reads first, so the absence of an
`Unused Index` row means the guard, not an invisible index.

The guard is per database as well as per server: a database restored or created 7
days ago or less skips Rule 1 whatever the server uptime. Group `A-Window` covers
that on any instance. It installs a scratch copy of the procedure
(`sp_IndexCleanup_zz_window`) with the server start pinned 12 days and 23.5 hours back and each
scratch database's `create_date` moved back, then builds `ic_win_*` databases,
backs one up to the default backup directory and restores it under a new name and
over an existing one. Everything it creates is dropped, backup file included.

### CI

All four runners run in CI on every 2017/2019/2022/2025 container. They run for every
pull request into `main`. A pull request into `dev` runs them only when it
changes a file in `sp_IndexCleanup/` (not Markdown), `Install-All/`,
`.github/sql/`, or the workflow file. Three of them
(`run_tests.py`, `fixture_cases_test.py`, `no_access_test.py`) need a
`StackOverflow2013` with a `Users` table, which the containers do not have, so CI
first builds a faithful-schema synthetic one from `fixture_stackoverflow2013.sql`
(exact Users columns, clustered PK, the `DropIndexes` helper, ~500k varied rows).
Real values are not needed: the harness forces its index reads and every rule is
structural.

`rule_coverage_test.py` creates its own scratch `Crap`/`CrapA`/`CrapB`
databases. It used to assume `Crap` already existed -- true on a long-lived box
where it persists between runs, false on a fresh CI container -- and the missing
database failed silently (the `-d Crap` connection error is Msg 4060, Level 11,
below the Level-16 error check). It now creates `Crap` if absent and treats Msg
4060/911 as fatal, so it runs cleanly on a fresh instance.

## Fixtures (manual)

These build indexes on the real `StackOverflow2013.dbo.Users` table (~2.4M rows),
so unlike the synthetic suite they exercise real data distribution and sizes.

| Script | What it does |
| --- | --- |
| `fixtures_dupe_indexes.sql` | ~24 indexes covering duplicates, subsets, sort directions, filters, mergeable includes, and deliberately unused indexes. |
| `generate_index_reads.sql` | Drives ~100 reads through each of the above so usage stats exist. ~2 minutes. |
| `fixtures_more_dupe_indexes.sql` | Numbered cases 1-8d, each annotated with its expected behavior. The only fixtures covering unique **constraints** (7a/7b/7c) next to unique **indexes** (3, 5). Self-contained: builds, generates reads, and runs the procedure. |
| `manual_test_runs.sql` | Assorted invocations -- scoping, filters, `@dedupe_only`, `@help`. |

Order for the first set:

```
fixtures_dupe_indexes.sql  ->  generate_index_reads.sql  ->  manual_test_runs.sql
```

`fixtures_more_dupe_indexes.sql` stands alone.

### Prerequisites

- A **scratch** `StackOverflow2013`. Both fixture scripts begin with
  `EXECUTE dbo.DropIndexes`, which drops every nonclustered index in the
  database. Do not point them at anything you care about.
- A `dbo.DropIndexes` helper procedure in that database.
- `fixtures_more_dupe_indexes.sql` adds three unique constraints
  (`uq_test_c1`/`c2`/`c3`). `DropIndexes` does not remove constraints -- drop
  them explicitly with `ALTER TABLE dbo.Users DROP CONSTRAINT ...` when
  cleaning up.

### The `Expected:` comments are the specification

They are not decoration. Two of them caught bugs that shipped, that compiled
cleanly, and that the automated suite did not cover:

- **Case 7c** -- the procedure emitted a merge into a unique *constraint*:
  `CREATE INDEX ... WITH (DROP_EXISTING = ON)` against a constraint-backed
  index, which SQL Server refuses with **Msg 1907**. The paired `DISABLE` of
  `ix_c3` ran fine, so the net effect was losing an index whose include nothing
  absorbed.
- **Case 3** -- `ix_test_5` was disabled with `uq_test_1` as its target, but
  nothing merged `ix_test_5`'s include into it, so `LastAccessDate` coverage
  vanished. A plain unique *index* does accept `DROP_EXISTING` with an added
  `INCLUDE` (unlike a constraint), so the merge is legal and now happens.

Both were found by diffing output against these comments by hand. They are now
asserted automatically by `fixture_cases_test.py`, so a regression against either
fails a test rather than waiting to be noticed.

## Verifying a change

The technique that catches regressions is a **baseline diff**: identical
database state, two builds, compare output.

```
git show <base>:sp_IndexCleanup/sp_IndexCleanup.sql > /tmp/base.sql
```

Build fixtures once, generate reads once, then install each build in turn and
capture output. Normalize the `run date:` stamp before diffing, and compare rows
as a set -- a removed row shifts every line after it and makes a positional diff
useless.

Then ask of every difference: intended, or a regression? A change with no
explanation is the finding.

Finally, for anything that alters generated DDL: **execute the generated script**
against the fixture and confirm the result. That is the check that distinguishes
a script that reads correctly from one that runs.
