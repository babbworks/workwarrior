#!/usr/bin/env bash
# GitHub API Wrapper
# Provides shell functions for GitHub operations using gh CLI

# Check if gh CLI is installed and authenticated
# Input: None
# Output: Error message with category to stderr
# Returns: 0 if available, 2 if not-installed, 3 if not-authenticated
check_gh_cli() {
    if ! command -v gh &>/dev/null; then
        echo "Error [not-installed]: gh CLI not found. Please install it:" >&2
        echo "  brew install gh" >&2
        echo "  or visit: https://cli.github.com/" >&2
        return 2
    fi

    if ! gh auth status &>/dev/null; then
        echo "Error [not-authenticated]: gh CLI not authenticated. Please run:" >&2
        echo "  gh auth login" >&2
        return 3
    fi

    return 0
}

# Get issue details
# Input: repo (string "owner/repo"), issue_number (integer)
# Output: JSON object with issue data (to stdout)
# Returns: 0 on success, 1 on failure
github_get_issue() {
    local repo="$1"
    local issue_number="$2"
    
    if [[ -z "${repo}" ]]; then
        echo "Error: repo required (format: owner/repo)" >&2
        return 1
    fi
    
    if [[ -z "${issue_number}" ]]; then
        echo "Error: issue_number required" >&2
        return 1
    fi
    
    check_gh_cli || return 1
    
    local issue_data state_data state_reason
    issue_data=$(gh issue view "${issue_number}" \
        --repo "${repo}" \
        --json number,title,body,state,labels,comments,createdAt,updatedAt,closedAt,url,author \
        2>&1)

    local exit_code=$?

    if [[ ${exit_code} -ne 0 ]]; then
        if echo "${issue_data}" | grep -qE "HTTP 429|rate limit|secondary rate"; then
            local retry_after
            retry_after=$(echo "${issue_data}" | grep -oE "retry after [0-9]+ second" || echo "retry after a short wait")
            echo "Error [rate-limited]: GitHub API rate limit hit. ${retry_after}." >&2
            echo "  Check remaining quota: gh api rate_limit" >&2
        elif echo "${issue_data}" | grep -q "Could not resolve to an Issue"; then
            echo "Error [not-found]: Issue #${issue_number} not found in ${repo}" >&2
        elif echo "${issue_data}" | grep -q "permission"; then
            echo "Error [permission-denied]: Permission denied accessing ${repo}" >&2
        else
            echo "Error: Failed to fetch issue: ${issue_data}" >&2
        fi
        return 1
    fi

    # Older gh schemas (including 2.23.0) do not expose stateReason as an
    # `issue view --json` field. Read the REST issue field and normalize it to
    # the GraphQL-style enum consumed by the sync mapper.
    state_data=$(gh api "repos/${repo}/issues/${issue_number}" 2>&1) || {
        echo "Error: Failed to fetch issue closure reason: ${state_data}" >&2
        return 1
    }
    state_reason=$(echo "${state_data}" | jq -r '.state_reason // ""' 2>/dev/null) || {
        echo "Error: GitHub REST issue response did not contain valid JSON" >&2
        return 1
    }
    state_reason=$(printf '%s' "${state_reason}" | tr '[:lower:]-' '[:upper:]_')
    issue_data=$(echo "${issue_data}" | jq -c --arg stateReason "${state_reason}" '. + {stateReason: $stateReason}') || {
        echo "Error: Could not add closure reason to GitHub issue response" >&2
        return 1
    }
    
    echo "${issue_data}"
    return 0
}

# Fetch every issue comment through GitHub REST pagination. `gh issue view`
# exposes a bounded comments connection; stable-ID sync must not assume that
# one response contains the full comment history.
github_list_issue_comments() {
    local repo="$1" issue_number="$2"
    [[ -n "${repo}" && -n "${issue_number}" ]] || {
        echo "Error: repo and issue_number required" >&2
        return 1
    }
    check_gh_cli || return 1

    local page=1 page_data all_comments='[]' count
    while (( page <= 10000 )); do
        page_data=$(gh api "repos/${repo}/issues/${issue_number}/comments?per_page=100&page=${page}" 2>&1) || {
            echo "Error: Failed to fetch issue comments: ${page_data}" >&2
            return 1
        }
        if ! echo "${page_data}" | jq -e 'type == "array"' >/dev/null 2>&1; then
            echo "Error: GitHub comments response was not a JSON array" >&2
            return 1
        fi
        all_comments=$(jq -cn --argjson all "${all_comments}" --argjson page "${page_data}" '$all + $page') || return 1
        count=$(echo "${page_data}" | jq 'length') || return 1
        (( count < 100 )) && break
        (( page += 1 ))
    done
    (( page <= 10000 )) || {
        echo "Error: GitHub comment pagination exceeded the safety limit" >&2
        return 1
    }
    echo "${all_comments}"
}

# Update issue title and state
# Input: repo, issue_number, title (string), state (OPEN|CLOSED)
# Output: Success/error message (to stderr)
# Returns: 0 on success, 1 on failure
github_update_issue() {
    local repo="$1"
    local issue_number="$2"
    local title="$3"
    local state="$4"
    
    if [[ -z "${repo}" || -z "${issue_number}" ]]; then
        echo "Error: repo and issue_number required" >&2
        return 1
    fi
    
    check_gh_cli || return 1
    
    local desired_state=""
    # Validate the requested transition before applying a possible title edit.
    if [[ -n "${state}" ]]; then
        case "${state}" in
            OPEN|open)
                desired_state="OPEN"
                ;;
            CLOSED|closed)
                desired_state="CLOSED"
                ;;
            *)
                echo "Error: Invalid state '${state}'. Must be OPEN or CLOSED" >&2
                return 1
                ;;
        esac
    fi
    
    if [[ -z "${title}" && -z "${desired_state}" ]]; then
        echo "Error: No updates specified (title or state required)" >&2
        return 1
    fi

    if [[ -n "${title}" ]]; then
        local edit_result
        edit_result=$(gh issue edit "${issue_number}" --repo "${repo}" --title "${title}" 2>&1) || {
            echo "Error: Failed to update issue title: ${edit_result}" >&2
            return 1
        }
    fi

    if [[ -n "${desired_state}" ]]; then
        local current_state
        current_state=$(gh issue view "${issue_number}" --repo "${repo}" --json state --jq '.state' 2>&1) || {
            echo "Error: Failed to read issue state before transition: ${current_state}" >&2
            return 1
        }
        current_state="${current_state^^}"
        if [[ "${current_state}" != "${desired_state}" ]]; then
            local transition_result
            if [[ "${desired_state}" == "CLOSED" ]]; then
                transition_result=$(gh issue close "${issue_number}" --repo "${repo}" 2>&1) || {
                    echo "Error: Failed to close issue: ${transition_result}" >&2
                    return 1
                }
            else
                transition_result=$(gh issue reopen "${issue_number}" --repo "${repo}" 2>&1) || {
                    echo "Error: Failed to reopen issue: ${transition_result}" >&2
                    return 1
                }
            fi
        fi
    fi

    return 0
}

# Add or remove labels
# Input: repo, issue_number, add_labels (comma-separated), remove_labels (comma-separated)
# Output: Success/error message (to stderr)
# Returns: 0 on success, 1 on failure
github_update_labels() {
    local repo="$1"
    local issue_number="$2"
    local add_labels="$3"
    local remove_labels="$4"
    
    if [[ -z "${repo}" || -z "${issue_number}" ]]; then
        echo "Error: repo and issue_number required" >&2
        return 1
    fi
    
    check_gh_cli || return 1
    
    local args=()
    
    # Add labels
    if [[ -n "${add_labels}" ]]; then
        args+=(--add-label "${add_labels}")
    fi
    
    # Remove labels
    if [[ -n "${remove_labels}" ]]; then
        args+=(--remove-label "${remove_labels}")
    fi
    
    if [[ ${#args[@]} -eq 0 ]]; then
        # Nothing to do
        return 0
    fi
    
    local result
    result=$(gh issue edit "${issue_number}" \
        --repo "${repo}" \
        "${args[@]}" \
        2>&1)
    
    local exit_code=$?
    
    if [[ ${exit_code} -ne 0 ]]; then
        echo "Error: Failed to update labels: ${result}" >&2
        return 1
    fi
    
    return 0
}

# Add comment
# Input: repo, issue_number, body (string)
# Output: Comment ID (to stdout)
# Returns: 0 on success, 1 on failure
github_add_comment() {
    local repo="$1"
    local issue_number="$2"
    local body="$3"
    
    if [[ -z "${repo}" || -z "${issue_number}" ]]; then
        echo "Error: repo and issue_number required" >&2
        return 1
    fi
    
    if [[ -z "${body}" ]]; then
        echo "Error: comment body required" >&2
        return 1
    fi
    
    check_gh_cli || return 1
    
    local result
    result=$(gh issue comment "${issue_number}" \
        --repo "${repo}" \
        --body "${body}" \
        2>&1)
    
    local exit_code=$?
    
    if [[ ${exit_code} -ne 0 ]]; then
        echo "Error: Failed to add comment: ${result}" >&2
        return 1
    fi
    
    # Extract comment URL and get ID from it
    # gh returns URL like: https://github.com/owner/repo/issues/123#issuecomment-456
    local comment_url
    comment_url=$(echo "${result}" | grep -o 'https://github.com/[^#]*#issuecomment-[0-9]*')
    
    if [[ -n "${comment_url}" ]]; then
        local comment_id
        comment_id=$(echo "${comment_url}" | grep -o 'issuecomment-[0-9]*' | cut -d'-' -f2)
        echo "${comment_id}"
    fi
    
    return 0
}

# Create label if doesn't exist
# Input: repo, label_name (string)
# Output: Success/error message (to stderr)
# Returns: 0 on success, 1 on failure
github_ensure_label() {
    local repo="$1"
    local label_name="$2"
    
    if [[ -z "${repo}" || -z "${label_name}" ]]; then
        echo "Error: repo and label_name required" >&2
        return 1
    fi
    
    check_gh_cli || return 1
    
    # Check if label exists
    local label_exists
    label_exists=$(gh label list --repo "${repo}" --json name --jq ".[] | select(.name == \"${label_name}\") | .name" 2>/dev/null)
    
    if [[ -n "${label_exists}" ]]; then
        # Label already exists
        return 0
    fi
    
    # Create label with default color
    local result
    result=$(gh label create "${label_name}" \
        --repo "${repo}" \
        --color "0366d6" \
        2>&1)
    
    local exit_code=$?
    
    if [[ ${exit_code} -ne 0 ]]; then
        # Check if error is because label already exists (race condition)
        if echo "${result}" | grep -q "already exists"; then
            return 0
        fi
        echo "Error: Failed to create label: ${result}" >&2
        return 1
    fi
    
    return 0
}

# Replace only Workwarrior's marked metadata block in an issue body.
# Input: repo, issue_number, metadata_block, current_body
# Returns: 0 on success, 1 on failure
github_update_issue_body() {
    local repo="$1"
    local issue_number="$2"
    local metadata_block="$3"
    local current_body="$4"

    if [[ -z "${repo}" || -z "${issue_number}" ]]; then
        echo "Error: repo and issue_number required" >&2
        return 1
    fi
    check_gh_cli || return 1

    local start='<!-- ww-metadata -->'
    local end='<!-- /ww-metadata -->'
    local new_body="${current_body}"
    local starts=0 ends=0
    [[ "${current_body}" == *"${start}"* ]] && starts=1
    [[ "${current_body}" == *"${end}"* ]] && ends=1
    if [[ ${starts} -ne ${ends} ]]; then
        echo "Error: Issue body has an incomplete Workwarrior metadata block; refusing to overwrite it" >&2
        return 1
    fi
    if [[ ${starts} -eq 1 ]]; then
        local before="${current_body%%${start}*}"
        local after_start="${current_body#*${start}}"
        if [[ "${after_start}" != *"${end}"* ]]; then
            echo "Error: Issue body has an incomplete Workwarrior metadata block; refusing to overwrite it" >&2
            return 1
        fi
        local after="${after_start#*${end}}"
        if [[ "${after}" == *"${start}"* || "${before}" == *"${end}"* ]]; then
            echo "Error: Issue body has multiple Workwarrior metadata blocks; refusing to overwrite them" >&2
            return 1
        fi
        if [[ -n "${metadata_block}" ]]; then
            new_body="${before}${metadata_block}${after}"
        else
            new_body="${before}${after}"
        fi
    elif [[ -n "${metadata_block}" ]]; then
        [[ -n "${new_body}" && "${new_body}" != *$'\n' ]] && new_body+=$'\n'
        [[ -n "${new_body}" ]] && new_body+=$'\n'
        new_body+="${metadata_block}"
    else
        return 0
    fi

    [[ "${new_body}" == "${current_body}" ]] && return 0

    local result
    result=$(gh issue edit "${issue_number}" --repo "${repo}" --body "${new_body}" 2>&1)
    local exit_code=$?
    if [[ ${exit_code} -ne 0 ]]; then
        echo "Error: Failed to update issue body: ${result}" >&2
        return 1
    fi
    return 0
}
