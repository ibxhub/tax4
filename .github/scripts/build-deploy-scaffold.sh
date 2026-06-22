#!/usr/bin/env bash
# build-deploy-scaffold.sh — Detect missing Dockerfile/Makefile gaps and write deploy-scaffold.md.
#
# Required env (from detect-stack / analyze job outputs):
#   PROJECT_TYPE, FRONTEND_TYPE, REPO_SHAPE, HAS_BE, BACKEND_REQUIRED, BACKEND_REASON,
#   DEPLOYMENT_MODE, FULLSTACK_LAYOUT, PORT, HEALTH_PATH, PORT_SOURCE, HEALTH_SOURCE,
#   SECRETS_MANAGER_REQUIRED, CONTAINER_SECRET_KEYS, BACKEND_ROOT, FRONTEND_ROOT
#
# Outputs (GITHUB_OUTPUT): need_scaffold, missing_count
# Writes: deploy-scaffold.md

set -euo pipefail
source .github/scripts/fullstack-layout.sh
PORT="${PORT}"
HEALTH_PATH="${HEALTH_PATH}"
FULLSTACK_LAYOUT="${FULLSTACK_LAYOUT:-$(classify_fullstack_layout 2>/dev/null || echo none)}"
echo "Scaffold targets: layout=${FULLSTACK_LAYOUT} port=${PORT} (${PORT_SOURCE:-analyze}) health=${HEALTH_PATH} (${HEALTH_SOURCE:-analyze}) sm=${SECRETS_MANAGER_REQUIRED:-false} keys=${CONTAINER_SECRET_KEYS:-—}"

eval "$(bash .github/scripts/resolve-docker-build.sh --shell 2>/dev/null || true)"
DOCKERFILE_PATH="${DOCKERFILE_PATH:-Dockerfile}"
DOCKER_BUILD_CONTEXT="${DOCKER_BUILD_CONTEXT:-.}"
BACKEND_ROOT="${BACKEND_ROOT:-.}"
echo "Docker target: ${DOCKERFILE_PATH} (context: ${DOCKER_BUILD_CONTEXT}) backend_root=${BACKEND_ROOT}"

need_scaffold=false
MISSING=()

add_missing() {
  local path="$1"
  local note="${2:-}"
  if [ ! -e "${path}" ]; then
    MISSING+=("${path}|${note}")
    need_scaffold=true
  fi
}

add_scaffold_gap() {
  local path="$1"
  local note="${2:-}"
  MISSING+=("${path}|${note}")
  need_scaffold=true
}

_dockerfile_port_matches() {
  local df="$1"
  local expected_port="$2"
  local escaped_port
  [ -f "${df}" ] || return 1
  escaped_port="$(printf '%s' "$expected_port" | sed -e 's/[][\\/.*^$+?{}|()]/\\&/g')"
  grep -Eq "^[[:space:]]*EXPOSE[[:space:]]+\\\$\\{?PORT\\}?([[:space:]]|$)" "${df}" || \
    grep -Eq "^[[:space:]]*EXPOSE[[:space:]]+${escaped_port}([[:space:]#]|$)" "${df}"
}

_dockerfile_health_path_matches() {
  local df="$1"
  local expected_path="$2"
  local escaped_path
  [ -f "${df}" ] || return 1
  escaped_path="$(printf '%s' "$expected_path" | sed -e 's/[][\\/.*^$+?{}|()]/\\&/g')"
  grep -Eq "HEALTH_CHECK_PATH[[:space:]]*=[[:space:]]*\\\$\\{?HEALTH_CHECK_PATH\\}?" "${df}" || \
    grep -Eq "HEALTH_CHECK_PATH[[:space:]]*=[[:space:]]*[\"']?${escaped_path}[\"']?([[:space:]#]|$)" "${df}"
}

_dockerfile_pins_go() {
  local df="$1"
  [ -f "${df}" ] && grep -qE '^FROM[[:space:]]+golang:[0-9]' "${df}" 2>/dev/null
}
_dockerfile_pins_node() {
  local df="$1"
  [ -f "${df}" ] && grep -qE '^FROM[[:space:]]+node:[0-9]' "${df}" 2>/dev/null
}
_dockerfile_pins_python() {
  local df="$1"
  [ -f "${df}" ] && grep -qE '^FROM[[:space:]]+python:[0-9]' "${df}" 2>/dev/null
}
_dockerfile_pins_java() {
  local df="$1"
  [ -f "${df}" ] && grep -qE '^FROM[[:space:]]+(eclipse-temurin|openjdk|amazoncorretto):[0-9]' "${df}" 2>/dev/null
}

_dockerfile_runtime_scaffold_hint() {
  case "${PROJECT_TYPE}" in
    go-server-ecs|go-serverless)
      echo "FROM golang:alpine + ENV GOTOOLCHAIN=auto (version from go.mod); port ${PORT}, health ${HEALTH_PATH}"
      ;;
    node-server-ecs|react-bff-ecs|node-serverless)
      echo "FROM node (use .nvmrc or package.json engines.node — CI sets node:{major}-alpine); port ${PORT}, health ${HEALTH_PATH}"
      ;;
    python-server-ecs)
      echo "FROM python (use .python-version or pyproject.toml requires-python); port ${PORT}, health ${HEALTH_PATH}"
      ;;
    java-springboot)
      echo "FROM eclipse-temurin (version from pom.xml / Gradle); port ${PORT}, health ${HEALTH_PATH}"
      ;;
    *)
      echo "API image for ECS — port ${PORT}, health ${HEALTH_PATH}; runtime from repo manifests"
      ;;
  esac
}

_backend_layout_is_root() {
  [ "${BACKEND_ROOT}" = "." ] || { [ -f go.mod ] && [ ! -f backend/go.mod ]; }
}

_backend_layout_is_folder() {
  [ "${BACKEND_ROOT}" = "backend" ] || [ -f backend/go.mod ] || [ -f backend/package.json ]
}

_expected_dockerfile() {
  if _backend_layout_is_root; then
    echo "Dockerfile"
  elif _backend_layout_is_folder; then
    echo "backend/Dockerfile"
  else
    echo "${DOCKERFILE_PATH}"
  fi
}

_root_dockerfile_is_nginx_static() {
  [ -f Dockerfile ] && grep -qiE 'nginx|nginxinc/nginx' Dockerfile 2>/dev/null && \
    ! grep -qiE '^[[:space:]]*(CMD|ENTRYPOINT).*\bnode\b' Dockerfile 2>/dev/null
}

_is_static_html_frontend() {
  case "${FRONTEND_TYPE:-}" in
    static-html-s3|uploaded-html-site) return 0 ;;
  esac
  case "${PROJECT_TYPE}" in
    static-html-s3|uploaded-html-site) return 0 ;;
    *) return 1 ;;
  esac
}

_is_split_fullstack_layout() {
  [ "${FULLSTACK_LAYOUT}" = "split" ]
}

_is_root_backend_frontend_folder_layout() {
  [ "${FULLSTACK_LAYOUT}" = "root-backend-frontend-folder" ]
}

_is_fullstack_model_b() {
  [ "${REPO_SHAPE}" = "fullstack" ] && [ "${HAS_BE}" = "true" ]
}

_fullstack_bundle_build_context() {
  _is_fullstack_model_b || return 1
  fullstack_bundles_ui_in_ecs
}

_is_root_fullstack_layout() {
  _is_fullstack_model_b || return 1
  _is_split_fullstack_layout && return 1
  local fe="${FRONTEND_ROOT:-.}"
  local be="${BACKEND_ROOT:-.}"
  [ -z "${fe}" ] && fe="."
  [ -z "${be}" ] && be="."
  if [ "${fe}" = "." ] && [ "${be}" = "." ]; then
    return 0
  fi
  if [ "${DOCKERFILE_PATH:-Dockerfile}" = "Dockerfile" ] && [ "${DOCKER_BUILD_CONTEXT:-.}" = "." ]; then
    return 0
  fi
  return 1
}

_dockerfile_bundles_frontend_paths() {
  local df="$1"
  [ -f "${df}" ] || return 1
  grep -qE '^[[:space:]]*COPY[[:space:]]+frontend/' "${df}" 2>/dev/null || \
    grep -qE '^[[:space:]]*COPY[[:space:]]+.*/frontend/dist' "${df}" 2>/dev/null
}

_is_go_backend() {
  case "${PROJECT_TYPE}" in
    go-server-ecs|go-serverless) return 0 ;;
  esac
  return 1
}

_makefile_deploy_path() {
  local fe_root="${FRONTEND_ROOT:-.}"
  if [ -z "${fe_root}" ] || [ "${fe_root}" = "." ]; then
    echo "Makefile"
  else
    echo "${fe_root}/Makefile"
  fi
}

_makefile_deploy_works() {
  local mf="$(_makefile_deploy_path)"
  if [ ! -f "${mf}" ]; then
    return 1
  fi
  if [ "${mf}" = "Makefile" ]; then
    make -n deploy >/dev/null 2>&1
  else
    make -n -C "$(dirname "${mf}")" deploy >/dev/null 2>&1
  fi
}

_dockerfile_copy_hint() {
  local ctx="${1:-.}"
  local hints=()
  [ -f "${ctx}/go.mod" ] && hints+=("go.mod + Go sources")
  [ -f "${ctx}/package.json" ] && hints+=("package*.json")
  [ -f "${ctx}/requirements.txt" ] && hints+=("requirements.txt")
  [ -f "${ctx}/pom.xml" ] && hints+=("pom.xml + src/")
  [ -f "${ctx}/server.js" ] && hints+=("server.js")
  [ -f "${ctx}/index.html" ] && hints+=("index.html")
  [ -d "${ctx}/lib" ] && hints+=("lib/")
  [ -d "${ctx}/src" ] && hints+=("src/")
  [ -d "${ctx}/static" ] && hints+=("static/")
  if [ "${#hints[@]}" -eq 0 ]; then
    echo "existing runtime files under ${ctx}/ (read repo — do not create new entrypoints)"
  else
    printf '%s' "${hints[*]}"
  fi
}

_validate_dockerfile_gaps() {
  local df="$1"
  [ -f "${df}" ] || return 0
  if _is_static_html_frontend && _root_dockerfile_is_nginx_static && ! _is_fullstack_model_b; then
    add_scaffold_gap "${df}" "Remove nginx-only image — static HTML uses S3/CloudFront; API runtime Dockerfile only when backend/ exists"
    return 0
  fi
  if ! grep -Eq '^[[:space:]]*HEALTHCHECK([[:space:]]|$)' "${df}"; then
    add_scaffold_gap "${df}" "Add HEALTHCHECK for ${HEALTH_PATH} (e.g. wget/curl http://127.0.0.1:${PORT}${HEALTH_PATH})"
  elif ! grep -F "${HEALTH_PATH}" "${df}" >/dev/null 2>&1; then
    add_scaffold_gap "${df}" "HEALTHCHECK must probe ${HEALTH_PATH} on port ${PORT}"
  fi
  if ! _dockerfile_port_matches "${df}" "${PORT}"; then
    add_scaffold_gap "${df}" "Set ENV PORT=${PORT} and EXPOSE ${PORT} (detected from repo)"
  fi
  if _dockerfile_pins_go "${df}"; then
    add_scaffold_gap "${df}" "Use FROM golang:alpine + ENV GOTOOLCHAIN=auto (from go.mod); do not pin golang:1.x"
  fi
  if _dockerfile_pins_node "${df}"; then
    add_scaffold_gap "${df}" "Use node base without pinned major (CI sets tag from .nvmrc/engines.node)"
  fi
  if _dockerfile_pins_python "${df}"; then
    add_scaffold_gap "${df}" "Use python base without pinned tag (CI sets tag from pyproject/.python-version)"
  fi
  if _dockerfile_pins_java "${df}"; then
    add_scaffold_gap "${df}" "Use eclipse-temurin without pinned JDK tag (CI sets tag from pom.xml/Gradle)"
  fi
  if _fullstack_bundle_build_context && [ "${df}" = "backend/Dockerfile" ]; then
    if grep -qE '^[[:space:]]*COPY[[:space:]]+\.\./' "${df}" 2>/dev/null; then
      add_scaffold_gap "${df}" "Remove COPY ../… — build context must be repo root (\`.\`). Use \`COPY frontend ./frontend\` and backend paths under \`backend/\` (not \`COPY ../frontend/dist\`)"
    elif [ "${DOCKER_BUILD_CONTEXT}" = "backend" ]; then
      add_scaffold_gap "${df}" "Use repo-root build context: \`docker build -f backend/Dockerfile .\` — COPY \`backend/\` runtime files and \`frontend/\` (whole folder; CI runs \`npm run build\` in frontend/ first when applicable)"
    elif ! _dockerfile_bundles_frontend_paths "${df}"; then
      add_scaffold_gap "${df}" "Bundle UI: add \`COPY frontend ./frontend\` (paths relative to repo root). CI builds \`frontend/\` before \`docker build\`"
    elif ! grep -qE '^[[:space:]]*COPY[[:space:]]+backend/' "${df}" 2>/dev/null; then
      add_scaffold_gap "${df}" "Use \`COPY backend/package*.json\` and \`COPY backend/dist\` — paths are relative to repo-root context (\`.\`), not \`backend/\` context"
    fi
  elif _fullstack_bundle_build_context && [ "${df}" = "Dockerfile" ] && _is_root_backend_frontend_folder_layout; then
    _fe_copy="$(frontend_docker_copy_path)"
    if grep -qE '^[[:space:]]*COPY[[:space:]]+backend/' "${df}" 2>/dev/null; then
      add_scaffold_gap "${df}" "Backend is at repo root — use \`COPY go.mod\`, \`COPY cmd/\`, \`COPY internal/\` (no \`backend/\` prefix)"
    elif ! _dockerfile_bundles_frontend_paths "${df}" && \
         ! grep -qiE 'AS[[:space:]]+frontend|frontend-build|frontend_build' "${df}" 2>/dev/null; then
      add_scaffold_gap "${df}" "Bundle UI: multi-stage \`FROM node … AS frontend-build\` or \`COPY ${_fe_copy} ./${_fe_copy}\` — backend runtime lives at repo root (\`go.mod\`, \`cmd/\`, \`internal/\`)"
    fi
  elif [ "${df}" = "backend/Dockerfile" ] && [ "${DOCKER_BUILD_CONTEXT}" = "backend" ] && \
       grep -qE '^[[:space:]]*COPY[[:space:]]+backend/' "${df}" 2>/dev/null; then
    add_scaffold_gap "${df}" "COPY paths must be relative to build context (backend/) — use COPY src ./src not COPY backend/src"
  fi
}

_add_ecs_dockerfile_scaffold() {
  local df="${DOCKERFILE_PATH:-Dockerfile}"
  local ctx="${DOCKER_BUILD_CONTEXT:-.}"
  if [ -z "${df}" ] || [ "${df}" = "null" ]; then
    df="$(_expected_dockerfile)"
    ctx="${BACKEND_ROOT:-.}"
    if [ "${df}" = "backend/Dockerfile" ]; then
      if _fullstack_bundle_build_context; then
        ctx="."
      else
        ctx="backend"
      fi
    fi
  fi
  local copy_hint
  copy_hint="$(_dockerfile_copy_hint "${ctx}")"
  local runtime_hint
  runtime_hint="$(_dockerfile_runtime_scaffold_hint)"
  if [ ! -f "${df}" ]; then
    if _fullstack_bundle_build_context && [ "${df}" = "backend/Dockerfile" ]; then
      add_missing "${df}" "ECS image (build context \`.\`): ${runtime_hint}; WORKDIR /app; COPY backend runtime files (e.g. requirements.txt, app/); COPY frontend ./frontend; ENV PORT=${PORT}; EXPOSE ${PORT}; HEALTHCHECK ${HEALTH_PATH}; CMD from backend entrypoint — **do not** add application source"
    elif _fullstack_bundle_build_context && [ "${df}" = "Dockerfile" ] && _is_root_backend_frontend_folder_layout; then
      _fe_copy="$(frontend_docker_copy_path)"
      add_missing "${df}" "ECS image (build context \`.\`): ${runtime_hint}; multi-stage \`FROM node … AS frontend-build\` + root backend COPY (\`go.mod\`, \`cmd/\`, \`internal/\`); COPY ${_fe_copy} or \`COPY --from=frontend-build …/dist\`; ENV PORT=${PORT}; EXPOSE ${PORT}; HEALTHCHECK ${HEALTH_PATH}; **no** \`backend/\` prefix"
    else
      add_missing "${df}" "ECS image (build context \`${ctx}\`): ${runtime_hint}; ENV PORT=${PORT}; EXPOSE ${PORT}; HEALTHCHECK ${HEALTH_PATH}; COPY ${copy_hint}; use existing start command from repo — **do not** add application source"
    fi
  else
    _validate_dockerfile_gaps "${df}"
  fi
}

_needs_ecs_dockerfile() {
  [ "${HAS_BE}" = "true" ] && return 0
  case "${PROJECT_TYPE}" in
    *ecs*|go-server*|python-server*|java-springboot|react-bff-ecs|dotnet-api) return 0 ;;
  esac
  return 1
}

_needs_frontend_makefile() {
  _is_fullstack_model_b && return 1
  if _is_static_html_frontend && [ "${BACKEND_REQUIRED}" != "true" ] && [ "${HAS_BE}" != "true" ]; then
    return 0
  fi
  local fe_root="${FRONTEND_ROOT:-.}"
  if [ -n "${fe_root}" ] && [ "${fe_root}" != "." ] && [ -d "${fe_root}" ]; then
    if [ "${HAS_BE}" = "true" ] && [ "${BACKEND_ROOT:-.}" != "." ] && [ "${BACKEND_ROOT}" != "${fe_root}" ]; then
      return 0
    fi
    [ "${HAS_BE}" != "true" ] && return 0
  fi
  return 1
}

_check_makefile_scaffold() {
  local mf fe_hint
  mf="$(_makefile_deploy_path)"
  fe_hint="${FRONTEND_ROOT:-.}"
  if [ "${fe_hint}" = "." ] || [ -z "${fe_hint}" ]; then
    fe_hint="repo root static assets (e.g. index.html or built dist/)"
  else
    fe_hint="${fe_hint}/ (frontend shell — sync build output or static files only)"
  fi
  if [ ! -f "${mf}" ]; then
    add_missing "${mf}" "S3/CloudFront \`deploy\` target for ${fe_hint}; use \$(S3_BUCKET) and \$(CLOUDFRONT_DISTRIBUTION_ID) — no Docker/nginx for static frontend"
  elif ! _makefile_deploy_works; then
    add_scaffold_gap "${mf}" "Add \`deploy\` target: aws s3 sync/cp to s3://\$(S3_BUCKET)/ (CI sets S3_BUCKET and CLOUDFRONT_DISTRIBUTION_ID)"
  fi
}

if _needs_frontend_makefile; then
  _check_makefile_scaffold
fi

if _needs_ecs_dockerfile; then
  _add_ecs_dockerfile_scaffold
fi

if [ -n "${GITHUB_OUTPUT:-}" ]; then
  {
    echo "need_scaffold=${need_scaffold}"
    echo "missing_count=${#MISSING[@]}"
  } >> "${GITHUB_OUTPUT}"
fi

_append_static_html_scaffold() {
  if ! _is_static_html_frontend; then
    return 0
  fi
  if [ "${BACKEND_REQUIRED}" != "true" ] && [ "${HAS_BE}" != "true" ]; then
    {
      echo ""
      echo "## Static HTML site (S3/CloudFront — no Docker/nginx)"
      echo ""
      echo "Project type **${PROJECT_TYPE}** — deploy static files to S3/CloudFront. **Do not** add \`Dockerfile\`, \`nginx.conf\`, or container images for the HTML frontend."
      echo ""
      echo "1. Ensure **\`index.html\`** exists at the repo root (S3/CloudFront default document)."
      if [ "${PROJECT_TYPE}" = "uploaded-html-site" ] || [ "${FRONTEND_TYPE}" = "uploaded-html-site" ]; then
        echo "2. Rename the primary uploaded \`.html\` file at the repo root to **\`index.html\`** if it is not already named that."
        echo "3. Add or update **\`Makefile\`** with a **\`deploy\`** target: \`aws s3 sync\` or \`aws s3 cp\` to \`s3://\$(S3_BUCKET)/\` (CI sets \`S3_BUCKET\` and \`CLOUDFRONT_DISTRIBUTION_ID\`)."
        echo ""
        echo "The workflow will also run an automated normalization commit on the Claude commit if rename was missed."
      else
        echo "2. Add or update **\`Makefile\`** with a **\`deploy\`** target: \`aws s3 sync\` or \`aws s3 cp\` to \`s3://\$(S3_BUCKET)/\` (CI sets \`S3_BUCKET\` and \`CLOUDFRONT_DISTRIBUTION_ID\`)."
      fi
    }
  elif _is_fullstack_model_b; then
    {
      echo ""
      echo "## Fullstack (UI served by backend container — Option B)"
      echo ""
      echo "Detected **${FRONTEND_TYPE:-frontend}** at \`${FRONTEND_ROOT:-frontend}\` + **${PROJECT_TYPE}** backend — deploy **one ECS service** only."
      if _is_root_backend_frontend_folder_layout; then
        echo "COPY repo-root backend files (\`go.mod\`, \`cmd/\`, \`internal/\`) and \`$(frontend_docker_copy_path)/\` (multi-stage node build or whole folder)."
      elif _is_root_fullstack_layout; then
        echo "COPY existing static assets and server files from repo root into the image; serve UI from the API on the same origin."
      else
        echo "Bundle built SPA assets in the backend image; serve UI from the API on the same origin."
      fi
      echo "**Do not** add S3 \`Makefile deploy\`, CloudFront-only hosting, nginx-only \`Dockerfile\`, or \`COPY ../frontend/dist\`."
      if _is_go_backend && _backend_layout_is_root; then
        echo "Add **root \`Dockerfile\` only** (backend root is \`.\` — do **not** add \`backend/Dockerfile\`). Port **${PORT}**, health **${HEALTH_PATH}**."
      elif _is_split_fullstack_layout; then
        echo "Add **\`backend/Dockerfile\`** with build context **repo root (\`.\`)** — not \`backend/\`."
        echo ""
        echo "\`\`\`bash"
        echo "cd frontend && npm ci && npm run build"
        echo "cd backend && npm ci && npm run build"
        echo "docker build -f backend/Dockerfile -t app ."
        echo "\`\`\`"
        echo ""
        echo "Example \`backend/Dockerfile\` (Node — adjust for Go/Python if needed):"
        echo ""
        echo "\`\`\`dockerfile"
        echo "FROM node:alpine"
        echo "WORKDIR /app"
        echo "COPY backend/package*.json ./"
        echo "RUN npm ci --omit=dev"
        echo "COPY backend/dist ./dist"
        echo "COPY frontend ./frontend"
        echo "ENV PORT=${PORT}"
        echo "EXPOSE ${PORT}"
        echo "HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \\"
        echo "  CMD wget -q --spider http://127.0.0.1:${PORT}${HEALTH_PATH} || exit 1"
        echo "CMD [\"npm\", \"run\", \"start\"]"
        echo "\`\`\`"
      elif _is_root_fullstack_layout; then
        echo "Add **root \`${DOCKERFILE_PATH}\`** (context \`${DOCKER_BUILD_CONTEXT}\`) — port **${PORT}**, health **${HEALTH_PATH}**."
        echo "COPY existing files from repo root (e.g. \`server.js\`, \`index.html\`, \`lib/\`, \`package.json\`) — **not** \`frontend/dist\`."
        echo "Use existing static middleware in the server entrypoint — **do not** assume \`./dist/public\` unless the repo already serves from there."
      else
        echo "Add \`${DOCKERFILE_PATH}\` (context \`${DOCKER_BUILD_CONTEXT}\`) with port **${PORT}** and health **${HEALTH_PATH}**."
      fi
    }
  else
    {
      echo ""
      echo "## Static HTML + backend (split deploy)"
      echo ""
      echo "HTML frontend: **S3/CloudFront** via \`$(_makefile_deploy_path)\` \`deploy\` target only."
      echo "Backend/API: **\`${DOCKERFILE_PATH}\`** (context \`${DOCKER_BUILD_CONTEXT}\`) for ECS — port **${PORT}**, health **${HEALTH_PATH}**."
      echo "**Do not** add nginx \`Dockerfile\` for static hosting or modify application source under \`frontend/\` / \`backend/\`."
    }
  fi
}

if [ "${need_scaffold}" != "true" ]; then
  echo "No missing deployment files." > deploy-scaffold.md
  _append_static_html_scaffold >> deploy-scaffold.md
  exit 0
fi

{
  echo "## Required: deployment files only (Dockerfile / Makefile)"
  echo ""
  echo "Analysis: **backend_required=${BACKEND_REQUIRED}**, **has_backend=${HAS_BE}** (reason: \`${BACKEND_REASON}\`, mode: \`${DEPLOYMENT_MODE}\`)."
  echo ""
  if [ "${SECRETS_MANAGER_REQUIRED}" = "true" ]; then
    echo "**Add only the paths below.** COPY existing application files — **do not** modify application source, \`server/\`, or \`backend/src\`. Keep existing \`.env.example\` (placeholders only)."
  else
    echo "**Add only the paths below.** COPY existing application files — **do not** create or modify application source, \`.env.example\`, \`server/\`, or \`backend/src\`."
  fi
  echo ""
  echo "| Path | What to add |"
  echo "|------|-------------|"
} > /tmp/scaffold-section.md

for row in "${MISSING[@]}"; do
  path="${row%%|*}"
  note="${row#*|}"
  printf '| `%s` | %s |\n' "${path}" "${note}" >> /tmp/scaffold-section.md
done

{
  echo ""
  echo "### Implementation rules"
  echo ""
  if [ "${SECRETS_MANAGER_REQUIRED}" = "true" ]; then
    echo "- **Deploy artifacts only**: \`Dockerfile\` (ECS) and/or \`Makefile\` (S3). Do not change app source, \`server/\`, or \`backend/src\`. Keep existing \`.env.example\` (placeholders)."
    echo "- **Secrets Manager**: required — keys from repo: \`${CONTAINER_SECRET_KEYS:-—}\` (infra seeds SM; do not commit real values)."
  else
    echo "- **Deploy artifacts only**: \`Dockerfile\` (ECS) and/or \`Makefile\` (S3 static frontend). **Never** add \`.env.example\`, \`server/\`, \`backend/src\`, or change existing app code."
  fi
  echo "- **Port**: Set \`ENV PORT=${PORT}\` and \`EXPOSE ${PORT}\` in Dockerfile (detected: ${PORT_SOURCE:-analyze})."
  echo "- **Health**: \`HEALTHCHECK\` must probe \`${HEALTH_PATH}\` on port ${PORT} (detected: ${HEALTH_SOURCE:-analyze})."
  if _fullstack_bundle_build_context && [ "${DOCKERFILE_PATH}" = "backend/Dockerfile" ]; then
    echo "- **Dockerfile (split layout: frontend/ + backend/)**: \`${DOCKERFILE_PATH}\` with build context **\`.\`** (repo root). COPY \`backend/\` runtime files and \`frontend/\` (whole folder) — **never** \`COPY ../frontend/dist\`. CI builds \`frontend/\` before \`docker build -f backend/Dockerfile .\`."
  elif _fullstack_bundle_build_context && _is_root_backend_frontend_folder_layout; then
    echo "- **Dockerfile (root backend + $(frontend_docker_copy_path)/)**: root \`${DOCKERFILE_PATH}\` (context \`${DOCKER_BUILD_CONTEXT}\`). COPY repo-root backend (\`go.mod\`, \`cmd/\`, \`internal/\`) **and** \`$(frontend_docker_copy_path)/\` (multi-stage \`FROM node … AS frontend-build\` or \`COPY $(frontend_docker_copy_path) ./$(frontend_docker_copy_path)\`) — **never** \`backend/\` prefix."
  elif _is_root_fullstack_layout; then
    echo "- **Dockerfile (root colocated UI)**: \`${DOCKERFILE_PATH}\` (build context \`${DOCKER_BUILD_CONTEXT}\`). COPY existing repo-root files (e.g. \`server.js\`, \`index.html\`, \`lib/\`, \`package.json\`) — **not** \`frontend/dist\`. Use existing static middleware; do not assume \`./dist/public\` unless the repo already serves from there."
  else
    echo "- **Dockerfile**: \`${DOCKERFILE_PATH}\` (build context \`${DOCKER_BUILD_CONTEXT}\`, backend root \`${BACKEND_ROOT:-.}\`). COPY paths relative to build context — read existing \`package.json\` / \`go.mod\` / sources; use existing start command."
  fi
  echo "- **Makefile**: when listed, \`deploy\` syncs \`${FRONTEND_ROOT:-.}\` static assets to \`s3://\$(S3_BUCKET)/\` (CI sets \`S3_BUCKET\`, \`CLOUDFRONT_DISTRIBUTION_ID\`)."
  if [ "${SECRETS_MANAGER_REQUIRED}" = "true" ]; then
    echo "- **Secrets**: use Secrets Manager at deploy; \`.env.example\` is a template only."
  else
    echo "- **Secrets**: configure via ECS/Secrets Manager at deploy — do not commit credentials in \`.env.example\`."
  fi
  echo ""
  echo "### Verify locally"
  echo ""
  echo "\`\`\`bash"
  echo "# After adding Dockerfile:"
  if _fullstack_bundle_build_context && [ "${DOCKERFILE_PATH}" = "backend/Dockerfile" ]; then
    echo "cd frontend && npm ci && npm run build"
    echo "cd backend && npm ci && npm run build"
    echo "docker build -f backend/Dockerfile -t app ."
  elif _fullstack_bundle_build_context && _is_root_backend_frontend_folder_layout; then
    echo "docker build -f ${DOCKERFILE_PATH} -t app ${DOCKER_BUILD_CONTEXT}"
  else
    echo "docker build -f ${DOCKERFILE_PATH} -t app ${DOCKER_BUILD_CONTEXT}"
  fi
  echo "docker run --rm -p ${PORT}:${PORT} app"
  echo "curl -sf http://localhost:${PORT}${HEALTH_PATH}"
  echo "\`\`\`"
} >> /tmp/scaffold-section.md

cp /tmp/scaffold-section.md deploy-scaffold.md
_append_static_html_scaffold >> deploy-scaffold.md
