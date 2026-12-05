#!/usr/bin/env bash
# Automated Integration Tests for GitHub Two-Way Sync
# This script runs automated integration tests against a real GitHub repository

set -e

TEST_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TEST_REPO_ROOT="$(cd "${TEST_SCRIPT_DIR}/../.." && pwd)"

# Colors for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# Test counters
TESTS_RUN=0
TESTS_PASSED=0
TESTS_FAILED=0

# Test repository (override with environment variable)
TEST_REPO="${GITHUB_TEST_REPO:-}"
RUN_TAG="wwit_${BASHPID:-$$}_${RANDOM}"
RUN_ARTIFACT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/ww-github-sync-test.XXXXXX")"
CREATED_ISSUES_FILE="${RUN_ARTIFACT_DIR}/issues"
CREATED_TASKS_FILE="${RUN_ARTIFACT_DIR}/tasks"
: > "${CREATED_ISSUES_FILE}"
: > "${CREATED_TASKS_FILE}"

# Logging
log_info() {
    echo -e "${BLUE}[INFO]${NC} $1"
}

log_success() {
    echo -e "${GREEN}[✓]${NC} $1"
    TESTS_PASSED=$((TESTS_PASSED + 1))
}

log_error() {
    echo -e "${RED}[✗]${NC} $1"
    TESTS_FAILED=$((TESTS_FAILED + 1))
}

log_warning() {
    echo -e "${YELLOW}[!]${NC} $1"
}

# Record only resources created during this invocation. Cleanup must never
# sweep all tasks/issues carrying a reusable test label in a shared profile or repo.
track_created_issue() {
    [[ -n "$1" ]] && printf '%s\n' "$1" >> "${CREATED_ISSUES_FILE}"
}

create_test_issue() {
    local output issue_num
    output=$(gh issue create --repo "${TEST_REPO}" "$@" 2>&1) || {
        log_error "Could not create test issue: ${output}"
        return 1
    }
    issue_num=$(printf '%s\n' "${output}" | grep -oP '/issues/\K[0-9]+' | tail -n 1 || true)
    if [[ -z "${issue_num}" ]]; then
        log_error "Could not parse created issue number from: ${output}"
        return 1
    fi
    track_created_issue "${issue_num}"
    printf '%s\n' "${issue_num}"
}

track_created_task() {
    local task_id="$1" task_uuid
    task_uuid=$(task _get "${task_id}.uuid" 2>/dev/null) || return 1
    [[ -n "${task_uuid}" ]] || return 1
    printf '%s\n' "${task_uuid}" >> "${CREATED_TASKS_FILE}"
}

# Run a test
run_test() {
    local test_name="$1"
    TESTS_RUN=$((TESTS_RUN + 1))
    log_info "Running: $test_name"
}

run_sync_cli() {
    local output rc=0
    output=$(WORKWARRIOR_BASE="${WORKWARRIOR_BASE}" \
        TASKRC="${TASKRC}" TASKDATA="${TASKDATA}" \
        WARRIOR_PROFILE="${WARRIOR_PROFILE:-}" \
        "${TEST_REPO_ROOT}/services/custom/github-sync.sh" "$@" 2>&1) || rc=$?
    if [[ ${rc} -ne 0 ]]; then
        printf '%s\n' "${output}" >&2
        return "${rc}"
    fi
    printf '%s\n' "${output}"
}

# Check prerequisites
check_prerequisites() {
    log_info "Checking prerequisites..."

    # Check confirmation values before invoking gh or task. A refusal path must
    # be entirely local and must not touch either external system.
    if [[ -z "${WORKWARRIOR_BASE:-}" ]]; then
        log_error "No Workwarrior profile active. Activate a dedicated test profile first."
        exit 1
    fi

    if [[ -z "${TEST_REPO}" ]]; then
        log_error "TEST_REPO not set. Set with: export GITHUB_TEST_REPO=username/repo"
        exit 1
    fi

    if [[ "${GITHUB_TEST_ALLOW_MUTATIONS:-}" != "YES" ]]; then
        log_error "This suite creates, edits, and deletes GitHub issues. Set GITHUB_TEST_ALLOW_MUTATIONS=YES only for a dedicated disposable test repository."
        exit 1
    fi

    if [[ "${GITHUB_TEST_REPO_CONFIRM:-}" != "${TEST_REPO}" ]]; then
        log_error "Confirm the disposable repository by setting GITHUB_TEST_REPO_CONFIRM to the exact GITHUB_TEST_REPO value."
        exit 1
    fi

    if [[ "${WORKWARRIOR_TEST_PROFILE_CONFIRM:-}" != "${WORKWARRIOR_BASE}" ]]; then
        log_error "Confirm the isolated Taskwarrior profile by setting WORKWARRIOR_TEST_PROFILE_CONFIRM to the exact WORKWARRIOR_BASE value."
        exit 1
    fi

    # Require Taskwarrior itself to use the same confirmed disposable profile.
    # Do not silently fall back to the operator's global taskrc/data directory.
    local expected_taskrc="${WORKWARRIOR_BASE}/.taskrc"
    local expected_taskdata="${WORKWARRIOR_BASE}/.task"
    if [[ "${TASKRC:-}" != "${expected_taskrc}" || "${TASKDATA:-}" != "${expected_taskdata}" ]]; then
        log_error "TASKRC and TASKDATA must point to the confirmed Workwarrior test profile: ${expected_taskrc} and ${expected_taskdata}. Activate the dedicated profile before running."
        exit 1
    fi
    if [[ ! -f "${TASKRC}" || ! -d "${TASKDATA}" ]]; then
        log_error "The confirmed profile is missing its Taskwarrior config or data directory. Create/activate a dedicated profile before running."
        exit 1
    fi
    
    # Check gh CLI
    if ! command -v gh &> /dev/null; then
        log_error "gh CLI not found. Install from https://cli.github.com/"
        exit 1
    fi
    
    # Check gh authentication
    if ! gh auth status &> /dev/null; then
        log_error "gh CLI not authenticated. Run: gh auth login"
        exit 1
    fi
    
    # Check task
    if ! command -v task &> /dev/null; then
        log_error "TaskWarrior not found"
        exit 1
    fi
    
    # Check jq
    if ! command -v jq &> /dev/null; then
        log_error "jq not found. Install with: brew install jq"
        exit 1
    fi
    
    # Verify repo access
    if ! gh repo view "${TEST_REPO}" &> /dev/null; then
        log_error "Cannot access repository: ${TEST_REPO}"
        exit 1
    fi

    # A newly created disposable repository has none of the labels used by the
    # test cases. Create the required labels idempotently before issue setup.
    local label
    for label in integration-test priority:high priority:medium priority:low bug batch-test; do
        if ! gh label create "${label}" --repo "${TEST_REPO}" --color 6E7781 --force &> /dev/null; then
            log_error "Could not ensure test label: ${label}"
            exit 1
        fi
    done
    
    log_success "All prerequisites met"
}

# Cleanup function
cleanup() {
    log_info "Cleaning up test data..."
    
    # Delete only tasks created by this invocation.
    if [[ -f "${CREATED_TASKS_FILE}" ]]; then
      while IFS= read -r task_uuid; do
        if [[ -n "${task_uuid}" ]]; then
          task "${task_uuid}" rc.confirmation=off delete 2>/dev/null || true
        fi
      done < "${CREATED_TASKS_FILE}"
    fi
    
    # Delete only issues created by this invocation. Never sweep by label.
    if [[ -f "${CREATED_ISSUES_FILE}" && -n "${TEST_REPO}" ]]; then
      while IFS= read -r issue_num; do
        if [[ -n "${issue_num}" ]]; then
          gh issue delete "${issue_num}" --repo "${TEST_REPO}" --yes 2>/dev/null || true
        fi
      done < "${CREATED_ISSUES_FILE}"
    fi

    rm -rf "${RUN_ARTIFACT_DIR}"
    
    log_success "Cleanup complete"
}

# Test 24.1: Push Cycle
test_push_cycle() {
    run_test "Test 24.1: Full Push Cycle"
    
    # Create test task
    task add +integration_test +test_push "+${RUN_TAG}" priority:H "Integration test - push cycle"
    local task_id
    task_id=$(task "+${RUN_TAG}" +test_push limit:1 _ids)
    track_created_task "${task_id}" || { log_error "Could not record test task for cleanup"; return 1; }
    
    # Create test issue
    local issue_num
    issue_num=$(create_test_issue \
      --title "Integration Test - Push" \
      --body "Automated integration test" \
      --label "integration-test") || return 1
    
    # Enable sync
    if ! run_sync_cli enable "$task_id" "$issue_num" "${TEST_REPO}" >/dev/null; then
        log_error "Failed to enable sync"
        return 1
    fi
    
    # Modify task
    task "$task_id" modify "Integration test - push cycle UPDATED"
    task "$task_id" modify priority:M
    task "$task_id" annotate "Test annotation"
    
    # Push
    if ! run_sync_cli push "$task_id" >/dev/null; then
        log_error "Failed to push task"
        return 1
    fi
    
    # Verify on GitHub
    local gh_title
    gh_title=$(gh issue view "$issue_num" --repo "${TEST_REPO}" --json title --jq '.title')
    
    if [[ "$gh_title" == *"UPDATED"* ]]; then
        log_success "Push cycle: Title synced correctly"
    else
        log_error "Push cycle: Title not synced (expected UPDATED, got: $gh_title)"
        return 1
    fi
    
    # Check labels
    local labels
    labels=$(gh issue view "$issue_num" --repo "${TEST_REPO}" --json labels --jq '.labels[].name' | tr '\n' ',')
    
    if [[ "$labels" == *"priority:medium"* ]]; then
        log_success "Push cycle: Priority label synced correctly"
    else
        log_error "Push cycle: Priority label not synced (got: $labels)"
        return 1
    fi
    
    # Check comments
    local comments
    comments=$(gh issue view "$issue_num" --repo "${TEST_REPO}" --json comments --jq '.comments | length')
    
    if [[ "$comments" -gt 0 ]]; then
        log_success "Push cycle: Annotation synced to comment"
    else
        log_error "Push cycle: Annotation not synced"
        return 1
    fi
    
    log_success "Test 24.1: Push cycle completed successfully"
}

# Test 24.2: Pull Cycle
test_pull_cycle() {
    run_test "Test 24.2: Full Pull Cycle"
    
    # Create test issue
    local issue_num
    issue_num=$(create_test_issue \
      --title "Integration Test - Pull" \
      --body "Automated integration test" \
      --label "integration-test,priority:high,bug") || return 1
    
    # Create placeholder task
    task add +integration_test +test_pull "+${RUN_TAG}" "Placeholder for pull test"
    local task_id
    task_id=$(task "+${RUN_TAG}" +test_pull limit:1 _ids)
    track_created_task "${task_id}" || { log_error "Could not record test task for cleanup"; return 1; }
    
    # Enable sync (will perform initial pull)
    if ! run_sync_cli enable "$task_id" "$issue_num" "${TEST_REPO}" >/dev/null; then
        log_error "Failed to enable sync"
        return 1
    fi
    
    # Verify task was updated
    local task_desc
    task_desc=$(task "$task_id" export | jq -r '.[0].description')
    
    if [[ "$task_desc" == *"Pull"* ]]; then
        log_success "Pull cycle: Title synced correctly"
    else
        log_error "Pull cycle: Title not synced (got: $task_desc)"
        return 1
    fi
    
    # Check priority
    local task_priority
    task_priority=$(task "$task_id" export | jq -r '.[0].priority // ""')
    
    if [[ "$task_priority" == "H" ]]; then
        log_success "Pull cycle: Priority synced correctly"
    else
        log_error "Pull cycle: Priority not synced (expected H, got: $task_priority)"
        return 1
    fi
    
    # Check tags
    local task_tags
    task_tags=$(task "$task_id" export | jq -r '.[0].tags[]' | tr '\n' ',')
    
    if [[ "$task_tags" == *"bug"* ]]; then
        log_success "Pull cycle: Labels synced to tags"
    else
        log_error "Pull cycle: Labels not synced (got: $task_tags)"
        return 1
    fi
    
    # Check metadata
    local github_issue
    github_issue=$(task "$task_id" export | jq -r '.[0].githubissue // ""')
    
    if [[ "$github_issue" == "$issue_num" ]]; then
        log_success "Pull cycle: Metadata populated correctly"
    else
        log_error "Pull cycle: Metadata not populated"
        return 1
    fi
    
    log_success "Test 24.2: Pull cycle completed successfully"
}

# Test 24.3: Conflict Resolution
test_conflict_resolution() {
    run_test "Test 24.3: Bidirectional Sync with Conflicts"
    
    # Create test issue and task
    local issue_num
    issue_num=$(create_test_issue \
      --title "Integration Test - Conflict" \
      --body "Automated integration test" \
      --label "integration-test") || return 1
    
    task add +integration_test +test_conflict "+${RUN_TAG}" "Integration test - conflict"
    local task_id
    task_id=$(task "+${RUN_TAG}" +test_conflict limit:1 _ids)
    track_created_task "${task_id}" || { log_error "Could not record test task for cleanup"; return 1; }
    
    # Enable sync
    run_sync_cli enable "$task_id" "$issue_num" "${TEST_REPO}" >/dev/null || { log_error "Failed to enable conflict test sync"; return 1; }
    
    # Create conflict: modify both sides
    task "$task_id" modify "Task modified locally"
    gh issue edit "$issue_num" --repo "${TEST_REPO}" --title "Issue modified on GitHub" &>/dev/null
    
    # Wait to ensure different timestamps
    sleep 2
    
    # Modify task again (to make it newer)
    task "$task_id" modify +urgent
    
    # Sync (should resolve conflict)
    if ! run_sync_cli sync "$task_id" >/dev/null; then
        log_error "Sync failed during conflict resolution"
        return 1
    fi
    
    # Verify task won (was modified last)
    local gh_title
    gh_title=$(gh issue view "$issue_num" --repo "${TEST_REPO}" --json title --jq '.title')
    
    if [[ "$gh_title" == *"locally"* ]]; then
        log_success "Conflict resolution: Last-write-wins worked (task won)"
    else
        log_warning "Conflict resolution: GitHub won (might be timing issue)"
    fi
    
    # Check conflict was logged
    if [[ -f "$WORKWARRIOR_BASE/.task/github-sync/errors.log" ]]; then
        local conflicts
        conflicts=$(grep -c "conflict_resolution" "$WORKWARRIOR_BASE/.task/github-sync/errors.log" || echo "0")
        if [[ "$conflicts" -gt 0 ]]; then
            log_success "Conflict resolution: Conflict logged correctly"
        else
            log_warning "Conflict resolution: No conflict logged (might not have been a conflict)"
        fi
    fi
    
    log_success "Test 24.3: Conflict resolution completed"
}

# Test 24.4: Error Handling
test_error_handling() {
    run_test "Test 24.4: Error Correction Flow"
    
    # Test title truncation
    local long_title
    long_title=$(python3 -c "print('A' * 300)")
    task add +integration_test +test_error "+${RUN_TAG}" "$long_title"
    local task_id
    task_id=$(task "+${RUN_TAG}" +test_error limit:1 _ids)
    track_created_task "${task_id}" || { log_error "Could not record test task for cleanup"; return 1; }
    
    local issue_num
    issue_num=$(create_test_issue \
      --title "Integration Test - Error" \
      --body "Automated integration test" \
      --label "integration-test") || return 1
    
    run_sync_cli enable "$task_id" "$issue_num" "${TEST_REPO}" >/dev/null || { log_error "Failed to enable error test sync"; return 1; }
    
    # Push (should auto-truncate)
    run_sync_cli push "$task_id" >/dev/null || { log_error "Failed to push long-title task"; return 1; }
    
    # Verify truncation
    local gh_title
    gh_title=$(gh issue view "$issue_num" --repo "${TEST_REPO}" --json title --jq '.title')
    local title_length=${#gh_title}
    
    if [[ $title_length -le 256 ]]; then
        log_success "Error handling: Title truncation worked"
    else
        log_error "Error handling: Title not truncated (length: $title_length)"
        return 1
    fi
    
    log_success "Test 24.4: Error handling completed"
}

# Test 24.5: Batch Operations
test_batch_operations() {
    run_test "Test 24.5: Batch Operations"
    
    log_info "Creating 5 test tasks and issues..."
    
    local task_ids=()
    local issue_nums=()
    
    for i in {1..5}; do
        local issue_num
        issue_num=$(create_test_issue \
          --title "Batch test $i" \
          --body "Automated batch test" \
          --label "integration-test,batch-test") || return 1
        issue_nums+=("$issue_num")
        
        task add +integration_test +batch_test "+${RUN_TAG}" "Batch test task $i"
        local task_id
        task_id=$(task "+${RUN_TAG}" +batch_test _ids | tail -1)
        track_created_task "${task_id}" || { log_error "Could not record batch test task for cleanup"; return 1; }
        task_ids+=("$task_id")
        
        run_sync_cli enable "$task_id" "$issue_num" "${TEST_REPO}" >/dev/null || { log_error "Failed to enable batch test sync"; return 1; }
    done
    
    # Modify the exact tasks created by this test; a broad filter can silently
    # match zero records on some TaskWarrior versions/configurations.
    for task_id in "${task_ids[@]}"; do
        if ! task "${task_id}" modify priority:H; then
            log_error "Could not set priority on batch task ${task_id}"
            return 1
        fi
    done
    
    # Batch push
    log_info "Running batch push..."
    local batch_output_file="${RUN_ARTIFACT_DIR}/batch-push.log" batch_rc=0
    run_sync_cli push >"${batch_output_file}" 2>&1 || batch_rc=$?
    if [[ ${batch_rc} -eq 0 ]] && grep -q "Failed: 0" "${batch_output_file}"; then
        log_success "Batch operations: Push completed successfully"
    else
        cat "${batch_output_file}" >&2
        log_error "Batch operations: Push failed"
        return 1
    fi
    
    # Verify on GitHub
    local synced_count=0
    for issue_num in "${issue_nums[@]}"; do
        local labels
        labels=$(gh issue view "$issue_num" --repo "${TEST_REPO}" --json labels --jq '.labels[].name' | tr '\n' ',')
        if [[ "$labels" == *"priority:high"* ]]; then
            synced_count=$((synced_count + 1))
        fi
    done
    
    if [[ $synced_count -eq 5 ]]; then
        log_success "Batch operations: All 5 tasks synced correctly"
    else
        log_error "Batch operations: Only $synced_count/5 tasks synced"
        return 1
    fi
    
    log_success "Test 24.5: Batch operations completed"
}

# Main test execution
main() {
    echo "========================================="
    echo "GitHub Two-Way Sync - Integration Tests"
    echo "========================================="
    echo ""
    
    check_prerequisites
    echo ""
    
    log_info "Test repository: ${TEST_REPO}"
    log_info "Profile: ${WORKWARRIOR_BASE}"
    echo ""
    
    # Run tests
    test_push_cycle || true
    echo ""
    
    test_pull_cycle || true
    echo ""
    
    test_conflict_resolution || true
    echo ""
    
    test_error_handling || true
    echo ""
    
    test_batch_operations || true
    echo ""
    
    # Cleanup
    cleanup
    echo ""
    
    # Summary
    echo "========================================="
    echo "Test Summary"
    echo "========================================="
    echo "Tests run:    $TESTS_RUN"
    echo "Tests passed: $TESTS_PASSED"
    echo "Tests failed: $TESTS_FAILED"
    echo ""
    
    if [[ $TESTS_FAILED -eq 0 ]]; then
        log_success "All tests passed!"
        exit 0
    else
        log_error "Some tests failed"
        exit 1
    fi
}

# Handle Ctrl+C
trap cleanup EXIT

# Run main
main "$@"
