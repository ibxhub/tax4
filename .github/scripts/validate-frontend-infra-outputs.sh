#!/usr/bin/env bash
# validate-frontend-infra-outputs.sh — Fail fast when Terraform outputs do not match the target environment.
#
# Required env:
#   ENVIRONMENT          dev | prod
#   FRONTEND_BUCKET_ID   from infra (bucket_id)
# Optional env:
#   FRONTEND_SITE_URL    site_url or custom domain

set -euo pipefail

ENVIRONMENT="${ENVIRONMENT:-}"
BUCKET="${FRONTEND_BUCKET_ID:-}"
SITE="${FRONTEND_SITE_URL:-}"

trim() {
  printf '%s' "${1:-}" | head -n1 | tr -d '\r' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//'
}

ENVIRONMENT="$(trim "${ENVIRONMENT}")"
BUCKET="$(trim "${BUCKET}")"
SITE="$(trim "${SITE}")"

if [[ -z "${ENVIRONMENT}" ]]; then
  echo "::error::validate-frontend-infra-outputs: ENVIRONMENT is required (dev or prod)." >&2
  exit 1
fi

if [[ -z "${BUCKET}" ]]; then
  echo "::error::frontend_bucket_id is empty after provision (environment=${ENVIRONMENT}). Infra must export bucket_id from Terraform state (terraform output) even when apply reports 0 changes. Re-run Infra — Frontend or fix ABCD-Terraform-Deployment frontend.yml state key for this environment." >&2
  exit 1
fi

_env_lc="$(printf '%s' "${ENVIRONMENT}" | tr '[:upper:]' '[:lower:]')"

_is_dev_marker() {
  local v="$1"
  [[ -n "${v}" ]] && printf '%s' "${v}" | grep -qiE '(^|[^a-z0-9])dev([^a-z0-9]|$)|-dev\.|-dev/|/dev/|webhosting-s3-[^/]*-dev'
}

# Legacy naming used {base}-prod for prod; canonical prod URL is {base}.ibabcdhub.com (no -prod label).
_is_legacy_prod_suffix_marker() {
  local v="$1"
  [[ -n "${v}" ]] && printf '%s' "${v}" | grep -qiE '(^|[^a-z0-9])prod([^a-z0-9]|$)|-prod\.|-prod/|webhosting-s3-[^/]*-prod'
}

case "${_env_lc}" in
  prod|production)
    if _is_dev_marker "${BUCKET}" || _is_dev_marker "${SITE}"; then
      echo "::error::Prod frontend infra returned dev resources (bucket_id=${BUCKET}, site_url=${SITE:-n/a}). Use project names {base}-dev (dev) and {base} (prod) with distinct Terraform state per environment. If plan showed resources to add but apply was 0/0/0, plan and apply likely used different state keys — fix ABCD-Terraform-Deployment." >&2
      exit 1
    fi
    if _is_legacy_prod_suffix_marker "${BUCKET}" || _is_legacy_prod_suffix_marker "${SITE}"; then
      echo "::error::Prod frontend infra still uses legacy -prod naming (bucket_id=${BUCKET}, site_url=${SITE:-n/a}). Expected canonical host {base}.ibabcdhub.com (project-name without -prod). Re-run Infra on a branch with the prod naming fix (project-name e.g. pmo-roadmap, not pmo-roadmap-prod). Terraform state key changes from frontend/prod/{base}-prod/ to frontend/prod/{base}/ — you may need a fresh apply or state migration; the old -prod hostname will keep serving until the new stack exists." >&2
      exit 1
    fi
    ;;
  dev|development)
    if ! _is_dev_marker "${BUCKET}" && ! _is_dev_marker "${SITE}"; then
      echo "::warning::Dev frontend infra outputs do not look dev-scoped (bucket_id=${BUCKET}). Expected {base}-dev naming; verify project-name and environment inputs."
    fi
    ;;
  *)
    echo "::warning::validate-frontend-infra-outputs: unknown ENVIRONMENT=${ENVIRONMENT}; skipped cross-check."
    ;;
esac

echo "validate-frontend-infra-outputs: OK for environment=${ENVIRONMENT} bucket_id=${BUCKET}"
