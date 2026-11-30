#!/usr/bin/env bash
set -euo pipefail

MODULE_DIR="$(cd "$(dirname "$0")" && pwd)"
SCRIPT_DIR="$(cd "$MODULE_DIR/.." && pwd)"
source "$SCRIPT_DIR/modules/common.sh"

FILEBROWSER_BIN="/usr/local/bin/filebrowser"
FILEBROWSER_CONF_DIR="${FILEBROWSER_CONF_DIR:-/etc/filebrowser}"
FILEBROWSER_CONF="${FILEBROWSER_CONF:-${FILEBROWSER_CONF_DIR}/filebrowser.json}"
FILEBROWSER_DB_DIR="${FILEBROWSER_DB_DIR:-/var/lib/filebrowser}"
FILEBROWSER_DB="${FILEBROWSER_DB:-${FILEBROWSER_DB_DIR}/filebrowser.db}"
FILEBROWSER_LOG="${FILEBROWSER_LOG:-/var/log/filebrowser.log}"
FILEBROWSER_SERVICE_PATH="${FILEBROWSER_SERVICE_PATH:-/etc/systemd/system/filebrowser.service}"
DOWNLOAD_DIR="${DOWNLOAD_DIR:-/var/www/${DOMAIN:-example.com}/downloads}"
FB_USER="www-data"

fb() { runuser -u "$FB_USER" -- "$FILEBROWSER_BIN" -d "$FILEBROWSER_DB" "$@"; }

# Downloads the latest release and verifies it against the published SHA-256 list.
install_binary() {
  if [[ -x "$FILEBROWSER_BIN" ]]; then
    log "FileBrowser binary already present."
    return
  fi
  apt_install curl jq tar
  local arch
  case "$(uname -m)" in
    x86_64) arch=amd64 ;; aarch64) arch=arm64 ;; armv7l) arch=armv7 ;;
    *) die "Unsupported architecture for FileBrowser: $(uname -m)" ;;
  esac
  local tag ver asset tmp
  tag="$(curl -fsSL https://api.github.com/repos/filebrowser/filebrowser/releases/latest | jq -r .tag_name)"
  [[ -n "$tag" && "$tag" != "null" ]] || die "Could not determine the latest FileBrowser release."
  ver="${tag#v}"
  asset="linux-${arch}-filebrowser.tar.gz"
  tmp="$(mktemp -d)"
  log "Downloading FileBrowser ${tag} (${arch})..."
  curl -fsSL -o "$tmp/$asset" "https://github.com/filebrowser/filebrowser/releases/download/${tag}/${asset}"
  curl -fsSL -o "$tmp/sums.txt" "https://github.com/filebrowser/filebrowser/releases/download/${tag}/filebrowser_${ver}_checksums.txt"
  (cd "$tmp" && grep " ${asset}\$" sums.txt | sha256sum -c --quiet -) || { rm -rf "$tmp"; die "FileBrowser checksum verification FAILED."; }
  tar -xzf "$tmp/$asset" -C "$tmp" filebrowser
  install -m 755 "$tmp/filebrowser" "$FILEBROWSER_BIN"
  rm -rf "$tmp"
  log "FileBrowser ${tag} installed (SHA-256 verified)."
}

# Creates the admin user with a strong random password (never admin/admin).
init_database() {
  if [[ -f "$FILEBROWSER_DB" ]]; then
    log "Existing FileBrowser database kept (users and passwords unchanged)."
    return
  fi
  local pw
  pw="$(random_alnum 20)"
  fb config init --address 127.0.0.1 --port 8080 --root "$DOWNLOAD_DIR" >/dev/null
  fb users add admin "$pw" --perm.admin >/dev/null
  write_secret filebrowser_admin_password "$pw"
  log "FileBrowser admin user created with a random password."
}

reset_admin_password() {
  local pw
  pw="$(random_alnum 20)"
  systemctl stop filebrowser.service 2>/dev/null || true
  if ! fb users update admin --password "$pw" >/dev/null 2>&1; then
    fb users add admin "$pw" --perm.admin >/dev/null
  fi
  systemctl start filebrowser.service
  write_secret filebrowser_admin_password "$pw"
  echo "$pw"
}

install_filebrowser_component() {
  log "Setting up FileBrowser..."
  install_binary

  mkdir -p "$FILEBROWSER_CONF_DIR" "$FILEBROWSER_DB_DIR" "$DOWNLOAD_DIR"
  touch "$FILEBROWSER_LOG"
  chown -R "$FB_USER:$FB_USER" "$FILEBROWSER_DB_DIR" "$DOWNLOAD_DIR" "$FILEBROWSER_LOG"
  chmod 700 "$FILEBROWSER_DB_DIR"

  export FILEBROWSER_LOG DOWNLOAD_DIR FILEBROWSER_DB FILEBROWSER_CONF FILEBROWSER_DB_DIR
  render_template "${SCRIPT_DIR}/config/filebrowser.json.template" "$FILEBROWSER_CONF" \
    FILEBROWSER_LOG DOWNLOAD_DIR FILEBROWSER_DB
  chown root:"$FB_USER" "$FILEBROWSER_CONF"
  chmod 640 "$FILEBROWSER_CONF"

  render_template "${SCRIPT_DIR}/config/systemd/filebrowser.service" "$FILEBROWSER_SERVICE_PATH" \
    FILEBROWSER_CONF FILEBROWSER_DB_DIR DOWNLOAD_DIR FILEBROWSER_LOG
  chmod 644 "$FILEBROWSER_SERVICE_PATH"

  systemctl stop filebrowser.service 2>/dev/null || true
  init_database

  systemctl daemon-reload
  systemctl enable filebrowser.service >/dev/null 2>&1
  systemctl restart filebrowser.service
  sleep 1
  if ! systemctl is-active --quiet filebrowser.service; then
    journalctl -u filebrowser.service -n 30 --no-pager || true
    die "filebrowser.service failed to start."
  fi
  log "FileBrowser running on 127.0.0.1:8080 as ${FB_USER} (public: https://file.${DOMAIN:-<domain>}/)."
}

case "${1:-}" in
  --reset-password) reset_admin_password ;;
  *) install_filebrowser_component "$@" ;;
esac
