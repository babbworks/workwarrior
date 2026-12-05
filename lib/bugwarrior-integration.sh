#!/usr/bin/env bash
# Bugwarrior detection helpers for explicit Workwarrior GitHub linking.
# Bugwarrior remains the one-way issue importer; it does not enable two-way sync.

# Detect a task carrying current Bugwarrior GitHub fields. `githubrepo` and
# `githuburl` are intentionally not sufficient because Workwarrior uses those
# shared identity fields too. Current Bugwarrior's unique GitHub fields include
# githubnumber, githubtitle, githubstate, githubtype, and githubupdatedat.
is_bugwarrior_task() {
    local task_uuid="${1:-}"
    [[ -n "${task_uuid}" ]] || return 1

    local task_data
    task_data=$(tw_get_task "${task_uuid}" 2>/dev/null) || return 1
    [[ -n "${task_data}" ]] || return 1

    echo "${task_data}" | jq -e '
      any([.githubnumber, .githubtitle, .githubstate, .githubtype, .githubupdatedat][];
        . != null and . != "")
    ' >/dev/null 2>&1
}

# Bugwarrior 2.1's include_repos option accepts repository names scoped to the
# configured github.username, not owner/repo paths. Normalize the wizard's
# owner/repo input and reject repositories outside the selected namespace.
normalize_bugwarrior_github_repositories() {
    local raw="${1:-}" expected_owner="${2:-}"
    [[ -n "${raw}" ]] || { echo ""; return 0; }
    [[ -n "${expected_owner}" ]] || {
        echo "Error: GitHub namespace is required when limiting repositories" >&2
        return 1
    }

    local IFS=',' entries=() entry owner name output=""
    read -r -a entries <<< "${raw}"
    for entry in "${entries[@]}"; do
        entry=$(echo "${entry}" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
        [[ -n "${entry}" ]] || continue
        if [[ "${entry}" == */* ]]; then
            owner="${entry%%/*}"
            name="${entry#*/}"
            if [[ "${name}" == */* ]] || [[ "$(printf '%s' "${owner}" | tr '[:upper:]' '[:lower:]')" != "$(printf '%s' "${expected_owner}" | tr '[:upper:]' '[:lower:]')" ]]; then
                echo "Error: Repository '${entry}' is outside selected GitHub namespace '${expected_owner}'" >&2
                return 1
            fi
        else
            name="${entry}"
        fi
        if [[ ! "${name}" =~ ^[A-Za-z0-9._-]+$ ]]; then
            echo "Error: Invalid GitHub repository name '${entry}'" >&2
            return 1
        fi
        output="${output}${output:+,}${name}"
    done
    [[ -n "${output}" ]] || { echo "Error: No valid repository names were provided" >&2; return 1; }
    echo "${output}"
}

# Return the current Bugwarrior GitHub fields for diagnostics. The shared
# githubrepo/githuburl identity fields are included only when a unique
# Bugwarrior field also identifies the task as imported by Bugwarrior.
get_bugwarrior_udas() {
    local task_uuid="${1:-}"
    [[ -n "${task_uuid}" ]] || { echo '{}'; return 1; }

    local task_data
    task_data=$(tw_get_task "${task_uuid}" 2>/dev/null) || { echo '{}'; return 1; }
    echo "${task_data}" | jq '
      with_entries(select(.key | test("^github(number|body|closedon|createdon|draft|milestone|namespace|repo|state|title|type|updatedat|url|user)$")))
    '
}
