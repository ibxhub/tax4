#!/usr/bin/env bash
# validate-backend-infra-outputs.sh — Fail fast when Terraform outputs do not match the target environment.
#
# Required env:
#   ENVIRONMENT                 dev | prod
#   At least one of:
#     BACKEND_ECR_REPOSITORY_URL
#     BACKEND_ECS_CLUSTER_NAME
#     BACKEND_ECS_SERVICE_NAME
# Optional env (included in prod/dev scope checks when set):
#   BACKEND_API_PUBLIC_URL
#   BACKEND_ROUTE53_ALB_ALIAS_FQDN
#   BACKEND_API_SUBDOMAIN

set -euo pipefail

ENVIRONMENT="${ENVIRONMENT:-}"
ECR="${BACKEND_ECR_REPOSITORY_URL:-}"
CLUSTER="${BACKEND_ECS_CLUSTER_NAME:-}"
SERVICE="${BACKEND_ECS_SERVICE_NAME:-}"
API_URL="${BACKEND_API_PUBLIC_URL:-}"
ROUTE53="${BACKEND_ROUTE53_ALB_ALIAS_FQDN:-}"
SUBDOMAIN="${BACKEND_API_SUBDOMAIN:-}"
ALB_DNS="${BACKEND_ALB_DNS_NAME:-}"

trim() {
  printf '%s' "${1:-}" | head -n1 | tr -d '\r' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//'
}

ENVIRONMENT="$(trim "${ENVIRONMENT}")"
ECR="$(trim "${ECR}")"
CLUSTER="$(trim "${CLUSTER}")"
SERVICE="$(trim "${SERVICE}")"
API_URL="$(trim "${API_URL}")"
ROUTE53="$(trim "${ROUTE53}")"
SUBDOMAIN="$(trim "${SUBDOMAIN}")"
ALB_DNS="$(trim "${ALB_DNS}")"

if [[ -z "${ENVIRONMENT}" ]]; then
  echo "::error::validate-backend-infra-outputs: ENVIRONMENT is required (dev or prod)." >&2
  exit 1
fi

if [[ -z "${ECR}" && -z "${CLUSTER}" && -z "${SERVICE}" ]]; then
  echo "::error::Backend infra outputs are empty (environment=${ENVIRONMENT}). Need at least one of ecr_repository_url, ecs_cluster_name, or ecs_service_name from Terraform state. Re-run Infra — Backend or fix ABCD-Terraform-Deployment service.yml state key for this environment." >&2
  exit 1
fi

_env_lc="$(printf '%s' "${ENVIRONMENT}" | tr '[:upper:]' '[:lower:]')"

_is_dev_marker() {
  local v="$1"
  [[ -n "${v}" ]] && printf '%s' "${v}" | grep -qiE '(^|[^a-z0-9])dev([^a-z0-9]|$)|-dev\.|-dev/|/dev/|ecs-[^/]*-dev|ecr-[^/]*-dev'
}

# Shared platform ECS clusters; name may contain "-dev" but serves both app dev and prod stacks.
_is_platform_ecs_cluster() {
  local v="$1"
  [[ -n "${v}" ]] && printf '%s' "${v}" | grep -qiE '^okta-auth-(dev|prod)$|^wf-cluster-test-[0-9]+-(dev|prod)$'
}

# Legacy naming used {base}-prod for prod; canonical prod API is {base}-api.ibabcdhub.com (no -prod/-dev host label).
_is_legacy_prod_suffix_marker() {
  local v="$1"
  [[ -n "${v}" ]] && printf '%s' "${v}" | grep -qiE '(^|[^a-z0-9])prod([^a-z0-9]|$)|-prod\.|-prod/|ecs-[^/]*-prod|ecr-[^/]*-prod'
}

_has_canonical_prod_api_host() {
  local v
  for v in "${API_URL}" "${ROUTE53}"; do
    [[ -z "${v}" ]] && continue
    if printf '%s' "${v}" | grep -qiE '\.ibabcdhub\.com'; then
      if ! printf '%s' "${v}" | grep -qiE '[-.](dev|prod)\.ibabcdhub\.com'; then
        return 0
      fi
    fi
  done
  return 1
}

_any_dev_marker() {
  local v
  for v in "$@"; do
    _is_dev_marker "${v}" && return 0
  done
  return 1
}

_any_legacy_prod_marker() {
  local v
  for v in "$@"; do
    _is_legacy_prod_suffix_marker "${v}" && return 0
  done
  return 1
}

_prod_has_dev_scoped_output() {
  _any_dev_marker "${ECR}" "${SERVICE}" "${API_URL}" "${ROUTE53}" "${SUBDOMAIN}" && return 0
  if [[ -n "${CLUSTER}" ]] && ! _is_platform_ecs_cluster "${CLUSTER}" && _is_dev_marker "${CLUSTER}"; then
    return 0
  fi
  return 1
}

_prod_has_legacy_prod_host_or_subdomain() {
  _any_legacy_prod_marker "${API_URL}" "${ROUTE53}" "${SUBDOMAIN}" && return 0
  if _has_canonical_prod_api_host; then
    return 1
  fi
  _any_legacy_prod_marker "${ECR}" "${SERVICE}" "${CLUSTER}"
}

case "${_env_lc}" in
  prod|production)
    if _prod_has_dev_scoped_output; then
      echo "::error::Prod backend infra returned dev resources (ecr=${ECR:-n/a}, cluster=${CLUSTER:-n/a}, service=${SERVICE:-n/a}, api=${API_URL:-n/a}, route53=${ROUTE53:-n/a}). Use project names {base}-dev (dev) and {base} (prod) with distinct Terraform state per environment." >&2
      exit 1
    fi
    if _prod_has_legacy_prod_host_or_subdomain; then
      echo "::error::Prod backend infra still uses legacy -prod naming (ecr=${ECR:-n/a}, cluster=${CLUSTER:-n/a}, service=${SERVICE:-n/a}, api=${API_URL:-n/a}). Expected canonical host {base}-api.ibabcdhub.com (project-name without -prod). Re-run Infra on a branch with the prod naming fix." >&2
      exit 1
    fi
    ;;
  dev|development)
    _dev_scope=( "${ECR}" "${SERVICE}" "${API_URL}" "${ROUTE53}" "${SUBDOMAIN}" )
    if [[ -n "${CLUSTER}" ]] && ! _is_platform_ecs_cluster "${CLUSTER}"; then
      _dev_scope+=( "${CLUSTER}" )
    fi
    if ! _any_dev_marker "${_dev_scope[@]}"; then
      echo "::warning::Dev backend infra outputs do not look dev-scoped (ecr=${ECR:-n/a}, cluster=${CLUSTER:-n/a}, service=${SERVICE:-n/a}). Expected {base}-dev naming; verify project-name and environment inputs."
    fi
    ;;
  *)
    echo "::warning::validate-backend-infra-outputs: unknown ENVIRONMENT=${ENVIRONMENT}; skipped cross-check."
    ;;
esac

if [[ -n "${ALB_DNS}" ]] && printf '%s' "${ALB_DNS}" | grep -qiE '\.elb\.amazonaws\.com$'; then
  _alb_host="${ALB_DNS#https://}"; _alb_host="${_alb_host#http://}"; _alb_host="${_alb_host%%/*}"
  echo "::notice::validate-backend-infra-outputs: Okta/SharePoint upstream uses alb_dns_name=https://${_alb_host} — ignore Terraform upstream_url (branded api_public_url/route53 alias)."
elif [[ -n "${ROUTE53}" ]] && printf '%s' "${ROUTE53}" | grep -qiE '\.ibabcdhub\.com$'; then
  echo "::warning::validate-backend-infra-outputs: route53_alb_alias_fqdn=${ROUTE53} is set but alb_dns_name (*.elb.amazonaws.com) is missing — Okta upstream will fail until alb_dns_name is exported."
fi

echo "validate-backend-infra-outputs: OK for environment=${ENVIRONMENT} ecr=${ECR:-n/a} cluster=${CLUSTER:-n/a} service=${SERVICE:-n/a} alb_dns=${ALB_DNS:-n/a}"
