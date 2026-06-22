#!/usr/bin/env bash
# seed-secrets-manager-placeholder.sh — Ensure SM JSON has detected keys with empty string values.
#
# Required env:
#   SECRET_ARN              Secrets Manager secret ARN (from Terraform output)
#   CONTAINER_SECRET_KEYS   Comma-separated env var names (from detect-secrets-manager.sh)
#
# Behavior:
#   - If the secret has no value yet, writes JSON with all keys set to "".
#   - If a value exists, adds only missing keys as "" (does not overwrite existing values).
#   - Never reads .env or committed secret files — key names only.

set -euo pipefail

SECRET_ARN="${SECRET_ARN:-}"
KEYS_CSV="${CONTAINER_SECRET_KEYS:-}"

if [[ -z "${SECRET_ARN}" || -z "${KEYS_CSV}" ]]; then
  echo "::notice::seed-secrets-manager: skip — SECRET_ARN or CONTAINER_SECRET_KEYS empty."
  exit 0
fi

if ! command -v jq >/dev/null 2>&1; then
  echo "::error::seed-secrets-manager: jq is required." >&2
  exit 1
fi

if ! command -v aws >/dev/null 2>&1; then
  echo "::error::seed-secrets-manager: aws CLI is required." >&2
  exit 1
fi

CURRENT="{}"
if CURRENT_RAW="$(aws secretsmanager get-secret-value \
  --secret-id "${SECRET_ARN}" \
  --query SecretString \
  --output text 2>/dev/null || true)"; then
  if [[ -n "${CURRENT_RAW}" && "${CURRENT_RAW}" != "None" && "${CURRENT_RAW}" != "null" ]]; then
    if echo "${CURRENT_RAW}" | jq -e . >/dev/null 2>&1; then
      CURRENT="${CURRENT_RAW}"
    else
      echo "::warning::seed-secrets-manager: existing SecretString is not JSON — replacing with placeholder object."
      CURRENT="{}"
    fi
  fi
fi

MERGED="$(echo "${CURRENT}" | jq --arg keys "${KEYS_CSV}" '
  ($keys | split(",") | map(gsub("^[[:space:]]+|[[:space:]]+$"; "")) | map(select(length > 0))) as $list |
  reduce $list[] as $k (.;
    if (.[$k] // null) == null then .[$k] = "" else . end
  )
')"

if [[ "${MERGED}" == "${CURRENT}" ]]; then
  echo "::notice::seed-secrets-manager: all keys already present in ${SECRET_ARN} — no update."
  exit 0
fi

echo "::notice::seed-secrets-manager: writing placeholder keys to ${SECRET_ARN}"
echo "${MERGED}" | jq .

aws secretsmanager put-secret-value \
  --secret-id "${SECRET_ARN}" \
  --secret-string "${MERGED}"

echo "seed-secrets-manager: OK"
