#!/usr/bin/env bash
# Annotation/Comment Sync
# Syncs annotations between TaskWarrior and GitHub comments

# Source dependencies
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/github-api.sh"
source "${SCRIPT_DIR}/taskwarrior-api.sh"
source "${SCRIPT_DIR}/github-sync-state.sh"
source "${SCRIPT_DIR}/field-mapper.sh"
source "${SCRIPT_DIR}/sync-detector.sh"

# Sync annotations to GitHub comments
# Input: task_uuid, issue_number, repo
# Output: Success/error message
# Returns: 0 on success, 1 on failure
sync_annotations_to_comments() {
    local task_uuid="$1"
    local issue_number="$2"
    local repo="$3"
    
    if [[ -z "${task_uuid}" || -z "${issue_number}" || -z "${repo}" ]]; then
        echo "Error: task_uuid, issue_number, and repo required" >&2
        return 1
    fi
    
    # Get sync state to find last annotation count
    local state
    state=$(get_sync_state "${task_uuid}" 2>/dev/null) || state=""
    
    local last_annotation_count=0
    if [[ -n "${state}" ]]; then
        last_annotation_count=$(echo "${state}" | jq -r '.last_task_state.annotation_count // 0')
    fi
    
    # Detect new annotations
    local new_annotations
    new_annotations=$(detect_new_annotations "${task_uuid}" "${last_annotation_count}") || return 1
    
    local new_count
    new_count=$(echo "${new_annotations}" | jq 'length')
    
    if [[ ${new_count} -eq 0 ]]; then
        return 0
    fi

    # A remote write can succeed before a later annotation fails. Since the
    # sync baseline must not advance on a partial run, retries need a stable
    # per-annotation marker to recognize comments already created remotely.
    local github_snapshot
    github_snapshot=$(github_get_issue "${repo}" "${issue_number}") || {
        echo "Error: Failed to read existing comments before annotation sync" >&2
        return 1
    }
    
    echo "Syncing ${new_count} new annotation(s) to GitHub..." >&2
    
    # Add each new annotation as a comment
    local synced=0
    local already_present=0
    local failed=0
    local annotation_index="${last_annotation_count}"
    while IFS= read -r annotation; do
        if [[ -z "${annotation}" || "${annotation}" == "null" ]]; then
            annotation_index=$((annotation_index + 1))
            continue
        fi
        
        local annotation_text
        annotation_text=$(echo "${annotation}" | jq -r '.description // ""')
        local annotation_entry marker_payload marker
        annotation_entry=$(echo "${annotation}" | jq -r '.entry // ""')
        marker_payload=$(jq -cn \
            --arg task "${task_uuid}" \
            --arg entry "${annotation_entry}" \
            --arg index "${annotation_index}" \
            '{task:$task,entry:$entry,index:($index | tonumber)} | @base64')
        marker="<!-- ww-task-annotation:${marker_payload} -->"
        annotation_index=$((annotation_index + 1))
        
        if [[ -z "${annotation_text}" ]]; then
            continue
        fi
        
        # Add TaskWarrior prefix
        local comment_text
        comment_text="$(add_taskwarrior_prefix "${annotation_text}")"$'\n\n'"${marker}"

        if echo "${github_snapshot}" | jq -e --arg marker "${marker}" \
            'any(.comments[]?; ((.body // "") | contains($marker)))' >/dev/null; then
            already_present=$((already_present + 1))
            continue
        fi
        
        # Create comment on GitHub
        if github_add_comment "${repo}" "${issue_number}" "${comment_text}"; then
            synced=$((synced + 1))
            github_snapshot=$(echo "${github_snapshot}" | jq --arg body "${comment_text}" \
                '.comments = ((.comments // []) + [{body:$body}])')
        else
            echo "Warning: Failed to sync annotation to GitHub" >&2
            failed=$((failed + 1))
        fi
        
    done < <(echo "${new_annotations}" | jq -c '.[]')
    
    echo "✓ Synced ${synced} annotation(s) to GitHub (${already_present} already present)" >&2
    [[ ${failed} -eq 0 ]]
}

# Sync GitHub comments to TaskWarrior annotations
# Input: task_uuid, issue_number, repo
# Output: Success/error message
# Returns: 0 on success, 1 on failure
sync_comments_to_annotations() {
    local task_uuid="$1"
    local issue_number="$2"
    local repo="$3"
    
    if [[ -z "${task_uuid}" || -z "${issue_number}" || -z "${repo}" ]]; then
        echo "Error: task_uuid, issue_number, and repo required" >&2
        return 1
    fi
    
    # Get sync state to find last comment count
    local state
    state=$(get_sync_state "${task_uuid}" 2>/dev/null) || state=""
    
    local last_comment_count=0
    local synced_comment_ids='[]'
    if [[ -n "${state}" ]]; then
        last_comment_count=$(echo "${state}" | jq -r '.last_github_state.comment_count // 0')
        synced_comment_ids=$(echo "${state}" | jq -c '.sync_metadata.synced_comments // []')
    fi

    # One-time migration for existing sync records that stored only a count:
    # seed IDs for the comments already present at the saved baseline before
    # switching to ID-based discovery. This prevents replaying old comments.
    if [[ "${synced_comment_ids}" == "[]" && "${last_comment_count}" =~ ^[0-9]+$ && "${last_comment_count}" -gt 0 ]]; then
        local baseline_comments baseline_ids comment_id
        baseline_comments=$(github_list_issue_comments "${repo}" "${issue_number}") || return 1
        baseline_ids=$(echo "${baseline_comments}" | jq -c --argjson count "${last_comment_count}" \
            '[.[0:$count][] | (.databaseId // .id // "" | tostring) | select(length > 0)] | unique') || return 1
        while IFS= read -r comment_id; do
            [[ -n "${comment_id}" ]] || continue
            record_synced_comment_id "${task_uuid}" "${comment_id}" || {
                echo "Error: Failed to migrate comment baseline ID ${comment_id}" >&2
                return 1
            }
        done < <(echo "${baseline_ids}" | jq -r '.[]')
        synced_comment_ids="${baseline_ids}"
    fi
    
    # Detect new comments
    local new_comments
    new_comments=$(detect_new_comments "${repo}" "${issue_number}" "${synced_comment_ids}") || return 1
    
    local new_count
    new_count=$(echo "${new_comments}" | jq 'length')
    
    if [[ ${new_count} -eq 0 ]]; then
        return 0
    fi
    
    echo "Syncing ${new_count} new comment(s) to TaskWarrior..." >&2
    
    # Add each new comment as an annotation
    local synced=0
    local already_present=0
    local failed=0
    while IFS= read -r comment; do
        if [[ -z "${comment}" || "${comment}" == "null" ]]; then
            continue
        fi
        
        local comment_id comment_body author
        comment_id=$(echo "${comment}" | jq -r '(.databaseId // .id // "") | tostring')
        comment_body=$(echo "${comment}" | jq -r '.body // ""')
        author=$(echo "${comment}" | jq -r '.author.login // "unknown"')

        if [[ -z "${comment_id}" ]]; then
            echo "Warning: GitHub comment has no stable ID; cannot safely sync it" >&2
            failed=$((failed + 1))
            continue
        fi

        if echo "${synced_comment_ids}" | jq -e --arg id "${comment_id}" 'index($id) != null' >/dev/null; then
            already_present=$((already_present + 1))
            continue
        fi
        
        if [[ -z "${comment_body}" ]]; then
            continue
        fi
        
        # Skip comments that came from TaskWarrior (have [TaskWarrior] prefix)
        if echo "${comment_body}" | grep -q "^\[TaskWarrior\]"; then
            continue
        fi
        
        # Add GitHub prefix
        local annotation_text
        annotation_text=$(add_github_prefix "${comment_body}" "${author}")
        
        # Create annotation on TaskWarrior
        if tw_add_annotation "${task_uuid}" "${annotation_text}"; then
            if record_synced_comment_id "${task_uuid}" "${comment_id}"; then
                synced=$((synced + 1))
                synced_comment_ids=$(echo "${synced_comment_ids}" | jq -c --arg id "${comment_id}" '(. + [$id]) | unique')
            else
                echo "Warning: Annotation was added but its comment ID could not be recorded" >&2
                failed=$((failed + 1))
            fi
        else
            echo "Warning: Failed to sync comment to TaskWarrior" >&2
            failed=$((failed + 1))
        fi
        
    done < <(echo "${new_comments}" | jq -c '.[]')
    
    echo "✓ Synced ${synced} comment(s) to TaskWarrior (${already_present} already present)" >&2
    [[ ${failed} -eq 0 ]]
}

# Sync annotations and comments bidirectionally
# Input: task_uuid, issue_number, repo
# Output: Success/error message
# Returns: 0 on success, 1 on failure
sync_annotations_bidirectional() {
    local task_uuid="$1"
    local issue_number="$2"
    local repo="$3"
    
    if [[ -z "${task_uuid}" || -z "${issue_number}" || -z "${repo}" ]]; then
        echo "Error: task_uuid, issue_number, and repo required" >&2
        return 1
    fi
    
    local failed=0
    sync_annotations_to_comments "${task_uuid}" "${issue_number}" "${repo}" || failed=1
    sync_comments_to_annotations "${task_uuid}" "${issue_number}" "${repo}" || failed=1
    return "${failed}"
}
