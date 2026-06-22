#!/usr/bin/env bash
# resolve-tf-state-bucket.sh — Resolve the Terraform remote-state S3 bucket for infra delete.
#
# Does NOT use TF_STATE_BUCKET (provision secret).
#
# Per-environment repo settings (when dev/prod use different buckets):
#   INFRA_DELETE_STATE_BUCKET_DEV / INFRA_DELETE_STATE_BUCKET_PROD  (secret or variable)
#
# Single bucket for all envs in this repo:
#   INFRA_DELETE_STATE_BUCKET
#
# Backend-only fallback:
#   INFRA_DELETE_STATE_BUCKET_BACKEND  or  infrastructure-backend-terraform-us-west-1
#
# Usually dev vs prod vs repo differ by state KEY (auto-derived), not bucket name.
#
# Required env: ENVIRONMENT (dev|prod), STACK_TYPE (frontend|backend)
# Optional env: INPUT_BUCKET, REMOTE_STATE_KEY,
#   SECRET_BUCKET, VAR_BUCKET,
#   SECRET_BUCKET_DEV, VAR_BUCKET_DEV, SECRET_BUCKET_PROD, VAR_BUCKET_PROD,
#   SECRET_BUCKET_BACKEND, VAR_BUCKET_BACKEND
#
# Writes to GITHUB_OUTPUT: bucket, bucket_source

set -euo pipefail

INPUT_BUCKET="${INPUT_BUCKET:-}"
ENVIRONMENT="${ENVIRONMENT:-dev}"
STACK_TYPE="${STACK_TYPE:-}"
REMOTE_STATE_KEY="${REMOTE_STATE_KEY:-}"

SECRET_BUCKET="${SECRET_BUCKET:-}"
VAR_BUCKET="${VAR_BUCKET:-}"
SECRET_BUCKET_DEV="${SECRET_BUCKET_DEV:-}"
VAR_BUCKET_DEV="${VAR_BUCKET_DEV:-}"
SECRET_BUCKET_PROD="${SECRET_BUCKET_PROD:-}"
VAR_BUCKET_PROD="${VAR_BUCKET_PROD:-}"
SECRET_BUCKET_BACKEND="${SECRET_BUCKET_BACKEND:-}"
VAR_BUCKET_BACKEND="${VAR_BUCKET_BACKEND:-}"

case "${ENVIRONMENT,,}" in
  prod|production) ENV_SLUG=prod ;;
  *) ENV_SLUG=dev ;;
esac

SECRET_BUCKET_ENV=""
VAR_BUCKET_ENV=""
case "${ENV_SLUG}" in
  prod)
    SECRET_BUCKET_ENV="${SECRET_BUCKET_PROD}"
    VAR_BUCKET_ENV="${VAR_BUCKET_PROD}"
    ;;
  *)
    SECRET_BUCKET_ENV="${SECRET_BUCKET_DEV}"
    VAR_BUCKET_ENV="${VAR_BUCKET_DEV}"
    ;;
esac

STACK_DEFAULT_BUCKET=""
case "${STACK_TYPE}" in
  backend) STACK_DEFAULT_BUCKET="infrastructure-backend-terraform-us-west-1" ;;
esac

add_candidate() {
  local candidate="$1"
  [[ -z "${candidate}" ]] && return 0
  local existing
  for existing in "${CANDIDATES[@]:-}"; do
    [[ "${existing}" == "${candidate}" ]] && return 0
  done
  CANDIDATES+=("${candidate}")
}

CANDIDATES=()
add_candidate "${INPUT_BUCKET}"
add_candidate "${SECRET_BUCKET_ENV}"
add_candidate "${VAR_BUCKET_ENV}"
if [[ "${STACK_TYPE}" == "backend" ]]; then
  add_candidate "${SECRET_BUCKET_BACKEND}"
  add_candidate "${VAR_BUCKET_BACKEND}"
fi
add_candidate "${SECRET_BUCKET}"
add_candidate "${VAR_BUCKET}"
add_candidate "${STACK_DEFAULT_BUCKET}"

probe_bucket_has_state() {
  local bucket="$1"
  aws s3api head-object --bucket "${bucket}" --key "${REMOTE_STATE_KEY}" >/dev/null 2>&1 \
    || aws s3api list-objects-v2 --bucket "${bucket}" --prefix "${REMOTE_STATE_KEY}" --max-items 1 \
         --query 'length(Contents)' --output text 2>/dev/null | grep -qx '1'
}

pick_source_label() {
  local bucket="$1"
  if [[ -n "${INPUT_BUCKET}" && "${bucket}" == "${INPUT_BUCKET}" ]]; then
    printf 'workflow input'
  elif [[ -n "${SECRET_BUCKET_ENV}" && "${bucket}" == "${SECRET_BUCKET_ENV}" ]]; then
    printf "INFRA_DELETE_STATE_BUCKET_${ENV_SLUG} secret"
  elif [[ -n "${VAR_BUCKET_ENV}" && "${bucket}" == "${VAR_BUCKET_ENV}" ]]; then
    printf "INFRA_DELETE_STATE_BUCKET_${ENV_SLUG} variable"
  elif [[ -n "${SECRET_BUCKET_BACKEND}" && "${bucket}" == "${SECRET_BUCKET_BACKEND}" ]]; then
    printf 'INFRA_DELETE_STATE_BUCKET_BACKEND secret'
  elif [[ -n "${VAR_BUCKET_BACKEND}" && "${bucket}" == "${VAR_BUCKET_BACKEND}" ]]; then
    printf 'INFRA_DELETE_STATE_BUCKET_BACKEND variable'
  elif [[ -n "${SECRET_BUCKET}" && "${bucket}" == "${SECRET_BUCKET}" ]]; then
    printf 'INFRA_DELETE_STATE_BUCKET secret'
  elif [[ -n "${VAR_BUCKET}" && "${bucket}" == "${VAR_BUCKET}" ]]; then
    printf 'INFRA_DELETE_STATE_BUCKET variable'
  elif [[ -n "${STACK_DEFAULT_BUCKET}" && "${bucket}" == "${STACK_DEFAULT_BUCKET}" ]]; then
    printf 'ABCD backend default'
  else
    printf 'auto-detected'
  fi
}

RESOLVED_BUCKET=""
RESOLVED_SOURCE=""

if [[ -n "${REMOTE_STATE_KEY}" ]] && command -v aws >/dev/null 2>&1; then
  for candidate in "${CANDIDATES[@]:-}"; do
    if probe_bucket_has_state "${candidate}"; then
      RESOLVED_BUCKET="${candidate}"
      if [[ -n "${INPUT_BUCKET}" && "${candidate}" == "${INPUT_BUCKET}" ]]; then
        RESOLVED_SOURCE="workflow input (state object found)"
      else
        RESOLVED_SOURCE="auto-probed s3://${candidate}/${REMOTE_STATE_KEY}"
      fi
      break
    fi
  done
fi

if [[ -z "${RESOLVED_BUCKET}" ]]; then
  for candidate in "${CANDIDATES[@]:-}"; do
    RESOLVED_BUCKET="${candidate}"
    RESOLVED_SOURCE="$(pick_source_label "${candidate}")"
    break
  done
fi

if [[ -z "${RESOLVED_BUCKET}" ]]; then
  echo "::error::Could not resolve Terraform state bucket for infra delete (environment=${ENV_SLUG})." >&2
  echo "::error::Set repo secret/variable INFRA_DELETE_STATE_BUCKET_DEV and/or _PROD, or INFRA_DELETE_STATE_BUCKET for all envs." >&2
  echo "::error::Backend: INFRA_DELETE_STATE_BUCKET_BACKEND or default infrastructure-backend-terraform-us-west-1." >&2
  exit 1
fi

if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  echo "bucket=${RESOLVED_BUCKET}" >> "${GITHUB_OUTPUT}"
  echo "bucket_source=${RESOLVED_SOURCE}" >> "${GITHUB_OUTPUT}"
fi

echo "Resolved Terraform state bucket: ${RESOLVED_BUCKET} (${RESOLVED_SOURCE})"
echo "Environment: ${ENV_SLUG}"
if [[ -n "${REMOTE_STATE_KEY}" ]]; then
  echo "State key: s3://${RESOLVED_BUCKET}/${REMOTE_STATE_KEY}"
fi
