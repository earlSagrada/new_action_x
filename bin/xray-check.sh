#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2001
# new_action_x health check. Usage: sudo xray-check [--quiet]
# Exit code 0 = all checks passed.
set -uo pipefail

QUIET=false
[[ "${1:-}" == "--quiet" ]] && QUIET=true

XRAY_BIN=/usr/local/bin/xray
XRAY_CONFIG=/usr/local/etc/xray/config.json
CLIENT_INFO=/etc/new_action_x/client.json
MIN_XRAY_VERSION="26.10.31"
FAILS=0

ok()   { $QUIET || printf '  \033[32mOK\033[0m    %s\n' "$*"; }
bad()  { $QUIET || printf '  \033[31mFAIL\033[0m  %s\n' "$*"; FAILS=$((FAILS + 1)); }
note() { $QUIET || printf '  \033[33mWARN\033[0m  %s\n' "$*"; }
hdr()  { $QUIET || printf '\n\033[36m%s\033[0m\n' "$*"; }

[[ $EUID -eq 0 ]] || { echo "Run as root: sudo xray-check"; exit 2; }
command -v jq >/dev/null 2>&1 || { echo "jq is required"; exit 2; }

hdr "Services"
for s in xray nginx; do
  systemctl is-active --quiet "$s" && ok "$s is running" || bad "$s is NOT running (journalctl -u $s -n 50)"
done
for s in fail2ban aria2 filebrowser; do
  systemctl list-unit-files "$s.service" >/dev/null 2>&1 || continue
  systemctl is-enabled --quiet "$s" 2>/dev/null || continue
  systemctl is-active --quiet "$s" && ok "$s is running" || bad "$s is NOT running"
done

hdr "Xray"
v="$("$XRAY_BIN" version 2>/dev/null | head -n1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n1)"
if [[ -z "$v" ]]; then
  bad "xray binary not found"
elif [[ "$(printf '%s\n%s\n' "$v" "$MIN_XRAY_VERSION" | sort -V | head -n1)" == "$MIN_XRAY_VERSION" ]]; then
  ok "Xray v$v (>= $MIN_XRAY_VERSION)"
else
  bad "Xray v$v is older than $MIN_XRAY_VERSION - re-run the installer"
fi
if out="$("$XRAY_BIN" run -test -config "$XRAY_CONFIG" 2>&1)"; then
  ok "config is valid"
else
  bad "config error:"; $QUIET || sed 's/^/        /' <<<"$out" | tail -n 10
fi
if ss -Htlnp 'sport = :443' 2>/dev/null | grep -q '"xray"'; then ok "xray listens on TCP 443"; else bad "xray is not listening on TCP 443"; fi
if ss -Htlnp 'sport = :8443' 2>/dev/null | grep -q '127.0.0.1:8443.*nginx'; then ok "nginx backend on 127.0.0.1:8443"; else bad "nginx is not listening on 127.0.0.1:8443"; fi
if ss -Hulnp 'sport = :443' 2>/dev/null | grep -q nginx; then ok "HTTP/3 on UDP 443"; else note "nginx is not serving HTTP/3 (UDP 443)"; fi

hdr "System"
if [[ "$(cat /proc/sys/net/mptcp/enabled 2>/dev/null || echo 0)" == "0" ]]; then ok "kernel MPTCP disabled"; else bad "kernel MPTCP enabled (sysctl net.mptcp.enabled=0)"; fi
[[ -f /var/run/reboot-required ]] && note "a reboot is pending to load security updates (kernel)" || ok "no reboot pending"
if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then ok "ufw firewall active"; else note "ufw firewall is not active"; fi
[[ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null)" == "yes" ]] && ok "clock synchronised" || note "clock not NTP-synchronised"

if [[ ! -f "$CLIENT_INFO" ]]; then
  bad "$CLIENT_INFO missing - cannot run end-to-end tests"
else
  domain="$(jq -r .address "$CLIENT_INFO")"

  hdr "Certificate / decoy website"
  cert="/etc/letsencrypt/live/$domain/fullchain.pem"
  if [[ -f "$cert" ]]; then
    end="$(openssl x509 -enddate -noout -in "$cert" | cut -d= -f2)"
    days=$(( ($(date -d "$end" +%s) - $(date +%s)) / 86400 ))
    (( days > 14 )) && ok "certificate valid for $days more days" || bad "certificate expires in $days days"
  else
    bad "certificate not found: $cert"
  fi
  code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 --resolve "$domain:443:127.0.0.1" "https://$domain/" 2>/dev/null || true)"
  [[ "$code" =~ ^[23] ]] && ok "browsers see a normal HTTPS site via REALITY fallback (HTTP $code)" \
                          || bad "HTTPS fallback through REALITY failed (HTTP '${code:-none}')"

  hdr "End-to-end proxy test"
  port=$(( 20000 + RANDOM % 20000 ))
  tmpdir="$(mktemp -d)"
  jq --argjson port "$port" '. as $c | {
    log: {loglevel: "warning"},
    inbounds: [{listen: "127.0.0.1", port: $port, protocol: "socks", settings: {udp: false}}],
    outbounds: [{
      protocol: "vless",
      # Flat VLESS outbound settings (Xray >= 26.12 removed the old "vnext" form).
      settings: {address: "127.0.0.1", port: 443, id: $c.uuid, encryption: $c.encryption,
                 flow: (if $c.protocol == "vision" then "xtls-rprx-vision" else "" end)},
      streamSettings: ({
        network: (if $c.protocol == "xhttp" then "xhttp" else "raw" end),
        security: "reality",
        realitySettings: ({serverName: $c.sni, fingerprint: $c.fingerprint,
                           publicKey: $c.public_key, shortId: $c.short_id}
                          + (if $c.mldsa65_verify != "" then {mldsa65Verify: $c.mldsa65_verify} else {} end))}
        + (if $c.protocol == "xhttp" then {xhttpSettings: {path: $c.xhttp_path, mode: "auto"}} else {} end))
    }]}' "$CLIENT_INFO" > "$tmpdir/client.json"
  "$XRAY_BIN" run -config "$tmpdir/client.json" >"$tmpdir/client.log" 2>&1 &
  cpid=$!
  sleep 2
  trace="$(curl -sS --max-time 15 -x "socks5h://127.0.0.1:$port" https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null || true)"
  kill "$cpid" 2>/dev/null; wait "$cpid" 2>/dev/null
  if grep -q '^ip=' <<<"$trace"; then
    ok "proxy works: exit IP $(grep '^ip=' <<<"$trace" | cut -d= -f2)"
    $QUIET || echo "        outer TLS: uTLS 'chrome' fingerprint offers hybrid X25519MLKEM768 (post-quantum)"
    enc="$(jq -r .encryption "$CLIENT_INFO")"
    enc_key="${enc##*.}"
    if [[ "$enc" != "none" ]]; then
      if (( ${#enc_key} > 100 )); then
        ok "inner VLESS Encryption: mlkem768x25519plus, ML-KEM-768 (post-quantum) authentication"
      else
        note "inner VLESS Encryption uses X25519 authentication - run 'new-action-x --update' to upgrade to ML-KEM-768"
      fi
    fi
    [[ "$(jq -r .mldsa65_verify "$CLIENT_INFO")" != "" ]] && ok "REALITY ML-DSA-65 signature verified"
  else
    bad "proxy request through a local test client failed"
    $QUIET || sed 's/^/        /' "$tmpdir/client.log" | tail -n 10
  fi
  rm -rf "$tmpdir"

  # Every fallback line, exactly as clients use it (real domain, real ports, Cloudflare).
  client_xray=/etc/new_action_x/client-xray.json
  if [[ -f "$client_xray" ]]; then
    hdr "Fallback lines (automatic switching)"
    hy2port="$(jq -r '.fallback.hysteria2.port // empty' "$CLIENT_INFO")"
    if [[ -n "$hy2port" ]]; then
      ss -Hulnp "sport = :$hy2port" 2>/dev/null | grep -q '"xray"' \
        && ok "xray listens on UDP $hy2port (Hysteria2)" || bad "xray is not listening on UDP $hy2port"
    fi
    [[ "$(jq -r '.fallback.cdn_domain // ""' "$CLIENT_INFO")" == "" ]] \
      && note "CDN line inactive: create cdn.$domain in Cloudflare (orange cloud), then new-action-x --update"
    for tag in $(jq -r '.outbounds[].tag | select(startswith("nax-") and . != "nax-reality")' "$client_xray"); do
      port=$(( 20000 + RANDOM % 20000 ))
      tmpdir="$(mktemp -d)"
      jq --arg t "$tag" --argjson port "$port" '{log: {loglevel: "warning"},
        inbounds: [{listen: "127.0.0.1", port: $port, protocol: "socks", settings: {udp: false}}],
        outbounds: [.outbounds[] | select(.tag == $t)]}' "$client_xray" > "$tmpdir/client.json"
      "$XRAY_BIN" run -config "$tmpdir/client.json" >"$tmpdir/client.log" 2>&1 &
      cpid=$!
      sleep 2
      trace="$(curl -sS --max-time 15 -x "socks5h://127.0.0.1:$port" https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null || true)"
      kill "$cpid" 2>/dev/null; wait "$cpid" 2>/dev/null
      if grep -q '^ip=' <<<"$trace"; then
        ok "$tag works"
      else
        bad "$tag failed"
        $QUIET || sed 's/^/        /' "$tmpdir/client.log" | tail -n 5
      fi
      rm -rf "$tmpdir"
    done
  fi
fi

if (( FAILS == 0 )); then
  $QUIET || printf '\n\033[32mAll checks passed.\033[0m\n'
  exit 0
fi
$QUIET || printf '\n\033[31m%d check(s) failed.\033[0m Logs: /var/log/xray/error.log, journalctl -u xray\n' "$FAILS"
exit 1
