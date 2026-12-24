#!/usr/bin/env python3
"""Finds a Vultr IP that UK streaming services accept ("IP hunting").

Creates cheap probe instances, runs bin/ip-check.sh on each, deletes the ones that fail the
BBC iPlayer / ITVX geo checks, and opens a browser that browses through the first good one so
you can test ITVX playback by hand (its VPN check needs a logged-in account).

    python tools/vultr_ip_hunt.py hunt [--max 10] [--region lhr] [--plan vc2-1c-1gb] [--no-browser]
    python tools/vultr_ip_hunt.py browse <instance-id>
    python tools/vultr_ip_hunt.py proxy <n>        # test browser via line n of uk-proxies.txt
    python tools/vultr_ip_hunt.py keep <instance-id>
    python tools/vultr_ip_hunt.py drop <instance-id>
    python tools/vultr_ip_hunt.py list

Safety: probes get the tag "nax-probe" and a "nax-probe-" label. `drop` and the automatic
cleanup refuse any instance without both, and `keep` replaces the tag with "nax-keep", so
existing servers can never be deleted by this tool.

Needs: Python 3.9+, the OpenSSH client with your key in ssh-agent, and VULTR_API_KEY
(environment or, on Windows, the user environment in the registry). Standard library only.
"""
from __future__ import annotations

import argparse
import csv
import json
import os
import shutil
import socket
import subprocess
import sys
import time
import urllib.error
import urllib.request
from datetime import datetime, timezone
from pathlib import Path

API = "https://api.vultr.com/v2"
PROBE_TAG = "nax-probe"
KEEP_TAG = "nax-keep"
REPO = Path(__file__).resolve().parent.parent
IP_CHECK = REPO / "bin" / "ip-check.sh"
STATE = Path(os.environ.get("LOCALAPPDATA") or Path.home() / ".local" / "state") / "nax-ip-hunt"
LOG = STATE / "results.csv"
KNOWN_HOSTS = STATE / "known_hosts"
PROXIES = STATE / "uk-proxies.txt"  # host:port:user:pass per line, e.g. from an ISP proxy provider
SOCKS_PORT = 18080
FORWARD_PORT = 18081
ITV_LIVE = "https://www.itv.com/watch?channel=itv"


def api_key() -> str:
    key = os.environ.get("VULTR_API_KEY", "")
    if not key and sys.platform == "win32":
        import winreg

        try:
            with winreg.OpenKey(winreg.HKEY_CURRENT_USER, "Environment") as k:
                key = winreg.QueryValueEx(k, "VULTR_API_KEY")[0]
        except OSError:
            pass
    if not key:
        sys.exit("VULTR_API_KEY is not set.")
    return key


def call(method: str, path: str, body: dict | None = None) -> dict:
    req = urllib.request.Request(
        API + path,
        method=method,
        data=json.dumps(body).encode() if body is not None else None,
        headers={"Authorization": "Bearer " + api_key(), "Content-Type": "application/json"},
    )
    try:
        with urllib.request.urlopen(req, timeout=30) as r:
            raw = r.read()
    except urllib.error.HTTPError as e:
        detail = e.read().decode(errors="replace")
        raise SystemExit(f"Vultr API {method} {path}: HTTP {e.code} {detail}") from None
    return json.loads(raw) if raw else {}


def now() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%d %H:%M:%SZ")


def log_result(row: dict) -> None:
    STATE.mkdir(parents=True, exist_ok=True)
    new = not LOG.exists()
    with LOG.open("a", newline="", encoding="utf-8") as f:
        w = csv.DictWriter(f, fieldnames=["time", "id", "ip", "hosting", "bbc", "itv_geo", "itv_play", "action"])
        if new:
            w.writeheader()
        w.writerow({k: row.get(k, "") for k in w.fieldnames})


def failed_ips() -> set[str]:
    if not LOG.exists():
        return set()
    with LOG.open(encoding="utf-8") as f:
        return {r["ip"] for r in csv.DictReader(f) if r["action"] == "deleted" and r["ip"]}


# ---------------------------------------------------------------- Vultr helpers

def ssh_key_id() -> str:
    pub = (Path.home() / ".ssh" / "id_ed25519.pub").read_text().strip()
    material = " ".join(pub.split()[:2])
    for k in call("GET", "/ssh-keys?per_page=100")["ssh_keys"]:
        if " ".join(k["ssh_key"].split()[:2]) == material:
            return k["id"]
    name = pub.split()[-1] if len(pub.split()) > 2 else "nax-ip-hunt"
    print(f"Uploading SSH public key '{name}' to Vultr...")
    return call("POST", "/ssh-keys", {"name": name, "ssh_key": pub})["ssh_key"]["id"]


def ubuntu_os_id() -> int:
    lts = [o for o in call("GET", "/os?per_page=500")["os"] if o["family"] == "ubuntu" and "LTS x64" in o["name"]]
    return max(lts, key=lambda o: [int(x) for x in o["name"].split()[1].split(".")])["id"]


def get_instance(iid: str) -> dict:
    return call("GET", f"/instances/{iid}")["instance"]


def is_probe(inst: dict) -> bool:
    tags = inst.get("tags") or []
    return PROBE_TAG in tags and KEEP_TAG not in tags and inst.get("label", "").startswith(PROBE_TAG + "-")


def drop(iid: str) -> None:
    inst = get_instance(iid)
    if not is_probe(inst):
        sys.exit(f"Refusing to delete {iid} ({inst.get('label')}): not a '{PROBE_TAG}' probe instance.")
    call("DELETE", f"/instances/{iid}")
    print(f"    deleted probe {iid} ({inst['main_ip']})")


def create_probe(region: str, plan: str, os_id: int, key_id: str, n: int) -> dict:
    label = f"{PROBE_TAG}-{datetime.now().strftime('%m%d-%H%M%S')}-{n}"
    return call("POST", "/instances", {
        "region": region, "plan": plan, "os_id": os_id, "label": label, "hostname": label,
        "tags": [PROBE_TAG], "sshkey_id": [key_id], "enable_ipv6": False, "backups": "disabled",
    })["instance"]


def wait_ready(iid: str, timeout: int = 600) -> dict:
    end = time.time() + timeout
    while time.time() < end:
        inst = get_instance(iid)
        if inst["status"] == "active" and inst["power_status"] == "running" and inst["main_ip"] != "0.0.0.0":
            return inst
        time.sleep(10)
    raise TimeoutError("instance did not become active")


# ---------------------------------------------------------------- SSH / checks

def ssh_base(ip: str) -> list[str]:
    STATE.mkdir(parents=True, exist_ok=True)
    return ["ssh", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=accept-new",
            "-o", f"UserKnownHostsFile={KNOWN_HOSTS}", "-o", "ConnectTimeout=10",
            "-o", "ServerAliveInterval=15", f"root@{ip}"]


def wait_ssh(ip: str, timeout: int = 420) -> None:
    end = time.time() + timeout
    while time.time() < end:
        r = subprocess.run(ssh_base(ip) + ["true"], capture_output=True)
        if r.returncode == 0:
            return
        time.sleep(10)
    raise TimeoutError("SSH did not come up")


def run_ip_check(ip: str) -> dict:
    script = IP_CHECK.read_bytes().replace(b"\r\n", b"\n")
    r = subprocess.run(ssh_base(ip) + ["bash", "-s"], input=script, capture_output=True, timeout=300)
    out = r.stdout.decode(errors="replace")
    print("    " + out.strip().replace("\n", "\n    "))
    line = next((ln for ln in out.splitlines() if ln.startswith("RESULT ")), "")
    return dict(p.split("=", 1) for p in line.split()[1:])


def find_browser() -> str | None:
    candidates = [
        os.path.expandvars(r"%ProgramFiles(x86)%\Microsoft\Edge\Application\msedge.exe"),
        os.path.expandvars(r"%ProgramFiles%\Microsoft\Edge\Application\msedge.exe"),
        os.path.expandvars(r"%ProgramFiles%\Google\Chrome\Application\chrome.exe"),
        os.path.expandvars(r"%LOCALAPPDATA%\Google\Chrome\Application\chrome.exe"),
    ]
    found = [c for c in candidates if os.path.exists(c)]
    return found[0] if found else shutil.which("chromium") or shutil.which("google-chrome")


def port_open(port: int) -> bool:
    with socket.socket() as s:
        s.settimeout(1)
        return s.connect_ex(("127.0.0.1", port)) == 0


def open_browser(proxy_arg: str) -> subprocess.Popen | None:
    exe = find_browser()
    if not exe:
        print(f"No Edge/Chrome found. Point your browser's proxy at {proxy_arg}.")
        return None
    return subprocess.Popen([
        exe, f"--user-data-dir={STATE / 'browser-profile'}", f"--proxy-server={proxy_arg}",
        "--force-webrtc-ip-handling-policy=disable_non_proxied_udp", "--disable-quic",
        "--no-first-run", "--new-window", "https://ipinfo.io/json", ITV_LIVE,
    ])


def browse(ip: str) -> tuple[subprocess.Popen, subprocess.Popen | None]:
    """SSH SOCKS tunnel + a separate browser profile that only uses it (ITV login is kept)."""
    if port_open(SOCKS_PORT):
        raise RuntimeError(f"port {SOCKS_PORT} is already in use (another tunnel still running?)")
    tunnel = subprocess.Popen(ssh_base(ip) + ["-N", "-D", f"127.0.0.1:{SOCKS_PORT}", "-o", "ExitOnForwardFailure=yes"])
    for _ in range(30):
        if port_open(SOCKS_PORT):
            break
        time.sleep(0.5)
    else:
        tunnel.terminate()
        raise RuntimeError("SOCKS tunnel did not start")
    return tunnel, open_browser(f"socks5://127.0.0.1:{SOCKS_PORT}")


def forward_to_proxy(host: str, port: int, user: str, password: str) -> None:
    """Local unauthenticated HTTP proxy on FORWARD_PORT that adds the upstream proxy's
    credentials (Chromium cannot take them on the command line). Runs in daemon threads."""
    import base64
    import threading

    auth = b"Proxy-Authorization: Basic " + base64.b64encode(f"{user}:{password}".encode()) + b"\r\n"

    def pipe(a: socket.socket, b: socket.socket) -> None:
        try:
            while d := a.recv(65536):
                b.sendall(d)
        except OSError:
            pass
        finally:
            for s in (a, b):
                try:
                    s.shutdown(socket.SHUT_RDWR)
                except OSError:
                    pass

    def handle(c: socket.socket) -> None:
        try:
            buf = b""
            while b"\r\n\r\n" not in buf:
                d = c.recv(65536)
                if not d:
                    c.close()
                    return
                buf += d
            head, rest = buf.split(b"\r\n\r\n", 1)
            first, _, hdrs = head.partition(b"\r\n")
            kept = [h for h in hdrs.split(b"\r\n") if h and not h.lower().startswith(b"proxy-authorization")]
            if not first.upper().startswith(b"CONNECT"):
                # One request per connection, so every plain-HTTP request carries the credentials.
                kept = [h for h in kept if not h.lower().startswith((b"connection", b"proxy-connection"))]
                kept.append(b"Connection: close")
            u = socket.create_connection((host, port), timeout=20)
            u.settimeout(None)
            u.sendall(first + b"\r\n" + b"".join(h + b"\r\n" for h in kept) + auth + b"\r\n" + rest)
            threading.Thread(target=pipe, args=(u, c), daemon=True).start()
            pipe(c, u)
        except OSError:
            c.close()

    srv = socket.socket()
    srv.bind(("127.0.0.1", FORWARD_PORT))
    srv.listen(64)

    def serve() -> None:
        while True:
            conn, _ = srv.accept()
            threading.Thread(target=handle, args=(conn,), daemon=True).start()

    threading.Thread(target=serve, daemon=True).start()


def ask(prompt: str, choices: str) -> str:
    while True:
        a = input(prompt).strip().lower()
        if a and a[0] in choices:
            return a[0]


def stop(*procs: subprocess.Popen | None) -> None:
    for p in procs:
        if p and p.poll() is None:
            p.terminate()


# ---------------------------------------------------------------- commands

def cmd_list(_: argparse.Namespace) -> None:
    for i in call("GET", "/instances?per_page=100")["instances"]:
        mark = "probe" if is_probe(i) else ("keep" if KEEP_TAG in (i["tags"] or []) else "-")
        print(f"{i['id']}  {i['label']:<32} {i['main_ip']:<16} {i['plan']:<12} {i['status']:<8} {mark}")
    if LOG.exists():
        print(f"\nResults log: {LOG}")


def cmd_drop(a: argparse.Namespace) -> None:
    drop(a.id)


def cmd_keep(a: argparse.Namespace) -> None:
    inst = get_instance(a.id)
    if PROBE_TAG not in (inst["tags"] or []):
        sys.exit(f"{a.id} is not a probe instance.")
    call("PATCH", f"/instances/{a.id}", {"tags": [KEEP_TAG], "label": f"{KEEP_TAG}-{inst['main_ip']}"})
    print(f"Kept {inst['main_ip']} (tag {KEEP_TAG}); this tool will never delete it.")


def cmd_browse(a: argparse.Namespace) -> None:
    ip = get_instance(a.id)["main_ip"]
    tunnel, browser = browse(ip)
    print(f"Browsing via {ip}. Press Enter here to close the tunnel.")
    try:
        input()
    finally:
        stop(browser, tunnel)


def cmd_proxy(a: argparse.Namespace) -> None:
    lines = [ln.strip() for ln in PROXIES.read_text(encoding="utf-8-sig").splitlines() if ln.strip()]
    if not 1 <= a.n <= len(lines):
        sys.exit(f"{PROXIES} has {len(lines)} proxies; pick 1..{len(lines)}.")
    host, port, user, password = lines[a.n - 1].split(":", 3)
    if port_open(FORWARD_PORT):
        sys.exit(f"Port {FORWARD_PORT} is already in use (another test still running?).")
    forward_to_proxy(host, int(port), user, password)
    browser = open_browser(f"http://127.0.0.1:{FORWARD_PORT}")
    print(f"Browsing via proxy #{a.n} ({host}). Turn your VPN off, play ITV1 live,\n"
          "then press Enter here to close.")
    try:
        input()
    finally:
        stop(browser)


def cmd_hunt(a: argparse.Namespace) -> None:
    plan = next((p for p in call("GET", "/plans?type=vc2&per_page=500")["plans"] if p["id"] == a.plan), None)
    if not plan or a.region not in plan["locations"]:
        sys.exit(f"Plan {a.plan} is not offered in {a.region}.")
    key_id, os_id, seen_bad = ssh_key_id(), ubuntu_os_id(), failed_ips()
    print(f"Hunting in {a.region} with {a.plan} (${plan['monthly_cost']}/month, billed hourly); "
          f"at most {a.max} attempts. Log: {LOG}")

    for n in range(1, a.max + 1):
        print(f"\n[{n}/{a.max}] {now()} creating probe...")
        iid = create_probe(a.region, a.plan, os_id, key_id, n)["id"]
        row = {"time": now(), "id": iid}
        try:
            inst = wait_ready(iid)
            row["ip"] = ip = inst["main_ip"]
            print(f"    IP {ip}")
            if ip in seen_bad:
                print("    this IP already failed before; skipping")
                drop(iid)
                row["action"] = "deleted"
                log_result(row)
                continue
            wait_ssh(ip)
            res = run_ip_check(ip)
            row.update(hosting=res.get("hosting", ""), bbc=res.get("bbc", ""), itv_geo=res.get("itv_geo", ""))
        except (TimeoutError, subprocess.TimeoutExpired, RuntimeError) as e:
            print(f"    error: {e}")
            drop(iid)
            row["action"] = "deleted"
            log_result(row)
            continue
        except BaseException:
            print(f"\n!! Interrupted. Probe {iid} may still be running: "
                  f"python tools/vultr_ip_hunt.py drop {iid}")
            raise

        if row["bbc"] != "PASS" or row["itv_geo"] != "PASS":
            drop(iid)
            row["action"] = "deleted"
            log_result(row)
            seen_bad.add(ip)
            continue

        if a.no_browser:
            row["action"] = "candidate"
            log_result(row)
            print(f"\nCandidate {ip} passes the geo checks. Test ITVX playback with:\n"
                  f"  python tools/vultr_ip_hunt.py browse {iid}\n"
                  f"then `keep {iid}` or `drop {iid}`.")
            return

        tunnel, browser = browse(ip)
        print(f"\nA browser window now uses {ip}. Log in to ITVX there (kept for next time),\n"
              "play ITV1 live, then answer here.")
        try:
            ans = ask("Does ITVX live play? [y]es keep / [n]o delete and continue / [q]uit leaving it running: ", "ynq")
        finally:
            stop(browser, tunnel)
        row["itv_play"] = {"y": "PASS", "n": "FAIL", "q": "untested"}[ans]
        if ans == "y":
            row["action"] = "kept"
            log_result(row)
            cmd_keep(argparse.Namespace(id=iid))
            return
        if ans == "q":
            row["action"] = "left running"
            log_result(row)
            print(f"Left running: {iid} ({ip}).")
            return
        drop(iid)
        row["action"] = "deleted"
        log_result(row)
        seen_bad.add(ip)

    print(f"\nNo good IP after {a.max} attempts.")


def main() -> None:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = p.add_subparsers(dest="cmd", required=True)
    h = sub.add_parser("hunt", help="create probes until one passes")
    h.add_argument("--max", type=int, default=10)
    h.add_argument("--region", default="lhr")
    h.add_argument("--plan", default="vc2-1c-1gb")
    h.add_argument("--no-browser", action="store_true", help="stop at the first geo-check pass")
    h.set_defaults(fn=cmd_hunt)
    sub.add_parser("list", help="list instances").set_defaults(fn=cmd_list)
    pr = sub.add_parser("proxy", help=f"test browser via line n of {PROXIES.name}")
    pr.add_argument("n", type=int)
    pr.set_defaults(fn=cmd_proxy)
    for name, fn in (("browse", cmd_browse), ("keep", cmd_keep), ("drop", cmd_drop)):
        s = sub.add_parser(name)
        s.add_argument("id")
        s.set_defaults(fn=fn)
    a = p.parse_args()
    a.fn(a)


if __name__ == "__main__":
    main()
