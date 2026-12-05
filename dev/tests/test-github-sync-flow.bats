#!/usr/bin/env bats
# Black-box flow tests for GitHub/Taskwarrior field mapping and failure handling.

load 'test_helper/bats-support/load'
load 'test_helper/bats-assert/load'

setup() {
    export REPO_ROOT="${BATS_TEST_DIRNAME}/../.."
    export WORKWARRIOR_BASE="${BATS_TEST_TMPDIR}/profile"
    mkdir -p "${WORKWARRIOR_BASE}/.task/github-sync"
    export UPDATE_LOG="${BATS_TEST_TMPDIR}/updates.log"
    export STATE_LOG="${BATS_TEST_TMPDIR}/state.log"
    export _MOCK_BIN="${BATS_TEST_TMPDIR}/bin"
    mkdir -p "${_MOCK_BIN}"
    export PATH="${_MOCK_BIN}:${PATH}"

    source "${REPO_ROOT}/lib/core-utils.sh"
    source "${REPO_ROOT}/lib/field-mapper.sh"
    source "${REPO_ROOT}/lib/sync-pull.sh"
    source "${REPO_ROOT}/lib/sync-bidirectional.sh"

    # The production sync modules source their adapters; reapply these mocks
    # after loading them so the tests never invoke a real task/gh command.
    tw_get_task() {
        echo '{"uuid":"task-uuid","description":"Old title","status":"pending","priority":"L","tags":["PENDING","local","old"],"annotations":[],"modified":"20261120T120000Z"}'
    }
    tw_update_task() {
        printf 'field\t%s\t%s\n' "$2" "$3" >> "${UPDATE_LOG}"
        [[ "${FAIL_FIELD:-}" != "$2" ]]
    }
    tw_update_task_fields() {
        printf 'tags\t%s\n' "$*" >> "${UPDATE_LOG}"
        [[ "${FAIL_FIELD:-}" != tags ]]
    }
    tw_has_uda() { return 0; }
    tw_get_field() { echo ""; }
    get_sync_state() { return 1; }
    sync_comments_to_annotations() { return "${FAIL_COMMENTS:-0}"; }
    save_sync_state() { printf '%s\n' "$*" > "${STATE_LOG}"; return "${FAIL_SAVE:-0}"; }
    log_warning() { echo "$*" >&2; }
}

teardown() {
    rm -rf "${WORKWARRIOR_BASE}" "${_MOCK_BIN}"
}

tw_get_task() {
    echo '{"uuid":"task-uuid","description":"Old title","status":"pending","priority":"L","tags":["PENDING","local","old"],"annotations":[],"modified":"20261120T120000Z"}'
}

tw_update_task() {
    printf 'field\t%s\t%s\n' "$2" "$3" >> "${UPDATE_LOG}"
    [[ "${FAIL_FIELD:-}" != "$2" ]]
}

tw_update_task_fields() {
    printf 'tags\t%s\n' "$*" >> "${UPDATE_LOG}"
    [[ "${FAIL_FIELD:-}" != tags ]]
}
tw_has_uda() { return 0; }

tw_get_field() { echo ""; }
get_sync_state() { return 1; }
sync_comments_to_annotations() { return "${FAIL_COMMENTS:-0}"; }
save_sync_state() { printf '%s\n' "$*" > "${STATE_LOG}"; return "${FAIL_SAVE:-0}"; }
log_warning() { echo "$*" >&2; }

@test "label pull separates tags from mapped UDAs and keeps system tags" {
    local mapped tags
    mapped=$(map_labels_to_udas '["Type:Bug","phase:review","priority:high","docs","sync:off"]')
    assert_equal '{"type":"Bug","phase":"review","scope":"","stack":""}' "${mapped}"

    tags=$(map_labels_to_tags '["Type:Bug","priority:high","docs","sync:off"]')
    assert_equal '["docs"]' "${tags}"
    assert_equal '[]' "$(map_labels_to_tags '[]')"
    assert_equal '["needs_review"]' "$(map_labels_to_tags '["needs-review"]')"
    assert_equal 'needs-review' "$(map_tags_to_labels '["needs_review"]')"
}

@test "conflict timestamps compare TaskWarrior compact time with GitHub ISO time" {
    run compare_timestamps "20261121T041628Z" "2026-11-21T04:16:23Z"
    assert_success
    assert_output "task_newer"
}

@test "conflict timestamps compare fractional seconds and timezone offsets exactly" {
    run compare_timestamps "2026-11-21T04:16:23.500000+00:00" "2026-11-20T23:16:23.400000-05:00"
    assert_success
    assert_output "task_newer"
}

@test "invalid conflict timestamp fails without selecting a winner" {
    run resolve_conflict_last_write_wins task-uuid \
      '{"modified":"not-a-time"}' '{"updatedAt":"2026-11-21T04:16:23Z"}'
    assert_failure
    assert_output --partial "Failed to parse timestamps"
}

@test "task change detector catches a mapped UDA-only edit" {
    local current last
    current='{"description":"same","status":"pending","priority":"M","tags":[],"annotations":[],"goals":"new goal"}'
    last='{"description":"same","status":"pending","priority":"M","tags":[],"annotation_count":0,"mapped_udas":{"goals":"old goal"}}'
    run detect_task_changes task-uuid "${current}" "${last}"
    assert_success
    assert_output --partial '"mapped_udas"'
}

@test "GitHub change detector catches a metadata-block-only edit" {
    local current_body last_body current last
    current_body=$(serialize_udas_to_body_block '{"goals":"new goal"}')
    last_body=$(serialize_udas_to_body_block '{"goals":"old goal"}')
    current=$(jq -cn --arg body "${current_body}" '{title:"same",state:"OPEN",stateReason:"",labels:[],comments:[],body:$body}')
    last=$(jq -cn --arg body "${last_body}" '{title:"same",state:"OPEN",labels:[],comment_count:0,mapped_udas:{goals:"old goal"}}')
    run detect_github_changes 9 "${current}" "${last}"
    assert_success
    assert_output --partial '"mapped_udas"'
}

@test "GitHub change detector notices a changed close reason" {
    run detect_github_changes 9 \
      '{"title":"same","state":"CLOSED","stateReason":"NOT_PLANNED","labels":[],"comments":[]}' \
      '{"title":"same","state":"CLOSED","state_reason":"COMPLETED","labels":[],"comment_count":0}'
    assert_success
    assert_output --partial '"state_reason"'
}

@test "conflict caller stops when timestamp resolution fails" {
    local mapping_fp
    mapping_fp=$(uda_map_fingerprint)
    get_sync_state() { jq -cn --arg fp "${mapping_fp}" '{github_issue:"9",github_repo:"owner/repo",sync_metadata:{mapping_fingerprint:$fp},last_task_state:{},last_github_state:{}}'; }
    tw_get_task() { echo '{"uuid":"task-uuid","description":"task","modified":"invalid"}'; }
    github_get_issue() { echo '{"number":9,"title":"issue","state":"OPEN","updatedAt":"also-invalid"}'; }
    detect_task_changes() { return 0; }
    detect_github_changes() { return 0; }
    resolve_conflict_last_write_wins() { echo "parse failure" >&2; return 1; }

    run sync_task_bidirectional task-uuid
    assert_failure
    assert_output --partial "Conflict resolution failed"
    refute_output --partial "Unknown resolution"
    [ ! -f "${STATE_LOG}" ]
}

@test "sync stops before remote reads when saved mapping fingerprint is stale" {
    get_sync_state() {
        printf '{"github_issue":"9","github_repo":"owner/repo","sync_metadata":{"mapping_fingerprint":"old-map"},"last_task_state":{},"last_github_state":{}}'
    }
    tw_get_task() { touch "${BATS_TEST_TMPDIR}/task-read"; return 1; }
    run sync_task_bidirectional task-uuid
    assert_failure
    assert_output --partial "mapping baseline is missing or stale"
    [ ! -e "${BATS_TEST_TMPDIR}/task-read" ]
}

@test "direct push and pull refuse stale mapping state before reading either side" {
    local stale_state='{"sync_metadata":{"mapping_fingerprint":"stale"}}'
    local touched="${BATS_TEST_TMPDIR}/mapping-stale-read"
    get_sync_state() { echo "${stale_state}"; }
    tw_get_task() { touch "${touched}"; return 1; }
    github_get_issue() { touch "${touched}"; return 1; }

    run sync_push_task task-uuid 9 owner/repo
    assert_failure
    assert_output --partial "mapping baseline is missing or stale"
    [ ! -e "${touched}" ]

    run sync_pull_issue task-uuid 9 owner/repo
    assert_failure
    assert_output --partial "mapping baseline is missing or stale"
    [ ! -e "${touched}" ]
}

@test "metadata block round-trips quotes, backslashes, and newlines as valid YAML JSON" {
    local task_data block body parsed expected
    task_data=$(jq -cn --arg goals $'line one\nline "two" \\ end' --arg notes '' \
      '{goals:$goals,deliverables:"",risks:"",notes:$notes}')
    block=$(serialize_udas_to_body_block "${task_data}")
    body=$'ordinary issue text\n\n'"${block}"$'\n\nfooter stays'
    parsed=$(parse_body_block_to_udas "${body}")
    expected=$(jq -cn --arg goals $'line one\nline "two" \\ end' \
      '{goals:$goals,deliverables:"",risks:"",notes:""}')
    assert_equal "${expected}" "${parsed}"
    [[ "${body}" == *"ordinary issue text"* ]]
    [[ "${body}" == *"footer stays"* ]]
}

@test "metadata block parser ignores unconfigured UDA keys" {
    local body parsed
    body=$'<!-- ww-metadata -->\n```yaml\n{"goals":"ok","githubsync":"enabled"}\n```\n<!-- /ww-metadata -->'
    parsed=$(parse_body_block_to_udas "${body}")
    assert_equal '{"goals":"ok"}' "${parsed}"
}

@test "body update changes only the marked block and preserves prose" {
    cat > "${_MOCK_BIN}/gh" <<'EOF'
#!/usr/bin/env bash
if [[ "$1" == auth ]]; then exit 0; fi
printf '%s\n' "$@" > "$GH_ARGS_LOG"
EOF
    chmod +x "${_MOCK_BIN}/gh"
    export GH_ARGS_LOG="${BATS_TEST_TMPDIR}/gh-args.log"
    source "${REPO_ROOT}/lib/github-api.sh"

    local old body
    old=$'before\n<!-- ww-metadata -->\n```yaml\n{\"goals\":\"old\"}\n```\n<!-- /ww-metadata -->\nafter'
    body=$(serialize_udas_to_body_block '{"goals":"new"}')
    run github_update_issue_body owner/repo 9 "${body}" "${old}"
    assert_success
    run cat "${GH_ARGS_LOG}"
    assert_output --partial "before"
    assert_output --partial '"goals":"new"'
    assert_output --partial "after"
    refute_output --partial '"goals":"old"'
}

@test "pull applies labels and body metadata without removing system tags" {
    local block
    block=$(serialize_udas_to_body_block '{"goals":"from github"}')
    export MOCK_ISSUE
    MOCK_ISSUE=$(jq -cn --arg body "before\n${block}\nafter" \
      '{number:9,title:"New title",body:$body,state:"OPEN",stateReason:"",labels:[{name:"priority:high"},{name:"Type:Bug"},{name:"docs"}],comments:[],createdAt:"",closedAt:"",url:"https://github.com/owner/repo/issues/9",author:{login:"user"}}')
    github_get_issue() { echo "${MOCK_ISSUE}"; }

    run sync_pull_issue task-uuid 9 owner/repo
    assert_success
    run cat "${UPDATE_LOG}"
    assert_output --partial $'tags\ttask-uuid -local -old +docs'
    assert_output --partial $'field\ttype\tBug'
    assert_output --partial $'field\tgoals\tfrom github'
    assert_output --partial $'field\tstatus\tpending'
    assert [ -f "${STATE_LOG}" ]
}

@test "pull skips label mapped UDAs absent from the active TaskWarrior profile" {
    export MOCK_ISSUE='{"number":9,"title":"Valid title","body":"","state":"OPEN","labels":[{"name":"docs"}],"comments":[],"createdAt":"","closedAt":"","url":"https://github.com/owner/repo/issues/9","author":{"login":"user"}}'
    github_get_issue() { echo "${MOCK_ISSUE}"; }
    tw_has_uda() { return 1; }

    run sync_pull_issue task-uuid 9 owner/repo
    assert_success
    run cat "${UPDATE_LOG}"
    refute_output --partial $'field\ttype\t'
    assert_output --partial $'field\tdescription\tValid title'
}

@test "pull maps NOT_PLANNED GitHub closure to deleted" {
    export MOCK_ISSUE='{"number":9,"title":"Cancelled","body":"","state":"CLOSED","stateReason":"NOT_PLANNED","labels":[],"comments":[],"createdAt":"","closedAt":"","url":"https://github.com/owner/repo/issues/9","author":{"login":"user"}}'
    github_get_issue() { echo "${MOCK_ISSUE}"; }

    run sync_pull_issue task-uuid 9 owner/repo
    assert_success
    run cat "${UPDATE_LOG}"
    assert_output --partial $'field\tstatus\tdeleted'
}

@test "pull failure leaves sync baseline unchanged" {
    export FAIL_FIELD=priority
    export MOCK_ISSUE='{"number":9,"title":"New title","body":"","state":"OPEN","stateReason":"","labels":[],"comments":[],"createdAt":"","closedAt":"","url":"https://github.com/owner/repo/issues/9","author":{"login":"user"}}'
    github_get_issue() { echo "${MOCK_ISSUE}"; }

    run sync_pull_issue task-uuid 9 owner/repo
    assert_failure
    assert [ ! -f "${STATE_LOG}" ]
}

@test "sync all returns failure when any task fails and runs each task once" {
    get_all_synced_tasks() { printf 'task-one\ntask-two\n'; }
    sync_task_bidirectional() {
        printf 'run:%s\n' "$1" >> "${UPDATE_LOG}"
        [[ "$1" != task-two ]]
    }

    run sync_all_tasks
    assert_failure
    run cat "${UPDATE_LOG}"
    assert_output $'run:task-one\nrun:task-two'
}

@test "unchanged fields still save refreshed annotation sync state" {
    local mapping_fp mock_sync_state
    mapping_fp=$(uda_map_fingerprint)
    mock_sync_state=$(jq -cn --arg fp "${mapping_fp}" '{github_issue:"9",github_repo:"owner/repo",sync_metadata:{mapping_fingerprint:$fp},last_task_state:{},last_github_state:{}}')
    get_sync_state() { echo "${mock_sync_state}"; }
    github_get_issue() {
        echo '{"number":9,"title":"Old title","body":"","state":"OPEN","labels":[],"comments":[],"repository":{"nameWithOwner":"owner/repo"}}'
    }
    detect_task_changes() { return 1; }
    detect_github_changes() { return 1; }
    sync_annotations_bidirectional() { echo "$*" > "${BATS_TEST_TMPDIR}/annotation-call.log"; }
    tw_get_task() { echo '{"uuid":"task-uuid","description":"Old title","status":"pending","priority":"L","tags":[],"annotations":[]}'; }
    save_sync_state() { echo "$*" > "${STATE_LOG}"; }

    run sync_task_bidirectional task-uuid
    assert_success
    [ -f "${BATS_TEST_TMPDIR}/annotation-call.log" ]
    [ -f "${STATE_LOG}" ]
}

@test "push and pull annotation helpers propagate write failures" {
    source "${REPO_ROOT}/lib/annotation-sync.sh"
    detect_new_annotations() { echo '[{"description":"new"}]'; }
    get_sync_state() { echo '{"last_task_state":{"annotation_count":0}}'; }
    github_get_issue() { echo '{"comments":[]}'; }
    github_add_comment() { return 1; }

    run sync_annotations_to_comments task-uuid 9 owner/repo
    assert_failure
}

@test "annotation retry recognizes comments posted before a later partial failure" {
    export MOCK_COMMENT_BODIES='[]'
    export FAIL_SECOND_COMMENT=1
    export COMMENT_POSTS=0
    local output rc=0

    get_sync_state() {
        echo '{"last_task_state":{"annotation_count":0},"last_github_state":{"comment_count":0}}'
    }
    detect_new_annotations() {
        echo '[{"entry":"20261120T120001Z","description":"First annotation"},{"entry":"20261120T120002Z","description":"Second annotation"}]'
    }
    github_get_issue() {
        jq -cn --argjson comments "${MOCK_COMMENT_BODIES}" '{comments:$comments}'
    }
    github_add_comment() {
        local body="$3"
        if [[ "${body}" == *"Second annotation"* && "${FAIL_SECOND_COMMENT}" == 1 ]]; then
            FAIL_SECOND_COMMENT=0
            return 1
        fi
        COMMENT_POSTS=$((COMMENT_POSTS + 1))
        MOCK_COMMENT_BODIES=$(echo "${MOCK_COMMENT_BODIES}" | jq -c --arg body "${body}" '. + [{body:$body}]')
    }

    sync_annotations_to_comments task-uuid 9 owner/repo >"${BATS_TEST_TMPDIR}/annotation-first.log" 2>&1 || rc=$?
    assert_equal 1 "${rc}"

    rc=0
    sync_annotations_to_comments task-uuid 9 owner/repo >"${BATS_TEST_TMPDIR}/annotation-retry.log" 2>&1 || rc=$?
    assert_equal 0 "${rc}"
    assert_equal 2 "${COMMENT_POSTS}"

    local first_count second_count
    first_count=$(echo "${MOCK_COMMENT_BODIES}" | jq '[.[] | select(.body | contains("First annotation"))] | length')
    second_count=$(echo "${MOCK_COMMENT_BODIES}" | jq '[.[] | select(.body | contains("Second annotation"))] | length')
    assert_equal 1 "${first_count}"
    assert_equal 1 "${second_count}"
}

@test "comment retry recognizes annotations written before a later partial failure" {
    source "${REPO_ROOT}/lib/annotation-sync.sh"
    export SYNCED_COMMENT_IDS='[]'
    export TASK_ANNOTATIONS='[]'
    export FAIL_SECOND_ANNOTATION=1
    export ANNOTATION_WRITES=0
    local output rc=0

    get_sync_state() {
        jq -cn --argjson ids "${SYNCED_COMMENT_IDS}" \
          '{last_github_state:{comment_count:0},sync_metadata:{synced_comments:$ids}}'
    }
    detect_new_comments() {
        echo '[{"id":"comment-1","body":"First remote comment","author":{"login":"alice"}},{"id":"comment-2","body":"Second remote comment","author":{"login":"bob"}}]'
    }
    tw_add_annotation() {
        local text="$2"
        if [[ "${text}" == *"Second remote comment"* && "${FAIL_SECOND_ANNOTATION}" == 1 ]]; then
            FAIL_SECOND_ANNOTATION=0
            return 1
        fi
        ANNOTATION_WRITES=$((ANNOTATION_WRITES + 1))
        TASK_ANNOTATIONS=$(echo "${TASK_ANNOTATIONS}" | jq -c --arg text "${text}" '. + [$text]')
    }
    record_synced_comment_id() {
        SYNCED_COMMENT_IDS=$(echo "${SYNCED_COMMENT_IDS}" | jq -c --arg id "$2" '(. + [$id]) | unique')
    }

    sync_comments_to_annotations task-uuid 9 owner/repo >"${BATS_TEST_TMPDIR}/comment-first.log" 2>&1 || rc=$?
    assert_equal 1 "${rc}"

    rc=0
    sync_comments_to_annotations task-uuid 9 owner/repo >"${BATS_TEST_TMPDIR}/comment-retry.log" 2>&1 || rc=$?
    assert_equal 0 "${rc}"
    assert_equal 2 "${ANNOTATION_WRITES}"

    local first_count second_count
    first_count=$(echo "${TASK_ANNOTATIONS}" | jq '[.[] | select(contains("First remote comment"))] | length')
    second_count=$(echo "${TASK_ANNOTATIONS}" | jq '[.[] | select(contains("Second remote comment"))] | length')
    assert_equal 1 "${first_count}"
    assert_equal 1 "${second_count}"
}

@test "comment migration seeds legacy count baseline then syncs by stable IDs" {
    source "${REPO_ROOT}/lib/annotation-sync.sh"
    export SYNCED_COMMENT_IDS='[]'
    export TASK_ANNOTATIONS='[]'
    export ANNOTATION_WRITES=0

    get_sync_state() {
        jq -cn --argjson ids "${SYNCED_COMMENT_IDS}" \
          '{last_github_state:{comment_count:2},sync_metadata:{synced_comments:$ids}}'
    }
    github_list_issue_comments() {
        echo '[{"databaseId":10,"body":"old one","author":{"login":"alice"}},{"databaseId":11,"body":"old two","author":{"login":"bob"}},{"databaseId":12,"body":"new three","author":{"login":"carol"}}]'
    }
    tw_add_annotation() {
        ANNOTATION_WRITES=$((ANNOTATION_WRITES + 1))
        TASK_ANNOTATIONS=$(echo "${TASK_ANNOTATIONS}" | jq -c --arg text "$2" '. + [$text]')
    }
    record_synced_comment_id() {
        SYNCED_COMMENT_IDS=$(echo "${SYNCED_COMMENT_IDS}" | jq -c --arg id "$2" '(. + [$id]) | unique')
    }

    local rc=0
    sync_comments_to_annotations task-uuid 9 owner/repo >"${BATS_TEST_TMPDIR}/comment-migration.log" 2>&1 || rc=$?
    assert_equal 0 "${rc}"
    assert_equal 1 "${ANNOTATION_WRITES}"
    assert_equal '["10","11","12"]' "$(echo "${SYNCED_COMMENT_IDS}" | jq -cS 'sort')"
    assert_equal 1 "$(echo "${TASK_ANNOTATIONS}" | jq '[.[] | select(contains("new three"))] | length')"
    assert_equal 0 "$(echo "${TASK_ANNOTATIONS}" | jq '[.[] | select(contains("old one") or contains("old two"))] | length')"
}

@test "comment migration preserves 100-comment baseline across paginated history" {
    source "${REPO_ROOT}/lib/annotation-sync.sh"
    export SYNCED_COMMENT_IDS='[]'
    export TASK_ANNOTATIONS='[]'
    export ANNOTATION_WRITES=0

    get_sync_state() {
        jq -cn --argjson ids "${SYNCED_COMMENT_IDS}" \
          '{last_github_state:{comment_count:100},sync_metadata:{synced_comments:$ids}}'
    }
    github_list_issue_comments() {
        jq -cn '[range(1;103) as $id | {databaseId:$id,body:("comment " + ($id|tostring)),author:{login:"alice"}}]'
    }
    tw_add_annotation() {
        ANNOTATION_WRITES=$((ANNOTATION_WRITES + 1))
        TASK_ANNOTATIONS=$(echo "${TASK_ANNOTATIONS}" | jq -c --arg text "$2" '. + [$text]')
    }
    record_synced_comment_id() {
        SYNCED_COMMENT_IDS=$(echo "${SYNCED_COMMENT_IDS}" | jq -c --arg id "$2" '(. + [$id]) | unique')
    }

    local rc=0
    sync_comments_to_annotations task-uuid 9 owner/repo >"${BATS_TEST_TMPDIR}/comment-migration-large.log" 2>&1 || rc=$?
    assert_equal 0 "${rc}"
    assert_equal 2 "${ANNOTATION_WRITES}"
    assert_equal 102 "$(echo "${SYNCED_COMMENT_IDS}" | jq 'length')"
    assert_equal 0 "$(echo "${TASK_ANNOTATIONS}" | jq '[.[] | select(contains("comment 1 ") or contains("comment 100 "))] | length')"
    assert_equal 1 "$(echo "${TASK_ANNOTATIONS}" | jq '[.[] | select(contains("comment 101"))] | length')"
    assert_equal 1 "$(echo "${TASK_ANNOTATIONS}" | jq '[.[] | select(contains("comment 102"))] | length')"
}
