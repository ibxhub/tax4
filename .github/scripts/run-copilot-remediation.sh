#!/usr/bin/env bash
# run-copilot-remediation.sh — Invoke the GitHub Copilot coding agent on a
# security-only remediation prompt and apply its suggested changes to the
# working tree.
#
# Called by copilot-security-remediation.yml as:
#   .github/scripts/run-copilot-remediation.sh "$REMEDIATION_PROMPT"
#
# Strategy:
#   1. Use the GitHub CLI extension `gh copilot suggest` to get code changes
#      from Copilot in explain/suggest mode (no interactive prompt).
#   2. If the Copilot CLI extension is not installed, fall back to the
#      Copilot Autofix REST API to create an issue with the prompt and
#      wait for Copilot to open a PR.
#
# Required env vars (passed in from copilot-security-remediation.yml):
#   GH_TOKEN or GITHUB_TOKEN   GitHub token with repo + issues write scope
#   GITHUB_REPOSITORY          owner/repo (auto-set in Actions)
#
# Optional env vars:
#   COPILOT_MODEL   Model hint passed to `gh copilot suggest` (default: gpt-4o)
#
# Exit codes:
#   0   Changes applied (working tree is dirty — caller commits them)
#   1   Fatal error — no changes could be obtained

set -euo pipefail

PROMPT="${1:-}"
if [[ -z "${PROMPT}" ]]; then
  echo "::error::run-copilot-remediation: remediation prompt is required as \$1." >&2
  exit 1
fi

REPO="${GITHUB_REPOSITORY:-}"
GH_TOKEN="${GH_TOKEN:-${GITHUB_TOKEN:-}}"
COPILOT_MODEL="${COPILOT_MODEL:-gpt-4o}"

echo "========================================================"
echo "  Copilot Security Remediation"
echo "========================================================"
echo "  Repo   : ${REPO}"
echo "  Model  : ${COPILOT_MODEL}"
echo "  Prompt : ${PROMPT:0:120}..."
echo "========================================================"

export GH_TOKEN

# ── Strategy 1: gh copilot suggest (non-interactive patch mode) ───────────────
if gh extension list 2>/dev/null | grep -q "gh-copilot"; then
  echo "run-copilot-remediation: gh copilot extension found — using suggest mode."

  # gh copilot suggest -t shell outputs shell commands / code changes to stdout.
  # We capture them, write to a patch file, and apply.
  PATCH_FILE=$(mktemp /tmp/copilot-patch-XXXXXX.sh)

  gh copilot suggest \
    --target shell \
    --model "${COPILOT_MODEL}" \
    "${PROMPT}" > "${PATCH_FILE}" 2>&1 || {
      echo "::warning::run-copilot-remediation: gh copilot suggest returned non-zero — inspect ${PATCH_FILE}."
    }

  echo "--- Copilot suggest output ---"
  cat "${PATCH_FILE}"
  echo "--- end ---"

  # Execute the suggestions (they typically contain sed/patch/file-write commands)
  if grep -qE '(sed |patch |cat >|tee |echo .* >|awk |python)' "${PATCH_FILE}"; then
    bash "${PATCH_FILE}" || echo "::warning::run-copilot-remediation: patch execution completed with warnings."
  else
    echo "run-copilot-remediation: no executable commands detected in suggest output — applying as git patch if possible."
    git apply "${PATCH_FILE}" 2>/dev/null || true
  fi

  rm -f "${PATCH_FILE}"
  exit 0
fi

# ── Strategy 2: create a GitHub Issue assigned to Copilot (fallback) ──────────
echo "run-copilot-remediation: gh copilot extension not installed — falling back to issue-based flow."

if [[ -z "${REPO}" ]] || [[ -z "${GH_TOKEN}" ]]; then
  echo "::error::run-copilot-remediation: GITHUB_REPOSITORY and GH_TOKEN are required for fallback." >&2
  exit 1
fi

BASE_BRANCH=$(git rev-parse --abbrev-ref HEAD 2>/dev/null || echo "main")
TIMESTAMP=$(date +%s)
ISSUE_TITLE="[Security Remediation] Automated fix request — run ${TIMESTAMP}"

BODY=$(cat <<ISSUE_BODY
## Security Remediation Request

This issue was created automatically by the security remediation workflow.

### Prompt

${PROMPT}

### Instructions

1. Apply the security fixes described in the prompt above.
2. Create a branch named \`copilot/security-remediation-${TIMESTAMP}\` from \`${BASE_BRANCH}\`.
3. Open a pull request targeting \`${BASE_BRANCH}\`.
4. Once complete, add a comment: \`issue fixed and ready for merge\`

<!-- remediation:timestamp=${TIMESTAMP} -->
ISSUE_BODY
)

echo "run-copilot-remediation: creating GitHub issue..."
ISSUE_URL=$(gh issue create \
  --repo "${REPO}" \
  --title "${ISSUE_TITLE}" \
  --body "${BODY}" \
  --label "security,automated-pr,copilot")

ISSUE_NUMBER=$(echo "${ISSUE_URL}" | grep -oE '[0-9]+$')
echo "run-copilot-remediation: issue #${ISSUE_NUMBER} created: ${ISSUE_URL}"

# Assign Copilot
HTTP=$(curl -s -o /tmp/cop_assign.json -w "%{http_code}" \
  -X POST \
  "https://api.github.com/repos/${REPO}/issues/${ISSUE_NUMBER}/assignees" \
  -H "Accept: application/vnd.github+json" \
  -H "Authorization: Bearer ${GH_TOKEN}" \
  -H "X-GitHub-Api-Version: 2022-11-28" \
  -H "Content-Type: application/json" \
  -d "{\"assignees\":[\"copilot-swe-agent[bot]\"],\"agent_assignment\":{\"target_repo\":\"${REPO}\",\"base_branch\":\"${BASE_BRANCH}\",\"custom_instructions\":\"\",\"custom_agent\":\"\",\"model\":\"\"}}")

if [[ "${HTTP}" =~ ^2 ]]; then
  echo "run-copilot-remediation: copilot-swe-agent[bot] assigned to #${ISSUE_NUMBER}."
else
  echo "::warning::run-copilot-remediation: Copilot assign HTTP ${HTTP}."
  cat /tmp/cop_assign.json || true
fi

# Poll for Copilot PR (up to 60 min)
echo "run-copilot-remediation: polling for Copilot PR targeting '${BASE_BRANCH}'..."
MAX_WAIT=3600
INTERVAL=60
ELAPSED=0
PR_NUMBER=""

while [[ "${ELAPSED}" -lt "${MAX_WAIT}" ]]; do
  PR_NUMBER=$(gh api "repos/${REPO}/pulls?state=open&base=${BASE_BRANCH}&per_page=20" \
    --jq '[.[] | select(.user.login | ascii_downcase | test("copilot"))] | .[0].number // empty' \
    2>/dev/null || true)

  if [[ -n "${PR_NUMBER}" ]] && [[ "${PR_NUMBER}" != "null" ]]; then
    echo "run-copilot-remediation: Copilot PR #${PR_NUMBER} found after ${ELAPSED}s."
    break
  fi

  echo "  no Copilot PR yet — ${ELAPSED}s elapsed..."
  sleep "${INTERVAL}"
  ELAPSED=$(( ELAPSED + INTERVAL ))
done

if [[ -z "${PR_NUMBER}" ]] || [[ "${PR_NUMBER}" = "null" ]]; then
  echo "::warning::run-copilot-remediation: no Copilot PR found within timeout — exiting without local changes."
  exit 0
fi

# Fetch PR diff and apply locally so the caller's diff check sees changes
echo "run-copilot-remediation: fetching PR #${PR_NUMBER} diff..."
DIFF_FILE=$(mktemp /tmp/copilot-pr-XXXXXX.diff)
gh pr diff "${PR_NUMBER}" --repo "${REPO}" > "${DIFF_FILE}" 2>/dev/null || true

if [[ -s "${DIFF_FILE}" ]]; then
  echo "run-copilot-remediation: applying PR diff locally..."
  git apply --3way "${DIFF_FILE}" 2>/dev/null || git apply "${DIFF_FILE}" || {
    echo "::warning::run-copilot-remediation: could not apply diff cleanly — manual review may be needed."
  }
else
  echo "run-copilot-remediation: PR diff is empty — Copilot may not have committed yet."
fi

rm -f "${DIFF_FILE}"
echo "run-copilot-remediation: done."