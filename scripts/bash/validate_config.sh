#!/usr/bin/env bash
# ------------------------------------------------------------------------------
# Validate migration configuration BEFORE any stage runs.
#
# Checks that every variable/secret the enabled stages need is present and well-formed,
# that the Bitbucket and GitHub credentials are accepted, and that repos.csv is usable.
# Every problem is reported (not just the first), then the script exits 1 if any was found.
#
# Used by the 'Validate configuration' job of bbs2gh-migration.yml; can also be run by hand
# before the other scripts:   ./scripts/bash/validate_config.sh --csv repos.csv
#
# Stage switches (env, default shown): RUN_PRE_VALIDATION=true RUN_MIGRATION=true
#   RUN_POST_VALIDATION=true MIGRATE_LFS_REPOS=false MIGRATE_LARGE_FILE_REPOS=false
# Inputs checked when set: LARGE_FILE_THRESHOLD_MB, LARGE_FILE_CONVERT_ABOVE_MB
# GitHub Actions only: ENVIRONMENT_NAME, APPROVAL_ENVIRONMENT (+ GITHUB_TOKEN with actions:read)
#   to verify the approval environment exists and has required reviewers.
# Writes bbs_base_url / target_api_url / gh_host to $GITHUB_OUTPUT when it is set.
# ------------------------------------------------------------------------------
set -uo pipefail

CSV_PATH="repos.csv"
while [[ $# -gt 0 ]]; do
  case "$1" in
    --csv) CSV_PATH="$2"; shift 2 ;;
    *) echo "Usage: $0 [--csv repos.csv]" >&2; exit 2 ;;
  esac
done

is_true() { case "${1:-}" in [Yy]|[Yy][Ee][Ss]|[Tt][Rr][Uu][Ee]|1) return 0 ;; *) return 1 ;; esac; }

RUN_PRE="${RUN_PRE_VALIDATION:-true}"
RUN_MIG="${RUN_MIGRATION:-true}"
RUN_POST="${RUN_POST_VALIDATION:-true}"
MIG_LFS="${MIGRATE_LFS_REPOS:-false}"
MIG_LARGE="${MIGRATE_LARGE_FILE_REPOS:-false}"

if [[ "${GITHUB_ACTIONS:-}" == "true" ]]; then
  WHERE="on the '${ENVIRONMENT_NAME:-bbs-migration}' environment or at repository level (Settings → Secrets and variables → Actions)"
else
  WHERE="as an environment variable"
fi

ERRORS=0
WARNINGS=0
REPORT=()
error() {
  ERRORS=$((ERRORS + 1)); REPORT+=("❌ $1")
  if [[ "${GITHUB_ACTIONS:-}" == "true" ]]; then echo "::error title=Configuration::$1"; else echo -e "\033[31m[ERROR]\033[0m $1"; fi
}
warn() {
  WARNINGS=$((WARNINGS + 1)); REPORT+=("⚠️ $1")
  if [[ "${GITHUB_ACTIONS:-}" == "true" ]]; then echo "::warning title=Configuration::$1"; else echo -e "\033[33m[WARNING]\033[0m $1"; fi
}
ok() { REPORT+=("✅ $1"); echo -e "\033[32m[OK]\033[0m $1"; }

# need <kind> <NAME> <why>: kind is 'variable' or 'secret'
need() {
  local kind="$1" name="$2" why="$3"
  if [[ -z "${!name:-}" ]]; then
    error "${kind^} ${name} is missing or empty (${why}). Set it ${WHERE}."
    return 1
  fi
  return 0
}

uses_github=false
{ is_true "$RUN_MIG" || is_true "$RUN_POST" || is_true "$MIG_LFS" || is_true "$MIG_LARGE"; } && uses_github=true

stages=()
is_true "$RUN_PRE" && stages+=("pre-checks")
stages+=("repository scan")
is_true "$RUN_MIG" && stages+=("migration")
is_true "$RUN_POST" && stages+=("validation")
is_true "$MIG_LFS" && stages+=("Git LFS objects")
is_true "$MIG_LARGE" && stages+=("large-file repos")
echo "[INFO] Checking configuration for: ${stages[*]}"

############################################
# Inputs
############################################
if [[ -n "${LARGE_FILE_THRESHOLD_MB:-}" ]] && ! [[ "$LARGE_FILE_THRESHOLD_MB" =~ ^[1-9][0-9]*$ ]]; then
  error "Input large_file_threshold_mb must be a positive whole number of MB (got '${LARGE_FILE_THRESHOLD_MB}')."
fi
if [[ -n "${LARGE_FILE_CONVERT_ABOVE_MB:-}" ]]; then
  if ! [[ "$LARGE_FILE_CONVERT_ABOVE_MB" =~ ^[1-9][0-9]*$ ]] || (( LARGE_FILE_CONVERT_ABOVE_MB > 100 )); then
    error "Input large_file_convert_above_mb must be a whole number from 1 to 100 (got '${LARGE_FILE_CONVERT_ABOVE_MB}')."
  fi
fi

############################################
# Bitbucket
############################################
BBS_BASE_URL="${BBS_BASE_URL:-}"
BBS_BASE_URL="${BBS_BASE_URL%/}"
bbs_url_ok=false
if need variable BBS_BASE_URL "Bitbucket Server URL, used by every stage"; then
  if [[ "$BBS_BASE_URL" =~ ^https?://[^/[:space:]]+(/[^[:space:]]*)?$ ]]; then
    bbs_url_ok=true
  else
    error "Variable BBS_BASE_URL must be a URL such as https://bitbucket.example.com:7990 (got '${BBS_BASE_URL}')."
  fi
fi

if [[ -n "${BBS_AUTH_TYPE:-}" && "${BBS_AUTH_TYPE}" != "Basic" ]]; then
  error "Variable BBS_AUTH_TYPE must be exactly 'Basic' or unset (got '${BBS_AUTH_TYPE}'). The scripts ignore any other value."
fi

# Bitbucket API credentials: pre-checks, repository scan (always runs), validation, Git LFS / large-file.
bbs_api_auth=""
if [[ -n "${BBS_PAT:-}" ]]; then
  bbs_api_auth="Authorization: Bearer ${BBS_PAT}"
elif [[ "${BBS_AUTH_TYPE:-}" == "Basic" ]]; then
  if need variable BBS_USERNAME "BBS_AUTH_TYPE=Basic uses it for the Bitbucket API" \
     && need secret BBS_PASSWORD "BBS_AUTH_TYPE=Basic uses it for the Bitbucket API"; then
    bbs_api_auth="Authorization: Basic $(printf '%s:%s' "$BBS_USERNAME" "$BBS_PASSWORD" | base64 | tr -d '\n')"
  fi
else
  error "No Bitbucket API credentials: set the BBS_PAT secret, or the BBS_AUTH_TYPE variable to 'Basic' (with BBS_USERNAME / BBS_PASSWORD), ${WHERE}. Without them pre-checks, the repository scan and validation call Bitbucket anonymously."
fi

if is_true "$RUN_MIG"; then
  need variable BBS_USERNAME "gh bbs2gh needs it to start the Bitbucket export"
  need secret BBS_PASSWORD "gh bbs2gh needs it to start the Bitbucket export"
  need variable SSH_USER "the export archive is downloaded from the Bitbucket host over SSH"

  if [[ -n "${SSH_PRIVATE_KEY:-}" ]]; then
    if [[ "$SSH_PRIVATE_KEY" != *"-----BEGIN"*"PRIVATE KEY-----"* ]]; then
      error "Secret SSH_PRIVATE_KEY must hold the key's contents, starting with '-----BEGIN ... PRIVATE KEY-----' (it does not). For a key file on a self-hosted runner use the SSH_PRIVATE_KEY_PATH variable instead."
    elif [[ "$SSH_PRIVATE_KEY" == *"ENCRYPTED"* ]] \
      || { [[ "$SSH_PRIVATE_KEY" == *"BEGIN OPENSSH PRIVATE KEY"* ]] \
           && printf '%s\n' "$SSH_PRIVATE_KEY" | sed '1d;$d' | tr -d '\r\n ' | base64 -d 2>/dev/null | head -c 200 | grep -aq bcrypt; }; then
      error "Secret SSH_PRIVATE_KEY is passphrase-protected. gh bbs2gh needs an unencrypted key (remove the passphrase: ssh-keygen -p -N '' -f <key>)."
    fi
  elif [[ -n "${SSH_PRIVATE_KEY_PATH:-}" ]]; then
    if [[ ! -r "$SSH_PRIVATE_KEY_PATH" ]]; then
      error "SSH_PRIVATE_KEY_PATH is '${SSH_PRIVATE_KEY_PATH}', but no readable file exists there on this runner (${RUNNER_NAME:-$(hostname)}). It must exist on the runner that runs Migration."
    fi
  else
    error "No SSH key: set the SSH_PRIVATE_KEY secret (key contents) or, on a self-hosted runner, the SSH_PRIVATE_KEY_PATH variable, ${WHERE}."
  fi

  if [[ -n "${BBS_SSH_PORT:-}" ]] && { ! [[ "$BBS_SSH_PORT" =~ ^[0-9]+$ ]] || (( BBS_SSH_PORT < 1 || BBS_SSH_PORT > 65535 )); }; then
    error "Variable BBS_SSH_PORT must be a port number from 1 to 65535 (got '${BBS_SSH_PORT}')."
  fi

  # Storage backend: Azure, AWS (all four values) or none (GitHub-owned storage)
  aws_set=()
  for v in AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_BUCKET_NAME AWS_REGION; do [[ -n "${!v:-}" ]] && aws_set+=("$v"); done
  if [[ -n "${AZURE_STORAGE_CONNECTION_STRING:-}" && ${#aws_set[@]} -gt 0 ]]; then
    error "Both Azure (AZURE_STORAGE_CONNECTION_STRING) and AWS (${aws_set[*]}) storage secrets are set. Configure only one storage backend."
  elif (( ${#aws_set[@]} > 0 && ${#aws_set[@]} < 4 )); then
    for v in AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_BUCKET_NAME AWS_REGION; do
      [[ -z "${!v:-}" ]] && error "Secret ${v} is missing: AWS S3 storage needs AWS_ACCESS_KEY_ID, AWS_SECRET_ACCESS_KEY, AWS_BUCKET_NAME and AWS_REGION (found only ${aws_set[*]})."
    done
  elif (( ${#aws_set[@]} == 4 )); then
    ok "Storage backend: AWS S3 (bucket ${AWS_BUCKET_NAME}, region ${AWS_REGION})"
  elif [[ -n "${AZURE_STORAGE_CONNECTION_STRING:-}" ]]; then
    ok "Storage backend: Azure Blob Storage"
  else
    ok "Storage backend: GitHub-owned storage (no AWS/Azure secrets set)"
  fi
fi

curl_tls=()
is_true "${BBS_DISABLE_SSL_VERIFY:-}" && curl_tls=(--insecure)

# probe <url> <auth header> -> prints HTTP status (000 = no connection)
probe() {
  curl -sS "${curl_tls[@]}" --max-time 30 -o /dev/null -w '%{http_code}' -H "$2" "$1" 2>/dev/null || true
}
explain_status() {
  case "$1" in
    000) echo "no connection (DNS, firewall, proxy or TLS problem; for a self-signed certificate set BBS_DISABLE_SSL_VERIFY=true)" ;;
    401) echo "HTTP 401: credentials rejected" ;;
    403) echo "HTTP 403: authenticated, but not allowed" ;;
    404) echo "HTTP 404: wrong URL" ;;
    *)   echo "HTTP $1" ;;
  esac
}

if [[ "$bbs_url_ok" == true ]]; then
  if [[ -n "$bbs_api_auth" ]]; then
    st="$(probe "${BBS_BASE_URL}/rest/api/1.0/projects?limit=1" "$bbs_api_auth")"
    if [[ "$st" == "200" ]]; then
      ok "Bitbucket API reachable at ${BBS_BASE_URL} and API credentials accepted"
    else
      creds_name="BBS_USERNAME / BBS_PASSWORD"; [[ -n "${BBS_PAT:-}" ]] && creds_name="the BBS_PAT secret"
      error "Bitbucket API check failed for ${BBS_BASE_URL}: $(explain_status "$st"). Check BBS_BASE_URL and ${creds_name}."
    fi
  fi
  if is_true "$RUN_MIG" && [[ -n "${BBS_USERNAME:-}" && -n "${BBS_PASSWORD:-}" && ( -n "${BBS_PAT:-}" || "${BBS_AUTH_TYPE:-}" != "Basic" ) ]]; then
    st="$(probe "${BBS_BASE_URL}/rest/api/1.0/projects?limit=1" "Authorization: Basic $(printf '%s:%s' "$BBS_USERNAME" "$BBS_PASSWORD" | base64 | tr -d '\n')")"
    if [[ "$st" == "200" ]]; then
      ok "BBS_USERNAME / BBS_PASSWORD accepted by Bitbucket (used by gh bbs2gh)"
    else
      error "BBS_USERNAME / BBS_PASSWORD check failed: $(explain_status "$st"). gh bbs2gh uses them to start the export."
    fi
  fi
fi

############################################
# GitHub
############################################
TARGET_API_URL="${TARGET_API_URL:-https://api.github.com}"
TARGET_API_URL="${TARGET_API_URL%/}"
GH_HOST=""
if [[ ! "$TARGET_API_URL" =~ ^https://[^/[:space:]]+(/[^[:space:]]*)?$ ]]; then
  error "Variable TARGET_API_URL must be an https:// API URL such as https://api.tenant.ghe.com (got '${TARGET_API_URL}')."
else
  host="${TARGET_API_URL#https://}"; host="${host%%/*}"
  GH_HOST="${host#api.}"
fi

if [[ "$uses_github" == true ]] && need secret GH_PAT "used to create, push to and validate the GitHub repositories" && [[ -n "$GH_HOST" ]]; then
  hdrs="$(mktemp)"
  st="$(curl -sS --max-time 30 -o /dev/null -D "$hdrs" -w '%{http_code}' -H "Authorization: Bearer ${GH_PAT}" "${TARGET_API_URL}/user" 2>/dev/null || true)"
  if [[ "$st" == "200" ]]; then
    scopes="$(tr -d '\r' < "$hdrs" | awk -F': ' 'tolower($1)=="x-oauth-scopes" {print $2}')"
    if grep -qi '^x-oauth-scopes:' "$hdrs"; then
      missing=()
      for s in repo admin:org workflow; do [[ ",${scopes// /}," == *",${s},"* ]] || missing+=("$s"); done
      if (( ${#missing[@]} > 0 )); then
        error "GH_PAT is missing scope(s): ${missing[*]} (has: ${scopes:-none}). The migration needs repo, admin:org and workflow."
      else
        ok "GH_PAT accepted by ${TARGET_API_URL} with scopes repo, admin:org, workflow"
      fi
    else
      ok "GH_PAT accepted by ${TARGET_API_URL} (fine-grained token: scopes not checked)"
    fi
  else
    error "GH_PAT check against ${TARGET_API_URL}/user failed: $(explain_status "$st"). Check the GH_PAT secret and, for GitHub Data Residency, the TARGET_API_URL variable."
  fi
  rm -f "$hdrs"
fi

############################################
# Approval environment (GitHub Actions only)
############################################
if [[ "${GITHUB_ACTIONS:-}" == "true" ]] && { is_true "$RUN_MIG" || is_true "$MIG_LARGE"; }; then
  appr="${APPROVAL_ENVIRONMENT:-}"
  if [[ -z "$appr" ]]; then
    error "Input approval_environment is empty."
  elif [[ "$appr" == "${ENVIRONMENT_NAME:-}" ]]; then
    error "Inputs environment and approval_environment are both '${appr}'. Use two environments: one with the secrets and variables, one with only required reviewers."
  else
    body="$(mktemp)"
    enc="$(jq -rn --arg v "$appr" '$v|@uri')"
    st="$(curl -sS --max-time 30 -o "$body" -w '%{http_code}' -H "Authorization: Bearer ${GITHUB_TOKEN:-}" \
          -H "Accept: application/vnd.github+json" "${GITHUB_API_URL}/repos/${GITHUB_REPOSITORY}/environments/${enc}" 2>/dev/null || true)"
    if [[ "$st" == "404" ]]; then
      error "Approval environment '${appr}' does not exist. GitHub would create it without reviewers and migration would start without approval. Create it under Settings → Environments and add required reviewers, or fix the approval_environment input."
    elif [[ "$st" == "200" ]]; then
      if jq -e '[.protection_rules[]? | select(.type == "required_reviewers")] | length > 0' < "$body" >/dev/null; then
        ok "Approval environment '${appr}' has required reviewers"
      else
        warn "Approval environment '${appr}' has no required reviewers: migration will start without waiting for approval."
      fi
    else
      warn "Could not read approval environment '${appr}' ($(explain_status "$st")); its reviewers were not checked."
    fi
    rm -f "$body"
  fi
fi

############################################
# repos.csv
############################################
if [[ ! -s "$CSV_PATH" ]]; then
  error "${CSV_PATH} is missing or empty. List the repos to migrate in it (see README)."
else
  header="$(head -n 1 "$CSV_PATH" | tr -d '\r"' | sed '1s/^\xEF\xBB\xBF//; s/, */,/g')"
  required=(project-key project-name repo)
  { is_true "$RUN_MIG" || is_true "$RUN_POST"; } && required+=(github_org github_repo gh_repo_visibility)
  for col in "${required[@]}"; do
    [[ ",${header}," == *",${col},"* ]] || error "${CSV_PATH} has no '${col}' column (header: ${header})."
  done
  rows="$(tail -n +2 "$CSV_PATH" | tr -d '\r' | grep -c '[^,"[:space:]]' || true)"
  if (( rows == 0 )); then
    error "${CSV_PATH} has a header but no repositories."
  else
    vis_idx="$(awk -F',' -v h="$header" 'BEGIN{n=split(h,a,","); for(i=1;i<=n;i++) if(a[i]=="gh_repo_visibility") print i}')"
    if [[ -n "$vis_idx" ]] && is_true "$RUN_MIG"; then
      bad="$(tail -n +2 "$CSV_PATH" | tr -d '\r"' | awk -F',' -v c="$vis_idx" 'NF>1 && $c !~ /^[[:space:]]*(private|internal|public)[[:space:]]*$/ {printf "line %d (%s) ", NR+1, $c}')"
      [[ -n "$bad" ]] && error "${CSV_PATH}: gh_repo_visibility must be private, internal or public: ${bad}"
    fi
    ok "${CSV_PATH}: ${rows} repo(s)"
  fi
fi

############################################
# Result
############################################
if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  {
    echo "bbs_base_url=${BBS_BASE_URL}"
    echo "target_api_url=${TARGET_API_URL}"
    echo "gh_host=${GH_HOST}"
  } >> "$GITHUB_OUTPUT"
fi
if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
  {
    echo "**⚙️ Configuration check** — stages: ${stages[*]}"
    echo
    printf -- '- %s\n' "${REPORT[@]}"
    echo
  } >> "$GITHUB_STEP_SUMMARY"
fi

echo
if (( ERRORS > 0 )); then
  echo -e "\033[31m[FAILED] ${ERRORS} configuration error(s), ${WARNINGS} warning(s). Fix the errors above; nothing was migrated.\033[0m"
  exit 1
fi
echo -e "\033[32m[PASSED] Configuration is valid (${WARNINGS} warning(s)).\033[0m"
exit 0
