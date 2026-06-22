#!/usr/bin/env bash
# claude-deploy-config.sh — Generate Dockerfile/Makefile via Claude CLI,
# commit to BASE_BRANCH (replaces copilot-issue.sh assign/poll/merge flow).
#
# Required env:
#   ANTHROPIC_API_KEY
#   GH_TOKEN
#   REPO              owner/repo
#   BASE_BRANCH       branch to commit on
#
# Optional env:
#   SCAFFOLD_FILE     path to scaffold markdown (default: deploy-scaffold.md)
#   NORMALIZE_UPLOADED_HTML  "true" to run normalize-uploaded-html-index.sh
#   CLAUDE_MAX_RETRIES       default 2
#   APP_NAME, AWS_REGION, AWS_ACCOUNT  for ECS Makefile hints (static S3 omits region/account)
#   PROJECT_TYPE, FRONTEND_PROJECT_TYPE, REPO_SHAPE, etc. — stack signals for prompt
#
# Outputs (GITHUB_OUTPUT):
#   claude_status     success | no-changes | failed
#   files_changed     count
#   commit_sha        short sha when committed

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

_out() {
  local k="$1" v="$2"
  if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    echo "${k}=${v}" >> "${GITHUB_OUTPUT}"
  fi
  echo "  [output] ${k}=${v}"
}

_summary() {
  if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
    echo "$*" >> "${GITHUB_STEP_SUMMARY}"
  fi
}

if [[ -z "${REPO:-}" ]]; then
  echo "::error::claude-deploy-config: REPO is required (owner/repo)." >&2
  exit 1
fi

if [[ -z "${BASE_BRANCH:-}" ]]; then
  echo "::error::claude-deploy-config: BASE_BRANCH is required." >&2
  exit 1
fi

if [[ -z "${ANTHROPIC_API_KEY:-}" ]]; then
  echo "::error::claude-deploy-config: ANTHROPIC_API_KEY is required." >&2
  exit 1
fi

SCAFFOLD_FILE="${SCAFFOLD_FILE:-deploy-scaffold.md}"
CLAUDE_MAX_RETRIES="${CLAUDE_MAX_RETRIES:-2}"
APP_NAME="${APP_NAME:-$(basename "${REPO}" | tr '[:upper:]' '[:lower:]' | sed 's/[^a-z0-9-]/-/g' | sed 's/--*/-/g' | sed 's/^-//;s/-$//')}"
# CI should set AWS_REGION (vars.AWS_REGION / secrets.AWS_REGION); default matches deploy-cd / infra.
AWS_REGION="${AWS_REGION:-us-west-1}"
AWS_ACCOUNT="${AWS_ACCOUNT:-}"

export GH_TOKEN="${GH_TOKEN:-${GITHUB_TOKEN:-}}"
if [[ -z "${GH_TOKEN}" ]]; then
  echo "::error::claude-deploy-config: GH_TOKEN required for push." >&2
  exit 1
fi

echo "claude-deploy-config: AWS_REGION=${AWS_REGION} (from CI or pipeline default)"

_is_ecs_makefile() {
  [[ "${HAS_BACKEND:-false}" == "true" ]] && return 0
  case "${PROJECT_TYPE:-}" in
    *ecs*|go-server*|python-server*|java-springboot|react-bff-ecs|dotnet-api) return 0 ;;
  esac
  return 1
}

if _is_ecs_makefile; then
  MAKEFILE_VARS_HINT="$(cat <<VARS
ECS Makefile variables (include in generated Makefile):
  APP_NAME ?= ${APP_NAME}
  AWS_REGION ?= ${AWS_REGION}
VARS
)"
  if [[ -n "${AWS_ACCOUNT}" ]]; then
    MAKEFILE_VARS_HINT="${MAKEFILE_VARS_HINT}"$'\n'"  AWS_ACCOUNT ?= ${AWS_ACCOUNT}"
  fi
  MAKEFILE_VARS_HINT="${MAKEFILE_VARS_HINT}"$'\n'"  ECR_REPO = \$(AWS_ACCOUNT).dkr.ecr.\$(AWS_REGION).amazonaws.com/\$(APP_NAME)"
  MAKEFILE_TARGETS_HINT="ECS: build, test, lint, ecr-login, push, ecs-deploy, deploy, clean"
else
  MAKEFILE_VARS_HINT="Static S3 Makefile: do NOT define AWS_REGION or AWS_ACCOUNT — CI sets region via OIDC/credentials and passes S3_BUCKET + CLOUDFRONT_DISTRIBUTION_ID at deploy time."
  MAKEFILE_TARGETS_HINT="Static: build, test, lint, sync, invalidate, deploy, clean — use S3_BUCKET and CLOUDFRONT_DISTRIBUTION_ID only (not CF_DIST_ID)."
fi

SCAFFOLD_BODY="_No scaffold file — infer from repo layout._"
if [[ -f "${SCAFFOLD_FILE}" ]]; then
  SCAFFOLD_BODY="$(cat "${SCAFFOLD_FILE}")"
fi

PROMPT="$(cat <<EOF
Analyze this repository and generate deployment configuration ONLY.

## Stack signals (from CI — use these exactly)
- project_type: ${PROJECT_TYPE:-unknown}
- frontend_project_type: ${FRONTEND_PROJECT_TYPE:-}
- repo_shape: ${REPO_SHAPE:-unknown}
- has_frontend: ${HAS_FRONTEND:-false}
- has_backend: ${HAS_BACKEND:-false}
- backend_required: ${BACKEND_REQUIRED:-false}
- deployment_mode: ${DEPLOYMENT_MODE:-unknown}
- fullstack_layout: ${FULLSTACK_LAYOUT:-none}
- backend_root: ${BACKEND_ROOT:-.}
- frontend_root: ${FRONTEND_ROOT:-.}
- dockerfile_path: ${DOCKERFILE_PATH:-Dockerfile}
- docker_build_context: ${DOCKER_BUILD_CONTEXT:-.}
- port: ${PORT:-8074}
- health_check_path: ${HEALTH_CHECK_PATH:-/ping}
- secrets_manager_required: ${SECRETS_MANAGER_REQUIRED:-false}
- container_secret_keys: ${CONTAINER_SECRET_KEYS:-}
- aws_region (CI): ${AWS_REGION}

## Scaffold requirements
${SCAFFOLD_BODY}

## Rules (CRITICAL)
- ZERO file moves. Dockerfile/Makefile must work with repo AS-IS.
- Deploy artifacts ONLY: Dockerfile, .dockerignore, Makefile. No app source changes.
- Do NOT add Terraform, infra/, CloudFormation, or new .github/ workflows.
- Do NOT add .env files or real secrets.
- Makefile MUST use tabs; include .PHONY for all targets.
- Static S3 deploy: Makefile \`deploy\` must use env vars \$(S3_BUCKET) and \$(CLOUDFRONT_DISTRIBUTION_ID).
- Static S3 Makefile: do NOT add AWS_REGION or AWS_ACCOUNT variables (region comes from CI credentials).
- Go: use \`FROM golang:alpine\` + \`ENV GOTOOLCHAIN=auto\` (do NOT pin golang:1.xx).
- Node/Python/Java: do NOT pin stale majors (node:18, python:3.11) — CI patches FROM at deploy.
- Fullstack split (frontend/ + backend/): \`docker build -f backend/Dockerfile .\` with \`COPY frontend ./frontend\` — never \`COPY ../frontend/dist\`.
- Fullstack Option B (backend serves UI): ONE ECS image only — no S3 Makefile for UI.
- Static-only (no backend): Makefile only — NO Dockerfile/nginx.
- If files already exist, improve them; preserve custom Makefile targets.
- Do NOT touch anything under .github/

## Makefile targets (when applicable)
${MAKEFILE_TARGETS_HINT}
${MAKEFILE_VARS_HINT}
EOF
)"

_run_claude() {
  claude --print --dangerously-skip-permissions "${PROMPT}"
}

_attempt=0
while [[ "${_attempt}" -lt "${CLAUDE_MAX_RETRIES}" ]]; do
  _attempt=$((_attempt + 1))
  echo "claude-deploy-config: attempt ${_attempt}/${CLAUDE_MAX_RETRIES}"
  if _run_claude; then
    break
  fi
  if [[ "${_attempt}" -ge "${CLAUDE_MAX_RETRIES}" ]]; then
    _out "claude_status" "failed"
    echo "::error::Claude CLI failed after ${CLAUDE_MAX_RETRIES} attempts."
    exit 1
  fi
  sleep 15
done

if [[ "${NORMALIZE_UPLOADED_HTML:-false}" == "true" ]]; then
  chmod +x "${SCRIPT_DIR}/normalize-uploaded-html-index.sh"
  "${SCRIPT_DIR}/normalize-uploaded-html-index.sh" || true
fi

if [[ -f Dockerfile ]]; then
  if ! grep -qE '^[[:space:]]*HEALTHCHECK' Dockerfile; then
    echo "::warning::Dockerfile missing HEALTHCHECK — deploy may still work but ABCD expects one."
  fi
fi

if make -n deploy >/dev/null 2>&1; then
  echo "claude-deploy-config: make -n deploy OK"
elif [[ -n "${FRONTEND_ROOT:-}" ]] && [[ "${FRONTEND_ROOT}" != "." ]] && [[ -f "${FRONTEND_ROOT}/Makefile" ]]; then
  if make -n -C "${FRONTEND_ROOT}" deploy >/dev/null 2>&1; then
    echo "claude-deploy-config: make -C ${FRONTEND_ROOT} -n deploy OK"
  fi
fi

git add -A -- ':!.github' ':!deploy-scaffold.md'
if git diff --staged --quiet; then
  _out "claude_status" "no-changes"
  _out "files_changed" "0"
  _summary "### Claude deploy config — no new changes"
  exit 0
fi

FILES="$(git diff --staged --name-only | wc -l | tr -d ' ')"
git commit -m "feat: generate deploy config (claude-cli) [skip ci]"
git push origin "HEAD:${BASE_BRANCH}"

SHA="$(git rev-parse --short HEAD)"
_out "claude_status" "success"
_out "files_changed" "${FILES}"
_out "commit_sha" "${SHA}"

_summary "### Claude deploy config"
_summary "- Branch: \`${BASE_BRANCH}\`"
_summary "- Files: ${FILES}"
_summary "- Commit: \`${SHA}\`"
