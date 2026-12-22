"""
Group P: run the printed scripts and check that nothing lost its covering index.

Every table below gets its own database objects. The procedure runs once over the
whole database, every script it prints is executed, and then each nonclustered
index that existed before has to be covered by an index that is still enabled: one
whose keys start with its keys and which holds all of its columns.

Also here: exact duplicates in every creation order (one keeper, two disables
that both name it), the row count of heaps and clustered columnstore tables, the
compression script of a NEEDS REVIEW index, and a unique index whose keys are in
another order than the constraint's.

Called by rule_coverage_test.py. Set IC_COVERAGE_DATABASE to use another scratch
database name; the database is dropped and created, then dropped again.
"""
import itertools
import os

DATABASE = os.environ.get("IC_COVERAGE_DATABASE", "ic_coverage")

CREATE_DATABASE_SQL = """
IF DB_ID('%(db)s') IS NOT NULL
BEGIN
    ALTER DATABASE %(db)s SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE %(db)s;
END;
GO
CREATE DATABASE %(db)s;
GO
""" % {"db": DATABASE}

DROP_DATABASE_SQL = """
IF DB_ID('%(db)s') IS NOT NULL
BEGIN
    ALTER DATABASE %(db)s SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE %(db)s;
END;
""" % {"db": DATABASE}

# Two indexes on the constraint's keys and one on its leading column. ix_1 sorts
# first by name, so it is the one the subset points at whatever was created first.
SUBSET_INDEXES = {
    "ix_1": "(a, b) INCLUDE (c)",
    "ix_2": "(a, b) INCLUDE (e)",
    "ix_s": "(a) INCLUDE (d)",
}

# table name -> (index creation order, has a referencing foreign key)
SUBSET_CASES = {}
for foreign_key in (False, True):
    suffix = "_fk" if foreign_key else ""
    SUBSET_CASES["p_one" + suffix] = (("ix_1", "ix_s"), foreign_key)
    SUBSET_CASES["p_12" + suffix] = (("ix_1", "ix_2", "ix_s"), foreign_key)
    SUBSET_CASES["p_21" + suffix] = (("ix_2", "ix_1", "ix_s"), foreign_key)

DUPLICATE_CASES = {
    "p_dup_" + "".join(order): order
    for order in itertools.permutations("abc")
}

ROWS = 100


def setup_sql():
    batches = []

    def table(name, extra=""):
        batches.append(
            "CREATE TABLE dbo.%s (id integer IDENTITY NOT NULL CONSTRAINT pk_%s "
            "PRIMARY KEY CLUSTERED, a integer NOT NULL, b integer NOT NULL, "
            "c integer NOT NULL, d integer NOT NULL, e integer NOT NULL%s);"
            % (name, name, extra))
        batches.append(
            "INSERT INTO dbo.%s (a, b, c, d, e) SELECT TOP (%d) n.n, n.n, n.n, "
            "n.n, n.n FROM (SELECT n = ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) "
            "FROM sys.all_columns AS ac) AS n;" % (name, ROWS))

    def index(table_name, index_name, definition, unique=""):
        batches.append("CREATE %sINDEX %s ON dbo.%s %s;"
                       % (unique, index_name, table_name, definition))

    for name, (order, foreign_key) in sorted(SUBSET_CASES.items()):
        table(name, ", CONSTRAINT uq_%s UNIQUE NONCLUSTERED (a, b)" % name)
        for index_name in order:
            index(name, index_name, SUBSET_INDEXES[index_name])
        if foreign_key:
            batches.append(
                "CREATE TABLE dbo.%s_child (a integer NOT NULL, b integer NOT "
                "NULL, CONSTRAINT fk_%s FOREIGN KEY (a, b) REFERENCES dbo.%s "
                "(a, b));" % (name, name, name))

    for name, order in sorted(DUPLICATE_CASES.items()):
        table(name)
        for letter in order:
            index(name, "ix_" + letter, "(a) INCLUDE (b)")

    table("p_review")
    index("p_review", "ix_abc", "(a, b, c)")
    index("p_review", "ix_acb", "(a, c, b)")

    table("p_order", ", CONSTRAINT uq_p_order UNIQUE NONCLUSTERED (a, b, c)")
    index("p_order", "ux_acb", "(a, c, b)", unique="UNIQUE ")

    # A heap and a clustered columnstore table, each with a rowstore index
    batches.append("CREATE TABLE dbo.p_heap (a integer NOT NULL, b integer NOT NULL);")
    batches.append("CREATE TABLE dbo.p_cci (a integer NOT NULL, b integer NOT NULL);")
    batches.append("CREATE CLUSTERED COLUMNSTORE INDEX cci_p_cci ON dbo.p_cci;")
    for name in ("p_heap", "p_cci"):
        batches.append(
            "INSERT INTO dbo.%s (a, b) SELECT TOP (%d) 1, 1 FROM "
            "sys.all_columns AS ac;" % (name, ROWS))
        index(name, "ix_a", "(a)")

    # A clustered columnstore table with a partitioned rowstore index, which
    # also gets one rebuild script per partition
    batches.append("CREATE PARTITION FUNCTION pf_p (integer) AS RANGE RIGHT FOR VALUES (50);")
    batches.append("CREATE PARTITION SCHEME ps_p AS PARTITION pf_p ALL TO ([PRIMARY]);")
    batches.append("CREATE TABLE dbo.p_cci_part (a integer NOT NULL, b integer NOT NULL) ON ps_p (a);")
    batches.append("CREATE CLUSTERED COLUMNSTORE INDEX cci_p_cci_part ON dbo.p_cci_part;")
    # Statistics that do not recompute, and incremental statistics
    batches.append("CREATE TABLE dbo.p_stats (a integer NOT NULL, b integer NOT NULL) ON ps_p (a);")
    for name in ("p_cci_part", "p_stats"):
        batches.append(
            "INSERT INTO dbo.%s (a, b) SELECT TOP (%d) n.n, n.n FROM (SELECT n = "
            "ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) FROM sys.all_columns AS "
            "ac) AS n;" % (name, ROWS))
    index("p_cci_part", "ix_a", "(a)")
    index("p_stats", "ix_norecompute", "(b) WITH (STATISTICS_NORECOMPUTE = ON)")
    index("p_stats", "ix_incremental", "(a, b) WITH (STATISTICS_INCREMENTAL = ON)")

    # The same keys in another order: one pair with different filters, one
    # pair with the same filter
    table("p_filter")
    index("p_filter", "ix_abc", "(a, b, c) WHERE a > 0")
    index("p_filter", "ix_acb", "(a, c, b)")
    table("p_filter_same")
    index("p_filter_same", "ix_abc", "(a, b, c) WHERE a > 0")
    index("p_filter_same", "ix_acb", "(a, c, b) WHERE a > 0")

    # A clustered unique constraint
    batches.append(
        "CREATE TABLE dbo.p_uc (id integer NOT NULL CONSTRAINT pk_p_uc PRIMARY KEY "
        "NONCLUSTERED, a integer NOT NULL, CONSTRAINT uq_p_uc UNIQUE CLUSTERED (a));")
    batches.append(
        "INSERT INTO dbo.p_uc (id, a) SELECT TOP (%d) n.n, n.n FROM (SELECT n = "
        "ROW_NUMBER() OVER (ORDER BY (SELECT NULL)) FROM sys.all_columns AS ac) "
        "AS n;" % ROWS)

    # One read of every nonclustered index, so no index counts as unused
    batches.append("""DECLARE @sql nvarchar(max) = N'DECLARE @x bigint;';

SELECT
    @sql += N' SELECT @x = COUNT_BIG(*) FROM dbo.' + QUOTENAME(t.name) +
    N' AS x WITH (INDEX (' + QUOTENAME(i.name) + N'))' +
    ISNULL(N' WHERE ' + i.filter_definition, N'') + N';'
FROM sys.indexes AS i
JOIN sys.tables AS t
  ON t.object_id = i.object_id
WHERE i.type = 2;

EXECUTE sys.sp_executesql @sql;""")

    return "\nGO\n".join(batches) + "\nGO\n"


STATE_SQL = """SET NOCOUNT ON;
SELECT
    marker = 'IXSTATE',
    table_name = t.name,
    index_name = i.name,
    is_disabled = i.is_disabled,
    key_list =
        STUFF((SELECT ',' + c.name FROM sys.index_columns AS ic JOIN sys.columns AS c
        ON c.object_id = ic.object_id AND c.column_id = ic.column_id
        WHERE ic.object_id = i.object_id AND ic.index_id = i.index_id
        AND ic.is_included_column = 0 ORDER BY ic.key_ordinal FOR XML PATH('')), 1, 1, ''),
    include_list =
        ISNULL(STUFF((SELECT ',' + c.name FROM sys.index_columns AS ic JOIN sys.columns AS c
        ON c.object_id = ic.object_id AND c.column_id = ic.column_id
        WHERE ic.object_id = i.object_id AND ic.index_id = i.index_id
        AND ic.is_included_column = 1 ORDER BY c.name FOR XML PATH('')), 1, 1, ''), '')
FROM sys.indexes AS i
JOIN sys.tables AS t
  ON t.object_id = i.object_id
WHERE i.type = 2;
"""


def index_state(stdout):
    """(table, index) -> (enabled, key list, set of include columns)."""
    state = {}
    for line in stdout.split("\n"):
        cols = [c.strip() for c in line.split("\t")]
        if cols[0] != "IXSTATE":
            continue
        cols += [""] * (6 - len(cols))
        state[(cols[1], cols[2])] = (
            cols[3] == "0",
            cols[4].split(","),
            set(filter(None, cols[5].split(","))),
        )
    return state


STATS_SQL = """SET NOCOUNT ON;
SELECT
    marker = 'STATS',
    stats_name = s.name,
    no_recompute = s.no_recompute,
    is_incremental = s.is_incremental
FROM sys.stats AS s
WHERE s.object_id = OBJECT_ID(N'dbo.p_stats')
AND   s.name IN (N'ix_norecompute', N'ix_incremental');
"""

# Drop the clustered unique constraint, run the definition the procedure printed
# for it, report what exists, then roll back
RECREATE_SQL = """SET NOCOUNT ON;
BEGIN TRANSACTION;
ALTER TABLE dbo.p_uc DROP CONSTRAINT uq_p_uc;
EXECUTE (N'%s');
SELECT
    marker = 'RECREATED',
    kc.type,
    i.type_desc
FROM sys.key_constraints AS kc
JOIN sys.indexes AS i
  ON  i.object_id = kc.parent_object_id
  AND i.index_id = kc.unique_index_id
WHERE kc.name = N'uq_p_uc';
ROLLBACK;
"""

SERVER_SQL = """SET NOCOUNT ON;
SELECT
    marker = 'SERVER',
    edition = CONVERT(integer, SERVERPROPERTY('EngineEdition')),
    major = CONVERT(integer, PARSENAME(CONVERT(varchar(30), SERVERPROPERTY('ProductVersion')), 4));
"""


def marked(stdout, marker):
    """The tab-delimited lines that start with a marker, without it."""
    return [cols[1:] for cols in
            ([c.strip() for c in line.split("\t")] for line in stdout.split("\n"))
            if cols[0] == marker]


def uncovered(before, after, table_name):
    """The indexes of a table that no enabled index covers after the scripts."""
    missing = []
    for (table, name), (_, keys, includes) in sorted(before.items()):
        if table != table_name:
            continue
        needed = set(keys) | includes
        if not any(
            other == table_name
            and enabled
            and other_keys[:len(keys)] == keys
            and needed <= (set(other_keys) | other_includes)
            for (other, _), (enabled, other_keys, other_includes) in after.items()
        ):
            missing.append("%s(%s)" % (name, ",".join(sorted(needed))))
    return missing


def run_coverage_tests(helpers, server, password, assert_test):
    """helpers is the rule_coverage_test module, for its sqlcmd and parsers."""
    group = "P-Coverage"

    def errors_of(result):
        return helpers.sql_errors(*result)

    try:
        errors = errors_of(helpers.run_sql_script(
            server, password, CREATE_DATABASE_SQL, database="master"))
        errors += errors_of(helpers.run_sql_script(
            server, password, setup_sql(), database=DATABASE))
        assert_test(group, "fixtures build", not errors, "; ".join(errors[:3]))
        if errors:
            return

        before = index_state(helpers.run_sql_script(
            server, password, STATE_SQL, database=DATABASE)[0])

        stdout, _ = helpers.run_sqlcmd(
            server, password, database="master",
            query="EXECUTE master.dbo.sp_IndexCleanup @database_name = '%s';"
                  % DATABASE)
        rows = helpers.parse_output(stdout)
        summary = helpers.parse_summary(stdout)

        scripts = [r for r in rows
                   if r.get("script", "").startswith(("SET ", "CREATE ", "ALTER "))]
        errors = errors_of(helpers.run_sql_script(
            server, password,
            "\nGO\n".join(r["script"] for r in scripts) + "\nGO\n",
            database=DATABASE))
        assert_test(group, "every printed script runs",
                    bool(scripts) and not errors,
                    "%d scripts; %s" % (len(scripts), "; ".join(errors[:3])))

        after = index_state(helpers.run_sql_script(
            server, password, STATE_SQL, database=DATABASE)[0])

        for name in sorted(list(SUBSET_CASES) + list(DUPLICATE_CASES)):
            missing = uncovered(before, after, name)
            assert_test(group, "%s: every column is still covered" % name,
                        any(t == name for t, _ in before) and not missing,
                        "uncovered: %s" % (", ".join(missing) or "none"))

        disabled = {(r["table_name"], r["index_name"]) for r in scripts
                    if r["script_type"].startswith("DISABLE")}
        dangling = sorted(
            "%s.%s -> %s" % (r["table_name"], r["index_name"],
                             r["target_index_name"])
            for r in scripts
            if r["script_type"].startswith("DISABLE")
            and (r["table_name"], r["target_index_name"]) in disabled)
        assert_test(group, "no replacement is itself disabled", not dangling,
                    ", ".join(dangling) or "none")

        for name in sorted(DUPLICATE_CASES):
            found = sorted(
                (r["index_name"], r["target_index_name"]) for r in scripts
                if r["table_name"] == name
                and r["script_type"].startswith("DISABLE"))
            assert_test(group, "%s: both extra duplicates name ix_a" % name,
                        found == [("ix_b", "ix_a"), ("ix_c", "ix_a")],
                        str(found))

        review = [r["index_name"] for r in rows
                  if r["table_name"] == "p_review"
                  and r["script_type"] == "NEEDS REVIEW"]
        compressed = {r["index_name"] for r in scripts
                      if r["table_name"] == "p_review"
                      and "DATA_COMPRESSION = PAGE" in r["script"]}
        assert_test(group, "a NEEDS REVIEW index gets a compression script",
                    bool(review) and set(review) <= compressed,
                    "review %s, compression %s" % (review, sorted(compressed)))

        reported = [(r["index_name"], r["consolidation_rule"]) for r in rows
                    if r["table_name"] == "p_order"
                    and r["script_type"] == "NEEDS REVIEW"]
        assert_test(group,
                    "a unique index in another key order is a pair to review",
                    bool(reported)
                    and reported[0][1] == "Same Keys Different Order",
                    str(reported))

        # SQL Server 2016 and 2017 cannot rebuild an index online on a clustered
        # columnstore table. Every other online-capable server still does.
        edition, major = marked(helpers.run_sql_script(
            server, password, SERVER_SQL, database=DATABASE)[0], "SERVER")[0]
        online = "ON" if edition in ("3", "5", "8") else "OFF"
        cci_online = "OFF" if major in ("13", "14") and edition not in ("5", "8") else online
        for name, expected in (("p_cci", cci_online),
                               ("p_cci_part", cci_online),
                               ("p_heap", online)):
            rebuilds = [r["script"] for r in scripts if r["table_name"] == name]
            assert_test(group, "%s: every rebuild says ONLINE = %s" % (name, expected),
                        bool(rebuilds)
                        and all("ONLINE = %s" % expected in x for x in rebuilds),
                        str(rebuilds))
        assert_test(group, "p_cci_part: a single partition has its own script",
                    any("REBUILD PARTITION = 1 " in r["script"] for r in scripts
                        if r["table_name"] == "p_cci_part"), "")

        assert_test(group, "the summary row comes first",
                    bool(rows) and rows[0]["script_type"] == "Index Cleanup Scripts",
                    "first row is %s" % (rows[0]["script_type"] if rows else None))

        for name, flagged in (("p_filter", False), ("p_filter_same", True)):
            rules = [r["consolidation_rule"] for r in rows
                     if r["table_name"] == name]
            assert_test(group,
                        "%s: %sflagged as Same Keys Different Order"
                        % (name, "" if flagged else "not "),
                        bool(rules)
                        and ("Same Keys Different Order" in rules) == flagged,
                        str(rules))

        # ix_b and ix_c are disabled, which leaves ix_a and the primary key
        counts = [r.get("compressable_indexes") for r in summary
                  if r.get("level") == "TABLE" and r.get("table_name") == "p_dup_abc"]
        assert_test(group, "a disabled index is not counted as compressable",
                    counts == ["2"], "compressable_indexes %s" % counts)

        definitions = [r["original_index_definition"] for r in rows
                       if r["index_name"] == "uq_p_uc"]
        definition = definitions[0] if definitions else ""
        assert_test(group, "a clustered unique constraint is written as a constraint",
                    definition.startswith("ALTER TABLE ")
                    and "ADD CONSTRAINT [uq_p_uc] UNIQUE CLUSTERED ([a])" in definition,
                    definition)
        stdout, stderr = helpers.run_sql_script(
            server, password, RECREATE_SQL % definition.replace("'", "''"),
            database=DATABASE)
        recreated = marked(stdout, "RECREATED")
        assert_test(group, "its original definition brings the constraint back",
                    not helpers.sql_errors(stdout, stderr)
                    and recreated == [["UQ", "CLUSTERED"]], str(recreated))

        # ALTER INDEX ... REBUILD keeps both statistics options without naming
        # them, so the compression scripts leave them out
        stats = sorted(marked(helpers.run_sql_script(
            server, password, STATS_SQL, database=DATABASE)[0], "STATS"))
        assert_test(group, "the rebuild scripts keep the statistics options",
                    stats == [["ix_incremental", "0", "1"],
                              ["ix_norecompute", "1", "0"]], str(stats))

        for name in ("p_heap", "p_cci"):
            counts = [r.get("total_rows") for r in summary
                      if r.get("level") == "TABLE"
                      and r.get("table_name") == name]
            assert_test(group, "%s: the TABLE row counts its rows" % name,
                        counts == [str(ROWS)], "total_rows %s" % counts)
    finally:
        helpers.run_sql_script(server, password, DROP_DATABASE_SQL,
                               database="master")
