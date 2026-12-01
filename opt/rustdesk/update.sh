#!/bin/sh
# RustDesk server auto-update (Entware/Merlin).
# Architecture comes from RD_ARCH in rustdesk.conf (default arm64v8).
set -u
umask 022
DIR=/opt/rustdesk
INIT=/opt/etc/init.d
LOG=$DIR/update.log
RD_ARCH=arm64v8
[ -f "$DIR/rustdesk.conf" ] && . "$DIR/rustdesk.conf"
ASSET=rustdesk-server-linux-${RD_ARCH}.zip
LOADER=$(ls /opt/lib/ld-linux* 2>/dev/null | head -n 1)
TMP=$DIR/.update
PATH=/opt/bin:/opt/sbin:/usr/sbin:/usr/bin:/sbin:/bin; export PATH
log() { echo "$(date '+%F %T') $*" >> "$LOG"; }
# Tool probe that survives firmware busybox ash built WITHOUT the 'command'
# builtin (seen on Merlin 3006): 'command -v' first (short-circuits on normal
# shells), then busybox 'which', then the 'type' builtin as last resort.
have() { command -v "$1" >/dev/null 2>&1 || which "$1" >/dev/null 2>&1 || type "$1" >/dev/null 2>&1; }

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
  [ -f "$LOADER" ] && have patchelf && \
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
