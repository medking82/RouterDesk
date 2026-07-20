#!/bin/sh
# =============================================================================
#  RustDesk server uninstaller for ASUSWRT-Merlin + Entware routers.
#
#  Removes: services (init.d), 'rustdesk' control command, update + watchdog
#  cron jobs, the '# BEGIN rustdesk' ... '# END rustdesk' blocks in /jffs/scripts/
#  firewall-start + services-start, the live firewall rules, the binaries,
#  and the native webUI page (unmount + '# BEGIN rustdesk-webui' hook blocks
#  + /jffs/addons/rustdesk + its rustdesk_* custom_settings keys). The webUI
#  files are plumbing, not state - they are removed even WITHOUT --purge.
#
#  KEEPS (unless run with --purge):
#    /opt/rustdesk/id_ed25519 + id_ed25519.pub  (server identity - clients
#                                                break if you lose these)
#    /opt/rustdesk/db_v2.sqlite3                (registered peers)
#    /opt/rustdesk/rustdesk.conf                (your settings)
#
#  Usage:  sh uninstall.sh [--purge]
# =============================================================================
DIR=/opt/rustdesk
INITD=/opt/etc/init.d
FW=/jffs/scripts/firewall-start
SV=/jffs/scripts/services-start
SEV=/jffs/scripts/service-event
WEBUI_DIR=/jffs/addons/rustdesk
CUSTOM_SETTINGS=/jffs/addons/custom_settings.txt
PATH=/opt/bin:/opt/sbin:/usr/sbin:/usr/bin:/sbin:/bin; export PATH

# Tool probe that survives firmware busybox ash built WITHOUT the 'command'
# builtin (seen on Merlin 3006): 'command -v' first (short-circuits on normal
# shells), then busybox 'which', then the 'type' builtin as last resort.
have() { command -v "$1" >/dev/null 2>&1 || which "$1" >/dev/null 2>&1 || type "$1" >/dev/null 2>&1; }

PURGE=N
case "${1:-}" in
  --purge) PURGE=Y ;;
  '') ;;
  *) echo "Usage: $0 [--purge]"; exit 1 ;;
esac

echo "Stopping RustDesk services..."
[ -x "$INITD/S99hbbs" ] && "$INITD/S99hbbs" stop
[ -x "$INITD/S98hbbr" ] && "$INITD/S98hbbr" stop
have killall && { killall hbbs 2>/dev/null; killall hbbr 2>/dev/null; }

echo "Removing update + watchdog cron jobs..."
if have cru; then
  cru d RustDeskUpdate 2>/dev/null
  cru d RustDeskWatchdog 2>/dev/null
fi

echo "Removing webUI page (if installed)..."
if [ -x "$WEBUI_DIR/mount-webui.sh" ]; then
  # unmounts the page, removes the menu entry and strips its own
  # '# BEGIN rustdesk-webui' hook blocks from services-start + service-event
  "$WEBUI_DIR/mount-webui.sh" unmount
fi
strip_webui_block() { # fallback if mount-webui.sh itself is gone/broken
  [ -f "$1" ] || return 0
  grep -q '^# BEGIN rustdesk-webui$' "$1" 2>/dev/null || return 0
  sed '/^# BEGIN rustdesk-webui$/,/^# END rustdesk-webui$/d' "$1" > "$1.tmp" && mv "$1.tmp" "$1"
  chmod +x "$1"
  echo "Removed rustdesk-webui block from $1"
}
strip_webui_block "$SV"
strip_webui_block "$SEV"
rm -rf "$WEBUI_DIR"
[ -f "$CUSTOM_SETTINGS" ] && sed -i '/^rustdesk_/d' "$CUSTOM_SETTINGS" 2>/dev/null

strip_block() { # remove exactly our marker block from a jffs script
  [ -f "$1" ] || return 0
  grep -q '^# BEGIN rustdesk$' "$1" 2>/dev/null || return 0
  sed '/^# BEGIN rustdesk$/,/^# END rustdesk$/d' "$1" > "$1.tmp" && mv "$1.tmp" "$1"
  chmod +x "$1"
  echo "Removed rustdesk block from $1"
}
strip_block "$FW"
strip_block "$SV"

echo "Removing live firewall rules..."
for P in 21115 21116 21117; do
  while iptables -C INPUT -p tcp --dport "$P" -j ACCEPT 2>/dev/null; do
    iptables -D INPUT -p tcp --dport "$P" -j ACCEPT
  done
done
while iptables -C INPUT -p udp --dport 21116 -j ACCEPT 2>/dev/null; do
  iptables -D INPUT -p udp --dport 21116 -j ACCEPT
done
if have ip6tables; then
  for P in 21115 21116 21117; do
    while ip6tables -C INPUT -p tcp --dport "$P" -j ACCEPT 2>/dev/null; do
      ip6tables -D INPUT -p tcp --dport "$P" -j ACCEPT
    done
  done
  while ip6tables -C INPUT -p udp --dport 21116 -j ACCEPT 2>/dev/null; do
    ip6tables -D INPUT -p udp --dport 21116 -j ACCEPT
  done
fi

echo "Removing installed files..."
rm -f "$INITD/S98hbbr" "$INITD/S99hbbs" /opt/bin/rustdesk
rm -f "$DIR/hbbs" "$DIR/hbbr" "$DIR/rustdesk-utils" \
      "$DIR/hbbs.bak" "$DIR/hbbr.bak" "$DIR/rustdesk-utils.bak" \
      "$DIR/VERSION" "$DIR/update.sh" "$DIR/rd.zip" \
      "$DIR/hbbs.log" "$DIR/hbbr.log" "$DIR/update.log" \
      "$DIR/hbbs.pid" "$DIR/hbbr.pid" \
      "$DIR/watchdog.log" "$DIR/watchdog.log.old" \
      "$DIR/.stopped" "$DIR/.watchdog-halt" \
      /tmp/rustdesk-watchdog.fails /tmp/rustdesk-ctl.lock
rm -rf "$DIR/.update" "$DIR/.install-tmp"

if [ "$PURGE" = "Y" ]; then
  rm -rf "$DIR"
  echo ""
  echo "PURGED $DIR completely - server key, peer database and config are GONE."
  echo "Any clients configured against this server must be repointed."
else
  rm -f "$DIR/uninstall.sh"
  echo ""
  echo "Uninstalled. KEPT in $DIR:"
  echo "  id_ed25519 / id_ed25519.pub  (server identity)"
  echo "  db_v2.sqlite3                (peer database)"
  echo "  rustdesk.conf                (settings)"
  echo "Re-running install.sh will pick them up again unchanged."
  echo "To delete them too: sh uninstall.sh --purge"
fi
echo ""
echo "Note: only lines inside the '# BEGIN rustdesk' block were removed from"
echo "$FW / $SV - any rules you added there manually (outside the block) remain."
