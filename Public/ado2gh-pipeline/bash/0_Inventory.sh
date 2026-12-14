#!/usr/bin/env bash
set -euo pipefail

# Copyright (c) 2026 Microsoft
# Contributors: Pinaki Ghatak
# MIT License
#
# Permission is hereby granted, free of charge, to any person obtaining a copy
# of this software and associated documentation files (the "Software"), to deal
# in the Software without restriction, including without limitation the rights
# to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
# copies of the Software, and to permit persons to whom the Software is
# furnished to do so, subject to the following conditions:
#
# The above copyright notice and this permission notice shall be included in all
# copies or substantial portions of the Software.
#
# THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
# IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
# FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
# AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
# LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
# OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
# SOFTWARE.

# ADO2GH inventory generation for Bash.
#
# Generates Azure DevOps inventory CSV files used by the migration workflow,
# then enriches repos.csv and pipelines.csv with GitHub-specific columns.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/MigrationHelpers.sh"

AdoOrg=""
GhOrg=""
AdoPat=""
GithubPat=""
ServiceConnectionID=""

usage() {
    cat <<'EOF'
Usage: ./0_Inventory.sh [options]

Options:
  --ado-org VALUE                 Override ADO_ORG
  --gh-org VALUE                  Override GH_ORG
  --ado-pat VALUE                 Override ADO_PAT and AZURE_DEVOPS_EXT_PAT
  --github-pat VALUE              Override GH_PAT
  --service-connection-id VALUE   Override SERVICE_CONNECTION_ID
  -h, --help                      Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --ado-org)
            AdoOrg="${2:-}"
            shift 2
            ;;
        --gh-org)
            GhOrg="${2:-}"
            shift 2
            ;;
        --ado-pat)
            AdoPat="${2:-}"
            shift 2
            ;;
        --github-pat)
            GithubPat="${2:-}"
            shift 2
            ;;
        --service-connection-id)
            ServiceConnectionID="${2:-}"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            write_log_message "Unknown option: $1" "Error"
            usage
            exit 1
            ;;
    esac
done

if ! command -v gh >/dev/null 2>&1; then
    write_log_message "GitHub CLI (gh) is not installed or not in PATH" "Error"
    exit 1
fi

if [[ -n "$AdoOrg" ]]; then
    export ADO_ORG="$AdoOrg"
    write_log_message "ADO_ORG environment variable set" "Info"
fi

if [[ -n "$GhOrg" ]]; then
    export GH_ORG="$GhOrg"
    write_log_message "GH_ORG environment variable set" "Info"
fi

if [[ -n "$AdoPat" ]]; then
    export ADO_PAT="$AdoPat"
    write_log_message "ADO_PAT environment variable set" "Info"

    export AZURE_DEVOPS_EXT_PAT="$AdoPat"
    write_log_message "AZURE_DEVOPS_EXT_PAT environment variable set" "Info"
fi

if [[ -n "$GithubPat" ]]; then
    export GH_PAT="$GithubPat"
    write_log_message "GH_PAT environment variable set" "Info"
fi

if [[ -n "$ServiceConnectionID" ]]; then
    export SERVICE_CONNECTION_ID="$ServiceConnectionID"
    write_log_message "SERVICE_CONNECTION_ID environment variable set" "Info"
fi

write_log_message "[1/4] Checking existence of PAT tokens..." "Info"
if ! test_required_pats; then
    write_log_message "Required PAT tokens are missing" "Error"
    exit 1
fi

resolved_ado_org="${ADO_ORG:-}"
if [[ -z "$resolved_ado_org" ]]; then
    write_log_message "ADO_ORG environment variable not set" "Error"
    exit 1
fi

write_log_message "[2/4] Generating inventory report for organization: $resolved_ado_org" "Info"
write_log_message "This may take several minutes depending on organization size..." "Info"

if ! gh ado2gh inventory-report --ado-org "$resolved_ado_org"; then
    exit_code=$?
    write_log_message "Inventory report generation failed" "Error"
    exit "$exit_code"
fi

write_log_message "Inventory report generated successfully!" "Success"
write_log_message "[3/4] Adding required columns to inventory CSV files..." "Info"

repo_csv_path="$PWD/repos.csv"
pipelines_csv_path="$PWD/pipelines.csv"

if ! set_github_columns_to_repos_csv "$repo_csv_path" "$repo_csv_path"; then
    write_log_message "Failed to add required columns to repos.csv" "Error"
    exit 1
fi

if ! set_github_columns_to_pipelines_csv "$pipelines_csv_path" "$pipelines_csv_path"; then
    write_log_message "Failed to add required columns to pipelines.csv" "Error"
    exit 1
fi

write_log_message "[4/4] Inventory Report Complete" "Success"
write_log_message "Output Files:" "Info"
write_log_message "- orgs.csv (ADO organizations)" "Info"
write_log_message "- team-projects.csv (Team projects)" "Info"
write_log_message "- repos.csv" "Info"
write_log_message "- pipelines.csv" "Info"
write_log_message "These files are now uploaded to artifacts in Azure Pipelines" "Success"