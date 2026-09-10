#!/usr/bin/env bash
# ------------------------------------------------------------------------------
# Bitbucket ↔ GitHub Migration Validation (CLI)
#
# Validates:
#   - Repository existence
#   - Branch counts
#   - Branch presence on both sides
#   - Commit counts per branch
#   - HEAD commit SHAs per branch
#
# Outputs:
#   - validation-log-<date>.txt
#   - validation-summary-<date>.csv
#   - validation-summary-<date>.md
#
# CSV columns required:
#   project-key, project-name, repo, github_org, github_repo
#
# Environment:
#   BBS_BASE_URL              e.g. http://bitbucket.example.com:7990
#   BBS_PAT                   Bitbucket PAT (preferred)
#   BBS_AUTH_TYPE=Basic       For username/password authentication
#   BBS_USERNAME
#   BBS_PASSWORD
#   BBS_DISABLE_SSL_VERIFY=Y Disable TLS certificate verification
#   COMMIT_CHECK=true         Enable commit/SHA validation
#   FAIL_ON_VALIDATION_FAILURES=true|false
#
# Usage:
#   ./2_validation.sh
#   ./2_validation.sh -c repos.csv
#   ./2_validation.sh -c repos.csv -b http://bitbucket.example.com:7990
# ------------------------------------------------------------------------------

set -uo pipefail

CSV_PATH="./repos.csv"
BBS_BASE_URL="${BBS_BASE_URL:-}"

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

COMMIT_CHECK="${COMMIT_CHECK:-true}"
FAIL_ON_VALIDATION_FAILURES="${FAIL_ON_VALIDATION_FAILURES:-false}"

RUN_TIMESTAMP="$(date +'%Y%m%d-%H%M%S')"

LOG_FILE="validation-log-${RUN_TIMESTAMP}.txt"
SUMMARY_CSV="validation-summary-${RUN_TIMESTAMP}.csv"
SUMMARY_MD="validation-summary-${RUN_TIMESTAMP}.md"

C_GREEN='\033[0;32m'
C_YELLOW='\033[1;33m'
C_BLUE='\033[0;34m'
C_RED='\033[0;31m'
C_NC='\033[0m'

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
# Basic requirements
# ------------------------------------------------------------------------------

if [[ -z "$BBS_BASE_URL" ]]; then
  log_error "BBS_BASE_URL is required. Pass -b or export BBS_BASE_URL."
  exit 1
fi

BASE_URL="${BBS_BASE_URL%/}"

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
    printf "Authorization: Bearer %s" "$BBS_PAT"
    return 0
  fi

  if [[ "${BBS_AUTH_TYPE:-}" == "Basic" ]] &&
     [[ -n "${BBS_USERNAME:-}" ]] &&
     [[ -n "${BBS_PASSWORD:-}" ]]; then

    local b64
    b64="$(printf '%s:%s' \
      "$BBS_USERNAME" \
      "$BBS_PASSWORD" |
      base64 | tr -d '\r\n')"

    printf "Authorization: Basic %s" "$b64"
    return 0
  fi

  echo "[ERROR] Bitbucket credentials are not configured." >&2
  echo "[ERROR] Use BBS_PAT or BBS_AUTH_TYPE=Basic with BBS_USERNAME/BBS_PASSWORD." >&2
  return 1
}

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
    log_warning "TLS certificate verification is DISABLED."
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
      log_error "TLS/SSL certificate validation failed for ${BASE_URL}"
      log_error "curl exit code: ${rc}"
      log_error "Details: ${probe}"
      log_error "If this is an intentional self-signed/internal CA certificate, use BBS_DISABLE_SSL_VERIFY=Y."
      exit 1
      ;;
  esac

  return 0
}

check_tls

# ------------------------------------------------------------------------------
# Helpers
# ------------------------------------------------------------------------------

urlencode_uri() {
  jq -rn --arg s "$1" '$s|@uri'
}

status_marker() {
  if [[ "$1" == "true" ]]; then
    echo "✅ Matching"
  else
    echo "❌ Not Matching"
  fi
}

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

  local key="${projectKey}/${value}"

  if [[ -n "${SLUG_CACHE[$key]:-}" ]]; then
    printf '%s' "${SLUG_CACHE[$key]}"
    return 0
  fi

  local encP
  local encV
  local status
  local probe_body

  probe_body="$(mktemp)"

  encP="$(urlencode_uri "$projectKey")"
  encV="$(urlencode_uri "$value")"

  status="$(
    curl "${CURL_OPTS[@]}" \
      -o "$probe_body" \
      -w '%{http_code}' \
      -H "$(auth_header)" \
      "${BASE_URL}/rest/api/1.0/projects/${encP}/repos/${encV}" \
      2>/dev/null
  )"

  if [[ "$status" == "200" ]]; then

    local realSlug

    realSlug="$(
      jq -r '.slug // empty' \
        < "$probe_body" \
        2>/dev/null || true
    )"

    rm -f "$probe_body"

    if [[ -n "$realSlug" ]]; then

      if [[ "$realSlug" != "$value" ]]; then
        log_warning \
          "'${value}' is a repository NAME, not a slug. Resolved to slug '${realSlug}' for ${projectKey}."
      fi

      SLUG_CACHE[$key]="$realSlug"

      printf '%s' "$realSlug"
      return 0
    fi
  fi

  rm -f "$probe_body"

  # --------------------------------------------------------------------------
  # Fallback: search repositories within project
  # --------------------------------------------------------------------------

  local start=0
  local resp
  local found=""

  while :; do

    resp="$(
      curl_json \
        "${BASE_URL}/rest/api/1.0/projects/${encP}/repos?limit=100&start=${start}" \
        2>/dev/null || true
    )"

    [[ -z "$resp" ]] && break

    found="$(
      printf '%s' "$resp" |
        jq -r \
          --arg n "$value" \
          '.values[]? |
           select(((.name // "") | ascii_downcase) ==
                  ($n | ascii_downcase)) |
           .slug' \
          2>/dev/null |
        head -n1 || true
    )"

    [[ -n "$found" ]] && break

    if [[ "$(printf '%s' "$resp" | jq -r '.isLastPage // true' 2>/dev/null)" == "true" ]]; then
      break
    fi

    local nextStart

    nextStart="$(
      printf '%s' "$resp" |
        jq -r '.nextPageStart // empty' \
        2>/dev/null
    )"

    [[ -z "$nextStart" ]] && break

    start="$nextStart"
  done

  # --------------------------------------------------------------------------
  # Second fallback
  # --------------------------------------------------------------------------

  if [[ -z "$found" ]]; then

    local resp2

    resp2="$(
      curl "${CURL_OPTS[@]}" \
        -H "$(auth_header)" \
        "${BASE_URL}/rest/api/1.0/repos?projectkey=${encP}&name=${encV}&limit=100" \
        2>/dev/null || true
    )"

    if [[ -n "$resp2" ]]; then

      found="$(
        printf '%s' "$resp2" |
          jq -r \
            --arg n "$value" \
            --arg pk "$projectKey" \
            '.values[]? |
             select(
               (((.project.key // "") | ascii_downcase) == ($pk | ascii_downcase))
               and
               (((.name // "") | ascii_downcase) == ($n | ascii_downcase))
             ) |
             .slug' \
            2>/dev/null |
          head -n1 || true
      )"
    fi
  fi

  if [[ -n "$found" ]]; then

    log_warning \
      "'${value}' is a repository NAME, not a slug. Resolved to slug '${found}' for ${projectKey}."

    SLUG_CACHE[$key]="$found"

    printf '%s' "$found"
    return 0
  fi

  log_warning \
    "Could not resolve repository slug for ${projectKey}/${value}. Using '${value}' as slug."

  SLUG_CACHE[$key]="$value"

  printf '%s' "$value"
}

# ------------------------------------------------------------------------------
# Bitbucket branches + HEAD SHAs
# Returns:
#   branchName<TAB>sha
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

    local resp

    resp="$(
      curl_json \
        "${BASE_URL}/rest/api/1.0/projects/${encProjectKey}/repos/${encRepoSlug}/branches?limit=500&start=${start}"
    )" || {
      echo "[ERROR] Failed to retrieve Bitbucket branches for ${projectKey}/${repoSlug}" >&2
      return 1
    }

    printf '%s' "$resp" |
      jq -r \
        '.values[]? |
         [.displayId, .latestCommit] |
         @tsv'

    local isLast
    local nextStart

    isLast="$(printf '%s' "$resp" | jq -r '.isLastPage // true')"
    nextStart="$(printf '%s' "$resp" | jq -r '.nextPageStart // empty')"

    if [[ "$isLast" == "true" ]]; then
      break
    fi

    if [[ -z "$nextStart" ]]; then
      break
    fi

    start="$nextStart"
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
    jq -r \
      '.[] |
       [.name, .commit.sha] |
       @tsv'
}

# ------------------------------------------------------------------------------
# Bitbucket commit count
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

    local resp

    resp="$(
      curl_json \
        "${BASE_URL}/rest/api/1.0/projects/${encProjectKey}/repos/${encRepoSlug}/commits?until=${encBranch}&limit=${limit}&start=${start}"
    )" || {
      echo 0
      return 1
    }

    local cnt

    cnt="$(
      printf '%s' "$resp" |
        jq '.values | length' \
        2>/dev/null || echo 0
    )"

    [[ "$cnt" =~ ^[0-9]+$ ]] || cnt=0

    total=$((total + cnt))

    local isLast
    local nextStart

    isLast="$(
      printf '%s' "$resp" |
        jq -r '.isLastPage // true' \
        2>/dev/null
    )"

    nextStart="$(
      printf '%s' "$resp" |
        jq -r '.nextPageStart // empty' \
        2>/dev/null
    )"

    if [[ "$isLast" == "true" ]]; then
      break
    fi

    if [[ -z "$nextStart" ]]; then
      break
    fi

    start="$nextStart"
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

  local encBranch

  encBranch="$(urlencode_uri "$branch")"

  while :; do

    local count

    count="$(
      gh api \
        "/repos/${org}/${repo}/commits?sha=${encBranch}&page=${page}&per_page=${per}" \
        2>/dev/null |
        jq 'length' \
        2>/dev/null || echo 0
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
# RFC 4180-style handling of quoted fields
# ------------------------------------------------------------------------------

parse_csv_line() {

  local line="$1"

  local -a fields=()

  local field=""
  local in_quotes=false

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

          # IMPORTANT:
          # Do not use ((i++)) because set -e can terminate
          # the script when the old value is zero.
          i=$((i + 1))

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
# Strip quotes / whitespace
# ------------------------------------------------------------------------------

strip_quotes() {

  local s="$1"

  s="${s%$'\r'}"

  if [[ "$s" == \"* ]]; then
    s="${s#\"}"
  fi

  if [[ "$s" == *\" ]]; then
    s="${s%\"}"
  fi

  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"

  printf '%s' "$s"
}

# ------------------------------------------------------------------------------
# Validate input CSV
# ------------------------------------------------------------------------------

if [[ ! -f "$CSV_PATH" ]]; then
  log_error "CSV file not found: $CSV_PATH"
  exit 1
fi

if [[ ! -s "$CSV_PATH" ]]; then
  log_error "CSV has no rows: $CSV_PATH"
  exit 1
fi

REQUIRED_COLUMNS=(
  "project-key"
  "project-name"
  "repo"
  "github_org"
  "github_repo"
)

IFS= read -r HEADER_LINE < "$CSV_PATH"

HEADER_LINE="${HEADER_LINE%$'\r'}"
HEADER_LINE="${HEADER_LINE#$'\xEF\xBB\xBF'}"

mapfile -t HEADER_FIELDS < <(
  parse_csv_line "$HEADER_LINE"
)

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

missing_cols=()

for col in "${REQUIRED_COLUMNS[@]}"; do

  if [[ ! -v "COLIDX[$col]" ]]; then
    missing_cols+=("$col")
  fi

done

if (( ${#missing_cols[@]} > 0 )); then

  log_error "CSV header is missing required column(s): ${missing_cols[*]}"

  echo "CSV header detected:" >&2
  printf '  [%s]\n' "${HEADER_FIELDS[@]}" >&2

  exit 1
fi

# ------------------------------------------------------------------------------
# Initialize summary CSV
# ------------------------------------------------------------------------------

echo \
"github_org,github_repo,bbs_project_key,bbs_repo,branch_count_bbs,branch_count_gh,branch_count_match,commits_match_all,shas_match_all,gh_notes" \
> "$SUMMARY_CSV"

# ------------------------------------------------------------------------------
# Banner
# ------------------------------------------------------------------------------

echo "=================================================="
echo " Bitbucket ↔ GitHub Migration Validation (CLI) "
echo "=================================================="
echo "Using CSV: ${CSV_PATH}"
echo "Using Bitbucket Base URL: ${BASE_URL}"
echo "Commit validation: ${COMMIT_CHECK}"
echo "Summary CSV: ${SUMMARY_CSV}"
echo "Summary MD:  ${SUMMARY_MD}"
echo "=================================================="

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
    echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)]"
    echo "Validating:"
    echo "  Bitbucket: ${bbsProjectKey}/${bbsRepoSlug}"
    echo "  GitHub:    ${ghOrg}/${ghRepo}"
    echo "============================================================"

    # --------------------------------------------------------------------------
    # A. Check GitHub repo
    # --------------------------------------------------------------------------

    local ghExists="yes"

    if ! gh_repo_exists "$ghOrg" "$ghRepo"; then

      echo "❌ GitHub repository not found or inaccessible:"
      echo "   ${ghOrg}/${ghRepo}"

      ghExists="no"

    else

      echo "✅ GitHub repository exists: ${ghOrg}/${ghRepo}"

    fi

    # --------------------------------------------------------------------------
    # B. Get branches and HEAD SHAs
    # --------------------------------------------------------------------------

    declare -A bbsSHAmap=()
    declare -A ghSHAmap=()

    local bbsBranchFetchOk="true"

    while IFS=$'\t' read -r name sha; do

      if [[ -n "$name" ]]; then
        bbsSHAmap["$name"]="$sha"
      fi

    done < <(
      get_bbs_branches_with_shas \
        "$bbsProjectKey" \
        "$bbsRepoSlug"
    ) || bbsBranchFetchOk="false"

    if [[ "$bbsBranchFetchOk" != "true" ]]; then
      echo "❌ Failed to retrieve Bitbucket branches."
    fi

    if [[ "$ghExists" == "yes" ]]; then

      local ghBranchFetchOk="true"

      while IFS=$'\t' read -r name sha; do

        if [[ -n "$name" ]]; then
          ghSHAmap["$name"]="$sha"
        fi

      done < <(
        get_gh_branches_with_shas \
          "$ghOrg" \
          "$ghRepo"
      ) || ghBranchFetchOk="false"

      if [[ "$ghBranchFetchOk" != "true" ]]; then
        echo "❌ Failed to retrieve GitHub branches."
      fi

    fi

    # --------------------------------------------------------------------------
    # C. Branch count comparison
    # --------------------------------------------------------------------------

    local bbsBranchCount="${#bbsSHAmap[@]}"
    local ghBranchCount="${#ghSHAmap[@]}"

    local branchCountOk="false"

    if [[ "$bbsBranchFetchOk" == "true" ]] &&
       [[ "$ghExists" == "yes" ]] &&
       (( bbsBranchCount == ghBranchCount )); then

      branchCountOk="true"

      echo "✅ Branch Count MATCHED | BBS=${bbsBranchCount} GitHub=${ghBranchCount}"

    else

      echo "❌ Branch Count MISMATCH | BBS=${bbsBranchCount} GitHub=${ghBranchCount}"

    fi

    # --------------------------------------------------------------------------
    # D. Branch difference
    # --------------------------------------------------------------------------

    local missingInGH=""
    local missingInBBS=""

    if (( ${#bbsSHAmap[@]} > 0 )); then

      missingInGH="$(
        comm -23 \
          <(
            printf "%s\n" "${!bbsSHAmap[@]}" | sort
          ) \
          <(
            printf "%s\n" "${!ghSHAmap[@]}" | sort
          ) || true
      )"

    fi

    if (( ${#ghSHAmap[@]} > 0 )); then

      missingInBBS="$(
        comm -13 \
          <(
            printf "%s\n" "${!bbsSHAmap[@]}" | sort
          ) \
          <(
            printf "%s\n" "${!ghSHAmap[@]}" | sort
          ) || true
      )"

    fi

    if [[ -n "$missingInGH" ]]; then

      echo "❌ Branches missing in GitHub:"
      echo "$missingInGH" |
        sed 's/^/   /'

    else

      echo "✅ No branches missing in GitHub"

    fi

    if [[ -n "$missingInBBS" ]]; then

      echo "❌ Extra branches in GitHub:"
      echo "$missingInBBS" |
        sed 's/^/   /'

    else

      echo "✅ No extra branches found in GitHub"

    fi

    # --------------------------------------------------------------------------
    # E. Commit + SHA validation
    # --------------------------------------------------------------------------

    local commitsMatchAll="false"
    local shasMatchAll="false"

    if [[ "${COMMIT_CHECK,,}" != "true" ]]; then

      commitsMatchAll="true"
      shasMatchAll="true"

      echo "ℹ️ COMMIT_CHECK=false - skipping commit/SHA validation"

    elif [[ "$ghExists" != "yes" ]]; then

      echo "❌ GitHub repository unavailable - cannot perform commit/SHA validation"

    elif (( bbsBranchCount == 0 )); then

      echo "ℹ️ No Bitbucket branches found"

      if (( ghBranchCount == 0 )); then
        commitsMatchAll="true"
        shasMatchAll="true"
      fi

    elif (( ghBranchCount == 0 )); then

      echo "❌ GitHub has no branches"

    else

      local ghDefault=""
      local bbsDefault=""
      local validation_branch=""

      ghDefault="$(
        gh api \
          "/repos/${ghOrg}/${ghRepo}" \
          --jq '.default_branch' \
          2>/dev/null || true
      )"

      bbsDefault="$(
        curl_json \
          "${BASE_URL}/rest/api/1.0/projects/$(urlencode_uri "$bbsProjectKey")/repos/$(urlencode_uri "$bbsRepoSlug")/branches/default" \
          2>/dev/null |
          jq -r '.displayId // empty' \
          2>/dev/null || true
      )"

      # Prefer GitHub default branch if available.
      if [[ -n "$ghDefault" ]] &&
         {
           [[ -n "${ghSHAmap[$ghDefault]:-}" ]] ||
           [[ -n "${bbsSHAmap[$ghDefault]:-}" ]]
         }; then

        validation_branch="$ghDefault"

      elif [[ -n "$bbsDefault" ]] &&
           {
             [[ -n "${ghSHAmap[$bbsDefault]:-}" ]] ||
             [[ -n "${bbsSHAmap[$bbsDefault]:-}" ]]
           }; then

        validation_branch="$bbsDefault"

      fi

      # ------------------------------------------------------------------------
      # Check ALL common branches.
      #
      # We intentionally check every GitHub branch rather than only 10.
      # ------------------------------------------------------------------------

      local -a branches_to_check=()

      if [[ -n "$validation_branch" ]]; then
        branches_to_check+=("$validation_branch")
      fi

      local name

      for name in "${!ghSHAmap[@]}"; do

        if [[ "$name" == "$validation_branch" ]]; then
          continue
        fi

        branches_to_check+=("$name")

      done

      # If there are Bitbucket-only branches, add those as well so they are
      # explicitly marked as missing on GitHub.
      for name in "${!bbsSHAmap[@]}"; do

        if [[ "$name" == "$validation_branch" ]]; then
          continue
        fi

        if [[ -z "${ghSHAmap[$name]:-}" ]]; then
          branches_to_check+=("$name")
        fi

      done

      echo "ℹ️ Commit/SHA validation covering ${#branches_to_check[@]} branch(es)"

      if (( ${#branches_to_check[@]} == 0 )); then

        echo "ℹ️ Could not determine any branches for commit/SHA validation"

      else

        commitsMatchAll="true"
        shasMatchAll="true"

        local br

        for br in "${branches_to_check[@]}"; do

          [[ -z "$br" ]] && continue

          # --------------------------------------------------------------------
          # Branch exists on GitHub?
          # --------------------------------------------------------------------

          if [[ -z "${ghSHAmap[$br]:-}" ]]; then

            echo "Branch '${br}': missing in GitHub ❌ Not Matching"

            commitsMatchAll="false"
            shasMatchAll="false"

            continue
          fi

          # --------------------------------------------------------------------
          # Branch exists in Bitbucket?
          # --------------------------------------------------------------------

          if [[ -z "${bbsSHAmap[$br]:-}" ]]; then

            echo "Branch '${br}': missing in Bitbucket ❌ Not Matching"

            commitsMatchAll="false"
            shasMatchAll="false"

            continue
          fi

          # --------------------------------------------------------------------
          # Commit count
          # --------------------------------------------------------------------

          local bbsCount
          local ghCount
          local countOk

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

          countOk="false"

          if [[ "$bbsCount" == "$ghCount" ]]; then
            countOk="true"
          fi

          if [[ "$countOk" != "true" ]]; then
            commitsMatchAll="false"
          fi

          echo \
            "Branch '${br}': BBS Commits=${bbsCount} | GitHub Commits=${ghCount} | $(status_marker "$countOk")"

          # --------------------------------------------------------------------
          # HEAD SHA
          # --------------------------------------------------------------------

          local bbsSha
          local ghSha
          local shaOk

          bbsSha="${bbsSHAmap[$br]:-}"
          ghSha="${ghSHAmap[$br]:-}"

          shaOk="false"

          if [[ -n "$ghSha" ]] &&
             [[ -n "$bbsSha" ]] &&
             [[ "$ghSha" == "$bbsSha" ]]; then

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

    # --------------------------------------------------------------------------
    # Notes
    # --------------------------------------------------------------------------

    local gh_notes=""

    if [[ "$ghExists" == "no" ]]; then

      gh_notes="repo not found or no access"

    elif [[ "$ghBranchCount" -eq 0 ]] &&
         [[ "$bbsBranchCount" -gt 0 ]]; then

      gh_notes="no branches on GH"

    elif [[ "$branchCountOk" != "true" ]]; then

      gh_notes="branch count mismatch"

    fi

    # --------------------------------------------------------------------------
    # Final validation status
    # --------------------------------------------------------------------------

    local repoPassed="false"

    if [[ "$branchCountOk" == "true" ]] &&
       [[ "$commitsMatchAll" == "true" ]] &&
       [[ "$shasMatchAll" == "true" ]]; then

      repoPassed="true"

      echo "✅ Validation PASSED for: ${ghOrg}/${ghRepo}"

    else

      echo "❌ Validation completed with discrepancies for: ${ghOrg}/${ghRepo}"

    fi

    # --------------------------------------------------------------------------
    # CSV sentinel
    #
    # This MUST be the final line written by the repo validation.
    # --------------------------------------------------------------------------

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
# Launch repositories in parallel
# ------------------------------------------------------------------------------

declare -a PIDS=()
declare -a OUTFILES=()
declare -a REPO_NAMES=()

repo_index=0

while IFS= read -r line || [[ -n "$line" ]]; do

  # Skip empty lines.
  if [[ -z "${line//[[:space:]]/}" ]]; then
    continue
  fi

  mapfile -t F < <(
    parse_csv_line "$line"
  )

  # --------------------------------------------------------------------------
  # Read fields
  # --------------------------------------------------------------------------

  bbsProjectKey="$(
    strip_quotes \
      "${F[${COLIDX[project-key]}]:-}"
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

  # --------------------------------------------------------------------------
  # Validate CSV row
  # --------------------------------------------------------------------------

  if [[ -z "$bbsProjectKey" ||
        -z "$bbsRepoSlug" ||
        -z "$ghOrg" ||
        -z "$ghRepo" ]]; then

    log_warning \
      "Skipping malformed CSV row (${#F[@]} field(s)): ${line}"

    continue
  fi

  log_info \
    "Preparing validation: ${bbsProjectKey}/${bbsRepoSlug} -> ${ghOrg}/${ghRepo}"

  # --------------------------------------------------------------------------
  # Resolve repository slug
  # --------------------------------------------------------------------------

  resolvedSlug="$(
    resolve_repo_slug \
      "$bbsProjectKey" \
      "$bbsRepoSlug"
  )"

  bbsRepoSlug="$resolvedSlug"

  tmp_out="$(mktemp)"

  OUTFILES+=("$tmp_out")
  REPO_NAMES+=("${ghOrg}/${ghRepo}")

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
# Report number of jobs launched
# ------------------------------------------------------------------------------

echo "============================================================"
echo "Validation jobs launched: ${#PIDS[@]}"
echo "============================================================"

if (( ${#PIDS[@]} == 0 )); then

  log_error "No repositories were submitted for validation."
  log_error "Please verify the CSV file and required columns."

  exit 1
fi

# ------------------------------------------------------------------------------
# Collect validation results
# ------------------------------------------------------------------------------

validation_process_failures=0
validation_results_found=0

for i in "${!PIDS[@]}"; do

  pid="${PIDS[$i]}"
  out="${OUTFILES[$i]}"
  repo_name="${REPO_NAMES[$i]}"

  echo "------------------------------------------------------------"
  echo "Collecting result for: ${repo_name}"
  echo "PID: ${pid}"
  echo "------------------------------------------------------------"

  # --------------------------------------------------------------------------
  # IMPORTANT:
  # Do NOT use:
  #
  #   wait "$pid" || true
  #
  # without reporting the failure.
  # --------------------------------------------------------------------------

  if wait "$pid"; then

    log_info "Validation process completed: ${repo_name}"

  else

    rc=$?

    validation_process_failures=$((validation_process_failures + 1))

    log_error \
      "Validation process FAILED for ${repo_name} with exit code ${rc}"

  fi

  # --------------------------------------------------------------------------
  # Output file
  # --------------------------------------------------------------------------

  if [[ ! -f "$out" ]]; then

    log_error \
      "No output file generated for ${repo_name}"

    continue
  fi

  # --------------------------------------------------------------------------
  # Display logs
  # --------------------------------------------------------------------------

  if grep -q '^CSV:' "$out"; then

    grep -v '^CSV:' "$out" |
      tee -a "$LOG_FILE"

    # ------------------------------------------------------------------------
    # Extract exactly one CSV result.
    # ------------------------------------------------------------------------

    csv_line="$(
      grep '^CSV:' "$out" |
        tail -n1
    )"

    if [[ -n "$csv_line" ]]; then

      printf '%s\n' "${csv_line#CSV:}" >> "$SUMMARY_CSV"

      validation_results_found=$((validation_results_found + 1))

      log_success \
        "Validation result recorded for ${repo_name}"

    else

      log_error \
        "CSV result line was empty for ${repo_name}"

    fi

  else

    log_error \
      "No CSV result generated for ${repo_name}"

    log_error \
      "Raw validation output for ${repo_name}:"

    cat "$out" |
      tee -a "$LOG_FILE"

  fi

  rm -f "$out"

done

# ------------------------------------------------------------------------------
# End of validation
# ------------------------------------------------------------------------------

echo "============================================================"
echo "Validation processes completed"
echo "Jobs launched:       ${#PIDS[@]}"
echo "Results recorded:    ${validation_results_found}"
echo "Process failures:    ${validation_process_failures}"
echo "============================================================"

echo \
  "[$(date)] All validations from CSV completed" |
  tee -a "$LOG_FILE"

# ------------------------------------------------------------------------------
# Verify summary CSV
# ------------------------------------------------------------------------------

echo "============================================================"
echo "Raw validation summary CSV"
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

      local_count_marker="❌"
      local_commits_marker="❌"
      local_sha_marker="❌"

      if [[ "$bcOk" == "true" ]]; then
        local_count_marker="✅"
      fi

      if [[ "$commitsOk" == "true" ]]; then
        local_commits_marker="✅"
      fi

      if [[ "$shaOk" == "true" ]]; then
        local_sha_marker="✅"
      fi

      printf \
        "| %s/%s | %s/%s | %s/%s | %s | %s | %s | %s |\n" \
        "$ghOrg" \
        "$ghRepo" \
        "$bbsKey" \
        "$bbsRepo" \
        "$bcB" \
        "$ghC" \
        "$local_count_marker" \
        "$local_commits_marker" \
        "$local_sha_marker" \
        "$notes"

    done

} > "$SUMMARY_MD"

# ------------------------------------------------------------------------------
# Display Markdown summary
# ------------------------------------------------------------------------------

echo "======================= Summary ==========================="

cat "$SUMMARY_MD"

echo "====================== Completed =========================="

# ------------------------------------------------------------------------------
# Calculate final statistics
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
# Final summary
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
# CI notices/errors
# ------------------------------------------------------------------------------

if (( total_validated == 0 )); then

  echo "::error::No repository validation results were generated."

  echo "::error::Repositories submitted: ${#PIDS[@]}"
  echo "::error::Validation results recorded: ${validation_results_found}"
  echo "::error::Validation process failures: ${validation_process_failures}"

  echo "::error::Check ${LOG_FILE} for detailed validation errors."

elif (( failed == 0 )); then

  echo \
    "::notice::All ${total_validated} repositories validated successfully (branches, commits and SHAs match)"

elif (( passed == 0 )); then

  echo \
    "::error::All ${total_validated} repositories have validation discrepancies"

  awk -F',' '
    NR > 1 &&
    !($7 == "true" && $8 == "true" && $9 == "true") {
      printf "::error::Validation discrepancy: %s/%s (%s)\n",
        $1, $2, $10
    }
  ' "$SUMMARY_CSV"

else

  echo \
    "::warning::Validation completed with discrepancies: ${passed} matched, ${failed} with issues (of ${total_validated})"

  awk -F',' '
    NR > 1 &&
    !($7 == "true" && $8 == "true" && $9 == "true") {
      printf "::warning::Validation discrepancy: %s/%s (%s)\n",
        $1, $2, $10
    }
  ' "$SUMMARY_CSV"

fi

# ------------------------------------------------------------------------------
# Optional CI failure
# ------------------------------------------------------------------------------

if [[ "${FAIL_ON_VALIDATION_FAILURES,,}" == "true" ]] &&
   (( failed > 0 )); then

  echo \
    "::error::FAIL_ON_VALIDATION_FAILURES=true and ${failed} repository(ies) failed validation."

  exit 1
fi

# If no results were generated, fail the job regardless of
# FAIL_ON_VALIDATION_FAILURES. This prevents a false-success scenario.
if (( total_validated == 0 )); then
  exit 1
fi

exit 0
