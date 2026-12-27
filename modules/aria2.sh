#!/usr/bin/env bash
set -euo pipefail

MODULE_DIR="$(cd "$(dirname "$0")" && pwd)"
SCRIPT_DIR="$(cd "$MODULE_DIR/.." && pwd)"
source "$SCRIPT_DIR/modules/common.sh"

ARIA2_CONF_DIR="${ARIA2_CONF_DIR:-/etc/aria2}"
ARIA2_CONF="${ARIA2_CONF:-${ARIA2_CONF_DIR}/aria2.conf}"
ARIA2_SESSION="${ARIA2_SESSION:-${ARIA2_CONF_DIR}/aria2.session}"
ARIA2_DOWNLOAD_DIR="${ARIA2_DOWNLOAD_DIR:-${DOWNLOAD_DIR:-/var/www/${DOMAIN:-example.com}/downloads}}"
ARIA2_USER="${ARIA2_USER:-www-data}"
ARIA2_GROUP="${ARIA2_GROUP:-www-data}"
ARIA2_SERVICE_PATH="${ARIA2_SERVICE_PATH:-/etc/systemd/system/aria2.service}"

resolve_rpc_secret() {
  if [[ -n "${RPC_SECRET:-}" ]]; then return; fi
  if [[ -f "$ARIA2_CONF" ]]; then
    RPC_SECRET="$(grep -E '^rpc-secret=' "$ARIA2_CONF" | sed 's/^rpc-secret=//' | head -n1 || true)"
  fi
  RPC_SECRET="${RPC_SECRET:-$(openssl rand -hex 16)}"
}

resolve_bt_setting() {
  # Keep the existing managed setting on updates; fresh installs default to off.
  if [[ ! -v ARIA2_ENABLE_BT ]]; then
    ARIA2_ENABLE_BT=false
    if [[ -f "$ARIA2_CONF" ]]; then
      local rc=0
      grep -qx 'enable-dht=true' "$ARIA2_CONF" || rc=$?
      case "$rc" in
        0) ARIA2_ENABLE_BT=true ;;
        1) ;;
        *) die "Could not read BitTorrent setting from $ARIA2_CONF." ;;
      esac
    fi
  fi
  case "$ARIA2_ENABLE_BT" in true|false) ;; *) die "ARIA2_ENABLE_BT must be true or false." ;; esac
}

bt_options() {
  if [[ "$ARIA2_ENABLE_BT" == "true" ]]; then
    cat <<'EOF'
enable-dht=true
enable-peer-exchange=false
listen-port=51413
dht-listen-port=51413
dht-file-path=/var/lib/aria2/dht.dat
bt-seed-unverified=true
bt-save-metadata=true
seed-ratio=0
EOF
  else
    cat <<'EOF'
# Disabled by default (re-run with ARIA2_ENABLE_BT=true to enable).
follow-torrent=false
enable-dht=false
enable-dht6=false
enable-peer-exchange=false
bt-enable-lpd=false
seed-time=0
EOF
  fi
}

install_aria2_component() {
  resolve_bt_setting
  log "Setting up aria2..."
  apt_install aria2

  resolve_rpc_secret
  ARIA2_BT_OPTIONS="$(bt_options)"
  export RPC_SECRET ARIA2_BT_OPTIONS

  mkdir -p "$ARIA2_CONF_DIR" "$ARIA2_DOWNLOAD_DIR" /var/log/aria2 /var/lib/aria2
  touch "$ARIA2_SESSION" /var/log/aria2/aria2.log

  render_template "${SCRIPT_DIR}/config/aria2.conf.template" "$ARIA2_CONF" \
    ARIA2_BT_OPTIONS ARIA2_DOWNLOAD_DIR ARIA2_CONF_DIR RPC_SECRET

  chown -R "$ARIA2_USER":"$ARIA2_GROUP" "$ARIA2_CONF_DIR" "$ARIA2_DOWNLOAD_DIR" /var/log/aria2 /var/lib/aria2
  chmod 700 "$ARIA2_CONF_DIR"
  chmod 600 "$ARIA2_CONF"

  render_template "${SCRIPT_DIR}/config/systemd/aria2.service" "$ARIA2_SERVICE_PATH" \
    ARIA2_CONF ARIA2_USER ARIA2_GROUP ARIA2_DOWNLOAD_DIR ARIA2_CONF_DIR
  chmod 644 "$ARIA2_SERVICE_PATH"

  systemctl daemon-reload
  systemctl enable aria2.service >/dev/null 2>&1
  systemctl restart aria2.service

  if ! systemctl is-active --quiet aria2.service; then
    journalctl -u aria2.service -n 30 --no-pager || true
    die "aria2.service failed to start."
  fi

  write_secret aria2_rpc_secret "$RPC_SECRET"
  log "aria2 running as ${ARIA2_USER} (BitTorrent: $([[ "$ARIA2_ENABLE_BT" == "true" ]] && echo on || echo off)); downloads: ${ARIA2_DOWNLOAD_DIR}"
}

install_aria2_component "$@"
