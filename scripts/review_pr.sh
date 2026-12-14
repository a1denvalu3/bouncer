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

CURRENT_REPO="$1"
PR="$2"

if [ -z "$CURRENT_REPO" ] || [ -z "$PR" ]; then
    echo "Usage: $0 <repository> <pr_number>"
    echo "Example: $0 cashubtc/nutshell 42"
    exit 1
fi

if ! [[ "$PR" =~ ^[0-9]+$ ]]; then
    echo "ERROR: PR number must be a positive integer (got '${PR}')."
    exit 1
fi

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

mkdir -p "$OUT_DIR"
cd "$APP_DIR" || exit 1

# Setup GitHub CLI auth
gh auth setup-git

echo "=================================================="
echo "Starting single PR review job at $(date)"
echo "Repository: $CURRENT_REPO"
echo "PR Number: $PR"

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

# Fetch specific PR details
PR_DATA=$(gh pr view "$PR" --json number,headRefOid,headRefName,baseRefName 2>/dev/null)

if [ -z "$PR_DATA" ]; then
    echo "PR #$PR not found in $CURRENT_REPO or other error occurred."
    exit 1
fi

IFS=$'\t' read -r HEAD_OID HEAD_REF_NAME BASE_REF_NAME < <(
    printf '%s\n' "$PR_DATA" | jq -r '[.headRefOid // "", .headRefName // "", .baseRefName // ""] | @tsv'
)

if [ -z "$HEAD_OID" ] || [ "$HEAD_OID" == "null" ]; then
    echo "Could not extract headRefOid for PR #$PR"
    exit 1
fi

LOCK_FILE="${OUT_DIR}/lock_${SAFE_REPO_NAME}_${PR}.lock"
exec 8>"$LOCK_FILE"
if ! flock -n 8; then
    echo "----------------------------------------"
    echo "PR #$PR for $CURRENT_REPO is currently being processed by another session. Exiting."
    exit 1
fi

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
# Fetch the PR's persistent refs/pull/N/head ref if the commit isn't already local:
# gh pr checkout fails for merged PRs whose head branch was deleted.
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
    /bin/bash -c "cd '$PR_WORKSPACE' && ./.opencode_runner.sh" > "${OUT_DIR}/nspawn_${SAFE_REPO_NAME}_${PR}.log" 2>&1 8>&-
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
rm -f "$PR_REPORT" "$PR_METRICS" "${OUT_DIR}/nspawn_${SAFE_REPO_NAME}_${PR}.log"

# Update the PR state in the database using the unified helper
REPO_SQL_ESC="${CURRENT_REPO//\'/\'\'}"
if ! execute_sql "INSERT OR REPLACE INTO pr_reviews (repo, pr_number, head_oid) VALUES ('${REPO_SQL_ESC}', ${PR}, '${HEAD_OID//\'/\'\'}');"; then
    echo "ERROR: Failed to record reviewed state for PR #$PR in database." >&2
    cd "$APP_DIR"
    rm -rf "$PR_WORKSPACE"
    exit 1
fi

# Cleanup
cd "$APP_DIR"
rm -rf "$PR_WORKSPACE"

echo "Finished PR review job at $(date)"
echo "=================================================="
