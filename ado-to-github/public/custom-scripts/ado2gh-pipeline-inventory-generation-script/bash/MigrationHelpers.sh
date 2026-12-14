#!/usr/bin/env bash

# Copyright (c) 2026 Microsoft
# Contributors: Pinaki Ghatak
#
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

# ADO2GH Migration Helper Functions
#
# This script contains shared helper functions used across migration scripts
# to eliminate code duplication and provide consistent behavior.
#
# Usage: source "$(dirname "${BASH_SOURCE[0]}")/MigrationHelpers.sh"

MIGRATION_HELPERS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

parse_csv_line() {
    local line="$1"
    local -a fields=()
    local field=""
    local in_quotes=false
    local i
    local char
    local next

    for ((i = 0; i < ${#line}; i++)); do
        char="${line:$i:1}"
        next="${line:$((i + 1)):1}"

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

strip_quotes() {
    local value="$1"
    [[ $value == \"* ]] && value="${value#\"}"
    [[ $value == *\" ]] && value="${value%\"}"
    printf '%s' "$value"
}

trim_whitespace() {
    local value="$1"
    value="${value#"${value%%[![:space:]]*}"}"
    value="${value%"${value##*[![:space:]]}"}"
    printf '%s' "$value"
}

normalize_csv_value() {
    trim_whitespace "$(strip_quotes "$1")"
}

csv_quote() {
    local value="$1"
    value="${value//\"/\"\"}"
    printf '"%s"' "$value"
}

resolve_csv_path() {
    local requested_path="$1"
    local file_label="$2"
    local fallback_path

    if [[ -f "$requested_path" ]]; then
        printf '%s\n' "$requested_path"
        return 0
    fi

    fallback_path="$PWD/$(basename "$requested_path")"
    if [[ -f "$fallback_path" ]]; then
        write_log_message "$file_label not found at default; using $fallback_path" "Warning"
        printf '%s\n' "$fallback_path"
        return 0
    fi

    write_log_message "$file_label file not found at: $requested_path or $fallback_path" "Error"
    return 1
}

csv_write_row() {
    local first=true
    local field

    for field in "$@"; do
        if [[ "$first" == true ]]; then
            first=false
        else
            printf ','
        fi
        csv_quote "$field"
    done

    printf '\n'
}

build_column_index() {
    local header_line="$1"
    local array_name="$2"
    local -a header_fields=()
    local index
    local column_name

    mapfile -t header_fields < <(parse_csv_line "$header_line")
    eval "declare -g -A ${array_name}=()"

    for index in "${!header_fields[@]}"; do
        column_name="$(normalize_csv_value "${header_fields[$index]}")"
        eval "${array_name}[\"$column_name\"]=$index"
    done
}

column_exists() {
    local array_name="$1"
    local column_name="$2"

    eval "[[ -n \"\${${array_name}[\"${column_name}\"]+x}\" ]]"
}

column_value() {
    local array_name="$1"
    local column_name="$2"
    local fields_name="$3"
    local index
    local raw_value

    index="$(eval "printf '%s' \"\${${array_name}[\"${column_name}\"]:-}\"")"
    if [[ -z "$index" ]]; then
        printf '%s' ""
        return 0
    fi

    raw_value="$(eval "printf '%s' \"\${${fields_name}[$index]:-}\"")"
    normalize_csv_value "$raw_value"
}

write_log_message() {
    local message="$1"
    local level="${2:-Info}"
    local is_azure_pipeline=false

    if [[ "${TF_BUILD:-}" == "True" ]]; then
        is_azure_pipeline=true
    fi

    case "$level" in
        Warning)
            if [[ "$is_azure_pipeline" == true ]]; then
                echo "##vso[task.logissue type=warning]$message"
                echo "WARNING: $message"
            else
                echo "WARNING: $message" >&2
            fi
            ;;
        Error)
            if [[ "$is_azure_pipeline" == true ]]; then
                echo "##vso[task.logissue type=error]$message"
                echo "ERROR: $message"
            else
                echo "ERROR: $message" >&2
            fi
            ;;
        Success)
            echo "SUCCESS: $message"
            ;;
        *)
            echo "$message"
            ;;
    esac
}

is_truthy() {
    case "${1:-}" in
        true|TRUE|True|1|yes|YES|Yes|y|Y)
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

test_required_pats() {
    local ado_required="${1:-true}"
    local github_required="${2:-true}"
    local all_valid=0

    if is_truthy "$ado_required" && [[ -z "${ADO_PAT:-}" ]]; then
        write_log_message "ADO_PAT environment variable not set" "Error"
        write_log_message "Please set your Azure DevOps PAT" "Warning"
        all_valid=1
    fi

    if is_truthy "$github_required" && [[ -z "${GH_PAT:-}" ]]; then
        write_log_message "GH_PAT environment variable not set" "Error"
        write_log_message "Please set your GitHub PAT" "Warning"
        all_valid=1
    fi

    if [[ $all_valid -eq 0 ]]; then
        write_log_message "PAT tokens set successfully" "Success"
    fi

    return $all_valid
}

set_github_columns_to_repos_csv() {
    local repo_csv_path="${1:-$MIGRATION_HELPERS_DIR/repos.csv}"
    local output_path="${2:-}"
    local resolved_repo_csv
    local github_org="${GH_ORG:-}"
    local temp_file
    local header_line
    local line
    local repo_count=0
    local -a row_fields=()
    local org
    local teamproject
    local repo

    resolved_repo_csv="$(resolve_csv_path "$repo_csv_path" "repos.csv")" || return 1

    if [[ -z "$github_org" || "$github_org" =~ ^[[:space:]]*$ ]]; then
        write_log_message "GH_ORG environment variable not set" "Error"
        return 1
    fi

    IFS= read -r header_line < "$resolved_repo_csv" || true
    if [[ -z "$header_line" ]]; then
        write_log_message "No repositories found in repos.csv" "Error"
        return 1
    fi

    build_column_index "$header_line" "REPO_CSV_INDEX"

    if ! column_exists "REPO_CSV_INDEX" org || ! column_exists "REPO_CSV_INDEX" teamproject || ! column_exists "REPO_CSV_INDEX" repo; then
        write_log_message "repos.csv must contain org, teamproject, and repo columns" "Error"
        return 1
    fi

    if [[ -z "$output_path" ]]; then
        output_path="$resolved_repo_csv"
    fi

    temp_file="$(mktemp)" || return 1

    {
        csv_write_row org teamproject repo github_org github_repo gh_repo_visibility

        while IFS= read -r line || [[ -n "$line" ]]; do
            if [[ "$line" == "$header_line" || -z "$line" ]]; then
                continue
            fi

            mapfile -t row_fields < <(parse_csv_line "$line")
            org="$(column_value "REPO_CSV_INDEX" org row_fields)"
            teamproject="$(column_value "REPO_CSV_INDEX" teamproject row_fields)"
            repo="$(column_value "REPO_CSV_INDEX" repo row_fields)"

            if [[ -z "$org" && -z "$teamproject" && -z "$repo" ]]; then
                continue
            fi

            csv_write_row "$org" "$teamproject" "$repo" "$github_org" "$repo" private
            ((repo_count++))
        done < "$resolved_repo_csv"
    } > "$temp_file"

    if [[ $repo_count -eq 0 ]]; then
        rm -f "$temp_file"
        write_log_message "No repositories found in repos.csv" "Error"
        return 1
    fi

    mv "$temp_file" "$output_path"
    write_log_message "Processing $repo_count repositories..." "Info"
    write_log_message "Output written to: $output_path" "Info"
    return 0
}

set_github_columns_to_pipelines_csv() {
    local pipelines_csv_path="${1:-$MIGRATION_HELPERS_DIR/pipelines.csv}"
    local output_path="${2:-}"
    local resolved_pipelines_csv
    local github_org="${GH_ORG:-}"
    local service_connection_id="${SERVICE_CONNECTION_ID:-}"
    local temp_file
    local header_line
    local line
    local pipeline_count=0
    local -a row_fields=()
    local org
    local teamproject
    local repo
    local pipeline
    local url

    resolved_pipelines_csv="$(resolve_csv_path "$pipelines_csv_path" "pipelines.csv")" || return 1

    if [[ -z "$github_org" || "$github_org" =~ ^[[:space:]]*$ ]]; then
        write_log_message "GH_ORG environment variable not set" "Error"
        return 1
    fi

    IFS= read -r header_line < "$resolved_pipelines_csv" || true
    if [[ -z "$header_line" ]]; then
        write_log_message "No pipelines found in pipelines.csv" "Warning"
        return 0
    fi

    build_column_index "$header_line" "PIPELINE_CSV_INDEX"

    if ! column_exists "PIPELINE_CSV_INDEX" org || ! column_exists "PIPELINE_CSV_INDEX" teamproject || ! column_exists "PIPELINE_CSV_INDEX" repo || ! column_exists "PIPELINE_CSV_INDEX" pipeline; then
        write_log_message "pipelines.csv must contain org, teamproject, repo, and pipeline columns" "Error"
        return 1
    fi

    if [[ -z "$output_path" ]]; then
        output_path="$resolved_pipelines_csv"
    fi

    temp_file="$(mktemp)" || return 1

    {
        csv_write_row org teamproject repo pipeline url serviceConnection github_org github_repo

        while IFS= read -r line || [[ -n "$line" ]]; do
            if [[ "$line" == "$header_line" || -z "$line" ]]; then
                continue
            fi

            mapfile -t row_fields < <(parse_csv_line "$line")
            org="$(column_value "PIPELINE_CSV_INDEX" org row_fields)"
            teamproject="$(column_value "PIPELINE_CSV_INDEX" teamproject row_fields)"
            repo="$(column_value "PIPELINE_CSV_INDEX" repo row_fields)"
            pipeline="$(column_value "PIPELINE_CSV_INDEX" pipeline row_fields)"
            url="$(column_value "PIPELINE_CSV_INDEX" url row_fields)"

            if [[ -z "$org" && -z "$teamproject" && -z "$repo" && -z "$pipeline" ]]; then
                continue
            fi

            csv_write_row "$org" "$teamproject" "$repo" "$pipeline" "$url" "$service_connection_id" "$github_org" "$repo"
            ((pipeline_count++))
        done < "$resolved_pipelines_csv"
    } > "$temp_file"

    if [[ $pipeline_count -eq 0 ]]; then
        rm -f "$temp_file"
        write_log_message "No pipelines found in pipelines.csv" "Warning"
        return 0
    fi

    mv "$temp_file" "$output_path"
    write_log_message "Found $pipeline_count pipelines in pipelines.csv" "Info"
    write_log_message "Processing $pipeline_count pipelines..." "Info"
    write_log_message "Output written to: $output_path" "Info"
    write_log_message "If you need different GitHub repository names, edit the 'github_repo' column in $output_path before proceeding with pipeline rewiring." "Info"
    return 0
}
