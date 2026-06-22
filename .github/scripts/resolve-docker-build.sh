#!/usr/bin/env bash
# Resolve ECS Docker build: dockerfile path + build context for root vs backend/ layouts.
# When no Dockerfile exists yet, infers expected paths from repo layout (for analyze/Copilot).
# Writes dockerfile_path and docker_build_context to GITHUB_OUTPUT when set.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=fullstack-layout.sh
source "${SCRIPT_DIR}/fullstack-layout.sh"

_dockerfile_is_nginx_static() {
  local df="${1:-Dockerfile}"
  [ -f "${df}" ] || return 1
  grep -qiE 'nginx|nginxinc/nginx' "${df}" 2>/dev/null && \
    ! grep -qiE '^[[:space:]]*(CMD|ENTRYPOINT).*\b(node|python|uvicorn|gunicorn|java)\b' "${df}" 2>/dev/null
}

_dockerfile_is_api_runtime() {
  local df="${1:-Dockerfile}"
  [ -f "${df}" ] || return 1
  if _dockerfile_is_nginx_static "${df}"; then
    return 1
  fi
  grep -qiE '^[[:space:]]*FROM[[:space:]]+golang' "${df}" 2>/dev/null && return 0
  grep -qiE 'go build' "${df}" 2>/dev/null && return 0
  grep -qiE '^[[:space:]]*(CMD|ENTRYPOINT).*\b(node|python|uvicorn|gunicorn|java|tsx)\b' "${df}" 2>/dev/null && return 0
  grep -qiE '^[[:space:]]*(CMD|ENTRYPOINT).*\./' "${df}" 2>/dev/null && return 0
  grep -qE '^[[:space:]]*EXPOSE[[:space:]]+' "${df}" 2>/dev/null
}

_fullstack_repo_root_context() {
  _resolve_fullstack_docker_target
}

_has_runtime_in_dir() {
  local dir="$1"
  [ -d "${dir}" ] || return 1
  [ -f "${dir}/go.mod" ] && return 0
  [ -f "${dir}/package.json" ] && return 0
  [ -f "${dir}/requirements.txt" ] && return 0
  [ -f "${dir}/pom.xml" ] && return 0
  [ -d "${dir}/src" ] && return 0
  find "${dir}" \( -name node_modules -o -name .git \) -prune -o -type f -name '*.go' -print -quit 2>/dev/null | grep -q .
}

_infer_docker_build_defaults() {
  # Go / Python / Java at repo root → root Dockerfile
  if [ -f go.mod ] && { [ ! -f backend/go.mod ] || [ ! -d backend ]; }; then
    printf '%s\n' "Dockerfile" "."
    return 0
  fi
  if [ -f requirements.txt ] || [ -f pyproject.toml ] || [ -f pom.xml ]; then
    if [ ! -f backend/requirements.txt ] && [ ! -f backend/pyproject.toml ] && [ ! -f backend/pom.xml ]; then
      if _fullstack_repo_root_context; then
        return 0
      fi
      printf '%s\n' "Dockerfile" "."
      return 0
    fi
  fi
  # Node/Go/Python API under backend/
  if [ -f backend/go.mod ] || [ -f backend/package.json ] || [ -d backend/src ] || \
     [ -f backend/requirements.txt ] || [ -f backend/pyproject.toml ]; then
    if _fullstack_repo_root_context; then
      return 0
    fi
    printf '%s\n' "backend/Dockerfile" "backend"
    return 0
  fi
  if [ -f server/package.json ] || [ -f api/package.json ]; then
    printf '%s\n' "Dockerfile" "."
    return 0
  fi
  if _fullstack_repo_root_context; then
    return 0
  fi
  printf '%s\n' "Dockerfile" "."
}

_resolve_docker_build() {
  local root_df="Dockerfile"
  local backend_df="backend/Dockerfile"
  local root_runtime=false
  local backend_runtime=false

  [ -f "${root_df}" ] && _dockerfile_is_api_runtime "${root_df}" && root_runtime=true
  [ -f "${backend_df}" ] && _dockerfile_is_api_runtime "${backend_df}" && backend_runtime=true

  if [ "${root_runtime}" = true ] && { [ -f go.mod ] || [ -f requirements.txt ] || [ -f pom.xml ]; }; then
    if [ -f go.mod ] && grep -qiE 'golang|go build' "${root_df}" 2>/dev/null; then
      printf '%s\n' "${root_df}" "."
      return 0
    fi
    if [ ! -f backend/go.mod ] && [ ! -f backend/package.json ]; then
      if _fullstack_repo_root_context; then
        return 0
      fi
      printf '%s\n' "${root_df}" "."
      return 0
    fi
  fi

  if [ "${backend_runtime}" = true ] && _has_runtime_in_dir "backend"; then
    if _fullstack_repo_root_context; then
      return 0
    fi
    printf '%s\n' "${backend_df}" "backend"
    return 0
  fi

  if [ "${root_runtime}" = true ] && _has_runtime_in_dir "."; then
    if _fullstack_repo_root_context; then
      return 0
    fi
    printf '%s\n' "${root_df}" "."
    return 0
  fi

  if [ "${backend_runtime}" = true ]; then
    if _fullstack_repo_root_context; then
      return 0
    fi
    printf '%s\n' "${backend_df}" "backend"
    return 0
  fi

  if [ -f "${root_df}" ]; then
    if _fullstack_repo_root_context; then
      return 0
    fi
    printf '%s\n' "${root_df}" "."
    return 0
  fi

  if [ -f "${backend_df}" ]; then
    if _fullstack_repo_root_context; then
      return 0
    fi
    printf '%s\n' "${backend_df}" "backend"
    return 0
  fi

  if _fullstack_repo_root_context; then
    return 0
  fi

  return 1
}

if _resolved="$(_resolve_docker_build 2>/dev/null)"; then
  DOCKERFILE_PATH="$(printf '%s\n' "${_resolved}" | sed -n '1p')"
  DOCKER_BUILD_CONTEXT="$(printf '%s\n' "${_resolved}" | sed -n '2p')"
  echo "resolve-docker-build: dockerfile=${DOCKERFILE_PATH} context=${DOCKER_BUILD_CONTEXT}" >&2
else
  _infer_out="$(_infer_docker_build_defaults)"
  DOCKERFILE_PATH="$(printf '%s\n' "${_infer_out}" | sed -n '1p')"
  DOCKER_BUILD_CONTEXT="$(printf '%s\n' "${_infer_out}" | sed -n '2p')"
  echo "resolve-docker-build: inferred (no Dockerfile yet) dockerfile=${DOCKERFILE_PATH} context=${DOCKER_BUILD_CONTEXT}" >&2
fi

if [ -n "${GITHUB_OUTPUT:-}" ] && [ "${1:-}" != "--shell" ]; then
  {
    echo "dockerfile_path=${DOCKERFILE_PATH}"
    echo "docker_build_context=${DOCKER_BUILD_CONTEXT}"
  } >> "${GITHUB_OUTPUT}"
fi

if [ "${1:-}" = "--shell" ]; then
  printf 'DOCKERFILE_PATH=%q\nDOCKER_BUILD_CONTEXT=%q\n' "${DOCKERFILE_PATH}" "${DOCKER_BUILD_CONTEXT}"
else
  echo "${DOCKERFILE_PATH}"
  echo "${DOCKER_BUILD_CONTEXT}"
fi
