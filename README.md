# NEW_ACTION_X

One command turns a fresh Debian/Ubuntu VPS into a hardened **Xray VLESS + REALITY**
server (optionally with a website, **Aria2/AriaNg** and **FileBrowser**), with the strongest
practical defaults: post-quantum hybrid key exchange, least-privilege services, a
default-deny firewall and a self-test at the end.

```bash
curl -fsSLO https://raw.githubusercontent.com/earlSagrada/new_action_x/main/install.sh
sudo bash install.sh
```

A menu opens (arrow keys + Enter). Every question is asked **up front** — domain, optional
email, transport, encryption level, SSH hardening — then DNS/ports are checked and you get
one confirmation screen. After that the install runs unattended (3–8 min) and ends with a
summary: your VLESS link + QR code, passwords, self-test result and next steps.

Afterwards the menu is always one command away: `sudo new-action-x`.

---

## Before you start

1. A Debian 11+ / Ubuntu 22.04+ VPS with root access.
2. A domain with an **A record pointing to the VPS** (for the full install also
   `file.<domain>`). In Cloudflare the records must be **DNS only (grey cloud)** —
   see [docs/cloudflare-setup.md](docs/cloudflare-setup.md). The installer checks this.
3. In your cloud provider's firewall / security group allow **TCP 80, TCP 443, UDP 443**
   and your SSH port.

## Architecture ("REALITY self-steal")

```
                    ┌──────────────────────── VPS ───────────────────────────┐
client ──TCP 443──▶ │ Xray VLESS+REALITY ── authenticated ──▶ Internet        │
browser/probe ────▶ │        └─ everything else ─PROXY protocol─▶ nginx       │
                    │                                   127.0.0.1:8443 (TLS)  │
browser ─UDP 443──▶ │ nginx HTTP/3 ─▶ website · /ariang · /jsonrpc · file.*   │
                    └─────────────────────────────────────────────────────────┘
```

* REALITY uses **your own domain and real Let's Encrypt certificate** as its camouflage
  target. The SNI matches the server IP, the port is the standard 443, and anyone who
  is not a proxy client (browser, active prober) gets your real website.
  The old layout (fake `www.cloudflare.com` SNI on non-Cloudflare IP + port 8500) was
  easy to fingerprint and is migrated automatically by `--update`.
* nginx only listens on loopback for TCP, so there is a single public TCP service.
  Real client IPs reach nginx via PROXY protocol (fail2ban keeps working).

## Security model

| Area | What the installer does |
|------|-------------------------|
| Proxy crypto (standard) | REALITY TLS 1.3 with **hybrid X25519MLKEM768** key exchange (uTLS `chrome` fingerprint), AES-GCM/ChaCha20. |
| Proxy crypto (paranoid) | + **VLESS Encryption `mlkem768x25519plus`** (encrypted, forward-secret hybrid ML-KEM-768 + X25519 exchange inside REALITY, **authenticated with ML-KEM-768**) + **ML-DSA-65** REALITY signatures (post-quantum server authentication). Uses an RSA-3072 certificate so the chain is long enough (≥ 3500 B) to carry the signature; ML-DSA is skipped automatically otherwise. Links are ~4.5 KB (no QR code). **Recommended since Dec 2026.** |
| Website TLS | TLS 1.3 only. Hybrid PQ groups first (X25519MLKEM768, SecP384r1MLKEM1024) when nginx's OpenSSL ≥ 3.5; classical-only clients get P-384 before X25519/P-256. ECDSA **P-384** cert (RSA-3072 in paranoid mode), HSTS, no session tickets / 0-RTT. |
| Kernel | MPTCP disabled (Oct 2026 remote-root bug), `tcp_migrate_req=0`, BBR, no ICMP redirects; Xray ≥ 26.10.31 enforced. |
| Updates | `unattended-upgrades` on; pending security updates applied during install. |
| Firewall | ufw default-deny; allows only SSH (auto-detected ports), 80/tcp, 443/tcp, 443/udp. |
| SSH | Optional key-only login (offered only if a key is installed, validated with `sshd -t`). |
| fail2ban | `sshd`, `nginx-probe` (scanner URLs only), `recidive`. No REALITY jail on purpose. |
| Services | Xray runs as `xray`, aria2/FileBrowser as `www-data`, all with systemd sandboxing. Xray blocks private/loopback destinations (also when reached via a domain name) and BitTorrent. |
| Egress | One consistent exit address (IPv4 preferred, IPv6 only as fallback); server-side DNS via DoH (1.1.1.1 / 8.8.8.8). Client-side WebRTC/DNS/fingerprint advice: [docs/client-privacy.md](docs/client-privacy.md). |
| Secrets | Stored root-only in `/etc/new_action_x/` (never in the git checkout or the log). FileBrowser gets a random 20-char admin password. Xray access log is off. |
| Supply chain | Xray via the official installer (SHA-256 verified), FileBrowser release verified against its checksum file. |

### Why hybrid, not "pure post-quantum"?

On 2026-11-30 Anthropic published an AI-discovered **quantum** algorithm against
structured lattices. The Cryptography Incident Review Group (<https://cirg.org>) found it
far *less* practical than existing attacks at the ML-KEM/ML-DSA parameters, so they remain
sound, but it shows lattice schemes deserve caution. A hybrid exchange
(X25519 + ML-KEM-768) stays secure as long as **either** part holds, so this project
never removes the classical half of a key exchange.

### December 2026: move away from 256-bit elliptic curves

On 2026-12-01 the NSA, CISA and ONCD reported undisclosed AI-found advances against
"some cryptographic systems currently in use" and urged an immediate move to
post-quantum cryptography; the NSA advisory flags elliptic curves other than P-384/P-521
and EdDSA, but not RSA. Hybrid key exchange still protects confidentiality, but
**authentication** that relies only on X25519 is the weak spot. Hence:

* paranoid mode authenticates the inner VLESS layer with ML-KEM-768 (REALITY keeps its
  X25519 check, so server authentication is hybrid across the two layers) and adds
  ML-DSA-65 signatures; existing paranoid installs upgrade on `--update` (clients must
  re-import the link);
* the website prefers P-384 for classical clients and uses a P-384 (or RSA-3072)
  certificate.

## Command reference

```bash
sudo new-action-x                   # menu
sudo new-action-x --full   --domain example.com [--email you@example.com]
sudo new-action-x --xray   --domain example.com          # proxy + decoy site only
sudo new-action-x --update                               # keep keys/passwords, apply fixes
sudo new-action-x --update-no-xray
sudo new-action-x --show                                 # link + QR again
sudo new-action-x --check                                # same as: sudo xray-check
sudo new-action-x --rotate-keys                          # new UUID/keys
sudo new-action-x --show-rpc-token
sudo new-action-x --reset-fb-password
```

Options: `--protocol vision|xhttp`, `--paranoid` / `--standard`, `--ssh-keys-only`,
`--no-firewall`, `--yes` (no questions; needs `--domain`), `--force` (ignore failed
preflight). See [BitTorrent and magnet links](#bittorrent-and-magnet-links) for the aria2 opt-in.

### Transports

* **Vision** (default) — VLESS + REALITY + `xtls-rprx-vision`, fastest and most mature.
* **XHTTP** — VLESS + REALITY + XHTTP (random path), different traffic shape.

Both run on TCP 443. Switch with `sudo new-action-x --update --protocol xhttp`
(keys are kept, clients need the new link).

### Clients

Import the link/QR into an Xray-core based client (v2rayN, v2rayNG, Hiddify, Streisand,
Shadowrocket, Mihomo…). Paranoid links need a client with Xray-core ≥ 25.9 and are too
long for a terminal QR code — copy the text from `--show`.

## Health check

`sudo xray-check` verifies services, Xray version, config, listeners, MPTCP, firewall,
certificate expiry, that browsers see a normal HTTPS site through REALITY, and finally
starts a temporary local client and makes a real request through the proxy.
It runs automatically at the end of every install/update.

`bash bin/ip-check.sh` (any server, no root, no login) tells whether the public IPv4 passes
the UK geo checks of BBC iPlayer and ITVX. It asks each service's playback API directly:
BBC answers `geolocation` and ITV `403 geoblock` for blocked IPs. Exit code 0 = both pass.
ITVX additionally rejects datacenter IPs at playback ("Using a VPN?", ITV-1T-102); the
`hosting=yes` field flags such IPs (the Vultr London IP tested in Dec 2026 is one).

To get a different Vultr IP, `python tools/vultr_ip_hunt.py hunt` (on your PC, needs
`VULTR_API_KEY` and your SSH key in ssh-agent) creates cheap probe instances, runs
`ip-check` on each, deletes the ones that fail, and opens a separate Edge/Chrome profile
that browses through the first one that passes, so you can test ITVX playback logged in.
It only ever deletes instances it created (tag `nax-probe`); `keep <id>` makes one
permanent. Results are logged to `%LOCALAPPDATA%\nax-ip-hunt\results.csv`.

In Dec 2026 every Vultr London IP tried (9 IPs, 7 ranges) failed ITVX's VPN check, while UK
ISP ("static residential") proxies worked. So ITVX can leave through such a proxy while
everything else stays direct:

```bash
echo 'host:port:user:pass' | sudo new-action-x --set-uk-exit   # or run it and type the line
sudo new-action-x --clear-uk-exit
```

Only `itv.com`, `itvx.com` and `itvstatic.com` use it (`UK_EXIT_DOMAINS` in `modules/xray.sh`).
The credentials are stored in `/etc/new_action_x/secrets/uk_exit_proxy` and kept by
`--update`. Test a proxy in a browser first with `python tools/vultr_ip_hunt.py proxy <n>`
(reads `%LOCALAPPDATA%\nax-ip-hunt\uk-proxies.txt`, one `host:port:user:pass` per line).

## AriaNg / FileBrowser

* AriaNg: `https://<domain>/ariang/` → *AriaNg Settings → RPC*: host `<domain>`,
  **port 443 (not the default 6800)**, protocol HTTPS, path `/jsonrpc`,
  secret from the summary (`--show-rpc-token`). AriaNg stores this per browser.
* FileBrowser: `https://file.<domain>/`, user `admin`, password from the summary.
  Downloads from aria2 land in `/var/www/<domain>/downloads` and appear there.

### BitTorrent and magnet links

AriaNg uses HTTPS for RPC, but aria2 connects to trackers and peers directly from the
VPS, not through nginx or Xray. Fresh installs disable DHT and automatic `.torrent`
following. aria2 also disables UDP trackers when DHT is off, so a magnet with only
`udp://` trackers cannot find peers through them. If your VPS provider permits
BitTorrent and you have permission to download the content, opt in on an existing
full install:

```bash
sudo env ARIA2_ENABLE_BT=true new-action-x --update-no-xray
```

Updates keep the setting unless you explicitly pass `ARIA2_ENABLE_BT=false` with the
same command. Enabled installs use TCP 51413 for inbound peers and UDP 51413 for
DHT and UDP trackers. For inbound connectivity, allow those ports in both the VPS
firewall and the provider's security group; the installer does not open them.
Do not open RPC port 6800.

If a magnet stays at `0 B` or waits for metadata, try a well-seeded public torrent you
are allowed to download. Its `.torrent` file already contains the metadata and can
help distinguish a magnet discovery problem from a stalled swarm. While the task is
active, check the settings and local listeners on the VPS:

```bash
sudo grep -E '^(enable-dht|follow-torrent|listen-port|dht-listen-port|dht-file-path)=' /etc/aria2/aria2.conf
sudo ss -ltnup 'sport = :51413'
sudo journalctl -u aria2 -n 50 --no-pager
```

### Vault web app (optional, Vercel)

[`web/`](web/) is a React front end for FileBrowser that runs on Vercel, for networks
that block the VPS domain but not `*.vercel.app`. Listings, login, rename and shares go
through a small same-origin proxy on Vercel; videos, downloads and uploads go straight to
`file.<domain>` (short-lived share links, resumable tus uploads). Allow the app's origin
for direct uploads with:

```bash
sudo new-action-x --update-no-xray --vault-origin https://<app>.vercel.app --yes
```

Without it, uploads still work through Vercel (slower, counts against Vercel's quota).
Setup and details: [web/README.md](web/README.md).

## Files

| Path | Content |
|------|---------|
| `/etc/new_action_x/` | `client.json`, `vless_link.txt`, `xray_qr.png`, `secrets/`, `install.env` (root only) |
| `/usr/local/etc/xray/config.json` | Xray config (`root:xray 640`) |
| `/etc/nginx/sites-available/aria2_suite.conf` | nginx site; TLS settings in `/etc/nginx/snippets/new-action-x-tls.conf` |
| `/etc/aria2/aria2.conf`, `/etc/filebrowser/` | aria2 / FileBrowser config |
| `/etc/fail2ban/jail.d/new-action-x.conf` | fail2ban jails |
| `/etc/sysctl.d/99-new-action-x.conf` | kernel settings |
| `/var/log/new_action_x/` | install logs (root only) |

## Development

Scripts live in `modules/` (one per component, all idempotent) and are orchestrated by
`install.sh`; `modules/ui.sh` (whiptail with plain-prompt fallback) and
`modules/preflight.sh` are sourced. Run `shellcheck -x install.sh modules/*.sh bin/*.sh`
before committing. Set `NAX_PLAIN_UI=1` to force plain prompts.

Design principles, lessons learnt and history: [docs/notes/](docs/notes/) (start with
[2026-11-30-security-hardening.md](docs/notes/2026-11-30-security-hardening.md)).

## Licence

MIT
