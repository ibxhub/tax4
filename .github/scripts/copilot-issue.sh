#!/usr/bin/env bash
# copilot-issue.sh — Create a GitHub issue, assign copilot-swe-agent[bot],
# poll for the resulting PR, and merge it.
#
# Required env vars:
#   GH_TOKEN        GitHub token with repo + issues scope (PAT preferred for Copilot assignment)
#   REPO            owner/repo  e.g. acme/my-app
#   ISSUE_TITLE     Title for the new GitHub issue
#   ISSUE_BODY      Full markdown body (can be multi-line)
#   ISSUE_LABELS    Comma-separated label names e.g. "sonarqube,copilot"
#   BASE_BRANCH     Branch Copilot should target with its PR
#
# Optional env vars:
#   SKIP_ASSIGN     Set to "true" to create the issue without assigning Copilot
#   SKIP_MERGE      Set to "true" to skip PR polling and merge
#   NORMALIZE_UPLOADED_HTML  When "true", rename root HTML to index.html on Copilot PR before merge
#   POLL_MAX_WAIT   Max seconds to wait for Copilot PR (default: 3600)
#   POLL_INTERVAL   Seconds between polls (default: 60)
#   AGENT_STARTUP_RETRY_MAX   Unassign/reassign attempts on agent startup errors (default: 3)
#   AGENT_ERROR_GRACE_SECONDS Seconds after assign before checking for startup errors (default: 45)
#   AGENT_REASSIGN_DELAY_SECONDS Pause between unassign and reassign (default: 10)
#   AGENT_STARTUP_MONITOR_SECONDS Active error watch after assign (default: 180)
#   AGENT_DEBUG               Set to "true" for verbose recovery logging
#
# Outputs written to $GITHUB_OUTPUT (when running inside GitHub Actions):
#   issue_number    Number of the created issue
#   issue_url       HTML URL of the issue
#   copilot_status  success | skipped-no-pat | skipped-no-issue | failed-http-NNN
#   pr_number       Number of the Copilot PR (if found)
#   pr_merged       true | false | auto-merge-queued
#
# Usage:
#   source or call as a step; env vars must be set beforehand.
#   Can also be invoked to only check/assign an existing issue:
#     EXISTING_ISSUE_NUMBER=42 .github/scripts/copilot-issue.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=copilot-agent-helpers.sh
source "${SCRIPT_DIR}/copilot-agent-helpers.sh"

POLL_MAX_WAIT="${POLL_MAX_WAIT:-400}"
POLL_INTERVAL="${POLL_INTERVAL:-60}"

_out() {
  local key="$1" val="$2"
  if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    echo "${key}=${val}" >> "${GITHUB_OUTPUT}"
  fi
  echo "  [output] ${key}=${val}"
  return 0
}

_summary() {
  if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    echo "$*" >> "${GITHUB_STEP_SUMMARY}"
  fi
  return 0
}

# ── Validate required vars ────────────────────────────────────────────────────
if [[ -z "${GH_TOKEN:-}" ]]; then
  echo "::warning::copilot-issue: GH_TOKEN not set — skipping."
  _out "copilot_status" "skipped-no-pat"
  exit 0
fi

if [[ -z "${REPO:-}" ]]; then
  echo "::error::copilot-issue: REPO is required (owner/repo)." >&2
  exit 1
fi

export GH_TOKEN

# ── Check for existing open issue (de-duplicate) ─────────────────────────────
EXISTING_ISSUE_NUMBER="${EXISTING_ISSUE_NUMBER:-}"
ISSUE_WAS_REUSED="${ISSUE_WAS_REUSED:-false}"
LABEL_FOR_SEARCH=$(echo "${ISSUE_LABELS:-}" | cut -d',' -f1)

if [[ -z "${EXISTING_ISSUE_NUMBER}" ]] && [[ -n "${LABEL_FOR_SEARCH}" ]]; then
  EXISTING_ISSUE_NUMBER=$(gh api \
    "repos/${REPO}/issues?state=open&labels=${LABEL_FOR_SEARCH}&per_page=5" \
    --jq '.[0].number // empty' 2>/dev/null || true)
fi

ISSUE_NUMBER=""
REUSED_EXISTING_ISSUE="${ISSUE_WAS_REUSED}"

if [[ -n "${EXISTING_ISSUE_NUMBER}" ]]; then
  ISSUE_NUMBER="${EXISTING_ISSUE_NUMBER}"
  ISSUE_URL="https://github.com/${REPO}/issues/${ISSUE_NUMBER}"
  echo "copilot-issue: existing open issue #${ISSUE_NUMBER} found — skipping creation."
  _out "issue_number" "${ISSUE_NUMBER}"
  _out "issue_url"    "${ISSUE_URL}"
else
  # ── Create new issue ─────────────────────────────────────────────────────
  if [[ -z "${ISSUE_TITLE:-}" ]]; then
    echo "::error::copilot-issue: ISSUE_TITLE is required to create a new issue." >&2
    exit 1
  fi

  # Write body to a temp file to avoid shell quoting issues with large bodies
  BODY_FILE=$(mktemp)
  printf '%s' "${ISSUE_BODY:-}" > "${BODY_FILE}"

  IFS=',' read -ra LABEL_ARRAY <<< "${ISSUE_LABELS:-automated}"
  LABEL_ARGS=()
  for L in "${LABEL_ARRAY[@]}"; do
    L=$(echo "$L" | xargs)
    [ -n "$L" ] && LABEL_ARGS+=("--label" "$L")
  done

  echo "copilot-issue: creating issue '${ISSUE_TITLE}'..."
  ISSUE_URL=$(gh issue create \
    --repo "${REPO}" \
    --title "${ISSUE_TITLE}" \
    --body-file "${BODY_FILE}" \
    "${LABEL_ARGS[@]}")
  rm -f "${BODY_FILE}"

  ISSUE_NUMBER=$(echo "${ISSUE_URL}" | grep -oE '[0-9]+$')
  echo "copilot-issue: issue #${ISSUE_NUMBER} created: ${ISSUE_URL}"
  _out "issue_number" "${ISSUE_NUMBER}"
  _out "issue_url"    "${ISSUE_URL}"
fi

# ── Assign Copilot agent ──────────────────────────────────────────────────────
if [[ "${SKIP_ASSIGN:-false}" = "true" ]]; then
  echo "copilot-issue: SKIP_ASSIGN=true — skipping Copilot assignment."
  _out "copilot_status" "skipped-assign"
else
  ASSIGN_BASE="${BASE_BRANCH:-main}"
  copilot_agent_begin_session "${REPO}" "${ISSUE_NUMBER}" "${REUSED_EXISTING_ISSUE}"

  echo "copilot-issue: assigning ${COPILOT_AGENT_BOT} to #${ISSUE_NUMBER} (base: ${ASSIGN_BASE})..."

  HTTP_STATUS=$(copilot_agent_assign_if_needed "${REPO}" "${ISSUE_NUMBER}" "${ASSIGN_BASE}" || true)

  echo "copilot-issue: assign HTTP ${HTTP_STATUS}"
  if [[ "${HTTP_STATUS}" =~ ^2 ]] || [[ "${HTTP_STATUS}" == skipped* ]]; then
    echo "copilot-issue: Copilot ready on #${ISSUE_NUMBER} (${HTTP_STATUS})."
    _out "copilot_status" "success"
  else
    echo "::warning::copilot-issue: Copilot assign HTTP ${HTTP_STATUS} — check Org → Copilot → Policies."
    cat /tmp/cop_assign.json >&2 || true
    _out "copilot_status" "failed-http-${HTTP_STATUS}"
  fi

  _summary "### Copilot Assignment"
  _summary "| Field | Value |"
  _summary "|-------|-------|"
  _summary "| Issue | [#${ISSUE_NUMBER}](https://github.com/${REPO}/issues/${ISSUE_NUMBER}) |"
  _summary "| Assign HTTP | ${HTTP_STATUS} |"
  _summary "| Startup error retries | up to ${AGENT_STARTUP_RETRY_MAX} unassign/reassign cycles |"

  if [[ "${HTTP_STATUS}" =~ ^2 ]] || [[ "${HTTP_STATUS}" == skipped* ]]; then
    PR_EARLY=$(copilot_agent_find_pr_for_issue "${REPO}" "${ISSUE_NUMBER}" "${ASSIGN_BASE}" || true)
    if [[ -n "${PR_EARLY}" ]]; then
      echo "copilot-issue: PR #${PR_EARLY} linked to issue — skipping startup monitor."
    else
      copilot_agent_monitor_startup_errors "${REPO}" "${ISSUE_NUMBER}" "${ASSIGN_BASE}" "${AGENT_STARTUP_MONITOR_SECONDS:-180}" || true
    fi
  fi
fi

# ── Poll for Copilot PR ───────────────────────────────────────────────────────
if [[ "${SKIP_MERGE:-false}" = "true" ]]; then
  echo "copilot-issue: SKIP_MERGE=true — skipping PR poll and merge."
  _out "pr_merged" "skipped"
  exit 0
fi

ASSIGN_BASE="${BASE_BRANCH:-main}"
echo "copilot-issue: polling for Copilot PR targeting '${ASSIGN_BASE}' (max ${POLL_MAX_WAIT}s)..."

ELAPSED=0
PR_NUMBER=""
LOGGED_GAVE_UP="false"

while [[ "${ELAPSED}" -lt "${POLL_MAX_WAIT}" ]]; do
  PR_NUMBER=$(copilot_agent_find_pr_for_issue "${REPO}" "${ISSUE_NUMBER}" "${ASSIGN_BASE}" || true)
  if [[ -z "${PR_NUMBER}" ]]; then
    PR_NUMBER=$(copilot_agent_find_open_pr "${REPO}" "${ASSIGN_BASE}" "${ISSUE_NUMBER}" || true)
  fi

  if [[ -n "${PR_NUMBER}" && "${PR_NUMBER}" != "null" ]]; then
    echo "copilot-issue: Copilot PR #${PR_NUMBER} found after ${ELAPSED}s."
    break
  fi

  copilot_agent_maybe_recover "${REPO}" "${ISSUE_NUMBER}" "${ASSIGN_BASE}" || true

  if [[ "${COPILOT_STARTUP_GAVE_UP}" = "1" ]] && [[ "${LOGGED_GAVE_UP}" != "true" ]]; then
    echo "  startup recovery exhausted — polling for PR only (no reassign)..."
    LOGGED_GAVE_UP="true"
  fi

  SLEEP_FOR="${POLL_INTERVAL}"
  echo "  no Copilot PR yet — ${ELAPSED}s elapsed, next check in ${SLEEP_FOR}s..."
  sleep "${SLEEP_FOR}"
  ELAPSED=$(( ELAPSED + SLEEP_FOR ))
done

if [[ -z "${PR_NUMBER}" ]] || [[ "${PR_NUMBER}" = "null" ]]; then
  echo "::warning::copilot-issue: no Copilot PR found within ${POLL_MAX_WAIT}s."
  _out "copilot_startup_gave_up" "$([[ "${COPILOT_STARTUP_GAVE_UP:-0}" = "1" ]] && echo true || echo false)"
  _out "pr_merged" "false"
  exit 0
fi

_out "pr_number" "${PR_NUMBER}"

# ── Wait for [WIP] to drop ────────────────────────────────────────────────────
SESSION_DONE="false"
echo "copilot-issue: polling PR #${PR_NUMBER} title until [WIP] removed..."
while [[ "${ELAPSED}" -lt "${POLL_MAX_WAIT}" ]]; do
  PR_TITLE=$(gh pr view "${PR_NUMBER}" --repo "${REPO}" --json title --jq '.title' 2>/dev/null || echo "")

  echo "  [${ELAPSED}s] title: ${PR_TITLE}"
  if [[ -n "${PR_TITLE}" ]] && ! echo "${PR_TITLE}" | grep -qi '\[WIP\]'; then
    echo "copilot-issue: PR is ready (no [WIP]) after ${ELAPSED}s."
    SESSION_DONE="true"
    break
  fi

  sleep "${POLL_INTERVAL}"
  ELAPSED=$(( ELAPSED + POLL_INTERVAL ))
done

[ "${SESSION_DONE}" != "true" ] && echo "::warning::copilot-issue: [WIP] still present after timeout — proceeding."

# ── Normalize uploaded-html-site: root HTML → index.html (before merge) ─────────
if [[ "${NORMALIZE_UPLOADED_HTML:-false}" = "true" ]]; then
  PR_HEAD=$(gh pr view "${PR_NUMBER}" --repo "${REPO}" --json headRefName --jq '.headRefName' 2>/dev/null || echo "")
  if [[ -n "${PR_HEAD}" ]]; then
    echo "copilot-issue: normalizing uploaded HTML on PR #${PR_NUMBER} branch ${PR_HEAD}..."
    git config user.email "github-actions[bot]@users.noreply.github.com"
    git config user.name "github-actions[bot]"
    git fetch origin "${PR_HEAD}"
    git checkout "${PR_HEAD}"
    chmod +x .github/scripts/normalize-uploaded-html-index.sh
    .github/scripts/normalize-uploaded-html-index.sh
    if [[ -n "$(git status --porcelain)" ]]; then
      git add -A
      git commit -m "chore(deploy): normalize uploaded HTML to index.html for S3/CloudFront"
      git push origin "HEAD:${PR_HEAD}"
      echo "copilot-issue: pushed index.html normalization to ${PR_HEAD}."
    else
      echo "copilot-issue: no HTML normalization changes needed."
    fi
  else
    echo "::warning::copilot-issue: could not resolve PR head branch — skipping HTML normalization."
  fi
fi

# ── Convert draft → merge ─────────────────────────────────────────────────────
IS_DRAFT=$(gh pr view "${PR_NUMBER}" --repo "${REPO}" --json isDraft --jq '.isDraft' 2>/dev/null || echo "false")
if [[ "${IS_DRAFT}" = "true" ]]; then
  echo "copilot-issue: marking PR #${PR_NUMBER} ready for review..."
  gh pr ready "${PR_NUMBER}" --repo "${REPO}"
  sleep 3
fi

echo "copilot-issue: merging PR #${PR_NUMBER}..."
if gh pr merge "${PR_NUMBER}" --repo "${REPO}" --squash --delete-branch; then
  echo "copilot-issue: PR #${PR_NUMBER} merged."
  _out "copilot_startup_gave_up" "$([[ "${COPILOT_STARTUP_GAVE_UP:-0}" = "1" ]] && echo true || echo false)"
  _out "pr_merged" "true"
else
  echo "copilot-issue: direct merge failed — enabling auto-merge..."
  gh pr merge "${PR_NUMBER}" --repo "${REPO}" --auto --squash --delete-branch || true
  _out "copilot_startup_gave_up" "$([[ "${COPILOT_STARTUP_GAVE_UP:-0}" = "1" ]] && echo true || echo false)"
  _out "pr_merged" "auto-merge-queued"
fi

_summary "### Copilot PR Merge"
_summary "| Field | Value |"
_summary "|-------|-------|"
_summary "| PR | [#${PR_NUMBER}](https://github.com/${REPO}/pull/${PR_NUMBER}) |"
_summary "| Base branch | \`${ASSIGN_BASE}\` |"
