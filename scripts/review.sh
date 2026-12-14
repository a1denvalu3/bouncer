#!/bin/bash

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

echo "=================================================="
echo "Starting PR review job at $(date)"

# Support both REPOS and REPO_NAME for backwards compatibility
if [ -z "$REPOS" ] && [ -n "$REPO_NAME" ]; then
    REPOS="$REPO_NAME"
fi

if [ -z "$REPOS" ] || [ -z "$GITHUB_TOKEN" ]; then
    echo "ERROR: REPOS (or REPO_NAME) and GITHUB_TOKEN must be set."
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

ALLOWED_AUTHOR_ASSOCIATIONS=${ALLOWED_AUTHOR_ASSOCIATIONS:-"COLLABORATOR,CONTRIBUTOR,MEMBER,OWNER"}

# Cap on concurrent PR reviews across polling cycles. 0 (default) means unlimited.
MAX_WORKER=${MAX_WORKER:-0}
if ! [[ "$MAX_WORKER" =~ ^[0-9]+$ ]]; then
    echo "ERROR: MAX_WORKER must be a non-negative integer (got '${MAX_WORKER}')."
    exit 1
fi
WORKER_POLL_INTERVAL="${WORKER_POLL_INTERVAL:-1}"

author_association_allowed() {
    local assoc="$1"
    [ -n "$assoc" ] || return 1
    echo "$ALLOWED_AUTHOR_ASSOCIATIONS" | tr ',' '\n' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | grep -Fixq "$assoc"
}

# Acquire one of MAX_WORKER global slot locks on FD 9.
# Using flock slot files enforces MAX_WORKER both within a cycle and across
# overlapping polling cycles (when earlier workers outlive their parent review.sh).
acquire_worker_slot() {
    local slot slot_file
    while true; do
        # Reap any exited local children before probing slots
        jobs >/dev/null 2>&1 || true
        for ((slot = 1; slot <= MAX_WORKER; slot++)); do
            slot_file="${OUT_DIR}/worker_slot_${slot}.lock"
            exec 9>"$slot_file"
            if flock -n 9; then
                return 0
            fi
            exec 9>&-
        done
        sleep "$WORKER_POLL_INTERVAL"
    done
}

mkdir -p "$OUT_DIR"
cd "$APP_DIR" || exit 1

# Setup GitHub CLI auth
gh auth setup-git

# Iterate over repos (split by comma or space)
for CURRENT_REPO in $(echo "$REPOS" | tr ',' ' ' | tr '\n' ' '); do
    echo "=================================================="
    echo "Processing repository: $CURRENT_REPO"

    SAFE_REPO_NAME=$(echo "$CURRENT_REPO" | tr '/' '_')
    BASE_CLONE_DIR="${APP_DIR}/target-repo-${SAFE_REPO_NAME}"
    REPO_LOCK_FILE="${OUT_DIR}/lock_repo_${SAFE_REPO_NAME}.lock"

    # Guard base clone and fetch with an exclusive repo lock so concurrent
    # workers cloning from BASE_CLONE_DIR never race with git fetch.
    if ! (
        flock -x 7
        if [ ! -d "$BASE_CLONE_DIR" ]; then
            echo "Cloning $CURRENT_REPO..."
            if ! gh repo clone "$CURRENT_REPO" "$BASE_CLONE_DIR"; then
                echo "Failed to clone $CURRENT_REPO. Skipping..."
                exit 1
            fi
        fi

        cd "$BASE_CLONE_DIR" || exit 1

        if ! git fetch origin; then
            echo "Failed to fetch origin for $CURRENT_REPO. Skipping..."
            exit 1
        fi
    ) 7>"$REPO_LOCK_FILE"; then
        continue
    fi

    cd "$BASE_CLONE_DIR" || continue

    # Get list of open PRs updated within the configured time window
    PR_MAX_AGE=${PR_MAX_AGE:-"4 months"}
    CUTOFF_DATE=$(date -u -d "${PR_MAX_AGE} ago" +%Y-%m-%d)
    echo "Looking for open PRs updated since ${CUTOFF_DATE} (Max age: ${PR_MAX_AGE})..."

    PR_DATA=$(gh pr list --limit 1000 --search "state:open updated:>=${CUTOFF_DATE}" --json number,headRefOid,headRefName,baseRefName)

    if [ -z "$PR_DATA" ] || [ "$PR_DATA" == "[]" ]; then
        echo "No recent open PRs found for $CURRENT_REPO."
        continue
    fi

    # Fetch all previously reviewed OIDs for this repo in ONE SQLCipher call
    # instead of spawning N parallel PBKDF2 key derivations every cycle.
    REPO_SQL_ESC="${CURRENT_REPO//\'/\'\'}"
    declare -A REVIEWED_OIDS=()
    while IFS='|' read -r _pr _oid; do
        if [ -n "$_pr" ]; then
            REVIEWED_OIDS["$_pr"]="$_oid"
        fi
    done < <(execute_sql "SELECT pr_number, head_oid FROM pr_reviews WHERE repo='${REPO_SQL_ESC}';")

    # Iterate over each PR using a single jq @tsv pass, pre-filtering skipped/reviewed/locked
    # PRs before acquiring worker slots or spawning subshells.
    while IFS=$'\t' read -r PR HEAD_OID HEAD_REF_NAME BASE_REF_NAME; do
        [ -z "$PR" ] && continue

        if [ -n "$SKIP_PRS" ] && echo "$SKIP_PRS" | tr ',' '\n' | tr -d ' ' | grep -Fxq "${CURRENT_REPO}#${PR}"; then
            echo "----------------------------------------"
            echo "Skipping PR #$PR for $CURRENT_REPO - Excluded by SKIP_PRS configuration."
            continue
        fi

        if [ -n "$HEAD_OID" ] && [ "${REVIEWED_OIDS[$PR]}" == "$HEAD_OID" ]; then
            echo "----------------------------------------"
            echo "Skipping PR #$PR for $CURRENT_REPO - No new commits since last review (Hash: $HEAD_OID)."
            continue
        fi

        # Use flock to ensure we don't process the same PR concurrently across sessions
        LOCK_FILE="${OUT_DIR}/lock_${SAFE_REPO_NAME}_${PR}.lock"
        exec 8>"$LOCK_FILE"
        if ! flock -n 8; then
            exec 8>&-
            echo "----------------------------------------"
            echo "Skipping PR #$PR for $CURRENT_REPO - Already being processed by another session."
            continue
        fi

        # Re-check DB after taking the PR lock to close any TOCTOU window where another
        # session finished reviewing this PR between our bulk lookup and flock.
        LAST_OID=$(execute_sql "SELECT head_oid FROM pr_reviews WHERE repo='${REPO_SQL_ESC}' AND pr_number=${PR};")
        if [ -n "$HEAD_OID" ] && [ "$HEAD_OID" == "$LAST_OID" ]; then
            exec 8>&-
            echo "----------------------------------------"
            echo "Skipping PR #$PR for $CURRENT_REPO - No new commits since last review (Hash: $HEAD_OID)."
            continue
        fi

        AUTHOR_ASSOCIATION=$(gh api "repos/${CURRENT_REPO}/pulls/${PR}" --jq '.author_association' 2>/dev/null)
        if ! author_association_allowed "$AUTHOR_ASSOCIATION"; then
            exec 8>&-
            echo "----------------------------------------"
            echo "Skipping PR #$PR for $CURRENT_REPO - Author association (${AUTHOR_ASSOCIATION:-empty}) not in ALLOWED_AUTHOR_ASSOCIATIONS."
            continue
        fi

        # Throttle when MAX_WORKER is set: block until a global slot frees up.
        if [ "$MAX_WORKER" -gt 0 ]; then
            acquire_worker_slot
        fi

        (
            echo "----------------------------------------"
            echo "Preparing workspace for PR #$PR in $CURRENT_REPO..."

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
                echo "Failed to prepare workspace for PR #$PR in $CURRENT_REPO"
                rm -rf "$PR_WORKSPACE"
                exit 1
            fi
            cd "$PR_WORKSPACE" || exit 1

            echo "Checking out PR #$PR (Commit: $HEAD_OID)..."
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

            REVIEW_TIMEOUT=${REVIEW_TIMEOUT:-"30m"}
            echo "Running opencode analysis on PR #$PR for $CURRENT_REPO (Timeout: $REVIEW_TIMEOUT)..."

            PR_REPORT="${TMP_DIR}/report_${SAFE_REPO_NAME}-${PR}.txt"
            PR_METRICS="${TMP_DIR}/metrics_${SAFE_REPO_NAME}_${PR}.json"
            # Never allow output left by an interrupted earlier run to be ingested.
            rm -f "$PR_REPORT" "$PR_METRICS"

            # Export variables used in the prompt template
            export CURRENT_REPO PR_REPORT PR_METRICS REPORT_REPO PR HEAD_REF_NAME BASE_REF_NAME PR_WORKSPACE

            # Render templates with an explicit variable allowlist so unrelated env vars
            # (e.g. DB_PASSPHRASE, GITHUB_TOKEN) can never be expanded into prompts.
            BASE_ENVSUBST_VARS='${CURRENT_REPO} ${PR_REPORT} ${PR_METRICS} ${REPORT_REPO} ${PR} ${HEAD_REF_NAME} ${BASE_REF_NAME} ${PR_WORKSPACE}'
            PR_SUBMISSION_PHASE=$(envsubst "$BASE_ENVSUBST_VARS" < "$SUBMISSION_SNIPPET")
            export PR_SUBMISSION_PHASE

            # Prepare runner for systemd-nspawn
            envsubst "$BASE_ENVSUBST_VARS" < "${APP_DIR}/templates/discovery/discovery_template.txt" > "$PR_WORKSPACE/.opencode_discovery_prompt"
            envsubst '${CURRENT_REPO} ${PR_REPORT} ${PR_SUBMISSION_PHASE}' < "${APP_DIR}/templates/verifier/verifier_template.txt" > "$PR_WORKSPACE/.opencode_verifier_prompt"
            cp "${SCRIPT_DIR}/opencode_runner.sh" "$PR_WORKSPACE/.opencode_runner.sh"

            # Generate a valid, unique machine name (alphanumeric and dashes only).
            # nspawn names the host veth "vb-<machine>", capped at 15 chars (IFNAMSIZ),
            # so keep the machine name <= 12 chars to avoid truncation warnings.
            MACHINE_NAME="pr${PR}-$(tr -dc 'a-f0-9' < /dev/urandom | head -c 4)"
            if [ ${#MACHINE_NAME} -gt 12 ]; then
                MACHINE_NAME="pr$(tr -dc 'a-f0-9' < /dev/urandom | head -c 10)"
            fi

            # Run the bot in its own ephemeral nspawn container using overlayfs.
            # Close lock FDs 8 and 9 for the child so only this subshell owns them.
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
                /bin/bash -c "cd '$PR_WORKSPACE' && ./.opencode_runner.sh" > "${OUT_DIR}/nspawn_${SAFE_REPO_NAME}_${PR}.log" 2>&1 8>&- 9>&-
            EXIT_CODE=$?
            if [ "$EXIT_CODE" -ne 0 ]; then
                if [ $EXIT_CODE -eq 124 ] || [ $EXIT_CODE -eq 137 ]; then
                    echo "⚠️ Review for PR #$PR in $CURRENT_REPO timed out after $REVIEW_TIMEOUT."
                else
                    echo "⚠️ Review for PR #$PR in $CURRENT_REPO failed with exit code $EXIT_CODE."
                fi
                rm -f "$PR_REPORT" "$PR_METRICS"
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

            # Always clean up temporary flat files (including PR_METRICS when verifier deleted PR_REPORT)
            rm -f "$PR_REPORT" "$PR_METRICS"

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
        ) &

        # Release the parent's references to the PR and worker-slot lock FDs so
        # only the spawned worker subshell keeps those locks alive.
        exec 8>&-
        if [ "$MAX_WORKER" -gt 0 ]; then
            exec 9>&-
        fi
    done < <(printf '%s\n' "$PR_DATA" | jq -r '.[] | [.number, .headRefOid, .headRefName, .baseRefName] | @tsv')
    unset REVIEWED_OIDS
done

echo "Finished triggering PR review jobs at $(date)"
echo "=================================================="
