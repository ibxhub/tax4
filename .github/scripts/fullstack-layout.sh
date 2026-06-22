#!/usr/bin/env bash
# Shared fullstack repo layout detection for Docker build context + Copilot scaffold.
set -euo pipefail

# frontend/ + backend/ monorepo — UI bundled via repo-root Docker context (Option B).
_is_split_fullstack_layout() {
  [ -d frontend ] && [ -d backend ] || return 1
  { [ -f frontend/package.json ] || [ -d frontend/src ]; } || return 1
  { [ -f backend/package.json ] || [ -d backend/src ] || [ -f backend/go.mod ] || \
    [ -f backend/Dockerfile ] || [ -f backend/requirements.txt ] || [ -f backend/pom.xml ]; } || return 1
}

# Root-level static HTML + backend/ API → one ECS image (repo-root context, backend/Dockerfile).
_has_static_html_at_root() {
  find . \
    \( -name node_modules -o -name .git -o -name frontend -o -name backend -o -name client -o -name web \) -prune -o \
    -type f \( -iname "*.html" -o -iname "*.htm" \) \
    -print -quit 2>/dev/null | grep -q .
}

_is_root_static_html_fullstack() {
  [ -d backend ] || return 1
  { [ -f backend/requirements.txt ] || [ -f backend/pyproject.toml ] || \
    [ -f backend/package.json ] || [ -f backend/go.mod ] || [ -d backend/src ]; } || return 1
  _has_static_html_at_root
}

_has_frontend_folder() {
  local dir
  for dir in frontend client web; do
    [ -d "${dir}" ] || continue
    { [ -f "${dir}/package.json" ] || [ -d "${dir}/src" ] || \
      find "${dir}" \( -name node_modules -o -name .git \) -prune -o \
        -type f \( -iname "*.html" -o -iname "*.htm" \) -print -quit 2>/dev/null | grep -q .; } && return 0
  done
  return 1
}

_primary_frontend_folder() {
  local dir
  for dir in frontend client web; do
    [ -d "${dir}" ] || continue
    { [ -f "${dir}/package.json" ] || [ -d "${dir}/src" ] || \
      find "${dir}" \( -name node_modules -o -name .git \) -prune -o \
        -type f \( -iname "*.html" -o -iname "*.htm" \) -print -quit 2>/dev/null | grep -q .; } || continue
    printf '%s' "${dir}"
    return 0
  done
  return 1
}

_has_substantive_backend_dir() {
  local dir="$1"
  [ -d "${dir}" ] || return 1
  { [ -f "${dir}/requirements.txt" ] || [ -f "${dir}/pyproject.toml" ] || \
    [ -f "${dir}/package.json" ] || [ -f "${dir}/go.mod" ] || [ -d "${dir}/src" ] || \
    [ -f "${dir}/pom.xml" ]; }
}

_has_runtime_at_root() {
  [ -f go.mod ] && return 0
  [ -f requirements.txt ] && return 0
  [ -f pyproject.toml ] && return 0
  [ -f pom.xml ] && return 0
  if [ -f package.json ] && { [ -f server.js ] || [ -f index.js ] || [ -f main.py ] || [ -f app.py ]; }; then
    return 0
  fi
  [ -d src ] && find src \( -name node_modules -o -name .git \) -prune -o \
    -type f \( -name '*.py' -o -name '*.go' -o -name '*.js' -o -name '*.ts' \) -print -quit 2>/dev/null | grep -q .
}

# Frontend shell at repo root (HTML, public/, or SPA package.json) — paired with root backend runtime.
_has_frontend_at_root() {
  _has_static_html_at_root && return 0
  [ -f index.html ] || [ -f index.htm ] && return 0
  if [ -d public ] && find public \( -name node_modules -o -name .git \) -prune -o \
    -type f \( -iname "*.html" -o -iname "*.htm" -o -name "*.js" -o -name "*.css" \) \
    -print -quit 2>/dev/null | grep -q .; then
    return 0
  fi
  if [ -f package.json ] && grep -qE '"react"|"vue"|"@angular/core"|"next"|"vite"' package.json 2>/dev/null; then
    return 0
  fi
  return 1
}

# Backend + frontend both at repo root (e.g. server.js + index.html, requirements.txt + index.html) → root Dockerfile, context .
_is_root_colocated_fullstack() {
  _is_split_fullstack_layout && return 1
  _is_root_static_html_fullstack && return 1
  _has_frontend_folder && return 1
  _has_runtime_at_root || return 1
  _has_frontend_at_root
}

# Backend runtime at repo root + UI in frontend/|client/|web/ → one ECS image (root Dockerfile, context .).
_is_root_backend_frontend_folder_fullstack() {
  _is_split_fullstack_layout && return 1
  _is_root_static_html_fullstack && return 1
  _has_runtime_at_root || return 1
  _has_frontend_folder || return 1
  # When backend/ is the only substantive API dir, split layout handles it instead.
  if [ -d backend ] && _has_substantive_backend_dir backend && \
     { [ ! -f requirements.txt ] && [ ! -f go.mod ] && [ ! -f pom.xml ] && \
       { [ ! -f package.json ] || { [ ! -f server.js ] && [ ! -f index.js ] && [ ! -d src ]; }; }; }; then
    return 1
  fi
  return 0
}

_primary_root_html_file() {
  local f
  for f in ./index.html ./index.htm ./*.html ./*.htm; do
    [ -f "${f}" ] || continue
    basename "${f}"
    return 0
  done
  find . \
    \( -name node_modules -o -name .git -o -name frontend -o -name backend -o -name client -o -name web \) -prune -o \
    -type f \( -iname "*.html" -o -iname "*.htm" \) \
    -print -quit 2>/dev/null | sed 's|^\./||'
}

# Prints dockerfile path + build context (two lines) when a bundled fullstack layout matches.
_resolve_fullstack_docker_target() {
  if _is_split_fullstack_layout; then
    printf '%s\n' "backend/Dockerfile" "."
    return 0
  fi
  if _is_root_static_html_fullstack; then
    printf '%s\n' "backend/Dockerfile" "."
    return 0
  fi
  if _is_root_backend_frontend_folder_fullstack; then
    printf '%s\n' "Dockerfile" "."
    return 0
  fi
  if _is_root_colocated_fullstack; then
    printf '%s\n' "Dockerfile" "."
    return 0
  fi
  return 1
}

# ── Layout classification (used by detect-stack, bundle artifacts, startergy scaffold) ──
#
# split                         frontend/ + backend/  → docker build -f backend/Dockerfile .
# root-backend-frontend-folder  go.mod (etc.) at repo root + frontend/|client/|web/
# root-static-html-backend      index.html at root + backend/
# root-colocated                server.js + index.html both at repo root
# none                          not a bundled fullstack ECS layout

classify_fullstack_layout() {
  if _is_split_fullstack_layout; then
    echo "split"
    return 0
  fi
  if _is_root_static_html_fullstack; then
    echo "root-static-html-backend"
    return 0
  fi
  if _is_root_backend_frontend_folder_fullstack; then
    echo "root-backend-frontend-folder"
    return 0
  fi
  if _is_root_colocated_fullstack; then
    echo "root-colocated"
    return 0
  fi
  echo "none"
  # "none" is still a valid classification value for callers using command substitution.
  return 0
}

fullstack_bundles_ui_in_ecs() {
  case "$(classify_fullstack_layout 2>/dev/null || echo none)" in
    split|root-backend-frontend-folder|root-colocated|root-static-html-backend) return 0 ;;
    *) return 1 ;;
  esac
}

frontend_docker_copy_path() {
  local fe
  fe="$(_primary_frontend_folder 2>/dev/null || true)"
  [ -n "${fe}" ] || fe="frontend"
  printf '%s' "${fe}"
}

backend_docker_copy_prefix() {
  if _is_split_fullstack_layout; then
    echo "backend"
    return 0
  fi
  echo "."
}