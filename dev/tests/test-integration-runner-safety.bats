#!/usr/bin/env bats
# Refusal path for the live GitHub integration runner must be side-effect free.

load 'test_helper/bats-support/load'
load 'test_helper/bats-assert/load'

setup() {
    export REPO_ROOT="${BATS_TEST_DIRNAME}/../.."
    export MOCK_BIN="${BATS_TEST_TMPDIR}/mock-bin"
    export COMMAND_LOG="${BATS_TEST_TMPDIR}/external-commands.log"
    mkdir -p "${MOCK_BIN}"

    for cmd in gh task; do
        cat > "${MOCK_BIN}/${cmd}" <<'EOF'
#!/usr/bin/env bash
/usr/bin/touch "${COMMAND_LOG}"
exit 99
EOF
        chmod +x "${MOCK_BIN}/${cmd}"
    done
}

@test "integration runner refuses without mutation opt-in before gh or task access" {
    run /usr/bin/env \
      "PATH=${MOCK_BIN}:${PATH}" \
      "COMMAND_LOG=${COMMAND_LOG}" \
      "WORKWARRIOR_BASE=${BATS_TEST_TMPDIR}/profile" \
      "GITHUB_TEST_REPO=example/dedicated-test" \
      "GITHUB_TEST_REPO_CONFIRM=example/dedicated-test" \
      "WORKWARRIOR_TEST_PROFILE_CONFIRM=${BATS_TEST_TMPDIR}/profile" \
      /bin/bash "${REPO_ROOT}/dev/tests/run-integration-tests.sh"

    assert_failure
    assert_output --partial "GITHUB_TEST_ALLOW_MUTATIONS=YES"
    [ ! -f "${COMMAND_LOG}" ]
}

@test "integration runner refuses unless Taskwarrior paths match the confirmed profile" {
    run /usr/bin/env \
      "PATH=${MOCK_BIN}:${PATH}" \
      "COMMAND_LOG=${COMMAND_LOG}" \
      "WORKWARRIOR_BASE=${BATS_TEST_TMPDIR}/profile" \
      "GITHUB_TEST_REPO=example/dedicated-test" \
      "GITHUB_TEST_REPO_CONFIRM=example/dedicated-test" \
      "GITHUB_TEST_ALLOW_MUTATIONS=YES" \
      "WORKWARRIOR_TEST_PROFILE_CONFIRM=${BATS_TEST_TMPDIR}/profile" \
      "TASKRC=${BATS_TEST_TMPDIR}/other/.taskrc" \
      "TASKDATA=${BATS_TEST_TMPDIR}/other/.task" \
      /bin/bash "${REPO_ROOT}/dev/tests/run-integration-tests.sh"

    assert_failure
    assert_output --partial "TASKRC and TASKDATA must point to the confirmed Workwarrior test profile"
    [ ! -f "${COMMAND_LOG}" ]
}
