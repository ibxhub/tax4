#!/usr/bin/env bash
# Read runtime versions from app repo manifests (go.mod, package.json, pyproject.toml, pom.xml, …).
# Used by detect-stack.sh, prepare-docker-build.sh, and CI setup-* steps.
# Searches backend/, server/, api/ when versions are not found at build context root.
set -euo pipefail

_runtime_ctx() {
  printf '%s' "${1:-.}" | sed 's#/*$##'
}

_find_file_in_ctx() {
  local ctx name
  ctx="$(_runtime_ctx "$1")"
  name="$2"
  if [ -f "${ctx}/${name}" ]; then
    echo "${ctx}/${name}"
    return 0
  fi
  if [ "${ctx}" != "." ] && [ -f "${name}" ]; then
    echo "${name}"
    return 0
  fi
  return 1
}

_runtime_search_dirs() {
  local ctx="$(_runtime_ctx "${1:-.}")"
  local d seen=""
  for d in "${ctx}" . backend server api apps/api; do
    [ "${d}" = "." ] || [ -d "${d}" ] || continue
    case " ${seen} " in
      *" ${d} "*) continue ;;
    esac
    seen="${seen} ${d}"
    printf '%s\n' "${d}"
  done
}

_first_semver_mm() {
  printf '%s' "${1:-}" | grep -oE '[0-9]+\.[0-9]+' | head -1 || true
}

_first_semver_m() {
  printf '%s' "${1:-}" | grep -oE '[0-9]+' | head -1 || true
}

detect_go_version() {
  local ctx="${1:-.}"
  local mod d
  for d in $(_runtime_search_dirs "${ctx}"); do
    mod="$(_find_file_in_ctx "${d}" "go.mod" || true)"
    [ -n "${mod}" ] || continue
    grep -E '^[[:space:]]*go[[:space:]]+[0-9]' "${mod}" 2>/dev/null \
      | head -1 | awk '{print $2}' | grep -oE '^[0-9]+\.[0-9]+' && return 0
  done
  return 1
}

detect_go_toolchain() {
  local ctx="${1:-.}"
  local mod d
  for d in $(_runtime_search_dirs "${ctx}"); do
    mod="$(_find_file_in_ctx "${d}" "go.mod" || true)"
    [ -n "${mod}" ] || continue
    grep -E '^toolchain[[:space:]]+' "${mod}" 2>/dev/null | head -1 | awk '{print $2}' && return 0
  done
  return 1
}

detect_go_toolchain_env() {
  local ctx="${1:-.}"
  local tc
  tc="$(detect_go_toolchain "${ctx}" || true)"
  if [ -n "${tc}" ]; then
    printf '%s' "${tc}"
    return 0
  fi
  if [ -n "$(detect_go_version "${ctx}" || true)" ]; then
    printf 'auto'
    return 0
  fi
  return 1
}

detect_node_version() {
  local ctx="${1:-.}"
  local d f pkg raw ver path
  for d in $(_runtime_search_dirs "${ctx}"); do
    for f in .nvmrc .node-version; do
      path="$(_find_file_in_ctx "${d}" "${f}" 2>/dev/null || true)"
      [ -n "${path}" ] || continue
      ver="$(head -1 "${path}" | tr -d '[:space:]vV' | grep -oE '^[0-9]+(\.[0-9]+)?(\.[0-9]+)?' || true)"
      [ -n "${ver}" ] && { echo "${ver}"; return 0; }
    done
    for pkg in "${d}/package.json" package.json "${d}/server/package.json" server/package.json \
      "${d}/backend/package.json" backend/package.json; do
      [ -f "${pkg}" ] || continue
      raw="$(grep -E '"node"[[:space:]]*:' "${pkg}" 2>/dev/null | head -1 \
        | sed -E 's/.*"node"[[:space:]]*:[[:space:]]*"([^"]*)".*/\1/' || true)"
      [ -z "${raw}" ] && continue
      ver="$(_first_semver_mm "${raw}")"
      [ -z "${ver}" ] && ver="$(_first_semver_m "${raw}")"
      [ -n "${ver}" ] && { echo "${ver}"; return 0; }
    done
  done
  return 1
}

detect_python_version() {
  local ctx="${1:-.}"
  local d f ver raw path
  for d in $(_runtime_search_dirs "${ctx}"); do
    for f in .python-version runtime.txt; do
      path="$(_find_file_in_ctx "${d}" "${f}" 2>/dev/null || true)"
      [ -n "${path}" ] || continue
      ver="$(head -1 "${path}" | tr -d '[:space:]v' | grep -oE '^[0-9]+\.[0-9]+' || true)"
      [ -n "${ver}" ] && { echo "${ver}"; return 0; }
    done
    for f in "${d}/pyproject.toml" pyproject.toml "${d}/requirements.txt" requirements.txt; do
      [ -f "${f}" ] || continue
      if [[ "${f}" == *requirements.txt ]]; then
        raw="$(grep -iE '^python[[:space:]]*~?=' "${f}" 2>/dev/null | head -1 \
          | grep -oE '[0-9]+\.[0-9]+' | head -1 || true)"
        ver="${raw}"
      else
        raw="$(grep -E 'requires-python[[:space:]]*=' "${f}" 2>/dev/null | head -1 \
          | sed -E 's/.*requires-python[[:space:]]*=[[:space:]]*"([^"]*)".*/\1/' || true)"
        ver="$(_first_semver_mm "${raw}")"
      fi
      [ -n "${ver}" ] && { echo "${ver}"; return 0; }
    done
  done
  return 1
}

detect_java_version() {
  local ctx="${1:-.}"
  local d pom ver gradle
  for d in $(_runtime_search_dirs "${ctx}"); do
    pom="$(_find_file_in_ctx "${d}" "pom.xml" || true)"
    if [ -n "${pom}" ]; then
      ver="$(grep -E '<(java\.version|maven\.compiler\.(source|release))>' "${pom}" 2>/dev/null \
        | head -1 | sed -E 's/.*>([0-9]+).*/\1/' || true)"
      [ -n "${ver}" ] && { echo "${ver}"; return 0; }
    fi
    for gradle in "${d}/build.gradle" "${d}/build.gradle.kts" build.gradle build.gradle.kts; do
      [ -f "${gradle}" ] || continue
      ver="$(grep -E 'sourceCompatibility|JavaVersion|toolchain' "${gradle}" 2>/dev/null | head -1 \
        | grep -oE '[0-9]+' | head -1 || true)"
      [ -n "${ver}" ] && { echo "${ver}"; return 0; }
    done
  done
  return 1
}

# Docker Hub-style tags (major/minor) derived from repo manifests — not hardcoded in git.
docker_node_image_ref() {
  local ver="${1:-}"
  local major
  [ -n "${ver}" ] || return 1
  major="$(printf '%s' "${ver}" | grep -oE '^[0-9]+' | head -1)"
  [ -n "${major}" ] && printf 'node:%s-alpine' "${major}"
}

docker_python_image_ref() {
  local ver="${1:-}"
  local mm
  [ -n "${ver}" ] || return 1
  mm="$(printf '%s' "${ver}" | grep -oE '^[0-9]+\.[0-9]+' | head -1)"
  [ -z "${mm}" ] && mm="$(printf '%s' "${ver}" | grep -oE '^[0-9]+' | head -1)"
  [ -n "${mm}" ] && printf 'python:%s-slim' "${mm}"
}

docker_java_image_ref() {
  local ver="${1:-}"
  [ -n "${ver}" ] || return 1
  printf 'eclipse-temurin:%s-jre-alpine' "$(printf '%s' "${ver}" | grep -oE '^[0-9]+' | head -1)"
}

emit_runtime_versions() {
  local ctx="${1:-.}"
  GO_VERSION="$(detect_go_version "${ctx}" || true)"
  GO_TOOLCHAIN="$(detect_go_toolchain "${ctx}" || true)"
  NODE_VERSION="$(detect_node_version "${ctx}" || true)"
  PYTHON_VERSION="$(detect_python_version "${ctx}" || true)"
  JAVA_VERSION="$(detect_java_version "${ctx}" || true)"
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  shell_mode=false
  ctx="."
  if [ "${1:-}" = "--shell" ]; then
    shell_mode=true
    shift
  fi
  [ -n "${1:-}" ] && ctx="$1"
  emit_runtime_versions "${ctx}"
  if [ "${shell_mode}" = true ]; then
    printf 'GO_VERSION=%q\nGO_TOOLCHAIN=%q\nNODE_VERSION=%q\nPYTHON_VERSION=%q\nJAVA_VERSION=%q\n' \
      "${GO_VERSION}" "${GO_TOOLCHAIN}" "${NODE_VERSION}" "${PYTHON_VERSION}" "${JAVA_VERSION}"
  else
    echo "go=${GO_VERSION:-—} toolchain=${GO_TOOLCHAIN:-—} node=${NODE_VERSION:-—} python=${PYTHON_VERSION:-—} java=${JAVA_VERSION:-—}"
  fi
fi
