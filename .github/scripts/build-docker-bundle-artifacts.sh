#!/usr/bin/env bash
# Prepare fullstack ECS images before docker build.
#
# Dockerfiles should COPY the whole frontend/ tree (e.g. COPY frontend ./frontend),
# not only frontend/dist. When frontend has a build script, CI runs npm run build
# first so frontend/dist exists inside that folder before COPY.
#
# Skips host build when the Dockerfile already builds the UI (multi-stage node AS …).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=fullstack-layout.sh
source "${SCRIPT_DIR}/fullstack-layout.sh"
eval "$(bash "${SCRIPT_DIR}/resolve-docker-build.sh" --shell)"

_split_fullstack_has_backend() {
  [ -d backend ] || return 1
  [ -f backend/package.json ] || [ -f backend/requirements.txt ] || [ -f backend/go.mod ] || \
    [ -f backend/pom.xml ] || [ -f backend/pyproject.toml ] || [ -d backend/app ] || return 1
}

_split_fullstack_has_frontend() {
  [ -d frontend ] || return 1
  { [ -f frontend/package.json ] || [ -d frontend/src ]; } || return 1
}

_has_npm_build_script() {
  local pkg="$1"
  [ -f "${pkg}" ] && grep -qE '"build"[[:space:]]*:' "${pkg}" 2>/dev/null
}

_dockerfile_references_frontend() {
  local df="$1"
  [ -f "${df}" ] || return 1
  grep -qE '^[[:space:]]*COPY[[:space:]]+.*frontend' "${df}" 2>/dev/null
}

_dockerfile_builds_frontend_in_image() {
  local df="$1"
  [ -f "${df}" ] || return 1
  grep -qiE 'AS[[:space:]]+frontend|frontend-build|frontend_build' "${df}" 2>/dev/null && \
    grep -qiE '^[[:space:]]*FROM[[:space:]]+node' "${df}" 2>/dev/null
}

_should_prepare_frontend_bundle() {
  [ "${DOCKER_BUILD_CONTEXT}" = "." ] || return 1
  _dockerfile_builds_frontend_in_image "${DOCKERFILE_PATH}" && return 1
  if _dockerfile_references_frontend "${DOCKERFILE_PATH}"; then
    return 0
  fi
  case "$(classify_fullstack_layout 2>/dev/null || echo none)" in
    split|root-backend-frontend-folder) return 0 ;;
  esac
  return 1
}

if ! _should_prepare_frontend_bundle; then
  exit 0
fi

_fe_dir="$(frontend_docker_copy_path 2>/dev/null || echo frontend)"
_fe_pkg="${_fe_dir}/package.json"

echo "build-docker-bundle-artifacts: preparing ${_fe_dir}/ for ${DOCKERFILE_PATH} (context=${DOCKER_BUILD_CONTEXT}, layout=$(classify_fullstack_layout 2>/dev/null || echo none))" >&2
echo "build-docker-bundle-artifacts: Dockerfile should COPY ${_fe_dir}/ (whole folder) or multi-stage frontend-build; dist/ is produced here when applicable" >&2

if _has_npm_build_script "${_fe_pkg}"; then
  echo "build-docker-bundle-artifacts: npm ci + build in ${_fe_dir}/ (VITE_API_URL= for same-host ECS)" >&2
  (cd "${_fe_dir}" && VITE_API_URL= npm ci && VITE_API_URL= npm run build)
  if [ ! -d "${_fe_dir}/dist" ]; then
    echo "::error::${_fe_dir} npm run build did not produce ${_fe_dir}/dist — check frontend build script." >&2
    exit 1
  fi
elif [ -f "${_fe_pkg}" ] || [ -d "${_fe_dir}/src" ]; then
  echo "build-docker-bundle-artifacts: ${_fe_dir}/ has no npm build script — Docker will COPY folder as-is" >&2
fi

if _split_fullstack_has_backend && _has_npm_build_script backend/package.json; then
  echo "build-docker-bundle-artifacts: npm ci + build in backend/" >&2
  (cd backend && npm ci && npm run build)
fi
