#!/usr/bin/env bash
# sharepoint-upload.sh — Upload a file to the SharePoint Deployment Logs document library
# and patch list item columns (Status, AppId, DeploymentId).
#
# Required env vars:
#   AZURE_TENANT_ID       Azure AD tenant
#   AZURE_CLIENT_ID       App registration client ID
#   AZURE_CLIENT_SECRET   App registration client secret
#   SHAREPOINT_SITE_ID    SharePoint site ID (Graph API)
#   SHAREPOINT_LIST_ID    Deployment Logs document library list ID
#   REPORT_FOLDER         Destination folder path inside the library, e.g. SonarQube-Reports
#
# Optional env vars (for list item column updates):
#   SP_STATUS             Choice value written to the Status column (default: Completed)
#   SP_APP_ID             Integer ID of the AppId lookup target (Deployments list item ID)
#   SP_DEPLOYMENT_ID      Text written to the DeploymentId column
#
# Usage:
#   .github/scripts/sharepoint-upload.sh <local-file> <remote-filename>
#
# Exit codes:
#   0  — success (or graceful skip when credentials are absent)
#   1  — auth failure or upload error

set -euo pipefail

LOCAL_FILE="${1:-}"
REMOTE_NAME="${2:-}"

if [[ -z "${LOCAL_FILE}" ]] || [[ -z "${REMOTE_NAME}" ]]; then
  echo "Usage: sharepoint-upload.sh <local-file> <remote-filename>" >&2
  exit 1
fi

if [[ ! -f "${LOCAL_FILE}" ]]; then
  echo "::warning::sharepoint-upload: file not found '${LOCAL_FILE}' — skipping."
  exit 0
fi

# ── Credential guard ──────────────────────────────────────────────────────────
if [[ -z "${AZURE_TENANT_ID:-}" ]] || [[ -z "${AZURE_CLIENT_ID:-}" ]] || [[ -z "${AZURE_CLIENT_SECRET:-}" ]]; then
  echo "::warning::sharepoint-upload: Azure credentials not set — skipping upload."
  echo "  Set AZURE_TENANT_ID / AZURE_CLIENT_ID / AZURE_CLIENT_SECRET."
  exit 0
fi

if [[ -z "${SHAREPOINT_SITE_ID:-}" ]] || [[ -z "${SHAREPOINT_LIST_ID:-}" ]]; then
  echo "::warning::sharepoint-upload: SHAREPOINT_SITE_ID or SHAREPOINT_LIST_ID not set — skipping."
  exit 0
fi

# REPORT_FOLDER is optional — defaults to empty (uploads to library root)
REPORT_FOLDER="${REPORT_FOLDER:-}"

# ── Auth token ────────────────────────────────────────────────────────────────
echo "sharepoint-upload: fetching Azure access token..."
TOKEN_RESPONSE=$(curl -s -X POST \
  "https://login.microsoftonline.com/${AZURE_TENANT_ID}/oauth2/v2.0/token" \
  -d "grant_type=client_credentials" \
  -d "client_id=${AZURE_CLIENT_ID}" \
  -d "client_secret=${AZURE_CLIENT_SECRET}" \
  -d "scope=https%3A%2F%2Fgraph.microsoft.com%2F.default")

TOKEN=$(echo "${TOKEN_RESPONSE}" | jq -r '.access_token // empty')
if [[ -z "${TOKEN}" ]]; then
  echo "::error::sharepoint-upload: failed to obtain access token." >&2
  echo "Response: ${TOKEN_RESPONSE}" >&2
  exit 1
fi
echo "sharepoint-upload: access token obtained."

# ── Resolve drive from list ───────────────────────────────────────────────────
DRIVE_RESP=$(curl -s \
  -H "Authorization: Bearer ${TOKEN}" \
  "https://graph.microsoft.com/v1.0/sites/${SHAREPOINT_SITE_ID}/lists/${SHAREPOINT_LIST_ID}/drive")
DRIVE_ID=$(echo "${DRIVE_RESP}" | jq -r '.id // empty')
if [[ -z "${DRIVE_ID}" ]]; then
  echo "::error::sharepoint-upload: could not resolve drive for list '${SHAREPOINT_LIST_ID}'." >&2
  echo "Response: ${DRIVE_RESP}" >&2
  exit 1
fi
echo "sharepoint-upload: drive ID resolved: ${DRIVE_ID}"

# ── Ensure folder path exists ─────────────────────────────────────────────────
_create_folder() {
  local folder_path="$1"
  local CURRENT_PATH=""
  IFS='/' read -ra SEGMENTS <<< "${folder_path}"
  for SEG in "${SEGMENTS[@]}"; do
    [[ -z "${SEG}" ]] && continue
    if [[ -z "${CURRENT_PATH}" ]]; then
      PARENT_URL="https://graph.microsoft.com/v1.0/sites/${SHAREPOINT_SITE_ID}/drives/${DRIVE_ID}/root/children"
    else
      PARENT_URL="https://graph.microsoft.com/v1.0/sites/${SHAREPOINT_SITE_ID}/drives/${DRIVE_ID}/root:/${CURRENT_PATH}:/children"
    fi
    HTTP=$(curl -s -o /tmp/sp_mkdir.json -w "%{http_code}" \
      -X POST \
      -H "Authorization: Bearer ${TOKEN}" \
      -H "Content-Type: application/json" \
      -d "{\"name\":\"${SEG}\",\"folder\":{},\"@microsoft.graph.conflictBehavior\":\"replace\"}" \
      "${PARENT_URL}")
    if [[ "${HTTP}" =~ ^2 ]]; then
      echo "  folder ready: ${CURRENT_PATH:+${CURRENT_PATH}/}${SEG}"
    else
      echo "  ⚠ folder create HTTP ${HTTP} for '${SEG}'" >&2
    fi
    CURRENT_PATH="${CURRENT_PATH:+${CURRENT_PATH}/}${SEG}"
  done
}

# Create folder structure if REPORT_FOLDER is specified
if [ -n "${REPORT_FOLDER}" ]; then
echo "sharepoint-upload: ensuring folder '${REPORT_FOLDER}'..."
_create_folder "${REPORT_FOLDER}"
  UPLOAD_PATH="${REPORT_FOLDER}/${REMOTE_NAME}"
else
  echo "sharepoint-upload: uploading to library root (REPORT_FOLDER not set)..."
  UPLOAD_PATH="${REMOTE_NAME}"
fi

# ── Upload file ───────────────────────────────────────────────────────────────
UPLOAD_URL="https://graph.microsoft.com/v1.0/sites/${SHAREPOINT_SITE_ID}/drives/${DRIVE_ID}/root:/${UPLOAD_PATH}:/content"

echo "sharepoint-upload: uploading '${LOCAL_FILE}' → '${UPLOAD_PATH}'..."
HTTP_STATUS=$(curl -s -o /tmp/sp_resp.json -w "%{http_code}" \
  -X PUT \
  -H "Authorization: Bearer ${TOKEN}" \
  -H "Content-Type: application/octet-stream" \
  --data-binary "@${LOCAL_FILE}" \
  "${UPLOAD_URL}")

echo "sharepoint-upload: HTTP ${HTTP_STATUS}"

if ! [[ "${HTTP_STATUS}" =~ ^2 ]]; then
  echo "::error::sharepoint-upload: upload failed (HTTP ${HTTP_STATUS})."
  cat /tmp/sp_resp.json >&2 || true
  exit 1
fi
echo "sharepoint-upload: upload successful."

# ── Patch list item columns ───────────────────────────────────────────────────
DRIVE_ITEM_ID=$(jq -r '.id // empty' /tmp/sp_resp.json)
if [[ -z "${DRIVE_ITEM_ID}" ]]; then
  echo "::warning::sharepoint-upload: could not read drive item ID — skipping column update."
  exit 0
fi

LIST_ITEM_ID=$(curl -s \
  -H "Authorization: Bearer ${TOKEN}" \
  "https://graph.microsoft.com/v1.0/drives/${DRIVE_ID}/items/${DRIVE_ITEM_ID}?\$expand=listItem(\$select=id)" \
  | jq -r '.listItem.id // empty')

if [[ -z "${LIST_ITEM_ID}" ]]; then
  echo "::warning::sharepoint-upload: could not resolve list item ID — skipping column update."
  exit 0
fi

STATUS_VAL="${SP_STATUS:-Completed}"
APP_ID_VAL="${SP_APP_ID:-}"
DEPLOYMENT_ID_VAL="${SP_DEPLOYMENT_ID:-}"

# Build fields payload — include AppId only when a value is provided
# Build fields payload
FIELDS_PAYLOAD=$(jq -n \
  --arg title  "${REMOTE_NAME}" \
  --arg status "${STATUS_VAL}" \
  --arg depid  "${DEPLOYMENT_ID_VAL}" \
  '{
    Title: $title,
    Status: $status,
    DeploymentId: $depid
  }')

# Add AppId lookup only if value exists
if [[ -n "${APP_ID_VAL}" ]]; then
  FIELDS_PAYLOAD=$(echo "${FIELDS_PAYLOAD}" | jq \
    --argjson appid "${APP_ID_VAL}" \
    '. + {AppIdLookupId: $appid}')
fi

echo "FIELDS_PAYLOAD:"
echo "${FIELDS_PAYLOAD}" | jq .

FIELD_HTTP=$(curl -s -o /tmp/sp_fields.json -w "%{http_code}" \
  -X PATCH \
  -H "Authorization: Bearer ${TOKEN}" \
  -H "Content-Type: application/json" \
  -d "${FIELDS_PAYLOAD}" \
  "https://graph.microsoft.com/v1.0/sites/${SHAREPOINT_SITE_ID}/lists/${SHAREPOINT_LIST_ID}/items/${LIST_ITEM_ID}/fields")

if [[ "${FIELD_HTTP}" =~ ^2 ]]; then
  echo "sharepoint-upload: list item columns updated (HTTP ${FIELD_HTTP})."
else
  echo "::warning::sharepoint-upload: column update HTTP ${FIELD_HTTP} — check internal column names."
  cat /tmp/sp_fields.json >&2 || true
fi