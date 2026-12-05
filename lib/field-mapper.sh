#!/usr/bin/env bash
# Field Mapper
# Transforms data between TaskWarrior and GitHub formats

# System tags to exclude from syncing
SYSTEM_TAGS="ACTIVE READY PENDING COMPLETED DELETED WAITING RECURRING PARENT CHILD BLOCKED UNBLOCKED OVERDUE TODAY TOMORROW WEEK MONTH YEAR"

# Resolve config file locations relative to this library (overridable via env for tests)
_FM_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LABEL_UDA_MAP="${LABEL_UDA_MAP:-${_FM_DIR}/../config/label-uda-map.yaml}"
BODY_UDA_MAP="${BODY_UDA_MAP:-${_FM_DIR}/../config/body-uda-map.yaml}"

# Keep the two GitHub representations unambiguous. A UDA written to both labels
# and the marked body block has no single source of truth on pull.
validate_uda_map_configuration() {
    local body_file="${BODY_UDA_MAP}" label_file="${LABEL_UDA_MAP}"
    [[ -f "${body_file}" && -f "${label_file}" ]] || return 0
    local body_keys=$'\n' line key
    while IFS= read -r line; do
        [[ "${line}" =~ ^[[:space:]]*# || -z "${line//[[:space:]]/}" ]] && continue
        key="${line%%:*}"; key="${key//[[:space:]]/}"
        [[ -n "${key}" ]] && body_keys+="${key}"$'\n'
    done < "${body_file}"
    while IFS= read -r line; do
        [[ "${line}" =~ ^[[:space:]]*# || -z "${line//[[:space:]]/}" ]] && continue
        key="${line%%:*}"; key="${key//[[:space:]]/}"
        if [[ -n "${key}" && "${body_keys}" == *$'\n'"${key}"$'\n'* ]]; then
            echo "Error: UDA '${key}' is mapped to both GitHub labels and body metadata" >&2
            return 1
        fi
    done < "${label_file}"
}

# Fingerprint effective map-file bytes and names. Stored with every sync baseline
# so a mapping edit cannot silently reinterpret an older baseline.
uda_map_fingerprint() {
    validate_uda_map_configuration || return 1
    {
        printf 'body-map\0'
        [[ -f "${BODY_UDA_MAP}" ]] && cat "${BODY_UDA_MAP}"
        printf '\0label-map\0'
        [[ -f "${LABEL_UDA_MAP}" ]] && cat "${LABEL_UDA_MAP}"
    } | {
        if command -v sha256sum >/dev/null 2>&1; then
            sha256sum
        else
            shasum -a 256
        fi
    } | cut -d' ' -f1
}

assert_uda_map_baseline_matches() {
    local state_json="$1" expected saved
    expected=$(uda_map_fingerprint) || {
        echo "Error: UDA mapping configuration is invalid" >&2
        return 1
    }
    saved=$(echo "${state_json}" | jq -r '.sync_metadata.mapping_fingerprint // ""' 2>/dev/null) || saved=""
    if [[ -z "${saved}" || "${saved}" != "${expected}" ]]; then
        echo "Error: UDA mapping baseline is missing or stale; sync stopped to protect the existing baseline. Review both sides, then run ww issues rebaseline <task-id> --accept-current-state." >&2
        return 1
    fi
}

# Map TaskWarrior status to GitHub state
# Input: status (pending|started|waiting|completed|deleted|recurring)
# Output: state (OPEN|CLOSED) to stdout
# Returns: 0 on success
map_status_to_github() {
    local status="$1"
    
    case "${status}" in
        pending|started|waiting|recurring)
            echo "OPEN"
            ;;
        completed|deleted)
            echo "CLOSED"
            ;;
        *)
            echo "Error: Unknown status '${status}'" >&2
            return 1
            ;;
    esac
    
    return 0
}

# Map GitHub state to TaskWarrior status
# Input: state (OPEN|CLOSED), stateReason (optional)
# Output: status (pending|completed|deleted) to stdout
# Returns: 0 on success
map_github_to_status() {
    local state="$1"
    local state_reason="$2"
    
    case "${state}" in
        OPEN|open)
            # Default to pending for OPEN issues
            # Note: We preserve task.start if it exists (handled by caller)
            echo "pending"
            ;;
        CLOSED|closed)
            # Check stateReason to distinguish completed vs deleted
            if [[ "${state_reason}" == "NOT_PLANNED" ]]; then
                echo "deleted"
            else
                echo "completed"
            fi
            ;;
        *)
            echo "Error: Unknown state '${state}'" >&2
            return 1
            ;;
    esac
    
    return 0
}

# Map TaskWarrior priority to GitHub label
# Input: priority (H|M|L|"")
# Output: label (priority:high|priority:medium|priority:low|"") to stdout
# Returns: 0 on success
map_priority_to_label() {
    local priority="$1"
    
    case "${priority}" in
        H)
            echo "priority:high"
            ;;
        M)
            echo "priority:medium"
            ;;
        L)
            echo "priority:low"
            ;;
        "")
            # Empty priority - no label
            echo ""
            ;;
        *)
            echo "Error: Unknown priority '${priority}'" >&2
            return 1
            ;;
    esac
    
    return 0
}

# Map GitHub labels to TaskWarrior priority
# Input: labels (JSON array of label names)
# Output: priority (H|M|L|"") to stdout
# Returns: 0 on success
map_labels_to_priority() {
    local labels="$1"
    
    # Search for priority:* labels (case-insensitive)
    local priority_label
    priority_label=$(echo "${labels}" | jq -r '.[] | select(test("^priority:"; "i"))' | head -1)
    
    if [[ -z "${priority_label}" ]]; then
        # No priority label found
        echo ""
        return 0
    fi
    
    # Extract priority level (case-insensitive)
    case "${priority_label,,}" in
        *high*)
            echo "H"
            ;;
        *medium*)
            echo "M"
            ;;
        *low*)
            echo "L"
            ;;
        *)
            # Unknown priority label format
            echo ""
            ;;
    esac
    
    return 0
}

# Filter system tags
# Input: tags (JSON array)
# Output: filtered tags (JSON array) to stdout
# Returns: 0 on success
filter_system_tags() {
    local tags="$1"
    # shellcheck disable=SC2086
    local sys_array
    sys_array=$(printf '"%s"\n' ${SYSTEM_TAGS} | jq -sc '.')
    echo "${tags}" | jq -c \
        --argjson sys "${sys_array}" \
        '[.[] | . as $tag | select(($sys | index($tag)) == null) | select($tag | test("^sync:") | not)]'
    return 0
}

# Sanitize label name for GitHub
# Input: name (string)
# Output: sanitized name to stdout
# Returns: 0 on success
sanitize_label_name() {
    local name="$1"
    
    # GitHub label rules:
    # - Alphanumeric, hyphens, underscores
    # - No spaces (convert to hyphens)
    # - Max 50 chars
    
    # Convert spaces to hyphens
    name="${name// /-}"
    
    # Remove invalid characters (keep alphanumeric, hyphens, underscores, colons)
    name=$(echo "${name}" | sed 's/[^a-zA-Z0-9_:-]//g')
    
    # Truncate to 50 chars
    if [[ ${#name} -gt 50 ]]; then
        name="${name:0:50}"
    fi
    
    echo "${name}"
    return 0
}

# Map TaskWarrior tags to GitHub labels
# Input: tags (JSON array)
# Output: labels (comma-separated string) to stdout
# Returns: 0 on success
map_tags_to_labels() {
    local tags="$1"
    
    # Filter out system tags
    local filtered_tags
    filtered_tags=$(filter_system_tags "${tags}")
    
    # Sanitize each tag and convert to comma-separated string
    local labels=""
    while IFS= read -r tag; do
        if [[ -n "${tag}" ]]; then
            local sanitized
            sanitized=$(sanitize_label_name "${tag}")
            # Reverse the TaskWarrior-safe hyphen encoding on push.
            sanitized="${sanitized//_/-}"
            if [[ -n "${labels}" ]]; then
                labels="${labels},${sanitized}"
            else
                labels="${sanitized}"
            fi
        fi
    done < <(echo "${filtered_tags}" | jq -r '.[]')
    
    echo "${labels}"
    return 0
}

# Map GitHub labels to TaskWarrior tags
# Input: labels (JSON array of label names)
# Output: tags (JSON array) to stdout
# Returns: 0 on success
map_labels_to_tags() {
    local labels="$1"

    local mapped_prefixes=()
    if [[ -f "${LABEL_UDA_MAP}" ]]; then
        while IFS= read -r line; do
            [[ "${line}" =~ ^[[:space:]]*# || -z "${line// }" ]] && continue
            local prefix="${line#*:}"
            prefix="${prefix# }"
            [[ -n "${prefix}" ]] && mapped_prefixes+=("${prefix,,}:")
        done < "${LABEL_UDA_MAP}"
    fi

    local output=() label lower skip prefix
    while IFS= read -r label; do
        [[ -z "${label}" ]] && continue
        lower="${label,,}"
        case "${lower}" in
            priority:*|sync:*) continue ;;
        esac
        skip=false
        for prefix in "${mapped_prefixes[@]}"; do
            [[ "${lower}" == "${prefix}"* ]] && { skip=true; break; }
        done
        # TaskWarrior parses hyphens in tag expressions as subtraction.
        # Store GitHub hyphens as underscores in local tags.
        [[ "${skip}" == true ]] || output+=("${lower//-/_}")
    done < <(echo "${labels}" | jq -r '.[]')

    [[ ${#output[@]} -eq 0 ]] && { echo '[]'; return 0; }
    printf '%s\n' "${output[@]}" | jq -Rsc 'split("\n")[:-1]'
    return 0
}

# Truncate title if too long
# Input: title (string), max_length (integer, default 256)
# Output: truncated title to stdout
# Returns: 0 on success, 1 if truncated (with warning)
truncate_title() {
    local title="$1"
    local max_length="${2:-256}"
    
    if [[ ${#title} -le ${max_length} ]]; then
        echo "${title}"
        return 0
    fi
    
    # Truncate to max_length - 3 and add "..."
    local truncated="${title:0:$((max_length - 3))}..."
    echo "${truncated}"
    
    echo "Warning: Title truncated from ${#title} to ${max_length} characters" >&2
    return 1
}

# Add TaskWarrior prefix to annotation for GitHub comment
# Input: annotation_text (string)
# Output: prefixed comment text to stdout
# Returns: 0 on success
add_taskwarrior_prefix() {
    local annotation_text="$1"
    
    echo "[TaskWarrior] ${annotation_text}"
    return 0
}

# Add GitHub prefix to comment for TaskWarrior annotation
# Input: comment_text (string), author_username (string)
# Output: prefixed annotation text to stdout
# Returns: 0 on success
add_github_prefix() {
    local comment_text="$1"
    local author_username="$2"
    
    echo "[GitHub @${author_username}] ${comment_text}"
    return 0
}

# Format timestamp for display
# Input: iso8601_timestamp (string)
# Output: formatted timestamp to stdout
# Returns: 0 on success
format_timestamp() {
    local timestamp="$1"
    
    # Convert ISO 8601 to human-readable format
    # macOS date command syntax
    if date -j -f "%Y-%m-%dT%H:%M:%SZ" "${timestamp}" "+%Y-%m-%d %H:%M:%S" 2>/dev/null; then
        return 0
    else
        # Fallback: just echo the original
        echo "${timestamp}"
        return 0
    fi
}

# Get all priority labels from a label list
# Input: labels (JSON array of label names)
# Output: comma-separated priority labels to stdout
# Returns: 0 on success
get_priority_labels() {
    local labels="$1"

    # Find all priority:* labels
    local priority_labels
    priority_labels=$(echo "${labels}" | jq -r '.[] | select(test("^priority:"; "i"))' | tr '\n' ',' | sed 's/,$//')

    echo "${priority_labels}"
    return 0
}

# Map categorical UDA values to namespaced GitHub labels (SYNC-006)
# Reads LABEL_UDA_MAP for participating UDAs and their label prefix.
# Multi-value UDAs (comma-separated) produce one label per value.
# Input: task_data (JSON)
# Output: comma-separated label string to stdout (empty if no values)
# Returns: 0 on success
map_uda_to_labels() {
    local task_data="$1"
    local map_file="${LABEL_UDA_MAP}"

    [[ ! -f "${map_file}" ]] && return 0

    local labels=()
    while IFS= read -r line; do
        [[ "${line}" =~ ^[[:space:]]*# ]] && continue
        [[ -z "${line// }" ]] && continue
        local uda prefix
        uda="${line%%:*}"
        prefix="${line#*:}"
        prefix="${prefix# }"
        uda="${uda// /}"
        [[ -z "${uda}" || -z "${prefix}" ]] && continue

        local value
        value=$(echo "${task_data}" | jq -r --arg u "${uda}" '.[$u] // ""')
        [[ -z "${value}" ]] && continue

        # One label per comma-separated value
        local IFS_SAVE="${IFS}"
        IFS=',' read -ra vals <<< "${value}"
        IFS="${IFS_SAVE}"
        for v in "${vals[@]}"; do
            v="${v# }"; v="${v% }"
            [[ -n "${v}" ]] && labels+=("${prefix}:${v}")
        done
    done < "${map_file}"

    local result
    result=$(IFS=','; echo "${labels[*]:-}")
    echo "${result}"
    return 0
}

# Map namespaced GitHub labels back to categorical UDA values (SYNC-006)
# For each label matching a known prefix in LABEL_UDA_MAP, emits one line:
#   uda_name value
# Multi-value UDAs (multiple labels with same prefix) are joined with commas.
# Unknown prefixes are silently ignored.
# Input: labels (JSON array of label name strings)
# Output: JSON object of mapped UDA names to values; absent labels map to empty values
# Returns: 0 on success
map_labels_to_udas() {
    local labels="$1"
    local map_file="${LABEL_UDA_MAP}"

    [[ ! -f "${map_file}" ]] && { echo '{}'; return 0; }

    local result='{}'

    while IFS= read -r line; do
        [[ "${line}" =~ ^[[:space:]]*# ]] && continue
        [[ -z "${line// }" ]] && continue
        local uda prefix
        uda="${line%%:*}"
        prefix="${line#*:}"
        prefix="${prefix# }"
        uda="${uda// /}"
        [[ -z "${uda}" || -z "${prefix}" ]] && continue

        local matches
        matches=$(echo "${labels}" | jq -r \
            --arg pfx "${prefix}:" \
            '.[] | select((ascii_downcase | startswith($pfx | ascii_downcase))) | .[($pfx | length):]')
        local value=""
        if [[ -n "${matches}" ]]; then
            value=$(echo "${matches}" | tr '\n' ',' | sed 's/,$//')
        fi
        result=$(echo "${result}" | jq -c --arg key "${uda}" --arg value "${value}" '. + {($key): $value}')
    done < "${map_file}"

    echo "${result}"
    return 0
}

# Return the configured body/label UDA values from a Taskwarrior export. This
# normalized projection is also stored in the sync baseline so UDA-only edits
# participate in change detection.
mapped_uda_projection_from_task() {
    local task_data="$1" result='{}'
    [[ -n "${task_data}" ]] || return 1
    echo "${task_data}" | jq empty >/dev/null 2>&1 || return 1

    local map_file line uda value
    for map_file in "${BODY_UDA_MAP}" "${LABEL_UDA_MAP}"; do
        [[ -f "${map_file}" ]] || continue
        while IFS= read -r line; do
            [[ "${line}" =~ ^[[:space:]]*# || -z "${line// }" ]] && continue
            uda="${line%%:*}"
            uda="${uda// /}"
            [[ -n "${uda}" ]] || continue
            value=$(echo "${task_data}" | jq -r --arg key "${uda}" '.[$key] // "" | tostring') || return 1
            [[ -n "${value}" ]] || continue
            result=$(echo "${result}" | jq -cS --arg key "${uda}" --arg value "${value}" '. + {($key): $value}') || return 1
        done < "${map_file}"
    done

    echo "${result}" | jq -cS .
}

# Return the mapped UDA values represented by a GitHub issue's labels and
# marked body metadata block. Ordinary issue prose is intentionally ignored.
mapped_uda_projection_from_github() {
    local github_data="$1" body labels body_udas label_udas
    [[ -n "${github_data}" ]] || return 1
    echo "${github_data}" | jq empty >/dev/null 2>&1 || return 1

    body=$(echo "${github_data}" | jq -r '.body // ""') || return 1
    labels=$(echo "${github_data}" | jq -c '[.labels[]?.name]') || return 1
    body_udas=$(parse_body_block_to_udas "${body}") || return 1
    label_udas=$(map_labels_to_udas "${labels}") || return 1
    jq -cnS --argjson body "${body_udas}" --argjson labels "${label_udas}" \
        '($body + $labels) | with_entries(select((.value | tostring) != "")) | with_entries(.value |= tostring)'
}

# Serialize participating UDAs to a fenced YAML block for the GitHub issue body (SYNC-007)
# Uses BODY_UDA_MAP to determine which UDAs to include.
# If all participating UDAs are empty, returns empty output (block is omitted).
# Input: task_data (JSON)
# Output: the ww-metadata block string to stdout (may be empty)
# Returns: 0 on success
serialize_udas_to_body_block() {
    local task_data="$1"
    local map_file="${BODY_UDA_MAP}"

    [[ ! -f "${map_file}" ]] && return 0

    local values='{}'
    while IFS= read -r line; do
        [[ "${line}" =~ ^[[:space:]]*# ]] && continue
        [[ -z "${line// }" ]] && continue
        local uda
        uda="${line%%:*}"
        uda="${uda// /}"
        [[ -z "${uda}" ]] && continue

        local value
        value=$(echo "${task_data}" | jq -r --arg u "${uda}" '.[$u] // ""')
        values=$(echo "${values}" | jq --arg key "${uda}" --arg value "${value}" '. + {($key): $value}')
    done < "${map_file}"

    if ! echo "${values}" | jq -e 'any(.[]; length > 0)' >/dev/null; then
        return 0
    fi

    printf '<!-- ww-metadata -->\n```yaml\n'
    echo "${values}" | jq -cS .
    printf '```\n<!-- /ww-metadata -->'
    return 0
}

# Parse the ww-metadata block from a GitHub issue body (SYNC-007)
# Extracts UDA key/value pairs from the fenced YAML block.
# Non-participating body content is ignored entirely.
# If the block is absent, returns empty output — not an error.
# Input: body (string — full GitHub issue body)
# Output: JSON object containing only mapped UDA keys present in the block
# Returns: 0 on success
parse_body_block_to_udas() {
    local body="$1"

    # Check for block markers before doing heavier sed work
    echo "${body}" | grep -q '<!-- ww-metadata -->' || { echo '{}'; return 0; }

    # Extract content between markers, strip marker lines and backtick fences
    local block
    block=$(echo "${body}" | \
        sed -n '/<!-- ww-metadata -->/,/<!-- \/ww-metadata -->/p' | \
        sed '1d;$d' | \
        sed '/^```/d')

    [[ -z "${block}" ]] && { echo '{}'; return 0; }

    # New blocks contain a compact JSON object, which is also valid YAML 1.2.
    # JSON keeps multiline values, quotes, and backslashes lossless without a
    # runtime YAML dependency.
    if echo "${block}" | jq -e 'type == "object"' >/dev/null 2>&1; then
        local parsed="$(echo "${block}" | jq -c .)"
        local filtered='{}'
        if [[ -f "${BODY_UDA_MAP}" ]]; then
            while IFS= read -r line; do
                [[ "${line}" =~ ^[[:space:]]*# || -z "${line// }" ]] && continue
                local uda="${line%%:*}"
                uda="${uda// /}"
                [[ -z "${uda}" ]] && continue
                if echo "${parsed}" | jq -e --arg key "${uda}" 'has($key)' >/dev/null; then
                    local value="$(echo "${parsed}" | jq -r --arg key "${uda}" '.[$key]')"
                    filtered=$(echo "${filtered}" | jq -c --arg key "${uda}" --arg value "${value}" '. + {($key): $value}')
                fi
            done < "${BODY_UDA_MAP}"
        fi
        echo "${filtered}"
        return 0
    fi

    # Read the simple scalar format emitted by earlier Workwarrior versions.
    local result='{}'
    while IFS= read -r line; do
        [[ -z "${line}" ]] && continue
        local key raw_value value
        key="${line%%:*}"
        raw_value="${line#*: }"
        # Strip surrounding double-quotes if present
        value="${raw_value#\"}"
        value="${value%\"}"
        # Unescape internal quotes
        value="${value//\\\"/\"}"
        if [[ -n "${key}" && -f "${BODY_UDA_MAP}" ]]; then
            while IFS= read -r allowed_line; do
                [[ "${allowed_line}" =~ ^[[:space:]]*# || -z "${allowed_line// }" ]] && continue
                local allowed="${allowed_line%%:*}"
                allowed="${allowed// /}"
                if [[ "${key}" == "${allowed}" ]]; then
                    result=$(echo "${result}" | jq -c --arg key "${key}" --arg value "${value}" '. + {($key): $value}')
                    break
                fi
            done < "${BODY_UDA_MAP}"
        fi
    done <<< "${block}"

    echo "${result}"
    return 0
}
