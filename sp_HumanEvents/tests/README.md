# sp_HumanEvents Tests

`sp_HumanEvents` builds an Extended Events session out of dynamic SQL, samples
events for `@seconds_sample` seconds, then shreds and returns what it captured.
Event types it understands (confirmed against the validation list in the proc):

| Category | Accepted `@event_type` spellings | Events the session adds (SQL 2022) |
| --- | --- | --- |
| query | `query`, `queries` | `module_end`, `rpc_completed`, `sp_statement_completed`, `sql_statement_completed`, `query_post_execution_showplan` (unless `@skip_plans = 1`) |
| waits | `waits`, `wait` | `wait_completed` (2014+) / `wait_info` (2012) |
| blocking | `blocking`, `locking`, `block`, `blocks`, `lock`, `locks` | `blocked_process_report` |
| compiles | `compiles`, `compile`, `compilation`, `compilations` | `sql_statement_post_compile` (2017+) or `uncached_sql_batch_statistics` + `sql_statement_recompile` (older); plus `query_parameterization_data` where available |
| recompiles | `recompiles`, `recompile`, `recompilation`, `recompilations` | `sql_statement_post_compile` (2017+) or `sql_statement_recompile` (older) |

**Run the automated suite before and after any change to `sp_HumanEvents.sql`.**
Compiling proves nothing about behavior. This suite catches the proc's
characteristic failure directly: **a generated `CREATE EVENT SESSION` that will
not run** for some event-type / filter-parameter combination on the target
server version.

## The hard problem: don't test live event content

Almost everything `sp_HumanEvents` *returns* depends on **volatile, timing-bound
workload** -- which queries happened to run, which waits happened to fire, which
blocking happened to occur during the few-second sample. Asserting on captured
rows produces a suite that flakes, and a flaky suite is worse than none. So this
harness does **not** assert on captured event rows. It asserts on the thing that
actually breaks when the proc regresses: **whether the dynamic DDL it generates
is valid and is accepted by SQL Server**, plus strict **session hygiene**.

Two levers in the proc make that deterministic and fast, with no slow captures:

- **`@keep_alive = 1`** creates a *permanent* session and `RETURN`s immediately
  -- no `WAITFOR` sample, no drop (the `@keep_alive = 1` branch that `RETURN`s after
  "Session ... created, exiting").
  A session that CREATEs successfully is proof the generated DDL is valid on this
  server version. This is the high-value core.
- **`@debug = 1`** prints the generated `@session_sql` with `PRINT`, in tiles of at
  most 4,000 characters, so the exact DDL can be captured from stdout and inspected.

## Automated

| Script | What it does |
| --- | --- |
| `run_tests.py` | Drives `dbo.sp_HumanEvents` over `sqlcmd`, exercising every accepted `@event_type` and a representative filter matrix with `@keep_alive = 1`, and checks every expectation across its groups. Self-cleaning and idempotent. |

```
cd sp_HumanEvents/tests
python run_tests.py --server SQL2022
```

`--server` and `--password` default to `SQL2022` / the standard local `sa`
password. Expect `0 failed`. The run ends with a `Results: N passed, 0 failed, N total` line. The proc must be installed in `master`
on the target instance (there is a preflight that fails fast if it is not, and a
guard that refuses Azure SQL DB, whose sessions are database-scoped).

The whole run takes over ten minutes. `--part 1/3`, `2/3` or `3/3` runs one third of the groups, with the same setup, cleanup and hygiene checks. CI runs the three parts at the same time, each on its own server. Do not run two parts at once on one server: each drops all `keeper_HumanEvents` sessions. `GROUPS` in `run_tests.py` says which part runs each group, and the run fails if a group is missing from it.

The suite has been run green on **SQL Server 2016, 2022, and 2025** (and the
structural + DDL matrix is version-parameterized for 2017/2019 as well). The
expected event set for each `@event_type` is not hard-coded to a version: the
harness **probes the server** for `sql_statement_post_compile`,
`query_parameterization_data`, and the version number, and computes the expected
events accordingly, so it stays correct whether or not a given build exposes the
newer compile/parameterization events.

### What it covers

**1. Structural / smoke (6).** `@help = 1` returns help text and creates no
session; an invalid `@event_type` is rejected with the proc's validation message
(severity 11) and creates no session -- a bidirectional check that validation
actually fires, not just that valid input works.

**2. DDL-validity matrix -- base (90).** For **each of the 18 accepted
`@event_type` spellings**, the harness runs `@keep_alive = 1` and asserts, five
ways: the call raised no severe SQL error; the proc itself raised no error; a
session with the expected generated name now exists in
`sys.server_event_sessions`; the session carries **exactly** the set of events
that event type is supposed to add (read from the authoritative catalog
`sys.server_event_session_events`, which cannot be truncated and proves SQL
Server actually *accepted* each event); and the session is then dropped and
confirmed gone.

**3. DDL-validity matrix -- filters (60).** Twelve representative
filter-parameter combinations across the categories, each asserted the same five
ways. Between them they exercise `@query_duration_ms`, `@database_name`,
`@requested_memory_mb`, `@client_app_name`, `@client_hostname`, `@username`,
`@session_id = 'sample'` + `@sample_divisor`, `@object_name` (+ `@object_schema`
for the blocking object-id path), `@skip_plans = 1` (asserts the showplan event
is **dropped** -- four events, not five), `@custom_name` (asserts the session
name gains the custom suffix), `@wait_type` as a CSV and as `ALL`,
`@wait_duration_ms`, `@gimme_danger`, and `@blocking_duration_ms`.

**4. Debug-DDL capture (21).** For each of the five categories, `@debug = 1` is
captured and the generated `@session_sql` is asserted to contain
`CREATE EVENT SESSION` plus each event the category adds. (The untruncated
`sys.server_event_session_events` check in groups 2 and 3 is the authoritative
one; this group is a secondary guard, plus a check that `@debug` emits its
diagnostic markers.)

**5. Short live sample (6).** Two event types (`waits`, `query`) are run for real
with `@seconds_sample = 3` and `@keep_alive = 0` -- the full
create / sample / query / drop path. Each asserts no severe error, that the proc
**completed on an empty capture without erroring** (the common failure mode for a
quiet instance), and that the proc **dropped its own throwaway session**: the
global count of `HumanEvents%` / `keeper_HumanEvents%` sessions is snapshotted
before and after the call and must be equal.

**6. Logging-to-table + cleanup (18).** `@keep_alive = 1` with
`@output_database_name` enters an **unbounded** collector loop that creates
permanent tables/views for keeper sessions and harvests into them forever. The
tables are created in the first pass (well under a second), so the harness runs
it with a `sqlcmd` query timeout (`-t`), which sends an attention that cancels
the loop **server-side** (verified: a batch cancelled this way does not keep
running). It then asserts the base table `keeper_HumanEvents_waits` and the three
`HumanEvents_Waits*` views were created, exercises the proc's own `@cleanup = 1`
teardown, and asserts the proc removed the session, tables, and views itself.

A second case repeats this with `@event_type = 'query', @skip_plans = 1`. It
asserts that `keeper_HumanEvents_query` and the `HumanEvents_Queries_np` view
are created, and that `@cleanup = 1` removes them. This is a regression test for
a bug in the view loop. The `#view_check` row for that view used the literal
`HumanEvents_Queries` instead of `HumanEvents_Queries_np`. The step that adds
the schema name then left a stray `_np` outside the brackets, and view creation
failed with Msg 102. Everything is created in and dropped with a throwaway
scratch database (`sp_HumanEvents_test_scratch`).

**7. Session hygiene (2).** Around the whole run, `sys.server_event_sessions` is
diffed and the suite asserts **zero net new sessions**, then confirms nothing
remains after the final sweep. The before/after lists and the diff are printed.

**8. Orphan cleanup (3).** The harness creates two fake running one-shot sessions
and then runs `sp_HumanEvents`. A running one-shot session whose spid is not
running `sp_HumanEvents` is dropped at startup; a running session with no spid in
its name is kept for 10 minutes; and the run raises no severe SQL error.

**9. Blocking logged to a table with a different collation (10).** Real
blocking is logged to a scratch database whose collation differs from master's
(the harness picks CS or CI at run time). Run 1 (`@keep_alive = 1`, cancelled by
the query timeout) creates the `keeper_HumanEvents_blocking` session and table.
Two `sqlcmd` sessions then hold locks on two tables and a third transaction
queues behind both, so one transaction is blocked on two objects. Run 2 is a
pure collector run (`@keep_alive = 0`, which reads the existing session instead
of recreating it) and lasts several passes. The case asserts no severe error
and no Msg 468 (the collation conflict between the staged names and the output
table), that rows were logged, that **both** objects have a blocked row, that
the later passes added no duplicate episode rows, and that the longest blocked
`wait_time` reached the blocked process threshold. Then `@cleanup = 1` and a
check that the scratch database and session are gone. It takes about a minute.

### Session hygiene -- non-negotiable

Extended Events sessions are server-global; a leaked running session is a real
problem. The harness treats that as a first-class requirement:

- `sp_HumanEvents` names its sessions predictably --
  `HumanEvents_<event_type>_<guid>_<spid>` (one-shot) and
  `keeper_HumanEvents_<event_type>[_<custom_name>]` (`@keep_alive = 1`). The
  harness **sweeps both patterns at start** (idempotency: reap anything a prior
  aborted run left) and **in a `finally` block at the end** (so leaks are cleaned
  even when an assertion fails -- verified: a deliberately failing run still left
  zero sessions behind).
- Each `@keep_alive` matrix case **drops its own session immediately** after its
  assertions, so at most one session exists at a time. This is not just tidiness:
  each session reserves a 100 MB ring buffer, and creating all 18 at once demanded
  ~1.8 GB and drew `Msg 701` (out of memory). That is a **test artifact, not a
  proc bug**; dropping-each-first avoids it.
- The short-sample cases assert the proc cleaned up **its own** session.
- The run prints the before/after session lists and asserts they are identical.

### Why the assertions are trusted

The event-set assertions are not rubber-stamps. The `@skip_plans = 1` case
expects **four** events and the plain query case expects **five**; both pass,
which is only possible if the comparison actually discriminates. As an explicit
negative control, injecting a bogus expected event was confirmed to turn the
suite **red** on exactly the affected cases (9 failures) -- and the `finally`
sweep still left **zero** leaked sessions on that failing run. Every event type
was also watched to create a real session and report its real event list before
the expected sets were written.

## What is NOT covered, and why

This is the honest part. A green run means the covered surface -- DDL validity
and hygiene -- works; it does not mean every behavior of `sp_HumanEvents` is
exercised.

- **Captured event content.** By design (see above): which rows come back is
  timing- and workload-bound and cannot be forced deterministically on a shared
  instance. The live-sample group asserts the path *runs and cleans up*, not what
  it returns. This is the large, deliberate gap.
- **`@target_output = 'event_file'`.** Only the default `ring_buffer` target is
  exercised. The `event_file` target writes `.xel` files to the SQL Server's own
  filesystem, and the `@keep_alive` path does not delete them (only the one-shot
  path calls `xp_delete_files`). The harness cannot reliably locate and remove a
  server-side file, so asserting on this target would either leave disk artifacts
  or be flaky. Its DDL differs only in the `ADD TARGET` clause.
- **Azure SQL Database / Managed Instance.** The proc uses database-scoped
  sessions and a different catalog there; the harness refuses to run against an
  Azure engine edition rather than assert box-product invariants that do not hold.
- **The pre-2017 event fallbacks specifically.** The expected-event logic *is*
  version-aware (it would expect `uncached_sql_batch_statistics` /
  `sql_statement_recompile` / `wait_info` on a build that lacks the newer events),
  but every instance available here -- including the 2016 build (13.0.6300) --
  exposes the newer `sql_statement_post_compile` / `query_parameterization_data`
  events, so those specific fallback DDL strings were not observed to CREATE on a
  box that actually lacks them. On a bare RTM 2016/2012 the harness would compute
  the fallback set; that path has not been watched create.
- **Non-`dbo` `@output_schema_name`.** The logging tests use `dbo`. The proc's
  branch that validates a non-default output schema is not exercised.
- **Blocking actually captured.** The blocking session's DDL validity is covered;
  inducing a real blocked-process-report event is not.

## Wired into CI

`.github/workflows/sql-tests.yml` runs this harness on every push to `dev` and
on every pull request into `main`. A pull request into `dev` runs it only when
it changes a file in `sp_HumanEvents/` (not Markdown),
`Install-All/`, `.github/sql/`, or the workflow file. It runs once for each SQL Server
version in the build matrix (2017, 2019, 2022, 2025). Each matrix job gets its
own throwaway `mcr.microsoft.com/mssql/server` container and discards it
afterward. No shared or persistent instance is involved, so nothing else can
collide with the server-wide Extended Events sessions that this suite creates
and drops. The same applies to
`blocked process threshold`: when it is `0`, the blocking cases change it
briefly and then restore it.

To run the suite by hand, point `--server` and `--password` at any test
instance that you own.

## SamplesAndLogging group

Cases for issue #1039: one-shot samples (event limit, lost-event warning, event_file flush, plan handles) and logging to tables (compiles tables, decimal compile times, a session added to a running collector, waits view rates, the keeper lost-event message). It runs collectors in the background, waits for a state with a limit, and ends them with KILL. It takes a few minutes.

## CollectorFixes group

Its first part has the cases for issue #1263: an output database that can't be written to, the retention delete and dropped sessions, a log table dropped by hand, a stopped session that the login may not start, and a second procedure named `sp_HumanEvents` in another schema. That part uses copies of the installed procedure in the database `fix_dd_1263_test`, a second database `fix_dd_1263_out` and a login `he_low_1263`, and drops them all. One copy runs the retention delete on every pass. It takes about 3 minutes.

## LoggingFixes group

Cases for issue #1062: a second logging run, the lock after a stopped or failed run, sessions made again while a run goes on, implicit and open transactions, a ring buffer that overflowed before the first pass, `@custom_name` and `@delete_retention_days` limits, the name of a session left behind, and two row waits of one blocked transaction. It uses the database `fix_dd_1062_test`.

## LoggingViews group

Cases for issue #1047: which table each logging view reads when an event type has more than one keeper session (a session added while the collector runs or there at the start, a restart, a dropped table, an older view, sessions with and without plans). It needs a server with no other `keeper_HumanEvents` session, and takes a few minutes.

## CompilesAndWaits group

Cases for issue #1059: statements stay apart in compile and recompile samples and views, averages keep decimals, parameterization text per database, the wait type names, the waits filters, and brackets, a schema or a database in `@object_name` (issue #1211). It runs one-shot samples with a workload in other connections. It uses copies of the installed procedure with only the version probe changed, for the events of older builds. It takes under two minutes.

## QuerySamples group

Cases for issue #1058: one-shot query samples and logging with a plan too deep for `xml`, one row per database and object, statements without a plan, NULL as the object name of ad hoc and dynamic SQL, events without a query hash, `@object_name` without plans, the prepared-statement RPC list, `avg_rows` and the memory sort order without plans. The RPC cases need `pyodbc` with ODBC Driver 17, and are left out without them.

## QuerySampleMessages group

Cases for issues #1201 and #1202: a query sample keeps the actual plan apart from the rest of its event, an unknown `@query_sort_order` sorts by cpu, no NULL aggregate warning, and what the dropped events warnings say for a plan or a statement that is too big for a 4 MB session. It takes about two minutes.

## SampleAttribution group

Cases for issue #1264: `@requested_memory_mb` limits executions and totals, `@object_name` limits the parameterization rows of a compiles sample, an event_file sample that lost its first file warns, the text of a query row belongs to its plan, and waits of two statements in one procedure stay apart. It uses a copy of the procedure with event files of 3 MB. It takes about two minutes.

## Startup group

Cases for issue #1061: runs that start at the same moment or from another caller, sessions left by an earlier request, a keeper definition that SQL Server refuses, NULL settings, SET ROWCOUNT, .xel files, and the installer. It creates and drops a login and a database, and takes about a minute.

## SampleNames group

Cases for issue #1264: a blocking sample with an RPC to a procedure that an open transaction altered, `@object_name` when the table of a key lock can't be looked up, and compiles and recompiles of two procedures with one name in different schemas. It creates and drops a database and a login, needs `blocked process threshold` at 5 seconds, and takes about a minute.

## LockNames group

Real key, heap row and page lock waits show the name of their table, in a blocking sample and in `sp_HumanEventsBlockViewer`. On SQL Server 2025 the database has optimized locking, so the row waits are on the transaction (`XACT:`). Before SQL Server 2019, page and heap row waits stay "Unresolved". The group creates and drops a database and an event session. It needs `blocked process threshold` at 5 seconds, and takes about 35 seconds.
