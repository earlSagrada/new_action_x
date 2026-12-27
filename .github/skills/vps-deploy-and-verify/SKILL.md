---
name: vps-deploy-and-verify
description: Deploy new_action_x changes to the production VPS and prove they work (isolated test first, redacted output, real client tests from Windows). Use for any change to modules/, config/ or bin/ that must go live.
---

# Deploy to the VPS and verify

The VPS (`ssh vps`, Ubuntu, checkout in `/opt/new_action_x`) is production. Every step below
exists because skipping it once caused a stale deploy, a leaked secret, or a broken test.

## 1. Test in isolation before touching production

- **Prototype unknown config on temporary ports**, never on 443/8443/2443/10443. Typical
  ports used so far: 18443 (temp nginx), 20001-20443 (temp Xray inbounds), 22443/udp, 24443.
- **Upload the working tree** (`tar` of `git ls-files` plus new files) to `/tmp/<name>`,
  never into `/opt/new_action_x`. Check for CRLF with `grep -rlI $'\r'`.
- **Run shellcheck from the static binary** (no apt, no venv on the VPS):
  `curl -fsSL -o sc.tar.xz https://github.com/koalaman/shellcheck/releases/download/v0.11.0/shellcheck-v0.11.0.linux.x86_64.tar.xz`
- **Harness pattern for `modules/xray.sh`**:
  - Point `STATE_DIR`, `SUB_DIR`, `XRAY_TLS_DIR` and the ports at the temp dir.
  - Source `common.sh` and `preflight.sh`.
  - Define the constants that sit *above* the extracted range (e.g. `UK_EXIT_DOMAINS`).
  - Then extract the functions with `sed -n '/^# -* keys/,/^# -* main/p' modules/xray.sh`.
  - Copy the live `config.json` to the temp dir and run `load_existing_keys`.
- **Prove the negative cases too:** wrong key or password must FAIL, and a "blocked" line
  (port 1) must make the balancer switch.

## 2. Deploy

```powershell
git push origin main                      # commit only your files; other sessions may leave edits
ssh vps "cd /opt/new_action_x && git status --short"
```

- **A dirty VPS checkout silently skips `git pull`** (install.sh: "Local changes ... not
  updating"). The update then runs OLD code and still reports success.
  - Compare the VPS diff with the local uncommitted diff (`git diff <file> | md5sum` on both sides).
  - If they are identical, run `git stash -q && git pull -q --ff-only && git stash pop -q`.
  - Otherwise ask the user.
- **Back up first:** `tar czf /root/nax-backup/pre-<topic>-$(date +%Y%m%d-%H%M).tar.gz <touched dirs>`.
- **Redact the installer output.** The summary prints the VLESS link, the RPC secret and the
  subscription URLs:

```bash
new-action-x --update --yes 2>&1 | sed -E 's#(sub/)[A-Za-z0-9]{32}#\1<token>#g;
  s#(vless|hysteria2)://[^ ]*#\1://<redacted>#g; s#secret [0-9a-f]{32}#secret <redacted>#'
```

  A `grep` without this once printed the subscription token. The fix was to rotate it:
  `rm /etc/new_action_x/secrets/subscription_token`, then `--update`, then confirm the old
  URL returns 404.
- **Afterwards**, confirm `git log --oneline -1` on the VPS matches the pushed commit, then run
  `xray-check`.
- **A self-test failure right after a new certificate or a Cloudflare change can be timing.**
  Re-run `xray-check` once before debugging.

## 3. Verify like a client (from Windows)

- **Client binary:** v2rayN's Xray, `C:\Users\bojan\Desktop\v2rayN-windows-64\bin\xray\xray.exe`.
- **Client configs:** take each outbound from `/etc/new_action_x/client-xray.json`.
  - Xray ≥ 26.12 needs the *flat* VLESS outbound settings; `vnext` was removed.
- **Keep secrets in variables:** `$tok = (ssh vps "cat .../secrets/subscription_token").Trim()`,
  then `Remove-Variable tok`.
- **Egress checks:**
  - `https://www.cloudflare.com/cdn-cgi/trace` shows the general exit IP;
  - `https://redirector.googlevideo.com/report_mapping?di=no` shows the IP Google sees,
    which is useful to verify `uk-exit` routing.

## PowerShell -> ssh pitfalls

- **Pass non-trivial remote scripts as a here-string**, not in double quotes: `$`, `\$` and
  awk fields break inside `"..."`.

```powershell
$s = @'
...bash...
'@
$s | ssh vps "tr -d '\r' | bash -s"
```

- **Stop background processes by object:** `Stop-Process` needs `-Id`; with
  `$p = Start-Process ... -PassThru`, use `$p.Kill(); $p.WaitForExit()`.
- **Do not use `${#var##*.}` in bash** (bad substitution). Assign `${var##*.}` first.
- **Harness scripts with `set -e` abort on expected failures** and leave test servers running
  (next run: "address in use", false results). Use `set +e` in harnesses, or
  `pkill -f "<temp config path>"`.
