#!/usr/bin/env bash
# sharepoint-update-deployment.sh — PATCH one or more fields on a Deployments list item.

set -euo pipefail

if [[ "$#" -eq 0 ]]; then
  echo "Usage: sharepoint-update-deployment.sh field=value [field=value ...]" >&2
  exit 1
fi

if [[ -z "${AZURE_TENANT_ID:-}" ]] || [[ -z "${AZURE_CLIENT_ID:-}" ]] || [[ -z "${AZURE_CLIENT_SECRET:-}" ]]; then
  echo "::warning::sharepoint-update-deployment: Azure credentials not set — skipping."
  exit 0
fi

if [[ -z "${SHAREPOINT_SITE_ID:-}" ]] || [[ -z "${SHAREPOINT_DEPLOYMENTS_LIST_ID:-}" ]]; then
  echo "::warning::sharepoint-update-deployment: SHAREPOINT_SITE_ID or SHAREPOINT_DEPLOYMENTS_LIST_ID not set — skipping."
  exit 0
fi

if [[ -z "${SP_DEPLOYMENT_ITEM_ID:-}" ]]; then
  echo "::warning::sharepoint-update-deployment: SP_DEPLOYMENT_ITEM_ID not set — skipping."
  exit 0
fi

echo "sharepoint-update-deployment: fetching Azure access token..."
TOKEN=$(curl -s -X POST \
  "https://login.microsoftonline.com/${AZURE_TENANT_ID}/oauth2/v2.0/token" \
  -d "grant_type=client_credentials" \
  -d "client_id=${AZURE_CLIENT_ID}" \
  -d "client_secret=${AZURE_CLIENT_SECRET}" \
  -d "scope=https%3A%2F%2Fgraph.microsoft.com%2F.default" \
  | jq -r '.access_token // empty')

if [[ -z "${TOKEN}" ]]; then
  echo "::error::sharepoint-update-deployment: failed to obtain access token." >&2
  exit 1
fi
echo "sharepoint-update-deployment: access token obtained."

COLS_HTTP=$(curl -s -o /tmp/sp_update_cols.json -w "%{http_code}" \
  -H "Authorization: Bearer ${TOKEN}" \
  "https://graph.microsoft.com/v1.0/sites/${SHAREPOINT_SITE_ID}/lists/${SHAREPOINT_DEPLOYMENTS_LIST_ID}/columns?\$select=name,displayName,hyperlinkOrPicture")

if ! [[ "${COLS_HTTP}" =~ ^2 ]]; then
  echo "::warning::sharepoint-update-deployment: could not load list columns (HTTP ${COLS_HTTP})."
  echo '{"value":[]}' > /tmp/sp_update_cols.json
else
  COL_COUNT=$(jq -r '(.value // []) | length' /tmp/sp_update_cols.json 2>/dev/null || echo "0")
  echo "sharepoint-update-deployment: loaded ${COL_COUNT} list columns for name resolution."
fi

# Resolve display name → internal column name (null-safe; never abort on jq errors).
resolve_field_name() {
  local requested="$1"
  jq -r --arg req "${requested}" '
    def key_slim: tostring | gsub("_x0020_"; "") | gsub("_"; "") | ascii_downcase;
    ($req | key_slim) as $req_slim
    | [.value // []
      | .[]
      | select(
          (.name // "") == $req
          or ((.displayName // .name // "") | key_slim) == $req_slim
          or (($req_slim | test("upstreamurldev"))
              and ((.displayName // .name // "") | key_slim | test("upstream.*dev|dev.*upstream")))
          or (($req_slim | test("upstreamurlprod"))
              and ((.displayName // .name // "") | key_slim | test("upstream.*prod|prod.*upstream")))
        )
      | .name // empty
      ] | first // $req
  ' /tmp/sp_update_cols.json 2>/dev/null | head -n1 || echo "${requested}"
}

field_is_hyperlink() {
  local internal="$1"
  local n
  n=$(jq -r --arg k "${internal}" '
    [.value // [] | .[] | select(.name == $k and .hyperlinkOrPicture != null)] | length
  ' /tmp/sp_update_cols.json 2>/dev/null || echo "0")
  [[ "${n:-0}" -gt 0 ]]
}

# Build payload without set -e aborting on individual jq steps.
set +e
PAYLOAD="{}"
for ARG in "$@"; do
  FIELD="${ARG%%=*}"
  VALUE="${ARG#*=}"
  INTERNAL="$(resolve_field_name "${FIELD}")"
  if [[ "${INTERNAL}" != "${FIELD}" ]]; then
    echo "sharepoint-update-deployment: field '${FIELD}' → internal '${INTERNAL}'"
  elif [[ "${INTERNAL}" == "${FIELD}" ]]; then
    echo "::warning::sharepoint-update-deployment: no column match for '${FIELD}' — using key as-is."
  fi

  if field_is_hyperlink "${INTERNAL}" && [[ "${VALUE}" =~ ^https?:// ]]; then
    NEXT=$(echo "${PAYLOAD}" | jq -c --arg k "${INTERNAL}" --arg u "${VALUE}" \
      '. + {($k): {Url: $u, Description: $u}}' 2>/dev/null)
  else
    NEXT=$(echo "${PAYLOAD}" | jq -c --arg k "${INTERNAL}" --arg v "${VALUE}" \
      '. + {($k): $v}' 2>/dev/null)
  fi

  if [[ -z "${NEXT}" || "${NEXT}" == "null" ]]; then
    set -e
    echo "::error::sharepoint-update-deployment: jq failed building field '${INTERNAL}'." >&2
    exit 1
  fi
  PAYLOAD="${NEXT}"
done
set -e

echo "sharepoint-update-deployment: patching item ${SP_DEPLOYMENT_ITEM_ID} with:"
echo "${PAYLOAD}" | jq .

PATCH_URL="https://graph.microsoft.com/v1.0/sites/${SHAREPOINT_SITE_ID}/lists/${SHAREPOINT_DEPLOYMENTS_LIST_ID}/items/${SP_DEPLOYMENT_ITEM_ID}/fields"
HTTP_STATUS=$(curl -s -o /tmp/sp_dep_resp.json -w "%{http_code}" \
  -X PATCH \
  -H "Authorization: Bearer ${TOKEN}" \
  -H "Content-Type: application/json" \
  -d "${PAYLOAD}" \
  "${PATCH_URL}")

echo "sharepoint-update-deployment: HTTP ${HTTP_STATUS}"

if [[ "${HTTP_STATUS}" =~ ^2 ]]; then
  echo "sharepoint-update-deployment: Deployments list item ${SP_DEPLOYMENT_ITEM_ID} updated successfully."
else
  echo "::error::sharepoint-update-deployment: PATCH failed (HTTP ${HTTP_STATUS})."
  cat /tmp/sp_dep_resp.json >&2 || true
  if [[ "${HTTP_STATUS}" == "400" ]]; then
    echo "::notice::Upstream columns (displayName → name):" >&2
    jq -r '
      def key_slim: tostring | gsub("_x0020_"; "") | gsub("_"; "") | ascii_downcase;
      .value // [] | .[]
      | select(((.displayName // .name // "") | key_slim) | test("upstream"))
      | "  \(.displayName // "?") → \(.name)"
    ' /tmp/sp_update_cols.json 2>/dev/null | head -20 >&2 || true
  fi
  exit 1
fi
