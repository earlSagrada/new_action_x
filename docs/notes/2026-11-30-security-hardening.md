# Session notes — 2026-11-30: security review, post-quantum hardening, production migration

Audience: the maintainer and future AI assistants working on this repo.
Commits: `31abf62` (main rewrite), `008070e`, `ca5b417`, `290fffe` (fixes found on the live VPS).
No secrets are recorded here. Server-side secrets live only in `/etc/new_action_x/` on the VPS.

---

## 1. Goal

"One command gives a new VPS the highest practical security level without losing convenience."
The session ran in four phases:

1. Review the project.
2. Research current cryptography news.
3. Plan, then implement.
4. Verify locally and on the production VPS, then migrate production in paranoid mode.

## 2. What was wrong before (review findings)

| Severity | Finding |
|----------|---------|
| Critical | **fail2ban broke `--full`.** The `xray-reality` filter had no `<HOST>`, so fail2ban refused to start and the module did `exit 1`. That jail also never matched anything: Xray logs to a file, not the journal. |
| Critical | **Secrets leaked.** The install log was tee'd to world-readable `/tmp` and contained the REALITY private key, the aria2 RPC secret and the FileBrowser password. The QR PNG and public key sat in the git checkout. |
| Critical | **Everything ran as root.** Xray, aria2 and FileBrowser all ran as root. The Xray "sandbox" override disabled sandboxing and was never installed anyway. |
| Critical | **The live server was vulnerable to a remote root.** It ran Xray 25.10.15 with kernel `net.mptcp.enabled=1`, which is the October 2026 Linux TCP/MPTCP remote-root bug. Go ≥ 1.24 listens with MPTCP by default; Xray v26.10.31 turned that off (XTLS/Xray-core#7291). |
| High | **The firewall did nothing.** There was no default-deny; raw `iptables -I ACCEPT` rules were duplicated on every run and not persisted. |
| High | **No certificate reload.** certbot had no deploy hook, so nginx would keep serving a renewed-on-disk certificate stale. In production the certificate had actually **expired**, for a different reason (see §6). |
| High | **Weak camouflage.** REALITY impersonated `www.cloudflare.com` from a non-Cloudflare IP on port 8500, a mismatch that is easy to fingerprint. |
| High | **Proxy could reach internal services.** There was no routing block, so proxy users could reach `127.0.0.1:6800/8080` and cloud metadata. |
| Medium | **Defaults and diagnostics were broken.** FileBrowser could fall back to `admin/admin`. `xray-check` always failed: it looked for `publicKey` in the server config and used `curl --proxy vless://`. The hard-coded fallback domain was `icetea-shinchan.xyz`. The legacy TCP mode conflicted with nginx on 443. |
| Medium | **Unchecked installs and docs drift.** `curl \| bash` was used without checksums, aria2 had BitTorrent/DHT on (DMCA risk on a VPS) and CORS `*`, and the README described paths and jails that did not exist. |

## 3. Design principles adopted (keep these when changing the code)

1. **Hybrid post-quantum, never pure PQ.** Always X25519 + ML-KEM-768. A hybrid scheme stays secure if *either* half holds.
2. **Self-steal REALITY.**
   - Xray owns TCP 443 and uses *our own* domain and real certificate as the camouflage target.
   - Non-proxy traffic goes to nginx on `127.0.0.1:8443` with PROXY protocol (`xver: 1`), so nginx sees real client IPs.
   - nginx serves HTTP/3 directly on UDP 443.
   - The domain must be DNS-only (grey cloud).
3. **Fail safe, not fail open.**
   - Configs are validated before being swapped in: `xray run -test` on a temp file, and `nginx -t` with automatic fallback from the PQ curve to classical.
   - Features that cannot work are skipped with a warning instead of producing a broken config. Example: ML-DSA-65 when the certificate chain is shorter than 3500 bytes.
4. **Never lock the admin out.**
   - SSH ports are detected from several sources.
   - Key-only SSH is offered only when the login account has a key.
   - Changes are checked with `sshd -t`, the effective values are verified, and failures are rolled back.
5. **Least privilege.** Services run as `xray` or `www-data` under systemd sandboxing. Secrets go to `/etc/new_action_x` (mode 0700/0600) via `write_secret`. They are printed only to the terminal through fd 3, never to the log.
6. **Idempotent, keep state.**
   - `--update` keeps the UUID, keys, shortId, passwords and RPC secret.
   - Settings are persisted in `/etc/new_action_x/install.env`.
   - Old layouts migrate automatically.
7. **UX: ask everything up front, then run unattended.**
   - A whiptail wizard (with a plain-prompt fallback) collects all answers.
   - Preflight checks cover DNS/Cloudflare, ports, OS and clock.
   - One confirmation screen follows, then `[i/N]` progress.
   - The run ends with a final summary that includes the self-test result and the warnings.
8. **Verify, don't assume.** `xray-check` starts a temporary client and makes a real request through the proxy.

## 4. Cryptography research (as of 2026-11-30)

- **The CIRG site and its parody.** <https://cirg.org> is the Cryptography Incident Review Group (Boneh, Green, Peikert, Lyubashevsky, Heninger, …). It was formed to handle disclosure of cryptanalytic breaks, and its first statement was still "not published yet". <https://cirgrg.org> is a **parody** of it with no technical content.
- **The ML-KEM report.** The Guardian (2026-11-30) reported that Anthropic will announce a **quantum** algorithm that weakens or breaks ML-KEM, reportedly found by prompting Claude.
  - It needs a quantum computer, so nothing is broken today.
  - Which parameter sets are affected is unknown, and no paper was public yet.
  - RSA is reported untouched; an RSA-2048 rumour is unverified.
- **Consequences for this project:**
  - Keep hybrid X25519MLKEM768 everywhere and never drop X25519.
  - Symmetric crypto (AES-256-GCM, ChaCha20-Poly1305) is fine.
  - Certificates only provide authentication, so a "record now, decrypt later" attack does not apply to them.
  - ML-DSA-65 is lattice-based too; it is only an *extra* layer in paranoid mode.
  - Revisit once CIRG and Anthropic publish details.
- **VLESS Encryption auth choice.** `xray vlessenc` prints two variants. We use the **X25519-authenticated** one (the first pair):
  - The ephemeral key exchange is hybrid ML-KEM-768 + X25519 either way.
  - With the outer REALITY layer also hybrid, ML-KEM authentication adds no protection against a lattice break.
  - The X25519 variant keeps links much shorter.
- **Verified in logs:** REALITY reports `is using X25519MLKEM768 for TLS' communication: true` with the uTLS `chrome` fingerprint.

## 5. What was implemented (map of the code)

| File | Role |
|------|------|
| `install.sh` | Bootstrap (clones to `/opt/new_action_x`, updates the **currently checked-out branch**). Then the wizard, preflight, steps and summary. Installs the `new-action-x` and `xray-check` commands. |
| `modules/common.sh` | Shared helpers: state, secrets, `apt_install` (never prompts), `ssh_ports`, `has_authorized_keys`, `render_template`, `version_ge`. |
| `modules/ui.sh` | whiptail dialogs with a plain fallback (`NAX_PLAIN_UI=1` forces plain prompts). |
| `modules/preflight.sh` | Checks DNS-over-HTTPS resolution against the public IP, detects Cloudflare ranges, ports, OS, clock, MPTCP and disk. |
| `modules/system.sh` | sysctl (MPTCP off, BBR, `tcp_migrate_req=0`), NTP, unattended-upgrades, ufw default-deny, key-only SSH. |
| `modules/nginx.sh` | Self-steal backend. Certificates are ECDSA by default and RSA-3072 in paranoid mode; it re-issues when the key type mismatches and has a deploy hook. Detects HTTP/2, QUIC and IPv6 support, and uses the PQ curve with a fallback. |
| `modules/xray.sh` | Official installer (SHA-256 verified, `xray` user, ≥ 26.10.31) and keys. Paranoid mode adds `vlessenc` and `mldsa65`. Migrates old layouts and builds the link/QR via jq. |
| `modules/fail2ban.sh` | Jails: `sshd`, `nginx-probe` (scanner URLs), `recidive`. There is no REALITY jail on purpose. |
| `modules/aria2.sh`, `ariang.sh`, `filebrowser.sh` | Unprivileged and sandboxed. BitTorrent is off by default. The FileBrowser download is checksum-verified and gets a random 20-character admin password. |
| `bin/xray-check.sh` | Health check plus a real end-to-end proxy test. |
| `config/xray/*.json.template` | Valid JSON filled in by jq. Routing blocks private, loopback and metadata ranges plus BitTorrent. The access log is off. |
| `config/nginx/*` | Site, TLS snippet, aria2 locations and the file subdomain block. |

## 6. Lessons learnt (bugs and pitfalls we actually hit)

### REALITY / Xray
- **Xray picks the config format from the file extension.** `mktemp` without `--suffix=.json` makes `xray run -test` fail with "Failed to get format".
- **The ML-DSA-65 signature is 3309 bytes.** REALITY hides it in a fake certificate padded to the target's chain length, so the target chain must be **≥ 3500 bytes**. Measured Let's Encrypt chains (2026 hierarchy):
  - RSA ≈ 4.0 KB, which works;
  - ECDSA ≈ 3.4–3.6 KB, which is borderline.
  
  Paranoid mode therefore requests RSA-3072 and measures the chain before enabling ML-DSA.
- **REALITY contacts the target on every connection, even authenticated ones.** If nginx on 8443 is down, *all* proxy clients fail. Never take 8443 down during certificate renewal: only use the HTTP-only site when no certificate exists yet.
- **jq `input` consumes inputs.** Calling it more than once reads the next file. Use `. as $c` instead.

### Certificates / DNS
- **One orange-cloud name breaks the whole certificate.** In production, `file.<domain>` was still orange-cloud (Cloudflare), so HTTP-01 validation for that one name failed. As a result **the whole multi-name certificate stopped renewing** and expired; the preflight now catches this.
- **The old layout blocked ACME for `file.<domain>`.** It proxied all of `file.<domain>` (including `/.well-known/acme-challenge/`) to FileBrowser. During migration the new site config must be applied *before* certbot.

### SSH
- **sshd keeps the FIRST value it reads.** Drop-ins load in name order, hence `00-new-action-x.conf`. Directives in `sshd_config` **above** the `Include` line beat every drop-in; the Vultr Ubuntu image had `PermitRootLogin yes` there. That case is handled by patching in place, backing up, running `sshd -t`, and rolling back on failure.
- **`sudo` strips `SSH_CONNECTION`,** and Ubuntu may use `ssh.socket`. Detect SSH ports from `sshd -T` (Port and ListenAddress), `ssh.socket` and live listeners.
- **Check keys on the account that actually logs in** (`$SUDO_USER`, otherwise root), not on "any account".
- **Never write `PermitRootLogin prohibit-password` unconditionally.** As the first value, it would *loosen* an admin's `PermitRootLogin no`.

### Bash
- **Command-substitution failures.** Under `set -e`, a failing command substitution in an assignment exits the script; add `|| true` when an empty result is valid.
- **Prefix assignments are temporary.** `VAR=x func` only sets `VAR` for that call; use `export` when later code needs it.
- **Re-exec safety.** Bash parses a whole `if … fi` block before running it, so the bootstrap block can `git reset` the script file and `exec` it safely.
- **Keep secrets out of the tee'd log.** Run `exec 3>&1` *before* `exec > >(tee log)`, then print secrets with `>&3`. whiptail must run before the tee redirect.

### Windows / PowerShell (maintainer machine)
- **`ssh-keygen -N '""'` sets a literal two-character passphrase.** PowerShell 7.3+ passes `""` as-is, so the key becomes unusable with `BatchMode`. Let `ssh-keygen` prompt instead.
- **`\$` inside double quotes is not an escape in PowerShell.** A remote `sed '/x\$/d'` silently matched nothing. Prefer patterns without `$`, or single-quoted strings.
- **`$'` in a `-replace` replacement string means "text after the match".** It appended half a file once. Use `.Replace()` for literal text.
- **Line endings.** Here-strings written via `Set-Content` can produce CRLF. The repo now has `.gitattributes` with `eol=lf`, which is critical for bash scripts.
- **Git Bash path conversion.** It rewrites `/path` arguments passed to Windows `.exe` files; set `MSYS2_ARG_CONV_EXCL='*'` and use `cygpath -m` paths in test harnesses.
- **Elevation.** `Set-Service` / `Start-Service ssh-agent` need an **administrator** PowerShell.
- **Embedded GitHub token.** The git remote URL contained a GitHub token in plain text. It was removed, and the token was revoked by the owner; use Git Credential Manager instead.
- **Python.** `python` is a Microsoft Store stub on this machine; use `py`.

### Process
- **Testing on a live server.** The test VPS was the production server. Changes there were made only after a read-only inspection and backups (`/root/nax-backup/`), and isolated tests ran on non-production ports. The migration waited for explicit owner approval.

## 7. How it was verified

- **Static checks.** shellcheck passes on all scripts, plus `bash -n` on each.
- **Local harness** (Git Bash on Windows, real Xray 26.11.9 Windows build, Python TLS backend speaking the PROXY protocol, real nginx 1.28 for `nginx -t`). It covered key generation, paranoid mode, key preservation, legacy migration and the `xray-check` client config, plus end-to-end tests:
  - Vision/standard, Vision/paranoid and XHTTP/paranoid;
  - the short-chain case where ML-DSA is skipped;
  - the decoy site receiving the PROXY header.
- **On the VPS (Ubuntu 26.04),** in an isolated directory on non-production ports:
  - preflight;
  - unit tests (22/22) and end-to-end tests with the Linux Xray;
  - `nginx -t` with QUIC, IPv6 and the `X25519MLKEM768` curve on OpenSSL 3.5.5.
- **External check** (maintainer PC → internet → VPS): website, `file.` and AriaNg return 200 with valid certificates, plus HSTS and Alt-Svc h3. A real paranoid-mode proxy connection works.

The harness scripts are not in the repo (they were Windows-specific). Recreating them under `tests/` is an open item.

## 8. Production state at the end of the session (no secrets)

- **Host:** Vultr, Ubuntu 26.04 LTS, kernel 7.0.0-44 (rebooted), MPTCP off.
- **Xray 26.11.9** running as `xray`: VLESS + REALITY + Vision on TCP 443 in **paranoid** mode (VLESS ML-KEM-768 encryption + ML-DSA-65). UUID, REALITY keys and shortId were preserved from the old install; clients re-imported the new link (port, SNI and encryption changed).
- **nginx 1.28.3 / OpenSSL 3.5.5:** backend on `127.0.0.1:8443` and HTTP/3 on UDP 443, with an RSA-3072 Let's Encrypt certificate for `<domain>` and `file.<domain>`.
- **ufw:** 22, 80/tcp, 443/tcp, 443/udp. **fail2ban:** sshd, nginx-probe, recidive.
- **SSH:** key-only (`passwordauthentication no`, `permitrootlogin without-password`). The only key is the owner's `bojan-pc`; the assistant's temporary key was removed.
- **Backups:** `/root/nax-backup/` holds the pre-upgrade binary/config/letsencrypt copy and `pre-migration-*.tar.gz`. Delete them once you are confident.
- **Cleanup:** the old domain `icetea-shinchan.xyz` certificate was deleted; the GitHub fine-grained token was revoked.

## 9. Q&A from the session (questions the maintainer asked)

**What is cirgrg.org? Has post-quantum crypto been broken?**
See §4. The site is a parody. The real story is an announced *quantum* attack on ML-KEM: it is not usable today, and hybrid key exchange keeps us safe in the meantime.

**Which encryption schemes are safest right now?**
- Key exchange: hybrid X25519MLKEM768.
- Symmetric: AES-256-GCM or ChaCha20-Poly1305.
- Authentication: Ed25519/ECDSA/RSA (classical is fine for now). Optional ML-DSA-65 adds protection against a future quantum MITM.

**Is "dedicated key + host alias" the best way to let an AI access the VPS?**
It is reasonable. It is better with a passphrase-protected key loaded into ssh-agent, a provider snapshot before risky work, and removing the key afterwards.

**Why did `ssh -o BatchMode=yes` fail with "Permission denied"?**
The key had the literal passphrase `""` (see §6, PowerShell). It was fixed with `ssh-keygen -p`.

**How do I add my public key to the VPS?**
Run `type $env:USERPROFILE\.ssh\id_ed25519.pub | ssh <existing-access> "cat >> ~/.ssh/authorized_keys"`. You can also paste the key into `/root/.ssh/authorized_keys` via the Vultr web console.

**What does "Access is denied" from `Set-Service ssh-agent` mean?**
The PowerShell window was not run as administrator.

**Is the `[!] SSH settings overridden by …` warning a problem? Why `permitrootlogin yes` after hardening?**
- It was not dangerous: `PasswordAuthentication no` already covered root.
- The cause was `PermitRootLogin yes` above the `Include` line in `sshd_config`. Fixed in `290fffe`.

**Do my devices need changes after the migration?**
Yes, re-import the link: `--show` prints it, and the PNG is at `/etc/new_action_x/xray_qr.png`. Paranoid links (~2.9 KB) need an Xray-core ≥ 25.9 based client.

## 10. Open items / ideas

- Add a portable test harness under `tests/` (Linux-native version of the session harness) plus a GitHub Actions shellcheck job.
- Re-evaluate defaults when the CIRG / Anthropic ML-KEM details are published.
- Delete `/root/nax-backup/` on the VPS after a few weeks of stable operation.
- Consider a non-root sudo admin user, and an optional `AllowUsers` setting.
- Optionally offer subscription/JSON exports for clients that cannot import 2.9 KB paranoid links.

---

## 11. Follow-up 2026-12-02: leak checks with who/egress/ipqs.1ms.dog

The maintainer saw WebRTC leak, IP leak, "environment tampered" and "fingerprint browser traces" in Firefox.

**Server-side changes** (both Xray templates):

| Change | Effect |
|--------|--------|
| `freedom.settings.domainStrategy = "UseIPv4v6"` | One consistent exit IP. Previously, dual-stack sites saw the VPS IPv6 while IPv4-only sites saw the IPv4, so egress checkers listed several exits. |
| `dns.servers = https+local://1.1.1.1, 8.8.8.8, localhost` | The DNS resolver location matches the exit location, and the provider's resolver no longer sees the queries. |
| `routing.domainStrategy = "IPIfNonMatch"` | **Security fix.** With `AsIs`, a domain that resolves to a private address (e.g. `127.0.0.1.nip.io`) skipped the IP block rules. Verified locally: the old config returned HTTP 200 from a 127.0.0.1 service; the new config blocks it. On the server this could have exposed aria2 (6800) and FileBrowser (8080) to proxy users. |

**Client-side causes and fixes** are documented in [docs/client-privacy.md](../client-privacy.md), in Chinese.
In summary:
- WebRTC and IP leaks come from STUN over UDP bypassing the "system proxy". Fix with v2rayN TUN mode (with IPv6 enabled and Global routing) and/or the Firefox `media.peerconnection.ice.*` settings.
- "Tampered" and "fingerprint traces" come from resistFingerprinting, fingerprinting protection, strict ETP or anti-fingerprint extensions. Choose a plain Firefox to blend in, or Mullvad/Tor Browser for anonymity; do not stack spoofing extensions.
- Timezone/language mismatch, datacenter IP, TCP fingerprint and RTT are inherent "proxy signals", not leaks. The only natural timezone fix is a VPS region in the user's own timezone.

**Lessons**
- Test SSRF-by-domain with DoH-resolved names. Home routers (e.g. FritzBox) have DNS-rebind protection, which makes `*.nip.io` look blocked even when the proxy is vulnerable.
- Detection sites mix real leaks and mere fingerprint signals; classify each finding before "fixing" it.

---

## 12. Follow-up 2026-12-03: NSA advisory, move off 256-bit curves

**News (2026-11-30 to 12-03)**
- Anthropic published four lattice papers. One is a *quantum* algorithm exploiting structured-lattice algebra. CIRG (<https://cirg.org/statements/1/>) found it needs far more compute than existing attacks at ML-KEM/ML-DSA parameters, so they remain sound.
- On 12-01 the NSA, CISA and ONCD reported undisclosed AI-found advances against "some cryptography currently in use" and urged an immediate move to PQC. The NSA advisory (CSA "Immediate Actions Push Toward PQC") asks to inventory "elliptic curves other than P-384 or P-521, EdDSA, pairing-based crypto"; it does **not** list RSA, and allows RSA-3072 or P-384 roots as a stopgap.
- Amazon, Anthropic, Apple, Cloudflare, Google, Microsoft, OpenAI and Oracle published a joint statement backing it. Filippo Valsorda reads it as "256-bit ECC (P-256, X25519, Ed25519) is likely broken or much weaker, probably by a classical attack". This is an interpretation, not an official statement.

**Threat model for this stack, if X25519 falls (classically)**
- Confidentiality is still fine: the outer REALITY TLS (X25519MLKEM768) and the inner VLESS Encryption (mlkem768x25519plus) are both hybrid.
- Server authentication was the weak spot. REALITY auth is X25519. In paranoid mode, ML-DSA-65 is added, but the inner VLESS Encryption was **X25519-authenticated** (the §4 decision, which assumed only a lattice risk).

**Changes**

| File | Change |
|------|--------|
| `modules/xray.sh` | Paranoid mode takes the **ML-KEM-768-authenticated** pair from `xray vlessenc`. `vless_auth_is_mlkem` tells key types apart by the last block's length (86-char seed vs 43-char X25519 key). `derive_encryption` handles both (`xray mlkem768 -i <seed>`). On `--update`, an X25519-authenticated install is upgraded automatically, with a "re-import the link" warning. UUID, REALITY keys and the ML-DSA seed are kept. |
| `modules/nginx.sh` | Groups use OpenSSL 3.5 tuples: `X25519MLKEM768:SecP384r1MLKEM1024:SecP256r1MLKEM768/secp384r1/X25519:prime256v1`. Standard mode now uses an **ECDSA P-384** certificate (was P-256). `cert_key_type` distinguishes `ecdsa384`, so P-256 certificates are re-issued. Paranoid mode still uses RSA-3072. |
| `bin/xray-check.sh` | Reports the VLESS auth type; WARN if still X25519. |
| `install.sh`, `README.md` | Wording; paranoid is recommended. |

**Result:** server authentication is hybrid across layers (REALITY X25519 + VLESS ML-KEM-768 + ML-DSA-65). Paranoid links grow to ~4.5 KB.

**Verified on the VPS**
- An isolated copy in `/tmp`, run on port 24443, covered:
  - the derived client key matching `vlessenc`;
  - migration of a copy of the live config;
  - idempotent `--update`;
  - a real end-to-end proxy request;
  - wrong ML-KEM key → rejected.
- A temporary nginx on `127.0.0.1:18443` covered the group negotiation:
  - PQ clients → `X25519MLKEM768` / `SecP384r1MLKEM1024`;
  - `X25519:secp384r1` clients → P-384 (via HRR);
  - X25519-only and P-256-only clients still connect.
- shellcheck passed on the changed scripts.

**Pitfalls**
- `${#var##*.}` is a bash "bad substitution"; assign `${var##*.}` to a variable first.
- In test harnesses with `set -eo pipefail`, `cmd_expected_to_fail | grep` aborts the script and skips cleanup. Restore state with a `trap`, or append `|| true`.

**Not changed (reasons)**
- **REALITY's own X25519 key.** Xray has no PQ alternative; ML-DSA-65 covers it.
- **Client `0rtt`.** Tickets come from a PQ handshake and live ≤ 600 s; `1rtt` would add a round trip to every connection.
- **SSH.** OpenSSH 10.2 already defaults to `mlkem768x25519-sha256` KEX. PQ host/user keys (`ssh-mldsa44-ed25519`) need OpenSSH 10.6.