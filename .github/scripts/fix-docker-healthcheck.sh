#!/usr/bin/env bash
# CI-only: replace wget Dockerfile HEALTHCHECK with curl (SonarQube docker:S7026).
# Patches a temp copy by default; use --in-place to patch the checkout before SonarQube.
# Does not modify committed application source — only Dockerfiles at build/scan time.
#
# Usage:
#   fix-docker-healthcheck.sh <dockerfile>              → path to patched temp file
#   fix-docker-healthcheck.sh --in-place <dockerfile>   → patch file in workspace (scan)
#   fix-docker-healthcheck.sh --in-place-all            → patch all repo Dockerfiles (scan)
set -euo pipefail

_in_place=false
_in_place_all=false
if [ "${1:-}" = "--in-place" ]; then
  _in_place=true
  shift
elif [ "${1:-}" = "--in-place-all" ]; then
  _in_place=true
  _in_place_all=true
  shift
fi

_needs_wget_fix() {
  local df="$1"
  [ -f "${df}" ] || return 1
  grep -Eq '^[[:space:]]*HEALTHCHECK([[:space:]]|$)' "${df}" || return 1
  awk '
    /^[[:space:]]*HEALTHCHECK/ { hc = 1 }
    hc && /\\[[:space:]]*$/ { getline; hc = 1 }
    hc && /wget/ { found = 1; exit }
    hc && !/\\[[:space:]]*$/ { hc = 0 }
    END { exit(found ? 0 : 1) }
  ' "${df}"
}

_extract_health_url() {
  local df="$1"
  awk '
    BEGIN { hc = "" }
    /^[[:space:]]*HEALTHCHECK/ {
      hc = $0
      while (getline > 0) {
        hc = hc " " $0
        if ($0 !~ /\\[[:space:]]*$/) break
      }
    }
    END {
      if (match(hc, /https?:\/\/[^" \t]+/)) {
        print substr(hc, RSTART, RLENGTH)
      }
    }
  ' "${df}" 2>/dev/null || true
}

_patch_dockerfile() {
  local df="$1"
  local health_url="$2"

  awk -v health_url="${health_url}" '
    BEGIN {
      in_hc = 0
      hc_buf = ""
      skip_hc = 0
      inserted_curl = 0
      has_curl_pkg = 0
    }
    /apk add/ && /curl/ { has_curl_pkg = 1 }

    function emit_curl_pkg() {
      if (!has_curl_pkg && !inserted_curl) {
        print "RUN apk add --no-cache curl"
        inserted_curl = 1
      }
    }

    function flush_hc() {
      if (skip_hc) {
        emit_curl_pkg()
        print "HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \\"
        print "  CMD curl -fsS \"" health_url "\" || exit 1"
        skip_hc = 0
        in_hc = 0
        hc_buf = ""
        return
      }
      if (hc_buf != "") print hc_buf
      in_hc = 0
      hc_buf = ""
    }

    {
      line = $0
      if (in_hc) {
        hc_buf = hc_buf (hc_buf == "" ? "" : "\n") line
        if (line ~ /wget/) {
          skip_hc = 1
        }
        if (line !~ /\\[[:space:]]*$/) {
          flush_hc()
        }
        next
      }

      if (line ~ /^[[:space:]]*HEALTHCHECK/) {
        in_hc = 1
        hc_buf = line
        if (line ~ /wget/) {
          skip_hc = 1
        }
        if (line !~ /\\[[:space:]]*$/) {
          flush_hc()
        }
        next
      }

      print line
    }

    END {
      if (in_hc) flush_hc()
    }
  ' "${df}"
}

_fix_one() {
  local df="$1"

  [ -f "${df}" ] || {
    echo "${df}"
    return 0
  }

  if ! _needs_wget_fix "${df}"; then
    echo "fix-docker-healthcheck: ${df} — no wget HEALTHCHECK" >&2
    echo "${df}"
    return 0
  fi

  local health_url tmp
  health_url="$(_extract_health_url "${df}")"
  [ -n "${health_url}" ] || health_url='http://127.0.0.1:${PORT}/healthz'

  tmp="$(mktemp)"
  _patch_dockerfile "${df}" "${health_url}" > "${tmp}"
  echo "fix-docker-healthcheck: ${df} — wget → curl (${health_url})" >&2

  if [ "${_in_place}" = true ]; then
    cp "${tmp}" "${df}"
    rm -f "${tmp}"
    echo "${df}"
  else
    echo "${tmp}"
  fi
}

_find_dockerfiles() {
  local f
  for f in Dockerfile backend/Dockerfile server/Dockerfile api/Dockerfile; do
    [ -f "${f}" ] && printf '%s\n' "${f}"
  done
}

_main() {
  if [ "${_in_place_all}" = true ]; then
    local df patched=0
    while IFS= read -r df; do
      [ -z "${df}" ] && continue
      if _needs_wget_fix "${df}"; then
        _fix_one "${df}" >/dev/null
        patched=1
      fi
    done < <(_find_dockerfiles)
    echo "patched=${patched}"
    return 0
  fi

  local df="${1:?dockerfile required}"
  _fix_one "${df}"
}

_main "$@"
