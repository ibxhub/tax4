#!/usr/bin/env bash
# resolve-sharepoint-urls.sh — Split URLs for SharePoint columns.
#
#   upstream_url  → Technical origin (CloudFront *.cloudfront.net or ALB *.elb.amazonaws.com)
#   live_url      → Branded / public URL (custom domain or api_public_url)
#
# Env (from deploy-cd / infra outputs):
#   FRONTEND_CLOUDFRONT_URL, FRONTEND_CLOUDFRONT_DOMAIN, FRONTEND_CUSTOM_DOMAIN, FRONTEND_SITE_URL
#   CLOUDFRONT_DISTRIBUTION_ID
#   BACKEND_API_PUBLIC_URL, BACKEND_API_SUBDOMAIN, BACKEND_ALB_DNS_NAME, BACKEND_ROUTE53_ALB_ALIAS_FQDN
#   BACKEND_ECS_CLUSTER_NAME, BACKEND_ECS_SERVICE_NAME, AWS_REGION
#   PUBLIC_URL_FALLBACK
#
# Writes GITHUB_OUTPUT: upstream_url, live_url

set -euo pipefail

trim() {
  printf '%s' "${1:-}" | head -n1 | tr -d '\r' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//'
}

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

is_cloudfront_host() {
  printf '%s' "${1:-}" | grep -qiE '(^|//|\.)([a-z0-9]+\.)?cloudfront\.net'
}

is_elb_host() {
  # e.g. name-1234567890.us-west-1.elb.amazonaws.com (region before .elb., not after)
  printf '%s' "${1:-}" | grep -qiE '\.elb\.amazonaws\.com$'
}

is_aws_infra_host() {
  local h="$(host_from_url "$1")"
  [[ -z "${h}" ]] && return 1
  is_elb_host "${h}" && return 0
  printf '%s' "${h}" | grep -qiE '\.amazonaws\.com$'
}

# Branded app host (Okta/custom domain) — live URL only, never Okta upstream.
is_ibabcdhub_branded_host() {
  printf '%s' "${1:-}" | grep -qiE '\.ibabcdhub\.com$'
}

_pick_elb_upstream() {
  local raw="$1"
  local h="$(host_from_url "${raw}")"
  [[ -n "${h}" ]] && is_elb_host "${h}" || return 1
  to_https_url "${raw}"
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
  _pick_elb_upstream "${dns}"
}

# ── Upstream: CloudFront distribution (frontend) ─────────────────────────────
UPSTREAM=""
CF_URL="$(trim "${FRONTEND_CLOUDFRONT_URL:-}")"
CF_DOMAIN="$(trim "${FRONTEND_CLOUDFRONT_DOMAIN:-}")"
CF_DIST="$(trim "${CLOUDFRONT_DISTRIBUTION_ID:-}")"

if [[ -n "${CF_URL}" ]]; then
  cf_host="$(host_from_url "${CF_URL}")"
  if is_cloudfront_host "${cf_host}" || is_elb_host "${cf_host}"; then
    UPSTREAM="$(to_https_url "${CF_URL}")"
  fi
elif [[ -n "${CF_DOMAIN}" ]]; then
  cf_host="$(host_from_url "${CF_DOMAIN}")"
  if is_cloudfront_host "${cf_host}" || is_elb_host "${cf_host}"; then
    UPSTREAM="$(to_https_url "${CF_DOMAIN}")"
  fi
fi

if [[ -z "${UPSTREAM}" ]] && [[ -n "${CF_DIST}" ]] && command -v aws >/dev/null 2>&1; then
  dn="$(aws cloudfront get-distribution --id "${CF_DIST}" \
    --query 'Distribution.DomainName' --output text 2>/dev/null || true)"
  dn="$(trim "${dn}")"
  if [[ -n "${dn}" && "${dn}" != "None" ]]; then
    UPSTREAM="https://${dn}"
  fi
fi

# ── Upstream: ALB DNS (backend) — prefer Terraform alb_dns_name over route53 alias ─
BACK_ELB="$(trim "${BACKEND_ALB_DNS_NAME:-}")"
BACK_ALB="$(trim "${BACKEND_ROUTE53_ALB_ALIAS_FQDN:-}")"
BACK_API="$(trim "${BACKEND_API_PUBLIC_URL:-}")"
BACK_SUB="$(trim "${BACKEND_API_SUBDOMAIN:-}")"

if [[ -z "${UPSTREAM}" && -n "${BACK_ELB}" ]]; then
  UPSTREAM="$(_pick_elb_upstream "${BACK_ELB}" || true)"
fi
if [[ -z "${UPSTREAM}" && -n "${BACK_ALB}" ]]; then
  UPSTREAM="$(_pick_elb_upstream "${BACK_ALB}" || true)"
fi

if [[ -z "${UPSTREAM}" && -n "${BACK_API}" ]]; then
  UPSTREAM="$(_pick_elb_upstream "${BACK_API}" || true)"
fi
if [[ -z "${UPSTREAM}" ]]; then
  UPSTREAM="$(_lookup_alb_from_ecs || true)"
  [[ -n "${UPSTREAM}" ]] && echo "::notice::resolve-sharepoint-urls: upstream from ECS service → ${UPSTREAM}"
fi

# ── Live: custom domain (frontend) ───────────────────────────────────────────
LIVE=""
CUSTOM="$(trim "${FRONTEND_CUSTOM_DOMAIN:-}")"
SITE="$(trim "${FRONTEND_SITE_URL:-}")"

if [[ -n "${CUSTOM}" ]]; then
  LIVE="$(to_https_url "${CUSTOM}")"
elif [[ -n "${SITE}" ]] && ! is_cloudfront_host "${SITE}"; then
  LIVE="$(to_https_url "${SITE}")"
elif [[ -n "${SITE}" ]]; then
  LIVE="$(to_https_url "${SITE}")"
fi

PUB="$(trim "${PUBLIC_URL_FALLBACK:-}")"
if [[ -z "${LIVE}" && -n "${PUB}" ]] && ! is_cloudfront_host "${PUB}" && ! is_elb_host "${PUB}"; then
  LIVE="$(to_https_url "${PUB}")"
fi

# ── Live: branded API URL (backend) — never ELB / infra hostnames ─────────────
if [[ -z "${LIVE}" ]]; then
  api_host="$(host_from_url "${BACK_API}")"
  if [[ -n "${BACK_SUB}" ]] && { [[ -z "${api_host}" ]] || is_elb_host "${api_host}" || is_aws_infra_host "${BACK_API}"; }; then
    LIVE="$(to_https_url "${BACK_SUB}")"
  elif [[ -n "${BACK_API}" ]] && ! is_elb_host "${api_host}" && ! is_aws_infra_host "${BACK_API}"; then
    LIVE="$(to_https_url "${BACK_API}")"
  elif [[ -n "${BACK_SUB}" ]]; then
    LIVE="$(to_https_url "${BACK_SUB}")"
  fi
fi

# Never use branded/Okta host as upstream (SharePoint copy-paste or stale Route53 alias).
if [[ -n "${UPSTREAM}" ]]; then
  up_host="$(host_from_url "${UPSTREAM}")"
  if is_ibabcdhub_branded_host "${up_host}"; then
    UPSTREAM=""
  fi
fi
if [[ -n "${UPSTREAM}" && -n "${LIVE}" ]]; then
  if [[ "$(host_from_url "${UPSTREAM}")" == "$(host_from_url "${LIVE}")" ]]; then
    UPSTREAM=""
  fi
fi
if [[ -z "${UPSTREAM}" && -n "${BACK_ELB}" ]]; then
  UPSTREAM="$(_pick_elb_upstream "${BACK_ELB}" || true)"
fi
if [[ -z "${UPSTREAM}" && -n "${BACK_ALB}" ]]; then
  UPSTREAM="$(_pick_elb_upstream "${BACK_ALB}" || true)"
fi
if [[ -z "${UPSTREAM}" && -n "${BACK_API}" ]]; then
  UPSTREAM="$(_pick_elb_upstream "${BACK_API}" || true)"
fi
if [[ -z "${UPSTREAM}" ]]; then
  UPSTREAM="$(_lookup_alb_from_ecs || true)"
fi

if [[ -n "${UPSTREAM}" && -n "${LIVE}" ]] && [[ "$(host_from_url "${UPSTREAM}")" == "$(host_from_url "${LIVE}")" ]]; then
  echo "::warning::resolve-sharepoint-urls: upstream still matches live URL — use Terraform alb_dns_name (*.elb.amazonaws.com) for upstream."
fi
if [[ -z "${UPSTREAM}" && -n "${LIVE}" ]]; then
  echo "::warning::resolve-sharepoint-urls: live URL set but no ELB/CloudFront upstream — Okta may forward to the wrong origin."
fi

# Final guard — never emit branded host as upstream (Terraform upstream_url / route53 alias).
if [[ -n "${UPSTREAM}" ]]; then
  _final_up_host="$(host_from_url "${UPSTREAM}")"
  if is_ibabcdhub_branded_host "${_final_up_host}" || { [[ -n "${LIVE}" ]] && [[ "${_final_up_host}" == "$(host_from_url "${LIVE}")" ]]; }; then
    echo "::error::resolve-sharepoint-urls: refusing branded/live URL as upstream (${UPSTREAM}) — need Terraform alb_dns_name (*.elb.amazonaws.com)."
    UPSTREAM=""
    if [[ -n "${BACK_ELB}" ]]; then
      UPSTREAM="$(_pick_elb_upstream "${BACK_ELB}" || true)"
    fi
  fi
fi

if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  echo "upstream_url=${UPSTREAM}" >> "${GITHUB_OUTPUT}"
  echo "live_url=${LIVE}" >> "${GITHUB_OUTPUT}"
fi

echo "resolve-sharepoint-urls: upstream=${UPSTREAM:-<empty>} live=${LIVE:-<empty>}"
