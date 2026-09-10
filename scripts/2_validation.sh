#!/usr/bin/env bash
# ------------------------------------------------------------------------------
# Bitbucket -> GitHub Migration Validation
#
# Validates:
#   1. Branch counts
#   2. Branch names
#   3. Commit counts
#   4. Branch HEAD SHAs
#
# Supports BOTH CSV formats:
#
# FORMAT 1 - Full 12-column repos-validated.csv:
# project-key,project-name,repo,url,last-commit-date,repo-size-in-bytes,
# attachments-size-in-bytes,is-archived,pr-count,github_org,github_repo,
# gh_repo_visibility
#
# FORMAT 2 - Migration output 6-column rows:
# project-key,project-name,repo,github_org,github_repo,gh_repo_visibility
#
# Also ignores non-CSV informational lines such as:
#   Reading migration output: /path/file.csv
#
# Environment:
#   BBS_BASE_URL
#   BBS_PAT
#
# OR:
#   BBS_AUTH_TYPE=Basic
#   BBS_USERNAME
#   BBS_PASSWORD
#
# GitHub:
#   gh CLI must already be authenticated.
#
# Usage:
#   ./2_validation.sh [-c repos.csv] [-b http://bitbucket.example.com:7990]
#
# Optional:
#   COMMIT_CHECK=true|false
#   FAIL_ON_VALIDATION_FAILURES=true|false
#   BBS_DISABLE_SSL_VERIFY=true
# ------------------------------------------------------------------------------

set -euo pipefail

CSV_PATH="./repos.csv"
BBS_BASE_URL="${BBS_BASE_URL:-}"

COMMIT_CHECK="${COMMIT_CHECK:-true}"
FAIL_ON_VALIDATION_FAILURES="${FAIL_ON_VALIDATION_FAILURES:-false}"

while getopts ":c:b:" opt; do
    case "$opt" in
        c)
            CSV_PATH="$OPTARG"
            ;;
        b)
            BBS_BASE_URL="$OPTARG"
            ;;
        *)
            echo "Usage: $0 [-c repos.csv] [-b BBS_BASE_URL]"
            exit 1
            ;;
    esac
done

LOG_FILE="validation-log-$(date +'%Y%m%d-%H%M%S').txt"
SUMMARY_CSV="validation-summary-$(date +'%Y%m%d-%H%M%S').csv"
SUMMARY_MD="${SUMMARY_CSV%.csv}.md"

C_GREEN='\033[0;32m'
C_YELLOW='\033[1;33m'
C_BLUE='\033[0;34m'
C_RED='\033[0;31m'
C_NC='\033[0m'

log_info() {
    echo -e "${C_BLUE}[INFO]${C_NC} $*" | tee -a "$LOG_FILE"
}

log_success() {
    echo -e "${C_GREEN}[OK]${C_NC} $*" | tee -a "$LOG_FILE"
}

log_warning() {
    echo -e "${C_YELLOW}[WARNING]${C_NC} $*" | tee -a "$LOG_FILE"
}

log_error() {
    echo -e "${C_RED}[ERROR]${C_NC} $*" | tee -a "$LOG_FILE" >&2
}

# ------------------------------------------------------------------------------
# Basic validation
# ------------------------------------------------------------------------------

if [[ -z "$BBS_BASE_URL" ]]; then
    log_error "BBS_BASE_URL is required."
    log_error "Use -b http://host:7990 or export BBS_BASE_URL."
    exit 1
fi

BASE_URL="${BBS_BASE_URL%/}"

if [[ ! -f "$CSV_PATH" ]]; then
    log_error "CSV file not found: $CSV_PATH"
    exit 1
fi

if [[ ! -s "$CSV_PATH" ]]; then
    log_error "CSV file is empty: $CSV_PATH"
    exit 1
fi

# ------------------------------------------------------------------------------
# Curl / TLS
# ------------------------------------------------------------------------------

DISABLE_SSL_VERIFY=false

case "${BBS_DISABLE_SSL_VERIFY:-}" in
    [Yy]|[Yy][Ee][Ss]|[Tt][Rr][Uu][Ee]|1)
        DISABLE_SSL_VERIFY=true
        ;;
esac

CURL_OPTS=(-sS)

if $DISABLE_SSL_VERIFY; then
    CURL_OPTS+=(--insecure)
fi

# ------------------------------------------------------------------------------
# Bitbucket authentication
# ------------------------------------------------------------------------------

auth_header() {

    if [[ -n "${BBS_PAT:-}" ]]; then
        printf "Authorization: Bearer %s" "$BBS_PAT"

    elif [[ "${BBS_AUTH_TYPE:-}" == "Basic" &&
            -n "${BBS_USERNAME:-}" &&
            -n "${BBS_PASSWORD:-}" ]]; then

        local b64
        b64="$(printf '%s:%s' \
            "$BBS_USERNAME" \
            "$BBS_PASSWORD" |
            base64 | tr -d '\n')"

        printf "Authorization: Basic %s" "$b64"

    else
        echo "[ERROR] Bitbucket authentication is not configured." >&2
        echo "[ERROR] Use BBS_PAT or BBS_AUTH_TYPE=Basic with BBS_USERNAME/BBS_PASSWORD." >&2
        exit 1
    fi
}

curl_json() {
    curl "${CURL_OPTS[@]}" \
        -H "$(auth_header)" \
        "$1"
}

# ------------------------------------------------------------------------------
# TLS check
# ------------------------------------------------------------------------------

check_tls() {

    if $DISABLE_SSL_VERIFY; then
        log_warning "TLS certificate verification is DISABLED."
        return 0
    fi

    local probe rc

    probe="$(
        curl -sS \
            -o /dev/null \
            "${BASE_URL}/rest/api/1.0/projects?limit=1" \
            2>&1
    )"

    rc=$?

    case "$rc" in
        35|51|58|59|60|66|77|83|91)
            log_error "TLS/SSL certificate validation failed."
            log_error "curl exit code: $rc"
            log_error "$probe"
            log_error "If this is an intentional internal/self-signed certificate, use:"
            log_error "BBS_DISABLE_SSL_VERIFY=true"
            exit 1
            ;;
    esac
}

check_tls

# ------------------------------------------------------------------------------
# URL encoding
# ------------------------------------------------------------------------------

urlencode_uri() {
    jq -rn --arg s "$1" '$s|@uri'
}

# ------------------------------------------------------------------------------
# Bitbucket repository slug resolution
# ------------------------------------------------------------------------------

declare -A SLUG_CACHE=()

resolve_repo_slug() {

    local project_key="$1"
    local repo_value="$2"

    project_key="${project_key#"${project_key%%[![:space:]]*}"}"
    project_key="${project_key%"${project_key##*[![:space:]]}"}"

    repo_value="${repo_value#"${repo_value%%[![:space:]]*}"}"
    repo_value="${repo_value%"${repo_value##*[![:space:]]}"}"

    local cache_key="${project_key}/${repo_value}"

    if [[ -n "${SLUG_CACHE[$cache_key]:-}" ]]; then
        printf '%s' "${SLUG_CACHE[$cache_key]}"
        return 0
    fi

    local enc_project
    local enc_repo
    local response
    local status
    local temp_file

    enc_project="$(urlencode_uri "$project_key")"
    enc_repo="$(urlencode_uri "$repo_value")"

    temp_file="$(mktemp)"

    status="$(
        curl "${CURL_OPTS[@]}" \
            -o "$temp_file" \
            -w '%{http_code}' \
            -H "$(auth_header)" \
            "${BASE_URL}/rest/api/1.0/projects/${enc_project}/repos/${enc_repo}" \
            2>/dev/null || echo "000"
    )"

    if [[ "$status" == "200" ]]; then

        local real_slug

        real_slug="$(
            jq -r '.slug // empty' \
                < "$temp_file" \
                2>/dev/null || true
        )"

        rm -f "$temp_file"

        if [[ -n "$real_slug" ]]; then

            if [[ "$real_slug" != "$repo_value" ]]; then
                log_warning \
                    "'$repo_value' is a repository name rather than a slug. " \
                    "Resolved to '$real_slug'."
            fi

            SLUG_CACHE[$cache_key]="$real_slug"

            printf '%s' "$real_slug"
            return 0
        fi
    fi

    rm -f "$temp_file"

    # --------------------------------------------------------------------------
    # Search repositories inside the project
    # --------------------------------------------------------------------------

    local start=0
    local found=""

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
                --arg name "$repo_value" \
                '
                .values[]?
                | select(
                    ((.name // "") | ascii_downcase)
                    ==
                    ($name | ascii_downcase)
                  )
                | .slug
                ' |
            head -n1 ||
            true
        )"

        [[ -n "$found" ]] && break

        local is_last
        is_last="$(
            printf '%s' "$response" |
            jq -r '.isLastPage // true'
        )"

        [[ "$is_last" == "true" ]] && break

        local next_start

        next_start="$(
            printf '%s' "$response" |
            jq -r '.nextPageStart // empty'
        )"

        [[ -z "$next_start" ]] && break

        start="$next_start"
    done

    if [[ -n "$found" ]]; then

        log_warning \
            "Repository '$repo_value' resolved to slug '$found' " \
            "for project '$project_key'."

        SLUG_CACHE[$cache_key]="$found"

        printf '%s' "$found"
        return 0
    fi

    # If not found, preserve the supplied value.
    SLUG_CACHE[$cache_key]="$repo_value"

    printf '%s' "$repo_value"
}

# ------------------------------------------------------------------------------
# CSV parser
#
# RFC-4180 style parser supporting:
#   "abc","def","ghi"
#   abc,def,ghi
#   fields containing commas inside quotes
# ------------------------------------------------------------------------------

parse_csv_line() {

    local line="$1"

    local -a fields=()

    local field=""
    local in_quotes=false
    local char
    local next
    local i

    for ((i=0; i<${#line}; i++)); do

        char="${line:$i:1}"
        next="${line:$((i+1)):1}"

        if [[ "$char" == '"' ]]; then

            if [[ "$in_quotes" == true ]]; then

                if [[ "$next" == '"' ]]; then
                    field+='"'
                    ((i++))
                else
                    in_quotes=false
                fi

            else
                in_quotes=true
            fi

        elif [[ "$char" == ',' && "$in_quotes" == false ]]; then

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
# Trim whitespace / quotes
# ------------------------------------------------------------------------------

clean_field() {

    local value="$1"

    value="${value%$'\r'}"

    value="${value#"${value%%[![:space:]]*}"}"
    value="${value%"${value##*[![:space:]]}"}"

    if [[ "$value" == \"* && "$value" == *\" ]]; then
        value="${value#\"}"
        value="${value%\"}"
    fi

    value="${value#"${value%%[![:space:]]*}"}"
    value="${value%"${value##*[![:space:]]}"}"

    printf '%s' "$value"
}

# ------------------------------------------------------------------------------
# Detect whether line is actually CSV
# ------------------------------------------------------------------------------

is_probably_csv_line() {

    local line="$1"

    # Ignore blank lines.
    [[ -z "${line//[[:space:]]/}" ]] && return 1

    # Ignore informational output.
    case "$line" in
        Reading\ migration\ output:*)
            return 1
            ;;
        \[*)
            return 1
            ;;
    esac

    # CSV should contain at least one comma.
    [[ "$line" == *,* ]]
}

# ------------------------------------------------------------------------------
# Read CSV
#
# The previous implementation expected:
#
#   project-key
#   repo
#   github_org
#   github_repo
#
# at fixed positions.
#
# This implementation instead supports:
#
# 12-column named CSV
# AND
# 6-column migration output CSV.
# ------------------------------------------------------------------------------

declare -a VALIDATION_ROWS=()

CSV_MODE=""

detect_csv_mode() {

    local first_line="$1"

    first_line="${first_line%$'\r'}"

    local -a fields

    mapfile -t fields < <(
        parse_csv_line "$first_line"
    )

    local field_count="${#fields[@]}"

    local normalized_header=""

    local field

    for field in "${fields[@]}"; do
        field="$(clean_field "$field")"
        normalized_header+="${field},"
    done

    normalized_header="${normalized_header%,}"

    # --------------------------------------------------------------------------
    # Header-based format
    # --------------------------------------------------------------------------

    if [[ "$normalized_header" == *"project-key"* &&
          "$normalized_header" == *"github_org"* &&
          "$normalized_header" == *"github_repo"* ]]; then

        CSV_MODE="HEADER"

        log_info "Detected named CSV format."
        log_info "CSV contains ${field_count} column(s)."
        log_info "Detected columns: ${normalized_header}"

        return 0
    fi

    # --------------------------------------------------------------------------
    # Six-column migration output format
    # --------------------------------------------------------------------------

    if (( field_count == 6 )); then

        CSV_MODE="SIX_COLUMN"

        log_info "Detected 6-column migration-output CSV format."
        log_info "Mapping:"
        log_info "  1 = project-key"
        log_info "  2 = project-name"
        log_info "  3 = repo"
        log_info "  4 = github_org"
        log_info "  5 = github_repo"
        log_info "  6 = gh_repo_visibility"

        return 0
    fi

    CSV_MODE="UNKNOWN"

    return 1
}

# ------------------------------------------------------------------------------
# Read first non-empty/non-informational line
# ------------------------------------------------------------------------------

FIRST_DATA_LINE=""

while IFS= read -r raw_line; do

    raw_line="${raw_line%$'\r'}"

    if ! is_probably_csv_line "$raw_line"; then
        continue
    fi

    FIRST_DATA_LINE="$raw_line"
    break

done < "$CSV_PATH"

if [[ -z "$FIRST_DATA_LINE" ]]; then
    log_error "No usable CSV rows found in $CSV_PATH"
    exit 1
fi

# ------------------------------------------------------------------------------
# Detect format
# ------------------------------------------------------------------------------

if ! detect_csv_mode "$FIRST_DATA_LINE"; then

    log_error "Unable to detect CSV format."
    log_error "First usable line:"
    log_error "$FIRST_DATA_LINE"

    exit 1
fi

# ------------------------------------------------------------------------------
# Build column indexes for named CSV
# ------------------------------------------------------------------------------

declare -A COLIDX=()

if [[ "$CSV_MODE" == "HEADER" ]]; then

    mapfile -t HEADER_FIELDS < <(
        parse_csv_line "$FIRST_DATA_LINE"
    )

    for idx in "${!HEADER_FIELDS[@]}"; do

        name="$(clean_field "${HEADER_FIELDS[$idx]}")"

        # Normalize header names.
        name="${name,,}"

        COLIDX["$name"]="$idx"
    done

    required_columns=(
        "project-key"
        "repo"
        "github_org"
        "github_repo"
    )

    missing=()

    for col in "${required_columns[@]}"; do

        if [[ ! -v "COLIDX[$col]" ]]; then
            missing+=("$col")
        fi
    done

    if (( ${#missing[@]} > 0 )); then

        log_error \
            "Missing required column(s): ${missing[*]}"

        exit 1
    fi
fi

# ------------------------------------------------------------------------------
# Convert a CSV line into a validation row
#
# Output:
#   project_key<TAB>repo<TAB>github_org<TAB>github_repo
# ------------------------------------------------------------------------------

extract_validation_row() {

    local line="$1"

    local -a fields

    mapfile -t fields < <(
        parse_csv_line "$line"
    )

    local count="${#fields[@]}"

    local project_key=""
    local repo=""
    local github_org=""
    local github_repo=""

    # --------------------------------------------------------------------------
    # Named 12-column CSV
    # --------------------------------------------------------------------------

    if [[ "$CSV_MODE" == "HEADER" ]]; then

        project_key="$(
            clean_field \
                "${fields[${COLIDX[project-key]}]:-}"
        )"

        repo="$(
            clean_field \
                "${fields[${COLIDX[repo]}]:-}"
        )"

        github_org="$(
            clean_field \
                "${fields[${COLIDX[github_org]}]:-}"
        )"

        github_repo="$(
            clean_field \
                "${fields[${COLIDX[github_repo]}]:-}"
        )"

    # --------------------------------------------------------------------------
    # Six-column migration output
    # --------------------------------------------------------------------------

    elif [[ "$CSV_MODE" == "SIX_COLUMN" ]]; then

        if (( count != 6 )); then
            return 1
        fi

        project_key="$(clean_field "${fields[0]}")"
        repo="$(clean_field "${fields[2]}")"
        github_org="$(clean_field "${fields[3]}")"
        github_repo="$(clean_field "${fields[4]}")"

    else
        return 1
    fi

    # --------------------------------------------------------------------------
    # Validate required fields
    # --------------------------------------------------------------------------

    if [[ -z "$project_key" ||
          -z "$repo" ||
          -z "$github_org" ||
          -z "$github_repo" ]]; then

        return 1
    fi

    printf '%s\t%s\t%s\t%s\n' \
        "$project_key" \
        "$repo" \
        "$github_org" \
        "$github_repo"
}

# ------------------------------------------------------------------------------
# Bitbucket branches + HEAD SHAs
# ------------------------------------------------------------------------------

get_bbs_branches_with_shas() {

    local project_key="$1"
    local repo_slug="$2"

    local start=0

    local enc_project
    local enc_repo

    enc_project="$(urlencode_uri "$project_key")"
    enc_repo="$(urlencode_uri "$repo_slug")"

    while :; do

        local response

        response="$(
            curl_json \
                "${BASE_URL}/rest/api/1.0/projects/${enc_project}/repos/${enc_repo}/branches?limit=500&start=${start}"
        )"

        printf '%s' "$response" |
            jq -r '
                .values[]?
                | [
                    .displayId,
                    .latestCommit
                  ]
                | @tsv
            '

        local is_last

        is_last="$(
            printf '%s' "$response" |
            jq -r '.isLastPage // true'
        )"

        [[ "$is_last" == "true" ]] && break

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
# GitHub repository existence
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
# GitHub branches + HEAD SHAs
# ------------------------------------------------------------------------------

get_gh_branches_with_shas() {

    local org="$1"
    local repo="$2"

    gh api \
        "/repos/${org}/${repo}/branches" \
        --paginate |
        jq -r '
            .[] |
            [
                .name,
                .commit.sha
            ] |
            @tsv
        '
}

# ------------------------------------------------------------------------------
# Bitbucket commit count
# ------------------------------------------------------------------------------

get_bbs_commit_count() {

    local project_key="$1"
    local repo_slug="$2"
    local branch="$3"

    local total=0
    local start=0
    local limit=1000

    local enc_project
    local enc_repo
    local enc_branch

    enc_project="$(urlencode_uri "$project_key")"
    enc_repo="$(urlencode_uri "$repo_slug")"
    enc_branch="$(urlencode_uri "$branch")"

    while :; do

        local response

        response="$(
            curl_json \
                "${BASE_URL}/rest/api/1.0/projects/${enc_project}/repos/${enc_repo}/commits?until=${enc_branch}&limit=${limit}&start=${start}"
        )"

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
            jq -r '.isLastPage // true' \
                2>/dev/null
        )"

        [[ "$is_last" == "true" ]] && break

        local next_start

        next_start="$(
            printf '%s' "$response" |
            jq -r '.nextPageStart // empty' \
                2>/dev/null
        )"

        [[ -z "$next_start" ]] && break

        start="$next_start"
    done

    echo "$total"
}

# ------------------------------------------------------------------------------
# GitHub commit count
# ------------------------------------------------------------------------------

get_gh_commit_count() {

    local org="$1"
    local repo="$2"
    local branch="$3"

    local total=0
    local page=1
    local per=100

    local encoded_branch

    encoded_branch="$(urlencode_uri "$branch")"

    while :; do

        local response
        local count

        response="$(
            gh api \
                "/repos/${org}/${repo}/commits?sha=${encoded_branch}&page=${page}&per_page=${per}" \
                2>/dev/null ||
            true
        )"

        count="$(
            printf '%s' "$response" |
            jq 'length' \
                2>/dev/null ||
            echo 0
        )"

        [[ "$count" =~ ^[0-9]+$ ]] || count=0

        total=$((total + count))

        (( count < per )) && break

        page=$((page + 1))
    done

    echo "$total"
}

# ------------------------------------------------------------------------------
# Status
# ------------------------------------------------------------------------------

status_marker() {

    if [[ "$1" == "true" ]]; then
        echo "✅"
    else
        echo "❌"
    fi
}

# ------------------------------------------------------------------------------
# Repository validation
# ------------------------------------------------------------------------------

validate_repo() {

    local bbs_project="$1"
    local bbs_repo="$2"
    local gh_org="$3"
    local gh_repo="$4"
    local output_file="$5"

    {

        echo "============================================================"
        echo "Validating:"
        echo "  Bitbucket : ${bbs_project}/${bbs_repo}"
        echo "  GitHub    : ${gh_org}/${gh_repo}"
        echo "============================================================"

        # ----------------------------------------------------------------------
        # GitHub repository
        # ----------------------------------------------------------------------

        local gh_exists="yes"

        if ! gh_repo_exists "$gh_org" "$gh_repo"; then

            echo "❌ GitHub repository not found or inaccessible:"
            echo "   ${gh_org}/${gh_repo}"

            gh_exists="no"
        else
            echo "✅ GitHub repository exists."
        fi

        # ----------------------------------------------------------------------
        # Branch maps
        # ----------------------------------------------------------------------

        declare -A bbs_sha_map=()
        declare -A gh_sha_map=()

        while IFS=$'\t' read -r branch sha; do

            [[ -z "$branch" ]] && continue

            bbs_sha_map["$branch"]="$sha"

        done < <(
            get_bbs_branches_with_shas \
                "$bbs_project" \
                "$bbs_repo"
        )

        if [[ "$gh_exists" == "yes" ]]; then

            while IFS=$'\t' read -r branch sha; do

                [[ -z "$branch" ]] && continue

                gh_sha_map["$branch"]="$sha"

            done < <(
                get_gh_branches_with_shas \
                    "$gh_org" \
                    "$gh_repo"
            )
        fi

        # ----------------------------------------------------------------------
        # Branch count
        # ----------------------------------------------------------------------

        local bbs_branch_count="${#bbs_sha_map[@]}"
        local gh_branch_count="${#gh_sha_map[@]}"

        local branch_count_ok="false"

        if [[ "$bbs_branch_count" -eq "$gh_branch_count" ]]; then
            branch_count_ok="true"
            echo "✅ Branch Count MATCHED | BBS=${bbs_branch_count} GitHub=${gh_branch_count}"
        else
            echo "❌ Branch Count MISMATCH | BBS=${bbs_branch_count} GitHub=${gh_branch_count}"
        fi

        # ----------------------------------------------------------------------
        # Missing / extra branches
        # ----------------------------------------------------------------------

        local missing_in_gh
        local missing_in_bbs

        missing_in_gh="$(
            comm -23 \
                <(
                    printf '%s\n' "${!bbs_sha_map[@]}" |
                    sort
                ) \
                <(
                    printf '%s\n' "${!gh_sha_map[@]}" |
                    sort
                ) ||
            true
        )"

        missing_in_bbs="$(
            comm -13 \
                <(
                    printf '%s\n' "${!bbs_sha_map[@]}" |
                    sort
                ) \
                <(
                    printf '%s\n' "${!gh_sha_map[@]}" |
                    sort
                ) ||
            true
        )"

        if [[ -n "$missing_in_gh" ]]; then

            echo "❌ Branches missing in GitHub:"
            echo "$missing_in_gh" |
                sed 's/^/   /'

        else
            echo "✅ No branches missing in GitHub."
        fi

        if [[ -n "$missing_in_bbs" ]]; then

            echo "❌ Extra branches in GitHub:"
            echo "$missing_in_bbs" |
                sed 's/^/   /'

        else
            echo "✅ No extra branches found in GitHub."
        fi

        # ----------------------------------------------------------------------
        # Commit / SHA validation
        # ----------------------------------------------------------------------

        local commits_match_all="false"
        local shas_match_all="false"

        if [[ "$COMMIT_CHECK" != "true" ]]; then

            commits_match_all="true"
            shas_match_all="true"

            echo "ℹ️ COMMIT_CHECK=false - commit/SHA validation skipped."

        elif [[ "$gh_exists" == "yes" ]]; then

            # --------------------------------------------------------------
            # Determine default branch
            # --------------------------------------------------------------

            local gh_default=""
            local bbs_default=""

            gh_default="$(
                gh api \
                    "/repos/${gh_org}/${gh_repo}" \
                    --jq '.default_branch' \
                    2>/dev/null ||
                true
            )"

            bbs_default="$(
                curl_json \
                    "${BASE_URL}/rest/api/1.0/projects/$(urlencode_uri "$bbs_project")/repos/$(urlencode_uri "$bbs_repo")/branches/default" \
                    2>/dev/null |
                jq -r '.displayId // empty' \
                    2>/dev/null ||
                true
            )"

            # --------------------------------------------------------------
            # Build branch list
            #
            # We validate up to 10 branches.
            # Default branch is always first.
            # --------------------------------------------------------------

            declare -a branches_to_check=()

            local validation_branch=""

            if [[ -n "$gh_default" &&
                  ( -n "${gh_sha_map[$gh_default]:-}" ||
                    -n "${bbs_sha_map[$gh_default]:-}" ) ]]; then

                validation_branch="$gh_default"

            elif [[ -n "$bbs_default" &&
                    ( -n "${gh_sha_map[$bbs_default]:-}" ||
                      -n "${bbs_sha_map[$bbs_default]:-}" ) ]]; then

                validation_branch="$bbs_default"
            fi

            if [[ -n "$validation_branch" ]]; then
                branches_to_check+=("$validation_branch")
            fi

            local branch_name

            for branch_name in "${!bbs_sha_map[@]}"; do

                (( ${#branches_to_check[@]} >= 10 )) && break

                [[ "$branch_name" == "$validation_branch" ]] && continue

                branches_to_check+=("$branch_name")
            done

            # If somehow no BBS branch was found, try GitHub.
            if (( ${#branches_to_check[@]} == 0 )); then

                for branch_name in "${!gh_sha_map[@]}"; do

                    (( ${#branches_to_check[@]} >= 10 )) && break

                    branches_to_check+=("$branch_name")
                done
            fi

            if (( ${#branches_to_check[@]} > 0 )); then

                commits_match_all="true"
                shas_match_all="true"

                echo "ℹ️ Commit validation covering ${#branches_to_check[@]} branch(es)."

                local br

                for br in "${branches_to_check[@]}"; do

                    echo ""
                    echo "---- Branch: ${br} ----"

                    # ----------------------------------------------------------
                    # Branch existence
                    # ----------------------------------------------------------

                    if [[ -z "${gh_sha_map[$br]:-}" ]]; then

                        echo "❌ Branch '$br' missing in GitHub."

                        commits_match_all="false"
                        shas_match_all="false"

                        continue
                    fi

                    if [[ -z "${bbs_sha_map[$br]:-}" ]]; then

                        echo "❌ Branch '$br' missing in Bitbucket."

                        commits_match_all="false"
                        shas_match_all="false"

                        continue
                    fi

                    # ----------------------------------------------------------
                    # Commit count
                    # ----------------------------------------------------------

                    local bbs_count
                    local gh_count

                    bbs_count="$(
                        get_bbs_commit_count \
                            "$bbs_project" \
                            "$bbs_repo" \
                            "$br"
                    )"

                    gh_count="$(
                        get_gh_commit_count \
                            "$gh_org" \
                            "$gh_repo" \
                            "$br"
                    )"

                    if [[ "$bbs_count" == "$gh_count" ]]; then

                        echo "✅ Commit Count MATCHED | BBS=${bbs_count} GitHub=${gh_count}"

                    else

                        echo "❌ Commit Count MISMATCH | BBS=${bbs_count} GitHub=${gh_count}"

                        commits_match_all="false"
                    fi

                    # ----------------------------------------------------------
                    # SHA
                    # ----------------------------------------------------------

                    local bbs_sha="${bbs_sha_map[$br]:-}"
                    local gh_sha="${gh_sha_map[$br]:-}"

                    if [[ -n "$gh_sha" &&
                          "$gh_sha" == "$bbs_sha" ]]; then

                        echo "✅ HEAD SHA MATCHED | ${bbs_sha}"

                    else

                        echo "❌ HEAD SHA MISMATCH"
                        echo "   BBS : ${bbs_sha}"
                        echo "   GH  : ${gh_sha}"

                        shas_match_all="false"
                    fi
                done

            else

                echo "⚠️ No branches available for commit/SHA validation."

                commits_match_all="false"
                shas_match_all="false"
            fi

        else

            echo "⚠️ GitHub repository unavailable. Commit/SHA validation cannot run."

            commits_match_all="false"
            shas_match_all="false"
        fi

        # ----------------------------------------------------------------------
        # Notes
        # ----------------------------------------------------------------------

        local notes=""

        if [[ "$gh_exists" == "no" ]]; then
            notes="GitHub repository not found or inaccessible"
        elif [[ "$gh_branch_count" -eq 0 &&
                "$bbs_branch_count" -gt 0 ]]; then
            notes="No branches on GitHub"
        elif [[ "$branch_count_ok" == "true" &&
                "$commits_match_all" == "true" &&
                "$shas_match_all" == "true" ]]; then
            notes="Validation successful"
        else
            notes="Validation discrepancies found"
        fi

        echo ""
        echo "============================================================"
        echo "Validation result: ${gh_org}/${gh_repo}"
        echo "Branches : $(status_marker "$branch_count_ok")"
        echo "Commits  : $(status_marker "$commits_match_all")"
        echo "SHAs     : $(status_marker "$shas_match_all")"
        echo "Notes    : ${notes}"
        echo "============================================================"

        # ----------------------------------------------------------------------
        # Machine-readable result
        # ----------------------------------------------------------------------

        printf 'CSV:%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n' \
            "$gh_org" \
            "$gh_repo" \
            "$bbs_project" \
            "$bbs_repo" \
            "$bbs_branch_count" \
            "$gh_branch_count" \
            "$branch_count_ok" \
            "$commits_match_all" \
            "$shas_match_all" \
            "$notes"

    } > "$output_file" 2>&1
}

# ------------------------------------------------------------------------------
# Summary CSV header
# ------------------------------------------------------------------------------

echo "github_org,github_repo,bbs_project_key,bbs_repo,branch_count_bbs,branch_count_gh,branch_count_match,commits_match_all,shas_match_all,gh_notes" \
    > "$SUMMARY_CSV"

# ------------------------------------------------------------------------------
# Read validation rows
# ------------------------------------------------------------------------------

log_info "Starting validation..."

SUBMISSION_COUNT=0

declare -a PIDS=()
declare -a OUTFILES=()

LINE_NUMBER=0

while IFS= read -r line || [[ -n "$line" ]]; do

    LINE_NUMBER=$((LINE_NUMBER + 1))

    line="${line%$'\r'}"

    # --------------------------------------------------------------------------
    # Skip blank / informational lines
    # --------------------------------------------------------------------------

    if ! is_probably_csv_line "$line"; then

        if [[ -n "${line//[[:space:]]/}" ]]; then
            log_info "Skipping non-CSV line: $line"
        fi

        continue
    fi

    # --------------------------------------------------------------------------
    # Skip the named header
    # --------------------------------------------------------------------------

    if [[ "$CSV_MODE" == "HEADER" &&
          "$line" == "$FIRST_DATA_LINE" ]]; then

        continue
    fi

    # --------------------------------------------------------------------------
    # Extract required fields
    # --------------------------------------------------------------------------

    validation_row=""

    if ! validation_row="$(extract_validation_row "$line")"; then

        log_warning \
            "Skipping CSV row at line ${LINE_NUMBER}: ${line}"

        continue
    fi

    IFS=$'\t' read -r \
        bbs_project_key \
        bbs_repo \
        gh_org \
        gh_repo \
        <<< "$validation_row"

    if [[ -z "$bbs_project_key" ||
          -z "$bbs_repo" ||
          -z "$gh_org" ||
          -z "$gh_repo" ]]; then

        log_warning \
            "Skipping CSV row with missing required values: $line"

        continue
    fi

    # --------------------------------------------------------------------------
    # Resolve Bitbucket slug
    # --------------------------------------------------------------------------

    bbs_repo_slug="$(
        resolve_repo_slug \
            "$bbs_project_key" \
            "$bbs_repo"
    )"

    log_info \
        "Submitting validation: " \
        "${bbs_project_key}/${bbs_repo_slug} -> ${gh_org}/${gh_repo}"

    # --------------------------------------------------------------------------
    # Run validation in background
    # --------------------------------------------------------------------------

    tmp_output="$(mktemp)"

    OUTFILES+=("$tmp_output")

    validate_repo \
        "$bbs_project_key" \
        "$bbs_repo_slug" \
        "$gh_org" \
        "$gh_repo" \
        "$tmp_output" &

    PIDS+=("$!")

    SUBMISSION_COUNT=$((SUBMISSION_COUNT + 1))

done < "$CSV_PATH"

# ------------------------------------------------------------------------------
# Show submission count
# ------------------------------------------------------------------------------

echo ""
echo "============================================================"
echo "Validation jobs launched: ${SUBMISSION_COUNT}"
echo "============================================================"

if (( SUBMISSION_COUNT == 0 )); then

    log_error "No repositories were submitted for validation."
    log_error "Check the CSV format and required columns."

    exit 1
fi

# ------------------------------------------------------------------------------
# Wait for validation jobs
# ------------------------------------------------------------------------------

for i in "${!PIDS[@]}"; do

    pid="${PIDS[$i]}"
    output="${OUTFILES[$i]}"

    wait "$pid" || true

    if [[ -f "$output" ]]; then

        # ----------------------------------------------------------------------
        # Display normal log output
        # ----------------------------------------------------------------------

        grep -v '^CSV:' "$output" |
            tee -a "$LOG_FILE" ||
            true

        # ----------------------------------------------------------------------
        # Append CSV result
        # ----------------------------------------------------------------------

        grep '^CSV:' "$output" |
            sed 's/^CSV://' |
            tail -n1 \
            >> "$SUMMARY_CSV" ||
            true

        rm -f "$output"
    fi
done

# ------------------------------------------------------------------------------
# Generate Markdown summary
# ------------------------------------------------------------------------------

{
    echo "# Bitbucket ↔ GitHub Migration Validation Summary"
    echo ""
    echo "| GitHub Repo | BBS Repo | Branches (BBS/GH) | Count ✓ | Commits ✓ | SHAs ✓ | Notes |"
    echo "|---|---|---:|:---:|:---:|:---:|---|"

    while IFS=',' read -r \
        gh_org \
        gh_repo \
        bbs_key \
        bbs_repo \
        bbs_count \
        gh_count \
        branch_ok \
        commits_ok \
        sha_ok \
        notes; do

        [[ "$gh_org" == "github_org" ]] && continue

        [[ -z "$gh_org" && -z "$gh_repo" ]] && continue

        branch_marker="❌"
        commits_marker="❌"
        sha_marker="❌"

        [[ "$branch_ok" == "true" ]] && branch_marker="✅"
        [[ "$commits_ok" == "true" ]] && commits_marker="✅"
        [[ "$sha_ok" == "true" ]] && sha_marker="✅"

        printf \
            "| %s/%s | %s/%s | %s/%s | %s | %s | %s | %s |\n" \
            "$gh_org" \
            "$gh_repo" \
            "$bbs_key" \
            "$bbs_repo" \
            "$bbs_count" \
            "$gh_count" \
            "$branch_marker" \
            "$commits_marker" \
            "$sha_marker" \
            "$notes"

    done < "$SUMMARY_CSV"

} > "$SUMMARY_MD"

# ------------------------------------------------------------------------------
# Calculate totals
# ------------------------------------------------------------------------------

total_validated="$(
    awk -F',' '
        NR > 1 && $1 != "" {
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
        $1 != "" &&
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
# Final summary
# ------------------------------------------------------------------------------

echo ""
echo "============================================================"
echo "                    VALIDATION SUMMARY"
echo "============================================================"

echo "Total repos validated : ${total_validated}"
echo "Fully matching        : ${passed}"
echo "With discrepancies    : ${failed}"

echo ""
echo "Summary CSV: ${SUMMARY_CSV}"
echo "Summary MD : ${SUMMARY_MD}"
echo "Log file   : ${LOG_FILE}"

echo ""
echo "============================================================"
cat "$SUMMARY_MD"
echo "============================================================"

# ------------------------------------------------------------------------------
# GitHub Actions annotations
# ------------------------------------------------------------------------------

if (( total_validated == 0 )); then

    echo "::error::No repositories were successfully validated."

elif (( failed == 0 )); then

    echo "::notice::All ${total_validated} repositories validated successfully."

else

    echo "::warning::Validation completed with discrepancies: ${passed} matched, ${failed} with issues."

    awk -F',' '
        NR > 1 &&
        $1 != "" &&
        !($7 == "true" && $8 == "true" && $9 == "true") {
            printf "::warning::Validation discrepancy: %s/%s (%s)\n",
                $1,
                $2,
                $10
        }
    ' "$SUMMARY_CSV"
fi

# ------------------------------------------------------------------------------
# Optional failure mode
# ------------------------------------------------------------------------------

if [[ "$FAIL_ON_VALIDATION_FAILURES" == "true" &&
      "$failed" -gt 0 ]]; then

    echo "::error::FAIL_ON_VALIDATION_FAILURES=true and ${failed} repository(ies) failed validation."

    exit 1
fi

echo ""
echo "Validation completed."
exit 0
