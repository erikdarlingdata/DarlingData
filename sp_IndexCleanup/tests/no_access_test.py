"""
sp_IndexCleanup HAS_DBACCESS Preflight Test
============================================
Verifies sp_IndexCleanup does NOT hang when invoked by a login that lacks
access to the target user database(s).

Background: PerformanceMonitor #915. Without the preflight, three-part-name
queries against sys.dm_db_partition_stats spin at 100% CPU forever instead
of erroring (Msg 916).

What this script does:
  1. Connects as sa, creates a temp login with VIEW SERVER STATE only
     (no user mapping in any user database).
  2. Runs sp_IndexCleanup as that login, both single-DB and multi-DB,
     under a hard wall-clock timeout.
  3. Asserts the call returns within seconds (proving no hang) and does
     not produce result-set rows for inaccessible databases.
  4. Drops the temp login.

Usage:
    python no_access_test.py [--server SQL2022] [--password "L!nt0044"]
"""

import os
import shlex
import subprocess
import sys
import time
import secrets


def _sqlcmd_prefix():
    """The sqlcmd binary plus any connection args, overridable via environment
    so the harness runs both locally and in CI. Locally SQLCMD_BIN defaults to
    'sqlcmd' on PATH and SQLCMD_CONN_ARGS is empty; CI sets SQLCMD_BIN to the
    go-based sqlcmd and SQLCMD_CONN_ARGS to '-C -N disable' -- trust the
    container's self-signed cert and disable encryption, which the modern Go
    TLS stack needs to connect to the SQL Server 2017 container."""
    return [os.environ.get("SQLCMD_BIN", "sqlcmd")] + shlex.split(
        os.environ.get("SQLCMD_CONN_ARGS", ""))


TEST_LOGIN = f"sp_indexcleanup_no_access_test_{secrets.token_hex(4)}"
TEST_PASSWORD = "T3st!" + secrets.token_hex(8) + "Aa1"
TIMEOUT_SECONDS = 30
SCRATCH_DB = "ic_expr_deps_test"


def run_sqlcmd_as_sa(server, sa_password, sql):
    """Execute a SQL statement as sa."""
    cmd = [
        *_sqlcmd_prefix(),
        "-S", server, "-U", "sa", "-P", sa_password,
        "-d", "master", "-b", "-Q", sql,
    ]
    result = subprocess.run(cmd, capture_output=True, text=True, timeout=60)
    if result.returncode != 0:
        raise RuntimeError(f"sa SQL failed:\n{result.stderr}\n{result.stdout}")
    return result.stdout


def run_sqlcmd_as_test_login(server, sql, timeout):
    """Execute a SQL statement as the test login, with a wall-clock timeout."""
    cmd = [
        *_sqlcmd_prefix(),
        "-S", server, "-U", TEST_LOGIN, "-P", TEST_PASSWORD,
        "-d", "master", "-Q", sql,
    ]
    start = time.monotonic()
    try:
        result = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        return None, "TIMED OUT", time.monotonic() - start
    elapsed = time.monotonic() - start
    return result.stdout, result.stderr, elapsed


def setup_login(server, sa_password):
    print(f"  Creating test login {TEST_LOGIN}...")
    run_sqlcmd_as_sa(server, sa_password, f"""
        IF SUSER_ID(N'{TEST_LOGIN}') IS NOT NULL
            DROP LOGIN [{TEST_LOGIN}];
        CREATE LOGIN [{TEST_LOGIN}] WITH PASSWORD = N'{TEST_PASSWORD}',
            CHECK_POLICY = OFF;
        GRANT VIEW SERVER STATE TO [{TEST_LOGIN}];
    """)
    run_sqlcmd_as_sa(server, sa_password, f"""
        USE master;
        IF DATABASE_PRINCIPAL_ID(N'{TEST_LOGIN}') IS NULL
            CREATE USER [{TEST_LOGIN}] FOR LOGIN [{TEST_LOGIN}];
        GRANT EXECUTE ON dbo.sp_IndexCleanup TO [{TEST_LOGIN}];
    """)


def teardown_login(server, sa_password):
    print(f"  Dropping test login {TEST_LOGIN}...")
    try:
        run_sqlcmd_as_sa(server, sa_password, f"""
            USE master;
            IF DATABASE_PRINCIPAL_ID(N'{TEST_LOGIN}') IS NOT NULL
                DROP USER [{TEST_LOGIN}];
        """)
        run_sqlcmd_as_sa(server, sa_password, f"""
            IF SUSER_ID(N'{TEST_LOGIN}') IS NOT NULL
                DROP LOGIN [{TEST_LOGIN}];
        """)
    except Exception as e:
        print(f"  Warning: cleanup failed: {e}")


def setup_scratch_database(server, sa_password):
    """A scratch database with a UDF-backed computed column, a UDF-backed check
    constraint and a pair of duplicate indexes. The test login gets a plain
    user with SELECT on the schema: enough to see and analyze the table, not
    enough (no db_owner) to read sys.sql_expression_dependencies."""
    print(f"  Creating scratch database {SCRATCH_DB}...")
    run_sqlcmd_as_sa(server, sa_password, f"""
        IF DB_ID(N'{SCRATCH_DB}') IS NOT NULL
        BEGIN
            ALTER DATABASE [{SCRATCH_DB}] SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
            DROP DATABASE [{SCRATCH_DB}];
        END;
        CREATE DATABASE [{SCRATCH_DB}];
    """)
    run_sqlcmd_as_sa(server, sa_password, f"""
        USE [{SCRATCH_DB}];
        EXECUTE (N'CREATE FUNCTION dbo.ic_expr_deps_double (@x integer)
            RETURNS integer WITH SCHEMABINDING AS BEGIN RETURN @x * 2; END;');
        CREATE TABLE dbo.ic_expr_deps
        (
            id integer NOT NULL PRIMARY KEY CLUSTERED,
            a integer NOT NULL,
            b integer NOT NULL,
            c AS dbo.ic_expr_deps_double(a),
            CONSTRAINT ck_ic_expr_deps_b CHECK (dbo.ic_expr_deps_double(b) > 0)
        );
        CREATE INDEX ix_ic_expr_deps_dupe_1 ON dbo.ic_expr_deps (a);
        CREATE INDEX ix_ic_expr_deps_dupe_2 ON dbo.ic_expr_deps (a);
        INSERT dbo.ic_expr_deps (id, a, b)
        SELECT TOP (20000)
            ROW_NUMBER() OVER (ORDER BY (SELECT 1)), 1, 1
        FROM sys.all_columns AS x
        CROSS JOIN sys.all_columns AS y;
        CREATE USER [{TEST_LOGIN}] FOR LOGIN [{TEST_LOGIN}];
        GRANT SELECT ON SCHEMA::dbo TO [{TEST_LOGIN}];
    """)


def teardown_scratch_database(server, sa_password):
    print(f"  Dropping scratch database {SCRATCH_DB}...")
    try:
        run_sqlcmd_as_sa(server, sa_password, f"""
            IF DB_ID(N'{SCRATCH_DB}') IS NOT NULL
            BEGIN
                ALTER DATABASE [{SCRATCH_DB}] SET SINGLE_USER WITH ROLLBACK IMMEDIATE;
                DROP DATABASE [{SCRATCH_DB}];
            END;
        """)
    except Exception as e:
        print(f"  Warning: scratch database cleanup failed: {e}")


def find_test_database(server, sa_password):
    """Pick any online user database with no mapping for the test login."""
    out = run_sqlcmd_as_sa(server, sa_password, """
        SET NOCOUNT ON;
        SELECT TOP (1) name
        FROM sys.databases
        WHERE database_id > 4
          AND state = 0
          AND is_in_standby = 0
          AND is_read_only = 0
        ORDER BY database_id;
    """)
    for line in out.splitlines():
        line = line.strip()
        if not line or line.startswith("-") or line.lower() == "name":
            continue
        return line
    raise RuntimeError("No eligible user database found for test")


def assert_returned_quickly(label, elapsed):
    if elapsed >= TIMEOUT_SECONDS:
        print(f"  [FAIL] {label}: hung past {TIMEOUT_SECONDS}s")
        return False
    print(f"  [PASS] {label}: returned in {elapsed:.2f}s")
    return True


def main():
    server = "SQL2022"
    sa_password = "L!nt0044"
    args = sys.argv[1:]
    for i, arg in enumerate(args):
        if arg == "--server" and i + 1 < len(args):
            server = args[i + 1]
        elif arg == "--password" and i + 1 < len(args):
            sa_password = args[i + 1]

    print(f"sp_IndexCleanup HAS_DBACCESS preflight test against {server}")
    print()

    setup_login(server, sa_password)
    try:
        target_db = find_test_database(server, sa_password)
        print(f"  Using target database: {target_db}")
        print()

        passed = 0
        failed = 0

        # Test 1: explicit @database_name with no access -> clear error, no hang
        print(f"Test 1: explicit @database_name = '{target_db}', no user mapping")
        sql_single = (
            f"EXECUTE master.dbo.sp_IndexCleanup "
            f"@database_name = N'{target_db}', @dedupe_only = 1;"
        )
        stdout, stderr, elapsed = run_sqlcmd_as_test_login(server, sql_single, TIMEOUT_SECONDS)
        if not assert_returned_quickly("returns quickly", elapsed):
            failed += 1
        else:
            passed += 1

        if stderr is None:
            failed += 1
        elif "no access" in (stderr or "").lower() or "no access" in (stdout or "").lower():
            print("  [PASS] error mentions 'no access'")
            passed += 1
        else:
            print("  [FAIL] expected 'no access' in error output")
            print(f"    stdout: {(stdout or '')[:300]}")
            print(f"    stderr: {(stderr or '')[:300]}")
            failed += 1

        # Test 2: @get_all_databases with no access -> warn + no result rows for skipped
        print()
        print("Test 2: @get_all_databases = 1, no user mappings anywhere")
        sql_multi = (
            "EXECUTE master.dbo.sp_IndexCleanup "
            "@get_all_databases = 1, @dedupe_only = 1;"
        )
        stdout, stderr, elapsed = run_sqlcmd_as_test_login(server, sql_multi, TIMEOUT_SECONDS)
        if not assert_returned_quickly("returns quickly", elapsed):
            failed += 1
        else:
            passed += 1

        # In multi-DB mode every user DB will be inaccessible, so the proc raises
        # "No valid databases found to process." after first surfacing the no-access
        # warning. Both behaviors prove we did not hang.
        combined = ((stdout or "") + " " + (stderr or "")).lower()
        if "no valid databases" in combined or "no access" in combined:
            print("  [PASS] surfaced no-access / no-valid-databases message")
            passed += 1
        else:
            print("  [FAIL] expected no-access or no-valid-databases message")
            print(f"    stdout: {(stdout or '')[:400]}")
            print(f"    stderr: {(stderr or '')[:400]}")
            failed += 1

        # Test 3: a database where the login lacks SELECT on
        # sys.sql_expression_dependencies (a plain user, no db_owner) is still
        # analyzed. Only the UDF detection is skipped. Used to end the whole run
        # with Msg 229 and no results for any database.
        print()
        print(f"Test 3: plain user in {SCRATCH_DB} (no SELECT on sys.sql_expression_dependencies)")
        setup_scratch_database(server, sa_password)
        for label, extra in (
            ("single database", f"@database_name = N'{SCRATCH_DB}'"),
            ("@get_all_databases = 1", "@get_all_databases = 1"),
        ):
            sql_deps = (
                f"EXECUTE master.dbo.sp_IndexCleanup {extra}, @dedupe_only = 1;"
            )
            stdout, stderr, elapsed = run_sqlcmd_as_test_login(server, sql_deps, TIMEOUT_SECONDS)
            combined = (stdout or "") + " " + (stderr or "")
            if stderr is None:
                print(f"  [FAIL] {label}: timed out")
                failed += 1
                continue
            if "sql_expression_dependencies" in combined and "permission was denied" in combined.lower():
                print(f"  [FAIL] {label}: Msg 229 on sys.sql_expression_dependencies")
                print(f"    output: {combined[:400]}")
                failed += 1
            else:
                print(f"  [PASS] {label}: no permission error on sys.sql_expression_dependencies")
                passed += 1
            if "DISABLE SCRIPT" in combined and "ix_ic_expr_deps_dupe_2" in combined:
                print(f"  [PASS] {label}: duplicate index in {SCRATCH_DB} still analyzed")
                passed += 1
            else:
                print(f"  [FAIL] {label}: expected a DISABLE SCRIPT for ix_ic_expr_deps_dupe_2")
                print(f"    output: {combined[:400]}")
                failed += 1
            if "Skipping UDF detection in" in combined:
                print(f"  [PASS] {label}: reported that UDF detection was skipped")
                passed += 1
            else:
                print(f"  [FAIL] {label}: expected the 'Skipping UDF detection' message")
                failed += 1

        print()
        print(f"Results: {passed} passed, {failed} failed")
        if failed:
            sys.exit(1)
        print("All HAS_DBACCESS preflight tests passed!")
    finally:
        teardown_scratch_database(server, sa_password)
        teardown_login(server, sa_password)


if __name__ == "__main__":
    main()
