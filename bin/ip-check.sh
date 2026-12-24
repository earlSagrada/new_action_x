#!/usr/bin/env bash
# Checks whether this server's public IPv4 passes the UK geo checks of BBC iPlayer and ITVX.
# No login needed: both services answer the geo question before asking for an account.
#   BBC  mediaselector: "geolocation" = blocked, a "media" list = allowed.
#   ITVX simulcast playlist: 403 "geoblock" = blocked, 401 "No user auth token" = allowed.
# ITVX also blocks VPN/datacenter IPs at playback (error ITV-1T-102) even when the geo check
# passes, so "itv_geo=PASS" is necessary but not sufficient. The "hosting" line (ip-api.com)
# shows whether the IP is listed as a datacenter IP, which is what that second check catches.
# Usage: ip-check [--quiet]. Last line: "RESULT ip=<ip> hosting=yes|no bbc=... itv_geo=...".
# Exit code 0 = both geo checks PASS. Runs as any user; needs curl.
set -uo pipefail

QUIET=false
[[ "${1:-}" == "--quiet" ]] && QUIET=true
say() { $QUIET || printf '%s\n' "$*"; }

UA='Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0 Safari/537.36'
BBC_URL='https://open.live.bbc.co.uk/mediaselector/6/select/version/2.0/mediaset/pc/vpid/bbc_one_london/format/json'
ITV_URL='https://simulcast.itv.com/playlist/itvonline/ITV'
ITV_BODY='{"user":{"entitlements":[],"itvUserId":""},"device":{"manufacturer":"Firefox","model":"120","os":{"name":"Windows","version":"10","type":"desktop"}},"client":{"version":"4.1","id":"browser","supportsAdPods":true,"service":"itv.x","appversion":"2.4.0"},"variantAvailability":{"player":"dash","featureset":{"min":["mpeg-dash","widevine"],"max":["mpeg-dash","widevine","inband-ttml"]},"platformTag":"dotcom"}}'

# Akamai (ITV) sometimes stalls a first request from a new IP, so each check retries.
fetch() {
  local out i
  for i in 1 2 3; do
    out="$(curl -s -4 --max-time 20 -A "$UA" -H 'Accept-Language: en-GB' -w '\n%{http_code}' "$@" 2>/dev/null)"
    [[ "${out##*$'\n'}" != "000" ]] && { printf '%s' "$out"; return 0; }
    sleep $((i * 3))
  done
  printf '\n000'
}

info="$(curl -s -4 --max-time 10 https://ipinfo.io/json 2>/dev/null || true)"
ip="$(grep -oP '"ip":\s*"\K[^"]+' <<<"$info" || true)"
say "IP:      ${ip:-unknown}  $(grep -oP '"country":\s*"\K[^"]+' <<<"$info" || true)  $(grep -oP '"org":\s*"\K[^"]+' <<<"$info" || true)"

flags="$(curl -s -4 --max-time 10 'http://ip-api.com/json/?fields=hosting,proxy' 2>/dev/null || true)"
case "$flags" in
  *'"hosting":true'*) hosting=yes ;;
  *'"hosting":false'*) hosting=no ;;
  *) hosting=unknown ;;
esac
say "Hosting: $hosting (datacenter IP per ip-api.com; ITVX blocks these as VPN)"

r="$(fetch "$BBC_URL")"; code="${r##*$'\n'}"; body="${r%$'\n'*}"
if [[ "$body" == *'"media"'* ]]; then bbc=PASS
elif [[ "$body" == *'"geolocation"'* ]]; then bbc=FAIL
else bbc=ERROR; fi
say "BBC:     $bbc (HTTP $code)"
[[ "$bbc" == ERROR ]] && say "         $(head -c 200 <<<"$body" | tr -d '\n')"

r="$(fetch -X POST -H 'Content-Type: application/json' -H 'Accept: application/vnd.itv.online.playlist.sim.v3+json' -d "$ITV_BODY" "$ITV_URL")"
code="${r##*$'\n'}"; body="${r%$'\n'*}"
if [[ "$body" == *geoblock* ]]; then itv=FAIL
elif [[ "$code" == 401 || "$code" == 200 ]]; then itv=PASS
else itv=ERROR; fi
say "ITV geo: $itv (HTTP $code)"
[[ "$itv" == ERROR ]] && say "         $(head -c 200 <<<"$body" | tr -d '\n')"

echo "RESULT ip=${ip:-unknown} hosting=$hosting bbc=$bbc itv_geo=$itv"
[[ "$bbc" == PASS && "$itv" == PASS ]]
