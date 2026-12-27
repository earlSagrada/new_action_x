#!/usr/bin/env bash
# nginx + Let's Encrypt. nginx is the REALITY "self-steal" backend on 127.0.0.1:8443
# (TCP) and serves HTTP/3 directly on UDP 443.
set -euo pipefail

MODULE_DIR="$(cd "$(dirname "$0")" && pwd)"
SCRIPT_DIR="$(cd "$MODULE_DIR/.." && pwd)"
source "$SCRIPT_DIR/modules/common.sh"
# resolve_a / is_cloudflare_ip (cdn.<domain> gets its own certificate once it is proxied).
source "$SCRIPT_DIR/modules/preflight.sh"

NGINX_SITE="/etc/nginx/sites-available/aria2_suite.conf"
TLS_SNIPPET="/etc/nginx/snippets/new-action-x-tls.conf"
TLS_COMMON_SNIPPET="/etc/nginx/snippets/new-action-x-tls-common.conf"
# OpenSSL >= 3.5 group tuples ("/"): the server prefers an earlier tuple even if that costs
# a HelloRetryRequest. Hybrid PQ first; classical-only clients get P-384 when they support
# it (256-bit curves are deprecated by the Dec 2026 NSA advisory) and X25519/P-256 last.
PQ_CURVES="X25519MLKEM768:SecP384r1MLKEM1024:SecP256r1MLKEM768/secp384r1/X25519:prime256v1"
CLASSIC_CURVES="secp384r1:X25519:prime256v1"

parse_args() {
  DOMAIN="${DOMAIN:-}"
  EMAIL="${EMAIL:-}"
  PROFILE="${PROFILE:-full}"
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --domain)  DOMAIN="$2"; shift 2 ;;
      --email)   EMAIL="$2"; shift 2 ;;
      --profile) PROFILE="$2"; shift 2 ;;
      *) die "Unknown option: $1" ;;
    esac
  done
  [[ -n "$DOMAIN" ]] || die "DOMAIN is not set."
  WEBROOT="${WEBROOT:-/var/www/${DOMAIN}/html}"
  FILE_SUBDOMAIN="file.${DOMAIN}"
  CERT_NAMES=("$DOMAIN")
  [[ "$PROFILE" == "full" ]] && CERT_NAMES+=("$FILE_SUBDOMAIN")
  SERVER_NAMES="${CERT_NAMES[*]}"
  export DOMAIN WEBROOT FILE_SUBDOMAIN SERVER_NAMES
}

install_packages() {
  apt_install nginx certbot openssl
  rm -f /etc/nginx/sites-enabled/default
  # Leftover from older releases (never included by any site).
  rm -f /etc/nginx/snippets/ariang.conf
}

nginx_group() {
  local u
  u="$(awk '$1=="user"{gsub(";","",$2); print $2; exit}' /etc/nginx/nginx.conf 2>/dev/null || true)"
  id -gn "${u:-www-data}" 2>/dev/null || echo www-data
}

detect_capabilities() {
  local v
  v="$(nginx -v 2>&1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n1)"
  if version_ge "$v" "1.25.1"; then
    BACKEND_LISTEN_PARAMS="ssl proxy_protocol"
    HTTP2_DIRECTIVE="    http2 on;"
  else
    BACKEND_LISTEN_PARAMS="ssl http2 proxy_protocol"
    HTTP2_DIRECTIVE=""
  fi

  local has_v6=false
  [[ -f /proc/net/if_inet6 ]] && has_v6=true
  LISTEN_V6_80=""
  $has_v6 && LISTEN_V6_80="    listen [::]:80;"

  LISTEN_QUIC_MAIN=""; LISTEN_QUIC_FILE=""; ALT_SVC_HEADER=""
  if nginx -V 2>&1 | grep -q -- '--with-http_v3_module'; then
    LISTEN_QUIC_MAIN="    listen 443 quic reuseport;"
    LISTEN_QUIC_FILE="    listen 443 quic;"
    if $has_v6; then
      LISTEN_QUIC_MAIN+=$'\n'"    listen [::]:443 quic reuseport;"
      LISTEN_QUIC_FILE+=$'\n'"    listen [::]:443 quic;"
    fi
    # shellcheck disable=SC2089,SC2090  # literal nginx directive for a template
    ALT_SVC_HEADER="add_header Alt-Svc 'h3=\":443\"; ma=86400' always;"
  else
    log "nginx was built without HTTP/3; serving HTTP/2 only."
  fi
  # shellcheck disable=SC2090
  export BACKEND_LISTEN_PARAMS HTTP2_DIRECTIVE LISTEN_V6_80 LISTEN_QUIC_MAIN LISTEN_QUIC_FILE ALT_SVC_HEADER REALITY_BACKEND
}

setup_http_only_site() {
  mkdir -p "$WEBROOT"
  chmod 755 "$WEBROOT"
  render_template "${SCRIPT_DIR}/config/nginx/http-only.conf.template" "$NGINX_SITE" \
    LISTEN_V6_80 SERVER_NAMES WEBROOT
  ln -sf "$NGINX_SITE" /etc/nginx/sites-enabled/aria2_suite.conf
  nginx -t -q
  systemctl enable nginx >/dev/null 2>&1
  systemctl restart nginx
}

cert_covers_names() {
  local cert="$1" san n
  san="$(openssl x509 -noout -ext subjectAltName -in "$cert" 2>/dev/null || true)"
  for n in "${CERT_NAMES[@]}"; do
    grep -q "DNS:${n}\(,\|$\)" <<<"$san" || return 1
  done
}

cert_key_type() {
  local text
  text="$(openssl x509 -noout -text -in "$1" 2>/dev/null || true)"
  if grep -q 'Public Key Algorithm: rsaEncryption' <<<"$text"; then
    echo rsa
  elif grep -qE 'NIST CURVE: P-384|ASN1 OID: secp384r1' <<<"$text"; then
    echo ecdsa384
  else
    echo ecdsa
  fi
}

obtain_or_renew_cert() {
  CERT_FULLCHAIN="/etc/letsencrypt/live/$DOMAIN/fullchain.pem"
  CERT_PRIVKEY="/etc/letsencrypt/live/$DOMAIN/privkey.pem"
  export CERT_FULLCHAIN CERT_PRIVKEY

  # ECDSA P-384 by default (the NSA's stopgap until ML-DSA certificates exist; 256-bit
  # curves are suspected weak since Dec 2026). Paranoid mode needs a longer chain (>= 3500 bytes) so REALITY can
  # embed its ML-DSA-65 signature; Let's Encrypt RSA chains are ~4 KB.
  local key_args=(--key-type ecdsa --elliptic-curve secp384r1) want=ecdsa384
  if [[ "${SECURITY_LEVEL:-standard}" == "paranoid" ]]; then
    key_args=(--key-type rsa --rsa-key-size 3072); want=rsa
  fi

  local force=()
  if [[ -f "$CERT_FULLCHAIN" && "$(cert_key_type "$CERT_FULLCHAIN")" != "$want" ]]; then
    log "Existing certificate key type differs from the selected security level; re-issuing as ${want^^}."
    force=(--force-renewal)
  fi

  if [[ ${#force[@]} -eq 0 && -f "$CERT_FULLCHAIN" ]] \
     && openssl x509 -checkend $((30*24*3600)) -noout -in "$CERT_FULLCHAIN" >/dev/null \
     && cert_covers_names "$CERT_FULLCHAIN"; then
    log "Certificate for ${CERT_NAMES[*]} is valid for >30 days; keeping it."
  else
    # Only swap to the HTTP-only site for the very first certificate. Afterwards the
    # live site already serves /.well-known/acme-challenge/ on port 80, and taking
    # 127.0.0.1:8443 down would break every REALITY connection while certbot runs.
    [[ -f "$CERT_FULLCHAIN" ]] || setup_http_only_site
    local args=(certonly --webroot -w "$WEBROOT" --cert-name "$DOMAIN" "${key_args[@]}"
                --agree-tos --non-interactive --expand)
    if [[ ${#force[@]} -gt 0 ]]; then args+=("${force[@]}"); else args+=(--keep-until-expiring); fi
    local n
    for n in "${CERT_NAMES[@]}"; do args+=(-d "$n"); done
    if [[ -n "${EMAIL:-}" ]]; then args+=(--email "$EMAIL"); else args+=(--register-unsafely-without-email); fi
    log "Requesting Let's Encrypt certificate (${want^^}) for ${CERT_NAMES[*]}..."
    mkdir -p "$WEBROOT"
    if ! certbot "${args[@]}"; then
      if [[ -f "$CERT_FULLCHAIN" ]] && openssl x509 -checkend 0 -noout -in "$CERT_FULLCHAIN" >/dev/null; then
        record_warning "Certificate request failed; keeping the existing (still valid) certificate. Re-run --update later."
      else
        die "certbot failed and no valid certificate exists. Check DNS for ${CERT_NAMES[*]} and port 80."
      fi
    fi
  fi
  [[ -f "$CERT_FULLCHAIN" && -f "$CERT_PRIVKEY" ]] || die "Certificate files not found after certbot run."

  # Renewals happen via certbot.timer; nginx must reload to pick up the new cert, and
  # Xray's Hysteria2 line needs its own readable copy (Xray runs as an unprivileged user).
  install -d -m 755 /etc/letsencrypt/renewal-hooks/deploy
  cat > /etc/letsencrypt/renewal-hooks/deploy/new-action-x-reload.sh <<EOF
#!/bin/sh
systemctl reload nginx
if [ -d "$XRAY_TLS_DIR" ] && [ "\${RENEWED_LINEAGE:-}" = "/etc/letsencrypt/live/$DOMAIN" ]; then
  g="\$(id -gn "\$(systemctl show -p User --value xray)" 2>/dev/null || echo nogroup)"
  install -m 640 -o root -g "\$g" "\$RENEWED_LINEAGE/fullchain.pem" "$XRAY_TLS_DIR/fullchain.pem"
  install -m 640 -o root -g "\$g" "\$RENEWED_LINEAGE/privkey.pem" "$XRAY_TLS_DIR/privkey.pem"
  systemctl restart xray
fi
EOF
  chmod 755 /etc/letsencrypt/renewal-hooks/deploy/new-action-x-reload.sh
  systemctl enable --now certbot.timer >/dev/null 2>&1 || true
}

render_tls_snippet() {
  SSL_ECDH_CURVE="$1"
  export SSL_ECDH_CURVE TLS_COMMON_SNIPPET
  mkdir -p /etc/nginx/snippets
  render_template "${SCRIPT_DIR}/config/nginx/tls-common.conf.template" "$TLS_COMMON_SNIPPET" \
    SSL_ECDH_CURVE ALT_SVC_HEADER
  render_template "${SCRIPT_DIR}/config/nginx/tls-params.conf.template" "$TLS_SNIPPET" \
    CERT_FULLCHAIN CERT_PRIVKEY TLS_COMMON_SNIPPET
}

# Separate certificate lineage for cdn.<domain>, so a Cloudflare misconfiguration can never
# block renewal of the main certificate. HTTP-01 works through Cloudflare (port 80 is proxied
# to this nginx, which serves /.well-known/acme-challenge/ for every host name).
obtain_cdn_cert() {
  local name="cdn.$DOMAIN" addrs a live
  live="/etc/letsencrypt/live/$name/fullchain.pem"
  addrs="$(resolve_a "$name")"
  [[ -n "$addrs" ]] || return 0
  for a in $addrs; do is_cloudflare_ip "$a" || return 0; done
  if [[ -f "$live" ]] && openssl x509 -checkend $((30*24*3600)) -noout -in "$live" >/dev/null; then
    return 0
  fi
  local args=(certonly --webroot -w "$WEBROOT" --cert-name "$name" -d "$name"
              --key-type ecdsa --elliptic-curve secp384r1 --agree-tos --non-interactive --keep-until-expiring)
  if [[ -n "${EMAIL:-}" ]]; then args+=(--email "$EMAIL"); else args+=(--register-unsafely-without-email); fi
  log "Requesting Let's Encrypt certificate for $name (CDN line, via Cloudflare)..."
  certbot "${args[@]}" \
    || record_warning "Certificate for $name failed; the CDN line needs Cloudflare SSL mode 'Full' until it succeeds."
}

configure_final_site() {
  ARIA2_LOCATIONS=""
  FILE_SERVER_BLOCK=""
  VAULT_LOCATIONS=""
  VAULT_ORIGIN="${VAULT_ORIGIN:-}"
  if [[ "$PROFILE" == "full" ]]; then
    ARIA2_LOCATIONS="$(<"${SCRIPT_DIR}/config/nginx/site-aria2-locations.conf.template")"
    FILE_SERVER_BLOCK="$(<"${SCRIPT_DIR}/config/nginx/site-file.conf.template")"
    if [[ -n "$VAULT_ORIGIN" ]]; then
      VAULT_LOCATIONS="$(<"${SCRIPT_DIR}/config/nginx/site-file-vault.conf.template")"
    fi
  fi
  export ARIA2_LOCATIONS FILE_SERVER_BLOCK VAULT_LOCATIONS VAULT_ORIGIN

  ensure_fallback_secrets
  FALLBACK_LOCATIONS="$(<"${SCRIPT_DIR}/config/nginx/site-fallback-locations.conf.template")"
  CDN_DOMAIN="${CDN_DOMAIN:-cdn.$DOMAIN}"
  CDN_SERVER_BLOCK=""; MAIN_CDN_NAME="$CDN_DOMAIN"
  if [[ -f "/etc/letsencrypt/live/$CDN_DOMAIN/fullchain.pem" ]]; then
    CDN_SERVER_BLOCK="$(<"${SCRIPT_DIR}/config/nginx/site-cdn.conf.template")"
    MAIN_CDN_NAME=""
  fi
  export FALLBACK_LOCATIONS CDN_DOMAIN CDN_SERVER_BLOCK MAIN_CDN_NAME TLS_COMMON_SNIPPET XHTTP_BACKEND SUB_DIR HY2_PORT
  # Subscription files hold credentials: readable by nginx only.
  install -d -m 750 -o root -g "$(nginx_group)" "$SUB_DIR"

  # Block variables first so their own {{VARS}} get substituted afterwards.
  render_template "${SCRIPT_DIR}/config/nginx/site.conf.template" "$NGINX_SITE" \
    CDN_SERVER_BLOCK FALLBACK_LOCATIONS ARIA2_LOCATIONS FILE_SERVER_BLOCK VAULT_LOCATIONS VAULT_ORIGIN LISTEN_V6_80 LISTEN_QUIC_MAIN LISTEN_QUIC_FILE \
    HTTP2_DIRECTIVE BACKEND_LISTEN_PARAMS REALITY_BACKEND SERVER_NAMES DOMAIN FILE_SUBDOMAIN WEBROOT \
    FB_XHTTP_PATH XHTTP_BACKEND SUB_DIR CDN_DOMAIN MAIN_CDN_NAME TLS_COMMON_SNIPPET HY2_PORT
  if grep -q "{{" "$NGINX_SITE"; then
    die "Rendered nginx site still contains {{...}} tokens: $NGINX_SITE"
  fi
  ln -sf "$NGINX_SITE" /etc/nginx/sites-enabled/aria2_suite.conf

  render_template "${SCRIPT_DIR}/config/nginx/index.html.template" "$WEBROOT/index.html" DOMAIN
  chmod 644 "$WEBROOT/index.html"

  render_tls_snippet "$PQ_CURVES"
  if nginx -t -q 2>/dev/null; then
    log "TLS key exchange: hybrid post-quantum X25519MLKEM768 enabled."
  else
    render_tls_snippet "$CLASSIC_CURVES"
    nginx -t -q || die "nginx configuration test failed."
    record_warning "nginx's OpenSSL lacks ML-KEM (needs OpenSSL >= 3.5): website uses classical P-384/X25519. The proxy itself (Xray) is still post-quantum."
  fi
  systemctl restart nginx
  log "nginx ready: TLS backend on ${REALITY_BACKEND} (PROXY protocol), HTTP/3 on UDP 443."
}

main() {
  parse_args "$@"
  install_packages
  detect_capabilities
  # With an existing certificate, switch to the new site first: it serves
  # /.well-known/acme-challenge/ on port 80 for every name, whereas older layouts
  # proxied file.<domain> entirely to FileBrowser and broke HTTP-01 validation.
  if [[ -f "/etc/letsencrypt/live/$DOMAIN/fullchain.pem" ]]; then
    CERT_FULLCHAIN="/etc/letsencrypt/live/$DOMAIN/fullchain.pem"
    CERT_PRIVKEY="/etc/letsencrypt/live/$DOMAIN/privkey.pem"
    export CERT_FULLCHAIN CERT_PRIVKEY
    configure_final_site
  fi
  obtain_or_renew_cert
  obtain_cdn_cert
  configure_final_site
}

main "$@"
