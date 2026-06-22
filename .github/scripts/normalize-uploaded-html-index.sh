#!/usr/bin/env bash
# normalize-uploaded-html-index.sh — Rename root-level uploaded HTML to index.html for S3/CloudFront.
#
# Used when detect-stack reports project_type=uploaded-html-site. Updates references in
# Makefile and .env.example when present (Dockerfile/nginx.conf only if they already exist).
#
# Exit 0 when nothing to do or success.

set -euo pipefail

if [[ -f index.html ]] || [[ -f index.htm ]]; then
  echo "normalize-uploaded-html: index.html already exists — skipping."
  exit 0
fi

ROOT_HTML=()
for _f in ./*.html ./*.htm ./*.HTML ./*.HTM; do
  [[ -f "${_f}" ]] || continue
  _base="${_f#./}"
  case "${_base}" in
    index.html|index.htm|index.HTML|index.HTM) continue ;;
  esac
  ROOT_HTML+=("${_base}")
done
IFS=$'\n' ROOT_HTML=($(printf '%s\n' "${ROOT_HTML[@]}" | sort))
unset IFS

if [[ ${#ROOT_HTML[@]} -eq 0 ]]; then
  echo "normalize-uploaded-html: no root-level non-index HTML — skipping."
  exit 0
fi

PRIMARY="${ROOT_HTML[0]}"
if [[ ${#ROOT_HTML[@]} -gt 1 ]]; then
  PRIMARY=""
  _best=0
  for f in "${ROOT_HTML[@]}"; do
    _sz=$(wc -c < "${f}" | tr -d ' ')
    if [[ "${_sz}" -gt "${_best}" ]]; then
      _best="${_sz}"
      PRIMARY="${f}"
    fi
  done
  echo "::notice::normalize-uploaded-html: multiple root HTML files — using largest: ${PRIMARY}"
fi

OLD="${PRIMARY}"
echo "normalize-uploaded-html: renaming ${OLD} → index.html"
mv -f "${OLD}" index.html

_escape_sed() {
  printf '%s' "$1" | sed -e 's/[&/\]/\\&/g'
}
_OLD_ESC="$(_escape_sed "${OLD}")"

for cfg in Dockerfile nginx.conf Makefile .env.example; do
  [[ -f "${cfg}" ]] || continue
  if grep -qF "${OLD}" "${cfg}" 2>/dev/null; then
    sed -i.bak "s/${_OLD_ESC}/index.html/g" "${cfg}"
    rm -f "${cfg}.bak"
    echo "normalize-uploaded-html: updated references in ${cfg}"
  fi
done

echo "normalize-uploaded-html: done."
