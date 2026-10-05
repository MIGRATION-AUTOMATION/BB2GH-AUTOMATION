#!/usr/bin/env bash

set -euo pipefail

STATUS_CSV="repos_with_status.csv"
LOG_FILE="failed_repo_api_validation_$(date +%Y%m%d_%H%M%S).log"

GH_PAT="${GH_PAT:-}"
GITHUB_TYPE="${GITHUB_TYPE:-}"
GITHUB_API_URL="${GITHUB_API_URL:-}"

log_info(){ echo "[INFO] $1" | tee -a "${LOG_FILE}"; }
log_success(){ echo "[SUCCESS] $1" | tee -a "${LOG_FILE}"; }
log_warning(){ echo "[WARNING] $1" | tee -a "${LOG_FILE}"; }
log_error(){ echo "[ERROR] $1" | tee -a "${LOG_FILE}"; }

validate_github_target(){
    if [[ "${GITHUB_TYPE}" == "GitHub" ]]; then
        GITHUB_API_URL="https://api.github.com"
    elif [[ "${GITHUB_TYPE}" == "GitHubDR" ]]; then
        [[ -z "${GITHUB_API_URL}" ]] && { log_error "GITHUB_API_URL missing"; exit 1; }
    else
        log_error "Unsupported GITHUB_TYPE: ${GITHUB_TYPE}"
        exit 1
    fi
}

validate_pat(){
    [[ -z "${GH_PAT}" ]] && { log_error "GH_PAT missing"; exit 1; }
    log_success "GH_PAT validation completed"
}

parse_csv_line(){
    local line="$1"
    IFS=',' read -ra fields <<< "$line"
    printf "%s\n" "${fields[@]}"
}

strip_quotes(){
    local value="$1"
    echo "${value#\"}" | sed 's/\"$//'
}

add_validation_comments_header(){
    if ! head -1 "${STATUS_CSV}" | grep -q "Validation_Comments"; then
        sed -i '1s/$/,Validation_Comments/' "${STATUS_CSV}"
        log_info "Validation_Comments column added"
    else
        log_info "Validation_Comments column already exists"
    fi
}

validate_repository(){
    local org="$1"
    local repo="$2"

    code=$(curl -s -o /tmp/github_repo_validation.json -w "%{http_code}"     -H "Authorization: Bearer ${GH_PAT}"     -H "Accept: application/vnd.github+json"     "${GITHUB_API_URL}/repos/${org}/${repo}")

    [[ "$code" == "200" ]] && return 0
    return 1
}

validate_gei_migration_status(){

    local migration_id="$1"

    if [[ "${migration_id}" == "Not Found" || -z "${migration_id}" ]]; then
        echo "NOT_FOUND"
        return
    fi

    response=$(curl -s \
      -H "Authorization: Bearer ${GH_PAT}" \
      -H "Content-Type: application/json" \
      -d "{\"query\":\"query { node(id:\\\"${migration_id}\\\") { ... on Migration { state failureReason } } }\"}" \
      "${GITHUB_API_URL}/graphql")

    echo "${response}" | jq -r '.data.node.state // "UNKNOWN"'
}

update_repo_status(){
    local org="$1"
    local repo="$2"
    local final_status="$3"
    local comment="$4"

    awk -F',' -v OFS=',' -v org="$org" -v repo="$repo" -v final_status="$final_status" -v comment="$comment" '
    NR==1 {print $0; next}
    $4==org && $5==repo {$7=final_status; $9=comment}
    {print}
    ' "${STATUS_CSV}" > "${STATUS_CSV}.tmp"

    mv "${STATUS_CSV}.tmp" "${STATUS_CSV}"
}

validate_failed_repositories()
{
    local failed_count=0
    local updated_count=0
    local comments_header_added=false

    log_info "Checking repos_with_status.csv for failed repositories requiring API validation"
    while IFS= read -r line
    do
        mapfile -t f < <(parse_csv_line "$line")

        github_org=$(strip_quotes "${f[3]:-}")
        github_repo=$(strip_quotes "${f[4]:-}")
        status=$(strip_quotes "${f[6]:-}")
        migration_id=$(strip_quotes "${f[7]:-}")

        [[ -z "${github_org}" || -z "${github_repo}" ]] && continue
        [[ "${status}" != "Failed" ]] && continue
        failed_count=$((failed_count+1))
        if [[ "${comments_header_added}" == false ]]; then
            add_validation_comments_header
            comments_header_added=true
        fi


        if [[ ${failed_count} -eq 1 ]]; then
            log_warning "Failed repositories found. Starting target GitHub API validation."
        fi

        log_info "Validating failed repository: ${github_org}/${github_repo}"
        log_info "Current migration status: Failed"

        if validate_repository "${github_org}" "${github_repo}"; then
            log_info "Migration ID: ${migration_id}"
            gei_status=$(validate_gei_migration_status "${migration_id}")
            log_info "GEI Migration Status: ${gei_status}"
            case "${gei_status}" in

                SUCCEEDED)
                    final_status="Success"
                    comment="Repository exists. GEI Migration completed successfully."
                    ;;

                FAILED)
                    final_status="Failed"
                    comment="Repository exists, but GEI Migration failed."
                    ;;

                IN_PROGRESS)
                    final_status="In Progress"
                    comment="Repository exists, but GEI Migration is still in progress."
                    ;;

                NOT_FOUND)
                    final_status="Failed"
                    comment="Repository exists, but GEI Migration ID was not found."
                    ;;

                *)
                    final_status="Failed"
                    comment="Repository exists. GEI Migration status unknown: ${gei_status}"
                    ;;
            esac

            update_repo_status \
                "${github_org}" \
                "${github_repo}" \
                "${final_status}" \
                "${comment}"

            updated_count=$((updated_count+1))
            log_success "Migration validation completed: ${github_org}/${github_repo} - GEI status ${gei_status}"
        else
            update_repo_status \
                "${github_org}" \
                "${github_repo}" \
                "Failed" \
                "Target repository does not exist."
            log_warning "Repository validation failed. Repository not found ${github_org}/${github_repo}"
        fi
    done < <(tail -n +2 "${STATUS_CSV}")

    if [[ ${failed_count} -eq 0 ]]; then
        log_success "No failed repositories found. Skipping API validation."
    else
        log_info "Total failed repositories found: ${failed_count}"
        log_info "Total repositories updated after API validation: ${updated_count}"
    fi

}

main(){
    echo "==========================================" | tee -a "${LOG_FILE}"
    echo "Failed Repository API Validation" | tee -a "${LOG_FILE}"
    echo "==========================================" | tee -a "${LOG_FILE}"

    [[ ! -f "${STATUS_CSV}" ]] && { log_error "${STATUS_CSV} not found"; exit 1; }

    validate_github_target
    validate_pat
    validate_failed_repositories

    log_success "Failed repository API validation completed successfully"
    log_info "Audit log generated: ${LOG_FILE}"
}

main
