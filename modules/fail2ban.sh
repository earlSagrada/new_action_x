#!/usr/bin/env bash
set -euo pipefail

MODULE_DIR="$(cd "$(dirname "$0")" && pwd)"
SCRIPT_DIR="$(cd "$MODULE_DIR/.." && pwd)"
source "$SCRIPT_DIR/modules/common.sh"

# Notes on what is deliberately NOT here:
# - No Xray/REALITY jail: REALITY forwards unauthenticated probes to the real website,
#   so banning "probers" would only make the server look unusual (and Xray logs to a
#   file, not the journal, so the old jail never matched anything).
# - No "ban on any 404" rule: that banned normal visitors for 10 days.

install_fail2ban_protection() {
  log "Configuring fail2ban (sshd, web scanners, repeat offenders)..."
  apt_install fail2ban python3-systemd

  # Remove the jails shipped by older releases.
  rm -f /etc/fail2ban/filter.d/xray-reality.conf /etc/fail2ban/jail.d/xray-reality.conf \
        /etc/fail2ban/filter.d/nginx-hard.conf  /etc/fail2ban/jail.d/nginx-hard.conf

  local ports
  ports="$(ssh_ports | paste -sd, -)"

  cat > /etc/fail2ban/filter.d/nginx-probe.conf <<'EOF'
[Definition]
# Requests that only vulnerability scanners make.
failregex = ^<HOST> - \S+ \[[^\]]*\] "(?:GET|POST|HEAD|PUT|DELETE) /+(?:\.env|\.git/|\.aws/|wp-login\.php|wp-admin|xmlrpc\.php|phpmyadmin|pma/|myadmin|cgi-bin/|boaform|vendor/phpunit|HNAP1|actuator|solr/|owa/|\.DS_Store|server-status)[^"]*" \d{3}
            ^<HOST> - \S+ \[[^\]]*\] "[^"]*\\x[0-9a-fA-F]{2}[^"]*" 400
ignoreregex =
EOF

  cat > /etc/fail2ban/jail.d/new-action-x.conf <<EOF
# Managed by new_action_x
[DEFAULT]
ignoreip = 127.0.0.1/8 ::1
bantime  = 1h
findtime = 10m
maxretry = 5

[sshd]
enabled  = true
port     = ${ports}
backend  = systemd
journalmatch = _SYSTEMD_UNIT=sshd.service + _SYSTEMD_UNIT=ssh.service + _COMM=sshd + _COMM=sshd-session
maxretry = 5
bantime  = 1d

[nginx-probe]
enabled  = true
filter   = nginx-probe
port     = http,https
logpath  = /var/log/nginx/access.log
maxretry = 3
bantime  = 1d

[recidive]
enabled  = true
bantime  = 1w
findtime = 1d
maxretry = 3
EOF

  touch /var/log/nginx/access.log 2>/dev/null || true
  if ! fail2ban-client -t >/dev/null 2>&1; then
    fail2ban-client -t 2>&1 | tail -n 20 || true
    record_warning "fail2ban configuration test failed; fail2ban was left unchanged."
    return 0
  fi
  systemctl enable fail2ban >/dev/null 2>&1
  systemctl restart fail2ban
  sleep 1
  if systemctl is-active --quiet fail2ban; then
    log "fail2ban active: sshd (5 tries -> 1d), nginx-probe (3 -> 1d), recidive (3 bans/day -> 1w)."
  else
    journalctl -u fail2ban -n 30 --no-pager || true
    record_warning "fail2ban failed to start (see 'journalctl -u fail2ban')."
  fi
}

install_fail2ban_protection "$@"
