#!/usr/bin/env bash
# gh-read-infra-outputs.sh — Read deploy/infra outputs from an infra-provision workflow run.
#
# Required env:
#   GH_TOKEN, GITHUB_REPOSITORY, INFRA_RUN_ID
#
# Optional:
#   INFRA_ENVIRONMENT       dev | prod — prefer jobs for that env
#   INFRA_PROJECT_NAME      Terraform project-name (webhosting-s3-* fallback)
#   FALLBACK_S3_BUCKET      repo var override (AWS_S3_BUCKET_DEV / _PROD)
#
# Writes to GITHUB_OUTPUT (non-empty only):
#   upstream_url, frontend_site_url, frontend_bucket_id, frontend_cloudfront_distribution_id, ...

set -euo pipefail

if [[ -z "${GH_TOKEN:-}" ]] || [[ -z "${INFRA_RUN_ID:-}" ]]; then
  echo "::error::gh-read-infra-outputs: GH_TOKEN and INFRA_RUN_ID required." >&2
  exit 1
fi

export GH_TOKEN
REPO="${GITHUB_REPOSITORY}"
INFRA_RUN_ID="${INFRA_RUN_ID}"
INFRA_ENV="${INFRA_ENVIRONMENT:-dev}"
FALLBACK_S3_BUCKET="${FALLBACK_S3_BUCKET:-}"
INFRA_PROJECT_NAME="${INFRA_PROJECT_NAME:-}"

case "${INFRA_ENV}" in
  prod|production) ENV_JOB_RE='prod|production|CD — prod|backend — prod|frontend — prod' ;;
  *)               ENV_JOB_RE='dev|development|CD — dev|backend — dev|frontend — dev' ;;
esac
DEPLOY_JOB_RE='Deploy[[:space:]]*\((CD|Universal[[:space:]]+Deploy)'
FRONTEND_JOB_RE='frontend|Frontend|provision.frontend|Validate frontend|Infra \\(frontend'
BACKEND_JOB_RE='backend|Backend|provision.backend|Validate backend|Infra \\(backend'

sanitize_value() {
  local v
  v="$(printf '%s' "${1:-}" | tr -d '\r' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
  if [[ -z "${v}" || "${v}" == "null" ]]; then
    printf ''
  else
    printf '%s' "${v}"
  fi
}

is_valid_value() {
  local v
  v="$(sanitize_value "${1:-}")"
  [[ -n "${v}" ]]
}

have_output() {
  local k="$1"
  if [[ -z "${GITHUB_OUTPUT:-}" || ! -f "${GITHUB_OUTPUT}" ]]; then
    return 1
  fi
  grep -q "^${k}=" "${GITHUB_OUTPUT}" 2>/dev/null
}

write_out() {
  local k="$1" v="$2"
  v="$(sanitize_value "${v}")"
  if ! is_valid_value "${v}"; then
    echo "  [output] ${k}=<empty>"
    return 0
  fi
  if have_output "${k}"; then
    echo "  [output] ${k}=<keep existing>"
    return 0
  fi
  if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    echo "${k}=${v}" >> "${GITHUB_OUTPUT}"
  fi
  echo "  [output] ${k}=${v}"
}

fetch_jobs_json() {
  local run_id="$1"
  local out_file="$2"
  gh api "repos/${REPO}/actions/runs/${run_id}/jobs" --paginate 2>/dev/null \
    | jq -s '[.[].jobs // []] | flatten | [.[] | {name, completed_at, outputs: (.outputs // {})}]' \
    > "${out_file}" 2>/dev/null || echo '[]' > "${out_file}"
}

pick_output() {
  local jobs_file="$1" pattern="$2" key="$3"
  jq -r --arg pat "${pattern}" --arg k "${key}" --arg env_re "${ENV_JOB_RE}" '
    def out_val($o):
      if ($o | type) == "object" then ($o.value // $o // empty) else $o end;
    def valid($v):
      ($v | type) == "string" and ($v | length) > 0 and $v != "null";
    [.[] | select(.name | test($pat; "i"))
      | select((.outputs[$k] | out_val(.)) as $v | valid($v))
    ]
    | sort_by(
        if ($env_re | length) > 0 and (.name | test($env_re; "i")) then 0 else 1 end,
        .completed_at // ""
      )
    | last
    | if . == null then empty else (.outputs[$k] | out_val(.)) end
  ' "${jobs_file}" 2>/dev/null | head -n1 || true
}

pick_first_nonempty() {
  local jobs_file="$1" pattern="$2"
  shift 2
  local k val
  for k in "$@"; do
    val="$(sanitize_value "$(pick_output "${jobs_file}" "${pattern}" "${k}")")"
    if is_valid_value "${val}"; then
      printf '%s' "${val}"
      return 0
    fi
  done
  return 1
}

scan_any_bucket_output() {
  local jobs_file="$1"
  jq -r --arg env_re "${ENV_JOB_RE}" '
    def out_val($o):
      if ($o | type) == "object" then ($o.value // $o // empty) else $o end;
    [ .[]
      | select(
          ($env_re | length) == 0
          or (.name | test($env_re; "i"))
          or (.name | test("frontend|Frontend"; "i"))
        )
      | .outputs // {} | to_entries[]
      | select(.key | test("bucket"; "i"))
      | out_val(.value)
      | select(type == "string" and length > 0 and . != "null")
    ] | unique | .[0] // empty
  ' "${jobs_file}" 2>/dev/null | head -n1 || true
}

scan_any_cf_dist_output() {
  local jobs_file="$1"
  jq -r --arg env_re "${ENV_JOB_RE}" '
    def out_val($o):
      if ($o | type) == "object" then ($o.value // $o // empty) else $o end;
    [ .[]
      | select(
          ($env_re | length) == 0
          or (.name | test($env_re; "i"))
          or (.name | test("frontend|Frontend"; "i"))
        )
      | .outputs // {} | to_entries[]
      | select(.key | test("cloudfront.*distribution|distribution_id"; "i"))
      | out_val(.value)
      | select(type == "string" and length > 0 and . != "null")
    ] | unique | .[0] // empty
  ' "${jobs_file}" 2>/dev/null | head -n1 || true
}

linked_run_ids() {
  local parent_id="$1"
  local -a ids=()
  local suite head_sha

  ids+=("${parent_id}")

  suite="$(gh api "repos/${REPO}/actions/runs/${parent_id}" --jq '.check_suite_id' 2>/dev/null || true)"
  if [[ -n "${suite}" && "${suite}" != "null" ]]; then
    while IFS= read -r rid; do
      [[ -n "${rid}" ]] && ids+=("${rid}")
    done < <(gh api "repos/${REPO}/actions/runs?check_suite_id=${suite}&per_page=50" \
      --jq '.workflow_runs[].id' 2>/dev/null || true)
  fi

  head_sha="$(gh api "repos/${REPO}/actions/runs/${parent_id}" --jq '.head_sha' 2>/dev/null || true)"
  if [[ -n "${head_sha}" && "${head_sha}" != "null" ]]; then
    while IFS= read -r rid; do
      [[ -n "${rid}" && "${rid}" != "${parent_id}" ]] && ids+=("${rid}")
    done < <(gh api "repos/${REPO}/actions/runs?head_sha=${head_sha}&per_page=30" \
      --jq '.workflow_runs[].id' 2>/dev/null || true)
  fi

  printf '%s\n' "${ids[@]}" | awk 'NF && !seen[$0]++'
}

load_backend_from_handoff_artifact() {
  local run_id="$1"
  local hdir="/tmp/infra-handoff-read-${run_id}"
  rm -rf "${hdir}" 2>/dev/null || true
  if ! gh run download "${run_id}" --repo "${REPO}" --name infra-handoff -D "${hdir}" 2>/dev/null; then
    return 1
  fi
  if [[ ! -f "${hdir}/infra-handoff.json" ]]; then
    return 1
  fi
  case "${INFRA_ENV}" in
    prod|production)
      jq -r '
        .backend_ecr_repository_url_prod // .ecr_repository_url_prod //
        .backend_ecr_repository_url // .ecr_repository_url // empty
      ' "${hdir}/infra-handoff.json" | head -n1
      ;;
    *)
      jq -r '
        .backend_ecr_repository_url_dev // .ecr_repository_url_dev //
        .backend_ecr_repository_url // .ecr_repository_url // empty
      ' "${hdir}/infra-handoff.json" | head -n1
      ;;
  esac
}

load_backend_ecs_cluster_from_handoff_artifact() {
  local run_id="$1"
  local hdir="/tmp/infra-handoff-read-${run_id}"
  if [[ ! -f "${hdir}/infra-handoff.json" ]]; then
    rm -rf "${hdir}" 2>/dev/null || true
    gh run download "${run_id}" --repo "${REPO}" --name infra-handoff -D "${hdir}" 2>/dev/null || return 1
  fi
  if [[ ! -f "${hdir}/infra-handoff.json" ]]; then
    return 1
  fi
  case "${INFRA_ENV}" in
    prod|production)
      jq -r '
        .backend_ecs_cluster_name_prod // .ecs_cluster_name_prod //
        .backend_ecs_cluster_name // .ecs_cluster_name // empty
      ' "${hdir}/infra-handoff.json" | head -n1
      ;;
    *)
      jq -r '
        .backend_ecs_cluster_name_dev // .ecs_cluster_name_dev //
        .backend_ecs_cluster_name // .ecs_cluster_name // empty
      ' "${hdir}/infra-handoff.json" | head -n1
      ;;
  esac
}

load_backend_ecs_service_from_handoff_artifact() {
  local run_id="$1"
  local hdir="/tmp/infra-handoff-read-${run_id}"
  if [[ ! -f "${hdir}/infra-handoff.json" ]]; then
    rm -rf "${hdir}" 2>/dev/null || true
    gh run download "${run_id}" --repo "${REPO}" --name infra-handoff -D "${hdir}" 2>/dev/null || return 1
  fi
  if [[ ! -f "${hdir}/infra-handoff.json" ]]; then
    return 1
  fi
  case "${INFRA_ENV}" in
    prod|production)
      jq -r '
        .backend_ecs_service_name_prod // .ecs_service_name_prod //
        .backend_ecs_service_name // .ecs_service_name // empty
      ' "${hdir}/infra-handoff.json" | head -n1
      ;;
    *)
      jq -r '
        .backend_ecs_service_name_dev // .ecs_service_name_dev //
        .backend_ecs_service_name // .ecs_service_name // empty
      ' "${hdir}/infra-handoff.json" | head -n1
      ;;
  esac
}

pick_backend_output() {
  local canonical="$1"
  shift
  local alt key val
  for key in "$@"; do
    val="$(sanitize_value "$(pick_first_nonempty "${JOBS_FILE}" "${BACKEND_JOB_RE}" "${key}")")"
    if is_valid_value "${val}"; then
      printf '%s' "${val}"
      return 0
    fi
  done
  val="$(sanitize_value "$(pick_first_nonempty "${JOBS_FILE}" "${DEPLOY_JOB_RE}" "$@")")"
  if is_valid_value "${val}"; then
    printf '%s' "${val}"
    return 0
  fi
  return 1
}

load_bucket_from_handoff_artifact() {
  local run_id="$1"
  local hdir="/tmp/infra-handoff-read-${run_id}"
  rm -rf "${hdir}" 2>/dev/null || true
  if ! gh run download "${run_id}" --repo "${REPO}" --name infra-handoff -D "${hdir}" 2>/dev/null; then
    return 1
  fi
  if [[ ! -f "${hdir}/infra-handoff.json" ]]; then
    return 1
  fi
  case "${INFRA_ENV}" in
    prod|production)
      jq -r '.frontend_bucket_id_prod // .bucket_id_prod // empty' "${hdir}/infra-handoff.json" | head -n1
      ;;
    *)
      jq -r '.frontend_bucket_id_dev // .bucket_id_dev // empty' "${hdir}/infra-handoff.json" | head -n1
      ;;
  esac
}

infer_bucket_from_project() {
  local project="$1"
  project="${project//_/-}"
  [[ -z "${project}" ]] && return 1
  case "${INFRA_ENV}" in
    prod|production)
      case "${project}" in
        *-prod) project="${project%-prod}" ;;
      esac
      printf 'webhosting-s3-%s' "${project}"
      ;;
    *)
      case "${project}" in
        *-dev) printf 'webhosting-s3-%s' "${project}" ;;
        *) printf 'webhosting-s3-%s-dev' "${project}" ;;
      esac
      ;;
  esac
}

project_base_name() {
  local project="$1"
  project="${project//_/-}"
  [[ -z "${project}" ]] && return 1
  case "${INFRA_ENV}" in
    prod|production)
      case "${project}" in
        *-prod) project="${project%-prod}" ;;
      esac
      ;;
    *)
      case "${project}" in
        *-dev) project="${project%-dev}" ;;
      esac
      ;;
  esac
  printf '%s' "${project}"
}

infer_ecr_repo_from_project() {
  local project base
  project="${1:-}"
  base="$(project_base_name "${project}" || true)"
  [[ -z "${base}" ]] && return 1
  case "${INFRA_ENV}" in
    prod|production) printf '%s-api-prod' "${base}" ;;
    *) printf '%s-api-dev' "${base}" ;;
  esac
}

infer_ecs_service_from_project() {
  local project base
  project="${1:-}"
  base="$(project_base_name "${project}" || true)"
  [[ -z "${base}" ]] && return 1
  case "${INFRA_ENV}" in
    prod|production) printf '%s-prod' "${base}" ;;
    *) printf '%s-dev' "${base}" ;;
  esac
}

load_handoff_backend_field() {
  local run_id="$1" field="$2"
  local hdir="/tmp/infra-handoff-read-${run_id}"
  if [[ ! -f "${hdir}/infra-handoff.json" ]]; then
    rm -rf "${hdir}" 2>/dev/null || true
    gh run download "${run_id}" --repo "${REPO}" --name infra-handoff -D "${hdir}" 2>/dev/null || return 1
  fi
  if [[ ! -f "${hdir}/infra-handoff.json" ]]; then
    return 1
  fi
  case "${INFRA_ENV}" in
    prod|production)
      jq -r --arg f "${field}" '
        .[$f + "_prod"] // .[$f] // empty
      ' "${hdir}/infra-handoff.json" | head -n1
      ;;
    *)
      jq -r --arg f "${field}" '
        .[$f + "_dev"] // .[$f] // empty
      ' "${hdir}/infra-handoff.json" | head -n1
      ;;
  esac
}

# ── Collect jobs from parent + linked workflow runs (reusable workflows) ───────
JOBS_DIR="$(mktemp -d)"
JOBS_FILE="${JOBS_DIR}/all-jobs.json"
echo '[]' > "${JOBS_FILE}"
trap 'rm -rf "${JOBS_DIR}"' EXIT

while IFS= read -r rid; do
  [[ -z "${rid}" ]] && continue
  chunk_file="${JOBS_DIR}/chunk-${rid}.json"
  fetch_jobs_json "${rid}" "${chunk_file}"
  merged_file="${JOBS_DIR}/merged.json"
  jq -s 'add' "${JOBS_FILE}" "${chunk_file}" > "${merged_file}"
  mv "${merged_file}" "${JOBS_FILE}"
  path="$(gh api "repos/${REPO}/actions/runs/${rid}" --jq '.path // ""' 2>/dev/null || true)"
  echo "gh-read-infra-outputs: run ${rid} path=${path:-?} jobs=$(jq 'length' "${chunk_file}")"
done < <(linked_run_ids "${INFRA_RUN_ID}")

# ── URLs ──────────────────────────────────────────────────────────────────────
CF_URL=""
ALB_DNS="$(pick_first_nonempty "${JOBS_FILE}" "${BACKEND_JOB_RE}" \
  backend_alb_dns_name alb_dns_name)" || true
if [[ -z "${ALB_DNS}" ]]; then
  ALB_DNS="$(pick_first_nonempty "${JOBS_FILE}" "${BACKEND_JOB_RE}" \
    backend_route53_alb_alias_fqdn route53_alb_alias_fqdn)" || true
  if [[ -n "${ALB_DNS}" ]] && printf '%s' "${ALB_DNS}" | grep -qiE '\.ibabcdhub\.com'; then
    ALB_DNS=""
  fi
fi
if [[ -n "${ALB_DNS}" ]] && printf '%s' "${ALB_DNS}" | grep -qiE '\.elb\.amazonaws\.com$'; then
  case "${ALB_DNS}" in
    http://*|https://*) CF_URL="${ALB_DNS}" ;;
    *) CF_URL="https://${ALB_DNS}" ;;
  esac
fi
if [[ -z "${CF_URL}" ]]; then
  CF_URL="$(pick_first_nonempty "${JOBS_FILE}" "${FRONTEND_JOB_RE}" \
    frontend_cloudfront_url cloudfront_url)" || true
fi
if [[ -z "${CF_URL}" ]]; then
  CF_URL="$(pick_first_nonempty "${JOBS_FILE}" "${DEPLOY_JOB_RE}" sharepoint_upstream_url)" || true
  if [[ -n "${CF_URL}" ]] && printf '%s' "${CF_URL}" | grep -qiE '\.ibabcdhub\.com'; then
    CF_URL=""
  fi
fi
if [[ -z "${CF_URL}" ]]; then
  CF_URL="$(pick_first_nonempty "${JOBS_FILE}" "${DEPLOY_JOB_RE}" public_url)" || true
fi

LIVE_URL=""
LIVE_URL="$(pick_first_nonempty "${JOBS_FILE}" "${DEPLOY_JOB_RE}" sharepoint_live_url)" || true
if [[ -z "${LIVE_URL}" ]]; then
  LIVE_URL="$(pick_first_nonempty "${JOBS_FILE}" "${FRONTEND_JOB_RE}" \
    frontend_site_url site_url frontend_custom_domain_name)" || true
fi
if [[ -z "${LIVE_URL}" ]]; then
  LIVE_URL="$(pick_first_nonempty "${JOBS_FILE}" "${BACKEND_JOB_RE}" \
    backend_api_public_url api_public_url)" || true
fi
if [[ -z "${LIVE_URL}" ]]; then
  LIVE_URL="${CF_URL}"
fi

CF_URL="$(sanitize_value "${CF_URL}")"
LIVE_URL="$(sanitize_value "${LIVE_URL}")"

if [[ -n "${CF_URL}" ]] && printf '%s' "${CF_URL}" | grep -qiE '\.ibabcdhub\.com'; then
  echo "::notice::gh-read-infra-outputs: dropping branded host from upstream (${CF_URL})"
  CF_URL=""
fi

if is_valid_value "${CF_URL}"; then
  write_out "sharepoint_upstream_url" "${CF_URL}"
  write_out "upstream_url" "${CF_URL}"
  write_out "frontend_cloudfront_url" "${CF_URL}"
fi
if is_valid_value "${LIVE_URL}"; then
  write_out "sharepoint_live_url" "${LIVE_URL}"
  write_out "frontend_site_url" "${LIVE_URL}"
fi

# ── Bucket + CloudFront distribution ─────────────────────────────────────────
BUCKET_RESOLVED=""
CF_DIST_RESOLVED=""

BUCKET_RESOLVED="$(scan_any_bucket_output "${JOBS_FILE}")"
if [[ -z "${BUCKET_RESOLVED}" ]]; then
  BUCKET_RESOLVED="$(pick_first_nonempty "${JOBS_FILE}" "${FRONTEND_JOB_RE}" \
    frontend_bucket_id bucket_id s3_bucket_id s3_bucket)" || true
fi
if [[ -z "${BUCKET_RESOLVED}" ]]; then
  BUCKET_RESOLVED="$(pick_output "${JOBS_FILE}" "${FRONTEND_JOB_RE}" bucket_id)" || true
fi

CF_DIST_RESOLVED="$(scan_any_cf_dist_output "${JOBS_FILE}")"
if [[ -z "${CF_DIST_RESOLVED}" ]]; then
  CF_DIST_RESOLVED="$(pick_first_nonempty "${JOBS_FILE}" "${FRONTEND_JOB_RE}" \
    frontend_cloudfront_distribution_id cloudfront_distribution_id)" || true
fi

if [[ -z "${BUCKET_RESOLVED}" ]]; then
  BUCKET_RESOLVED="$(load_bucket_from_handoff_artifact "${INFRA_RUN_ID}" | tr -d '\r' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' || true)"
  if [[ -n "${BUCKET_RESOLVED}" && "${BUCKET_RESOLVED}" != "null" ]]; then
    echo "gh-read-infra-outputs: bucket from infra-handoff artifact on run ${INFRA_RUN_ID}"
  else
    BUCKET_RESOLVED=""
  fi
fi

if [[ -z "${BUCKET_RESOLVED}" && -n "${FALLBACK_S3_BUCKET}" ]]; then
  BUCKET_RESOLVED="${FALLBACK_S3_BUCKET}"
  echo "gh-read-infra-outputs: using FALLBACK_S3_BUCKET env"
fi

if [[ -z "${BUCKET_RESOLVED}" && -n "${INFRA_PROJECT_NAME}" ]]; then
  BUCKET_RESOLVED="$(infer_bucket_from_project "${INFRA_PROJECT_NAME}" || true)"
  if [[ -n "${BUCKET_RESOLVED}" ]]; then
    echo "::notice::gh-read-infra-outputs: inferred S3 bucket ${BUCKET_RESOLVED} from project-name ${INFRA_PROJECT_NAME} (verify in AWS console)."
  fi
fi

BUCKET_RESOLVED="$(sanitize_value "${BUCKET_RESOLVED}")"
CF_DIST_RESOLVED="$(sanitize_value "${CF_DIST_RESOLVED}")"
is_valid_value "${BUCKET_RESOLVED}" && write_out "frontend_bucket_id" "${BUCKET_RESOLVED}"
is_valid_value "${CF_DIST_RESOLVED}" && write_out "frontend_cloudfront_distribution_id" "${CF_DIST_RESOLVED}"

declare -A _BACKEND_KEYS=(
  [backend_api_public_url]="backend_api_public_url api_public_url"
  [backend_api_subdomain]="backend_api_subdomain api_subdomain"
  [backend_ecr_repository_url]="backend_ecr_repository_url ecr_repository_url"
  [backend_ecs_cluster_name]="backend_ecs_cluster_name ecs_cluster_name"
  [backend_ecs_service_name]="backend_ecs_service_name ecs_service_name"
  [backend_alb_dns_name]="backend_alb_dns_name alb_dns_name"
  [backend_route53_alb_alias_fqdn]="backend_route53_alb_alias_fqdn route53_alb_alias_fqdn"
)

for canonical in \
  backend_api_public_url \
  backend_api_subdomain \
  backend_ecr_repository_url \
  backend_ecs_cluster_name \
  backend_ecs_service_name \
  backend_alb_dns_name \
  backend_route53_alb_alias_fqdn; do
  # shellcheck disable=SC2206
  aliases=( ${_BACKEND_KEYS[$canonical]} )
  val="$(sanitize_value "$(pick_backend_output "${canonical}" "${aliases[@]}")")" || true
  if ! is_valid_value "${val}"; then
    case "${canonical}" in
      backend_ecr_repository_url)
        val="$(sanitize_value "$(load_backend_from_handoff_artifact "${INFRA_RUN_ID}" || true)")"
        ;;
      backend_ecs_cluster_name)
        val="$(sanitize_value "$(load_backend_ecs_cluster_from_handoff_artifact "${INFRA_RUN_ID}" || true)")"
        ;;
      backend_ecs_service_name)
        val="$(sanitize_value "$(load_backend_ecs_service_from_handoff_artifact "${INFRA_RUN_ID}" || true)")"
        ;;
      *)
        val="$(sanitize_value "$(load_handoff_backend_field "${INFRA_RUN_ID}" "${canonical}" || true)")"
        ;;
    esac
  fi
  if ! is_valid_value "${val}" && [[ -n "${INFRA_PROJECT_NAME}" ]]; then
    case "${canonical}" in
      backend_ecr_repository_url)
        val="$(infer_ecr_repo_from_project "${INFRA_PROJECT_NAME}" || true)"
        if is_valid_value "${val}"; then
          echo "::notice::gh-read-infra-outputs: inferred ECR repository ${val} from project-name ${INFRA_PROJECT_NAME} (verify in AWS console)."
        fi
        ;;
      backend_ecs_service_name)
        val="$(infer_ecs_service_from_project "${INFRA_PROJECT_NAME}" || true)"
        if is_valid_value "${val}"; then
          echo "::notice::gh-read-infra-outputs: inferred ECS service ${val} from project-name ${INFRA_PROJECT_NAME} (verify in AWS console)."
        fi
        ;;
    esac
  fi
  if is_valid_value "${val}"; then
    case "${canonical}" in
      backend_alb_dns_name)
        if ! printf '%s' "${val}" | grep -qiE '\.elb\.amazonaws\.com$'; then
          echo "::notice::gh-read-infra-outputs: ignoring non-ELB backend_alb_dns_name (${val})"
          val=""
        fi
        ;;
    esac
    [[ -n "${val}" ]] && write_out "${canonical}" "${val}"
  fi
done

if [[ -z "${BUCKET_RESOLVED}" ]]; then
  echo "::warning::gh-read-infra-outputs: frontend_bucket_id not found for run ${INFRA_RUN_ID} (env=${INFRA_ENV})."
  echo "  Tried: linked workflow runs, job outputs, infra-handoff artifact, FALLBACK_S3_BUCKET, project-name inference."
  echo "  Set repository variables AWS_S3_BUCKET_DEV / AWS_S3_BUCKET_PROD, or reset InfraSuccess and re-run Terraform once."
  jq -r '[.[].name] | unique | .[]' "${JOBS_FILE}" 2>/dev/null | sed 's/^/  job: /' || true
fi

if [[ -z "${LIVE_URL:-}" && -z "${CF_URL:-}" ]]; then
  echo "::warning::gh-read-infra-outputs: no public/site URL for env=${INFRA_ENV} in run ${INFRA_RUN_ID}."
fi
