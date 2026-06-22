#!/usr/bin/env bash
# copilot-agent-helpers.sh — Assign / unassign Copilot via gh @copilot (same as manual UI).

COPILOT_AGENT_BOT="${COPILOT_AGENT_BOT:-copilot-swe-agent[bot]}"
AGENT_STARTUP_RETRY_MAX="${AGENT_STARTUP_RETRY_MAX:-3}"
AGENT_REASSIGN_DELAY_SECONDS="${AGENT_REASSIGN_DELAY_SECONDS:-10}"
AGENT_ERROR_CHECK_INTERVAL="${AGENT_ERROR_CHECK_INTERVAL:-10}"

COPILOT_LAST_ASSIGN_EPOCH="${COPILOT_LAST_ASSIGN_EPOCH:-0}"
COPILOT_STARTUP_RETRIES="${COPILOT_STARTUP_RETRIES:-0}"
COPILOT_HANDLED_ERROR_IDS="${COPILOT_HANDLED_ERROR_IDS:-}"
COPILOT_STARTUP_GAVE_UP="${COPILOT_STARTUP_GAVE_UP:-0}"

[[ -n "${GH_TOKEN:-}" ]] && export GH_TOKEN

_copilot_log() { echo "copilot-agent: $*" >&2; }

_copilot_error_already_handled() {
  [[ " ${COPILOT_HANDLED_ERROR_IDS} " == *" $1 "* ]]
}

_copilot_mark_error_handled() {
  _copilot_error_already_handled "$1" && return 0
  COPILOT_HANDLED_ERROR_IDS="${COPILOT_HANDLED_ERROR_IDS} $1"
}

_copilot_mark_all_startup_errors_handled() {
  local repo="$1" issue_number="$2" id
  while IFS= read -r id; do
    [[ -n "${id}" ]] && _copilot_mark_error_handled "${id}"
  done < <(_copilot_list_startup_error_ids "${repo}" "${issue_number}")
}

_copilot_list_startup_error_ids() {
  local repo="$1" issue_number="$2"
  gh api "repos/${repo}/issues/${issue_number}/comments" --paginate \
    --jq '.[] | select(.body | test("encountered an error|unable to start working on this issue|Please try again later"; "i")) | (.id | tostring)' \
    2>/dev/null || true
}

copilot_agent_find_unhandled_startup_error() {
  local repo="$1" issue_number="$2"
  local id

  [[ "${COPILOT_STARTUP_GAVE_UP}" = "1" ]] && return 1

  while IFS= read -r id; do
    [[ -z "${id}" || "${id}" = "null" ]] && continue
    _copilot_error_already_handled "${id}" && continue
    echo "${id}"
    return 0
  done < <(_copilot_list_startup_error_ids "${repo}" "${issue_number}")

  return 1
}

copilot_agent_begin_session() {
  local repo="$1" issue_number="$2" reused="${3:-false}"
  COPILOT_STARTUP_RETRIES=0
  COPILOT_STARTUP_GAVE_UP=0
  COPILOT_HANDLED_ERROR_IDS=""
  COPILOT_LAST_ASSIGN_EPOCH=0
  if [[ "${reused}" = "true" ]]; then
    _copilot_log "reused issue #${issue_number} — ignoring old startup-error comments"
    _copilot_mark_all_startup_errors_handled "${repo}" "${issue_number}"
  fi
}

copilot_agent_is_assigned() {
  local repo="$1" issue_number="$2"
  gh issue view "${issue_number}" --repo "${repo}" --json assignees \
    --jq '.assignees[].login | ascii_downcase' 2>/dev/null \
    | grep -qiE '^copilot$|copilot-swe-agent'
}

# PR linked to this issue (timeline / cross-reference), not any random open Copilot PR.
copilot_agent_find_pr_for_issue() {
  local repo="$1" issue_number="$2" base_branch="$3"
  local pr

  pr=$(gh api "repos/${repo}/issues/${issue_number}/timeline" --paginate \
    --jq '[.[] | select(.source.issue.pull_request.url != null) | .source.issue.number] | last // empty' \
    2>/dev/null || true)
  [[ -n "${pr}" && "${pr}" != "null" ]] && { echo "${pr}"; return 0; }

  pr=$(gh pr list --repo "${repo}" --state open --base "${base_branch}" \
    --search "copilot linked:issue-${issue_number}" --json number \
    --jq '.[0].number // empty' 2>/dev/null || true)
  [[ -n "${pr}" && "${pr}" != "null" ]] && echo "${pr}"
}

copilot_agent_find_open_pr() {
  local repo="$1" base_branch="$2" issue_number="${3:-}"
  local pr

  if [[ -n "${issue_number}" ]]; then
    pr=$(copilot_agent_find_pr_for_issue "${repo}" "${issue_number}" "${base_branch}")
    [[ -n "${pr}" ]] && { echo "${pr}"; return 0; }
  fi

  gh api "repos/${repo}/pulls?state=open&base=${base_branch}&per_page=30" \
    --jq '[.[] | select(.user.login | test("copilot"; "i"))] | .[0].number // empty' \
    2>/dev/null || true
}

copilot_agent_assign() {
  local repo="$1" issue_number="$2" base_branch="$3"

  _copilot_log "assign: gh issue edit --add-assignee @copilot"
  if gh issue edit "${issue_number}" --repo "${repo}" --add-assignee "@copilot" \
    >/tmp/cop_assign.out 2>/tmp/cop_assign.err; then
    COPILOT_LAST_ASSIGN_EPOCH=$(date +%s)
    echo "200-gh"
    return 0
  fi

  _copilot_log "gh assign failed — REST fallback (base=${base_branch})"
  local http_status
  http_status=$(curl -s -o /tmp/cop_assign.json -w "%{http_code}" \
    -X POST "https://api.github.com/repos/${repo}/issues/${issue_number}/assignees" \
    -H "Accept: application/vnd.github+json" \
    -H "Authorization: Bearer ${GH_TOKEN}" \
    -H "X-GitHub-Api-Version: 2022-11-28" \
    -H "Content-Type: application/json" \
    -d "{\"assignees\":[\"${COPILOT_AGENT_BOT}\"],\"agent_assignment\":{\"target_repo\":\"${repo}\",\"base_branch\":\"${base_branch}\",\"custom_instructions\":\"\",\"custom_agent\":\"\",\"model\":\"\"}}")
  [[ "${http_status}" =~ ^2 ]] && COPILOT_LAST_ASSIGN_EPOCH=$(date +%s)
  echo "${http_status}"
  [[ "${http_status}" =~ ^2 ]]
}

copilot_agent_assign_if_needed() {
  local repo="$1" issue_number="$2" base_branch="$3"
  local pr
  pr=$(copilot_agent_find_pr_for_issue "${repo}" "${issue_number}" "${base_branch}")
  if [[ -n "${pr}" ]]; then
    _copilot_log "issue #${issue_number} already has PR #${pr} — skip assign"
    echo "skipped-pr-${pr}"
    return 0
  fi
  copilot_agent_assign "${repo}" "${issue_number}" "${base_branch}"
}

copilot_agent_unassign() {
  local repo="$1" issue_number="$2"
  _copilot_log "unassign: gh issue edit --remove-assignee @copilot"
  if gh issue edit "${issue_number}" --repo "${repo}" --remove-assignee "@copilot" \
    >/tmp/cop_unassign.out 2>/tmp/cop_unassign.err; then
    echo "200"
    return 0
  fi
  echo "000"
  return 1
}

copilot_agent_give_up_startup_recovery() {
  local repo="$1" issue_number="$2" base_branch="$3"
  [[ "${COPILOT_STARTUP_GAVE_UP}" = "1" ]] && return 0
  COPILOT_STARTUP_GAVE_UP=1
  _copilot_mark_all_startup_errors_handled "${repo}" "${issue_number}"
  _copilot_log "auto-recovery finished (${COPILOT_STARTUP_RETRIES} attempts) — poll for PR only, will not touch assignees"
  echo "::warning::copilot-agent: stopped auto-recovery on #${issue_number}."
}

copilot_agent_try_recover_startup_error() {
  local repo="$1" issue_number="$2" base_branch="$3"
  local error_id unassign_http assign_http pr

  [[ "${COPILOT_STARTUP_GAVE_UP}" = "1" ]] && return 1

  pr=$(copilot_agent_find_pr_for_issue "${repo}" "${issue_number}" "${base_branch}")
  if [[ -n "${pr}" ]]; then
    _copilot_log "PR #${pr} linked to issue — stop recovery"
    COPILOT_STARTUP_GAVE_UP=1
    return 0
  fi

  if [[ "${COPILOT_STARTUP_RETRIES}" -ge "${AGENT_STARTUP_RETRY_MAX}" ]]; then
    copilot_agent_give_up_startup_recovery "${repo}" "${issue_number}" "${base_branch}"
    return 1
  fi

  error_id=$(copilot_agent_find_unhandled_startup_error "${repo}" "${issue_number}" || true)
  [[ -z "${error_id}" ]] && return 1

  _copilot_log "startup error comment ${error_id} — unassign then reassign (attempt $((COPILOT_STARTUP_RETRIES + 1))/${AGENT_STARTUP_RETRY_MAX})"
  sleep "${AGENT_REASSIGN_DELAY_SECONDS}"

  unassign_http=$(copilot_agent_unassign "${repo}" "${issue_number}" || true)
  _copilot_log "unassign HTTP ${unassign_http:-000}"
  [[ ! "${unassign_http}" =~ ^2 ]] && return 1

  sleep "${AGENT_REASSIGN_DELAY_SECONDS}"

  assign_http=$(copilot_agent_assign "${repo}" "${issue_number}" "${base_branch}" || true)
  _copilot_log "reassign ${assign_http:-000}"

  COPILOT_STARTUP_RETRIES=$(( COPILOT_STARTUP_RETRIES + 1 ))
  _copilot_mark_error_handled "${error_id}"

  [[ "${COPILOT_STARTUP_RETRIES}" -ge "${AGENT_STARTUP_RETRY_MAX}" ]] \
    && copilot_agent_give_up_startup_recovery "${repo}" "${issue_number}" "${base_branch}"
  return 0
}

# Watch for errors; also called from PR poll loop until gave up.
copilot_agent_monitor_startup_errors() {
  local repo="$1" issue_number="$2" base_branch="$3"
  local max_wait="${4:-180}"
  local elapsed=0 pr error_id

  _copilot_log "watching #${issue_number} for startup errors (max ${max_wait}s)..."

  while [[ "${elapsed}" -lt "${max_wait}" ]] && [[ "${COPILOT_STARTUP_GAVE_UP}" != "1" ]]; do
    pr=$(copilot_agent_find_pr_for_issue "${repo}" "${issue_number}" "${base_branch}")
    [[ -n "${pr}" ]] && { _copilot_log "PR #${pr} linked — done watching"; return 0; }

    if copilot_agent_find_unhandled_startup_error "${repo}" "${issue_number}" >/dev/null; then
      copilot_agent_try_recover_startup_error "${repo}" "${issue_number}" "${base_branch}" || true
      [[ "${COPILOT_STARTUP_GAVE_UP}" = "1" ]] && return 0
    fi

    sleep "${AGENT_ERROR_CHECK_INTERVAL}"
    elapsed=$(( elapsed + AGENT_ERROR_CHECK_INTERVAL ))
  done
  return 0
}

# Quick check during PR polling (every 60s).
copilot_agent_maybe_recover() {
  local repo="$1" issue_number="$2" base_branch="$3"
  [[ "${COPILOT_STARTUP_GAVE_UP}" = "1" ]] && return 0
  copilot_agent_find_unhandled_startup_error "${repo}" "${issue_number}" >/dev/null \
    && copilot_agent_try_recover_startup_error "${repo}" "${issue_number}" "${base_branch}" || true
}
