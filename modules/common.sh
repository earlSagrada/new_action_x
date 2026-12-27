#!/usr/bin/env bash
# shellcheck disable=SC2034,SC2015  # constants are used by the scripts that source this file
# Shared helpers for new_action_x. Sourced by install.sh, every module and xray-check.
set -euo pipefail

if [[ -z "${SCRIPT_DIR:-}" ]]; then
  SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fi

# Persistent state (root-only). Secrets never go into the git checkout.
STATE_DIR="${STATE_DIR:-/etc/new_action_x}"
SECRETS_DIR="$STATE_DIR/secrets"
STATE_FILE="$STATE_DIR/install.env"
CLIENT_INFO="$STATE_DIR/client.json"
WARN_FILE="$STATE_DIR/warnings"
LOG_DIR="/var/log/new_action_x"

MIN_XRAY_VERSION="26.10.31"   # first release with MPTCP disabled by default (kernel RCE mitigation)
REALITY_BACKEND="127.0.0.1:8443"

# Fallback lines (clients switch automatically when the REALITY line is blocked):
#   XHTTP over real TLS via nginx (directly, and through Cloudflare on cdn.<domain>)
#   and Hysteria2 (QUIC) on its own UDP port.
XHTTP_BACKEND="127.0.0.1:10443"
HY2_PORT="${HY2_PORT:-2443}"
SUB_DIR="/var/lib/new_action_x/sub"
XRAY_TLS_DIR="/usr/local/etc/xray/tls"

log()  { echo -e "\033[32m[*]\033[0m $*"; }
warn() { echo -e "\033[33m[!]\033[0m $*"; }
err()  { echo -e "\033[31m[x]\033[0m $*" >&2; }
die()  { err "$*"; exit 1; }

ensure_state_dir() {
  install -d -m 700 "$STATE_DIR" "$SECRETS_DIR"
}

# Warnings are collected so the final summary can show them in one place.
record_warning() {
  ensure_state_dir
  printf '%s\n' "$*" >> "$WARN_FILE"
  warn "$*"
}

write_secret() {
  local name="$1" value="$2"
  ensure_state_dir
  (umask 077; printf '%s\n' "$value" > "$SECRETS_DIR/$name")
}

read_secret() {
  local f="$SECRETS_DIR/$1"
  [[ -f "$f" ]] && head -n1 "$f" || true
}

# Secrets shared by nginx.sh (locations) and xray.sh (inbounds + client configs).
# Generated once, then kept across updates.
ensure_fallback_secrets() {
  FB_XHTTP_PATH="$(read_secret fallback_xhttp_path)"
  if [[ -z "$FB_XHTTP_PATH" ]]; then
    FB_XHTTP_PATH="/$(openssl rand -hex 8)"
    write_secret fallback_xhttp_path "$FB_XHTTP_PATH"
  fi
  HY2_PASSWORD="$(read_secret hysteria2_password)"
  if [[ -z "$HY2_PASSWORD" ]]; then
    HY2_PASSWORD="$(random_alnum 32)"
    write_secret hysteria2_password "$HY2_PASSWORD"
  fi
  SUB_TOKEN="$(read_secret subscription_token)"
  if [[ -z "$SUB_TOKEN" ]]; then
    SUB_TOKEN="$(random_alnum 32)"
    write_secret subscription_token "$SUB_TOKEN"
  fi
  export FB_XHTTP_PATH HY2_PASSWORD SUB_TOKEN
}

random_alnum() {
  local len="${1:-24}" out=""
  while (( ${#out} < len )); do
    out+="$(openssl rand -base64 48 | tr -dc 'A-Za-z0-9')"
  done
  printf '%s' "${out:0:len}"
}

# version_ge 26.11.9 26.10.31 -> true
version_ge() {
  [[ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n1)" == "$2" ]]
}

# Installs only the packages that are missing. Never prompts (needrestart, debconf).
apt_install() {
  export DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=a NEEDRESTART_SUSPEND=1
  local missing=() p
  for p in "$@"; do
    dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -q "install ok installed" || missing+=("$p")
  done
  (( ${#missing[@]} == 0 )) && return 0
  local stamp=/run/new_action_x.apt-updated
  if [[ ! -f "$stamp" || -n "$(find "$stamp" -mmin +60 2>/dev/null)" ]]; then
    apt-get update -q >/dev/null
    touch "$stamp"
  fi
  log "Installing packages: ${missing[*]}"
  apt-get install -y -q -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold "${missing[@]}" >/dev/null
}

# All TCP ports sshd listens on (so the firewall never locks the admin out).
# Combines sshd -T (Port + ListenAddress), Ubuntu's ssh.socket and live listeners,
# because sudo strips SSH_CONNECTION and socket activation hides the real port.
ssh_ports() {
  local ports=""
  if command -v sshd >/dev/null 2>&1; then
    ports+="$(sshd -T 2>/dev/null | awk '$1=="port"{print $2}' || true)"$'\n'
    ports+="$(sshd -T 2>/dev/null | awk '$1=="listenaddress"{print $2}' | sed -nE 's/.*:([0-9]+)$/\1/p' || true)"$'\n'
  fi
  ports+="$(systemctl show -p Listen --value ssh.socket 2>/dev/null | grep -oE ':[0-9]+ \(Stream\)' | tr -dc '0-9\n' || true)"$'\n'
  ports+="$(ss -Htlnp 2>/dev/null | awk '/"sshd/{print $4}' | sed -nE 's/.*:([0-9]+)$/\1/p' || true)"$'\n'
  if [[ -n "${SSH_CONNECTION:-}" ]]; then
    ports+="$(awk '{print $4}' <<<"$SSH_CONNECTION")"$'\n'
  fi
  ports="$(printf '%s\n' "$ports" | grep -E '^[0-9]+$' | sort -un || true)"
  [[ -n "$ports" ]] || ports="22"
  printf '%s\n' "$ports"
}

# Home directory of the account the admin actually logs in with.
login_home() {
  if [[ -n "${SUDO_USER:-}" && "$SUDO_USER" != "root" ]]; then
    getent passwd "$SUDO_USER" | cut -d: -f6
  else
    echo /root
  fi
}

# True when the login account (sudo user, else root) has an SSH public key installed.
has_authorized_keys() {
  local f
  f="$(login_home)/.ssh/authorized_keys"
  [[ -s "$f" ]] && grep -qE '^(ssh-|ecdsa-|sk-)' "$f"
}

public_ipv4() {
  local url ip
  for url in https://api.ipify.org https://ipv4.icanhazip.com https://ifconfig.me/ip; do
    ip="$(curl -4 -fsS --max-time 6 "$url" 2>/dev/null | tr -d '[:space:]' || true)"
    if [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
      printf '%s' "$ip"; return 0
    fi
  done
  return 1
}

save_state() {
  ensure_state_dir
  {
    printf 'DOMAIN=%q\n' "${DOMAIN:-}"
    printf 'EMAIL=%q\n' "${EMAIL:-}"
    printf 'PROFILE=%q\n' "${PROFILE:-full}"
    printf 'PROTOCOL=%q\n' "${PROTOCOL:-vision}"
    printf 'SECURITY_LEVEL=%q\n' "${SECURITY_LEVEL:-standard}"
    printf 'VAULT_ORIGIN=%q\n' "${VAULT_ORIGIN:-}"
  } > "$STATE_FILE"
  chmod 600 "$STATE_FILE"
}

# Loads saved values without overriding anything already set by flags/env.
load_state() {
  [[ -f "$STATE_FILE" ]] || return 0
  local line key val
  while IFS= read -r line; do
    [[ "$line" =~ ^([A-Z_]+)=(.*)$ ]] || continue
    key="${BASH_REMATCH[1]}"
    case "$key" in DOMAIN|EMAIL|PROFILE|PROTOCOL|SECURITY_LEVEL|VAULT_ORIGIN) ;; *) continue ;; esac
    if [[ -z "${!key:-}" ]]; then
      eval "val=${BASH_REMATCH[2]}"
      printf -v "$key" '%s' "$val"
      export "${key?}"
    fi
  done < "$STATE_FILE"
}

# Simple template renderer:
#   render_template template_path dest_path VAR1 VAR2 ...
# Replaces {{VAR}} with the value of $VAR. Variables are substituted in the given
# order, so a block variable listed first may itself contain later {{VARS}}.
render_template() {
  local template="$1"
  local dest="$2"
  shift 2
  local vars=("$@")

  [[ -f "$template" ]] || die "Template not found: $template"

  local content
  content="$(<"$template")"

  for var in "${vars[@]}"; do
    local value="${!var-}"
    content="${content//\{\{$var\}\}/$value}"
  done

  printf '%s\n' "$content" > "$dest"
}