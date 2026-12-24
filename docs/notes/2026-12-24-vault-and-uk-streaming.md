# Session notes — 2026-12-15 to 2026-12-24: videos, Vault web app, UK streaming

Audience: the maintainer and future AI assistants working on this repo.
Commits: `d97ab0e` (Vault web app + `--vault-origin`), `7a01128` / `b44a13c` (`bin/ip-check.sh`),
`7616e96` (`tools/vultr_ip_hunt.py`), `80786cd` (UK exit for ITVX), `257575f` (xray-check fix).
No secrets, domains or server IPs are recorded here. Secrets live only in `/etc/new_action_x/`
on the VPS and in `%LOCALAPPDATA%\nax-ip-hunt\` on the admin PC.

---

## TL;DR

| Problem | Root cause | Fix |
|---|---|---|
| FileBrowser could not play `.AVI` | Camera files are MJPEG + PCM in AVI; no browser plays that | One-off ffmpeg transcode to H.264/AAC MP4 plus a 480p `*.small.mp4` "smooth" copy |
| Videos slow for viewers in China | London ↔ China international links, not the server (BBR and HTTP/3 already on) | 480p copies (~1 Mbps); Cloudflare CDN rejected (see §2) |
| Old `file-vault` app (Next.js on Vercel) dead and unsafe | Pointed at a deleted domain; leaked the FileBrowser **admin** token in download URLs; 4.5 MB upload cap | New `web/` app (React + Vite) on Vercel, see §3 |
| ITVX: "Using a VPN?" (ITV-1T-102) | ITVX blocks datacenter IPs. All 9 Vultr London IPs tried (7 ranges) failed | Xray routes only ITV domains through a UK ISP proxy (`--set-uk-exit`), see §4 |
| `xray-check` end-to-end test failed after an update | Xray 26.12.22 removed the VLESS outbound `settings.vnext` form | Flat outbound settings in `bin/xray-check.sh` |

## 1. Video transcoding (no repo change)

- `ffprobe` showed `mjpeg` video + `pcm_s16le` 16 kHz mono audio. About 300 of 1,800 packets per
  file were empty ("No JPEG data found"). These are harmless dropped frames from the camera.
- Both batches ran as transient units: `systemd-run --unit=… --nice=19 -p IOSchedulingClass=idle`,
  so the proxy stayed responsive on the 1-vCPU VPS.
  - HD: `libx264 -preset veryfast -crf 23`, AAC 64k, `+faststart`. Output was roughly 1/3 of the
    AVI size.
  - 480p: `scale=-2:480 -crf 26 -maxrate 1M -bufsize 2M`, AAC 48k. 46 files came to 426 MB.
- Write to a `.part` file, then `chown www-data` and rename; skip files that already exist. Check
  the result by comparing durations (all 46 matched within 0.5 s).

## 2. Why not Cloudflare CDN for China

- Only `file.<domain>` could be orange-clouded. The main domain must stay grey (DNS only) for
  REALITY.
- The free plan has no mainland-China nodes (that needs Enterprise plus ICP), so it is often slower.
- Cloudflare's terms restrict serving video from the plain CDN.

## 3. Vault (`web/`)

Architecture ("option C"): the app is static on Vercel. Small API calls (login, listings,
rename/move/copy/delete, shares, thumbnails, search) go through an allow-listed same-origin
Vercel Function (`web/api/fb.ts`). Big transfers go straight to the VPS. Details: `web/README.md`.

Lessons:

- **FileBrowser takes the login token only in the `X-Auth` header.** `<video>`, `<img>` and
  downloads therefore use short-lived share links (6 h, one per file, reused).
- **Folder shares must end with `/`.** FileBrowser roots a share at `filepath.Dir(path)`, so a share
  of `/dir` exposes the **parent** folder. Verified on a throwaway instance; `createShare` enforces it.
- Put the proxied path in a query parameter (`_fb=`), not a header. With a header every call had
  the same URL, so the browser cache mixed up responses (a JPEG thumbnail was parsed as JSON).
- Uploads use FileBrowser's tus endpoints (POST/HEAD/PATCH). FileBrowser drops an idle unfinished
  upload after 3 minutes, so retries stay below that. Direct-to-VPS uploads need CORS, which
  `--vault-origin` adds for `/api/tus/` only, using server-level `add_header` with variables so the
  TLS snippet's headers are still inherited. If the direct path fails, uploads fall back to the
  Vercel proxy in 3 MB chunks (Vercel's body limit is 4.5 MB).
- Vercel warns about `VITE_*` variables ("exposed to the browser"). For `VITE_FILEBROWSER_URL` that
  is intended: click **Change to Config**, keep the prefix. It is read at build time, so redeploy.
- Projects deployed with `vercel deploy` (CLI) must be connected to Git first. **Redeploy** rebuilds
  the old source; use **Create Deployment** from `main` instead.
- `*.vercel.app` is generally DNS-poisoned in mainland China (⚠ not tested in this session). It
  helps on networks that block the VPS domain but not Vercel.

Testing without Node on the admin PC: build on the VPS in `/tmp`. A small Node harness emulated
Vercel (static files + `api/fb.ts` via esbuild) and the planned nginx CORS. A throwaway FileBrowser
(port 8099, copied test files) and Playwright through an SSH tunnel ran the real UI flows,
including a forced proxy outage in the middle of an upload; the result was byte-identical.

## 4. UK streaming: BBC iPlayer and ITVX

**Geo check (no login needed).** `bin/ip-check.sh` asks the playback APIs directly:

| Service | Blocked IP | Allowed IP |
|---|---|---|
| BBC mediaselector (`bbc_one_london`) | `{"result":"geolocation"}` | a `media` list |
| ITVX simulcast playlist (POST) | `403 {"error":"geoblock"}` | `401 No user auth token` |

It was calibrated with a London VPS (pass) and a German home IP (fail). Akamai sometimes stalls the
first request from a new IP, so the script retries. `curl` to `www.itv.com` always returns `000`
(Akamai blocks curl itself), even from a home line, so that page is no use as a signal.

**The geo check is not enough for ITVX.** ITVX also runs a VPN/datacenter check at playback that
needs a logged-in account. Evidence (2026-12-24):

- Every Vultr London IP tried (9 IPs in 7 /16 ranges, AS20473) passed BBC and the ITV geo check,
  but failed playback with ITV-1T-102.
- All of them are `hosting: true` on ip-api.com. The admin's home IP is `hosting: false`.
- UK ISP ("static residential") proxies from IPRoyal (Sky UK, `hosting: false`) played ITVX.
- The proxy protocol (VLESS/REALITY) is irrelevant: ITVX sees only the server's egress IP.

Conclusion (inference, strong): ITVX blocks datacenter ASNs as a whole, so re-rolling Vultr IPs
does not help. `tools/vultr_ip_hunt.py` (probe instances tagged `nax-probe`, auto-delete, manual
browser test) is kept for other services. Only one Vultr IP was needed at a time; each probe cost
under $0.01.

**Fix:** `new-action-x --set-uk-exit` reads `host:port:user:pass` from stdin into
`secrets/uk_exit_proxy`. `render_config` then adds an HTTP outbound `uk-exit` and routes
`itv.com`, `itvx.com` and `itvstatic.com` through it (`UK_EXIT_DOMAINS` in `modules/xray.sh`).
Everything else stays direct. It was verified with a throwaway Xray instance (SOCKS inbound and
the live routing) and `loglevel: info` ("taking detour [uk-exit]"). Test a proxy in a browser first
with `python tools/vultr_ip_hunt.py proxy <n>`. Chromium cannot take proxy credentials on the
command line, so the tool runs a local forwarder that adds them.

## 5. Gotchas met on the way

- `pkill -f pattern` over `ssh 'cmd'` can match the SSH session's own command line and kill it.
  Use `pgrep -f '^node harness.mjs'` or kill by PID.
- The Ubuntu Node build cannot run `.ts` files (`--experimental-strip-types` fails), so transpile
  them with esbuild.
- `new-action-x --update*` also updates the Xray binary. A new release can remove config forms, so
  check `xray-check` after every update (it runs automatically at the end of the installer).
- Vultr API access control matches the address the PC uses. With DS-Lite that is the PC's **IPv6**:
  allow its /64 (`<prefix>::/64`), not the router's WAN address. After the router reconnects the
  prefix may change; the 401 error then names the new address.
- Repo-wide: other people's uncommitted changes (`README.md`, `modules/aria2.sh`) were left alone.
  Partial README edits were staged by writing the blob with `git hash-object` and
  `git update-index --cacheinfo`.

## 6. Open items

- IPRoyal ISP proxies were bought for 30 days without auto-renew. Renew or run `--clear-uk-exit`.
- Mainland-China access to the Vercel app is untested.
- Possible next steps: a daily `ip-check` on the VPS that warns in `xray-check`, and upload-triggered
  transcoding (MP4 + `.small.mp4`).
