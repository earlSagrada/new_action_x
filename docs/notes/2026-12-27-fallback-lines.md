# Session notes — 2026-12-27: PQ news check, fallback lines with automatic switching

Commit `2ae33f2`. User guide: [../fallback-lines.md](../fallback-lines.md). No secrets are recorded here.

## 1. PQ / elliptic-curve news, 2026-12-03 → 12-27 (what changed)

- Anthropic (found in Oct) and OpenAI (confirmed in Nov) say they found math weaknesses in "some internet cryptography". Both say it is not an immediate public threat and does not affect the NIST PQ standards. They issued a joint statement on 12-05.
  - Source: Crypto Briefing, 12-18 (secondary).
- The NYT (12-08) reported that the weakness may affect only a weaker class of curves. The algorithm is still not public. Polymarket put "elliptic-curve weakness" at ~65% (12-18). **Unknown / unconfirmed.**
- A preprint (Kaiyi Zhang, Tsinghua, made with GPT-6.3 Astra) claims a subexponential classical ECDLP algorithm. The paper itself says 256-bit curves face no immediate threat.
- CIRG has published no new statement since 11-30. Magnolia, a public PQ CA operated by Geomys, launched on 12-17, but browsers do not trust ML-DSA certificates yet. Xray v26.12.22 removed the outbound `vnext` form.
- **Conclusion:** the 12-03 configuration still matches public knowledge, so no crypto changes are needed.

## 2. Fallback lines (same VPS, client-side switching)

The user's clients are Shadowrocket and v2rayN 7.25.6 (Xray 26.12.22, mihomo, sing-box). A second VPS was declined for now.

| Line | Server side | Survives an IP block? |
|------|-------------|------------------------|
| REALITY + Vision | unchanged, TCP 443 | no |
| XHTTP over TLS | nginx (`grpc_pass`) → Xray `127.0.0.1:10443`; same UUID and VLESS Encryption | no |
| XHTTP via CDN | the same inbound, reached through Cloudflare via `cdn.<domain>` | **yes** (only this one) |
| Hysteria2 | Xray native `protocol: hysteria`, UDP 2443; masquerade = static decoy site | no |

**Clients**
- Subscription: `/sub/<token>.txt` (base64 share links).
- Full Xray client config: `/sub/<token>-xray.json`. It uses observatory + `leastPing` balancer, with `fallbackTag` REALITY.
- Files live in `/var/lib/new_action_x/sub/` (root:www-data 0640).

**Design decisions**
- **One XHTTP inbound serves both the direct line and the CDN line.** When Cloudflare connects with SNI `cdn.<domain>`, the name is not in REALITY's serverNames, so REALITY forwards the connection to nginx. The main server block lists `cdn.<domain>`.
- **Cloudflare SSL mode is Full, not strict.** The origin certificate does not need `cdn.`, because the inner VLESS Encryption (ML-KEM-768) authenticates the server. This also keeps `cdn.` out of the Let's Encrypt certificate: one bad name stops the whole certificate from renewing (lesson of 2026-11-30).
- **The CDN line is offered only once** `cdn.<domain>` resolves to Cloudflare IPs (`detect_cdn`). Otherwise a warning tells the user what to do.
- **Hysteria2 runs on UDP 2443, not 443.**
  - UDP 443 is nginx's HTTP/3.
  - 8443 is treated as a legacy port, and `remove_legacy_rules` deletes its ufw rules on every run.
- **Xray (user `xray`) cannot read Let's Encrypt's root-only key.** `sync_xray_tls` copies the certificate to `/usr/local/etc/xray/tls` (root:xray 0640), and the certbot deploy hook re-copies it and restarts Xray on renewal.
- **Secrets** (`fallback_xhttp_path`, `hysteria2_password`, `subscription_token`) live in `secrets/` and are shared by nginx.sh and xray.sh via `ensure_fallback_secrets`.
- **v2rayN custom config uses SOCKS 10810.** 10808 is v2rayN's own port.
- **Shadowrocket support for `mlkem768x25519plus` is unknown.** Hysteria2 always works there, so the fallback group still has a working line.

## 3. Verification

- **Prototype** (temporary ports): Hysteria2 with the LE certificate; XHTTP behind nginx `grpc_pass` in modes auto, packet-up and stream-one.
- **Isolated harness** on the VPS, using a copy of the production keys:
  - each line connects;
  - full config via SOCKS and HTTP;
  - REALITY pointed at a dead port → the balancer switched (3/3 requests OK);
  - wrong Hysteria2 password → rejected.
- **Production:** `xray-check` all OK, including the new "Fallback lines" section. The firewall allows 2443/udp.
- **External, from the Windows PC:**
  - subscription 200, wrong token 404;
  - REALITY, XHTTP-TLS and HY2 each work;
  - the full auto-switch config works, also with REALITY broken.
- **Not tested:** the CDN line, which needs the Cloudflare record, and the client UIs (Shadowrocket and v2rayN menus).

## 4. Pitfalls

- **The VPS checkout had an uncommitted `modules/aria2.sh` change** (another session). The bootstrap then silently skips `git pull` ("Local changes … not updating"), so the first `--update` ran OLD code. The fix was `git stash; git pull --ff-only; git stash pop` after checking that the diff was identical to the local uncommitted one.
  - Lesson: after `--update`, confirm `git log -1` on the VPS.
- **Test harnesses that `sed`-extract function ranges from xray.sh** also need the constants defined above them (`UK_EXIT_DOMAINS`).
- **The Xray docs show `"method": "hysteria"`** in the transport example. The working key is `streamSettings.network: "hysteria"`.

## 5. Follow-up (same day): YouTube via the UK residential exit, CDN certificate

**YouTube via `uk-exit`** (commit `3fe62f4`)
- `UK_EXIT_DOMAINS` now also covers `youtube.com`, `youtu.be`, `youtube-nocookie.com`, `youtubekids.com`, `googlevideo.com`, `ytimg.com`, `ggpht.com`, `youtubei.googleapis.com` (the app API) and `youtube.googleapis.com`.
- YouTube signs each video URL for the IP that fetched the page or API. If only part of the traffic went through the proxy, playback would fail with 403.
- UDP to these domains is routed to `block`, because the HTTP proxy cannot carry QUIC. Apps then fall back to TCP immediately.
- Cost: IPRoyal static residential is "Unlimited traffic" (Fact, iproyal.com). The proxy (Glide, Glasgow, AS42689) measured ~65 Mbit/s from the VPS, which is enough for 4K.
- Verified from the Windows PC through all four lines:
  - `redirector.googlevideo.com/report_mapping` shows `2.216.x.x` (the residential IP);
  - other sites still see the VPS IP;
  - youtube.com returns 200.

**Reverted the same day** (commit `Revert "feat(xray): route YouTube…"`): even through the residential IP, YouTube still showed the "confirm you're not a bot" check. The user decided to keep only ITVX on `uk-exit`.
- Inference: YouTube's bot check also weighs factors other than the IP type, for example a shared or flagged residential IP, the account, or the browser.

**CDN certificate** (commit `a04e584`)
- The user created `cdn.<domain>` with Cloudflare SSL mode Full (strict), which gave 526.
- `cdn.<domain>` now gets its own Let's Encrypt lineage (HTTP-01 works through Cloudflare) and its own server block. The shared TLS settings moved to `new-action-x-tls-common.conf`.
- The deploy hook copies only the **main** lineage to Xray. Otherwise a cdn renewal would replace the Hysteria2 certificate with one for the wrong name.
- The installer's self-test right after the certificate was issued showed a CDN failure; a re-run a minute later passed. ⚠ Unknown whether this was timing or something else; the first `xray-check` after any cdn change may need a retry.

**Incident:** a `grep` on the update output printed the subscription token. The token was rotated (delete `secrets/subscription_token`, then `--update`); the old URLs return 404.
- Lesson: always pipe installer output through a redaction `sed` for `sub/<token>`.

## 6. Open items

- Confirm in practice that Shadowrocket accepts VLESS Encryption on the VLESS lines.
- Optional: a probe from inside China, to learn *how* the line gets blocked (IP vs protocol), which would show which lines really matter.
