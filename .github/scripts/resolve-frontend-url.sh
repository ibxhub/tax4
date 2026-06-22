#!/usr/bin/env bash
# resolve-frontend-url.sh — browseable frontend URL from Terraform / infra outputs.
#
# Priority: frontend_site_url → frontend_cloudfront_url → custom domain →
#           cloudfront domain name → (optional) CloudFront distribution lookup.
#
# Env (all optional):
#   FRONTEND_SITE_URL, FRONTEND_CLOUDFRONT_URL, FRONTEND_CUSTOM_DOMAIN,
#   FRONTEND_CLOUDFRONT_DOMAIN, CLOUDFRONT_DISTRIBUTION_ID
#
# Writes GITHUB_OUTPUT url= when GITHUB_OUTPUT is set.

set -euo pipefail

trim() {
  printf '%s' "${1:-}" | head -n1 | tr -d '\r' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//'
}

url=""
SITE_IN="$(trim "${FRONTEND_SITE_URL:-}")"
CF_URL_IN="$(trim "${FRONTEND_CLOUDFRONT_URL:-}")"
CUSTOM_DOMAIN="$(trim "${FRONTEND_CUSTOM_DOMAIN:-}")"
CF_DOMAIN="$(trim "${FRONTEND_CLOUDFRONT_DOMAIN:-}")"
CF_DIST="$(trim "${CLOUDFRONT_DISTRIBUTION_ID:-}")"

if [ -n "${SITE_IN}" ]; then
  url="${SITE_IN}"
elif [ -n "${CF_URL_IN}" ]; then
  url="${CF_URL_IN}"
elif [ -n "${CUSTOM_DOMAIN}" ]; then
  case "${CUSTOM_DOMAIN}" in
    http://*|https://*) url="${CUSTOM_DOMAIN}" ;;
    *) url="https://${CUSTOM_DOMAIN}/" ;;
  esac
elif [ -n "${CF_DOMAIN}" ]; then
  url="https://${CF_DOMAIN}/"
fi

if [ -z "${url}" ] && [ -n "${CF_DIST}" ] && command -v aws >/dev/null 2>&1; then
  dn="$(aws cloudfront get-distribution --id "${CF_DIST}" \
    --query 'Distribution.DomainName' --output text 2>/dev/null || true)"
  dn="$(trim "${dn}")"
  if [ -n "${dn}" ] && [ "${dn}" != "None" ]; then
    url="https://${dn}/"
  fi
fi

if [ -n "${GITHUB_OUTPUT:-}" ]; then
  echo "url=${url}" >> "${GITHUB_OUTPUT}"
fi

if [ -n "${url}" ]; then
  echo "resolve-frontend-url: ${url}"
else
  echo "resolve-frontend-url: (empty — no Terraform frontend URL inputs)"
fi
