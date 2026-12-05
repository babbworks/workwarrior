#!/usr/bin/env bats
# Bugwarrior invocation and coexistence contract tests.

load 'test_helper/bats-support/load'
load 'test_helper/bats-assert/load'

setup() {
    export REPO_ROOT="${BATS_TEST_DIRNAME}/../.."
    export TEST_BASE="${BATS_TEST_TMPDIR}/ww"
    export PROFILE_BASE="${TEST_BASE}/profiles/issueprof"
    export CAPTURE_ENV="${BATS_TEST_TMPDIR}/bugwarrior-env"
    export FAKE_BIN="${BATS_TEST_TMPDIR}/bin"
    mkdir -p "${PROFILE_BASE}/.config/bugwarrior" "${PROFILE_BASE}/.task" "${FAKE_BIN}"
    printf 'data.location=.task\n' > "${PROFILE_BASE}/.taskrc"
    printf '[general]\ntargets = github\n' > "${PROFILE_BASE}/.config/bugwarrior/bugwarriorrc"
    cat > "${FAKE_BIN}/bugwarrior" <<'EOF'
#!/usr/bin/env bash
printf 'BUGWARRIORRC=%s\nTASKRC=%s\nTASKDATA=%s\n' \
  "${BUGWARRIORRC:-}" "${TASKRC:-}" "${TASKDATA:-}" > "${CAPTURE_ENV}"
EOF
    chmod +x "${FAKE_BIN}/bugwarrior"
    export PATH="${FAKE_BIN}:${PATH}"
}

teardown() { rm -rf "${TEST_BASE}" "${FAKE_BIN}"; }

@test "ww issues pull passes the selected profile to Bugwarrior through supported Taskwarrior env" {
    cp "${REPO_ROOT}/bin/ww" "${TEST_BASE}/ww"
    cp -a "${REPO_ROOT}/lib" "${TEST_BASE}/lib"
    chmod +x "${TEST_BASE}/ww"
    export WW_BASE="${TEST_BASE}"

    run "${TEST_BASE}/ww" --profile issueprof issues pull --json
    assert_success
    run cat "${CAPTURE_ENV}"
    assert_output --partial "BUGWARRIORRC=${PROFILE_BASE}/.config/bugwarrior/bugwarriorrc"
    assert_output --partial "TASKRC=${PROFILE_BASE}/.taskrc"
    assert_output --partial "TASKDATA=${PROFILE_BASE}/.task"
    refute_output --partial "BUGWARRIOR_TASKRC"
}

@test "shell i pull passes scoped profile Taskwarrior environment to Bugwarrior" {
    export WW_BASE="${TEST_BASE}"
    source "${REPO_ROOT}/lib/shell-integration.sh"

    run i --profile issueprof pull --json
    assert_success
    run cat "${CAPTURE_ENV}"
    assert_output --partial "BUGWARRIORRC=${PROFILE_BASE}/.config/bugwarrior/bugwarriorrc"
    assert_output --partial "TASKRC=${PROFILE_BASE}/.taskrc"
    assert_output --partial "TASKDATA=${PROFILE_BASE}/.task"
}

@test "Bugwarrior detection uses its unique current GitHub fields" {
    source "${REPO_ROOT}/lib/taskwarrior-api.sh"
    source "${REPO_ROOT}/lib/bugwarrior-integration.sh"
    tw_get_task() { echo '{"githubnumber":42,"githubrepo":"owner/repo","githuburl":"https://github.com/owner/repo/issues/42"}'; }
    run is_bugwarrior_task task-uuid
    assert_success

    tw_get_task() { echo '{"githubissue":42,"githubrepo":"owner/repo","githuburl":"https://github.com/owner/repo/issues/42"}'; }
    run is_bugwarrior_task task-uuid
    assert_failure
}

@test "Bugwarrior repo filter normalizes owner/repo into names under selected namespace" {
    source "${REPO_ROOT}/lib/bugwarrior-integration.sh"
    run normalize_bugwarrior_github_repositories \
      "peers8862/workwarrior-issues-sync-test, peers8862/second-repo" peers8862
    assert_success
    assert_output "workwarrior-issues-sync-test,second-repo"

    run normalize_bugwarrior_github_repositories "other-owner/repo" peers8862
    assert_failure
    assert_output --partial "outside selected GitHub namespace"
}

@test "GitHub setup wizard writes owner-scoped one-way Bugwarrior options" {
    cat > "${FAKE_BIN}/gh" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
    chmod +x "${FAKE_BIN}/gh"
    export WARRIOR_PROFILE="issueprof"
    export WORKWARRIOR_BASE="${PROFILE_BASE}"
    local input="${BATS_TEST_TMPDIR}/wizard-input"
    printf '%s\n' \
      1 1 my_tasks peers8862 peers8862 dummy-token \
      peers8862/workwarrior-issues-sync-test '' n '' n '' 8 > "${input}"

    run env PATH="${FAKE_BIN}:${PATH}" bash \
      "${REPO_ROOT}/services/custom/configure-issues.sh" < "${input}"
    assert_success

    local config="${PROFILE_BASE}/.config/bugwarrior/bugwarriorrc"
    grep -Fqx 'github.username = peers8862' "${config}"
    grep -Fqx 'github.include_user_repos = True' "${config}"
    grep -Fqx 'github.include_user_issues = False' "${config}"
    grep -Fqx 'github.exclude_pull_requests = True' "${config}"
    grep -Fqx 'github.include_repos = workwarrior-issues-sync-test' "${config}"
}

@test "TaskWarrior field updates quote values containing spaces and operators" {
    export TASK_ARGS_FILE="${BATS_TEST_TMPDIR}/task-args"
    cat > "${FAKE_BIN}/task" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" > "${TASK_ARGS_FILE}"
EOF
    chmod +x "${FAKE_BIN}/task"
    source "${REPO_ROOT}/lib/taskwarrior-api.sh"

    run tw_update_task task-uuid description "Integration Test - Pull"
    assert_success
    run cat "${TASK_ARGS_FILE}"
    assert_output --partial "description:'Integration Test - Pull'"
}
