#!/usr/bin/env bash
# Preflight checks. Sourced by install.sh; fills PF_OK / PF_WARN / PF_ERR arrays.

PF_OK=(); PF_WARN=(); PF_ERR=()

_ip2int() {
  local a b c d
  IFS=. read -r a b c d <<<"$1"
  echo $(( (a << 24) | (b << 16) | (c << 8) | d ))
}

_ip_in_cidr() {
  local ip="$1" net="${2%/*}" bits="${2#*/}"
  local mask=$(( bits == 0 ? 0 : (0xFFFFFFFF << (32 - bits)) & 0xFFFFFFFF ))
  (( ($(_ip2int "$ip") & mask) == ($(_ip2int "$net") & mask) ))
}

is_cloudflare_ip() {
  local c
  for c in 173.245.48.0/20 103.21.244.0/22 103.22.200.0/22 103.31.4.0/22 141.101.64.0/18 \
           108.162.192.0/18 190.93.240.0/20 188.114.96.0/20 197.234.240.0/22 198.41.128.0/17 \
           162.158.0.0/15 104.16.0.0/13 104.24.0.0/14 172.64.0.0/13 131.0.72.0/22; do
    _ip_in_cidr "$1" "$c" && return 0
  done
  return 1
}

# Resolve via public DNS-over-HTTPS (avoids stale local caches / /etc/hosts).
resolve_a() {
  local name="$1" out=""
  out="$(curl -fsS --max-time 6 -H 'accept: application/dns-json' \
        "https://cloudflare-dns.com/dns-query?name=${name}&type=A" 2>/dev/null \
        | jq -r '.Answer[]? | select(.type==1) | .data' 2>/dev/null || true)"
  if [[ -z "$out" ]]; then
    out="$(getent ahostsv4 "$name" 2>/dev/null | awk '{print $1}' | sort -u || true)"
  fi
  printf '%s\n' "$out" | grep -E '^[0-9.]+$' || true
}

valid_domain() {
  [[ "$1" =~ ^([a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?\.)+[a-zA-Z]{2,63}$ ]]
}

valid_email() {
  [[ -z "$1" || "$1" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]]
}

_port_owner() {
  # $1 = t|u, $2 = port. Prints process names bound to that port (any address).
  { ss -H -"${1}"lnp "sport = :$2" 2>/dev/null | grep -oE 'users:\(\("[^"]+' | sed 's/users:(("//' | sort -u | tr '\n' ' '; } || true
}

_check_dns() {
  local name="$1" ip="$2" addrs a
  addrs="$(resolve_a "$name")"
  if [[ -z "$addrs" ]]; then
    PF_ERR+=("$name has no A record yet. Create it (grey cloud / DNS only) pointing to ${ip:-this server}.")
    return
  fi
  for a in $addrs; do
    if is_cloudflare_ip "$a"; then
      PF_ERR+=("$name resolves to Cloudflare ($a): turn the orange cloud OFF (DNS only). REALITY needs a direct connection.")
      return
    fi
  done
  if [[ -n "$ip" ]] && ! grep -qx "$ip" <<<"$addrs"; then
    PF_ERR+=("$name resolves to ${addrs//$'\n'/ } but this server is $ip.")
    return
  fi
  PF_OK+=("$name -> ${addrs//$'\n'/ }")
}

run_preflight() {
  local profile="$1" domain="$2"
  PF_OK=(); PF_WARN=(); PF_ERR=()

  # OS / platform
  if [[ -r /etc/os-release ]]; then
    # shellcheck disable=SC1091
    . /etc/os-release
    if [[ "${ID:-}" == "debian" || "${ID:-}" == "ubuntu" || "${ID_LIKE:-}" == *debian* ]]; then
      PF_OK+=("OS: ${PRETTY_NAME:-$ID}")
    else
      PF_ERR+=("Unsupported OS '${PRETTY_NAME:-unknown}'. Debian 11+ or Ubuntu 22.04+ required.")
    fi
  fi
  command -v systemctl >/dev/null 2>&1 || PF_ERR+=("systemd is required.")
  case "$(uname -m)" in
    x86_64|aarch64|armv7l) PF_OK+=("Architecture: $(uname -m)") ;;
    *) PF_ERR+=("Unsupported CPU architecture: $(uname -m)") ;;
  esac

  # Domain / DNS
  local ip=""
  ip="$(public_ipv4 || true)"
  if [[ -n "$ip" ]]; then PF_OK+=("Public IPv4: $ip"); else PF_WARN+=("Could not detect the public IPv4 (no outbound HTTPS?)."); fi
  _check_dns "$domain" "$ip"
  [[ "$profile" == "full" ]] && _check_dns "file.$domain" "$ip"
  # Optional CDN fallback line: this one SHOULD be proxied by Cloudflare.
  local cdn_addrs
  cdn_addrs="$(resolve_a "cdn.$domain")"
  if [[ -z "$cdn_addrs" ]]; then
    PF_WARN+=("Optional: create cdn.$domain in Cloudflare (orange cloud) to enable the CDN fallback line.")
  elif is_cloudflare_ip "$(head -n1 <<<"$cdn_addrs")"; then
    PF_OK+=("cdn.$domain is proxied by Cloudflare (CDN fallback line)")
  else
    PF_WARN+=("cdn.$domain is not proxied by Cloudflare: turn its orange cloud ON for the CDN fallback line.")
  fi

  # Ports: 80/tcp and 443/tcp must be free or already ours.
  local p owner
  for p in 80 443; do
    owner="$(_port_owner t "$p")"
    if [[ -n "$owner" && ! "$owner" =~ ^((nginx|xray)[[:space:]]*)+$ ]]; then
      PF_ERR+=("TCP port $p is used by: $owner. Stop it first.")
    fi
  done

  # Clock (TLS and REALITY both dislike skewed clocks)
  if [[ "$(timedatectl show -p NTPSynchronized --value 2>/dev/null || echo unknown)" != "yes" ]]; then
    PF_WARN+=("System clock is not NTP-synchronised; the installer will enable time sync.")
  fi

  # Kernel MPTCP (CVE, Oct 2026) - informational, fixed by the system module.
  if [[ "$(cat /proc/sys/net/mptcp/enabled 2>/dev/null || echo 0)" == "1" ]]; then
    PF_WARN+=("Kernel MPTCP is enabled (remote-root bug class, Oct 2026). It will be disabled.")
  fi

  # Disk
  local free_mb
  free_mb="$(df -Pm / | awk 'NR==2{print $4}')"
  (( free_mb < 1024 )) && PF_WARN+=("Low disk space: ${free_mb} MB free on /.")

  return 0
}

preflight_report() {
  local out="" l
  for l in "${PF_OK[@]}";   do out+="  OK    $l"$'\n'; done
  for l in "${PF_WARN[@]}"; do out+="  WARN  $l"$'\n'; done
  for l in "${PF_ERR[@]}";  do out+="  FAIL  $l"$'\n'; done
  printf '%s' "$out"
}
