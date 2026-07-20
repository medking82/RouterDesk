# RustDesk Server on ASUSWRT-Merlin — Manual Deployment Runbook

This is the step-by-step **manual** walkthrough of everything `install.sh`
automates. You do not need it for a normal install — run the installer instead.
Keep it for understanding the moving parts, debugging one of them, or porting
the setup to other routers. Replace `ddns.example.com` with your own DDNS
hostname throughout.

Reference platform: ASUS RT-BE92U · BCM6765 quad-core **aarch64** · 1GB RAM · Merlin 3006.102.8
Assumed: public IPv4 · USB drive for Entware · a DDNS name resolving directly to the router.
RustDesk server = **hbbs** (ID/rendezvous) + **hbbr** (relay), OSS release (1.1.15 at the time of writing).

> Server runs **ON the router itself**, so you do NOT create a "port forward / virtual
> server" (that forwards to a LAN host). You open the router's **own INPUT firewall**.
> This is the #1 thing guides get wrong.

---

## 0. Prereqs (Web UI, once)

- Administration → System → **Enable SSH** = `LAN only`, port 22.
- Administration → System → **Enable JFFS custom scripts and configs** = `Yes`  ← REQUIRED for firewall-start / Entware boot scripts.
- DDNS `ddns.example.com` must resolve **directly to your public IPv4** (a plain A record).
  If it sits behind Cloudflare proxy (orange cloud) or any HTTP-only CDN, RustDesk will
  NOT work — it uses raw TCP/UDP on 2111x, not HTTP. Set the record to DNS-only / grey cloud.

SSH in from your PC:
```
ssh <your-admin-user>@192.168.50.1        # default ASUS LAN IP; use yours if changed
```

---

## 1. Entware on the USB (via amtm)

The USB partition must be a Linux filesystem (ext2/3/4). Check:
```
df -hT | grep -i mnt
```
If it shows ext4 → good. If it's NTFS/exFAT/FAT, format it via amtm (**this WIPES the drive**):
run `amtm` → *Format Disk* utility → pick the USB → ext4.

Install Entware:
```
amtm
```
→ choose the **Entware** installer → pick the USB partition → let it finish.
amtm auto-adds `/opt/etc/init.d/rc.unslung start` to `/jffs/scripts/services-start`
(this is what auto-starts our services at boot). Verify afterwards:
```
cat /jffs/scripts/services-start
```

Re-login to SSH (so `/opt/bin` is on PATH), then:
```
opkg update
opkg install unzip patchelf curl ca-bundle ca-certificates
```

---

## 2. Download & unpack hbbs / hbbr (arm64v8)

```
mkdir -p /opt/rustdesk && cd /opt/rustdesk
curl -fL -o rd.zip https://github.com/rustdesk/rustdesk-server/releases/latest/download/rustdesk-server-linux-arm64v8.zip
unzip -oj rd.zip          # -j flattens the internal arm64v8/ folder into cwd
chmod +x hbbs hbbr rustdesk-utils
ls -l hbbs hbbr
```
(`-oj` = overwrite + junk paths, so `hbbs`/`hbbr` land directly in `/opt/rustdesk`
regardless of the zip's inner folder. If curl gives a TLS/cert error, re-run
`opkg install ca-bundle` then retry.)

### 2a. glibc loader check (Entware is glibc-based, usually fine)
```
./hbbs --help
```
- Prints usage → **skip 2b**, go to step 3.
- Errors `not found` / `No such file or directory` **even though the file exists** →
  ELF interpreter mismatch, do 2b.

### 2b. Fix interpreter (only if 2a failed)
```
ls -l /opt/lib/ld-linux-aarch64.so.1        # confirm Entware's loader exists
patchelf --set-interpreter /opt/lib/ld-linux-aarch64.so.1 --set-rpath /opt/lib hbbs hbbr rustdesk-utils
./hbbs --help                                # should print usage now
```

---

## 3. First run → generate the key pair

```
cd /opt/rustdesk
./hbbs -r ddns.example.com:21117
```
It logs `Generating key pair` and starts listening. Press **Ctrl-C** to stop, then grab the public key:
```
cat /opt/rustdesk/id_ed25519.pub
```
Copy that string — every client needs it. (`-r` tells hbbs which relay host to hand
clients; it points at this same box via your DDNS.)

---

## 4. Auto-start services (Entware init.d)

Create `/opt/etc/init.d/S98hbbr`:
```
#!/bin/sh
DIR=/opt/rustdesk
PIDF=$DIR/hbbr.pid
case "$1" in
  start)
    [ -f "$PIDF" ] && kill -0 "$(cat $PIDF)" 2>/dev/null && { echo "hbbr already running"; exit 0; }
    cd "$DIR" || exit 1
    nohup "$DIR/hbbr" >"$DIR/hbbr.log" 2>&1 &
    echo $! > "$PIDF"; echo "hbbr started (pid $(cat $PIDF))" ;;
  stop)
    [ -f "$PIDF" ] && kill "$(cat $PIDF)" 2>/dev/null; rm -f "$PIDF"; echo "hbbr stopped" ;;
  restart) "$0" stop; sleep 1; "$0" start ;;
  *) echo "Usage: $0 {start|stop|restart}"; exit 1 ;;
esac
```

Create `/opt/etc/init.d/S99hbbs`:
```
#!/bin/sh
DIR=/opt/rustdesk
PIDF=$DIR/hbbs.pid
# -k _ restricts registration to clients presenting THIS server's key (anti open-relay)
ARGS="-r ddns.example.com:21117 -k _"
case "$1" in
  start)
    [ -f "$PIDF" ] && kill -0 "$(cat $PIDF)" 2>/dev/null && { echo "hbbs already running"; exit 0; }
    cd "$DIR" || exit 1
    nohup "$DIR/hbbs" $ARGS >"$DIR/hbbs.log" 2>&1 &
    echo $! > "$PIDF"; echo "hbbs started (pid $(cat $PIDF))" ;;
  stop)
    [ -f "$PIDF" ] && kill "$(cat $PIDF)" 2>/dev/null; rm -f "$PIDF"; echo "hbbs stopped" ;;
  restart) "$0" stop; sleep 1; "$0" start ;;
  *) echo "Usage: $0 {start|stop|restart}"; exit 1 ;;
esac
```

Make executable and start:
```
chmod +x /opt/etc/init.d/S98hbbr /opt/etc/init.d/S99hbbs
/opt/etc/init.d/S98hbbr start
/opt/etc/init.d/S99hbbs start
```

Verify both are listening:
```
ps w | grep -E 'hbb[sr]'
netstat -tlnp 2>/dev/null | grep -E ':2111[5-9]'
netstat -ulnp 2>/dev/null | grep ':21116'
```
Expect: hbbs on TCP 21115/21116/21118 + UDP 21116; hbbr on TCP 21117/21119.

---

## 5. Open the router's WAN firewall (INPUT, not port-forward)

Create `/jffs/scripts/firewall-start` (if it already exists, APPEND these lines, don't overwrite):
```
#!/bin/sh
for P in 21115 21116 21117; do
  iptables -I INPUT -p tcp --dport $P -j ACCEPT
done
iptables -I INPUT -p udp --dport 21116 -j ACCEPT
# add 21118 21119/tcp ONLY if you later use the RustDesk web client
```
Apply now (and it re-applies on every firewall restart / reboot):
```
chmod +x /jffs/scripts/firewall-start
service restart_firewall
```

---

## 6. Client configuration

RustDesk app → Settings → Network → (unlock) → **ID/Relay Server**:
- ID Server:    `ddns.example.com`
- Relay Server: `ddns.example.com`
- API Server:   *(leave blank — OSS)*
- Key:          *(paste contents of `id_ed25519.pub` from step 3)*

Apply. The main window's status dot should go **green / "Ready"**.
Do this on every device (controller and controlled).

---

## 7. Verify end-to-end

From a device on **cellular / off your home network**:
```
nc -vz ddns.example.com 21116        # TCP reachability; should say "open/succeeded"
```
Then do a real RustDesk connect controller → controlled.
On the router, watch logs live:
```
tail -f /opt/rustdesk/hbbs.log
```

---

## 8. Gotchas / maintenance

- **Public exposure**: 21115-21117 are now open to the internet. The `id_ed25519` key
  is the only gate — keep the private key on the router only; hand out just the `.pub`.
- **Relay bandwidth**: when direct P2P fails, session traffic flows through hbbr = your
  home **upload**. Fine for occasional support; heavy for HD screen streaming.
- **USB must stay plugged**: pull the stick and Entware (thus both services) vanish until
  remount. Use a reliable drive; don't hot-unplug.
- **Firmware upgrade**: Entware-on-USB + `/jffs/scripts/*` survive a normal Merlin flash.
  A **factory reset** or "format JFFS at next boot" wipes the jffs scripts — keep a copy of
  `firewall-start`, `S98hbbr`, `S99hbbs` off-router (this file is your backup).
- **IPv6**: rules above are IPv4 only. If clients must reach you over IPv6, mirror them with
  `ip6tables` in firewall-start.
- **Restart after edits**: `/opt/etc/init.d/S99hbbs restart` (same for hbbr).

---

## 9. Auto-update (keep hbbs/hbbr on the latest OSS release)

Daily-cron self-updater: checks the GitHub `releases/latest` redirect (no API rate limit),
downloads the new `arm64v8` zip only when the tag changed, backs up the running binaries,
hot-swaps, restarts, and **rolls back automatically if the health check fails**. Tracks the
installed tag in `/opt/rustdesk/VERSION`; logs to `/opt/rustdesk/update.log`.

### 9a. Install the updater
```
cat > /opt/rustdesk/update.sh <<'EOF'
#!/bin/sh
# RustDesk server auto-update (Entware/Merlin, arm64v8)
set -u
DIR=/opt/rustdesk
INIT=/opt/etc/init.d
LOG=$DIR/update.log
ASSET=rustdesk-server-linux-arm64v8.zip
LOADER=/opt/lib/ld-linux-aarch64.so.1
TMP=$DIR/.update
PATH=/opt/bin:/opt/sbin:/usr/sbin:/usr/bin:/sbin:/bin; export PATH
log() { echo "$(date '+%F %T') $*" >> "$LOG"; }

CUR=$(cat "$DIR/VERSION" 2>/dev/null || echo none)
URL=$(curl -fsSLI -o /dev/null -w '%{url_effective}' \
      https://github.com/rustdesk/rustdesk-server/releases/latest 2>/dev/null)
LATEST=$(basename "$URL")
case "$LATEST" in ""|latest|releases)
  log "ERR: cannot resolve latest tag (got '$LATEST')"; exit 1 ;; esac
[ "$LATEST" = "$CUR" ] && { log "up-to-date ($CUR)"; exit 0; }
log "update: $CUR -> $LATEST"

rm -rf "$TMP"; mkdir -p "$TMP"
curl -fL -o "$TMP/rd.zip" \
  "https://github.com/rustdesk/rustdesk-server/releases/download/$LATEST/$ASSET" \
  || { log "ERR: download failed"; exit 1; }
unzip -oj "$TMP/rd.zip" -d "$TMP" >/dev/null 2>&1 || { log "ERR: unzip"; exit 1; }
[ -f "$TMP/hbbs" ] && [ -f "$TMP/hbbr" ] || { log "ERR: binaries missing"; exit 1; }
chmod +x "$TMP/hbbs" "$TMP/hbbr" "$TMP/rustdesk-utils" 2>/dev/null

if ! "$TMP/hbbs" --help >/dev/null 2>&1; then
  [ -f "$LOADER" ] && command -v patchelf >/dev/null 2>&1 && \
    patchelf --set-interpreter "$LOADER" --set-rpath /opt/lib \
      "$TMP/hbbs" "$TMP/hbbr" "$TMP/rustdesk-utils" 2>/dev/null
  "$TMP/hbbs" --help >/dev/null 2>&1 || { log "ERR: new hbbs won't run"; exit 1; }
fi

"$INIT/S99hbbs" stop >/dev/null 2>&1; "$INIT/S98hbbr" stop >/dev/null 2>&1
for b in hbbs hbbr rustdesk-utils; do
  [ -f "$DIR/$b" ] && cp -f "$DIR/$b" "$DIR/$b.bak"
  [ -f "$TMP/$b" ] && cp -f "$TMP/$b" "$DIR/$b"
done
chmod +x "$DIR/hbbs" "$DIR/hbbr" "$DIR/rustdesk-utils" 2>/dev/null
"$INIT/S98hbbr" start >/dev/null 2>&1; "$INIT/S99hbbs" start >/dev/null 2>&1
sleep 3

if netstat -tln 2>/dev/null | grep -q ':21116' && \
   netstat -tln 2>/dev/null | grep -q ':21117'; then
  echo "$LATEST" > "$DIR/VERSION"; rm -rf "$TMP"
  log "OK: updated to $LATEST"
else
  log "ERR: health check failed -> rolling back"
  "$INIT/S99hbbs" stop >/dev/null 2>&1; "$INIT/S98hbbr" stop >/dev/null 2>&1
  for b in hbbs hbbr rustdesk-utils; do
    [ -f "$DIR/$b.bak" ] && cp -f "$DIR/$b.bak" "$DIR/$b"
  done
  "$INIT/S98hbbr" start >/dev/null 2>&1; "$INIT/S99hbbs" start >/dev/null 2>&1
  log "rolled back to previous ($CUR)"; exit 1
fi
EOF
chmod +x /opt/rustdesk/update.sh
```

### 9b. Schedule it (daily 05:00) + survive reboot
`cru` cron jobs don't persist a reboot on their own, so also register it in `services-start`:
```
[ -f /jffs/scripts/services-start ] || printf '#!/bin/sh\n' > /jffs/scripts/services-start
grep -q RustDeskUpdate /jffs/scripts/services-start || \
  echo 'cru a RustDeskUpdate "0 5 * * * /opt/rustdesk/update.sh"' >> /jffs/scripts/services-start
chmod +x /jffs/scripts/services-start
cru a RustDeskUpdate "0 5 * * * /opt/rustdesk/update.sh"   # activate now, no reboot
cru l | grep RustDesk                                      # verify the job exists
```

### 9c. Test once + monitor
```
/opt/rustdesk/update.sh
cat /opt/rustdesk/update.log
```
First run with no `VERSION` file reconciles to latest (may reinstall the same tag once — harmless),
then writes `/opt/rustdesk/VERSION`. Afterwards it only acts on a genuine version bump.

**Notes / caveats**
- Only stable OSS releases are pulled (`releases/latest` excludes pre-releases).
- Unattended upgrade = you trust upstream to not ship a broken build; the built-in
  health-check + `.bak` rollback is your safety net. Check `update.log` occasionally.
- Server key (`id_ed25519`) and the sqlite DB are untouched by updates — clients keep working.
- This updates the **server** on the router. The RustDesk **client apps** update themselves
  (or you update them from rustdesk.com) — independent of this.

---

## Port reference

| Port         | Proto   | Service | Purpose                        |
|--------------|---------|---------|--------------------------------|
| 21115        | TCP     | hbbs    | NAT type test                  |
| 21116        | TCP+UDP | hbbs    | ID reg / heartbeat / hole-punch (UDP is essential — missing UDP = "relay only") |
| 21117        | TCP     | hbbr    | Relay traffic                  |
| 21118        | TCP     | hbbs    | Web client (optional)          |
| 21119        | TCP     | hbbr    | Web client relay (optional)    |
