---
name: aria2-magnet-troubleshooting
description: Diagnose AriaNg magnet links stuck at 0 B or waiting for metadata, especially after a VPS installer update.
---

# Troubleshoot aria2 magnet downloads

1. Separate the UI, HTTPS `/jsonrpc` route, and daemon from peer discovery. An
   HTTP response with JSON-RPC `Unauthorized` from a request without a token
   proves the route reaches aria2, not that the browser is authenticated.
   Check the running service, download directory permissions and free disk space.
2. On the VPS, check only the relevant fields of `/etc/aria2/aria2.conf`:
   `enable-dht`, `follow-torrent`, `listen-port`, `dht-listen-port`, and
   `dht-file-path`. Compare the config timestamp and the `BitTorrent: on/off`
   install log entry against the last working state. Report counts and error
   types, not private magnets, file names, or credentials.
3. IPv4 DHT off also disables UDP trackers in aria2. Test from the VPS with a
   well-seeded official Linux distribution magnet in an isolated aria2 process:
   separate test ports, RPC off, `--bt-metadata-only=true`, and
   `--bt-save-metadata=false`. Keep only a known UDP tracker and compare
   `--enable-dht=true` with `false`. An HTTPS-tracker success alone does not
   verify UDP discovery; a DHT listener alone does not prove it can find peers.
4. If BitTorrent is permitted and an opt-in needs restoring, verify the updater
   preserves the live setting before applying it. `--update-no-xray` still
   updates other services and its final summary prints credentials: report only
   allowlisted status output. Do not expose RPC port 6800. After deployment,
   verify the live listener and exercise the resolver with no override, with an
   explicit `false`, and without an existing config.
5. A tracked patch in `/opt/new_action_x` prevents the installer from fetching
   upstream scripts. Reconcile it only after verifying the fix is upstream;
   do not overwrite the patch just to make the checkout clean.

See the [December 2026 recovery notes](../../../docs/notes/2026-12-26-aria2-magnet-recovery.md)
for the observed failure and control results.
