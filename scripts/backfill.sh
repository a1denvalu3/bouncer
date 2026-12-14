#!/bin/bash

# backfill.sh — Historical chained PR scan.
# Reviews every MERGED PR of a repository sequentially (oldest to newest), carrying a
# budget-bounded findings ledger forward from one review to the next. Resumable: PRs
# already recorded in the pr_reviews table are skipped.

# Source env vars for cron without clobbering caller PATH entries
if [ -f /etc/environment ]; then
    _ORIG_PATH="$PATH"
    . /etc/environment
    export PATH="${_ORIG_PATH}${PATH:+:$PATH}"
    unset _ORIG_PATH
fi

APP_DIR="${APP_DIR:-/app}"
OUT_DIR="${OUT_DIR:-/out}"
TMP_DIR="${TMP_DIR:-/tmp}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

source "${SCRIPT_DIR}/db_helper.sh"

CURRENT_REPO="$1"
START_ARG="$2"
END_ARG="$3"

if [ -z "$CURRENT_REPO" ]; then
    echo "Usage: $0 <repository> [start] [end]"
    echo "  start/end: a PR number (e.g. 42) or a date (e.g. 2023-01-01). Optional."
    echo "Example: $0 cashubtc/nutshell            # every merged PR, from the beginning"
    echo "Example: $0 cashubtc/nutshell 100 500    # merged PRs between PR #100 and PR #500"
    echo "Example: $0 cashubtc/nutshell 2023-01-01 # merged PRs since 2023-01-01"
    exit 1
fi

# Sanitize repo for SQL interpolation (same pattern as migrate_db.sh)
CURRENT_REPO=$(echo "$CURRENT_REPO" | tr -d "'")
REPO_SQL_ESC="${CURRENT_REPO//\'/\'\'}"

if [ -z "$GITHUB_TOKEN" ]; then
    echo "ERROR: GITHUB_TOKEN must be set."
    exit 1
fi

# REPORT_REPO is optional: when unset, findings are only stored in the local
# encrypted database and no report PRs are opened (local-only reporting mode).
if [ -n "$REPORT_REPO" ]; then
    SUBMISSION_SNIPPET="${APP_DIR}/templates/submission/remote.txt"
    echo "Reporting mode: remote (findings PRs go to $REPORT_REPO)"
else
    SUBMISSION_SNIPPET="${APP_DIR}/templates/submission/local.txt"
    echo "Reporting mode: local (REPORT_REPO unset — findings stay in the encrypted database)"
fi

if [ -z "$OPENROUTER_API_KEY" ] && [ -z "$OPENAI_API_KEY" ] && [ -z "$ANTHROPIC_API_KEY" ] && [ -z "$GOOGLE_API_KEY" ] && [ -z "$KIMI_API_KEY" ] && [ -z "$NUMES_API_KEY" ]; then
    echo "ERROR: At least one API key (OPENROUTER_API_KEY, OPENAI_API_KEY, ANTHROPIC_API_KEY, GOOGLE_API_KEY, KIMI_API_KEY, or NUMES_API_KEY) must be set."
    exit 1
fi

# Set the default model if not provided
if [ -z "$OPENCODE_MODEL" ]; then
    OPENCODE_MODEL="openrouter/anthropic/claude-3.7-sonnet"
fi

# Maximum number of entries kept in the carry-forward findings ledger
FINDINGS_BUDGET=${FINDINGS_BUDGET:-10}
if ! [[ "$FINDINGS_BUDGET" =~ ^[0-9]+$ ]] || [ "$FINDINGS_BUDGET" -lt 1 ]; then
    echo "ERROR: FINDINGS_BUDGET must be a positive integer (got '${FINDINGS_BUDGET}')."
    exit 1
fi

# Backfill reviews maintainer-merged historical PRs, so the author-association filter is
# skipped by default. Set BACKFILL_ENFORCE_AUTHOR=1 to apply ALLOWED_AUTHOR_ASSOCIATIONS.
BACKFILL_ENFORCE_AUTHOR=${BACKFILL_ENFORCE_AUTHOR:-0}
ALLOWED_AUTHOR_ASSOCIATIONS=${ALLOWED_AUTHOR_ASSOCIATIONS:-"COLLABORATOR,CONTRIBUTOR,MEMBER,OWNER"}

author_association_allowed() {
    local assoc="$1"
    [ -n "$assoc" ] || return 1
    echo "$ALLOWED_AUTHOR_ASSOCIATIONS" | tr ',' '\n' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | grep -Fixq "$assoc"
}

mkdir -p "$OUT_DIR"
cd "$APP_DIR" || exit 1

# Setup GitHub CLI auth
gh auth setup-git

echo "=================================================="
echo "Starting historical backfill job at $(date)"
echo "Repository: $CURRENT_REPO"
echo "Findings budget: $FINDINGS_BUDGET"

SAFE_REPO_NAME=$(echo "$CURRENT_REPO" | tr '/' '_')
BASE_CLONE_DIR="${APP_DIR}/target-repo-${SAFE_REPO_NAME}"
REPO_LOCK_FILE="${OUT_DIR}/lock_repo_${SAFE_REPO_NAME}.lock"

# Guard base clone and fetch with an exclusive repo lock so concurrent
# sessions cloning from BASE_CLONE_DIR never race with git fetch.
if ! (
    flock -x 7
    if [ ! -d "$BASE_CLONE_DIR" ]; then
        echo "Cloning $CURRENT_REPO..."
        if ! gh repo clone "$CURRENT_REPO" "$BASE_CLONE_DIR"; then
            echo "Failed to clone $CURRENT_REPO. Exiting..."
            exit 1
        fi
    fi

    cd "$BASE_CLONE_DIR" || exit 1

    if ! git fetch origin; then
        echo "Failed to fetch origin for $CURRENT_REPO. Exiting..."
        exit 1
    fi
) 7>"$REPO_LOCK_FILE"; then
    exit 1
fi

cd "$BASE_CLONE_DIR" || exit 1

# Resolve a range bound (PR number or date string) to "<YYYY-MM-DD>\t<ISO8601 UTC timestamp>".
# Using UTC avoids local-timezone day shifts against GitHub's UTC merged: search filter,
# and preserving the exact mergedAt timestamp lets us exclude unrelated same-day PRs when
# PR-number bounds are provided.
resolve_bound() {
    local arg="$1"
    local kind="$2"
    if [[ "$arg" =~ ^#?[0-9]+$ ]]; then
        local pr_num="${arg#\#}"
        local merged_at day ts
        merged_at=$(gh pr view "$pr_num" -R "$CURRENT_REPO" --json mergedAt --jq '.mergedAt' 2>/dev/null)
        if [ -z "$merged_at" ] || [ "$merged_at" == "null" ]; then
            echo "ERROR: PR #${pr_num} in ${CURRENT_REPO} is not merged or does not exist." >&2
            return 1
        fi
        day=$(date -u -d "$merged_at" +%Y-%m-%d) || return 1
        ts=$(date -u -d "$merged_at" +%Y-%m-%dT%H:%M:%SZ) || return 1
        printf '%s\t%s\n' "$day" "$ts"
    else
        local day ts
        if ! day=$(date -u -d "$arg" +%Y-%m-%d 2>/dev/null); then
            echo "ERROR: '$arg' is neither a PR number nor a valid date." >&2
            return 1
        fi
        if [ "$kind" == "start" ]; then
            ts="${day}T00:00:00Z"
        else
            ts="${day}T23:59:59Z"
        fi
        printf '%s\t%s\n' "$day" "$ts"
    fi
}

if [ -n "$START_ARG" ]; then
    START_RESOLVED=$(resolve_bound "$START_ARG" start) || exit 1
    IFS=$'\t' read -r START_DATE START_TS <<< "$START_RESOLVED"
else
    # Default: from the repository's creation
    START_DATE=$(gh repo view "$CURRENT_REPO" --json createdAt --jq '.createdAt' | cut -dT -f1)
    if [ -z "$START_DATE" ] || [ "$START_DATE" == "null" ]; then
        echo "ERROR: Could not determine repository creation date for ${CURRENT_REPO}." >&2
        exit 1
    fi
    START_TS="${START_DATE}T00:00:00Z"
fi

if [ -n "$END_ARG" ]; then
    END_RESOLVED=$(resolve_bound "$END_ARG" end) || exit 1
    IFS=$'\t' read -r END_DATE END_TS <<< "$END_RESOLVED"
else
    END_DATE=$(date -u +%Y-%m-%d)
    END_TS="${END_DATE}T23:59:59Z"
fi

START_EPOCH=$(date -u -d "$START_TS" +%s)
END_EPOCH=$(date -u -d "$END_TS" +%s)
if [ "$START_EPOCH" -gt "$END_EPOCH" ]; then
    echo "ERROR: Start bound (${START_TS}) is after end bound (${END_TS})." >&2
    exit 1
fi

echo "Scanning merged PRs in window: ${START_DATE} .. ${END_DATE}"

# List merged PRs for a merged-date window. GitHub's search API caps at 1000 results,
# so a window that hits the cap is recursively split in half to avoid missing PRs.
list_merged_window() {
    local start="$1" end="$2"
    local result count
    if ! result=$(gh pr list -R "$CURRENT_REPO" --state merged --search "merged:${start}..${end}" \
        --limit 1000 --json number,mergedAt,headRefOid,headRefName,baseRefName); then
        echo "ERROR: gh pr list failed for window ${start}..${end} in ${CURRENT_REPO}." >&2
        return 1
    fi
    if [ -z "$result" ]; then
        result="[]"
    fi
    if ! count=$(printf '%s\n' "$result" | jq 'length' 2>/dev/null); then
        echo "ERROR: Invalid JSON returned by gh pr list for window ${start}..${end}." >&2
        return 1
    fi
    if [ "$count" -lt 1000 ]; then
        printf '%s\n' "$result"
        return 0
    fi
    if [ "$start" == "$end" ]; then
        echo "WARNING: Over 1000 PRs merged on ${start} in ${CURRENT_REPO}; window cannot be split further." >&2
        printf '%s\n' "$result"
        return 0
    fi
    local start_s end_s mid mid_next
    start_s=$(date -u -d "$start" +%s)
    end_s=$(date -u -d "$end" +%s)
    mid=$(date -u -d "@$(( (start_s + end_s) / 2 ))" +%Y-%m-%d)
    # Guard: in a 2-day window the midpoint can equal the end date
    if [ "$mid" == "$end" ]; then
        mid=$(date -u -d "$end - 1 day" +%Y-%m-%d)
    fi
    mid_next=$(date -u -d "$mid + 1 day" +%Y-%m-%d)
    list_merged_window "$start" "$mid" || return 1
    list_merged_window "$mid_next" "$end" || return 1
}

RAW_PR_LIST_FILE=$(mktemp)
PR_LIST_FILE=$(mktemp)
if ! list_merged_window "$START_DATE" "$END_DATE" > "$RAW_PR_LIST_FILE"; then
    rm -f "$RAW_PR_LIST_FILE" "$PR_LIST_FILE"
    exit 1
fi
if ! jq -s --arg start_ts "$START_TS" --arg end_ts "$END_TS" \
    'add | unique_by(.number) | map(select(.mergedAt >= $start_ts and .mergedAt <= $end_ts)) | sort_by(.mergedAt, .number)' \
    "$RAW_PR_LIST_FILE" > "$PR_LIST_FILE"; then
    rm -f "$RAW_PR_LIST_FILE" "$PR_LIST_FILE"
    exit 1
fi
rm -f "$RAW_PR_LIST_FILE"

TOTAL=$(jq 'length' < "$PR_LIST_FILE")
if [ "$TOTAL" -eq 0 ]; then
    echo "No merged PRs found for $CURRENT_REPO in the given window."
    rm -f "$PR_LIST_FILE"
    exit 0
fi
echo "Found $TOTAL merged PRs to review."

# Fetch all already-reviewed PRs for this repo in ONE SQLCipher call instead of
# running N sequential PBKDF2 key derivations when resuming a large backfill.
declare -A REVIEWED_PRS=()
while IFS='|' read -r _pr _oid; do
    if [ -n "$_pr" ]; then
        REVIEWED_PRS["$_pr"]="$_oid"
    fi
done < <(execute_sql "SELECT pr_number, head_oid FROM pr_reviews WHERE repo='${REPO_SQL_ESC}';")

# Load the carry-forward findings ledger for this repo
LEDGER_FILE="${TMP_DIR}/ledger_${SAFE_REPO_NAME}.md"
# Command substitution strips trailing newlines so they don't accumulate across round-trips
printf '%s' "$(get_ledger "$CURRENT_REPO")" > "$LEDGER_FILE"

REVIEW_TIMEOUT=${REVIEW_TIMEOUT:-"30m"}
IDX=0
REVIEWED=0
SKIPPED=0

while IFS=$'\t' read -r PR HEAD_OID HEAD_REF_NAME BASE_REF_NAME; do
    [ -z "$PR" ] && continue
    IDX=$((IDX+1))

    echo "----------------------------------------"
    echo "[$IDX/$TOTAL] PR #$PR ($CURRENT_REPO)"

    if [ -n "$SKIP_PRS" ] && echo "$SKIP_PRS" | tr ',' '\n' | tr -d ' ' | grep -Fxq "${CURRENT_REPO}#${PR}"; then
        echo "Skipping PR #$PR - Excluded by SKIP_PRS configuration."
        SKIPPED=$((SKIPPED+1))
        continue
    fi

    if [ -n "${REVIEWED_PRS[$PR]}" ]; then
        echo "Skipping PR #$PR - Already reviewed (Hash: ${REVIEWED_PRS[$PR]})."
        SKIPPED=$((SKIPPED+1))
        continue
    fi

    (
        # Use flock to ensure we don't process the same PR concurrently across sessions
        LOCK_FILE="${OUT_DIR}/lock_${SAFE_REPO_NAME}_${PR}.lock"
        exec 8>"$LOCK_FILE"
        if ! flock -n 8; then
            echo "Skipping PR #$PR - Already being processed by another session."
            exit 200
        fi

        # Re-check DB after taking the PR lock in case another session finished it concurrently
        LAST_OID=$(execute_sql "SELECT head_oid FROM pr_reviews WHERE repo='${REPO_SQL_ESC}' AND pr_number=${PR};")
        if [ -n "$LAST_OID" ]; then
            echo "Skipping PR #$PR - Already reviewed (Hash: $LAST_OID)."
            exit 200
        fi

        if [ "$BACKFILL_ENFORCE_AUTHOR" == "1" ]; then
            AUTHOR_ASSOCIATION=$(gh api "repos/${CURRENT_REPO}/pulls/${PR}" --jq '.author_association' 2>/dev/null)
            if ! author_association_allowed "$AUTHOR_ASSOCIATION"; then
                echo "Skipping PR #$PR - Author association (${AUTHOR_ASSOCIATION:-empty}) not in ALLOWED_AUTHOR_ASSOCIATIONS."
                exit 200
            fi
        fi

        echo "Preparing workspace for PR #$PR..."

        PR_WORKSPACE="${APP_DIR}/target-repo-${SAFE_REPO_NAME}-${PR}"
        # Remove any stale workspace left behind by an interrupted earlier run.
        rm -rf "$PR_WORKSPACE"
        if ! (
            flock -s 7
            ORIGIN_URL=$(git -C "$BASE_CLONE_DIR" remote get-url origin)
            git clone --quiet --local --no-checkout "$BASE_CLONE_DIR" "$PR_WORKSPACE"
            git -C "$PR_WORKSPACE" remote set-url origin "$ORIGIN_URL"
            if [ -n "$(git -C "$BASE_CLONE_DIR" for-each-ref --count=1 refs/remotes/origin)" ]; then
                git -C "$PR_WORKSPACE" fetch --quiet "$BASE_CLONE_DIR" "+refs/remotes/origin/*:refs/remotes/origin/*"
            fi
        ) 7>"$REPO_LOCK_FILE"; then
            echo "Failed to prepare workspace for PR #$PR for $CURRENT_REPO"
            rm -rf "$PR_WORKSPACE"
            exit 1
        fi
        cd "$PR_WORKSPACE" || exit 1

        echo "Checking out PR #$PR (Commit: $HEAD_OID)..."
        # Only fetch refs/pull/N/head when HEAD_OID is not already in the local object store
        # (merged PRs are frequently already present in the base clone's history).
        if ! git cat-file -e "${HEAD_OID}^{commit}" 2>/dev/null; then
            if ! git fetch origin "+refs/pull/${PR}/head"; then
                echo "Failed to fetch PR #$PR for $CURRENT_REPO"
                cd "$APP_DIR"
                rm -rf "$PR_WORKSPACE"
                exit 1
            fi
        fi
        if ! git checkout --detach "$HEAD_OID"; then
            echo "Failed to checkout PR #$PR for $CURRENT_REPO"
            cd "$APP_DIR"
            rm -rf "$PR_WORKSPACE"
            exit 1
        fi

        echo "Generating PR diff..."
        gh pr diff "$PR" -R "$CURRENT_REPO" > "$PR_WORKSPACE/.pr_diff.txt" || touch "$PR_WORKSPACE/.pr_diff.txt"

        echo "Running opencode analysis on PR #$PR (Timeout: $REVIEW_TIMEOUT)..."

        PR_REPORT="${TMP_DIR}/report_${SAFE_REPO_NAME}-${PR}.txt"
        PR_METRICS="${TMP_DIR}/metrics_${SAFE_REPO_NAME}_${PR}.json"
        # Fresh resolutions file for this review: the verifier records earlier
        # findings that THIS PR fixes/invalidates/disproves, one per line as
        # "<original_pr>|<reason>" (never for budget evictions).
        PR_RESOLUTIONS="${TMP_DIR}/resolutions_${SAFE_REPO_NAME}_${PR}.txt"
        # Never allow output left by an interrupted earlier run to be ingested.
        rm -f "$PR_REPORT" "$PR_METRICS" "$PR_RESOLUTIONS"
        FINDINGS_LEDGER="$LEDGER_FILE"
        FINDINGS_CONTEXT=$(cat "$LEDGER_FILE")

        # Export variables used in the prompt templates
        export CURRENT_REPO PR_REPORT PR_METRICS PR_RESOLUTIONS REPORT_REPO PR HEAD_REF_NAME BASE_REF_NAME PR_WORKSPACE
        export FINDINGS_LEDGER FINDINGS_CONTEXT FINDINGS_BUDGET

        # Render templates with explicit variable allowlists so unrelated env vars
        # (e.g. DB_PASSPHRASE, GITHUB_TOKEN) can never be expanded into prompts.
        SUBMISSION_ENVSUBST_VARS='${CURRENT_REPO} ${PR_REPORT} ${PR_METRICS} ${REPORT_REPO} ${PR} ${HEAD_REF_NAME} ${BASE_REF_NAME} ${PR_WORKSPACE}'
        PR_SUBMISSION_PHASE=$(envsubst "$SUBMISSION_ENVSUBST_VARS" < "$SUBMISSION_SNIPPET")
        export PR_SUBMISSION_PHASE

        # Resolution feedback only makes sense in remote mode: it closes stale
        # report PRs in REPORT_REPO when a later PR fixes/disproves a finding.
        # In local-only mode there are no report PRs, so the phase is empty.
        if [ -n "$REPORT_REPO" ]; then
            PR_RESOLUTION_PHASE=$(envsubst '${CURRENT_REPO} ${PR} ${REPORT_REPO}' < "${APP_DIR}/templates/submission/resolution.txt")
        else
            PR_RESOLUTION_PHASE=""
        fi
        export PR_RESOLUTION_PHASE

        # Prepare runner for systemd-nspawn (same filenames the shared runner expects)
        DISCOVERY_ENVSUBST_VARS='${CURRENT_REPO} ${PR_REPORT} ${PR_METRICS} ${PR_RESOLUTIONS} ${REPORT_REPO} ${PR} ${HEAD_REF_NAME} ${BASE_REF_NAME} ${PR_WORKSPACE} ${FINDINGS_LEDGER} ${FINDINGS_CONTEXT} ${FINDINGS_BUDGET}'
        VERIFIER_ENVSUBST_VARS='${CURRENT_REPO} ${PR_REPORT} ${PR_RESOLUTIONS} ${FINDINGS_LEDGER} ${FINDINGS_CONTEXT} ${FINDINGS_BUDGET} ${PR_SUBMISSION_PHASE} ${PR_RESOLUTION_PHASE}'
        envsubst "$DISCOVERY_ENVSUBST_VARS" < "${APP_DIR}/templates/backfill/discovery_template.txt" > "$PR_WORKSPACE/.opencode_discovery_prompt"
        envsubst "$VERIFIER_ENVSUBST_VARS" < "${APP_DIR}/templates/backfill/verifier_template.txt" > "$PR_WORKSPACE/.opencode_verifier_prompt"
        cp "${SCRIPT_DIR}/opencode_runner.sh" "$PR_WORKSPACE/.opencode_runner.sh"

        # Generate a valid, unique machine name (alphanumeric and dashes only).
        # nspawn names the host veth "vb-<machine>", capped at 15 chars (IFNAMSIZ),
        # so keep the machine name <= 12 chars to avoid truncation warnings.
        MACHINE_NAME="bf${PR}-$(tr -dc 'a-f0-9' < /dev/urandom | head -c 4)"
        if [ ${#MACHINE_NAME} -gt 12 ]; then
            MACHINE_NAME="bf$(tr -dc 'a-f0-9' < /dev/urandom | head -c 10)"
        fi

        # Run the bot in its own ephemeral nspawn container using overlayfs
        timeout -k 5m "$REVIEW_TIMEOUT" systemd-nspawn --quiet --keep-unit --register=no \
            --machine="$MACHINE_NAME" \
            --volatile=overlay \
            -D /nspawn-root \
            --network-bridge=br-nspawn \
            --bind="$PR_WORKSPACE" \
            --bind="$TMP_DIR" \
            -E GITHUB_TOKEN="$GITHUB_TOKEN" \
            -E OPENROUTER_API_KEY="$OPENROUTER_API_KEY" \
            -E OPENAI_API_KEY="$OPENAI_API_KEY" \
            -E ANTHROPIC_API_KEY="$ANTHROPIC_API_KEY" \
            -E GOOGLE_API_KEY="$GOOGLE_API_KEY" \
            -E KIMI_API_KEY="$KIMI_API_KEY" \
            -E NUMES_API_KEY="$NUMES_API_KEY" \
            -E REPORT_REPO="$REPORT_REPO" \
            -E OPENCODE_MODEL="$OPENCODE_MODEL" \
            -E PR_METRICS="$PR_METRICS" \
            -E PR_REPORT="$PR_REPORT" \
            -E PR_RESOLUTIONS="$PR_RESOLUTIONS" \
            -E FINDINGS_LEDGER="$FINDINGS_LEDGER" \
            /bin/bash -c "cd '$PR_WORKSPACE' && ./.opencode_runner.sh" > "${OUT_DIR}/nspawn_${SAFE_REPO_NAME}_${PR}.log" 2>&1 8>&-
        EXIT_CODE=$?
        if [ "$EXIT_CODE" -ne 0 ]; then
            if [ $EXIT_CODE -eq 124 ] || [ $EXIT_CODE -eq 137 ]; then
                echo "⚠️ Review for PR #$PR in $CURRENT_REPO timed out after $REVIEW_TIMEOUT."
            else
                echo "⚠️ Review for PR #$PR in $CURRENT_REPO failed with exit code $EXIT_CODE."
            fi
            rm -f "$PR_REPORT" "$PR_METRICS" "$PR_RESOLUTIONS"
            cd "$APP_DIR"
            rm -rf "$PR_WORKSPACE"
            exit "$EXIT_CODE"
        fi

        # Ingest report and metrics securely into the encrypted SQL database.
        # Reports declaring `finding: false` (clean PRs) are discarded, not stored.
        if [ -f "$PR_REPORT" ]; then
            if report_has_finding "$PR_REPORT"; then
                if ! execute_sql_insert_file "$CURRENT_REPO" "$PR" "$HEAD_OID" "$PR_REPORT" "$PR_METRICS"; then
                    echo "ERROR: Failed to save report for PR #$PR to database; preserving ${PR_REPORT}." >&2
                    cd "$APP_DIR"
                    rm -rf "$PR_WORKSPACE"
                    exit 1
                fi
                echo "✅ Report and metrics for PR #$PR securely saved to encrypted database."
            else
                echo "ℹ️ Report for PR #$PR declares no finding (finding: false) — discarding."
            fi
        else
            echo "⚠️ No report was generated for PR #$PR by opencode."
        fi

        # Always clean up temporary report/metrics files after handling
        rm -f "$PR_REPORT" "$PR_METRICS"

        # Persist the carry-forward findings ledger (the agent maintains the file in /tmp)
        if [ -f "$LEDGER_FILE" ]; then
            if ! put_ledger "$CURRENT_REPO" "$LEDGER_FILE"; then
                echo "ERROR: Failed to persist findings ledger for $CURRENT_REPO." >&2
                cd "$APP_DIR"
                rm -rf "$PR_WORKSPACE"
                exit 1
            fi
        fi

        # Mark earlier reports as resolved when this PR fixed/disproved their findings.
        # Include the `|| [ -n ... ]` guard so a final line without a trailing newline is not dropped.
        if [ -s "$PR_RESOLUTIONS" ]; then
            while IFS='|' read -r ORIG_PR RES_REASON || [ -n "$ORIG_PR" ] || [ -n "$RES_REASON" ]; do
                ORIG_PR=$(echo "$ORIG_PR" | tr -d '[:space:]')
                ORIG_PR="${ORIG_PR#\#}"
                RES_REASON=$(echo "$RES_REASON" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
                if [[ "$ORIG_PR" =~ ^[0-9]+$ ]] && [ -n "$RES_REASON" ]; then
                    if ! mark_report_resolved "$CURRENT_REPO" "$ORIG_PR" "$PR" "$RES_REASON"; then
                        echo "ERROR: Failed to mark reports for PR #$ORIG_PR as resolved." >&2
                        cd "$APP_DIR"
                        rm -rf "$PR_WORKSPACE"
                        exit 1
                    fi
                    echo "🔖 Marked reports for PR #$ORIG_PR as resolved by PR #$PR."
                fi
            done < "$PR_RESOLUTIONS"
        fi
        rm -f "$PR_RESOLUTIONS"

        # Update the PR state in the database using the unified helper
        if ! execute_sql "INSERT OR REPLACE INTO pr_reviews (repo, pr_number, head_oid) VALUES ('${REPO_SQL_ESC}', ${PR}, '${HEAD_OID//\'/\'\'}');"; then
            echo "ERROR: Failed to record reviewed state for PR #$PR in database." >&2
            cd "$APP_DIR"
            rm -rf "$PR_WORKSPACE"
            exit 1
        fi

        # Cleanup
        cd "$APP_DIR"
        rm -rf "$PR_WORKSPACE"
        exit 0
    )
    REVIEW_STATUS=$?
    case "$REVIEW_STATUS" in
        0)
            REVIEWED=$((REVIEWED+1))
            REVIEWED_PRS["$PR"]="$HEAD_OID"
            ;;
        200) SKIPPED=$((SKIPPED+1)) ;;
        *)
            echo "ERROR: Backfill stopped at PR #${PR}; the failed PR was not marked reviewed."
            rm -f "$PR_LIST_FILE"
            exit "$REVIEW_STATUS"
            ;;
    esac
done < <(jq -r '.[] | [.number, .headRefOid // "", .headRefName // "", .baseRefName // ""] | @tsv' "$PR_LIST_FILE")

rm -f "$PR_LIST_FILE"

echo "=================================================="
echo "Backfill finished at $(date)"
echo "Repository: $CURRENT_REPO — Reviewed: $REVIEWED, Skipped: $SKIPPED, Total: $TOTAL"
echo "Current findings ledger:"
cat "$LEDGER_FILE" 2>/dev/null || echo "(empty)"
echo "=================================================="
