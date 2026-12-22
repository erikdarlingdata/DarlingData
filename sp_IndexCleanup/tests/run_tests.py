"""
sp_IndexCleanup Adversarial Test Runner
=======================================
Runs adversarial_test.sql, captures output, and validates expected results.

Usage:
    python run_tests.py [--server SQL2022] [--password "L!nt0044"]
"""

import os
import re
import secrets
import shlex
import subprocess
import sys
import tempfile
import time


def _sqlcmd_prefix():
    """The sqlcmd binary plus any connection args, overridable via environment
    so the harness runs both locally and in CI. Locally SQLCMD_BIN defaults to
    'sqlcmd' on PATH and SQLCMD_CONN_ARGS is empty; CI sets SQLCMD_BIN to the
    go-based sqlcmd and SQLCMD_CONN_ARGS to '-C -N disable' -- trust the
    container's self-signed cert and disable encryption, which the modern Go
    TLS stack needs to connect to the SQL Server 2017 container."""
    return [os.environ.get("SQLCMD_BIN", "sqlcmd")] + shlex.split(
        os.environ.get("SQLCMD_CONN_ARGS", ""))


HERE = os.path.dirname(os.path.abspath(__file__))


def find_sql_errors(text):
    """Return any SQL errors of severity 16 or higher found in text.

    go-sqlcmd reports errors on stdout, so both streams have to be checked.
    Matching the severity numerically catches Level 16 through 19 rather than
    only the literal "Level 16".
    """
    if not text:
        return []

    return re.findall(r"Msg \d+, Level 1[6-9][^\n]*", text)


def run_sqlcmd(server, password):
    """Run the test SQL and capture output."""
    cmd = [
        *_sqlcmd_prefix(),
        "-S", server, "-U", "sa", "-P", password,
        "-d", "StackOverflow2013",
        "-i", os.path.join(HERE, "adversarial_test.sql"),
        "-W",  # trim trailing spaces
        "-s", "\t",  # tab delimiter
    ]
    result = subprocess.run(cmd, capture_output=True, text=True, timeout=300)
    return result.stdout, result.stderr


def parse_output(stdout):
    """Parse the script result set, the first one headed by script_type.

    Capture starts at the header line and stops at the blank line sqlcmd prints
    after the set. The summary report that follows on a full run has 31 columns,
    enough to pass the column-count check against the script set's 15, so it has
    to be left out here or its rows are zipped under the script set's column
    names. Findings and the summary report are not script rows: see
    parse_findings.
    """
    rows = []
    headers = None

    for line in stdout.split("\n"):
        if not line.strip():
            if headers is not None:
                break
            continue
        cols = [c.strip() for c in line.split("\t")]
        if headers is None:
            if "script_type" in cols and "index_name" in cols:
                headers = cols
            continue
        if line.startswith("---"):
            continue
        if len(cols) >= len(headers):
            rows.append(dict(zip(headers, cols)))

    return rows


def parse_findings(stdout):
    """Parse the findings result sets into rows, kept apart from the main rows.

    The advisory findings (FILTERED INDEXES NEEDING INCLUDED COLUMNS and the
    others) come back as result sets of their own, headed by finding_type. They
    have no script_type, so parse_output never starts a header for them, and
    their rows are narrower than the main result set's so they fall through its
    column-count check. They are parsed here instead, one header per result
    set: each header runs until the blank line sqlcmd prints after the set.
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


def run_tests(rows, findings=()):
    """Run all assertions and return results.

    rows is the main result set, findings the advisory result sets (see
    parse_findings).
    """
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

    # ---- Group 1: UC as superset (#721, #724) ----

    # 1a: NC subset of UC → DISABLE
    matches = find_rows(rows, table_name="test_ic_uc", index_name="ix_uc_ab",
                        script_type="DISABLE SCRIPT")
    assert_test("1-UC", "1a: NC subset of UC flagged DISABLE",
                len(matches) == 1, f"found {len(matches)}")

    # 1a: A unique CONSTRAINT must NOT be picked as the wider merge target.
    #
    # These two assertions used to expect the opposite, and the proc used to
    # oblige, emitting:
    #   CREATE UNIQUE INDEX [uq_uc_abc] ... INCLUDE ([col_e])
    #       WITH (DROP_EXISTING = ON, ...)
    # against a constraint-backed index. SQL Server rejects that outright with
    # Msg 1907 ("The new index definition does not match the constraint being
    # enforced by the existing index") - verified on 2016/2019/2022/2025. The
    # paired DISABLE of the subset ran fine, so the net effect was losing a
    # covering index while the constraint never absorbed its include.
    #
    # Contrast with 1d below: a plain unique INDEX does accept DROP_EXISTING
    # with an added INCLUDE, so it remains a valid merge target. The dividing
    # line is is_unique_constraint, not is_unique.
    matches = find_rows(rows, table_name="test_ic_uc", index_name="uq_uc_abc",
                        script_type="MERGE SCRIPT")
    assert_test("1-UC", "1a: UC NOT used as merge target (Msg 1907)",
                len(matches) == 0, f"found {len(matches)} merge rows (expected 0)")

    # 1b: A subset carrying an include the constraint cannot absorb must survive.
    # Disabling it would drop col_e coverage with no working merge to replace it.
    # (ix_uc_ab, which has no includes, is still correctly disabled above: the
    # constraint's keys already cover it, so no script against the constraint is
    # needed.)
    matches = find_rows(rows, table_name="test_ic_uc", index_name="ix_uc_ab_inc",
                        script_type="DISABLE SCRIPT")
    assert_test("1-UC", "1b: NC subset of UC (with includes) NOT disabled",
                len(matches) == 0, f"found {len(matches)} (expected 0)")

    # 1c: NC with non-prefix UC keys → NOT subset
    matches = find_rows(rows, table_name="test_ic_uc", index_name="ix_uc_bc",
                        script_type="DISABLE SCRIPT", additional_info__like="Key Subset")
    assert_test("1-UC", "1c: NC non-prefix keys NOT flagged as subset",
                len(matches) == 0, f"found {len(matches)} (expected 0)")

    # 1d: Unique index as superset → NC subset DISABLE
    matches = find_rows(rows, table_name="test_ic_uc", index_name="ix_uc_ac",
                        script_type="DISABLE SCRIPT")
    assert_test("1-UC", "1d: NC subset of unique index flagged DISABLE",
                len(matches) == 1, f"found {len(matches)}")

    # 1d: Unique index merge → CREATE UNIQUE. ix_uc_ac carries col_e, which
    # uix_uc_acd lacks, so the merge really changes the index. A merge that
    # changes nothing gets no MERGE SCRIPT at all (#906).
    matches = find_rows(rows, table_name="test_ic_uc", index_name="uix_uc_acd",
                        script_type="MERGE SCRIPT")
    has_unique = any("CREATE UNIQUE" in m.get("script", "")
                     and "[col_e]" in m.get("script", "") for m in matches)
    assert_test("1-UC", "1d: Unique index merge has CREATE UNIQUE",
                has_unique, f"found {len(matches)} merge rows, unique={has_unique}")

    # ---- Group 2: Sort direction ----

    # 2a: Same DESC duplicates → one DISABLE
    matches = find_rows(rows, table_name="test_ic_basic",
                        index_name__in={"ix_sort_a_desc", "ix_sort_a_desc2"},
                        script_type="DISABLE SCRIPT")
    assert_test("2-Sort", "2a: DESC duplicate flagged DISABLE",
                len(matches) >= 1, f"found {len(matches)}")

    # 2c: Subset with different sort → NOT subset
    matches = find_rows(rows, table_name="test_ic_basic", index_name="ix_sort_ab_mixed",
                        script_type="DISABLE SCRIPT", additional_info__like="Key Subset")
    assert_test("2-Sort", "2c: Different sort NOT flagged as subset",
                len(matches) == 0, f"found {len(matches)} (expected 0)")

    # ---- Group 3: Filtered indexes ----

    # 3a: Same filter duplicate → DISABLE
    matches = find_rows(rows, table_name="test_ic_filtered",
                        index_name__in={"ix_filt_a_s1", "ix_filt_a_s1_dup"},
                        script_type="DISABLE SCRIPT")
    assert_test("3-Filter", "3a: Filtered duplicate flagged DISABLE",
                len(matches) >= 1, f"found {len(matches)}")

    # 3b: Different filter → NOT duplicate
    matches = find_rows(rows, table_name="test_ic_filtered", index_name="ix_filt_a_s2",
                        script_type="DISABLE SCRIPT", additional_info__like="Duplicate")
    assert_test("3-Filter", "3b: Different filter NOT flagged duplicate",
                len(matches) == 0, f"found {len(matches)} (expected 0)")

    # 3c: Subset with same filter → DISABLE
    matches = find_rows(rows, table_name="test_ic_filtered", index_name="ix_filt_a_s3",
                        script_type="DISABLE SCRIPT")
    assert_test("3-Filter", "3c: Filtered subset flagged DISABLE",
                len(matches) == 1, f"found {len(matches)}")

    # 3d: Subset with different filter → NOT subset
    matches = find_rows(rows, table_name="test_ic_filtered", index_name="ix_filt_a_s0",
                        script_type="DISABLE SCRIPT", additional_info__like="Key Subset")
    assert_test("3-Filter", "3d: Different filter NOT flagged as subset",
                len(matches) == 0, f"found {len(matches)} (expected 0)")

    # ---- Group 4: Include merges ----

    # 4a: Same keys, different includes → one gets MERGE SCRIPT
    matches = find_rows(rows, table_name="test_ic_basic",
                        index_name__in={"ix_inc_f_inc_b", "ix_inc_f_inc_c"},
                        script_type="MERGE SCRIPT")
    assert_test("4-Includes", "4a: Key dup with different includes gets MERGE",
                len(matches) >= 1, f"found {len(matches)}")

    # 4a: The other gets DISABLE
    matches = find_rows(rows, table_name="test_ic_basic",
                        index_name__in={"ix_inc_f_inc_b", "ix_inc_f_inc_c"},
                        script_type="DISABLE SCRIPT")
    assert_test("4-Includes", "4a: Key dup loser gets DISABLE",
                len(matches) >= 1, f"found {len(matches)}")

    # 4b: Key subset with includes → DISABLE
    matches = find_rows(rows, table_name="test_ic_basic", index_name="ix_inc_c_inc_b",
                        script_type="DISABLE SCRIPT")
    assert_test("4-Includes", "4b: Key subset (with includes) flagged DISABLE",
                len(matches) == 1, f"found {len(matches)}")

    # ---- Group 5: Indexed view ----

    # 5a: Duplicate NC on indexed view → DISABLE
    matches = find_rows(rows, table_name="test_ic_view",
                        index_name__in={"ix_view_a", "ix_view_a_dup"},
                        script_type="DISABLE SCRIPT")
    assert_test("5-View", "5a: Duplicate NC on view flagged DISABLE",
                len(matches) >= 1, f"found {len(matches)}")

    # ---- Group 6: Heap ----

    # 6a: Duplicate on heap → DISABLE
    matches = find_rows(rows, table_name="test_ic_heap",
                        index_name__in={"ix_heap_a", "ix_heap_a_dup"},
                        script_type="DISABLE SCRIPT")
    assert_test("6-Heap", "6a: Duplicate on heap flagged DISABLE",
                len(matches) >= 1, f"found {len(matches)}")

    # ---- Group 7: Cross-table isolation ----

    # 7a: Different tables should NOT interact
    matches = find_rows(rows, table_name="test_ic_multi", index_name="ix_multi_a",
                        script_type="DISABLE SCRIPT", additional_info__like="Duplicate")
    assert_test("7-Isolation", "7a: Cross-table NOT flagged as duplicate",
                len(matches) == 0, f"found {len(matches)} (expected 0)")

    # ---- Group 8: Exact Duplicate ----

    # 8a: Same keys AND same includes → one DISABLE
    matches = find_rows(rows, table_name="test_ic_exact",
                        index_name__in={"ix_exact_ab_1", "ix_exact_ab_2"},
                        script_type="DISABLE SCRIPT")
    assert_test("8-Exact-Dup", "8a: Exact duplicate flagged DISABLE",
                len(matches) >= 1, f"found {len(matches)}")

    # ---- Group 9: Reverse Duplicate ----

    # 9a: Different leading column order → NOT flagged (by design — different query patterns)
    matches = find_rows(rows, table_name="test_ic_reverse",
                        index_name__in={"ix_rev_ab", "ix_rev_ba"},
                        script_type="DISABLE SCRIPT")
    assert_test("9-Reverse", "9a: Different leading col NOT flagged DISABLE (by design)",
                len(matches) == 0, f"found {len(matches)} (expected 0)")

    # ---- Group 10: Equal Except For Filter ----

    # 10a: Same keys, one filtered one not → should NOT be duplicates
    matches = find_rows(rows, table_name="test_ic_filter_eq", index_name="ix_feq_a_filt",
                        script_type="DISABLE SCRIPT", additional_info__like="Duplicate")
    assert_test("10-FilterEq", "10a: Filtered vs unfiltered NOT flagged duplicate",
                len(matches) == 0, f"found {len(matches)} (expected 0)")

    # ---- Group 11: UC Replacement (Rule 7/7.5) ----

    # 11a: UC exact match with NC that has includes → UC gets DROP CONSTRAINT
    matches = find_rows(rows, table_name="test_ic_uc_replace", index_name="uq_ucr_ab",
                        script_type="DISABLE CONSTRAINT SCRIPT")
    assert_test("11-UC-Replace", "11a: UC with exact-match NC gets DROP CONSTRAINT",
                len(matches) == 1, f"found {len(matches)}")

    # 11b: NC with includes gets MAKE UNIQUE (MERGE SCRIPT with CREATE UNIQUE)
    matches = find_rows(rows, table_name="test_ic_uc_replace", index_name="ix_ucr_ab_inc",
                        script_type="MERGE SCRIPT")
    has_unique = any("CREATE UNIQUE" in m.get("script", "") for m in matches)
    assert_test("11-UC-Replace", "11b: NC replacement has CREATE UNIQUE",
                has_unique, f"found {len(matches)} merge rows, unique={has_unique}")

    # 11c: UC-vs-UC duplicates with no NC sibling (issue #782, Rule 7.5b)
    # Keeper (alphabetically first) must NOT be dropped
    matches = find_rows(rows, table_name="test_ic_uc_dup", index_name="uq_ucd_keeper",
                        script_type="DISABLE CONSTRAINT SCRIPT")
    assert_test("11-UC-Replace", "11c: Duplicate UC keeper NOT dropped (#782)",
                len(matches) == 0, f"found {len(matches)} (expected 0)")

    # 11d: Loser UC must get exactly one DROP CONSTRAINT pointing at the keeper
    matches = find_rows(rows, table_name="test_ic_uc_dup", index_name="uq_ucd_zloser",
                        script_type="DISABLE CONSTRAINT SCRIPT")
    target_ok = len(matches) == 1 and matches[0].get("target_index_name") == "uq_ucd_keeper"
    assert_test("11-UC-Replace", "11d: Duplicate UC loser dropped, target = keeper (#782)",
                target_ok, f"found {len(matches)} drops, target={matches[0].get('target_index_name') if matches else None}")

    # ---- Group 12: Rule interactions ----

    # 12a: Multi-level subset: ix_int_a ⊂ ix_int_ab ⊂ ix_int_abc
    # Narrowest (ix_int_a) should be DISABLE
    matches = find_rows(rows, table_name="test_ic_interact", index_name="ix_int_a",
                        script_type="DISABLE SCRIPT")
    assert_test("12-Interact", "12a: Narrowest subset (A) flagged DISABLE",
                len(matches) == 1, f"found {len(matches)}")

    # Middle (ix_int_ab) should also be DISABLE
    matches = find_rows(rows, table_name="test_ic_interact", index_name="ix_int_ab",
                        script_type="DISABLE SCRIPT")
    assert_test("12-Interact", "12a: Middle subset (AB) flagged DISABLE",
                len(matches) == 1, f"found {len(matches)}")

    # Widest (ix_int_abc) should survive (MERGE or COMPRESSION, not DISABLE)
    matches = find_rows(rows, table_name="test_ic_interact", index_name="ix_int_abc",
                        script_type="DISABLE SCRIPT")
    assert_test("12-Interact", "12a: Widest (ABC) NOT disabled",
                len(matches) == 0, f"found {len(matches)} (expected 0)")

    # 12b: UC + NC + subset on same table
    # 12b: UC + key-duplicate NC + key-subset NC on the same table.
    #
    # This was skipped for a long time with a comment saying these three indexes
    # "don't appear in output at all -- needs investigation". They were absent
    # because the FIXTURE was broken, not the procedure: col_c and col_d were
    # random values from 200 and 100 buckets across 10,000 rows, so
    # uq_int_cd UNIQUE (col_c, col_d) failed to create on every run (Msg 1505),
    # and the read loop then aborted hinting the missing index (Msg 308). The
    # runner could not see any of it because it checked stderr and go-sqlcmd
    # reports errors on stdout. Both are fixed; on clean data the procedure gets
    # this group right.

    # 12b: the constraint is replaced by its nonclustered twin
    matches = find_rows(rows, table_name="test_ic_interact", index_name="uq_int_cd",
                        script_type="DISABLE CONSTRAINT SCRIPT")
    assert_test("12-Interact", "12b: uq_int_cd constraint dropped for ix_int_cd",
                len(matches) == 1, f"found {len(matches)}")

    # 12b: that twin is made unique
    matches = find_rows(rows, table_name="test_ic_interact", index_name="ix_int_cd",
                        script_type="MERGE SCRIPT")
    has_unique = any("CREATE UNIQUE" in m.get("script", "") for m in matches)
    assert_test("12-Interact", "12b: ix_int_cd made unique to replace the constraint",
                has_unique, f"found {len(matches)} merge rows, unique={has_unique}")

    # 12b: the key subset is disabled into it
    matches = find_rows(rows, table_name="test_ic_interact", index_name="ix_int_c",
                        script_type="DISABLE SCRIPT")
    assert_test("12-Interact", "12b: ix_int_c (key subset) disabled",
                len(matches) == 1, f"found {len(matches)}")

    # 12b: THE load-bearing one. ix_int_c is being disabled, so whatever it
    # covered has to survive in the index replacing it. Rule 6 merges col_b in as
    # a Key Subset; Rule 7.5 then rewrites the row to MAKE UNIQUE and Rule 7.6
    # recomputes the includes. A 7.6 that gathers only Key Duplicate losers drops
    # col_b here while ix_int_c's DISABLE still runs -- coverage silently gone on
    # scripts that all execute cleanly, which the execute check cannot see.
    matches = find_rows(rows, table_name="test_ic_interact", index_name="ix_int_cd",
                        script_type="MERGE SCRIPT")
    script = matches[0].get("script", "") if matches else ""
    include = script[script.find("INCLUDE"):script.find(")", script.find("INCLUDE")) + 1] if "INCLUDE" in script else ""
    kept_subset_col = "col_b" in include
    kept_own_col = "col_e" in include
    assert_test("12-Interact", "12b: merge keeps BOTH its own include and the disabled subset's",
                kept_subset_col and kept_own_col,
                f"INCLUDE={include or '(none)'} col_b={kept_subset_col} col_e={kept_own_col}")

    # ---- Group 13: An index a foreign key is backed by (issue #902) ----

    # 13a: THE one that matters. ALTER INDEX ... DISABLE against the index named
    # by sys.foreign_keys.key_index_id disables the foreign key too, and SQL
    # Server only warns, so the script looks like it worked while the key stops
    # being enforced -- measured on 2022 CU27, is_disabled = 1, is_not_trusted =
    # 1, and an INSERT with no parent row then succeeds. ux_fkp_z_code backs
    # fk_ic_child_code and ux_fkp_a_code sorts earlier, so the name tiebreak used
    # to pick exactly the wrong one of the pair.
    #
    # Since #917 it is not the tiebreak that saves it: index_priority carries a
    # term for "a foreign key is backed by this index", so it wins the pair
    # outright and the alphabet never gets a vote. #913's guard still stands
    # behind that for the rules that do not read priority at all.
    matches = find_rows(rows, table_name="test_ic_fk_parent", index_name="ux_fkp_z_code",
                        script_type="DISABLE SCRIPT")
    assert_test("13-FK-Backed", "13a: FK-backed unique index NOT disabled (#902)",
                len(matches) == 0, f"found {len(matches)} (expected 0)")

    # 13b: and now the duplicate is cleaned up, which is the half #917 added. The
    # outcome used to depend on which name sorted first: with the backing index
    # sorting LAST, #913's guard stopped the DISABLE and both indexes stayed. With
    # the priority term the backing index wins either way, so there is a loser to
    # pick and the redundant index goes.
    matches = find_rows(rows, table_name="test_ic_fk_parent", index_name="ux_fkp_a_code",
                        script_type="DISABLE SCRIPT")
    target = matches[0].get("target_index_name", "") if matches else ""
    assert_test("13-FK-Backed", "13b: its duplicate IS disabled, naming the backing index (#917)",
                len(matches) == 1 and target == "ux_fkp_z_code",
                f"found {len(matches)}, target={target or '(none)'}")

    # 13c: and no KEPT - FOREIGN KEY row for this pair, because the guard had
    # nothing to do. That row means "a rule picked this index and the guard took
    # it back", so drawing it where the index won on its own merits would claim
    # the guard did something it never did -- the distinction #913's review asked
    # for, and the reason the row is driven by the rows the guard changed rather
    # than by is_foreign_key_backing.
    matches = find_rows(rows, table_name="test_ic_fk_parent", index_name="ux_fkp_z_code",
                        script_type="KEPT - FOREIGN KEY")
    assert_test("13-FK-Backed", "13c: no guard row where the backing index won on merit (#917)",
                len(matches) == 0, f"found {len(matches)} (expected 0)")

    # ---- Group 17: IGNORE_DUP_KEY (issue #916) ----

    # 17a: the skipper wins its own pair now. Two unique indexes on one key with
    # IGNORE_DUP_KEY on only one: measured on 2022 CU27, SQL Server skips a
    # duplicate row while EITHER structure skips it, and raises 2601 once the last
    # one is gone. The pair used to be settled by index_priority and then by name,
    # and neither saw the option, so ux_idkp_z_skip -- sorting last -- was the loser
    # and the generated script turned a skipped insert into a failing one.
    matches = find_rows(rows, table_name="test_ic_idk_pair", index_name="ux_idkp_z_skip",
                        script_type="DISABLE SCRIPT")
    assert_test("17-IgnoreDupKey", "17a: the IGNORE_DUP_KEY index is NOT disabled (#916)",
                len(matches) == 0, f"found {len(matches)} (expected 0)")

    matches = find_rows(rows, table_name="test_ic_idk_pair", index_name="ux_idkp_a_strict",
                        script_type="DISABLE SCRIPT")
    target = matches[0].get("target_index_name", "") if matches else ""
    assert_test("17-IgnoreDupKey", "17a: the strict duplicate is the loser instead (#916)",
                len(matches) == 1 and target == "ux_idkp_z_skip",
                f"found {len(matches)}, target={target or '(none)'}")

    # 17b: the interaction the two terms have to settle together. The strict index
    # backs the foreign key and the skipper backs nothing, so removing either one
    # changes something: the key gets disabled, or duplicate inserts start failing.
    # The one outcome that changes nothing is to keep the key's index and give it
    # IGNORE_DUP_KEY -- measured in both directions, the key stays enabled and
    # trusted, a duplicate parent key is still skipped, and an orphan child still
    # fails with 547, while keeping the skipper alone makes that insert fail 2601.
    matches = find_rows(rows, table_name="test_ic_idk_fk", index_name="ux_idkf_strict",
                        script_type="DISABLE SCRIPT")
    assert_test("17-IgnoreDupKey", "17b: the FK-backing index outranks the skipper (#916, #917)",
                len(matches) == 0, f"found {len(matches)} (expected 0)")

    matches = find_rows(rows, table_name="test_ic_idk_fk", index_name="ux_idkf_skip",
                        script_type="DISABLE SCRIPT")
    assert_test("17-IgnoreDupKey", "17b: so the skipper is the loser here (#916)",
                len(matches) == 1, f"found {len(matches)} (expected 1)")

    matches = find_rows(rows, table_name="test_ic_idk_fk", index_name="ux_idkf_strict",
                        script_type="IGNORE_DUP_KEY SCRIPT")
    script = matches[0].get("script", "") if matches else ""
    info = matches[0].get("additional_info", "") if matches else ""
    assert_test("17-IgnoreDupKey", "17b: the keeper is given IGNORE_DUP_KEY, naming the loser (#916)",
                len(matches) == 1 and "IGNORE_DUP_KEY = ON" in script and "ux_idkf_skip" in info,
                f"found {len(matches)}, script={script or '(none)'}")

    # 17b: and it has to run BEFORE the disable. While either structure skips, SQL
    # Server skips; run the other way round, an insert between the two statements
    # fails with 2601. sort_order 6 against the disables' 20 is what orders them,
    # and the result set is returned in that order, so position is the assertion.
    order = [r.get("script_type") for r in rows
             if r.get("table_name") == "test_ic_idk_fk"
             and r.get("script_type") in ("IGNORE_DUP_KEY SCRIPT", "DISABLE SCRIPT")]
    assert_test("17-IgnoreDupKey", "17b: the SET is ordered before the DISABLE (#916)",
                order == ["IGNORE_DUP_KEY SCRIPT", "DISABLE SCRIPT"],
                f"order={order}")

    # 17c: Rule 7 reads no priority at all -- it keeps the nonclustered index and
    # drops the constraint whichever of them skips. #914 carries IGNORE_DUP_KEY in
    # the replacement's WITH list, but only where the replacement is being rebuilt,
    # and it writes no script for one that is already unique: the rebuild would add
    # neither a column nor uniqueness. So this is the case with no rebuild to ride
    # along in, and it needs the ALTER of its own.
    matches = find_rows(rows, table_name="test_ic_idk_rule7", index_name="ux_idk7_strict",
                        script_type="IGNORE_DUP_KEY SCRIPT")
    info = matches[0].get("additional_info", "") if matches else ""
    assert_test("17-IgnoreDupKey", "17c: an already-unique Rule 7 replacement gets the ALTER (#916)",
                len(matches) == 1 and "uq_idk7_skip" in info,
                f"found {len(matches)} rows, names loser={'uq_idk7_skip' in info}")

    # 17d: no script may ever target a unique constraint. ALTER INDEX ... SET
    # (IGNORE_DUP_KEY = ON) is REFUSED against the index backing one -- measured on
    # 2022 CU27, error 1979, "Cannot use index option ignore_dup_key to alter index
    # '...' as it enforces a primary or unique constraint" -- so a script written
    # for one would fail when the reader ran it.
    #
    # Nothing reaches that today, and the term ordering is why: a constraint keeper
    # only comes out of Rule 7.5b, which pairs two constraints, and there the
    # skipping one outranks the strict one. The only term that could lift a strict
    # constraint past it is the foreign key one, and the rules exclude a column a
    # foreign key references from that pairing: this fixture is exactly that pair,
    # and it reaches no dedupe rule at all, just a compression row each. So the
    # assertion is the invariant rather than a repro -- the filter is one predicate,
    # and what it protects against is a script that errors.
    constraint_names = ("uq_idkc_a_key", "uq_idkc_z_skip", "uq_idk7_skip")
    matches = [r for r in find_rows(rows, script_type="IGNORE_DUP_KEY SCRIPT")
               if r.get("index_name") in constraint_names]
    assert_test("17-IgnoreDupKey", "17d: no IGNORE_DUP_KEY script targets a unique constraint (#916)",
                len(matches) == 0,
                f"found {len(matches)} for {[r.get('index_name') for r in matches]} (expected 0)")

    # 17d: and the pair on the referenced column is left entirely alone, which is
    # what makes the case above unreachable. Asserted so that a later change to the
    # rules' foreign key exclusion shows up here rather than as a failing script.
    matches = find_rows(rows, table_name="test_ic_idk_con", script_type="DISABLE SCRIPT")
    drops = find_rows(rows, table_name="test_ic_idk_con", script_type="DISABLE CONSTRAINT SCRIPT")
    assert_test("17-IgnoreDupKey", "17d: two constraints on a referenced column reach no rule (#916)",
                len(matches) == 0 and len(drops) == 0,
                f"found {len(matches)} disables and {len(drops)} constraint drops (expected 0 and 0)")

    # ---- Group 14: A unique constraint with nothing to replace it (issue #903) ----

    # 14a: THE one that matters. Rule 7 looks for a unique constraint with exactly
    # the same keys, and nothing in that lookup excluded the index being tested,
    # so every unique constraint matched ITSELF. Each one came back as a KEPT row
    # labelled 'Unique Constraint Replacement' that says "This index is being
    # kept", whether or not another index shared its keys: about 105 of them per
    # database on the databases the report was written from, none a finding.
    # uq_ucs_code is the only index on its key. The table is compressed already
    # because an index that still needs compression gets a COMPRESSION SCRIPT row
    # and no KEPT row, which would hide the label and let this pass for nothing.
    labelled = find_rows(rows, table_name="test_ic_uc_solo", index_name="uq_ucs_code",
                         consolidation_rule="Unique Constraint Replacement")
    assert_test("14-UC-Self", "14a: lone unique constraint NOT labelled a replacement (#903)",
                len(labelled) == 0,
                f"found {len(labelled)} rows labelled Unique Constraint Replacement (expected 0)")

    # 14b: the constraint is still reported. Without this, 14a would also pass if
    # the fixture had failed to build or the constraint had dropped out of the
    # results altogether.
    reported = find_rows(rows, table_name="test_ic_uc_solo", index_name="uq_ucs_code")
    assert_test("14-UC-Self", "14b: the lone unique constraint is still reported (#903)",
                len(reported) >= 1, f"found {len(reported)} rows for uq_ucs_code")

    # 14c: the KEPT label that IS right still arrives. Two constraints with the
    # same keys match EACH OTHER, which is what Rule 7.5b needs both of them to
    # carry before it can drop the loser, so the label on the keeper cannot have
    # depended on a constraint matching itself. Compressed for the reason in 14a.
    keeper = find_rows(rows, table_name="test_ic_uc_pair", index_name="uq_ucp_keeper",
                       consolidation_rule="Unique Constraint Replacement")
    assert_test("14-UC-Self", "14c: duplicate unique constraint keeper is still KEPT, labelled (#903)",
                len(keeper) == 1, f"found {len(keeper)} (expected 1)")

    # 14d: and its twin is still dropped, pointing at the keeper
    matches = find_rows(rows, table_name="test_ic_uc_pair", index_name="uq_ucp_zloser",
                        script_type="DISABLE CONSTRAINT SCRIPT")
    target_ok = len(matches) == 1 and matches[0].get("target_index_name") == "uq_ucp_keeper"
    assert_test("14-UC-Self", "14d: duplicate unique constraint loser still dropped (#903)",
                target_ok, f"found {len(matches)} drops, target={matches[0].get('target_index_name') if matches else None}")

    # ---- Group 15: Filtered-index finder, column names that overlap (issue #904) ----

    finder = "FILTERED INDEXES NEEDING INCLUDED COLUMNS"

    # 15a: THE one that matters. The filter on ix_fs_site names site_id, which is
    # the key, so nothing is missing. The finder tested each column with a LIKE
    # of the bare name between two wildcards, and id is a substring of [site_id],
    # so it reported [id] as a column the index needed and then wrote it into the
    # CREATE ... DROP_EXISTING script. Not a column the filter references at all.
    matches = find_rows(findings, finding_type=finder, table_name="test_ic_filt_sub",
                        index_name="ix_fs_site")
    detail = ", ".join(m.get("missing_included_columns", "") for m in matches)
    assert_test("15-Filter-Cols", "15a: filter naming only a key column reports nothing missing (#904)",
                len(matches) == 0, f"found {len(matches)} findings, missing_included_columns={detail or '(none)'} (expected 0)")

    # 15b: positive control. ix_fs_qty filters on qty, which the index does not
    # carry, so this one IS a finding and must survive the fix.
    matches = find_rows(findings, finding_type=finder, table_name="test_ic_filt_sub",
                        index_name="ix_fs_qty")
    missing = matches[0].get("missing_included_columns") if matches else None
    assert_test("15-Filter-Cols", "15b: filter column really missing from the index is still found (#904)",
                len(matches) == 1 and missing == "[qty]",
                f"found {len(matches)} findings, missing_included_columns={missing}")

    # 15c: both at once. ix_fs_site_qty filters on site_id (the key) AND qty (not
    # in the index): only qty may be reported, and only qty may reach the script.
    matches = find_rows(findings, finding_type=finder, table_name="test_ic_filt_sub",
                        index_name="ix_fs_site_qty")
    missing = matches[0].get("missing_included_columns") if matches else None
    script = matches[0].get("create_index_script", "") if matches else ""
    assert_test("15-Filter-Cols", "15c: only the genuinely missing column is reported and scripted (#904)",
                len(matches) == 1 and missing == "[qty]" and "INCLUDE ([qty])" in script,
                f"found {len(matches)} findings, missing_included_columns={missing}, "
                f"INCLUDE ([qty]) in script={'INCLUDE ([qty])' in script}")

    # 15d: the findings group 3's filtered indexes always produced are unchanged.
    # status_code is genuinely absent from each of them and its name overlaps
    # nothing, so matching on the bracketed name has to keep finding it.
    matches = find_rows(findings, finding_type=finder, table_name="test_ic_filtered",
                        index_name="ix_filt_a_s1")
    missing = matches[0].get("missing_included_columns") if matches else None
    assert_test("15-Filter-Cols", "15d: group 3's filtered index still reports [status_code] (#904)",
                len(matches) == 1 and missing == "[status_code]",
                f"found {len(matches)} findings, missing_included_columns={missing}")

    # 15e: a filtered key duplicate pair. The finder ran before the rules, so it
    # saw fx_fm_a without the status column fx_fm_b's merge gives it, reported
    # [flag], [status] missing, and scripted INCLUDE (..., [status], [flag],
    # [status]) -- Msg 1909 when run. It reads the index the scripts leave now.
    matches = find_rows(findings, finding_type=finder, table_name="test_ic_filt_merge",
                        index_name="fx_fm_a")
    missing = matches[0].get("missing_included_columns") if matches else None
    script = matches[0].get("create_index_script", "") if matches else ""
    include = script.split(" INCLUDE (", 1)[1].split(") WHERE ", 1)[0] if " INCLUDE (" in script else ""
    assert_test("15-Filter-Cols", "15e: a merged winner reports only what the merge does not add",
                len(matches) == 1 and missing == "[flag]" and include == "[status], [wide_col], [flag]",
                f"found {len(matches)} findings, missing_included_columns={missing}, INCLUDE ({include})")

    # 15f: and the index the same run disables gets no finding at all. Its
    # DROP_EXISTING script rebuilt it, and a rebuild re-enables a disabled index.
    disabled = find_rows(rows, table_name="test_ic_filt_merge", index_name="fx_fm_b",
                         script_type="DISABLE SCRIPT")
    matches = find_rows(findings, finding_type=finder, table_name="test_ic_filt_merge",
                        index_name="fx_fm_b")
    assert_test("15-Filter-Cols", "15f: an index the run disables gets no filtered-index finding",
                len(disabled) == 1 and len(matches) == 0,
                f"DISABLE rows {len(disabled)} (expected 1), findings {len(matches)} (expected 0)")

    # ---- Group 16: Same Keys Different Order, Rule 8 (issue #908) ----

    label = "Same Keys Different Order"

    # 16a: THE one that matters. Rule 8 only checked that every key of the FIRST
    # index is a key of the second, and each pair is visited once with the lower
    # index name first. ix_ksn_a_abc (a,b,c) sorts ahead of ix_ksn_b_acbd
    # (a,c,b,d), so it passed that test and the pair was labelled "same keys"
    # although the second index has a key column (d) the first does not.
    matches = find_rows(rows, table_name="test_ic_ks_narrow_first", consolidation_rule=label)
    assert_test("16-Same-Keys", "16a: narrower index sorting first NOT labelled same keys (#908)",
                len(matches) == 0, f"found {len(matches)} rows (expected 0)")

    # 16b: the same two indexes with the names swapped, so the wide one sorts
    # first. It already came back unlabelled, because its extra column failed the
    # one-way test, so this passes on the old code: it is the other half of "the
    # answer no longer depends on which index name sorts first".
    matches = find_rows(rows, table_name="test_ic_ks_wide_first", consolidation_rule=label)
    assert_test("16-Same-Keys", "16b: wider index sorting first NOT labelled same keys (#908)",
                len(matches) == 0, f"found {len(matches)} rows (expected 0)")

    # 16c: positive control, one name order. The same key SET, a different order
    # after the first column: still flagged, one row, naming its partner.
    matches = find_rows(rows, table_name="test_ic_ks_same_1", script_type="NEEDS REVIEW",
                        consolidation_rule=label)
    ok = (len(matches) == 1 and matches[0].get("index_name") == "ix_kss1_a_abc"
          and matches[0].get("target_index_name") == "ix_kss1_b_acb")
    assert_test("16-Same-Keys", "16c: same key set, different order is still flagged (#908)",
                ok, f"found {len(matches)} rows, index={matches[0].get('index_name') if matches else None}, "
                    f"target={matches[0].get('target_index_name') if matches else None}")

    # 16d: positive control, the other name order. The result must not depend on
    # which index of the pair has the name that sorts first.
    matches = find_rows(rows, table_name="test_ic_ks_same_2", script_type="NEEDS REVIEW",
                        consolidation_rule=label)
    ok = (len(matches) == 1 and matches[0].get("index_name") == "ix_kss2_a_acb"
          and matches[0].get("target_index_name") == "ix_kss2_b_abc")
    assert_test("16-Same-Keys", "16d: same key set, different order is still flagged, names swapped (#908)",
                ok, f"found {len(matches)} rows, index={matches[0].get('index_name') if matches else None}, "
                    f"target={matches[0].get('target_index_name') if matches else None}")

    # ---- Group 18: system-versioned temporal tables ----

    # 18a: the current table of a system-versioned pair is analyzed. The filter
    # used to drop every temporal table, so its duplicate index was never seen.
    matches = find_rows(rows, table_name="test_ic_temporal",
                        index_name__in={"ix_tmp_ab_1", "ix_tmp_ab_2"},
                        script_type="DISABLE SCRIPT")
    assert_test("18-Temporal", "18a: current table of a system-versioned pair is analyzed",
                len(matches) == 1, f"found {len(matches)} (expected 1)")

    # 18b: the history table stays excluded, even with an identical index pair on it.
    matches = find_rows(rows, table_name="test_ic_temporal_hist")
    assert_test("18-Temporal", "18b: history table is NOT analyzed",
                len(matches) == 0, f"found {len(matches)} (expected 0)")

    # ---- Group 20: partitioned indexes in the output rows ----
    # test_ic_part has three partitions of 10 / 490 / 7,500 rows, so a row built
    # from one partition shows 10, 490 or 7,500 instead of 8,000.

    # 20a: the DISABLE row of a partitioned index carries the whole index's row count.
    matches = find_rows(rows, table_name="test_ic_part", index_name="ix_pt_2",
                        script_type="DISABLE SCRIPT")
    assert_test("20-Partitioned", "20a: DISABLE row shows the whole index's rows, not one partition's",
                len(matches) == 1 and matches[0].get("index_rows") == "8,000",
                f"found {len(matches)} rows, index_rows={matches[0].get('index_rows') if matches else None}")

    # 20b: the KEPT row does too.
    matches = find_rows(rows, table_name="test_ic_part", index_name="ix_pt_1",
                        script_type="KEPT")
    assert_test("20-Partitioned", "20b: KEPT row shows the whole index's rows, not one partition's",
                len(matches) == 1 and matches[0].get("index_rows") == "8,000",
                f"found {len(matches)} rows, index_rows={matches[0].get('index_rows') if matches else None}")

    # 20c: the MERGE SCRIPT row carries the index's real rows, reads and writes, not zeros.
    matches = find_rows(rows, table_name="test_ic_part", index_name="ix_pt_m1",
                        script_type="MERGE SCRIPT")
    ok = (len(matches) == 1
          and matches[0].get("index_rows") == "8,000"
          and matches[0].get("index_size_gb") != "0.0000"
          and matches[0].get("index_reads") not in ("0", None)
          and matches[0].get("index_writes") not in ("0", None))
    assert_test("20-Partitioned", "20c: MERGE SCRIPT row shows size, rows, reads and writes, not zeros",
                ok, f"found {len(matches)} rows, "
                    f"{({k: matches[0].get(k) for k in ('index_size_gb', 'index_rows', 'index_reads', 'index_writes')}) if matches else None}")

    # 20d: original_index_definition records the index's own options: page
    # compression, a fill factor that is not 0 or 100, and PAD_INDEX = ON.
    matches = find_rows(rows, table_name="test_ic_part", index_name="ix_pt_1",
                        script_type="KEPT")
    definition = matches[0].get("original_index_definition", "") if matches else ""
    assert_test("20-Partitioned", "20d: original_index_definition has DATA_COMPRESSION, FILLFACTOR and PAD_INDEX",
                "DATA_COMPRESSION = PAGE" in definition
                and "FILLFACTOR = 80" in definition
                and "PAD_INDEX = ON" in definition,
                definition[:200])

    # 20e: an index whose partitions differ in compression gets one clause per setting.
    matches = find_rows(rows, table_name="test_ic_part", index_name="ix_pt_2",
                        script_type="DISABLE SCRIPT")
    definition = matches[0].get("original_index_definition", "") if matches else ""
    assert_test("20-Partitioned", "20e: mixed per-partition compression is recorded per partition",
                "DATA_COMPRESSION = ROW ON PARTITIONS (1)" in definition
                and "DATA_COMPRESSION = PAGE ON PARTITIONS (2, 3)" in definition,
                definition[:240])

    return results


# ---------------------------------------------------------------------------
# Group 25: database lists, @min_reads / @min_writes, caller settings, messages.
# ---------------------------------------------------------------------------
G25_DB = "ic_inputs_test"
G25_DB2 = "ic_inputs_two"
G25_PROC = "master.dbo.sp_IndexCleanup"
G25_MARK = "Foreign keys may be hidden from this login"

G25_TABLES = """
CREATE TABLE dbo.%(t)s
(
    id integer NOT NULL CONSTRAINT pk_%(t)s PRIMARY KEY,
    a integer NOT NULL,
    b integer NOT NULL,
    c integer NOT NULL,
    d integer NOT NULL CONSTRAINT uq_%(t)s UNIQUE
);
INSERT INTO dbo.%(t)s (id, a, b, c, d)
SELECT TOP (2000) x.n, x.n %% 10, x.n %% 7, x.n %% 5, x.n
FROM (SELECT n = ROW_NUMBER() OVER (ORDER BY 1/0) FROM sys.all_columns AS c1 CROSS JOIN sys.all_columns AS c2) AS x;
CREATE INDEX ix_%(t)s_exact1 ON dbo.%(t)s (a, b);
CREATE INDEX ix_%(t)s_exact2 ON dbo.%(t)s (a, b);
CREATE INDEX ix_%(t)s_sub ON dbo.%(t)s (c) INCLUDE (b);
CREATE INDEX ix_%(t)s_super ON dbo.%(t)s (c, a);
CREATE INDEX ix_%(t)s_d ON dbo.%(t)s (d);
CREATE INDEX ix_%(t)s_lonely ON dbo.%(t)s (b);
"""


def g25_sql(server, password, sql, database="master", login=None):
    """Run a batch and return everything sqlcmd printed, errors included."""
    fd, path = tempfile.mkstemp(suffix=".sql")
    with os.fdopen(fd, "w", encoding="utf-8") as handle:
        handle.write(sql)
    user, secret = login or ("sa", password)
    try:
        result = subprocess.run(
            [*_sqlcmd_prefix(), "-S", server, "-U", user, "-P", secret, "-I",
             "-d", database, "-i", path, "-W", "-s", "\t"],
            capture_output=True, text=True, timeout=120, stdin=subprocess.DEVNULL)
    finally:
        os.remove(path)
    return result.stdout + result.stderr


def g25_scripts(out):
    """(script_type, table_name, index_name) of each script row, sorted."""
    return sorted(
        (r["script_type"], r["table_name"], r["index_name"])
        for r in parse_output(out)
        if r["table_name"].startswith("ic_"))


def g25_result_sets(out):
    return sum(1 for line in out.split("\n") if line.startswith("---"))


def run_group25(server, password):
    results = []

    def check(name, condition, detail=""):
        results.append({
            "group": "25-Inputs", "name": name,
            "passed": bool(condition), "detail": detail,
        })

    def sql(text, database="master", login=None):
        return g25_sql(server, password, text, database, login)

    def proc(args, database="master", login=None, before="",
             name="master.dbo.sp_IndexCleanup"):
        return sql("%s\nEXECUTE %s %s;" % (before, name, args), database, login)

    def drop_databases():
        # One call each: go-sqlcmd did not exit after a single batch that did all of it.
        for name in (G25_DB, G25_DB2):
            sql("IF DB_ID(N'%(d)s') IS NOT NULL BEGIN ALTER DATABASE %(d)s SET SINGLE_USER"
                " WITH ROLLBACK IMMEDIATE; DROP DATABASE %(d)s; END;" % {"d": name})

    logins = {}

    try:
        drop_databases()
        setup = sql("CREATE DATABASE %s;\nCREATE DATABASE %s;\n" % (G25_DB, G25_DB2))
        setup += sql(
            G25_TABLES % {"t": "ic_cold"} + G25_TABLES % {"t": "ic_hot"} + """
CREATE TABLE dbo.ic_parent (id integer NOT NULL CONSTRAINT pk_ic_parent PRIMARY KEY);
CREATE TABLE dbo.ic_child (id integer NOT NULL, p integer NOT NULL REFERENCES dbo.ic_parent (id));
GO
DECLARE @i integer = 0, @x integer;
WHILE @i < 3
BEGIN
    SELECT @x = COUNT_BIG(*) FROM dbo.ic_hot WITH (INDEX = ix_ic_hot_exact1) WHERE a = 1;
    SELECT @x = COUNT_BIG(*) FROM dbo.ic_hot WITH (INDEX = ix_ic_hot_exact2) WHERE a = 1;
    SELECT @x = COUNT_BIG(*) FROM dbo.ic_hot WITH (INDEX = ix_ic_hot_sub) WHERE c = 1;
    SELECT @x = COUNT_BIG(*) FROM dbo.ic_hot WITH (INDEX = ix_ic_hot_super) WHERE c = 1;
    SELECT @x = COUNT_BIG(*) FROM dbo.ic_hot WITH (INDEX = ix_ic_hot_d) WHERE d = 1;
    SELECT @x = COUNT_BIG(*) FROM dbo.ic_hot WITH (INDEX = uq_ic_hot) WHERE d = 1;
    SET @i += 1;
END;
/* ic_cold is written and never read */
INSERT INTO dbo.ic_cold (id, a, b, c, d) VALUES (100001, 1, 1, 1, 100001);
""", G25_DB)
        setup += sql("CREATE TABLE dbo.ic_only (id integer NOT NULL PRIMARY KEY, a integer NOT NULL);"
                     " CREATE INDEX ix_only_1 ON dbo.ic_only (a); CREATE INDEX ix_only_2 ON dbo.ic_only (a);",
                     G25_DB2)
        errors = find_sql_errors(setup)
        if errors:
            check("25 setup", False, "; ".join(errors[:3]))
            return results

        one = "@database_name = N'%s'" % G25_DB
        both = "@get_all_databases = 1, @include_databases = N'%s,%s'" % (G25_DB, G25_DB2)

        def databases(out):
            return sorted({r["database_name"] for r in parse_output(out)
                           if r["database_name"] in (G25_DB, G25_DB2)})

        out = proc("@get_all_databases = 1, @scripts_only = 1, @table_name = N'ic_hot',"
                   " @exclude_databases = N'[%s]'" % G25_DB)
        check("25a: a bracketed name in @exclude_databases excludes it",
              databases(out) == [] and not find_sql_errors(out), str(databases(out)))

        out = proc("@get_all_databases = 1, @scripts_only = 1, @include_databases = "
                   "N'[%s],\r\n\t%s\r\n'" % (G25_DB, G25_DB2))
        check("25b: brackets, line breaks and tabs in @include_databases",
              databases(out) == [G25_DB, G25_DB2], str(databases(out)))

        out = proc(both + ", @exclude_databases = N'[ic_no]]such]', @scripts_only = 1")
        check("25c: an @exclude_databases name that matches nothing is named",
              "match no database on this server: ic_no]such" in out
              and not find_sql_errors(out))

        full = g25_scripts(proc(one + ", @dedupe_only = 1, @scripts_only = 1"))
        floor = g25_scripts(proc(one + ", @dedupe_only = 1, @scripts_only = 1, @min_reads = 1"))
        dedupe = lambda rows: [r for r in rows if "COMPRESS" not in r[0]]
        check("25d: @min_reads dedupes the indexes that meet it and no others",
              dedupe(floor) == [r for r in dedupe(full) if r[1] == "ic_hot"]
              and {"MERGE SCRIPT", "DISABLE SCRIPT", "DISABLE CONSTRAINT SCRIPT"}
              <= {r[0] for r in dedupe(floor)},
              "%d of %d dedupe rows: %s" % (len(dedupe(floor)), len(dedupe(full)),
                                          sorted({r[0] for r in dedupe(floor)})))
        check("25e: @min_reads keeps compression on a table that is never read",
              any(r[1] == "ic_cold" and "COMPRESS" in r[0] for r in floor))

        # Unused Index needs more than 7 days of usage, which a new database
        # does not have. Run a copy of the procedure with that limit removed.
        aged = sql("""
DECLARE @d nvarchar(max) =
    (SELECT m.definition FROM master.sys.sql_modules AS m
     WHERE m.object_id = OBJECT_ID(N'master.dbo.sp_IndexCleanup'));
SET @d = REPLACE(@d, PARSENAME(N'master.dbo.sp_IndexCleanup', 1), N'ic_aged25');
SET @d = REPLACE(@d, N'<= 7 AND @dedupe_only = 0', N'< 0 AND @dedupe_only = 0');
SET @d = REPLACE(@d, N'db.usage_window_days <= 7', N'db.usage_window_days < 0');
EXECUTE sys.sp_executesql @d;
""", G25_DB)
        out = proc(one + ", @scripts_only = 1, @min_reads = 1",
                   name="%s.dbo.ic_aged25" % G25_DB)
        check("25f: @min_reads keeps unused indexes on a table that is never read",
              any(r[1:] == ("ic_cold", "ix_ic_cold_lonely") and "DISABLE" in r[0]
                  for r in g25_scripts(out)),
              "; ".join(find_sql_errors(aged + out)[:2]))

        out = proc(one + ", @dedupe_only = 1, @scripts_only = 1",
                   before="SET ROWCOUNT 3;")
        check("25g: a caller's SET ROWCOUNT does not change the scripts",
              g25_scripts(out) == full and len(full) > 3,
              "%d vs %d rows" % (len(g25_scripts(out)), len(full)))

        out = sql("SET ROWCOUNT 3;\nEXECUTE master.dbo.sp_IndexCleanup %s, @scripts_only = 1;\n"
                  "PRINT 'AFTER';\nSELECT o.name FROM sys.all_objects AS o;" % one)
        after = out.split("AFTER")[-1]
        check("25h: the caller's SET ROWCOUNT is still in force afterwards",
              "(3 rows affected)" in after)

        missing = ", @schema_name = N'dbo', @table_name = N'ic_nope'"
        out = proc(one + missing + ", @scripts_only = 1")
        check("25i: @scripts_only = 1 returns one result set for a missing table",
              g25_result_sets(out) == 1 and "seem to exist" in out,
              "%d result sets" % g25_result_sets(out))
        out = proc(one + missing)
        check("25j: a missing table without @scripts_only returns no result set",
              g25_result_sets(out) == 0 and "seem to exist" in out)
        out = proc(both + ", @schema_name = N'dbo', @table_name = N'ic_only', @scripts_only = 1")
        check("25k: a table missing in one database does not end the others",
              databases(out) == [G25_DB2], str(databases(out)))

        sql("ALTER DATABASE %s SET READ_ONLY WITH ROLLBACK IMMEDIATE;" % G25_DB2)
        out = proc("@database_name = N'%s'" % G25_DB2)
        check("25l: a read-only database says that it is read-only",
              "Database is read-only" in out, out.strip()[:200])
        sql("ALTER DATABASE %s SET READ_WRITE WITH ROLLBACK IMMEDIATE;" % G25_DB2)
        sql("ALTER DATABASE %s SET OFFLINE WITH ROLLBACK IMMEDIATE;" % G25_DB2)
        out = proc("@database_name = N'%s'" % G25_DB2)
        check("25m: an offline database says that it is not online",
              "Database not online" in out, out.strip()[:200])
        sql("ALTER DATABASE %s SET ONLINE;" % G25_DB2)

        out = sql("BEGIN TRANSACTION;\nBEGIN TRY\n"
                  "    EXECUTE master.dbo.sp_IndexCleanup @database_name = N'ic_no_such';\n"
                  "END TRY\nBEGIN CATCH\n    PRINT CONCAT('TRANCOUNT=', @@TRANCOUNT);\n"
                  "END CATCH;\nIF @@TRANCOUNT > 0 ROLLBACK;")
        check("25n: an error in the procedure keeps the caller's transaction",
              "TRANCOUNT=1" in out)

        out = sql("CREATE TABLE #x (a integer);\nINSERT INTO #x\n"
                  "EXECUTE master.dbo.sp_IndexCleanup %s, @scripts_only = 1;" % one)
        check("25o: INSERT ... EXECUTE shows Msg 8164",
              "Msg 8164" in out and "Msg 3915" not in out)

        # Logins: random passwords, never printed, dropped in finally.
        for role in ("owner", "reader", "denied", "partial"):
            name = "ic_g25_%s_%s" % (role, secrets.token_hex(4))
            secret = "T3st!" + secrets.token_hex(12) + "aA"
            out = sql("CREATE LOGIN [%s] WITH PASSWORD = N'%s';\n"
                      "GRANT VIEW SERVER STATE TO [%s];" % (name, secret, name))
            if find_sql_errors(out):
                print("SKIPPED 25p to 25t: this server does not let the suite create a login")
                return results
            logins[role] = (name, secret)

        grants = {
            "owner": "ALTER ROLE db_owner ADD MEMBER [%s];",
            "reader": "ALTER ROLE db_datareader ADD MEMBER [%s];",
            "denied": "ALTER ROLE db_datareader ADD MEMBER [%s];"
                      " DENY SELECT ON dbo.ic_child TO [%s];",
            "partial": "GRANT SELECT ON dbo.ic_parent TO [%s];",
        }
        for role, grant in grants.items():
            name = logins[role][0]
            sql("CREATE USER [%s] FOR LOGIN [%s];\n%s" % (name, name, grant.replace("%s", name)),
                G25_DB)
            proc_db, proc_name = G25_PROC.split(".", 1)
            sql("CREATE USER [%s] FOR LOGIN [%s];\nGRANT EXECUTE ON %s TO [%s];"
                % (name, name, proc_name, name), proc_db)

        seen = {
            role: proc(one, login=logins[role]) for role in grants
        }

        def ran(out):
            # A refused login prints a Msg below the level find_sql_errors looks for.
            return "script_type" in out and "Msg " not in out
        check("25p: db_owner is not told that the UDF check has no permission",
              ran(seen["owner"]) and "Skipping UDF detection" not in seen["owner"],
              seen["owner"].strip()[:150].replace("\n", " | "))
        for label, role, expected in (
                ("25q: SELECT on some tables warns", "partial", True),
                ("25r: db_datareader with a DENY warns", "denied", True),
                ("25s: db_datareader and db_owner do not warn", "reader", False)):
            out = seen[role]
            if expected:
                passed = G25_MARK in out and "foreign keys may be hidden" in out
            else:
                passed = (G25_MARK not in out + seen["owner"]
                          and "foreign keys may be hidden" not in out + seen["owner"])
            check(label, passed and ran(out),
                  "; ".join(find_sql_errors(out)[:2]) or out.strip()[:150].replace("\n", " | "))
        out = proc(one)
        check("25t: sysadmin does not warn",
              ran(out) and G25_MARK not in out and "foreign keys may be hidden" not in out)
    finally:
        drop_databases()
        for name, _ in logins.values():
            sql("IF USER_ID(N'%s') IS NOT NULL DROP USER [%s];" % (name, name),
                G25_PROC.split(".", 1)[0])
            sql("DROP LOGIN [%s];" % name)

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

    print(f"Running adversarial tests against {server}...")
    print()

    stdout, stderr = run_sqlcmd(server, password)

    # go-sqlcmd writes SQL errors to STDOUT, not stderr. Checking stderr alone
    # made this detection decorative: adversarial_test.sql was failing partway
    # through on every run (Msg 1505 on test_ic_interact) and the suite stayed
    # green, so group 12 was never really tested. Check both streams, and match
    # any severity 16+ rather than the literal string "Level 16".
    errors = find_sql_errors(stdout) + find_sql_errors(stderr)

    if errors:
        print("ERROR: SQL errors detected while running the fixture:")
        for e in errors:
            print("  " + e)
        print()
        print("The fixture did not build correctly, so the assertions below")
        print("would be testing something other than what they claim.")
        sys.exit(1)

    # The @scripts_only = 1 call is bracketed by markers at the end of the run.
    # Split it off so the main call's rows and findings are parsed on their own.
    scripts_only_out = ""
    full_stdout = stdout
    begin = stdout.find("SCRIPTS_ONLY_BEGIN")
    end = stdout.find("SCRIPTS_ONLY_END")
    if begin != -1 and end > begin:
        scripts_only_out = stdout[begin:end]
        stdout = stdout[:begin]

    rows = parse_output(stdout)
    findings = parse_findings(stdout)
    print(f"Captured {len(rows)} output rows and {len(findings)} findings from sp_IndexCleanup")
    print()

    if len(rows) == 0:
        print("ERROR: No output rows captured. Check SQL setup.")
        print("stderr:", stderr[:500] if stderr else "(empty)")
        sys.exit(1)

    results = run_tests(rows, findings)

    # Group 19: the hash columns of the procedure's own temp tables are varbinary(32).
    # A column built from HASHBYTES with no CONVERT is varbinary(8000), and creating an
    # index on it prints "The index 'index_hash' has maximum length of 8000 bytes".
    warned = "The index 'index_hash' has maximum length" in full_stdout + stderr
    results.append({
        "group": "19-Hash-Width",
        "name": "19a: no index_hash maximum key length warning on a run",
        "passed": not warned,
        "detail": "warning printed" if warned else "no warning",
    })

    # Group 21: @scripts_only = 1 returns exactly one result set (the script
    # result set), with no summary report and no findings result sets, and it
    # carries the same script rows as the full call.
    scripts_only_sets = sum(
        1 for line in scripts_only_out.split("\n") if line.startswith("---")
    )
    scripts_only_rows = parse_output(scripts_only_out)
    full_script_rows = rows
    results.append({
        "group": "21-Scripts-Only",
        "name": "21a: @scripts_only = 1 returns exactly one result set",
        "passed": scripts_only_sets == 1,
        "detail": f"{scripts_only_sets} result sets",
    })
    results.append({
        "group": "21-Scripts-Only",
        "name": "21b: @scripts_only = 1 returns the same script rows as the full run",
        "passed": len(full_script_rows) > 0 and len(scripts_only_rows) == len(full_script_rows),
        "detail": f"{len(scripts_only_rows)} vs {len(full_script_rows)} script rows",
    })

    results.extend(run_group25(server, password))

    # Report
    passed = sum(1 for r in results if r["passed"])
    failed = sum(1 for r in results if not r["passed"])

    for r in results:
        status = "PASS" if r["passed"] else "FAIL"
        print(f"  [{status}] {r['group']}: {r['name']}  ({r['detail']})")

    print()
    print(f"Results: {passed} passed, {failed} failed, {len(results)} total")

    if failed > 0:
        print()
        print("FAILED TESTS:")
        for r in results:
            if not r["passed"]:
                print(f"  {r['group']}: {r['name']}  ({r['detail']})")
        sys.exit(1)
    else:
        print("All tests passed!")


if __name__ == "__main__":
    main()
