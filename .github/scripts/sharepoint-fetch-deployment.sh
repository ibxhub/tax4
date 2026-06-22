#!/usr/bin/env bash
# sharepoint-fetch-deployment.sh — Read Deployments list item fields via Microsoft Graph.
#
# Required env:
#   AZURE_TENANT_ID, AZURE_CLIENT_ID, AZURE_CLIENT_SECRET
#   SHAREPOINT_SITE_ID, SHAREPOINT_DEPLOYMENTS_LIST_ID
#   SP_DEPLOYMENT_ITEM_ID
#
# Optional env (internal column names — set repo/org vars if different):
#   SP_DEPLOYMENT_ENVIRONMENT  dev | staging | prod — picks UpstreamUrlDev vs UpstreamUrlProd
#   SP_FIELD_APP_NAME          default: Title
#   SP_FIELD_OKTA_USERS        default: OktaAccessUserList (auto-fallback: first user column with data)
#   SP_FIELD_DOMAIN            default: Domain (fallback if no upstream/live URL column)
#   SP_FIELD_DEV_UPSTREAM_URL  default: UpstreamUrlDev (auto-detect if empty)
#   SP_FIELD_PROD_UPSTREAM_URL default: UpstreamUrlProd (auto-detect if empty)
#   SP_FIELD_DEV_LIVE_URL      optional fallback DevLiveURL (auto-detect if empty)
#   SP_FIELD_PROD_LIVE_URL     optional fallback ProdLiveURL (auto-detect if empty)
#   SP_FIELD_INFRA_SUCCESS_DEV / _PROD   default: InfraSuccessDev / InfraSuccessProd
#   SP_FIELD_OKTA_SUCCESS_DEV / _PROD    default: OktaSuccessDev / OktaSuccessProd
#   SP_FIELD_INFRA_RUN_ID_DEV / _PROD      default: InfraRunIdDev / InfraRunIdProd
#   SP_FIELD_INFRA_SUCCESS / OKTA_SUCCESS / INFRA_RUN_ID — legacy (applies to both envs when per-env empty)
#   SP_FIELD_APP_LOOKUP        default: AppIdLookupId
#   SP_APPS_LIST_ID            optional — list ID for AppId lookup target
#   SP_FIELD_LOOKUP_APP_NAME   default: Title (on linked app row)
#   SP_FIELD_DEPLOYMENT_TYPE   default: Deployment_Type (auto-detect Deployment Type column)
#   SP_FIELD_USER_PROFILE_TYPE default: UserProfileType (Vibe Coder | Specialist | Expert)
#
# Writes to GITHUB_OUTPUT when set:
#   app_name, okta_users_json, domain, deployment_type (okta | html)
#   user_profile_type (vibe | specialist | expert | empty)
#   skip_infra_dev, skip_infra_prod, skip_okta_dev, skip_okta_prod
#   skip_infra, skip_okta (true when both envs skip — backward compatible)
#   infra_run_id_dev, infra_run_id_prod, infra_run_id (dev run id, else prod, else legacy)
#   dev_live_url, prod_live_url, dev_upstream_url, prod_upstream_url

set -euo pipefail

_out() {
  local k="$1" v="$2"
  if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
    echo "${k}=${v}" >> "${GITHUB_OUTPUT}"
  fi
  echo "  [output] ${k}=${v}"
}

_emit_provision_gate_defaults() {
  _out "skip_infra_dev" "false"
  _out "skip_infra_prod" "false"
  _out "skip_okta_dev" "false"
  _out "skip_okta_prod" "false"
  _out "skip_infra" "false"
  _out "skip_okta" "false"
  _out "infra_run_id_dev" ""
  _out "infra_run_id_prod" ""
  _out "infra_run_id" ""
  _out "dev_live_url" ""
  _out "prod_live_url" ""
  _out "dev_upstream_url" ""
  _out "prod_upstream_url" ""
  _out "deployment_type" "okta"
  _out "user_profile_type" ""
}

# Map SharePoint Deployment_Type choice to okta | html (default okta).
normalize_deployment_type() {
  local raw="${1:-}"
  local norm
  norm="$(printf '%s' "${raw}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]_-')"
  case "${norm}" in
    html*) printf 'html' ;;
    *) printf 'okta' ;;
  esac
}

# Map SharePoint UserProfileType choice to vibe | specialist | expert.
normalize_user_profile_type() {
  local raw="${1:-}"
  local norm
  norm="$(printf '%s' "${raw}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]_-')"
  case "${norm}" in
    vibe*)       printf 'vibe' ;;
    specialist*) printf 'specialist' ;;
    expert*)     printf 'expert' ;;
    *)           printf '' ;;
  esac
}

# Per-env infra skip: InfraSuccess{Dev|Prod}=yes + matching InfraRunId; legacy InfraSuccess+InfraRunId applies to both.
compute_skip_infra_env() {
  local env_success_raw="$1"
  local env_run_id_raw="$2"
  local legacy_success_raw="$3"
  local legacy_run_id_raw="$4"
  if field_is_yes "${env_success_raw}"; then
    if [[ -n "${env_run_id_raw}" && "${env_run_id_raw}" != "null" ]]; then
      return 0
    fi
    echo "::warning::InfraSuccess for env is yes but InfraRunId is empty — not skipping Terraform for that env." >&2
    return 1
  fi
  if field_is_yes "${legacy_success_raw}"; then
    if [[ -n "${legacy_run_id_raw}" && "${legacy_run_id_raw}" != "null" ]]; then
      return 0
    fi
  fi
  return 1
}

compute_skip_okta_env() {
  local env_success_raw="$1"
  local legacy_success_raw="$2"
  if field_is_yes "${env_success_raw}" || field_is_yes "${legacy_success_raw}"; then
    return 0
  fi
  return 1
}

# SharePoint yes/no columns: only "yes" (any case) counts as success/skip gate.
field_is_yes() {
  local raw="${1:-}"
  local norm
  norm="$(printf '%s' "${raw}" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]')"
  [[ "${norm}" == "yes" ]]
}

# Strip http(s):// and path — Okta custom domain is hostname only.
strip_url_to_host() {
  local u="${1:-}"
  u="${u#https://}"
  u="${u#http://}"
  u="${u%%/*}"
  u="${u%%/*}"
  u="${u%/}"
  printf '%s' "${u}"
}

if [[ -z "${AZURE_TENANT_ID:-}" ]] || [[ -z "${AZURE_CLIENT_ID:-}" ]] || [[ -z "${AZURE_CLIENT_SECRET:-}" ]]; then
  echo "::warning::sharepoint-fetch-deployment: Azure credentials not set — skipping."
  _out "app_name" ""
  _out "domain" ""
  _out "okta_users_json" "[]"
  _emit_provision_gate_defaults
  exit 0
fi

if [[ -z "${SHAREPOINT_SITE_ID:-}" ]] || [[ -z "${SHAREPOINT_DEPLOYMENTS_LIST_ID:-}" ]]; then
  echo "::warning::sharepoint-fetch-deployment: SharePoint site/list not set — skipping."
  _out "app_name" ""
  _out "domain" ""
  _out "okta_users_json" "[]"
  _emit_provision_gate_defaults
  exit 0
fi

if [[ -z "${SP_DEPLOYMENT_ITEM_ID:-}" ]]; then
  echo "::warning::sharepoint-fetch-deployment: SP_DEPLOYMENT_ITEM_ID not set — no SharePoint row to read."
  _out "app_name" ""
  _out "domain" ""
  _out "okta_users_json" "[]"
  _emit_provision_gate_defaults
  exit 0
fi

FIELD_APP_NAME="${SP_FIELD_APP_NAME:-Title}"
FIELD_OKTA_USERS="${SP_FIELD_OKTA_USERS:-OktaAccessUserList}"
FIELD_DOMAIN="${SP_FIELD_DOMAIN:-Domain}"
FIELD_DEV_UPSTREAM="${SP_FIELD_DEV_UPSTREAM_URL:-}"
FIELD_PROD_UPSTREAM="${SP_FIELD_PROD_UPSTREAM_URL:-}"
[[ -z "${FIELD_DEV_UPSTREAM}" ]]  && FIELD_DEV_UPSTREAM="UpstreamUrlDev"
[[ -z "${FIELD_PROD_UPSTREAM}" ]] && FIELD_PROD_UPSTREAM="UpstreamUrlProd"
FIELD_DEV_LIVE="${SP_FIELD_DEV_LIVE_URL:-}"
FIELD_PROD_LIVE="${SP_FIELD_PROD_LIVE_URL:-}"
FIELD_INFRA_SUCCESS_DEV="${SP_FIELD_INFRA_SUCCESS_DEV:-InfraSuccessDev}"
FIELD_INFRA_SUCCESS_PROD="${SP_FIELD_INFRA_SUCCESS_PROD:-InfraSuccessProd}"
FIELD_OKTA_SUCCESS_DEV="${SP_FIELD_OKTA_SUCCESS_DEV:-OktaSuccessDev}"
FIELD_OKTA_SUCCESS_PROD="${SP_FIELD_OKTA_SUCCESS_PROD:-OktaSuccessProd}"
FIELD_INFRA_RUN_ID_DEV="${SP_FIELD_INFRA_RUN_ID_DEV:-InfraRunIdDev}"
FIELD_INFRA_RUN_ID_PROD="${SP_FIELD_INFRA_RUN_ID_PROD:-InfraRunIdProd}"
FIELD_INFRA_SUCCESS="${SP_FIELD_INFRA_SUCCESS:-InfraSuccess}"
FIELD_OKTA_SUCCESS="${SP_FIELD_OKTA_SUCCESS:-OktaSuccess}"
FIELD_INFRA_RUN_ID="${SP_FIELD_INFRA_RUN_ID:-InfraRunId}"
FIELD_APP_LOOKUP="${SP_FIELD_APP_LOOKUP:-AppIdLookupId}"
FIELD_LOOKUP_APP_NAME="${SP_FIELD_LOOKUP_APP_NAME:-Title}"
FIELD_DEPLOYMENT_TYPE="${SP_FIELD_DEPLOYMENT_TYPE:-Deployment_Type}"
FIELD_USER_PROFILE_TYPE="${SP_FIELD_USER_PROFILE_TYPE:-UserProfileType}"
DEPLOY_ENV="${SP_DEPLOYMENT_ENVIRONMENT:-dev}"
[[ -z "${FIELD_APP_NAME}" ]]        && FIELD_APP_NAME="Title"
[[ -z "${FIELD_OKTA_USERS}" ]]      && FIELD_OKTA_USERS="OktaAccessUserList"
[[ -z "${FIELD_DOMAIN}" ]]          && FIELD_DOMAIN="Domain"
[[ -z "${FIELD_APP_LOOKUP}" ]]      && FIELD_APP_LOOKUP="AppIdLookupId"
[[ -z "${FIELD_LOOKUP_APP_NAME}" ]] && FIELD_LOOKUP_APP_NAME="Title"

echo "sharepoint-fetch-deployment: fetching token..."
TOKEN=$(curl -s -X POST \
  "https://login.microsoftonline.com/${AZURE_TENANT_ID}/oauth2/v2.0/token" \
  -d "grant_type=client_credentials" \
  -d "client_id=${AZURE_CLIENT_ID}" \
  -d "client_secret=${AZURE_CLIENT_SECRET}" \
  -d "scope=https%3A%2F%2Fgraph.microsoft.com%2F.default" \
  | jq -r '.access_token // empty')

if [[ -z "${TOKEN}" ]]; then
  echo "::error::sharepoint-fetch-deployment: failed to obtain access token." >&2
  exit 1
fi

ITEM_URL="https://graph.microsoft.com/v1.0/sites/${SHAREPOINT_SITE_ID}/lists/${SHAREPOINT_DEPLOYMENTS_LIST_ID}/items/${SP_DEPLOYMENT_ITEM_ID}?expand=fields"
HTTP=$(curl -s -o /tmp/sp_fetch.json -w "%{http_code}" \
  -H "Authorization: Bearer ${TOKEN}" \
  "${ITEM_URL}")

if ! [[ "${HTTP}" =~ ^2 ]]; then
  echo "::error::sharepoint-fetch-deployment: GET item failed (HTTP ${HTTP})." >&2
  cat /tmp/sp_fetch.json >&2 || true
  exit 1
fi

FIELDS=$(jq -c '.fields // {}' /tmp/sp_fetch.json)
echo "sharepoint-fetch-deployment: fields keys: $(echo "${FIELDS}" | jq -r 'keys | join(", ")')"

# Resolve internal column names from list schema (display name → name).
COLS_HTTP=$(curl -s -o /tmp/sp_cols.json -w "%{http_code}" \
  -H "Authorization: Bearer ${TOKEN}" \
  "https://graph.microsoft.com/v1.0/sites/${SHAREPOINT_SITE_ID}/lists/${SHAREPOINT_DEPLOYMENTS_LIST_ID}/columns?\$select=name,displayName,personOrGroup")
if [[ "${COLS_HTTP}" =~ ^2 ]]; then
  if [[ -z "${SP_FIELD_DEV_UPSTREAM_URL:-}" ]]; then
    DETECTED=$(jq -r '
      [.value[] | select(.displayName | ascii_downcase | test("dev.*upstream|upstream.*dev")) | .name] | first // empty
    ' /tmp/sp_cols.json)
    [[ -n "${DETECTED}" ]] && FIELD_DEV_UPSTREAM="${DETECTED}"
  fi
  if [[ -z "${SP_FIELD_PROD_UPSTREAM_URL:-}" ]]; then
    DETECTED=$(jq -r '
      [.value[] | select(.displayName | ascii_downcase | test("prod.*upstream|upstream.*prod")) | .name] | first // empty
    ' /tmp/sp_cols.json)
    [[ -n "${DETECTED}" ]] && FIELD_PROD_UPSTREAM="${DETECTED}"
  fi
  if [[ -z "${FIELD_DEV_LIVE}" ]]; then
    FIELD_DEV_LIVE=$(jq -r '
      [.value[] | select(.displayName | ascii_downcase | test("dev.*live")) | .name] | first // empty
    ' /tmp/sp_cols.json)
  fi
  if [[ -z "${FIELD_PROD_LIVE}" ]]; then
    FIELD_PROD_LIVE=$(jq -r '
      [.value[] | select(.displayName | ascii_downcase | test("prod.*live")) | .name] | first // empty
    ' /tmp/sp_cols.json)
  fi
  if [[ -z "${SP_FIELD_INFRA_SUCCESS:-}" ]]; then
    DETECTED=$(jq -r '
      [.value[] | select(.displayName | ascii_downcase | test("^infra\\s*success$")) | .name] | first // empty
    ' /tmp/sp_cols.json)
    [[ -n "${DETECTED}" ]] && FIELD_INFRA_SUCCESS="${DETECTED}"
  fi
  if [[ -z "${SP_FIELD_OKTA_SUCCESS:-}" ]]; then
    DETECTED=$(jq -r '
      [.value[] | select(.displayName | ascii_downcase | test("^okta\\s*success$")) | .name] | first // empty
    ' /tmp/sp_cols.json)
    [[ -n "${DETECTED}" ]] && FIELD_OKTA_SUCCESS="${DETECTED}"
  fi
  if [[ -z "${SP_FIELD_INFRA_RUN_ID:-}" ]]; then
    DETECTED=$(jq -r '
      [.value[] | select(.displayName | ascii_downcase | test("infra\\s*run\\s*id")) | .name] | first // empty
    ' /tmp/sp_cols.json)
    [[ -n "${DETECTED}" ]] && FIELD_INFRA_RUN_ID="${DETECTED}"
  fi
  if [[ -z "${SP_FIELD_DEPLOYMENT_TYPE:-}" ]]; then
    DETECTED=$(jq -r '
      [.value[] | select(.displayName | ascii_downcase | test("deployment\\s*type")) | .name] | first // empty
    ' /tmp/sp_cols.json)
    [[ -n "${DETECTED}" ]] && FIELD_DEPLOYMENT_TYPE="${DETECTED}"
  fi
  if [[ -z "${SP_FIELD_USER_PROFILE_TYPE:-}" ]]; then
    DETECTED=$(jq -r '
      [.value[] | select(.displayName | ascii_downcase | test("user\\s*profile\\s*type|profile\\s*type")) | .name] | first // empty
    ' /tmp/sp_cols.json)
    [[ -n "${DETECTED}" ]] && FIELD_USER_PROFILE_TYPE="${DETECTED}"
  fi
  echo "sharepoint-fetch-deployment: columns — dev_upstream='${FIELD_DEV_UPSTREAM}' prod_upstream='${FIELD_PROD_UPSTREAM}' dev_live='${FIELD_DEV_LIVE:-<auto>}' prod_live='${FIELD_PROD_LIVE:-<auto>}' users_col='${FIELD_OKTA_USERS}' deployment_type_col='${FIELD_DEPLOYMENT_TYPE:-Deployment_Type}' user_profile_type_col='${FIELD_USER_PROFILE_TYPE:-UserProfileType}' infra_dev='${FIELD_INFRA_SUCCESS_DEV}' infra_prod='${FIELD_INFRA_SUCCESS_PROD}' okta_dev='${FIELD_OKTA_SUCCESS_DEV}' okta_prod='${FIELD_OKTA_SUCCESS_PROD}' legacy_infra='${FIELD_INFRA_SUCCESS}' legacy_okta='${FIELD_OKTA_SUCCESS}'"
  jq -r '.value[] | select(.personOrGroup != null) | "  person column: \(.displayName) → \(.name)"' /tmp/sp_cols.json 2>/dev/null || true
else
  echo "::notice::sharepoint-fetch-deployment: could not read list columns (HTTP ${COLS_HTTP}) — using key pattern matching."
fi

# App name: configured column, then common aliases, else linked AppId row
APP_NAME=$(echo "${FIELDS}" | jq -r --arg k "${FIELD_APP_NAME}" '.[$k] // empty' | head -n1)
if [[ -z "${APP_NAME}" ]]; then
  APP_NAME=$(echo "${FIELDS}" | jq -r '
    .ApplicationName // .AppName // .AppTitle // .LinkTitle // .Title // empty
  ' | head -n1)
fi

LOOKUP_ID=$(echo "${FIELDS}" | jq -r --arg k "${FIELD_APP_LOOKUP}" '.[$k] // empty')
if [[ -z "${APP_NAME}" && -n "${LOOKUP_ID}" && "${LOOKUP_ID}" != "null" && -n "${SP_APPS_LIST_ID:-}" ]]; then
  APP_HTTP=$(curl -s -o /tmp/sp_app.json -w "%{http_code}" \
    -H "Authorization: Bearer ${TOKEN}" \
    "https://graph.microsoft.com/v1.0/sites/${SHAREPOINT_SITE_ID}/lists/${SP_APPS_LIST_ID}/items/${LOOKUP_ID}?expand=fields")
  if [[ "${APP_HTTP}" =~ ^2 ]]; then
    APP_NAME=$(jq -r --arg k "${FIELD_LOOKUP_APP_NAME}" '.fields[$k] // .fields.Title // empty' /tmp/sp_app.json | head -n1)
  fi
fi

# Domain from DevLive / ProdLive URL columns (hostname only, no scheme).
LIVE_URL_RAW=$(echo "${FIELDS}" | jq -r \
  --arg env "${DEPLOY_ENV}" \
  --arg dev_upstream_col "${FIELD_DEV_UPSTREAM}" \
  --arg prod_upstream_col "${FIELD_PROD_UPSTREAM}" \
  --arg dev_live_col "${FIELD_DEV_LIVE}" \
  --arg prod_live_col "${FIELD_PROD_LIVE}" \
  '
  def key_slim: gsub("_x0020_"; "") | gsub("_"; "") | ascii_downcase;
  def url_from($v):
    if ($v | type) == "object" then ($v.Url // $v.url // $v.Description // $v.description // "")
    elif ($v | type) == "string" then $v
    else "" end;
  def field_val($row; $name):
    if ($name | length) == 0 then empty
    else url_from($row[$name]) | select(length > 0)
    end;
  def pick_key_slim($row; $need_dev; $need_prod):
    [ $row | to_entries[]
      | select(
          if $need_dev then (.key | key_slim | test("upstreamurldev|devupstream|upstream.*dev|devlive"))
          elif $need_prod then (.key | key_slim | test("upstreamurlprod|produpstream|upstream.*prod|prodlive"))
          else false end
        )
      | url_from(.value)
    ] | map(select(length > 0)) | .[0] // empty;
  def is_repo_or_vcs_url($u):
    ($u | test("^https?://"; "i"))
    and ($u | test("github\\.com|gitlab\\.com|dev\\.azure\\.com|visualstudio\\.com|bitbucket\\.org"; "i"));
  def is_live_app_url($u):
    ($u | length) > 0 and ($u | test("^https?://"; "i")) and (is_repo_or_vcs_url($u) | not);
  def pick_any_url($row):
    [ $row | to_entries[]
      | select(.key | key_slim | test("repositoryurl|githubbranch|requester|sonar|buildcheck") | not)
      | url_from(.value)
      | select(is_live_app_url(.))
    ] | .[0] // empty;
  def dev_url($row):
    field_val($row; $dev_live_col)
    // field_val($row; $dev_upstream_col)
    // pick_key_slim($row; true; false)
    // pick_any_url($row);
  def prod_url($row):
    field_val($row; $prod_live_col)
    // field_val($row; $prod_upstream_col)
    // pick_key_slim($row; false; true)
    // pick_any_url($row);
  . as $row
  | if ($env | ascii_downcase | test("prod|production")) then
      (prod_url($row) // dev_url($row))
    else
      (dev_url($row) // prod_url($row))
    end
  ')

DOMAIN="$(strip_url_to_host "${LIVE_URL_RAW}")"
LIVE_SOURCE="live-url"
if [[ -z "${DOMAIN}" ]]; then
  DOMAIN=$(echo "${FIELDS}" | jq -r --arg k "${FIELD_DOMAIN}" '.[$k] // empty' | head -n1)
  DOMAIN="$(strip_url_to_host "${DOMAIN}")"
  LIVE_SOURCE="domain-column"
fi
if [[ -z "${DOMAIN}" ]]; then
  DOMAIN=$(echo "${FIELDS}" | jq -r '
    (.CustomDomain // .AppDomain // .Hostname // empty)
  ' | head -n1)
  DOMAIN="$(strip_url_to_host "${DOMAIN}")"
  LIVE_SOURCE="domain-fallback"
fi
if [[ -z "${DOMAIN}" ]]; then
  echo "::warning::sharepoint-fetch-deployment: no domain/live URL found. URL-like fields:"
  echo "${FIELDS}" | jq -r '
    to_entries[]
    | select((.value | tostring) | test("https?://|\\.com|\\.net"; "i"))
    | "\(.key)=\(.value | tostring | .[0:120])"
  ' | sed 's/^/  /' || true
fi
if [[ -n "${DOMAIN}" ]]; then
  echo "sharepoint-fetch-deployment: domain host from ${LIVE_SOURCE} (env=${DEPLOY_ENV}, raw='${LIVE_URL_RAW}')"
fi

# Pick users column: prefer OktaAccessUserList, then any user column that actually has data on this row.
FIELD_OKTA_USERS=$(echo "${FIELDS}" | jq -r \
  --arg preferred "${FIELD_OKTA_USERS}" \
  '
  def key_slim: gsub("_x0020_"; "") | gsub("_"; "") | ascii_downcase;
  def is_user_key($k):
    ($k | key_slim | test("userid|lookupid|usercount|sonar|build|status|oktalogin|ownername|owneremail") | not)
    and (
      ($k | key_slim | test("oktaaccessuserlist|accessuserlist|oktausers|grantedusers|allowedusers"))
      or (($k | key_slim | test("user|okta|access|people|member|grant|allowed|sso|contributor|assigned"))
          and ($k | key_slim | test("login|owner") | not))
    );
  def all_emails_from_text($s):
    ($s | tostring) as $t
    | if ($t | test("@") | not) then []
      else
        def one($x): ($x | capture("(?<e>[A-Za-z0-9._%+\\-]+@[A-Za-z0-9.\\-]+\\.[A-Za-z]{2,})") | .e) // empty;
        def from_tokens:
          [ $t | gsub("#"; ";") | split(";")[] | split(",")[] | split("|")[] | split("\n")[] | split(" ")[] 
            | gsub("^\\s+|\\s+$"; "") | select(length > 0) | one(.) ] | map(select(length > 0));
        def from_peel($r):
          if ($r | length) == 0 or ($r | test("@") | not) then []
          else
            ($r | match("[A-Za-z0-9._%+\\-]+@[A-Za-z0-9.\\-]+\\.[A-Za-z]{2,}") // empty) as $m
            | if ($m | type) == "object" then
                [ $m.string ] + from_peel($r[($m.offset + $m.length):])
              else []
              end
          end;
        (from_tokens + from_peel($t)) | unique | map(select(test("@")))
      end;
  def parse_users($raw):
    if $raw == null or $raw == "" or $raw == "null" then []
    elif ($raw | type) == "array" then
      [ $raw[]
        | if type == "object" then
            all_emails_from_text(
              .Email // .email // .LookupValue // .lookupValue
              // .DisplayName // .displayName // .Title // .title // .
            )
          elif type == "string" then all_emails_from_text(.)
          elif type == "number" then []
          else [] end
      ] | add // []
    elif ($raw | type) == "object" then
      (
        parse_users($raw.results // $raw.value // $raw.Value // $raw.User // $raw.user // empty)
        + all_emails_from_text(
            [.Email, .email, .LookupValue, .lookupValue, .DisplayName, .displayName, .Title, .title]
            | map(select(. != null)) | map(tostring) | join("; ")
          )
      ) | unique
    elif ($raw | type) == "string" then
      (try ($raw | fromjson) catch null) as $parsed
      | if $parsed != null then parse_users($parsed) else all_emails_from_text($raw) end
    elif ($raw | type) == "number" then []
    else [] end;
  def user_count($row; $k): ($row[$k] // empty | parse_users(.) | length);
  . as $row
  | (["OktaAccessUserList", "OktaAccessUserList0", $preferred]
      + [ $row | keys[] | select(. | is_user_key(.)) ]
      | unique) as $candidates
  | [$candidates[] | select(user_count($row; .) > 0)][0] // $preferred
  ')
echo "sharepoint-fetch-deployment: users column selected: ${FIELD_OKTA_USERS}"

# Users: person column, LookupId sibling, claims (i:0#.f|membership|email@...), semicolon lists.
OKTA_USERS_JSON=$(echo "${FIELDS}" | jq -c \
  --arg primary "${FIELD_OKTA_USERS}" \
  '
  def key_slim: gsub("_x0020_"; "") | gsub("_"; "") | ascii_downcase;
  def is_user_key($k):
    ($k | key_slim | test("userid|lookupid|usercount|sonar|build|status|oktalogin|ownername|owneremail") | not)
    and (
      ($k | key_slim | test("oktaaccessuserlist|accessuserlist|oktausers|grantedusers|allowedusers"))
      or (($k | key_slim | test("user|okta|access|people|member|grant|allowed|sso|contributor|assigned"))
          and ($k | key_slim | test("login|owner") | not))
    );
  def all_emails_from_text($s):
    ($s | tostring) as $t
    | if ($t | test("@") | not) then []
      else
        def one($x): ($x | capture("(?<e>[A-Za-z0-9._%+\\-]+@[A-Za-z0-9.\\-]+\\.[A-Za-z]{2,})") | .e) // empty;
        def from_tokens:
          [ $t | gsub("#"; ";") | split(";")[] | split(",")[] | split("|")[] | split("\n")[] | split(" ")[] 
            | gsub("^\\s+|\\s+$"; "") | select(length > 0) | one(.) ] | map(select(length > 0));
        def from_peel($r):
          if ($r | length) == 0 or ($r | test("@") | not) then []
          else
            ($r | match("[A-Za-z0-9._%+\\-]+@[A-Za-z0-9.\\-]+\\.[A-Za-z]{2,}") // empty) as $m
            | if ($m | type) == "object" then
                [ $m.string ] + from_peel($r[($m.offset + $m.length):])
              else []
              end
          end;
        (from_tokens + from_peel($t)) | unique | map(select(test("@")))
      end;
  def parse_users($raw):
    if $raw == null or $raw == "" or $raw == "null" then []
    elif ($raw | type) == "array" then
      [ $raw[]
        | if type == "object" then
            all_emails_from_text(
              .Email // .email // .LookupValue // .lookupValue
              // .DisplayName // .displayName // .Title // .title
              // .User.Email // .user.email // .
            )
          elif type == "string" then all_emails_from_text(.)
          elif type == "number" then []
          else [] end
      ] | add // []
    elif ($raw | type) == "object" then
      (
        parse_users($raw.results // $raw.value // $raw.Value // $raw.User // $raw.user // empty)
        + all_emails_from_text(
            [.Email, .email, .LookupValue, .lookupValue, .DisplayName, .displayName, .Title, .title]
            | map(select(. != null)) | map(tostring) | join("; ")
          )
      ) | unique
    elif ($raw | type) == "string" then
      (try ($raw | fromjson) catch null) as $parsed
      | if $parsed != null then parse_users($parsed) else all_emails_from_text($raw) end
    elif ($raw | type) == "number" then []
    else [] end;

  def from_key($k): if ($k | length) > 0 then (.[$k] // empty | parse_users(.)) else [] end;

  (
    [
      from_key($primary),
      from_key($primary + "0"),
      (
        [ to_entries[] | select(is_user_key(.key)) | parse_users(.value) ] | add // []
      ),
      (
        [ to_entries[]
          | select(is_user_key(.key))
          | .value | .. | strings | all_emails_from_text(.) | .[]
        ] | unique
      )
    ] | add // [] | unique | map(select(test("@")))
  )
  ')

# Log raw user column shape (helps debug multi-person fields).
RAW_USERS_PREVIEW=$(echo "${FIELDS}" | jq -c --arg k "${FIELD_OKTA_USERS}" '.[$k] // null' 2>/dev/null || echo "null")
echo "sharepoint-fetch-deployment: raw ${FIELD_OKTA_USERS}=${RAW_USERS_PREVIEW:0:500}"

# SharePoint multi-person columns often store extra users only in *LookupId (semicolon-separated).
LOOKUP_RAW=$(echo "${FIELDS}" | jq -r --arg base "${FIELD_OKTA_USERS}" '
  [
    .[$base + "LookupId"],
    .[($base + "LookupId")],
    (
      [ to_entries[]
        | select(.key | endswith("LookupId"))
        | select(
            (.key | gsub("LookupId$"; "") | gsub("_x0020_"; "") | gsub("_"; "") | ascii_downcase)
            | test("oktaaccessuserlist|accessuserlist|oktausers|accessuser|granted|allowed")
          )
        | .value
      ] | add
    )
  ]
  | map(select(. != null and (. | tostring | length) > 0))
  | first // empty
  | tostring
')

USER_COUNT=$(echo "${OKTA_USERS_JSON}" | jq 'length')
if [[ -n "${LOOKUP_RAW}" && "${LOOKUP_RAW}" != "null" ]]; then
  echo "sharepoint-fetch-deployment: resolving LookupIds (${LOOKUP_RAW}) via User Information List..."
  SITE_USERS_HTTP=$(curl -s -o /tmp/sp_siteusers.json -w "%{http_code}" \
    -H "Authorization: Bearer ${TOKEN}" \
    "https://graph.microsoft.com/v1.0/sites/${SHAREPOINT_SITE_ID}/lists/User%20Information%20List/items?\$top=500&\$expand=fields")
  if [[ "${SITE_USERS_HTTP}" =~ ^2 ]]; then
    RESOLVED=()
    while IFS= read -r SP_UID; do
      [[ -z "${SP_UID}" ]] && continue
      EMAIL=$(jq -r --argjson uid "${SP_UID}" '
        [.value[].fields
          | select((.Id // .ID // .id // -1 | tonumber? // -1) == $uid)
          | (.EMail // .Email // .UserName // .Name // empty | tostring)
          | if test("@") then . else empty end
        ] | first // empty
      ' /tmp/sp_siteusers.json 2>/dev/null || true)
      if [[ -n "${EMAIL}" ]]; then
        RESOLVED+=("${EMAIL}")
        echo "  lookup ${SP_UID} → ${EMAIL}"
      fi
    done < <(echo "${LOOKUP_RAW}" | tr ';#' '\n' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//' | grep -E '^[0-9]+$' || true)
    if [[ "${#RESOLVED[@]}" -gt 0 ]]; then
      OKTA_USERS_JSON=$(jq -n \
        --argjson from_field "${OKTA_USERS_JSON}" \
        --argjson from_lookup "$(printf '%s\n' "${RESOLVED[@]}" | jq -R -s -c 'split("\n") | map(select(length>0))')" \
        '($from_field + $from_lookup) | map(select(type == "string" and test("@"))) | unique')
    fi
  else
    echo "::notice::sharepoint-fetch-deployment: User Information List unavailable (HTTP ${SITE_USERS_HTTP})."
  fi
fi

if [[ "${OKTA_USERS_JSON}" == "null" || -z "${OKTA_USERS_JSON}" ]]; then
  OKTA_USERS_JSON='[]'
fi

USER_COUNT=$(echo "${OKTA_USERS_JSON}" | jq 'length')
if [[ "${USER_COUNT}" -eq 0 ]]; then
  echo "::warning::sharepoint-fetch-deployment: no emails parsed — user-related fields on this row:"
  echo "${FIELDS}" | jq -r '
    to_entries[]
    | select(.key | ascii_downcase | test("user|okta|access|people|member|grant|person|sso|allowed"))
    | select(.key | ascii_downcase | test("userid|lookupid|status|sonar|build") | not)
    | "  \(.key)=\(.value | tostring | .[0:240])"
  ' | sed 's/^/  /' || true
  echo "::warning::Set SHAREPOINT_FIELD_OKTA_USERS to the internal column name from the log above (fields keys: $(echo "${FIELDS}" | jq -r 'keys | join(", ")'))."
fi

# ── Provision gates + per-env URLs (infra-provision / okta-proxy-setup) ────────
read_sp_field() {
  local col="$1"
  echo "${FIELDS}" | jq -r --arg k "${col}" '
    def url_from($v):
      if ($v | type) == "object" then ($v.Url // $v.url // $v.Description // $v.description // "")
      elif ($v | type) == "string" then $v
      elif ($v | type) == "number" then ($v | tostring)
      else "" end;
    .[$k] // empty | url_from(.) | tostring
  ' | head -n1 | tr -d '\r' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//'
}

URL_BUNDLE=$(echo "${FIELDS}" | jq -r \
  --arg dev_upstream_col "${FIELD_DEV_UPSTREAM}" \
  --arg prod_upstream_col "${FIELD_PROD_UPSTREAM}" \
  --arg dev_live_col "${FIELD_DEV_LIVE}" \
  --arg prod_live_col "${FIELD_PROD_LIVE}" \
  '
  def key_slim: gsub("_x0020_"; "") | gsub("_"; "") | ascii_downcase;
  def url_from($v):
    if ($v | type) == "object" then ($v.Url // $v.url // $v.Description // $v.description // "")
    elif ($v | type) == "string" then $v
    elif ($v | type) == "number" then ($v | tostring)
    else "" end;
  def field_val($row; $name):
    if ($name | length) == 0 then empty
    else url_from($row[$name]) | select(length > 0)
    end;
  def pick_key_slim($row; $need_dev; $need_prod; $live):
    [ $row | to_entries[]
      | select(
          if $need_dev and $live then (.key | key_slim | test("devlive"))
          elif $need_dev then (.key | key_slim | test("upstreamurldev|devupstream|upstream.*dev"))
          elif $need_prod and $live then (.key | key_slim | test("prodlive"))
          elif $need_prod then (.key | key_slim | test("upstreamurlprod|produpstream|upstream.*prod"))
          else false end
        )
      | url_from(.value)
    ] | map(select(length > 0)) | .[0] // empty;
  def dev_live($row):
    field_val($row; $dev_live_col) // pick_key_slim($row; true; false; true);
  def prod_live($row):
    field_val($row; $prod_live_col) // pick_key_slim($row; false; true; true);
  def dev_upstream($row):
    field_val($row; $dev_upstream_col) // pick_key_slim($row; true; false; false);
  def prod_upstream($row):
    field_val($row; $prod_upstream_col) // pick_key_slim($row; false; true; false);
  . as $row
  | {
      dev_live_url: (dev_live($row) // ""),
      prod_live_url: (prod_live($row) // ""),
      dev_upstream_url: (dev_upstream($row) // ""),
      prod_upstream_url: (prod_upstream($row) // "")
    }
  | @json
')

DEV_LIVE_URL="$(echo "${URL_BUNDLE}" | jq -r '.dev_live_url // ""')"
PROD_LIVE_URL="$(echo "${URL_BUNDLE}" | jq -r '.prod_live_url // ""')"
DEV_UPSTREAM_URL="$(echo "${URL_BUNDLE}" | jq -r '.dev_upstream_url // ""')"
PROD_UPSTREAM_URL="$(echo "${URL_BUNDLE}" | jq -r '.prod_upstream_url // ""')"

INFRA_SUCCESS_DEV_RAW="$(read_sp_field "${FIELD_INFRA_SUCCESS_DEV}")"
INFRA_SUCCESS_PROD_RAW="$(read_sp_field "${FIELD_INFRA_SUCCESS_PROD}")"
OKTA_SUCCESS_DEV_RAW="$(read_sp_field "${FIELD_OKTA_SUCCESS_DEV}")"
OKTA_SUCCESS_PROD_RAW="$(read_sp_field "${FIELD_OKTA_SUCCESS_PROD}")"
INFRA_RUN_ID_DEV_RAW="$(read_sp_field "${FIELD_INFRA_RUN_ID_DEV}")"
INFRA_RUN_ID_PROD_RAW="$(read_sp_field "${FIELD_INFRA_RUN_ID_PROD}")"
INFRA_SUCCESS_LEGACY_RAW="$(read_sp_field "${FIELD_INFRA_SUCCESS}")"
OKTA_SUCCESS_LEGACY_RAW="$(read_sp_field "${FIELD_OKTA_SUCCESS}")"
INFRA_RUN_ID_LEGACY_RAW="$(read_sp_field "${FIELD_INFRA_RUN_ID}")"

SKIP_INFRA_DEV=false
SKIP_INFRA_PROD=false
if compute_skip_infra_env "${INFRA_SUCCESS_DEV_RAW}" "${INFRA_RUN_ID_DEV_RAW}" "${INFRA_SUCCESS_LEGACY_RAW}" "${INFRA_RUN_ID_LEGACY_RAW}"; then
  SKIP_INFRA_DEV=true
fi
if compute_skip_infra_env "${INFRA_SUCCESS_PROD_RAW}" "${INFRA_RUN_ID_PROD_RAW}" "${INFRA_SUCCESS_LEGACY_RAW}" "${INFRA_RUN_ID_LEGACY_RAW}"; then
  SKIP_INFRA_PROD=true
fi

SKIP_OKTA_DEV=false
SKIP_OKTA_PROD=false
if compute_skip_okta_env "${OKTA_SUCCESS_DEV_RAW}" "${OKTA_SUCCESS_LEGACY_RAW}"; then
  SKIP_OKTA_DEV=true
fi
if compute_skip_okta_env "${OKTA_SUCCESS_PROD_RAW}" "${OKTA_SUCCESS_LEGACY_RAW}"; then
  SKIP_OKTA_PROD=true
fi

SKIP_INFRA=false
SKIP_OKTA=false
[[ "${SKIP_INFRA_DEV}" == "true" && "${SKIP_INFRA_PROD}" == "true" ]] && SKIP_INFRA=true
[[ "${SKIP_OKTA_DEV}" == "true" && "${SKIP_OKTA_PROD}" == "true" ]] && SKIP_OKTA=true

INFRA_RUN_ID_OUT="${INFRA_RUN_ID_DEV_RAW}"
if [[ -z "${INFRA_RUN_ID_OUT}" || "${INFRA_RUN_ID_OUT}" == "null" ]]; then
  INFRA_RUN_ID_OUT="${INFRA_RUN_ID_PROD_RAW}"
fi
if [[ -z "${INFRA_RUN_ID_OUT}" || "${INFRA_RUN_ID_OUT}" == "null" ]]; then
  INFRA_RUN_ID_OUT="${INFRA_RUN_ID_LEGACY_RAW}"
fi

_out "skip_infra_dev" "${SKIP_INFRA_DEV}"
_out "skip_infra_prod" "${SKIP_INFRA_PROD}"
_out "skip_okta_dev" "${SKIP_OKTA_DEV}"
_out "skip_okta_prod" "${SKIP_OKTA_PROD}"
_out "skip_infra" "${SKIP_INFRA}"
_out "skip_okta" "${SKIP_OKTA}"
_out "infra_run_id_dev" "${INFRA_RUN_ID_DEV_RAW}"
_out "infra_run_id_prod" "${INFRA_RUN_ID_PROD_RAW}"
_out "infra_run_id" "${INFRA_RUN_ID_OUT}"
_out "dev_live_url" "${DEV_LIVE_URL}"
_out "prod_live_url" "${PROD_LIVE_URL}"
_out "dev_upstream_url" "${DEV_UPSTREAM_URL}"
_out "prod_upstream_url" "${PROD_UPSTREAM_URL}"

DEPLOYMENT_TYPE_RAW=$(echo "${FIELDS}" | jq -r \
  --arg col "${FIELD_DEPLOYMENT_TYPE}" \
  '
  def pick_val($v):
    if $v == null or $v == "" then empty
    elif ($v | type) == "array" then
      ($v[0] // empty)
      | if type == "object" then (.Value // .value // .Label // .label // empty) else . end
    elif ($v | type) == "object" then ($v.Value // $v.value // $v.Label // $v.label // empty)
    else $v end;
  pick_val(.[$col])
  // pick_val(.Deployment_Type)
  // pick_val(.Deployment_x0020_Type)
  // empty
  ' | head -n1)
DEPLOYMENT_TYPE="$(normalize_deployment_type "${DEPLOYMENT_TYPE_RAW}")"

USER_PROFILE_TYPE_RAW=$(echo "${FIELDS}" | jq -r \
  --arg col "${FIELD_USER_PROFILE_TYPE}" \
  '
  def pick_val($v):
    if $v == null or $v == "" then empty
    elif ($v | type) == "array" then
      ($v[0] // empty)
      | if type == "object" then (.Value // .value // .Label // .label // empty) else . end
    elif ($v | type) == "object" then ($v.Value // $v.value // $v.Label // $v.label // empty)
    else $v end;
  pick_val(.[$col])
  // pick_val(.UserProfileType)
  // pick_val(.User_x0020_Profile_x0020_Type)
  // empty
  ' | head -n1)
USER_PROFILE_TYPE="$(normalize_user_profile_type "${USER_PROFILE_TYPE_RAW}")"

_out "app_name" "${APP_NAME}"
_out "domain" "${DOMAIN}"
_out "okta_users_json" "${OKTA_USERS_JSON}"
_out "deployment_type" "${DEPLOYMENT_TYPE}"
_out "user_profile_type" "${USER_PROFILE_TYPE}"

echo "sharepoint-fetch-deployment: app_name='${APP_NAME}' domain='${DOMAIN}' users=$(echo "${OKTA_USERS_JSON}" | jq -c 'length') env='${DEPLOY_ENV}' deployment_type='${DEPLOYMENT_TYPE}' (raw='${DEPLOYMENT_TYPE_RAW}') user_profile_type='${USER_PROFILE_TYPE}' (raw='${USER_PROFILE_TYPE_RAW}')"
echo "sharepoint-fetch-deployment: gates — skip_infra_dev=${SKIP_INFRA_DEV} skip_infra_prod=${SKIP_INFRA_PROD} skip_okta_dev=${SKIP_OKTA_DEV} skip_okta_prod=${SKIP_OKTA_PROD} (legacy skip_infra=${SKIP_INFRA} skip_okta=${SKIP_OKTA}) InfraRunIdDev='${INFRA_RUN_ID_DEV_RAW}' InfraRunIdProd='${INFRA_RUN_ID_PROD_RAW}'"
