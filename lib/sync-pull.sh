#!/usr/bin/env bash
# Pull Operations
# Sync from GitHub to TaskWarrior

# Source dependencies
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/github-api.sh"
source "${SCRIPT_DIR}/taskwarrior-api.sh"
source "${SCRIPT_DIR}/github-sync-state.sh"
source "${SCRIPT_DIR}/field-mapper.sh"
source "${SCRIPT_DIR}/sync-detector.sh"
source "${SCRIPT_DIR}/annotation-sync.sh"
source "${SCRIPT_DIR}/logging.sh"

# Pull single issue from GitHub to TaskWarrior
# Input: task_uuid, issue_number, repo
# Output: Success/error message
# Returns: 0 on success, 1 on failure
sync_pull_issue() {
    local task_uuid="$1"
    local issue_number="$2"
    local repo="$3"
    
    if [[ -z "${task_uuid}" || -z "${issue_number}" || -z "${repo}" ]]; then
        echo "Error: task_uuid, issue_number, and repo required" >&2
        return 1
    fi

    uda_map_fingerprint >/dev/null || return 1

    # Initial enable has no baseline yet; every later pull must honor its map
    # fingerprint before it can mutate Taskwarrior.
    local last_state
    last_state=$(get_sync_state "${task_uuid}" 2>/dev/null) || last_state=""
    if [[ -n "${last_state}" ]]; then
        assert_uda_map_baseline_matches "${last_state}" || return 1
    fi
    
    # Fetch current issue from GitHub
    local github_data
    github_data=$(github_get_issue "${repo}" "${issue_number}" 2>&1)
    local fetch_rc=$?

    if [[ ${fetch_rc} -ne 0 ]]; then
        if echo "${github_data}" | grep -q "\[not-found\]"; then
            log_warning "Orphaned sync entry: issue #${issue_number} in ${repo} no longer exists. Skipping task ${task_uuid:0:8}. Remove sync with: github-sync disable ${task_uuid:0:8}"
            return 0
        fi
        echo "Error: Failed to fetch issue #${issue_number}: ${github_data}" >&2
        return 1
    fi
    
    # Get current task state
    local task_data
    task_data=$(tw_get_task "${task_uuid}" 2>&1)
    
    if [[ $? -ne 0 ]]; then
        echo "Error: Failed to fetch task ${task_uuid}: ${task_data}" >&2
        return 1
    fi
    
    # Get last known state
    # Detect changes (if we have last state)
    if [[ -n "${last_state}" ]]; then
        local last_github_state
        last_github_state=$(echo "${last_state}" | jq -c '.last_github_state')
        
        if ! detect_github_changes "${issue_number}" "${github_data}" "${last_github_state}" >/dev/null; then
            echo "No changes detected for issue #${issue_number}" >&2
            return 0
        fi
    fi
    
    # Map GitHub fields to TaskWarrior format
    local title state state_reason labels priority tags
    title=$(echo "${github_data}" | jq -r '.title // ""')
    state=$(echo "${github_data}" | jq -r '.state // ""')
    state_reason=$(echo "${github_data}" | jq -r '.stateReason // ""')
    labels=$(echo "${github_data}" | jq -c '[.labels[]?.name] // []')
    
    # Map state to status
    local tw_status
    tw_status=$(map_github_to_status "${state}" "${state_reason}")
    
    # Map labels to priority
    priority=$(map_labels_to_priority "${labels}")
    
    # Map labels to tags
    tags=$(map_labels_to_tags "${labels}")
    
    # Update task fields
    echo "Pulling issue #${issue_number} → task ${task_uuid:0:8}..." >&2
    local uda_failures=0

    # Update description
    if ! tw_update_task "${task_uuid}" "description" "${title}"; then
        echo "Warning: Failed to update description" >&2
        uda_failures=$((uda_failures + 1))
    fi

    # Update status
    if ! tw_update_task "${task_uuid}" "status" "${tw_status}"; then
        echo "Warning: Failed to update status" >&2
        uda_failures=$((uda_failures + 1))
    fi

    # Update priority
    if ! tw_update_task "${task_uuid}" "priority" "${priority}"; then
        echo "Warning: Failed to update priority" >&2
        uda_failures=$((uda_failures + 1))
    fi

    # Replace only non-system tags. Keep Taskwarrior's status/internal tags as
    # locally owned state and let the GitHub label set own the remaining tags.
    local current_tags current_user_tags
    current_tags=$(echo "${task_data}" | jq -c '.tags // []')
    current_user_tags=$(filter_system_tags "${current_tags}")
    local tag_args=() existing_tag target_tag
    while IFS= read -r existing_tag; do
        [[ -z "${existing_tag}" ]] && continue
        if ! echo "${tags}" | jq -e --arg tag "${existing_tag}" 'index($tag) != null' >/dev/null; then
            tag_args+=("-${existing_tag}")
        fi
    done < <(echo "${current_user_tags}" | jq -r '.[]')
    while IFS= read -r target_tag; do
        [[ -z "${target_tag}" ]] && continue
        if ! echo "${current_tags}" | jq -e --arg tag "${target_tag}" 'index($tag) != null' >/dev/null; then
            tag_args+=("+${target_tag}")
        fi
    done < <(echo "${tags}" | jq -r '.[]')
    if [[ ${#tag_args[@]} -gt 0 ]] && ! tw_update_task_fields "${task_uuid}" "${tag_args[@]}"; then
        echo "Warning: Failed to update tags from GitHub labels" >&2
        uda_failures=$((uda_failures + 1))
    fi

    # Apply only configured categorical UDA mappings. Missing mapped labels
    # clear the corresponding value because GitHub owns these mapped fields.
    local mapped_label_udas mapped_body_udas uda uda_value
    mapped_label_udas=$(map_labels_to_udas "${labels}") || mapped_label_udas='{}'
    while IFS= read -r uda; do
        [[ -z "${uda}" ]] && continue
        if ! tw_has_uda "${uda}"; then
            log_warning "Skipping label-mapped UDA ${uda}: it is not configured in TaskWarrior"
            continue
        fi
        uda_value=$(echo "${mapped_label_udas}" | jq -r --arg key "${uda}" '.[$key] // ""')
        if ! tw_update_task "${task_uuid}" "${uda}" "${uda_value}"; then
            log_warning "Failed to update mapped UDA ${uda}"
            uda_failures=$((uda_failures + 1))
        fi
    done < <(echo "${mapped_label_udas}" | jq -r 'keys[]')

    # The marker is the ownership boundary: leave ordinary issue prose alone.
    local issue_body
    issue_body=$(echo "${github_data}" | jq -r '.body // ""')
    if echo "${issue_body}" | grep -q '<!-- ww-metadata -->'; then
        mapped_body_udas=$(parse_body_block_to_udas "${issue_body}") || mapped_body_udas='{}'
        while IFS= read -r uda; do
            [[ -z "${uda}" ]] && continue
            if ! tw_has_uda "${uda}"; then
                log_warning "Skipping body-mapped UDA ${uda}: it is not configured in TaskWarrior"
                continue
            fi
            uda_value=$(echo "${mapped_body_udas}" | jq -r --arg key "${uda}" '.[$key] // ""')
            if ! tw_update_task "${task_uuid}" "${uda}" "${uda_value}"; then
                log_warning "Failed to update body-mapped UDA ${uda}"
                uda_failures=$((uda_failures + 1))
            fi
        done < <(echo "${mapped_body_udas}" | jq -r 'keys[]')
    fi

    # Populate metadata UDAs
    local issue_num url author created_at closed_at
    issue_num=$(echo "${github_data}" | jq -r '.number // ""')
    url=$(echo "${github_data}" | jq -r '.url // ""')
    author=$(echo "${github_data}" | jq -r '.author.login // ""')
    created_at=$(echo "${github_data}" | jq -r '.createdAt // ""')
    closed_at=$(echo "${github_data}" | jq -r '.closedAt // ""')

    tw_update_task "${task_uuid}" "githubissue" "${issue_num}" || { log_warning "Failed to update UDA githubissue for ${task_uuid:0:8}"; uda_failures=$((uda_failures + 1)); }
    tw_update_task "${task_uuid}" "githuburl" "${url}" || { log_warning "Failed to update UDA githuburl for ${task_uuid:0:8}"; uda_failures=$((uda_failures + 1)); }
    tw_update_task "${task_uuid}" "githubrepo" "${repo}" || { log_warning "Failed to update UDA githubrepo for ${task_uuid:0:8}"; uda_failures=$((uda_failures + 1)); }
    tw_update_task "${task_uuid}" "githubauthor" "${author}" || { log_warning "Failed to update UDA githubauthor for ${task_uuid:0:8}"; uda_failures=$((uda_failures + 1)); }
    
    # Set entry date on first sync (if not already set)
    local current_entry
    current_entry=$(tw_get_field "${task_uuid}" "entry")
    if [[ -z "${current_entry}" && -n "${created_at}" ]]; then
        local tw_entry
        tw_entry=$(echo "${created_at}" | sed 's/[-:]//g' | sed 's/\.[0-9]*Z/Z/')
        tw_update_task "${task_uuid}" "entry" "${tw_entry}" || { log_warning "Failed to update UDA entry for ${task_uuid:0:8}"; uda_failures=$((uda_failures + 1)); }
    fi

    # Set end date if issue is closed
    if [[ "${tw_status}" == "completed" && -n "${closed_at}" ]]; then
        local tw_end
        tw_end=$(echo "${closed_at}" | sed 's/[-:]//g' | sed 's/\.[0-9]*Z/Z/')
        tw_update_task "${task_uuid}" "end" "${tw_end}" || { log_warning "Failed to update UDA end for ${task_uuid:0:8}"; uda_failures=$((uda_failures + 1)); }
    fi

    # Sync comments to annotations
    if ! sync_comments_to_annotations "${task_uuid}" "${issue_number}" "${repo}"; then
        echo "Warning: Failed to sync comments to annotations" >&2
        uda_failures=$((uda_failures + 1))
    fi

    if [[ ${uda_failures} -gt 0 ]]; then
        echo "⚠ Pull incomplete for issue #${issue_number} (${uda_failures} update failure(s)); sync state was not advanced" >&2
        return 1
    fi

    # Advance the baseline only after all local updates succeeded.
    task_data=$(tw_get_task "${task_uuid}") || {
        echo "Error: Failed to re-read task ${task_uuid:0:8}; sync state was not advanced" >&2
        return 1
    }
    save_sync_state "${task_uuid}" "${task_data}" "${github_data}" "${repo}" || {
        echo "Error: Failed to save sync state for ${task_uuid:0:8}" >&2
        return 1
    }

    echo "✓ Pulled issue #${issue_number}" >&2
    return 0
}

# Pull all synced issues from GitHub
# Input: None
# Output: Summary of pull operations
# Returns: 0 on success
sync_pull_all() {
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━" >&2
    echo "Pull All: GitHub → TaskWarrior" >&2
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━" >&2
    echo "" >&2
    
    # Get all synced tasks
    local synced_tasks
    synced_tasks=$(get_all_synced_tasks)
    
    if [[ -z "${synced_tasks}" ]]; then
        echo "No synced tasks found" >&2
        return 0
    fi
    
    local total=0
    local success=0
    local failed=0
    
    while IFS= read -r task_uuid; do
        if [[ -z "${task_uuid}" ]]; then
            continue
        fi
        
        total=$((total + 1))
        
        # Get sync state to find issue number and repo
        local state
        state=$(get_sync_state "${task_uuid}") || state=""
        
        if [[ -z "${state}" ]]; then
            echo "⊘ Skipping ${task_uuid:0:8}: No sync state" >&2
            failed=$((failed + 1))
            continue
        fi
        
        local issue_number repo
        issue_number=$(echo "${state}" | jq -r '.github_issue // ""')
        repo=$(echo "${state}" | jq -r '.github_repo // ""')
        
        if [[ -z "${issue_number}" || -z "${repo}" ]]; then
            echo "⊘ Skipping ${task_uuid:0:8}: Missing issue number or repo" >&2
            failed=$((failed + 1))
            continue
        fi
        
        # Pull the issue
        if sync_pull_issue "${task_uuid}" "${issue_number}" "${repo}"; then
            success=$((success + 1))
        else
            failed=$((failed + 1))
        fi
        
    done <<< "${synced_tasks}"
    
    echo "" >&2
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━" >&2
    echo "Pull Summary" >&2
    echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━" >&2
    echo "Total: ${total}" >&2
    echo "Success: ${success}" >&2
    echo "Failed: ${failed}" >&2
    echo "" >&2

    [[ ${failed} -eq 0 ]]
}
