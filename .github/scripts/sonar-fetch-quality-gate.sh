#!/usr/bin/env bash
# sonar-fetch-quality-gate.sh — Wait for this scan's CE task, then fetch gate + issues.
#
# Waits using report-task.txt (ceTaskUrl) from sonarqube-scan-action — the same approach as
# SonarSource/sonarqube-quality-gate-action. Avoids /api/ce/component, which often stays PENDING
# on branch analyses (Community Edition) and does not target the current run's task.
#
# Pipeline gate (quality_gate output): OK only when open issue count is 0; otherwise FAILED.
#
# Required env: SONAR_TOKEN, SONAR_HOST_URL, PROJECT_KEY
# Optional: SCAN_BRANCH, GITHUB_OUTPUT, CE_POLL_TIMEOUT_SEC (default 900), REPORT_TASK_FILE
# Optional: GITHUB_OUTPUT — writes quality_gate, total, bugs, vulnerabilities, code_smells, hotspots

set -euo pipefail

if [[ -z "${SONAR_TOKEN:-}" || -z "${SONAR_HOST_URL:-}" || -z "${PROJECT_KEY:-}" ]]; then
  echo "::error::sonar-fetch-quality-gate: SONAR_TOKEN, SONAR_HOST_URL, PROJECT_KEY required." >&2
  exit 1
fi

SCAN_BRANCH="${SCAN_BRANCH:-}"
CE_POLL_TIMEOUT_SEC="${CE_POLL_TIMEOUT_SEC:-900}"
CE_POLL_INTERVAL_SEC="${CE_POLL_INTERVAL_SEC:-5}"
SONAR_HOST_URL="${SONAR_HOST_URL%/}"

_find_report_task() {
  if [[ -n "${REPORT_TASK_FILE:-}" && -f "${REPORT_TASK_FILE}" ]]; then
    echo "${REPORT_TASK_FILE}"
    return 0
  fi
  local candidate
  for candidate in \
    ".scannerwork/report-task.txt" \
    ".sonar/report-task.txt" \
    "build/sonar/report-task.txt" \
    "target/sonar/report-task.txt"; do
    if [[ -f "${candidate}" ]]; then
      echo "${candidate}"
      return 0
    fi
  done
  return 1
}

_ce_task_url_from_report() {
  local report="$1"
  local ce_task_url=""
  if grep -q '^ceTaskUrl=' "${report}"; then
    ce_task_url="${SONAR_HOST_URL}/api$(sed -n 's/^ceTaskUrl=.*api//p' "${report}")"
  else
    ce_task_url="$(sed -n 's/^ceTaskUrl=\(.*\)/\1/p' "${report}")"
  fi
  if [[ -z "${ce_task_url}" ]]; then
    echo "::error::sonar-fetch-quality-gate: ceTaskUrl missing in ${report}" >&2
    return 1
  fi
  printf '%s' "${ce_task_url}"
}

_wait_ce_task() {
  local ce_task_url="$1"
  local status="PENDING"
  local poll=0
  local end=$(( SECONDS + CE_POLL_TIMEOUT_SEC ))

  while :; do
    poll=$(( poll + 1 ))
    curl -sf -u "${SONAR_TOKEN}:" "${ce_task_url}" > /tmp/ce-task.json
    status="$(jq -r '.task.status // "PENDING"' /tmp/ce-task.json)"
    echo "sonar CE task poll ${poll} — ${status} (timeout ${CE_POLL_TIMEOUT_SEC}s)"

    case "${status}" in
      SUCCESS) return 0 ;;
      FAILED|CANCELED)
        echo "::error::sonar-fetch-quality-gate: CE task ${status} for ${PROJECT_KEY}"
        jq '.task | {status, errorMessage, errorType}' /tmp/ce-task.json 2>/dev/null || cat /tmp/ce-task.json
        return 1
        ;;
    esac

    if (( SECONDS >= end )); then
      echo "::error::sonar-fetch-quality-gate: CE task still ${status} after ${CE_POLL_TIMEOUT_SEC}s."
      return 1
    fi
    sleep "${CE_POLL_INTERVAL_SEC}"
  done
}

_fetch_json() {
  local url="$1"
  local out="$2"
  curl -sf -u "${SONAR_TOKEN}:" "${url}" > "${out}"
}

_qg_status() {
  jq -r '.projectStatus.status // "UNKNOWN"' /tmp/qg.json
}

# ── 1. Wait for this run's analysis (report-task.txt → ceTaskUrl) ─────────────
REPORT_TASK=""
if REPORT_TASK="$(_find_report_task)"; then
  echo "Using scan metadata: ${REPORT_TASK}"
  CE_TASK_URL="$(_ce_task_url_from_report "${REPORT_TASK}")"
  CE_TASK_ID="$(sed -n 's/^ceTaskId=\(.*\)/\1/p' "${REPORT_TASK}")"
  _wait_ce_task "${CE_TASK_URL}"
  ANALYSIS_ID="$(jq -r '.task.analysisId // empty' /tmp/ce-task.json)"
else
  echo "::warning::report-task.txt not found — falling back to /api/ce/component (less reliable for branch scans)."
  CE_TASK_ID=""
  ANALYSIS_ID=""
  status="PENDING"
  for i in $(seq 1 60); do
    status=$(curl -sf -u "${SONAR_TOKEN}:" \
      "${SONAR_HOST_URL}/api/ce/component?component=${PROJECT_KEY}${SCAN_BRANCH:+&branch=${SCAN_BRANCH}}" \
      | jq -r '.current.status // "PENDING"' 2>/dev/null || echo "PENDING")
    echo "sonar CE component poll $i/60 — ${status}"
    case "${status}" in
      SUCCESS) break ;;
      FAILED|CANCELED)
        echo "::error::sonar-fetch-quality-gate: CE component ${status}"
        exit 1
        ;;
    esac
    sleep 5
  done
  if [[ "${status}" != "SUCCESS" ]]; then
    echo "::error::sonar-fetch-quality-gate: CE component still ${status} after timeout."
    exit 1
  fi
fi

# ── 2. Quality gate — prefer analysisId from this task ───────────────────────
if [[ -n "${ANALYSIS_ID}" && "${ANALYSIS_ID}" != "null" ]]; then
  echo "Fetching quality gate for analysisId=${ANALYSIS_ID}"
  _fetch_json \
    "${SONAR_HOST_URL}/api/qualitygates/project_status?analysisId=${ANALYSIS_ID}" \
    /tmp/qg.json
else
  _fetch_json \
    "${SONAR_HOST_URL}/api/qualitygates/project_status?projectKey=${PROJECT_KEY}${SCAN_BRANCH:+&branch=${SCAN_BRANCH}}" \
    /tmp/qg.json
fi
QG_STATUS="$(_qg_status)"

if [[ "${QG_STATUS}" == "ERROR" || "${QG_STATUS}" == "UNKNOWN" ]]; then
  echo "::notice::Quality gate status=${QG_STATUS} with branch='${SCAN_BRANCH}' — retrying without branch."
  _fetch_json \
    "${SONAR_HOST_URL}/api/qualitygates/project_status?projectKey=${PROJECT_KEY}" \
    /tmp/qg.json
  QG_STATUS="$(_qg_status)"
fi

# ── 3. Open issues (branch first, then mainline) ───────────────────────────────
_fetch_json \
  "${SONAR_HOST_URL}/api/issues/search?componentKeys=${PROJECT_KEY}${SCAN_BRANCH:+&branch=${SCAN_BRANCH}}&statuses=OPEN&ps=500&s=SEVERITY&asc=false&facets=types" \
  /tmp/issues.json
if ! jq -e '.issues' /tmp/issues.json >/dev/null 2>&1; then
  _fetch_json \
    "${SONAR_HOST_URL}/api/issues/search?componentKeys=${PROJECT_KEY}&statuses=OPEN&ps=500&s=SEVERITY&asc=false&facets=types" \
    /tmp/issues.json
fi

TOTAL=$(jq '.total // 0' /tmp/issues.json)
# Prefer facet counts (accurate when total > page size); fall back to page slice.
BUGS=$(jq -r '(.facets[]? | select(.property=="types") | .values[]? | select(.val=="BUG") | .count) // empty' /tmp/issues.json | head -1)
VULNS=$(jq -r '(.facets[]? | select(.property=="types") | .values[]? | select(.val=="VULNERABILITY") | .count) // empty' /tmp/issues.json | head -1)
SMELLS=$(jq -r '(.facets[]? | select(.property=="types") | .values[]? | select(.val=="CODE_SMELL") | .count) // empty' /tmp/issues.json | head -1)
HOTSPOTS=$(jq -r '(.facets[]? | select(.property=="types") | .values[]? | select(.val=="SECURITY_HOTSPOT") | .count) // empty' /tmp/issues.json | head -1)
BUGS=${BUGS:-$(jq '[.issues[] | select(.type=="BUG")] | length' /tmp/issues.json)}
VULNS=${VULNS:-$(jq '[.issues[] | select(.type=="VULNERABILITY")] | length' /tmp/issues.json)}
SMELLS=${SMELLS:-$(jq '[.issues[] | select(.type=="CODE_SMELL")] | length' /tmp/issues.json)}
HOTSPOTS=${HOTSPOTS:-$(jq '[.issues[] | select(.type=="SECURITY_HOTSPOT")] | length' /tmp/issues.json)}

API_QG_STATUS="${QG_STATUS}"
if [[ "${TOTAL}" -gt 0 ]]; then
  QG_STATUS="FAILED"
  if [[ "${API_QG_STATUS}" == "OK" ]]; then
    echo "::notice::Sonar API quality gate was OK but ${TOTAL} open issue(s) exist — pipeline gate set to FAILED."
  fi
else
  QG_STATUS="OK"
  if [[ "${API_QG_STATUS}" == "ERROR" || "${API_QG_STATUS}" == "NONE" || "${API_QG_STATUS}" == "UNKNOWN" ]]; then
    echo "::notice::No open Sonar issues — pipeline gate OK (Sonar API gate status was ${API_QG_STATUS})."
  fi
fi

jq -n \
  --slurpfile qg /tmp/qg.json \
  --slurpfile issues /tmp/issues.json \
  --arg branch "${SCAN_BRANCH}" \
  --arg run "${GITHUB_RUN_NUMBER:-}" \
  --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  --arg qg_status "${QG_STATUS}" \
  --arg api_qg_status "${API_QG_STATUS}" \
  --arg analysis_id "${ANALYSIS_ID:-}" \
  --arg ce_task_id "${CE_TASK_ID:-}" \
  '{
     generatedAt: $ts,
     runNumber:   $run,
     scanBranch:  $branch,
     analysisId:  (if $analysis_id == "" then null else $analysis_id end),
     ceTaskId:    (if $ce_task_id == "" then null else $ce_task_id end),
     qualityGate: ($qg[0].projectStatus | .status = $qg_status | . + {apiStatus: $api_qg_status}),
     issues:      $issues[0]
   }' > sonar-raw.json

if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  {
    echo "quality_gate=${QG_STATUS}"
    echo "total=${TOTAL}"
    echo "bugs=${BUGS}"
    echo "vulnerabilities=${VULNS}"
    echo "code_smells=${SMELLS}"
    echo "hotspots=${HOTSPOTS}"
  } >> "${GITHUB_OUTPUT}"
fi

echo "SonarQube — Gate: ${QG_STATUS} | Issues: ${TOTAL} (bugs=${BUGS}, vulns=${VULNS})"
