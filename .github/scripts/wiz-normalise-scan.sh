#!/usr/bin/env bash
# wiz-normalise-scan.sh — Normalize wizcli dir scan JSON for combined security reports.
#
# Wiz can print Verdict: PASSED_BY_POLICY while still reporting library/license
# findings. Those findings are included in wiz-raw.json for user remediation even
# when the evaluated policy does not block the pipeline.
#
# Required env:
#   WIZ_SCAN_EXIT   wizcli exit code (0 = policy passed, non-zero = policy failed)
# Optional env:
#   GITHUB_OUTPUT   writes wiz_result, wiz_verdict, wiz_findings_total, wiz_requires_user_action
#
# Usage:
#   WIZ_SCAN_EXIT=0 .github/scripts/wiz-normalise-scan.sh [wiz-scan-out.json]
#
# Writes wiz-raw.json with:
#   pipelineResult  PASSED | PASSED_WITH_FINDINGS | FAILED | UNAVAILABLE
#   result          same as pipelineResult (legacy gate field)
#   verdict         e.g. PASSED_BY_POLICY
#   scan            full wizcli JSON output
#   findingsSummary counts by category / severity
#   requiresUserAction  true when findings exist but policy passed

set -euo pipefail

INPUT="${1:-wiz-scan-out.json}"
WIZ_SCAN_EXIT="${WIZ_SCAN_EXIT:-0}"

_write_unavailable() {
  jq -n \
    --argjson exit "${WIZ_SCAN_EXIT}" \
    '{
       pipelineResult: "UNAVAILABLE",
       result: "UNAVAILABLE",
       verdict: null,
       scanExitCode: $exit,
       policyPassed: false,
       failedPolicies: [],
       evaluatedPolicies: [],
       findingsSummary: {
         total: 0,
         libraries: { count: 0, bySeverity: {} },
         licenses: { count: 0, bySeverity: {} },
         secrets: { count: 0 }
       },
       requiresUserAction: false,
       scan: null
     }' > wiz-raw.json
}

if [[ ! -f "${INPUT}" ]]; then
  echo "::warning::wiz-normalise-scan: ${INPUT} not found — marking Wiz as UNAVAILABLE."
  _write_unavailable
else
  VERDICT=$(jq -r '.scanSummary.verdict // .verdict // "UNKNOWN"' "${INPUT}")
  FAILED_POLICIES_JSON=$(jq -c '.scanSummary.failedPolicies // .failedPolicies // []' "${INPUT}")
  EVALUATED_POLICIES_JSON=$(jq -c '.scanSummary.evaluatedPolicies // .evaluatedPolicies // []' "${INPUT}")

  LIBRARY_COUNT=$(jq '[.result.libraries // [] | .[] | .vulnerabilities // [] | .[]] | length' "${INPUT}")
  LIBRARY_BY_SEVERITY=$(jq -c '
    [.result.libraries // [] | .[] | .vulnerabilities // [] | .[]
      | (.severity // "UNKNOWN") | ascii_upcase]
    | group_by(.) | map({key: .[0], value: length}) | from_entries
  ' "${INPUT}")

  LICENSE_COUNT=$(jq '
    if (.result.licenseFindings | type) == "array" then .result.licenseFindings
    elif (.result.licenses | type) == "array" then .result.licenses
    elif (.result.softwareManagement | type) == "array" then .result.softwareManagement
    else [] end | length
  ' "${INPUT}")
  LICENSE_BY_SEVERITY=$(jq -c '
    (if (.result.licenseFindings | type) == "array" then .result.licenseFindings
     elif (.result.licenses | type) == "array" then .result.licenses
     elif (.result.softwareManagement | type) == "array" then .result.softwareManagement
     else [] end)
    | [.[] | (.severity // "UNKNOWN") | ascii_upcase]
    | group_by(.) | map({key: .[0], value: length}) | from_entries
  ' "${INPUT}")

  SECRET_COUNT=$(jq '[.result.secrets // [] | .[]] | length' "${INPUT}")
  FINDINGS_TOTAL=$((LIBRARY_COUNT + LICENSE_COUNT + SECRET_COUNT))

  VERDICT_UPPER=$(printf '%s' "${VERDICT}" | tr '[:lower:]' '[:upper:]')

  PIPELINE_RESULT="PASSED"
  if [[ "${WIZ_SCAN_EXIT}" -ne 0 ]]; then
    PIPELINE_RESULT="FAILED"
  elif [[ "$(jq -r 'length' <<< "${FAILED_POLICIES_JSON}")" -gt 0 ]]; then
    PIPELINE_RESULT="FAILED"
  elif [[ "${VERDICT_UPPER}" == *FAIL* ]]; then
    PIPELINE_RESULT="FAILED"
  elif [[ "${FINDINGS_TOTAL}" -gt 0 ]]; then
    PIPELINE_RESULT="PASSED_WITH_FINDINGS"
  fi

  POLICY_PASSED="false"
  if [[ "${WIZ_SCAN_EXIT}" -eq 0 ]] \
    && [[ "$(jq -r 'length' <<< "${FAILED_POLICIES_JSON}")" -eq 0 ]] \
    && [[ "${VERDICT_UPPER}" != *FAIL* ]]; then
    POLICY_PASSED="true"
  fi

  jq -n \
    --argjson exit "${WIZ_SCAN_EXIT}" \
    --arg verdict "${VERDICT}" \
    --arg pipeline_result "${PIPELINE_RESULT}" \
    --arg policy_passed "${POLICY_PASSED}" \
    --argjson failed_policies "${FAILED_POLICIES_JSON}" \
    --argjson evaluated_policies "${EVALUATED_POLICIES_JSON}" \
    --argjson library_count "${LIBRARY_COUNT}" \
    --argjson library_by_severity "${LIBRARY_BY_SEVERITY}" \
    --argjson license_count "${LICENSE_COUNT}" \
    --argjson license_by_severity "${LICENSE_BY_SEVERITY}" \
    --argjson secret_count "${SECRET_COUNT}" \
    --argjson findings_total "${FINDINGS_TOTAL}" \
    --slurpfile raw "${INPUT}" \
    '{
       pipelineResult: $pipeline_result,
       result: $pipeline_result,
       verdict: $verdict,
       scanExitCode: $exit,
       policyPassed: ($policy_passed == "true"),
       failedPolicies: $failed_policies,
       evaluatedPolicies: $evaluated_policies,
       findingsSummary: {
         total: $findings_total,
         libraries: { count: $library_count, bySeverity: $library_by_severity },
         licenses: { count: $license_count, bySeverity: $license_by_severity },
         secrets: { count: $secret_count }
       },
       requiresUserAction: ($findings_total > 0),
       scan: $raw[0]
     }' > wiz-raw.json
fi

PIPELINE_RESULT=$(jq -r '.pipelineResult' wiz-raw.json)
VERDICT=$(jq -r '.verdict // "N/A"' wiz-raw.json)
FINDINGS_TOTAL=$(jq -r '.findingsSummary.total // 0' wiz-raw.json)
REQUIRES_ACTION=$(jq -r '.requiresUserAction' wiz-raw.json)

if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  {
    echo "wiz_result=${PIPELINE_RESULT}"
    echo "wiz_verdict=${VERDICT}"
    echo "wiz_findings_total=${FINDINGS_TOTAL}"
    echo "wiz_requires_user_action=${REQUIRES_ACTION}"
  } >> "${GITHUB_OUTPUT}"
fi

echo "Wiz — pipelineResult=${PIPELINE_RESULT} verdict=${VERDICT} findings=${FINDINGS_TOTAL} requiresUserAction=${REQUIRES_ACTION}"