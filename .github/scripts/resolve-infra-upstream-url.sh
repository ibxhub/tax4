#!/usr/bin/env bash
# resolve-infra-upstream-url.sh — Pick Okta/SharePoint upstream URL from infra outputs.
#
# Required env (from workflow needs.infra-terraform.outputs):
#   UPSTREAM_URL, BACKEND_API_PUBLIC_URL, BACKEND_ALB_DNS_NAME (Terraform alb_dns_name — ELB DNS)
#   BACKEND_ROUTE53_ALB_ALIAS_FQDN (Route53/custom domain — not Okta upstream)
#   FRONTEND_SITE_URL, FRONTEND_CLOUDFRONT_URL
#   BACKEND_ECS_CLUSTER_NAME, BACKEND_ECS_SERVICE_NAME, AWS_REGION
#
# Writes to GITHUB_OUTPUT when set:
#   upstream_url, upstream_source

set -euo pipefail

trim() { printf '%s' "${1:-}" | tr -d '\r' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//'; }

to_https_url() {
  local raw="$(trim "$1")"
  [[ -z "${raw}" ]] && return 0
  raw="${raw#https://}"
  raw="${raw#http://}"
  raw="${raw%/}"
  printf 'https://%s' "${raw}"
}

host_from_url() {
  local raw="$(trim "$1")"
  [[ -z "${raw}" ]] && return 0
  raw="${raw#https://}"
  raw="${raw#http://}"
  printf '%s' "${raw%%/*}"
}

is_elb_host() {
  printf '%s' "${1:-}" | grep -qiE '\.elb\.amazonaws\.com$'
}

is_cloudfront_host() {
  printf '%s' "${1:-}" | grep -qiE '(^|//|\.)([a-z0-9]+\.)?cloudfront\.net'
}

is_ibabcdhub_branded_host() {
  printf '%s' "${1:-}" | grep -qiE '\.ibabcdhub\.com$'
}

is_infra_upstream_host() {
  local h="$(host_from_url "$1")"
  [[ -z "${h}" ]] && return 1
  is_elb_host "${h}" && return 0
  is_cloudfront_host "$1" && return 0
  return 1
}

_lookup_alb_from_ecs() {
  local cluster="$(trim "${BACKEND_ECS_CLUSTER_NAME:-}")"
  local service="$(trim "${BACKEND_ECS_SERVICE_NAME:-}")"
  local region="$(trim "${AWS_REGION:-us-west-1}")"
  [[ -z "${cluster}" || -z "${service}" ]] && return 1
  command -v aws >/dev/null 2>&1 || return 1

  local tg_arn lb_arn dns
  tg_arn="$(aws ecs describe-services --cluster "${cluster}" --services "${service}" \
    --region "${region}" \
    --query 'services[0].loadBalancers[0].targetGroupArn' --output text 2>/dev/null || true)"
  tg_arn="$(trim "${tg_arn}")"
  [[ -z "${tg_arn}" || "${tg_arn}" == "None" ]] && return 1

  lb_arn="$(aws elbv2 describe-target-groups --target-group-arns "${tg_arn}" \
    --region "${region}" \
    --query 'TargetGroups[0].LoadBalancerArns[0]' --output text 2>/dev/null || true)"
  lb_arn="$(trim "${lb_arn}")"
  [[ -z "${lb_arn}" || "${lb_arn}" == "None" ]] && return 1

  dns="$(aws elbv2 describe-load-balancers --load-balancer-arns "${lb_arn}" \
    --region "${region}" \
    --query 'LoadBalancers[0].DNSName' --output text 2>/dev/null || true)"
  dns="$(trim "${dns}")"
  [[ -z "${dns}" || "${dns}" == "None" ]] && return 1
  to_https_url "${dns}"
}

UP="$(trim "${UPSTREAM_URL:-}")"
SOURCE="upstream_url"
ELB_DNS="$(trim "${BACKEND_ALB_DNS_NAME:-}")"
ROUTE53="$(trim "${BACKEND_ROUTE53_ALB_ALIAS_FQDN:-}")"
BE="$(trim "${BACKEND_API_PUBLIC_URL:-}")"
SITE="$(trim "${FRONTEND_SITE_URL:-}")"
CF="$(trim "${FRONTEND_CLOUDFRONT_URL:-}")"
UP_HOST="$(host_from_url "${UP}")"
SITE_HOST="$(host_from_url "${SITE}")"

# Terraform: alb_dns_name = *.elb.amazonaws.com; route53_alb_alias_fqdn = branded *.ibabcdhub.com
ALB=""
ALB_HOST=""
for _cand in "${ELB_DNS}" "${ROUTE53}"; do
  _h="$(host_from_url "${_cand}")"
  if [[ -n "${_h}" ]] && is_elb_host "${_h}"; then
    ALB="${_cand}"
    ALB_HOST="${_h}"
    break
  fi
done

echo "::notice::resolve-infra-upstream-url: in upstream_url=${UP:-<empty>} alb_dns_name=${ELB_DNS:-<empty>} route53=${ROUTE53:-<empty>} elb_pick=${ALB:-<empty>} backend_api=${BE:-<empty>} cloudfront=${CF:-<empty>} live=${SITE:-<empty>}"

# Drop branded / non-infra upstream from SharePoint or handoff (must not forward Okta to itself).
if [[ -n "${UP_HOST}" ]] && ! is_infra_upstream_host "${UP}"; then
  echo "::notice::resolve-infra-upstream-url: ignoring non-infra upstream host ${UP_HOST}"
  UP=""
  UP_HOST=""
fi

# ALB DNS name always wins when Terraform/handoff provides it.
if [[ -n "${ALB_HOST}" ]] && is_elb_host "${ALB_HOST}"; then
  UP="$(to_https_url "${ALB}")"
  if [[ "${ALB}" == "${ELB_DNS}" ]] || [[ "$(host_from_url "${ALB}")" == "$(host_from_url "${ELB_DNS}")" ]]; then
    SOURCE="backend_alb_dns_name"
  else
    SOURCE="backend_route53_alb_alias_fqdn"
  fi
  UP_HOST="${ALB_HOST}"
fi

if [[ -z "${UP_HOST}" ]]; then
  if [[ -n "${CF}" ]] && is_infra_upstream_host "${CF}"; then
    UP="$(to_https_url "${CF}")"; SOURCE="frontend_cloudfront_url"
    UP_HOST="$(host_from_url "${UP}")"
  elif [[ -n "${BE}" ]] && is_elb_host "$(host_from_url "${BE}")"; then
    UP="$(to_https_url "${BE}")"; SOURCE="backend_api_public_url"
    UP_HOST="$(host_from_url "${UP}")"
  elif [[ -n "${UPSTREAM_URL:-}" ]] && is_elb_host "$(host_from_url "${UPSTREAM_URL}")"; then
    UP="$(to_https_url "${UPSTREAM_URL}")"; SOURCE="upstream_url_elb"
    UP_HOST="$(host_from_url "${UP}")"
  fi
fi

if [[ -z "${UP_HOST}" ]]; then
  ecs_up="$(_lookup_alb_from_ecs || true)"
  if [[ -n "${ecs_up}" ]] && is_elb_host "$(host_from_url "${ecs_up}")"; then
    UP="${ecs_up}"; SOURCE="ecs_service_alb_dns"
    UP_HOST="$(host_from_url "${UP}")"
    echo "::notice::resolve-infra-upstream-url: resolved ELB from ECS service → ${UP}"
  fi
fi

if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  echo "upstream_url=${UP}" >> "${GITHUB_OUTPUT}"
  echo "upstream_source=${SOURCE}" >> "${GITHUB_OUTPUT}"
fi

if [[ -z "${UP}" ]]; then
  echo "::warning::resolve-infra-upstream-url: no upstream URL from infra outputs."
  if [[ -n "${ROUTE53}" ]] && is_ibabcdhub_branded_host "$(host_from_url "${ROUTE53}")"; then
    if [[ -z "${ELB_DNS}" ]] || ! is_elb_host "$(host_from_url "${ELB_DNS}")"; then
      echo "::error::Only route53_alb_alias_fqdn is set (branded *.ibabcdhub.com). Okta upstream needs Terraform alb_dns_name (*.elb.amazonaws.com). Re-run Infra — Backend after updating IT-GithubActions/infra-provision-backend.yml." >&2
    fi
  fi
else
  echo "resolve-infra-upstream-url: ${UP} (${SOURCE})"
fi
