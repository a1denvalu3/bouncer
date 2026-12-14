#!/bin/bash

# db_helper.sh
# Utility functions to interact with the encrypted SQLCipher database

DB_PATH="${DB_PATH:-/out/bouncer.db}"
DB_BUSY_TIMEOUT_MS="${DB_BUSY_TIMEOUT_MS:-30000}"

if [ -z "$DB_PASSPHRASE" ]; then
    echo "ERROR: DB_PASSPHRASE environment variable is not set. An encryption key is required for SQLCipher."
    exit 1
fi

PASSPHRASE="$DB_PASSPHRASE"
ESCAPED_PASSPHRASE="${PASSPHRASE//\'/\'\'}"

sql_escape() {
    printf '%s' "${1//\'/\'\'}"
}

# Stream PRAGMA key, busy_timeout, and SQL statements via stdin to sqlcipher.
# This avoids exposing DB_PASSPHRASE in /proc/<pid>/cmdline, bypasses Linux's
# MAX_ARG_STRLEN (128 KiB) limit for large hex-encoded reports/ledgers, waits
# cleanly on concurrent write locks, and propagates sqlcipher's real exit code.
_sqlcipher_exec() {
    local statuses
    {
        printf '.timeout %s\n' "$DB_BUSY_TIMEOUT_MS"
        printf "PRAGMA key = '%s';\n" "$ESCAPED_PASSPHRASE"
        cat
        printf '\n'
    } | sqlcipher -bail -batch "$DB_PATH" | sed '1{/^ok$/d}'
    statuses=("${PIPESTATUS[@]}")
    if [ "${statuses[1]}" -ne 0 ]; then
        return "${statuses[1]}"
    fi
    if [ "${statuses[0]}" -ne 0 ]; then
        return "${statuses[0]}"
    fi
    return "${statuses[2]}"
}

verify_db_passphrase() {
    # If the database file exists and is not empty, verify the passphrase is correct
    if [ -s "$DB_PATH" ]; then
        if ! printf 'SELECT count(*) FROM sqlite_master;\n' | _sqlcipher_exec >/dev/null 2>&1; then
            echo "ERROR: DB_PASSPHRASE is incorrect or the database at $DB_PATH is corrupted. Failed to decrypt."
            exit 1
        fi
    fi
}

# Verify passphrase on script load
verify_db_passphrase

execute_sql() {
    if [ $# -gt 0 ]; then
        printf '%s\n' "$1" | _sqlcipher_exec
    else
        _sqlcipher_exec
    fi
}

# Helper to safely insert a file's contents into a TEXT column via hex encoding.
# Streams the SQL directly over stdin so arbitrarily large reports/metrics never
# hit Linux ARG_MAX / MAX_ARG_STRLEN limits or SQL-injection issues.
execute_sql_insert_file() {
    local repo="$1"
    local pr="$2"
    local oid="$3"
    local report_file="$4"
    local metrics_file="$5"

    if ! [[ "$pr" =~ ^[0-9]+$ ]]; then
        echo "ERROR: Invalid PR number '${pr}'." >&2
        return 1
    fi

    local repo_esc="${repo//\'/\'\'}"
    local oid_esc="${oid//\'/\'\'}"

    {
        printf "INSERT INTO pr_reports (repo, pr_number, head_oid, report_text, metrics_json) VALUES ('%s', %s, '%s', " \
            "$repo_esc" "$pr" "$oid_esc"

        if [ -f "$report_file" ] && [ -s "$report_file" ]; then
            printf "CAST(X'"
            od -A n -v -t x1 < "$report_file" | tr -d ' \n'
            printf "' AS TEXT), "
        else
            printf "NULL, "
        fi

        if [ -f "$metrics_file" ] && [ -s "$metrics_file" ]; then
            printf "CAST(X'"
            od -A n -v -t x1 < "$metrics_file" | tr -d ' \n'
            printf "' AS TEXT)"
        else
            printf "NULL"
        fi

        printf ");\n"
    } | _sqlcipher_exec
}

# Returns 0 when the report file declares an actual finding.
# Reports whose YAML frontmatter sets `finding: false` are clean-PR
# write-ups (no vulnerability identified) and must NOT be ingested.
# A missing field is treated as a finding for backwards compatibility
# with reports written before the field existed.
report_has_finding() {
    local report_file="$1"
    # Inspect only the YAML frontmatter block starting on line 1 (between the first two --- lines)
    if awk 'NR==1 && !/^---[[:space:]]*$/ { exit } /^---[[:space:]]*$/ { c++; next } c==1' "$report_file" | \
        grep -qiE '^finding:[[:space:]]*["'"'"']?false["'"'"']?[[:space:]]*$'; then
        return 1
    fi
    return 0
}

# Mark all unresolved reports for a given PR as resolved by a later PR.
# The reason text uses the same hex/CAST pattern as report ingestion so
# arbitrary agent-written text cannot break the SQL.
mark_report_resolved() {
    local repo="$1"
    local orig_pr="$2"
    local resolved_by="$3"
    local reason="$4"

    if ! [[ "$orig_pr" =~ ^[0-9]+$ ]] || ! [[ "$resolved_by" =~ ^[0-9]+$ ]]; then
        echo "ERROR: Invalid PR number in mark_report_resolved." >&2
        return 1
    fi

    local repo_esc="${repo//\'/\'\'}"

    {
        printf "UPDATE pr_reports SET resolved_by_pr=%s, resolved_at=CURRENT_TIMESTAMP" "$resolved_by"
        if [ -n "$reason" ]; then
            printf ", resolved_reason=CAST(X'"
            printf '%s' "$reason" | od -A n -v -t x1 | tr -d ' \n'
            printf "' AS TEXT)"
        fi
        printf " WHERE repo='%s' AND pr_number=%s AND resolved_by_pr IS NULL;\n" "$repo_esc" "$orig_pr"
    } | _sqlcipher_exec
}

# Retrieve the carry-forward findings ledger for a repo (empty if none exists yet)
get_ledger() {
    local repo="$1"
    local repo_esc="${repo//\'/\'\'}"
    execute_sql "SELECT ledger_text FROM backfill_ledger WHERE repo='${repo_esc}';"
}

# Safely store the findings ledger for a repo using the same hex/CAST pattern as reports
put_ledger() {
    local repo="$1"
    local ledger_file="$2"
    local repo_esc="${repo//\'/\'\'}"

    {
        printf "INSERT OR REPLACE INTO backfill_ledger (repo, ledger_text, updated_at) VALUES ('%s', " "$repo_esc"
        if [ -f "$ledger_file" ] && [ -s "$ledger_file" ]; then
            printf "CAST(X'"
            od -A n -v -t x1 < "$ledger_file" | tr -d ' \n'
            printf "' AS TEXT), CURRENT_TIMESTAMP);\n"
        else
            printf "'', CURRENT_TIMESTAMP);\n"
        fi
    } | _sqlcipher_exec
}
