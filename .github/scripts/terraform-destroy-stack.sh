#!/usr/bin/env bash
# terraform-destroy-stack.sh — Destroy ABCD Terraform stacks (frontend S3/CloudFront or backend ECS).
#
# Required env:
#   STACK_TYPE          frontend | backend
#   TF_STATE_BUCKET     S3 bucket holding remote state
#   APP_NAME            Terraform app_name / project-name
#   ENVIRONMENT         dev | prod | ...
#   CONFIRM_DESTROY     must be "yes" to run
#
# Optional env:
#   REMOTE_STATE_KEY    override default state key (auto-discovered when missing/wrong)
#   AWS_REGION          default us-west-1
#   PORT                backend only (default 8074)
#   HEALTH_CHECK_PATH   backend only (default /ping)
#   CREATE_SECRETS_MANAGER  backend only (default true)
#   EXISTING_SECRETS_MANAGER_ARN
#   CONTAINER_SECRET_KEYS
#   DELETE_STATE_FILE   when "true", remove state object after successful destroy
#   TERRAFORM_VERSION   override HashiCorp setup version

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

require_var() {
  local name="$1" val="${!1:-}"
  if [[ -z "${val}" ]]; then
    echo "::error::${name} is required." >&2
    exit 1
  fi
}

require_var STACK_TYPE
require_var TF_STATE_BUCKET
require_var APP_NAME
require_var ENVIRONMENT
require_var CONFIRM_DESTROY

if [[ "${CONFIRM_DESTROY}" != "yes" ]]; then
  echo "::error::Destroy aborted — set confirm input to 'yes'." >&2
  exit 1
fi

case "${STACK_TYPE}" in
  frontend|backend) ;;
  *)
    echo "::error::STACK_TYPE must be frontend or backend (got ${STACK_TYPE})." >&2
    exit 1
    ;;
esac

AWS_REGION="${AWS_REGION:-us-west-1}"
AWS_REGION="${AWS_REGION#"${AWS_REGION%%[![:space:]]*}"}"
AWS_REGION="${AWS_REGION%"${AWS_REGION##*[![:space:]]}"}"
PORT="${PORT:-8074}"
HEALTH_CHECK_PATH="${HEALTH_CHECK_PATH:-/ping}"
CREATE_SECRETS_MANAGER="${CREATE_SECRETS_MANAGER:-true}"
DELETE_STATE_FILE="${DELETE_STATE_FILE:-false}"
TERRAFORM_VERSION="${TERRAFORM_VERSION:-}"

if [[ -z "${REMOTE_STATE_KEY:-}" ]]; then
  case "${STACK_TYPE}" in
    frontend) REMOTE_STATE_KEY="frontend/${ENVIRONMENT}/${APP_NAME}/terraform.tfstate" ;;
    backend)  REMOTE_STATE_KEY="ECS/${ENVIRONMENT}/${APP_NAME}/terraform.tfstate" ;;
  esac
fi

if [[ -z "${TERRAFORM_VERSION}" ]]; then
  case "${STACK_TYPE}" in
    frontend) TERRAFORM_VERSION="1.15.2" ;;
    backend)  TERRAFORM_VERSION="1.9.8" ;;
  esac
fi

state_exists() {
  aws s3api head-object --bucket "${TF_STATE_BUCKET}" --key "$1" >/dev/null 2>&1
}

candidate_state_keys() {
  local base="${APP_NAME}"
  case "${ENVIRONMENT}" in
    dev|development) base="${APP_NAME%-dev}" ;;
    prod|production) base="${APP_NAME%-prod}" ;;
  esac
  case "${STACK_TYPE}" in
    frontend)
      printf '%s\n' \
        "frontend/${ENVIRONMENT}/${APP_NAME}/terraform.tfstate" \
        "frontend/${ENVIRONMENT}/${base}/terraform.tfstate"
      ;;
    backend)
      printf '%s\n' \
        "ECS/${ENVIRONMENT}/${APP_NAME}/terraform.tfstate" \
        "ECS/${ENVIRONMENT}/${base}/terraform.tfstate"
      ;;
  esac
}

resolve_remote_state_key() {
  local key candidate discover_out=""

  if state_exists "${REMOTE_STATE_KEY}"; then
    echo "State object found at s3://${TF_STATE_BUCKET}/${REMOTE_STATE_KEY}"
    return 0
  fi

  echo "::warning::Default state key missing: s3://${TF_STATE_BUCKET}/${REMOTE_STATE_KEY}" >&2
  echo "Searching bucket for ${APP_NAME} state keys..." >&2

  if discover_out="$(
    TF_STATE_BUCKET="${TF_STATE_BUCKET}" \
    APP_NAME="${APP_NAME}" \
    STACK_TYPE="${STACK_TYPE}" \
    ENVIRONMENT="${ENVIRONMENT}" \
    AWS_REGION="${AWS_REGION}" \
    bash "${SCRIPT_DIR}/discover-tf-state-key.sh" 2>/dev/null || true
  )" && [[ -n "${discover_out}" ]]; then
    REMOTE_STATE_KEY="${discover_out}"
    echo "Using discovered state key: s3://${TF_STATE_BUCKET}/${REMOTE_STATE_KEY}"
    return 0
  fi

  while IFS= read -r candidate; do
    [[ -z "${candidate}" || "${candidate}" == "${REMOTE_STATE_KEY}" ]] && continue
    if state_exists "${candidate}"; then
      REMOTE_STATE_KEY="${candidate}"
      echo "Using alternate state key: s3://${TF_STATE_BUCKET}/${REMOTE_STATE_KEY}"
      return 0
    fi
  done < <(candidate_state_keys)

  echo "::warning::No Terraform state object found for ${APP_NAME} (${ENVIRONMENT}) in ${TF_STATE_BUCKET}." >&2
  echo "::warning::Will still run terraform init/destroy — needed when state exists but HeadObject is denied, or to confirm empty state." >&2
  return 0
}

terraform_init_frontend() {
  terraform init -input=false -reconfigure \
    -backend-config="bucket=${TF_STATE_BUCKET}" \
    -backend-config="key=${REMOTE_STATE_KEY}" \
    -backend-config="region=${AWS_REGION}"
}

terraform_init_backend() {
  # Match Infra — Backend provision (service.yml): backend.hcl + dynamic key only.
  if [[ -f backend.hcl ]]; then
    terraform init -input=false -reconfigure \
      -backend-config=backend.hcl \
      -backend-config="key=${REMOTE_STATE_KEY}"
  else
    terraform init -input=false -reconfigure \
      -backend-config="bucket=${TF_STATE_BUCKET}" \
      -backend-config="key=${REMOTE_STATE_KEY}" \
      -backend-config="region=${AWS_REGION}"
  fi
}

terraform_destroy_frontend() {
  terraform destroy -input=false -auto-approve \
    -var="app_name=${APP_NAME}" \
    -var="environment=${ENVIRONMENT}"
}

terraform_destroy_backend() {
  local destroy_args=(
    -input=false
    -auto-approve
    -var="app_name=${APP_NAME}"
    -var="environment=${ENVIRONMENT}"
    -var="container_port=${PORT}"
    -var="health_check_path=${HEALTH_CHECK_PATH}"
    -var="create_secrets_manager=${CREATE_SECRETS_MANAGER}"
  )
  if [[ -n "${EXISTING_SECRETS_MANAGER_ARN:-}" ]]; then
    destroy_args+=(-var="existing_secrets_manager_arn=${EXISTING_SECRETS_MANAGER_ARN}")
  fi
  if [[ -n "${CONTAINER_SECRET_KEYS:-}" ]]; then
    local hcl_keys
    hcl_keys="$(printf '%s' "${CONTAINER_SECRET_KEYS}" | awk -F, '{
      out=""
      for (i=1;i<=NF;i++) {
        gsub(/^[ \t]+|[ \t]+$/, "", $i)
        if ($i != "") {
          out = out (out ? "," : "") "\"" $i "\""
        }
      }
      print out
    }')"
    destroy_args+=(-var="container_secret_keys=[${hcl_keys}]")
  fi
  terraform destroy "${destroy_args[@]}"
}

count_managed_resources() {
  terraform state list 2>/dev/null | wc -l | tr -d ' '
}

echo "==> Destroy ${STACK_TYPE} stack"
echo "    app_name=${APP_NAME}"
echo "    environment=${ENVIRONMENT}"
echo "    state=s3://${TF_STATE_BUCKET}/${REMOTE_STATE_KEY}"
echo "    region=${AWS_REGION}"

resolve_remote_state_key

case "${STACK_TYPE}" in
  frontend) terraform_init_frontend ;;
  backend)  terraform_init_backend ;;
esac

RESOURCE_COUNT="$(count_managed_resources)"
echo "Terraform state contains ${RESOURCE_COUNT} resource(s) before destroy."

if [[ "${RESOURCE_COUNT}" == "0" ]]; then
  echo "::notice::No resources in Terraform state for ${APP_NAME} (${ENVIRONMENT}) at s3://${TF_STATE_BUCKET}/${REMOTE_STATE_KEY}."
  echo "::notice::Nothing for Terraform to destroy — this environment is already clean (or was never provisioned)."
  case "${ENVIRONMENT}" in
    prod|production)
      echo "::warning::If prod AWS resources still exist (ECR jira-board-v1-api-prod, IAM *-prod-*, Route53 jira-board-v1-api.ibabcdhub.com) they are orphaned — Terraform cannot remove them without state. Ask platform to delete them manually." >&2
      ;;
  esac
  if [[ "${DELETE_STATE_FILE}" == "true" ]] && state_exists "${REMOTE_STATE_KEY}"; then
    timestamp="$(date -u +"%Y%m%dT%H%M%SZ")"
    backup_key="${REMOTE_STATE_KEY}.backup-${timestamp}"
    echo "==> Backing up empty state to s3://${TF_STATE_BUCKET}/${backup_key}"
    aws s3 cp "s3://${TF_STATE_BUCKET}/${REMOTE_STATE_KEY}" "s3://${TF_STATE_BUCKET}/${backup_key}"
    echo "==> Deleting state object s3://${TF_STATE_BUCKET}/${REMOTE_STATE_KEY}"
    aws s3 rm "s3://${TF_STATE_BUCKET}/${REMOTE_STATE_KEY}"
  fi
  echo "==> Destroy skipped — state already empty for ${STACK_TYPE} (${APP_NAME} / ${ENVIRONMENT})."
  exit 0
fi

if [[ "${STACK_TYPE}" == "frontend" ]] && [[ -f .github/scripts/import-orphaned-s3.sh ]]; then
  bash .github/scripts/import-orphaned-s3.sh || true
fi

case "${STACK_TYPE}" in
  frontend) terraform_destroy_frontend ;;
  backend)  terraform_destroy_backend ;;
esac

REMAINING="$(count_managed_resources)"
if [[ "${REMAINING}" != "0" ]]; then
  echo "::warning::Destroy finished but ${REMAINING} resource(s) remain in state." >&2
fi

echo "==> Terraform destroy completed for ${STACK_TYPE} (${APP_NAME} / ${ENVIRONMENT})."

if [[ "${DELETE_STATE_FILE}" == "true" ]] && state_exists "${REMOTE_STATE_KEY}"; then
  timestamp="$(date -u +"%Y%m%dT%H%M%SZ")"
  backup_key="${REMOTE_STATE_KEY}.backup-${timestamp}"
  echo "==> Backing up state to s3://${TF_STATE_BUCKET}/${backup_key}"
  aws s3 cp "s3://${TF_STATE_BUCKET}/${REMOTE_STATE_KEY}" "s3://${TF_STATE_BUCKET}/${backup_key}"
  echo "==> Deleting state object s3://${TF_STATE_BUCKET}/${REMOTE_STATE_KEY}"
  aws s3 rm "s3://${TF_STATE_BUCKET}/${REMOTE_STATE_KEY}"
  echo "==> State file removed (backup retained)."
fi
