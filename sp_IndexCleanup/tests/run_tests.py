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
    Matching the severity numerically catches Level 16 and higher rather than
    only the literal "Level 16".
    """
    if not text:
        return []

    return re.findall(r"Msg \d+, Level (?:1[6-9]|2\d)[^\n]*", text)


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
G25_RESTORE_MARK = "Restore history could not be read:"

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

        # Unused Index needs a server, table and statistics older than 7 days
        aged = run_text(server, password, aged_copy("ic_aged25").replace(
            "LIKE N''oldstats[_]%''", "LIKE N''%''"), G25_DB)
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

        out = sql("SET IMPLICIT_TRANSACTIONS ON;\n"
                  "EXECUTE master.dbo.sp_IndexCleanup %s, @scripts_only = 1;\n"
                  "PRINT CONCAT('IC_TRAN:', @@TRANCOUNT, ':', @@OPTIONS & 2);\n"
                  "IF @@TRANCOUNT > 0 ROLLBACK;" % one)
        check("25h2: IMPLICIT_TRANSACTIONS ON leaves no transaction open, and it comes back",
              "IC_TRAN:0:2" in out)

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

        # A filter column that is a clustering key is in every nonclustered index.
        out = sql("""
CREATE TABLE dbo.ic_ck (id integer NOT NULL, id2 integer NOT NULL, a integer NOT NULL, b integer NOT NULL, c integer NOT NULL,
    CONSTRAINT pk_ic_ck PRIMARY KEY CLUSTERED (id, id2));
CREATE INDEX ix_ck_carried ON dbo.ic_ck (a) WHERE id2 > 100;
CREATE INDEX ix_ck_mixed ON dbo.ic_ck (b) WHERE id > 100 AND c > 5;
CREATE INDEX ix_ck_missing ON dbo.ic_ck (c) WHERE b > 5;
CREATE TABLE dbo.ic_heap (id integer NOT NULL CONSTRAINT pk_ic_heap PRIMARY KEY NONCLUSTERED, a integer NOT NULL);
CREATE INDEX ix_heap ON dbo.ic_heap (a) WHERE id > 100;
CREATE TABLE dbo.ic_cci (id integer NOT NULL, a integer NOT NULL, INDEX cci CLUSTERED COLUMNSTORE);
CREATE INDEX ix_cci ON dbo.ic_cci (a) WHERE id > 100;
""", G25_DB)
        errors = find_sql_errors(out)
        out = proc(one + ", @dedupe_only = 1")
        found = {f["index_name"]: (f.get("missing_included_columns"), f.get("create_index_script", ""))
                 for f in parse_findings(out)
                 if f["finding_type"] == "FILTERED INDEXES NEEDING INCLUDED COLUMNS"}
        check("25u: a clustering key column in a filter is not missing",
              not errors and "ix_ck_missing" in found and "ix_ck_carried" not in found,
              "; ".join(errors[:2]) or str(sorted(found)))
        for label, index, column in (
                ("25v: only the column that is not a clustering key is added", "ix_ck_mixed", "[c]"),
                ("25w: a missing filter column still gets its script", "ix_ck_missing", "[b]"),
                ("25x: a heap carries no clustering key", "ix_heap", "[id]"),
                ("25y: a clustered columnstore index carries no key", "ix_cci", "[id]")):
            missing_columns, script = found.get(index, ("", ""))
            check(label, missing_columns == column and "INCLUDE (%s)" % column in script,
                  missing_columns)

        # Logins: random passwords, never printed, dropped in finally.
        for role in ("owner", "reader", "denied", "partial", "direct", "schema", "restore"):
            name = "ic_g25_%s_%s" % (role, secrets.token_hex(4))
            secret = "T3st!" + secrets.token_hex(12) + "aA"
            out = sql("CREATE LOGIN [%s] WITH PASSWORD = N'%s';\n"
                      "GRANT VIEW SERVER STATE TO [%s];" % (name, secret, name))
            if find_sql_errors(out):
                print("SKIPPED 25p to 25t and 25z to 25ac: this server does not let the suite create a login")
                return results
            logins[role] = (name, secret)

        grants = {
            "owner": "ALTER ROLE db_owner ADD MEMBER [%s];",
            "reader": "ALTER ROLE db_datareader ADD MEMBER [%s];",
            "denied": "ALTER ROLE db_datareader ADD MEMBER [%s];"
                      " DENY SELECT ON dbo.ic_child TO [%s];",
            "partial": "GRANT SELECT ON dbo.ic_parent TO [%s];",
            # No role: the grants and the DENY are the user's own.
            "direct": "GRANT SELECT TO [%s]; DENY SELECT ON dbo.ic_child TO [%s];",
            "schema": "GRANT SELECT TO [%s]; DENY SELECT ON SCHEMA::ic_other TO [%s];",
            "restore": "GRANT SELECT TO [%s];",
        }
        sql("CREATE SCHEMA ic_other;", G25_DB)
        for role, grant in grants.items():
            name = logins[role][0]
            sql("CREATE USER [%s] FOR LOGIN [%s];\n%s" % (name, name, grant.replace("%s", name)),
                G25_DB)
            proc_db, proc_name = G25_PROC.split(".", 1)
            sql("CREATE USER [%s] FOR LOGIN [%s];\nGRANT EXECUTE ON %s TO [%s];"
                % (name, name, proc_name, name), proc_db)

        name = logins["restore"][0]
        sql("CREATE USER [%s] FOR LOGIN [%s];\nDENY SELECT ON dbo.restorehistory TO [%s];"
            % (name, name, name), "msdb")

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
                ("25s: db_datareader and db_owner do not warn", "reader", False),
                ("25z: a user's own DENY on a table warns", "direct", True),
                ("25aa: a user's own DENY on a schema warns", "schema", True),
                ("25ab: SELECT on the database and no DENY does not warn", "restore", False)):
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
        check("25ac: only a login that cannot read the restore history is told so",
              ran(seen["restore"]) and G25_RESTORE_MARK in seen["restore"]
              and "msdb.dbo.restorehistory" in seen["restore"]
              and G25_RESTORE_MARK not in out + seen["reader"]
              and "msdb.dbo.restorehistory" not in out + seen["reader"])
    finally:
        drop_databases()
        for name, _ in logins.values():
            sql("IF USER_ID(N'%s') IS NOT NULL DROP USER [%s];" % (name, name),
                G25_PROC.split(".", 1)[0])
            sql("IF USER_ID(N'%s') IS NOT NULL DROP USER [%s];" % (name, name), "msdb")
            sql("DROP LOGIN [%s];" % name)
    return results


CASE_DB = "ic_cases_1074"


def run_case_sql(server, password, sql, database=None):
    """Run a batch and return its output, tab separated."""
    with tempfile.NamedTemporaryFile(
            "w", suffix=".sql", delete=False, encoding="utf-8") as handle:
        handle.write("SET NOCOUNT ON;\nSET QUOTED_IDENTIFIER ON;\n" + sql + "\nGO\n")
    try:
        result = subprocess.run(
            [*_sqlcmd_prefix(), "-S", server, "-U", "sa", "-P", password,
             "-d", database or CASE_DB, "-i", handle.name, "-W", "-s", "\t"],
            capture_output=True, text=True, timeout=300)
    finally:
        os.remove(handle.name)
    return result.stdout + result.stderr


def drop_case_db(server, password):
    run_case_sql(server, password, f"""
IF DB_ID(N'{CASE_DB}') IS NOT NULL
BEGIN
    IF EXISTS (SELECT 1/0 FROM sys.databases WHERE name = N'{CASE_DB}' AND is_cdc_enabled = 1)
        EXECUTE {CASE_DB}.sys.sp_cdc_disable_db;
    ALTER DATABASE {CASE_DB} SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
    DROP DATABASE {CASE_DB};
END;""", "master")


def new_case_db(server, password):
    drop_case_db(server, password)
    run_case_sql(server, password, f"CREATE DATABASE {CASE_DB};", "master")


def run_table_cases(server, password):
    """Cases for compression, savings, filter text, memory-optimized and CDC tables."""
    results = []

    def check(name, passed, detail=""):
        results.append({"group": "26-Tables", "name": name,
                        "passed": bool(passed), "detail": detail})

    def cleanup(args=""):
        return run_case_sql(
            server, password,
            f"EXECUTE dbo.sp_IndexCleanup @database_name = N'{CASE_DB}'{args};")

    def report_line(out, table):
        return next((x for x in out.split("\n")
                     if x.startswith("TABLE\t") and f"\t{table}\t" in x), "")

    new_case_db(server, password)
    run_case_sql(server, password, """
CREATE PARTITION FUNCTION pf (integer) AS RANGE RIGHT FOR VALUES (1000);
CREATE PARTITION SCHEME ps AS PARTITION pf ALL TO ([PRIMARY]);
CREATE TABLE dbo.mixed (id integer NOT NULL, pad char(4000) NOT NULL,
    CONSTRAINT pk_mixed PRIMARY KEY (id)) ON ps (id);
CREATE TABLE dbo.plain (id integer NOT NULL, pad char(100) NOT NULL,
    CONSTRAINT pk_plain PRIMARY KEY (id)) ON ps (id);
INSERT dbo.mixed SELECT TOP (10000) ROW_NUMBER() OVER (ORDER BY 1/0) + 999,
    CONVERT(char(4000), CONVERT(varchar(4000), CRYPT_GEN_RANDOM(2000), 2))
    FROM sys.all_columns AS a CROSS JOIN sys.all_columns AS b;
INSERT dbo.mixed VALUES (1, 'x');
INSERT dbo.plain VALUES (1, 'x'), (2000, 'x');
ALTER TABLE dbo.mixed REBUILD PARTITION = 2 WITH (DATA_COMPRESSION = ROW);
CREATE TABLE dbo.lob (id integer NOT NULL PRIMARY KEY, big varchar(max) NOT NULL);
INSERT dbo.lob SELECT TOP (1000) ROW_NUMBER() OVER (ORDER BY 1/0),
    REPLICATE(CONVERT(varchar(max), 'a'), 40000) FROM sys.all_columns;
CREATE TABLE dbo.overflow (id integer NOT NULL PRIMARY KEY, a varchar(8000) NOT NULL, b varchar(8000) NOT NULL);
INSERT dbo.overflow SELECT TOP (4000) ROW_NUMBER() OVER (ORDER BY 1/0),
    REPLICATE('a', 8000), REPLICATE('b', 100) FROM sys.all_columns;
CREATE TABLE dbo.filtered (id integer NOT NULL PRIMARY KEY, a integer NOT NULL,
    s varchar(20) NOT NULL, Status integer NOT NULL);
INSERT dbo.filtered VALUES (1, 1, 'x', 1), (2, 2, 'x', 2);
CREATE INDEX f_literal ON dbo.filtered (a) WHERE s = '[Status]';
CREATE INDEX f_column ON dbo.filtered (id) WHERE s = 'it''s' AND Status = 1;""")
    out = cleanup()
    rows = parse_output(out)
    whole = find_rows(rows, script_type="COMPRESSION SCRIPT", table_name="mixed")
    everything = [r for r in rows if r.get("table_name") == "mixed"
                  and "PARTITION = ALL" in r.get("script", "")]
    single = find_rows(rows, script_type="COMPRESSION SCRIPT - PARTITION", table_name="mixed")
    check("26a: a table with a compressed partition gets no whole-index rebuild",
          not whole and not everything, f"{len(whole)} whole, {len(everything)} ALL")
    check("26b: its uncompressed partition still gets its own script",
          len(single) == 1 and "PARTITION = 1 " in single[0].get("script", ""),
          f"{len(single)} partition scripts")
    check("26c: a partitioned table with nothing compressed keeps the whole-index script",
          find_rows(rows, script_type="COMPRESSION SCRIPT", table_name="plain"))
    for letter, table, what in (("d", "mixed", "compressed partitions"),
                                ("e", "lob", "LOB pages"),
                                ("f", "overflow", "row-overflow pages")):
        line = report_line(out, table)
        check(f"26{letter}: no compression savings counted for {what}",
              "maximum 0.00GB" in line and "total maximum: 0.00GB" in line,
              line[:200] or "no TABLE row")
    findings = parse_findings(out)
    literal = [f for f in findings if f.get("index_name") == "f_literal"]
    real = [f for f in findings if f.get("index_name") == "f_column"]
    check("26g: a column name inside a string literal is not a filter column",
          not any("[Status]" in f.get("missing_included_columns", "") for f in literal),
          f"{len(literal)} findings")
    check("26h: a real filter column next to a literal with a quote is still found",
          any("[Status]" in str(f) for f in real), f"{len(real)} findings")

    new_case_db(server, password)
    setup = run_case_sql(server, password, f"""
DECLARE @p nvarchar(500) =
    CONVERT(nvarchar(400), SERVERPROPERTY('InstanceDefaultDataPath')) + N'{CASE_DB}_xtp';
ALTER DATABASE {CASE_DB} ADD FILEGROUP xtp CONTAINS MEMORY_OPTIMIZED_DATA;
EXECUTE (N'ALTER DATABASE {CASE_DB} ADD FILE (NAME = xtp, FILENAME = ''' + @p + N''') TO FILEGROUP xtp;');""")
    if "Msg " in setup:
        print(f"SKIP memory-optimized cases: {setup.strip()[:300]}")
    else:
        run_case_sql(server, password, """
CREATE TABLE dbo.m2 (id integer NOT NULL PRIMARY KEY NONCLUSTERED, a integer NOT NULL,
    INDEX m2_1 NONCLUSTERED (a), INDEX m2_2 NONCLUSTERED (a),
    INDEX m2_cs CLUSTERED COLUMNSTORE) WITH (MEMORY_OPTIMIZED = ON);
GO
CREATE TABLE dbo.disk (id integer NOT NULL PRIMARY KEY, a integer, INDEX d1 (a), INDEX d2 (a));
INSERT dbo.disk VALUES (1, 1), (2, 2);""")
        out = cleanup()
        rows = parse_output(out)
        check("26i: a memory-optimized table gets no rows and does not stop the run",
              not find_sql_errors(out) and find_rows(rows, table_name="disk")
              and not find_rows(rows, table_name="m2"),
              "; ".join(find_sql_errors(out))[:200])
        out = cleanup(", @table_name = N'm2'")
        check("26j: @table_name on a memory-optimized table says it is not analyzed",
              "Memory-optimized tables are not analyzed" in out)

    new_case_db(server, password)
    run_case_sql(server, password, """
CREATE TABLE dbo.w (id integer NOT NULL PRIMARY KEY, a integer NOT NULL, b integer NOT NULL);
CREATE TABLE dbo.u (id integer NOT NULL PRIMARY KEY, a integer NOT NULL, b integer NOT NULL);
INSERT dbo.w VALUES (1, 1, 1), (2, 2, 2);
INSERT dbo.u VALUES (1, 1, 1), (2, 2, 2);
CREATE UNIQUE INDEX ux_w1 ON dbo.w (a);
CREATE UNIQUE INDEX ux_w2 ON dbo.w (a);
ALTER TABLE dbo.u ADD CONSTRAINT uq_u UNIQUE (a);
CREATE INDEX ix_u ON dbo.u (a) INCLUDE (b);""")
    setup = run_case_sql(server, password, """
EXECUTE sys.sp_cdc_enable_db;
GO
EXECUTE sys.sp_cdc_enable_table @source_schema = N'dbo', @source_name = N'w',
    @role_name = NULL, @index_name = N'ux_w2', @supports_net_changes = 1;
EXECUTE sys.sp_cdc_enable_table @source_schema = N'dbo', @source_name = N'u',
    @role_name = NULL, @index_name = N'uq_u', @supports_net_changes = 1;
GO
SELECT captured = COUNT(*) FROM cdc.change_tables;""")
    if not re.search(r"(?m)^2\s*$", setup):
        print(f"SKIP Change Data Capture case: {setup.strip()[:300]}")
    else:
        out = cleanup(", @dedupe_only = 1")
        rows = parse_output(out)
        bad = [r for r in rows if r.get("index_name") in ("ux_w2", "uq_u")
               and r.get("script_type", "").startswith("DISABLE")]
        check("26k: the index Change Data Capture uses is not disabled or dropped",
              rows and not bad and not find_sql_errors(out),
              ", ".join(r["index_name"] for r in bad))

    # A database that was never restored, and an index that was read but not written
    new_case_db(server, password)
    run_case_sql(server, password, """
CREATE TABLE dbo.n (id integer NOT NULL PRIMARY KEY, a integer NOT NULL, INDEX n1 (a), INDEX n2 (a));
INSERT dbo.n VALUES (1, 1), (2, 2);
SELECT n.a FROM dbo.n AS n WITH (INDEX = n1) WHERE n.a = 1;""")
    out = cleanup()
    check("26l: a run sends no warning about NULLs in an aggregate",
          find_rows(parse_output(out), table_name="n") and not find_sql_errors(out)
          and "Null value is eliminated" not in out,
          f"{out.count('Null value is eliminated')} warnings")

    drop_case_db(server, password)
    return results


# Group 22 runs in its own database: it needs a read-only filegroup, and it runs
# the scripts that the procedure prints.
SCRIPT_DB = "ic_script_tests_%d" % os.getpid()
PROC = "dbo.sp_IndexCleanup"


def run_text(server, password, text, database):
    """Run a batch file with QUOTED_IDENTIFIER as the client leaves it."""
    fd, path = tempfile.mkstemp(suffix=".sql")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(text + "\nGO\n")
        cmd = [
            *_sqlcmd_prefix(),
            "-S", server, "-U", "sa", "-P", password,
            "-d", database, "-i", path, "-W", "-s", "\t",
        ]
        result = subprocess.run(cmd, capture_output=True, text=True, timeout=300)
        return result.stdout + result.stderr
    finally:
        os.remove(path)


def width_table(name, a, b, cluster=False, key2=False, constraint=False, page=False, computed=False):
    """A table with two indexes that merge: (k) INCLUDE (a) and (k) INCLUDE (b),
    or (k, k2) INCLUDE (b) with key2. The merged row holds 100 + a + b bytes."""
    columns = ["k char(100) NOT NULL", "a char(%d) NOT NULL" % a,
               ("b AS CONVERT(char(%d), '')" if computed else "b char(%d) NOT NULL") % b]
    if cluster:
        columns.append("ci integer NOT NULL")
    if key2:
        columns.append("k2 char(1) NOT NULL")
    sql = ["CREATE TABLE dbo.%s (%s);" % (name, ", ".join(columns))]
    if cluster:
        sql.append("CREATE UNIQUE CLUSTERED INDEX c_%s ON dbo.%s (ci);" % (name, name))
    if constraint:
        sql.append("ALTER TABLE dbo.%s ADD CONSTRAINT uq_%s UNIQUE (k);" % (name, name))
    options = " WITH (DATA_COMPRESSION = PAGE)" if page else ""
    sql.append("CREATE INDEX i1_%s ON dbo.%s (k) INCLUDE (a)%s;" % (name, name, options))
    sql.append("CREATE INDEX i2_%s ON dbo.%s (%s) INCLUDE (b)%s;"
               % (name, name, "k, k2" if key2 else "k", options))
    return "\n".join(sql)


def script_fixture():
    tables = [
        # Page compression fits while bytes + 4 * columns + 20 <= 8060
        width_table("w_page_fit", 4000, 3928),
        width_table("w_page_over", 4000, 3929),
        # Heap: the merged row fits while bytes <= 8047 (online build)
        width_table("w_row_fit", 4000, 3947),
        width_table("w_row_over", 4000, 3948),
        # Unique clustering key (4 bytes, carried): fits while bytes <= 8055
        width_table("w_ci_fit", 4000, 3951, cluster=True, computed=True),
        width_table("w_ci_over", 4000, 3952, cluster=True, computed=True),
        width_table("w_subset_over", 4000, 3960, key2=True, computed=True),
        width_table("w_uc_over", 4000, 3960, constraint=True, computed=True),
        width_table("w_compressed", 4000, 3929, page=True),
        # One clustered index that is too wide for page compression as it is
        """CREATE TABLE dbo.w_single (ci integer NOT NULL, a char(4000) NOT NULL, b char(4030) NOT NULL);
CREATE CLUSTERED INDEX c_w_single ON dbo.w_single (ci);""",
        # Filtered duplicates: CREATE INDEX needs QUOTED_IDENTIFIER ON
        """CREATE TABLE dbo.q (id integer NOT NULL PRIMARY KEY, a integer NOT NULL, b integer NOT NULL, c integer NOT NULL, st integer NOT NULL);
CREATE INDEX q_1 ON dbo.q (a) INCLUDE (b) WHERE st = 0;
CREATE INDEX q_2 ON dbo.q (a) INCLUDE (c) WHERE st = 0;""",
        # A unique keeper, for the one batch test
        """CREATE TABLE dbo.u (a integer NOT NULL, b integer NOT NULL, c integer NOT NULL);
CREATE UNIQUE INDEX u_1 ON dbo.u (a) INCLUDE (b);
CREATE INDEX u_2 ON dbo.u (a) INCLUDE (c);""",
        # Read-only filegroup: one of a pair, both of a pair, one partition
        """CREATE TABLE dbo.ro_one (id integer NOT NULL, a integer NOT NULL, b integer NOT NULL);
CREATE INDEX ro_one_ro ON dbo.ro_one (a) INCLUDE (b) ON fg_ro;
CREATE INDEX ro_one_rw ON dbo.ro_one (a) INCLUDE (b);
CREATE TABLE dbo.ro_both (id integer NOT NULL, a integer NOT NULL, b integer NOT NULL);
CREATE INDEX ro_both_1 ON dbo.ro_both (a) INCLUDE (b) ON fg_ro;
CREATE INDEX ro_both_2 ON dbo.ro_both (a) INCLUDE (b) ON fg_ro;
CREATE PARTITION FUNCTION pf (integer) AS RANGE RIGHT FOR VALUES (10);
CREATE PARTITION SCHEME ps AS PARTITION pf TO (fg_ro, [PRIMARY]);
CREATE TABLE dbo.ro_part (id integer NOT NULL, a integer NOT NULL, b integer NOT NULL);
CREATE INDEX ro_part_1 ON dbo.ro_part (id) INCLUDE (b) ON ps (id);
CREATE INDEX ro_part_2 ON dbo.ro_part (id) INCLUDE (b) ON ps (id);""",
    ]
    return "\nGO\n".join(tables)


def run_script_tests(server, password):
    results = []

    def assert_test(name, condition, detail=""):
        results.append({"group": "22-Scripts-Run", "name": name,
                        "passed": bool(condition), "detail": detail})

    drop = ("IF DB_ID(N'{0}') IS NOT NULL BEGIN ALTER DATABASE {0} SET SINGLE_USER "
            "WITH ROLLBACK IMMEDIATE; DROP DATABASE {0}; END;").format(SCRIPT_DB)
    try:
        out = run_text(server, password, drop + """
CREATE DATABASE {0};
GO
ALTER DATABASE {0} SET RECOVERY SIMPLE;
ALTER DATABASE {0} ADD FILEGROUP fg_ro;
DECLARE @sql nvarchar(max) =
    N'ALTER DATABASE {0} ADD FILE (NAME = N''{0}_ro'', FILENAME = N''' +
    CONVERT(nvarchar(4000), SERVERPROPERTY('InstanceDefaultDataPath')) +
    N'{0}_ro.ndf'') TO FILEGROUP fg_ro;';
EXECUTE (@sql);""".format(SCRIPT_DB), "master")
        out += run_text(server, password,
                        "SET QUOTED_IDENTIFIER ON;\nGO\n" + script_fixture(), SCRIPT_DB)
        out += run_text(server, password,
                        "ALTER DATABASE %s MODIFY FILEGROUP fg_ro READ_ONLY;" % SCRIPT_DB, "master")
        errors = find_sql_errors(out)
        assert_test("22a: fixture builds", not errors, "; ".join(errors[:3]))

        out = run_text(server, password,
                       "EXECUTE %s @database_name = N'%s', @scripts_only = 1;" % (PROC, SCRIPT_DB),
                       SCRIPT_DB)
        rows = parse_output(out)
        scripts = [r for r in rows if r.get("script", "NULL") not in ("", "NULL")
                   and r.get("script_type") != "Index Cleanup Scripts"]

        def of(table, kind=None, index=None):
            return [r for r in rows if r.get("table_name") == table
                    and (kind is None or r.get("script_type") == kind)
                    and (index is None or r.get("index_name") == index)]

        def removals(table):
            return of(table, "DISABLE SCRIPT") + of(table, "DISABLE CONSTRAINT SCRIPT")

        def compressions(table):
            return [r for r in of(table) if "DATA_COMPRESSION = PAGE" in r.get("script", "")]

        merges = [r for r in scripts if r["script_type"] == "MERGE SCRIPT"]
        rebuilds = [r for r in scripts if " REBUILD" in r["script"]]
        assert_test("22b: MERGE scripts set QUOTED_IDENTIFIER",
                    merges and all(r["script"].startswith("SET QUOTED_IDENTIFIER ON; CREATE ")
                                   for r in merges), "%d merges" % len(merges))
        assert_test("22c: REBUILD scripts set QUOTED_IDENTIFIER",
                    rebuilds and all(r["script"].startswith("SET QUOTED_IDENTIFIER ON; ALTER INDEX ")
                                     for r in rebuilds), "%d rebuilds" % len(rebuilds))

        for table, merged, page in (("w_page_fit", True, True), ("w_page_over", True, False),
                                    ("w_row_fit", True, False), ("w_row_over", False, False),
                                    ("w_ci_fit", True, False), ("w_ci_over", False, False),
                                    ("w_subset_over", False, False), ("w_compressed", False, False)):
            merge = of(table, "MERGE SCRIPT")
            ok = (len(merge) == 1 and len(removals(table)) == 1
                  and ("DATA_COMPRESSION = PAGE" in merge[0]["script"]) == page) if merged \
                else (not merge and not removals(table))
            assert_test("22d: %s %s" % (table, ("merges with PAGE" if page else "merges without PAGE")
                                        if merged else "keeps both indexes"), ok,
                        "%d merge, %d disable" % (len(merge), len(removals(table))))

        merge = of("w_uc_over", "MERGE SCRIPT")
        ok = (len(of("w_uc_over", "DISABLE CONSTRAINT SCRIPT")) == 1
              and not of("w_uc_over", "DISABLE SCRIPT")
              and all(not ("[a]" in r["script"] and "[b]" in r["script"]) for r in merge))
        assert_test("22e: a constraint is replaced without the merge that does not fit", ok,
                    "%d merge, %d disable" % (len(merge), len(removals("w_uc_over"))))

        for table, index in (("w_single", "c_w_single"), ("w_page_over", None)):
            info = of(table, "COMPRESSION INELIGIBLE", index)
            assert_test("22f: %s has an INELIGIBLE row and no compression script for it" % table,
                        info and "too wide" in info[0].get("additional_info", "")
                        and not [r for r in compressions(table)
                                 if r.get("index_name") == info[0].get("index_name")],
                        "%d ineligible" % len(info))

        for table in ("ro_one", "ro_both", "ro_part"):
            assert_test("22g: %s: no index on a read-only filegroup is deduplicated" % table,
                        not removals(table) and not of(table, "MERGE SCRIPT"),
                        "%d removals" % len(removals(table)))
        for table, index in (("ro_one", "ro_one_ro"), ("ro_both", "ro_both_1"), ("ro_part", "ro_part_1")):
            info = of(table, "COMPRESSION INELIGIBLE", index)
            assert_test("22h: %s has a read-only INELIGIBLE row" % index,
                        info and "read-only filegroup" in info[0].get("additional_info", ""),
                        "%d ineligible" % len(info))
        parts = of("ro_part", "COMPRESSION SCRIPT - PARTITION", "ro_part_1")
        assert_test("22i: only the writable partition gets a compression script",
                    len(parts) == 1 and "REBUILD PARTITION = 2 " in parts[0]["script"],
                    "%d partition scripts" % len(parts))

        # Every script, as a client with QUOTED_IDENTIFIER OFF would run it
        text = "SET QUOTED_IDENTIFIER OFF;\nGO\n" + "\nGO\n".join(
            r["script"] for r in sorted(scripts, key=lambda r: r["script_type"] != "MERGE SCRIPT")
            if r["table_name"] != "u")
        errors = find_sql_errors(run_text(server, password, text, SCRIPT_DB))
        assert_test("22j: every script runs", scripts and not errors, "; ".join(errors[:3]))

        # One batch: a MERGE that fails must stop its DISABLE. Duplicates added
        # after the scripts are printed make the unique MERGE fail with Msg 1505
        merge = of("u", "MERGE SCRIPT")
        disable = of("u", "DISABLE SCRIPT")
        ok = False
        detail = "%d merge, %d disable" % (len(merge), len(disable))
        if len(merge) == 1 and len(disable) == 1:
            text = ("SET QUOTED_IDENTIFIER ON;\n"
                    "DROP INDEX u_1 ON dbo.u;\n"
                    "INSERT INTO dbo.u (a, b, c) VALUES (1, 1, 1), (1, 1, 1);\n"
                    "CREATE INDEX u_1 ON dbo.u (a) INCLUDE (b);\nGO\n"
                    "%s\n%s\nGO\n"
                    "SELECT 'disabled=' + CONVERT(varchar(10), COUNT_BIG(*)) FROM sys.indexes "
                    "WHERE object_id = OBJECT_ID(N'dbo.u') AND is_disabled = 1;"
                    % (merge[0]["script"], disable[0]["script"]))
            out = run_text(server, password, text, SCRIPT_DB)
            ok = "Msg 1505" in out and "disabled=0" in out
            detail = " ".join(re.findall(r"Msg \d+|disabled=\d+", out))
        assert_test("22k: a failed MERGE stops the DISABLE in the same batch", ok, detail)
    finally:
        run_text(server, password, drop, "master")
    return results


# Group 23 runs in its own database: it executes the scripts that the procedure
# prints, then reads the indexes back.
DEDUPE_DB = "ic_dedupe_tests_%d" % os.getpid()

# 32 key columns with 128 character names, the most an index can have
LONG_COLUMNS = ["c%02d_%s" % (i, "x" * 124) for i in range(1, 33)]

# table: (DDL, {index that must stay enabled})
DEDUPE_TABLES = {
    "d_two_one": ("""CREATE TABLE dbo.d_two_one (a integer NOT NULL, b integer NOT NULL);
CREATE INDEX a_1 ON dbo.d_two_one (a);
CREATE INDEX a_2 ON dbo.d_two_one (a);
CREATE INDEX ab ON dbo.d_two_one (a, b);""", {"ab"}),
    "d_chain": ("""CREATE TABLE dbo.d_chain (a integer NOT NULL, b integer NOT NULL, c integer NOT NULL);
CREATE INDEX a_1 ON dbo.d_chain (a);
CREATE INDEX ab ON dbo.d_chain (a, b);
CREATE INDEX ab_c ON dbo.d_chain (a, b) INCLUDE (c);""", {"ab_c"}),
    "d_include": ("""CREATE TABLE dbo.d_include (a integer NOT NULL, c integer NOT NULL);
CREATE INDEX a_1 ON dbo.d_include (a);
CREATE INDEX a_2 ON dbo.d_include (a);
CREATE INDEX a_c ON dbo.d_include (a) INCLUDE (c);""", {"a_c"}),
    "d_uc_one": ("""CREATE TABLE dbo.d_uc_one (a integer NOT NULL, b integer NOT NULL, c integer NOT NULL);
CREATE INDEX ix_a ON dbo.d_uc_one (a) INCLUDE (c);
CREATE INDEX ix_ab ON dbo.d_uc_one (a, b);
ALTER TABLE dbo.d_uc_one ADD CONSTRAINT uq_one UNIQUE (a, b);""", {"ix_ab"}),
    "d_uc_two": ("""CREATE TABLE dbo.d_uc_two (a integer NOT NULL, b integer NOT NULL, c integer NOT NULL);
ALTER TABLE dbo.d_uc_two ADD CONSTRAINT uq_first UNIQUE (a, b);
ALTER TABLE dbo.d_uc_two ADD CONSTRAINT uq_second UNIQUE (a, b);
CREATE INDEX ix_keep ON dbo.d_uc_two (a, b) INCLUDE (c);
CREATE INDEX ix_sub ON dbo.d_uc_two (a);""", {"ix_keep"}),
    # A foreign key uses the primary key, not either of the twin constraints
    "d_fk_column": ("""CREATE TABLE dbo.d_fk_column (a integer NOT NULL CONSTRAINT pk_col PRIMARY KEY, b integer NOT NULL);
ALTER TABLE dbo.d_fk_column ADD CONSTRAINT uq_col_1 UNIQUE (a, b);
ALTER TABLE dbo.d_fk_column ADD CONSTRAINT uq_col_2 UNIQUE (a, b);
CREATE TABLE dbo.d_fk_column_child (a integer NOT NULL REFERENCES dbo.d_fk_column (a));""",
                    {"pk_col", "uq_col_1"}),
    # A foreign key uses the constraint whose name sorts last
    "d_fk_backing": ("""CREATE TABLE dbo.d_fk_backing (k integer NOT NULL);
ALTER TABLE dbo.d_fk_backing ADD CONSTRAINT z_used UNIQUE (k);
CREATE TABLE dbo.d_fk_backing_child (k integer NOT NULL REFERENCES dbo.d_fk_backing (k));
ALTER TABLE dbo.d_fk_backing ADD CONSTRAINT a_spare UNIQUE (k);""", {"z_used"}),
    # Two indexes can take s: the one with fewer of its includes missing
    "d_near_include": ("""CREATE TABLE dbo.d_near_include (a integer NOT NULL, b integer NOT NULL, c integer NOT NULL, x integer NOT NULL);
CREATE INDEX s ON dbo.d_near_include (a) INCLUDE (x);
CREATE INDEX a_ac ON dbo.d_near_include (a, c);
CREATE INDEX z_ab ON dbo.d_near_include (a, b) INCLUDE (x);""", {"a_ac", "z_ab"}),
    # Two indexes can take s: the one with the fewest key columns
    "d_near_keys": ("""CREATE TABLE dbo.d_near_keys (a integer NOT NULL, b integer NOT NULL, c integer NOT NULL, d integer NOT NULL);
CREATE INDEX s ON dbo.d_near_keys (a);
CREATE INDEX a_acd ON dbo.d_near_keys (a, c, d);
CREATE INDEX z_ab ON dbo.d_near_keys (a, b);""", {"a_acd", "z_ab"}),
    "d_long": ("CREATE TABLE dbo.d_long (%s, v integer NOT NULL);\n"
               % ", ".join("%s tinyint NOT NULL" % c for c in LONG_COLUMNS)
               + "CREATE INDEX long_32 ON dbo.d_long (%s);\n" % ", ".join(LONG_COLUMNS)
               + "CREATE INDEX long_31 ON dbo.d_long (%s) INCLUDE (v);" % ", ".join(LONG_COLUMNS[:31]),
               {"long_32"}),
    # Partitioned differently, so not duplicates: both stay
    "d_aligned": ("""CREATE PARTITION FUNCTION pf_d (integer) AS RANGE RIGHT FOR VALUES (10);
CREATE PARTITION SCHEME ps_d AS PARTITION pf_d ALL TO ([PRIMARY]);
CREATE TABLE dbo.d_aligned (a integer NOT NULL, d integer NOT NULL, x integer NULL) ON ps_d (d);
INSERT dbo.d_aligned (a, d, x) VALUES (5, 5, 1);
CREATE INDEX a_aligned ON dbo.d_aligned (a) INCLUDE (x) ON ps_d (d);
CREATE INDEX z_nonaligned ON dbo.d_aligned (a) ON [PRIMARY];
GO
DECLARE @x integer;
SELECT @x = d.x FROM dbo.d_aligned AS d WITH (INDEX (a_aligned), FORCESEEK) WHERE d.a = 5 AND d.d = 5;""",
                  {"a_aligned", "z_nonaligned"}),
    # Enough exact duplicates with long names to pass 4,000 characters
    "d_names": ("CREATE TABLE dbo.d_names (a integer NOT NULL, x integer NULL);\n"
                + "\n".join("CREATE INDEX ix%03d_%s ON dbo.d_names (a) INCLUDE (x);"
                            % (i, "n" * 120) for i in range(1, 41)),
                {"ix001_" + "n" * 120}),
    # k_*: a wider unique constraint or nonclustered primary key (issue #1199)
    # Duplicates of the narrow index, and an include that is the clustered index key
    "k_uc": ("""CREATE TABLE dbo.k_uc (a integer NOT NULL, b integer NOT NULL, c integer NOT NULL, id integer NOT NULL CONSTRAINT pk_k_uc PRIMARY KEY);
ALTER TABLE dbo.k_uc ADD CONSTRAINT uq_k_uc UNIQUE (a, b);
CREATE INDEX ix_a_1 ON dbo.k_uc (a);
CREATE INDEX ix_a_2 ON dbo.k_uc (a);
CREATE INDEX ix_a_inc ON dbo.k_uc (a) INCLUDE (b, id);""",
        {"pk_k_uc", "uq_k_uc"}),
    "k_pk": ("""CREATE TABLE dbo.k_pk (a integer NOT NULL, b integer NOT NULL, c integer NOT NULL);
ALTER TABLE dbo.k_pk ADD CONSTRAINT pk_k_pk PRIMARY KEY NONCLUSTERED (a, b);
CREATE INDEX ix_a ON dbo.k_pk (a) INCLUDE (b);""",
        {"pk_k_pk"}),
    "k_desc_same": ("""CREATE TABLE dbo.k_desc_same (a integer NOT NULL, b integer NOT NULL, c integer NOT NULL);
ALTER TABLE dbo.k_desc_same ADD CONSTRAINT uq_k_desc_same UNIQUE (a DESC, b);
CREATE INDEX ix_a ON dbo.k_desc_same (a DESC);""",
        {"uq_k_desc_same"}),
    # A narrow index under a wider index under a constraint
    "k_chain": ("""CREATE TABLE dbo.k_chain (a integer NOT NULL, b integer NOT NULL, c integer NOT NULL);
ALTER TABLE dbo.k_chain ADD CONSTRAINT uq_k_chain UNIQUE (a, b, c);
CREATE INDEX ix_a ON dbo.k_chain (a);
CREATE INDEX ix_ab ON dbo.k_chain (a, b);""",
        {"uq_k_chain"}),
    # The same, but the constraint lacks x: the wider index takes it and stays
    "k_chain_missing": ("""CREATE TABLE dbo.k_chain_missing (a integer NOT NULL, b integer NOT NULL, c integer NOT NULL, x integer NULL);
ALTER TABLE dbo.k_chain_missing ADD CONSTRAINT uq_k_chain_missing UNIQUE (a, b, c);
CREATE INDEX ix_a ON dbo.k_chain_missing (a) INCLUDE (x);
CREATE INDEX ix_ab ON dbo.k_chain_missing (a, b);""",
        {"uq_k_chain_missing", "ix_ab"}),
    # One of the twin constraints is dropped, and the narrow index goes to the other
    "k_twins": ("""CREATE TABLE dbo.k_twins (a integer NOT NULL, b integer NOT NULL, c integer NOT NULL);
ALTER TABLE dbo.k_twins ADD CONSTRAINT uq_k_twins_1 UNIQUE (a, b);
ALTER TABLE dbo.k_twins ADD CONSTRAINT uq_k_twins_2 UNIQUE (a, b);
CREATE INDEX ix_a ON dbo.k_twins (a);""",
        {"uq_k_twins_1"}),
    # The constraint is dropped in the same run, so the narrow index goes to its replacement
    "k_replaced": ("""CREATE TABLE dbo.k_replaced (a integer NOT NULL, b integer NOT NULL, c integer NOT NULL);
ALTER TABLE dbo.k_replaced ADD CONSTRAINT uq_k_replaced UNIQUE (a, b);
CREATE INDEX ix_ab ON dbo.k_replaced (a, b) INCLUDE (c);
CREATE INDEX ix_a ON dbo.k_replaced (a);""",
        {"ix_ab"}),
    # The narrow index becomes unique in place of a constraint, so it stays
    "k_replaces": ("""CREATE TABLE dbo.k_replaces (a integer NOT NULL, b integer NOT NULL, c integer NOT NULL);
ALTER TABLE dbo.k_replaces ADD CONSTRAINT uq_k_replaces_a UNIQUE (a);
ALTER TABLE dbo.k_replaces ADD CONSTRAINT uq_k_replaces_ab UNIQUE (a, b);
CREATE INDEX ix_a ON dbo.k_replaces (a);""",
        {"ix_a", "uq_k_replaces_ab"}),
    # No advice from here on
    "k_missing": ("""CREATE TABLE dbo.k_missing (a integer NOT NULL, b integer NOT NULL, c integer NOT NULL);
ALTER TABLE dbo.k_missing ADD CONSTRAINT uq_k_missing UNIQUE (a, b);
CREATE INDEX ix_a ON dbo.k_missing (a) INCLUDE (b, c);""",
        {"uq_k_missing", "ix_a"}),
    "k_missing_dupe": ("""CREATE TABLE dbo.k_missing_dupe (a integer NOT NULL, b integer NOT NULL, c integer NOT NULL);
ALTER TABLE dbo.k_missing_dupe ADD CONSTRAINT uq_k_missing_dupe UNIQUE (a, b);
CREATE INDEX ix_a ON dbo.k_missing_dupe (a);
CREATE INDEX ix_a_c ON dbo.k_missing_dupe (a) INCLUDE (c);""",
        {"uq_k_missing_dupe", "ix_a_c"}),
    "k_desc": ("""CREATE TABLE dbo.k_desc (a integer NOT NULL, b integer NOT NULL, c integer NOT NULL);
ALTER TABLE dbo.k_desc ADD CONSTRAINT uq_k_desc UNIQUE (a, b);
CREATE INDEX ix_a ON dbo.k_desc (a DESC);""",
        {"uq_k_desc", "ix_a"}),
    "k_filtered": ("""CREATE TABLE dbo.k_filtered (a integer NOT NULL, b integer NOT NULL, c integer NOT NULL);
ALTER TABLE dbo.k_filtered ADD CONSTRAINT uq_k_filtered UNIQUE (a, b);
CREATE INDEX ix_a ON dbo.k_filtered (a) WHERE b > 0;""",
        {"uq_k_filtered", "ix_a"}),
    "k_unique": ("""CREATE TABLE dbo.k_unique (a integer NOT NULL, b integer NOT NULL, c integer NOT NULL);
ALTER TABLE dbo.k_unique ADD CONSTRAINT uq_k_unique UNIQUE (a, b);
CREATE UNIQUE INDEX ix_a ON dbo.k_unique (a);""",
        {"uq_k_unique", "ix_a"}),
    "k_clustered": ("""CREATE TABLE dbo.k_clustered (a integer NOT NULL, b integer NOT NULL, c integer NOT NULL);
ALTER TABLE dbo.k_clustered ADD CONSTRAINT pk_k_clustered PRIMARY KEY CLUSTERED (a, b);
CREATE INDEX ix_a ON dbo.k_clustered (a);""",
        {"pk_k_clustered", "ix_a"}),
    "k_disabled": ("""CREATE TABLE dbo.k_disabled (a integer NOT NULL, b integer NOT NULL, c integer NOT NULL);
ALTER TABLE dbo.k_disabled ADD CONSTRAINT uq_k_disabled UNIQUE (a, b);
CREATE INDEX ix_a ON dbo.k_disabled (a);
ALTER INDEX uq_k_disabled ON dbo.k_disabled DISABLE;""",
        {"ix_a"}),
    # Uses the partition scheme of d_aligned
    "k_partitioned": ("""CREATE TABLE dbo.k_partitioned (a integer NOT NULL, b integer NOT NULL, c integer NOT NULL);
ALTER TABLE dbo.k_partitioned ADD CONSTRAINT pk_k_partitioned PRIMARY KEY NONCLUSTERED (a, b) ON ps_d (b);
CREATE INDEX ix_a ON dbo.k_partitioned (a) ON [PRIMARY];""",
        {"pk_k_partitioned", "ix_a"}),
    # k_same_*: the same keys as a constraint that stays (issue #1222)
    "k_same_keys": ("""CREATE TABLE dbo.k_same_keys (a integer NOT NULL, b integer NOT NULL, c integer NOT NULL);
ALTER TABLE dbo.k_same_keys ADD CONSTRAINT pk_k_same_keys PRIMARY KEY NONCLUSTERED (a, b DESC);
CREATE INDEX ix_ab ON dbo.k_same_keys (a, b DESC);""",
        {"pk_k_same_keys"}),
    "k_same_fk": ("""CREATE TABLE dbo.k_same_fk (a integer NOT NULL, b integer NOT NULL, c integer NOT NULL);
ALTER TABLE dbo.k_same_fk ADD CONSTRAINT uq_k_same_fk UNIQUE (a);
CREATE INDEX ix_a ON dbo.k_same_fk (a);
CREATE TABLE dbo.k_same_fk_child (a integer NOT NULL REFERENCES dbo.k_same_fk (a));""",
        {"uq_k_same_fk"}),
    # A clustered index that is not unique: its key is in every index
    "k_same_cluster": ("""CREATE TABLE dbo.k_same_cluster (a integer NOT NULL, b integer NOT NULL, c integer NOT NULL);
CREATE CLUSTERED INDEX cx ON dbo.k_same_cluster (c);
ALTER TABLE dbo.k_same_cluster ADD CONSTRAINT pk_k_same_cluster PRIMARY KEY NONCLUSTERED (a);
CREATE INDEX ix_a ON dbo.k_same_cluster (a) INCLUDE (c);""",
        {"cx", "pk_k_same_cluster"}),
    "k_same_page": ("""CREATE TABLE dbo.k_same_page (a integer NOT NULL, b integer NOT NULL, c integer NOT NULL);
ALTER TABLE dbo.k_same_page ADD CONSTRAINT pk_k_same_page PRIMARY KEY NONCLUSTERED (a) WITH (DATA_COMPRESSION = PAGE);
CREATE INDEX ix_a_1 ON dbo.k_same_page (a);
CREATE INDEX ix_a_2 ON dbo.k_same_page (a);""",
        {"pk_k_same_page"}),
    # Sparse columns rule out compression
    "k_same_sparse": ("""CREATE TABLE dbo.k_same_sparse (a integer NOT NULL, b integer SPARSE NULL);
ALTER TABLE dbo.k_same_sparse ADD CONSTRAINT pk_k_same_sparse PRIMARY KEY NONCLUSTERED (a);
CREATE INDEX ix_a ON dbo.k_same_sparse (a);""",
        {"pk_k_same_sparse"}),
    "k_same_chain": ("""CREATE TABLE dbo.k_same_chain (a integer NOT NULL, b integer NOT NULL, c integer NOT NULL);
ALTER TABLE dbo.k_same_chain ADD CONSTRAINT pk_k_same_chain PRIMARY KEY NONCLUSTERED (a, b);
CREATE INDEX ix_a ON dbo.k_same_chain (a);
CREATE INDEX ix_ab ON dbo.k_same_chain (a, b);""",
        {"pk_k_same_chain"}),
    # Uses the partition scheme of d_aligned, with one partition of the primary key compressed
    "k_same_mixed": ("""CREATE TABLE dbo.k_same_mixed (a integer NOT NULL, b integer NOT NULL, c integer NOT NULL);
ALTER TABLE dbo.k_same_mixed ADD CONSTRAINT pk_k_same_mixed PRIMARY KEY NONCLUSTERED (a, b) WITH (DATA_COMPRESSION = PAGE ON PARTITIONS (1)) ON ps_d (b);
CREATE INDEX ix_ab ON dbo.k_same_mixed (a, b) ON ps_d (b);""",
        {"pk_k_same_mixed"}),
    # A wider plain index takes the narrow one, as before
    "k_same_wider": ("""CREATE TABLE dbo.k_same_wider (a integer NOT NULL, b integer NOT NULL, c integer NOT NULL);
ALTER TABLE dbo.k_same_wider ADD CONSTRAINT pk_k_same_wider PRIMARY KEY NONCLUSTERED (a);
CREATE INDEX ix_a ON dbo.k_same_wider (a);
CREATE INDEX ix_ab ON dbo.k_same_wider (a, b);""",
        {"pk_k_same_wider", "ix_ab"}),
    # The index becomes unique in place of the other constraint, as before
    "k_same_replaces": ("""CREATE TABLE dbo.k_same_replaces (a integer NOT NULL, b integer NOT NULL, c integer NOT NULL);
ALTER TABLE dbo.k_same_replaces ADD CONSTRAINT pk_k_same_replaces PRIMARY KEY NONCLUSTERED (a);
ALTER TABLE dbo.k_same_replaces ADD CONSTRAINT uq_k_same_replaces UNIQUE (a);
CREATE INDEX ix_a ON dbo.k_same_replaces (a);""",
        {"pk_k_same_replaces", "ix_a"}),
    # No advice for the index from here on
    "k_same_missing": ("""CREATE TABLE dbo.k_same_missing (a integer NOT NULL, b integer NOT NULL, c integer NOT NULL);
ALTER TABLE dbo.k_same_missing ADD CONSTRAINT pk_k_same_missing PRIMARY KEY NONCLUSTERED (a);
CREATE INDEX ix_a ON dbo.k_same_missing (a) INCLUDE (b);""",
        {"pk_k_same_missing", "ix_a"}),
    "k_same_cluster_missing": ("""CREATE TABLE dbo.k_same_cluster_missing (a integer NOT NULL, b integer NOT NULL, c integer NOT NULL);
CREATE CLUSTERED INDEX cx ON dbo.k_same_cluster_missing (c);
ALTER TABLE dbo.k_same_cluster_missing ADD CONSTRAINT pk_k_same_cluster_missing PRIMARY KEY NONCLUSTERED (a);
CREATE INDEX ix_a ON dbo.k_same_cluster_missing (a) INCLUDE (b, c);""",
        {"cx", "pk_k_same_cluster_missing", "ix_a"}),
    "k_same_fk_missing": ("""CREATE TABLE dbo.k_same_fk_missing (a integer NOT NULL, b integer NOT NULL, c integer NOT NULL);
ALTER TABLE dbo.k_same_fk_missing ADD CONSTRAINT uq_k_same_fk_missing UNIQUE (a);
CREATE INDEX ix_a ON dbo.k_same_fk_missing (a) INCLUDE (b);
CREATE TABLE dbo.k_same_fk_missing_child (a integer NOT NULL REFERENCES dbo.k_same_fk_missing (a));""",
        {"uq_k_same_fk_missing", "ix_a"}),
    "k_same_desc": ("""CREATE TABLE dbo.k_same_desc (a integer NOT NULL, b integer NOT NULL, c integer NOT NULL);
ALTER TABLE dbo.k_same_desc ADD CONSTRAINT pk_k_same_desc PRIMARY KEY NONCLUSTERED (a);
CREATE INDEX ix_a ON dbo.k_same_desc (a DESC);""",
        {"pk_k_same_desc", "ix_a"}),
    "k_same_order": ("""CREATE TABLE dbo.k_same_order (a integer NOT NULL, b integer NOT NULL, c integer NOT NULL);
ALTER TABLE dbo.k_same_order ADD CONSTRAINT pk_k_same_order PRIMARY KEY NONCLUSTERED (a, b);
CREATE INDEX ix_ba ON dbo.k_same_order (b, a);""",
        {"pk_k_same_order", "ix_ba"}),
    "k_same_filtered": ("""CREATE TABLE dbo.k_same_filtered (a integer NOT NULL, b integer NOT NULL, c integer NOT NULL);
ALTER TABLE dbo.k_same_filtered ADD CONSTRAINT pk_k_same_filtered PRIMARY KEY NONCLUSTERED (a);
CREATE INDEX ix_a ON dbo.k_same_filtered (a) WHERE a > 0;""",
        {"pk_k_same_filtered", "ix_a"}),
    "k_same_unique": ("""CREATE TABLE dbo.k_same_unique (a integer NOT NULL, b integer NOT NULL, c integer NOT NULL);
ALTER TABLE dbo.k_same_unique ADD CONSTRAINT pk_k_same_unique PRIMARY KEY NONCLUSTERED (a);
CREATE UNIQUE INDEX ix_a ON dbo.k_same_unique (a);""",
        {"pk_k_same_unique", "ix_a"}),
    "k_same_disabled": ("""CREATE TABLE dbo.k_same_disabled (a integer NOT NULL, b integer NOT NULL, c integer NOT NULL);
ALTER TABLE dbo.k_same_disabled ADD CONSTRAINT pk_k_same_disabled PRIMARY KEY NONCLUSTERED (a);
CREATE INDEX ix_a ON dbo.k_same_disabled (a);
ALTER INDEX pk_k_same_disabled ON dbo.k_same_disabled DISABLE;""",
        {"ix_a"}),
    "k_same_clustered": ("""CREATE TABLE dbo.k_same_clustered (a integer NOT NULL, b integer NOT NULL, c integer NOT NULL);
ALTER TABLE dbo.k_same_clustered ADD CONSTRAINT pk_k_same_clustered PRIMARY KEY CLUSTERED (a);
CREATE INDEX ix_a ON dbo.k_same_clustered (a);""",
        {"pk_k_same_clustered", "ix_a"}),
    "k_same_partitioned": ("""CREATE TABLE dbo.k_same_partitioned (a integer NOT NULL, b integer NOT NULL, c integer NOT NULL);
ALTER TABLE dbo.k_same_partitioned ADD CONSTRAINT pk_k_same_partitioned PRIMARY KEY NONCLUSTERED (a, b) ON ps_d (b);
CREATE INDEX ix_ab ON dbo.k_same_partitioned (a, b) ON [PRIMARY];""",
        {"pk_k_same_partitioned", "ix_ab"}),
}

# One line per index: table|index|unique|disabled|clustered|key column ids|include column ids
INDEX_SNAPSHOT = """SET NOCOUNT ON;
SELECT
    'IX|' + t.name + '|' + i.name + '|' +
    CONVERT(varchar(1), i.is_unique) + '|' + CONVERT(varchar(1), i.is_disabled) + '|' +
    CASE WHEN i.type = 1 THEN '1' ELSE '0' END + '|' +
    ISNULL(STUFF((SELECT ',' + CONVERT(varchar(10), ic.column_id) FROM sys.index_columns AS ic
        WHERE ic.object_id = i.object_id AND ic.index_id = i.index_id AND ic.is_included_column = 0 AND ic.key_ordinal > 0
        ORDER BY ic.key_ordinal FOR XML PATH('')), 1, 1, ''), '') + '|' +
    ISNULL(STUFF((SELECT ',' + CONVERT(varchar(10), ic.column_id) FROM sys.index_columns AS ic
        WHERE ic.object_id = i.object_id AND ic.index_id = i.index_id AND ic.is_included_column = 1
        ORDER BY ic.column_id FOR XML PATH('')), 1, 1, ''), '')
FROM sys.indexes AS i
JOIN sys.tables AS t
  ON t.object_id = i.object_id
WHERE i.index_id > 0;
SELECT 'FK|' + CONVERT(varchar(10), COUNT_BIG(*)) FROM sys.foreign_keys AS f
WHERE f.is_disabled = 1 OR f.is_not_trusted = 1;"""


def run_dedupe_tests(server, password):
    results = []

    def assert_test(name, condition, detail=""):
        results.append({"group": "23-Dedupe", "name": name,
                        "passed": bool(condition), "detail": detail})

    drop = ("IF DB_ID(N'{0}') IS NOT NULL BEGIN ALTER DATABASE {0} SET SINGLE_USER "
            "WITH ROLLBACK IMMEDIATE; DROP DATABASE {0}; END;").format(DEDUPE_DB)
    wide = ":setvar SQLCMDMAXVARTYPEWIDTH 8000\n"
    procedure = ("EXECUTE %s @database_name = N'%s', @dedupe_only = 1;" % (PROC, DEDUPE_DB))

    def snapshot():
        out = run_text(server, password, wide + INDEX_SNAPSHOT, DEDUPE_DB)
        indexes = {}
        for line in out.splitlines():
            if line.startswith("IX|"):
                _, table, index, unique, disabled, clustered, keys, includes = line.strip().split("|")
                indexes.setdefault(table, {})[index] = {
                    "unique": unique == "1", "disabled": disabled == "1", "clustered": clustered == "1",
                    "keys": keys.split(","), "includes": set(filter(None, includes.split(",")))}
        return indexes, "FK|0" in out

    def covers(new, old, cluster_keys):
        return (new["keys"][:len(old["keys"])] == old["keys"]
                and old["includes"] <= set(new["keys"]) | new["includes"] | cluster_keys)

    try:
        out = run_text(server, password,
                       drop + "\nCREATE DATABASE %s;\nGO\nALTER DATABASE %s SET RECOVERY SIMPLE;"
                       % (DEDUPE_DB, DEDUPE_DB), "master")
        out += run_text(server, password,
                        "\nGO\n".join(ddl for ddl, _ in DEDUPE_TABLES.values()), DEDUPE_DB)
        errors = find_sql_errors(out)
        before, _ = snapshot()
        assert_test("23a: fixture builds", not errors and len(before) >= len(DEDUPE_TABLES),
                    "; ".join(errors[:3]))

        # The narrow index clears @min_reads and the primary key does not
        out = run_text(server, password,
                       "SELECT n = COUNT_BIG(*) FROM dbo.k_pk AS k WITH (INDEX (ix_a));\nGO\n"
                       + procedure.rstrip(";") + ", @table_name = N'k_pk', @min_reads = 1;", DEDUPE_DB)
        errors = find_sql_errors(out)
        found = find_rows(parse_output(out), index_name="ix_a")
        assert_test("23k: a primary key under @min_reads takes no index's place",
                    not errors and found and not any(r.get("script_type") == "DISABLE SCRIPT" for r in found),
                    "; ".join(errors[:3]))

        # The same for a primary key on the same keys, and for a table under the size filters
        for args in ("@min_reads = 1", "@min_rows = 1", "@min_size_gb = 1"):
            out = run_text(server, password,
                           "SELECT n = COUNT_BIG(*) FROM dbo.k_same_keys AS k WITH (INDEX (ix_ab));\nGO\n"
                           + procedure.rstrip(";") + ", @table_name = N'k_same_keys', %s;" % args, DEDUPE_DB)
            errors = find_sql_errors(out)
            assert_test("23o: no advice for an index on the primary key's keys with %s" % args,
                        not errors and "DISABLE;" not in out
                        and ("\tix_ab\t" in out) == (args == "@min_reads = 1"), "; ".join(errors[:3]))

        out = run_text(server, password, wide + procedure, DEDUPE_DB)
        errors = find_sql_errors(out)
        rows = parse_output(out)
        scripts = [r for r in rows if r.get("script", "NULL") not in ("", "NULL")
                   and r.get("script_type") != "Index Cleanup Scripts"]
        assert_test("23b: the procedure runs", scripts and not errors, "; ".join(errors[:3]))

        def superseded(table, index):
            return " ".join(r.get("superseded_info", "") for r in rows
                            if r.get("table_name") == table and r.get("index_name") == index)

        text = "SET QUOTED_IDENTIFIER ON;\nGO\n" + "\nGO\n".join(r["script"] for r in scripts)
        errors = find_sql_errors(run_text(server, password, text, DEDUPE_DB))
        assert_test("23c: every script runs", scripts and not errors, "; ".join(errors[:3]))

        after, keys_ok = snapshot()
        for table, (_, stay) in DEDUPE_TABLES.items():
            old = before.get(table, {})
            enabled = {n: i for n, i in after.get(table, {}).items() if not i["disabled"]}
            assert_test("23d: %s: one run leaves %s" % (table, ", ".join(sorted(stay))),
                        set(enabled) == stay, "enabled: %s" % ", ".join(sorted(enabled)))
            cluster_keys = {k for i in old.values() if i["clustered"] for k in i["keys"]}
            lost = [n for n, o in old.items() if not o["disabled"]
                    and (not any(covers(i, o, cluster_keys) for i in enabled.values())
                    or (o["unique"] and not any(i["unique"] and i["keys"] == o["keys"]
                                                for i in enabled.values())))]
            assert_test("23e: %s: no key, include or uniqueness is lost" % table,
                        old and not lost, "lost: %s" % ", ".join(sorted(lost)))

        assert_test("23f: the foreign keys stay enabled and trusted", keys_ok)

        text = superseded("d_uc_two", "ix_keep")
        assert_test("23g: \"Will replace constraint\" lists both constraints and nothing else",
                    "Will replace constraint uq_first, uq_second, Supersedes ix_sub" in text, text)
        text = superseded("d_uc_one", "ix_ab")
        assert_test("23h: \"Will replace constraint\" names the constraint, not a plain index",
                    "Will replace constraint uq_one, Supersedes ix_a" in text, text)
        for table, index in (("d_near_include", "z_ab"), ("d_near_keys", "z_ab")):
            text = superseded(table, index)
            assert_test("23i: %s: %s takes the place of s" % (table, index),
                        "Supersedes s" in text, text)

        for table, index, target in (("k_uc", "ix_a_1", "uq_k_uc"), ("k_uc", "ix_a_inc", "uq_k_uc"),
                                     ("k_pk", "ix_a", "pk_k_pk"), ("k_chain", "ix_a", "uq_k_chain"),
                                     ("k_chain", "ix_ab", "uq_k_chain"), ("k_twins", "ix_a", "uq_k_twins_1"),
                                     ("k_replaced", "ix_a", "ix_ab"), ("k_same_chain", "ix_a", "pk_k_same_chain"),
                                     ("k_same_wider", "ix_a", "ix_ab")):
            found = find_rows(rows, table_name=table, index_name=index, script_type="DISABLE SCRIPT")
            assert_test("23l: %s: %s is a Key Subset of %s" % (table, index, target),
                        len(found) == 1 and found[0].get("consolidation_rule") == "Key Subset"
                        and found[0].get("target_index_name") == target, str(found)[:300])
        for table, index, target in (("k_same_keys", "ix_ab", "pk_k_same_keys"), ("k_same_fk", "ix_a", "uq_k_same_fk"),
                                     ("k_same_cluster", "ix_a", "pk_k_same_cluster"),
                                     ("k_same_page", "ix_a_1", "pk_k_same_page"),
                                     ("k_same_page", "ix_a_2", "pk_k_same_page"),
                                     ("k_same_chain", "ix_ab", "pk_k_same_chain"),
                                     ("k_same_mixed", "ix_ab", "pk_k_same_mixed")):
            found = find_rows(rows, table_name=table, index_name=index, script_type="DISABLE SCRIPT")
            assert_test("23p: %s: %s is a Key Duplicate of %s" % (table, index, target),
                        len(found) == 1 and found[0].get("consolidation_rule") == "Key Duplicate"
                        and found[0].get("target_index_name") == target, str(found)[:300])

        # A primary key that is a target always has a row, and counts in the summary of its table
        for table, losers, expected in (
                ("k_pk", "ix_a", {"COMPRESSION SCRIPT"}),
                ("k_same_keys", "ix_ab", {"COMPRESSION SCRIPT"}),
                ("k_same_page", "ix_a_1, ix_a_2", {"KEPT"}),
                ("k_same_sparse", "ix_a", {"COMPRESSION INELIGIBLE", "KEPT"}),
                ("k_same_chain", "ix_a, ix_ab", {"COMPRESSION SCRIPT"}),
                ("k_same_mixed", "ix_ab", {"COMPRESSION SCRIPT - PARTITION"})):
            found = find_rows(rows, table_name=table, index_name="pk_" + table)
            assert_test("23q: the row of pk_%s names the indexes it supersedes" % table,
                        found and {r.get("script_type") for r in found} == expected
                        and all(r.get("superseded_info") == "Supersedes " + losers for r in found),
                        str([(r.get("script_type"), r.get("superseded_info")) for r in found]))
            line = next((x for x in out.splitlines()
                         if x.startswith("TABLE\t") and "\t%s\t" % table in x), "")
            gone = losers.count(",") + 1
            assert_test("23r: the summary of %s counts the primary key" % table,
                        "\t1\t%d\t%d\t0\t" % (gone + 1, gone) in line
                        and "\t%.1f%%\t" % (100.0 * gone / (gone + 1)) in line, line[:300])
        page = find_rows(rows, table_name="k_same_page", index_name="pk_k_same_page")
        assert_test("23s: a compressed primary key gets no script",
                    page and all(r.get("script") in ("", "NULL") for r in page), str(page)[:300])
        bare = find_rows(rows, table_name="k_same_missing", index_name="pk_k_same_missing")
        assert_test("23t: a primary key that replaces nothing supersedes nothing",
                    bare and all(r.get("superseded_info") == "N/A" for r in bare), str(bare)[:300])
        touched = [r["script"] for r in scripts
                   if r.get("script_type") in ("MERGE SCRIPT", "DISABLE SCRIPT", "DISABLE CONSTRAINT SCRIPT")
                   and re.search(r"\[(uq|pk)_k_\w+\]", r["script"])
                   and not re.search(r"DROP CONSTRAINT \[uq_k_(twins_2|replaced|replaces_a|same_replaces)\]", r["script"])]
        assert_test("23m: no script for a constraint that takes an index's place",
                    not touched, "; ".join(touched[:3]))
        text = superseded("k_uc", "uq_k_uc")
        assert_test("23n: the constraint names the indexes it supersedes",
                    "Supersedes ix_a_1, ix_a_2, ix_a_inc" in text, text)

        out = run_text(server, password, wide + procedure, DEDUPE_DB)
        errors = find_sql_errors(out)
        again = ["%s.%s" % (r.get("table_name"), r.get("index_name")) for r in parse_output(out)
                 if r.get("script_type") in ("MERGE SCRIPT", "DISABLE SCRIPT", "DISABLE CONSTRAINT SCRIPT")]
        assert_test("23j: a second run finds nothing", not errors and not again,
                    "; ".join(errors[:3] + again[:8]))
    finally:
        run_text(server, password, drop, "master")
    return results


# Group 27 runs in its own database: partitioned indexes, and indexes that a hint
# or a forced plan names.
PAIRS_DB = "ic_pairs_tests_%d" % os.getpid()


def pairs_fixture():
    """Each table is one case. Partition 1 of both schemes is on PRIMARY."""
    sql = [
        "CREATE PARTITION FUNCTION pf (integer) AS RANGE RIGHT FOR VALUES (10, 20);",
        "CREATE PARTITION SCHEME ps_one AS PARTITION pf ALL TO ([PRIMARY]);",
        "CREATE PARTITION SCHEME ps_two AS PARTITION pf ALL TO ([PRIMARY]);",
    ]
    partitioned = "(a integer NOT NULL, b integer NOT NULL, p integer NOT NULL, q integer NOT NULL%s) ON ps_one (p)"
    for table, extra, indexes in (
        ("p_aligned", "", ["ix_al ON dbo.p_aligned (a) ON ps_one (p)",
                           "ix_non ON dbo.p_aligned (a) ON [PRIMARY]"]),
        ("p_subset", "", ["ix_narrow ON dbo.p_subset (a) ON [PRIMARY]",
                          "ix_wide ON dbo.p_subset (a, b) ON ps_one (p)"]),
        ("p_column", "", ["ix_on_p ON dbo.p_column (a) ON ps_one (p)",
                          "ix_on_q ON dbo.p_column (a) ON ps_one (q)"]),
        ("p_scheme", "", ["ix_one ON dbo.p_scheme (a) ON ps_one (p)",
                          "ix_two ON dbo.p_scheme (a) ON ps_two (p)"]),
        ("p_same", "", ["ix_same_1 ON dbo.p_same (a) ON ps_one (p)",
                        "ix_same_2 ON dbo.p_same (a) ON ps_one (p)"]),
        ("p_uc_apart", ", CONSTRAINT uq_apart UNIQUE (a, p) ON [PRIMARY]",
         ["ix_uc_apart ON dbo.p_uc_apart (a, p) ON ps_one (p)"]),
        ("p_uc_same", ", CONSTRAINT uq_same UNIQUE (a, p) ON ps_one (p)",
         ["ix_uc_same ON dbo.p_uc_same (a, p) ON ps_one (p)"]),
    ):
        sql.append("CREATE TABLE dbo.%s %s;" % (table, partitioned % extra))
        sql += ["CREATE INDEX %s;" % ix for ix in indexes]

    sql += [
        "CREATE TABLE dbo.p_filegroup (a integer NOT NULL);",
        "CREATE INDEX ix_fg_primary ON dbo.p_filegroup (a) ON [PRIMARY];",
        "CREATE INDEX ix_fg_other ON dbo.p_filegroup (a) ON fg_other;",
    ]

    # Each hint table: the narrow index goes into the wider one
    for table, index in (("h_module", "ix_mod"), ("h_guide", "ix_pg"), ("h_forced", "ix_qs"),
                         ("h_control", "ix_ctl"), ("h_substring", "ix_s")):
        sql += [
            "CREATE TABLE dbo.%s (a integer NOT NULL, b integer NOT NULL);" % table,
            "CREATE INDEX %s ON dbo.%s (a);" % (index, table),
            "CREATE INDEX %s_wide ON dbo.%s (a, b);" % (index, table),
        ]
    sql += [
        "CREATE TABLE dbo.h_constraint (a integer NOT NULL, CONSTRAINT uq_hinted UNIQUE (a));",
        "CREATE INDEX ix_uc_target ON dbo.h_constraint (a);",
        "CREATE PROCEDURE dbo.usp_hint AS SELECT h.a FROM dbo.h_module AS h WITH (NOLOCK, INDEX (ix_mod)) WHERE h.a = 1;",
        "CREATE PROCEDURE dbo.usp_longer AS SELECT h.a FROM dbo.h_substring AS h WITH (INDEX = [ix_s_wide]) WHERE h.a = 1;",
        "CREATE VIEW dbo.v_constraint AS SELECT h.a FROM dbo.h_constraint AS h WITH (INDEX([uq_hinted]));",
        "CREATE PROCEDURE dbo.usp_hidden WITH ENCRYPTION AS SELECT h.a FROM dbo.h_control AS h WITH (INDEX(ix_ctl));",
        """EXECUTE sys.sp_create_plan_guide @name = N'pg_hint', @stmt = N'SELECT h.a FROM dbo.h_guide AS h WHERE h.a = 1;',
    @type = N'SQL', @module_or_batch = NULL, @params = NULL, @hints = N'OPTION (TABLE HINT (h, INDEX (ix_pg)))';""",
    ]
    return "\nGO\n".join(sql)


FORCE_PLAN = """SET NOCOUNT ON;
DECLARE @query_id bigint, @plan_id bigint, @tries integer = 0;
/* A new database can take a moment before Query Store captures */
WHILE @plan_id IS NULL AND @tries < 30
BEGIN
    SELECT h.a FROM dbo.h_forced AS h WITH (INDEX (ix_qs)) WHERE h.a = 1;
    EXECUTE sys.sp_query_store_flush_db;
    SELECT TOP (1) @query_id = q.query_id, @plan_id = p.plan_id
    FROM sys.query_store_query_text AS t
    JOIN sys.query_store_query AS q ON q.query_text_id = t.query_text_id
    JOIN sys.query_store_plan AS p ON p.query_id = q.query_id
    WHERE t.query_sql_text LIKE N'SELECT h.a FROM dbo.h[_]forced%';
    IF @plan_id IS NULL WAITFOR DELAY '00:00:01';
    SET @tries += 1;
END;
EXECUTE sys.sp_query_store_force_plan @query_id, @plan_id;
SELECT CONCAT('FORCED|', @query_id);"""


def run_pairs_tests(server, password):
    results = []

    def assert_test(name, condition, detail=""):
        results.append({"group": "27-Pairs", "name": name,
                        "passed": bool(condition), "detail": detail})

    drop = ("IF DB_ID(N'{0}') IS NOT NULL BEGIN ALTER DATABASE {0} SET SINGLE_USER "
            "WITH ROLLBACK IMMEDIATE; DROP DATABASE {0}; END;").format(PAIRS_DB)
    wide = ":setvar SQLCMDMAXVARTYPEWIDTH 8000\n"
    procedure = ("EXECUTE %s @database_name = N'%s', @dedupe_only = 1;" % (PROC, PAIRS_DB))

    try:
        out = run_text(server, password, drop + """
CREATE DATABASE {0};
GO
ALTER DATABASE {0} SET RECOVERY SIMPLE;
ALTER DATABASE {0} SET QUERY_STORE = ON;
ALTER DATABASE {0} SET QUERY_STORE (OPERATION_MODE = READ_WRITE, QUERY_CAPTURE_MODE = ALL);
ALTER DATABASE {0} ADD FILEGROUP fg_other;
DECLARE @sql nvarchar(max) =
    N'ALTER DATABASE {0} ADD FILE (NAME = N''{0}_other'', FILENAME = N''' +
    CONVERT(nvarchar(4000), SERVERPROPERTY('InstanceDefaultDataPath')) +
    N'{0}_other.ndf'') TO FILEGROUP fg_other;';
EXECUTE (@sql);""".format(PAIRS_DB), "master")
        out += run_text(server, password, "SET QUOTED_IDENTIFIER ON;\nGO\n" + pairs_fixture(), PAIRS_DB)
        forced = run_text(server, password, FORCE_PLAN, PAIRS_DB)
        match = re.search(r"FORCED\|(\d+)", forced)
        query_id = match.group(1) if match else "(none)"
        errors = find_sql_errors(out + forced)
        assert_test("27a: fixture builds", not errors and match, "; ".join(errors[:3]))

        out = run_text(server, password, wide + procedure, PAIRS_DB)
        errors = find_sql_errors(out)
        rows = parse_output(out)
        disables = [r for r in rows
                    if r.get("script_type") in ("DISABLE SCRIPT", "DISABLE CONSTRAINT SCRIPT")]
        assert_test("27b: the procedure runs", disables and not errors, "; ".join(errors[:3]))

        def gone(table):
            return sorted(r["index_name"] for r in disables if r["table_name"] == table)

        for label, table in (("aligned and nonaligned are not duplicates", "p_aligned"),
                             ("a nonaligned key subset of an aligned index stays", "p_subset"),
                             ("different partitioning columns are not duplicates", "p_column"),
                             ("different partition schemes are not duplicates", "p_scheme"),
                             ("a partitioned index does not replace a constraint elsewhere", "p_uc_apart")):
            assert_test("27c: " + label, disables and not gone(table), ", ".join(gone(table)))
        for label, table in (("same scheme and column are still paired", "p_same"),
                             ("two plain filegroups are still paired", "p_filegroup"),
                             ("an aligned index still replaces an aligned constraint", "p_uc_same")):
            assert_test("27d: " + label, len(gone(table)) == 1, ", ".join(gone(table)))

        def info(table, index):
            return " ".join(r.get("additional_info", "") for r in disables
                            if r["table_name"] == table and r["index_name"] == index)

        for label, table, index, expected in (
                ("a module hint", "h_module", "ix_mod", "module [dbo].[usp_hint]"),
                ("a plan guide hint", "h_guide", "ix_pg", "plan guide [pg_hint]"),
                ("a forced plan", "h_forced", "ix_qs", "Query Store query id %s." % query_id),
                ("a hint on a dropped constraint", "h_constraint", "uq_hinted", "module [dbo].[v_constraint]")):
            text = info(table, index)
            assert_test("27e: %s is warned about" % label,
                        "WARNING" in text and expected in text, text)
        for label, table, index in (("an index nothing names", "h_control", "ix_ctl"),
                                    ("a name inside a longer hinted name", "h_substring", "ix_s")):
            text = info(table, index)
            assert_test("27f: %s has no warning" % label,
                        index in gone(table) and "WARNING" not in text, text)

        scripts = [r for r in rows if r.get("script", "NULL") not in ("", "NULL")
                   and r.get("script_type") != "Index Cleanup Scripts"]
        text = "SET QUOTED_IDENTIFIER ON;\nGO\n" + "\nGO\n".join(r["script"] for r in scripts)
        errors = find_sql_errors(run_text(server, password, text, PAIRS_DB))
        assert_test("27g: every script runs", scripts and not errors, "; ".join(errors[:3]))

        out = run_text(server, password, """SET QUOTED_IDENTIFIER ON;
GO
CREATE TABLE dbo.stage (a integer NOT NULL, b integer NOT NULL, p integer NOT NULL, q integer NOT NULL);
CREATE UNIQUE INDEX ix_stage ON dbo.stage (a, p);
ALTER TABLE dbo.p_uc_same SWITCH PARTITION 1 TO dbo.stage;""", PAIRS_DB)
        errors = find_sql_errors(out)
        assert_test("27h: a partition still switches out after the scripts", not errors,
                    "; ".join(errors[:3]))
    finally:
        run_text(server, password, drop, "master")
    return results


# Group 28 runs in its own case sensitive database: how a hint can be written.
HINTS_DB = "ic_hints_tests_%d" % os.getpid()

# (label, index name, hint, a warning is expected). {i} is the index name in
# brackets and {w} the wide index of the same table. A text that starts with
# AS is the whole module body, {t} is the table.
HINT_CASES = (
    ("second name in a list", "ix01", "INDEX({w},ix01)", True),
    ("equals", "ix02", "INDEX = ix02", True),
    # SQL Server refuses this form when it runs, so it is only in a string
    ("equals and parentheses", "ix03", "AS SELECT s = N'SELECT h.a FROM {t} AS h WITH (NOLOCK, INDEX = ( ix03 ))';", True),
    ("two hints with equals", "ix04", "INDEX = {w}, INDEX=ix04", True),
    ("a space in brackets", "ix 05", "INDEX ([ix 05])", True),
    ("double quotes", "ix 06", 'INDEX ("ix 06")', True),
    ("a doubled quote in double quotes", 'ix"07', 'INDEX ("ix""07")', True),
    ("a closing bracket in the name", "ix]08", "INDEX({i})", True),
    ("a name that ends in a closing bracket", "ix09]", "INDEX({i}, {w})", True),
    ("an opening bracket in the name", "[ix10", "INDEX = {i}", True),
    ("punctuation in the name", "ix),(=.11", "INDEX({w}, {i})", True),
    ("Unicode in the name", "ix\u0416\u0434\u4e2d12", "INDEX({i})", True),
    ("Unicode without brackets", "ix\u0416\u043413", "INDEX(ix\u0416\u043413)", True),
    ("FORCESEEK", "ix14", "FORCESEEK (ix14 (a))", True),
    ("FORCESEEK in brackets", "ix (15", "FORCESEEK({i}(a))", True),
    ("tabs and line breaks", "ix16", "INDEX\t\r\n(\r\n\tix16\r\n\t)", True),
    ("lower case", "Ix17", "index(Ix17)", True),
    ("a no-break space", "ix18", "INDEX\u00a0(\u00a0ix18\u00a0)", True),
    ("a comment before the parenthesis", "ix19", "INDEX /* one */ -- two\n (ix19)", True),
    ("a comment before the name", "ix20", "INDEX (/* one */ ix20)", True),
    ("a comment after the name", "ix21", "INDEX (ix21 -- one\n)", True),
    ("very many blanks", "ix22", "INDEX (" + " " * 4100 + "ix22)", True),
    ("dynamic SQL", "ix 23", "AS EXECUTE (N'SELECT h.a FROM {t} AS h WITH (INDEX({i}));');", True),
    ("an apostrophe in dynamic SQL", "ix'24",
     "AS EXECUTE (N'SELECT h.a FROM {t} AS h WITH (INDEX([ix''24]));');", True),
    ("dynamic SQL that adds the name", "ix25",
     "AS DECLARE @s nvarchar(max) = N'SELECT h.a FROM {t} AS h WITH (INDEX(' + QUOTENAME(N'ix25') + N'));'; EXECUTE (@s);", True),
    ("dynamic SQL that adds a variable in brackets", "ix26",
     "AS DECLARE @i sysname = N'ix26', @s nvarchar(max); SET @s = N'SELECT h.a FROM {t} AS h WITH (INDEX = [' + @i + N']);'; EXECUTE (@s);", True),
    ("a placeholder in dynamic SQL", "ix27",
     "AS DECLARE @s nvarchar(max) = REPLACE(N'SELECT h.a FROM {t} AS h WITH (INDEX(@@i));', N'@@i', N'ix27'); EXECUTE (@s);", True),
    ("the last of several hints", "ix28",
     "AS SELECT h.a FROM {t} AS h WITH (INDEX({w})); SELECT CHARINDEX(N'a', N'b'); SELECT h.a FROM {t} AS h WITH (INDEX(ix28));", True),
    ("a name elsewhere in a hinted module", "ix29",
     "AS SELECT n = N'ix29'; SELECT h.a FROM {t} AS h WITH (INDEX({w})); /* ix29 */", False),
    ("a name in a module that only has CHARINDEX", "ix30", "AS SELECT n = CHARINDEX(N'ix30', N'a');", False),
    # The name is 3,802 to 3,999 characters into the module, where one piece of text ends
    ("a name that is added far into a module", "ix33",
     "AS " + " " * 3700 + "DECLARE @s nvarchar(max) = N'SELECT h.a FROM {t} AS h WITH (INDEX(' + QUOTENAME(N'ix33') + N'));'; EXECUTE (@s);", True),
    ("an index id with the name in a comment", "ix34",
     "AS SELECT h.a FROM {t} AS h WITH (INDEX(2)) WHERE h.a = 1; /* ix34 */", True),
    ("a plain word that REPLACE swaps for the name", "ix35",
     "AS DECLARE @s nvarchar(max) = REPLACE(N'SELECT h.a FROM {t} AS h WITH (INDEX(MY_INDEX));', N'MY_INDEX', N'ix35'); EXECUTE (@s);", True),
    ("a name elsewhere in a hinted module with REPLACE", "ix36",
     "AS SELECT n = REPLACE(N'ix36', N'a', N'b'); SELECT h.a FROM {t} AS h WITH (INDEX({w}));", False),
    ("a longer hinted name", "ix31", "INDEX({w})", False),
    ("a column of FORCESEEK", "b", "FORCESEEK({w}(a, b))", False),
)

# Indexes that a plan names: a plan guide with USE PLAN, and forced plans
HINT_PLANS = (
    ("USE PLAN in a plan guide", "ix&']50", "guide", "h.a"),
    ("xml escapes in a forced plan", "ix&<51>\"]", "force", "h.a"),
    ("a forced plan nested too deeply for xml", "ix52", "force", "ABS(" * 150 + "h.a" + ")" * 150),
    ("an apostrophe in a forced plan", "ix'54", "force", "h.a"),
)


def hints_fixture():
    sql = []

    def table(number, index):
        name = "dbo.c%02d" % number
        wide = "ix%02d_wide" % number
        quoted = "[" + index.replace("]", "]]") + "]"
        sql.extend(["CREATE TABLE %s (a integer NOT NULL, b integer NOT NULL);" % name,
                    "CREATE INDEX %s ON %s (a);" % (quoted, name),
                    "CREATE INDEX %s ON %s (a, b);" % (wide, name)])
        return name, wide, quoted

    for number, (_, index, hint, _) in enumerate(HINT_CASES, 1):
        name, wide, quoted = table(number, index)
        if not hint.startswith("AS "):
            hint = "AS SELECT h.a FROM {t} AS h WITH (" + hint + ") WHERE h.a = 1;"
        for old, new in (("{t}", name), ("{w}", wide), ("{i}", quoted)):
            hint = hint.replace(old, new)
        sql.append("CREATE PROCEDURE dbo.usp%02d %s" % (number, hint))

    for number, (_, index, kind, column) in enumerate(HINT_PLANS, 50):
        name, wide, quoted = table(number, index)
        query = "SELECT x = %s FROM %s AS h WITH (INDEX(%s)) WHERE h.b = 1;" % (column, name, quoted)
        sql.append("""DECLARE @query nvarchar(max) = N'%s', @query_id bigint, @plan_id bigint, @plan nvarchar(max), @tries integer = 0;
WHILE @plan_id IS NULL AND @tries < 30
BEGIN
    EXECUTE sys.sp_executesql @query;
    EXECUTE sys.sp_query_store_flush_db;
    SELECT TOP (1) @query_id = q.query_id, @plan_id = p.plan_id, @plan = p.query_plan
    FROM sys.query_store_query_text AS t
    JOIN sys.query_store_query AS q ON q.query_text_id = t.query_text_id
    JOIN sys.query_store_plan AS p ON p.query_id = q.query_id
    WHERE t.query_sql_text LIKE N'SELECT x = %%FROM %s AS h%%';
    IF @plan_id IS NULL WAITFOR DELAY '00:00:01';
    SET @tries += 1;
END;
SELECT CONCAT('PLAN%d|', CASE WHEN TRY_CONVERT(xml, @plan) IS NULL THEN 'deep' ELSE 'xml' END);
%s""" % (query.replace("'", "''"), name, number,
         "EXECUTE sys.sp_query_store_force_plan @query_id, @plan_id;" if kind == "force" else
         """SET @plan = N'OPTION (USE PLAN N''' + REPLACE(@plan, N'''', N'''''') + N''')';
SET @query = N'SELECT h.a FROM %s AS h WHERE h.b = 1;';
EXECUTE sys.sp_create_plan_guide @name = N'pg_plan', @stmt = @query, @type = N'SQL',
    @module_or_batch = NULL, @params = NULL, @hints = @plan;""" % name))
    return "\nGO\n".join(sql)


def run_hint_tests(server, password, procedure=None):
    results = []

    def assert_test(name, condition, detail=""):
        results.append({"group": "28-Hints", "name": name,
                        "passed": bool(condition), "detail": detail})

    drop = ("IF DB_ID(N'{0}') IS NOT NULL BEGIN ALTER DATABASE {0} SET SINGLE_USER "
            "WITH ROLLBACK IMMEDIATE; DROP DATABASE {0}; END;").format(HINTS_DB)
    try:
        out = run_text(server, password, drop + """
CREATE DATABASE {0} COLLATE Latin1_General_100_CS_AS;
GO
ALTER DATABASE {0} SET RECOVERY SIMPLE;
ALTER DATABASE {0} SET QUERY_STORE = ON;
ALTER DATABASE {0} SET QUERY_STORE (OPERATION_MODE = READ_WRITE, QUERY_CAPTURE_MODE = ALL);""".format(HINTS_DB),
                       "master")
        out += run_text(server, password, "SET QUOTED_IDENTIFIER ON;\nGO\n" + hints_fixture(), HINTS_DB)
        errors = re.findall(r"Msg \d+, Level 1[5-9][^\n]*", out)
        assert_test("28a: fixture builds", not errors and "PLAN50|xml" in out and "PLAN52|deep" in out,
                    "; ".join(errors[:3]) or str(re.findall(r"PLAN\d+\|\w+", out)))

        out = run_text(server, password, ":setvar SQLCMDMAXVARTYPEWIDTH 8000\n"
                       "EXECUTE %s @database_name = N'%s', @dedupe_only = 1;" % (procedure or PROC, HINTS_DB),
                       HINTS_DB)
        errors = find_sql_errors(out)
        info = {r["table_name"]: r.get("additional_info", "") for r in parse_output(out)
                if r.get("script_type") == "DISABLE SCRIPT"}
        assert_test("28b: the procedure runs and disables each narrow index",
                    len(info) == len(HINT_CASES) + len(HINT_PLANS) and not errors,
                    "%d rows; %s" % (len(info), "; ".join(errors[:3])))
        for number, (label, _, _, expected) in enumerate(HINT_CASES, 1):
            text = info.get("c%02d" % number)
            assert_test("28c: %s: %s" % (label, "a warning" if expected else "no warning"),
                        text is not None and expected == ("module [dbo].[usp%02d]" % number in text)
                        and expected == ("WARNING" in text), text)
        for number, (label, _, kind, _) in enumerate(HINT_PLANS, 50):
            text = info.get("c%02d" % number) or ""
            assert_test("28d: %s: a warning" % label,
                        ("plan guide [pg_plan]" if kind == "guide" else "forced plan of Query Store") in text, text)
    finally:
        run_text(server, password, drop, "master")
    return results


# Group 24 runs a copy of the procedure that sees an old server and database.
# Tables named new_* keep their real age and mid_* are 10 days old. Indexes on
# oldstats_* tables have old statistics.
AGED_DB = "ic_aged_tests_%d" % os.getpid()


def aged_copy(name, old_numbers=False):
    """The procedure from the source file under another name, with its ages moved
    back. old_numbers also moves the oldest recorded use back."""
    with open(os.path.join(HERE, "..", "sp_IndexCleanup.sql"), encoding="utf-8-sig") as f:
        text = f.read()

    def replace(old, new, expected):
        nonlocal text
        found = text.count(old)
        if found != expected:
            raise RuntimeError("Group 24: found %r %d times, expected %d" % (old, found, expected))
        text = text.replace(old, new)

    alter = "ALTER PROCEDURE\n    dbo.sp_IndexCleanup\n"
    replace(alter, "CREATE OR ALTER PROCEDURE\n    dbo.%s\n" % name, 1)
    text = text[text.index("CREATE OR ALTER PROCEDURE\n    dbo.%s\n" % name):]
    replace("osi.sqlserver_start_time", "DATEADD(DAY, -30, SYSDATETIME())", 2)
    replace("create_date = sd.create_date,", "create_date = DATEADD(DAY, -30, sd.create_date),", 1)
    replace("DATEDIFF(SECOND, o.create_date, SYSDATETIME())",
            "DATEDIFF(SECOND, DATEADD(DAY, CASE WHEN o.name LIKE N''new[_]%'' THEN 0 "
            "WHEN o.name LIKE N''mid[_]%'' THEN -10 ELSE -30 END, o.create_date), SYSDATETIME())", 1)
    replace("STATS_DATE(i.object_id, i.index_id)",
            "DATEADD(DAY, CASE WHEN o.name LIKE N''oldstats[_]%'' THEN -30 ELSE 0 END, "
            "STATS_DATE(i.object_id, i.index_id))", 1)
    if old_numbers:
        replace("MIN(v.last_use)", "DATEADD(DAY, -30, MIN(v.last_use))", 1)
    return "SET ANSI_NULLS ON;\nSET QUOTED_IDENTIFIER ON;\nGO\n" + text


def aged_table(name, *indexes):
    sql = ["CREATE TABLE dbo.%s (id integer IDENTITY PRIMARY KEY, a integer NOT NULL, "
           "b integer NOT NULL, c integer NOT NULL);" % name,
           "INSERT INTO dbo.%s (a, b, c) SELECT TOP (1000) ac.column_id, 1, 1 "
           "FROM sys.all_columns AS ac;" % name]
    sql += ["CREATE INDEX %s ON dbo.%s %s;" % (i, name, d) for i, d in indexes]
    return "\n".join(sql)


def aged_read(table, index):
    return "SELECT n = COUNT_BIG(*) FROM dbo.%s WITH (INDEX(%s)) WHERE a = 1;" % (table, index)


def aged_write(table):
    return "INSERT INTO dbo.%s (a, b, c) VALUES (1, 1, 1);" % table


def run_aged_tests(server, password):
    results = []

    def assert_test(name, condition, detail=""):
        results.append({"group": "24-Usage-Age", "name": name,
                        "passed": bool(condition), "detail": detail})

    def sql(text):
        out = run_text(server, password, "SET QUOTED_IDENTIFIER ON;\nGO\n" + text, AGED_DB)
        errors = find_sql_errors(out)
        if errors:
            raise RuntimeError("Group 24: " + "; ".join(errors[:3]))
        return out

    def run(proc="ic_aged_proc"):
        out = sql("EXECUTE dbo.%s @database_name = N'%s';" % (proc, AGED_DB))
        return parse_output(out), out

    def of(rows, table, kind, index=None):
        return [r for r in rows if r.get("table_name") == table and r.get("script_type") == kind
                and (index is None or r.get("index_name") == index)]

    def unused(rows, table):
        return [r.get("consolidation_rule", "") for r in of(rows, table, "DISABLE SCRIPT")
                if r.get("consolidation_rule", "").startswith("Unused Index")]

    def database_note(out):
        return any("may have been emptied" in line and AGED_DB in line for line in out.split("\n"))

    drop = ("IF DB_ID(N'{0}') IS NOT NULL BEGIN ALTER DATABASE {0} SET SINGLE_USER "
            "WITH ROLLBACK IMMEDIATE; DROP DATABASE {0}; END;").format(AGED_DB)
    try:
        run_text(server, password, drop + "\nCREATE DATABASE %s;" % AGED_DB, "master")
        sql(aged_copy("ic_aged_proc"))
        sql(aged_copy("ic_aged_oldnumbers", old_numbers=True))
        sql("\nGO\n".join([
            aged_table("new_t", ("new_i", "(a)")),
            aged_table("new_dupe", ("d1", "(a) INCLUDE (b)"), ("d2", "(a) INCLUDE (c)")),
            aged_table("mid_t", ("mid_i", "(a)")),
            aged_table("late_t", ("late_i", "(a)")),
            aged_table("oldstats_t", ("old_i", "(a)")),
            aged_table("stats_t", ("stats_i", "(a)")),
            aged_table("merge_t", ("m1", "(a) INCLUDE (b)"), ("m2", "(a) INCLUDE (c)")),
        ]))
        sql("\n".join([aged_write("mid_t"), aged_write("stats_t"),
                       "UPDATE STATISTICS dbo.stats_t stats_i;",
                       aged_read("merge_t", "m1"), aged_read("merge_t", "m2")]))

        rows, out = run()
        assert_test("24a: an index on a new table is not called unused",
                    not unused(rows, "new_t"), str(unused(rows, "new_t")))
        assert_test("24b: duplicate indexes on a new table are still merged",
                    of(rows, "new_dupe", "MERGE SCRIPT") and of(rows, "new_dupe", "DISABLE SCRIPT"))
        assert_test("24c: a table of 10 days carries the table age warning",
                    any("Table < 14 days" in r for r in unused(rows, "mid_t")), str(unused(rows, "mid_t")))
        assert_test("24d: an index built lately with no usage row is not called unused",
                    not unused(rows, "late_t"), str(unused(rows, "late_t")))
        assert_test("24e: a recent oldest use puts a warning on the DATABASE row", database_note(out))

        merge = of(rows, "merge_t", "MERGE SCRIPT")
        disable = of(rows, "merge_t", "DISABLE SCRIPT")
        assert_test("24f: the MERGE script row says that it empties the usage numbers",
                    merge and "empties the usage numbers" in merge[0].get("additional_info", ""))
        assert_test("24g: the first run merges and disables",
                    len(merge) == 1 and len(disable) == 1,
                    "%d merge, %d disable" % (len(merge), len(disable)))

        rows_old, out_old = run("ic_aged_oldnumbers")
        assert_test("24h: an old unused index gets its DISABLE with no warning",
                    unused(rows_old, "oldstats_t") == ["Unused Index"], str(unused(rows_old, "oldstats_t")))
        assert_test("24i: new statistics alone do not skip an old unused index",
                    unused(rows_old, "stats_t") == ["Unused Index"], str(unused(rows_old, "stats_t")))
        assert_test("24j: old usage numbers put no warning on the DATABASE row",
                    not database_note(out_old))

        if len(merge) == 1 and len(disable) == 1:
            sql(merge[0]["script"] + "\n" + disable[0]["script"])
            merged = merge[0]["index_name"]
            rows, out = run()
            found = [r for r in of(rows, "merge_t", "DISABLE SCRIPT", merged)]
            assert_test("24k: the merged index is not called unused on the second run",
                        not found, "%d disable" % len(found))
            sql(aged_write("merge_t"))
            rows, out = run()
            found = [r for r in of(rows, "merge_t", "DISABLE SCRIPT", merged)]
            assert_test("24l: nor after writes give it a usage row", not found, "%d disable" % len(found))

        # Each of these empties the usage numbers of a database whose window stays long
        for test, change, after, expected in (
                ("24m: READ_COMMITTED_SNAPSHOT on",
                 "ALTER DATABASE {0} SET READ_COMMITTED_SNAPSHOT ON WITH ROLLBACK IMMEDIATE;",
                 "", ". No use of a user table is recorded, so the usage numbers"),
                ("24n: READ_ONLY then READ_WRITE",
                 "ALTER DATABASE {0} SET READ_ONLY WITH ROLLBACK IMMEDIATE;\n"
                 "ALTER DATABASE {0} SET READ_WRITE WITH ROLLBACK IMMEDIATE;",
                 aged_write("stats_t"), "Oldest use recorded is")):
            sql(aged_read("oldstats_t", "old_i"))
            run_text(server, password, change.format(AGED_DB), "master")
            if after:
                sql(after)
            rows, out = run()
            assert_test(test + " warns on the Unused Index row",
                        any("may have been emptied" in r for r in unused(rows, "oldstats_t")),
                        str(unused(rows, "oldstats_t")))
            assert_test(test + " warns on the DATABASE row",
                        database_note(out) and expected in out)
    finally:
        run_text(server, password, drop, "master")
    return results


# Group 29 runs in its own case-sensitive database, with names that differ by case
# only. A case-insensitive server is where the procedure could mix them up.
NAMES_DB = "ic_names_tests_%d" % os.getpid()

NAMES_FIXTURE = """
CREATE TABLE dbo.inc (id integer IDENTITY PRIMARY KEY, a integer NOT NULL, Payload integer NOT NULL, payload integer NOT NULL);
CREATE INDEX i1 ON dbo.inc (a) INCLUDE (Payload);
CREATE INDEX i2 ON dbo.inc (a) INCLUDE (payload);
GO
CREATE TABLE dbo.uqs (id integer IDENTITY PRIMARY KEY, a integer NOT NULL, b integer NOT NULL,
    CONSTRAINT UQ_A UNIQUE (a), CONSTRAINT UQ_B UNIQUE (b));
CREATE INDEX [ix] ON dbo.uqs (a);
CREATE INDEX [IX] ON dbo.uqs (b);
GO
CREATE TABLE dbo.skips (id integer IDENTITY PRIMARY KEY, a integer NOT NULL, b integer NOT NULL, c integer NOT NULL);
CREATE UNIQUE INDEX [ix] ON dbo.skips (a);
CREATE TABLE dbo.skips_child (id integer IDENTITY PRIMARY KEY, a integer NOT NULL REFERENCES dbo.skips (a));
CREATE UNIQUE INDEX ix_skips_a ON dbo.skips (a) WITH (IGNORE_DUP_KEY = ON);
CREATE UNIQUE INDEX [IX] ON dbo.skips (b);
CREATE INDEX ix_b_c ON dbo.skips (b) INCLUDE (c);
GO
CREATE TABLE dbo.Sales (id integer IDENTITY PRIMARY KEY, a integer NOT NULL, b integer NOT NULL, c integer NOT NULL, d integer NOT NULL);
CREATE TABLE dbo.sales (id integer IDENTITY PRIMARY KEY, a integer NOT NULL, b integer NOT NULL, c integer NOT NULL, d integer NOT NULL);
CREATE INDEX ix_current ON dbo.Sales (a) INCLUDE (b, c);
CREATE INDEX ix_old_1 ON dbo.Sales (a) INCLUDE (d);
CREATE INDEX ix_current ON dbo.sales (a) INCLUDE (c, d);
CREATE INDEX ix_old_2 ON dbo.sales (a) INCLUDE (b);
GO
CREATE TABLE dbo.Twin (id integer IDENTITY PRIMARY KEY, a integer NOT NULL, b integer NOT NULL, c integer NOT NULL);
CREATE TABLE dbo.twin (id integer IDENTITY PRIMARY KEY, a integer NOT NULL, b integer NOT NULL, c integer NOT NULL);
CREATE INDEX ix_1 ON dbo.Twin (a, b);
CREATE INDEX ix_2 ON dbo.Twin (a) INCLUDE (c);
CREATE INDEX ix_1 ON dbo.twin (a, b);
CREATE INDEX ix_2 ON dbo.twin (a) INCLUDE (c);
GO
CREATE TABLE dbo.same (id integer IDENTITY PRIMARY KEY, a integer NOT NULL,
    CONSTRAINT UQ_S UNIQUE (a), CONSTRAINT uq_s UNIQUE (a));
GO
CREATE TABLE dbo.flips (id integer IDENTITY PRIMARY KEY, a integer NOT NULL);
CREATE UNIQUE INDEX [ix] ON dbo.flips (a);
CREATE UNIQUE INDEX [IX] ON dbo.flips (a);
GO
CREATE TABLE dbo.turned (id integer IDENTITY PRIMARY KEY, a integer NOT NULL, b integer NOT NULL, c integer NOT NULL);
CREATE INDEX [ix] ON dbo.turned (a, b, c);
CREATE INDEX [IX] ON dbo.turned (a, c, b);
GO
CREATE TABLE dbo.filters (id integer IDENTITY PRIMARY KEY, a integer NOT NULL, Payload integer NOT NULL, payload integer NOT NULL);
CREATE INDEX ix_f ON dbo.filters (a) INCLUDE (Payload) WHERE Payload = 1;
CREATE INDEX ix_missing ON dbo.filters (id, a) WHERE Payload = 1;
"""


def run_name_tests(server, password):
    results = []

    def assert_test(name, condition, detail=""):
        results.append({"group": "29-Names", "name": name,
                        "passed": bool(condition), "detail": detail})

    drop = ("IF DB_ID(N'{0}') IS NOT NULL BEGIN ALTER DATABASE {0} SET SINGLE_USER "
            "WITH ROLLBACK IMMEDIATE; DROP DATABASE {0}; END;").format(NAMES_DB)
    wide = ":setvar SQLCMDMAXVARTYPEWIDTH 8000\n"

    def snapshot(text):
        """table -> index -> what it enforces and carries, from INDEX_SNAPSHOT lines"""
        tables = {}
        for line in text.splitlines():
            if line.startswith("IX|"):
                _, table, index, unique, disabled, clustered, keys, includes = line.strip().split("|")
                if disabled == "0":
                    tables.setdefault(table, {})[index] = (
                        unique == "1", keys.split(","),
                        set(keys.split(",")) | set(filter(None, includes.split(","))))
        return tables

    try:
        out = run_text(server, password,
                       drop + "\nCREATE DATABASE %s COLLATE SQL_Latin1_General_CP1_CS_AS;" % NAMES_DB, "master")
        out += run_text(server, password, NAMES_FIXTURE, NAMES_DB)
        errors = find_sql_errors(out)
        before = snapshot(run_text(server, password, wide + INDEX_SNAPSHOT, NAMES_DB))
        assert_test("29a: fixture builds", not errors and len(before) == 12,
                    "%d tables; %s" % (len(before), "; ".join(errors[:3])))

        out = run_text(server, password,
                       wide + "EXECUTE %s @database_name = N'%s', @dedupe_only = 1;" % (PROC, NAMES_DB), "master")
        errors = find_sql_errors(out)
        rows = parse_output(out)
        findings = parse_findings(out)
        scripts = [r for r in rows if r.get("script", "").startswith(("SET ", "CREATE ", "ALTER "))]
        assert_test("29b: the procedure runs", rows and not errors, "; ".join(errors[:3]))

        # The scripts of each table run in a transaction of their own, which rolls back
        skip = ("SELECT 'SKIP|' + i.name FROM sys.indexes AS i WHERE i.object_id = OBJECT_ID(N'dbo.skips')"
                " AND i.ignore_dup_key = 1 AND i.is_disabled = 0;")
        out = run_text(server, password, wide + "\nGO\n".join(
            part for table in sorted(before) for part in
            ["PRINT 'TABLE|%s';\nBEGIN TRANSACTION;" % table]
            + [r["script"] for r in scripts if r["table_name"] == table]
            + [INDEX_SNAPSHOT, skip, "IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;"]), NAMES_DB)
        errors = find_sql_errors(out)
        parts = {part.split("\n", 1)[0].strip(): part for part in out.split("TABLE|")[1:]}
        after = {table: snapshot(parts.get(table, "")).get(table, {}) for table in before}
        assert_test("29c: every script runs", scripts and not errors,
                    "%d scripts; %s" % (len(scripts), "; ".join(errors[:3])))

        for table in sorted(before):
            lost = []
            for name, (unique, keys, columns) in before[table].items():
                kept = after[table].values()
                if not any(k[:len(keys)] == keys and columns <= c for _, k, c in kept):
                    lost.append("%s: columns" % name)
                if unique and not any(u and set(k) <= set(keys) for u, k, _ in kept):
                    lost.append("%s: uniqueness" % name)
            assert_test("29d: %s: every column and unique rule is still covered" % table,
                        after[table] and not lost, "; ".join(lost))

        gone = {t: sorted(set(before[t]) - set(after[t])) for t in before}
        assert_test("29e: duplicates still go",
                    all(len(gone[t]) == n for t, n in
                        (("inc", 1), ("uqs", 2), ("Sales", 1), ("sales", 1), ("Twin", 1), ("twin", 1),
                         ("same", 1), ("flips", 1))), str(gone))
        skips = sorted(line.strip()[5:] for line in parts.get("skips", "").splitlines()
                       if line.startswith("SKIP|"))
        assert_test("29f: IGNORE_DUP_KEY goes to the index on the same key only", skips == ["ix"], str(skips))

        # Each row shows the definition of its own index
        wrong = [(r["table_name"], r["index_name"]) for r in rows
                 if r.get("original_index_definition", "").startswith(("CREATE", "ALTER"))
                 and not all("[%s]" % r[c] in r["original_index_definition"] for c in ("table_name", "index_name"))]
        assert_test("29g: every row has its own definition", not wrong, str(wrong[:5]))
        seen = [(r["table_name"], r["index_name"], r["script_type"], r["script"]) for r in rows]
        assert_test("29h: no row is there twice", len(seen) == len(set(seen)), str(len(seen) - len(set(seen))))
        review = find_rows(rows, table_name="turned", script_type="NEEDS REVIEW")
        assert_test("29i: names that differ by case only are still a pair to review", len(review) == 1, str(len(review)))
        findings = [(f.get("index_name"), f.get("missing_included_columns")) for f in findings]
        assert_test("29j: a filter names the column with its own case",
                    findings == [("ix_missing", "[Payload]")], str(findings))

        # A login that sees the table but not the filter text. The copy of the
        # procedure sees an old database, so that the unused index rule runs too.
        login = ("ic_g29_%s" % secrets.token_hex(4), "T3st!" + secrets.token_hex(12) + "aA")
        out = run_text(server, password,
                       "CREATE LOGIN [%s] WITH PASSWORD = N'%s';\nGRANT VIEW SERVER STATE TO [%s];"
                       % (login[0], login[1], login[0]), "master")
        if find_sql_errors(out):
            print("SKIPPED 29k to 29o: this server does not let the suite create a login")
            return results
        try:
            table = "oldstats_hidden"
            out = run_text(server, password, """
CREATE TABLE dbo.oldstats_hidden (id integer IDENTITY PRIMARY KEY, a integer NOT NULL, b integer NOT NULL, c integer NOT NULL);
INSERT INTO dbo.oldstats_hidden (a, b, c) SELECT TOP (100) ac.column_id, 1, 1 FROM sys.all_columns AS ac GROUP BY ac.column_id;
CREATE UNIQUE INDEX f0 ON dbo.oldstats_hidden (a) WHERE c = 0;
CREATE UNIQUE INDEX f1 ON dbo.oldstats_hidden (a) WHERE c = 1;
CREATE UNIQUE INDEX p0 ON dbo.oldstats_hidden (a, id);
CREATE UNIQUE INDEX p1 ON dbo.oldstats_hidden (a, id);
CREATE INDEX f_unused ON dbo.oldstats_hidden (b) WHERE c = 1;
CREATE INDEX p_unused ON dbo.oldstats_hidden (c);
GO
CREATE USER [{0}] FOR LOGIN [{0}];
GRANT SELECT, EXECUTE ON SCHEMA::dbo TO [{0}];
GO
""".format(login[0]) + aged_copy("ic_aged_29"), NAMES_DB)
            errors = find_sql_errors(out)
            call = (wide + "EXECUTE dbo.ic_aged_29 @database_name = N'%s', @schema_name = N'dbo', @table_name = N'%s';"
                    % (NAMES_DB, table))

            def disabled(rows):
                return sorted(r["index_name"] for r in rows if r["script_type"] == "DISABLE SCRIPT")

            out = g25_sql(server, password, call, NAMES_DB, login)
            rows = parse_output(out)
            errors += find_sql_errors(out)
            assert_test("29k: the run works for a login that cannot see filters", rows and not errors, "; ".join(errors[:3]))
            assert_test("29l: only indexes with no filter are disabled",
                        disabled(rows) == ["p1", "p_unused"], str(disabled(rows)))
            told = sorted(r["index_name"] for r in rows if "VIEW DEFINITION" in r["additional_info"])
            assert_test("29m: each index with a hidden filter names the permission",
                        told == ["f0", "f1", "f_unused"], str(told))
            whole = [r["index_name"] for r in rows if r["index_name"] in told
                     and " WHERE " not in r["original_index_definition"]]
            assert_test("29n: its definition does not look complete", told and not whole, str(whole))
            run_text(server, password, "GRANT VIEW DEFINITION TO [%s];" % login[0], NAMES_DB)
            rows = parse_output(g25_sql(server, password, call, NAMES_DB, login))
            assert_test("29o: with the permission nothing is hidden",
                        disabled(rows) == ["f_unused", "p1", "p_unused"]
                        and not any("VIEW DEFINITION" in r["additional_info"] for r in rows), str(disabled(rows)))
        finally:
            run_text(server, password, drop, "master")
            run_text(server, password, "DROP LOGIN [%s];" % login[0], "master")
    finally:
        run_text(server, password, drop, "master")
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
    results.extend(run_table_cases(server, password))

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

    results += run_script_tests(server, password)
    results += run_dedupe_tests(server, password)
    results += run_pairs_tests(server, password)
    results += run_hint_tests(server, password)
    results += run_aged_tests(server, password)
    results.extend(run_group25(server, password))
    results += run_name_tests(server, password)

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
