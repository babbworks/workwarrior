#!/usr/bin/env bash
# Conflict Resolver
# Resolves conflicts when both sides changed

# Parse Taskwarrior compact UTC or ISO-8601 (including fractions/offsets) to
# integer UTC microseconds. Python is a declared Workwarrior runtime dependency.
_sync_timestamp_epoch_us() {
    python3 - "$1" <<'PY'
from datetime import datetime, timezone
import re
import sys

value = sys.argv[1]
if re.fullmatch(r"\d{8}T\d{6}Z", value):
    parsed = datetime.strptime(value, "%Y%m%dT%H%M%SZ").replace(tzinfo=timezone.utc)
else:
    normalized = value[:-1] + "+00:00" if value.endswith("Z") else value
    parsed = datetime.fromisoformat(normalized)
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=timezone.utc)

delta = parsed.astimezone(timezone.utc) - datetime(1970, 1, 1, tzinfo=timezone.utc)
print(delta.days * 86_400_000_000 + delta.seconds * 1_000_000 + delta.microseconds)
PY
}

# Compare timestamps
# Input: task_modified (Taskwarrior compact UTC or ISO 8601), github_updated (ISO 8601)
# Output: result (task_newer|github_newer|equal) to stdout
# Returns: 0 on success
compare_timestamps() {
    local task_modified="$1"
    local github_updated="$2"
    
    if [[ -z "${task_modified}" || -z "${github_updated}" ]]; then
        echo "Error: Both timestamps required" >&2
        return 1
    fi
    
    local task_epoch github_epoch
    task_epoch=$(_sync_timestamp_epoch_us "${task_modified}") || task_epoch=""
    github_epoch=$(_sync_timestamp_epoch_us "${github_updated}") || github_epoch=""
    
    if [[ -z "${task_epoch}" || -z "${github_epoch}" ]]; then
        echo "Error: Failed to parse timestamps" >&2
        return 1
    fi
    
    if [[ ${task_epoch} -gt ${github_epoch} ]]; then
        echo "task_newer"
    elif [[ ${task_epoch} -lt ${github_epoch} ]]; then
        echo "github_newer"
    else
        echo "equal"
    fi
    
    return 0
}

# Resolve conflict using last-write-wins
# Input: task_uuid, task_data (JSON), github_data (JSON)
# Output: action (push|pull) to stdout
# Returns: 0 on success
resolve_conflict_last_write_wins() {
    local task_uuid="$1"
    local task_data="$2"
    local github_data="$3"
    
    if [[ -z "${task_uuid}" || -z "${task_data}" || -z "${github_data}" ]]; then
        echo "Error: task_uuid, task_data, and github_data required" >&2
        return 1
    fi
    
    # Extract timestamps
    local task_modified github_updated
    task_modified=$(echo "${task_data}" | jq -r '.modified // ""')
    github_updated=$(echo "${github_data}" | jq -r '.updatedAt // ""')
    
    if [[ -z "${task_modified}" || -z "${github_updated}" ]]; then
        echo "Error: Missing timestamps in data" >&2
        return 1
    fi
    
    # Compare timestamps
    local comparison
    comparison=$(compare_timestamps "${task_modified}" "${github_updated}") || {
        echo "Error: Cannot safely resolve conflict for ${task_uuid:0:8}; timestamp comparison failed" >&2
        return 1
    }
    
    case "${comparison}" in
        task_newer)
            # Task was modified more recently - push to GitHub
            echo "push"
            ;;
        github_newer)
            # GitHub was updated more recently - pull from GitHub
            echo "pull"
            ;;
        equal)
            # Timestamps are equal - prefer GitHub (tiebreaker)
            echo "pull"
            ;;
        *)
            echo "Error: Unknown comparison result '${comparison}'" >&2
            return 1
            ;;
    esac
    
    return 0
}

# Log conflict resolution
# Input: task_uuid, strategy (string), winner (task|github), task_modified, github_updated
# Output: Writes to error log
# Returns: 0 on success
log_conflict_resolution() {
    local task_uuid="$1"
    local strategy="$2"
    local winner="$3"
    local task_modified="$4"
    local github_updated="$5"
    
    if [[ -z "${WORKWARRIOR_BASE}" ]]; then
        echo "Error: WORKWARRIOR_BASE not set" >&2
        return 1
    fi
    
    local log_dir="${WORKWARRIOR_BASE}/.task/github-sync"
    local error_log="${log_dir}/errors.log"
    
    # Ensure log directory exists
    mkdir -p "${log_dir}"
    
    # Create log entry
    local timestamp
    timestamp=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
    
    local log_entry
    log_entry=$(jq -n \
        --arg ts "${timestamp}" \
        --arg uuid "${task_uuid}" \
        --arg strategy "${strategy}" \
        --arg winner "${winner}" \
        --arg task_mod "${task_modified}" \
        --arg gh_upd "${github_updated}" \
        '{
            timestamp: $ts,
            type: "conflict_resolution",
            task_uuid: $uuid,
            strategy: $strategy,
            winner: $winner,
            task_modified: $task_mod,
            github_updated: $gh_upd
        }')
    
    # Append to log file
    echo "${log_entry}" >> "${error_log}"
    
    return 0
}
