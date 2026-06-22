#!/usr/bin/env bash
# Patch Dockerfiles at CI time — runtime image tags come from repo manifests, not pinned Dockerfile tags.
#
# Go:     golang:alpine + ENV GOTOOLCHAIN from go.mod
# Node:   node:{major}-alpine from .nvmrc / package.json engines
# Python: python:{major.minor}-slim from .python-version / pyproject.toml
# Java:   eclipse-temurin:{major}-jre-alpine from pom.xml / Gradle
#
# Usage:
#   prepare-docker-build.sh <dockerfile> <build-context>
#   prepare-docker-build.sh --shell <dockerfile> <build-context>
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=runtime-versions.sh
source "${SCRIPT_DIR}/runtime-versions.sh"

_dockerfile_pins_runtime() {
  local df="$1"
  local kind="$2"
  [ -f "${df}" ] || return 1
  case "${kind}" in
    go) grep -qE '^FROM[[:space:]]+golang:[0-9]' "${df}" 2>/dev/null ;;
    node) grep -qE '^FROM[[:space:]]+node:[0-9]' "${df}" 2>/dev/null ;;
    python) grep -qE '^FROM[[:space:]]+python:[0-9]' "${df}" 2>/dev/null ;;
    java) grep -qE '^FROM[[:space:]]+(eclipse-temurin|openjdk|amazoncorretto):[0-9]' "${df}" 2>/dev/null ;;
    *) return 1 ;;
  esac
}

_warn_pinned_runtime_tags() {
  local df="$1"
  local go_goto="$2" node_ref="$3" py_ref="$4" java_ref="$5"
  if _dockerfile_pins_runtime "${df}" go && [ -n "${go_goto}" ]; then
    echo "::notice title=Go image tag ignored::${df} pins golang:1.x — deploy uses golang:alpine + GOTOOLCHAIN=${go_goto} from go.mod." >&2
  fi
  if _dockerfile_pins_runtime "${df}" node && [ -n "${node_ref}" ]; then
    echo "::notice title=Node image tag ignored::${df} pins node:* — deploy uses ${node_ref} from repo (.nvmrc / engines.node)." >&2
  fi
  if _dockerfile_pins_runtime "${df}" python && [ -n "${py_ref}" ]; then
    echo "::notice title=Python image tag ignored::${df} pins python:* — deploy uses ${py_ref} from repo manifests." >&2
  fi
  if _dockerfile_pins_runtime "${df}" java && [ -n "${java_ref}" ]; then
    echo "::notice title=Java image tag ignored::${df} pins JDK tag — deploy uses ${java_ref} from pom.xml/Gradle." >&2
  fi
}

prepare_dockerfile() {
  local df="$1"
  local ctx="$2"
  local go_goto node_ref py_ref java_ref tmp notes=()

  [ -f "${df}" ] || { echo "${df}"; return 0; }

  emit_runtime_versions "${ctx}"
  go_goto="$(detect_go_toolchain_env "${ctx}" || true)"
  node_ref="$(docker_node_image_ref "${NODE_VERSION:-}" || true)"
  py_ref="$(docker_python_image_ref "${PYTHON_VERSION:-}" || true)"
  java_ref="$(docker_java_image_ref "${JAVA_VERSION:-}" || true)"
  java_openjdk_ref=""
  if [ -n "${JAVA_VERSION:-}" ]; then
    java_openjdk_ref="openjdk:$(printf '%s' "${JAVA_VERSION}" | grep -oE '^[0-9]+' | head -1)-jre-alpine"
  fi

  if [ -z "${go_goto}${node_ref}${py_ref}${java_ref}" ]; then
    echo "${df}"
    return 0
  fi

  if ! grep -qE '^[[:space:]]*FROM[[:space:]]+(golang|node|python|eclipse-temurin|openjdk|amazoncorretto):' "${df}" 2>/dev/null; then
    echo "${df}"
    return 0
  fi

  _warn_pinned_runtime_tags "${df}" "${go_goto}" "${node_ref}" "${py_ref}" "${java_ref}"

  tmp="$(mktemp)"
  awk -v go_goto="${go_goto}" \
      -v node_ref="${node_ref}" -v py_ref="${py_ref}" \
      -v java_ref="${java_ref}" -v java_openjdk_ref="${java_openjdk_ref}" '
    BEGIN { goto_added = 0 }
    /^FROM[[:space:]]+golang:/ {
      sub(/golang:[^[:space:]]+/, "golang:alpine")
      print
      next
    }
    /^[[:space:]]*ENV[[:space:]]+GOTOOLCHAIN=/ {
      if (go_goto != "") {
        print "ENV GOTOOLCHAIN=" go_goto
        goto_added = 1
      } else {
        print
        goto_added = 1
      }
      next
    }
    /^FROM[[:space:]]+node:/ {
      if (node_ref != "") sub(/node:[^[:space:]]+/, node_ref)
      print
      next
    }
    /^FROM[[:space:]]+python:/ {
      if (py_ref != "") sub(/python:[^[:space:]]+/, py_ref)
      print
      next
    }
    /^FROM[[:space:]]+eclipse-temurin:/ {
      if (java_ref != "") sub(/eclipse-temurin:[^[:space:]]+/, java_ref)
      print
      next
    }
    /^FROM[[:space:]]+openjdk:/ {
      if (java_openjdk_ref != "") sub(/openjdk:[^[:space:]]+/, java_openjdk_ref)
      print
      next
    }
    /^FROM[[:space:]]+amazoncorretto:/ {
      if (java_ref != "") sub(/amazoncorretto:[^[:space:]]+/, "amazoncorretto:" java_ref)
      print
      next
    }
    { print }
    END {
      if (go_goto != "" && !goto_added) {
        print "ENV GOTOOLCHAIN=" go_goto
      }
    }
  ' "${df}" > "${tmp}"

  if [ -x "${SCRIPT_DIR}/fix-docker-healthcheck.sh" ]; then
    local hc_tmp
    hc_tmp="$("${SCRIPT_DIR}/fix-docker-healthcheck.sh" "${tmp}" "${ctx}" 2>/dev/null | tail -1 || true)"
    if [ -n "${hc_tmp}" ] && [ -f "${hc_tmp}" ] && [ "${hc_tmp}" != "${tmp}" ]; then
      tmp="${hc_tmp}"
      notes+=("healthcheck=curl")
    fi
  fi

  [ -n "${go_goto}" ] && notes+=("golang:alpine+GOTOOLCHAIN=${go_goto}")
  [ -n "${node_ref}" ] && notes+=("${node_ref}")
  [ -n "${py_ref}" ] && notes+=("${py_ref}")
  [ -n "${java_ref}" ] && notes+=("${java_ref}")
  echo "prepare-docker-build: $(IFS=,; echo "${notes[*]}") from repo manifests → ${tmp}" >&2
  echo "${tmp}"
}

main() {
  local shell_mode=false
  if [ "${1:-}" = "--shell" ]; then
    shell_mode=true
    shift
  fi

  local df="${1:?dockerfile required}"
  local ctx="${2:-.}"
  local prepared
  prepared="$(prepare_dockerfile "${df}" "${ctx}")"

  if [ "${shell_mode}" = true ]; then
    printf 'PREPARED_DOCKERFILE=%q\n' "${prepared}"
  else
    echo "${prepared}"
  fi
}

main "$@"
