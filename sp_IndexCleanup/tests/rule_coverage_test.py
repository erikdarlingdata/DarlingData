"""
sp_IndexCleanup Rule Coverage Tests
===================================
Covers things nothing else in this directory tests: Rule 1 (unused index
detection), the @min_reads / @min_writes index-level screen, and four ways the
procedure can emit a script that is wrong.

The ranking that decides what is worth asserting here: this procedure emits DDL
that people run against production. A script that ERRORS is nearly harmless --
it stops, and nobody's data moves. A script that SUCCEEDS while being wrong is
the real hazard, because there is nothing to notice. Groups C, D, E and F all
target that class, so they assert on the script text the procedure produces
rather than on whether some execution raised an error.

Every absence assertion below is paired with a positive control. "No DISABLE
script named the PK" is trivially true if the PK was never analyzed, so each
group first proves the index was in play.

Builds its own synthetic fixture in the Crap database -- three ~20,000 row tables,
scoped with @table_name so each procedure run is fast. It deliberately does not
touch StackOverflow2013: fixture_cases_test.py already spends two minutes there,
and this one is meant to be quick. Drops its tables afterward.

Group F additionally builds two throwaway databases, because the defect it
covers only exists across the database loop and cannot be reproduced inside a
single database. They are dropped unconditionally afterward, including when an
assertion fails or the fixture itself does not build.

(a) Rule 1, unused index detection.

    The procedure auto-enables @dedupe_only when server uptime is <= 7 days, and
    Rule 1 only runs when @dedupe_only = 0. So on a recently restarted instance
    Rule 1 cannot be reached through the public interface at all. That is correct,
    deliberate behavior: usage data on a freshly started instance is worthless,
    and recommending index drops from it would be actively harmful.

    Rather than skip, this asserts whichever statement is true on the instance in
    front of it:

      - uptime > 7 days:  the never-read index gets a DISABLE with a consolidation
                          rule of 'Unused Index'.
      - uptime <= 7 days: the GUARD holds. @dedupe_only was auto-enabled (proven
                          by the procedure's own @debug message) and no 'Unused
                          Index' rows appear anywhere.

    The guard branch is a real assertion, not a silent pass. It is kept honest by
    positive controls: the harness first proves the index was analyzed (it appears
    in the output) and that it genuinely has zero reads, so the absence of an
    'Unused Index' row is the guard doing its job rather than the index being
    invisible for some unrelated reason.

(b) The @min_reads / @min_writes index-level screen.

    The screen gates DEDUPE ONLY. It must not take compression recommendations
    with it -- an index can be far too cold to bother deduping and still be worth
    compressing. It is also an OR: an index clears by meeting EITHER floor.

    The write-floor cases run against a table whose clustered PK carries reads
    (an UPDATE seeks it) while ix_w1/ix_w2 have none. The table therefore clears
    the object-level filter on its own, which means these cases exercise the
    index-level screen specifically rather than the coarser per-table filter.

(c) Nonclustered PRIMARY KEYs are constraint-backed.

    is_primary_key is not is_unique_constraint: the latter is 0 for a primary
    key, so a rule that guards only on is_unique_constraint leaves PKs exposed.
    A nonclustered PK is type = 2, which is also why it used to look like an
    ordinary unique index to the dedupe rules.

    Two proven consequences, both fixed:
      - a key duplicate earned the PK a MERGE (CREATE UNIQUE INDEX ...
        DROP_EXISTING against a constraint -> Msg 1907) while the paired DISABLE
        of the other index succeeded, silently dropping a covering column.
      - an exact duplicate with tied priorities put the PK on the losing side of
        an alphabetical tiebreak and emitted ALTER INDEX [pk...] DISABLE. That
        one does not error. It succeeds, disables every inbound foreign key, and
        orphan rows insert cleanly afterward.

    The compression positive controls are the other half: the fix must not work
    by making primary keys invisible.

(d) Sort direction is part of an index's identity.

    Rule 2 and Rule 3 each carry an explicit is_descending_key comparison.
    Rule 5 carries none -- the ' DESC' embedded into key_columns is the only
    thing keeping (col_a, col_b) and (col_a, col_b DESC) from hashing alike.
    Without it they become a false Key Duplicate whose DISABLE runs cleanly.

(e) A merged index may not INCLUDE its own key column.

    Rule 6 merges a subset's includes into the superset absorbing it. If the
    subset's include is already a key of the superset, the emitted CREATE INDEX
    lists the column twice (Msg 1909) while the subset's DISABLE still runs.

(f) #index_details is per-database. #index_analysis is not.

    Under @get_all_databases the procedure TRUNCATES #index_details for each
    database in the loop, while #index_analysis ACCUMULATES across all of them
    to build the final output. Every rule therefore re-runs over rows belonging
    to databases that were already processed.

    Rules 2/3/5/7 survive that because of their shape: each requires
    EXISTS (#index_details ... is_eligible_for_dedupe = 1), which finds nothing
    for a stale row and so fails CLOSED. Rule 7.6 carried only a
    NOT EXISTS (... is_unique_constraint = 1), and a NOT EXISTS against an
    emptied table passes VACUOUSLY. On the second database's pass it therefore
    paired the FIRST database's leftover MAKE UNIQUE winner with that database's
    primary key and marked the PK DISABLE. The script-generation backstops read
    #index_details too, so they passed vacuously in turn and this shipped:

        ALTER INDEX [pk_mdb] ON [CrapA].[dbo].[mdb_test] DISABLE;

    It executes cleanly, silently disables every inbound foreign key, and orphan
    rows then insert with no error. A NOT EXISTS fails open on a stale row where
    an EXISTS fails closed, which is the whole reason the guard has that shape.

    This is the only group that needs more than one database, so it builds two.
    The defect IS the loop, and a single-database fixture cannot express it.

    The positive controls carry more weight here than anywhere else in this file,
    because every assertion is an assertion of absence and the bug has four
    preconditions -- CrapA processed first, CrapA's table analyzed, Rule 7.5
    actually producing the MAKE UNIQUE winner, and CrapB reached so a second
    iteration happens. If any one of them silently stopped being true, every
    assertion below would go green while testing nothing at all.

(g) Script generation (Groups I, J and K).

    I: CREATE INDEX ... WITH (DROP_EXISTING = ON) resets IGNORE_DUP_KEY and
    STATISTICS_NORECOMPUTE, so the MERGE, MAKE UNIQUE and filtered-index scripts
    must name them again. These groups EXECUTE the generated script inside a
    transaction they roll back, and read the options and a duplicate insert back.

    J: a MERGE SCRIPT is a full rebuild, so it is only emitted when the include
    list or the uniqueness changes. The index must still reach its compression row.

    K: when the foreign-key guard keeps a loser, the winner is unwound so it is not
    rebuilt with, or described as superseding, an index that stays.

    Every run in these groups passes @dedupe_only = 1, so they test the same thing
    at any server uptime.

(h) Key duplicate winners (Group L).

    Rule 5 gives each index the action and target of one partner, whichever row
    its join applied, so which indexes reach the multi-winner step depends on the
    plan, and the plan depends on creation order and on what else is in the
    database. That step picked by include length and name without looking at
    is_unique, so a non-unique duplicate could replace the unique index, and a
    loser could be left pointing at another loser, whose includes then went
    nowhere. Each shape is built in every creation order, every assertion must
    hold in all of them, and the scripts are run (rolled back) to prove a
    duplicate key still fails.

Usage:
    python rule_coverage_test.py [--server SQL2022] [--password "L!nt0044"]
"""

import itertools
import os
import re
import shlex
import subprocess
import sys
import tempfile
import time

from coverage_cases import run_coverage_tests


def _sqlcmd_prefix():
    """The sqlcmd binary plus any connection args, overridable via environment
    so the harness runs both locally and in CI. Locally SQLCMD_BIN defaults to
    'sqlcmd' on PATH and SQLCMD_CONN_ARGS is empty; CI sets SQLCMD_BIN to the
    go-based sqlcmd and SQLCMD_CONN_ARGS to '-C -N disable' -- trust the
    container's self-signed cert and disable encryption, which the modern Go
    TLS stack needs to connect to the SQL Server 2017 container."""
    return [os.environ.get("SQLCMD_BIN", "sqlcmd")] + shlex.split(
        os.environ.get("SQLCMD_CONN_ARGS", ""))


TEST_DATABASE = "Crap"

# Group F's two throwaway databases. CrapA is processed FIRST and is the one
# whose leftover rows go stale during CrapB's pass, so CrapA owns the primary
# key the bug used to disable. See MDB_SETUP_SQL for why the order is by
# creation and not by name.
MDB_DATABASE_FIRST = "CrapA"
MDB_DATABASE_SECOND = "CrapB"
MDB_TABLE = "mdb_test"
MDB_PK = "pk_mdb"

# Group G reuses the very same CrapA/CrapB (CrapA processed first is exactly the
# property both groups need) but adds two of its own tables. The two defects it
# covers live in SEPARATE tables analyzed in SEPARATE @table_name scoped runs on
# purpose: with both in one table the unique-constraint rules reshuffle the merge
# dedup and the include strip stops being deterministic. See MDB_G_SETUP_SQL.
MDB_MERGE_TABLE = "icg_merge"        # superset/subset include-merge pair (bug 1)
MDB_MERGE_WINNER = "ix_merge_super"  # the Key Superset that must keep its INCLUDE
MDB_MERGE_SUBSET = "ix_merge_sub"    # the subset it absorbs and disables
MDB_UC_TABLE = "icg_uc"              # unique constraint + same-key index (bug 2)
MDB_UC_CONSTRAINT = "uq_icg"         # the constraint that must not get ALTER..DISABLE
MDB_UC_PLAIN = "ix_uc_plain"         # the index promoted to replace it
MDB_FILT_TABLE = "icg_filt"          # a filtered index missing its filter column, in both (bug 3)
MDB_FILT_INDEX = "fx_icg_filt"       # the index each database's finding has to name

# Rows that represent a dedupe action. A COMPRESSION SCRIPT row is not one.
DEDUPE_SCRIPT_TYPES = ("DISABLE SCRIPT", "MERGE SCRIPT", "DISABLE CONSTRAINT SCRIPT")

GUARD_MESSAGE = "Automatically enabling @dedupe_only mode"

SETUP_SQL = """
SET NOCOUNT ON;

DROP TABLE IF EXISTS dbo.ic_min_reads_test;
DROP TABLE IF EXISTS dbo.ic_min_writes_test;
DROP TABLE IF EXISTS dbo.ic_unused_test;
DROP TABLE IF EXISTS dbo.ic_pk_key_test;
DROP TABLE IF EXISTS dbo.ic_pk_exact_test;
DROP TABLE IF EXISTS dbo.ic_sort_dir_test;
DROP TABLE IF EXISTS dbo.ic_key_include_test;
DROP TABLE IF EXISTS dbo.ic_floor_target_test;
DROP TABLE IF EXISTS dbo.ic_floor_uc_test;
DROP TABLE IF EXISTS dbo.ic_floor_dup_test;
GO

/*
ic_min_reads_test: ix_hot (~200 reads), ix_warm (~5 reads, a key duplicate of
ix_hot with different includes so the two pair), clustered PK (0 reads).
*/
CREATE TABLE
    dbo.ic_min_reads_test
(
    id integer NOT NULL,
    col_a integer NOT NULL,
    col_b integer NOT NULL,
    col_c integer NOT NULL,
    filler varchar(100) NOT NULL,
    CONSTRAINT pk_ic_min_reads_test PRIMARY KEY CLUSTERED (id)
);

/*
ic_min_writes_test: ix_w1 / ix_w2 are a key-duplicate pair that is never read but
is written to. The clustered PK picks up reads from the UPDATE seeks, which lets
the table clear the object-level filter so the index-level screen is what gets
tested.
*/
CREATE TABLE
    dbo.ic_min_writes_test
(
    id integer NOT NULL,
    col_a integer NOT NULL,
    col_b integer NOT NULL,
    col_c integer NOT NULL,
    filler varchar(100) NOT NULL,
    CONSTRAINT pk_ic_min_writes_test PRIMARY KEY CLUSTERED (id)
);

/*
ic_unused_test: ix_never_read has distinct keys so no dedupe rule can fire on it.
The only thing that can flag it is Rule 1.
*/
CREATE TABLE
    dbo.ic_unused_test
(
    id integer NOT NULL,
    col_a integer NOT NULL,
    col_b integer NOT NULL,
    filler varchar(100) NOT NULL,
    CONSTRAINT pk_ic_unused_test PRIMARY KEY CLUSTERED (id)
);

/*
ic_pk_key_test: a NONCLUSTERED primary key with a key duplicate next to it.
Same keys, different includes, so Rule 5 pairs them. The PK is unique and the
plain index is not, which makes the PK the "winner" and earns it MERGE
INCLUDES -> CREATE UNIQUE INDEX ... WITH (DROP_EXISTING = ON) against a
constraint-backed index. That fails with Msg 1907 while the paired DISABLE of
ix_pk_key_dupe succeeds, silently dropping col_b coverage.

is_primary_key is NOT is_unique_constraint: it is 0 for a primary key, so every
rule that guards only on is_unique_constraint leaves a PK exposed.
*/
CREATE TABLE
    dbo.ic_pk_key_test
(
    id integer NOT NULL,
    col_b integer NOT NULL,
    filler varchar(100) NOT NULL,
    CONSTRAINT pk_ic_pk_key_test PRIMARY KEY NONCLUSTERED (id)
);

/*
ic_pk_exact_test: a NONCLUSTERED primary key with an exact duplicate.

The names matter. Rule 2 breaks a priority tie alphabetically and disables the
LATER name, so the PK is deliberately named to sort after the plain index. Both
indexes are given exactly one seek below so their priorities genuinely tie
(500 unique + 200 seeks) and the tiebreak is what decides -- without that the
PK wins on its own and the bug never shows.

ALTER INDEX ... DISABLE against a PK does not error. It succeeds, disables every
inbound foreign key with it, and orphan rows then insert cleanly. A script that
succeeds while being wrong is the worst thing this procedure can emit, which is
why this asserts on the script text rather than on an execution error.
*/
CREATE TABLE
    dbo.ic_pk_exact_test
(
    id integer NOT NULL,
    filler varchar(100) NOT NULL,
    CONSTRAINT zz_pk_ic_pk_exact_test PRIMARY KEY NONCLUSTERED (id)
);

/*
ic_sort_dir_test: two indexes identical but for the sort direction of the
second key column, with different includes so they land in Rule 5 rather than
Rule 2.

Rule 2 and Rule 3 each carry an explicit is_descending_key comparison. Rule 5
carries NONE: its only defense is that key_columns embeds ' DESC' into the
string the key_filter_hash is built from. Delete that embedding and these two
become a false Key Duplicate -- the DESC index gets a cleanly-executing DISABLE
and the survivor is ASC-only, so every query depending on the DESC ordering
silently regresses. Nothing errors.

Both indexes are given reads so Rule 1 can never claim either on a
long-uptime server, which would make the assertions below pass vacuously.
ix_sort_asc gets seeks AND scans (200 + 100) while ix_sort_desc gets seeks
only (200), so priorities differ and the loser is deterministic.
*/
CREATE TABLE
    dbo.ic_sort_dir_test
(
    id integer NOT NULL,
    col_a integer NOT NULL,
    col_b integer NOT NULL,
    col_c integer NOT NULL,
    col_d integer NOT NULL,
    filler varchar(100) NOT NULL,
    CONSTRAINT pk_ic_sort_dir_test PRIMARY KEY CLUSTERED (id)
);

/*
ic_key_include_test: a key subset whose include is already a key column of the
superset that absorbs it.

Rule 3 disables ix_ki_subset (col_a) in favor of ix_ki_superset (col_a, col_b),
and Rule 6 merges the subset's includes into the superset. col_b is already in
the superset's KEY, and SQL Server rejects an index that includes its own key
column with Msg 1909. Rule 6's key-column exclusion is the only thing that
keeps col_b out of the INCLUDE list.

The subset also includes filler, so the merge is a real change to the superset.
A merge that adds nothing is no longer emitted at all, and the control below
needs the merge to happen.
*/
CREATE TABLE
    dbo.ic_key_include_test
(
    id integer NOT NULL,
    col_a integer NOT NULL,
    col_b integer NOT NULL,
    filler varchar(100) NOT NULL,
    CONSTRAINT pk_ic_key_include_test PRIMARY KEY CLUSTERED (id)
);

/*
ic_floor_target_test: the usage floor has to gate the index Rule 3 picks as a
merge TARGET, not only the subset it disables.

ix_ft_sub (col_a) is the subset. Two indexes qualify as its superset:
ix_ft_cold (col_a, col_b) at ~5 reads and ix_ft_hot (col_a, col_c) at ~200.
Rule 3's target subquery orders by LEN(key_columns) then index_name -- the two
key lists are the same length, so the NAME decides and ix_ft_cold wins it.

That ordering is the whole point. Under @min_reads = 100 the outer join still
matches, because ix_ft_hot clears the floor and gives Rule 3 something to fire
on, while the subquery on its own would still hand back ix_ft_cold: a below-floor
index named as the merge target and then rebuilt by Rule 4/6. The subset's
INCLUDE (col_d) is what makes that rebuild real -- without an include to merge,
the target is flipped back to KEEP and gets no script either way, and the
assertion would pass without proving anything.
*/
CREATE TABLE
    dbo.ic_floor_target_test
(
    id integer NOT NULL,
    col_a integer NOT NULL,
    col_b integer NOT NULL,
    col_c integer NOT NULL,
    col_d integer NOT NULL,
    filler varchar(100) NOT NULL,
    CONSTRAINT pk_ic_floor_target_test PRIMARY KEY CLUSTERED (id)
);

/*
ic_floor_uc_test: the usage floor has to gate Rule 7.5 as well.

uq_floor is a unique constraint at ~200 reads; ix_floor_nc has its exact key
columns at ~5. Rule 7 will not promote ix_floor_nc under a floor of 100 -- it
checks meets_usage_floor -- but Rule 7.5 reaches the same outcome on its own:
DISABLE the constraint, rewrite the below-floor index as unique. Same shape as
Group G's icg_uc, which is the pair already proven to make Rule 7.5 fire.
*/
CREATE TABLE
    dbo.ic_floor_uc_test
(
    id integer NOT NULL,
    col_a integer NOT NULL,
    col_c integer NOT NULL,
    filler varchar(100) NOT NULL,
    CONSTRAINT pk_ic_floor_uc_test PRIMARY KEY CLUSTERED (id)
);

/*
ic_floor_dup_test: Rule 7.6, which disables key duplicates of an index Rule 7.5
just made unique.

uq_fd plus ix_fd_win (~200 reads each) is the pair that produces the MAKE UNIQUE
winner. ix_fd_cold carries the same keys with different includes at ~5 reads.

Under a floor of 100 that cold index is exactly the case Rule 5 refuses -- same
keys, different includes, one side below the floor -- so it arrives at Rule 7.6
still unprocessed, and Rule 7.6 had no floor check of its own to stop it.
*/
CREATE TABLE
    dbo.ic_floor_dup_test
(
    id integer NOT NULL,
    col_a integer NOT NULL,
    col_c integer NOT NULL,
    col_d integer NOT NULL,
    filler varchar(100) NOT NULL,
    CONSTRAINT pk_ic_floor_dup_test PRIMARY KEY CLUSTERED (id)
);
GO

INSERT INTO
    dbo.ic_min_reads_test
(
    id,
    col_a,
    col_b,
    col_c,
    filler
)
SELECT TOP (20000)
    id = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)),
    col_a = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) % 500,
    col_b = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) % 100,
    col_c = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) % 250,
    filler = REPLICATE('x', 100)
FROM sys.all_columns AS ac1
CROSS JOIN sys.all_columns AS ac2
OPTION(MAXDOP 1);

INSERT INTO
    dbo.ic_min_writes_test
(
    id,
    col_a,
    col_b,
    col_c,
    filler
)
SELECT TOP (20000)
    id = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)),
    col_a = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) % 500,
    col_b = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) % 100,
    col_c = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) % 250,
    filler = REPLICATE('x', 100)
FROM sys.all_columns AS ac1
CROSS JOIN sys.all_columns AS ac2
OPTION(MAXDOP 1);

INSERT INTO
    dbo.ic_unused_test
(
    id,
    col_a,
    col_b,
    filler
)
SELECT TOP (20000)
    id = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)),
    col_a = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) % 500,
    col_b = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) % 100,
    filler = REPLICATE('x', 100)
FROM sys.all_columns AS ac1
CROSS JOIN sys.all_columns AS ac2
OPTION(MAXDOP 1);

INSERT INTO
    dbo.ic_pk_key_test
(
    id,
    col_b,
    filler
)
SELECT TOP (20000)
    id = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)),
    col_b = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) % 100,
    filler = REPLICATE('x', 100)
FROM sys.all_columns AS ac1
CROSS JOIN sys.all_columns AS ac2
OPTION(MAXDOP 1);

INSERT INTO
    dbo.ic_pk_exact_test
(
    id,
    filler
)
SELECT TOP (20000)
    id = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)),
    filler = REPLICATE('x', 100)
FROM sys.all_columns AS ac1
CROSS JOIN sys.all_columns AS ac2
OPTION(MAXDOP 1);

INSERT INTO
    dbo.ic_sort_dir_test
(
    id,
    col_a,
    col_b,
    col_c,
    col_d,
    filler
)
SELECT TOP (20000)
    id = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)),
    col_a = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) % 500,
    col_b = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) % 100,
    col_c = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) % 250,
    col_d = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) % 50,
    filler = REPLICATE('x', 100)
FROM sys.all_columns AS ac1
CROSS JOIN sys.all_columns AS ac2
OPTION(MAXDOP 1);

INSERT INTO
    dbo.ic_key_include_test
(
    id,
    col_a,
    col_b,
    filler
)
SELECT TOP (20000)
    id = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)),
    col_a = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) % 500,
    col_b = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) % 100,
    filler = REPLICATE('x', 100)
FROM sys.all_columns AS ac1
CROSS JOIN sys.all_columns AS ac2
OPTION(MAXDOP 1);

INSERT INTO
    dbo.ic_floor_target_test
(
    id,
    col_a,
    col_b,
    col_c,
    col_d,
    filler
)
SELECT TOP (20000)
    id = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)),
    col_a = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) % 500,
    col_b = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) % 100,
    col_c = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) % 250,
    col_d = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) % 50,
    filler = REPLICATE('x', 100)
FROM sys.all_columns AS ac1
CROSS JOIN sys.all_columns AS ac2
OPTION(MAXDOP 1);

INSERT INTO
    dbo.ic_floor_uc_test
(
    id,
    col_a,
    col_c,
    filler
)
SELECT TOP (20000)
    id = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)),
    col_a = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) % 500,
    col_c = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) % 250,
    filler = REPLICATE('x', 100)
FROM sys.all_columns AS ac1
CROSS JOIN sys.all_columns AS ac2
OPTION(MAXDOP 1);

INSERT INTO
    dbo.ic_floor_dup_test
(
    id,
    col_a,
    col_c,
    col_d,
    filler
)
SELECT TOP (20000)
    id = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)),
    col_a = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) % 500,
    col_c = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) % 250,
    col_d = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) % 50,
    filler = REPLICATE('x', 100)
FROM sys.all_columns AS ac1
CROSS JOIN sys.all_columns AS ac2
OPTION(MAXDOP 1);
GO

CREATE INDEX ix_hot ON dbo.ic_min_reads_test (col_a) INCLUDE (col_b);
CREATE INDEX ix_warm ON dbo.ic_min_reads_test (col_a) INCLUDE (col_c);

CREATE INDEX ix_w1 ON dbo.ic_min_writes_test (col_a) INCLUDE (col_b);
CREATE INDEX ix_w2 ON dbo.ic_min_writes_test (col_a) INCLUDE (col_c);

CREATE INDEX ix_never_read ON dbo.ic_unused_test (col_a);

/* Key duplicate of the nonclustered PK: same key, different includes -> Rule 5 */
CREATE INDEX ix_pk_key_dupe ON dbo.ic_pk_key_test (id) INCLUDE (col_b);

/* Exact duplicate of the nonclustered PK, named to sort BEFORE it */
CREATE UNIQUE INDEX aa_ix_pk_exact_dupe ON dbo.ic_pk_exact_test (id);

/* Identical but for the direction of col_b, and with different includes */
CREATE INDEX ix_sort_asc ON dbo.ic_sort_dir_test (col_a, col_b) INCLUDE (col_c);
CREATE INDEX ix_sort_desc ON dbo.ic_sort_dir_test (col_a, col_b DESC) INCLUDE (col_d);

/* Subset whose include (col_b) is already a key column of the superset */
CREATE INDEX ix_ki_subset ON dbo.ic_key_include_test (col_a) INCLUDE (col_b, filler);
CREATE INDEX ix_ki_superset ON dbo.ic_key_include_test (col_a, col_b);

/*
One subset and two candidate supersets. The key lists of ix_ft_cold and
ix_ft_hot are the same length, so Rule 3's ORDER BY falls through to the index
name and ix_ft_cold -- the below-floor one -- is what it prefers.
*/
CREATE INDEX ix_ft_sub ON dbo.ic_floor_target_test (col_a) INCLUDE (col_d);
CREATE INDEX ix_ft_cold ON dbo.ic_floor_target_test (col_a, col_b);
CREATE INDEX ix_ft_hot ON dbo.ic_floor_target_test (col_a, col_c);

/* A unique constraint and a plain index carrying its exact key columns */
ALTER TABLE dbo.ic_floor_uc_test ADD CONSTRAINT uq_floor UNIQUE (col_a, id);
CREATE INDEX ix_floor_nc ON dbo.ic_floor_uc_test (col_a, id) INCLUDE (col_c);

/*
Same pair again, plus a cold key duplicate of the winner for Rule 7.6 to find
after Rule 7.5 has promoted ix_fd_win.
*/
ALTER TABLE dbo.ic_floor_dup_test ADD CONSTRAINT uq_fd UNIQUE (col_a, id);
CREATE INDEX ix_fd_win ON dbo.ic_floor_dup_test (col_a, id) INCLUDE (col_c);
CREATE INDEX ix_fd_cold ON dbo.ic_floor_dup_test (col_a, id) INCLUDE (col_d);
GO

/*
Drive reads so no index below is left cold enough for Rule 1 to claim it as
unused on a long-uptime server, which would make the absence assertions pass
for the wrong reason.

ix_sort_asc gets seeks AND scans (+200 +100) while ix_sort_desc gets seeks only
(+200). That gap is what makes ix_sort_desc the deterministic loser if the two
ever pair up, rather than leaving a priority tie to resolve arbitrarily.
*/
DECLARE
    @c bigint,
    @i integer = 0;

WHILE @i < 10
BEGIN
    /* PK key-duplicate pair: both sides read */
    SELECT @c = COUNT_BIG(*) FROM dbo.ic_pk_key_test AS t WITH (INDEX = pk_ic_pk_key_test) WHERE t.id = @i OPTION(MAXDOP 1);
    SELECT @c = COUNT_BIG(*) FROM dbo.ic_pk_key_test AS t WITH (INDEX = ix_pk_key_dupe) WHERE t.id = @i OPTION(MAXDOP 1);

    /* PK exact-duplicate pair: one seek each, so index_priority ties */
    SELECT @c = COUNT_BIG(*) FROM dbo.ic_pk_exact_test AS t WITH (INDEX = zz_pk_ic_pk_exact_test) WHERE t.id = @i OPTION(MAXDOP 1);
    SELECT @c = COUNT_BIG(*) FROM dbo.ic_pk_exact_test AS t WITH (INDEX = aa_ix_pk_exact_dupe) WHERE t.id = @i OPTION(MAXDOP 1);

    /* Sort-direction pair: seeks on both */
    SELECT @c = COUNT_BIG(*) FROM dbo.ic_sort_dir_test AS t WITH (INDEX = ix_sort_asc) WHERE t.col_a = @i OPTION(MAXDOP 1);
    SELECT @c = COUNT_BIG(*) FROM dbo.ic_sort_dir_test AS t WITH (INDEX = ix_sort_desc) WHERE t.col_a = @i OPTION(MAXDOP 1);

    /* Key-subset/superset pair: reads on both */
    SELECT @c = COUNT_BIG(*) FROM dbo.ic_key_include_test AS t WITH (INDEX = ix_ki_subset) WHERE t.col_a = @i OPTION(MAXDOP 1);
    SELECT @c = COUNT_BIG(*) FROM dbo.ic_key_include_test AS t WITH (INDEX = ix_ki_superset) WHERE t.col_a = @i OPTION(MAXDOP 1);

    SELECT @i += 1;
END;

/* Scans for ix_sort_asc only, so it outranks ix_sort_desc */
SELECT @i = 0;

WHILE @i < 3
BEGIN
    SELECT @c = COUNT_BIG(*) FROM dbo.ic_sort_dir_test AS t WITH (INDEX = ix_sort_asc) WHERE t.col_c >= 0 OPTION(MAXDOP 1);
    SELECT @i += 1;
END;
GO

/*
Drive reads with forced index hints, bounded: ix_hot ~200, ix_warm ~5, PK 0.
Nothing reads ic_unused_test at all.
*/
DECLARE
    @c bigint,
    @i integer = 0;

WHILE @i < 200
BEGIN
    SELECT @c = COUNT_BIG(*) FROM dbo.ic_min_reads_test AS t WITH (INDEX = ix_hot) WHERE t.col_a = @i % 500 OPTION(MAXDOP 1);
    SELECT @i += 1;
END;

SELECT @i = 0;

WHILE @i < 5
BEGIN
    SELECT @c = COUNT_BIG(*) FROM dbo.ic_min_reads_test AS t WITH (INDEX = ix_warm) WHERE t.col_a = @i % 500 OPTION(MAXDOP 1);
    SELECT @i += 1;
END;
GO

/*
Drive writes on ic_min_writes_test. Updating col_a maintains both ix_w1 and ix_w2
(it is the key of both), so both collect writes while collecting no reads.
*/
DECLARE
    @i integer = 0;

WHILE @i < 60
BEGIN
    UPDATE
        t
    SET
        t.col_a = (t.col_a + 1) % 500
    FROM dbo.ic_min_writes_test AS t
    WHERE t.id = @i
    OPTION(MAXDOP 1);

    SELECT @i += 1;
END;
GO

/*
Reads for the usage-floor fixtures: ~200 on everything that must clear a floor
of 100, ~5 on the two that must miss it.

Every index here gets SOME read, primary keys included. An index at exactly zero
reads is claimed by Rule 1 as an Unused Index on any instance with more than
seven days of uptime, and a Rule 1 DISABLE would land in these groups' dedupe
counts and fail them for a reason that has nothing to do with the usage floor.
*/
DECLARE
    @c bigint,
    @i integer = 0;

WHILE @i < 200
BEGIN
    SELECT @c = COUNT_BIG(*) FROM dbo.ic_floor_target_test AS t WITH (INDEX = ix_ft_sub) WHERE t.col_a = @i % 500 OPTION(MAXDOP 1);
    SELECT @c = COUNT_BIG(*) FROM dbo.ic_floor_target_test AS t WITH (INDEX = ix_ft_hot) WHERE t.col_a = @i % 500 OPTION(MAXDOP 1);
    SELECT @c = COUNT_BIG(*) FROM dbo.ic_floor_uc_test AS t WITH (INDEX = uq_floor) WHERE t.col_a = @i % 500 OPTION(MAXDOP 1);
    SELECT @c = COUNT_BIG(*) FROM dbo.ic_floor_dup_test AS t WITH (INDEX = uq_fd) WHERE t.col_a = @i % 500 OPTION(MAXDOP 1);
    SELECT @c = COUNT_BIG(*) FROM dbo.ic_floor_dup_test AS t WITH (INDEX = ix_fd_win) WHERE t.col_a = @i % 500 OPTION(MAXDOP 1);

    SELECT @i += 1;
END;

SELECT @i = 0;

WHILE @i < 5
BEGIN
    SELECT @c = COUNT_BIG(*) FROM dbo.ic_floor_target_test AS t WITH (INDEX = ix_ft_cold) WHERE t.col_a = @i % 500 OPTION(MAXDOP 1);
    SELECT @c = COUNT_BIG(*) FROM dbo.ic_floor_uc_test AS t WITH (INDEX = ix_floor_nc) WHERE t.col_a = @i % 500 OPTION(MAXDOP 1);
    SELECT @c = COUNT_BIG(*) FROM dbo.ic_floor_dup_test AS t WITH (INDEX = ix_fd_cold) WHERE t.col_a = @i % 500 OPTION(MAXDOP 1);
    SELECT @c = COUNT_BIG(*) FROM dbo.ic_floor_target_test AS t WITH (INDEX = pk_ic_floor_target_test) WHERE t.id = @i OPTION(MAXDOP 1);
    SELECT @c = COUNT_BIG(*) FROM dbo.ic_floor_uc_test AS t WITH (INDEX = pk_ic_floor_uc_test) WHERE t.id = @i OPTION(MAXDOP 1);
    SELECT @c = COUNT_BIG(*) FROM dbo.ic_floor_dup_test AS t WITH (INDEX = pk_ic_floor_dup_test) WHERE t.id = @i OPTION(MAXDOP 1);

    SELECT @i += 1;
END;
GO
"""

CLEANUP_SQL = """
SET NOCOUNT ON;
DROP TABLE IF EXISTS dbo.ic_min_reads_test;
DROP TABLE IF EXISTS dbo.ic_min_writes_test;
DROP TABLE IF EXISTS dbo.ic_unused_test;
DROP TABLE IF EXISTS dbo.ic_pk_key_test;
DROP TABLE IF EXISTS dbo.ic_pk_exact_test;
DROP TABLE IF EXISTS dbo.ic_sort_dir_test;
DROP TABLE IF EXISTS dbo.ic_key_include_test;
DROP TABLE IF EXISTS dbo.ic_floor_target_test;
DROP TABLE IF EXISTS dbo.ic_floor_uc_test;
DROP TABLE IF EXISTS dbo.ic_floor_dup_test;
"""

# Group F's fixture. Unlike everything above it, this one needs two databases:
# the defect only exists across iterations of the @get_all_databases loop.
#
# CrapA MUST be created before CrapB. The procedure's database cursor is
# ORDER BY database_id, NOT by name, so processing order is CREATION order and
# the names are a convenience rather than the mechanism. CrapA therefore has to
# be the first database processed, so that its rows are the stale ones still
# sitting in #index_analysis when CrapB's pass truncates #index_details out from
# under them. run_tests asserts that this actually held rather than trusting it.
#
# CrapA gets PRIMARY KEY NONCLUSTERED (col_a) + UNIQUE (col_a) + ix_mdb (col_a).
# The unique constraint is what gives Rule 7.5 something to replace, which is
# what leaves a MAKE UNIQUE winner (ix_mdb) behind in #index_analysis. Without it
# there is no winner for the stale PK to pair with and the bug cannot fire.
#
# CrapB only has to exist, contain the table so the loop does real work for it,
# and be processed after CrapA. Its own indexes are uninteresting; the second
# iteration itself is the point.
#
# Both databases are pre-dropped so a run that died before its cleanup cannot
# leave a half-built fixture that quietly changes what is being tested.
MDB_SETUP_SQL = """
SET NOCOUNT ON;
GO

IF DB_ID('%(first)s') IS NOT NULL
BEGIN
    ALTER DATABASE %(first)s SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE %(first)s;
END;
GO

IF DB_ID('%(second)s') IS NOT NULL
BEGIN
    ALTER DATABASE %(second)s SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE %(second)s;
END;
GO

/* Creation order is processing order. This one has to come first. */
CREATE DATABASE %(first)s;
GO

CREATE DATABASE %(second)s;
GO

USE %(first)s;
GO

/*
The unique constraint is the load-bearing part: Rule 7.5 replaces it with ix_mdb
and marks ix_mdb MAKE UNIQUE, and that leftover winner is what the stale primary
key used to get paired against on the next database's pass.
*/
CREATE TABLE
    dbo.mdb_test
(
    col_a integer NOT NULL,
    col_b integer NOT NULL,
    CONSTRAINT pk_mdb PRIMARY KEY NONCLUSTERED (col_a),
    CONSTRAINT uq_mdb UNIQUE (col_a)
);

INSERT INTO
    dbo.mdb_test
(
    col_a,
    col_b
)
SELECT TOP (20000)
    col_a = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)),
    col_b = 1
FROM sys.all_columns AS ac1
CROSS JOIN sys.all_columns AS ac2
OPTION(MAXDOP 1);

CREATE INDEX ix_mdb ON dbo.mdb_test (col_a);
GO

USE %(second)s;
GO

/*
Deliberately plain. All this database has to do is exist and be processed after
CrapA, so that a second loop iteration happens at all.
*/
CREATE TABLE
    dbo.mdb_test
(
    col_a integer NOT NULL,
    col_b integer NOT NULL
);

INSERT INTO
    dbo.mdb_test
(
    col_a,
    col_b
)
SELECT TOP (20000)
    col_a = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)),
    col_b = 1
FROM sys.all_columns AS ac1
CROSS JOIN sys.all_columns AS ac2
OPTION(MAXDOP 1);

CREATE INDEX ix_mdb_b ON dbo.mdb_test (col_a);
GO
""" % {"first": MDB_DATABASE_FIRST, "second": MDB_DATABASE_SECOND}

# Runs unconditionally, including when the fixture failed to build or an
# assertion failed. Leaving stray databases on the instance is not acceptable,
# so this takes them SINGLE_USER first rather than letting a stray session block
# the drop and leak the database.
MDB_CLEANUP_SQL = """
SET NOCOUNT ON;
GO

IF DB_ID('%(first)s') IS NOT NULL
BEGIN
    ALTER DATABASE %(first)s SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE %(first)s;
END;
GO

IF DB_ID('%(second)s') IS NOT NULL
BEGIN
    ALTER DATABASE %(second)s SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE %(second)s;
END;
GO
""" % {"first": MDB_DATABASE_FIRST, "second": MDB_DATABASE_SECOND}


# Group G's fixture. Runs AFTER MDB_SETUP_SQL has created CrapA and CrapB, and
# just adds two tables to each. Kept separate from MDB_SETUP_SQL so Group F's
# narrative stays about mdb_test alone; the shared teardown (MDB_CLEANUP_SQL drops
# both databases) already carries these tables away.
#
# The bug material goes in CrapA because it is processed first, so its rows are
# the stale ones still sitting in #index_analysis when CrapB's pass truncates
# #index_details. CrapB gets plain copies so the loop takes a real second
# iteration for whichever table each scoped run targets.
#
# icg_merge: a Key Superset (col_a, col_b) INCLUDE (col_c) over a subset
# (col_a) INCLUDE (col_d). Rule 4/6 merges the subset's col_d into the superset,
# whose correct merged script is INCLUDE (col_c, col_d). On CrapB's pass the
# include-merge recomputes CrapA's superset from an emptied #index_details, gets
# NULL, and overwrites it -- the merge-script insert then emits a stripped row
# with no INCLUDE that can win the final ROW_NUMBER tie.
#
# icg_uc: a UNIQUE constraint uq_icg (col_a, id) with a same-key plain index
# ix_uc_plain. Rule 7.5 promotes the index to replace the constraint and drops
# the constraint. On CrapB's pass the DISABLE-script insert's
# NOT EXISTS (#index_details ... is_unique_constraint = 1) guard passes vacuously
# for stale uq_icg and emits ALTER INDEX [uq_icg] ... DISABLE on top of the
# correct DROP CONSTRAINT.
#
# No modulo (%) anywhere in the DDL: this string is %-formatted for the database
# names, so a literal % would be read as a format specifier.
MDB_G_SETUP_SQL = """
SET NOCOUNT ON;
GO

USE %(first)s;
GO

/* Bug 1: superset/subset include-merge pair. */
CREATE TABLE
    dbo.icg_merge
(
    id integer NOT NULL,
    col_a integer NOT NULL,
    col_b integer NOT NULL,
    col_c integer NOT NULL,
    col_d integer NOT NULL,
    CONSTRAINT pk_icg_merge PRIMARY KEY CLUSTERED (id)
);

INSERT INTO
    dbo.icg_merge
(
    id,
    col_a,
    col_b,
    col_c,
    col_d
)
SELECT TOP (20000)
    id = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)),
    col_a = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)),
    col_b = 1,
    col_c = 2,
    col_d = 3
FROM sys.all_columns AS ac1
CROSS JOIN sys.all_columns AS ac2
OPTION(MAXDOP 1);

CREATE INDEX ix_merge_super ON dbo.icg_merge (col_a, col_b) INCLUDE (col_c);
CREATE INDEX ix_merge_sub   ON dbo.icg_merge (col_a) INCLUDE (col_d);
GO

/* Bug 2: unique constraint + same-key plain index. */
CREATE TABLE
    dbo.icg_uc
(
    id integer NOT NULL,
    col_a integer NOT NULL,
    col_c integer NOT NULL,
    CONSTRAINT pk_icg_uc PRIMARY KEY CLUSTERED (id)
);

INSERT INTO
    dbo.icg_uc
(
    id,
    col_a,
    col_c
)
SELECT TOP (20000)
    id = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)),
    col_a = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)),
    col_c = 1
FROM sys.all_columns AS ac1
CROSS JOIN sys.all_columns AS ac2
OPTION(MAXDOP 1);

ALTER TABLE dbo.icg_uc ADD CONSTRAINT uq_icg UNIQUE (col_a, id);
CREATE INDEX ix_uc_plain ON dbo.icg_uc (col_a, id) INCLUDE (col_c);
GO

/* Bug 3: a filtered index whose filter column it does not carry. */
CREATE TABLE
    dbo.icg_filt
(
    id integer NOT NULL,
    k integer NOT NULL,
    status integer NOT NULL,
    CONSTRAINT pk_icg_filt PRIMARY KEY CLUSTERED (id)
);

INSERT INTO
    dbo.icg_filt
(
    id,
    k,
    status
)
SELECT TOP (1000)
    id = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)),
    k = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)),
    status = 1
FROM sys.all_columns AS ac1
CROSS JOIN sys.all_columns AS ac2
OPTION(MAXDOP 1);

CREATE INDEX fx_icg_filt ON dbo.icg_filt (k) WHERE status = 1;
GO

USE %(second)s;
GO

/* Plain copies so the second iteration does real work for the scoped table. */
CREATE TABLE
    dbo.icg_merge
(
    id integer NOT NULL,
    col_a integer NOT NULL,
    col_b integer NOT NULL
);

INSERT INTO
    dbo.icg_merge
(
    id,
    col_a,
    col_b
)
SELECT TOP (20000)
    id = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)),
    col_a = 1,
    col_b = 2
FROM sys.all_columns AS ac1
CROSS JOIN sys.all_columns AS ac2
OPTION(MAXDOP 1);

CREATE INDEX ix_merge_b ON dbo.icg_merge (col_a);
GO

CREATE TABLE
    dbo.icg_uc
(
    id integer NOT NULL,
    col_a integer NOT NULL,
    col_c integer NOT NULL
);

INSERT INTO
    dbo.icg_uc
(
    id,
    col_a,
    col_c
)
SELECT TOP (20000)
    id = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)),
    col_a = 1,
    col_c = 2
FROM sys.all_columns AS ac1
CROSS JOIN sys.all_columns AS ac2
OPTION(MAXDOP 1);

CREATE INDEX ix_uc_b ON dbo.icg_uc (col_a);
GO

/* The same table, so each database has a finding of its own. */
CREATE TABLE
    dbo.icg_filt
(
    id integer NOT NULL,
    k integer NOT NULL,
    status integer NOT NULL,
    CONSTRAINT pk_icg_filt PRIMARY KEY CLUSTERED (id)
);

INSERT INTO
    dbo.icg_filt
(
    id,
    k,
    status
)
SELECT TOP (1000)
    id = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)),
    k = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)),
    status = 1
FROM sys.all_columns AS ac1
CROSS JOIN sys.all_columns AS ac2
OPTION(MAXDOP 1);

CREATE INDEX fx_icg_filt ON dbo.icg_filt (k) WHERE status = 1;
GO
""" % {"first": MDB_DATABASE_FIRST, "second": MDB_DATABASE_SECOND}


# Groups I, J and K: script generation. These tables live in the Crap database
# next to Groups A-E and H, and every run against them passes @dedupe_only = 1 so
# that Rule 1 (which turns on for a server up more than 7 days) never claims a
# never-read fixture index and changes what is being tested.
#
#   ic_sg_opt      Group I: unique index with IGNORE_DUP_KEY and STATISTICS_NORECOMPUTE
#                  plus a non-unique key duplicate, so the unique one wins a MERGE.
#   ic_sg_optuc    Group I: a UNIQUE constraint with IGNORE_DUP_KEY and a non-unique
#                  index that replaces it (MAKE UNIQUE).
#   ic_sg_filt     Group I: a filtered unique index whose filter column is not in it
#                  (SQL Server refuses IGNORE_DUP_KEY on a filtered index).
#   ic_sg_cci      Group I: two rowstore key duplicates on a clustered columnstore
#                  table, where a DROP_EXISTING rebuild cannot run ONLINE.
#   ic_sg_locks    Group I: a merge target with ALLOW_PAGE_LOCKS and ALLOW_ROW_LOCKS OFF.
#   ic_sg_part     Group I: a partitioned merge target with STATISTICS_INCREMENTAL = ON.
#                  Group N: its clustered primary key has three uncompressed
#                  partitions, each of which gets a per-partition compression script.
#   ic_sg_pmix     Group N: a partitioned clustered primary key with mixed compression
#                  (partition 2 PAGE, partitions 1 and 3 uncompressed).
#   ic_sg_sup      Group J: a superset that already has every column of its subset.
#   ic_sg_uqnoop   Group J: a unique index that already replaces a constraint.
#   ic_sg_real     Group J: a superset that really does absorb a column (control).
#   ic_sg_p3/c3    Group K: the key is backed by the index that LOSES on name.
#   ic_sg_p4/c4    Group K: the key is backed by the index that WINS on name.
#   ic_sg_p5/c5a/b Group K: both indexes back a key.
#   ic_sg_uk1-6    Group L: unique ux_ukN INCLUDE (x) with non-unique ix_a_ukN
#                  INCLUDE (x, y, z) and ix_b_ukN INCLUDE (y), one table per
#                  creation order.
#   ic_sg_uk7      Group L: two unique indexes and a non-unique one. The wider
#                  unique index wins, and its name sorts last.
#   ic_sg_ch1-6    Group L: unique ux_chN INCLUDE (x) with non-unique ix_m_chN
#                  INCLUDE (y) and ix_s_chN INCLUDE (z), one table per creation
#                  order. A seek gives ix_s_chN the usage term, so Rule 5
#                  disables ix_m_chN in its favor whenever it pairs the two.
#   icm.ic_sg_mfN  Group M: a unique index a foreign key is backed by (no
#                  includes), a plain unique index with the widest includes and
#                  a non-unique one, under every assignment of the names a_, m_
#                  and z_. ic_sg_mfNc is the child table of the key.
#   icm.ic_sg_miN  Group M: the same three shapes with IGNORE_DUP_KEY on the
#                  narrow unique index instead of the foreign key. All twelve sit
#                  in schema icm and are analyzed in ONE run: scoped to a single
#                  table, Rule 5 happened to pair them so that one candidate was
#                  left, and the defect never showed.
L_UK_ORDERS = list(itertools.permutations("uab"))
L_CH_ORDERS = list(itertools.permutations("ums"))
L_TABLES = tuple(
    ["ic_sg_uk%d" % n for n in range(1, len(L_UK_ORDERS) + 2)]
    + ["ic_sg_ch%d" % n for n in range(1, len(L_CH_ORDERS) + 1)]
)
M_NAMES = list(itertools.permutations("amz"))
M_TABLES = tuple(
    ["ic_sg_mf%dc" % n for n in range(1, len(M_NAMES) + 1)]
    + ["ic_sg_mf%d" % n for n in range(1, len(M_NAMES) + 1)]
    + ["ic_sg_mi%d" % n for n in range(1, len(M_NAMES) + 1)]
)

SCRIPTGEN_TABLES = (
    "ic_sg_c3", "ic_sg_c4", "ic_sg_c5a", "ic_sg_c5b", "ic_sg_p3", "ic_sg_p4",
    "ic_sg_p5", "ic_sg_opt", "ic_sg_optuc", "ic_sg_filt", "ic_sg_cci", "ic_sg_locks", "ic_sg_part", "ic_sg_pmix", "ic_sg_sup",
    "ic_sg_uqnoop", "ic_sg_real",
) + L_TABLES

SCRIPTGEN_CLEANUP_SQL = "SET NOCOUNT ON;\n" + "".join(
    "DROP TABLE IF EXISTS dbo.%s;\n" % t for t in SCRIPTGEN_TABLES) + "".join(
    "DROP TABLE IF EXISTS icm.%s;\n" % t for t in M_TABLES) + """
IF SCHEMA_ID(N'icm') IS NOT NULL
    EXECUTE (N'DROP SCHEMA icm;');
IF EXISTS (SELECT 1/0 FROM sys.partition_schemes AS ps WHERE ps.name = N'ps_ic_sg')
    DROP PARTITION SCHEME ps_ic_sg;
IF EXISTS (SELECT 1/0 FROM sys.partition_functions AS pf WHERE pf.name = N'pf_ic_sg')
    DROP PARTITION FUNCTION pf_ic_sg;
"""


def _sg_rows(table, columns, values):
    """A 1,000-row INSERT. RN in a value expression is ROW_NUMBER(), so a unique
    key is easy to ask for."""
    rn = "ROW_NUMBER() OVER (ORDER BY (SELECT NULL))"
    return (
        "INSERT dbo.%s (%s)\nSELECT TOP (1000) %s\n"
        "FROM sys.all_columns AS ac1\nCROSS JOIN sys.all_columns AS ac2\n"
        "OPTION(MAXDOP 1);\n"
        % (table, columns, ", ".join(v.replace("RN", rn) for v in values))
    )


def _group_l_setup_sql():
    """Group L's tables, built in code because each shape comes in every
    creation order. Table N of a shape always has the Nth order of
    L_UK_ORDERS or L_CH_ORDERS."""
    indexes = {
        "uk": {
            "u": "CREATE UNIQUE INDEX ux_uk%(n)d ON dbo.ic_sg_uk%(n)d (k) INCLUDE (x);",
            "a": "CREATE INDEX ix_a_uk%(n)d ON dbo.ic_sg_uk%(n)d (k) INCLUDE (x, y, z);",
            "b": "CREATE INDEX ix_b_uk%(n)d ON dbo.ic_sg_uk%(n)d (k) INCLUDE (y);",
        },
        "ch": {
            "u": "CREATE UNIQUE INDEX ux_ch%(n)d ON dbo.ic_sg_ch%(n)d (k) INCLUDE (x);",
            "m": "CREATE INDEX ix_m_ch%(n)d ON dbo.ic_sg_ch%(n)d (k) INCLUDE (y);",
            "s": "CREATE INDEX ix_s_ch%(n)d ON dbo.ic_sg_ch%(n)d (k) INCLUDE (z);",
        },
    }

    def table(name):
        return (
            "CREATE TABLE dbo.%s (id integer NOT NULL CONSTRAINT pk_%s PRIMARY KEY, "
            "k integer NOT NULL, x integer NULL, y integer NULL, z integer NULL);\n"
            % (name, name)
        ) + _sg_rows(name, "id, k, x, y, z", ["RN", "RN", "1", "2", "3"])

    sql = ""
    for shape, orders in (("uk", L_UK_ORDERS), ("ch", L_CH_ORDERS)):
        for n, order in enumerate(orders, start=1):
            sql += table("ic_sg_%s%d" % (shape, n))
            sql += "\n".join(indexes[shape][o] % {"n": n} for o in order) + "\nGO\n"
    sql += table("ic_sg_uk7") + (
        "CREATE UNIQUE INDEX ux_a_uk7 ON dbo.ic_sg_uk7 (k) INCLUDE (x);\n"
        "CREATE UNIQUE INDEX ux_b_uk7 ON dbo.ic_sg_uk7 (k) INCLUDE (x, y);\n"
        "CREATE INDEX ix_uk7 ON dbo.ic_sg_uk7 (k) INCLUDE (x, y, z);\nGO\n"
    )
    # The seeks that give each ix_s_chN its usage term.
    sql += "".join(
        "SELECT s.z FROM dbo.ic_sg_ch%d AS s WITH (INDEX (ix_s_ch%d)) WHERE s.k = 1;\n"
        % (n, n)
        for n in range(1, len(L_CH_ORDERS) + 1)
    ) + "GO\n"
    return sql


def _group_m_setup_sql():
    """Group M's tables. In table N the three roles get the names in M_NAMES[N - 1]:
    the first letter goes to the foreign key (or IGNORE_DUP_KEY) index, the second
    to the wide plain unique index, the third to the non-unique one."""
    sql = "CREATE SCHEMA icm;\nGO\n"
    for n, (key, wide, mid) in enumerate(M_NAMES, start=1):
        f = "ic_sg_mf%d" % n
        sql += (
            "CREATE TABLE icm.%(f)s (id integer NOT NULL CONSTRAINT pk_%(f)s PRIMARY KEY, "
            "k integer NOT NULL, x integer NULL, y integer NULL, z integer NULL);\n"
            % {"f": f}
        ) + _sg_rows(f, "id, k, x, y, z", ["RN", "RN", "1", "2", "3"]).replace("INSERT dbo.", "INSERT icm.") + (
            "CREATE UNIQUE INDEX %(key)s_fk ON icm.%(f)s (k);\n"
            "CREATE TABLE icm.%(f)sc (id integer NOT NULL CONSTRAINT pk_%(f)sc PRIMARY KEY, "
            "k integer NOT NULL CONSTRAINT fk_%(f)sc REFERENCES icm.%(f)s (k));\n"
            "CREATE UNIQUE INDEX %(wide)s_wide ON icm.%(f)s (k) INCLUDE (x, y, z);\n"
            "CREATE INDEX %(mid)s_mid ON icm.%(f)s (k) INCLUDE (y);\nGO\n"
            % {"f": f, "key": key, "wide": wide, "mid": mid}
        )
        i = "ic_sg_mi%d" % n
        sql += (
            "CREATE TABLE icm.%(i)s (id integer NOT NULL CONSTRAINT pk_%(i)s PRIMARY KEY, "
            "k integer NOT NULL, x integer NULL, y integer NULL, z integer NULL);\n"
            % {"i": i}
        ) + _sg_rows(i, "id, k, x, y, z", ["RN", "RN", "1", "2", "3"]).replace("INSERT dbo.", "INSERT icm.") + (
            "CREATE UNIQUE INDEX %(key)s_skip ON icm.%(i)s (k) INCLUDE (x) WITH (IGNORE_DUP_KEY = ON);\n"
            "CREATE UNIQUE INDEX %(wide)s_wide ON icm.%(i)s (k) INCLUDE (x, y, z);\n"
            "CREATE INDEX %(mid)s_mid ON icm.%(i)s (k) INCLUDE (y);\nGO\n"
            % {"i": i, "key": key, "wide": wide, "mid": mid}
        )
    return sql


SCRIPTGEN_SETUP_SQL = SCRIPTGEN_CLEANUP_SQL + "GO\n" + """
CREATE TABLE dbo.ic_sg_opt (id integer NOT NULL CONSTRAINT pk_ic_sg_opt PRIMARY KEY, k integer NOT NULL, x integer NULL, y integer NULL);
""" + _sg_rows("ic_sg_opt", "id, k, x, y", ["RN", "RN", "1", "2"]) + """
CREATE UNIQUE INDEX ux_sg_opt ON dbo.ic_sg_opt (k) INCLUDE (x) WITH (IGNORE_DUP_KEY = ON, STATISTICS_NORECOMPUTE = ON);
CREATE INDEX ix_sg_opt ON dbo.ic_sg_opt (k) INCLUDE (y);
GO

CREATE TABLE dbo.ic_sg_optuc (id integer NOT NULL CONSTRAINT pk_ic_sg_optuc PRIMARY KEY, k integer NOT NULL, x integer NULL, CONSTRAINT uq_sg_optuc UNIQUE (k) WITH (IGNORE_DUP_KEY = ON));
""" + _sg_rows("ic_sg_optuc", "id, k, x", ["RN", "RN", "1"]) + """
CREATE INDEX ix_sg_optuc ON dbo.ic_sg_optuc (k) INCLUDE (x);
GO

CREATE TABLE dbo.ic_sg_filt (id integer NOT NULL CONSTRAINT pk_ic_sg_filt PRIMARY KEY, k integer NOT NULL, f integer NOT NULL);
""" + _sg_rows("ic_sg_filt", "id, k, f", ["RN", "RN", "1"]) + """
CREATE UNIQUE INDEX ux_sg_filt ON dbo.ic_sg_filt (k) WHERE f = 1 WITH (STATISTICS_NORECOMPUTE = ON);
GO

CREATE TABLE dbo.ic_sg_cci (id integer NOT NULL, k integer NOT NULL, x integer NULL, y integer NULL);
""" + _sg_rows("ic_sg_cci", "id, k, x, y", ["RN", "RN", "1", "2"]) + """
CREATE CLUSTERED COLUMNSTORE INDEX cci_sg_cci ON dbo.ic_sg_cci;
CREATE INDEX ix_a_sg_cci ON dbo.ic_sg_cci (k) INCLUDE (x);
CREATE INDEX ix_b_sg_cci ON dbo.ic_sg_cci (k) INCLUDE (y);
GO

CREATE TABLE dbo.ic_sg_locks (id integer NOT NULL CONSTRAINT pk_ic_sg_locks PRIMARY KEY, k integer NOT NULL, x integer NULL, y integer NULL);
""" + _sg_rows("ic_sg_locks", "id, k, x, y", ["RN", "RN", "1", "2"]) + """
CREATE INDEX ix_a_sg_locks ON dbo.ic_sg_locks (k) INCLUDE (x) WITH (ALLOW_PAGE_LOCKS = OFF, ALLOW_ROW_LOCKS = OFF);
CREATE INDEX ix_b_sg_locks ON dbo.ic_sg_locks (k) INCLUDE (y);
GO

CREATE PARTITION FUNCTION pf_ic_sg (integer) AS RANGE RIGHT FOR VALUES (100, 200);
GO
CREATE PARTITION SCHEME ps_ic_sg AS PARTITION pf_ic_sg ALL TO ([PRIMARY]);
GO

CREATE TABLE dbo.ic_sg_part (id integer NOT NULL, k integer NOT NULL, x integer NULL, y integer NULL, CONSTRAINT pk_ic_sg_part PRIMARY KEY (id) ON ps_ic_sg (id)) ON ps_ic_sg (id);
""" + _sg_rows("ic_sg_part", "id, k, x, y", ["RN", "RN", "1", "2"]) + """
CREATE INDEX ix_a_sg_part ON dbo.ic_sg_part (k) INCLUDE (x) WITH (STATISTICS_INCREMENTAL = ON) ON ps_ic_sg (id);
CREATE INDEX ix_b_sg_part ON dbo.ic_sg_part (k) INCLUDE (y) ON ps_ic_sg (id);
GO

/* Group N: partition 2 is PAGE compressed, partitions 1 and 3 are not */
CREATE TABLE dbo.ic_sg_pmix (id integer NOT NULL, k integer NOT NULL, CONSTRAINT pk_ic_sg_pmix PRIMARY KEY (id) ON ps_ic_sg (id)) ON ps_ic_sg (id);
""" + _sg_rows("ic_sg_pmix", "id, k", ["RN", "RN"]) + """
ALTER INDEX pk_ic_sg_pmix ON dbo.ic_sg_pmix REBUILD PARTITION = 2 WITH (DATA_COMPRESSION = PAGE);
GO

CREATE TABLE dbo.ic_sg_sup (id integer NOT NULL CONSTRAINT pk_ic_sg_sup PRIMARY KEY, a integer NULL, b integer NULL, c integer NULL);
""" + _sg_rows("ic_sg_sup", "id, a, b, c", ["RN", "RN", "1", "2"]) + """
CREATE INDEX ix_sg_sup_ab ON dbo.ic_sg_sup (a, b) INCLUDE (c);
CREATE INDEX ix_sg_sup_a ON dbo.ic_sg_sup (a) INCLUDE (c);
GO

CREATE TABLE dbo.ic_sg_uqnoop (id integer NOT NULL CONSTRAINT pk_ic_sg_uqnoop PRIMARY KEY, k integer NOT NULL, x integer NULL, CONSTRAINT uq_sg_uqnoop UNIQUE (k));
""" + _sg_rows("ic_sg_uqnoop", "id, k, x", ["RN", "RN", "1"]) + """
CREATE UNIQUE INDEX ux_sg_uqnoop ON dbo.ic_sg_uqnoop (k) INCLUDE (x);
GO

CREATE TABLE dbo.ic_sg_real (id integer NOT NULL CONSTRAINT pk_ic_sg_real PRIMARY KEY, a integer NULL, b integer NULL, c integer NULL, d integer NULL);
""" + _sg_rows("ic_sg_real", "id, a, b, c, d", ["RN", "RN", "1", "2", "3"]) + """
CREATE INDEX ix_sg_real_sup ON dbo.ic_sg_real (a, b) INCLUDE (c);
CREATE INDEX ix_sg_real_sub ON dbo.ic_sg_real (a) INCLUDE (d);
GO

/* Group K, case 1: the key is backed by ux_z3_code, which loses on name. */
CREATE TABLE dbo.ic_sg_p3 (pid integer NOT NULL CONSTRAINT pk_ic_sg_p3 PRIMARY KEY, code integer NOT NULL, e1 integer NULL, e2 integer NULL);
CREATE UNIQUE INDEX ux_z3_code ON dbo.ic_sg_p3 (code) INCLUDE (e1);
CREATE TABLE dbo.ic_sg_c3 (cid integer NOT NULL CONSTRAINT pk_ic_sg_c3 PRIMARY KEY, code integer NOT NULL, CONSTRAINT fk_ic_sg_c3 FOREIGN KEY (code) REFERENCES dbo.ic_sg_p3 (code));
CREATE UNIQUE INDEX ux_a3_code ON dbo.ic_sg_p3 (code) INCLUDE (e2);
GO

/* Group K, case 2: the key is backed by ux_a4_code, which wins on name. */
CREATE TABLE dbo.ic_sg_p4 (pid integer NOT NULL CONSTRAINT pk_ic_sg_p4 PRIMARY KEY, code integer NOT NULL, e1 integer NULL, e2 integer NULL);
CREATE UNIQUE INDEX ux_a4_code ON dbo.ic_sg_p4 (code) INCLUDE (e1);
CREATE TABLE dbo.ic_sg_c4 (cid integer NOT NULL CONSTRAINT pk_ic_sg_c4 PRIMARY KEY, code integer NOT NULL, CONSTRAINT fk_ic_sg_c4 FOREIGN KEY (code) REFERENCES dbo.ic_sg_p4 (code));
CREATE UNIQUE INDEX ux_z4_code ON dbo.ic_sg_p4 (code) INCLUDE (e2);
GO

/*
Group K, case 3: both indexes back a key. Each key is created while only its own
index could back it: FK 1 on ux_z5_code, then ux_a5_code, then ux_z5_code goes
away so FK 2 can only pick ux_a5_code, then ux_z5_code comes back and FK 1 is
trusted again.
*/
CREATE TABLE dbo.ic_sg_p5 (pid integer NOT NULL CONSTRAINT pk_ic_sg_p5 PRIMARY KEY, code integer NOT NULL, e1 integer NULL, e2 integer NULL);
CREATE UNIQUE INDEX ux_z5_code ON dbo.ic_sg_p5 (code) INCLUDE (e1);
CREATE TABLE dbo.ic_sg_c5a (cid integer NOT NULL CONSTRAINT pk_ic_sg_c5a PRIMARY KEY, code integer NOT NULL, CONSTRAINT fk_ic_sg_c5a FOREIGN KEY (code) REFERENCES dbo.ic_sg_p5 (code));
CREATE UNIQUE INDEX ux_a5_code ON dbo.ic_sg_p5 (code) INCLUDE (e2);
ALTER INDEX ux_z5_code ON dbo.ic_sg_p5 DISABLE;
CREATE TABLE dbo.ic_sg_c5b (cid integer NOT NULL CONSTRAINT pk_ic_sg_c5b PRIMARY KEY, code integer NOT NULL, CONSTRAINT fk_ic_sg_c5b FOREIGN KEY (code) REFERENCES dbo.ic_sg_p5 (code));
ALTER INDEX ux_z5_code ON dbo.ic_sg_p5 REBUILD;
ALTER TABLE dbo.ic_sg_c5a WITH CHECK CHECK CONSTRAINT fk_ic_sg_c5a;
GO
""" + _group_l_setup_sql() + _group_m_setup_sql()

# Reads back what a rebuilt index kept, then inserts a duplicate key. The 1000000
# range is above the fixture's rows, so only the two new rows can collide.
OPTION_PROBE_SQL = """
SELECT marker = N'OPTS', ignore_dup_key = i.ignore_dup_key, no_recompute = s.no_recompute
FROM sys.indexes AS i
JOIN sys.stats AS s
  ON  s.object_id = i.object_id
  AND s.stats_id = i.index_id
WHERE i.object_id = OBJECT_ID(N'dbo.%(t)s')
AND   i.name = N'%(i)s';
BEGIN TRY
    INSERT dbo.%(t)s (id, k) VALUES (1000001, 1000000), (1000002, 1000000);
    SELECT marker = N'DUP', outcome = N'ignored', n = COUNT_BIG(*) FROM dbo.%(t)s WHERE k = 1000000;
END TRY
BEGIN CATCH
    SELECT marker = N'DUP', outcome = N'error', n = ERROR_NUMBER();
END CATCH;
"""

# Reads back the included columns of one index, for a merge whose effect is the
# include list rather than an option.
INCLUDES_PROBE_SQL = """
SELECT
    marker = N'INCL',
    includes =
        STUFF
        (
            (
                SELECT
                    N',' + c.name
                FROM sys.index_columns AS ic
                JOIN sys.columns AS c
                  ON  c.object_id = ic.object_id
                  AND c.column_id = ic.column_id
                WHERE ic.object_id = i.object_id
                AND   ic.index_id = i.index_id
                AND   ic.is_included_column = 1
                ORDER BY
                    c.name
                FOR XML PATH(N'')
            ),
            1,
            1,
            N''
        )
FROM sys.indexes AS i
WHERE i.object_id = OBJECT_ID(N'dbo.%(t)s')
AND   i.name = N'%(i)s';
"""

# Reads back the lock and incremental-statistics options of one index.
LOCKS_PROBE_SQL = """
SELECT
    marker = N'LOCKS',
    allow_page_locks = i.allow_page_locks,
    allow_row_locks = i.allow_row_locks,
    is_incremental = s.is_incremental
FROM sys.indexes AS i
JOIN sys.stats AS s
  ON  s.object_id = i.object_id
  AND s.stats_id = i.index_id
WHERE i.object_id = OBJECT_ID(N'dbo.%(t)s')
AND   i.name = N'%(i)s';
"""

# Reads back the compression of every partition of one index.
PARTITION_PROBE_SQL = """
SELECT
    marker = N'PARTS',
    compression =
        STUFF
        (
            (
                SELECT
                    N',' + p.data_compression_desc
                FROM sys.partitions AS p
                WHERE p.object_id = i.object_id
                AND   p.index_id = i.index_id
                ORDER BY
                    p.partition_number
                FOR XML PATH(N'')
            ),
            1,
            1,
            N''
        )
FROM sys.indexes AS i
WHERE i.object_id = OBJECT_ID(N'dbo.%(t)s')
AND   i.name = N'%(i)s';
"""

# Group M's probes: an orphan child row has to fail with 547, and a duplicate key
# has to be skipped, after the scripts have run.
M_FK_PROBE_SQL = """
BEGIN TRY
    INSERT icm.%(t)sc (id, k) VALUES (1000001, 1000000);
    SELECT marker = N'%(m)s', outcome = N'inserted', n = 0;
END TRY
BEGIN CATCH
    SELECT marker = N'%(m)s', outcome = N'error', n = ERROR_NUMBER();
END CATCH;
"""

M_IDK_PROBE_SQL = """
BEGIN TRY
    INSERT icm.%(t)s (id, k) VALUES (1000001, 1000000), (1000002, 1000000);
    SELECT marker = N'%(m)s', outcome = N'inserted', n = COUNT_BIG(*) FROM icm.%(t)s WHERE k = 1000000;
END TRY
BEGIN CATCH
    SELECT marker = N'%(m)s', outcome = N'error', n = ERROR_NUMBER();
END CATCH;
"""

# Group L's duplicate insert, one per table, each with its own marker. Same key
# range as above, so only the two new rows can collide.
DUP_PROBE_SQL = """
BEGIN TRY
    INSERT dbo.%(t)s (id, k) VALUES (1000001, 1000000), (1000002, 1000000);
    SELECT marker = N'%(m)s', outcome = N'inserted', n = COUNT_BIG(*) FROM dbo.%(t)s WHERE k = 1000000;
END TRY
BEGIN CATCH
    SELECT marker = N'%(m)s', outcome = N'error', n = ERROR_NUMBER();
END CATCH;
"""


# Group O: dedupe rule fixes. Tables in the Crap database; the case-sensitive
# fixture lives in its own database, built and dropped around the run.
#
#   ic_ib_f22      a unique constraint, a key subset carrying an include (which
#                  Rule 7.5 promotes to replace the constraint) and the wider
#                  index Rule 6 first merged that include into.
#   ic_ib_f24      a unique constraint and two key duplicates with different
#                  includes, so Rule 5 writes a note on both and Rule 7.6 finishes.
#   ic_ib_node     a graph node table: a plain key subset pair (control) and a
#                  unique index on $node_id that duplicates the table's own.
#   ic_ib_edge     a graph edge table: two indexes on $from_id and $to_id.
#                  Both graph tables are built only on SQL Server 2017 and later.
CASE_DATABASE = "CrapCS"

DEDUPE_FIX_TABLES = ("ic_ib_f22", "ic_ib_f24", "ic_ib_edge", "ic_ib_node")

DEDUPE_FIX_CLEANUP_SQL = "SET NOCOUNT ON;\n" + "".join(
    "DROP TABLE IF EXISTS dbo.%s;\n" % t for t in DEDUPE_FIX_TABLES)

DEDUPE_FIX_SETUP_SQL = DEDUPE_FIX_CLEANUP_SQL + "GO\n" + """
CREATE TABLE dbo.ic_ib_f22 (id integer NOT NULL CONSTRAINT pk_ic_ib_f22 PRIMARY KEY, c integer NOT NULL, b integer NOT NULL, d integer NOT NULL, CONSTRAINT uq_ib_f22 UNIQUE (c));
""" + _sg_rows("ic_ib_f22", "id, c, b, d", ["RN", "RN", "1", "2"]) + """
CREATE INDEX ix_ib_f22_c_d ON dbo.ic_ib_f22 (c) INCLUDE (d);
CREATE INDEX ix_ib_f22_cb ON dbo.ic_ib_f22 (c, b);
GO

CREATE TABLE dbo.ic_ib_f24 (id integer NOT NULL CONSTRAINT pk_ic_ib_f24 PRIMARY KEY, c integer NOT NULL, d integer NOT NULL, e integer NOT NULL, CONSTRAINT uq_ib_f24 UNIQUE (c));
""" + _sg_rows("ic_ib_f24", "id, c, d, e", ["RN", "RN", "1", "2"]) + """
CREATE INDEX ix_ib_f24_c_d ON dbo.ic_ib_f24 (c) INCLUDE (d);
CREATE INDEX ix_ib_f24_c_e ON dbo.ic_ib_f24 (c) INCLUDE (e);
GO

/* Graph tables need SQL Server 2017, so the DDL goes through EXECUTE: a 2016 server would refuse the AS NODE syntax when parsing the batch */
IF CONVERT(integer, SERVERPROPERTY('ProductMajorVersion')) >= 14
BEGIN
    EXECUTE (N'CREATE TABLE dbo.ic_ib_node (id integer NOT NULL, nm integer NOT NULL) AS NODE;');
    EXECUTE (N'CREATE TABLE dbo.ic_ib_edge (weight integer NOT NULL) AS EDGE;');
    EXECUTE (N'INSERT dbo.ic_ib_node (id, nm) SELECT TOP (50) ROW_NUMBER() OVER (ORDER BY (SELECT NULL)), 1 FROM sys.all_columns AS ac;');
    EXECUTE (N'INSERT dbo.ic_ib_edge ($from_id, $to_id, weight) SELECT a.$node_id, b.$node_id, 1 FROM dbo.ic_ib_node AS a JOIN dbo.ic_ib_node AS b ON b.id = a.id + 1;');
    EXECUTE (N'CREATE INDEX ix_ib_e_from ON dbo.ic_ib_edge ($from_id) INCLUDE (weight);');
    EXECUTE (N'CREATE INDEX ix_ib_e_from_to ON dbo.ic_ib_edge ($from_id, $to_id);');
    EXECUTE (N'CREATE INDEX ix_ib_n_a ON dbo.ic_ib_node (id) INCLUDE (nm);');
    EXECUTE (N'CREATE INDEX ix_ib_n_b ON dbo.ic_ib_node (id, nm);');
    EXECUTE (N'CREATE UNIQUE INDEX ux_ib_n_nodeid ON dbo.ic_ib_node ($node_id);');
END;
GO
"""

# Group O, case-sensitive database. On a case-insensitive server the temp tables
# the procedure builds take the server collation, so a column [ab] and a column
# [AB] of this database compared as the same column. Both tables below hold a
# pair of indexes that are only "duplicates" under that comparison:
#   ic_cs_sub  ix_cs_ab (ab) beside ix_cs_AB_x (AB, x): a false Key Subset
#   ic_cs_uc   a unique constraint on (ab) beside a plain index on (AB): a false
#              Unique Constraint Replacement, which would drop the constraint
# ic_cs_real is the control: a real key subset in the same database.
CASE_SETUP_SQL = """
SET NOCOUNT ON;
IF DB_ID(N'%(db)s') IS NOT NULL
BEGIN
    ALTER DATABASE %(db)s SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE %(db)s;
END;
CREATE DATABASE %(db)s COLLATE Latin1_General_CS_AS;
""" % {"db": CASE_DATABASE}

CASE_FIXTURE_SQL = """
SET NOCOUNT ON;
CREATE TABLE dbo.ic_cs_sub (id integer NOT NULL CONSTRAINT pk_ic_cs_sub PRIMARY KEY, ab integer NOT NULL, AB integer NOT NULL, x integer NOT NULL);
""" + _sg_rows("ic_cs_sub", "id, ab, AB, x", ["RN", "RN", "RN", "1"]) + """
CREATE INDEX ix_cs_ab ON dbo.ic_cs_sub (ab);
CREATE INDEX ix_cs_AB_x ON dbo.ic_cs_sub (AB, x);
GO

CREATE TABLE dbo.ic_cs_uc (id integer NOT NULL CONSTRAINT pk_ic_cs_uc PRIMARY KEY, ab integer NOT NULL, AB integer NOT NULL, CONSTRAINT uq_cs_ab UNIQUE (ab));
""" + _sg_rows("ic_cs_uc", "id, ab, AB", ["RN", "RN", "RN"]) + """
CREATE INDEX ix_cs_AB ON dbo.ic_cs_uc (AB);
GO

CREATE TABLE dbo.ic_cs_real (id integer NOT NULL CONSTRAINT pk_ic_cs_real PRIMARY KEY, a integer NOT NULL, b integer NOT NULL);
""" + _sg_rows("ic_cs_real", "id, a, b", ["RN", "RN", "1"]) + """
CREATE INDEX ix_cs_real_a ON dbo.ic_cs_real (a);
CREATE INDEX ix_cs_real_ab ON dbo.ic_cs_real (a, b);
GO
"""

CASE_CLEANUP_SQL = """
IF DB_ID(N'%(db)s') IS NOT NULL
BEGIN
    ALTER DATABASE %(db)s SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE %(db)s;
END;
""" % {"db": CASE_DATABASE}


def exec_in_rolled_back_transaction(server, password, scripts, probe_sql):
    """
    Run generated scripts for real, then a probe, inside a transaction that is
    always rolled back, and return (stdout, errors).

    Reading a script is not the same as running it: an option the script leaves
    out is only visible in sys.indexes afterwards, and a duplicate insert only
    shows whether it is skipped or fails once the rebuilt index is in place.
    """
    sql = "SET NOCOUNT ON;\nBEGIN TRANSACTION;\n%s\n%s\nROLLBACK TRANSACTION;\n" % (
        "\n".join(scripts), probe_sql)
    stdout, stderr = run_sql_script(server, password, sql)
    return stdout, sql_errors(stdout, stderr)


def probe_fields(stdout, marker):
    """The tab-split fields after the marker on the first output line that has it."""
    for line in stdout.split("\n"):
        if line.startswith(marker + "\t"):
            return [c.strip() for c in line.split("\t")][1:]
    return None


def run_sqlcmd(server, password, input_file=None, query=None,
               database=TEST_DATABASE, timeout=600):
    """Run SQL from a file or a query string and capture output."""
    cmd = [
        *_sqlcmd_prefix(),
        "-S", server, "-U", "sa", "-P", password,
        "-d", database,
        "-y", "8000",  # -W would cut the scripts at 256 characters
        "-s", "\t",  # tab delimiter
    ]
    if input_file is not None:
        cmd += ["-i", input_file]
    else:
        cmd += ["-Q", query]

    result = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
    # Without -W every column is padded, so trim each one here
    stdout = "\n".join("\t".join(c.strip() for c in line.split("\t"))
                       for line in result.stdout.split("\n"))
    return stdout, result.stderr


def run_sql_script(server, password, sql, database=TEST_DATABASE, timeout=600):
    """Run a multi-batch script (one containing GO) through a temp file."""
    path = None
    try:
        handle, path = tempfile.mkstemp(suffix=".sql", prefix="ic_rule_cov_")
        with os.fdopen(handle, "w") as f:
            f.write(sql)
        return run_sqlcmd(server, password, input_file=path,
                          database=database, timeout=timeout)
    finally:
        if path and os.path.exists(path):
            os.remove(path)


def sql_errors(stdout, stderr):
    """
    Every SQL error worth failing a fixture over, from both streams.

    go-sqlcmd reports SQL errors on stdout, and severities 17-19 matter as much
    as 16 -- an earlier version of this looked for the literal "Level 16" on
    stderr only, which is how adversarial_test.sql managed to fail on every run
    for months while the suite stayed green.
    """
    # Level 16-19 are the usual "this statement failed" errors. Msg 4060 and
    # Msg 911 ("Cannot open database") are only Level 11, but they mean the
    # script never ran at all -- a missing scratch database, exactly the failure
    # that once left this suite silently green on a fresh instance. Catch those
    # explicitly so they fail loudly too.
    pattern = r"Msg (?:\d+, Level 1[6-9]|4060|911)[^\n]*"
    return (re.findall(pattern, stdout or "") +
            re.findall(pattern, stderr or ""))


def parse_output(stdout):
    """
    Parse sp_IndexCleanup tab-delimited output into rows.

    Bounded to the script result set: the procedure emits several result sets and
    the later ones share nothing but a tab delimiter, so parsing stops at the
    blank line that ends this one. That bound matters here because most of the
    assertions below are assertions of absence.

    Column order, verified empirically against the running procedure:
        script_type, additional_info, database_name, schema_name, table_name,
        index_name, consolidation_rule, target_index_name, superseded_info,
        index_size_gb, index_rows, index_reads, index_writes,
        original_index_definition, script
    """
    rows = []
    lines = stdout.split("\n")
    headers = None
    started = False

    for line in lines:
        if headers is None:
            if "script_type" in line and "index_name" in line:
                headers = [h.strip() for h in line.split("\t")]
            continue

        if line.startswith("---"):
            continue

        if not line.strip():
            if started:
                break
            continue

        cols = [c.strip() for c in line.split("\t")]
        if len(cols) >= len(headers):
            rows.append(dict(zip(headers, cols)))
            started = True

    return rows


def parse_findings(stdout):
    """
    Parse the advisory findings result sets (FILTERED INDEXES NEEDING INCLUDED
    COLUMNS and the others) into rows. They come after the script result set
    parse_output stops at, each with a header that starts with finding_type, and
    each set ends at the blank line sqlcmd prints after it.
    """
    rows = []
    headers = None

    for line in stdout.split("\n"):
        if not line.strip():
            headers = None
            continue
        cols = [c.strip() for c in line.split("\t")]
        if cols[0] == "finding_type" and "index_name" in cols:
            headers = cols
            continue
        if headers is None or line.startswith("---"):
            continue
        if len(cols) >= len(headers):
            rows.append(dict(zip(headers, cols)))

    return rows


def find_rows(rows, **filters):
    """Find rows matching all filter criteria."""
    matches = []
    for row in rows:
        match = True
        for key, value in filters.items():
            if key.endswith("__like"):
                col = key[:-6]
                if col not in row or value.lower() not in row[col].lower():
                    match = False
                    break
            elif key.endswith("__in"):
                col = key[:-4]
                if col not in row or row[col] not in value:
                    match = False
                    break
            else:
                if key not in row or row[key] != value:
                    match = False
                    break
        if match:
            matches.append(row)
    return matches


def dedupe_rows(rows, index_name):
    """Every dedupe-action row for an index. Compression rows are not included."""
    return [
        r for r in rows
        if r.get("index_name") == index_name
        and r.get("script_type") in DEDUPE_SCRIPT_TYPES
    ]


def get_uptime_days(server, password):
    """Server uptime in days, as the procedure itself computes it."""
    stdout, _ = run_sqlcmd(
        server, password, database="master",
        query="SET NOCOUNT ON; SELECT uptime = DATEDIFF(SECOND, osi.sqlserver_start_time,"
              " SYSDATETIME()) / 86400 FROM sys.dm_os_sys_info AS osi;",
    )
    for line in stdout.split("\n"):
        line = line.strip()
        if line.isdigit():
            return int(line)
    raise RuntimeError("Could not read server uptime:\n%s" % stdout)


def get_usage_window_days(server, password, database_name):
    """Days since the latest of server start, last restore and create_date of one
    database, as the procedure computes its usage window."""
    stdout, _ = run_sqlcmd(
        server, password, database="master",
        query="SET NOCOUNT ON; SELECT window_days = DATEDIFF(SECOND, (SELECT MAX(v.d)"
              " FROM (VALUES (osi.sqlserver_start_time), (sd.create_date),"
              " ((SELECT MAX(rh.restore_date) FROM msdb.dbo.restorehistory AS rh"
              " WHERE rh.destination_database_name = sd.name))) AS v (d)), SYSDATETIME()) / 86400"
              " FROM sys.databases AS sd CROSS JOIN sys.dm_os_sys_info AS osi"
              " WHERE sd.name = N'%s';" % database_name,
    )
    for line in stdout.splitlines():
        line = line.strip()
        if line.isdigit():
            return int(line)
    raise RuntimeError("Could not read the usage window of %s: %s" % (database_name, stdout))


def get_database_id(server, password, database_name):
    """
    A database's database_id, or None if it does not exist.

    Group F needs this because the procedure's database cursor is
    ORDER BY database_id: the id, not the name, is what decides which database
    the loop processes first.
    """
    stdout, _ = run_sqlcmd(
        server, password, database="master",
        query="SET NOCOUNT ON; SELECT database_id = DB_ID('%s');" % database_name,
    )
    for line in stdout.split("\n"):
        line = line.strip()
        if line.isdigit():
            return int(line)
    return None


def run_wide(server, password, query):
    """
    Run a procedure call with room for long script columns. By default sqlcmd
    cuts an nvarchar(max) value at 256 characters.
    """
    return run_sql_script(server, password,
                          ":setvar SQLCMDMAXVARTYPEWIDTH 8000\n" + query + "\n",
                          database="master")


def run_proc(server, password, table_name, extra="", debug=False):
    """Run sp_IndexCleanup scoped to one table and return (rows, stdout)."""
    query = (
        "EXECUTE master.dbo.sp_IndexCleanup "
        "@database_name = '%s', @schema_name = 'dbo', @table_name = '%s'%s%s;"
        % (TEST_DATABASE, table_name, extra, ", @debug = 1" if debug else "")
    )
    stdout, _ = run_wide(server, password, query)
    return parse_output(stdout), stdout


def run_proc_schema(server, password, schema_name, extra=""):
    """Run sp_IndexCleanup over every table of one schema and return (rows, stdout)."""
    query = (
        "EXECUTE master.dbo.sp_IndexCleanup "
        "@database_name = '%s', @schema_name = '%s'%s;"
        % (TEST_DATABASE, schema_name, extra)
    )
    stdout, _ = run_wide(server, password, query)
    return parse_output(stdout), stdout


def run_proc_all_databases(server, password, table_name, extra=""):
    """
    Run sp_IndexCleanup across every database on the instance, scoped to one
    table, and return (rows, stdout).

    @get_all_databases = 1 is the entire point: it is the only way to make the
    procedure loop, and the loop is what Group F is testing. @table_name keeps it
    cheap -- every database without that table is dismissed immediately.
    """
    query = (
        "EXECUTE master.dbo.sp_IndexCleanup "
        "@get_all_databases = 1, @schema_name = 'dbo', @table_name = '%s'%s;"
        % (table_name, extra)
    )
    stdout, _ = run_wide(server, password, query)
    return parse_output(stdout), stdout


# ---- Group A, per-database usage window (issue 907) ----

WINDOW_PROC = "sp_IndexCleanup_zz_window"
WINDOW_DATABASES = ["ic_win_old", "ic_win_mid", "ic_win_fresh",
                    "ic_win_restored", "ic_win_replaced", "ic_win_autoclose",
                    "ic_win_edge"]
WINDOW_SERVER_START_DAYS = 12
# 23.5 hours on top of the whole days. A window of N days and 23.5 hours crosses
# N + 1 midnights unless the test runs after 23:30, so counting midnights
# reports N + 1 days where N is right.
WINDOW_PART_DAY_MINUTES = 23 * 60 + 30
# Minutes the scratch proc moves each database's create_date back, so a database
# created seconds ago can stand in for an old one. A restored copy and a fresh
# database are left alone: they are the ones whose window is their own.
WINDOW_CREATE_SHIFT = {
    "ic_win_old": -30 * 1440,
    "ic_win_mid": -10 * 1440,
    "ic_win_replaced": -30 * 1440,
    "ic_win_autoclose": -30 * 1440,
    "ic_win_edge": -(7 * 1440 + WINDOW_PART_DAY_MINUTES),
}
WINDOW_BACKUP = "ic_win_907.bak"

# The backup file path in the default backup directory, either path separator.
# InstanceDefaultBackupPath is NULL before SQL Server 2019, so fall back to the
# default data directory there, and drop its trailing separator.
WINDOW_FILE_SQL = """
DECLARE
    @dir nvarchar(400) =
        CONVERT
        (
            nvarchar(400),
            ISNULL
            (
                SERVERPROPERTY('InstanceDefaultBackupPath'),
                SERVERPROPERTY('InstanceDefaultDataPath')
            )
        ),
    @f nvarchar(520),
    @s nvarchar(max);
SELECT
    @dir = IIF(RIGHT(@dir, 1) IN (N'\\', N'/'), LEFT(@dir, LEN(@dir) - 1), @dir);
SELECT
    @f = @dir + IIF(@dir LIKE N'%\\%', N'\\', N'/') + N'""" + WINDOW_BACKUP + """';
"""


def _window_fixture_sql(name):
    return """
IF DB_ID(N'%(n)s') IS NOT NULL
BEGIN
    ALTER DATABASE %(n)s SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE %(n)s;
END;
CREATE DATABASE %(n)s;
GO
USE %(n)s;
GO
CREATE TABLE dbo.ic_win_t (id integer NOT NULL, col_a integer NOT NULL, col_b integer NOT NULL, CONSTRAINT pk_ic_win_t PRIMARY KEY CLUSTERED (id));
CREATE INDEX ix_win_never_read ON dbo.ic_win_t (col_a);
%(dupe)sINSERT INTO dbo.ic_win_t (id, col_a, col_b)
SELECT TOP (2000) ROW_NUMBER() OVER (ORDER BY (SELECT NULL)), ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) %% 50, 1
FROM sys.all_columns AS ac1 CROSS JOIN sys.all_columns AS ac2 OPTION(MAXDOP 1);
GO
/* 120 single-row writes that touch both indexes, so the per-day columns differ between a 10 and a 12 day window */
DECLARE @i integer = 1;
WHILE @i <= 120
BEGIN
    UPDATE dbo.ic_win_t SET col_a = col_a + 1 WHERE id = 1;
    SET @i += 1;
END;
GO
USE master;
GO
""" % {"n": name,
       # A duplicate gives ic_win_fresh a removable index without Rule 1, so its
       # per-day columns are filled in on a window shorter than a day.
       "dupe": "CREATE INDEX ix_win_dupe ON dbo.ic_win_t (col_a);\n"
               if name == "ic_win_fresh" else ""} + ("""ALTER DATABASE %s SET AUTO_CLOSE ON;
GO
""" % name if name == "ic_win_autoclose" else "")


def _window_restore_sql(target, replace):
    """RESTORE of the ic_win_old backup as <target>, files placed beside the source's."""
    return WINDOW_FILE_SQL + """
DECLARE
    @d nvarchar(520) = (SELECT TOP (1) mf.physical_name FROM sys.master_files AS mf WHERE mf.database_id = DB_ID(N'ic_win_old') AND mf.type = 0),
    @l nvarchar(520) = (SELECT TOP (1) mf.physical_name FROM sys.master_files AS mf WHERE mf.database_id = DB_ID(N'ic_win_old') AND mf.type = 1);
SELECT
    @s = N'RESTORE DATABASE %(t)s FROM DISK = N''' + @f + N''' WITH %(r)s MOVE N''ic_win_old'' TO N''' + REPLACE(@d, N'ic_win_old', N'%(t)s') + N''', MOVE N''ic_win_old_log'' TO N''' + REPLACE(@l, N'ic_win_old', N'%(t)s') + N''';';
EXECUTE (@s);
GO
""" % {"t": target, "r": "REPLACE," if replace else ""}


def _window_setup_sql():
    sql = "".join(_window_fixture_sql(n) for n in WINDOW_DATABASES
                  if n != "ic_win_restored")
    sql += WINDOW_FILE_SQL + """
SELECT
    @s = N'BACKUP DATABASE ic_win_old TO DISK = N''' + @f + N''' WITH INIT;';
EXECUTE (@s);
GO
"""
    sql += _window_restore_sql("ic_win_restored", False)
    sql += _window_restore_sql("ic_win_replaced", True)
    return sql


def _window_cleanup_sql():
    sql = ""
    for n in WINDOW_DATABASES:
        sql += """
IF DB_ID(N'%(n)s') IS NOT NULL
BEGIN
    ALTER DATABASE %(n)s SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE %(n)s;
END;
EXECUTE msdb.dbo.sp_delete_database_backuphistory @database_name = N'%(n)s';
GO
""" % {"n": n}
    sql += """
DROP PROCEDURE IF EXISTS dbo.%s;
GO
""" % WINDOW_PROC
    sql += WINDOW_FILE_SQL + """
BEGIN TRY
    EXECUTE master.sys.xp_delete_files @f;
END TRY
BEGIN CATCH
END CATCH;
GO
"""
    return sql


def _window_scratch_proc_sql():
    """A copy of the procedure under another name, with the server start pinned
    12 days and 23.5 hours back and create_date moved per database (WINDOW_CREATE_SHIFT). The
    lab is up about a week and a CI container for minutes, so a restored
    database on a server that has been up a long time cannot happen on its own.
    Returns None when the two pinned sources are not found as expected."""
    src = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..",
                       "sp_IndexCleanup.sql")
    with open(src, encoding="utf-8-sig") as f:
        text = f.read()
    alter = r"ALTER PROCEDURE\s+dbo\.sp_IndexCleanup(?![A-Za-z_])"
    m = re.search(alter, text)
    if m is None:
        return None
    body = re.sub(alter, "CREATE OR ALTER PROCEDURE dbo.%s" % WINDOW_PROC,
                  text[m.start():], count=1)
    start = "osi.sqlserver_start_time"
    create = "create_date = sd.create_date,"
    if body.count(start) != 2 or body.count(create) != 1:
        return None
    body = body.replace(
        start, "DATEADD(MINUTE, -%d, SYSDATETIME())"
        % (WINDOW_SERVER_START_DAYS * 1440 + WINDOW_PART_DAY_MINUTES))
    cases = " ".join("WHEN N'%s' THEN %d" % (k, v)
                     for k, v in WINDOW_CREATE_SHIFT.items())
    body = body.replace(
        create, "create_date = DATEADD(MINUTE, CASE sd.name %s ELSE 0 END, sd.create_date)," % cases)
    return "SET QUOTED_IDENTIFIER ON;\nGO\n" + body + "\nGO\n"


def parse_summary(stdout):
    """The summary result set (level, database_info, ...) as dict rows."""
    rows = []
    headers = None
    for line in stdout.split("\n"):
        if headers is None:
            if line.startswith("level\tdatabase_info"):
                headers = [h.strip() for h in line.split("\t")]
            continue
        if line.startswith("---"):
            continue
        if not line.strip():
            break
        cols = [c.strip() for c in line.split("\t")]
        if len(cols) >= len(headers):
            rows.append(dict(zip(headers, cols)))
    return rows


def run_window_tests(server, password, assert_test):
    """Group A-Window: each database is judged on its own usage window."""
    grp = "A-Window"
    proc = _window_scratch_proc_sql()
    assert_test(grp, "setup: server start and create_date sources found in the procedure",
                proc is not None, "pattern not found the expected number of times")
    if proc is None:
        return
    try:
        run_sql_script(server, password, _window_cleanup_sql(), database="master")
        out, err = run_sql_script(server, password, _window_setup_sql(), database="master")
        errors = sql_errors(out, err)
        assert_test(grp, "setup: scratch databases built and restored",
                    not errors, str(errors[:2]))
        out, err = run_sql_script(server, password, proc, database="master")
        errors = sql_errors(out, err)
        assert_test(grp, "setup: scratch procedure created", not errors, str(errors[:2]))
        if errors:
            return

        query = ("EXECUTE master.dbo.%s @get_all_databases = 1, @include_databases = N'%s'"
                 % (WINDOW_PROC, ",".join(WINDOW_DATABASES)))
        stdout, _ = run_sqlcmd(server, password, database="master", query=query + ";")
        rows = parse_output(stdout)
        summary = parse_summary(stdout)
        db_rows = {r["database_info"]: r for r in summary if r["level"] == "DATABASE"}

        def reason(name):
            return db_rows.get(name, {}).get("usage_since_reason", "")

        def unused(name, rule_rows):
            return [r for r in rule_rows if r.get("database_name") == name
                    and "unused index" in (r.get("consolidation_rule") or "").lower()]

        skip_note = "Unused Index rule skipped for this database"
        assert_test(grp, "positive control: a DATABASE row for each scratch database",
                    all(n in db_rows for n in WINDOW_DATABASES),
                    "found %s" % sorted(db_rows))
        assert_test(grp, "database older than the server uptime: window is the server start",
                    reason("ic_win_old").startswith("Server start")
                    and skip_note not in reason("ic_win_old"), reason("ic_win_old"))
        label_server = ("Unused Index (WARNING: Server uptime < 14 days - "
                        "usage data may be incomplete)")
        assert_test(grp, "server-start window under 14 days keeps the original warning label",
                    len(find_rows(rows, database_name="ic_win_old",
                                  index_name="ix_win_never_read",
                                  consolidation_rule=label_server)) == 1,
                    str([r.get("consolidation_rule") for r in unused("ic_win_old", rows)]))
        assert_test(grp, "database created 10 days ago: reason is create, rule not skipped",
                    reason("ic_win_mid").startswith("Database create")
                    and skip_note not in reason("ic_win_mid"), reason("ic_win_mid"))
        label_db = ("Unused Index (WARNING: Database usage window < 14 days - "
                    "usage data may be incomplete)")
        assert_test(grp, "database window under 14 days gets the database warning label",
                    len(find_rows(rows, database_name="ic_win_mid",
                                  index_name="ix_win_never_read",
                                  consolidation_rule=label_db)) == 1,
                    str([r.get("consolidation_rule") for r in unused("ic_win_mid", rows)]))
        # The table's per-day write count divides by the database window (10 days),
        # not the 12 day server uptime: writes / days * removable / total indexes.
        tbl = [r for r in summary if r["level"] == "TABLE"
               and r["database_info"].startswith("ic_win_mid")]
        if len(tbl) == 1:
            writes = int(tbl[0]["writes"].replace(",", ""))
            share = int(tbl[0]["removable_indexes"]) / int(tbl[0]["total_indexes"])
            want10 = "{:,}".format(int(writes / 10 * share + 0.5))
            want12 = "{:,}".format(int(writes / WINDOW_SERVER_START_DAYS * share + 0.5))
        assert_test(grp, "TABLE row per-day writes divide by the database window, not server uptime",
                    len(tbl) == 1 and want10 != want12
                    and tbl[0]["daily_write_ops_saved"] == want10,
                    "rows=%d got=%s want10=%s want12=%s" % (
                        len(tbl), tbl[0]["daily_write_ops_saved"] if tbl else "-",
                        want10 if len(tbl) == 1 else "-", want12 if len(tbl) == 1 else "-"))
        # 7 days and 23.5 hours is 7 whole days but usually 8 midnights. Counting
        # midnights let Rule 1 run on it.
        assert_test(grp, "ic_win_edge: 7 days 23.5 hours counts as 7 days and skips the unused rule",
                    "only 7 days of usage data" in reason("ic_win_edge"),
                    reason("ic_win_edge"))
        assert_test(grp, "ic_win_edge: no Unused Index rows",
                    len(unused("ic_win_edge", rows)) == 0,
                    "found %d" % len(unused("ic_win_edge", rows)))
        # A window under a day divides the per-day columns by 1, not by 0 days.
        tbl = [r for r in summary if r["level"] == "TABLE"
               and r["database_info"].startswith("ic_win_fresh")]
        want = ""
        if len(tbl) == 1:
            want = "{:,}".format(int(
                int(tbl[0]["writes"].replace(",", ""))
                * int(tbl[0]["removable_indexes"]) / int(tbl[0]["total_indexes"]) + 0.5))
        assert_test(grp, "ic_win_fresh: per-day writes on a window under a day are the count so far",
                    want not in ("", "0") and tbl[0]["daily_write_ops_saved"] == want,
                    "rows=%d got=%s want=%s" % (
                        len(tbl), tbl[0]["daily_write_ops_saved"] if tbl else "-", want))
        for name, want in (("ic_win_restored", "Database restore"),
                           ("ic_win_replaced", "Database restore"),
                           ("ic_win_fresh", "Database create")):
            assert_test(grp, "%s: reason is %s" % (name, want),
                        reason(name).startswith(want), reason(name))
            assert_test(grp, "%s: DATABASE row says the unused rule was skipped" % name,
                        skip_note in reason(name), reason(name))
            assert_test(grp, "%s: no Unused Index rows" % name,
                        len(unused(name, rows)) == 0,
                        "found %d" % len(unused(name, rows)))
        # AUTO_CLOSE empties the usage stats each time the database closes, so a
        # window that looks 30 days old cannot be trusted. The rule is skipped and
        # the DATABASE row says why. Without that, this database would get an
        # Unused Index row for the index that only looks unread.
        assert_test(grp, "ic_win_autoclose: DATABASE row says AUTO_CLOSE skipped the unused rule",
                    skip_note in reason("ic_win_autoclose")
                    and "AUTO_CLOSE is on" in reason("ic_win_autoclose"),
                    reason("ic_win_autoclose"))
        assert_test(grp, "ic_win_autoclose: no Unused Index rows",
                    len(unused("ic_win_autoclose", rows)) == 0,
                    "found %d" % len(unused("ic_win_autoclose", rows)))
        assert_test(grp, "AUTO_CLOSE note is not added to a database that has it off",
                    "AUTO_CLOSE" not in reason("ic_win_old")
                    and "AUTO_CLOSE" not in reason("ic_win_mid"),
                    reason("ic_win_old") + " | " + reason("ic_win_mid"))
        assert_test(grp, "other databases in the same run are still judged: ic_win_old has an Unused row",
                    len(unused("ic_win_old", rows)) == 1,
                    "found %d" % len(unused("ic_win_old", rows)))
        assert_test(grp, "usage_since is filled on DATABASE rows and blank on the others",
                    all(r["usage_since"] not in ("", "NULL") for r in db_rows.values())
                    and all(r["usage_since"] == "NULL" and r["usage_since_reason"] == "NULL"
                            for r in summary if r["level"] != "DATABASE"),
                    "levels=%s" % sorted({r["level"] for r in summary}))
        header = [r for r in summary if r["level"] == "ANALYZED OBJECT DETAILS"]
        assert_test(grp, "header row still reports the server uptime",
                    len(header) == 1 and "Server uptime only %d days" % WINDOW_SERVER_START_DAYS
                    in header[0]["database_info"],
                    header[0]["database_info"] if header else "no header row")

        # An explicit @dedupe_only = 1 skips the rule everywhere, with no per-database note.
        stdout, _ = run_sqlcmd(server, password, database="master",
                               query=query + ", @dedupe_only = 1;")
        rows = parse_output(stdout)
        summary = parse_summary(stdout)
        dbs = [r for r in summary if r["level"] == "DATABASE"]
        assert_test(grp, "@dedupe_only = 1: no Unused Index rows in any database",
                    len([r for r in rows if "unused index" in
                         (r.get("consolidation_rule") or "").lower()]) == 0,
                    "rows=%d" % len(rows))
        assert_test(grp, "@dedupe_only = 1: DATABASE rows carry no skip note",
                    len(dbs) == len(WINDOW_DATABASES)
                    and all(skip_note not in r["usage_since_reason"] for r in dbs),
                    "database rows=%d" % len(dbs))
    finally:
        run_sql_script(server, password, _window_cleanup_sql(), database="master")


def run_tests(server, password, uptime_days, window_days):
    """Run all assertions and return results. window_days is the usage window of
    the Crap database: the server uptime, or less when Crap was created or
    restored after the server started."""
    results = []

    timing = {"t0": None, "group": None}

    def assert_test(group, name, condition, detail=""):
        # Elapsed marker, printed when the group changes (flushed, so CI logs show it live).
        if timing["t0"] is None:
            timing["t0"] = time.monotonic()
        if group != timing["group"]:
            timing["group"] = group
            print("[timing] +%.1fs entering %s" % (time.monotonic() - timing["t0"], group), flush=True)
        results.append({
            "group": group,
            "name": name,
            "passed": condition,
            "detail": detail,
        })

    # ---- Group A: Rule 1, unused index detection ----

    rows, _ = run_proc(server, password, "ic_unused_test")
    unused_rows = [
        r for r in rows
        if "unused index" in (r.get("consolidation_rule") or "").lower()
    ]

    if window_days > 7:
        # Rule 1 is reachable: @dedupe_only defaults to 0 and stays there.
        matches = find_rows(rows, index_name="ix_never_read",
                            script_type="DISABLE SCRIPT",
                            consolidation_rule__like="Unused Index")
        assert_test("A-Rule1", "ix_never_read disabled as Unused Index",
                    len(matches) == 1,
                    "found %d (uptime %d days, Rule 1 reachable)"
                    % (len(matches), uptime_days))
    else:
        # Rule 1 is unreachable by design. Assert the guard instead.
        #
        # Positive controls first: without them "no Unused Index rows" would be
        # true for any number of uninteresting reasons.
        present = find_rows(rows, index_name="ix_never_read")
        assert_test("A-Guard", "positive control: ix_never_read was analyzed",
                    len(present) >= 1,
                    "found %d rows for the index (%s)"
                    % (len(present), [p["script_type"] for p in present]))

        reads = present[0].get("index_reads") if present else None
        assert_test("A-Guard", "positive control: ix_never_read has zero reads",
                    reads == "0", "index_reads=%s" % reads)

        # The procedure says so itself when asked with @debug = 1. Only the
        # server-wide switch says it: a database that is younger than the server
        # is skipped per database, and the DATABASE row says so (Group A-Window).
        if uptime_days <= 7:
            _, debug_stdout = run_proc(server, password, "ic_unused_test", debug=True)
            assert_test("A-Guard", "@dedupe_only auto-enabled by the uptime guard",
                        GUARD_MESSAGE in debug_stdout,
                        "procedure reported the auto-enable"
                        if GUARD_MESSAGE in debug_stdout
                        else "guard message never appeared with @debug = 1")

        # Therefore Rule 1 never ran, and nothing is recommended as unused.
        assert_test("A-Guard", "no Unused Index rows while the guard is active",
                    len(unused_rows) == 0,
                    "found %d unused rows (expected 0)" % len(unused_rows))

    run_window_tests(server, password, assert_test)

    # ---- Group B: @min_reads / @min_writes index-level screen ----

    # B1: no floor. ix_hot and ix_warm are key duplicates and should pair up.
    rows, _ = run_proc(server, password, "ic_min_reads_test", extra=", @min_reads = 0")

    hot = dedupe_rows(rows, "ix_hot")
    warm = dedupe_rows(rows, "ix_warm")
    assert_test("B-MinReads", "@min_reads = 0: ix_hot/ix_warm get a dedupe recommendation",
                len(hot) >= 1 and len(warm) >= 1,
                "ix_hot=%s ix_warm=%s"
                % ([h["script_type"] for h in hot], [w["script_type"] for w in warm]))

    # B2: floor above ix_warm's 5 reads. ix_warm is below it, so the pair cannot
    # be deduped -- both sides must clear the floor on their own.
    rows, _ = run_proc(server, password, "ic_min_reads_test", extra=", @min_reads = 100")

    warm = dedupe_rows(rows, "ix_warm")
    assert_test("B-MinReads", "@min_reads = 100: ix_warm not deduped (5 reads, below floor)",
                len(warm) == 0,
                "found %d (%s)" % (len(warm), [w["script_type"] for w in warm]))

    # And the half that actually matters: the screen gates dedupe ONLY. Losing a
    # compression recommendation to a reads floor would be a bug -- compression
    # eligibility has nothing to do with how often an index is read.
    matches = find_rows(rows, index_name="ix_warm", script_type="COMPRESSION SCRIPT")
    assert_test("B-MinReads", "@min_reads = 100: ix_warm still gets COMPRESSION SCRIPT",
                len(matches) == 1, "found %d" % len(matches))

    matches = find_rows(rows, index_name="pk_ic_min_reads_test",
                        script_type="COMPRESSION SCRIPT")
    assert_test("B-MinReads", "@min_reads = 100: PK still gets COMPRESSION SCRIPT",
                len(matches) == 1, "found %d" % len(matches))

    # B3: write floor only. ix_w1/ix_w2 have 60 writes and zero reads, so they
    # clear on the write side alone.
    # @dedupe_only = 1: on a server up more than 7 days Rule 1 would disable the
    # never-read ix_w1/ix_w2 as unused, which has nothing to do with the screen
    # under test and would pass this assertion for the wrong reason.
    rows, _ = run_proc(server, password, "ic_min_writes_test",
                       extra=", @min_writes = 50, @dedupe_only = 1")

    w1 = dedupe_rows(rows, "ix_w1")
    w2 = dedupe_rows(rows, "ix_w2")
    assert_test("B-MinWrites", "@min_writes = 50, no reads floor: write-only pair still dedupes",
                len(w1) >= 1 and len(w2) >= 1,
                "ix_w1=%s ix_w2=%s"
                % ([w["script_type"] for w in w1], [w["script_type"] for w in w2]))

    # B4: the same pair against a reads floor it cannot meet. Together with B3
    # this is what makes the floors an OR rather than an AND: identical indexes,
    # identical usage, deduped under the write floor and not under the read floor.
    # Same @dedupe_only = 1 as B3: without it Rule 1 disables the zero-read pair
    # on a long-uptime server, so "not deduped" and "still compressed" both fail
    # for a reason that is not the reads floor.
    rows, _ = run_proc(server, password, "ic_min_writes_test",
                       extra=", @min_reads = 50, @dedupe_only = 1")

    w1 = dedupe_rows(rows, "ix_w1")
    w2 = dedupe_rows(rows, "ix_w2")
    assert_test("B-MinWrites", "@min_reads = 50 alone: same pair not deduped (0 reads)",
                len(w1) == 0 and len(w2) == 0,
                "ix_w1=%s ix_w2=%s"
                % ([w["script_type"] for w in w1], [w["script_type"] for w in w2]))

    # Compression survives this screen too.
    matches = find_rows(rows, index_name="ix_w1", script_type="COMPRESSION SCRIPT")
    assert_test("B-MinWrites", "@min_reads = 50 alone: ix_w1 still gets COMPRESSION SCRIPT",
                len(matches) == 1, "found %d" % len(matches))

    # ---- Group C: nonclustered PRIMARY KEYs are constraint-backed ----
    #
    # A PK cannot be rebuilt via DROP_EXISTING with different includes (Msg 1907)
    # and must never be disabled (it succeeds, and takes every inbound foreign key
    # down with it). is_primary_key is not is_unique_constraint -- the latter is 0
    # for a primary key -- so a PK needs its own protection everywhere a unique
    # constraint gets it.

    # C1: PK with a key duplicate. Nothing may target the PK for a rebuild.
    rows, _ = run_proc(server, password, "ic_pk_key_test")

    pk = "pk_ic_pk_key_test"

    merge_rows = find_rows(rows, index_name=pk, script_type="MERGE SCRIPT")
    assert_test("C-PrimaryKey", "PK with a key duplicate gets no MERGE SCRIPT",
                len(merge_rows) == 0,
                "found %d (any is CREATE UNIQUE INDEX ... DROP_EXISTING vs a PK -> Msg 1907)"
                % len(merge_rows))

    # Nothing may name the PK in ANY dedupe action, merge or disable.
    pk_dedupe = dedupe_rows(rows, pk)
    assert_test("C-PrimaryKey", "PK with a key duplicate gets no dedupe action at all",
                len(pk_dedupe) == 0,
                "found %s" % [r["script_type"] for r in pk_dedupe])

    # No OTHER index may claim the PK as its merge/disable target either: that is
    # the half that silently drops a covering column when the rebuild fails.
    targeting = [
        r for r in rows
        if r.get("target_index_name") == pk
        and r.get("script_type") in DEDUPE_SCRIPT_TYPES
    ]
    assert_test("C-PrimaryKey", "no script targets the PK as a consolidation winner",
                len(targeting) == 0,
                "found %s" % [(r["index_name"], r["script_type"]) for r in targeting])

    # Positive control: proving the PK is protected is only meaningful if the
    # procedure actually looked at it. Compression is the proof it is still in
    # play and was not made invisible to fix the bug above.
    matches = find_rows(rows, index_name=pk, script_type="COMPRESSION SCRIPT")
    assert_test("C-PrimaryKey", "positive control: PK still gets COMPRESSION SCRIPT",
                len(matches) == 1, "found %d" % len(matches))

    # C2: PK with an exact duplicate, priorities tied, PK sorting later. This is
    # the case that used to emit ALTER INDEX [pk...] DISABLE -- a script that
    # executes cleanly and silently turns off referential integrity.
    rows, _ = run_proc(server, password, "ic_pk_exact_test")

    pk = "zz_pk_ic_pk_exact_test"

    disable_rows = find_rows(rows, index_name=pk, script_type="DISABLE SCRIPT")
    assert_test("C-PrimaryKey", "PK with an exact duplicate gets no DISABLE SCRIPT",
                len(disable_rows) == 0,
                "found %d (a PK DISABLE succeeds and disables inbound FKs)"
                % len(disable_rows))

    pk_dedupe = dedupe_rows(rows, pk)
    assert_test("C-PrimaryKey", "PK with an exact duplicate gets no dedupe action at all",
                len(pk_dedupe) == 0,
                "found %s" % [r["script_type"] for r in pk_dedupe])

    matches = find_rows(rows, index_name=pk, script_type="COMPRESSION SCRIPT")
    assert_test("C-PrimaryKey", "positive control: tied PK still gets COMPRESSION SCRIPT",
                len(matches) == 1, "found %d" % len(matches))

    # ---- Group D: sort direction is part of an index's identity ----
    #
    # Rule 5 has no is_descending_key comparison of its own. The ' DESC' embedded
    # in key_columns is the entire reason (col_a, col_b) and (col_a, col_b DESC)
    # do not hash alike, and a false Key Duplicate here disables a real index
    # with a script that runs without complaint.
    rows, _ = run_proc(server, password, "ic_sort_dir_test")

    for name in ("ix_sort_asc", "ix_sort_desc"):
        actions = dedupe_rows(rows, name)
        assert_test("D-SortDirection",
                    "%s: ASC/DESC pair is not a duplicate (no dedupe action)" % name,
                    len(actions) == 0,
                    "found %s" % [(r["script_type"], r["consolidation_rule"])
                                  for r in actions])

    # Positive control: both were analyzed, so the absence above is the direction
    # check holding rather than the indexes never being considered.
    for name in ("ix_sort_asc", "ix_sort_desc"):
        matches = find_rows(rows, index_name=name)
        assert_test("D-SortDirection", "positive control: %s was analyzed" % name,
                    len(matches) >= 1,
                    "found %d rows (%s)"
                    % (len(matches), [m["script_type"] for m in matches]))

    # ---- Group E: a merged index may not INCLUDE its own key column ----
    #
    # Rule 6 merges a subset's includes into the superset that absorbs it. When
    # the subset's include is already a KEY of the superset, keeping it emits
    # CREATE INDEX (col_a, col_b) INCLUDE (col_b), which SQL Server rejects with
    # Msg 1909 -- while the paired DISABLE of the subset still runs.
    rows, _ = run_proc(server, password, "ic_key_include_test")

    merge = find_rows(rows, index_name="ix_ki_superset", script_type="MERGE SCRIPT")
    assert_test("E-KeyInclude", "positive control: the superset gets a MERGE SCRIPT",
                len(merge) == 1, "found %d" % len(merge))

    if merge:
        script = merge[0].get("script") or ""
        include_part = script.split("INCLUDE", 1)[1] if "INCLUDE" in script else ""
        assert_test("E-KeyInclude",
                    "merged superset does not INCLUDE its own key column col_b",
                    "[col_b]" not in include_part,
                    "INCLUDE clause was '%s' in: %s"
                    % (include_part.strip()[:60], script[:110]))
        assert_test("E-KeyInclude",
                    "positive control: the merged superset absorbed the subset's filler",
                    "[filler]" in include_part,
                    "INCLUDE clause was '%s'" % include_part.strip()[:60])

    # And the subset really was disabled in its favor, so the merge above is the
    # live code path rather than a rule that never fired.
    subset = find_rows(rows, index_name="ix_ki_subset", script_type="DISABLE SCRIPT")
    assert_test("E-KeyInclude", "positive control: the key subset is disabled",
                len(subset) == 1, "found %d" % len(subset))

    # ---- Group F: #index_details is per-database, #index_analysis is not ----
    #
    # Under @get_all_databases, #index_details is TRUNCATED for each database in
    # the loop while #index_analysis ACCUMULATES across all of them for the final
    # output, so every rule re-runs over rows belonging to databases that were
    # already processed.
    #
    # Rules 2/3/5/7 survive it: each requires EXISTS (#index_details ...
    # is_eligible_for_dedupe = 1), which finds nothing for a stale row and fails
    # CLOSED. Rule 7.6 had only NOT EXISTS (... is_unique_constraint = 1), which
    # passes VACUOUSLY once the table is empty -- so on CrapB's pass it paired
    # CrapA's leftover MAKE UNIQUE winner with CrapA's primary key and marked the
    # PK DISABLE. The script-generation backstops read #index_details too, so
    # they passed vacuously in turn and the script shipped:
    #
    #     ALTER INDEX [pk_mdb] ON [CrapA].[dbo].[mdb_test] DISABLE;
    #
    # which runs cleanly and silently disables every inbound foreign key.
    rows, _ = run_proc_all_databases(server, password, MDB_TABLE)

    # Positive controls FIRST, because every assertion in this group is an
    # assertion of absence and each control below is a precondition the bug needs
    # in order to fire at all. If any of them stops holding, "no DISABLE named the
    # PK" becomes true for a reason that has nothing to do with the guard, and
    # this group would pass while testing nothing.

    # F-PC1: CrapA has to be processed BEFORE CrapB or there is no stale-row pass.
    # The cursor is ORDER BY database_id, not by name, so this is creation order.
    # Asserted rather than assumed: the names sorting the "right" way is a
    # coincidence, not the mechanism, and nothing would announce it if it flipped.
    id_first = get_database_id(server, password, MDB_DATABASE_FIRST)
    id_second = get_database_id(server, password, MDB_DATABASE_SECOND)
    assert_test("F-MultiDatabase",
                "positive control: %s is processed before %s"
                % (MDB_DATABASE_FIRST, MDB_DATABASE_SECOND),
                id_first is not None
                and id_second is not None
                and id_first < id_second,
                "database_id %s=%s %s=%s (cursor is ORDER BY database_id)"
                % (MDB_DATABASE_FIRST, id_first, MDB_DATABASE_SECOND, id_second))

    # F-PC2: CrapA's table was really analyzed and its PK is visible to the
    # procedure. This is the control that stops "no DISABLE named the PK" from
    # passing because the fixture never built or the database was never reached.
    # It is also the half that keeps the fix honest: protecting the PK must not
    # be implemented by making primary keys invisible.
    pk_compression = find_rows(rows, database_name=MDB_DATABASE_FIRST,
                               index_name=MDB_PK, script_type="COMPRESSION SCRIPT")
    assert_test("F-MultiDatabase",
                "positive control: %s.%s gets a COMPRESSION SCRIPT"
                % (MDB_DATABASE_FIRST, MDB_PK),
                len(pk_compression) == 1, "found %d" % len(pk_compression))

    # F-PC3: Rule 7.5 fired and left a MAKE UNIQUE winner behind. This is the
    # precondition that matters most. The bug pairs a stale PK against exactly
    # this winner, so if the unique constraint stopped being replaced there would
    # be nothing to pair with and the absence assertions below would be vacuous.
    winner = find_rows(rows, database_name=MDB_DATABASE_FIRST, index_name="ix_mdb",
                       script_type="MERGE SCRIPT",
                       consolidation_rule__like="Unique Constraint Replacement")
    assert_test("F-MultiDatabase",
                "positive control: ix_mdb is the MAKE UNIQUE winner (Rule 7.5 fired)",
                len(winner) == 1,
                "found %d -- without this winner the bug has nothing to pair a "
                "stale PK against" % len(winner))

    # F-PC4: CrapB was actually reached, so the loop genuinely took a second
    # iteration. One database processed means #index_details is never truncated
    # out from under anything and the whole scenario evaporates.
    second_db = find_rows(rows, database_name=MDB_DATABASE_SECOND)
    assert_test("F-MultiDatabase",
                "positive control: %s was reached (a second loop iteration happened)"
                % MDB_DATABASE_SECOND,
                len(second_db) >= 1,
                "found %d rows for %s (%s)"
                % (len(second_db), MDB_DATABASE_SECOND,
                   [r["index_name"] for r in second_db]))

    # The assertions. Not scoped to a database: a primary key must not be
    # disabled in ANY of them, and the bug's victim is whichever database the
    # loop happened to process first.
    disable_rows = find_rows(rows, index_name=MDB_PK, script_type="DISABLE SCRIPT")
    assert_test("F-MultiDatabase",
                "no DISABLE SCRIPT names the primary key, in any database",
                len(disable_rows) == 0,
                "found %d (a PK DISABLE succeeds and disables inbound FKs) %s"
                % (len(disable_rows),
                   [(r["database_name"], r["consolidation_rule"]) for r in disable_rows]))

    # Broader than the DISABLE above: no dedupe action of any kind may name the
    # PK. A MERGE against a constraint-backed index is Msg 1907, and a DISABLE
    # CONSTRAINT would drop the key outright.
    pk_dedupe = dedupe_rows(rows, MDB_PK)
    assert_test("F-MultiDatabase",
                "no dedupe action of any kind targets the primary key",
                len(pk_dedupe) == 0,
                "found %s"
                % [(r["database_name"], r["script_type"], r["consolidation_rule"])
                   for r in pk_dedupe])

    # And nothing may claim the PK as its consolidation winner either -- the
    # other direction of the same pairing.
    targeting = [
        r for r in rows
        if r.get("target_index_name") == MDB_PK
        and r.get("script_type") in DEDUPE_SCRIPT_TYPES
    ]
    assert_test("F-MultiDatabase",
                "no script targets the primary key as a consolidation winner",
                len(targeting) == 0,
                "found %s" % [(r["database_name"], r["index_name"], r["script_type"])
                              for r in targeting])

    # ---- Group G: include-merge scripts and unique-constraint DISABLE survive the loop ----
    #
    # Same defect class as Group F -- per-database temp tables are truncated each
    # iteration while #index_analysis accumulates, so every rule and every
    # script-generation statement re-runs over rows belonging to databases
    # already processed. Group F caught the primary-key DISABLE. These are two
    # other ways it surfaced before the per-database scoping fix, both in CrapA
    # (processed first, so its rows are the stale ones during CrapB's pass):
    #
    #   Bug 1: the include-merge machinery recomputes CrapA's superset winner from
    #   an emptied #index_details on CrapB's pass, gets NULL, and overwrites its
    #   merged includes. The merge-script insert then emits a SECOND, stripped row
    #   (no INCLUDE, no DATA_COMPRESSION, no ON [filegroup]) and the final
    #   ROW_NUMBER ties it against the good one. Run, the stripped pair rebuilds
    #   the winner with every covering column gone while its subset is disabled --
    #   and it executes without error.
    #
    #   Bug 2: the DISABLE-script insert excludes unique constraints with
    #   NOT EXISTS (#index_details ... is_unique_constraint = 1), which passes
    #   VACUOUSLY for a stale row whose #index_details was truncated. So CrapA's
    #   uq_icg got ALTER INDEX ... DISABLE in addition to its correct
    #   DROP CONSTRAINT -- and ALTER INDEX DISABLE on a unique constraint's index
    #   silently disables every inbound foreign key.
    #
    # Every assertion below is an assertion of absence, so each is preceded by
    # positive controls: the rule fired, the winner was produced, and CrapB was
    # reached. Without those a green result could just mean the fixture never
    # built or the rule silently stopped matching.

    # --- Bug 1: the include-merge winner must keep its INCLUDE list ---
    # @dedupe_only = 1: the fixture indexes are never read, so on a server up more
    # than 7 days Rule 1 would disable the would-be winner as unused and the
    # include merge this group is about would never happen.
    merge_rows, _ = run_proc_all_databases(server, password, MDB_MERGE_TABLE,
                                           extra=", @dedupe_only = 1")

    # G-PC1: the merge winner was produced at all (Rule 4/6 fired for CrapA). If
    # it were not, "no merge script is missing its INCLUDE" would pass vacuously.
    merge_winner = find_rows(merge_rows, database_name=MDB_DATABASE_FIRST,
                             index_name=MDB_MERGE_WINNER, script_type="MERGE SCRIPT")
    assert_test("G-MultiDatabase",
                "positive control: %s.%s gets a MERGE SCRIPT (include-merge fired)"
                % (MDB_DATABASE_FIRST, MDB_MERGE_WINNER),
                len(merge_winner) == 1, "found %d" % len(merge_winner))

    # G-PC2: its subset really was disabled -- the other half of the pair whose
    # includes the merge is supposed to absorb. No subset, no merge to strip.
    merge_subset = find_rows(merge_rows, database_name=MDB_DATABASE_FIRST,
                             index_name=MDB_MERGE_SUBSET, script_type="DISABLE SCRIPT")
    assert_test("G-MultiDatabase",
                "positive control: %s.%s (the subset) is disabled"
                % (MDB_DATABASE_FIRST, MDB_MERGE_SUBSET),
                len(merge_subset) == 1, "found %d" % len(merge_subset))

    # G-PC3: CrapB was reached for this table, so the loop took a real second
    # iteration and #index_details was truncated out from under CrapA's rows.
    merge_second = find_rows(merge_rows, database_name=MDB_DATABASE_SECOND)
    assert_test("G-MultiDatabase",
                "positive control: %s was reached for %s (a second iteration happened)"
                % (MDB_DATABASE_SECOND, MDB_MERGE_TABLE),
                len(merge_second) >= 1,
                "found %d rows for %s" % (len(merge_second), MDB_DATABASE_SECOND))

    # The assertion. The surviving merge script must still carry an INCLUDE. The
    # stripped row the bug produced has the INCLUDE clause gone entirely, so any
    # merge row for the winner whose script has no INCLUDE is the defect.
    merge_stripped = [
        r for r in merge_winner
        if "include" not in r.get("script", "").lower()
    ]
    assert_test("G-MultiDatabase",
                "no merge script for %s is missing its INCLUDE list, in any database"
                % MDB_MERGE_WINNER,
                len(merge_stripped) == 0,
                "found %d stripped (winner rebuilt without its covering columns): %s"
                % (len(merge_stripped), [r.get("script") for r in merge_stripped]))

    # --- Bug 2: a unique constraint must never get ALTER INDEX ... DISABLE ---
    uc_rows, _ = run_proc_all_databases(server, password, MDB_UC_TABLE,
                                         extra=", @dedupe_only = 1")

    # G-PC4: the constraint really was replaced -- it gets its correct
    # DROP CONSTRAINT. This is what makes the absence assertion meaningful:
    # uq_icg WAS in play as a droppable constraint, the tool just must not ALSO
    # ALTER INDEX it.
    uc_drop = find_rows(uc_rows, database_name=MDB_DATABASE_FIRST,
                        index_name=MDB_UC_CONSTRAINT,
                        script_type="DISABLE CONSTRAINT SCRIPT")
    assert_test("G-MultiDatabase",
                "positive control: %s.%s gets a DISABLE CONSTRAINT SCRIPT"
                % (MDB_DATABASE_FIRST, MDB_UC_CONSTRAINT),
                len(uc_drop) == 1, "found %d" % len(uc_drop))

    # G-PC5: the plain index that replaces it was promoted (Rule 7.5 fired). This
    # is the winner the stale constraint used to get paired against.
    uc_winner = find_rows(uc_rows, database_name=MDB_DATABASE_FIRST,
                          index_name=MDB_UC_PLAIN, script_type="MERGE SCRIPT")
    assert_test("G-MultiDatabase",
                "positive control: %s.%s is the MAKE UNIQUE replacement (Rule 7.5 fired)"
                % (MDB_DATABASE_FIRST, MDB_UC_PLAIN),
                len(uc_winner) == 1, "found %d" % len(uc_winner))

    # G-PC6: CrapB was reached for this table too.
    uc_second = find_rows(uc_rows, database_name=MDB_DATABASE_SECOND)
    assert_test("G-MultiDatabase",
                "positive control: %s was reached for %s (a second iteration happened)"
                % (MDB_DATABASE_SECOND, MDB_UC_TABLE),
                len(uc_second) >= 1,
                "found %d rows for %s" % (len(uc_second), MDB_DATABASE_SECOND))

    # The assertion. A unique CONSTRAINT must never be named by an
    # ALTER INDEX ... DISABLE (a DISABLE SCRIPT row), in any database.
    uc_disable = find_rows(uc_rows, index_name=MDB_UC_CONSTRAINT,
                           script_type="DISABLE SCRIPT")
    assert_test("G-MultiDatabase",
                "no DISABLE SCRIPT names the unique constraint, in any database",
                len(uc_disable) == 0,
                "found %d (ALTER INDEX DISABLE on a UC silently disables inbound FKs) %s"
                % (len(uc_disable),
                   [(r["database_name"], r["script"]) for r in uc_disable]))

    # --- Bug 3: every database keeps its advisory findings ---
    # The findings tables were reset at the top of each pass, while the findings
    # are returned after the loop, so only the last database's survived, and none
    # once a later database without the table was reached. The filtered-index
    # script was also built after the loop, from per-database tables that by then
    # held only the last database.
    _, filt_out = run_proc_all_databases(server, password, MDB_FILT_TABLE,
                                         extra=", @dedupe_only = 1")
    findings = [f for f in parse_findings(filt_out)
                if f.get("finding_type") == "FILTERED INDEXES NEEDING INCLUDED COLUMNS"
                and f.get("index_name") == MDB_FILT_INDEX]
    found_in = sorted(f.get("database_name") for f in findings)
    assert_test("G-MultiDatabase",
                "the filtered-index finding is reported for both databases",
                found_in == sorted([MDB_DATABASE_FIRST, MDB_DATABASE_SECOND]),
                "found for %s" % found_in)
    wrong = [f.get("create_index_script") for f in findings
             if "[%s].[dbo].[%s]" % (f.get("database_name"), MDB_FILT_TABLE)
             not in (f.get("create_index_script") or "")
             or "INCLUDE ([status])" not in (f.get("create_index_script") or "")
             or "ON [PRIMARY]" not in (f.get("create_index_script") or "")]
    assert_test("G-MultiDatabase",
                "each database's script names its own table, the missing column and its filegroup",
                len(findings) == 2 and len(wrong) == 0, "scripts: %s" % wrong)

    # ---- Group H: the usage floor gates every dedupe path, not just some ----
    #
    # Group B covers the screen where it always worked: an index below the floor
    # is not the SUBJECT of a dedupe rule. These are the two places it could still
    # be the subject or the target of one, because the rule never consulted the
    # flag:
    #
    #   H1: Rule 3's target-selection subquery. The outer join requires both sides
    #   to clear the floor, so the rule only fires when SOME superset qualifies --
    #   but the TOP (1) subquery that actually names target_index_name ordered by
    #   key length then name and never looked at the floor at all. With one
    #   qualifying superset to make the rule fire and a below-floor one that sorts
    #   first, the subquery handed back the cold index. Rule 4 then marked it
    #   MERGE INCLUDES and Rule 6 rebuilt it: a CREATE INDEX ... DROP_EXISTING
    #   against an index the caller's floor said to leave alone, paired with a
    #   DISABLE of the subset that runs regardless.
    #
    #   H2: Rule 7.5. Rule 7 checks meets_usage_floor before promoting an index to
    #   replace a unique constraint. Rule 7.5 reaches the identical outcome --
    #   DISABLE the constraint, rewrite the index as UNIQUE -- through a different
    #   pair of UPDATEs that did not check it. Under a floor high enough to
    #   exclude the index, Rule 7 correctly declined and Rule 7.5 did it anyway.
    #
    # Both are asserted against a floor of 100, and both are preceded by a run at
    # @min_reads = 0 proving the rule fires on this fixture at all. Without that
    # control, "the cold index is not the target" is equally true of a fixture
    # where nothing matched in the first place.

    # H1: Rule 3 must not pick a below-floor index as the merge target.
    #
    # No floor first. This is the control that matters most here: it proves the
    # subquery's ORDER BY genuinely prefers ix_ft_cold, so a different answer
    # under a floor is the floor doing its job and not some unrelated ordering.
    rows, _ = run_proc(server, password, "ic_floor_target_test", extra=", @min_reads = 0")

    sub_rows = dedupe_rows(rows, "ix_ft_sub")
    assert_test("H-UsageFloor",
                "positive control: @min_reads = 0, ix_ft_sub is disabled as a key subset",
                len(sub_rows) >= 1,
                "found %d (%s)" % (len(sub_rows), [r["script_type"] for r in sub_rows]))

    cold_targeted = [r for r in sub_rows if r.get("target_index_name") == "ix_ft_cold"]
    assert_test("H-UsageFloor",
                "positive control: @min_reads = 0, the target IS ix_ft_cold (it sorts first)",
                len(cold_targeted) >= 1,
                "targets: %s" % [r.get("target_index_name") for r in sub_rows])

    # The assertion. ix_ft_cold has 5 reads against a floor of 100, so it may not
    # be named as the target no matter where the subquery's ORDER BY would land.
    rows, _ = run_proc(server, password, "ic_floor_target_test", extra=", @min_reads = 100")

    sub_rows = dedupe_rows(rows, "ix_ft_sub")
    assert_test("H-UsageFloor",
                "positive control: @min_reads = 100, Rule 3 still fires for ix_ft_sub",
                len(sub_rows) >= 1,
                "found %d (%s) -- ix_ft_hot clears the floor, so the rule has a target"
                % (len(sub_rows), [r["script_type"] for r in sub_rows]))

    cold_targeted = [r for r in sub_rows if r.get("target_index_name") == "ix_ft_cold"]
    assert_test("H-UsageFloor",
                "@min_reads = 100: below-floor ix_ft_cold is not chosen as the merge target",
                len(cold_targeted) == 0,
                "targets: %s (expected ix_ft_hot)"
                % [r.get("target_index_name") for r in sub_rows])

    hot_targeted = [r for r in sub_rows if r.get("target_index_name") == "ix_ft_hot"]
    assert_test("H-UsageFloor",
                "@min_reads = 100: the target is ix_ft_hot, the superset that clears the floor",
                len(hot_targeted) >= 1,
                "targets: %s" % [r.get("target_index_name") for r in sub_rows])

    # And nothing may rebuild the cold index either -- Rule 4/6 follow whatever
    # Rule 3 named, so a target that slipped through becomes a MERGE SCRIPT.
    cold_rows = dedupe_rows(rows, "ix_ft_cold")
    assert_test("H-UsageFloor",
                "@min_reads = 100: below-floor ix_ft_cold gets no dedupe action at all",
                len(cold_rows) == 0,
                "found %d (%s)" % (len(cold_rows), [r["script_type"] for r in cold_rows]))

    # Positive control, same as Group B's: the floor gates dedupe only. If the fix
    # worked by making the cold index invisible, this is what would catch it.
    matches = find_rows(rows, index_name="ix_ft_cold", script_type="COMPRESSION SCRIPT")
    assert_test("H-UsageFloor",
                "@min_reads = 100: ix_ft_cold still gets COMPRESSION SCRIPT",
                len(matches) == 1, "found %d" % len(matches))

    # H2: Rule 7.5 must not promote a below-floor index over a unique constraint.
    rows, _ = run_proc(server, password, "ic_floor_uc_test", extra=", @min_reads = 0")

    uc_drop = find_rows(rows, index_name="uq_floor",
                        script_type="DISABLE CONSTRAINT SCRIPT")
    assert_test("H-UsageFloor",
                "positive control: @min_reads = 0, uq_floor gets a DISABLE CONSTRAINT SCRIPT",
                len(uc_drop) == 1, "found %d (Rule 7.5 fires on this fixture)" % len(uc_drop))

    nc_promoted = find_rows(rows, index_name="ix_floor_nc", script_type="MERGE SCRIPT")
    assert_test("H-UsageFloor",
                "positive control: @min_reads = 0, ix_floor_nc is the MAKE UNIQUE replacement",
                len(nc_promoted) == 1, "found %d" % len(nc_promoted))

    # The assertion. ix_floor_nc has 5 reads against a floor of 100. Rule 7
    # already declined to promote it; Rule 7.5 must decline too.
    rows, _ = run_proc(server, password, "ic_floor_uc_test", extra=", @min_reads = 100")

    nc_rows = dedupe_rows(rows, "ix_floor_nc")
    assert_test("H-UsageFloor",
                "@min_reads = 100: below-floor ix_floor_nc is not promoted to unique",
                len(nc_rows) == 0,
                "found %d (%s) -- a MERGE SCRIPT here rewrites an index the floor excluded"
                % (len(nc_rows), [r["script_type"] for r in nc_rows]))

    # The other half of the same recommendation: the constraint must survive too.
    # Dropping it while its replacement is never created leaves the uniqueness
    # unenforced, and the DROP CONSTRAINT runs cleanly on its own.
    uc_rows = dedupe_rows(rows, "uq_floor")
    assert_test("H-UsageFloor",
                "@min_reads = 100: uq_floor is not dropped in favor of a below-floor index",
                len(uc_rows) == 0,
                "found %d (%s)" % (len(uc_rows), [r["script_type"] for r in uc_rows]))

    matches = find_rows(rows, index_name="ix_floor_nc", script_type="COMPRESSION SCRIPT")
    assert_test("H-UsageFloor",
                "@min_reads = 100: ix_floor_nc still gets COMPRESSION SCRIPT",
                len(matches) == 1, "found %d" % len(matches))

    # H3: Rule 7.6 must not disable a below-floor key duplicate of the winner.
    #
    # This one needs no separate @min_reads = 0 run. The controls it needs all
    # come from the floored run itself: Rule 7.5 has to have produced a MAKE
    # UNIQUE winner, or Rule 7.6 has nothing to pair the cold index against and
    # the assertion below would hold for the wrong reason.
    rows, _ = run_proc(server, password, "ic_floor_dup_test", extra=", @min_reads = 100")

    uc_drop = find_rows(rows, index_name="uq_fd",
                        script_type="DISABLE CONSTRAINT SCRIPT")
    assert_test("H-UsageFloor",
                "positive control: @min_reads = 100, uq_fd still gets a DISABLE CONSTRAINT SCRIPT",
                len(uc_drop) == 1, "found %d" % len(uc_drop))

    win_rows = find_rows(rows, index_name="ix_fd_win", script_type="MERGE SCRIPT")
    assert_test("H-UsageFloor",
                "positive control: @min_reads = 100, ix_fd_win is the MAKE UNIQUE winner",
                len(win_rows) == 1,
                "found %d (Rule 7.6 needs this winner to pair against)" % len(win_rows))

    # The assertion. ix_fd_cold is a key duplicate of that winner and sits below
    # the floor, which is precisely the pairing Rule 5 already refuses.
    cold_rows = dedupe_rows(rows, "ix_fd_cold")
    assert_test("H-UsageFloor",
                "@min_reads = 100: below-floor ix_fd_cold is not disabled as a key duplicate",
                len(cold_rows) == 0,
                "found %d (%s)" % (len(cold_rows), [r["script_type"] for r in cold_rows]))

    matches = find_rows(rows, index_name="ix_fd_cold", script_type="COMPRESSION SCRIPT")
    assert_test("H-UsageFloor",
                "@min_reads = 100: ix_fd_cold still gets COMPRESSION SCRIPT",
                len(matches) == 1, "found %d" % len(matches))

    # ---- Group I: DROP_EXISTING scripts carry IGNORE_DUP_KEY and STATISTICS_NORECOMPUTE ----
    #
    # CREATE INDEX ... WITH (DROP_EXISTING = ON) resets both options to OFF unless
    # the WITH list names them again. Run, the script then "works" while a
    # duplicate insert that used to be skipped with a warning starts failing with
    # error 2601, and statistics someone froze start updating again. So these
    # assertions EXECUTE the generated script (rolled back) and read the result
    # back, rather than trusting the text of the script.
    sg = ", @dedupe_only = 1"

    rows, _ = run_proc(server, password, "ic_sg_opt", extra=sg)
    merge = find_rows(rows, index_name="ux_sg_opt", script_type="MERGE SCRIPT")
    script = merge[0]["script"] if merge else ""
    assert_test("I-IndexOptions", "positive control: ux_sg_opt gets a MERGE SCRIPT",
                len(merge) == 1, "found %d" % len(merge))
    assert_test("I-IndexOptions", "MERGE SCRIPT carries IGNORE_DUP_KEY = ON",
                "IGNORE_DUP_KEY = ON" in script, script)
    assert_test("I-IndexOptions", "MERGE SCRIPT carries STATISTICS_NORECOMPUTE = ON",
                "STATISTICS_NORECOMPUTE = ON" in script, script)

    out, errs = exec_in_rolled_back_transaction(
        server, password, [script],
        OPTION_PROBE_SQL % {"t": "ic_sg_opt", "i": "ux_sg_opt"})
    opts = probe_fields(out, "OPTS")
    dup = probe_fields(out, "DUP")
    assert_test("I-IndexOptions",
                "executed MERGE SCRIPT: ux_sg_opt keeps ignore_dup_key = 1 and no_recompute = 1",
                opts == ["1", "1"] and not errs, "options=%s errors=%s" % (opts, errs))
    assert_test("I-IndexOptions",
                "executed MERGE SCRIPT: a duplicate insert is ignored, not failed with 2601",
                dup == ["ignored", "1"], "duplicate insert=%s" % dup)

    # The constraint-replacement path. uq_sg_optuc skips duplicates, and is dropped
    # by the paired DISABLE CONSTRAINT SCRIPT, so the index taking over uniqueness
    # has to keep skipping them. It never had STATISTICS_NORECOMPUTE, so it must
    # not gain it.
    rows, _ = run_proc(server, password, "ic_sg_optuc", extra=sg)
    merge = find_rows(rows, index_name="ix_sg_optuc", script_type="MERGE SCRIPT")
    drop = find_rows(rows, index_name="uq_sg_optuc", script_type="DISABLE CONSTRAINT SCRIPT")
    script = merge[0]["script"] if merge else ""
    assert_test("I-IndexOptions",
                "positive control: ix_sg_optuc is promoted to unique and uq_sg_optuc is dropped",
                len(merge) == 1 and len(drop) == 1 and "CREATE UNIQUE INDEX" in script,
                "merge=%d drop=%d" % (len(merge), len(drop)))
    assert_test("I-IndexOptions",
                "MAKE UNIQUE script carries IGNORE_DUP_KEY = ON from the constraint it replaces",
                "IGNORE_DUP_KEY = ON" in script, script)
    assert_test("I-IndexOptions", "MAKE UNIQUE script does not invent STATISTICS_NORECOMPUTE",
                "STATISTICS_NORECOMPUTE" not in script, script)

    out, errs = exec_in_rolled_back_transaction(
        server, password, [script, drop[0]["script"] if drop else ""],
        OPTION_PROBE_SQL % {"t": "ic_sg_optuc", "i": "ix_sg_optuc"})
    opts = probe_fields(out, "OPTS")
    dup = probe_fields(out, "DUP")
    assert_test("I-IndexOptions",
                "executed MAKE UNIQUE + DROP CONSTRAINT: the new unique index has ignore_dup_key = 1",
                opts == ["1", "0"] and not errs, "options=%s errors=%s" % (opts, errs))
    assert_test("I-IndexOptions",
                "executed MAKE UNIQUE + DROP CONSTRAINT: a duplicate insert is still ignored",
                dup == ["ignored", "1"], "duplicate insert=%s" % dup)

    # The filtered-index include script is the other DROP_EXISTING script.
    _, out = run_proc(server, password, "ic_sg_filt", extra=sg)
    lines = [ln for ln in out.split("\n")
             if "CREATE UNIQUE NONCLUSTERED INDEX [ux_sg_filt]" in ln
             and "DROP_EXISTING = ON" in ln]
    text = lines[0] if lines else ""
    assert_test("I-IndexOptions",
                "positive control: the filtered-index include script is produced for ux_sg_filt",
                len(lines) == 1, "found %d" % len(lines))
    # SQL Server refuses IGNORE_DUP_KEY = ON on a filtered index (Msg 10618), so
    # only STATISTICS_NORECOMPUTE can ride along on this script.
    assert_test("I-IndexOptions",
                "filtered-index include script carries STATISTICS_NORECOMPUTE = ON",
                "STATISTICS_NORECOMPUTE = ON" in text, text)

    # A clustered columnstore table. SQL Server refuses CREATE INDEX ... WITH
    # (DROP_EXISTING = ON, ONLINE = ON) there with Msg 35352, while the paired
    # DISABLE runs fine, so ix_b_sg_cci's include would be covered by nothing.
    rows, _ = run_proc(server, password, "ic_sg_cci", extra=sg)
    merge = find_rows(rows, index_name="ix_a_sg_cci", script_type="MERGE SCRIPT")
    loser = find_rows(rows, index_name="ix_b_sg_cci", script_type="DISABLE SCRIPT")
    script = merge[0]["script"] if merge else ""
    assert_test("I-IndexOptions",
                "positive control: ix_a_sg_cci gets a MERGE SCRIPT and ix_b_sg_cci a DISABLE",
                len(merge) == 1 and len(loser) == 1 and "INCLUDE ([x], [y])" in script,
                "merge=%d disable=%d" % (len(merge), len(loser)))
    assert_test("I-IndexOptions",
                "MERGE SCRIPT on a clustered columnstore table is not ONLINE = ON",
                "ONLINE = ON" not in script, script)

    out, errs = exec_in_rolled_back_transaction(
        server, password, [script, loser[0]["script"] if loser else ""],
        INCLUDES_PROBE_SQL % {"t": "ic_sg_cci", "i": "ix_a_sg_cci"})
    incl = probe_fields(out, "INCL")
    assert_test("I-IndexOptions",
                "executed on the columnstore table: the merge runs and ix_a_sg_cci includes x and y",
                incl == ["x,y"] and not errs, "includes=%s errors=%s" % (incl, errs))

    # DROP_EXISTING also puts ALLOW_PAGE_LOCKS and ALLOW_ROW_LOCKS back to ON and
    # STATISTICS_INCREMENTAL back to OFF unless the WITH list names them.
    for table, index, want, probe_want in (
            ("ic_sg_locks", "ix_a_sg_locks",
             ("ALLOW_PAGE_LOCKS = OFF", "ALLOW_ROW_LOCKS = OFF"), ["0", "0", "0"]),
            ("ic_sg_part", "ix_a_sg_part",
             ("STATISTICS_INCREMENTAL = ON",), ["1", "1", "1"])):
        rows, _ = run_proc(server, password, table, extra=sg)
        merge = find_rows(rows, index_name=index, script_type="MERGE SCRIPT")
        script = merge[0]["script"] if merge else ""
        assert_test("I-IndexOptions",
                    "%s MERGE SCRIPT carries %s" % (index, " and ".join(want)),
                    len(merge) == 1 and all(w in script for w in want), script or "no MERGE SCRIPT")
        out, errs = exec_in_rolled_back_transaction(
            server, password, [script], LOCKS_PROBE_SQL % {"t": table, "i": index})
        opts = probe_fields(out, "LOCKS")
        assert_test("I-IndexOptions",
                    "executed: %s keeps allow_page_locks, allow_row_locks, is_incremental = %s"
                    % (index, ", ".join(probe_want)),
                    opts == probe_want and not errs, "options=%s errors=%s" % (opts, errs))

    # ---- Group N: one runnable compression script per partition ----
    #
    # ALTER INDEX ... REBUILD PARTITION = n accepts a short list of options, and
    # FILLFACTOR and OPTIMIZE_FOR_SEQUENTIAL_KEY are not on it (Msg 155). The final
    # result set also kept one row per index and script type, so only one
    # partition's script ever reached the output.
    rows, _ = run_proc(server, password, "ic_sg_part", extra=sg)
    parts = find_rows(rows, index_name="pk_ic_sg_part",
                      script_type="COMPRESSION SCRIPT - PARTITION")
    numbers = sorted(re.findall(r"REBUILD PARTITION = (\d+) ", " ".join(r["script"] for r in parts)))
    assert_test("N-PartitionCompression",
                "pk_ic_sg_part gets one per-partition compression script for each of its 3 partitions",
                numbers == ["1", "2", "3"], "partitions scripted: %s" % numbers)
    assert_test("N-PartitionCompression",
                "no per-partition script names FILLFACTOR or OPTIMIZE_FOR_SEQUENTIAL_KEY",
                len(parts) >= 1 and not any("FILLFACTOR" in r["script"]
                                            or "OPTIMIZE_FOR_SEQUENTIAL_KEY" in r["script"]
                                            for r in parts),
                "; ".join(r["script"] for r in parts) or "no per-partition script")
    out, errs = exec_in_rolled_back_transaction(
        server, password, [r["script"] for r in parts],
        PARTITION_PROBE_SQL % {"t": "ic_sg_part", "i": "pk_ic_sg_part"})
    comp = probe_fields(out, "PARTS")
    assert_test("N-PartitionCompression",
                "executed: every partition of pk_ic_sg_part ends up PAGE compressed",
                comp == ["PAGE,PAGE,PAGE"] and not errs, "compression=%s errors=%s" % (comp, errs))

    # A partitioned clustered index with mixed compression came in twice (#filtered_objects
    # keeps a row per can_compress value), so every compression row was doubled.
    rows, _ = run_proc(server, password, "ic_sg_pmix", extra=sg)
    pmix = find_rows(rows, index_name="pk_ic_sg_pmix")
    pmix_scripts = [r["script"] for r in pmix if "COMPRESSION SCRIPT" in r.get("script_type", "")]
    assert_test("N-PartitionCompression",
                "mixed-compression pk_ic_sg_pmix gets each compression script once, not once per can_compress value",
                len(pmix_scripts) > 0 and len(pmix_scripts) == len(set(pmix_scripts)),
                "%d scripts, %d distinct" % (len(pmix_scripts), len(set(pmix_scripts))))

    # ---- Group J: no MERGE SCRIPT when the merge changes nothing ----
    #
    # A MERGE SCRIPT is a full DROP_EXISTING rebuild. It is only worth emitting
    # when the include list or the uniqueness changes. When it is suppressed the
    # index must still reach the compression row: on an uncompressed table the
    # MERGE row used to be its only compression recommendation.
    compression_types = ("COMPRESSION SCRIPT", "KEPT - NEEDS COMPRESSION")

    rows, _ = run_proc(server, password, "ic_sg_sup", extra=sg)
    sub = find_rows(rows, index_name="ix_sg_sup_a", script_type="DISABLE SCRIPT")
    assert_test("J-NoOpMerge", "positive control: ix_sg_sup_a is still disabled as a key subset",
                len(sub) == 1, "found %d" % len(sub))
    merge = find_rows(rows, index_name="ix_sg_sup_ab", script_type="MERGE SCRIPT")
    assert_test("J-NoOpMerge",
                "ix_sg_sup_ab gets no MERGE SCRIPT (it already has every column of its subset)",
                len(merge) == 0, "found %d: %s" % (len(merge), [r["script"] for r in merge]))
    comp = [r for r in rows if r.get("index_name") == "ix_sg_sup_ab"
            and r.get("script_type") in compression_types]
    assert_test("J-NoOpMerge", "ix_sg_sup_ab still gets a compression recommendation",
                len(comp) >= 1,
                "rows: %s" % [r.get("script_type") for r in rows
                              if r.get("index_name") == "ix_sg_sup_ab"])

    rows, _ = run_proc(server, password, "ic_sg_uqnoop", extra=sg)
    drop = find_rows(rows, index_name="uq_sg_uqnoop", script_type="DISABLE CONSTRAINT SCRIPT")
    assert_test("J-NoOpMerge",
                "positive control: uq_sg_uqnoop still gets its DISABLE CONSTRAINT SCRIPT",
                len(drop) == 1, "found %d" % len(drop))
    merge = find_rows(rows, index_name="ux_sg_uqnoop", script_type="MERGE SCRIPT")
    assert_test("J-NoOpMerge",
                "ux_sg_uqnoop gets no MERGE SCRIPT (it is already unique and already has the includes)",
                len(merge) == 0, "found %d: %s" % (len(merge), [r["script"] for r in merge]))
    comp = [r for r in rows if r.get("index_name") == "ux_sg_uqnoop"
            and r.get("script_type") in compression_types]
    assert_test("J-NoOpMerge", "ux_sg_uqnoop still gets a compression recommendation",
                len(comp) >= 1,
                "rows: %s" % [r.get("script_type") for r in rows
                              if r.get("index_name") == "ux_sg_uqnoop"])

    # Control: a merge that does add a column is still emitted.
    rows, _ = run_proc(server, password, "ic_sg_real", extra=sg)
    merge = find_rows(rows, index_name="ix_sg_real_sup", script_type="MERGE SCRIPT")
    assert_test("J-NoOpMerge",
                "positive control: a superset that absorbs a new column still gets its MERGE SCRIPT",
                len(merge) == 1 and "INCLUDE ([c], [d])" in merge[0]["script"],
                "found %d: %s" % (len(merge), [r["script"] for r in merge]))

    # ---- Group O: dedupe rule fixes ----
    #
    # Each case builds the shape that used to produce a wrong script or note, with
    # a positive control beside it: an assertion of absence passes trivially when
    # the index was never analyzed.

    # O1: Rule 7.5 promotes ix_ib_f22_c_d to replace the constraint. It had been a
    # key subset of ix_ib_f22_cb, which Rule 6 merged its include into, and the
    # wider index kept its "Supersedes" note and its rebuild.
    rows, _ = run_proc(server, password, "ic_ib_f22", extra=sg)
    promoted = find_rows(rows, index_name="ix_ib_f22_c_d", script_type="MERGE SCRIPT")
    assert_test("O-PromotedLoser",
                "positive control: ix_ib_f22_c_d is promoted to replace uq_ib_f22",
                len(promoted) == 1 and "CREATE UNIQUE INDEX" in promoted[0]["script"],
                "found %d" % len(promoted))
    wide = [r for r in rows if r.get("index_name") == "ix_ib_f22_cb"
            and r.get("script_type") in DEDUPE_SCRIPT_TYPES]
    assert_test("O-PromotedLoser",
                "ix_ib_f22_cb is not rebuilt to absorb the index that stays, and does not claim to supersede it",
                len(wide) == 0 and not any("ix_ib_f22_c_d" in r.get("superseded_info", "") for r in rows
                                           if r.get("index_name") == "ix_ib_f22_cb"),
                "found %s" % [(r.get("script_type"), r.get("superseded_info")) for r in wide])

    # O2: Rule 7.6 adds the key duplicate to the note of the index that replaces
    # the constraint. Rule 5 had already written "Supersedes" on both sides of the
    # duplicate pair, and the note kept the duplicate twice, once without the word.
    rows, _ = run_proc(server, password, "ic_ib_f24", extra=sg)
    # Which of the two the constraint's replacement lands on is the engine's pick
    # among equal candidates, so the assertions follow whichever one it is.
    pair = ("ix_ib_f24_c_d", "ix_ib_f24_c_e")
    merge = [r for r in find_rows(rows, script_type="MERGE SCRIPT") if r.get("index_name") in pair]
    other = [i for i in pair if len(merge) == 1 and i != merge[0].get("index_name")]
    assert_test("O-ReplacementNote",
                "the index that replaces uq_ib_f24 names the constraint and its duplicate once, with the word Supersedes",
                len(merge) == 1 and len(other) == 1
                and merge[0].get("superseded_info")
                == "Will replace constraint uq_ib_f24, Supersedes %s" % other[0],
                "found %s" % [(r.get("index_name"), r.get("superseded_info")) for r in merge])
    loser = find_rows(rows, index_name=other[0] if other else "", script_type="DISABLE SCRIPT")
    assert_test("O-ReplacementNote",
                "the disabled duplicate carries no note claiming it supersedes anything",
                len(loser) == 1 and loser[0].get("superseded_info") in ("N/A", "NULL", ""),
                "found %s" % [r.get("superseded_info") for r in loser])

    # O3: graph tables. Their indexes carry internal pseudo-column names that no
    # script can reference, so a MERGE script fails with Msg 13908 while the paired
    # DISABLE still runs. They are left out of the dedupe rules only.
    graph_built = run_sqlcmd(
        server, password,
        query="SET NOCOUNT ON; SELECT n = COUNT_BIG(*) FROM sys.tables AS t "
              "WHERE t.name IN (N'ic_ib_node', N'ic_ib_edge');")[0]
    if re.search(r"^\s*2\s*$", graph_built, re.MULTILINE):
        rows, _ = run_proc(server, password, "ic_ib_node", extra=sg)
        ctl = find_rows(rows, index_name="ix_ib_n_a", script_type="DISABLE SCRIPT")
        assert_test("O-GraphTables",
                    "positive control: the ordinary key subset on the node table is still disabled",
                    len(ctl) == 1, "found %d" % len(ctl))
        node = [r for r in rows if r.get("index_name") == "ux_ib_n_nodeid"
                and r.get("script_type") in DEDUPE_SCRIPT_TYPES]
        assert_test("O-GraphTables",
                    "ux_ib_n_nodeid, a duplicate of the node table's own graph index, gets no DISABLE",
                    len(node) == 0, "found %s" % [r.get("script") for r in node])
        rows, _ = run_proc(server, password, "ic_ib_edge", extra=sg)
        edge = [r for r in rows if r.get("index_name") in ("ix_ib_e_from", "ix_ib_e_from_to")
                and r.get("script_type") in DEDUPE_SCRIPT_TYPES]
        assert_test("O-GraphTables",
                    "no MERGE or DISABLE script is written for indexes on $from_id and $to_id",
                    len(edge) == 0, "found %s" % [r.get("script") for r in edge])
    else:
        assert_test("O-GraphTables", "graph tables are not built on this version, so nothing to check",
                    True, "skipped")

    # O4: column names that differ only in case, in a case-sensitive database. On
    # a case-insensitive server, which is every CI container, they compared as the
    # same column. The control proves the database was analyzed.
    stdout, _ = run_sqlcmd(
        server, password, database="master",
        query="EXECUTE master.dbo.sp_IndexCleanup @database_name = '%s', @schema_name = 'dbo'%s;"
              % (CASE_DATABASE, sg))
    case_rows = parse_output(stdout)
    ctl = find_rows(case_rows, table_name="ic_cs_real", index_name="ix_cs_real_a", script_type="DISABLE SCRIPT")
    assert_test("O-CaseSensitiveColumns",
                "positive control: the real key subset in the case-sensitive database is disabled",
                len(ctl) == 1, "found %d" % len(ctl))
    false_pairs = [r for r in case_rows if r.get("table_name") in ("ic_cs_sub", "ic_cs_uc")
                   and r.get("script_type") in DEDUPE_SCRIPT_TYPES]
    assert_test("O-CaseSensitiveColumns",
                "[ab] and [AB] are different columns: no subset, no constraint replacement",
                len(false_pairs) == 0,
                "found %s" % [(r.get("table_name"), r.get("index_name"), r.get("script_type"))
                              for r in false_pairs])

    # ---- Group K: who wins a pair when a foreign key is backed by one of them ----
    #
    # The guard keeps an index a foreign key is backed by even when a dedupe rule
    # picked it as the loser. The claim "Supersedes <loser>" and the merged
    # include list live on the WINNER's row, which the guard used to leave alone:
    # the winner was still rebuilt with the kept index's includes while that index
    # stayed.
    #
    # index_priority can see the foreign key since #917, so a pair is no longer
    # settled on index_name where one side backs one, and the guard is reached only
    # where it still has to be: K3, where BOTH sides back a key and neither may go.
    # K1 and K2 now both end with the FK index winning and the duplicate disabled -
    # the same outcome from either name order, which is the point of the term.

    # K1: the key is backed by the index that loses on NAME - which is now the only
    # thing it loses on. These two assertions used to read the other way, and the
    # premise they were written against is the one index_priority just lost: with no
    # foreign key term the pair was settled on index_name, the FK index was picked as
    # the loser, and the guard had to rescue it. The term decides the pair now, so the
    # FK index WINS and nothing ever tries to disable it - which is why there is no
    # KEPT - FOREIGN KEY row to find. That makes this case the mirror of K2 below.
    #
    # Absorbing the includes is safe on an index a foreign key is backed by: the
    # winner's rebuild is CREATE INDEX ... WITH (DROP_EXISTING = ON), which keeps the
    # key columns and the uniqueness the constraint needs. Measured on SQL Server 2022
    # CU27 (16.0.4295.3) on this fixture: the rebuild succeeds and sys.foreign_keys
    # still reports key_index_id pointing at ux_z3_code afterwards. A plain DROP INDEX
    # would be refused, and nothing here emits one for a winner.
    rows, _ = run_proc(server, password, "ic_sg_p3", extra=sg)
    kept = find_rows(rows, index_name="ux_z3_code", script_type="KEPT - FOREIGN KEY")
    assert_test("K-ForeignKeyWinner", "K1: no guard row, because the FK index was never the loser (#917)",
                len(kept) == 0, "found %d" % len(kept))
    loser = find_rows(rows, index_name="ux_a3_code", script_type="DISABLE SCRIPT")
    assert_test("K-ForeignKeyWinner", "K1: the duplicate ux_a3_code is the loser instead",
                len(loser) == 1, "found %d" % len(loser))
    winner = find_rows(rows, index_name="ux_z3_code", script_type="MERGE SCRIPT")
    assert_test("K-ForeignKeyWinner", "K1: the FK-backed ux_z3_code wins the pair and absorbs the includes",
                len(winner) == 1 and "INCLUDE ([e1], [e2])" in winner[0]["script"],
                "found %d: %s" % (len(winner), [r["script"] for r in winner]))
    gone = [r for r in dedupe_rows(rows, "ux_z3_code") if r["script_type"] != "MERGE SCRIPT"]
    assert_test("K-ForeignKeyWinner", "K1: nothing disables or drops ux_z3_code",
                len(gone) == 0, "found %s" % [r["script_type"] for r in gone])
    merge = find_rows(rows, index_name="ux_a3_code", script_type="MERGE SCRIPT")
    assert_test("K-ForeignKeyWinner",
                "K1: ux_a3_code gets no MERGE SCRIPT adding the includes of an index that stays",
                len(merge) == 0, "found %d: %s" % (len(merge), [r["script"] for r in merge]))
    claims = [r for r in rows if r.get("index_name") == "ux_a3_code"
              and "ux_z3_code" in (r.get("superseded_info") or "")]
    assert_test("K-ForeignKeyWinner",
                "K1: nothing says ux_a3_code supersedes ux_z3_code",
                len(claims) == 0, "found %s" % [r["superseded_info"] for r in claims])

    # K2: the key is backed by the index that wins on name. Nothing to unwind: the
    # duplicate is disabled and the winner absorbs its includes, as before.
    rows, _ = run_proc(server, password, "ic_sg_p4", extra=sg)
    loser = find_rows(rows, index_name="ux_z4_code", script_type="DISABLE SCRIPT")
    assert_test("K-ForeignKeyWinner",
                "K2: key backed by the winner, the duplicate ux_z4_code is still disabled",
                len(loser) == 1, "found %d" % len(loser))
    merge = find_rows(rows, index_name="ux_a4_code", script_type="MERGE SCRIPT")
    assert_test("K-ForeignKeyWinner", "K2: the winner ux_a4_code still absorbs its includes",
                len(merge) == 1 and "INCLUDE ([e1], [e2])" in merge[0]["script"],
                "found %d: %s" % (len(merge), [r["script"] for r in merge]))

    # K3: both indexes back a key, so neither may be disabled, and the winner has
    # nothing to absorb.
    rows, _ = run_proc(server, password, "ic_sg_p5", extra=sg)
    kept = find_rows(rows, index_name="ux_z5_code", script_type="KEPT - FOREIGN KEY")
    assert_test("K-ForeignKeyWinner", "K3 positive control: ux_z5_code is KEPT - FOREIGN KEY",
                len(kept) == 1, "found %d" % len(kept))
    both = dedupe_rows(rows, "ux_z5_code") + dedupe_rows(rows, "ux_a5_code")
    assert_test("K-ForeignKeyWinner", "K3: neither index is disabled or merged",
                len(both) == 0, "found %s" % [(r["index_name"], r["script_type"]) for r in both])

    # ---- Group L: a unique index keeps its uniqueness among key duplicates ----
    #
    # See (h) in the module docstring. Each table's outcome is reduced to the
    # indexes it disables (with the index each points at), its MERGE SCRIPT rows
    # and its scripts, and every assertion names the creation orders it failed in.
    def outcome(table):
        rows, _ = run_proc(server, password, table, extra=sg)
        disables = find_rows(rows, script_type="DISABLE SCRIPT")
        merges = find_rows(rows, script_type="MERGE SCRIPT")
        return {
            "disabled": {r["index_name"]: r.get("target_index_name") for r in disables},
            "merges": {r["index_name"]: r for r in merges},
            "scripts": [r["script"] for r in merges + disables],
        }

    uk = {n: outcome("ic_sg_uk%d" % n) for n in range(1, len(L_UK_ORDERS) + 2)}
    ch = {n: outcome("ic_sg_ch%d" % n) for n in range(1, len(L_CH_ORDERS) + 1)}

    def show(shape, n, result):
        return "%s order %s: disabled %s, merged %s" % (
            shape, "".join(dict(uk=L_UK_ORDERS, ch=L_CH_ORDERS)[shape][n - 1]),
            result["disabled"], sorted(result["merges"]))

    # L1: the #918 shape. The unique index has the shortest include list and the
    # name that sorts last, so a non-unique index that reaches the multi-winner
    # step beats it on both of the old tie-breakers.
    lost = [show("uk", n, uk[n]) for n in range(1, len(L_UK_ORDERS) + 1)
            if "ux_uk%d" % n in uk[n]["disabled"]]
    assert_test("L-KeyDuplicateWinner",
                "L1: in all six creation orders the unique index is not disabled",
                len(lost) == 0, "; ".join(lost))
    wrong = [show("uk", n, uk[n]) for n in range(1, len(L_UK_ORDERS) + 1)
             if uk[n]["disabled"] != {"ix_a_uk%d" % n: "ux_uk%d" % n, "ix_b_uk%d" % n: "ux_uk%d" % n}
             or sorted(uk[n]["merges"]) != ["ux_uk%d" % n]]
    assert_test("L-KeyDuplicateWinner",
                "L1: in all six orders the unique index gets the MERGE SCRIPT and both duplicates point at it",
                len(wrong) == 0, "; ".join(wrong))

    # Run every L1 script, then a duplicate insert into each table, rolled back.
    scripts = [s for n in range(1, len(L_UK_ORDERS) + 1) for s in uk[n]["scripts"]]
    out, errs = exec_in_rolled_back_transaction(
        server, password, scripts,
        "".join(DUP_PROBE_SQL % {"t": "ic_sg_uk%d" % n, "m": "DUP%d" % n}
                for n in range(1, len(L_UK_ORDERS) + 1)))
    dups = {n: probe_fields(out, "DUP%d" % n) for n in range(1, len(L_UK_ORDERS) + 1)}
    allowed = ["order %s: %s" % ("".join(L_UK_ORDERS[n - 1]), dups[n])
               for n in dups if dups[n] != ["error", "2601"]]
    assert_test("L-KeyDuplicateWinner",
                "L1: run, the scripts leave k unique: a duplicate insert fails with 2601 in all six tables",
                len(allowed) == 0 and not errs, "%s errors=%s" % ("; ".join(allowed), errs))

    # L2: two unique indexes. The wider one wins, and the index Rule 5 pointed at
    # the narrower one is moved to the winner rather than left on a loser.
    disabled = uk[len(L_UK_ORDERS) + 1]["disabled"]
    merges = uk[len(L_UK_ORDERS) + 1]["merges"]
    assert_test("L-KeyDuplicateWinner",
                "L2: with two unique indexes the wider one wins and both others point at it",
                disabled == {"ix_uk7": "ux_b_uk7", "ux_a_uk7": "ux_b_uk7"}
                and sorted(merges) == ["ux_b_uk7"],
                "disabled %s, merged %s" % (disabled, sorted(merges)))
    sup = merges["ux_b_uk7"].get("superseded_info") if "ux_b_uk7" in merges else None
    assert_test("L-KeyDuplicateWinner",
                "L2: the winner's Supersedes text names both losers and not itself",
                sup == "Supersedes ix_uk7, ux_a_uk7", "found %r" % sup)

    # L3: the usage-skewed shape. When Rule 5 pointed ix_m_chN at ix_s_chN and
    # ix_s_chN at the unique index, the single-winner merge found only ix_s_chN
    # and ix_m_chN's include was merged into nothing while it was still disabled.
    short = []
    for n in range(1, len(L_CH_ORDERS) + 1):
        winner = ch[n]["merges"].get("ux_ch%d" % n)
        if "ux_ch%d" % n in ch[n]["disabled"] or winner is None \
                or "INCLUDE ([x], [y], [z])" not in winner["script"]:
            short.append(show("ch", n, ch[n]) + (
                " (%s)" % winner["script"] if winner else ""))
    assert_test("L-KeyDuplicateWinner",
                "L3: in all six orders the unique index survives and includes every duplicate's columns",
                len(short) == 0, "; ".join(short))
    wrong = [show("ch", n, ch[n]) for n in range(1, len(L_CH_ORDERS) + 1)
             if ch[n]["disabled"] != {"ix_m_ch%d" % n: "ux_ch%d" % n, "ix_s_ch%d" % n: "ux_ch%d" % n}]
    assert_test("L-KeyDuplicateWinner",
                "L3: in all six orders both duplicates point at the unique index",
                len(wrong) == 0, "; ".join(wrong))

    # Every winner in every Group L table names exactly the indexes that point at it.
    texts = []
    for shape, results_by_n in (("uk", uk), ("ch", ch)):
        for n, result in results_by_n.items():
            for name, row in result["merges"].items():
                want = "Supersedes " + ", ".join(
                    sorted(i for i, t in result["disabled"].items() if t == name))
                if row.get("superseded_info") != want:
                    texts.append("%s%d %s: %r, expected %r" % (
                        shape, n, name, row.get("superseded_info"), want))
    assert_test("L-KeyDuplicateWinner",
                "L4: each winner's Supersedes text names exactly the indexes that point at it",
                len(texts) == 0, "; ".join(texts))

    # ---- Group M: three same-key indexes, one backs a foreign key or skips duplicates ----
    #
    # Rule 5 can leave two MERGE INCLUDES rows in such a group, and the step that
    # picks one winner from them sorted by is_unique, include length and name. It
    # did not read the foreign key or IGNORE_DUP_KEY terms index_priority gained in
    # #917 and #916, so the plain wide unique index could beat the index the key is
    # backed by, or the one that skips duplicates. The guard and the carried option
    # kept the behaviour, but the wrong index won. Every name order must give the
    # same winner. Measured on 2022 CU27: run over the whole schema, dev got the
    # winner wrong in all twelve tables.
    m_rows, _ = run_proc_schema(server, password, "icm", extra=sg)

    def m_outcome(table):
        rows = find_rows(m_rows, table_name=table)
        return {
            "disabled": {r["index_name"]: r.get("target_index_name")
                         for r in find_rows(rows, script_type="DISABLE SCRIPT")},
            "merges": sorted(r["index_name"] for r in find_rows(rows, script_type="MERGE SCRIPT")),
            "kept_fk": sorted(r["index_name"] for r in find_rows(rows, script_type="KEPT - FOREIGN KEY")),
            "scripts": [r["script"] for r in find_rows(rows, script_type="MERGE SCRIPT")
                        + find_rows(rows, script_type="IGNORE_DUP_KEY SCRIPT")
                        + find_rows(rows, script_type="DISABLE SCRIPT")],
        }

    for shape, role, label in (("mf", "fk", "M1: the index the foreign key is backed by"),
                               ("mi", "skip", "M2: the IGNORE_DUP_KEY index")):
        wrong, scripts, probes = [], [], ""
        for n, (key, wide, mid) in enumerate(M_NAMES, start=1):
            table = "ic_sg_%s%d" % (shape, n)
            result = m_outcome(table)
            winner = "%s_%s" % (key, role)
            want = {"%s_wide" % wide: winner, "%s_mid" % mid: winner}
            if result["disabled"] != want or result["merges"] != [winner] or result["kept_fk"]:
                wrong.append("names %s: disabled %s, merged %s, kept by the guard %s"
                             % ("".join((key, wide, mid)), result["disabled"],
                                result["merges"], result["kept_fk"]))
            scripts += result["scripts"]
            probes += (M_FK_PROBE_SQL if shape == "mf" else M_IDK_PROBE_SQL) % {
                "t": table, "m": "M%s%d" % (shape, n)}
        assert_test("M-ThreeKeyDuplicates",
                    "%s wins in all six name orders and both others point at it" % label,
                    len(wrong) == 0, "; ".join(wrong))

        out, errs = exec_in_rolled_back_transaction(server, password, scripts, probes)
        outcomes = {n: probe_fields(out, "M%s%d" % (shape, n)) for n in range(1, len(M_NAMES) + 1)}
        expect = ["error", "547"] if shape == "mf" else ["inserted", "1"]
        bad = ["names %s: %s" % ("".join(M_NAMES[n - 1]), o) for n, o in outcomes.items() if o != expect]
        assert_test("M-ThreeKeyDuplicates",
                    "%s: run, the scripts keep the behaviour (%s) in all six tables"
                    % (label.split(":")[0], "an orphan child fails with 547" if shape == "mf"
                       else "a duplicate key is skipped"),
                    len(bad) == 0 and not errs, "%s errors=%s" % ("; ".join(bad), errs))

    return results


def main():
    server = "SQL2022"
    password = "L!nt0044"

    # Parse args
    args = sys.argv[1:]
    for i, arg in enumerate(args):
        if arg == "--server" and i + 1 < len(args):
            server = args[i + 1]
        elif arg == "--password" and i + 1 < len(args):
            password = args[i + 1]

    print("Running rule coverage tests against %s..." % server)
    print()

    uptime_days = get_uptime_days(server, password)
    print("Server uptime: %d days" % uptime_days)

    if uptime_days > 7:
        print("Uptime is over 7 days, so @dedupe_only stays off and Rule 1 is")
        print("reachable. Asserting that the never-read index is flagged unused.")
    else:
        print("Uptime is 7 days or less, so sp_IndexCleanup auto-enables")
        print("@dedupe_only and Rule 1 cannot run. This is deliberate: usage data")
        print("from a freshly started instance is not worth acting on. Rule 1")
        print("itself is therefore not testable on this instance, so what gets")
        print("asserted instead is THE GUARD -- that @dedupe_only really was")
        print("auto-enabled and that no index is recommended as unused. This is a")
        print("verification, not a skip.")
    print()

    # Create the scratch database if it is not already there. On an established
    # instance it persists between runs (nothing drops it), but a fresh instance
    # -- every CI container -- has never had it. run_sql_script below connects
    # with -d Crap, so without this the setup connection fails with Msg 4060
    # ("Cannot open database"), which is Level 11 and slips past the Level-16
    # error check, silently leaving the fixture unbuilt and every Crap-scoped
    # assertion to fail with "found 0". CrapA/CrapB are already created this way.
    print("Ensuring the %s database exists..." % TEST_DATABASE)
    run_sqlcmd(server, password, database="master",
               query="IF DB_ID('%s') IS NULL CREATE DATABASE %s;"
                     % (TEST_DATABASE, TEST_DATABASE))

    # Rule 1 judges each database on its own usage window, not the server uptime
    # alone. Crap is old on an established instance and new on a fresh one, so
    # ask rather than assume: a long-up server with a brand new Crap skips Rule 1.
    window_days = get_usage_window_days(server, password, TEST_DATABASE)
    print("%s usage window: %d days" % (TEST_DATABASE, window_days))
    if uptime_days > 7 and window_days <= 7:
        print("%s is %d days old, so Rule 1 is skipped for it even though the" % (TEST_DATABASE, window_days))
        print("server is not new. The guard assertions apply to it.")
    print()

    print("Building synthetic fixture in %s..." % TEST_DATABASE)
    stdout, stderr = run_sql_script(server, password, SETUP_SQL)

    # Same check the other harnesses use.
    errors = sql_errors(stdout, stderr)

    if errors:
        print("ERROR: SQL errors during fixture setup:")
        for e in errors:
            print("  " + e)
        print()
        print("The fixture did not build, so the assertions below would be")
        print("testing something other than what they claim.")
        sys.exit(1)

    print("Building multi-database fixture (%s, %s) for Groups F and G..."
          % (MDB_DATABASE_FIRST, MDB_DATABASE_SECOND))
    print()

    # Everything from here down is inside the try. The databases must come off
    # this instance whatever happens next -- a failed assertion, a failed fixture
    # build, or an exception nobody predicted. sys.exit raises SystemExit, so the
    # error path below unwinds through the same finally as a passing run does.
    try:
        stdout, stderr = run_sql_script(server, password, MDB_SETUP_SQL,
                                        database="master")
        errors = sql_errors(stdout, stderr)

        if errors:
            print("ERROR: SQL errors during multi-database fixture setup:")
            for e in errors:
                print("  " + e)
            print()
            print("Group F's fixture did not build, so its assertions of absence")
            print("would pass for the wrong reason.")
            sys.exit(1)

        # Group G's tables ride on the same CrapA/CrapB the block above created.
        stdout, stderr = run_sql_script(server, password, MDB_G_SETUP_SQL,
                                        database="master")
        errors = sql_errors(stdout, stderr)

        if errors:
            print("ERROR: SQL errors during Group G fixture setup:")
            for e in errors:
                print("  " + e)
            print()
            print("Group G's fixture did not build, so its assertions of absence")
            print("would pass for the wrong reason.")
            sys.exit(1)

        # Groups I to L: script-generation fixtures in the Crap database.
        stdout, stderr = run_sql_script(server, password, SCRIPTGEN_SETUP_SQL)
        errors = sql_errors(stdout, stderr)

        if errors:
            print("ERROR: SQL errors during Group I-L fixture setup:")
            for e in errors:
                print("  " + e)
            print()
            print("Their fixtures did not build, so the assertions would be")
            print("testing something other than what they claim.")
            sys.exit(1)

        # Group O: dedupe rule fixes, in Crap and in a case-sensitive database.
        stdout, stderr = run_sql_script(server, password, DEDUPE_FIX_SETUP_SQL)
        errors = sql_errors(stdout, stderr)
        stdout, stderr = run_sql_script(server, password, CASE_SETUP_SQL,
                                        database="master")
        errors += sql_errors(stdout, stderr)
        stdout, stderr = run_sql_script(server, password, CASE_FIXTURE_SQL,
                                        database=CASE_DATABASE)
        errors += sql_errors(stdout, stderr)

        if errors:
            print("ERROR: SQL errors during Group O fixture setup:")
            for e in errors:
                print("  " + e)
            print()
            print("Their fixtures did not build, so the assertions would be")
            print("testing something other than what they claim.")
            sys.exit(1)

        results = run_tests(server, password, uptime_days, window_days)

        # Group P: run the printed scripts and check what is still covered.
        def assert_coverage(group, name, passed, detail):
            results.append({"group": group, "name": name,
                            "passed": passed, "detail": detail})

        run_coverage_tests(sys.modules[__name__], server, password,
                           assert_coverage)
    finally:
        run_sql_script(server, password, DEDUPE_FIX_CLEANUP_SQL)
        run_sql_script(server, password, CASE_CLEANUP_SQL, database="master")
        run_sql_script(server, password, SCRIPTGEN_CLEANUP_SQL)
        run_sql_script(server, password, CLEANUP_SQL)
        run_sql_script(server, password, MDB_CLEANUP_SQL, database="master")

    # Report
    passed = sum(1 for r in results if r["passed"])
    failed = sum(1 for r in results if not r["passed"])

    for r in results:
        status = "PASS" if r["passed"] else "FAIL"
        print("  [%s] %s: %s  (%s)" % (status, r["group"], r["name"], r["detail"]))

    print()
    print("Results: %d passed, %d failed, %d total" % (passed, failed, len(results)))

    if failed > 0:
        print()
        print("FAILED TESTS:")
        for r in results:
            if not r["passed"]:
                print("  %s: %s  (%s)" % (r["group"], r["name"], r["detail"]))
        sys.exit(1)
    else:
        print("All tests passed!")


if __name__ == "__main__":
    main()
