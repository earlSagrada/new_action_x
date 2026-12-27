#!/usr/bin/env bash
set -euo pipefail

# ============================================
# NEW_ACTION_X One-Click Installer
# Repo: https://github.com/earlSagrada/new_action_x
# ============================================

REPO_URL="https://github.com/earlSagrada/new_action_x.git"
WORK_DIR="/opt/new_action_x"
INTERNAL_FLAG="--internal-run"

CURRENT_DIR="$(cd "$(dirname "$0")" && pwd)"

# ------------- Stage 1: bootstrap (clone/update repo, then re-exec from it) -----
if [[ "${1:-}" != "$INTERNAL_FLAG" || "$CURRENT_DIR" != "$WORK_DIR" ]]; then
  if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    echo "[x] Please run as root:  sudo bash $0" >&2
    exit 1
  fi
  if ! command -v git >/dev/null 2>&1; then
    echo "[*] Installing git..."
    DEBIAN_FRONTEND=noninteractive apt-get update -q >/dev/null
    DEBIAN_FRONTEND=noninteractive apt-get install -y -q git >/dev/null
  fi
  if [[ ! -d "$WORK_DIR/.git" ]]; then
    echo "[*] Downloading NEW_ACTION_X to $WORK_DIR ..."
    git clone -q "$REPO_URL" "$WORK_DIR"
  elif [[ -n "$(git -C "$WORK_DIR" status --porcelain --untracked-files=no)" ]]; then
    echo "[!] Local changes in $WORK_DIR - not updating the scripts (git stash to update)."
  else
    branch="$(git -C "$WORK_DIR" rev-parse --abbrev-ref HEAD 2>/dev/null || echo main)"
    echo "[*] Updating scripts in $WORK_DIR (branch $branch) ..."
    git -C "$WORK_DIR" fetch -q origin && git -C "$WORK_DIR" reset -q --hard "origin/$branch" \
      || echo "[!] Could not update from GitHub; using the local copy."
  fi
  [[ "${1:-}" == "$INTERNAL_FLAG" ]] && shift
  exec bash "$WORK_DIR/install.sh" "$INTERNAL_FLAG" "$@"
fi
shift

# ------------- Stage 2: installer -----------------------------------------------
SCRIPT_DIR="$WORK_DIR"
MODULE_DIR="$WORK_DIR/modules"
source "$MODULE_DIR/common.sh"
source "$MODULE_DIR/ui.sh"
source "$MODULE_DIR/preflight.sh"

[[ "${EUID:-$(id -u)}" -eq 0 ]] || die "This script must be run as root."

MODE=""
ASSUME_YES=false
FORCE=false
PROTOCOL_FLAG=""
SECURITY_FLAG=""
SSH_KEYS_ONLY=""
ENABLE_FIREWALL="${ENABLE_FIREWALL:-true}"
VAULT_ORIGIN_FLAG=""
LOG_FILE=""

usage() {
  cat <<EOF
Usage: sudo bash install.sh [MODE] [OPTIONS]

Without arguments an interactive menu opens (arrow keys + Enter).

Modes:
  --full              Website + Aria2/AriaNg + FileBrowser + Xray (new keys)
  --xray              Xray REALITY + minimal decoy website only (new keys)
  --update            Update/repair everything, keep keys and passwords
  --update-no-xray    Update everything except Xray
  --rotate-keys       New Xray UUID/keys (every client must re-import)
  --show              Show the client link + QR code
  --check             Run the health check (xray-check)
  --show-rpc-token    Print the Aria2 RPC secret
  --reset-fb-password Generate a new FileBrowser admin password
  --set-uk-exit       Route ITVX and YouTube through a UK residential HTTP proxy; reads
                      host:port:user:pass from stdin (both distrust datacenter IPs)
  --clear-uk-exit     Remove that proxy; all traffic leaves directly again

Options:
  --domain NAME       Domain pointing to this server (DNS only / grey cloud)
  --email ADDR        Let's Encrypt expiry notices (optional)
  --protocol P        vision (default, recommended) | xhttp
  --paranoid          + post-quantum authentication: VLESS ML-KEM-768 encryption + ML-DSA-65 REALITY signatures
  --standard          Hybrid post-quantum TLS only (default)
  --ssh-keys-only     Disable SSH password login (only if a key is installed)
  --no-firewall       Do not configure ufw
  --vault-origin URL  Allow the Vault web app (web/, e.g. https://x.vercel.app) to upload
                      to FileBrowser directly (CORS on file.<domain>/api/tus/). "none" removes it
  --yes               Non-interactive: accept defaults, no questions
  --force             Continue even if preflight checks fail
  -h, --help          Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --full)              MODE="full"; shift ;;
    --xray)              MODE="xray"; shift ;;
    --update)            MODE="update"; shift ;;
    --update-no-xray)    MODE="update-no-xray"; shift ;;
    --rotate-keys)       MODE="rotate-keys"; shift ;;
    --show)              MODE="show"; shift ;;
    --check)             MODE="check"; shift ;;
    --show-rpc-token)    MODE="show-rpc-token"; shift ;;
    --reset-fb-password) MODE="reset-fb-password"; shift ;;
    --set-uk-exit)       MODE="set-uk-exit"; shift ;;
    --clear-uk-exit)     MODE="clear-uk-exit"; shift ;;
    --domain)            DOMAIN="${2:-}"; shift 2 ;;
    --email)             EMAIL="${2:-}"; shift 2 ;;
    --protocol)          PROTOCOL_FLAG="${2:-}"; shift 2 ;;
    --paranoid)          SECURITY_FLAG="paranoid"; shift ;;
    --standard)          SECURITY_FLAG="standard"; shift ;;
    --ssh-keys-only)     SSH_KEYS_ONLY="true"; shift ;;
    --no-firewall)       ENABLE_FIREWALL="false"; shift ;;
    --vault-origin)      VAULT_ORIGIN_FLAG="${2:-}"; shift 2 ;;
    --yes|-y)            ASSUME_YES=true; shift ;;
    --force)             FORCE=true; shift ;;
    -h|--help)           usage; exit 0 ;;
    *) err "Unknown argument: $1"; usage; exit 1 ;;
  esac
done

INTERACTIVE=true
if $ASSUME_YES || [[ ! -t 0 || ! -t 1 ]]; then INTERACTIVE=false; fi
$INTERACTIVE && ui_init

case "${PROTOCOL_FLAG:-vision}" in vision|xhttp|tcp) ;; *) die "--protocol must be vision or xhttp" ;; esac
[[ "$PROTOCOL_FLAG" == "tcp" ]] && PROTOCOL_FLAG="vision"

load_state

# The flag wins over the saved value; "none" removes a saved origin.
if [[ -n "$VAULT_ORIGIN_FLAG" ]]; then
  if [[ "${VAULT_ORIGIN_FLAG,,}" == "none" ]]; then
    VAULT_ORIGIN=""
  else
    VAULT_ORIGIN="${VAULT_ORIGIN_FLAG,,}"
    VAULT_ORIGIN="${VAULT_ORIGIN%/}"
    [[ "$VAULT_ORIGIN" =~ ^https://[a-z0-9]([a-z0-9.-]*[a-z0-9])?(:[0-9]{1,5})?$ ]] \
      || die "--vault-origin must look like https://name.vercel.app (no path)."
  fi
fi
cancelled() {
  echo "Cancelled - nothing was changed."
  exit 0
}

# ------------- Wizard ------------------------------------------------------------
ask_mode() {
  local def="full"
  [[ -f "$STATE_FILE" ]] && def="update"
  MODE="$(ui_menu "Main menu" "What would you like to do?" "$def" \
    full     "Install everything (website, Aria2, FileBrowser, Xray)" \
    xray     "Install the proxy only (Xray REALITY + decoy site)" \
    update   "Update / repair (keeps keys and passwords)" \
    show     "Show my connection link + QR code" \
    check    "Run health check" \
    rotate   "Rotate Xray keys (clients must re-import)" \
    rpc      "Show Aria2 RPC secret" \
    fbpw     "Reset FileBrowser admin password" \
    quit     "Exit")" || cancelled
  case "$MODE" in
    rotate) MODE="rotate-keys" ;;
    rpc)    MODE="show-rpc-token" ;;
    fbpw)   MODE="reset-fb-password" ;;
    quit)   cancelled ;;
  esac
}

ask_domain() {
  local file_hint=""
  [[ "$PROFILE" == "full" ]] && file_hint=$'\n'"Also create file.<domain> (for FileBrowser) the same way."
  while true; do
    DOMAIN="$(ui_input "Domain" "Domain whose A record points to this server.
In Cloudflare it must be 'DNS only' (grey cloud).${file_hint}

Example: example.com" "${DOMAIN:-}")" || cancelled
    DOMAIN="${DOMAIN,,}"; DOMAIN="${DOMAIN#http://}"; DOMAIN="${DOMAIN#https://}"
    DOMAIN="${DOMAIN%%/*}"; DOMAIN="${DOMAIN//[[:space:]]/}"
    valid_domain "$DOMAIN" && break
    ui_msg "Invalid domain" "'$DOMAIN' is not a valid domain name. Please try again."
  done
}

ask_email() {
  while true; do
    EMAIL="$(ui_input "Email (optional)" "Let's Encrypt can email you before the certificate expires.
Leave empty to skip." "${EMAIL:-}")" || cancelled
    EMAIL="${EMAIL//[[:space:]]/}"
    valid_email "$EMAIL" && break
    ui_msg "Invalid email" "'$EMAIL' does not look like an email address."
  done
}

ask_protocol() {
  PROTOCOL="$(ui_menu "Proxy transport" "Both run on TCP 443 behind REALITY and look like your own HTTPS site." \
    "${PROTOCOL:-vision}" \
    vision "Vision  - recommended: fastest, most mature, every client" \
    xhttp  "XHTTP   - newer transport, different traffic shape")" || cancelled
}

ask_security() {
  SECURITY_LEVEL="$(ui_menu "Encryption level" "Standard already uses hybrid post-quantum key exchange
(X25519 + ML-KEM-768), but server authentication is X25519 only.
Paranoid adds post-quantum authentication (recommended since the Dec 2026
NSA advisory against 256-bit elliptic curves)." \
    "${SECURITY_LEVEL:-standard}" \
    standard "Standard - hybrid PQ TLS; works with every modern client" \
    paranoid "Paranoid - + ML-KEM-768 VLESS encryption/auth + ML-DSA-65 (new clients, no QR)")" || cancelled
}

ask_ssh() {
  if has_authorized_keys; then
    if ui_yesno "SSH login" "An SSH key is installed on this server.

Disable password logins for SSH (keys only)? This blocks password
brute-forcing completely. Make sure you can log in with your key!" yes; then
      SSH_KEYS_ONLY=true
    else
      SSH_KEYS_ONLY=false
    fi
  else
    SSH_KEYS_ONLY=false
  fi
}

do_preflight() {
  $INTERACTIVE && ui_info "Checking DNS, ports and system... (a few seconds)"
  apt_install curl jq ca-certificates iproute2 openssl >/dev/null 2>&1 || true
  run_preflight "$PROFILE" "$DOMAIN"
  PF_TEXT="$(preflight_report)"
  if (( ${#PF_ERR[@]} > 0 )); then
    if $FORCE; then
      warn "Preflight problems ignored (--force):"; printf '%s\n' "$PF_TEXT"
    elif $INTERACTIVE; then
      ui_yesno "Preflight found problems" "$PF_TEXT

Fix the FAIL items (DNS changes can take a few minutes), then run again.
Continue anyway?" no || cancelled
    else
      printf '%s\n' "$PF_TEXT"
      die "Preflight failed. Fix the problems above or pass --force."
    fi
  fi
}

describe_plan() {
  local prof="Proxy only (Xray + decoy website)"
  [[ "$PROFILE" == "full" ]] && prof="Everything (website, Aria2/AriaNg, FileBrowser, Xray)"
  local names="$DOMAIN"
  [[ "$PROFILE" == "full" ]] && names+=" + file.$DOMAIN"
  local sec="Standard (hybrid post-quantum TLS)"
  [[ "$SECURITY_LEVEL" == "paranoid" ]] && sec="Paranoid (+ ML-KEM-768 VLESS encryption/auth, ML-DSA-65)"
  local ssh="unchanged"
  [[ "${SSH_KEYS_ONLY:-false}" == "true" ]] && ssh="keys only (password login off)"
  local vault=""
  [[ "$PROFILE" == "full" ]] && vault=$'\n'"Vault:     ${VAULT_ORIGIN:-not configured (--vault-origin https://<app>.vercel.app)}"
  cat <<EOF
Action:    $1
Install:   $prof
Domain:    $names
Proxy:     VLESS + REALITY + ${PROTOCOL^} on TCP 443
Security:  $sec
SSH:       $ssh
Firewall:  $([[ "$ENABLE_FIREWALL" == "true" ]] && echo "allow SSH, 80, 443/tcp, 443/udp; deny the rest" || echo "not managed")${vault}

Checks:
${PF_TEXT:-  (skipped)}
EOF
}

confirm_plan() {
  local plan
  plan="$(describe_plan "$1")"
  if $INTERACTIVE; then
    ui_yesno "Ready" "$plan
Takes about 3-8 minutes. You do not need to watch: a summary with your
link + QR code is printed at the end and saved under $STATE_DIR." yes || cancelled
  else
    printf '%s\n\n' "$plan"
  fi
}

# Collects every answer up front so the run itself is unattended.
collect_install_inputs() {
  local action="$1"
  if [[ -z "${DOMAIN:-}" ]]; then
    $INTERACTIVE || die "--domain is required in non-interactive mode."
    ask_domain
  elif ! valid_domain "$DOMAIN"; then
    die "Invalid domain: $DOMAIN"
  fi
  if $INTERACTIVE && [[ "$action" == "install" && -z "${EMAIL:-}" ]]; then ask_email; fi
  valid_email "${EMAIL:-}" || die "Invalid email: $EMAIL"

  if [[ -n "$PROTOCOL_FLAG" ]]; then PROTOCOL="$PROTOCOL_FLAG"
  elif $INTERACTIVE && [[ "$action" == "install" ]]; then ask_protocol
  fi
  if [[ -n "$SECURITY_FLAG" ]]; then SECURITY_LEVEL="$SECURITY_FLAG"
  elif $INTERACTIVE && [[ "$action" == "install" ]]; then ask_security
  fi
  PROTOCOL="${PROTOCOL:-vision}"
  SECURITY_LEVEL="${SECURITY_LEVEL:-standard}"

  if [[ -z "$SSH_KEYS_ONLY" ]]; then
    if $INTERACTIVE && [[ "$action" == "install" ]]; then ask_ssh; else SSH_KEYS_ONLY=false; fi
  fi
  export DOMAIN EMAIL PROFILE PROTOCOL SECURITY_LEVEL SSH_KEYS_ONLY ENABLE_FIREWALL VAULT_ORIGIN
}

# ------------- Execution ---------------------------------------------------------
start_logging() {
  install -d -m 700 "$LOG_DIR"
  LOG_FILE="$LOG_DIR/install_$(date +%Y%m%d_%H%M%S).log"
  (umask 077; : > "$LOG_FILE")
  ensure_state_dir
  : > "$WARN_FILE"
  # fd 3 = the real terminal: secrets in the final summary are shown there only,
  # never written to the log file.
  exec 3>&1
  exec > >(tee -a "$LOG_FILE") 2>&1
  log "Log file: $LOG_FILE"
}

STEP_I=0
STEP_N=0
step() {
  local title="$1"; shift
  STEP_I=$((STEP_I + 1))
  printf '\n\033[1;36m==> [%d/%d] %s\033[0m\n' "$STEP_I" "$STEP_N" "$title"
  if ! "$@"; then
    printf '\n\033[1;31mStep "%s" failed.\033[0m\n' "$title"
    echo "Log: $LOG_FILE"
    echo "After fixing the cause, re-run:  sudo bash $WORK_DIR/install.sh --update"
    exit 1
  fi
}

module() { bash "$MODULE_DIR/$1" "${@:2}"; }

install_tools() {
  install -m 755 "$WORK_DIR/bin/xray-check.sh" /usr/local/bin/xray-check
  printf '#!/bin/sh\nexec bash %s/install.sh "$@"\n' "$WORK_DIR" > /usr/local/bin/new-action-x
  chmod 755 /usr/local/bin/new-action-x
  SELFTEST="FAILED (run: sudo xray-check)"
  if /usr/local/bin/xray-check --quiet; then SELFTEST="PASSED"; fi
  log "Self-test: $SELFTEST"
}

run_install() {
  local xray_mode="$1" with_xray="${2:-true}"
  STEP_N=4
  [[ "$PROFILE" == "full" ]] && STEP_N=$((STEP_N + 3))
  [[ "$with_xray" == "true" ]] && STEP_N=$((STEP_N + 1))

  step "System hardening (kernel, updates, firewall, SSH)" module system.sh
  step "nginx + Let's Encrypt certificate" module nginx.sh
  if [[ "$PROFILE" == "full" ]]; then
    step "Aria2 download service" module aria2.sh
    step "AriaNg web UI" module ariang.sh
    step "FileBrowser" module filebrowser.sh
  fi
  step "fail2ban" module fail2ban.sh
  if [[ "$with_xray" == "true" ]]; then
    if [[ "$xray_mode" == "new" ]]; then
      step "Xray VLESS + REALITY (new keys)" module xray.sh
    else
      step "Xray VLESS + REALITY (keeping keys)" module xray.sh --update
    fi
  fi
  save_state
  step "Health check" install_tools
}

# ------------- Summary -----------------------------------------------------------
final_summary() {
  local fb_pw rpc
  fb_pw="$(read_secret filebrowser_admin_password)"
  rpc="$(read_secret aria2_rpc_secret)"
  {
    echo
    echo "=================================================================="
    echo "  NEW_ACTION_X is ready"
    echo "=================================================================="
    bash "$MODULE_DIR/xray.sh" --show 2>/dev/null || echo "  (no proxy link - Xray not installed)"
    echo "Website:      https://$DOMAIN/"
    if [[ "$PROFILE" == "full" ]]; then
      echo
      echo "AriaNg:       https://$DOMAIN/ariang/"
      echo "  AriaNg Settings > RPC:  host $DOMAIN  port 443 (NOT 6800)  protocol HTTPS"
      echo "                          path /jsonrpc  secret ${rpc:-<sudo new-action-x --show-rpc-token>}"
      echo "FileBrowser:  https://file.$DOMAIN/"
      if [[ -n "$fb_pw" ]]; then
        echo "  user: admin   password: $fb_pw"
      else
        echo "  existing password kept (reset: sudo new-action-x --reset-fb-password)"
      fi
      if [[ -n "${VAULT_ORIGIN:-}" ]]; then
        echo "Vault app:    $VAULT_ORIGIN  (direct uploads allowed; log in with the FileBrowser account)"
      fi
    fi
    echo
    echo "Self-test:    ${SELFTEST:-not run}"
    if [[ -s "$WARN_FILE" ]]; then
      echo
      echo "Warnings:"
      sed 's/^/  - /' "$WARN_FILE"
    fi
    echo
    echo "Next steps:"
    echo "  - Cloud firewall / security group: allow TCP 80, TCP 443, UDP 443, UDP $HY2_PORT and your SSH port."
    echo "    (Port 8500 from older versions is no longer used.)"
    [[ -f /var/run/reboot-required ]] && echo "  - Reboot to load the patched kernel:  sudo reboot"
    echo "  - Show link/QR again:   sudo new-action-x --show"
    echo "  - Health check:         sudo xray-check"
    echo
    echo "Saved (root only): $STATE_DIR   Log: $LOG_FILE"
    echo "=================================================================="
  } >&3
}

# ------------- Modes ---------------------------------------------------------------
detect_profile() {
  if [[ -z "${PROFILE:-}" ]]; then
    if systemctl list-unit-files aria2.service >/dev/null 2>&1 && [[ -f /etc/systemd/system/aria2.service ]]; then
      PROFILE="full"
    else
      PROFILE="xray"
    fi
  fi
}

do_install() {
  PROFILE="$1"
  collect_install_inputs install
  do_preflight
  confirm_plan "Fresh install (new Xray keys)"
  start_logging
  run_install new
  final_summary
}

do_update() {
  local with_xray="$1"
  detect_profile
  collect_install_inputs update
  do_preflight
  if [[ "$with_xray" != "true" ]]; then
    local target
    target="$(jq -r '.inbounds[0].streamSettings.realitySettings.target // .inbounds[0].streamSettings.realitySettings.dest // empty' \
              /usr/local/etc/xray/config.json 2>/dev/null || true)"
    [[ "$target" == "$REALITY_BACKEND" ]] \
      || die "Xray still uses the old layout (port 8500). Run --update once (it migrates Xray and keeps your keys)."
  fi
  confirm_plan "Update / repair (keys and passwords kept)"
  start_logging
  run_install keep "$with_xray"
  final_summary
}

do_rotate_keys() {
  [[ -n "${DOMAIN:-}" ]] || die "No existing install found."
  PROTOCOL="${PROTOCOL_FLAG:-${PROTOCOL:-vision}}"
  SECURITY_LEVEL="${SECURITY_FLAG:-${SECURITY_LEVEL:-standard}}"
  export DOMAIN PROTOCOL SECURITY_LEVEL
  if $INTERACTIVE; then
    ui_yesno "Rotate keys" "This creates a NEW UUID and REALITY key pair.
Every device must import the new link afterwards. Continue?" no || cancelled
  fi
  module xray.sh --regen-keys
  save_state
  module xray.sh --show
}

# The proxy credentials come from stdin so they never appear in the shell history or `ps`.
set_uk_exit() {
  [[ -n "${DOMAIN:-}" ]] || die "No existing install found."
  local line=""
  if [[ -t 0 ]]; then
    read -rsp "UK proxy (host:port:user:pass): " line; echo
  else
    IFS= read -r line || true
  fi
  line="${line//[$'\r\n\t ']/}"
  [[ "$line" =~ ^[A-Za-z0-9.-]+:[0-9]{1,5}:[^:]+:.+$ ]] || die "Expected host:port:user:pass."
  write_secret uk_exit_proxy "$line"
  export DOMAIN PROTOCOL SECURITY_LEVEL
  module xray.sh --update
  log "ITVX and YouTube now leave through the UK proxy ${line%%:*}; everything else is unchanged."
}

clear_uk_exit() {
  [[ -n "${DOMAIN:-}" ]] || die "No existing install found."
  rm -f "$SECRETS_DIR/uk_exit_proxy"
  export DOMAIN PROTOCOL SECURITY_LEVEL
  module xray.sh --update
  log "UK exit removed; all traffic leaves directly."
}

show_rpc_token() {
  local token
  token="$(read_secret aria2_rpc_secret)"
  [[ -n "$token" ]] || token="$(grep -E '^rpc-secret=' /etc/aria2/aria2.conf 2>/dev/null | sed 's/^rpc-secret=//' | head -n1 || true)"
  [[ -n "$token" ]] || die "No Aria2 RPC secret found (is aria2 installed?)."
  echo
  echo "Aria2 RPC secret: $token"
  echo
}

case "${MODE:-}" in
  "")
    $INTERACTIVE || { usage; exit 1; }
    ask_mode
    ;;
esac

case "$MODE" in
  full)              do_install full ;;
  xray)              do_install xray ;;
  update)            do_update true ;;
  update-no-xray)    do_update false ;;
  rotate-keys)       do_rotate_keys ;;
  set-uk-exit)       set_uk_exit ;;
  clear-uk-exit)     clear_uk_exit ;;
  show)              module xray.sh --show ;;
  check)
    if [[ -x /usr/local/bin/xray-check ]]; then /usr/local/bin/xray-check; else bash "$WORK_DIR/bin/xray-check.sh"; fi
    ;;
  show-rpc-token)    show_rpc_token ;;
  reset-fb-password)
    pw="$(module filebrowser.sh --reset-password)"
    echo; echo "New FileBrowser password for 'admin': $pw"; echo
    ;;
  *) usage; exit 1 ;;
esac
