#!/usr/bin/env bash
# GitHub Sync State Manager
# Manages sync state database for change detection and conflict resolution

if ! declare -F mapped_uda_projection_from_task >/dev/null 2>&1; then
    source "$(dirname "${BASH_SOURCE[0]}")/field-mapper.sh"
fi

# Initialize state database
# Creates state.json if missing with proper permissions
# Input: None (uses WORKWARRIOR_BASE environment variable)
# Output: Creates state.json if missing
# Returns: 0 on success, 1 on failure
init_state_database() {
    local state_dir="${WORKWARRIOR_BASE}/.task/github-sync"
    local state_file="${state_dir}/state.json"
    
    # Check if WORKWARRIOR_BASE is set
    if [[ -z "${WORKWARRIOR_BASE}" ]]; then
        echo "Error: WORKWARRIOR_BASE not set. Activate a profile first." >&2
        return 1
    fi
    
    # Create directory if missing
    if [[ ! -d "${state_dir}" ]]; then
        mkdir -p "${state_dir}" || {
            echo "Error: Failed to create state directory: ${state_dir}" >&2
            return 1
        }
    fi
    
    # Create state file if missing
    if [[ ! -f "${state_file}" ]]; then
        # noclobber gives creation exclusive semantics if two first-time
        # initializers race. A losing initializer uses the file the winner made.
        (set -o noclobber; echo "{}" > "${state_file}") 2>/dev/null || true
        [[ -f "${state_file}" ]] || {
            echo "Error: Failed to create state file: ${state_file}" >&2
            return 1
        }
        chmod 600 "${state_file}"
    fi
    
    # Verify state file is valid JSON
    if ! jq empty "${state_file}" 2>/dev/null; then
        echo "Warning: State file corrupted, re-initializing..." >&2
        echo "{}" > "${state_file}"
        chmod 600 "${state_file}"
    fi
    
    return 0
}

# Acquire a per-profile directory lock. `mkdir` is atomic on supported
# filesystems and works on both Linux and macOS without a flock dependency.
_github_sync_lock_acquire() {
    local state_file="$1"
    local lock_dir="${state_file}.lock"
    local owner_file="${lock_dir}/owner"
    local wait_seconds="${GITHUB_SYNC_LOCK_WAIT_SECONDS:-5}"
    local attempts=$((wait_seconds * 10))
    local attempt=0 owner

    mkdir -p "$(dirname "${state_file}")" || return 1
    while (( attempt <= attempts )); do
        if mkdir "${lock_dir}" 2>/dev/null; then
            if ! printf '%s\n' "${BASHPID:-$$}" > "${owner_file}"; then
                rmdir "${lock_dir}" 2>/dev/null || true
                return 1
            fi
            chmod 600 "${owner_file}" 2>/dev/null || true
            return 0
        fi

        if [[ -f "${owner_file}" ]]; then
            owner=$(cat "${owner_file}" 2>/dev/null || true)
            if [[ "${owner}" =~ ^[0-9]+$ ]] && ! kill -0 "${owner}" 2>/dev/null; then
                # Atomically move the stale directory aside before deleting it.
                # Removing owner then rmdir could race with a new writer that
                # acquired the now-empty lock directory between those calls.
                local stale_dir="${lock_dir}.stale.${BASHPID:-$$}.${RANDOM}"
                if mv "${lock_dir}" "${stale_dir}" 2>/dev/null; then
                    rm -f "${stale_dir}/owner" 2>/dev/null || true
                    rmdir "${stale_dir}" 2>/dev/null || true
                fi
                continue
            fi
        fi

        (( attempt += 1 ))
        (( attempt > attempts )) && break
        sleep 0.1
    done

    echo "Error: Timed out waiting for sync-state lock ${lock_dir}" >&2
    return 1
}

_github_sync_lock_release() {
    local state_file="$1"
    local lock_dir="${state_file}.lock"
    local owner=""
    [[ -f "${lock_dir}/owner" ]] && owner=$(cat "${lock_dir}/owner" 2>/dev/null || true)
    if [[ "${owner}" == "${BASHPID:-$$}" ]]; then
        rm -f "${lock_dir}/owner"
        rmdir "${lock_dir}" 2>/dev/null || {
            echo "Warning: Could not remove sync-state lock ${lock_dir}" >&2
            return 1
        }
    fi
}

# Get sync state for a task
# Input: task_uuid (string)
# Output: JSON object with sync state (to stdout)
# Returns: 0 on success, 1 if not found
get_sync_state() {
    local task_uuid="$1"
    local state_file="${WORKWARRIOR_BASE}/.task/github-sync/state.json"
    
    if [[ -z "${task_uuid}" ]]; then
        echo "Error: task_uuid required" >&2
        return 1
    fi
    
    if [[ ! -f "${state_file}" ]]; then
        init_state_database || return 1
    fi
    
    local state
    state=$(jq -r ".\"${task_uuid}\" // empty" "${state_file}" 2>/dev/null)
    
    if [[ -z "${state}" || "${state}" == "null" ]]; then
        return 1
    fi
    
    echo "${state}"
    return 0
}

# Record a GitHub comment ID after its TaskWarrior annotation write succeeds.
# This progress marker survives a later partial sync failure so retries do not
# append the same GitHub comment twice.
record_synced_comment_id() {
    local task_uuid="$1" comment_id="$2"
    local state_file="${WORKWARRIOR_BASE}/.task/github-sync/state.json"

    [[ -n "${task_uuid}" && -n "${comment_id}" ]] || return 1
    _github_sync_lock_acquire "${state_file}" || return 1
    init_state_database || { _github_sync_lock_release "${state_file}"; return 1; }

    if ! jq -e --arg uuid "${task_uuid}" 'has($uuid)' "${state_file}" >/dev/null; then
        echo "Error: Cannot record comment progress for unsynced task ${task_uuid:0:8}" >&2
        _github_sync_lock_release "${state_file}"
        return 1
    fi

    local temp_file
    temp_file=$(mktemp "${state_file}.tmp.XXXXXX") || {
        _github_sync_lock_release "${state_file}"
        return 1
    }
    jq --arg uuid "${task_uuid}" --arg id "${comment_id}" \
       '.[$uuid].sync_metadata = ((.[$uuid].sync_metadata // {}) + {synced_comments: (((.[$uuid].sync_metadata.synced_comments // []) + [$id]) | unique)})' \
       "${state_file}" > "${temp_file}" || {
        rm -f "${temp_file}"
        _github_sync_lock_release "${state_file}"
        return 1
    }
    if ! mv "${temp_file}" "${state_file}"; then
        rm -f "${temp_file}"
        _github_sync_lock_release "${state_file}"
        return 1
    fi
    chmod 600 "${state_file}"
    _github_sync_lock_release "${state_file}"
}

# Save sync state for a task
# Input: task_uuid (string), task_data (JSON string), github_data (JSON string)
# Output: Updates state.json
# Returns: 0 on success, 1 on failure
save_sync_state() {
    local task_uuid="$1"
    local task_data="$2"
    local github_data="$3"
    local requested_repo="${4:-}"
    local state_file="${WORKWARRIOR_BASE}/.task/github-sync/state.json"
    
    if [[ -z "${task_uuid}" ]]; then
        echo "Error: task_uuid required" >&2
        return 1
    fi
    
    if [[ -z "${task_data}" ]]; then
        echo "Error: task_data required" >&2
        return 1
    fi
    
    if [[ -z "${github_data}" ]]; then
        echo "Error: github_data required" >&2
        return 1
    fi
    
    _github_sync_lock_acquire "${state_file}" || return 1
    init_state_database || { _github_sync_lock_release "${state_file}"; return 1; }
    
    # Extract relevant fields from task data
    local description status priority tags annotation_count modified
    description=$(echo "${task_data}" | jq -r '.description // ""')
    status=$(echo "${task_data}" | jq -r '.status // ""')
    priority=$(echo "${task_data}" | jq -r '.priority // ""')
    tags=$(echo "${task_data}" | jq -c '.tags // []')
    annotation_count=$(echo "${task_data}" | jq '.annotations | length // 0')
    modified=$(echo "${task_data}" | jq -r '.modified // ""')
    
    # Extract relevant fields from GitHub data
    local title state state_reason labels comment_count updated_at issue_number repo url
    title=$(echo "${github_data}" | jq -r '.title // ""')
    state=$(echo "${github_data}" | jq -r '.state // ""')
    state_reason=$(echo "${github_data}" | jq -r '.stateReason // ""')
    labels=$(echo "${github_data}" | jq -c '[.labels[]?.name] // []')
    comment_count=$(echo "${github_data}" | jq '.comments | length // 0')
    updated_at=$(echo "${github_data}" | jq -r '.updatedAt // ""')
    issue_number=$(echo "${github_data}" | jq -r '.number // ""')
    repo="${requested_repo:-$(echo "${task_data}" | jq -r '.githubrepo // .github_repo // ""')}"
    if [[ -z "${repo}" ]]; then
        repo=$(echo "${github_data}" | jq -r '.repository.nameWithOwner // ""')
    fi
    url=$(echo "${github_data}" | jq -r '.url // ""')

    local task_mapped_udas github_mapped_udas prior_synced_comments prior_synced_annotations
    local mapping_fingerprint
    mapping_fingerprint=$(uda_map_fingerprint) || {
        echo "Error: Invalid UDA mapping configuration" >&2
        _github_sync_lock_release "${state_file}"
        return 1
    }
    task_mapped_udas=$(mapped_uda_projection_from_task "${task_data}") || {
        echo "Error: Failed to project mapped Taskwarrior UDAs" >&2
        _github_sync_lock_release "${state_file}"
        return 1
    }
    github_mapped_udas=$(mapped_uda_projection_from_github "${github_data}") || {
        echo "Error: Failed to project mapped GitHub UDAs" >&2
        _github_sync_lock_release "${state_file}"
        return 1
    }
    prior_synced_comments=$(jq -c --arg uuid "${task_uuid}" '.[$uuid].sync_metadata.synced_comments // []' "${state_file}") || prior_synced_comments='[]'
    prior_synced_annotations=$(jq -c --arg uuid "${task_uuid}" '.[$uuid].sync_metadata.synced_annotations // []' "${state_file}") || prior_synced_annotations='[]'
    
    # Build state object
    local state_object
    state_object=$(jq -n \
        --arg issue "${issue_number}" \
        --arg repo "${repo}" \
        --arg url "${url}" \
        --arg last_sync "$(date -u +"%Y-%m-%dT%H:%M:%SZ")" \
        --arg desc "${description}" \
        --arg status "${status}" \
        --arg priority "${priority}" \
        --argjson tags "${tags}" \
        --arg annotation_count "${annotation_count}" \
        --arg modified "${modified}" \
        --argjson task_mapped_udas "${task_mapped_udas}" \
        --arg title "${title}" \
        --arg gh_state "${state}" \
        --arg gh_state_reason "${state_reason}" \
        --argjson labels "${labels}" \
        --arg comment_count "${comment_count}" \
        --arg updated_at "${updated_at}" \
        --argjson github_mapped_udas "${github_mapped_udas}" \
        --argjson synced_comments "${prior_synced_comments}" \
        --argjson synced_annotations "${prior_synced_annotations}" \
        --arg mapping_fingerprint "${mapping_fingerprint}" \
        '{
            github_issue: $issue,
            github_repo: $repo,
            github_url: $url,
            sync_enabled: true,
            last_sync: $last_sync,
            last_task_state: {
                description: $desc,
                status: $status,
                priority: $priority,
                tags: $tags,
                annotation_count: ($annotation_count | tonumber),
                modified: $modified,
                mapped_udas: $task_mapped_udas
            },
            last_github_state: {
                title: $title,
                state: $gh_state,
                state_reason: $gh_state_reason,
                labels: $labels,
                comment_count: ($comment_count | tonumber),
                updated_at: $updated_at,
                mapped_udas: $github_mapped_udas
            },
            sync_metadata: {
                synced_annotations: $synced_annotations,
                synced_comments: $synced_comments,
                mapping_fingerprint: $mapping_fingerprint,
                last_annotation_count: ($annotation_count | tonumber),
                last_comment_count: ($comment_count | tonumber)
            },
            conflict_strategy: "last_write_wins"
        }')
    
    # Update state file
    local temp_file
    temp_file=$(mktemp "${state_file}.tmp.XXXXXX") || {
        echo "Error: Failed to create temporary state file" >&2
        _github_sync_lock_release "${state_file}"
        return 1
    }
    jq --arg uuid "${task_uuid}" \
       --argjson state "${state_object}" \
       '.[$uuid] = $state' \
       "${state_file}" > "${temp_file}" || {
        echo "Error: Failed to update state file" >&2
        rm -f "${temp_file}"
        _github_sync_lock_release "${state_file}"
        return 1
    }

    if ! mv "${temp_file}" "${state_file}"; then
        echo "Error: Failed to commit state update to ${state_file}" >&2
        rm -f "${temp_file}"
        _github_sync_lock_release "${state_file}"
        return 1
    fi
    chmod 600 "${state_file}"
    _github_sync_lock_release "${state_file}" || return 1
    return 0
}

# Check if task is synced
# Input: task_uuid (string)
# Output: None
# Returns: 0 if synced, 1 if not
is_task_synced() {
    local task_uuid="$1"
    
    if [[ -z "${task_uuid}" ]]; then
        return 1
    fi
    
    get_sync_state "${task_uuid}" >/dev/null 2>&1
    return $?
}

# Get all synced tasks
# Input: None
# Output: Array of task UUIDs (one per line)
# Returns: 0 on success
get_all_synced_tasks() {
    local state_file="${WORKWARRIOR_BASE}/.task/github-sync/state.json"
    
    if [[ ! -f "${state_file}" ]]; then
        init_state_database || return 1
    fi
    
    jq -r 'keys[]' "${state_file}" 2>/dev/null
    return 0
}

# Remove sync state
# Input: task_uuid (string)
# Output: Removes entry from state.json
# Returns: 0 on success, 1 on failure
remove_sync_state() {
    local task_uuid="$1"
    local state_file="${WORKWARRIOR_BASE}/.task/github-sync/state.json"
    
    if [[ -z "${task_uuid}" ]]; then
        echo "Error: task_uuid required" >&2
        return 1
    fi
    
    if [[ ! -f "${state_file}" ]]; then
        # Nothing to remove
        return 0
    fi
    
    _github_sync_lock_acquire "${state_file}" || return 1
    local temp_file
    temp_file=$(mktemp "${state_file}.tmp.XXXXXX") || {
        echo "Error: Failed to create temporary state file" >&2
        _github_sync_lock_release "${state_file}"
        return 1
    }
    jq --arg uuid "${task_uuid}" 'del(.[$uuid])' "${state_file}" > "${temp_file}" || {
        echo "Error: Failed to remove state" >&2
        rm -f "${temp_file}"
        _github_sync_lock_release "${state_file}"
        return 1
    }

    if ! mv "${temp_file}" "${state_file}"; then
        echo "Error: Failed to commit state removal to ${state_file}" >&2
        rm -f "${temp_file}"
        _github_sync_lock_release "${state_file}"
        return 1
    fi
    chmod 600 "${state_file}"
    _github_sync_lock_release "${state_file}" || return 1
    return 0
}
