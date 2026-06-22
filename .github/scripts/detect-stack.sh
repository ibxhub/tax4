#!/usr/bin/env bash
# Shared stack / layout detection for aws-deployment-startergy.yml and deploy-cd.yml.
# Port/health: repo signals (source → README → Dockerfile) beat workflow inputs.
# Runtime versions (go/node/python/java): from go.mod, .nvmrc, pyproject.toml, pom.xml via runtime-versions.sh.
# Override only when INPUT_OVERRIDE=true (use-workflow-inputs).
# Writes GitHub Actions outputs and optionally analyze-handoff.json when ANALYZE_HANDOFF is set.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=fullstack-layout.sh
source "${SCRIPT_DIR}/fullstack-layout.sh"

FULLSTACK_LAYOUT="none"

# Workflow inputs are fallbacks only; repo signals win unless INPUT_OVERRIDE=true.
[[ -z "${INPUT_PORT:-}" ]] && INPUT_PORT="8074"
[[ -z "${INPUT_HEALTH:-}" ]] && INPUT_HEALTH="/ping"
INPUT_DB_PATH="${INPUT_DB_PATH:-}"
INPUT_SECRETS_MANAGER="${INPUT_SECRETS_MANAGER:-}"
INPUT_OVERRIDE="${INPUT_OVERRIDE:-false}"

_detect_db_path_from_repo() {
  local f
  for f in backend/.env.example .env.example server/.env.example; do
    [ -f "${f}" ] || continue
    local p
    p="$(grep -E '^DB_PATH=' "${f}" 2>/dev/null | head -1 | cut -d= -f2- | tr -d ' "'\''"' || true)"
    [ -n "${p}" ] && echo "${p}" && return 0
  done
  return 1
}

TYPE="unknown"
HAS_FE=false
HAS_BE=false
BACKEND_REQUIRED=false
BACKEND_CONFIDENCE="low"
BACKEND_REASON="none"
DEPLOYMENT_MODE="frontend-static"
REPO_SHAPE="unknown"

FE_ROOT=""
BE_ROOT=""
FE_PKG=""
BE_PKG=""
FRONTEND_PROJECT_TYPE=""
BACKEND_PROJECT_TYPE=""

PORT_RESOLVED=""
HEALTH_RESOLVED=""
PORT_SOURCE="workflow-input"
HEALTH_SOURCE="workflow-input"
FE_PORT=""
FE_HEALTH=""
BE_PORT=""
BE_HEALTH=""
BE_PORT_SOURCE=""
BE_HEALTH_SOURCE=""
DB_PATH_RESOLVED=""
DB_PATH_SOURCE="none"
SECRETS_MANAGER_REQUIRED=false
SECRETS_MANAGER_SOURCE="none"
SECRETS_MANAGER_REASON="none"
CONTAINER_SECRET_KEYS=""

_mark_backend_dep() {
  local reason="$1"
  local conf="${2:-medium}"
  BACKEND_REQUIRED=true
  if [ "$BACKEND_REASON" = "none" ]; then
    BACKEND_REASON="$reason"
  fi
  if [ "$HAS_BE" = "true" ]; then
    BACKEND_CONFIDENCE="high"
  elif [ "$BACKEND_CONFIDENCE" = "low" ]; then
    BACKEND_CONFIDENCE="$conf"
  fi
}

_fe_scan() {
  local pat="$1"
  shift
  local d
  for d in "$@"; do
    [ -d "$d" ] || continue
    if grep -RE "$pat" "$d" \
      --include='*.js' --include='*.jsx' --include='*.ts' --include='*.tsx' \
      --exclude-dir=node_modules --exclude-dir=.git \
      >/dev/null 2>&1; then
      return 0
    fi
  done
  return 1
}

_is_react_pkg() {
  local pkg="$1"
  [ -f "${pkg}" ] || return 1
  grep -qE '"react"|"@vitejs/plugin-react"|"vite"' "${pkg}" 2>/dev/null
}

_has_root_http_server() {
  local dir="${1:-.}"
  local f
  for f in server.js app.js main.js index.js; do
    [ -f "${dir}/${f}" ] || continue
    if grep -qE \
      'require\(['\''"]express|from ['\''"]express|require\(['\''"]fastify|@nestjs/|require\(['\''"]koa|require\(['\''"]hapi|uvicorn|Flask' \
      "${dir}/${f}" 2>/dev/null; then
      return 0
    fi
  done
  return 1
}

_has_express_in_dir() {
  local dir="$1"
  [ -d "${dir}" ] || return 1
  if _has_root_http_server "${dir}"; then
    return 0
  fi
  if [ -f "${dir}/package.json" ] && \
    grep -qE '"express"|"fastify"|"@nestjs/core"|"koa"|"hapi"' "${dir}/package.json" 2>/dev/null; then
    if _fe_scan 'express|fastify|@nestjs/|koa|hapi' "${dir}/src" "${dir}"; then
      return 0
    fi
  fi
  return 1
}

# Backend deploy types incorrectly used as frontend shell label when FE/BE share repo root.
_frontend_type_is_backend_ecs() {
  case "$1" in
    node-server-ecs|go-server-ecs|python-server-ecs|react-bff-ecs|java-springboot|dotnet-api|node-serverless|go-serverless|az-func-node) return 0 ;;
    *) return 1 ;;
  esac
}

_resolve_frontend_project_type() {
  if [ -n "${FE_PKG}" ] && grep -qi '"next"' "${FE_PKG}" 2>/dev/null; then
    echo "nextjs"
    return 0
  fi
  if [ -f angular.json ]; then
    echo "angular"
    return 0
  fi
  if [ -n "${FE_PKG}" ] && _is_react_pkg "${FE_PKG}" 2>/dev/null; then
    echo "react"
    return 0
  fi
  if _has_static_html_frontend; then
    _detect_static_html_frontend_type || true
    return 0
  fi
  return 1
}

_apply_split_fullstack_ecs() {
  _is_split_fullstack_layout || return 0
  HAS_FE=true
  HAS_BE=true
  SUBSTANTIVE_BE=true
  REPO_SHAPE="fullstack"
  DEPLOYMENT_MODE="fullstack-runtime"
  [ -z "${FE_ROOT}" ] && FE_ROOT="frontend"
  if [ -z "${FE_PKG}" ] && [ -f frontend/package.json ]; then
    FE_PKG="frontend/package.json"
  fi
  if [ -z "${BE_ROOT}" ]; then
    BE_ROOT="backend"
    [ -f backend/package.json ] && BE_PKG="backend/package.json"
  fi
  if [ -z "${FRONTEND_PROJECT_TYPE}" ] && [ -n "${FE_PKG}" ] && _is_react_pkg "${FE_PKG}" 2>/dev/null; then
    FRONTEND_PROJECT_TYPE="react"
  fi
  local _be_type
  _be_type="$(_infer_backend_project_type 2>/dev/null || true)"
  if [ -n "${_be_type}" ]; then
    TYPE="${_be_type}"
    BACKEND_PROJECT_TYPE="${_be_type}"
  elif [[ "${TYPE}" != *ecs* ]] && \
       [ "${TYPE}" != "java-springboot" ] && [ "${TYPE}" != "dotnet-api" ] && \
       [ "${TYPE}" != "go-serverless" ] && [ "${TYPE}" != "node-serverless" ] && \
       [ "${TYPE}" != "az-func-node" ]; then
    TYPE="node-server-ecs"
    BACKEND_PROJECT_TYPE="node-server-ecs"
  fi
  BACKEND_REQUIRED=true
  BACKEND_CONFIDENCE="high"
  case "${BACKEND_REASON}" in
    none|package-api-client-no-server) BACKEND_REASON="split-fullstack-layout" ;;
  esac
}

_has_go_sources() {
  { [ -f go.mod ] || [ -f backend/go.mod ]; } && \
    find . \( -name node_modules -o -name .git \) -prune -o -type f -name "*.go" -print -quit | grep -q .
}

_has_python_sources() {
  { [ -f requirements.txt ] || [ -f backend/requirements.txt ] || [ -f pyproject.toml ]; } && \
    find . \( -name node_modules -o -name .git \) -prune -o -type f -name "*.py" -print -quit | grep -q .
}

_has_static_html_frontend() {
  find . \
    \( -name node_modules -o -name .git -o -name frontend \) -prune -o \
    -type f \( -iname "*.html" -o -iname "*.htm" \) \
    -print -quit 2>/dev/null | grep -q .
}

_detect_static_html_frontend_type() {
  if find . \
    \( -name node_modules -o -name .git -o -name frontend \) -prune -o \
    -type f \( -iname "index.html" -o -iname "index.htm" \) \
    -print -quit 2>/dev/null | grep -q .; then
    echo "static-html-s3"
    return 0
  fi
  if _has_static_html_frontend; then
    echo "uploaded-html-site"
    return 0
  fi
  return 1
}

_infer_backend_project_type() {
  if [ -f serverless.yml ] && _has_go_sources; then
    echo "go-serverless"
    return 0
  fi
  if [ -f serverless.yml ] && [ -f package.json ]; then
    echo "node-serverless"
    return 0
  fi
  if [ -f host.json ] && [ -f package.json ]; then
    echo "az-func-node"
    return 0
  fi
  if _has_go_sources; then
    echo "go-server-ecs"
    return 0
  fi
  if _has_python_sources; then
    echo "python-server-ecs"
    return 0
  fi
  if [ -f pom.xml ]; then
    echo "java-springboot"
    return 0
  fi
  if find . -name "*.csproj" 2>/dev/null | grep -q .; then
    echo "dotnet-api"
    return 0
  fi
  if [ -n "${BE_ROOT}" ] && [ -n "${BE_PKG}" ] && [ -f "${BE_PKG}" ]; then
    echo "node-server-ecs"
    return 0
  fi
  for _node_be in backend server api apps/api; do
    if _has_express_in_dir "${_node_be}"; then
      echo "node-server-ecs"
      return 0
    fi
  done
  if _has_express_in_dir "."; then
    echo "node-server-ecs"
    return 0
  fi
  return 1
}

_html_scan() {
  local pat="$1"
  shift
  local d
  for d in "$@"; do
    [ -d "$d" ] || continue
    if grep -RE "$pat" "$d" \
      --include='*.html' --include='*.htm' \
      --exclude-dir=node_modules --exclude-dir=.git \
      >/dev/null 2>&1; then
      return 0
    fi
  done
  return 1
}

_dockerfile_is_nginx_static() {
  local df="${1:-Dockerfile}"
  [ -f "${df}" ] || return 1
  grep -qiE 'nginx|nginxinc/nginx' "${df}" 2>/dev/null && \
    ! grep -qiE '^[[:space:]]*(CMD|ENTRYPOINT).*\bnode\b' "${df}" 2>/dev/null
}

_dockerfile_is_api_runtime() {
  local df="${1:-Dockerfile}"
  [ -f "${df}" ] || return 1
  if _dockerfile_is_nginx_static "${df}"; then
    return 1
  fi
  grep -qiE '^[[:space:]]*FROM[[:space:]]+golang' "${df}" 2>/dev/null && return 0
  grep -qiE 'go build' "${df}" 2>/dev/null && return 0
  grep -qiE '^[[:space:]]*(CMD|ENTRYPOINT).*\b(node|python|uvicorn|gunicorn|java|tsx)\b' "${df}" 2>/dev/null || \
    { [ -f "${df}" ] && ! _dockerfile_is_nginx_static "${df}" && \
      grep -qE '^[[:space:]]*EXPOSE[[:space:]]+' "${df}" 2>/dev/null; }
}

_grep_first_port() {
  local file="$1"
  [ -f "${file}" ] || return 1
  local p
  p="$(grep -oE '^[[:space:]]*ENV[[:space:]]+PORT[[:space:]]*=[[:space:]]*[0-9]+' "${file}" 2>/dev/null \
    | head -1 | grep -oE '[0-9]+' || true)"
  [ -n "${p}" ] && echo "${p}" && return 0
  p="$(grep -oE 'listen[[:space:]]+[0-9]+' "${file}" 2>/dev/null | head -1 | grep -oE '[0-9]+' || true)"
  [ -n "${p}" ] && echo "${p}" && return 0
  p="$(grep -oE '^[[:space:]]*EXPOSE[[:space:]]+([0-9]+)' "${file}" 2>/dev/null | head -1 | grep -oE '[0-9]+' || true)"
  [ -n "${p}" ] && echo "${p}" && return 0
  return 1
}

# Match liveness paths: /health, /ping, /api/v1/health, etc.
_health_route_path_filter() {
  grep -iE '(^/(health|ping|healthz|ready|live|status)(/|$)|/(health|ping|healthz|ready|live|status)(/|$)|/(health|ping|healthz|ready|live|status)$)' || true
}

_normalize_health_path() {
  local h="$1"
  h="$(printf '%s' "${h}" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
  [ -z "${h}" ] && return 1
  case "${h}" in
    /*) ;;
    *) h="/${h}" ;;
  esac
  echo "${h}"
}

_grep_health_from_env_file() {
  local f="$1"
  local raw path
  [ -f "${f}" ] || return 1
  raw="$(grep -iE '^(HEALTH_CHECK_PATH|HEALTH_PATH|HEALTH_ENDPOINT|HEALTH_URL)=' "${f}" 2>/dev/null \
    | head -1 | cut -d= -f2- | sed 's/#.*//' | tr -d ' "'\''"' || true)"
  [ -z "${raw}" ] && return 1
  case "${raw}" in
    http://*|https://*)
      path="$(printf '%s' "${raw}" | sed -E 's|^https?://[^/]+||')"
      ;;
    *)
      path="${raw}"
      ;;
  esac
  path="$(_normalize_health_path "${path}" 2>/dev/null || true)"
  [ -n "${path}" ] && echo "${path}"
}

_detect_health_from_env_templates() {
  local root="${1:-.}"
  local search_root f base h
  for search_root in "${root}" "${root}/backend" "${root}/server" "${root}/api"; do
    [ -d "${search_root}" ] || continue
    while IFS= read -r f; do
      [ -n "${f}" ] || continue
      base="$(basename "${f}")"
      _env_basename_is_port_template "${base}" || continue
      h="$(_grep_health_from_env_file "${f}" 2>/dev/null || true)"
      [ -n "${h}" ] && echo "${h}" && return 0
    done < <(find "${search_root}" -maxdepth 1 -type f ! -path '*/.git/*' 2>/dev/null || true)
  done
  return 1
}

_detect_health_from_manifest() {
  local root="${1:-.}"
  local f h
  command -v jq >/dev/null 2>&1 || return 1
  for f in \
    "${root}/.abcd/deploy.json" "${root}/deploy.manifest.json" \
    "${root}/.abcd/health.json" "${root}/secrets.manifest.json"; do
    [ -f "${f}" ] || continue
    h="$(jq -r '.health_check_path // .healthCheckPath // .health_path // .health // empty' "${f}" 2>/dev/null || true)"
    if [ -n "${h}" ] && [ "${h}" != "null" ]; then
      h="$(_normalize_health_path "${h}" 2>/dev/null || true)"
      [ -n "${h}" ] && echo "${h}" && return 0
    fi
  done
  return 1
}

# README fallbacks when app source / manifest / env templates have no port or health signal.
_readme_candidate_files() {
  local root="${1:-.}"
  local sr name f seen=""
  local -a roots=()
  roots+=(".")
  [ "${root}" != "." ] && roots+=("${root}")
  for sr in "${roots[@]}"; do
    [ -d "${sr}" ] || continue
    for name in README.md Readme.md readme.md README README.rst README.txt; do
      f="${sr}/${name}"
      [ -f "${f}" ] || continue
      case " ${seen} " in
        *" ${f} "*) continue ;;
      esac
      seen="${seen} ${f}"
      echo "${f}"
    done
  done
}

_grep_port_from_readme_file() {
  local f="$1"
  local p
  [ -f "${f}" ] || return 1
  # Backend/API section headings, e.g. "### Backend (port 8000)".
  p="$(grep -iE 'backend|api server|fastapi|uvicorn|express|gunicorn|flask' "${f}" 2>/dev/null \
    | grep -iE '\(port[[:space:]]+[0-9]+\)|port[[:space:]]+[0-9]{2,5}' \
    | head -1 | grep -oE '\(port[[:space:]]+[0-9]+\)|--port[[:space:]]+[0-9]+|port[[:space:]]+[0-9]{2,5}' \
    | grep -oE '[0-9]{2,5}' | head -1 || true)"
  [ -n "${p}" ] && _is_plausible_app_port "${p}" && echo "${p}" && return 0
  # Common run commands: uvicorn ... --port 8000, node server.js --port 3000.
  p="$(grep -oE '(uvicorn|gunicorn|flask run|node|npm run dev)[^`]*--port[[:space:]]+[0-9]+' "${f}" 2>/dev/null \
    | grep -oE '--port[[:space:]]+[0-9]+' | grep -oE '[0-9]+' | head -1 || true)"
  [ -n "${p}" ] && _is_plausible_app_port "${p}" && echo "${p}" && return 0
  p="$(grep -oE '--port[[:space:]]+[0-9]+' "${f}" 2>/dev/null | grep -oE '[0-9]+' | head -1 || true)"
  [ -n "${p}" ] && _is_plausible_app_port "${p}" && echo "${p}" && return 0
  # Headings like "(port 8000)" — first match usually documents backend before frontend.
  p="$(grep -oE '\(port[[:space:]]+[0-9]+\)' "${f}" 2>/dev/null | grep -oE '[0-9]+' | head -1 || true)"
  [ -n "${p}" ] && _is_plausible_app_port "${p}" && echo "${p}" && return 0
  # localhost:PORT — skip common frontend dev ports when documenting fullstack apps.
  p="$(grep -oE 'localhost:[0-9]{2,5}' "${f}" 2>/dev/null | grep -oE '[0-9]{2,5}' \
    | grep -vE '^(5173|5174|3000|4200)$' | head -1 || true)"
  [ -n "${p}" ] && _is_plausible_app_port "${p}" && echo "${p}" && return 0
  p="$(grep -oE '^[Pp][Oo][Rr][Tt]=[0-9]+' "${f}" 2>/dev/null | head -1 | grep -oE '[0-9]+' || true)"
  [ -n "${p}" ] && _is_plausible_app_port "${p}" && echo "${p}" && return 0
  return 1
}

_detect_port_from_readme() {
  local root="${1:-.}"
  local f p
  while IFS= read -r f; do
    [ -n "${f}" ] || continue
    p="$(_grep_port_from_readme_file "${f}" 2>/dev/null || true)"
    [ -n "${p}" ] && echo "${p}" && return 0
  done < <(_readme_candidate_files "${root}" 2>/dev/null || true)
  return 1
}

_grep_health_from_readme_file() {
  local f="$1"
  local paths h
  [ -f "${f}" ] || return 1
  paths="$(
    {
      grep -oE '`GET[[:space:]]+/[^`]+`' "${f}" 2>/dev/null | sed -E 's/`//g; s/^GET[[:space:]]+//'
      grep -oE 'GET[[:space:]]+/[^[:space:]`|]+' "${f}" 2>/dev/null | awk '{print $2}'
      grep -oE 'health[_-]?(check[_-])?(path|endpoint)[[:space:]]*[=:][[:space:]]*["'\''`]?/[^"'\''`[:space:]]+' "${f}" 2>/dev/null \
        | grep -oE '/[^"'\''`[:space:]]+'
      grep -oE '`/[^`]*(health|ping|healthz|ready|live|status)[^`]*`' "${f}" 2>/dev/null | tr -d '`'
    } 2>/dev/null | _health_route_path_filter | sort -u || true
  )"
  [ -n "${paths}" ] || return 1
  h="$(printf '%s\n' "${paths}" | _pick_best_health_path 2>/dev/null || true)"
  [ -n "${h}" ] && echo "${h}" && return 0
  return 1
}

_detect_health_from_readme() {
  local root="${1:-.}"
  local f h
  while IFS= read -r f; do
    [ -n "${f}" ] || continue
    h="$(_grep_health_from_readme_file "${f}" 2>/dev/null || true)"
    [ -n "${h}" ] && echo "${h}" && return 0
  done < <(_readme_candidate_files "${root}" 2>/dev/null || true)
  return 1
}

_grep_health_paths_from_file() {
  local f="$1"
  local paths h
  [ -f "${f}" ] || return 1
  paths="$(
    {
      grep -oE 'Handle(Func)?\([[:space:]]*"(GET[[:space:]]+)?/[^"]+"' "${f}" 2>/dev/null \
        | grep -oE '"(GET[[:space:]]+)?/[^"]+"' | tr -d '"' | sed -E 's/^GET[[:space:]]+//'
      grep -oE 'r\.(Get|Handle|HandleFunc|Route)\([[:space:]]*"([^"]+)"' "${f}" 2>/dev/null \
        | grep -oE '"/[^"]+"' | tr -d '"'
      grep -oE "(app|router)\.(get|use|route|head)\([[:space:]]*['\"](/[^'\"]+)['\"]" "${f}" 2>/dev/null \
        | grep -oE "/[^'\"]+"
      grep -oE '@app\.(get|route|head)\([[:space:]]*["'\''](/[^"'\'']+)["'\'']' "${f}" 2>/dev/null \
        | grep -oE '/[^"'\'']+'
      grep -oE '@(Get|Request)Mapping[^)]*["'\''](/[^"'\'']+)["'\'']' "${f}" 2>/dev/null \
        | grep -oE '/[^"'\'']+'
      grep -oE 'https?://127\.0\.0\.1:[0-9]+(/[^[:space:]\"'\''`]+)' "${f}" 2>/dev/null \
        | sed -E 's|^https?://[^/]+||'
      grep -oE 'https?://localhost:[0-9]+(/[^[:space:]\"'\''`]+)' "${f}" 2>/dev/null \
        | sed -E 's|^https?://[^/]+||'
      grep -oE 'health[_-]?(check[_-])?(path|endpoint)[[:space:]]*[=:][[:space:]]*["'\''](/[^"'\'']+)["'\'']' "${f}" 2>/dev/null \
        | grep -oE '/[^"'\'']+'
    } 2>/dev/null | _health_route_path_filter | sort -u || true
  )"
  [ -n "${paths}" ] || return 1
  h="$(echo "${paths}" | _pick_best_health_path 2>/dev/null || true)"
  [ -n "${h}" ] && echo "${h}" && return 0
  return 1
}

_detect_health_from_repo_sources() {
  local root="${1:-.}"
  local d f h paths all_paths
  local -a scan_dirs=(
    "${root}/cmd" "${root}/internal" "${root}/config" "${root}/src" "${root}/app"
    "${root}/backend" "${root}/backend/src" "${root}/backend/app"
    "${root}/server" "${root}/server/src"
    "${root}/api" "${root}/api/src"
  )
  all_paths=""
  for d in "${scan_dirs[@]}"; do
    [ -d "${d}" ] || continue
    while IFS= read -r f; do
      [ -n "${f}" ] || continue
      paths="$(_grep_health_paths_from_file "${f}" 2>/dev/null || true)"
      [ -n "${paths}" ] && all_paths="${all_paths}"$'\n'"${paths}"
    done < <(find "${d}" -maxdepth 4 -type f \
      \( -name '*.py' -o -name '*.js' -o -name '*.jsx' -o -name '*.ts' -o -name '*.tsx' \
         -o -name '*.go' -o -name '*.java' -o -name '*.properties' -o -name '*.yaml' -o -name '*.yml' \) \
      ! -path '*/node_modules/*' ! -path '*/vendor/*' ! -path '*/.git/*' \
      ! -path '*/dist/*' ! -path '*/build/*' ! -path '*/__pycache__/*' \
      2>/dev/null || true)
  done
  [ -n "${all_paths}" ] || return 1
  h="$(printf '%s\n' "${all_paths}" | _health_route_path_filter | sort -u | _pick_best_health_path 2>/dev/null || true)"
  [ -n "${h}" ] && echo "${h}" && return 0
  return 1
}

# Prefer the longest (most specific) path when several health routes exist.
_pick_best_health_path() {
  awk '{ print length, $0 }' | sort -rn | head -1 | cut -d' ' -f2-
}

_grep_health_paths_from_route_handlers() {
  local search_path="$1"
  [ -e "${search_path}" ] || return 1
  local paths
  paths="$(grep -RE "(app|router)\.(get|use|route|head)\([[:space:]]*['\"](/[^'\"]+)['\"]" "${search_path}" \
    --include='*.ts' --include='*.js' --include='*.tsx' --include='*.mjs' --include='*.cjs' \
    --exclude-dir=node_modules --exclude-dir=dist --exclude-dir=build --exclude-dir=.git \
    2>/dev/null \
    | grep -oE "/[^'\"]+" \
    | _health_route_path_filter \
    | sort -u || true)"
  [ -n "${paths}" ] || return 1
  echo "${paths}" | _pick_best_health_path
}

_detect_health_in_dockerfile() {
  local file="$1"
  [ -f "${file}" ] || return 1
  local h path
  path="$(grep -oE 'https?://127\.0\.0\.1:[^[:space:]"]+(/[^[:space:]"]+)' "${file}" 2>/dev/null \
    | head -1 | sed -E 's|^https?://[^/]+||' || true)"
  [ -n "${path}" ] && echo "${path}" && return 0
  path="$(grep -oE 'https?://localhost:[^[:space:]"]+(/[^[:space:]"]+)' "${file}" 2>/dev/null \
    | head -1 | sed -E 's|^https?://[^/]+||' || true)"
  [ -n "${path}" ] && echo "${path}" && return 0
  h="$(grep -oE 'get\([[:space:]]*['\''"]http://[^/'\'']+/([^/'\'']+)' "${file}" 2>/dev/null \
    | head -1 | sed 's/.*\///' || true)"
  if [ -n "${h}" ]; then
    echo "/${h}"
    return 0
  fi
  return 1
}

_detect_health_in_file() {
  local file="$1"
  [ -f "${file}" ] || return 1
  local h
  h="$(_grep_health_paths_from_route_handlers "${file}" 2>/dev/null || true)"
  [ -n "${h}" ] && echo "${h}" && return 0
  h="$(_grep_health_paths_from_file "${file}" 2>/dev/null || true)"
  [ -n "${h}" ] && echo "${h}" && return 0
  h="$(grep -oE 'location[[:space:]]*=[[:space:]]*/[A-Za-z0-9_./-]+' "${file}" 2>/dev/null \
    | sed -E 's/.*=[[:space:]]*//' \
    | _health_route_path_filter \
    | _pick_best_health_path || true)"
  [ -n "${h}" ] && echo "${h}" && return 0
  return 1
}

_grep_port_from_env_file() {
  local f="$1"
  [ -f "${f}" ] || return 1
  grep -E '^[Pp][Oo][Rr][Tt]=' "${f}" 2>/dev/null | head -1 | cut -d= -f2- | tr -d ' "'\''"' | sed 's/#.*//' | tr -d '[:space:]'
}

# Reject common DB/cache ports mistaken for app listen ports in broad scans.
_is_plausible_app_port() {
  local p="$1"
  [[ "${p}" =~ ^[0-9]+$ ]] || return 1
  [ "${p}" -ge 1 ] && [ "${p}" -le 65535 ] || return 1
  case "${p}" in
    3306 | 5432 | 6379 | 27017 | 1521 | 1433) return 1 ;;
  esac
  return 0
}

# Extract app listen port from a single source file (Go/Node/Python/Java-style patterns).
_grep_app_port_from_file() {
  local f="$1"
  local p
  [ -f "${f}" ] || return 1
  p="$(grep -oE 'envOr\([[:space:]]*["'\''`]PORT["'\''`][[:space:]]*,[[:space:]]*["'\''`][0-9]{2,5}["'\''`][[:space:]]*\)' "${f}" 2>/dev/null \
    | grep -oE '[0-9]{2,5}' | tail -1 || true)"
  _is_plausible_app_port "${p}" && echo "${p}" && return 0
  p="$(grep -oE 'os\.(environ\.get|getenv)\([[:space:]]*["'\''`]PORT["'\''`][[:space:]]*,[[:space:]]*["'\''`]?[0-9]{2,5}' "${f}" 2>/dev/null \
    | grep -oE '[0-9]{2,5}' | tail -1 || true)"
  _is_plausible_app_port "${p}" && echo "${p}" && return 0
  p="$(grep -oE 'process\.env\.PORT[^0-9]*["'\''`]?[0-9]{2,5}|PORT[[:space:]]*\?\?[[:space:]]*["'\''`][0-9]{2,5}' "${f}" 2>/dev/null \
    | grep -oE '[0-9]{2,5}' | head -1 || true)"
  _is_plausible_app_port "${p}" && echo "${p}" && return 0
  p="$(grep -oE '\|\|[[:space:]]*["'\''`][0-9]{2,5}["'\''`]' "${f}" 2>/dev/null | grep -oE '[0-9]{2,5}' | head -1 || true)"
  _is_plausible_app_port "${p}" && echo "${p}" && return 0
  p="$(grep -oE '\.listen\([[:space:]]*["'\''`]?[0-9]{2,5}|\.listen\([[:space:]]*[0-9]{2,5}' "${f}" 2>/dev/null \
    | grep -oE '[0-9]{2,5}' | head -1 || true)"
  _is_plausible_app_port "${p}" && echo "${p}" && return 0
  p="$(grep -oE '(uvicorn|hypercorn)\.run\([^)]*port[[:space:]]*=[[:space:]]*[0-9]{2,5}' "${f}" 2>/dev/null \
    | grep -oE '[0-9]{2,5}' | tail -1 || true)"
  _is_plausible_app_port "${p}" && echo "${p}" && return 0
  p="$(grep -oE '(app|application)\.run\([^)]*port[[:space:]]*=[[:space:]]*[0-9]{2,5}' "${f}" 2>/dev/null \
    | grep -oE '[0-9]{2,5}' | tail -1 || true)"
  _is_plausible_app_port "${p}" && echo "${p}" && return 0
  p="$(grep -oE '^[[:space:]]*server\.port[[:space:]]*=[[:space:]]*[0-9]{2,5}' "${f}" 2>/dev/null \
    | grep -oE '[0-9]{2,5}' | head -1 || true)"
  _is_plausible_app_port "${p}" && echo "${p}" && return 0
  p="$(grep -oE '^[[:space:]]*port[[:space:]]*:[[:space:]]*[0-9]{2,5}' "${f}" 2>/dev/null \
    | grep -oE '[0-9]{2,5}' | head -1 || true)"
  _is_plausible_app_port "${p}" && echo "${p}" && return 0
  p="$(grep -oE '(^|[^.])(PORT|port)[[:space:]]*=[[:space:]]*[0-9]{2,5}' "${f}" 2>/dev/null \
    | grep -oE '[0-9]{2,5}' | tail -1 || true)"
  _is_plausible_app_port "${p}" && echo "${p}" && return 0
  return 1
}

_env_basename_is_port_template() {
  local base="$1"
  case "${base}" in
    .env | .env.* | .env-* | env.example | env-example | env.sample | env.template)
      return 0
      ;;
  esac
  case "${base}" in
    *.env.example | *.env-example | *.env.sample)
      return 0
      ;;
  esac
  return 1
}

_detect_port_from_env_templates() {
  local root="${1:-.}"
  local search_root f base p
  for search_root in "${root}" "${root}/backend" "${root}/server" "${root}/api"; do
    [ -d "${search_root}" ] || continue
    while IFS= read -r f; do
      [ -n "${f}" ] || continue
      base="$(basename "${f}")"
      _env_basename_is_port_template "${base}" || continue
      p="$(_grep_port_from_env_file "${f}" 2>/dev/null || true)"
      [ -n "${p}" ] && _is_plausible_app_port "${p}" || continue
      echo "${p}"
      return 0
    done < <(find "${search_root}" -maxdepth 1 -type f ! -path '*/.git/*' 2>/dev/null || true)
  done
  return 1
}

_detect_port_from_manifest() {
  local root="${1:-.}"
  local f p
  command -v jq >/dev/null 2>&1 || return 1
  for f in \
    "${root}/.abcd/deploy.json" "${root}/deploy.manifest.json" \
    "${root}/.abcd/port.json" "${root}/secrets.manifest.json"; do
    [ -f "${f}" ] || continue
    p="$(jq -r '.port // .app_port // .container_port // empty' "${f}" 2>/dev/null || true)"
    if [ -n "${p}" ] && [ "${p}" != "null" ]; then
      echo "${p}"
      return 0
    fi
  done
  return 1
}

_detect_port_from_dir() {
  local dir="$1"
  local f p
  for f in \
    "${dir}/server.js" "${dir}/server.ts" "${dir}/app.js" "${dir}/app.ts" \
    "${dir}/main.js" "${dir}/main.ts" "${dir}/index.js" "${dir}/index.ts" \
    "${dir}/src/index.ts" "${dir}/src/index.js" "${dir}/src/main.ts" "${dir}/src/main.js" \
    "${dir}/src/server.ts" "${dir}/src/server.js" "${dir}/src/app.ts" "${dir}/src/app.js"; do
    [ -f "${f}" ] || continue
    p="$(_grep_app_port_from_file "${f}" 2>/dev/null || true)"
    [ -n "${p}" ] && echo "${p}" && return 0
  done
  if [ -f "${dir}/.env.example" ]; then
    p="$(_grep_port_from_env_file "${dir}/.env.example" 2>/dev/null || true)"
    [ -n "${p}" ] && _is_plausible_app_port "${p}" && echo "${p}" && return 0
  fi
  if [ -f "${dir}/.env" ]; then
    p="$(_grep_port_from_env_file "${dir}/.env" 2>/dev/null || true)"
    [ -n "${p}" ] && _is_plausible_app_port "${p}" && echo "${p}" && return 0
  fi
  return 1
}

_detect_port_from_repo_sources() {
  local root="${1:-.}"
  local d f p
  local -a scan_dirs=(
    "${root}/cmd" "${root}/internal" "${root}/config" "${root}/src" "${root}/app"
    "${root}/backend" "${root}/backend/src" "${root}/backend/app"
    "${root}/server" "${root}/server/src"
    "${root}/api" "${root}/api/src"
  )
  for d in "${scan_dirs[@]}"; do
    [ -d "${d}" ] || continue
    while IFS= read -r f; do
      [ -n "${f}" ] || continue
      p="$(_grep_app_port_from_file "${f}" 2>/dev/null || true)"
      [ -n "${p}" ] && echo "${p}" && return 0
    done < <(find "${d}" -maxdepth 4 -type f \
      \( -name '*.py' -o -name '*.js' -o -name '*.jsx' -o -name '*.ts' -o -name '*.tsx' \
         -o -name '*.go' -o -name '*.properties' -o -name '*.yaml' -o -name '*.yml' \) \
      ! -path '*/node_modules/*' ! -path '*/vendor/*' ! -path '*/.git/*' \
      ! -path '*/dist/*' ! -path '*/build/*' ! -path '*/__pycache__/*' \
      2>/dev/null || true)
  done
  return 1
}

_detect_port_from_go() {
  local root="${1:-.}"
  local p
  [ -f "${root}/go.mod" ] || return 1
  # envOr("PORT", "8080") and envOr('PORT', '8080') — common Go config helper pattern.
  p="$(grep -RE 'envOr\([[:space:]]*["'\''`]PORT["'\''`][[:space:]]*,[[:space:]]*["'\''`][0-9]{2,5}["'\''`][[:space:]]*\)' \
    "${root}/cmd" "${root}/internal" "${root}/config" \
    --include='*.go' 2>/dev/null | grep -oE '[0-9]{2,5}' | tail -1 || true)"
  [ -n "${p}" ] && echo "${p}" && return 0
  p="$(grep -Rh 'env:"PORT"' "${root}/internal" "${root}/config" "${root}/cmd" 2>/dev/null \
    --include='*.go' | grep -oE 'envDefault:"[0-9]+"' | head -1 | grep -oE '[0-9]+' || true)"
  [ -n "${p}" ] && echo "${p}" && return 0
  p="$(grep -RE 'ListenAndServe\(":[0-9]+|ListenAndServe\("[^"]*:[0-9]+' "${root}/cmd" "${root}" \
    --include='*.go' --max-depth 3 2>/dev/null | grep -oE '[0-9]{2,5}' | head -1 || true)"
  [ -n "${p}" ] && echo "${p}" && return 0
  p="$(grep -RE 'Addr:[[:space:]]*":"[[:space:]]*\+.*:[[:space:]]*"[0-9]+|":[[:space:]]*"[0-9]+"' "${root}/cmd" "${root}/internal" \
    --include='*.go' 2>/dev/null | grep -oE ':[0-9]{2,5}' | head -1 | tr -d ':' || true)"
  [ -n "${p}" ] && echo "${p}" && return 0
  return 1
}

_detect_port_from_java() {
  local root="${1:-.}"
  local p f
  for f in \
    "${root}/src/main/resources/application.properties" \
    "${root}/application.properties" \
    "${root}/src/main/resources/application.yml" \
    "${root}/src/main/resources/application.yaml" \
    "${root}/application.yml"; do
    [ -f "${f}" ] || continue
    p="$(grep -oE '^[[:space:]]*server\.port[[:space:]]*=[[:space:]]*[0-9]+' "${f}" 2>/dev/null \
      | head -1 | grep -oE '[0-9]+' || true)"
    [ -n "${p}" ] && echo "${p}" && return 0
    p="$(grep -oE 'port:[[:space:]]*[0-9]+' "${f}" 2>/dev/null | head -1 | grep -oE '[0-9]+' || true)"
    [ -n "${p}" ] && echo "${p}" && return 0
  done
  return 1
}

_detect_port_from_python() {
  local root="${1:-.}"
  local p f
  p="$(_detect_port_from_dir "${root}" 2>/dev/null || true)"
  [ -n "${p}" ] && echo "${p}" && return 0
  for f in \
    "${root}/main.py" "${root}/app.py" "${root}/app/main.py" \
    "${root}/src/main.py" "${root}/wsgi.py" \
    "${root}/asgi.py" "${root}/manage.py" "${root}/config.py" "${root}/settings.py" \
    "${root}/backend/main.py" "${root}/backend/app.py" "${root}/backend/app/main.py" \
    "${root}/backend/src/main.py"; do
    [ -f "${f}" ] || continue
    p="$(_grep_app_port_from_file "${f}" 2>/dev/null || true)"
    [ -n "${p}" ] && echo "${p}" && return 0
  done
  if [ -f "${root}/pyproject.toml" ]; then
    p="$(grep -oE '(^|[[:space:]])(port|app_port)[[:space:]]*=[[:space:]]*[0-9]{2,5}' "${root}/pyproject.toml" 2>/dev/null \
      | grep -oE '[0-9]{2,5}' | head -1 || true)"
    _is_plausible_app_port "${p}" && echo "${p}" && return 0
  fi
  return 1
}

_detect_port_from_dockerfiles() {
  local df p
  for df in Dockerfile backend/Dockerfile server/Dockerfile api/Dockerfile; do
    [ -f "${df}" ] || continue
    p="$(_grep_first_port "${df}" 2>/dev/null || true)"
    [ -n "${p}" ] && echo "${p}" && return 0
  done
  return 1
}

_detect_health_from_go() {
  local root="${1:-.}"
  local h paths legacy go122 d f
  [ -f "${root}/go.mod" ] || return 1
  # find+xargs — portable (BSD grep lacks --max-depth/--include used by older scans).
  legacy=""
  for d in "${root}/cmd" "${root}/internal"; do
    [ -d "${d}" ] || continue
    while IFS= read -r f; do
      [ -n "${f}" ] || continue
      legacy="${legacy}"$'\n'"$(grep -E 'r\.(Get|Handle|HandleFunc|Route)\([[:space:]]*"([^"]+)"' "${f}" 2>/dev/null \
        | grep -oE '"/[^"]+"' | tr -d '"' || true)"
    done < <(find "${d}" -maxdepth 4 -name '*.go' 2>/dev/null || true)
  done
  go122=""
  for d in "${root}/cmd" "${root}/internal"; do
    [ -d "${d}" ] || continue
    while IFS= read -r f; do
      [ -n "${f}" ] || continue
      go122="${go122}"$'\n'"$(grep -E 'HandleFunc\([[:space:]]*"(GET[[:space:]]+)?/[^"]+"' "${f}" 2>/dev/null \
        | grep -oE '"(GET[[:space:]]+)?/[^"]+"' | tr -d '"' \
        | sed -E 's/^GET[[:space:]]+//' || true)"
    done < <(find "${d}" -maxdepth 4 -name '*.go' 2>/dev/null || true)
  done
  paths="$(printf '%s\n%s' "${legacy}" "${go122}" | _health_route_path_filter | sort -u || true)"
  h="$(echo "${paths}" | _pick_best_health_path 2>/dev/null || true)"
  [ -n "${h}" ] && echo "${h}" && return 0
  return 1
}

_detect_health_from_java() {
  local root="${1:-.}"
  local h f
  for f in \
    "${root}/src/main/resources/application.properties" \
    "${root}/application.properties" \
    "${root}/src/main/resources/application.yml"; do
    [ -f "${f}" ] || continue
    if grep -qiE 'actuator|management\.endpoints' "${f}" 2>/dev/null; then
      echo "/actuator/health"
      return 0
    fi
  done
  h="$(grep -RE '@(Get|Request)Mapping.*\(["'"'"'](/[^"'"'"']+)["'"'"']' "${root}/src" --include='*.java' 2>/dev/null \
    | grep -oE '/[^"'"'"']+' \
    | _health_route_path_filter \
    | _pick_best_health_path || true)"
  [ -n "${h}" ] && echo "${h}" && return 0
  return 1
}

_detect_health_from_python() {
  local root="${1:-.}"
  local h f paths all_paths
  [ -d "${root}" ] || return 1
  all_paths=""
  while IFS= read -r f; do
    [ -n "${f}" ] || continue
    paths="$(grep -oE '@app\.(get|route|head)\([[:space:]]*["'\''](/[^"'\'']+)["'\'']' "${f}" 2>/dev/null \
      | grep -oE '/[^"'\'']+' || true)"
    [ -n "${paths}" ] && all_paths="${all_paths}"$'\n'"${paths}"
  done < <(find "${root}" -maxdepth 5 -name '*.py' \
    ! -path '*/.venv/*' ! -path '*/venv/*' ! -path '*/__pycache__/*' \
    ! -path '*/.git/*' ! -path '*/site-packages/*' \
    2>/dev/null || true)
  [ -n "${all_paths}" ] || return 1
  h="$(printf '%s\n' "${all_paths}" | _health_route_path_filter | sort -u | _pick_best_health_path 2>/dev/null || true)"
  [ -n "${h}" ] && echo "${h}" && return 0
  return 1
}

_detect_health_in_dockerfile_v2() {
  local file="$1"
  local h paths
  h="$(_detect_health_in_dockerfile "${file}" 2>/dev/null || true)"
  [ -n "${h}" ] && echo "${h}" && return 0
  paths="$(grep -oE 'https?://[^[:space:]]+' "${file}" 2>/dev/null \
    | sed -E 's|^https?://[^/]+||' \
    | tr -d '"'"'" \
    | _health_route_path_filter \
    | sort -u || true)"
  h="$(echo "${paths}" | _pick_best_health_path 2>/dev/null || true)"
  [ -n "${h}" ] && echo "${h}" && return 0
  return 1
}

_resolve_backend_port() {
  local root="${1:-.}"
  local p
  # Explicit deploy manifest / env templates beat Dockerfile (Copilot may scaffold stale EXPOSE).
  p="$(_detect_port_from_manifest "${root}" 2>/dev/null || true)"
  [ -n "${p}" ] && echo "${p}" && return 0
  p="$(_detect_port_from_env_templates "${root}" 2>/dev/null || true)"
  [ -n "${p}" ] && echo "${p}" && return 0
  # Application source first — Dockerfile may not exist yet or may have stale EXPOSE during analyze.
  p="$(_detect_port_from_dir "${root}" 2>/dev/null || true)"
  [ -n "${p}" ] && echo "${p}" && return 0
  p="$(_detect_port_from_go "${root}" 2>/dev/null || true)"
  [ -n "${p}" ] && echo "${p}" && return 0
  p="$(_detect_port_from_java "${root}" 2>/dev/null || true)"
  [ -n "${p}" ] && echo "${p}" && return 0
  p="$(_detect_port_from_python "${root}" 2>/dev/null || true)"
  [ -n "${p}" ] && echo "${p}" && return 0
  p="$(_detect_port_from_repo_sources "${root}" 2>/dev/null || true)"
  [ -n "${p}" ] && echo "${p}" && return 0
  return 1
}

_resolve_backend_health() {
  local root="${1:-.}"
  local h _bf
  # Explicit deploy manifest / env templates beat Dockerfile (Copilot may scaffold stale HEALTHCHECK).
  h="$(_detect_health_from_manifest "${root}" 2>/dev/null || true)"
  [ -n "${h}" ] && echo "${h}" && return 0
  h="$(_detect_health_from_env_templates "${root}" 2>/dev/null || true)"
  [ -n "${h}" ] && echo "${h}" && return 0
  if [ -d "${root}/src" ]; then
    h="$(_grep_health_paths_from_route_handlers "${root}/src" 2>/dev/null || true)"
    [ -n "${h}" ] && echo "${h}" && return 0
  fi
  for _bf in \
    "${root}/app/main.py" "${root}/app/app.py" \
    "${root}/server.ts" "${root}/server.js" "${root}/app.ts" "${root}/app.js" \
    "${root}/main.ts" "${root}/main.js" \
    "${root}/src/server.ts" "${root}/src/server.js" \
    "${root}/src/app.ts" "${root}/src/app.js" \
    "${root}/src/main.ts" "${root}/src/main.js" \
    "${root}/src/index.ts" "${root}/src/index.js" "${root}/index.ts"; do
    h="$(_detect_health_in_file "${_bf}" 2>/dev/null || true)"
    [ -n "${h}" ] && echo "${h}" && return 0
  done
  h="$(_grep_health_paths_from_route_handlers "${root}" 2>/dev/null || true)"
  [ -n "${h}" ] && echo "${h}" && return 0
  h="$(_detect_health_from_go "${root}" 2>/dev/null || true)"
  [ -n "${h}" ] && echo "${h}" && return 0
  h="$(_detect_health_from_java "${root}" 2>/dev/null || true)"
  [ -n "${h}" ] && echo "${h}" && return 0
  h="$(_detect_health_from_python "${root}" 2>/dev/null || true)"
  [ -n "${h}" ] && echo "${h}" && return 0
  if [ -d "${root}/app" ]; then
    h="$(_grep_health_paths_from_route_handlers "${root}/app" 2>/dev/null || true)"
    [ -n "${h}" ] && echo "${h}" && return 0
  fi
  h="$(_detect_health_from_repo_sources "${root}" 2>/dev/null || true)"
  [ -n "${h}" ] && echo "${h}" && return 0
  return 1
}

# ── Resolve frontend / backend roots ─────────────────────────────
if [ -f package.json ]; then
  FE_ROOT="."
  FE_PKG="package.json"
elif [ -f frontend/package.json ]; then
  FE_ROOT="frontend"
  FE_PKG="frontend/package.json"
fi

for _be_candidate in backend server api apps/api; do
  if [ -f "${_be_candidate}/package.json" ] && _has_express_in_dir "${_be_candidate}"; then
    BE_ROOT="${_be_candidate}"
    BE_PKG="${_be_candidate}/package.json"
    break
  fi
  if [ -d "${_be_candidate}" ] && { \
    { [ -f "${_be_candidate}/package.json" ] && [ -d "${_be_candidate}/src" ]; } || \
    [ -f "${_be_candidate}/Dockerfile" ] || [ -f "${_be_candidate}/go.mod" ]; \
  }; then
    BE_ROOT="${_be_candidate}"
    [ -f "${_be_candidate}/package.json" ] && BE_PKG="${_be_candidate}/package.json"
    break
  fi
done

if _is_split_fullstack_layout; then
  HAS_FE=true
  if [ -z "${BE_ROOT}" ]; then
    BE_ROOT="backend"
    [ -f backend/package.json ] && BE_PKG="backend/package.json"
  fi
fi

if [ -z "${BE_ROOT}" ] && _has_root_http_server "."; then
  BE_ROOT="."
  [ -f package.json ] && BE_PKG="package.json"
elif [ -z "${BE_ROOT}" ] && [ -f package.json ] && _has_express_in_dir "."; then
  BE_ROOT="."
  BE_PKG="package.json"
fi

if [ -z "${BE_ROOT}" ] && [ -f go.mod ] && \
  find . \( -name node_modules -o -name .git \) -prune -o -type f -name "*.go" -print -quit | grep -q .; then
  BE_ROOT="."
fi

if [ -z "${BE_ROOT}" ] && [ -f backend/go.mod ]; then
  BE_ROOT="backend"
fi

if [ -z "${BE_ROOT}" ] && [ -f requirements.txt ] && \
  find . \( -name node_modules -o -name .git \) -prune -o -type f -name "*.py" -print -quit | grep -q .; then
  BE_ROOT="."
fi

if [ -n "${FE_PKG}" ]; then
  HAS_FE=true
fi

# ── Substantive backend (API runtime, not nginx-only static image) ─
SUBSTANTIVE_BE=false

if [ -n "${BE_ROOT}" ]; then
  SUBSTANTIVE_BE=true
elif [ -f backend/Dockerfile ] && _dockerfile_is_api_runtime "backend/Dockerfile"; then
  SUBSTANTIVE_BE=true
elif [ -f Dockerfile ] && _dockerfile_is_api_runtime "Dockerfile"; then
  SUBSTANTIVE_BE=true
elif [ -f pom.xml ] || [ -f serverless.yml ] || [ -f host.json ]; then
  SUBSTANTIVE_BE=true
elif [ -f go.mod ] && \
  find . \( -name node_modules -o -name .git \) -prune -o -type f -name "*.go" -print -quit | grep -q .; then
  SUBSTANTIVE_BE=true
elif [ -f requirements.txt ] && \
  find . \( -name node_modules -o -name .git \) -prune -o -type f -name "*.py" -print -quit | grep -q .; then
  SUBSTANTIVE_BE=true
fi

if [ "$SUBSTANTIVE_BE" = "true" ]; then
  HAS_BE=true
fi

# ── Frontend API / auth signals ──────────────────────────────────
FE_SCAN_DIRS=(src public)
[ -d frontend/src ] && FE_SCAN_DIRS+=(frontend/src)
[ -d frontend/public ] && FE_SCAN_DIRS+=(frontend/public)
[ -d client/src ] && FE_SCAN_DIRS+=(client/src)
[ -d web/src ] && FE_SCAN_DIRS+=(web/src)
[ -d static ] && FE_SCAN_DIRS+=(static)

HTML_SCAN_DIRS=(static public .)
[ -d frontend/public ] && HTML_SCAN_DIRS+=(frontend/public)
[ -d frontend ] && HTML_SCAN_DIRS+=(frontend)

if _fe_scan 'axios|fetch[[:space:]]*\(|/api/|API_BASE_URL|import\.meta\.env\.VITE_|VITE_API|REACT_APP_|REACT_APP_API|NEXT_PUBLIC_|NEXT_PUBLIC_API|GRAPHQL_ENDPOINT' "${FE_SCAN_DIRS[@]}"; then
  _mark_backend_dep "frontend-calls-api" "medium"
fi
if _html_scan 'fetch[[:space:]]*\(|/api/|axios' "${HTML_SCAN_DIRS[@]}"; then
  _mark_backend_dep "frontend-calls-api" "medium"
fi
if _fe_scan 'openai|OpenAI\(|@supabase/supabase-js|graphql-request|@apollo/client' "${FE_SCAN_DIRS[@]}"; then
  _mark_backend_dep "browser-api-sdk" "medium"
fi
if _fe_scan 'auth0|cognito|oauth|firebase|graphql|jwt' "${FE_SCAN_DIRS[@]}"; then
  _mark_backend_dep "auth-or-api-integration" "medium"
fi

_check_pkg_for_client_deps() {
  local pkg="$1"
  [ -f "${pkg}" ] || return 1
  grep -qE '"openai"|"@aws-sdk/|"@supabase/|"socket\.io-client"' "${pkg}" 2>/dev/null
}

if _check_pkg_for_client_deps package.json 2>/dev/null || _check_pkg_for_client_deps "${FE_PKG:-/nonexistent}"; then
  _has_server_src=false
  if _has_root_http_server "." || _has_root_http_server "${BE_ROOT:-/nonexistent}"; then
    _has_server_src=true
  fi
  for _sd in src server api backend apps/api frontend; do
    [ "$_has_server_src" = "true" ] && break
    [ -d "$_sd" ] || continue
    if _fe_scan 'express|fastify|@nestjs/|koa|hapi|spring-boot|from [\"'\'']fastapi|uvicorn|Flask' "$_sd"; then
      _has_server_src=true
      break
    fi
  done
  if [ "$_has_server_src" != "true" ] && _has_express_in_dir "."; then
    _has_server_src=true
  fi
  if [ "$_has_server_src" != "true" ]; then
    _mark_backend_dep "package-api-client-no-server" "medium"
  fi
fi

# ── Project type ─────────────────────────────────────────────────
_root_pkg() { [ -f package.json ] && echo "package.json" || echo ""; }

if [ -f "serverless.yml" ] && [ -f "go.mod" ]; then
  TYPE="go-serverless"
elif [ -f "serverless.yml" ] && [ -n "$(_root_pkg)" ]; then
  TYPE="node-serverless"
elif [ -f "host.json" ] && [ -n "$(_root_pkg)" ]; then
  TYPE="az-func-node"
elif [ -n "${FE_PKG}" ] && grep -qi '"next"' "${FE_PKG}" 2>/dev/null; then
  TYPE="nextjs"
  FRONTEND_PROJECT_TYPE="nextjs"
elif [ -f "angular.json" ]; then
  TYPE="angular"
  FRONTEND_PROJECT_TYPE="angular"
elif [ -n "${FE_PKG}" ] && _is_react_pkg "${FE_PKG}"; then
  FRONTEND_PROJECT_TYPE="react"
  if [ "$HAS_BE" = "true" ] && [ -n "${BE_ROOT}" ]; then
    if [ "${BE_ROOT}" != "." ] || _has_express_in_dir "."; then
      TYPE="node-server-ecs"
      BACKEND_PROJECT_TYPE="node-server-ecs"
    else
      TYPE="react"
    fi
  else
    TYPE="react"
  fi
elif [ -f "Dockerfile" ] && [ -f "requirements.txt" ]; then
  TYPE="python-server-ecs"
  BACKEND_PROJECT_TYPE="python-server-ecs"
elif [ -f "Dockerfile" ] && [ -f "go.mod" ]; then
  TYPE="go-server-ecs"
  BACKEND_PROJECT_TYPE="go-server-ecs"
elif [ -f "backend/Dockerfile" ] && [ -f "backend/go.mod" ]; then
  TYPE="go-server-ecs"
  BACKEND_PROJECT_TYPE="go-server-ecs"
  [ -z "${BE_ROOT}" ] && BE_ROOT="backend"
elif [ -n "${BE_ROOT}" ] && [ -f "${BE_PKG}" ]; then
  TYPE="node-server-ecs"
  BACKEND_PROJECT_TYPE="node-server-ecs"
  HAS_BE=true
elif [ -f "pom.xml" ]; then
  TYPE="java-springboot"
elif find . -name "*.csproj" 2>/dev/null | grep -q .; then
  TYPE="dotnet-api"
elif [ -f "Chart.yaml" ]; then
  TYPE="helm-chart"
elif [ -f "main.tf" ]; then
  TYPE="terraform-module"
elif [ -f "docker-compose.yml" ]; then
  TYPE="docker-compose"
elif _has_go_sources; then
  TYPE="go-server-ecs"
  BACKEND_PROJECT_TYPE="go-server-ecs"
elif _has_python_sources; then
  TYPE="python-server-ecs"
  BACKEND_PROJECT_TYPE="python-server-ecs"
elif find . \
  \( -name node_modules -o -name .git -o -name frontend \) -prune -o \
  -type f \( -iname "index.html" -o -iname "index.htm" \) \
  -print -quit 2>/dev/null | grep -q .; then
  TYPE="static-html-s3"
  HAS_FE=true
elif [ -z "$(_root_pkg)" ] && [ -z "${FE_PKG}" ] && \
  find . \
  \( -name node_modules -o -name .git \) -prune -o \
  -type f \( -iname "*.html" -o -iname "*.htm" \) \
  ! -iname "index.html" ! -iname "index.htm" \
  -print -quit 2>/dev/null | grep -q .; then
  TYPE="uploaded-html-site"
  HAS_FE=true
elif [ -f "Makefile" ] && [ -z "$(_root_pkg)" ] && [ -z "${FE_PKG}" ]; then
  if [ "$SUBSTANTIVE_BE" != "true" ] && \
    find . \
    \( -name node_modules -o -name .git \) -prune -o \
    -type f \( -iname "*.html" -o -iname "*.htm" \) \
    -print -quit 2>/dev/null | grep -q .; then
    TYPE="uploaded-html-site"
    HAS_FE=true
  else
    TYPE="generic-makefile"
  fi
fi

# Static HTML without package.json still counts as a frontend shell.
if [ -z "${FE_PKG}" ] && _has_static_html_frontend; then
  HAS_FE=true
  if [ -z "${FRONTEND_PROJECT_TYPE}" ]; then
    FRONTEND_PROJECT_TYPE="$(_detect_static_html_frontend_type || true)"
  fi
fi

# React + BFF in one container (server/ at root)
_has_bff_entry=false
for _bff in server/index.js server/index.ts server/src/index.js server/src/index.ts; do
  [ -f "$_bff" ] && _has_bff_entry=true && break
done
if [ "${FRONTEND_PROJECT_TYPE}" = "react" ] || [ "$TYPE" = "react" ]; then
  if [ -f Dockerfile ] && [ "$_has_bff_entry" = "true" ] && _dockerfile_is_api_runtime "Dockerfile"; then
    TYPE="react-bff-ecs"
  fi
fi

TYPE="${TYPE:-unknown}"
if [ -z "${FRONTEND_PROJECT_TYPE}" ] && [ "$HAS_FE" = "true" ]; then
  _resolved_ft="$(_resolve_frontend_project_type 2>/dev/null || true)"
  if [ -n "${_resolved_ft}" ]; then
    FRONTEND_PROJECT_TYPE="${_resolved_ft}"
  else
    FRONTEND_PROJECT_TYPE="${TYPE}"
  fi
fi
[ -z "${BACKEND_PROJECT_TYPE}" ] && [ "$HAS_BE" = "true" ] && BACKEND_PROJECT_TYPE="${TYPE}"

# ── Repo shape & deployment mode ─────────────────────────────────
if [ "$HAS_FE" = "true" ] && [ "$HAS_BE" = "true" ]; then
  REPO_SHAPE="fullstack"
elif [ "$HAS_FE" = "true" ]; then
  REPO_SHAPE="frontend-only"
elif [ "$HAS_BE" = "true" ]; then
  REPO_SHAPE="backend-only"
fi

if [ "$HAS_FE" = "true" ] && [ "$BACKEND_REQUIRED" = "true" ]; then
  DEPLOYMENT_MODE="frontend-with-backend-dependency"
fi
if [ "$HAS_BE" = "true" ]; then
  DEPLOYMENT_MODE="fullstack-runtime"
fi

# Split frontend/ + backend/ → ECS for API; frontend may deploy separately (S3) or be copied in Dockerfile.
_apply_split_fullstack_ecs

if [ "${REPO_SHAPE}" = "fullstack" ] && [ "${HAS_BE}" = "true" ]; then
  _fe_shell="${FRONTEND_PROJECT_TYPE}"
  if [ -z "${_fe_shell}" ] || _frontend_type_is_backend_ecs "${_fe_shell}"; then
    _fe_shell="$(_resolve_frontend_project_type 2>/dev/null || true)"
  fi
  _be_inferred="$(_infer_backend_project_type || true)"
  if [ -n "${_be_inferred}" ]; then
    [ -n "${_fe_shell}" ] && FRONTEND_PROJECT_TYPE="${_fe_shell}"
    TYPE="${_be_inferred}"
    BACKEND_PROJECT_TYPE="${_be_inferred}"
  fi
  DEPLOYMENT_MODE="fullstack-runtime"
fi

# Final guard: frontend/ + backend/ always maps to ECS backend type for deploy/infra workflows.
_apply_split_fullstack_ecs

FULLSTACK_LAYOUT="$(classify_fullstack_layout 2>/dev/null || echo none)"

# ── Port / health from repo (always preferred over workflow inputs) ─
_port_health_root="${BE_ROOT:-.}"
_should_resolve_port_health=false
if [ -n "${BE_ROOT}" ] || _has_root_http_server "."; then
  _should_resolve_port_health=true
fi
for _mf in ".abcd/deploy.json" "deploy.manifest.json" ".abcd/health.json" "secrets.manifest.json"; do
  [ -f "${_mf}" ] && _should_resolve_port_health=true && break
done
if [ "${_should_resolve_port_health}" = "true" ]; then
  BE_PORT="$(_resolve_backend_port "${_port_health_root}" 2>/dev/null || true)"
  BE_HEALTH="$(_resolve_backend_health "${_port_health_root}" 2>/dev/null || true)"
  [ -n "${BE_PORT}" ] && BE_PORT_SOURCE="repo-backend"
  [ -n "${BE_HEALTH}" ] && BE_HEALTH_SOURCE="repo-backend"
fi
if [ -z "${BE_PORT}" ]; then
  BE_PORT="$(_detect_port_from_manifest "." 2>/dev/null || true)"
  [ -z "${BE_PORT}" ] && BE_PORT="$(_detect_port_from_env_templates "." 2>/dev/null || true)"
fi
if [ -z "${BE_HEALTH}" ]; then
  BE_HEALTH="$(_detect_health_from_manifest "." 2>/dev/null || true)"
  [ -z "${BE_HEALTH}" ] && BE_HEALTH="$(_detect_health_from_env_templates "." 2>/dev/null || true)"
fi

# README documents local/dev setup when Copilot has not wired routes in source yet.
if [ -z "${BE_HEALTH}" ]; then
  BE_HEALTH="$(_detect_health_from_readme "${_port_health_root}" 2>/dev/null || true)"
  [ -n "${BE_HEALTH}" ] && BE_HEALTH_SOURCE="repo-readme"
fi

# Container Dockerfile is deploy truth for listen port when source is silent; README often documents local dev port.
if [ -z "${BE_PORT}" ] && [ "${HAS_BE}" = "true" ]; then
  BE_PORT="$(_detect_port_from_dockerfiles 2>/dev/null || true)"
  [ -n "${BE_PORT}" ] && BE_PORT_SOURCE="repo-dockerfile"
fi
if [ -z "${BE_PORT}" ]; then
  BE_PORT="$(_detect_port_from_readme "${_port_health_root}" 2>/dev/null || true)"
  [ -n "${BE_PORT}" ] && BE_PORT_SOURCE="repo-readme"
fi

if [ -z "${BE_HEALTH}" ] && [ "${HAS_BE}" = "true" ]; then
  for _hdf in Dockerfile backend/Dockerfile; do
    [ -f "${_hdf}" ] || continue
    BE_HEALTH="$(_detect_health_in_dockerfile_v2 "${_hdf}" 2>/dev/null || true)"
    if [ -n "${BE_HEALTH}" ]; then
      BE_HEALTH_SOURCE="repo-dockerfile"
      break
    fi
  done
fi

if [ -f nginx.conf ]; then
  _np="$(_grep_first_port nginx.conf 2>/dev/null || true)"
  [ -n "${_np}" ] && FE_PORT="${_np}"
  _nh="$(_detect_health_in_file nginx.conf 2>/dev/null || true)"
  [ -n "${_nh}" ] && FE_HEALTH="${_nh}"
fi

if [ -f Dockerfile ] && _dockerfile_is_nginx_static "Dockerfile"; then
  _dp="$(_grep_first_port Dockerfile 2>/dev/null || true)"
  [ -n "${_dp}" ] && FE_PORT="${_dp}"
fi

# Primary port/health: backend API when present, else frontend container, else workflow inputs
if [ -n "${BE_PORT}" ]; then
  PORT_RESOLVED="${BE_PORT}"
  PORT_SOURCE="${BE_PORT_SOURCE:-repo-backend}"
elif [ -n "${FE_PORT}" ]; then
  PORT_RESOLVED="${FE_PORT}"
  PORT_SOURCE="repo-frontend"
else
  PORT_RESOLVED="${INPUT_PORT}"
  PORT_SOURCE="workflow-input"
fi

if [ -n "${BE_HEALTH}" ]; then
  HEALTH_RESOLVED="${BE_HEALTH}"
  HEALTH_SOURCE="${BE_HEALTH_SOURCE:-repo-backend}"
elif [ -n "${FE_HEALTH}" ]; then
  HEALTH_RESOLVED="${FE_HEALTH}"
  HEALTH_SOURCE="repo-frontend"
else
  HEALTH_RESOLVED="${INPUT_HEALTH}"
  HEALTH_SOURCE="workflow-input"
fi

# Warn when Dockerfile HEALTHCHECK / EXPOSE disagree with app source (infra uses source-derived values).
if [ "${HAS_BE}" = "true" ] && [ -n "${BE_HEALTH}" ] && [[ "${HEALTH_SOURCE}" == repo-* ]]; then
  _dockerfile_health=""
  for _hdf in "${BE_ROOT:-backend}/Dockerfile" Dockerfile backend/Dockerfile; do
    [ -f "${_hdf}" ] || continue
    _dockerfile_health="$(_detect_health_in_dockerfile_v2 "${_hdf}" 2>/dev/null || true)"
    [ -n "${_dockerfile_health}" ] && break
  done
  if [ -n "${_dockerfile_health}" ] && [ "${BE_HEALTH}" != "${_dockerfile_health}" ]; then
    echo "::warning title=Health path mismatch::App source defines ${BE_HEALTH} but Dockerfile HEALTHCHECK uses ${_dockerfile_health}. Update Dockerfile HEALTHCHECK to ${BE_HEALTH} (ECS will use ${HEALTH_RESOLVED})."
  fi
fi
if [ "${HAS_BE}" = "true" ] && [ -n "${BE_PORT}" ] && [[ "${PORT_SOURCE}" == repo-* ]]; then
  _dockerfile_port=""
  for _pdf in "${BE_ROOT:-backend}/Dockerfile" Dockerfile backend/Dockerfile; do
    [ -f "${_pdf}" ] || continue
    _dockerfile_port="$(_grep_first_port "${_pdf}" 2>/dev/null || true)"
    [ -n "${_dockerfile_port}" ] && break
  done
  if [ -n "${_dockerfile_port}" ] && [ "${BE_PORT}" != "${_dockerfile_port}" ]; then
    echo "::warning title=Port mismatch::App source uses port ${BE_PORT} but Dockerfile EXPOSE/ENV PORT is ${_dockerfile_port}. Align Dockerfile with source (ECS will use ${PORT_RESOLVED})."
  fi
fi

# DB path from repo .env.example
_repo_db="$(_detect_db_path_from_repo 2>/dev/null || true)"
if [ -n "${_repo_db}" ]; then
  DB_PATH_RESOLVED="${_repo_db}"
  DB_PATH_SOURCE="repo-env-example"
elif [ -n "${INPUT_DB_PATH}" ]; then
  DB_PATH_RESOLVED="${INPUT_DB_PATH}"
  DB_PATH_SOURCE="workflow-input"
fi

# Secrets Manager — provision only when repo signals runtime secrets (.env.example, code, manifest).
# shellcheck source=detect-secrets-manager.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/detect-secrets-manager.sh"
detect_secrets_manager_signals

# Substantive root server (e.g. server.js + index.html) — accurate reason beats heuristics.
if [ "$HAS_BE" = "true" ] && _has_root_http_server "${BE_ROOT:-.}"; then
  BACKEND_CONFIDENCE="high"
  case "${BACKEND_REASON}" in
    package-api-client-no-server|none)
      BACKEND_REASON="root-http-server"
      ;;
  esac
fi

# Manual workflow_dispatch override (use-workflow-inputs: true)
if [ "${INPUT_OVERRIDE}" = "true" ]; then
  [ -n "${INPUT_PORT}" ] && PORT_RESOLVED="${INPUT_PORT}" && PORT_SOURCE="workflow-override"
  [ -n "${INPUT_HEALTH}" ] && HEALTH_RESOLVED="${INPUT_HEALTH}" && HEALTH_SOURCE="workflow-override"
  [ -n "${INPUT_DB_PATH}" ] && DB_PATH_RESOLVED="${INPUT_DB_PATH}" && DB_PATH_SOURCE="workflow-override"
  if [ -n "${INPUT_SECRETS_MANAGER}" ]; then
    case "${INPUT_SECRETS_MANAGER}" in
      true|True|TRUE|1|yes|Yes|YES)
        SECRETS_MANAGER_REQUIRED=true
        SECRETS_MANAGER_SOURCE="workflow-override"
        SECRETS_MANAGER_REASON="use-workflow-inputs"
        ;;
      *)
        SECRETS_MANAGER_REQUIRED=false
        SECRETS_MANAGER_SOURCE="workflow-override"
        SECRETS_MANAGER_REASON="use-workflow-inputs"
        ;;
    esac
  fi
fi

# Notices when repo values beat workflow defaults (visible in Actions log + summary)
if [[ "${INPUT_OVERRIDE}" != "true" ]]; then
  case "${PORT_SOURCE}" in
    repo-backend|repo-frontend|repo-readme|repo-dockerfile)
      if [[ -n "${INPUT_PORT}" && "${PORT_RESOLVED}" != "${INPUT_PORT}" ]]; then
        echo "::notice title=Port from repo::Using port ${PORT_RESOLVED} (${PORT_SOURCE}); workflow input was ${INPUT_PORT} (ignored)."
      fi
      ;;
    workflow-input)
      if [[ "${HAS_BE}" = "true" && "${TYPE}" == *ecs* ]]; then
        echo "::warning title=No repo port detected::ECS will use workflow fallback port ${PORT_RESOLVED}. Add PORT/health route in source, document port in README, or EXPOSE/ENV PORT in Dockerfile."
      fi
      ;;
  esac
  case "${HEALTH_SOURCE}" in
    repo-backend|repo-frontend|repo-readme|repo-dockerfile)
      if [[ -n "${INPUT_HEALTH}" && "${HEALTH_RESOLVED}" != "${INPUT_HEALTH}" ]]; then
        echo "::notice title=Health path from repo::Using ${HEALTH_RESOLVED} (${HEALTH_SOURCE}); workflow input was ${INPUT_HEALTH} (ignored)."
      fi
      ;;
    workflow-input)
      if [[ "${HAS_BE}" = "true" && "${TYPE}" == *ecs* ]]; then
        echo "::warning title=No repo health path detected::ECS will use workflow fallback ${HEALTH_RESOLVED}. Add a health route in source, document GET /health in README, or HEALTHCHECK in Dockerfile."
      fi
      ;;
  esac
  if _is_split_fullstack_layout && [[ "${TYPE}" == *ecs* ]]; then
    echo "::notice title=Split fullstack layout::frontend/ + backend/ detected — one ECS image (docker build -f backend/Dockerfile .); CI builds frontend/ and bundles the whole frontend/ folder before deploy."
  fi
  if [[ "${SECRETS_MANAGER_REQUIRED}" = "true" ]]; then
    echo "::notice title=Secrets Manager::Provision SM (${SECRETS_MANAGER_SOURCE}: ${SECRETS_MANAGER_REASON}). ECS keys: ${CONTAINER_SECRET_KEYS:-<none from repo>}."
  else
    echo "::notice title=Secrets Manager::Skip SM — no secret signals in repo (${SECRETS_MANAGER_SOURCE})."
  fi
fi

# ── Docker build target (root vs backend/) ───────────────────────
DOCKERFILE_PATH=""
DOCKER_BUILD_CONTEXT=""
if [ -f .github/scripts/resolve-docker-build.sh ]; then
  eval "$(bash .github/scripts/resolve-docker-build.sh --shell)"
  DOCKERFILE_PATH="${DOCKERFILE_PATH:-}"
  DOCKER_BUILD_CONTEXT="${DOCKER_BUILD_CONTEXT:-}"
fi

# ── Runtime versions from repo manifests (go.mod, package.json, etc.) ─
RUNTIME_CTX="${BE_ROOT:-.}"
# shellcheck source=runtime-versions.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/runtime-versions.sh"
emit_runtime_versions "${RUNTIME_CTX}"

# ── GitHub Actions outputs ───────────────────────────────────────
if [ -n "${GITHUB_OUTPUT:-}" ]; then
  {
    echo "project_type=${TYPE}"
    echo "has_frontend=${HAS_FE}"
    echo "has_backend=${HAS_BE}"
    echo "repo_shape=${REPO_SHAPE}"
    echo "backend_required=${BACKEND_REQUIRED}"
    echo "backend_confidence=${BACKEND_CONFIDENCE}"
    echo "backend_reason=${BACKEND_REASON}"
    echo "deployment_mode=${DEPLOYMENT_MODE}"
    echo "fullstack_layout=${FULLSTACK_LAYOUT}"
    echo "port=${PORT_RESOLVED}"
    echo "health_check_path=${HEALTH_RESOLVED}"
    echo "frontend_root=${FE_ROOT}"
    echo "backend_root=${BE_ROOT}"
    echo "frontend_project_type=${FRONTEND_PROJECT_TYPE}"
    echo "backend_project_type=${BACKEND_PROJECT_TYPE}"
    echo "frontend_port=${FE_PORT}"
    echo "frontend_health_path=${FE_HEALTH}"
    echo "backend_port=${BE_PORT}"
    echo "backend_health_path=${BE_HEALTH}"
    echo "port_source=${PORT_SOURCE}"
    echo "health_source=${HEALTH_SOURCE}"
    echo "db_path=${DB_PATH_RESOLVED}"
    echo "db_path_source=${DB_PATH_SOURCE}"
    echo "dockerfile_path=${DOCKERFILE_PATH}"
    echo "docker_build_context=${DOCKER_BUILD_CONTEXT}"
    echo "go_version=${GO_VERSION}"
    echo "go_toolchain=${GO_TOOLCHAIN}"
    echo "node_version=${NODE_VERSION}"
    echo "python_version=${PYTHON_VERSION}"
    echo "java_version=${JAVA_VERSION}"
    echo "secrets_manager_required=${SECRETS_MANAGER_REQUIRED}"
    echo "secrets_manager_source=${SECRETS_MANAGER_SOURCE}"
    echo "secrets_manager_reason=${SECRETS_MANAGER_REASON}"
    echo "container_secret_keys=${CONTAINER_SECRET_KEYS}"
  } >> "${GITHUB_OUTPUT}"
fi

if [ -n "${ANALYZE_HANDOFF:-}" ]; then
  jq -n \
    --arg project_type "$TYPE" \
    --arg has_frontend "$HAS_FE" \
    --arg has_backend "$HAS_BE" \
    --arg repo_shape "$REPO_SHAPE" \
    --arg backend_required "$BACKEND_REQUIRED" \
    --arg backend_confidence "$BACKEND_CONFIDENCE" \
    --arg backend_reason "$BACKEND_REASON" \
    --arg deployment_mode "$DEPLOYMENT_MODE" \
    --arg fullstack_layout "$FULLSTACK_LAYOUT" \
    --arg port "$PORT_RESOLVED" \
    --arg health_check_path "$HEALTH_RESOLVED" \
    --arg frontend_root "$FE_ROOT" \
    --arg backend_root "$BE_ROOT" \
    --arg frontend_project_type "$FRONTEND_PROJECT_TYPE" \
    --arg backend_project_type "$BACKEND_PROJECT_TYPE" \
    --arg frontend_port "$FE_PORT" \
    --arg frontend_health_path "$FE_HEALTH" \
    --arg backend_port "$BE_PORT" \
    --arg backend_health_path "$BE_HEALTH" \
    --arg port_source "$PORT_SOURCE" \
    --arg health_source "$HEALTH_SOURCE" \
    --arg db_path "$DB_PATH_RESOLVED" \
    --arg db_path_source "$DB_PATH_SOURCE" \
    --arg dockerfile_path "$DOCKERFILE_PATH" \
    --arg docker_build_context "$DOCKER_BUILD_CONTEXT" \
    --arg secrets_manager_required "$SECRETS_MANAGER_REQUIRED" \
    --arg secrets_manager_source "$SECRETS_MANAGER_SOURCE" \
    --arg secrets_manager_reason "$SECRETS_MANAGER_REASON" \
    --arg container_secret_keys "$CONTAINER_SECRET_KEYS" \
    '{
      project_type: $project_type,
      has_frontend: $has_frontend,
      has_backend: $has_backend,
      repo_shape: $repo_shape,
      backend_required: $backend_required,
      backend_confidence: $backend_confidence,
      backend_reason: $backend_reason,
      deployment_mode: $deployment_mode,
      fullstack_layout: $fullstack_layout,
      port: $port,
      health_check_path: $health_check_path,
      frontend_root: $frontend_root,
      backend_root: $backend_root,
      frontend_project_type: $frontend_project_type,
      backend_project_type: $backend_project_type,
      frontend_port: $frontend_port,
      frontend_health_path: $frontend_health_path,
      backend_port: $backend_port,
      backend_health_path: $backend_health_path,
      port_source: $port_source,
      health_source: $health_source,
      db_path: $db_path,
      db_path_source: $db_path_source,
      dockerfile_path: $dockerfile_path,
      docker_build_context: $docker_build_context,
      secrets_manager_required: $secrets_manager_required,
      secrets_manager_source: $secrets_manager_source,
      secrets_manager_reason: $secrets_manager_reason,
      container_secret_keys: $container_secret_keys
    }' > "${ANALYZE_HANDOFF}"
fi

echo "detect-stack: type=${TYPE} shape=${REPO_SHAPE} layout=${FULLSTACK_LAYOUT} fe=${HAS_FE} be=${HAS_BE} port=${PORT_RESOLVED} (${PORT_SOURCE}) health=${HEALTH_RESOLVED} (${HEALTH_SOURCE}) db=${DB_PATH_RESOLVED:-—} (${DB_PATH_SOURCE}) sm=${SECRETS_MANAGER_REQUIRED} (${SECRETS_MANAGER_SOURCE}) sm_keys=${CONTAINER_SECRET_KEYS:-—} docker=${DOCKERFILE_PATH:-—} (context=${DOCKER_BUILD_CONTEXT:-—})"