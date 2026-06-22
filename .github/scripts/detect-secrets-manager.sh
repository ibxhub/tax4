#!/usr/bin/env bash
# detect-secrets-manager.sh — infer whether ECS backend infra should provision Secrets Manager
# and which JSON keys the ECS task should inject (from env / secrets templates — not OpenAI defaults).
#
# Recognizes common template names, including:
#   .env, .env.example, .env-example, .env.sample, .env.template, env.example, app.env.example, …
#   secrets.json, secrets.json.example, secrets.example.json, secrets-json-example, …
#
# Source from detect-stack.sh:
#   source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/detect-secrets-manager.sh"
#   detect_secrets_manager_signals
# Sets SECRETS_MANAGER_REQUIRED, SECRETS_MANAGER_SOURCE, SECRETS_MANAGER_REASON, CONTAINER_SECRET_KEYS.
set -euo pipefail

detect_secrets_manager_signals() {
  SECRETS_MANAGER_REQUIRED=false
  SECRETS_MANAGER_SOURCE="none"
  SECRETS_MANAGER_REASON="none"
  CONTAINER_SECRET_KEYS=""

  _sm_set() {
    SECRETS_MANAGER_REQUIRED=true
    if [ "${SECRETS_MANAGER_SOURCE}" = "none" ]; then
      SECRETS_MANAGER_SOURCE="$1"
      SECRETS_MANAGER_REASON="$2"
    fi
  }

  # PORT / NODE_ENV are set on the ECS task by Terraform — do not pull from Secrets Manager.
  _SM_SECRET_KEY_NAME_RE='(api[_-]?key|secret|token|password|private|client[_-]?secret|openai|database|connection|jwt)'
  _SM_JSON_SECRET_KEY_RE="${_SM_SECRET_KEY_NAME_RE}"

  _env_line_is_skipped() {
    local key_lc
    key_lc="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
    case "${key_lc}" in
      port | node_env | host | log_level | debug | app_env | environment | tz) return 0 ;;
    esac
    return 1
  }

  _env_key_looks_secret() {
    printf '%s' "$1" | grep -Eiq "${_SM_SECRET_KEY_NAME_RE}"
  }

  _append_unique_key() {
    local key="$1"
    local existing=",${CONTAINER_SECRET_KEYS},"
    [[ "${existing}" == *",${key},"* ]] && return 0
    if [ -z "${CONTAINER_SECRET_KEYS}" ]; then
      CONTAINER_SECRET_KEYS="${key}"
    else
      CONTAINER_SECRET_KEYS="${CONTAINER_SECRET_KEYS},${key}"
    fi
  }

  _collect_keys_from_env_file() {
    local f="$1"
    [ -f "${f}" ] || return 0
    local line key
    while IFS= read -r line || [ -n "${line}" ]; do
      line="${line%%#*}"
      line="$(printf '%s' "${line}" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
      [[ -z "${line}" || "${line}" != *=* ]] && continue
      key="${line%%=*}"
      key="$(printf '%s' "${key}" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
      [[ -z "${key}" ]] && continue
      _env_line_is_skipped "${key}" && continue
      _append_unique_key "${key}"
    done < "${f}"
  }

  _collect_keys_from_secrets_json() {
    local f="$1"
    [ -f "${f}" ] || return 0
    command -v jq >/dev/null 2>&1 || return 0
    local key
    while IFS= read -r key; do
      [ -n "${key}" ] && _append_unique_key "${key}"
    done < <(jq -r 'keys[]? // empty' "${f}" 2>/dev/null || true)
  }

  _collect_keys_from_manifest() {
    local f="$1"
    [ -f "${f}" ] || return 0
    command -v jq >/dev/null 2>&1 || return 0
    local key
    while IFS= read -r key; do
      [ -n "${key}" ] && _append_unique_key "${key}"
    done < <(jq -r '.keys[]? // .container_secret_keys[]? // empty' "${f}" 2>/dev/null || true)
  }

  _finalize_container_secret_keys() {
    if [ "${SECRETS_MANAGER_REQUIRED}" != "true" ]; then
      CONTAINER_SECRET_KEYS=""
      return 0
    fi
    if [ -n "${CONTAINER_SECRET_KEYS}" ]; then
      return 0
    fi
    # SM required but no template keys — do not fall back to Terraform OpenAI defaults.
    CONTAINER_SECRET_KEYS=""
  }

  # True when basename looks like an env template (not only .env.example).
  _sm_basename_is_env_candidate() {
    local base="$1"
    case "${base}" in
      .env | .env.* | .env-* | env | env.* | env-*)
        return 0
        ;;
    esac
    case "${base}" in
      *.env | *.env.* | *.env-*)
        return 0
        ;;
    esac
    return 1
  }

  # Explicit templates (example/sample/template/dist) always signal SM when present.
  _sm_basename_is_env_template() {
    local base="$1"
    _sm_basename_is_env_candidate "${base}" || return 1
    case "${base}" in
      .env.example | .env-example | .env.sample | .env.template | .env.dist | .env.local.example)
        return 0
        ;;
    esac
    case "${base}" in
      env.example | env-example | env.sample | env.template | env.dist)
        return 0
        ;;
    esac
    [[ "${base}" == *example* || "${base}" == *sample* || "${base}" == *template* || "${base}" == *dist* ]] && return 0
    return 1
  }

  _env_file_has_secret_keys() {
    local f="$1" line key
    [ -f "${f}" ] || return 1
    while IFS= read -r line || [ -n "${line}" ]; do
      line="${line%%#*}"
      line="$(printf '%s' "${line}" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
      [[ -z "${line}" || "${line}" != *=* ]] && continue
      key="${line%%=*}"
      key="$(printf '%s' "${key}" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
      [[ -z "${key}" ]] && continue
      _env_line_is_skipped "${key}" && continue
      _env_key_looks_secret "${key}" && return 0
    done < "${f}"
    return 1
  }

  _env_first_secret_key() {
    local f="$1" line key
    [ -f "${f}" ] || return 0
    while IFS= read -r line || [ -n "${line}" ]; do
      line="${line%%#*}"
      line="$(printf '%s' "${line}" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
      [[ -z "${line}" || "${line}" != *=* ]] && continue
      key="${line%%=*}"
      key="$(printf '%s' "${key}" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
      [[ -z "${key}" ]] && continue
      _env_line_is_skipped "${key}" && continue
      if _env_key_looks_secret "${key}"; then
        printf '%s' "${key}"
        return 0
      fi
    done < "${f}"
  }

  # secrets.json, secrets-json-example, secrets.json.example, secrets.example.json, …
  _sm_basename_is_secrets_json_candidate() {
    local base="$1"
    case "${base}" in
      secrets.json | secrets.json.* | secrets.*.json | secrets-*.json | secrets_*.json | secrets-json*)
        return 0
        ;;
    esac
    [[ "${base}" == secrets* ]] && [[ "${base}" == *json* ]] && return 0
    return 1
  }

  _sm_basename_is_secrets_json_template() {
    local base="$1"
    _sm_basename_is_secrets_json_candidate "${base}" || return 1
    case "${base}" in
      secrets.json.example | secrets.example.json | secrets-json-example | secrets-json.example | secrets.template.json | secrets.sample.json)
        return 0
        ;;
    esac
    [[ "${base}" == *example* || "${base}" == *sample* || "${base}" == *template* || "${base}" == *dist* ]] && return 0
    [[ "${base}" == secrets-json* ]] && return 0
    return 1
  }

  _secrets_json_has_secret_keys() {
    local f="$1"
    [ -f "${f}" ] || return 1
    command -v jq >/dev/null 2>&1 || return 1
    jq -r 'keys[]? // empty' "${f}" 2>/dev/null | grep -Ei "${_SM_JSON_SECRET_KEY_RE}" >/dev/null 2>&1
  }

  _secrets_json_first_secret_key() {
    local f="$1"
    command -v jq >/dev/null 2>&1 || return 0
    jq -r 'keys[]? // empty' "${f}" 2>/dev/null | grep -Ei "${_SM_JSON_SECRET_KEY_RE}" | head -1 || true
  }

  # Discover template files under repo root and common app dirs (deduped, stable order).
  _sm_discover_files() {
    local kind="$1"
    local -a roots=(. backend server api)
    local root base f
    local -a found=()

    for root in "${roots[@]}"; do
      [ -d "${root}" ] || continue
      while IFS= read -r f; do
        [ -n "${f}" ] || continue
        base="$(basename "${f}")"
        case "${kind}" in
          env)
            _sm_basename_is_env_candidate "${base}" || continue
            ;;
          secrets-json)
            _sm_basename_is_secrets_json_candidate "${base}" || continue
            ;;
          *)
            continue
            ;;
        esac
        found+=("${f}")
      done < <(find "${root}" -maxdepth 2 -type f ! -path '*/.git/*' ! -path '*/node_modules/*' ! -path '*/vendor/*' 2>/dev/null || true)
    done

    if [ "${#found[@]}" -eq 0 ]; then
      return 0
    fi
    printf '%s\n' "${found[@]}" | LC_ALL=C sort -u
  }

  if [ -f .abcd-no-secrets-manager ]; then
    SECRETS_MANAGER_REQUIRED=false
    SECRETS_MANAGER_SOURCE="opt-out"
    SECRETS_MANAGER_REASON="repo-file-.abcd-no-secrets-manager"
    CONTAINER_SECRET_KEYS=""
    return 0
  fi

  if [ -f go.mod ] && grep -q 'service/secretsmanager' go.mod 2>/dev/null; then
    _sm_set "go-mod" "secretsmanager"
  fi

  for _manifest in secrets.manifest.json .abcd/secrets-manager.json; do
    if [ -f "${_manifest}" ]; then
      _sm_set "manifest" "${_manifest}"
      _collect_keys_from_manifest "${_manifest}"
    fi
  done

  while IFS= read -r _env_f; do
    [ -n "${_env_f}" ] || continue
    _base="$(basename "${_env_f}")"
    if _sm_basename_is_env_template "${_base}"; then
      _sm_set "repo-env-template" "${_env_f}"
    elif _env_file_has_secret_keys "${_env_f}"; then
      _key="$(_env_first_secret_key "${_env_f}")"
      _sm_set "repo-env-file" "${_env_f}:${_key:-secret-key}"
    fi
    _collect_keys_from_env_file "${_env_f}"
  done < <(_sm_discover_files env || true)

  while IFS= read -r _secrets_f; do
    [ -n "${_secrets_f}" ] || continue
    _base="$(basename "${_secrets_f}")"
    if _sm_basename_is_secrets_json_template "${_base}"; then
      _sm_set "secrets-json-template" "${_secrets_f}"
    elif _secrets_json_has_secret_keys "${_secrets_f}"; then
      _key="$(_secrets_json_first_secret_key "${_secrets_f}")"
      _sm_set "secrets-json-file" "${_secrets_f}:${_key:-secret-key}"
    elif [ "${_base}" = "secrets.json" ]; then
      _sm_set "secrets-json-file" "${_secrets_f}"
    fi
    _collect_keys_from_secrets_json "${_secrets_f}"
  done < <(_sm_discover_files secrets-json || true)

  _code_scan_dirs=(backend/src backend server/src server api/src src internal cmd)
  _code_pat='process\.env\.(AZURE_|AWS_|OPENAI|API_KEY|SECRET|TOKEN|PASSWORD|PRIVATE|JWT|DATABASE|CONNECTION|CLIENT_SECRET)|required\(['\''"][A-Z0-9_]*(API_KEY|SECRET|TOKEN|PASSWORD|PRIVATE|JWT)|os\.Getenv\("(AZURE_|AWS_|APP_SECRET|OPENAI|.*SECRET|.*TOKEN|.*PASSWORD|.*PRIVATE|JWT|DATABASE|CONNECTION)|secrets\.LoadInto|GetSecretValue|service/secretsmanager'

  for _dir in "${_code_scan_dirs[@]}"; do
    [ -d "${_dir}" ] || continue
    if grep -RE "${_code_pat}" "${_dir}" \
      --include='*.js' --include='*.jsx' --include='*.ts' --include='*.tsx' \
      --include='*.py' --include='*.go' \
      --exclude-dir=node_modules --exclude-dir=.git \
      >/dev/null 2>&1; then
      _sm_set "code-scan" "${_dir}"
      break
    fi
  done

  _finalize_container_secret_keys
}
