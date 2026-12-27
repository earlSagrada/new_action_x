# Fallback lines and automatic switching

**TL;DR:** the server offers up to four lines. The client probes them and switches by itself when one is blocked. Import the **subscription** once; it updates itself.

| Line (name in the client) | Path through the network | Helps when |
|---|---|---|
| `REALITY-<domain>` | VLESS + REALITY + Vision, TCP 443, direct to the server IP | normal days (fastest) |
| `XHTTP-TLS-<domain>` | VLESS + XHTTP over the site's real TLS (nginx), TCP 443, same IP | REALITY/Vision traffic is singled out |
| `XHTTP-CDN-<domain>` | the same XHTTP line, but through Cloudflare (`cdn.<domain>`) | **the server IP itself is blocked** |
| `HY2-<domain>` | Hysteria2 (QUIC), UDP 2443, same IP | TCP is throttled/reset; also works in every Shadowrocket version |

- The three VLESS lines share the UUID and the post-quantum VLESS Encryption (ML-KEM-768). Cloudflare therefore cannot read the CDN line's traffic, even though it terminates the outer TLS.
- Hysteria2 is protected by QUIC TLS 1.3 with a 32-character password.
- Only the CDN line survives an IP block, because every other line uses the same IP.

## Show the subscription URLs

```bash
sudo new-action-x --show      # prints the REALITY link, then the subscription URLs
```

- `https://<domain>/sub/<token>.txt` is the standard subscription (base64 list of all share links). Use it for **Shadowrocket** and **v2rayN**.
- `https://<domain>/sub/<token>-xray.json` is a complete Xray client config with automatic switching (balancer `leastPing`, probed every minute).
- When the CDN line is active, the same files are also available via `https://cdn.<domain>/sub/...`.
- The token is a secret. Anyone who has it can use the proxy.

## Enable the CDN line (one-time, in Cloudflare)

1. In DNS, add an `A` record `cdn` pointing to the server IP, with **Proxied (orange cloud)**. The main domain and `file.` stay grey.
2. Under SSL/TLS, choose **Full (strict)** (recommended) or **Full**. Do not use "Flexible".
   - On the next `--update`, the installer gets a separate Let's Encrypt certificate for `cdn.` (HTTP-01 works through Cloudflare), so strict mode validates.
   - Until that certificate exists, Cloudflare returns 526 in strict mode.
   - It is a separate lineage, so a Cloudflare problem can never stop the main certificate from renewing.
3. Under Network, make sure **gRPC** and **WebSockets** are on. They are on by default.
4. Run `sudo new-action-x --update`. The CDN line now appears in the subscription, and `xray-check` tests it through Cloudflare.

## Shadowrocket (iOS)

1. Tap `+` → Type **Subscribe** → paste the `.txt` URL → Done. The 3–4 lines appear.
2. Open Config → current config → **Proxy Group** → `+`:
   - Type **fallback** (or **url-test** for the fastest line);
   - Select the lines (or a regex on `<domain>`);
   - Test URL `http://www.gstatic.com/generate_204`;
   - Interval 300 s.
3. Select that group on the home screen.

⚠ To verify: the exact menu labels may differ by version.

**If the VLESS lines fail but `HY2-…` works:** this Shadowrocket version does not support VLESS Encryption (`mlkem768x25519plus`) yet. The group then uses Hysteria2 automatically.

## v2rayN (Windows)

**Option A (recommended, works with TUN mode): a policy group**

1. Go to Subscription group → Subscription settings → Add → paste the `.txt` URL → Update subscription.
2. Select all lines → Add policy group, then choose **Fallback** or **LeastPing**. ⚠ To verify: exact menu name in 7.25. The feature exists (`menuAddPolicyGroup`).
3. Set the group as the active server.

**Option B: a complete config**

1. Download the `-xray.json` file.
2. Go to Servers → **Add custom configuration server**:
   - choose the file;
   - Core: Xray;
   - Socks port **10810**.
3. Set it as the active server.

The file is regenerated on every `--update`. Re-download it after a key rotation.

## Verification on the server

`sudo xray-check` → section "Fallback lines" connects through every line exactly as a client does (real domain, real ports, Cloudflare for the CDN line).

## Notes

- **Why UDP 2443 and not 443?** nginx serves HTTP/3 on UDP 443. Moving Hysteria2 to 443 would mean dropping HTTP/3 from the site. To change the port, set `HY2_PORT` before running the installer; the firewall follows.
- **XHTTP backend.** The XHTTP backend listens on `127.0.0.1:10443` only. nginx forwards it with `grpc_pass`.
- **Subscription files.** They live in `/var/lib/new_action_x/sub/` (root:www-data 0640). They are not logged (`access_log off`).
