    QUEUE=("${QUEUE[@]:1}")

    IFS=$'\t' read -r projectKey projectName repoSlug github_org github_repo gh_repo_visibility <<< "${repo_info}"
    log_file="migration-${github_org}-${github_repo}-$(date +%Y%m%d-%H%M%S).txt"

    # Update CSV with "In Progress" + log file
    update_repo_status_in_csv "${github_org}" "${github_repo}" "In Progress" "${log_file}"

    # Start background job: no console output, only log + .result
    (
      if migrate_repository "${projectKey}" "${projectName}" "${repoSlug}" "${github_org}" "${github_repo}" "${gh_repo_visibility}" "${log_file}"; then
        echo "SUCCESS" > "${log_file}.result"
      else
        echo "FAILED" > "${log_file}.result"
      fi
    ) &

    pid=$!
    JOB_PIDS["$pid"]="${repo_info}"
    JOB_LOGS["$pid"]="${log_file}"
    JOB_REPOKEY["$pid"]="${github_org},${github_repo}"
    JOB_LASTLEN["$pid"]=0

    show_status_bar
  done

  # Stream new log content from each job (delta only)
  for pid in "${!JOB_PIDS[@]}"; do
    log="${JOB_LOGS[$pid]}"
    last="${JOB_LASTLEN[$pid]}"
    if [[ -f "${log}" ]]; then
      new_len=$(wc -c < "${log}")
      if (( new_len > last )); then
        delta_bytes=$(( new_len - last ))
        echo "" # newline to clear the status bar before streaming log output
        tail -c "${delta_bytes}" "${log}" | tr -d '\r' | while IFS= read -r l; do
          [[ -n "${l}" ]] && echo "${l}"
        done
        JOB_LASTLEN["$pid"]="${new_len}"
        show_status_bar
      fi
    fi
  done

  # Check completed jobs (ps -p to avoid reused PID false-positives)
  for pid in "${!JOB_PIDS[@]}"; do
    if ! ps -p "${pid}" > /dev/null 2>&1; then
      repo_info="${JOB_PIDS[$pid]}"
      log_file="${JOB_LOGS[$pid]}"
      IFS=',' read -r target_org target_repo <<< "${JOB_REPOKEY[$pid]}"

      result="FAILED"
      if [[ -f "${log_file}.result" ]]; then
        result="$(<"${log_file}.result")"
        rm -f "${log_file}.result"
      fi

      # Capture the GEI Export ID from this repository's dedicated log.
      # The parent process writes the manifest, so concurrent jobs cannot
      # overwrite each other's export IDs.
      export_id="$(grep -oE 'Export started\. Export ID: [0-9]+' "${log_file}" \
        | head -n 1 \
        | grep -oE '[0-9]+$' || true)"

      if [[ "${result}" == "SUCCESS" ]]; then
        MIGRATED+=("${repo_info}")
        update_repo_status_in_csv "${target_org}" "${target_repo}" "Success" "${log_file}"

        if [[ -n "${export_id}" ]]; then
          printf '%s\t%s\t%s\t%s\n' \
            "${export_id}" "${target_org}" "${target_repo}" "SUCCESS" \
            >> "${EXPORT_CLEANUP_MANIFEST}"
          echo "[INFO] Recorded Export ID ${export_id} for ${target_org}/${target_repo} in cleanup manifest."
        else
          echo "::warning::Migration succeeded for ${target_org}/${target_repo}, but no GEI Export ID was found in ${log_file}. Its archive was not added to the cleanup manifest."
        fi
      else
        FAILED+=("${repo_info}")
        update_repo_status_in_csv "${target_org}" "${target_repo}" "Failure" "${log_file}"

        if [[ -n "${export_id}" ]]; then
          echo "[WARNING] Migration failed for ${target_org}/${target_repo}; Export ID ${export_id} will be retained for troubleshooting."
        fi
      fi

      unset JOB_PIDS["$pid"] JOB_LOGS["$pid"] JOB_REPOKEY["$pid"] JOB_LASTLEN["$pid"]
      show_status_bar
    fi
  done

  sleep 2
done

echo
echo "[INFO] All migrations completed."
total_repos=$(( $(wc -l < "${CSV_PATH}") - 1 ))
echo "[SUMMARY] Total: ${total_repos} / Migrated: ${#MIGRATED[@]} / Failed: ${#FAILED[@]} / Skipped (large files): ${#SKIPPED_LARGE[@]} / Not found in Bitbucket: ${#NOT_FOUND[@]}"

if (( ${#NOT_FOUND[@]} > 0 )); then
  for item in "${NOT_FOUND[@]}"; do
    IFS=$'\t' read -r pk _pn rs _go _gr _vis <<< "${item}"
    echo "::error::repos.csv entry '${pk}/${rs}' matches no repository in Bitbucket - nothing was migrated for it."
  done
fi
echo "[INFO] Wrote migration results with Migration_Status column: ${OUTPUT_CSV_PATH}"
echo "[INFO] Wrote successful export IDs for cleanup to: ${EXPORT_CLEANUP_MANIFEST}"

if (( ${#SKIPPED_LARGE[@]} > 0 )); then
  echo "::warning::${#SKIPPED_LARGE[@]} repository(ies) were skipped because they contain large files. Convert them to Git LFS and re-run with MIGRATE_LARGE_FILE_REPOS=true."
  for item in "${SKIPPED_LARGE[@]}"; do
    IFS=$'\t' read -r pk _pn rs gh_org gh_repo _vis <<< "${item}"
    echo "::warning::Skipped (large files): ${gh_org}/${gh_repo} (${pk}/${rs})"
  done
fi

############################################
# 3-way exit code + GitHub Actions annotations
############################################
if (( ${#MIGRATED[@]} == 0 && ${#FAILED[@]} == 0 && ${#SKIPPED_LARGE[@]} > 0 )); then
  echo "::notice::No migrations were attempted - all ${#SKIPPED_LARGE[@]} repository(ies) were deliberately skipped due to large files."
  exit 0

elif (( ${#MIGRATED[@]} == 0 )); then
  echo "::error::No repositories were migrated successfully (0 succeeded out of ${total_repos})."
  for item in ${FAILED[@]+"${FAILED[@]}"}; do
    IFS=$'\t' read -r pk _pn rs gh_org gh_repo _vis <<< "${item}"
    echo "::error::Failed: ${gh_org}/${gh_repo} (${pk}/${rs})"
  done
  exit 1

elif (( ${#FAILED[@]} == 0 )); then
  echo "::notice::All ${#MIGRATED[@]} attempted repositories migrated successfully (${#SKIPPED_LARGE[@]} skipped, ${total_repos} in CSV)"
  exit 0

else
  echo "::warning::Migration completed with partial success: ${#MIGRATED[@]} succeeded, ${#FAILED[@]} failed, ${#SKIPPED_LARGE[@]} skipped out of ${total_repos} total"
  for item in "${FAILED[@]}"; do
    IFS=$'\t' read -r pk _pn rs gh_org gh_repo _vis <<< "${item}"
    echo "::warning::Failed: ${gh_org}/${gh_repo} (${pk}/${rs})"
  done
  exit 0
fi
