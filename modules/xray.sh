#!/usr/bin/env bash
# Xray VLESS + REALITY ("self-steal" from the local nginx) on TCP 443.
#
#   bash xray.sh               install / reinstall with NEW keys
#   bash xray.sh --update      re-render config, KEEP existing keys (also migrates old installs)
#   bash xray.sh --regen-keys  same as a fresh install (new UUID, keys, shortId)
#   bash xray.sh --show        print the client link + QR code
#
# Env: DOMAIN, PROTOCOL=vision|xhttp, SECURITY_LEVEL=standard|paranoid
set -euo pipefail

MODULE_DIR="$(cd "$(dirname "$0")" && pwd)"
SCRIPT_DIR="$(cd "$MODULE_DIR/.." && pwd)"
source "$SCRIPT_DIR/modules/common.sh"
# is_cloudflare_ip / resolve_a (used to decide whether the CDN line is ready).
source "$SCRIPT_DIR/modules/preflight.sh"

TEMPLATE_DIR="$SCRIPT_DIR/config/xray"
XRAY_BIN="/usr/local/bin/xray"
XRAY_CONFIG="/usr/local/etc/xray/config.json"
QR_PNG="$STATE_DIR/xray_qr.png"
LINK_FILE="$STATE_DIR/vless_link.txt"
CLIENT_XRAY="$STATE_DIR/client-xray.json"
LEGACY_PUBKEY="$SCRIPT_DIR/config/xray_public_key"

# CONFIG_STYLE is the pre-2026.12 name of PROTOCOL ("tcp" meant Vision).
PROTOCOL="${PROTOCOL:-${CONFIG_STYLE:-}}"
[[ "$PROTOCOL" == "tcp" ]] && PROTOCOL="vision"
SECURITY_LEVEL="${SECURITY_LEVEL:-standard}"

# Optional UK residential exit (secret "uk_exit_proxy" = host:port:user:pass of an HTTP proxy,
# set with `new-action-x --set-uk-exit`). ITVX rejects datacenter IPs ("Using a VPN?",
# ITV-1T-102), and YouTube treats them as bots, so only these domains leave through it;
# everything else stays direct. YouTube signs every video URL for the IP that requested the
# page/API, so the site, the app API (youtubei.googleapis.com) and googlevideo.com must all
# share this exit.
UK_EXIT_DOMAINS='["domain:itv.com","domain:itvx.com","domain:itvstatic.com",
  "domain:youtube.com","domain:youtu.be","domain:youtube-nocookie.com","domain:youtubekids.com",
  "domain:googlevideo.com","domain:ytimg.com","domain:ggpht.com",
  "domain:youtubei.googleapis.com","full:youtube.googleapis.com"]'

# ---------------------------------------------------------------- install
xray_version() {
  "$XRAY_BIN" version 2>/dev/null | head -n1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n1 || true
}

install_xray() {
  apt_install curl jq openssl qrencode
  local installer
  installer="$(mktemp)"
  # The official installer verifies the release .dgst (SHA-256) and runs Xray as the
  # unprivileged "xray" user. "install" only upgrades when a newer release exists.
  curl -fsSL -o "$installer" https://raw.githubusercontent.com/XTLS/Xray-install/main/install-release.sh
  log "Installing/upgrading Xray core (official installer, checksum-verified)..."
  bash "$installer" install >/dev/null
  rm -f "$installer"

  local v
  v="$(xray_version)"
  [[ -n "$v" ]] || die "Xray is not installed correctly."
  version_ge "$v" "$MIN_XRAY_VERSION" \
    || die "Xray $v is older than $MIN_XRAY_VERSION (kernel MPTCP RCE mitigation). Upgrade failed?"
  log "Xray core v$v."

  install -d -m 755 /etc/systemd/system/xray.service.d
  install -m 644 "$SCRIPT_DIR/config/systemd/xray.service.override" \
    /etc/systemd/system/xray.service.d/20-new-action-x.conf
  systemctl daemon-reload
}

xray_group() {
  local u
  u="$(systemctl show -p User --value xray 2>/dev/null || true)"
  [[ -n "$u" ]] && id -gn "$u" 2>/dev/null || echo nogroup
}

# ---------------------------------------------------------------- keys
gen_x25519() {
  local out
  out="$("$XRAY_BIN" x25519 "$@")"
  X_PRIV="$(awk -F': *' '/^PrivateKey/{print $2}' <<<"$out")"
  X_PUB="$(awk -F': *' '/^Password/{print $2}' <<<"$out")"
  [[ -n "$X_PRIV" && -n "$X_PUB" ]] || die "Could not parse 'xray x25519' output."
}

generate_core_keys() {
  UUID="$("$XRAY_BIN" uuid)"
  gen_x25519
  PRIVATE_KEY="$X_PRIV"; PUBLIC_KEY="$X_PUB"
  SHORT_ID="$(openssl rand -hex 8)"
  XHTTP_PATH="/$(openssl rand -hex 6)"
}

# VLESS Encryption (mlkem768x25519plus): ephemeral hybrid ML-KEM-768 + X25519 key exchange
# inside the REALITY tunnel, authenticated with ML-KEM-768 (the post-quantum variant of
# `xray vlessenc`). X25519 authentication was dropped after the Dec 2026 NSA advisory
# that singles out 256-bit curves; REALITY still authenticates with X25519 as well, so
# server authentication stays hybrid across the two layers.
generate_vless_encryption() {
  local out
  out="$("$XRAY_BIN" vlessenc | awk '/^Authentication: ML-KEM-768/{f=1} f')"
  DECRYPTION="$(grep -m1 '"decryption"' <<<"$out" | sed -E 's/.*"decryption": *"([^"]+)".*/\1/')"
  ENCRYPTION="$(grep -m1 '"encryption"' <<<"$out" | sed -E 's/.*"encryption": *"([^"]+)".*/\1/')"
  if [[ "$DECRYPTION" != mlkem768x25519plus.* || "$ENCRYPTION" != mlkem768x25519plus.* ]] \
     || ! vless_auth_is_mlkem "$DECRYPTION"; then
    die "Could not parse the ML-KEM-768 pair from 'xray vlessenc' output."
  fi
}

# The last block of "decryption" is the auth key: an 86-char ML-KEM-768 seed or a
# 43-char X25519 private key.
vless_auth_is_mlkem() {
  local key="${1##*.}"
  (( ${#key} == 86 ))
}

# Client "encryption" from server "decryption" (client padding stays at the default).
derive_encryption() {
  local dec="$1" key prefix client
  key="${dec##*.}"
  prefix="$(cut -d. -f1-2 <<<"$dec")"
  if vless_auth_is_mlkem "$dec"; then
    client="$("$XRAY_BIN" mlkem768 -i "$key" | awk -F': *' '/^Client/{print $2}')"
    [[ -n "$client" ]] || die "Could not parse 'xray mlkem768' output."
  else
    gen_x25519 -i "$key"
    client="$X_PUB"
  fi
  ENCRYPTION="${prefix}.0rtt.${client}"
}

generate_mldsa65() {
  local out
  out="$("$XRAY_BIN" mldsa65 "$@")"
  MLDSA_SEED="$(awk -F': *' '/^Seed/{print $2}' <<<"$out")"
  MLDSA_VERIFY="$(awk -F': *' '/^Verify/{print $2}' <<<"$out")"
  [[ -n "$MLDSA_SEED" && -n "$MLDSA_VERIFY" ]] || die "Could not parse 'xray mldsa65' output."
}

# REALITY hides the 3309-byte ML-DSA-65 signature inside a fake certificate padded to
# the target's chain length, so the self-steal target (nginx) must present >= 3500 bytes.
MLDSA_MIN_CHAIN="${MLDSA_MIN_CHAIN:-3500}"
cert_chain_bytes() {
  local pem="${CERT_CHAIN_FILE:-/etc/letsencrypt/live/$DOMAIN/fullchain.pem}" total=0 tmp f
  if [[ ! -r "$pem" ]]; then echo 0; return; fi
  tmp="$(mktemp -d)"
  awk -v d="$tmp" '/BEGIN CERTIFICATE/{n++} n{print > (d "/c" n ".pem")}' "$pem"
  for f in "$tmp"/c*.pem; do
    [[ -f "$f" ]] || continue
    total=$(( total + $(openssl x509 -in "$f" -outform DER 2>/dev/null | wc -c) ))
  done
  rm -rf "$tmp"
  echo "$total"
}

apply_security_level() {
  if [[ "$SECURITY_LEVEL" == "paranoid" ]]; then
    if [[ -z "${DECRYPTION:-}" || "$DECRYPTION" == "none" ]]; then
      generate_vless_encryption
    elif ! vless_auth_is_mlkem "$DECRYPTION"; then
      generate_vless_encryption
      record_warning "VLESS Encryption authentication upgraded from X25519 to post-quantum ML-KEM-768. Every client must re-import the new link (new-action-x --show)."
    elif [[ -z "${ENCRYPTION:-}" || "$ENCRYPTION" == "none" ]]; then
      derive_encryption "$DECRYPTION"
    fi
    local chain
    chain="$(cert_chain_bytes)"
    if (( chain < MLDSA_MIN_CHAIN )); then
      MLDSA_SEED=""; MLDSA_VERIFY=""
      record_warning "ML-DSA-65 skipped: certificate chain is ${chain} bytes (REALITY needs >= ${MLDSA_MIN_CHAIN}). VLESS ML-KEM-768 encryption is still active."
    elif [[ -z "${MLDSA_SEED:-}" ]]; then
      generate_mldsa65
    elif [[ -z "${MLDSA_VERIFY:-}" ]]; then
      generate_mldsa65 -i "$MLDSA_SEED"
    fi
  else
    DECRYPTION="none"; ENCRYPTION="none"; MLDSA_SEED=""; MLDSA_VERIFY=""
  fi
}

# Loads keys from the current config (works for both new and pre-2026.12 layouts).
load_existing_keys() {
  [[ -f "$XRAY_CONFIG" ]] || return 1
  local c="$XRAY_CONFIG"
  UUID="$(jq -r '.inbounds[0].settings.clients[0].id // empty' "$c")"
  PRIVATE_KEY="$(jq -r '.inbounds[0].streamSettings.realitySettings.privateKey // empty' "$c")"
  SHORT_ID="$(jq -r '.inbounds[0].streamSettings.realitySettings.shortIds[0] // empty' "$c")"
  DECRYPTION="$(jq -r '.inbounds[0].settings.decryption // "none"' "$c")"
  MLDSA_SEED="$(jq -r '.inbounds[0].streamSettings.realitySettings.mldsa65Seed // empty' "$c")"
  XHTTP_PATH="$(jq -r '.inbounds[0].streamSettings.xhttpSettings.path // empty' "$c")"
  local net
  net="$(jq -r '.inbounds[0].streamSettings.network // empty' "$c")"
  if [[ -z "$PROTOCOL" ]]; then
    [[ "$net" == "xhttp" ]] && PROTOCOL="xhttp" || PROTOCOL="vision"
  fi
  [[ -n "$UUID" && -n "$PRIVATE_KEY" && -n "$SHORT_ID" ]] || return 1

  gen_x25519 -i "$PRIVATE_KEY"
  PUBLIC_KEY="$X_PUB"
  ENCRYPTION=""
  [[ "$DECRYPTION" != "none" ]] && derive_encryption "$DECRYPTION"
  MLDSA_VERIFY=""
  [[ -n "$MLDSA_SEED" ]] && generate_mldsa65 -i "$MLDSA_SEED"
  # Old installs used the guessable path "/xray".
  if [[ -z "$XHTTP_PATH" || "$XHTTP_PATH" == "/xray" ]]; then
    XHTTP_PATH="/$(openssl rand -hex 6)"
  fi
  return 0
}

# ---------------------------------------------------------------- fallback lines
# Hysteria2 needs the certificate, but Xray cannot read Let's Encrypt's root-only key.
sync_xray_tls() {
  local live="/etc/letsencrypt/live/$DOMAIN"
  HY2_ENABLED=false
  [[ -r "$live/fullchain.pem" && -r "$live/privkey.pem" ]] || return 0
  install -d -m 750 -o root -g "$(xray_group)" "$XRAY_TLS_DIR"
  install -m 640 -o root -g "$(xray_group)" "$live/fullchain.pem" "$XRAY_TLS_DIR/fullchain.pem"
  install -m 640 -o root -g "$(xray_group)" "$live/privkey.pem" "$XRAY_TLS_DIR/privkey.pem"
  HY2_ENABLED=true
}

# The CDN line is offered only once cdn.<domain> is proxied by Cloudflare (orange cloud).
detect_cdn() {
  local name="${CDN_DOMAIN:-cdn.$DOMAIN}" addrs a
  CDN_READY=""
  addrs="$(resolve_a "$name")"
  [[ -n "$addrs" ]] || return 0
  for a in $addrs; do is_cloudflare_ip "$a" || return 0; done
  CDN_READY="$name"
}

prepare_fallbacks() {
  ensure_fallback_secrets
  sync_xray_tls
  $HY2_ENABLED || record_warning "Hysteria2 line skipped: no certificate in /etc/letsencrypt/live/$DOMAIN yet."
  detect_cdn
  if [[ -z "$CDN_READY" ]]; then
    record_warning "CDN line not active: create 'cdn.$DOMAIN' in Cloudflare (proxied / orange cloud, SSL mode Full (strict)), then run 'new-action-x --update'."
  fi
}

# ---------------------------------------------------------------- config
render_config() {
  local template="$TEMPLATE_DIR/reality-${PROTOCOL}.json.template"
  [[ -f "$template" ]] || die "Unknown PROTOCOL '$PROTOCOL' (expected vision or xhttp)."
  local tmp uk_exit
  tmp="$(mktemp --suffix=.json)"
  uk_exit="$(read_secret uk_exit_proxy)"
  jq --arg uuid "$UUID" --arg pk "$PRIVATE_KEY" --arg sid "$SHORT_ID" \
     --arg domain "$DOMAIN" --arg target "$REALITY_BACKEND" --arg dec "$DECRYPTION" \
     --arg seed "${MLDSA_SEED:-}" --arg path "$XHTTP_PATH" \
     --arg ukexit "$uk_exit" --argjson ukdomains "$UK_EXIT_DOMAINS" \
     --arg fbpath "$FB_XHTTP_PATH" --arg xbhost "${XHTTP_BACKEND%:*}" --argjson xbport "${XHTTP_BACKEND##*:}" \
     --argjson hy2 "$HY2_ENABLED" --arg hy2pw "$HY2_PASSWORD" --argjson hy2port "$HY2_PORT" \
     --arg tlsdir "$XRAY_TLS_DIR" --arg webroot "/var/www/$DOMAIN/html" '
    .inbounds[0].settings.clients[0].id = $uuid
    | .inbounds[0].settings.decryption = $dec
    | .inbounds[0].streamSettings.realitySettings.privateKey = $pk
    | .inbounds[0].streamSettings.realitySettings.shortIds = [$sid]
    | .inbounds[0].streamSettings.realitySettings.serverNames = [$domain]
    | .inbounds[0].streamSettings.realitySettings.target = $target
    | if $seed != "" then .inbounds[0].streamSettings.realitySettings.mldsa65Seed = $seed else . end
    | if .inbounds[0].streamSettings.network == "xhttp"
      then .inbounds[0].streamSettings.xhttpSettings.path = $path else . end
    # Fallback line 1: plain XHTTP behind nginx (TLS ends in nginx, directly or via Cloudflare).
    | .inbounds += [{tag: "vless-xhttp-fallback", listen: $xbhost, port: $xbport, protocol: "vless",
        settings: {clients: [{id: $uuid, flow: ""}], decryption: $dec},
        streamSettings: {network: "xhttp", xhttpSettings: {path: $fbpath, mode: "auto"}},
        sniffing: .inbounds[0].sniffing}]
    # Fallback line 2: Hysteria2 (QUIC); probes without the password see the decoy site.
    | if $hy2 then .inbounds += [{tag: "hysteria2-fallback", port: $hy2port, protocol: "hysteria",
        settings: {version: 2, users: [{auth: $hy2pw}]},
        streamSettings: {network: "hysteria", security: "tls",
          tlsSettings: {alpn: ["h3"], certificates: [{certificateFile: ($tlsdir + "/fullchain.pem"),
                                                      keyFile: ($tlsdir + "/privkey.pem")}]},
          hysteriaSettings: {version: 2, masquerade: {type: "file", dir: $webroot}}},
        sniffing: .inbounds[0].sniffing}] else . end
    | if $ukexit != "" then
        ($ukexit | capture("^(?<h>[^:]+):(?<p>[0-9]+):(?<u>[^:]+):(?<pw>.+)$")) as $x
        | .outbounds += [{protocol: "http", tag: "uk-exit",
                          settings: {address: $x.h, port: ($x.p | tonumber), user: $x.u, pass: $x.pw}}]
        # The HTTP proxy cannot carry UDP: reject QUIC to these domains so apps fall back to
        # TCP at once (instead of a slow timeout, or QUIC leaking out via the VPS IP).
        | .routing.rules += [{type: "field", network: "udp", domain: $ukdomains, outboundTag: "block"},
                             {type: "field", domain: $ukdomains, outboundTag: "uk-exit"}]
      else . end
  ' "$template" > "$tmp"

  if ! "$XRAY_BIN" run -test -config "$tmp" >/dev/null 2>&1; then
    "$XRAY_BIN" run -test -config "$tmp" 2>&1 | tail -n 15 >&2 || true
    rm -f "$tmp"
    die "Generated Xray config failed validation; the existing config was left untouched."
  fi
  install -d -m 755 "$(dirname "$XRAY_CONFIG")"
  install -m 640 -o root -g "$(xray_group)" "$tmp" "$XRAY_CONFIG"
  rm -f "$tmp"
}

save_client_info() {
  ensure_state_dir
  jq -n --arg domain "$DOMAIN" --arg protocol "$PROTOCOL" --arg uuid "$UUID" \
        --arg pbk "$PUBLIC_KEY" --arg sid "$SHORT_ID" --arg enc "${ENCRYPTION:-none}" \
        --arg pqv "${MLDSA_VERIFY:-}" --arg path "$XHTTP_PATH" --arg level "$SECURITY_LEVEL" \
        --arg fbpath "$FB_XHTTP_PATH" --argjson hy2 "$HY2_ENABLED" --argjson hy2port "$HY2_PORT" \
        --arg hy2pw "$HY2_PASSWORD" --arg cdn "${CDN_READY:-}" '{
      name: ("REALITY-" + $domain), address: $domain, port: 443, protocol: $protocol,
      uuid: $uuid, sni: $domain, fingerprint: "chrome", public_key: $pbk, short_id: $sid,
      encryption: $enc, mldsa65_verify: $pqv, xhttp_path: $path, security_level: $level,
      fallback: {xhttp_path: $fbpath, cdn_domain: $cdn,
                 hysteria2: (if $hy2 then {port: $hy2port, password: $hy2pw} else null end)}
    }' > "$CLIENT_INFO.tmp"
  chmod 600 "$CLIENT_INFO.tmp"
  mv "$CLIENT_INFO.tmp" "$CLIENT_INFO"
}

build_link() {
  jq -r '. as $c
    | ["encryption=" + ($c.encryption | @uri), "security=reality", "sni=" + $c.sni,
       "fp=" + $c.fingerprint, "pbk=" + $c.public_key, "sid=" + $c.short_id]
    + (if $c.protocol == "xhttp"
       then ["type=xhttp", "path=" + ($c.xhttp_path | @uri), "mode=auto"]
       else ["type=tcp", "flow=xtls-rprx-vision"] end)
    + (if $c.mldsa65_verify != "" then ["pqv=" + $c.mldsa65_verify] else [] end)
    | "vless://\($c.uuid)@\($c.address):\($c.port)?" + join("&") + "#" + ($c.name | @uri)
  ' "$CLIENT_INFO"
}

# Share links of the fallback lines, one per line (same UUID / VLESS Encryption as REALITY).
build_fallback_links() {
  jq -r '. as $c | $c.fallback as $f
    | def xhttp($host; $name):
        "vless://\($c.uuid)@\($host):443?" + ([
          "encryption=" + ($c.encryption | @uri), "security=tls", "sni=" + $host, "fp=chrome",
          "type=xhttp", "host=" + $host, "path=" + ($f.xhttp_path | @uri), "mode=auto"
        ] | join("&")) + "#" + ($name | @uri);
      xhttp($c.address; "XHTTP-TLS-" + $c.address),
      (if $f.cdn_domain != "" then xhttp($f.cdn_domain; "XHTTP-CDN-" + $c.address) else empty end),
      (if $f.hysteria2 != null
       then "hysteria2://\($f.hysteria2.password)@\($c.address):\($f.hysteria2.port)/?sni=\($c.sni)&alpn=h3#"
            + ("HY2-" + $c.address | @uri)
       else empty end)
  ' "$CLIENT_INFO"
}

# Complete Xray client config for v2rayN ("custom configuration", SOCKS port 10810; v2rayN
# keeps its own 10808 in front of it): every line as an outbound, and a balancer that probes
# them every minute and uses the fastest one that works. Also used by xray-check.
build_client_xray() {
  jq '. as $c | $c.fallback as $f
    | def vless($tag; $host; $stream):
        {tag: $tag, protocol: "vless", settings: {address: $host, port: 443, id: $c.uuid,
          encryption: $c.encryption,
          flow: (if $tag == "nax-reality" and $c.protocol == "vision" then "xtls-rprx-vision" else "" end)},
         streamSettings: $stream};
      def xhttp_tls($tag; $host):
        vless($tag; $host; {network: "xhttp", security: "tls",
          tlsSettings: {serverName: $host, fingerprint: "chrome"},
          xhttpSettings: {host: $host, path: $f.xhttp_path, mode: "auto"}});
    [ vless("nax-reality"; $c.address; ({
          network: (if $c.protocol == "xhttp" then "xhttp" else "raw" end), security: "reality",
          realitySettings: ({serverName: $c.sni, fingerprint: $c.fingerprint,
                             publicKey: $c.public_key, shortId: $c.short_id}
            + (if $c.mldsa65_verify != "" then {mldsa65Verify: $c.mldsa65_verify} else {} end))}
          + (if $c.protocol == "xhttp" then {xhttpSettings: {path: $c.xhttp_path, mode: "auto"}} else {} end))),
      xhttp_tls("nax-xhttp-tls"; $c.address) ]
    + (if $f.cdn_domain != "" then [xhttp_tls("nax-xhttp-cdn"; $f.cdn_domain)] else [] end)
    + (if $f.hysteria2 != null then [{tag: "nax-hy2", protocol: "hysteria",
          settings: {version: 2, address: $c.address, port: $f.hysteria2.port},
          streamSettings: {network: "hysteria", security: "tls",
            tlsSettings: {serverName: $c.sni, alpn: ["h3"]},
            hysteriaSettings: {version: 2, auth: $f.hysteria2.password}}}] else [] end)
    | . as $lines
    | {
      log: {loglevel: "warning"},
      inbounds: [
        {tag: "socks", listen: "127.0.0.1", port: 10810, protocol: "socks", settings: {udp: true},
         sniffing: {enabled: true, destOverride: ["http", "tls", "quic"], routeOnly: true}},
        {tag: "http", listen: "127.0.0.1", port: 10811, protocol: "http"}],
      outbounds: ($lines + [{tag: "direct", protocol: "freedom"}, {tag: "block", protocol: "blackhole"}]),
      observatory: {subjectSelector: ["nax-"], probeUrl: "https://www.gstatic.com/generate_204",
                    probeInterval: "1m", enableConcurrency: true},
      routing: {domainStrategy: "AsIs",
        balancers: [{tag: "auto", selector: ["nax-"], strategy: {type: "leastPing"},
                     fallbackTag: "nax-reality"}],
        rules: [
          {type: "field", ip: ["127.0.0.0/8", "10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16",
                               "169.254.0.0/16", "::1/128", "fc00::/7", "fe80::/10"],
           outboundTag: "direct"},
          {type: "field", network: "tcp,udp", balancerTag: "auto"}]}
    }
  ' "$CLIENT_INFO"
}

# Subscriptions served by nginx at https://<domain>/sub/<token>... (see show_client).
write_subscriptions() {
  [[ -d "$SUB_DIR" ]] || { record_warning "No $SUB_DIR (nginx not set up): subscriptions skipped."; return 0; }
  local grp tmp
  grp="$(stat -c %G "$SUB_DIR")"
  tmp="$(mktemp)"
  { build_link; build_fallback_links; } > "$tmp"
  find "$SUB_DIR" -mindepth 1 -maxdepth 1 -type f -delete
  base64 -w0 "$tmp" > "$SUB_DIR/$SUB_TOKEN.txt"
  install -m 640 -o root -g "$grp" "$CLIENT_XRAY" "$SUB_DIR/$SUB_TOKEN-xray.json"
  chown root:"$grp" "$SUB_DIR/$SUB_TOKEN.txt"; chmod 640 "$SUB_DIR/$SUB_TOKEN.txt"
  rm -f "$tmp"
}

write_link_and_qr() {
  local link
  link="$(build_link)"
  (umask 077; printf '%s\n' "$link" > "$LINK_FILE")
  (umask 077; build_client_xray > "$CLIENT_XRAY")
  write_subscriptions
  rm -f "$QR_PNG"
  if qrencode -l L -o "$QR_PNG" "$link" 2>/dev/null; then
    chmod 600 "$QR_PNG"
  fi
  # Secrets used to live inside the world-readable git checkout.
  rm -f "$LEGACY_PUBKEY" "$SCRIPT_DIR/output/xray_reality_qr.png"
}

show_client() {
  [[ -f "$LINK_FILE" ]] || die "No client link yet. Run the installer first."
  local link
  link="$(head -n1 "$LINK_FILE")"
  echo
  echo "VLESS link (import into v2rayN / v2rayNG / Shadowrocket / Streisand / Hiddify / Mihomo):"
  echo
  echo "$link"
  echo
  if (( ${#link} <= 1200 )) && qrencode -t ANSIUTF8 -l L "$link" 2>/dev/null; then
    :
  else
    echo "(The link is too long for a terminal QR code - paranoid mode adds a 1.6 KB ML-KEM-768 and a 2.6 KB ML-DSA-65 key."
    echo " Copy the text above, or download $QR_PNG if it exists.)"
  fi
  echo
  show_fallbacks
}

show_fallbacks() {
  local token domain cdn
  token="$(read_secret subscription_token)"
  [[ -n "$token" && -f "$SUB_DIR/$token.txt" ]] || return 0
  domain="$(jq -r .address "$CLIENT_INFO")"
  cdn="$(jq -r '.fallback.cdn_domain // ""' "$CLIENT_INFO")"
  echo "Automatic fallback lines (REALITY, XHTTP over TLS$([[ -n "$cdn" ]] && echo ", XHTTP via Cloudflare"), Hysteria2):"
  echo "  Subscription (Shadowrocket, v2rayN):  https://$domain/sub/$token.txt"
  echo "  v2rayN custom config (auto-switch):   https://$domain/sub/$token-xray.json"
  if [[ -n "$cdn" ]]; then
    echo "  Same files via Cloudflare (if the server IP is blocked): https://$cdn/sub/$token.txt"
  fi
  echo "  Setup: docs/fallback-lines.md"
  echo
}

restart_xray() {
  systemctl enable xray >/dev/null 2>&1
  systemctl restart xray
  sleep 1
  if ! systemctl is-active --quiet xray; then
    journalctl -u xray -n 30 --no-pager || true
    die "Xray failed to start."
  fi
}

# ---------------------------------------------------------------- main
require_domain() {
  [[ -n "${DOMAIN:-}" ]] || die "DOMAIN is not set."
}

fresh_install() {
  require_domain
  install_xray
  PROTOCOL="${PROTOCOL:-vision}"
  DECRYPTION=""; ENCRYPTION=""; MLDSA_SEED=""; MLDSA_VERIFY=""
  generate_core_keys
  apply_security_level
  prepare_fallbacks
  render_config
  save_client_info
  write_link_and_qr
  restart_xray
  log "Xray VLESS+REALITY ($PROTOCOL, $SECURITY_LEVEL) listening on TCP 443 with NEW keys."
}

update_keep_keys() {
  require_domain
  install_xray
  if ! load_existing_keys; then
    warn "No usable existing Xray keys found - generating new ones."
    fresh_install
    return
  fi
  apply_security_level
  prepare_fallbacks
  render_config
  save_client_info
  write_link_and_qr
  restart_xray
  log "Xray config refreshed ($PROTOCOL, $SECURITY_LEVEL); UUID / REALITY keys preserved."
}

case "${1:-}" in
  --update|--regen) update_keep_keys ;;
  --regen-keys)     fresh_install ;;
  --show)           show_client ;;
  "")               fresh_install ;;
  *) die "Unknown option: $1" ;;
esac
