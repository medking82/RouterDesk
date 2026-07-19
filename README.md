# RustDesk Server on ASUS RT-BE92U (Asuswrt-Merlin)

Self-hosted [RustDesk](https://rustdesk.com) ID/relay server (`hbbs` + `hbbr`) running
directly on an ASUS **RT-BE92U** router under Asuswrt-Merlin, via Entware on a USB drive.
Internet-reachable, auto-starts on boot, and **auto-updates itself** daily.

This repo is **infrastructure-as-code / backup** for that deployment — the actual binaries,
keys and DB live on the router. See [`docs/runbook.md`](docs/runbook.md) for the full
step-by-step build.

## Target

| | |
|---|---|
| Router | ASUS RT-BE92U |
| SoC | Broadcom BCM6765, quad-core **ARMv8 / aarch64** @ 2.0 GHz, 1 GB RAM |
| Firmware | Asuswrt-Merlin 3006.102.8 |
| Package env | Entware (glibc) on ext4 USB, mounted at `/tmp/mnt/router` → `/opt` |
| RustDesk server | OSS `rustdesk-server` arm64v8 (self-updating) |
| Reachability | TIME fibre, **public IPv4**, DDNS `home.hankee.com` (direct A record) |

## Ports (opened on the router's own INPUT chain, not port-forwarded)

| Port | Proto | Service | Purpose |
|------|-------|---------|---------|
| 21115 | TCP | hbbs | NAT type test |
| 21116 | TCP+**UDP** | hbbs | ID reg / heartbeat / hole-punch (UDP essential) |
| 21117 | TCP | hbbr | Relay traffic |
| 21118 / 21119 | TCP | hbbs / hbbr | Web client (listening but **not** firewall-opened) |

> The server runs **on** the router, so these are `iptables -I INPUT ... ACCEPT` rules
> (in `jffs/scripts/firewall-start`) — **not** WAN→LAN virtual-server / port-forward entries.

## Repo layout → where each file goes on the router

```
opt/etc/init.d/S98hbbr        ->  /opt/etc/init.d/S98hbbr      (hbbr service, chmod +x)
opt/etc/init.d/S99hbbs        ->  /opt/etc/init.d/S99hbbs      (hbbs service, chmod +x)
opt/rustdesk/update.sh        ->  /opt/rustdesk/update.sh      (auto-updater, chmod +x)
jffs/scripts/firewall-start   ->  /jffs/scripts/firewall-start (append if it exists)
jffs/scripts/services-start   ->  /jffs/scripts/services-start (boot autostart + cron)
docs/runbook.md               ->  the full deployment guide
```

Boot chain (services come up automatically):
`post-mount → /jffs/addons/amtm/mount-entware.mod → rc.unslung start → /opt/etc/init.d/S*`.
`services-start` re-runs `rc.unslung start` as an idempotent safety net and registers the
daily update cron.

## Auto-update

`update.sh` runs daily at 05:00 (cron via `cru`, registered in `services-start`):

1. Resolves the latest `rustdesk-server` tag from the GitHub `releases/latest` redirect
   (no API rate limit); compares to `/opt/rustdesk/VERSION`.
2. If newer: downloads the `arm64v8` zip, backs up the running binaries to `*.bak`,
   hot-swaps, restarts the services.
3. Health-checks that hbbs (21116) + hbbr (21117) are listening; **rolls back to `*.bak`
   automatically if not**. Logs to `/opt/rustdesk/update.log`.

No new release → it just logs `up-to-date` and exits; services are not touched.

## Client configuration

On every device (controller + controlled), set **ID/Relay Server**:

- ID Server: `home.hankee.com`
- Relay Server: `home.hankee.com`
- API Server: *(blank)*
- Key: `YwGbLNLbSBGF7fJIaIlMuBJA5vqggSzhRC+TfVhYqQk=`  *(this server's public key)*

`hbbs` runs with `-k _`, so only clients presenting this key may register (anti open-relay).

## 🔐 Secrets & state — NOT in this repo

`.gitignore` excludes them; back them up **separately** (they are irreplaceable):

- `id_ed25519` — server **private key**. Never commit. Losing it = every client must be
  reconfigured with a new key.
- `id_ed25519.pub` — public key (the value above).
- `db_v2.sqlite3` — device/peer records.

A normal Merlin firmware flash preserves Entware (USB) and `/jffs/scripts`. A **factory
reset wipes `/jffs`** — to restore: reinstall Entware, `git clone` this repo into place,
`chmod +x` the scripts, restore `id_ed25519*` + `db_v2.sqlite3` from your backup.

## Ops cheat-sheet

```sh
/opt/etc/init.d/S99hbbs restart   # restart hbbs (S98hbbr for relay)
ps w | grep hbb                   # running?
netstat -tln | grep 2111          # listening ports
cat /opt/rustdesk/update.log      # update history
/opt/rustdesk/update.sh           # force an update check now
```
