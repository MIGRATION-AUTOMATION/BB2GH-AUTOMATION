#!/usr/bin/env bash
# ------------------------------------------------------------------------------
# Bitbucket ↔ GitHub Migration Validation
#
# Validates:
#   1. GitHub repository exists
#   2. Branch count matches
#   3. Branch names match
#   4. Commit counts match for each branch
#   5. HEAD commit SHAs match for each branch
#
# Input CSV:
#
#   project-key,project-name,repo,github_org,github_repo,visibility
#
# Example:
#
#   "BBSMIG","bbs-migration-demo","calotracker","BB2GH-MIGRATION","gh2619-calotracker","private"
#   "BBSMIG","bbs-migration-demo","lab8","BB2GH-MIGRATION","gh2619-lab8","private"
#
# Additional CSV columns are ignored.
#
# Outputs:
#   validation-log-<timestamp>.txt
#   validation-summary-<timestamp>.csv
#   validation-summary-<timestamp>.md
#
# Environment:
#
#   BBS_BASE_URL
#       Example: http://20.121.201.167:7990
#
#   BBS_PAT
#       Bitbucket PAT - preferred authentication method
#
#   OR:
#       BBS_AUTH_TYPE=Basic
#       BBS_USERNAME
#       BBS_PASSWORD
#
#   BBS_DISABLE_SSL_VERIFY
#       Set to Y/YES/TRUE/1 for self-signed certificates
#
#   COMMIT_CHECK
#       true  = validate commit counts and SHAs
#       false = skip commit/SHA validation
#
#   FAIL_ON_VALIDATION_FAILURES
#       true  = return exit code 1 when discrepancies are found
#       false = return exit code 0 when validation completes
#
# Usage:
#
#   ./2_validation.sh
#
#   ./2_validation.sh -c repos-validated.csv
#
#   ./2_validation.sh \
#       -c repos-validated.csv \
#       -b http://20.121.201.167:7990
# ------------------------------------------------------------------------------

# IMPORTANT:
#
# Do NOT use "set -e" here.
#
# This script intentionally handles non-zero return codes from:
#   - gh
#   - curl
#   - arithmetic expressions
#   - background validation jobs
#
# Using "set -e" can cause a repository validation to terminate before
# the CSV result is written.
#
set -uo pipefail

# ------------------------------------------------------------------------------
# Configuration
# ------------------------------------------------------------------------------

CSV_PATH="./repos.csv"

BBS_BASE_URL="${BBS_BASE_URL:-}"

COMMIT_CHECK="${COMMIT_CHECK:-true}"

FAIL_ON_VALIDATION_FAILURES="${FAIL_ON_VALIDATION_FAILURES:-false}"

RUN_TIMESTAMP="$(date +'%Y%m%d-%H%M%S')"

LOG_FILE="validation-log-${RUN_TIMESTAMP}.txt"

SUMMARY_CSV="validation-summary-${RUN_TIMESTAMP}.csv"

SUMMARY_MD="validation-summary-${RUN_TIMESTAMP}.md"

# ------------------------------------------------------------------------------
# CLI arguments
# ------------------------------------------------------------------------------

while getopts ":c:b:" opt; do

    case "$opt" in

        c)
            CSV_PATH="$OPTARG"
            ;;

        b)
            BBS_BASE_URL="$OPTARG"
            ;;

        *)
            echo "Usage: $0 [-c repos.csv] [-b BBS_BASE_URL]" >&2
            exit 1
            ;;

    esac

done

# ------------------------------------------------------------------------------
# Colors
# ------------------------------------------------------------------------------

C_GREEN='\033[0;32m'
C_YELLOW='\033[1;33m'
C_BLUE='\033[0;34m'
C_RED='\033[0;31m'
C_NC='\033[0m'

# ------------------------------------------------------------------------------
# Logging
# ------------------------------------------------------------------------------

log_info() {
    echo -e "${C_BLUE}[INFO]${C_NC} $1" | tee -a "$LOG_FILE"
}

log_success() {
    echo -e "${C_GREEN}[OK]${C_NC} $1" | tee -a "$LOG_FILE"
}

log_warning() {
    echo -e "${C_YELLOW}[WARNING]${C_NC} $1" | tee -a "$LOG_FILE"
}

log_error() {
    echo -e "${C_RED}[ERROR]${C_NC} $1" | tee -a "$LOG_FILE" >&2
}

# ------------------------------------------------------------------------------
# Validate configuration
# ------------------------------------------------------------------------------

if [[ -z "$BBS_BASE_URL" ]]; then

    log_error \
        "BBS_BASE_URL is required. Pass -b or export BBS_BASE_URL."

    exit 1

fi

BASE_URL="${BBS_BASE_URL%/}"

# ------------------------------------------------------------------------------
# Required commands
# ------------------------------------------------------------------------------

if ! command -v curl >/dev/null 2>&1; then

    log_error "curl is required but was not found."

    exit 1

fi

if ! command -v jq >/dev/null 2>&1; then

    log_error "jq is required but was not found."

    exit 1

fi

if ! command -v gh >/dev/null 2>&1; then

    log_error "GitHub CLI 'gh' is required but was not found."

    exit 1

fi

# ------------------------------------------------------------------------------
# Bitbucket authentication
# ------------------------------------------------------------------------------

auth_header() {

    if [[ -n "${BBS_PAT:-}" ]]; then

        printf 'Authorization: Bearer %s' "$BBS_PAT"

        return 0

    fi

    if [[ "${BBS_AUTH_TYPE:-}" == "Basic" ]] &&
       [[ -n "${BBS_USERNAME:-}" ]] &&
       [[ -n "${BBS_PASSWORD:-}" ]]; then

        local b64

        b64="$(
            printf '%s:%s' \
                "$BBS_USERNAME" \
                "$BBS_PASSWORD" |
            base64 |
            tr -d '\r\n'
        )"

        printf 'Authorization: Basic %s' "$b64"

        return 0

    fi

    echo "[ERROR] Bitbucket authentication is not configured." >&2

    echo "[ERROR] Use BBS_PAT or BBS_AUTH_TYPE=Basic with BBS_USERNAME/BBS_PASSWORD." >&2

    return 1
}

# ------------------------------------------------------------------------------
# SSL configuration
# ------------------------------------------------------------------------------

DISABLE_SSL_VERIFY=false

case "${BBS_DISABLE_SSL_VERIFY:-}" in

    [Yy]|[Yy][Ee][Ss]|[Tt][Rr][Uu][Ee]|1)

        DISABLE_SSL_VERIFY=true
        ;;

esac

CURL_OPTS=(-sS)

if [[ "$DISABLE_SSL_VERIFY" == "true" ]]; then

    CURL_OPTS+=(--insecure)

fi

# ------------------------------------------------------------------------------
# curl helper
# ------------------------------------------------------------------------------

curl_json() {

    curl "${CURL_OPTS[@]}" \
        -H "$(auth_header)" \
        "$1"
}

# ------------------------------------------------------------------------------
# TLS check
# ------------------------------------------------------------------------------

check_tls() {

    if [[ "$DISABLE_SSL_VERIFY" == "true" ]]; then

        log_warning \
            "TLS certificate verification is DISABLED."

        return 0

    fi

    local probe
    local rc

    probe="$(
        curl -sS \
            -o /dev/null \
            "${BASE_URL}/rest/api/1.0/projects?limit=1" \
            2>&1
    )"

    rc=$?

    case "$rc" in

        35|51|58|59|60|66|77|83|91)

            log_error \
                "TLS/SSL certificate validation failed for ${BASE_URL}"

            log_error \
                "curl exit code: ${rc}"

            log_error \
                "Details: ${probe}"

            log_error \
                "Use BBS_DISABLE_SSL_VERIFY=Y if this is an intentional internal/self-signed certificate."

            exit 1
            ;;

    esac

    return 0
}

check_tls

# ------------------------------------------------------------------------------
# URL encode
# ------------------------------------------------------------------------------

urlencode_uri() {

    jq -rn \
        --arg s "$1" \
        '$s|@uri'
}

# ------------------------------------------------------------------------------
# Status marker
# ------------------------------------------------------------------------------

status_marker() {

    if [[ "$1" == "true" ]]; then

        echo "✅ Matching"

    else

        echo "❌ Not Matching"

    fi
}

# ------------------------------------------------------------------------------
# Repository slug cache
# ------------------------------------------------------------------------------

declare -A SLUG_CACHE=()

# ------------------------------------------------------------------------------
# Resolve Bitbucket repository slug
# ------------------------------------------------------------------------------

resolve_repo_slug() {

    local projectKey="$1"
    local value="$2"

    value="${value#"${value%%[![:space:]]*}"}"
    value="${value%"${value##*[![:space:]]}"}"

    projectKey="${projectKey#"${projectKey%%[![:space:]]*}"}"
    projectKey="${projectKey%"${projectKey##*[![:space:]]}"}"

    local cache_key="${projectKey}/${value}"

    if [[ -n "${SLUG_CACHE[$cache_key]:-}" ]]; then

        printf '%s' "${SLUG_CACHE[$cache_key]}"

        return 0

    fi

    local enc_project
    local enc_repo

    enc_project="$(urlencode_uri "$projectKey")"
    enc_repo="$(urlencode_uri "$value")"

    # --------------------------------------------------------------------------
    # Direct repository lookup
    # --------------------------------------------------------------------------

    local probe_file

    probe_file="$(mktemp)"

    local http_status

    http_status="$(
        curl "${CURL_OPTS[@]}" \
            -o "$probe_file" \
            -w '%{http_code}' \
            -H "$(auth_header)" \
            "${BASE_URL}/rest/api/1.0/projects/${enc_project}/repos/${enc_repo}" \
            2>/dev/null
    )"

    if [[ "$http_status" == "200" ]]; then

        local real_slug

        real_slug="$(
            jq -r '.slug // empty' \
                < "$probe_file" \
                2>/dev/null || true
        )"

        rm -f "$probe_file"

        if [[ -n "$real_slug" ]]; then

            if [[ "$real_slug" != "$value" ]]; then

                log_warning \
                    "'${value}' is a repository name, not a slug. Resolved to '${real_slug}' for ${projectKey}."

            fi

            SLUG_CACHE[$cache_key]="$real_slug"

            printf '%s' "$real_slug"

            return 0

        fi

    fi

    rm -f "$probe_file"

    # --------------------------------------------------------------------------
    # Search project repositories
    # --------------------------------------------------------------------------

    local start=0
    local found=""
    local response

    while :; do

        response="$(
            curl_json \
                "${BASE_URL}/rest/api/1.0/projects/${enc_project}/repos?limit=100&start=${start}" \
                2>/dev/null || true
        )"

        [[ -z "$response" ]] && break

        found="$(
            printf '%s' "$response" |
            jq -r \
                --arg name "$value" \
                '
                .values[]?
                | select(
                    ((.name // "") | ascii_downcase)
                    ==
                    ($name | ascii_downcase)
                )
                | .slug
                ' \
                2>/dev/null |
            head -n1 ||
            true
        )"

        [[ -n "$found" ]] && break

        local is_last

        is_last="$(
            printf '%s' "$response" |
            jq -r '.isLastPage // true' \
                2>/dev/null
        )"

        if [[ "$is_last" == "true" ]]; then
            break
        fi

        local next_start

        next_start="$(
            printf '%s' "$response" |
            jq -r '.nextPageStart // empty' \
                2>/dev/null
        )"

        [[ -z "$next_start" ]] && break

        start="$next_start"

    done

    # --------------------------------------------------------------------------
    # Fallback repository endpoint
    # --------------------------------------------------------------------------

    if [[ -z "$found" ]]; then

        local response2

        response2="$(
            curl "${CURL_OPTS[@]}" \
                -H "$(auth_header)" \
                "${BASE_URL}/rest/api/1.0/repos?projectkey=${enc_project}&name=${enc_repo}&limit=100" \
                2>/dev/null ||
            true
        )"

        if [[ -n "$response2" ]]; then

            found="$(
                printf '%s' "$response2" |
                jq -r \
                    --arg name "$value" \
                    --arg project "$projectKey" \
                    '
                    .values[]?
                    | select(
                        (
                            ((.project.key // "") | ascii_downcase)
                            ==
                            ($project | ascii_downcase)
                        )
                        and
                        (
                            ((.name // "") | ascii_downcase)
                            ==
                            ($name | ascii_downcase)
                        )
                    )
                    | .slug
                    ' \
                    2>/dev/null |
                head -n1 ||
                true
            )"

        fi

    fi

    if [[ -n "$found" ]]; then

        log_warning \
            "'${value}' is a repository name, not a slug. Resolved to '${found}' for ${projectKey}."

        SLUG_CACHE[$cache_key]="$found"

        printf '%s' "$found"

        return 0

    fi

    log_warning \
        "Could not resolve repository slug for ${projectKey}/${value}. Using '${value}' as slug."

    SLUG_CACHE[$cache_key]="$value"

    printf '%s' "$value"
}

# ------------------------------------------------------------------------------
# Get Bitbucket branches + HEAD SHAs
#
# Output:
#
#   branch-name<TAB>sha
# ------------------------------------------------------------------------------

get_bbs_branches_with_shas() {

    local projectKey="$1"
    local repoSlug="$2"

    local start=0

    local encProjectKey
    local encRepoSlug

    encProjectKey="$(urlencode_uri "$projectKey")"
    encRepoSlug="$(urlencode_uri "$repoSlug")"

    while :; do

        local response

        response="$(
            curl_json \
                "${BASE_URL}/rest/api/1.0/projects/${encProjectKey}/repos/${encRepoSlug}/branches?limit=500&start=${start}"
        )"

        if [[ $? -ne 0 || -z "$response" ]]; then

            echo "[ERROR] Failed to retrieve Bitbucket branches for ${projectKey}/${repoSlug}" >&2

            return 1

        fi

        printf '%s' "$response" |
        jq -r \
            '
            .values[]?
            |
            [.displayId, .latestCommit]
            |
            @tsv
            '

        local is_last

        is_last="$(
            printf '%s' "$response" |
            jq -r '.isLastPage // true'
        )"

        if [[ "$is_last" == "true" ]]; then
            break
        fi

        local next_start

        next_start="$(
            printf '%s' "$response" |
            jq -r '.nextPageStart // empty'
        )"

        [[ -z "$next_start" ]] && break

        start="$next_start"

    done
}

# ------------------------------------------------------------------------------
# Check GitHub repository
# ------------------------------------------------------------------------------

gh_repo_exists() {

    local org="$1"
    local repo="$2"

    gh api \
        -X GET \
        "/repos/${org}/${repo}" \
        >/dev/null 2>&1
}

# ------------------------------------------------------------------------------
# Get GitHub branches + HEAD SHAs
# ------------------------------------------------------------------------------

get_gh_branches_with_shas() {

    local org="$1"
    local repo="$2"

    gh api \
        "/repos/${org}/${repo}/branches" \
        --paginate |
    jq -r \
        '
        .[] |
        [.name, .commit.sha] |
        @tsv
        '
}

# ------------------------------------------------------------------------------
# Get Bitbucket commit count
# ------------------------------------------------------------------------------

get_bbs_commit_count() {

    local projectKey="$1"
    local repoSlug="$2"
    local branch="$3"

    local total=0
    local start=0
    local limit=1000

    local encProjectKey
    local encRepoSlug
    local encBranch

    encProjectKey="$(urlencode_uri "$projectKey")"
    encRepoSlug="$(urlencode_uri "$repoSlug")"
    encBranch="$(urlencode_uri "$branch")"

    while :; do

        local response

        response="$(
            curl_json \
                "${BASE_URL}/rest/api/1.0/projects/${encProjectKey}/repos/${encRepoSlug}/commits?until=${encBranch}&limit=${limit}&start=${start}"
        )"

        if [[ $? -ne 0 || -z "$response" ]]; then

            echo 0

            return 1

        fi

        local count

        count="$(
            printf '%s' "$response" |
            jq '.values | length' \
                2>/dev/null ||
            echo 0
        )"

        [[ "$count" =~ ^[0-9]+$ ]] || count=0

        total=$((total + count))

        local is_last

        is_last="$(
            printf '%s' "$response" |
            jq -r '.isLastPage // true'
        )"

        if [[ "$is_last" == "true" ]]; then
            break
        fi

        local next_start

        next_start="$(
            printf '%s' "$response" |
            jq -r '.nextPageStart // empty'
        )"

        [[ -z "$next_start" ]] && break

        start="$next_start"

    done

    echo "$total"
}

# ------------------------------------------------------------------------------
# Get GitHub commit count
# ------------------------------------------------------------------------------

get_gh_commit_count() {

    local org="$1"
    local repo="$2"
    local branch="$3"

    local total=0
    local page=1
    local per=100

    local encBranch

    encBranch="$(urlencode_uri "$branch")"

    while :; do

        local response

        response="$(
            gh api \
                "/repos/${org}/${repo}/commits?sha=${encBranch}&page=${page}&per_page=${per}" \
                2>/dev/null ||
            true
        )"

        if [[ -z "$response" ]]; then

            echo "$total"

            return 0

        fi

        local count

        count="$(
            printf '%s' "$response" |
            jq 'length' \
                2>/dev/null ||
            echo 0
        )"

        [[ "$count" =~ ^[0-9]+$ ]] || count=0

        total=$((total + count))

        if (( count < per )); then
            break
        fi

        page=$((page + 1))

    done

    echo "$total"
}

# ------------------------------------------------------------------------------
# CSV parser
#
# Supports quoted CSV fields and escaped double quotes.
# ------------------------------------------------------------------------------

parse_csv_line() {

    local line="$1"

    local field=""
    local in_quotes=false

    local -a fields=()

    local i
    local char
    local next

    for ((i=0; i<${#line}; i++)); do

        char="${line:$i:1}"
        next="${line:$((i+1)):1}"

        if [[ "$char" == '"' ]]; then

            if [[ "$in_quotes" == true ]]; then

                if [[ "$next" == '"' ]]; then

                    field+='"'

                    # DO NOT use ((i++))
                    #
                    # With "set -e", ((i++)) can return status 1
                    # when i is zero.
                    #
                    i=$((i + 1))

                else

                    in_quotes=false

                fi

            else

                in_quotes=true

            fi

        elif [[ "$char" == "," && "$in_quotes" == false ]]; then

            fields+=("$field")

            field=""

        else

            field+="$char"

        fi

    done

    fields+=("$field")

    printf '%s\n' "${fields[@]}"
}

# ------------------------------------------------------------------------------
# Remove quotes / whitespace
# ------------------------------------------------------------------------------

strip_quotes() {

    local value="$1"

    value="${value%$'\r'}"

    if [[ "$value" == \"* ]]; then
        value="${value#\"}"
    fi

    if [[ "$value" == *\" ]]; then
        value="${value%\"}"
    fi

    value="${value#"${value%%[![:space:]]*}"}"
    value="${value%"${value##*[![:space:]]}"}"

    printf '%s' "$value"
}

# ------------------------------------------------------------------------------
# Validate CSV exists
# ------------------------------------------------------------------------------

if [[ ! -f "$CSV_PATH" ]]; then

    log_error "CSV file not found: ${CSV_PATH}"

    exit 1

fi

if [[ ! -s "$CSV_PATH" ]]; then

    log_error "CSV file is empty: ${CSV_PATH}"

    exit 1

fi

# ------------------------------------------------------------------------------
# Read CSV header
# ------------------------------------------------------------------------------

IFS= read -r HEADER_LINE < "$CSV_PATH"

HEADER_LINE="${HEADER_LINE%$'\r'}"

HEADER_LINE="${HEADER_LINE#$'\xEF\xBB\xBF'}"

mapfile -t HEADER_FIELDS < <(
    parse_csv_line "$HEADER_LINE"
)

# ------------------------------------------------------------------------------
# Normalize header names
# ------------------------------------------------------------------------------

declare -A COLIDX=()

for idx in "${!HEADER_FIELDS[@]}"; do

    name="${HEADER_FIELDS[$idx]}"

    name="${name%$'\r'}"

    name="${name#$'\xEF\xBB\xBF'}"

    name="${name#\"}"
    name="${name%\"}"

    name="${name#"${name%%[![:space:]]*}"}"
    name="${name%"${name##*[![:space:]]}"}"

    COLIDX["$name"]="$idx"

done

# ------------------------------------------------------------------------------
# Required CSV columns
#
# visibility is optional.
# Additional columns are allowed.
# ------------------------------------------------------------------------------

REQUIRED_COLUMNS=(
    "project-key"
    "project-name"
    "repo"
    "github_org"
    "github_repo"
)

missing_cols=()

for col in "${REQUIRED_COLUMNS[@]}"; do

    if [[ ! -v "COLIDX[$col]" ]]; then

        missing_cols+=("$col")

    fi

done

if (( ${#missing_cols[@]} > 0 )); then

    log_error \
        "Missing required CSV column(s): ${missing_cols[*]}"

    log_error \
        "Detected CSV header:"

    printf '  [%s]\n' "${HEADER_FIELDS[@]}" >&2

    exit 1

fi

# ------------------------------------------------------------------------------
# Display CSV structure
# ------------------------------------------------------------------------------

log_info \
    "CSV contains ${#HEADER_FIELDS[@]} column(s)."

log_info \
    "Detected columns: $(IFS=', '; echo "${HEADER_FIELDS[*]}")"

# ------------------------------------------------------------------------------
# Initialize summary CSV
# ------------------------------------------------------------------------------

echo \
"github_org,github_repo,bbs_project_key,bbs_repo,branch_count_bbs,branch_count_gh,branch_count_match,commits_match_all,shas_match_all,gh_notes" \
> "$SUMMARY_CSV"

# ------------------------------------------------------------------------------
# Banner
# ------------------------------------------------------------------------------

echo
echo "=================================================="
echo " Bitbucket ↔ GitHub Migration Validation (CLI) "
echo "=================================================="
echo "Using CSV: ${CSV_PATH}"
echo "Using Bitbucket Base URL: ${BASE_URL}"
echo "Commit validation: ${COMMIT_CHECK}"
echo "Summary CSV: ${SUMMARY_CSV}"
echo "Summary MD: ${SUMMARY_MD}"
echo "=================================================="
echo

log_info "Starting validation..."

# ------------------------------------------------------------------------------
# Per-repository validation
# ------------------------------------------------------------------------------

validate_repo() {

    local bbsProjectKey="$1"
    local bbsRepoSlug="$2"
    local ghOrg="$3"
    local ghRepo="$4"
    local out_file="$5"

    {

        echo "============================================================"

        echo \
            "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] Validating repository"

        echo "Bitbucket: ${bbsProjectKey}/${bbsRepoSlug}"

        echo "GitHub:    ${ghOrg}/${ghRepo}"

        echo "============================================================"

        # ----------------------------------------------------------------------
        # A. GitHub repository existence
        # ----------------------------------------------------------------------

        local ghExists="yes"

        if ! gh_repo_exists "$ghOrg" "$ghRepo"; then

            echo \
                "❌ GitHub repository not found or inaccessible: ${ghOrg}/${ghRepo}"

            ghExists="no"

        else

            echo \
                "✅ GitHub repository exists: ${ghOrg}/${ghRepo}"

        fi

        # ----------------------------------------------------------------------
        # B. Get Bitbucket branches
        # ----------------------------------------------------------------------

        declare -A bbsSHAmap=()

        local bbsFetchOk="true"

        local bbs_branch_output

        bbs_branch_output="$(
            get_bbs_branches_with_shas \
                "$bbsProjectKey" \
                "$bbsRepoSlug" \
                2>&1
        )"

        local bbs_rc=$?

        if (( bbs_rc != 0 )); then

            echo "❌ Failed to retrieve Bitbucket branches."

            echo "$bbs_branch_output"

            bbsFetchOk="false"

        else

            while IFS=$'\t' read -r name sha; do

                if [[ -n "$name" ]]; then

                    bbsSHAmap["$name"]="$sha"

                fi

            done <<< "$bbs_branch_output"

        fi

        # ----------------------------------------------------------------------
        # C. Get GitHub branches
        # ----------------------------------------------------------------------

        declare -A ghSHAmap=()

        local ghFetchOk="true"

        if [[ "$ghExists" == "yes" ]]; then

            local gh_branch_output

            gh_branch_output="$(
                get_gh_branches_with_shas \
                    "$ghOrg" \
                    "$ghRepo" \
                    2>&1
            )"

            local gh_rc=$?

            if (( gh_rc != 0 )); then

                echo "❌ Failed to retrieve GitHub branches."

                echo "$gh_branch_output"

                ghFetchOk="false"

            else

                while IFS=$'\t' read -r name sha; do

                    if [[ -n "$name" ]]; then

                        ghSHAmap["$name"]="$sha"

                    fi

                done <<< "$gh_branch_output"

            fi

        else

            ghFetchOk="false"

        fi

        # ----------------------------------------------------------------------
        # D. Branch count
        # ----------------------------------------------------------------------

        local bbsBranchCount="${#bbsSHAmap[@]}"

        local ghBranchCount="${#ghSHAmap[@]}"

        local branchCountOk="false"

        if [[ "$bbsFetchOk" == "true" ]] &&
           [[ "$ghFetchOk" == "true" ]] &&
           (( bbsBranchCount == ghBranchCount )); then

            branchCountOk="true"

            echo \
                "✅ Branch Count MATCHED | BBS=${bbsBranchCount} GitHub=${ghBranchCount}"

        else

            echo \
                "❌ Branch Count MISMATCH | BBS=${bbsBranchCount} GitHub=${ghBranchCount}"

        fi

        # ----------------------------------------------------------------------
        # E. Missing branches
        # ----------------------------------------------------------------------

        local missingInGH=""
        local missingInBBS=""

        if (( ${#bbsSHAmap[@]} > 0 )); then

            missingInGH="$(
                comm -23 \
                    <(
                        printf '%s\n' "${!bbsSHAmap[@]}" |
                        sort
                    ) \
                    <(
                        printf '%s\n' "${!ghSHAmap[@]}" |
                        sort
                    ) ||
                true
            )"

        fi

        if (( ${#ghSHAmap[@]} > 0 )); then

            missingInBBS="$(
                comm -13 \
                    <(
                        printf '%s\n' "${!bbsSHAmap[@]}" |
                        sort
                    ) \
                    <(
                        printf '%s\n' "${!ghSHAmap[@]}" |
                        sort
                    ) ||
                true
            )"

        fi

        if [[ -n "$missingInGH" ]]; then

            echo "❌ Branches missing in GitHub:"

            while IFS= read -r branch; do
                [[ -n "$branch" ]] &&
                    echo "   - $branch"
            done <<< "$missingInGH"

        else

            echo "✅ No branches missing in GitHub"

        fi

        if [[ -n "$missingInBBS" ]]; then

            echo "❌ Extra branches in GitHub:"

            while IFS= read -r branch; do
                [[ -n "$branch" ]] &&
                    echo "   - $branch"
            done <<< "$missingInBBS"

        else

            echo "✅ No extra branches found in GitHub"

        fi

        # ----------------------------------------------------------------------
        # F. Commit and SHA validation
        # ----------------------------------------------------------------------

        local commitsMatchAll="false"
        local shasMatchAll="false"

        if [[ "${COMMIT_CHECK,,}" != "true" ]]; then

            commitsMatchAll="true"
            shasMatchAll="true"

            echo \
                "ℹ️ COMMIT_CHECK=false - skipping commit/SHA validation"

        elif [[ "$ghExists" != "yes" ]]; then

            echo \
                "❌ GitHub repository unavailable - cannot validate commits/SHA"

        elif [[ "$bbsFetchOk" != "true" ]]; then

            echo \
                "❌ Bitbucket branch retrieval failed - cannot validate commits/SHA"

        elif [[ "$ghFetchOk" != "true" ]]; then

            echo \
                "❌ GitHub branch retrieval failed - cannot validate commits/SHA"

        elif (( bbsBranchCount == 0 && ghBranchCount == 0 )); then

            echo \
                "ℹ️ Both repositories contain zero branches."

            commitsMatchAll="true"
            shasMatchAll="true"

        else

            local ghDefault=""
            local bbsDefault=""
            local validationBranch=""

            # ------------------------------------------------------------------
            # GitHub default branch
            # ------------------------------------------------------------------

            ghDefault="$(
                gh api \
                    "/repos/${ghOrg}/${ghRepo}" \
                    --jq '.default_branch' \
                    2>/dev/null ||
                true
            )"

            # ------------------------------------------------------------------
            # Bitbucket default branch
            # ------------------------------------------------------------------

            bbsDefault="$(
                curl_json \
                    "${BASE_URL}/rest/api/1.0/projects/$(urlencode_uri "$bbsProjectKey")/repos/$(urlencode_uri "$bbsRepoSlug")/branches/default" \
                    2>/dev/null |
                jq -r '.displayId // empty' \
                    2>/dev/null ||
                true
            )"

            if [[ -n "$ghDefault" ]] &&
               [[ -n "${ghSHAmap[$ghDefault]:-}" ||
                  -n "${bbsSHAmap[$ghDefault]:-}" ]]; then

                validationBranch="$ghDefault"

            elif [[ -n "$bbsDefault" ]] &&
                 [[ -n "${ghSHAmap[$bbsDefault]:-}" ||
                    -n "${bbsSHAmap[$bbsDefault]:-}" ]]; then

                validationBranch="$bbsDefault"

            fi

            # ------------------------------------------------------------------
            # Build branch list
            #
            # Validate every branch.
            # Default branch is checked first.
            # ------------------------------------------------------------------

            local -a branches_to_check=()

            if [[ -n "$validationBranch" ]]; then

                branches_to_check+=("$validationBranch")

            fi

            local name

            for name in "${!ghSHAmap[@]}"; do

                if [[ "$name" == "$validationBranch" ]]; then
                    continue
                fi

                branches_to_check+=("$name")

            done

            # Add Bitbucket-only branches so that they are explicitly
            # identified as missing from GitHub.

            for name in "${!bbsSHAmap[@]}"; do

                if [[ "$name" == "$validationBranch" ]]; then
                    continue
                fi

                if [[ -z "${ghSHAmap[$name]:-}" ]]; then

                    branches_to_check+=("$name")

                fi

            done

            echo \
                "ℹ️ Commit/SHA validation covering ${#branches_to_check[@]} branch(es)"

            if (( ${#branches_to_check[@]} == 0 )); then

                echo \
                    "ℹ️ No branches available for commit/SHA validation"

            else

                commitsMatchAll="true"
                shasMatchAll="true"

                local br

                for br in "${branches_to_check[@]}"; do

                    [[ -z "$br" ]] && continue

                    echo
                    echo "------------------------------------------------------------"
                    echo "Branch: ${br}"
                    echo "------------------------------------------------------------"

                    # ----------------------------------------------------------
                    # Branch exists on GitHub
                    # ----------------------------------------------------------

                    if [[ -z "${ghSHAmap[$br]:-}" ]]; then

                        echo \
                            "❌ Branch '${br}' is missing in GitHub"

                        commitsMatchAll="false"
                        shasMatchAll="false"

                        continue

                    fi

                    # ----------------------------------------------------------
                    # Branch exists in Bitbucket
                    # ----------------------------------------------------------

                    if [[ -z "${bbsSHAmap[$br]:-}" ]]; then

                        echo \
                            "❌ Branch '${br}' is missing in Bitbucket"

                        commitsMatchAll="false"
                        shasMatchAll="false"

                        continue

                    fi

                    # ----------------------------------------------------------
                    # Commit counts
                    # ----------------------------------------------------------

                    local bbsCount
                    local ghCount

                    bbsCount="$(
                        get_bbs_commit_count \
                            "$bbsProjectKey" \
                            "$bbsRepoSlug" \
                            "$br"
                    )"

                    ghCount="$(
                        get_gh_commit_count \
                            "$ghOrg" \
                            "$ghRepo" \
                            "$br"
                    )"

                    local countOk="false"

                    if [[ "$bbsCount" == "$ghCount" ]]; then

                        countOk="true"

                    fi

                    if [[ "$countOk" != "true" ]]; then

                        commitsMatchAll="false"

                    fi

                    echo \
                        "Branch '${br}': BBS Commits=${bbsCount} | GitHub Commits=${ghCount} | $(status_marker "$countOk")"

                    # ----------------------------------------------------------
                    # HEAD SHAs
                    # ----------------------------------------------------------

                    local bbsSha="${bbsSHAmap[$br]:-}"
                    local ghSha="${ghSHAmap[$br]:-}"

                    local shaOk="false"

                    if [[ -n "$bbsSha" ]] &&
                       [[ -n "$ghSha" ]] &&
                       [[ "$bbsSha" == "$ghSha" ]]; then

                        shaOk="true"

                    fi

                    if [[ "$shaOk" != "true" ]]; then

                        shasMatchAll="false"

                    fi

                    echo \
                        "Branch '${br}': BBS SHA=${bbsSha} | GitHub SHA=${ghSha} | $(status_marker "$shaOk")"

                done

            fi

        fi

        # ----------------------------------------------------------------------
        # Notes
        # ----------------------------------------------------------------------

        local gh_notes=""

        if [[ "$ghExists" == "no" ]]; then

            gh_notes="repo not found or no access"

        elif [[ "$bbsFetchOk" != "true" ]]; then

            gh_notes="failed to retrieve Bitbucket branches"

        elif [[ "$ghFetchOk" != "true" ]]; then

            gh_notes="failed to retrieve GitHub branches"

        elif (( bbsBranchCount != ghBranchCount )); then

            gh_notes="branch count mismatch"

        elif [[ -n "$missingInGH" ]]; then

            gh_notes="branches missing in GitHub"

        elif [[ -n "$missingInBBS" ]]; then

            gh_notes="extra branches in GitHub"

        fi

        # ----------------------------------------------------------------------
        # Final repository result
        # ----------------------------------------------------------------------

        local repoPassed="false"

        if [[ "$branchCountOk" == "true" ]] &&
           [[ "$commitsMatchAll" == "true" ]] &&
           [[ "$shasMatchAll" == "true" ]]; then

            repoPassed="true"

            echo
            echo \
                "✅ VALIDATION PASSED: ${ghOrg}/${ghRepo}"

        else

            echo
            echo \
                "❌ VALIDATION FAILED/DISCREPANCY: ${ghOrg}/${ghRepo}"

        fi

        # ----------------------------------------------------------------------
        # CSV result
        #
        # IMPORTANT:
        #
        # The collector searches for this exact CSV: prefix.
        # This line must always be produced unless the process itself crashes.
        # ----------------------------------------------------------------------

        printf \
            'CSV:%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n' \
            "$ghOrg" \
            "$ghRepo" \
            "$bbsProjectKey" \
            "$bbsRepoSlug" \
            "$bbsBranchCount" \
            "$ghBranchCount" \
            "$branchCountOk" \
            "$commitsMatchAll" \
            "$shasMatchAll" \
            "$gh_notes"

        echo "RESULT: ${repoPassed}"

    } > "$out_file" 2>&1
}

# ------------------------------------------------------------------------------
# Arrays for background jobs
# ------------------------------------------------------------------------------

declare -a PIDS=()
declare -a OUTFILES=()
declare -a REPO_NAMES=()

repo_index=0

# ------------------------------------------------------------------------------
# Read repository CSV
#
# IMPORTANT:
#
# Your actual migration CSV has 6 columns:
#
#   project-key
#   project-name
#   repo
#   github_org
#   github_repo
#   visibility
#
# We use the header indexes, so additional columns are supported.
# ------------------------------------------------------------------------------

while IFS= read -r line || [[ -n "$line" ]]; do

    # --------------------------------------------------------------------------
    # Ignore blank lines
    # --------------------------------------------------------------------------

    if [[ -z "${line//[[:space:]]/}" ]]; then
        continue
    fi

    # --------------------------------------------------------------------------
    # Ignore informational lines accidentally included in the CSV.
    #
    # Example:
    #
    # Reading migration output: /some/path/file.csv
    #
    # This is NOT a CSV repository row.
    # --------------------------------------------------------------------------

    trimmed_line="$(
        printf '%s' "$line" |
        sed 's/^[[:space:]]*//'
    )"

    if [[ "$trimmed_line" != \"* ]]; then

        log_info \
            "Skipping non-CSV line: ${line}"

        continue

    fi

    # --------------------------------------------------------------------------
    # Parse CSV
    # --------------------------------------------------------------------------

    mapfile -t F < <(
        parse_csv_line "$line"
    )

    # --------------------------------------------------------------------------
    # Require at least 5 columns.
    #
    # Sixth column "visibility" and any future columns are allowed.
    # --------------------------------------------------------------------------

    if (( ${#F[@]} < 5 )); then

        log_warning \
            "Skipping malformed CSV row (${#F[@]} field(s)): ${line}"

        continue

    fi

    # --------------------------------------------------------------------------
    # Read fields based on header positions.
    # --------------------------------------------------------------------------

    bbsProjectKey="$(
        strip_quotes \
            "${F[${COLIDX[project-key]}]:-}"
    )"

    bbsProjectName="$(
        strip_quotes \
            "${F[${COLIDX[project-name]}]:-}"
    )"

    bbsRepoSlug="$(
        strip_quotes \
            "${F[${COLIDX[repo]}]:-}"
    )"

    ghOrg="$(
        strip_quotes \
            "${F[${COLIDX[github_org]}]:-}"
    )"

    ghRepo="$(
        strip_quotes \
            "${F[${COLIDX[github_repo]}]:-}"
    )"

    # visibility is intentionally ignored.

    # --------------------------------------------------------------------------
    # Validate required values
    # --------------------------------------------------------------------------

    if [[ -z "$bbsProjectKey" ||
          -z "$bbsRepoSlug" ||
          -z "$ghOrg" ||
          -z "$ghRepo" ]]; then

        log_warning \
            "Skipping CSV row with missing required values: ${line}"

        continue

    fi

    # --------------------------------------------------------------------------
    # Debug / informational output
    # --------------------------------------------------------------------------

    log_info \
        "Repository ${repo_index}:"

    log_info \
        "  Project Key : ${bbsProjectKey}"

    log_info \
        "  Project Name: ${bbsProjectName}"

    log_info \
        "  BBS Repo    : ${bbsRepoSlug}"

    log_info \
        "  GitHub Org  : ${ghOrg}"

    log_info \
        "  GitHub Repo : ${ghRepo}"

    # --------------------------------------------------------------------------
    # Resolve Bitbucket slug
    # --------------------------------------------------------------------------

    resolvedSlug="$(
        resolve_repo_slug \
            "$bbsProjectKey" \
            "$bbsRepoSlug"
    )"

    bbsRepoSlug="$resolvedSlug"

    # --------------------------------------------------------------------------
    # Temporary output
    # --------------------------------------------------------------------------

    tmp_out="$(mktemp)"

    OUTFILES+=("$tmp_out")

    REPO_NAMES+=("${ghOrg}/${ghRepo}")

    # --------------------------------------------------------------------------
    # Start validation in background
    # --------------------------------------------------------------------------

    validate_repo \
        "$bbsProjectKey" \
        "$bbsRepoSlug" \
        "$ghOrg" \
        "$ghRepo" \
        "$tmp_out" &

    PIDS+=("$!")

    repo_index=$((repo_index + 1))

done < <(
    tail -n +2 "$CSV_PATH"
)

# ------------------------------------------------------------------------------
# Validation jobs launched
# ------------------------------------------------------------------------------

echo
echo "============================================================"
echo "Validation jobs launched: ${#PIDS[@]}"
echo "============================================================"
echo

# ------------------------------------------------------------------------------
# No repositories
# ------------------------------------------------------------------------------

if (( ${#PIDS[@]} == 0 )); then

    log_error \
        "No repositories were submitted for validation."

    log_error \
        "Check the CSV format and required columns."

    exit 1

fi

# ------------------------------------------------------------------------------
# Collect background validation jobs
# ------------------------------------------------------------------------------

validation_process_failures=0

validation_results_found=0

for i in "${!PIDS[@]}"; do

    pid="${PIDS[$i]}"

    out="${OUTFILES[$i]}"

    repo_name="${REPO_NAMES[$i]}"

    echo
    echo "------------------------------------------------------------"
    echo "Collecting result for: ${repo_name}"
    echo "PID: ${pid}"
    echo "------------------------------------------------------------"

    # --------------------------------------------------------------------------
    # Wait for validation process
    # --------------------------------------------------------------------------

    if wait "$pid"; then

        log_info \
            "Validation process completed: ${repo_name}"

    else

        rc=$?

        validation_process_failures=$(
            (validation_process_failures + 1)
        )

        log_error \
            "Validation process FAILED for ${repo_name} with exit code ${rc}"

    fi

    # --------------------------------------------------------------------------
    # Ensure output exists
    # --------------------------------------------------------------------------

    if [[ ! -f "$out" ]]; then

        log_error \
            "No validation output file generated for ${repo_name}"

        continue

    fi

    # --------------------------------------------------------------------------
    # Look for CSV result
    # --------------------------------------------------------------------------

    if grep -q '^CSV:' "$out"; then

        # Display all normal validation logs.
        grep -v '^CSV:' "$out" |
            tee -a "$LOG_FILE"

        # Get the last CSV result line.
        csv_line="$(
            grep '^CSV:' "$out" |
            tail -n1
        )"

        if [[ -n "$csv_line" ]]; then

            printf '%s\n' \
                "${csv_line#CSV:}" \
                >> "$SUMMARY_CSV"

            validation_results_found=$(
                (validation_results_found + 1)
            )

            log_success \
                "Validation result recorded for ${repo_name}"

        else

            log_error \
                "CSV result was empty for ${repo_name}"

        fi

    else

        # ----------------------------------------------------------------------
        # No CSV result means the validation function exited unexpectedly.
        # ----------------------------------------------------------------------

        log_error \
            "No CSV result generated for ${repo_name}"

        log_error \
            "Raw validation output:"

        cat "$out" |
            tee -a "$LOG_FILE"

    fi

    rm -f "$out"

done

# ------------------------------------------------------------------------------
# Validation process summary
# ------------------------------------------------------------------------------

echo
echo "============================================================"
echo "Validation processes completed"
echo "============================================================"
echo "Jobs launched:       ${#PIDS[@]}"
echo "Results recorded:    ${validation_results_found}"
echo "Process failures:    ${validation_process_failures}"
echo "============================================================"

# ------------------------------------------------------------------------------
# Raw summary CSV
# ------------------------------------------------------------------------------

echo
echo "============================================================"
echo "Validation Summary CSV"
echo "============================================================"

cat "$SUMMARY_CSV"

echo "============================================================"

# ------------------------------------------------------------------------------
# Generate Markdown summary
# ------------------------------------------------------------------------------

{
    echo "| GitHub Repo | BBS Repo | Branches (BBS/GH) | Count ✓ | Commits ✓ | SHAs ✓ | Notes |"

    echo "|---|---|---:|:---:|:---:|:---:|---|"

    tail -n +2 "$SUMMARY_CSV" |
    while IFS=',' read -r \
        ghOrg \
        ghRepo \
        bbsKey \
        bbsRepo \
        bcB \
        ghC \
        bcOk \
        commitsOk \
        shaOk \
        notes; do

        [[ -z "$ghOrg" && -z "$ghRepo" ]] && continue

        count_marker="❌"
        commits_marker="❌"
        sha_marker="❌"

        if [[ "$bcOk" == "true" ]]; then
            count_marker="✅"
        fi

        if [[ "$commitsOk" == "true" ]]; then
            commits_marker="✅"
        fi

        if [[ "$shaOk" == "true" ]]; then
            sha_marker="✅"
        fi

        printf \
            "| %s/%s | %s/%s | %s/%s | %s | %s | %s | %s |\n" \
            "$ghOrg" \
            "$ghRepo" \
            "$bbsKey" \
            "$bbsRepo" \
            "$bcB" \
            "$ghC" \
            "$count_marker" \
            "$commits_marker" \
            "$sha_marker" \
            "$notes"

    done

} > "$SUMMARY_MD"

# ------------------------------------------------------------------------------
# Display Markdown summary
# ------------------------------------------------------------------------------

echo
echo "======================= SUMMARY ==========================="

cat "$SUMMARY_MD"

echo "============================================================"

# ------------------------------------------------------------------------------
# Calculate statistics
# ------------------------------------------------------------------------------

total_validated="$(
    awk -F',' '
        NR > 1 && NF >= 9 {
            c++
        }
        END {
            print c+0
        }
    ' "$SUMMARY_CSV"
)"

passed="$(
    awk -F',' '
        NR > 1 &&
        $7 == "true" &&
        $8 == "true" &&
        $9 == "true" {
            c++
        }
        END {
            print c+0
        }
    ' "$SUMMARY_CSV"
)"

failed=$((total_validated - passed))

# ------------------------------------------------------------------------------
# Final result
# ------------------------------------------------------------------------------

echo
echo "============================================================"
echo " FINAL VALIDATION RESULT"
echo "============================================================"
echo "Total repositories submitted: ${#PIDS[@]}"
echo "Total repositories validated: ${total_validated}"
echo "Fully matching:               ${passed}"
echo "With discrepancies:           ${failed}"
echo "Validation process failures:  ${validation_process_failures}"
echo "============================================================"

# ------------------------------------------------------------------------------
# GitHub Actions annotations
# ------------------------------------------------------------------------------

if (( total_validated == 0 )); then

    echo \
        "::error::No repository validation results were generated."

    echo \
        "::error::Repositories submitted: ${#PIDS[@]}"

    echo \
        "::error::Validation results recorded: ${validation_results_found}"

    echo \
        "::error::Validation process failures: ${validation_process_failures}"

    echo \
        "::error::Check ${LOG_FILE} for detailed validation errors."

    exit 1

fi

# ------------------------------------------------------------------------------
# All passed
# ------------------------------------------------------------------------------

if (( failed == 0 )); then

    echo \
        "::notice::All ${total_validated} repositories validated successfully (branches, commits and SHAs match)"

# ------------------------------------------------------------------------------
# All failed
# ------------------------------------------------------------------------------

elif (( passed == 0 )); then

    echo \
        "::error::All ${total_validated} repositories have validation discrepancies"

    awk -F',' '
        NR > 1 &&
        !(
            $7 == "true" &&
            $8 == "true" &&
            $9 == "true"
        ) {
            printf \
                "::error::Validation discrepancy: %s/%s (%s)\n",
                $1,
                $2,
                $10
        }
    ' "$SUMMARY_CSV"

# ------------------------------------------------------------------------------
# Mixed result
# ------------------------------------------------------------------------------

else

    echo \
        "::warning::Validation completed with discrepancies: ${passed} matched, ${failed} with issues (of ${total_validated})"

    awk -F',' '
        NR > 1 &&
        !(
            $7 == "true" &&
            $8 == "true" &&
            $9 == "true"
        ) {
            printf \
                "::warning::Validation discrepancy: %s/%s (%s)\n",
                $1,
                $2,
                $10
        }
    ' "$SUMMARY_CSV"

fi

# ------------------------------------------------------------------------------
# Optional failure behavior
# ------------------------------------------------------------------------------

if [[ "${FAIL_ON_VALIDATION_FAILURES,,}" == "true" ]] &&
   (( failed > 0 )); then

    echo \
        "::error::FAIL_ON_VALIDATION_FAILURES=true and ${failed} repository(ies) failed validation."

    exit 1

fi

exit 0
