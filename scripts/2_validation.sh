#!/usr/bin/env bash
# ------------------------------------------------------------------------------
# Bitbucket ↔ GitHub Migration Validation
#
# Validates:
#   1. Repository exists on GitHub
#   2. Branch count matches
#   3. Branch names match
#   4. Latest commit SHA matches for EVERY branch present on both sides
#   5. Default branch names are reported
#   6. Default branch SHA matches
#
# Writes:
#   validation-log-<date>.txt
#   validation-summary.csv
#   validation_summary_<date>.md
#
# CSV input required columns:
#   project-key
#   repo
#   github_org
#   github_repo
#
# Optional CSV columns are ignored.
#
# Environment:
#   BBS_BASE_URL
#       Example:
#       https://bitbucket.example.com
#
#   Authentication:
#       Preferred:
#         BBS_PAT
#
#       Or Basic:
#         BBS_AUTH_TYPE=Basic
#         BBS_USERNAME
#         BBS_PASSWORD
#
#   GitHub:
#       GH_TOKEN / GH_PAT
#       or authenticated gh CLI config
#
#   Optional:
#       BBS_DISABLE_SSL_VERIFY=true
#       FAIL_ON_VALIDATION_FAILURES=true
#
# Usage:
#   ./2_validation.sh [-c repos.csv] [-b http://host:7990]
# ------------------------------------------------------------------------------

set -euo pipefail

# ------------------------------------------------------------------------------
# Configuration
# ------------------------------------------------------------------------------

CSV_PATH="./repos.csv"
BBS_BASE_URL="${BBS_BASE_URL:-}"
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
      echo "Usage: $0 [-c repos.csv] [-b BBS_BASE_URL]" >&2
      exit 1
      ;;
  esac
done

LOG_FILE="validation-log-$(date +'%Y%m%d').txt"

# ------------------------------------------------------------------------------
# Colors / logging
# ------------------------------------------------------------------------------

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
# Tooling
# ------------------------------------------------------------------------------

ensure_tooling() {
  local missing=0

  if ! command -v gh >/dev/null 2>&1; then
    log_error "GitHub CLI (gh) is not installed."
    missing=1
  fi

  if ! command -v jq >/dev/null 2>&1; then
    log_error "jq is not installed."
    missing=1
  fi

  if ! command -v python3 >/dev/null 2>&1; then
    log_error "python3 is not installed."
    missing=1
  fi

  if ! command -v curl >/dev/null 2>&1; then
    log_error "curl is not installed."
    missing=1
  fi

  if (( missing != 0 )); then
    exit 1
  fi

  log_info "gh version: $(gh --version | head -n 1)"
  log_info "jq version: $(jq --version)"
  log_info "python3 version: $(python3 --version)"
}

# ------------------------------------------------------------------------------
# GitHub authentication
# ------------------------------------------------------------------------------

ensure_auth() {
  if [[ -n "${GH_PAT:-}" && -z "${GH_TOKEN:-}" ]]; then
    export GH_TOKEN="$GH_PAT"
  fi

  # Do not use `gh auth status` here.
  #
  # In GitHub Data Residency / Enterprise environments, stale entries in
  # hosts.yml can cause `gh auth status` to return non-zero even though
  # GH_TOKEN works correctly.
  #
  # Instead, verify the actual API credential.
  local host="${GH_HOST:-}"

  if [[ -n "$host" ]]; then
    if ! gh api user --hostname "$host" --jq '.login' >/dev/null 2>&1; then
      log_error "GitHub CLI authentication failed for host '${host}'."
      exit 1
    fi

    local login
    login="$(gh api user --hostname "$host" --jq '.login' 2>/dev/null || true)"
    log_info "GitHub authenticated as: ${login:-unknown} (${host})"
  else
    if ! gh api user --jq '.login' >/dev/null 2>&1; then
      log_error "GitHub CLI authentication failed."
      exit 1
    fi

    local login
    login="$(gh api user --jq '.login' 2>/dev/null || true)"
    log_info "GitHub authenticated as: ${login:-unknown}"
  fi
}

# ------------------------------------------------------------------------------
# Bitbucket configuration
# ------------------------------------------------------------------------------

if [[ -z "$BBS_BASE_URL" ]]; then
  echo "[ERROR] BBS_BASE_URL is required (pass -b or export BBS_BASE_URL)." >&2
  exit 1
fi

BASE_URL="${BBS_BASE_URL%/}"

# ------------------------------------------------------------------------------
# Bitbucket authentication
# ------------------------------------------------------------------------------

auth_header() {
  if [[ -n "${BBS_PAT:-}" ]]; then
    printf "Authorization: Bearer %s" "$BBS_PAT"

  elif [[ "${BBS_AUTH_TYPE:-}" == "Basic" \
       && -n "${BBS_USERNAME:-}" \
       && -n "${BBS_PASSWORD:-}" ]]; then

    local b64
    b64="$(printf '%s:%s' \
      "$BBS_USERNAME" \
      "$BBS_PASSWORD" \
      | base64 | tr -d '\r\n')"

    printf "Authorization: Basic %s" "$b64"

  else
    echo "[ERROR] Provide Bitbucket credentials via BBS_PAT (preferred) or set BBS_AUTH_TYPE=Basic with BBS_USERNAME/BBS_PASSWORD." >&2
    exit 1
  fi
}

# ------------------------------------------------------------------------------
# TLS
# ------------------------------------------------------------------------------

DISABLE_SSL_VERIFY=false

case "${BBS_DISABLE_SSL_VERIFY:-}" in
  [Yy]|[Yy][Ee][Ss]|[Tt][Rr][Uu][Ee]|1)
    DISABLE_SSL_VERIFY=true
    ;;
esac

CURL_OPTS=(-sS --connect-timeout 30 --max-time 120)

if $DISABLE_SSL_VERIFY; then
  CURL_OPTS+=(--insecure)
fi

curl_json() {
  curl "${CURL_OPTS[@]}" \
    -H "$(auth_header)" \
    -H "Accept: application/json" \
    "$1"
}

check_tls() {
  if $DISABLE_SSL_VERIFY; then
    log_warning "TLS certificate verification is DISABLED (BBS_DISABLE_SSL_VERIFY set)."
    return 0
  fi

  local probe
  local rc

  probe="$(
    curl -sS \
      --connect-timeout 30 \
      --max-time 60 \
      -o /dev/null \
      "${BASE_URL}/rest/api/1.0/projects?limit=1" \
      2>&1
  )" || rc=$?

  rc="${rc:-0}"

  case "$rc" in
    35|51|58|59|60|66|77|83|91)
      log_error "TLS/SSL certificate validation failed for ${BASE_URL} (curl exit ${rc})."
      log_error "curl: ${probe}"
      log_error "If this host intentionally uses a self-signed/internal CA certificate, set BBS_DISABLE_SSL_VERIFY=true."
      exit 1
      ;;
  esac

  return 0
}

# ------------------------------------------------------------------------------
# URL encoding
# ------------------------------------------------------------------------------

urlencode_py() {
  python3 - "$1" <<'PY'
import sys
import urllib.parse

print(urllib.parse.quote(sys.argv[1], safe=""))
PY
}

# ------------------------------------------------------------------------------
# String cleanup
# ------------------------------------------------------------------------------

trim() {
  local value="$1"

  value="${value#"${value%%[![:space:]]*}"}"
  value="${value%"${value##*[![:space:]]}"}"

  printf '%s' "$value"
}

clean_csv_value() {
  local value="$1"

  value="${value//$'\r'/}"
  value="${value//$'\n'/}"
  value="${value//\"/}"

  trim "$value"
}

# ------------------------------------------------------------------------------
# Repository slug resolution
# ------------------------------------------------------------------------------

declare -A SLUG_CACHE=()

resolve_repo_slug() {
  local projectKey="$1"
  local value="$2"

  projectKey="$(trim "$projectKey")"
  value="$(trim "$value")"

  local key="${projectKey}/${value}"

  if [[ -n "${SLUG_CACHE[$key]:-}" ]]; then
    printf '%s' "${SLUG_CACHE[$key]}"
    return 0
  fi

  local encP
  local encV
  local status
  local probe_body

  encP="$(urlencode_py "$projectKey")"
  encV="$(urlencode_py "$value")"

  probe_body="$(mktemp)"

  status="$(
    curl "${CURL_OPTS[@]}" \
      -o "$probe_body" \
      -w '%{http_code}' \
      -H "$(auth_header)" \
      -H "Accept: application/json" \
      "${BASE_URL}/rest/api/1.0/projects/${encP}/repos/${encV}" \
      2>/dev/null || echo "000"
  )"

  if [[ "$status" == "200" ]]; then
    local realSlug

    realSlug="$(
      jq -r '.slug // empty' \
        < "$probe_body" \
        2>/dev/null || true
    )

    rm -f "$probe_body"

    if [[ -n "$realSlug" ]]; then

      if [[ "$realSlug" != "$value" ]]; then
        log_warning "'${value}' is a repository NAME, not a slug. Resolved to slug '${realSlug}' for ${projectKey}."
      fi

      SLUG_CACHE[$key]="$realSlug"
      printf '%s' "$realSlug"
      return 0
    fi
  fi

  rm -f "$probe_body"

  # --------------------------------------------------------------------------
  # Fallback: enumerate project repositories and match by repository name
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
          '
          .values[]?
          | select(
              ((.name // "") | ascii_downcase)
              ==
              ($n | ascii_downcase)
            )
          | .slug
          ' \
          2>/dev/null |
        head -n 1 ||
        true
    )"

    [[ -n "$found" ]] && break

    local isLast
    isLast="$(printf '%s' "$resp" | jq -r '.isLastPage // true' 2>/dev/null || echo true)"

    [[ "$isLast" == "true" ]] && break

    local nextStart
    nextStart="$(printf '%s' "$resp" | jq -r '.nextPageStart // empty' 2>/dev/null || true)"

    [[ -z "$nextStart" ]] && break

    start="$nextStart"
  done

  if [[ -n "$found" ]]; then
    log_warning "'${value}' is a repository NAME, not a slug. Resolved to slug '${found}' for ${projectKey}."

    SLUG_CACHE[$key]="$found"
    printf '%s' "$found"
    return 0
  fi

  # If nothing resolved, retain the supplied value.
  SLUG_CACHE[$key]="$value"
  printf '%s' "$value"
}

# ------------------------------------------------------------------------------
# Bitbucket branch list
# ------------------------------------------------------------------------------

get_bbs_branches() {
  local projectKey="$1"
  local repoSlug="$2"

  local start=0
  local branches=()

  local encProjectKey
  local encRepoSlug

  encProjectKey="$(urlencode_py "$projectKey")"
  encRepoSlug="$(urlencode_py "$repoSlug")"

  while :; do

    local resp

    resp="$(
      curl_json \
        "${BASE_URL}/rest/api/1.0/projects/${encProjectKey}/repos/${encRepoSlug}/branches?limit=500&start=${start}"
    )"

    mapfile -t chunk < <(
      printf '%s' "$resp" |
        jq -r '.values[]?.displayId' |
        sed '/^null$/d'
    )

    branches+=("${chunk[@]}")

    local isLast
    isLast="$(printf '%s' "$resp" | jq -r '.isLastPage // true')"

    [[ "$isLast" == "true" ]] && break

    local nextStart
    nextStart="$(printf '%s' "$resp" | jq -r '.nextPageStart // empty')"

    [[ -z "$nextStart" ]] && break

    start="$nextStart"
  done

  if (( ${#branches[@]} > 0 )); then
    printf '%s\n' "${branches[@]}" | sort -u
  fi
}

# ------------------------------------------------------------------------------
# Bitbucket latest SHA
# ------------------------------------------------------------------------------

get_bbs_latest_sha() {
  local projectKey="$1"
  local repoSlug="$2"
  local branch="$3"

  local encProjectKey
  local encRepoSlug
  local encBranch

  encProjectKey="$(urlencode_py "$projectKey")"
  encRepoSlug="$(urlencode_py "$repoSlug")"
  encBranch="$(urlencode_py "$branch")"

  local resp

  resp="$(
    curl_json \
      "${BASE_URL}/rest/api/1.0/projects/${encProjectKey}/repos/${encRepoSlug}/commits?until=${encBranch}&limit=1" \
      2>/dev/null || true
  )"

  printf '%s' "$resp" |
    jq -r '.values[0].id // empty' \
    2>/dev/null ||
    true
}

# ------------------------------------------------------------------------------
# Bitbucket default branch
# ------------------------------------------------------------------------------

get_bbs_default_branch() {
  local projectKey="$1"
  local repoSlug="$2"

  local encProjectKey
  local encRepoSlug

  encProjectKey="$(urlencode_py "$projectKey")"
  encRepoSlug="$(urlencode_py "$repoSlug")"

  curl_json \
    "${BASE_URL}/rest/api/1.0/projects/${encProjectKey}/repos/${encRepoSlug}/branches/default" \
    2>/dev/null |
    jq -r '.displayId // empty' \
    2>/dev/null ||
    true
}

# ------------------------------------------------------------------------------
# GitHub repository
# ------------------------------------------------------------------------------

gh_repo_exists() {
  local org="$1"
  local repo="$2"

  if [[ -n "${GH_HOST:-}" ]]; then
    gh api \
      --hostname "$GH_HOST" \
      -X GET \
      "/repos/${org}/${repo}" \
      >/dev/null 2>&1
  else
    gh api \
      -X GET \
      "/repos/${org}/${repo}" \
      >/dev/null 2>&1
  fi
}

# ------------------------------------------------------------------------------
# GitHub branch list
# ------------------------------------------------------------------------------

get_gh_branches() {
  local org="$1"
  local repo="$2"

  if [[ -n "${GH_HOST:-}" ]]; then
    gh api \
      --hostname "$GH_HOST" \
      "/repos/${org}/${repo}/branches?per_page=100" \
      --paginate \
      --jq '.[].name' |
      sort -u
  else
    gh api \
      "/repos/${org}/${repo}/branches?per_page=100" \
      --paginate \
      --jq '.[].name' |
      sort -u
  fi
}

# ------------------------------------------------------------------------------
# GitHub latest SHA
# ------------------------------------------------------------------------------

get_gh_latest_sha() {
  local org="$1"
  local repo="$2"
  local branch="$3"

  local encBranch

  encBranch="$(urlencode_py "$branch")"

  if [[ -n "${GH_HOST:-}" ]]; then
    gh api \
      --hostname "$GH_HOST" \
      "/repos/${org}/${repo}/commits?sha=${encBranch}&per_page=1" \
      --jq '.[0].sha // empty' \
      2>/dev/null ||
      true
  else
    gh api \
      "/repos/${org}/${repo}/commits?sha=${encBranch}&per_page=1" \
      --jq '.[0].sha // empty' \
      2>/dev/null ||
      true
  fi
}

# ------------------------------------------------------------------------------
# GitHub default branch
# ------------------------------------------------------------------------------

get_gh_default_branch() {
  local org="$1"
  local repo="$2"

  if [[ -n "${GH_HOST:-}" ]]; then
    gh api \
      --hostname "$GH_HOST" \
      "/repos/${org}/${repo}" \
      --jq '.default_branch // empty' \
      2>/dev/null ||
      true
  else
    gh api \
      "/repos/${org}/${repo}" \
      --jq '.default_branch // empty' \
      2>/dev/null ||
      true
  fi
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
# CSV escaping
# ------------------------------------------------------------------------------

csv_escape() {
  local value="$1"

  value="${value//$'\r'/ }"
  value="${value//$'\n'/ }"
  value="${value//\"/\"\"}"

  printf '"%s"' "$value"
}

# ------------------------------------------------------------------------------
# Startup
# ------------------------------------------------------------------------------

ensure_tooling
ensure_auth
check_tls

echo "==================================================" | tee -a "$LOG_FILE"
echo " Bitbucket ↔ GitHub Migration Validation (CLI) " | tee -a "$LOG_FILE"
echo "==================================================" | tee -a "$LOG_FILE"
echo "Using CSV: ${CSV_PATH}" | tee -a "$LOG_FILE"
echo "Using Bitbucket Base URL: ${BASE_URL}" | tee -a "$LOG_FILE"
echo "==================================================" | tee -a "$LOG_FILE"

# ------------------------------------------------------------------------------
# Validate CSV
# ------------------------------------------------------------------------------

if [[ ! -f "$CSV_PATH" ]]; then
  log_error "CSV file not found: $CSV_PATH"
  exit 1
fi

if [[ ! -s "$CSV_PATH" ]]; then
  log_error "CSV has no rows: $CSV_PATH"
  exit 1
fi

# Normalize CRLF/BOM without modifying the original file.
NORMALIZED_CSV="$(mktemp)"

tr -d '\r' < "$CSV_PATH" |
  sed '1s/^\xEF\xBB\xBF//' |
  grep -v '^[[:space:]]*$' \
  > "$NORMALIZED_CSV"

trap 'rm -f "$NORMALIZED_CSV"' EXIT

header="$(head -n 1 "$NORMALIZED_CSV")"

# ------------------------------------------------------------------------------
# Parse header
# ------------------------------------------------------------------------------

IFS=',' read -r -a HEADER_COLS <<< "$header"

declare -A HEADER_INDEX=()

for i in "${!HEADER_COLS[@]}"; do
  key="$(clean_csv_value "${HEADER_COLS[$i]}")"
  HEADER_INDEX["$key"]="$i"
done

for col in project-key repo github_org github_repo; do
  if [[ -z "${HEADER_INDEX[$col]+x}" ]]; then
    log_error "Missing required CSV column: ${col}"
    log_error "CSV header found: ${header}"
    exit 1
  fi
done

# ------------------------------------------------------------------------------
# Output files
# ------------------------------------------------------------------------------

summary_csv="validation-summary.csv"

cat > "$summary_csv" <<'EOF'
github_org,github_repo,bbs_project_key,bbs_repo,branch_count_bbs,branch_count_gh,branch_count_match,default_branch_bbs,default_branch_gh,sha_bbs,sha_gh,sha_match,notes
EOF

# ------------------------------------------------------------------------------
# Main validation loop
# ------------------------------------------------------------------------------

echo "==> Starting validation..." | tee -a "$LOG_FILE"

while IFS= read -r row || [[ -n "$row" ]]; do

  [[ -z "$row" ]] && continue

  IFS=',' read -r -a row_cols <<< "$row"

  bbsProjectKey="${row_cols[${HEADER_INDEX[project-key]}]:-}"
  bbsRepoSlug="${row_cols[${HEADER_INDEX[repo]}]:-}"
  ghOrg="${row_cols[${HEADER_INDEX[github_org]}]:-}"
  ghRepo="${row_cols[${HEADER_INDEX[github_repo]}]:-}"

  bbsProjectKey="$(clean_csv_value "$bbsProjectKey")"
  bbsRepoSlug="$(clean_csv_value "$bbsRepoSlug")"
  ghOrg="$(clean_csv_value "$ghOrg")"
  ghRepo="$(clean_csv_value "$ghRepo")"

  # Skip malformed rows.
  if [[ -z "${bbsProjectKey//[[:space:]]/}" ||
        -z "${bbsRepoSlug//[[:space:]]/}" ]]; then
    continue
  fi

  if [[ -z "${ghOrg//[[:space:]]/}" ||
        -z "${ghRepo//[[:space:]]/}" ]]; then

    log_warning "Skipping row with missing GitHub org/repo: ${bbsProjectKey}/${bbsRepoSlug}"
    continue
  fi

  echo "============================================================" | tee -a "$LOG_FILE"

  echo "ℹ️  [$(date -u +%Y-%m-%dT%H:%M:%SZ)] Validating: ${bbsProjectKey}/${bbsRepoSlug} -> ${ghOrg}/${ghRepo}" |
    tee -a "$LOG_FILE"

  echo "============================================================" | tee -a "$LOG_FILE"

  # --------------------------------------------------------------------------
  # Resolve Bitbucket repository slug
  # --------------------------------------------------------------------------

  resolvedRepoSlug="$(resolve_repo_slug "$bbsProjectKey" "$bbsRepoSlug")"

  # --------------------------------------------------------------------------
  # Check GitHub repository
  # --------------------------------------------------------------------------

  ghExists="yes"

  if ! gh_repo_exists "$ghOrg" "$ghRepo"; then

    ghExists="no"

    notes="repo not found or no access"

    log_error "GitHub repo not found or inaccessible: ${ghOrg}/${ghRepo}"

  else
    log_success "GitHub repository exists: ${ghOrg}/${ghRepo}"
  fi

  # --------------------------------------------------------------------------
  # Get Bitbucket branches
  # --------------------------------------------------------------------------

  bbsBranches=()

  if ! mapfile -t bbsBranches < <(
    get_bbs_branches "$bbsProjectKey" "$resolvedRepoSlug"
  ); then

    log_error "Unable to retrieve Bitbucket branches for ${bbsProjectKey}/${resolvedRepoSlug}"
    bbsBranches=()
  fi

  # Remove empty branch names.
  if (( ${#bbsBranches[@]} > 0 )); then
    mapfile -t bbsBranches < <(
      printf '%s\n' "${bbsBranches[@]}" |
        sed '/^[[:space:]]*$/d' |
        sort -u
    )
  fi

  # --------------------------------------------------------------------------
  # Get GitHub branches
  # --------------------------------------------------------------------------

  ghBranches=()

  if [[ "$ghExists" == "yes" ]]; then

    if ! mapfile -t ghBranches < <(
      get_gh_branches "$ghOrg" "$ghRepo"
    ); then

      log_error "Unable to retrieve GitHub branches for ${ghOrg}/${ghRepo}"
      ghBranches=()
    fi

    if (( ${#ghBranches[@]} > 0 )); then
      mapfile -t ghBranches < <(
        printf '%s\n' "${ghBranches[@]}" |
          sed '/^[[:space:]]*$/d' |
          sort -u
      )
    fi
  fi

  # --------------------------------------------------------------------------
  # Branch counts
  # --------------------------------------------------------------------------

  bbsBranchCount="${#bbsBranches[@]}"
  ghBranchCount="${#ghBranches[@]}"

  branchCountOk="false"

  if [[ "$bbsBranchCount" -eq "$ghBranchCount" ]]; then
    branchCountOk="true"
    log_success "Branch Count MATCHED | BBS=${bbsBranchCount} GitHub=${ghBranchCount}"
  else
    log_error "Branch Count MISMATCH | BBS=${bbsBranchCount} GitHub=${ghBranchCount}"
  fi

  # --------------------------------------------------------------------------
  # Compare branch names
  # --------------------------------------------------------------------------

  missingInGH=""
  missingInBBS=""

  if (( ${#bbsBranches[@]} > 0 )); then
    missingInGH="$(
      comm -23 \
        <(printf '%s\n' "${bbsBranches[@]}" | sort -u) \
        <(printf '%s\n' "${ghBranches[@]}" | sort -u) ||
        true
    )"
  fi

  if (( ${#ghBranches[@]} > 0 )); then
    missingInBBS="$(
      comm -13 \
        <(printf '%s\n' "${bbsBranches[@]}" | sort -u) \
        <(printf '%s\n' "${ghBranches[@]}" | sort -u) ||
        true
    )"
  fi

  if [[ -n "$missingInGH" ]]; then
    log_error "Branches missing in GitHub: $(echo "$missingInGH" | tr '\n' ' ' | sed 's/ *$//')"
  else
    log_success "No branches missing in GitHub"
  fi

  if [[ -n "$missingInBBS" ]]; then
    log_error "Extra branches in GitHub: $(echo "$missingInBBS" | tr '\n' ' ' | sed 's/ *$//')"
  else
    log_success "No extra branches found in GitHub"
  fi

  # --------------------------------------------------------------------------
  # Initialize SHA/default branch values
  # --------------------------------------------------------------------------

  shaMatch="false"

  defaultBranchBbs=""
  defaultBranchGh=""

  shaBbs=""
  shaGh=""

  notes="${notes:-}"

  # --------------------------------------------------------------------------
  # GitHub exists -> compare default branches and every common branch SHA
  # --------------------------------------------------------------------------

  if [[ "$ghExists" == "yes" ]]; then

    # ------------------------------------------------------------------------
    # Default branches
    # ------------------------------------------------------------------------

    defaultBranchBbs="$(
      get_bbs_default_branch \
        "$bbsProjectKey" \
        "$resolvedRepoSlug"
    )"

    defaultBranchGh="$(
      get_gh_default_branch \
        "$ghOrg" \
        "$ghRepo"
    )"

    if [[ -n "$defaultBranchBbs" &&
          -n "$defaultBranchGh" &&
          "$defaultBranchBbs" != "$defaultBranchGh" ]]; then

      notes="${notes:+$notes; }default branch mismatch"

      log_warning \
        "Default branch name mismatch: BBS='${defaultBranchBbs}' GitHub='${defaultBranchGh}'"
    fi

    # ------------------------------------------------------------------------
    # Default branch SHA
    # ------------------------------------------------------------------------

    if [[ -n "$defaultBranchBbs" ]]; then
      shaBbs="$(
        get_bbs_latest_sha \
          "$bbsProjectKey" \
          "$resolvedRepoSlug" \
          "$defaultBranchBbs"
      )"
    fi

    if [[ -n "$defaultBranchGh" ]]; then
      shaGh="$(
        get_gh_latest_sha \
          "$ghOrg" \
          "$ghRepo" \
          "$defaultBranchGh"
      )"
    fi

    log_info \
      "Default branch comparison: BBS=${defaultBranchBbs:-N/A} | GitHub=${defaultBranchGh:-N/A}"

    if [[ -n "$shaBbs" && -n "$shaGh" && "$shaBbs" == "$shaGh" ]]; then
      log_success \
        "Default branch SHA MATCHED: ${defaultBranchBbs:-unknown} | ${shaBbs}"
    else
      log_error \
        "Default branch SHA MISMATCH: Branch='${defaultBranchBbs:-${defaultBranchGh:-unknown}}' | BBS=${shaBbs:-N/A} | GitHub=${shaGh:-N/A}"
    fi

    # ------------------------------------------------------------------------
    # Compare EVERY common branch SHA
    #
    # This replaces the previous implementation which only checked 9
    # additional branches.
    # ------------------------------------------------------------------------

    branchShaFailures=0
    branchShaChecked=0
    branchShaMatched=0

    declare -A bbsBranchSet=()
    declare -A ghBranchSet=()

    for b in "${bbsBranches[@]}"; do
      [[ -z "$b" ]] && continue
      bbsBranchSet["$b"]=1
    done

    for b in "${ghBranches[@]}"; do
      [[ -z "$b" ]] && continue
      ghBranchSet["$b"]=1
    done

    # Sort common branch names to make validation output deterministic.
    commonBranches=()

    for b in "${bbsBranches[@]}"; do
      [[ -z "$b" ]] && continue

      if [[ -n "${ghBranchSet[$b]:-}" ]]; then
        commonBranches+=("$b")
      fi
    done

    if (( ${#commonBranches[@]} > 0 )); then
      mapfile -t commonBranches < <(
        printf '%s\n' "${commonBranches[@]}" |
          sort -u
      )
    fi

    for b in "${commonBranches[@]}"; do

      branchShaChecked=$((branchShaChecked + 1))

      bbsBranchSha="$(
        get_bbs_latest_sha \
          "$bbsProjectKey" \
          "$resolvedRepoSlug" \
          "$b" \
          2>/dev/null ||
          true
      )"

      ghBranchSha="$(
        get_gh_latest_sha \
          "$ghOrg" \
          "$ghRepo" \
          "$b" \
          2>/dev/null ||
          true
      )"

      branchShaMatch="false"

      if [[ -n "$bbsBranchSha" &&
            -n "$ghBranchSha" &&
            "$bbsBranchSha" == "$ghBranchSha" ]]; then

        branchShaMatch="true"
        branchShaMatched=$((branchShaMatched + 1))

        log_success \
          "Branch SHA MATCHED | '${b}' | ${bbsBranchSha}"

      else

        branchShaFailures=$((branchShaFailures + 1))

        log_error \
          "Branch SHA MISMATCH | '${b}' | BBS=${bbsBranchSha:-N/A} | GitHub=${ghBranchSha:-N/A}"
      fi
    done

    # ------------------------------------------------------------------------
    # Determine overall SHA status
    # ------------------------------------------------------------------------

    #
    # SHA match requires:
    #
    #   - both default branch names available
    #   - default branch SHA available
    #   - default branch SHA equal
    #   - every common branch SHA equal
    #   - no missing branches
    #   - no extra branches
    #
    if [[ -n "$shaBbs" &&
          -n "$shaGh" &&
          "$shaBbs" == "$shaGh" &&
          "$branchShaFailures" -eq 0 &&
          -z "$missingInGH" &&
          -z "$missingInBBS" ]]; then

      shaMatch="true"

    else
      shaMatch="false"
    fi

    log_info \
      "Branch SHA validation: checked=${branchShaChecked}, matched=${branchShaMatched}, failed=${branchShaFailures}"

  else

    shaMatch="false"

    notes="repo not found or no access"

  fi

  # --------------------------------------------------------------------------
  # Additional notes
  # --------------------------------------------------------------------------

  if [[ "$ghExists" == "yes" ]]; then

    if [[ "$ghBranchCount" -eq 0 && "$bbsBranchCount" -gt 0 ]]; then
      notes="${notes:+$notes; }no branches on GH"
    fi

    if [[ -n "$missingInGH" ]]; then
      notes="${notes:+$notes; }branches missing in GH"
    fi

    if [[ -n "$missingInBBS" ]]; then
      notes="${notes:+$notes; }extra branches in GH"
    fi

    if [[ "$shaMatch" != "true" &&
          -z "$notes" ]]; then
      notes="branch SHA mismatch"
    fi

  fi

  # --------------------------------------------------------------------------
  # Overall validation result
  # --------------------------------------------------------------------------

  validationPassed="false"

  if [[ "$ghExists" == "yes" &&
        "$branchCountOk" == "true" &&
        -z "$missingInGH" &&
        -z "$missingInBBS" &&
        "$shaMatch" == "true" ]]; then

    validationPassed="true"

    log_success \
      "FULL VALIDATION PASSED: ${ghOrg}/${ghRepo}"

  else

    log_error \
      "VALIDATION DISCREPANCY: ${ghOrg}/${ghRepo}"
  fi

  # --------------------------------------------------------------------------
  # Write CSV row
  #
  # IMPORTANT:
  #
  #   $7  = branch_count_match
  #   $12 = sha_match
  #
  # The workflow summary must therefore use:
  #
  #   $7 == true && $12 == true
  # --------------------------------------------------------------------------

  printf '%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n' \
    "$(csv_escape "$ghOrg")" \
    "$(csv_escape "$ghRepo")" \
    "$(csv_escape "$bbsProjectKey")" \
    "$(csv_escape "$resolvedRepoSlug")" \
    "$bbsBranchCount" \
    "$ghBranchCount" \
    "$branchCountOk" \
    "$(csv_escape "$defaultBranchBbs")" \
    "$(csv_escape "$defaultBranchGh")" \
    "$(csv_escape "$shaBbs")" \
    "$(csv_escape "$shaGh")" \
    "$shaMatch" \
    "$(csv_escape "$notes")" \
    >> "$summary_csv"

  echo "✅ Validation completed for: ${ghOrg}/${ghRepo}" |
    tee -a "$LOG_FILE"

done < <(tail -n +2 "$NORMALIZED_CSV")

echo "[$(date)] All validations from CSV completed" |
  tee -a "$LOG_FILE"

# ------------------------------------------------------------------------------
# Generate Markdown summary
# ------------------------------------------------------------------------------

md="validation_summary_$(date +%Y%m%d).md"

{
  echo "# Bitbucket ↔ GitHub Validation Summary"
  echo
  echo "| GitHub Repo | BBS Repo | Branch Count (BBS/GH) | Branch Count Match | Latest SHA Match | Notes |"
  echo "|---|---|---:|---|---|---|"

  tail -n +2 "$summary_csv" |
  while IFS=',' read -r \
    ghOrg \
    ghRepo \
    bbsKey \
    bbsRepo \
    bcB \
    ghC \
    bcOk \
    defaultBbs \
    defaultGh \
    shaBbs \
    shaGh \
    shaOk \
    notes; do

    # Remove CSV quoting for display.
    ghOrg="${ghOrg//\"/}"
    ghRepo="${ghRepo//\"/}"
    bbsKey="${bbsKey//\"/}"
    bbsRepo="${bbsRepo//\"/}"
    notes="${notes//\"/}"

    [[ -z "$ghOrg" && -z "$ghRepo" ]] && continue

    branchMark="❌"
    shaMark="❌"

    [[ "$bcOk" == "true" ]] && branchMark="✅"
    [[ "$shaOk" == "true" ]] && shaMark="✅"

    printf \
      "| %s/%s | %s/%s | %s/%s | %s | %s | %s |\n" \
      "$ghOrg" \
      "$ghRepo" \
      "$bbsKey" \
      "$bbsRepo" \
      "$bcB" \
      "$ghC" \
      "$branchMark" \
      "$shaMark" \
      "$notes"

  done

} > "$md"

# ------------------------------------------------------------------------------
# Calculate totals
# ------------------------------------------------------------------------------

total_validated="$(
  awk -F',' '
    NR > 1 {
      c++
    }
    END {
      print c+0
    }
  ' "$summary_csv"
)"

passed="$(
  awk -F',' '
    NR > 1 && $7=="true" && $12=="true" {
      c++
    }
    END {
      print c+0
    }
  ' "$summary_csv"
)"

failed=$((total_validated - passed))

# ------------------------------------------------------------------------------
# Console summary
# ------------------------------------------------------------------------------

echo
echo "======================= Summary ===========================" | tee -a "$LOG_FILE"
cat "$md" | tee -a "$LOG_FILE"
echo "============================================================" | tee -a "$LOG_FILE"

echo
echo "Total repositories validated : ${total_validated}" | tee -a "$LOG_FILE"
echo "Passed                       : ${passed}" | tee -a "$LOG_FILE"
echo "Failed / discrepancies      : ${failed}" | tee -a "$LOG_FILE"
echo

# ------------------------------------------------------------------------------
# GitHub Actions annotations
# ------------------------------------------------------------------------------

if (( total_validated == 0 )); then

  echo "::notice::No repositories were validated."

elif (( failed == 0 )); then

  echo "::notice::All ${total_validated} repositories validated successfully (branch count, branch names, and branch SHAs match)."

else

  if (( passed == 0 )); then
    echo "::error::All ${total_validated} repositories have validation discrepancies."
  else
    echo "::warning::Validation completed with discrepancies: ${passed} matched, ${failed} with issues (of ${total_validated})."
  fi

  awk -F',' '
    NR > 1 && !($7=="true" && $12=="true") {
      gsub(/^"|"$/, "", $1)
      gsub(/^"|"$/, "", $2)
      gsub(/^"|"$/, "", $13)

      printf "::warning::Validation discrepancy: %s/%s (%s)\n", $1, $2, $13
    }
  ' "$summary_csv"

fi

# ------------------------------------------------------------------------------
# Optional fail workflow
# ------------------------------------------------------------------------------

if [[ "${FAIL_ON_VALIDATION_FAILURES,,}" == "true" &&
      "$failed" -gt 0 ]]; then

  echo "::error::FAIL_ON_VALIDATION_FAILURES=true and ${failed} repository(ies) failed validation."

  exit 1
fi

exit 0
