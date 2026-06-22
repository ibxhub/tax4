#!/usr/bin/env bash
# discover-tf-state-key.sh — Find Terraform state object keys for an app in the state bucket.
#
# Required env:
#   TF_STATE_BUCKET
#   APP_NAME
#   STACK_TYPE          frontend | backend
#   ENVIRONMENT         dev | prod
#
# Optional env:
#   AWS_REGION          default us-west-1
#
# Prints the best matching state key to stdout (empty if none).

set -euo pipefail

TF_STATE_BUCKET="${TF_STATE_BUCKET:-}"
APP_NAME="${APP_NAME:-}"
STACK_TYPE="${STACK_TYPE:-}"
ENVIRONMENT="${ENVIRONMENT:-}"
AWS_REGION="${AWS_REGION:-us-west-1}"

if [[ -z "${TF_STATE_BUCKET}" || -z "${APP_NAME}" || -z "${STACK_TYPE}" || -z "${ENVIRONMENT}" ]]; then
  exit 0
fi

case "${STACK_TYPE}" in
  frontend) PREFIX="frontend/${ENVIRONMENT}/" ;;
  backend)  PREFIX="ECS/${ENVIRONMENT}/" ;;
  *) exit 0 ;;
esac

# Prefer exact project-name folder, then repo base name without -dev suffix.
BASE="${APP_NAME}"
case "${ENVIRONMENT}" in
  dev|development)
    BASE="${APP_NAME%-dev}"
    ;;
  prod|production)
    BASE="${APP_NAME%-prod}"
    ;;
esac

CANDIDATES=()
_add_candidate() {
  local key="$1"
  local existing
  for existing in "${CANDIDATES[@]:-}"; do
    [[ "${existing}" == "${key}" ]] && return 0
  done
  CANDIDATES+=("${key}")
}

_add_candidate "${PREFIX}${APP_NAME}/terraform.tfstate"
if [[ "${BASE}" != "${APP_NAME}" ]]; then
  _add_candidate "${PREFIX}${BASE}/terraform.tfstate"
fi

# List bucket objects when HeadObject misses (permissions or non-standard layout).
LISTED="$(
  aws s3api list-objects-v2 \
    --bucket "${TF_STATE_BUCKET}" \
    --prefix "${PREFIX}" \
    --query "Contents[?ends_with(Key, \`terraform.tfstate\`)].Key" \
    --output text 2>/dev/null || true
)"

if [[ -n "${LISTED}" ]]; then
  while IFS= read -r key; do
    [[ -z "${key}" ]] && continue
    case "${key}" in
      *"${APP_NAME}"*) _add_candidate "${key}" ;;
      *"${BASE}"*) _add_candidate "${key}" ;;
    esac
  done < <(printf '%s\n' ${LISTED})
fi

for key in "${CANDIDATES[@]}"; do
  if aws s3api head-object --bucket "${TF_STATE_BUCKET}" --key "${key}" >/dev/null 2>&1; then
    printf '%s' "${key}"
    exit 0
  fi
done

exit 0
