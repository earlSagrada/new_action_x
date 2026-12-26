# Session notes: aria2 magnet recovery, 2026-12-26

## TL;DR

The December 22 update reset an existing BitTorrent opt-in. AriaNg and its RPC
route still worked, but disabling IPv4 DHT in aria2 also disabled UDP trackers.
A magnet without another working way to find peers could stay at 0 B.

## What happened

- **December 21:** The earlier investigation found that the updater defaults
  `ARIA2_ENABLE_BT` to `false` even when the running install had enabled it.
- **December 22, 13:08 CET:** The VPS install log
  `/var/log/new_action_x/install_20261222_120840.log` recorded `BitTorrent: off`.
- **December 26, 15:49 CET:** Deployed the local
  [aria2 module](../../modules/aria2.sh) patch and ran
  `sudo env ARIA2_ENABLE_BT=true new-action-x --update-no-xray --no-firewall`.
  Aria2 started listening on TCP and UDP 51413, HTTPS checks and the installer
  self-test passed, and the Xray process, Xray configuration timestamp, and
  firewall rules were unchanged. RPC port 6800 remained loopback-only.

## What the tests established

- The same [Ubuntu](https://releases.ubuntu.com/24.04/) magnet got metadata in
  4.3 s with its HTTPS tracker while DHT was off. Without the tracker, there
  were no peers during the test, even in a separate 70 s DHT-only run.
- A [Linux Mint](https://linuxmint.com/torrents/linuxmint-22.3-cinnamon-64bit.iso.torrent)
  magnet with only one UDP tracker got metadata in 3.2 s with DHT on. The off
  control found no peers in 15 s. Neither test downloaded the payload.
- The deployed resolver kept BitTorrent on when no override was passed. It
  respected an explicit `false` and defaulted to off on a fresh install.

## Follow-up

The VPS patch is a tracked local modification. The [installer bootstrap](../../install.sh)
keeps it by skipping the upstream script refresh while that modification exists.
Merge the persistence fix upstream before reconciling the VPS checkout; check
that the upstream module retains the opt-in before any later update. A successful
installer run alone does not show that new upstream scripts were fetched.

For the next incident, use the [aria2 magnet troubleshooting skill](../../.github/skills/aria2-magnet-troubleshooting/SKILL.md).
