#!/bin/bash
set -e

# migrate_db.sh
# Handles SQL schema creation and zero-data-loss migrations from old JSON/file state

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/db_helper.sh"

STATE_JSON_PATH="${STATE_JSON_PATH:-/out/state.json}"

echo "Initializing SQLCipher database at ${DB_PATH}..."

# 1. Create Base Tables
execute_sql "
CREATE TABLE IF NOT EXISTS schema_migrations (
    version INTEGER PRIMARY KEY,
    migrated_at DATETIME DEFAULT CURRENT_TIMESTAMP
);
CREATE TABLE IF NOT EXISTS pr_reviews (
    repo TEXT,
    pr_number INTEGER,
    head_oid TEXT,
    updated_at DATETIME DEFAULT CURRENT_TIMESTAMP,
    PRIMARY KEY (repo, pr_number)
);
CREATE TABLE IF NOT EXISTS pr_reports (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    repo TEXT,
    pr_number INTEGER,
    head_oid TEXT,
    report_text TEXT,
    metrics_json TEXT,
    created_at DATETIME DEFAULT CURRENT_TIMESTAMP
);
PRAGMA journal_mode=WAL;
" >/dev/null

# 2. Get current migration version
VERSION=$(execute_sql "SELECT COALESCE(MAX(version), 0) FROM schema_migrations;")
if ! [[ "$VERSION" =~ ^[0-9]+$ ]]; then
    echo "ERROR: Could not read schema_migrations version (got '${VERSION}')." >&2
    exit 1
fi

# 3. Apply Migrations
if [ "$VERSION" -eq 0 ]; then
    echo "Running migration 0 -> 1 (Migrating state.json to SQLCipher)..."

    STATE_ROWS=""
    if [ -f "$STATE_JSON_PATH" ]; then
        echo "Found ${STATE_JSON_PATH}. Migrating tracking data to pr_reviews table..."
        STATE_ROWS=$(jq -r 'to_entries[] | [.key, (.value | tostring)] | @tsv' "$STATE_JSON_PATH")
    fi

    # Batch all state.json rows and the schema_migrations record into a single
    # atomic transaction (1 SQLCipher PBKDF2 key derivation instead of N).
    {
        printf 'BEGIN TRANSACTION;\n'
        if [ -n "$STATE_ROWS" ]; then
            while IFS=$'\t' read -r key val; do
                [ -z "$key" ] && continue
                repo="${key%_*}"
                pr="${key##*_}"
                if ! [[ "$pr" =~ ^[0-9]+$ ]] || [ -z "$repo" ]; then
                    echo "WARNING: Skipping malformed state.json entry '${key}'." >&2
                    continue
                fi
                repo_esc="${repo//\'/\'\'}"
                val_esc="${val//\'/\'\'}"
                printf "INSERT OR REPLACE INTO pr_reviews(repo, pr_number, head_oid) VALUES('%s', %s, '%s');\n" \
                    "$repo_esc" "$pr" "$val_esc"
            done <<< "$STATE_ROWS"
        fi
        printf 'INSERT INTO schema_migrations(version) VALUES(1);\n'
        printf 'COMMIT;\n'
    } | execute_sql

    if [ -f "$STATE_JSON_PATH" ]; then
        # Backup the old state file only after the transaction commits cleanly
        mv "$STATE_JSON_PATH" "${STATE_JSON_PATH}.bak"
        echo "state.json migrated and backed up to ${STATE_JSON_PATH}.bak"
    fi

    # We do not forcefully migrate old flat-file reports into the DB here because:
    # 1. Filename mapping back to exact OID is ambiguous in the old folder structure.
    # 2. Old reports are already secure in the volume.
    # New reports will be ingested cleanly.

    VERSION=1
    echo "Migration 0 -> 1 complete."
fi

if [ "$VERSION" -lt 2 ]; then
    echo "Running migration 1 -> 2 (Adding backfill_ledger table)..."

    execute_sql "
    BEGIN TRANSACTION;
    CREATE TABLE IF NOT EXISTS backfill_ledger (
        repo TEXT PRIMARY KEY,
        ledger_text TEXT,
        updated_at DATETIME DEFAULT CURRENT_TIMESTAMP
    );
    INSERT INTO schema_migrations(version) VALUES(2);
    COMMIT;
    "
    VERSION=2
    echo "Migration 1 -> 2 complete."
fi

if [ "$VERSION" -lt 3 ]; then
    echo "Running migration 2 -> 3 (Adding resolution tracking to pr_reports)..."

    execute_sql "
    BEGIN TRANSACTION;
    ALTER TABLE pr_reports ADD COLUMN resolved_by_pr INTEGER;
    ALTER TABLE pr_reports ADD COLUMN resolved_reason TEXT;
    ALTER TABLE pr_reports ADD COLUMN resolved_at DATETIME;
    INSERT INTO schema_migrations(version) VALUES(3);
    COMMIT;
    "
    VERSION=3
    echo "Migration 2 -> 3 complete."
fi

echo "Database initialization complete."
