#!/usr/bin/env bash
set -euo pipefail

MODULE_DIR="$(cd "$(dirname "$0")" && pwd)"
SCRIPT_DIR="$(cd "$MODULE_DIR/.." && pwd)"
source "$SCRIPT_DIR/modules/common.sh"

ARIANG_DIR="${ARIANG_DIR:-/usr/share/ariang}"

install_ariang_component() {
  log "Installing latest AriaNg..."
  apt_install curl jq unzip

  local latest_tag
  latest_tag="$(curl -fsSL https://api.github.com/repos/mayswind/AriaNg/releases/latest | jq -r '.tag_name')"
  [[ -n "$latest_tag" && "$latest_tag" != "null" ]] || die "Failed to detect latest AriaNg version from GitHub."

  local zip_url="https://github.com/mayswind/AriaNg/releases/download/${latest_tag}/AriaNg-${latest_tag#v}.zip"
  if ! curl -I -fsSL "$zip_url" >/dev/null 2>&1; then
    zip_url="https://github.com/mayswind/AriaNg/releases/download/${latest_tag}/AriaNg.zip"
  fi

  local tmp_zip
  tmp_zip="$(mktemp --suffix=.zip)"
  curl -fsSLo "$tmp_zip" "$zip_url"

  mkdir -p "$ARIANG_DIR"
  rm -rf "${ARIANG_DIR:?}"/*
  unzip -q "$tmp_zip" -d "$ARIANG_DIR"
  rm -f "$tmp_zip"
  chmod -R a+rX "$ARIANG_DIR"

  # Connection settings (port 443, /jsonrpc, secret) are shown in the final summary.
  log "AriaNg ${latest_tag} installed to ${ARIANG_DIR} (served at https://${DOMAIN:-<domain>}/ariang/)."
}

install_ariang_component "$@"
