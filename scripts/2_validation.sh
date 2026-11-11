#!/usr/bin/env bash
# ------------------------------------------------------------------------------
# Bitbucket ↔ GitHub Migration Validation (CLI)
# - Validates branch counts and latest SHAs between Bitbucket S/DC and GitHub
# - Writes: validation-log-<date>.txt, validation-summary.csv, validation-summary.md
#
# CSV columns required: project-key, repo, url, github_org, github_repo (others ignored)
#
# Env:
#   BBS_BASE_URL   : e.g., http://bitbucket.example.com:7990 (or pass -b)
#   Auth: BBS_PAT OR (BBS_AUTH_TYPE=Basic with BBS_USERNAME + BBS_PASSWORD)
#   gh auth status (GH_TOKEN/GH_PAT or interactive)
#
# Usage:
#   ./2_validation.sh [-c repos.csv] [-b http://host:7990]
# ------------------------------------------------------------------------------

set -euo pipefail

CSV_PATH="./repos.csv"
BBS_BASE_URL="${BBS_BASE_URL:-}"

while getopts ":c:b:" opt; do
  case "$opt" in
    c) CSV_PATH="$OPTARG" ;;
    b) BBS_BASE_URL="$OPTARG" ;;
    *) echo "Usage: $0 [-c repos.csv] [-b BBS_BASE_URL]" >&2; exit 1 ;;
  esac
done

FAIL_ON_VALIDATION_FAILURES="${FAIL_ON_VALIDATION_FAILURES:-false}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(git -C "$SCRIPT_DIR" rev-parse --show-toplevel 2>/dev/null || printf '%s' "$SCRIPT_DIR")"
OUTPUT_DIR="${GITHUB_WORKSPACE:-$REPO_ROOT}"
mkdir -p "$OUTPUT_DIR"

LOG_FILE="${OUTPUT_DIR}/validation-log-$(date +'%Y%m%d').txt"
SUMMARY_CSV_PATH="${OUTPUT_DIR}/validation-summary.csv"
SUMMARY_MD_PATH="${OUTPUT_DIR}/validation_summary_$(date +%Y%m%d).md"
: > "$LOG_FILE"
echo "github_org,github_repo,bbs_project_key,bbs_repo,branch_count_bbs,branch_count_gh,branch_count_match,default_branch_bbs,default_branch_gh,sha_bbs,sha_gh,sha_match,notes,pipeline_dispatch_status" > "$SUMMARY_CSV_PATH"
: > "$SUMMARY_MD_PATH"

C_GREEN='\033[0;32m'; C_YELLOW='\033[1;33m'; C_BLUE='\033[0;34m'; C_RED='\033[0;31m'; C_NC='\033[0m'
log_info()    { echo -e "${C_BLUE}[INFO]${C_NC} $1"      | tee -a "$LOG_FILE"; }
log_success() { echo -e "${C_GREEN}[OK]${C_NC} $1"       | tee -a "$LOG_FILE"; }
log_warning() { echo -e "${C_YELLOW}[WARNING]${C_NC} $1" | tee -a "$LOG_FILE"; }
log_error()   { echo -e "${C_RED}[ERROR]${C_NC} $1"      | tee -a "$LOG_FILE" >&2; }

# ensure_tooling() {
#   if ! command -v gh >/dev/null 2>&1; then
#     log_error "GitHub CLI (gh) is not installed. See https://cli.github.com/"
#     exit 1
#   fi
#   log_info "gh version: $(gh --version | head -n 1)"
# }

# ensure_auth() {
#   if [[ -n "${GH_PAT:-}" && -z "${GH_TOKEN:-}" ]]; then
#     export GH_TOKEN="$GH_PAT"
#   fi
#   if ! gh auth status >/dev/null 2>&1; then
#     log_error "GitHub CLI not authenticated. Run: gh auth login (or set GH_TOKEN/GH_PAT)."
#     exit 1
#   fi
# }

# ensure_tooling
# ensure_auth

if [[ -z "$BBS_BASE_URL" ]]; then
  log_error "BBS_BASE_URL is required (pass -b or export BBS_BASE_URL)."
  exit 1
fi
BASE_URL="${BBS_BASE_URL%/}"

# ---- Bitbucket auth header ----------------------------------------------------
auth_header() {
  if [[ -n "${BBS_PAT:-}" ]]; then
    printf "Authorization: Bearer %s" "$BBS_PAT"
  elif [[ "${BBS_AUTH_TYPE:-}" == "Basic" && -n "${BBS_USERNAME:-}" && -n "${BBS_PASSWORD:-}" ]]; then
    local b64; b64="$(printf '%s:%s' "$BBS_USERNAME" "$BBS_PASSWORD" | base64)"
    printf "Authorization: Basic %s" "$b64"
  else
    echo "[ERROR] Provide Bitbucket credentials via BBS_PAT (preferred) or set BBS_AUTH_TYPE=Basic with BBS_USERNAME/BBS_PASSWORD." >&2
    exit 1
  fi
}

DISABLE_SSL_VERIFY=false
case "${BBS_DISABLE_SSL_VERIFY:-}" in
  [Yy]|[Yy][Ee][Ss]|[Tt][Rr][Uu][Ee]|1) DISABLE_SSL_VERIFY=true ;;
esac
CURL_OPTS=(-sS)
$DISABLE_SSL_VERIFY && CURL_OPTS+=(--insecure)

curl_json() { curl "${CURL_OPTS[@]}" -H "$(auth_header)" "$1"; }

check_tls() {
  if $DISABLE_SSL_VERIFY; then
    log_warning "TLS certificate verification is DISABLED (BBS_DISABLE_SSL_VERIFY set). Proceeding without cert validation."
    return 0
  fi
  local probe rc
  probe="$(curl -sS -o /dev/null "${BASE_URL}/rest/api/1.0/projects?limit=1" 2>&1)"; rc=$?
  case "$rc" in
    35|51|58|59|60|66|77|83|91)
      log_error "TLS/SSL certificate validation failed for ${BASE_URL} (curl exit ${rc}): ${probe}"
      log_error "If this host uses a self-signed or internal CA certificate intentionally, re-run with BBS_DISABLE_SSL_VERIFY=Y."
      exit 1
      ;;
  esac
  return 0
}
check_tls

urlencode_py() {
  python3 - "$1" <<'PY'
import sys, urllib.parse
print(urllib.parse.quote(sys.argv[1]))
PY
}

urlencode_uri() {
  urlencode_py "$1"
}

declare -A SLUG_CACHE=()

WARN_SLUG() { log_warning "$*" >&2; }

resolve_repo_slug() {
  local projectKey="$1" value="$2"
  value="${value#"${value%%[![:space:]]*}"}"
  value="${value%"${value##*[![:space:]]}"}"
  projectKey="${projectKey#"${projectKey%%[![:space:]]*}"}"
  projectKey="${projectKey%"${projectKey##*[![:space:]]}"}"
  local key="${projectKey}/${value}"
  if [[ -n "${SLUG_CACHE[$key]:-}" ]]; then
    printf '%s' "${SLUG_CACHE[$key]}"
    return 0
  fi

  local encP encV status probe_body
  probe_body="$(mktemp)"
  encP="$(urlencode_uri "$projectKey")"
  encV="$(urlencode_uri "$value")"

  status="$(curl "${CURL_OPTS[@]}" -o "$probe_body" -w '%{http_code}' -H "$(auth_header)" \
    "${BASE_URL}/rest/api/1.0/projects/${encP}/repos/${encV}" 2>/dev/null || echo 000)"
  if [[ "$status" == "200" ]]; then
    local realSlug; realSlug="$(jq -r '.slug // empty' < "$probe_body" 2>/dev/null || true)"
    rm -f "$probe_body"
    if [[ -n "$realSlug" ]]; then
      if [[ "$realSlug" != "$value" ]]; then
        WARN_SLUG "'${value}' is a repository NAME, not a slug. Resolved to slug '${realSlug}' for ${projectKey}."
      fi
      SLUG_CACHE[$key]="$realSlug"
      printf '%s' "$realSlug"
      return 0
    fi
  fi
  rm -f "$probe_body"

  local start=0 resp found=""
  while :; do
    resp="$(curl_json "${BASE_URL}/rest/api/1.0/projects/${encP}/repos?limit=100&start=${start}" 2>/dev/null || true)"
    [[ -z "$resp" ]] && break
    found="$(printf '%s' "$resp" | jq -r --arg n "$value" '.values[]? | select(((.name // "") | ascii_downcase) == ($n | ascii_downcase)) | .slug' 2>/dev/null | head -n1 || true)"
    [[ -n "$found" ]] && break
    [[ "$(printf '%s' "$resp" | jq -r '.isLastPage' 2>/dev/null)" == "true" ]] && break
    local nextStart; nextStart="$(printf '%s' "$resp" | jq -r '.nextPageStart // empty' 2>/dev/null)"
    [[ -z "$nextStart" ]] && break
    start="$nextStart"
  done

  if [[ -z "$found" ]]; then
    local resp2
    resp2="$(curl "${CURL_OPTS[@]}" -H "$(auth_header)" "${BASE_URL}/rest/api/1.0/repos?projectkey=${encP}&name=${encV}&limit=100" 2>/dev/null || true)"
    if [[ -n "$resp2" ]]; then
      found="$(printf '%s' "$resp2" | jq -r --arg n "$value" --arg pk "$projectKey" '.values[]? | select((((.project.key // "")|ascii_downcase)==($pk|ascii_downcase)) and (((.name // "")|ascii_downcase)==($n|ascii_downcase))) | .slug' 2>/dev/null | head -n1 || true)"
    fi
  fi

  if [[ -n "$found" ]]; then
    log_warning "'${value}' is a repository NAME, not a slug. Resolved to slug '${found}' for ${projectKey}." >&2
    SLUG_CACHE[$key]="$found"
    printf '%s' "$found"
    return 0
  fi

  SLUG_CACHE[$key]="$value"
  printf '%s' "$value"
  return 0
}

# ---- Bitbucket helpers --------------------------------------------------------
get_bbs_branches() {
  local projectKey="$1" repoSlug="$2" start=0
  local branches=()
  local encProjectKey encRepoSlug; encProjectKey="$(urlencode_py "$projectKey")"; encRepoSlug="$(urlencode_py "$repoSlug")"
  while :; do
    local resp; resp="$(curl_json "${BASE_URL}/rest/api/1.0/projects/${encProjectKey}/repos/${encRepoSlug}/branches?limit=500&start=${start}")"
    mapfile -t chunk < <(echo "$resp" | jq -r '.values[]?.displayId')
    branches+=("${chunk[@]}")
    local isLast; isLast="$(echo "$resp" | jq -r '.isLastPage')"
    local nextStart; nextStart="$(echo "$resp" | jq -r '.nextPageStart // empty')"
    [[ "$isLast" == "true" ]] && break
    [[ -z "$nextStart" ]] && break
    start="$nextStart"
  done
  printf "%s\n" "${branches[@]}" | sort -u
}

get_bbs_latest_sha() {
  local projectKey="$1" repoSlug="$2" branch="$3"
  local encProjectKey encRepoSlug encBranch
  encProjectKey="$(urlencode_py "$projectKey")"; encRepoSlug="$(urlencode_py "$repoSlug")"; encBranch="$(urlencode_py "$branch")"
  local resp; resp="$(curl_json "${BASE_URL}/rest/api/1.0/projects/${encProjectKey}/repos/${encRepoSlug}/commits?until=${encBranch}&limit=1")"
  printf '%s' "$(echo "$resp" | jq -r '.values[0].id // empty')"
}

to_epoch_seconds() {
  local value="${1:-}"
  if [[ -z "$value" ]]; then
    printf '0'
    return 0
  fi

  if [[ "$value" =~ ^[0-9]+$ ]]; then
    if (( ${#value} > 10 )); then
      printf '%s' "$(( value / 1000 ))"
    else
      printf '%s' "$value"
    fi
    return 0
  fi

  python3 - "$value" <<'PY'
import sys
from datetime import datetime
value = sys.argv[1].strip()
if not value:
    print(0)
    raise SystemExit
candidates = []
if value.endswith('Z'):
    candidates.append(value[:-1] + '+00:00')
else:
    candidates.append(value)
if value.endswith(' UTC'):
    candidates.append(value.replace(' UTC', '+00:00'))
for candidate in candidates:
    try:
        dt = datetime.fromisoformat(candidate)
        print(int(dt.timestamp()))
        raise SystemExit
    except Exception:
        pass
try:
    dt = datetime.strptime(value, '%Y-%m-%dT%H:%M:%S.%fZ')
    print(int(dt.replace(tzinfo=None).timestamp()))
    raise SystemExit
except Exception:
    pass
try:
    dt = datetime.strptime(value, '%Y-%m-%dT%H:%M:%SZ')
    print(int(dt.replace(tzinfo=None).timestamp()))
    raise SystemExit
except Exception:
    pass
print(0)
PY
}

epoch_to_iso8601() {
  local epoch="${1:-0}"
  python3 - "$epoch" <<'PY'
import sys
from datetime import datetime, timezone
value = sys.argv[1].strip()
try:
    epoch = int(value)
except ValueError:
    print('1970-01-01T00:00:00Z')
    raise SystemExit
print(datetime.fromtimestamp(epoch, timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ'))
PY
}

get_bbs_branch_last_commit_ts() {
  local projectKey="$1" repoSlug="$2" branch="$3"
  local encProjectKey encRepoSlug encBranch
  encProjectKey="$(urlencode_py "$projectKey")"; encRepoSlug="$(urlencode_py "$repoSlug")"; encBranch="$(urlencode_py "$branch")"
  local resp ts
  resp="$(curl_json "${BASE_URL}/rest/api/1.0/projects/${encProjectKey}/repos/${encRepoSlug}/commits?until=${encBranch}&limit=1")"
  ts="$(echo "$resp" | jq -r '.values[0].authorTimestamp // .values[0].committerTimestamp // empty' 2>/dev/null || true)"
  to_epoch_seconds "$ts"
}

# ---- GitHub helpers -----------------------------------------------------------
gh_repo_exists() { gh api -X GET "/repos/$1/$2" >/dev/null 2>&1; }

get_gh_branches() {
  gh api "/repos/$1/$2/branches" --paginate | jq -r '.[].name' | sort -u
}

get_gh_latest_sha() {
  local org="$1" repo="$2" branch="$3"
  local encBranch; encBranch="$(urlencode_py "$branch")"
  gh api "/repos/${org}/${repo}/commits?sha=${encBranch}&per_page=1" --jq '.[0].sha // empty' 2>/dev/null || true
}

get_gh_branch_last_commit_ts() {
  local org="$1" repo="$2" branch="$3"
  local encBranch dateValue isoTs
  encBranch="$(urlencode_py "$branch")"
  dateValue="$(gh api "/repos/${org}/${repo}/commits?sha=${encBranch}&per_page=1" --jq '.[0].commit.author.date // .[0].commit.committer.date // empty' 2>/dev/null || true)"
  isoTs="${dateValue:-}"
  to_epoch_seconds "$isoTs"
}

status_marker() { # $1: ok|true|false
  [[ "$1" == "true" ]] && echo "✅ Matching" || echo "❌ Not Matching"
}

# ---- Banners ------------------------------------------------------------------
echo "=================================================="
echo " Bitbucket ↔ GitHub Migration Validation (CLI) "
echo "=================================================="
echo "Using CSV: ${CSV_PATH}"
echo "Using Bitbucket Base URL: ${BASE_URL}"

# ---- CSV checks ---------------------------------------------------------------
[[ -f "$CSV_PATH" ]] || { echo "[ERROR] CSV file not found: $CSV_PATH" | tee -a "$LOG_FILE"; exit 1; }
[[ -s "$CSV_PATH" ]] || { echo "[ERROR] CSV has no rows: $CSV_PATH" | tee -a "$LOG_FILE"; exit 1; }

# Validate header
header="$(head -n1 "$CSV_PATH")"
for col in project-key repo github_org github_repo; do
  echo "$header" | grep -q "$col" || { echo "Missing required column: ${col}" >&2; exit 1; }
done

summary_csv="$SUMMARY_CSV_PATH"
echo "github_org,github_repo,bbs_project_key,bbs_repo,branch_count_bbs,branch_count_gh,branch_count_match,default_branch_bbs,default_branch_gh,sha_bbs,sha_gh,sha_match,notes,pipeline_dispatch_status" > "$summary_csv"

echo "==> Starting validation..."

# Process rows
header="$(head -n 1 "$CSV_PATH")"
IFS=',' read -r -a HEADER_COLS <<< "$header"
declare -A HEADER_INDEX=()
for i in "${!HEADER_COLS[@]}"; do
  key="${HEADER_COLS[$i]//\"/}"
  key="${key//$'\r'/}"
  HEADER_INDEX["$key"]="$i"
done

while IFS= read -r row || [[ -n "$row" ]]; do
  row="${row%$'\r'}"
  if [[ -z "$row" ]]; then
    continue
  fi

  IFS=',' read -r -a row_cols <<< "$row"

  bbsProjectKey="${row_cols[${HEADER_INDEX[project-key]:-0}]:-}"
  bbsRepoSlug="${row_cols[${HEADER_INDEX[repo]:-1}]:-}"
  ghOrg="${row_cols[${HEADER_INDEX[github_org]:-${HEADER_INDEX[gh_org]:-0}}]:-}"
  ghRepo="${row_cols[${HEADER_INDEX[github_repo]:-${HEADER_INDEX[gh_repo]:-1}}]:-}"

  bbsProjectKey="${bbsProjectKey//\"/}"
  bbsRepoSlug="${bbsRepoSlug//\"/}"
  ghOrg="${ghOrg//\"/}"
  ghRepo="${ghRepo//\"/}"
  bbsProjectKey="${bbsProjectKey//[$'\r\n']/}"
  bbsRepoSlug="${bbsRepoSlug//[$'\r\n']/}"
  ghOrg="${ghOrg//[$'\r\n']/}"
  ghRepo="${ghRepo//[$'\r\n']/}"

  if [[ -z "${bbsProjectKey//[[:space:]]/}" || -z "${bbsRepoSlug//[[:space:]]/}" ]]; then
    continue
  fi

  if [[ -z "${ghOrg//[[:space:]]/}" || -z "${ghRepo//[[:space:]]/}" ]]; then
    echo "[WARNING] Skipping row with missing GitHub org/repo values: ${bbsProjectKey}/${bbsRepoSlug}" | tee -a "$LOG_FILE"
    continue
  fi

  echo "============================================================" | tee -a "$LOG_FILE"
  header_line="ℹ️  [$(date -u +%Y-%m-%dT%H:%M:%SZ)] Validating: ${bbsProjectKey}/${bbsRepoSlug} -> ${ghOrg}/${ghRepo}"
  echo "$header_line" | tee -a "$LOG_FILE"
  echo "============================================================" | tee -a "$LOG_FILE"

  # Optional snapshot (ignore failures)
  gh repo view "${ghOrg}/${ghRepo}" --json createdAt,diskUsage,defaultBranchRef,isPrivate >/dev/null 2>&1 || true

  ghExists="yes"
  if ! gh_repo_exists "$ghOrg" "$ghRepo"; then
    msg="[$(date)] GitHub repo not found or inaccessible: ${ghOrg}/${ghRepo}. Treating GH side as empty."
    echo "$msg" | tee -a "$LOG_FILE"
    ghExists="no"
  fi

  bbsRepoSlug="$(resolve_repo_slug "$bbsProjectKey" "$bbsRepoSlug")"
  mapfile -t bbsBranches < <(get_bbs_branches "$bbsProjectKey" "$bbsRepoSlug")
  mapfile -t ghBranches < <( [[ "$ghExists" == "yes" ]] && get_gh_branches "$ghOrg" "$ghRepo" || true )

  bbsBranchCount="${#bbsBranches[@]}"
  ghBranchCount="${#ghBranches[@]}"
  branchCountOk="false"; [[ "$bbsBranchCount" -eq "$ghBranchCount" ]] && branchCountOk="true"
  if [[ "$branchCountOk" == "true" ]]; then
    echo "✅ Branch Count MATCHED | BBS=${bbsBranchCount} GitHub=${ghBranchCount}" | tee -a "$LOG_FILE"
  else
    echo "❌ Branch Count MISMATCH | BBS=${bbsBranchCount} GitHub=${ghBranchCount}" | tee -a "$LOG_FILE"
  fi

  missingInGH=$(comm -23 <(printf "%s\n" "${bbsBranches[@]}" | sort) <(printf "%s\n" "${ghBranches[@]}" | sort || true) || true)
  missingInBBS=$(comm -13 <(printf "%s\n" "${bbsBranches[@]}" | sort) <(printf "%s\n" "${ghBranches[@]}" | sort || true) || true)
  if [[ -n "$missingInGH" ]]; then
    echo "❌ Branches missing in GitHub: $(echo "$missingInGH" | tr '\n' ' ' | sed 's/ *$//')" | tee -a "$LOG_FILE"
  else
    echo "✅ No branches missing in GitHub" | tee -a "$LOG_FILE"
  fi
  if [[ -n "$missingInBBS" ]]; then
    echo "❌ Extra branches in GitHub (not in Bitbucket): $(echo "$missingInBBS" | tr '\n' ' ' | sed 's/ *$//')" | tee -a "$LOG_FILE"
  else
    echo "✅ No extra branches found" | tee -a "$LOG_FILE"
  fi

  shaMatch="false"
  defaultBranchBbs=""
  defaultBranchGh=""
  shaBbs=""
  shaGh=""
  notes=""

  if [[ "$ghExists" == "yes" ]]; then
    defaultBranchGh="$(gh api "/repos/${ghOrg}/${ghRepo}" --jq '.default_branch' 2>/dev/null || true)"
    defaultBranchBbs="$(curl_json "${BASE_URL}/rest/api/1.0/projects/$(urlencode_py "$bbsProjectKey")/repos/$(urlencode_py "$bbsRepoSlug")/branches/default" 2>/dev/null | jq -r '.displayId // empty' 2>/dev/null || true)"

    if [[ -n "$defaultBranchBbs" ]]; then
      shaBbs="$(get_bbs_latest_sha "$bbsProjectKey" "$bbsRepoSlug" "$defaultBranchBbs")"
    fi
    if [[ -n "$defaultBranchGh" ]]; then
      shaGh="$(get_gh_latest_sha "$ghOrg" "$ghRepo" "$defaultBranchGh")"
    fi

    if [[ -n "$shaBbs" && -n "$shaGh" && "$shaBbs" == "$shaGh" ]]; then
      shaMatch="true"
    fi

    echo "ℹ️ Comparing latest commit SHA on default branches: BBS=${defaultBranchBbs:-N/A} | GH=${defaultBranchGh:-N/A}" | tee -a "$LOG_FILE"
    echo "Branch '${defaultBranchBbs:-${defaultBranchGh:-unknown}}': BBS SHA=${shaBbs:-N/A} | GitHub SHA=${shaGh:-N/A} | $(status_marker "$shaMatch")" | tee -a "$LOG_FILE"

    declare -A seen=()
    declare -a recentBranches=()
    for b in "${bbsBranches[@]}" "${ghBranches[@]}"; do
      [[ -z "$b" ]] && continue
      [[ "$b" == "$defaultBranchBbs" || "$b" == "$defaultBranchGh" ]] && continue
      if [[ -n "${seen[$b]:-}" ]]; then
        continue
      fi
      seen["$b"]=1

      bbsTs="$(get_bbs_branch_last_commit_ts "$bbsProjectKey" "$bbsRepoSlug" "$b" 2>/dev/null || echo 0)"
      ghTs="$(get_gh_branch_last_commit_ts "$ghOrg" "$ghRepo" "$b" 2>/dev/null || echo 0)"
      newestTs=$(( bbsTs > ghTs ? bbsTs : ghTs ))
      recentBranches+=("${b}|${newestTs}")
    done

    if ((${#recentBranches[@]} > 0)); then
      mapfile -t latestBranches < <(printf '%s\n' "${recentBranches[@]}" | sort -t'|' -k2,2nr | head -n 10)
      echo "ℹ️ Selected latest 10 non-default branches by most recent commit timestamp:" | tee -a "$LOG_FILE"
      for branchEntry in "${latestBranches[@]}"; do
        branchName="${branchEntry%%|*}"
        branchTs="${branchEntry##*|}"
        branchDate="$(epoch_to_iso8601 "$branchTs")"
        echo "  - ${branchName} (date=${branchDate})" | tee -a "$LOG_FILE"
      done

      for branchEntry in "${latestBranches[@]}"; do
        branchName="${branchEntry%%|*}"
        bbsBranchSha="$(get_bbs_latest_sha "$bbsProjectKey" "$bbsRepoSlug" "$branchName" 2>/dev/null || true)"
        ghBranchSha="$(get_gh_latest_sha "$ghOrg" "$ghRepo" "$branchName" 2>/dev/null || true)"
        branchShaMatch="false"
        if [[ -n "$bbsBranchSha" && -n "$ghBranchSha" && "$bbsBranchSha" == "$ghBranchSha" ]]; then
          branchShaMatch="true"
        fi
        if [[ "$branchShaMatch" != "true" ]]; then
          shaMatch="false"
        fi

        echo "Branch '$branchName': BBS SHA=${bbsBranchSha:-N/A} | GitHub SHA=${ghBranchSha:-N/A} | $(status_marker "$branchShaMatch")" | tee -a "$LOG_FILE"
      done
    else
      echo "ℹ️ No non-default branches available for recent-branch validation." | tee -a "$LOG_FILE"
    fi
  else
    notes="repo not found or no access"
  fi

  if [[ "$ghExists" == "no" ]]; then
    notes="repo not found or no access"
  elif [[ "$ghBranchCount" -eq 0 && "$bbsBranchCount" -gt 0 ]]; then
    notes="no branches on GH"
  fi

  # Trigger the follow-on workflow immediately for this repository only when
  # both branch-count and SHA validation pass. Dispatch is asynchronous.
  dispatchStatus="not_attempted"
  if [[ "$ghExists" == "yes" && "$branchCountOk" == "true" && "$shaMatch" == "true" ]]; then
    dispatchStatus="failed"
    invokeWorkflow="${INVOKE_WORKFLOW_FILE:-invoke.yaml}"
    invokeRef="${INVOKE_WORKFLOW_REF:-main}"
    dispatchEnabled="${DISPATCH_PIPELINE_WORKFLOW:-true}"

    if [[ "$dispatchEnabled" != "true" ]]; then
      dispatchStatus="disabled"
      log_info "Follow-on workflow dispatch is disabled for ${ghOrg}/${ghRepo}."
    elif [[ -z "${GITHUB_REPOSITORY:-}" ]]; then
      log_warning "GITHUB_REPOSITORY is not set; cannot dispatch ${invokeWorkflow} for ${ghOrg}/${ghRepo}."
    elif ! command -v gh >/dev/null 2>&1; then
      log_warning "GitHub CLI is unavailable; cannot dispatch ${invokeWorkflow} for ${ghOrg}/${ghRepo}."
    else
      log_info "Validation passed. Dispatching ${invokeWorkflow} for ${ghOrg}/${ghRepo}..."
      if gh workflow run "$invokeWorkflow" \
          --repo "$GITHUB_REPOSITORY" \
          --ref "$invokeRef" \
          -f project_key="$bbsProjectKey" \
          -f bbs_repo="$bbsRepoSlug" \
          -f github_org="$ghOrg" \
          -f github_repo="$ghRepo"; then
        dispatchStatus="queued"
        log_success "Dispatched ${invokeWorkflow} for ${ghOrg}/${ghRepo}. The follow-on workflow will run independently."
      else
        dispatchStatus="failed"
        log_warning "Could not dispatch ${invokeWorkflow} for ${ghOrg}/${ghRepo}. Repository validation remains successful; review permissions/workflow file and retry dispatch."
      fi
    fi
  else
    log_info "Not dispatching follow-on workflow for ${ghOrg}/${ghRepo}; validation did not pass."
  fi

  echo "✅ Validation completed for: ${ghOrg}/${ghRepo} (pipeline dispatch: ${dispatchStatus})" | tee -a "$LOG_FILE"

  echo "${ghOrg},${ghRepo},${bbsProjectKey},${bbsRepoSlug},${bbsBranchCount},${ghBranchCount},${branchCountOk},${defaultBranchBbs},${defaultBranchGh},${shaBbs},${shaGh},${shaMatch},${notes},${dispatchStatus}" >> "$summary_csv"
done < <(tail -n +2 "$CSV_PATH")

echo "[$(date)] All validations from CSV completed" | tee -a "$LOG_FILE"

# Markdown table
md="$SUMMARY_MD_PATH"
{
  echo "| GitHub Repo | BBS Repo | Branch Count (BBS/GH) | Branch Count Match | Latest SHA Match | Pipeline Dispatch | Notes |"
  echo "|---|---|---:|---|---|---|---|"
  # Read rows directly from the CSV file (no pipe → no subshell surprises)
  while IFS=',' read -r ghOrg ghRepo bbsKey bbsRepo bcB ghC bcOk defaultBbs defaultGh shaBbs shaGh shaOk notes dispatchStatus; do
    # Skip empty lines
    [[ -z "$ghOrg" && -z "$ghRepo" ]] && continue
    printf "| %s/%s | %s/%s | %s/%s | %s | %s | %s |\n" \
      "$ghOrg" "$ghRepo" \
      "$bbsKey" "$bbsRepo" \
      "$bcB" "$ghC" \
      "$( [[ "$bcOk" == "true" ]] && echo "✅" || echo "❌" )" \
      "$( [[ "$shaOk" == "true" ]] && echo "✅" || echo "❌" )" \
      "${dispatchStatus:-N/A}" \
      "${notes}"
  done < <(tail -n +2 "$summary_csv")
} > "$md"
echo "=======================Summary==========================="
cat "${md}"
echo "======================Completed==========================="

total_validated=$(awk -F',' 'NR>1{c++} END{print c+0}' "$summary_csv")
passed=$(awk -F',' 'NR>1 && $7=="true" && $12=="true"{c++} END{print c+0}' "$summary_csv")
failed=$(( total_validated - passed ))

if (( total_validated == 0 )); then
  echo "::notice::No repositories were validated."
elif (( failed == 0 )); then
  echo "::notice::All ${total_validated} repositories validated successfully (branch count and latest SHA match)"
elif (( passed == 0 )); then
  echo "::error::All ${total_validated} repositories have validation discrepancies"
  awk -F',' 'NR>1 && !($7=="true" && $12=="true"){printf "::error::Validation discrepancy: %s/%s (%s)\n",$1,$2,$13}' "$summary_csv"
else
  echo "::warning::Validation completed with discrepancies: ${passed} matched, ${failed} with issues (of ${total_validated})"
  awk -F',' 'NR>1 && !($7=="true" && $12=="true"){printf "::warning::Validation discrepancy: %s/%s (%s)\n",$1,$2,$13}' "$summary_csv"
fi

if [[ "$FAIL_ON_VALIDATION_FAILURES" == "true" && "$failed" -gt 0 ]]; then
  echo "::error::FAIL_ON_VALIDATION_FAILURES=true and ${failed} repository(ies) failed validation."
  exit 1
fi
exit 0
