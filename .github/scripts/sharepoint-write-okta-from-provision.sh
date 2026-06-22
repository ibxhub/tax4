#!/usr/bin/env bash
# sharepoint-write-okta-from-provision.sh — PATCH Okta SAML fields on Deployments list from provision API JSON.
#
# Required env:
#   AZURE_TENANT_ID, AZURE_CLIENT_ID, AZURE_CLIENT_SECRET
#   SHAREPOINT_SITE_ID, SHAREPOINT_DEPLOYMENTS_LIST_ID, SP_DEPLOYMENT_ITEM_ID
#   OKTA_PROVISION_JSON  (full JSON body from /automation/prod/provision)
#
# Optional env (column display/internal names — defaults match ABCD-Dev list):
#   SP_FIELD_OKTA_ENDPOINT, SP_FIELD_ASSERT_ENDPOINT, SP_FIELD_ENTITY_ID, SP_FIELD_AWS_DOMAIN

set -euo pipefail

if [[ -z "${OKTA_PROVISION_JSON:-}" ]]; then
  echo "::warning::sharepoint-write-okta-from-provision: OKTA_PROVISION_JSON empty — skipping."
  exit 0
fi

FIELD_OKTA_ENDPOINT="${SP_FIELD_OKTA_ENDPOINT:-oktaEndpoint}"
FIELD_ASSERT="${SP_FIELD_ASSERT_ENDPOINT:-assert_endpoint}"
FIELD_ENTITY="${SP_FIELD_ENTITY_ID:-entity_id}"
FIELD_AWS_DOMAIN="${SP_FIELD_AWS_DOMAIN:-aws_domain}"

pick() {
  local json="$1"
  shift
  local path val
  for path in "$@"; do
    val=$(echo "${json}" | jq -r "${path} // empty" 2>/dev/null | head -n1)
    if [[ -n "${val}" && "${val}" != "null" ]]; then
      printf '%s' "${val}"
      return 0
    fi
  done
  return 1
}

JSON="${OKTA_PROVISION_JSON}"
OKTA_ENDPOINT="$(pick "${JSON}" \
  '.oktaEndpoint' '.okta_endpoint' \
  '.steps.okta.oktaEndpoint' '.steps.terraform.outputs.oktaEndpoint.value' \
  '.steps.terraform.outputs.okta_endpoint.value' || true)"
ASSERT_ENDPOINT="$(pick "${JSON}" \
  '.assert_endpoint' '.assertEndpoint' '.acs_url' '.acsUrl' \
  '.steps.okta.assert_endpoint' '.steps.terraform.outputs.assert_endpoint.value' \
  '.steps.terraform.outputs.acs_url.value' || true)"
ENTITY_ID="$(pick "${JSON}" \
  '.entity_id' '.entityId' \
  '.steps.okta.entity_id' '.steps.terraform.outputs.entity_id.value' \
  '.steps.terraform.outputs.entityId.value' || true)"
AWS_DOMAIN="$(pick "${JSON}" \
  '.aws_domain' '.awsDomain' \
  '.steps.okta.aws_domain' '.steps.terraform.outputs.aws_domain.value' \
  '.steps.terraform.outputs.awsDomain.value' || true)"

ARGS=()
[[ -n "${OKTA_ENDPOINT}" ]]  && ARGS+=("${FIELD_OKTA_ENDPOINT}=${OKTA_ENDPOINT}")
[[ -n "${ASSERT_ENDPOINT}" ]] && ARGS+=("${FIELD_ASSERT}=${ASSERT_ENDPOINT}")
[[ -n "${ENTITY_ID}" ]]       && ARGS+=("${FIELD_ENTITY}=${ENTITY_ID}")
[[ -n "${AWS_DOMAIN}" ]]      && ARGS+=("${FIELD_AWS_DOMAIN}=${AWS_DOMAIN}")

if [[ ${#ARGS[@]} -eq 0 ]]; then
  echo "::warning::sharepoint-write-okta-from-provision: no Okta fields found in provision JSON — skipping SharePoint patch."
  echo "::notice::Provision JSON keys: $(echo "${JSON}" | jq -r 'paths(scalars) | map(tostring) | join(".")' 2>/dev/null | head -20 | tr '\n' ' ')"
  exit 0
fi

echo "sharepoint-write-okta-from-provision: patching ${#ARGS[@]} field(s) on item ${SP_DEPLOYMENT_ITEM_ID}"
chmod +x .github/scripts/sharepoint-update-deployment.sh
.github/scripts/sharepoint-update-deployment.sh "${ARGS[@]}"
