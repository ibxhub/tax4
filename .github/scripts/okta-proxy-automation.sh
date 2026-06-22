#!/usr/bin/env bash
# okta-proxy-automation.sh — POST /automation/prod/provision then /automation/prod/add-members.
#
# Required env:
#   OKTA_AUTOMATION_BASE_URL   e.g. https://okta-auth-proxy-automation-api.ibabcdhub.com
#   OKTA_CURL_MAX_TIME         max seconds per API call (default 120)
#   OKTA_AUTH_PROXY_ALB_DNS    alb_dns_name for provision body
#   OKTA_APP_NAME              app_name (from SharePoint)
#   OKTA_UPSTREAM_URL          Terraform output upstream_url (API or custom-domain site URL)
#   OKTA_SIGN_OUT_URL          sign_out_redirect_url
#
# Optional:
#   OKTA_DOMAIN                custom domain (SharePoint); required for provision if set
#   OKTA_USERS_JSON            JSON array of emails, e.g. ["a@x.com","b@y.com"]
#   OKTA_ROLES_JSON            default ["users"]
#
# Outputs (GITHUB_OUTPUT):
#   okta_status, okta_group_name, provision_response

set -euo pipefail

_out() {
  local k="$1" v="$2"
  if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    {
      echo "${k}<<EOF"
      echo "${v}"
      echo "EOF"
    } >> "${GITHUB_OUTPUT}"
  fi
}

# Normalize base URL (trim trailing slash; secrets may include accidental spaces).
BASE="$(printf '%s' "${OKTA_AUTOMATION_BASE_URL:-}" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//;s#/$##')"

# alb_dns_name must be hostname only — strip http(s):// and any path (common misconfiguration).
ALB_DNS="${OKTA_AUTH_PROXY_ALB_DNS:-}"
ALB_DNS="${ALB_DNS#http://}"
ALB_DNS="${ALB_DNS#https://}"
ALB_DNS="${ALB_DNS%%/*}"
ALB_DNS="${ALB_DNS%/}"

if [[ -z "${BASE}" ]]; then
  echo "::warning::okta-proxy-automation: OKTA_AUTOMATION_BASE_URL not set — skipping."
  _out "okta_status" "skipped"
  exit 0
fi

for req in OKTA_AUTH_PROXY_ALB_DNS OKTA_APP_NAME OKTA_UPSTREAM_URL OKTA_SIGN_OUT_URL; do
  if [[ -z "${!req:-}" ]]; then
    echo "::error::okta-proxy-automation: ${req} is required." >&2
    exit 1
  fi
done

ROLES_JSON="${OKTA_ROLES_JSON:-[\"users\"]}"
CURL_CONNECT_TIMEOUT="${OKTA_CURL_CONNECT_TIMEOUT:-15}"
CURL_MAX_TIME="${OKTA_CURL_MAX_TIME:-120}"

_curl_okta() {
  local out="$1" url="$2" body="$3"
  curl -sS -o "${out}" -w "%{http_code}" \
    --connect-timeout "${CURL_CONNECT_TIMEOUT}" \
    --max-time "${CURL_MAX_TIME}" \
    -X POST "${url}" \
    -H "Content-Type: application/json" \
    -d "${body}"
}

PROVISION_BODY=$(jq -n \
  --arg app_name "${OKTA_APP_NAME}" \
  --arg domain "${OKTA_DOMAIN:-}" \
  --arg upstream "${OKTA_UPSTREAM_URL}" \
  --arg alb "${ALB_DNS}" \
  --arg sign_out "${OKTA_SIGN_OUT_URL}" \
  --argjson roles "${ROLES_JSON}" \
  '{
    app_name: $app_name,
    roles: $roles,
    domain: (if ($domain | length) > 0 then $domain else ($upstream | sub("^https?://"; "") | sub("/.*$"; "")) end),
    upstream_url: $upstream,
    alb_dns_name: $alb,
    sign_out_redirect_url: $sign_out
  }')

echo "okta-proxy-automation: POST ${BASE}/automation/prod/provision"
echo "okta-proxy-automation: alb_dns_name=${ALB_DNS}"
echo "${PROVISION_BODY}" | jq .

if [[ "${BASE}" == *"${ALB_DNS}"* ]] || [[ "${BASE}" == *".elb.amazonaws.com"* ]]; then
  echo "::warning::OKTA_AUTOMATION_BASE_URL looks like an ALB (${BASE}). GitHub-hosted runners often cannot reach internal ALBs on :8080." >&2
  echo "::warning::Set OKTA_AUTOMATION_BASE_URL to the public automation API host (e.g. https://okta-auth-proxy-automation-api.ibabcdhub.com). Keep OKTA_AUTH_PROXY_ALB_DNS as hostname-only for alb_dns_name in the JSON body." >&2
fi

set +e
PROV_HTTP=$(_curl_okta /tmp/okta_provision.json "${BASE}/automation/prod/provision" "${PROVISION_BODY}")
CURL_EXIT=$?
set -e

if [[ "${CURL_EXIT}" -ne 0 ]]; then
  if [[ "${CURL_EXIT}" -eq 28 ]]; then
    echo "::error::okta-proxy-automation: provision request failed — could not reach ${BASE}/automation/prod/provision (curl exit 28)." >&2
    echo "::error::Connect timeout is ${CURL_CONNECT_TIMEOUT}s; max time ${CURL_MAX_TIME}s. If connect fails immediately, the host is unreachable from GitHub Actions (private ALB, SG, or wrong URL)." >&2
    echo "::error::OKTA_AUTOMATION_BASE_URL should be the automation API HTTPS endpoint (e.g. https://okta-auth-proxy-automation-api.ibabcdhub.com), NOT http://${ALB_DNS}:8080." >&2
    echo "::error::OKTA_AUTH_PROXY_ALB_DNS stays as ${ALB_DNS} (alb_dns_name in provision JSON only)." >&2
  else
    echo "::error::okta-proxy-automation: provision curl failed (exit ${CURL_EXIT})." >&2
  fi
  exit 1
fi

if ! [[ "${PROV_HTTP}" =~ ^2 ]]; then
  echo "::error::okta-proxy-automation: provision failed (HTTP ${PROV_HTTP})." >&2
  cat /tmp/okta_provision.json >&2 || true
  if grep -q 'Error acquiring the state lock' /tmp/okta_provision.json 2>/dev/null; then
    echo "::error::Terraform state for this app_name is locked on the Okta automation service (another provision may still be running, or a stale lock from a crashed plan)." >&2
    echo "::error::If no other run is active, ask the platform team to force-unlock the workspace (see Lock ID in the response). Re-run only the Okta job after unlock." >&2
    echo "::error::When both isDev and isProd are enabled, dev and prod must use different app_name workspaces (pmo-roadmap-dev vs pmo-roadmap) and run sequentially — see okta-proxy-setup.yml." >&2
  fi
  exit 1
fi

PROV_STATUS=$(jq -r '.status // "unknown"' /tmp/okta_provision.json)
if [[ "${PROV_STATUS}" != "success" ]]; then
  echo "::error::okta-proxy-automation: provision status=${PROV_STATUS}" >&2
  cat /tmp/okta_provision.json >&2
  exit 1
fi

GROUP_NAME=$(jq -r '
  .steps.terraform.role_group_names.users //
  .steps.terraform.role_group_names["users"] //
  empty
' /tmp/okta_provision.json)

if [[ -z "${GROUP_NAME}" ]]; then
  # Infer from terraform workspace / app name pattern in response
  WS=$(jq -r '.steps.terraform.terraform_workspace // empty' /tmp/okta_provision.json)
  if [[ -n "${WS}" ]]; then
    GROUP_NAME="security-sso-abcd-${WS}-users"
  fi
fi

_out "provision_response" "$(cat /tmp/okta_provision.json)"
_out "okta_group_name" "${GROUP_NAME}"
echo "okta-proxy-automation: provision OK; group_name=${GROUP_NAME:-<unknown>}"

USERS_JSON="${OKTA_USERS_JSON:-[]}"
USER_COUNT=$(echo "${USERS_JSON}" | jq 'length')
if [[ "${USER_COUNT}" -eq 0 ]]; then
  echo "::warning::okta-proxy-automation: no Okta users from SharePoint — skipping add-members."
  _out "okta_status" "provision-only"
  exit 0
fi

if [[ -z "${GROUP_NAME}" ]]; then
  echo "::error::okta-proxy-automation: cannot add-members without group_name from provision response." >&2
  exit 1
fi

MEMBERS_BODY=$(jq -n \
  --arg gn "${GROUP_NAME}" \
  --argjson users "${USERS_JSON}" \
  '{assignments: [{group_name: $gn, users: $users}]}')

echo "okta-proxy-automation: POST ${BASE}/automation/prod/add-members (${USER_COUNT} user(s))"
set +e
MEM_HTTP=$(_curl_okta /tmp/okta_members.json "${BASE}/automation/prod/add-members" "${MEMBERS_BODY}")
CURL_EXIT=$?
set -e

if [[ "${CURL_EXIT}" -ne 0 ]]; then
  if [[ "${CURL_EXIT}" -eq 28 ]]; then
    echo "::error::okta-proxy-automation: add-members timed out after ${CURL_MAX_TIME}s (curl exit 28)." >&2
  else
    echo "::error::okta-proxy-automation: add-members curl failed (exit ${CURL_EXIT})." >&2
  fi
  exit 1
fi

if ! [[ "${MEM_HTTP}" =~ ^2 ]]; then
  echo "::error::okta-proxy-automation: add-members failed (HTTP ${MEM_HTTP})." >&2
  cat /tmp/okta_members.json >&2 || true
  exit 1
fi

MEM_STATUS=$(jq -r '.status // "unknown"' /tmp/okta_members.json)
if [[ "${MEM_STATUS}" != "success" ]]; then
  echo "::error::okta-proxy-automation: add-members status=${MEM_STATUS}" >&2
  cat /tmp/okta_members.json >&2
  exit 1
fi

_out "okta_status" "success"
echo "okta-proxy-automation: add-members OK."
