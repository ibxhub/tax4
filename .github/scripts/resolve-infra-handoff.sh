#!/usr/bin/env bash
# resolve-infra-handoff.sh — Load S3/CloudFront/URLs from a prior infra run or infra-handoff artifact.
#
# Required env:
#   GH_TOKEN, GITHUB_REPOSITORY, INFRA_RUN_ID, INFRA_ENVIRONMENT (dev|prod)
#
# Optional:
#   INFRA_PROJECT_NAME        Terraform project-name ({base}-dev / {base})
#   FALLBACK_S3_BUCKET        AWS_S3_BUCKET_DEV / AWS_S3_BUCKET_PROD from caller
#   REQUIRE_FRONTEND_BUCKET   true — fail if frontend_bucket_id cannot be resolved
#
# Writes to GITHUB_OUTPUT when set (via gh-read-infra-outputs.sh).

set -euo pipefail

if [[ -z "${GH_TOKEN:-}" ]] || [[ -z "${INFRA_RUN_ID:-}" ]]; then
  echo "::error::resolve-infra-handoff: GH_TOKEN and INFRA_RUN_ID required." >&2
  exit 1
fi

export GH_TOKEN
REPO="${GITHUB_REPOSITORY}"
RUN_ID="${INFRA_RUN_ID}"
ENV="${INFRA_ENVIRONMENT:-dev}"

write_out() {
  local k="$1" v="$2"
  v="$(printf '%s' "${v}" | tr -d '\r' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
  if [[ -n "${GITHUB_OUTPUT:-}" && -n "${v}" && "${v}" != "null" ]]; then
    echo "${k}=${v}" >> "${GITHUB_OUTPUT}"
  fi
  echo "  [output] ${k}=${v}"
}

have_output() {
  local k="$1"
  if [[ -z "${GITHUB_OUTPUT:-}" || ! -f "${GITHUB_OUTPUT}" ]]; then
    return 1
  fi
  grep -q "^${k}=" "${GITHUB_OUTPUT}" 2>/dev/null
}

is_elb_host() {
  printf '%s' "${1:-}" | grep -qiE '\.elb\.amazonaws\.com$'
}

is_ibabcdhub_branded_host() {
  printf '%s' "${1:-}" | grep -qiE '\.ibabcdhub\.com$'
}

is_infra_upstream_url() {
  local raw="$1"
  local h="${raw#https://}"; h="${h#http://}"; h="${h%%/*}"
  [[ -z "${h}" ]] && return 1
  is_elb_host "${h}" && return 0
  printf '%s' "${h}" | grep -qiE '(^|\.)([a-z0-9]+\.)?cloudfront\.net$'
}

HDIR="/tmp/infra-handoff-${RUN_ID}"
rm -rf "${HDIR}" 2>/dev/null || true

if gh run download "${RUN_ID}" --repo "${REPO}" --name infra-handoff -D "${HDIR}" 2>/dev/null \
  && [[ -f "${HDIR}/infra-handoff.json" ]]; then
  echo "resolve-infra-handoff: loaded artifact from run ${RUN_ID}"
  case "${ENV}" in
    prod|production)
      LIVE="$(jq -r '.frontend_site_url_prod // .public_url_prod // .sharepoint_live_url_prod // empty' "${HDIR}/infra-handoff.json")"
      CF="$(jq -r '.upstream_url_prod // .sharepoint_upstream_url_prod // empty' "${HDIR}/infra-handoff.json")"
      BUCKET="$(jq -r '.frontend_bucket_id_prod // .bucket_id_prod // empty' "${HDIR}/infra-handoff.json")"
      CF_DIST="$(jq -r '.frontend_cloudfront_distribution_id_prod // .cloudfront_distribution_id_prod // empty' "${HDIR}/infra-handoff.json")"
      CF_DOMAIN="$(jq -r '.frontend_cloudfront_domain_name_prod // .cloudfront_domain_name_prod // empty' "${HDIR}/infra-handoff.json")"
      CUSTOM_DOMAIN="$(jq -r '.frontend_custom_domain_name_prod // .custom_domain_name_prod // empty' "${HDIR}/infra-handoff.json")"
      BACK_API="$(jq -r '.backend_api_public_url_prod // .backend_api_public_url // empty' "${HDIR}/infra-handoff.json")"
      BACK_ELB="$(jq -r '.backend_alb_dns_name_prod // .backend_alb_dns_name // .alb_dns_name_prod // empty' "${HDIR}/infra-handoff.json")"
      BACK_ROUTE53="$(jq -r '.backend_route53_alb_alias_fqdn_prod // .backend_route53_alb_alias_fqdn // empty' "${HDIR}/infra-handoff.json")"
      BACK_SUB="$(jq -r '.backend_api_subdomain_prod // .backend_api_subdomain // empty' "${HDIR}/infra-handoff.json")"
      BACK_ECR="$(jq -r '.backend_ecr_repository_url_prod // .ecr_repository_url_prod // .backend_ecr_repository_url // .ecr_repository_url // empty' "${HDIR}/infra-handoff.json")"
      BACK_CLUSTER="$(jq -r '.backend_ecs_cluster_name_prod // .ecs_cluster_name_prod // .backend_ecs_cluster_name // .ecs_cluster_name // empty' "${HDIR}/infra-handoff.json")"
      BACK_SERVICE="$(jq -r '.backend_ecs_service_name_prod // .ecs_service_name_prod // .backend_ecs_service_name // .ecs_service_name // empty' "${HDIR}/infra-handoff.json")"
      ;;
    *)
      LIVE="$(jq -r '.frontend_site_url_dev // .public_url_dev // .sharepoint_live_url_dev // empty' "${HDIR}/infra-handoff.json")"
      CF="$(jq -r '.upstream_url_dev // .sharepoint_upstream_url_dev // empty' "${HDIR}/infra-handoff.json")"
      BUCKET="$(jq -r '.frontend_bucket_id_dev // .bucket_id_dev // empty' "${HDIR}/infra-handoff.json")"
      CF_DIST="$(jq -r '.frontend_cloudfront_distribution_id_dev // .cloudfront_distribution_id_dev // empty' "${HDIR}/infra-handoff.json")"
      CF_DOMAIN="$(jq -r '.frontend_cloudfront_domain_name_dev // .cloudfront_domain_name_dev // empty' "${HDIR}/infra-handoff.json")"
      CUSTOM_DOMAIN="$(jq -r '.frontend_custom_domain_name_dev // .custom_domain_name_dev // empty' "${HDIR}/infra-handoff.json")"
      BACK_API="$(jq -r '.backend_api_public_url_dev // .backend_api_public_url // empty' "${HDIR}/infra-handoff.json")"
      BACK_ELB="$(jq -r '.backend_alb_dns_name_dev // .backend_alb_dns_name // .alb_dns_name_dev // empty' "${HDIR}/infra-handoff.json")"
      BACK_ROUTE53="$(jq -r '.backend_route53_alb_alias_fqdn_dev // .backend_route53_alb_alias_fqdn // empty' "${HDIR}/infra-handoff.json")"
      BACK_SUB="$(jq -r '.backend_api_subdomain_dev // .backend_api_subdomain // empty' "${HDIR}/infra-handoff.json")"
      BACK_ECR="$(jq -r '.backend_ecr_repository_url_dev // .ecr_repository_url_dev // .backend_ecr_repository_url // .ecr_repository_url // empty' "${HDIR}/infra-handoff.json")"
      BACK_CLUSTER="$(jq -r '.backend_ecs_cluster_name_dev // .ecs_cluster_name_dev // .backend_ecs_cluster_name // .ecs_cluster_name // empty' "${HDIR}/infra-handoff.json")"
      BACK_SERVICE="$(jq -r '.backend_ecs_service_name_dev // .ecs_service_name_dev // .backend_ecs_service_name // .ecs_service_name // empty' "${HDIR}/infra-handoff.json")"
      ;;
  esac

  # Drop stale branded upstream from handoff (live URL must not round-trip as upstream).
  if [[ -n "${CF}" && "${CF}" != "null" ]] && ! is_infra_upstream_url "${CF}"; then
    echo "resolve-infra-handoff: ignoring non-infra upstream in artifact: ${CF}"
    CF=""
  fi
  if [[ -z "${CF}" || "${CF}" == "null" ]] && [[ -n "${BACK_ELB}" && "${BACK_ELB}" != "null" ]] && is_elb_host "${BACK_ELB}"; then
    CF="https://${BACK_ELB#https://}"
    CF="${CF#http://}"
    CF="https://${CF%%/*}"
  fi

  [[ -n "${LIVE}" && "${LIVE}" != "null" ]] && write_out "frontend_site_url" "${LIVE}"
  if [[ -n "${CF}" && "${CF}" != "null" ]] && is_infra_upstream_url "${CF}"; then
    write_out "frontend_cloudfront_url" "${CF}"
    write_out "sharepoint_upstream_url" "${CF}"
    write_out "upstream_url" "${CF}"
  fi
  [[ -n "${BACK_API}" && "${BACK_API}" != "null" ]] && write_out "backend_api_public_url" "${BACK_API}"
  if [[ -n "${BACK_ELB}" && "${BACK_ELB}" != "null" ]] && is_elb_host "${BACK_ELB}"; then
    write_out "backend_alb_dns_name" "${BACK_ELB}"
  fi
  if [[ -n "${BACK_ROUTE53}" && "${BACK_ROUTE53}" != "null" ]]; then
    write_out "backend_route53_alb_alias_fqdn" "${BACK_ROUTE53}"
  fi
  [[ -n "${BACK_SUB}" && "${BACK_SUB}" != "null" ]] && write_out "backend_api_subdomain" "${BACK_SUB}"
  [[ -n "${BACK_ECR}" && "${BACK_ECR}" != "null" ]] && write_out "backend_ecr_repository_url" "${BACK_ECR}"
  [[ -n "${BACK_CLUSTER}" && "${BACK_CLUSTER}" != "null" ]] && write_out "backend_ecs_cluster_name" "${BACK_CLUSTER}"
  [[ -n "${BACK_SERVICE}" && "${BACK_SERVICE}" != "null" ]] && write_out "backend_ecs_service_name" "${BACK_SERVICE}"
  [[ -n "${BUCKET}" && "${BUCKET}" != "null" ]] && write_out "frontend_bucket_id" "${BUCKET}"
  [[ -n "${CF_DIST}" && "${CF_DIST}" != "null" ]] && write_out "frontend_cloudfront_distribution_id" "${CF_DIST}"
  [[ -n "${CF_DOMAIN}" && "${CF_DOMAIN}" != "null" ]] && write_out "frontend_cloudfront_domain_name" "${CF_DOMAIN}"
  [[ -n "${CUSTOM_DOMAIN}" && "${CUSTOM_DOMAIN}" != "null" ]] && write_out "frontend_custom_domain_name" "${CUSTOM_DOMAIN}"
else
  echo "resolve-infra-handoff: no infra-handoff artifact on run ${RUN_ID} — will query job outputs"
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export INFRA_RUN_ID="${RUN_ID}"
export INFRA_ENVIRONMENT="${ENV}"
export INFRA_PROJECT_NAME="${INFRA_PROJECT_NAME:-}"
export FALLBACK_S3_BUCKET="${FALLBACK_S3_BUCKET:-}"

# Fill any missing fields from linked workflow runs / repo vars / project-name inference.
bash "${SCRIPT_DIR}/gh-read-infra-outputs.sh"

if [[ "${REQUIRE_FRONTEND_BUCKET:-false}" == "true" ]] && ! have_output "frontend_bucket_id"; then
  echo "::error::resolve-infra-handoff: no S3 bucket for env=${ENV} from run ${RUN_ID}. Set repo vars AWS_S3_BUCKET_DEV / AWS_S3_BUCKET_PROD, or reset InfraSuccess and re-run Infra (frontend) once so bucket_id is recorded." >&2
  exit 1
fi
