#!/usr/bin/env bash
# Base OS hardening: kernel sysctls, time sync, automatic security updates, firewall, SSH.
set -euo pipefail

MODULE_DIR="$(cd "$(dirname "$0")" && pwd)"
SCRIPT_DIR="$(cd "$MODULE_DIR/.." && pwd)"
source "$SCRIPT_DIR/modules/common.sh"

ENABLE_FIREWALL="${ENABLE_FIREWALL:-true}"
SSH_KEYS_ONLY="${SSH_KEYS_ONLY:-false}"

apply_sysctl() {
  local f=/etc/sysctl.d/99-new-action-x.conf
  {
    echo "# Managed by new_action_x"
    echo "net.core.default_qdisc = fq"
    echo "net.ipv4.tcp_congestion_control = bbr"
    echo "net.ipv4.tcp_syncookies = 1"
    echo "net.ipv4.conf.all.accept_redirects = 0"
    echo "net.ipv4.conf.default.accept_redirects = 0"
    echo "net.ipv4.conf.all.send_redirects = 0"
    echo "net.ipv4.conf.all.accept_source_route = 0"
    # Oct 2026 kernel TCP race (remote root, easiest via MPTCP listeners / request migration).
    if [[ -e /proc/sys/net/mptcp/enabled ]]; then echo "net.mptcp.enabled = 0"; fi
    if [[ -e /proc/sys/net/ipv4/tcp_migrate_req ]]; then echo "net.ipv4.tcp_migrate_req = 0"; fi
  } > "$f"
  chmod 644 "$f"
  modprobe tcp_bbr 2>/dev/null || true
  sysctl -q -p "$f" >/dev/null 2>&1 || record_warning "Some sysctl settings could not be applied (container/VPS kernel restrictions?)."
  log "Kernel: BBR on, MPTCP off, ICMP redirects off."
}

enable_time_sync() {
  timedatectl set-ntp true >/dev/null 2>&1 || true
}

enable_auto_updates() {
  apt_install unattended-upgrades
  cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF
  log "Applying pending security updates (this can take a few minutes)..."
  unattended-upgrade >/dev/null 2>&1 || record_warning "unattended-upgrade reported errors; run 'apt-get upgrade' manually."
  log "Automatic security updates enabled."
}

remove_legacy_rules() {
  # Old releases opened 8500 (XHTTP) and 8443 (fallback) via ufw and raw iptables.
  local p proto
  for p in 8500 8443; do
    for proto in tcp udp; do
      if command -v ufw >/dev/null 2>&1; then
        ufw --force delete allow "$p/$proto" >/dev/null 2>&1 || true
      fi
      if command -v iptables >/dev/null 2>&1; then
        while iptables -D INPUT -p "$proto" --dport "$p" -j ACCEPT 2>/dev/null; do :; done
      fi
    done
  done
}

setup_firewall() {
  remove_legacy_rules
  if [[ "$ENABLE_FIREWALL" != "true" ]]; then
    record_warning "Firewall setup skipped (ENABLE_FIREWALL=false)."
    return 0
  fi
  apt_install ufw
  local p
  for p in $(ssh_ports); do
    ufw allow "$p/tcp" comment 'ssh' >/dev/null
  done
  ufw allow 80/tcp  comment 'http (ACME + redirect)' >/dev/null
  ufw allow 443/tcp comment 'xray reality / https' >/dev/null
  ufw allow 443/udp comment 'http3' >/dev/null
  ufw allow "$HY2_PORT/udp" comment 'hysteria2 (fallback line)' >/dev/null
  ufw default deny incoming >/dev/null
  ufw default allow outgoing >/dev/null
  ufw --force enable >/dev/null
  log "Firewall active: allow SSH ($(ssh_ports | tr '\n' ' ')), 80/tcp, 443/tcp, 443/udp, $HY2_PORT/udp; deny everything else."
}

harden_ssh() {
  [[ "$SSH_KEYS_ONLY" == "true" ]] || return 0
  if ! has_authorized_keys; then
    record_warning "SSH key-only login NOT enabled: no authorized_keys found (would lock you out)."
    return 0
  fi
  if ! grep -qiE '^\s*Include\s+/etc/ssh/sshd_config.d/' /etc/ssh/sshd_config; then
    record_warning "SSH key-only login NOT enabled: sshd_config has no sshd_config.d Include."
    return 0
  fi
  # sshd keeps the FIRST value it reads and drop-ins load in name order, so use 00-
  # to beat cloud-image files such as Vultr's 01-permitrootlogin.conf.
  local f=/etc/ssh/sshd_config.d/00-new-action-x.conf
  rm -f /etc/ssh/sshd_config.d/10-new-action-x.conf "$f"
  local root_login
  root_login="$(sshd -T 2>/dev/null | awk '$1=="permitrootlogin"{print $2}' || true)"
  {
    echo "# Managed by new_action_x: key-only authentication."
    echo "PasswordAuthentication no"
    echo "KbdInteractiveAuthentication no"
    echo "PermitEmptyPasswords no"
    echo "MaxAuthTries 4"
    # Only tighten root login when it is fully open; never loosen "PermitRootLogin no".
    if [[ "$root_login" == "yes" ]]; then
      echo "PermitRootLogin prohibit-password"
    fi
  } > "$f"
  chmod 644 "$f"
  if ! sshd -t 2>/dev/null; then
    rm -f "$f"
    record_warning "SSH hardening reverted: sshd -t rejected the config."
    return 0
  fi
  systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null || true

  # Verify the effective values. Directives in sshd_config ABOVE its Include line (some
  # cloud images put "PermitRootLogin yes" there) still win, so patch those in place.
  local eff
  eff="$(sshd -T 2>/dev/null || true)"
  if grep -qx 'permitrootlogin yes' <<<"$eff" || ! grep -qx 'passwordauthentication no' <<<"$eff"; then
    cp -a /etc/ssh/sshd_config /etc/ssh/sshd_config.new-action-x.bak
    sed -i -E -e 's/^([[:space:]]*)PermitRootLogin[[:space:]]+yes([[:space:]]*(#.*)?)$/\1PermitRootLogin prohibit-password\2/I' \
              -e 's/^([[:space:]]*)PasswordAuthentication[[:space:]]+yes([[:space:]]*(#.*)?)$/\1PasswordAuthentication no\2/I' \
              /etc/ssh/sshd_config
    if sshd -t 2>/dev/null; then
      systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null || true
      log "Patched 'yes' overrides in /etc/ssh/sshd_config (backup: sshd_config.new-action-x.bak)."
    else
      mv /etc/ssh/sshd_config.new-action-x.bak /etc/ssh/sshd_config
    fi
    eff="$(sshd -T 2>/dev/null || true)"
  fi
  if grep -qx 'permitrootlogin yes' <<<"$eff" || ! grep -qx 'passwordauthentication no' <<<"$eff"; then
    record_warning "SSH still allows: $(grep -E '^(permitrootlogin|passwordauthentication) ' <<<"$eff" | tr '\n' ' ')- check /etc/ssh/sshd_config and sshd_config.d/."
  else
    log "SSH: password login disabled (keys only); root login $(awk '$1=="permitrootlogin"{print $2}' <<<"$eff")."
  fi
}

main() {
  apt_install curl ca-certificates openssl jq
  apply_sysctl
  enable_time_sync
  enable_auto_updates
  setup_firewall
  harden_ssh
}

main "$@"
