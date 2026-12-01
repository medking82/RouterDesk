#!/bin/sh
# =============================================================================
#  RustDesk server one-click installer for ASUSWRT-Merlin routers + Entware.
#
#  Installs hbbs (ID/rendezvous) + hbbr (relay) ON the router itself:
#  binaries under /opt/rustdesk, Entware init.d services, INPUT firewall
#  rules (NOT port-forwards), a daily self-updater with rollback, the
#  'rustdesk' control command (TUI + scriptable backend), and (optional) a
#  native router webUI page (left menu: Addons > RustDesk).
#
#  Usage (over SSH, as the router admin):
#      sh install.sh
#  Non-interactive pre-seed (optional):
#      RD_RELAY_HOST=ddns.example.com RD_ENFORCE_KEY=Y RD_ENABLE_IPV6=N \
#      RD_WEBUI=Y sh install.sh
#
#  curl|sh friendly: nothing executes until the very last line, so a
#  truncated download cannot half-run. Safe to RE-RUN over an existing
#  install: server key, peer DB and rustdesk.conf are preserved; binaries
#  and scripts are refreshed.
# =============================================================================

# Merlin's default umask is 000; keep created files out of world-write.
umask 022

DIR=/opt/rustdesk
INITD=/opt/etc/init.d
BINDIR=/opt/bin
FW=/jffs/scripts/firewall-start
SV=/jffs/scripts/services-start
WEBUI_DIR=/jffs/addons/rustdesk
CUSTOM_SETTINGS=/jffs/addons/custom_settings.txt
REPO=rustdesk/rustdesk-server
TMPD=$DIR/.install-tmp
TTY=/dev/tty
PATH=/opt/bin:/opt/sbin:/usr/sbin:/usr/bin:/sbin:/bin; export PATH

say()  { printf '%s\n' "$*"; }
warn() { printf 'WARN: %s\n' "$*" >&2; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
hr()   { say "----------------------------------------------------------------"; }

# Tool probe that survives firmware busybox ash built WITHOUT the 'command'
# builtin (seen on Merlin 3006): 'command -v' first (short-circuits on normal
# shells), then busybox 'which', then the 'type' builtin as last resort.
have() { command -v "$1" >/dev/null 2>&1 || which "$1" >/dev/null 2>&1 || type "$1" >/dev/null 2>&1; }

# -r/-w only test permission bits; a session with no controlling terminal
# (plain ssh) still fails to OPEN /dev/tty (ENXIO) - probe with a real open.
# Subshells are load-bearing: ':' is a POSIX special builtin, so a redirection
# error on it is FATAL in ash unless confined to a subshell.
have_tty() { ( : < "$TTY" ) 2>/dev/null && ( : > "$TTY" ) 2>/dev/null; }

ask() { # $1=prompt $2=default -> sets REPLY
  REPLY=
  if have_tty; then
    printf '%s' "$1" > "$TTY"
    read -r REPLY < "$TTY" || REPLY=
  fi
  [ -n "$REPLY" ] || REPLY=$2
}

ask_yn() { # $1=question $2=default(Y|N) -> sets YN
  if [ "$2" = "Y" ]; then HINT="[Y/n]"; else HINT="[y/N]"; fi
  while :; do
    ask "$1 $HINT " "$2"
    case "$REPLY" in
      Y|y|YES|yes|Yes) YN=Y; return 0 ;;
      N|n|NO|no|No)    YN=N; return 0 ;;
    esac
    have_tty || { YN=$2; return 0; }
    printf 'Please answer y or n.\n' > "$TTY"
  done
}

valid_host() { case "$1" in ''|*[!A-Za-z0-9.-]*) return 1 ;; *) return 0 ;; esac; }

get_conf() { sed -n "s/^$1=//p" "$DIR/rustdesk.conf" 2>/dev/null | tail -n 1; }

preflight() {
  uid=$(id -u 2>/dev/null) || uid=""
  if [ -n "$uid" ]; then
    [ "$uid" = "0" ] || die "run this as the router admin user (uid 0) over SSH"
  else
    # trimmed firmware busybox may lack the id applet: root-only-writable paths as fallback
    [ -w /jffs ] || [ -w /tmp/home/root ] || die "run this as the router admin user (uid 0) over SSH"
  fi
  have nvram || die "nvram not found - this installer targets ASUSWRT-Merlin routers"
  have iptables || die "iptables not found"
  have cru || die "cru (cron helper) not found - is this really ASUSWRT-Merlin?"
  [ "$(nvram get jffs2_scripts 2>/dev/null)" = "1" ] || die "JFFS custom scripts are DISABLED. Web UI: Administration > System > 'Enable JFFS custom scripts and configs' = Yes, reboot, then re-run."
  mkdir -p /jffs/scripts 2>/dev/null || die "cannot create /jffs/scripts"
  have opkg || die "Entware not found (opkg missing). Install it first: run 'amtm', choose the Entware installer (needs a USB drive with a Linux filesystem), then re-run this script."
  if [ -f "$DIR/hbbs" ] || [ -f "$DIR/rustdesk.conf" ]; then
    say "Existing installation detected - refreshing binaries + scripts."
    say "Your server key, peer database and settings will be PRESERVED."
  fi
}

check_ram() {
  # hbbs+hbbr are lightweight, but small-RAM routers WILL OOM-kill them under
  # load unless swap exists (the classic "worked for a week then died" story).
  MEMKB=$(sed -n 's/^MemTotal:[[:space:]]*\([0-9][0-9]*\).*/\1/p' /proc/meminfo 2>/dev/null)
  case "$MEMKB" in ''|*[!0-9]*) return 0 ;; esac
  if [ "$MEMKB" -lt 524288 ]; then      # < 512 MB
    hr
    say "!!! LOW RAM: this router reports only $((MEMKB / 1024)) MB total memory."
    say "!!! Running the RustDesk server here without swap risks OOM kills."
    say "!!! STRONGLY recommended before proceeding: create a swap file of"
    say "!!! 1 GB or more on the USB drive (easiest: run 'amtm', option 'sw')."
    if [ "${RD_LOWRAM_OK:-}" = "Y" ]; then
      say "RD_LOWRAM_OK=Y set - proceeding despite low RAM."
    else
      ask_yn "Proceed anyway WITHOUT the recommended swap?" "N"
      [ "$YN" = "Y" ] || die "aborted on low RAM. Add >=1 GB swap (amtm > sw), or re-run with RD_LOWRAM_OK=Y to override."
    fi
  elif [ "$MEMKB" -lt 1048576 ]; then   # 512 MB .. 1 GB
    say "Note: $((MEMKB / 1024)) MB RAM - consider >=1 GB swap (amtm > sw) for headroom."
  fi
}

detect_arch() {
  M=$(uname -m)
  case "$M" in
    aarch64) ARCH_TAG=arm64v8 ;;
    armv7l)  ARCH_TAG=armv7 ;;
    *) die "unsupported CPU architecture '$M'. Supported: aarch64 (arm64v8), armv7l (armv7). rustdesk-server publishes no build for this router." ;;
  esac
  say "Architecture: $M -> $ARCH_TAG"
}

install_deps() {
  say "Installing dependencies via opkg (curl unzip ca-bundle ca-certificates)..."
  opkg update >/dev/null 2>&1 || warn "opkg update failed - continuing with cached package lists"
  opkg install curl unzip ca-bundle ca-certificates >/dev/null 2>&1
  have curl  || die "curl is required but could not be installed"
  have unzip || die "unzip is required but could not be installed"
}

resolve_latest() {
  say "Resolving latest rustdesk-server release (via GitHub redirect, no API)..."
  URL=$(curl -fsSLI -o /dev/null -w '%{url_effective}' "https://github.com/$REPO/releases/latest" 2>/dev/null)
  LATEST=$(basename "$URL" 2>/dev/null)
  case "$LATEST" in
    ""|latest|releases) die "cannot resolve the latest release tag (no internet / DNS problem?). Try again." ;;
  esac
  say "Latest release: $LATEST"
}

download_binaries() {
  ASSET=rustdesk-server-linux-$ARCH_TAG.zip
  mkdir -p "$DIR" || die "cannot create $DIR (is the USB /opt mounted?)"
  rm -rf "$TMPD"; mkdir -p "$TMPD" || die "cannot create $TMPD"
  say "Downloading $ASSET ..."
  curl -fL -o "$TMPD/rd.zip" "https://github.com/$REPO/releases/download/$LATEST/$ASSET" \
    || die "download failed (network? TLS certs? try: opkg install ca-bundle)"
  unzip -oj "$TMPD/rd.zip" -d "$TMPD" >/dev/null || die "unzip failed"
  [ -f "$TMPD/hbbs" ] && [ -f "$TMPD/hbbr" ] || die "downloaded zip did not contain hbbs/hbbr"
  chmod +x "$TMPD/hbbs" "$TMPD/hbbr" "$TMPD/rustdesk-utils" 2>/dev/null
}

runtest_binaries() {
  say "Run-testing the downloaded binaries..."
  if "$TMPD/hbbs" --help >/dev/null 2>&1; then
    say "Binaries run natively (glibc Entware)."
    return 0
  fi
  warn "hbbs did not run natively - attempting the patchelf interpreter fix..."
  have patchelf || opkg install patchelf >/dev/null 2>&1
  have patchelf || die "binaries do not run here and patchelf is unavailable - unsupported router/libc"
  LOADER=$(ls /opt/lib/ld-linux* 2>/dev/null | head -n 1)
  [ -n "$LOADER" ] && [ -f "$LOADER" ] || die "binaries do not run and no Entware loader (/opt/lib/ld-linux*) exists - unsupported router/libc"
  patchelf --set-interpreter "$LOADER" --set-rpath /opt/lib \
    "$TMPD/hbbs" "$TMPD/hbbr" "$TMPD/rustdesk-utils" 2>/dev/null
  "$TMPD/hbbs" --help >/dev/null 2>&1 || die "hbbs still fails after patchelf - unsupported router/libc"
  say "patchelf fix applied (interpreter: $LOADER)."
}

gather_settings() {
  CUR_RELAY=$(get_conf RELAY_HOST)
  CUR_KEY=$(get_conf ENFORCE_KEY)
  CUR_V6=$(get_conf ENABLE_IPV6)
  CUR_AR=$(get_conf ALWAYS_USE_RELAY)
  DEF_RELAY=${RD_RELAY_HOST:-$CUR_RELAY}
  DEF_KEY=${RD_ENFORCE_KEY:-${CUR_KEY:-Y}}
  case "$DEF_KEY" in Y|N) ;; *) DEF_KEY=Y ;; esac
  ALWAYS_USE_RELAY=${CUR_AR:-N}
  case "$ALWAYS_USE_RELAY" in Y|N) ;; *) ALWAYS_USE_RELAY=N ;; esac

  hr
  say "RustDesk clients will connect to a hostname that must resolve DIRECTLY"
  say "to this router's public IP - a plain A (and optionally AAAA) record,"
  say "e.g. your ASUS DDNS name (myrouter.asuscomm.com) or ddns.example.com."
  say "NO Cloudflare proxy / HTTP CDN: RustDesk speaks raw TCP/UDP on 2111x."
  TRIES=0
  while :; do
    if [ -n "$DEF_RELAY" ]; then
      ask "Relay/ID host (DDNS name) [$DEF_RELAY]: " "$DEF_RELAY"
    else
      ask "Relay/ID host (DDNS name): " ""
    fi
    RELAY_HOST=$REPLY
    case "$RELAY_HOST" in *:[0-9]*) RELAY_HOST=${RELAY_HOST%:*} ;; esac
    valid_host "$RELAY_HOST" && break
    TRIES=$((TRIES+1))
    [ "$TRIES" -ge 3 ] && die "no valid relay host given. Non-interactive? Pre-seed it: RD_RELAY_HOST=ddns.example.com sh install.sh"
    warn "invalid host '$RELAY_HOST' (allowed: letters, digits, dots, hyphens)"
    have_tty || die "no terminal to prompt on. Pre-seed it: RD_RELAY_HOST=ddns.example.com sh install.sh"
  done

  ask_yn "Enforce the server key (-k _)? Only clients that present this server's public key may register/relay (recommended)" "$DEF_KEY"
  ENFORCE_KEY=$YN

  IPV6_SVC=$(nvram get ipv6_service 2>/dev/null)
  if [ -n "$IPV6_SVC" ] && [ "$IPV6_SVC" != "disabled" ]; then
    DEF_V6=${RD_ENABLE_IPV6:-${CUR_V6:-Y}}
    case "$DEF_V6" in Y|N) ;; *) DEF_V6=Y ;; esac
    ask_yn "IPv6 is active on this router ($IPV6_SVC). Also open the RustDesk ports over IPv6 (ip6tables)?" "$DEF_V6"
    ENABLE_IPV6=$YN
  else
    ENABLE_IPV6=N
    say "IPv6 service is disabled on this router - skipping IPv6 firewall rules."
  fi

  # Optional native webUI page (Addons > RustDesk). Re-run default = current
  # state: webui installed -> Y; prior install without webui -> N; fresh -> Y.
  if nvram get rc_support 2>/dev/null | grep -q am_addons; then
    if [ -f "$WEBUI_DIR/rustdesk.asp" ]; then
      CUR_WEBUI=Y
    elif [ -f "$DIR/hbbs" ] || [ -f "$DIR/rustdesk.conf" ]; then
      CUR_WEBUI=N
    else
      CUR_WEBUI=
    fi
    DEF_WEBUI=${RD_WEBUI:-${CUR_WEBUI:-Y}}
    case "$DEF_WEBUI" in Y|N) ;; *) DEF_WEBUI=Y ;; esac
    ask_yn "Install the native router webUI page (left menu: Addons > RustDesk)?" "$DEF_WEBUI"
    INSTALL_WEBUI=$YN
  else
    INSTALL_WEBUI=N
    say "Firmware has no addon webUI support (no am_addons) - skipping the webUI page."
  fi
}

stop_services() {
  [ -x "$INITD/S99hbbs" ] && "$INITD/S99hbbs" stop >/dev/null 2>&1
  [ -x "$INITD/S98hbbr" ] && "$INITD/S98hbbr" stop >/dev/null 2>&1
  have killall && { killall hbbs 2>/dev/null; killall hbbr 2>/dev/null; }
  return 0
}

install_binaries() {
  for B in hbbs hbbr rustdesk-utils; do
    [ -f "$TMPD/$B" ] || continue
    [ -f "$DIR/$B" ] && cp -f "$DIR/$B" "$DIR/$B.bak"
    cp -f "$TMPD/$B" "$DIR/$B" || die "cannot install $B into $DIR"
    chmod +x "$DIR/$B"
  done
  echo "$LATEST" > "$DIR/VERSION"
  rm -rf "$TMPD"
  say "Binaries installed ($LATEST)."
}

write_conf() {
  cat > "$DIR/rustdesk.conf.tmp" <<EOF
# RustDesk server configuration - sourced by:
#   /opt/etc/init.d/S99hbbs + S98hbbr   (service arguments)
#   /jffs/scripts/firewall-start block  (ENABLE_IPV6)
#   /opt/rustdesk/update.sh             (RD_ARCH)
# Edit via the 'rustdesk' command, or by hand + 'rustdesk restart'.
RELAY_HOST=$RELAY_HOST
ENFORCE_KEY=$ENFORCE_KEY
ENABLE_IPV6=$ENABLE_IPV6
ALWAYS_USE_RELAY=$ALWAYS_USE_RELAY
RD_ARCH=$ARCH_TAG
# --- Optional hbbr relay bandwidth tuning (advanced; normally leave unset).
# Set a value + 'rustdesk restart' to override the upstream defaults:
#   SINGLE_BANDWIDTH    per-connection cap, Mb/s        (upstream default 128)
#   TOTAL_BANDWIDTH     whole-relay cap, Mb/s           (upstream default 1024)
#   LIMIT_SPEED         throttle for downgraded conns   (upstream default 32)
#   DOWNGRADE_THRESHOLD downgrade trigger ratio         (upstream default 0.66)
EOF
  # preserve any tuning values the user set in the previous conf (re-run safety)
  for RD_K in SINGLE_BANDWIDTH TOTAL_BANDWIDTH LIMIT_SPEED DOWNGRADE_THRESHOLD; do
    RD_V=$(get_conf "$RD_K")
    [ -n "$RD_V" ] && printf '%s=%s\n' "$RD_K" "$RD_V" >> "$DIR/rustdesk.conf.tmp"
  done
  mv "$DIR/rustdesk.conf.tmp" "$DIR/rustdesk.conf"
  say "Wrote $DIR/rustdesk.conf"
}

generate_key() {
  if [ -f "$DIR/id_ed25519" ]; then
    say "Existing server key found - keeping it (your clients stay valid)."
    chmod 600 "$DIR/id_ed25519"
    return 0
  fi
  say "Generating server key pair (short first hbbs run)..."
  cd "$DIR" || die "cannot cd $DIR"
  ./hbbs >"$DIR/hbbs.log" 2>&1 &
  KPID=$!
  I=0
  while [ "$I" -lt 20 ]; do
    [ -f "$DIR/id_ed25519.pub" ] && break
    sleep 1; I=$((I+1))
  done
  kill "$KPID" 2>/dev/null
  wait "$KPID" 2>/dev/null
  [ -f "$DIR/id_ed25519" ] || die "key generation failed - see $DIR/hbbs.log"
  chmod 600 "$DIR/id_ed25519"
  say "Server key generated."
}

install_payload() { # $1=payload fn suffix  $2=destination path  [$3=mode, default +x]
  PFN=payload_$1
  "$PFN" > "$2.rdnew" || die "cannot write $2"
  mv "$2.rdnew" "$2" || die "cannot install $2"
  chmod "${3:-+x}" "$2"
}

install_scripts() {
  mkdir -p "$INITD" "$BINDIR"
  install_payload S98hbbr   "$INITD/S98hbbr"
  install_payload S99hbbs   "$INITD/S99hbbs"
  install_payload update    "$DIR/update.sh"
  install_payload rustdesk  "$BINDIR/rustdesk"
  install_payload uninstall "$DIR/uninstall.sh"
  say "Installed init.d services, updater, uninstaller and the 'rustdesk' command."
}

ensure_script() { # create a /jffs/scripts file with shebang if absent
  if [ ! -f "$1" ]; then printf '#!/bin/sh\n' > "$1"; fi
  chmod +x "$1"
}

strip_block() { # remove exactly our marker block
  [ -f "$1" ] || return 0
  grep -q '^# BEGIN rustdesk$' "$1" 2>/dev/null || return 0
  sed '/^# BEGIN rustdesk$/,/^# END rustdesk$/d' "$1" > "$1.tmp" && mv "$1.tmp" "$1"
  chmod +x "$1"
}

write_fw_block() {
  ensure_script "$FW"; strip_block "$FW"
  cat >> "$FW" <<'EOF'
# BEGIN rustdesk
# RustDesk server runs ON this router -> open its own INPUT chain (NOT a
# port-forward). Idempotent (-C check before -I insert). IPv6 rules follow
# ENABLE_IPV6 in /opt/rustdesk/rustdesk.conf. Subshell = no var leakage.
(
  # tool probe: firmware ash may lack the 'command' builtin (Merlin 3006)
  have() { command -v "$1" >/dev/null 2>&1 || which "$1" >/dev/null 2>&1 || type "$1" >/dev/null 2>&1; }
  ENABLE_IPV6=N
  [ -f /opt/rustdesk/rustdesk.conf ] && . /opt/rustdesk/rustdesk.conf
  for RD_P in 21115 21116 21117; do
    iptables -C INPUT -p tcp --dport "$RD_P" -j ACCEPT 2>/dev/null || iptables -I INPUT -p tcp --dport "$RD_P" -j ACCEPT
  done
  iptables -C INPUT -p udp --dport 21116 -j ACCEPT 2>/dev/null || iptables -I INPUT -p udp --dport 21116 -j ACCEPT
  if [ "$ENABLE_IPV6" = "Y" ] && have ip6tables; then
    for RD_P in 21115 21116 21117; do
      ip6tables -C INPUT -p tcp --dport "$RD_P" -j ACCEPT 2>/dev/null || ip6tables -I INPUT -p tcp --dport "$RD_P" -j ACCEPT
    done
    ip6tables -C INPUT -p udp --dport 21116 -j ACCEPT 2>/dev/null || ip6tables -I INPUT -p udp --dport 21116 -j ACCEPT
  fi
)
# END rustdesk
EOF
  say "Firewall block written to $FW"
}

write_sv_block() {
  ensure_script "$SV"; strip_block "$SV"
  cat >> "$SV" <<'EOF'
# BEGIN rustdesk
# Safety net: make sure Entware init.d services start at boot (idempotent).
[ -x /opt/etc/init.d/rc.unslung ] && /opt/etc/init.d/rc.unslung start
# Daily RustDesk server self-update at 05:00 (health-checked, auto-rollback).
cru a RustDeskUpdate "0 5 * * * /opt/rustdesk/update.sh"
# Crash watchdog every 5 min (restarts dead daemons; respects 'rustdesk stop').
cru a RustDeskWatchdog "*/5 * * * * /opt/bin/rustdesk watchdog"
# END rustdesk
EOF
  cru a RustDeskUpdate "0 5 * * * /opt/rustdesk/update.sh"
  cru a RustDeskWatchdog "*/5 * * * * /opt/bin/rustdesk watchdog"
  say "Boot/cron block written to $SV (daily update 05:00 + 5-min watchdog registered)."
}

remove_webui() { # user answered N while a webui install exists -> remove it
  [ -f "$WEBUI_DIR/rustdesk.asp" ] || [ -f "$WEBUI_DIR/mount-webui.sh" ] || return 0
  say "Removing the previously installed webUI page (answered N)..."
  [ -x "$WEBUI_DIR/mount-webui.sh" ] && "$WEBUI_DIR/mount-webui.sh" unmount
  rm -rf "$WEBUI_DIR"
  [ -f "$CUSTOM_SETTINGS" ] && sed -i '/^rustdesk_/d' "$CUSTOM_SETTINGS" 2>/dev/null
  return 0
}

setup_webui() {
  if [ "$INSTALL_WEBUI" != "Y" ]; then
    remove_webui
    return 0
  fi
  say "Installing the native webUI page (Addons > RustDesk)..."
  mkdir -p "$WEBUI_DIR" || { warn "cannot create $WEBUI_DIR - skipping the webUI page"; return 0; }
  install_payload webui_asp   "$WEBUI_DIR/rustdesk.asp" 0644
  install_payload mount_webui "$WEBUI_DIR/mount-webui.sh"
  # mount wires everything else itself: menuTree entry + page slot, and the
  # '# BEGIN rustdesk-webui' hook blocks in /jffs/scripts/services-start
  # (boot remount) + /jffs/scripts/service-event (webUI action dispatch).
  if "$WEBUI_DIR/mount-webui.sh" mount; then
    say "webUI page mounted (router UI left menu: Addons > RustDesk)."
  else
    warn "webUI mount failed - server install is unaffected. See syslog (tag rustdesk-webui); retry with: $WEBUI_DIR/mount-webui.sh mount"
  fi
  return 0
}

apply_fw_now() {
  say "Applying firewall rules now..."
  for P in 21115 21116 21117; do
    iptables -C INPUT -p tcp --dport "$P" -j ACCEPT 2>/dev/null || iptables -I INPUT -p tcp --dport "$P" -j ACCEPT
  done
  iptables -C INPUT -p udp --dport 21116 -j ACCEPT 2>/dev/null || iptables -I INPUT -p udp --dport 21116 -j ACCEPT
  if have ip6tables; then
    if [ "$ENABLE_IPV6" = "Y" ]; then
      for P in 21115 21116 21117; do
        ip6tables -C INPUT -p tcp --dport "$P" -j ACCEPT 2>/dev/null || ip6tables -I INPUT -p tcp --dport "$P" -j ACCEPT
      done
      ip6tables -C INPUT -p udp --dport 21116 -j ACCEPT 2>/dev/null || ip6tables -I INPUT -p udp --dport 21116 -j ACCEPT
    else
      for P in 21115 21116 21117; do
        while ip6tables -C INPUT -p tcp --dport "$P" -j ACCEPT 2>/dev/null; do ip6tables -D INPUT -p tcp --dport "$P" -j ACCEPT; done
      done
      while ip6tables -C INPUT -p udp --dport 21116 -j ACCEPT 2>/dev/null; do ip6tables -D INPUT -p udp --dport 21116 -j ACCEPT; done
    fi
  fi
}

start_services() {
  "$INITD/S98hbbr" start
  "$INITD/S99hbbs" start
  sleep 3
  OK=Y
  netstat -tln 2>/dev/null | grep -q ':21116' || OK=N
  netstat -tln 2>/dev/null | grep -q ':21117' || OK=N
  netstat -uln 2>/dev/null | grep -q ':21116' || OK=N
  if [ "$OK" = "Y" ]; then
    say "Services are up (hbbs tcp/udp 21116, hbbr tcp 21117)."
  else
    warn "services started but not all ports are listening yet - check $DIR/hbbs.log and $DIR/hbbr.log"
  fi
}

is_rfc1918_or_cgnat() { # IPv4 in 10/8, 172.16/12, 192.168/16, 100.64/10, 169.254/16
  case "$1" in ''|*[!0-9.]*) return 1 ;; esac
  OIFS=$IFS; IFS=.; set -- $1; IFS=$OIFS
  [ $# -eq 4 ] || return 1
  A=$1; B=$2
  [ "$A" = "10" ] && return 0
  [ "$A" = "192" ] && [ "$B" = "168" ] && return 0
  [ "$A" = "169" ] && [ "$B" = "254" ] && return 0
  if [ "$A" = "172" ]; then [ "$B" -ge 16 ] 2>/dev/null && [ "$B" -le 31 ] && return 0; fi
  if [ "$A" = "100" ]; then [ "$B" -ge 64 ] 2>/dev/null && [ "$B" -le 127 ] && return 0; fi
  return 1
}

external_ipv4() {
  for U in https://ifconfig.me https://api.ipify.org http://checkip.amazonaws.com; do
    E=$(curl -4 -fsS --max-time 8 "$U" 2>/dev/null | tr -d ' \r\n')
    case "$E" in ''|*[!0-9.]*) continue ;; esac
    printf '%s\n' "$E"; return 0
  done
  return 1
}

cgnat_check() {
  hr
  say "Public reachability check (CGNAT detection)..."
  WAN=$(nvram get wan0_ipaddr 2>/dev/null)
  if [ -z "$WAN" ] || [ "$WAN" = "0.0.0.0" ]; then WAN=$(nvram get wan_ipaddr 2>/dev/null); fi
  EXT=$(external_ipv4) || EXT=
  say "  WAN interface IPv4 : ${WAN:-unknown}"
  say "  External echo IPv4 : ${EXT:-unreachable}"
  CGNAT=N
  if [ -n "$WAN" ] && is_rfc1918_or_cgnat "$WAN"; then CGNAT=Y; fi
  if [ -n "$WAN" ] && [ -n "$EXT" ] && [ "$WAN" != "$EXT" ]; then CGNAT=Y; fi
  if [ "$CGNAT" = "Y" ]; then
    say ""
    say "  !!! Your router does NOT appear to have a public IPv4 address"
    say "  !!! (CGNAT or double-NAT: WAN IP is private/shared or differs from"
    say "  !!! the address the internet sees). Remote IPv4 access WILL NOT"
    say "  !!! WORK no matter which ports are open. Honest options:"
    say "  !!!   1. IPv6 end-to-end - both sides need working IPv6; use an"
    say "  !!!      AAAA/dual-stack DDNS name and enable the IPv6 rules here."
    say "  !!!   2. Ask your ISP for a public IPv4 (often a paid add-on)."
    say "  !!!   3. Use it LAN/VPN-only (WireGuard into your LAN, then connect)."
  elif [ -z "$EXT" ]; then
    say "  Could not reach an external echo service to cross-check; WAN IP"
    say "  looks public, but verify remote access from a mobile connection."
  else
    say "  OK: WAN IPv4 matches the external echo - router is directly reachable."
  fi
}

summary() {
  hr
  say "Install complete."
  say ""
  say "  Server version   : $LATEST"
  say "  Relay/ID host    : $RELAY_HOST"
  say "  Key enforced     : $ENFORCE_KEY    Always-relay: $ALWAYS_USE_RELAY    IPv6 rules: $ENABLE_IPV6"
  say "  Open WAN ports   : tcp 21115 21116 21117 + udp 21116 (INPUT rules)"
  PUB=$(cat "$DIR/id_ed25519.pub" 2>/dev/null)
  say "  Server public key: ${PUB:-(missing - check $DIR)}"
  say ""
  say "Configure EVERY RustDesk client (Settings > Network > ID/Relay Server):"
  say "  ID server    : $RELAY_HOST"
  say "  Relay server : $RELAY_HOST"
  say "  API server   : (leave blank)"
  if [ "$ENFORCE_KEY" = "Y" ]; then
    say "  Key          : ${PUB:-(copy from $DIR/id_ed25519.pub)}"
  else
    say "  Key          : (optional - key enforcement is OFF)"
  fi
  say ""
  if [ "$INSTALL_WEBUI" = "Y" ]; then
    say "Router webUI     : left menu Addons > RustDesk (re-login if not visible)"
    say ""
  fi
  say "Manage any time:  rustdesk          (interactive menu)"
  say "                  rustdesk status|logs|update|set-relay|set-ipv6|toggle-key|..."
  say "Daily self-update runs at 05:00 with health-check + auto-rollback."
  say "Crash watchdog runs every 5 min ('rustdesk stop' keeps it quiet on purpose)."
  say "Uninstall:        sh $DIR/uninstall.sh   (--purge also deletes key/db/conf)"
}

main() {
  say "RustDesk server installer for ASUSWRT-Merlin + Entware"
  hr
  preflight
  check_ram
  detect_arch
  install_deps
  resolve_latest
  download_binaries
  runtest_binaries
  gather_settings
  stop_services
  install_binaries
  write_conf
  generate_key
  install_scripts
  write_fw_block
  write_sv_block
  apply_fw_now
  start_services
  setup_webui
  cgnat_check
  summary
}

# ---------------------------------------------------------------------------
# Embedded payloads (generated from the repo's real files - do not hand-edit
# here; edit the repo files and regenerate install.sh).
# ---------------------------------------------------------------------------
payload_S98hbbr() {
cat <<'RD_PAYLOAD_EOF'
#!/bin/sh
# RustDesk hbbr (relay server) - Entware init.d service.
# Settings are sourced from /opt/rustdesk/rustdesk.conf (written by install.sh):
#   ENFORCE_KEY=Y -> run with '-k _' so only clients presenting this server's
#   public key may use the relay (anti open-relay). Needs id_ed25519 to exist.
umask 022
DIR=/opt/rustdesk
PIDF=$DIR/hbbr.pid
CONF=$DIR/rustdesk.conf

ENFORCE_KEY=Y
[ -f "$CONF" ] && . "$CONF"

# Optional hbbr bandwidth tuning from rustdesk.conf - exported only when set,
# otherwise hbbr uses its upstream defaults (128/1024/32 Mb/s, 0.66).
[ -n "${SINGLE_BANDWIDTH:-}" ] && export SINGLE_BANDWIDTH
[ -n "${TOTAL_BANDWIDTH:-}" ] && export TOTAL_BANDWIDTH
[ -n "${LIMIT_SPEED:-}" ] && export LIMIT_SPEED
[ -n "${DOWNGRADE_THRESHOLD:-}" ] && export DOWNGRADE_THRESHOLD

ARGS=""
[ "$ENFORCE_KEY" = "Y" ] && [ -f "$DIR/id_ed25519" ] && ARGS="-k _"

case "$1" in
  start)
    [ -f "$PIDF" ] && kill -0 "$(cat $PIDF)" 2>/dev/null && { echo "hbbr already running"; exit 0; }
    cd "$DIR" || exit 1
    # 9>&- : never let the daemon inherit the control script's flock fd,
    # or the lock stays held for the daemon's whole lifetime
    nohup "$DIR/hbbr" $ARGS >"$DIR/hbbr.log" 2>&1 9>&- &
    echo $! > "$PIDF"; echo "hbbr started (pid $(cat $PIDF))" ;;
  stop)
    [ -f "$PIDF" ] && kill "$(cat $PIDF)" 2>/dev/null; rm -f "$PIDF"; echo "hbbr stopped" ;;
  restart) "$0" stop; sleep 1; "$0" start ;;
  *) echo "Usage: $0 {start|stop|restart}"; exit 1 ;;
esac
RD_PAYLOAD_EOF
}

payload_S99hbbs() {
cat <<'RD_PAYLOAD_EOF'
#!/bin/sh
# RustDesk hbbs (ID/rendezvous server) - Entware init.d service.
# Settings are sourced from /opt/rustdesk/rustdesk.conf (written by install.sh):
#   RELAY_HOST=<ddns>    relay host handed to clients (-r <host>:21117)
#   ENFORCE_KEY=Y        -k _ : only clients presenting this server's key
#                        may register (anti open-relay)
#   ALWAYS_USE_RELAY=Y   exported to hbbs as an env var; tells clients to
#                        skip hole-punching and go straight to the relay
umask 022
DIR=/opt/rustdesk
PIDF=$DIR/hbbs.pid
CONF=$DIR/rustdesk.conf

RELAY_HOST=
ENFORCE_KEY=Y
ALWAYS_USE_RELAY=N
[ -f "$CONF" ] && . "$CONF"

ARGS=""
[ -n "$RELAY_HOST" ] && ARGS="-r $RELAY_HOST:21117"
[ "$ENFORCE_KEY" = "Y" ] && ARGS="$ARGS -k _"

case "$1" in
  start)
    # any start (boot via rc.unslung, updater, watchdog, manual) means "should
    # run" -> clear the intentional-stop marker so the cron watchdog guards us
    rm -f "$DIR/.stopped"
    [ -f "$CONF" ] || echo "WARN: $CONF missing - starting with defaults (NO relay host; run install.sh)"
    [ -f "$PIDF" ] && kill -0 "$(cat $PIDF)" 2>/dev/null && { echo "hbbs already running"; exit 0; }
    cd "$DIR" || exit 1
    if [ "$ALWAYS_USE_RELAY" = "Y" ]; then
      export ALWAYS_USE_RELAY
    else
      unset ALWAYS_USE_RELAY
    fi
    # 9>&- : never let the daemon inherit the control script's flock fd,
    # or the lock stays held for the daemon's whole lifetime
    nohup "$DIR/hbbs" $ARGS >"$DIR/hbbs.log" 2>&1 9>&- &
    echo $! > "$PIDF"; echo "hbbs started (pid $(cat $PIDF))" ;;
  stop)
    [ -f "$PIDF" ] && kill "$(cat $PIDF)" 2>/dev/null; rm -f "$PIDF"; echo "hbbs stopped" ;;
  restart) "$0" stop; sleep 1; "$0" start ;;
  *) echo "Usage: $0 {start|stop|restart}"; exit 1 ;;
esac
RD_PAYLOAD_EOF
}

payload_update() {
cat <<'RD_PAYLOAD_EOF'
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
RD_PAYLOAD_EOF
}

payload_rustdesk() {
cat <<'RD_PAYLOAD_EOF'
#!/bin/sh
# =============================================================================
#  rustdesk - RustDesk server control for ASUSWRT-Merlin + Entware routers.
#  ONE backend for both the SSH TUI (run with no arguments) and the router
#  webUI addon page (which calls the subcommands non-interactively).
#
#    rustdesk start|stop|restart      manage hbbs (ID) + hbbr (relay)
#    rustdesk status                  status report; exit 0 = both running
#    rustdesk status-web              machine-readable KEY=VALUE status (webUI)
#    rustdesk logs [hbbs|hbbr|update] last log lines (default: both services)
#    rustdesk update                  run the self-updater now
#    rustdesk watchdog                (cron, every 5 min) restart dead daemons
#    rustdesk regen-key [--yes]       new server identity (old key kept as .bak)
#    rustdesk set-relay <host>        change relay/ID host, restart hbbs
#    rustdesk set-key-enforce Y|N     set key enforcement (-k _), restart both
#    rustdesk set-relay-always Y|N    set ALWAYS_USE_RELAY, restart hbbs
#    rustdesk set-ipv6 Y|N            set ENABLE_IPV6 + sync live ip6tables rules
#    rustdesk toggle-key              flip key enforcement (setter shorthand)
#    rustdesk toggle-relay-always     flip ALWAYS_USE_RELAY (setter shorthand)
#    rustdesk uninstall [--purge] [--yes]
#
#  Intentional-stop marker: 'stop' writes /opt/rustdesk/.stopped so the cron
#  watchdog leaves the daemons alone; 'start'/'restart' remove it (plus the
#  .watchdog-halt crash-loop flag + failure counter). Boot also clears
#  .stopped (init.d start): a reboot implies "should run".
#
#  Config: /opt/rustdesk/rustdesk.conf (sourced by the init.d services).
# =============================================================================
DIR=/opt/rustdesk
CONF=$DIR/rustdesk.conf
INITD=/opt/etc/init.d
STOPF=$DIR/.stopped
HALTF=$DIR/.watchdog-halt
WDLOG=$DIR/watchdog.log
FAILSF=/tmp/rustdesk-watchdog.fails
LOCKF=/tmp/rustdesk-ctl.lock
TTYDEV=/dev/tty
PATH=/opt/bin:/opt/sbin:/usr/sbin:/usr/bin:/sbin:/bin; export PATH

# Tool probe that survives firmware busybox ash built WITHOUT the 'command'
# builtin (seen on Merlin 3006): 'command -v' first (short-circuits on normal
# shells), then busybox 'which', then the 'type' builtin as last resort.
have() { command -v "$1" >/dev/null 2>&1 || which "$1" >/dev/null 2>&1 || type "$1" >/dev/null 2>&1; }

usage() {
  cat <<'EOF'
Usage: rustdesk <command>
  start | stop | restart      manage hbbs (ID server) + hbbr (relay)
  status                      status report; exit code 0 = both running
  status-web                  machine-readable KEY=VALUE status (always exit 0)
  logs [hbbs|hbbr|update]     show last log lines (default: both services)
  update                      run the self-updater now
  watchdog                    (cron backend) restart daemons that died; exit 0
  regen-key [--yes]           NEW server identity: back up + regenerate the key
                              pair (every client must re-enter the new key)
  set-relay <host>            change the relay/ID host, restart hbbs
  set-key-enforce Y|N         set key enforcement (-k _), restart services
  set-relay-always Y|N        set ALWAYS_USE_RELAY (skip hole-punch), restart hbbs
  set-ipv6 Y|N                set ENABLE_IPV6 + apply/remove ip6tables rules now
  toggle-key                  flip key enforcement (shorthand for set-key-enforce)
  toggle-relay-always         flip ALWAYS_USE_RELAY (shorthand for set-relay-always)
  uninstall [--purge] [--yes] remove server (--purge also deletes key/db/conf)
No arguments -> interactive menu.

Stop marker: 'stop' writes /opt/rustdesk/.stopped, which keeps the cron
watchdog from restarting the daemons; 'start'/'restart' (and a reboot)
clear it. 'start' also clears the .watchdog-halt crash-loop flag.
EOF
}

get_conf() { sed -n "s/^$1=//p" "$CONF" 2>/dev/null | tail -n 1; }

set_conf() { # KEY VALUE (VALUE pre-validated: no '|' or newlines)
  [ -f "$CONF" ] || : > "$CONF"
  if grep -q "^$1=" "$CONF" 2>/dev/null; then
    sed "s|^$1=.*|$1=$2|" "$CONF" > "$CONF.tmp" && mv "$CONF.tmp" "$CONF"
  else
    printf '%s=%s\n' "$1" "$2" >> "$CONF"
  fi
}

svc_pid() { # $1=hbbs|hbbr -> prints pid; rc 0 if running
  PF=$DIR/$1.pid
  [ -f "$PF" ] || return 1
  P=$(cat "$PF" 2>/dev/null)
  [ -n "$P" ] && kill -0 "$P" 2>/dev/null || return 1
  printf '%s\n' "$P"
}

port_ok() { # $1=tcp|udp $2=port
  if [ "$1" = "udp" ]; then
    netstat -uln 2>/dev/null | grep -q ":$2 "
  else
    netstat -tln 2>/dev/null | grep -q ":$2 "
  fi
}

valid_host() { case "$1" in ''|*[!A-Za-z0-9.-]*) return 1 ;; *) return 0 ;; esac; }

yn_norm() { # normalize a Y/N argument -> echoes Y or N; rc 1 if unrecognized
  case "${1:-}" in
    Y|y|YES|yes|Yes) echo Y ;;
    N|n|NO|no|No)    echo N ;;
    *) return 1 ;;
  esac
}

svc_alive() { # $1=hbbs|hbbr -> rc 0 if a live process exists (pidof, pidfile fallback)
  pidof "$1" >/dev/null 2>&1 && return 0
  svc_pid "$1" >/dev/null
}

svc_shownpid() { # $1=hbbs|hbbr -> best-effort pid(s) for display
  pidof "$1" 2>/dev/null || cat "$DIR/$1.pid" 2>/dev/null
}

clear_flags() { rm -f "$STOPF" "$HALTF" "$FAILSF"; }

port_owner() { # $1=tcp port -> prints pid/name of the LISTEN holder ('?' if
  # unattributable); prints nothing if the port is free. busybox netstat -tlnp:
  # Proto Recv-Q Send-Q Local Foreign State PID/Program
  netstat -tlnp 2>/dev/null | awk -v p=":$1" \
    '$1 ~ /^tcp/ && $6 == "LISTEN" && $4 ~ (p "$") { o = $7; if (o == "" || o == "-") o = "?"; print o; exit }'
}

check_ports_free() { # required tcp ports free or held by hbbs/hbbr, else rc 1
  BUSY=N
  for P in 21115 21116 21117; do
    OWN=$(port_owner "$P")
    [ -n "$OWN" ] || continue
    case "$OWN" in
      *hbbs*|*hbbr*) continue ;;                # ours (possibly already running)
      '?') # listener exists but netstat cannot attribute it; if one of our
           # daemons is alive give it the benefit of the doubt
           svc_alive hbbs || svc_alive hbbr || {
             echo "ERROR: port $P/tcp is busy (owner unknown) and it is not hbbs/hbbr" >&2
             BUSY=Y
           } ;;
      *)   echo "ERROR: port $P/tcp is busy ($OWN) - not hbbs/hbbr; refusing to start" >&2
           BUSY=Y ;;
    esac
  done
  [ "$BUSY" = "N" ] || { echo "Free the port(s) above (or stop the owning service), then retry." >&2; return 1; }
  return 0
}

verify_started() { # poll pidof up to 10 s; per-daemon OK+pid, or WHICH died + logs
  I=0
  while [ "$I" -lt 10 ]; do
    svc_alive hbbs && svc_alive hbbr && break
    sleep 1; I=$((I+1))
  done
  RC=0
  for S in hbbs hbbr; do
    if svc_alive "$S"; then
      printf 'OK: %s running (pid %s)\n' "$S" "$(svc_shownpid "$S")"
    else
      printf 'ERROR: %s did not stay up - last %s.log lines:\n' "$S" "$S"
      tail -n 5 "$DIR/$S.log" 2>/dev/null | sed 's/^/  | /'
      RC=1
    fi
  done
  return $RC
}

cmd_start() {
  check_ports_free || return 1
  clear_flags
  "$INITD/S98hbbr" start
  "$INITD/S99hbbs" start
  verify_started
}

cmd_stop() {
  : > "$STOPF" 2>/dev/null || true   # intentional stop: watchdog stands down
  "$INITD/S99hbbs" stop
  "$INITD/S98hbbr" stop
}

cmd_restart() { cmd_stop; sleep 1; cmd_start; }

wd_log() { # append one timestamped line; rotate at 64 KB
  # -f guard first: a redirect from a missing file prints the shell's own
  # "can't open" noise BEFORE 2>/dev/null can engage (ash redirect semantics)
  SZ=0; [ -f "$WDLOG" ] && SZ=$(wc -c < "$WDLOG" 2>/dev/null) || SZ=0
  case "$SZ" in ''|*[!0-9]*) SZ=0 ;; esac
  [ "$SZ" -gt 65536 ] && mv -f "$WDLOG" "$WDLOG.old" 2>/dev/null
  echo "$(date '+%F %T') $*" >> "$WDLOG"
}

cmd_watchdog() {
  # Cron-driven (cru id RustDeskWatchdog, */5). Silent no-op when stopped on
  # purpose (.stopped) or halted after a crash-loop (.watchdog-halt); both
  # flags are cleared by 'rustdesk start'.
  [ -f "$STOPF" ] && return 0
  [ -f "$HALTF" ] && return 0
  DEAD=""
  for S in hbbs hbbr; do
    svc_alive "$S" || DEAD="$DEAD $S"
  done
  if [ -z "$DEAD" ]; then
    rm -f "$FAILSF"                  # both healthy -> failure streak over
    return 0
  fi
  FAILS=$(cat "$FAILSF" 2>/dev/null)
  case "$FAILS" in ''|*[!0-9]*) FAILS=0 ;; esac
  for S in $DEAD; do
    if [ "$S" = "hbbs" ]; then IS=$INITD/S99hbbs; else IS=$INITD/S98hbbr; fi
    "$IS" start >/dev/null 2>&1
    sleep 2
    if svc_alive "$S"; then
      FAILS=0
      wd_log "$S was down - restarted (pid $(svc_shownpid "$S"))"
    else
      FAILS=$((FAILS+1))
      wd_log "$S was down - restart FAILED (consecutive failures: $FAILS)"
    fi
  done
  echo "$FAILS" > "$FAILSF"
  if [ "$FAILS" -ge 3 ]; then
    : > "$HALTF"
    wd_log "!!! HALT: $FAILS consecutive failed restarts - watchdog disabled until 'rustdesk start' clears $HALTF (check $DIR/hbbs.log / hbbr.log)"
  fi
  return 0
}

cmd_regen_key() {
  FORCE=N
  for A in "$@"; do
    case "$A" in
      --yes) FORCE=Y ;;
      *) echo "usage: rustdesk regen-key [--yes]"; return 1 ;;
    esac
  done
  if [ "$FORCE" != "Y" ]; then
    if [ -r "$TTYDEV" ] && [ -w "$TTYDEV" ]; then
      printf 'This DESTROYS the server identity: every client must re-enter the new key.\nOld key files are kept as id_ed25519*.bak-<timestamp>. Proceed? [y/N] ' >> "$TTYDEV"
      read -r A < "$TTYDEV" || A=
      case "$A" in y|Y|yes|YES) ;; *) echo "aborted"; return 1 ;; esac
    else
      echo "refusing: no terminal to confirm on (re-run with --yes)"; return 1
    fi
  fi
  TS=$(date +%Y%m%d%H%M%S)
  echo "Stopping services..."
  "$INITD/S99hbbs" stop
  "$INITD/S98hbbr" stop
  [ -f "$DIR/id_ed25519" ]     && mv -f "$DIR/id_ed25519"     "$DIR/id_ed25519.bak-$TS"
  [ -f "$DIR/id_ed25519.pub" ] && mv -f "$DIR/id_ed25519.pub" "$DIR/id_ed25519.pub.bak-$TS"
  clear_flags                        # regen implies the server runs afterward
  "$INITD/S99hbbs" start             # hbbs mints the new key pair on startup
  I=0
  while [ "$I" -lt 10 ]; do
    [ -f "$DIR/id_ed25519.pub" ] && break
    sleep 1; I=$((I+1))
  done
  if [ ! -f "$DIR/id_ed25519.pub" ]; then
    echo "ERROR: new key did not appear within 10 s - check $DIR/hbbs.log" >&2
    echo "Old key preserved: id_ed25519.bak-$TS / id_ed25519.pub.bak-$TS (hbbr left stopped)" >&2
    return 1
  fi
  "$INITD/S98hbbr" start             # after the key exists, so -k _ binds the NEW key
  verify_started || return 1
  PUB=$(cat "$DIR/id_ed25519.pub" 2>/dev/null)
  echo ""
  echo "NEW server public key: $PUB"
  echo "!!! Every RustDesk client MUST update its Key field to the value above"
  echo "!!! or it can no longer connect. Old key backed up as:"
  echo "!!!   $DIR/id_ed25519.bak-$TS (+ .pub.bak-$TS)"
}

cmd_status() {
  RC=0
  for S in hbbs hbbr; do
    if P=$(svc_pid "$S"); then
      printf '  %-5s        : running (pid %s)\n' "$S" "$P"
    else
      printf '  %-5s        : STOPPED\n' "$S"; RC=1
    fi
  done
  printf '  version      : %s\n' "$(cat "$DIR/VERSION" 2>/dev/null || echo unknown)"
  RH=$(get_conf RELAY_HOST)
  printf '  relay host   : %s\n' "${RH:-(not set)}"
  printf '  key enforce  : %s\n' "$(get_conf ENFORCE_KEY)"
  printf '  always relay : %s\n' "$(get_conf ALWAYS_USE_RELAY)"
  printf '  ipv6 rules   : %s\n' "$(get_conf ENABLE_IPV6)"
  PUB=$(cat "$DIR/id_ed25519.pub" 2>/dev/null)
  printf '  public key   : %s\n' "${PUB:-(not generated yet)}"
  printf '  ports        :'
  for T in tcp:21115 tcp:21116 udp:21116 tcp:21117; do
    PR=${T%%:*}; PT=${T##*:}
    if port_ok "$PR" "$PT"; then
      printf ' %s/%s=up' "$PT" "$PR"
    else
      printf ' %s/%s=DOWN' "$PT" "$PR"; RC=1
    fi
  done
  printf '\n'
  return $RC
}

cmd_logs() {
  case "${1:-}" in
    hbbs)   tail -n 50 "$DIR/hbbs.log"   2>/dev/null || echo "(no hbbs.log)" ;;
    hbbr)   tail -n 50 "$DIR/hbbr.log"   2>/dev/null || echo "(no hbbr.log)" ;;
    update) tail -n 50 "$DIR/update.log" 2>/dev/null || echo "(no update.log)" ;;
    *)
      echo "===== hbbs.log (last 25) ====="
      tail -n 25 "$DIR/hbbs.log" 2>/dev/null || echo "(no hbbs.log)"
      echo "===== hbbr.log (last 25) ====="
      tail -n 25 "$DIR/hbbr.log" 2>/dev/null || echo "(no hbbr.log)" ;;
  esac
}

cmd_update() {
  [ -x "$DIR/update.sh" ] || { echo "updater not installed ($DIR/update.sh)"; return 1; }
  "$DIR/update.sh"
  echo "--- update.log (last 5) ---"
  tail -n 5 "$DIR/update.log" 2>/dev/null
}

cmd_set_relay() {
  H=${1:-}
  case "$H" in *:[0-9]*) H=${H%:*} ;; esac   # strip :port, relay port is 21117
  if ! valid_host "$H"; then
    echo "usage: rustdesk set-relay <ddns-hostname>  (letters/digits/dots/hyphens)"
    return 1
  fi
  set_conf RELAY_HOST "$H"
  echo "relay host -> $H ; restarting hbbs..."
  "$INITD/S99hbbs" restart
}

# --- setters (webUI backend; toggles below are TUI shorthands over these) ---

cmd_set_key() {
  NEW=$(yn_norm "${1:-}") || { echo "usage: rustdesk set-key-enforce Y|N"; return 1; }
  if [ "$(get_conf ENFORCE_KEY)" = "$NEW" ]; then
    echo "key enforcement already $NEW"; return 0
  fi
  set_conf ENFORCE_KEY "$NEW"
  echo "key enforcement -> $NEW ; restarting services..."
  cmd_restart   # BOTH services read ENFORCE_KEY (hbbs and hbbr take -k _)
}

cmd_set_always() {
  NEW=$(yn_norm "${1:-}") || { echo "usage: rustdesk set-relay-always Y|N"; return 1; }
  if [ "$(get_conf ALWAYS_USE_RELAY)" = "$NEW" ]; then
    echo "always-use-relay already $NEW"; return 0
  fi
  set_conf ALWAYS_USE_RELAY "$NEW"
  echo "always-use-relay -> $NEW ; restarting hbbs..."
  "$INITD/S99hbbs" restart
}

cmd_set_ipv6() {
  NEW=$(yn_norm "${1:-}") || { echo "usage: rustdesk set-ipv6 Y|N"; return 1; }
  set_conf ENABLE_IPV6 "$NEW"
  # The firewall-start marker block re-reads ENABLE_IPV6 from rustdesk.conf at
  # every firewall restart, so conf + live-rule sync here is complete - no
  # firewall-start rewrite needed. Rule logic mirrors that block exactly.
  if ! have ip6tables; then
    echo "ipv6 rules -> $NEW (conf only - ip6tables not available on this router)"
    return 0
  fi
  if [ "$NEW" = "Y" ]; then
    for RD_P in 21115 21116 21117; do
      ip6tables -C INPUT -p tcp --dport "$RD_P" -j ACCEPT 2>/dev/null || ip6tables -I INPUT -p tcp --dport "$RD_P" -j ACCEPT
    done
    ip6tables -C INPUT -p udp --dport 21116 -j ACCEPT 2>/dev/null || ip6tables -I INPUT -p udp --dport 21116 -j ACCEPT
    echo "ipv6 rules -> Y (ip6tables INPUT rules applied)"
  else
    for RD_P in 21115 21116 21117; do
      while ip6tables -C INPUT -p tcp --dport "$RD_P" -j ACCEPT 2>/dev/null; do ip6tables -D INPUT -p tcp --dport "$RD_P" -j ACCEPT; done
    done
    while ip6tables -C INPUT -p udp --dport 21116 -j ACCEPT 2>/dev/null; do ip6tables -D INPUT -p udp --dport 21116 -j ACCEPT; done
    echo "ipv6 rules -> N (ip6tables INPUT rules removed)"
  fi
}

cmd_toggle_key() {
  if [ "$(get_conf ENFORCE_KEY)" = "Y" ]; then cmd_set_key N; else cmd_set_key Y; fi
}

cmd_toggle_always() {
  if [ "$(get_conf ALWAYS_USE_RELAY)" = "Y" ]; then cmd_set_always N; else cmd_set_always Y; fi
}

cmd_status_web() {
  # Stable machine-readable status consumed by the webUI glue (mount-webui.sh
  # Write_Status_Files). Contract - see docs/gui-addon-design.md section 6:
  # KEY=VALUE, one per line, values raw and unquoted (consumers must
  # line-parse, NOT source), key set is append-only, always exits 0.
  if svc_pid hbbs >/dev/null; then HS=up; else HS=down; fi
  if svc_pid hbbr >/dev/null; then HR=up; else HR=down; fi
  UP=""
  for T in tcp:21115 tcp:21116 udp:21116 tcp:21117; do
    PR=${T%%:*}; PT=${T##*:}
    port_ok "$PR" "$PT" && UP="$UP $PR/$PT"
  done
  printf 'HBBS=%s\n' "$HS"
  printf 'HBBR=%s\n' "$HR"
  printf 'VERSION=%s\n' "$(cat "$DIR/VERSION" 2>/dev/null)"
  printf 'PORTS=%s\n' "${UP# }"
  printf 'RELAY_HOST=%s\n' "$(get_conf RELAY_HOST)"
  printf 'ENFORCE_KEY=%s\n' "$(get_conf ENFORCE_KEY)"
  printf 'ALWAYS_USE_RELAY=%s\n' "$(get_conf ALWAYS_USE_RELAY)"
  printf 'ENABLE_IPV6=%s\n' "$(get_conf ENABLE_IPV6)"
  printf 'PUBKEY=%s\n' "$(cat "$DIR/id_ed25519.pub" 2>/dev/null)"
  return 0
}

cmd_uninstall() {
  [ -x "$DIR/uninstall.sh" ] || { echo "uninstaller missing ($DIR/uninstall.sh)"; return 1; }
  YES=N; PURGE=
  for A in "$@"; do
    case "$A" in
      --yes)   YES=Y ;;
      --purge) PURGE=--purge ;;
      *) echo "usage: rustdesk uninstall [--purge] [--yes]"; return 1 ;;
    esac
  done
  if [ "$YES" != "Y" ] && [ -t 0 ]; then
    printf 'Uninstall the RustDesk server%s? [y/N] ' "${PURGE:+ AND DELETE key/db/conf}"
    read -r A
    case "$A" in y|Y|yes|YES) ;; *) echo "aborted"; return 1 ;; esac
  fi
  exec "$DIR/uninstall.sh" $PURGE
}

pause() { printf '\n[Enter] to continue... '; read -r _JUNK; }

menu() {
  while :; do
    echo ""
    echo "======== RustDesk server on this router ========"
    cmd_status
    echo ""
    echo "  1) start          2) stop           3) restart"
    echo "  4) logs: hbbs     5) logs: hbbr     6) logs: update"
    echo "  7) update now"
    echo "  8) change relay host"
    echo "  9) toggle key enforcement"
    echo " 10) toggle always-use-relay"
    echo " 11) uninstall       12) regenerate server key (destroys identity)"
    echo "  q) quit"
    printf 'Choice: '
    read -r C || exit 0
    case "$C" in
      1)  cmd_start; pause ;;
      2)  cmd_stop; pause ;;
      3)  cmd_restart; pause ;;
      4)  cmd_logs hbbs; pause ;;
      5)  cmd_logs hbbr; pause ;;
      6)  cmd_logs update; pause ;;
      7)  cmd_update; pause ;;
      8)  printf 'New relay host [current: %s]: ' "$(get_conf RELAY_HOST)"
          read -r H
          [ -n "$H" ] && cmd_set_relay "$H"
          pause ;;
      9)  cmd_toggle_key; pause ;;
      10) cmd_toggle_always; pause ;;
      11) cmd_uninstall ;;
      12) cmd_regen_key; pause ;;
      q|Q) exit 0 ;;
      *)  echo "unknown choice" ;;
    esac
  done
}

# --- serialize mutating commands (SSH TUI + webUI glue + cron watchdog/update
# can race). flock is expected on busybox/Entware; degrade gracefully without
# it. Read-only commands (status/status-web/logs) never take the lock.
# Firmware busybox flock (v1.25.1) supports only [-sxun] and has no timeout
# option, so the bounded wait is up to 30 x (flock -n + sleep 1) - portable
# across busybox and util-linux flock.
case "${1:-}" in
  start|stop|restart|update|regen-key|watchdog|set-relay|set-key-enforce|set-relay-always|set-ipv6|toggle-key|toggle-relay-always)
    if have flock && ( : >> "$LOCKF" ) 2>/dev/null; then
      exec 9>> "$LOCKF"
      rd_tries=0
      while ! flock -x -n 9; do
        rd_tries=$((rd_tries+1))
        if [ "$rd_tries" -ge 30 ]; then
          echo "ERROR: another rustdesk operation holds $LOCKF (waited 30 s) - try again" >&2
          exit 1
        fi
        sleep 1
      done
    fi ;;
esac

case "${1:-}" in
  start)               cmd_start ;;
  stop)                cmd_stop ;;
  restart)             cmd_restart ;;
  status)              cmd_status ;;
  status-web)          cmd_status_web ;;
  logs)                shift; cmd_logs "${1:-}" ;;
  update)              cmd_update ;;
  watchdog)            cmd_watchdog ;;
  regen-key)           shift; cmd_regen_key "$@" ;;
  set-relay)           shift; cmd_set_relay "${1:-}" ;;
  set-key-enforce)     shift; cmd_set_key "${1:-}" ;;
  set-relay-always)    shift; cmd_set_always "${1:-}" ;;
  set-ipv6)            shift; cmd_set_ipv6 "${1:-}" ;;
  toggle-key)          cmd_toggle_key ;;
  toggle-relay-always) cmd_toggle_always ;;
  uninstall)           shift; cmd_uninstall "$@" ;;
  "")                  menu ;;
  -h|--help|help)      usage ;;
  *)                   usage; exit 1 ;;
esac
RD_PAYLOAD_EOF
}

payload_uninstall() {
cat <<'RD_PAYLOAD_EOF'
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
RD_PAYLOAD_EOF
}

payload_mount_webui() {
cat <<'RD_PAYLOAD_EOF'
#!/bin/sh
###############################################################################
##  RustDesk server - native ASUSWRT-Merlin webUI glue                       ##
##                                                                           ##
##  Mounts/unmounts webui/rustdesk.asp as a native router webUI page under   ##
##  the left-menu "Addons" section (scMerlin-compatible menuTree pattern),   ##
##  installs the /jffs/scripts/service-event hook that routes webUI apply    ##
##  actions to the control script, and generates the data files the page    ##
##  reads (/ext/rustdesk/status.js + /ext/rustdesk/logtail.htm).             ##
##                                                                           ##
##  This file is webUI PLUMBING ONLY. All RustDesk state changes go through ##
##  the single backend interface /opt/bin/rustdesk (see docs/               ##
##  gui-addon-design.md for the integration contract).                       ##
##                                                                           ##
##  Usage (called from install.sh / uninstall.sh / control script):          ##
##    mount-webui.sh mount          install hooks + mount page into webUI    ##
##    mount-webui.sh unmount        remove hooks + page + menu entry         ##
##    mount-webui.sh remount        re-run mount (idempotent refresh)        ##
##    mount-webui.sh boot           delayed mount for services-start         ##
##    mount-webui.sh refresh        regenerate status/log data files         ##
##    mount-webui.sh service_event <action> <event>                          ##
##                                  service-event hook target (internal)     ##
##                                                                           ##
##  Requires: firmware with addon API (nvram rc_support contains am_addons). ##
##  Shell: busybox ash. ASCII only. LF line endings.                         ##
###############################################################################

ADDON_NAME="RustDesk"                     # tab label in the Addons menu
ADDON_TAG="rustdesk-webui"                # syslog tag + hook marker token
ADDON_DIR="/jffs/addons/rustdesk"         # persistent home of this script + .asp
PAGE_SRC="$ADDON_DIR/rustdesk.asp"        # page source, copied to a userN.asp slot
CTRL="/opt/bin/rustdesk"                  # the ONLY backend interface
RD_DIR="/opt/rustdesk"                    # server install dir (conf/logs/keys)
RD_CONF="$RD_DIR/rustdesk.conf"           # RELAY_HOST/ENFORCE_KEY/ENABLE_IPV6/ALWAYS_USE_RELAY
WEB_ROOT="$(readlink -f /www/user 2>/dev/null || echo /www/user)"  # tmpfs www dir (userN.asp slots live here; fallback if trimmed busybox lacks readlink)
WEB_DIR="$WEB_ROOT/rustdesk"              # data files, served at /ext/rustdesk/
MENU_TREE="/tmp/menuTree.js"              # editable copy, bind-mounted over stock
MENU_TREE_ORIG="/www/require/modules/menuTree.js"
LOCK_FILE="/tmp/addonwebui.lock"          # shared with scMerlin/uiScribe/etc addons
LOCK_FD=386                               # same fd convention as JackYaz addons
SEV_HOOK="/jffs/scripts/service-event"
SST_HOOK="/jffs/scripts/services-start"
BEGIN_MARK="# BEGIN rustdesk-webui"
END_MARK="# END rustdesk-webui"
EVENT_PREFIX="rustdesk_"                  # webUI fires service "start_rustdesk_*"
WARN_MSG=""

[ -f /usr/sbin/helper.sh ] && . /usr/sbin/helper.sh

# Tool probe that survives firmware busybox ash built WITHOUT the 'command'
# builtin (seen on Merlin 3006): 'command -v' first (short-circuits on normal
# shells), then busybox 'which', then the 'type' builtin as last resort
# ('type' also sees shell functions such as helper.sh's am_get_webui_page).
have() { command -v "$1" >/dev/null 2>&1 || which "$1" >/dev/null 2>&1 || type "$1" >/dev/null 2>&1; }

Log()
{
	logger -t "$ADDON_TAG" "$1"
	printf '%s\n' "$1"
}

Add_Warn()
{
	if [ -z "$WARN_MSG" ]; then WARN_MSG="$1"; else WARN_MSG="$WARN_MSG; $1"; fi
	Log "WARN: $1"
}

Firmware_Supported()
{
	nvram get rc_support 2>/dev/null | grep -q am_addons
}

Lock_WebUI()
{
	eval exec "$LOCK_FD>$LOCK_FILE"
	flock -x "$LOCK_FD"
}

Unlock_WebUI()
{
	flock -u "$LOCK_FD"
}

# --------------------------------------------------------------------------
# Marker-block editing for /jffs/scripts hook files (append-safe, idempotent)
# --------------------------------------------------------------------------
Strip_Block()
{
	# $1 = file
	[ -f "$1" ] || return 0
	sed -i "/^$BEGIN_MARK\$/,/^$END_MARK\$/d" "$1"
}

Ensure_Hook_File()
{
	# $1 = file ; create with shebang if missing, ensure executable
	if [ ! -f "$1" ]; then
		printf '#!/bin/sh\n\n' > "$1"
	fi
	chmod 0755 "$1"
	# guarantee the file ends with a newline before appending a block
	if [ -s "$1" ] && [ -n "$(tail -c1 "$1")" ]; then
		printf '\n' >> "$1"
	fi
}

Hooks_Install()
{
	# service-event: firmware calls it as "service-event <action> <event>"
	Ensure_Hook_File "$SEV_HOOK"
	Strip_Block "$SEV_HOOK"
	{
		printf '%s\n' "$BEGIN_MARK"
		printf '%s\n' "if echo \"\$2\" | grep -q \"^${EVENT_PREFIX}\"; then { ${ADDON_DIR}/mount-webui.sh service_event \"\$1\" \"\$2\" & } ; fi"
		printf '%s\n' "$END_MARK"
	} >> "$SEV_HOOK"

	# services-start: remount page after every reboot (menuTree/tmpfs is wiped)
	Ensure_Hook_File "$SST_HOOK"
	Strip_Block "$SST_HOOK"
	{
		printf '%s\n' "$BEGIN_MARK"
		printf '%s\n' "${ADDON_DIR}/mount-webui.sh boot &"
		printf '%s\n' "$END_MARK"
	} >> "$SST_HOOK"
}

Hooks_Remove()
{
	Strip_Block "$SEV_HOOK"
	Strip_Block "$SST_HOOK"
}

# --------------------------------------------------------------------------
# menuTree.js helpers (scMerlin-compatible so multiple addons co-exist)
# --------------------------------------------------------------------------
Menu_Get_Our_Slot()
{
	# echoes the userN.asp currently carrying our tab, or nothing
	[ -f "$MENU_TREE" ] || return 0
	sed -n 's/^{url: "\(user[0-9]*\.asp\)", tabName: "'"$ADDON_NAME"'"},$/\1/p' "$MENU_TREE" | head -n1
}

Menu_Remove_Our_Entries()
{
	[ -f "$MENU_TREE" ] || return 0
	sed -i "/^{url: \"user[0-9]*\.asp\", tabName: \"$ADDON_NAME\"},\$/d" "$MENU_TREE"
}

Create_Addons_Section()
{
	# Byte-compatible with scMerlin/uiScribe _CreateMenuAddOnsSection_ so that
	# whichever addon runs first creates the section and the others reuse it.
	if grep -qE '^menuName: "Addons",$' "$MENU_TREE" && \
	   grep -qE 'tabName: "Help & Support"},$' "$MENU_TREE"
	then return 0 ; fi

	if ! grep -q "^exclude:" "$MENU_TREE"; then
		Log "ERROR: menuTree.js has no 'exclude:' anchor - firmware layout changed, not mounting menu section"
		return 1
	fi

	lineinsBefore="$(($(grep -n "^exclude:" "$MENU_TREE" | cut -f1 -d':') - 1))"

	sed -i "$lineinsBefore""i\
/\*\*BEGIN:_AddOns_\*\*/\n\
,\n{\n\
menuName: \"Addons\",\n\
index: \"menu_Addons\",\n\
tab: [\n\
{url: \"javascript:var helpwindow=window.open('\/ext\/shared-jy\/redirect.htm')\", tabName: \"Help & Support\"},\n\
{url: \"NULL\", tabName: \"__INHERIT__\"}\n\
]\n}\n\
/\*\*ENDIN:_AddOns_\*\*/" "$MENU_TREE"
}

Remove_Addons_Section_If_Empty()
{
	# Only remove the whole Addons section when no addon tabs remain inside
	# the marker block (another addon may still be using it).
	grep -qE '^/\*\*BEGIN:_AddOns_\*\*/$' "$MENU_TREE" || return 0
	grep -qE '^/\*\*ENDIN:_AddOns_\*\*/$' "$MENU_TREE" || return 0
	BEGINnum="$(grep -nE '^/\*\*BEGIN:_AddOns_\*\*/$' "$MENU_TREE" | head -n1 | cut -f1 -d':')"
	ENDINnum="$(grep -nE '^/\*\*ENDIN:_AddOns_\*\*/$' "$MENU_TREE" | head -n1 | cut -f1 -d':')"
	[ -n "$BEGINnum" ] && [ -n "$ENDINnum" ] && [ "$BEGINnum" -lt "$ENDINnum" ] || return 0
	if [ -n "$(sed -n "${BEGINnum},${ENDINnum}p" "$MENU_TREE" | grep -E '\{url: "user[0-9]+\.asp", tabName: ')" ]
	then
		return 0
	fi
	sed -i "${BEGINnum},${ENDINnum}d" "$MENU_TREE"
}

Bind_Mount_MenuTree()
{
	umount "$MENU_TREE_ORIG" 2>/dev/null
	mount -o bind "$MENU_TREE" "$MENU_TREE_ORIG"
}

Ensure_Addons_Icon_CSS()
{
	# The left menu paints each section's 36x36 .menu_Icon box via a CSS class
	# named after the section's menuTree "index" - ours is "menu_Addons".
	# Same mechanism as scMerlin: append a .menu_Addons background rule to an
	# editable copy of index_style.css and bind-mount it over the stock file.
	# scMerlin points its rule at the addons.png it downloads into shared-jy;
	# we ship no shared-jy, so our rule carries a self-contained inline SVG
	# (puzzle piece, stock pale-cyan icon palette, same background-size
	# pattern as the stock .menu_OpenNAT svg rule). The marker comment keeps
	# the injection idempotent across remounts.
	iconMark="rustdesk-webui-icon"
	iconRule='.menu_Addons { background: url("data:image/svg+xml,%3Csvg%20xmlns=%22http://www.w3.org/2000/svg%22%20viewBox=%220%200%2036%2036%22%3E%3Cpath%20fill=%22%237CE3FF%22%20d=%22M8.5%2010h3.3a4.2%204.2%200%201%201%208.4%200h3.3a2.5%202.5%200%200%201%202.5%202.5v3.3a4.2%204.2%200%201%201%200%208.4v3.3a2.5%202.5%200%200%201-2.5%202.5H8.5a2.5%202.5%200%200%201-2.5-2.5V23.2a3.2%203.2%200%201%200%200-6.4V12.5a2.5%202.5%200%200%201%202.5-2.5z%22/%3E%3C/svg%3E"); background-size: 100%; background-repeat: no-repeat; } /* rustdesk-webui-icon */'
	if [ ! -f /tmp/index_style.css ]; then
		cp -fp /www/index_style.css /tmp/ 2>/dev/null || return 0
	fi
	sed -i "/$iconMark/d" /tmp/index_style.css
	if [ -f "$WEB_ROOT/shared-jy/addons.png" ] && \
	   grep -qF '.menu_Addons { background:' /tmp/index_style.css
	then
		# another addon's rule resolves to a real shared-jy icon - keep theirs
		:
	else
		# drop stale rules aimed at the absent shared-jy png (including the
		# one earlier versions of this addon wrote), then append ours
		sed -i '/^\.menu_Addons { background:/d' /tmp/index_style.css
		printf '%s\n' "$iconRule" >> /tmp/index_style.css
	fi
	umount /www/index_style.css 2>/dev/null
	mount -o bind /tmp/index_style.css /www/index_style.css
}

# --------------------------------------------------------------------------
# Mount / Unmount
# --------------------------------------------------------------------------
Mount_WebUI()
{
	if ! Firmware_Supported; then
		Log "ERROR: this firmware does not support addons (no am_addons in rc_support)"
		return 1
	fi
	if [ ! -f "$PAGE_SRC" ]; then
		Log "ERROR: $PAGE_SRC not found - install rustdesk.asp there first"
		return 1
	fi

	Lock_WebUI

	if [ ! -f "$MENU_TREE" ]; then
		cp -fp "$MENU_TREE_ORIG" "$MENU_TREE"
	fi

	oldPage="$(Menu_Get_Our_Slot)"

	# am_get_webui_page (from /usr/sbin/helper.sh): reuses the slot whose
	# content md5-matches PAGE_SRC, else first free userN.asp, else "none".
	am_get_webui_page "$PAGE_SRC"
	if [ "$am_webui_page" = "none" ] || [ -z "$am_webui_page" ]; then
		if [ -n "$oldPage" ]; then
			# all 20 slots busy but one of them is our stale copy - reuse it
			am_webui_page="$oldPage"
		else
			Log "ERROR: no free webUI page slots (20 max) - cannot mount"
			Unlock_WebUI
			return 1
		fi
	fi
	myPage="$am_webui_page"

	cp -fp "$PAGE_SRC" "$WEB_ROOT/$myPage"
	echo "$ADDON_NAME" > "$WEB_ROOT/$(echo "$myPage" | cut -f1 -d'.').title"

	# drop a stale copy left in a different slot after a page update
	if [ -n "$oldPage" ] && [ "$oldPage" != "$myPage" ]; then
		rm -f "$WEB_ROOT/$oldPage" "$WEB_ROOT/$(echo "$oldPage" | cut -f1 -d'.').title"
	fi

	Menu_Remove_Our_Entries
	if ! Create_Addons_Section; then
		Unlock_WebUI
		return 1
	fi
	sed -i "/url: \"javascript:var helpwindow=window.open('\/ext\/shared-jy\/redirect.htm'/i {url: \"$myPage\", tabName: \"$ADDON_NAME\"}," "$MENU_TREE"

	Bind_Mount_MenuTree
	Ensure_Addons_Icon_CSS

	mkdir -p "$WEB_DIR" 2>/dev/null

	Unlock_WebUI

	Hooks_Install
	Write_Status_Files
	Log "webUI page mounted as $myPage (menu: Addons > $ADDON_NAME)"
	return 0
}

Unmount_WebUI()
{
	Hooks_Remove

	Lock_WebUI

	needRebind=0
	if [ -f "$MENU_TREE" ]; then
		myPage="$(Menu_Get_Our_Slot)"
		Menu_Remove_Our_Entries
		if [ -n "$myPage" ]; then
			rm -f "$WEB_ROOT/$myPage" "$WEB_ROOT/$(echo "$myPage" | cut -f1 -d'.').title"
			needRebind=1
		fi
		Remove_Addons_Section_If_Empty
		if [ "$needRebind" -eq 1 ]; then
			Bind_Mount_MenuTree
		fi
	fi

	# also clear any md5-matching copy not referenced by the menu
	if [ -f "$PAGE_SRC" ] && have am_get_webui_page; then
		am_get_webui_page "$PAGE_SRC" 2>/dev/null
		if [ -n "$am_webui_page" ] && [ "$am_webui_page" != "none" ] && \
		   [ -f "$WEB_ROOT/$am_webui_page" ] && \
		   [ "$(md5sum < "$PAGE_SRC")" = "$(md5sum < "$WEB_ROOT/$am_webui_page")" ]
		then
			rm -f "$WEB_ROOT/$am_webui_page" "$WEB_ROOT/$(echo "$am_webui_page" | cut -f1 -d'.').title"
			needRebind=1
		fi
	fi

	rm -rf "$WEB_DIR" 2>/dev/null

	Unlock_WebUI

	if [ "$needRebind" -eq 1 ]; then
		/sbin/service restart_httpd >/dev/null 2>&1
	fi
	Log "webUI page unmounted"
	return 0
}

# --------------------------------------------------------------------------
# Status / log data files read by the page via /ext/rustdesk/
# --------------------------------------------------------------------------
Norm_Bool()
{
	# normalize assorted truthy spellings to yes/no; empty stays empty
	case "$(echo "$1" | tr 'A-Z' 'a-z')" in
		1|y|yes|true|on|enable|enabled) echo "yes" ;;
		0|n|no|false|off|disable|disabled) echo "no" ;;
		"") echo "" ;;
		*) echo "no" ;;
	esac
}

To_YN()
{
	# glue-normalized yes/no -> the conf's canonical Y/N vocabulary
	if [ "$1" = "yes" ]; then echo "Y"; else echo "N"; fi
}

JS_Escape()
{
	printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g' | tr -d '\r\n'
}

Read_Conf()
{
	RELAY_HOST="" ; ENFORCE_KEY="" ; ENABLE_IPV6="" ; ALWAYS_USE_RELAY=""
	[ -f "$RD_CONF" ] && . "$RD_CONF"
	curKey="$(Norm_Bool "$ENFORCE_KEY")"
	curIPv6="$(Norm_Bool "$ENABLE_IPV6")"
	curAlways="$(Norm_Bool "$ALWAYS_USE_RELAY")"
}

Proc_State()
{
	# $1 = process name (hbbs/hbbr)
	if pidof "$1" >/dev/null 2>&1; then echo "up"; else echo "down"; fi
}

Get_CtrlStatus()
{
	# Preferred status source: 'rustdesk status-web' (stable KEY=VALUE lines,
	# single source of truth). rc 1 -> caller falls back to the direct
	# substrate derivation (design doc section 6).
	SW_OUT=""
	[ -x "$CTRL" ] || return 1
	SW_OUT="$("$CTRL" status-web 2>/dev/null)"
	case "$SW_OUT" in
		*HBBS=*) return 0 ;;
	esac
	SW_OUT=""
	return 1
}

SW_Get()
{
	# $1 = key from the status-web contract; values are raw (never source them)
	printf '%s\n' "$SW_OUT" | sed -n "s/^$1=//p" | head -n 1
}

Listen_Ports()
{
	# compact list of listening RustDesk ports, e.g. "tcp/21115 tcp/21116 udp/21116"
	netstat -tuln 2>/dev/null | awk '
		$1 ~ /^(tcp|udp)/ {
			port=$4; sub(/.*:/,"",port);
			if (port ~ /^2111[5-9]$/) {
				proto=$1; sub(/6$/,"",proto);
				key=proto "/" port;
				if (!(key in seen)) { seen[key]=1; out=out key " "; }
			}
		}
		END { sub(/ $/,"",out); print out }'
}

Write_Status_Files()
{
	[ -d "$WEB_ROOT" ] || return 1
	mkdir -p "$WEB_DIR" 2>/dev/null

	Read_Conf
	[ -x "$CTRL" ] || Add_Warn "control script $CTRL not found - actions disabled"
	if Get_CtrlStatus; then
		# single source of truth: the control script's machine interface
		rdHbbs="$(SW_Get HBBS)"
		rdHbbr="$(SW_Get HBBR)"
		rdVersion="$(SW_Get VERSION)"
		rdPorts="$(SW_Get PORTS)"
		rdPubkey="$(SW_Get PUBKEY)"
		RELAY_HOST="$(SW_Get RELAY_HOST)"
		curKey="$(Norm_Bool "$(SW_Get ENFORCE_KEY)")"
		curAlways="$(Norm_Bool "$(SW_Get ALWAYS_USE_RELAY)")"
		curIPv6="$(Norm_Bool "$(SW_Get ENABLE_IPV6)")"
	else
		# fallback: derive from the on-disk substrate (design doc section 6)
		rdHbbs="$(Proc_State hbbs)"
		rdHbbr="$(Proc_State hbbr)"
		rdVersion="$(cat "$RD_DIR/VERSION" 2>/dev/null)"
		rdPorts="$(Listen_Ports)"
		rdPubkey="$(cat "$RD_DIR/id_ed25519.pub" 2>/dev/null)"
	fi

	{
		printf 'var rdStatus = {\n'
		printf '"hbbs":"%s",\n'        "$(JS_Escape "$rdHbbs")"
		printf '"hbbr":"%s",\n'        "$(JS_Escape "$rdHbbr")"
		printf '"version":"%s",\n'     "$(JS_Escape "$rdVersion")"
		printf '"ports":"%s",\n'       "$(JS_Escape "$rdPorts")"
		printf '"relay_host":"%s",\n'  "$(JS_Escape "$RELAY_HOST")"
		printf '"enforce_key":"%s",\n' "$curKey"
		printf '"always_relay":"%s",\n' "$curAlways"
		printf '"ipv6":"%s",\n'        "$curIPv6"
		printf '"pubkey":"%s",\n'      "$(JS_Escape "$rdPubkey")"
		printf '"warn":"%s",\n'        "$(JS_Escape "$WARN_MSG")"
		printf '"generated":"%s"\n'    "$(date '+%Y-%m-%d %H:%M:%S')"
		printf '};\n'
	} > "$WEB_DIR/status.js"

	{
		echo "===== hbbs.log (last 50) ====="
		tail -n 50 "$RD_DIR/hbbs.log" 2>/dev/null || echo "(no log)"
		echo ""
		echo "===== hbbr.log (last 50) ====="
		tail -n 50 "$RD_DIR/hbbr.log" 2>/dev/null || echo "(no log)"
		echo ""
		echo "===== update.log (last 20) ====="
		tail -n 20 "$RD_DIR/update.log" 2>/dev/null || echo "(no log)"
	} > "$WEB_DIR/logtail.htm"
	return 0
}

# --------------------------------------------------------------------------
# webUI apply actions -> control script (single backend interface)
# --------------------------------------------------------------------------
Ctrl_Run()
{
	if [ ! -x "$CTRL" ]; then
		Add_Warn "control script missing, cannot run: $*"
		return 1
	fi
	"$CTRL" "$@" >/dev/null 2>&1
}

Apply_Config()
{
	# Values arrive via the documented custom_settings channel
	# (/jffs/addons/custom_settings.txt, written by httpd from amng_custom).
	newRelay="$(am_settings_get rustdesk_relay_host)"
	newKey="$(Norm_Bool "$(am_settings_get rustdesk_enforce_key)")"
	newAlways="$(Norm_Bool "$(am_settings_get rustdesk_always_relay)")"
	newIPv6="$(Norm_Bool "$(am_settings_get rustdesk_enable_ipv6)")"

	Read_Conf

	if [ -n "$newRelay" ] && [ "$newRelay" != "$RELAY_HOST" ]; then
		if echo "$newRelay" | grep -qE '^[A-Za-z0-9][A-Za-z0-9.-]*(:[0-9]{1,5})?$'; then
			Ctrl_Run set-relay "$newRelay" || Add_Warn "set-relay failed"
		else
			Add_Warn "relay host rejected (invalid characters)"
		fi
	fi
	# Setters (not toggles): pass the target value, so a conf/effective-state
	# drift can never invert a change the wrong way.
	if [ -n "$newKey" ] && [ "$newKey" != "$curKey" ]; then
		Ctrl_Run set-key-enforce "$(To_YN "$newKey")" || Add_Warn "set-key-enforce failed"
	fi
	if [ -n "$newAlways" ] && [ "$newAlways" != "$curAlways" ]; then
		Ctrl_Run set-relay-always "$(To_YN "$newAlways")" || Add_Warn "set-relay-always failed"
	fi
	if [ -n "$newIPv6" ] && [ "$newIPv6" != "$curIPv6" ]; then
		Ctrl_Run set-ipv6 "$(To_YN "$newIPv6")" || Add_Warn "set-ipv6 failed"
	fi
}

Service_Event()
{
	# invoked (backgrounded) from /jffs/scripts/service-event as:
	#   mount-webui.sh service_event <action> <event>
	# where the webUI submitted action_script "start_<event>".
	sevAction="$1"
	sevEvent="$2"
	[ "$sevAction" = "start" ] || return 0
	case "$sevEvent" in
		"${EVENT_PREFIX}startsrv")    Ctrl_Run start ;;
		"${EVENT_PREFIX}stopsrv")     Ctrl_Run stop ;;
		"${EVENT_PREFIX}restartsrv")  Ctrl_Run restart ;;
		"${EVENT_PREFIX}update")      Ctrl_Run update ;;
		"${EVENT_PREFIX}applyconfig") Apply_Config ;;
		"${EVENT_PREFIX}refresh")     : ;;
		*) return 0 ;;
	esac
	Write_Status_Files
}

# --------------------------------------------------------------------------
# Entry point
# --------------------------------------------------------------------------
case "$1" in
	mount)
		Mount_WebUI
	;;
	unmount|umount)
		Unmount_WebUI
	;;
	remount)
		Mount_WebUI
	;;
	boot)
		# services-start runs early; give httpd/www time to settle
		# (same reasoning as scMerlin's 14s startup delay)
		sleep 20
		Mount_WebUI
	;;
	refresh)
		Write_Status_Files
	;;
	service_event)
		shift
		Service_Event "$@"
	;;
	*)
		echo "Usage: $0 {mount|unmount|remount|boot|refresh|service_event <action> <event>}"
		exit 1
	;;
esac
RD_PAYLOAD_EOF
}

payload_webui_asp() {
cat <<'RD_PAYLOAD_EOF'
<!DOCTYPE html PUBLIC "-//W3C//DTD XHTML 1.0 Transitional//EN" "http://www.w3.org/TR/xhtml1/DTD/xhtml1-transitional.dtd">
<html xmlns="http://www.w3.org/1999/xhtml">
<head>
<meta http-equiv="X-UA-Compatible" content="IE=Edge"/>
<meta http-equiv="Content-Type" content="text/html; charset=utf-8"/>
<meta http-equiv="Pragma" content="no-cache">
<meta http-equiv="Expires" content="-1">
<link rel="shortcut icon" href="images/favicon.png">
<link rel="icon" href="images/favicon.png">
<title>RustDesk</title>
<link rel="stylesheet" type="text/css" href="/index_style.css">
<link rel="stylesheet" type="text/css" href="/form_style.css">
<style>
.rd-up{color:#4be04b;font-weight:bold}
.rd-down{color:#ff6666;font-weight:bold}
.rd-unknown{color:#FFCC00}
.rd-warn{color:#FFCC00}
.rd-mono{font-family:'Courier New',Courier,monospace}
.rd-keybox{width:60%;min-width:340px;font-family:'Courier New',Courier,monospace;background-color:#576D73;color:#FFFFFF;border:1px solid #929EA1;padding:3px}
.rd-logbox{width:99%;height:360px;font-family:'Courier New',Courier,monospace;font-size:11px;background-color:#475A5F;color:#FFFFFF;border:1px solid #929EA1;white-space:pre;overflow:auto}
.SettingsTable td.settingname{background-color:#1F2D35;width:35%}
</style>
<script language="JavaScript" type="text/javascript" src="/js/jquery.js"></script>
<script language="JavaScript" type="text/javascript" src="/js/httpApi.js"></script>
<script language="JavaScript" type="text/javascript" src="/state.js"></script>
<script language="JavaScript" type="text/javascript" src="/general.js"></script>
<script language="JavaScript" type="text/javascript" src="/popup.js"></script>
<script language="JavaScript" type="text/javascript" src="/help.js"></script>
<script language="JavaScript" type="text/javascript" src="/client_function.js"></script>
<script language="JavaScript" type="text/javascript" src="/validator.js"></script>
<script>
/* RustDesk server addon page - thin shell over /opt/bin/rustdesk.
   All actions go: form POST /start_apply.htm -> service "start_rustdesk_*"
   -> /jffs/scripts/service-event -> mount-webui.sh -> control script.
   All data comes from files mount-webui.sh writes under /ext/rustdesk/. */

var custom_settings = {};
var statusRetries = 0;
var logRetries = 0;
var configDirty = false;

function LoadCustomSettings(){
	custom_settings = <% get_custom_settings(); %>;
	for (var prop in custom_settings){
		if (Object.prototype.hasOwnProperty.call(custom_settings, prop)){
			if (prop.indexOf('rustdesk_') != -1){
				delete custom_settings[prop];
			}
		}
	}
}

function SetCurrentPage(){
	document.form.next_page.value = window.location.pathname.substring(1);
	document.form.current_page.value = window.location.pathname.substring(1);
}

function initial(){
	SetCurrentPage();
	LoadCustomSettings();
	show_menu();
	RefreshData();
}

/* ---- data refresh (backend writes files, page polls them) ---- */
function RefreshData(){
	statusRetries = 0;
	logRetries = 0;
	FireEvent('rustdesk_refresh');
	setTimeout(GetStatusFile, 2000);
	setTimeout(GetLogFile, 2500);
	setTimeout(GetLogFile, 5000); /* second poll: see RefreshLogs() for why */
}

function FireEvent(evt){
	document.formScriptActions.action_script.value = 'start_' + evt;
	document.formScriptActions.submit();
}

function GetStatusFile(){
	$.ajax({
		url: '/ext/rustdesk/status.js?t=' + Date.now(),
		dataType: 'script',
		error: function(){
			if (statusRetries < 5){ statusRetries++; setTimeout(GetStatusFile, 1500); }
			else { SetBadge('rd_hbbs','unknown'); SetBadge('rd_hbbr','unknown'); }
		},
		success: function(){ UpdateStatusUI(); }
	});
}

function GetLogFile(){
	$.ajax({
		url: '/ext/rustdesk/logtail.htm?t=' + Date.now(),
		dataType: 'text',
		error: function(){
			if (logRetries < 5){ logRetries++; setTimeout(GetLogFile, 1500); }
		},
		success: function(data){
			var box = document.getElementById('rd_logs');
			box.value = data; /* .value assignment = no HTML injection risk */
			box.scrollTop = box.scrollHeight;
		}
	});
}

function SetBadge(id, state){
	var el = document.getElementById(id);
	if (state == 'up'){ el.innerHTML = 'UP'; el.className = 'rd-up'; }
	else if (state == 'down'){ el.innerHTML = 'DOWN'; el.className = 'rd-down'; }
	else { el.innerHTML = 'UNKNOWN'; el.className = 'rd-unknown'; }
}

function SetText(id, txt){
	var el = document.getElementById(id);
	while (el.firstChild){ el.removeChild(el.firstChild); }
	el.appendChild(document.createTextNode(txt)); /* text node = XSS-safe */
}

function UpdateStatusUI(){
	if (typeof rdStatus == 'undefined'){ return; }
	SetBadge('rd_hbbs', rdStatus.hbbs);
	SetBadge('rd_hbbr', rdStatus.hbbr);
	SetText('rd_version', rdStatus.version != '' ? rdStatus.version : 'unknown');
	SetText('rd_ports', rdStatus.ports != '' ? rdStatus.ports : 'none');
	SetText('rd_generated', rdStatus.generated);
	SetText('rd_warn', rdStatus.warn);
	document.getElementById('rd_pubkey').value = rdStatus.pubkey;
	if (!configDirty){
		document.getElementById('rd_relay_host').value = rdStatus.relay_host;
		document.getElementById('rd_enforce_key').checked = (rdStatus.enforce_key == 'yes');
		document.getElementById('rd_always_relay').checked = (rdStatus.always_relay == 'yes');
		document.getElementById('rd_enable_ipv6').checked = (rdStatus.ipv6 == 'yes');
	}
}

function MarkDirty(){ configDirty = true; }

/* ---- service actions (no page reload, poke + poll) ---- */
function SrvAction(verb){
	SetActionButtons(false);
	FireEvent('rustdesk_' + verb);
	setTimeout(function(){ SetActionButtons(true); RefreshData(); }, 4000);
}

function SetActionButtons(enabled){
	var ids = ['btnStart','btnStop','btnRestart','btnUpdate','btnRefreshLogs'];
	for (var i = 0; i < ids.length; i++){
		document.getElementById(ids[i]).disabled = !enabled;
	}
}

/* ---- update (long-running: use main form + loading overlay) ---- */
function DoUpdate(){
	if (!confirm('Check for a new RustDesk server release and install it if found?')){ return; }
	document.form.action_script.value = 'start_rustdesk_update';
	document.form.action_wait.value = 25;
	showLoading();
	document.form.submit();
	setTimeout(RefreshData, 27000);
}

/* ---- config apply (values travel via custom_settings / amng_custom) ---- */
function ValidRelayHost(v){
	return /^[A-Za-z0-9][A-Za-z0-9.-]*(:[0-9]{1,5})?$/.test(v);
}

function ApplyConfig(){
	var relay = document.getElementById('rd_relay_host').value.trim();
	if (relay != '' && !ValidRelayHost(relay)){
		alert('Relay host must be a hostname or IP (optionally :port), e.g. ddns.example.com');
		return;
	}
	custom_settings.rustdesk_relay_host = relay;
	custom_settings.rustdesk_enforce_key = document.getElementById('rd_enforce_key').checked ? 'yes' : 'no';
	custom_settings.rustdesk_always_relay = document.getElementById('rd_always_relay').checked ? 'yes' : 'no';
	custom_settings.rustdesk_enable_ipv6 = document.getElementById('rd_enable_ipv6').checked ? 'yes' : 'no';
	document.getElementById('amng_custom').value = JSON.stringify(custom_settings);
	document.form.action_script.value = 'start_rustdesk_applyconfig';
	document.form.action_wait.value = 10;
	showLoading();
	document.form.submit();
	configDirty = false;
	setTimeout(RefreshData, 12000);
}

/* ---- public key copy (execCommand path works on plain-http origins) ---- */
function CopyPubkey(){
	var box = document.getElementById('rd_pubkey');
	if (box.value == ''){ return; }
	box.focus();
	box.select();
	box.setSelectionRange(0, 99999);
	var ok = false;
	try { ok = document.execCommand('copy'); } catch(e){ ok = false; }
	if (!ok && navigator.clipboard){
		navigator.clipboard.writeText(box.value);
		ok = true;
	}
	if (ok){
		var note = document.getElementById('rd_copied');
		note.style.display = '';
		setTimeout(function(){ note.style.display = 'none'; }, 2000);
	}
}

function RefreshLogs(){
	FireEvent('rustdesk_refresh');
	/* double-poll: the backend regen is async (action_wait="") and its
	   completion time varies with router load, so a single fixed delay
	   sometimes fires before the file is rewritten and silently re-shows
	   stale content (looks like "nothing happened"). A second poll a
	   couple seconds later reliably catches the fresh file either way. */
	setTimeout(GetLogFile, 2000);
	setTimeout(GetLogFile, 4500);
}
</script>
</head>
<body onload="initial();">
<div id="TopBanner"></div>
<div id="Loading" class="popup_bg"></div>
<iframe name="hidden_frame" id="hidden_frame" src="about:blank" width="0" height="0" frameborder="0"></iframe>

<form method="post" name="form" id="ruleForm" action="/start_apply.htm" target="hidden_frame">
<input type="hidden" name="action_script" value="start_rustdesk_applyconfig">
<input type="hidden" name="current_page" value="">
<input type="hidden" name="next_page" value="">
<input type="hidden" name="modified" value="0">
<input type="hidden" name="action_mode" value="apply">
<input type="hidden" name="action_wait" value="10">
<input type="hidden" name="first_time" value="">
<input type="hidden" name="SystemCmd" value="">
<input type="hidden" name="preferred_lang" id="preferred_lang" value="<% nvram_get("preferred_lang"); %>">
<input type="hidden" name="firmver" value="<% nvram_get("firmver"); %>">
<input type="hidden" name="amng_custom" id="amng_custom" value="">

<table class="content" align="center" cellpadding="0" cellspacing="0">
<tr>
<td width="17">&nbsp;</td>
<td valign="top" width="202">
<div id="mainMenu"></div>
<div id="subMenu"></div>
</td>
<td valign="top">
<div id="tabMenu" class="submenuBlock"></div>
<table width="98%" border="0" align="left" cellpadding="0" cellspacing="0">
<tr>
<td valign="top">
<table width="760px" border="0" cellpadding="4" cellspacing="0" bordercolor="#6b8fa3" class="FormTitle" id="FormTitle">
<tbody>
<tr bgcolor="#4D595D">
<td valign="top">
<div>&nbsp;</div>
<div class="formfonttitle" style="text-align:center;">RustDesk Server</div>
<div style="margin:10px 0 10px 5px;" class="splitLine"></div>
<div class="formfontdesc">Self-hosted RustDesk ID/relay server (hbbs + hbbr) running on this router via Entware. This page is a thin front-end over the <span class="rd-mono">/opt/bin/rustdesk</span> control script.</div>

<!-- ================= Status ================= -->
<table width="100%" border="1" align="center" cellpadding="4" cellspacing="0" bordercolor="#6b8fa3" class="FormTable" style="border:0px;" id="table_status">
<thead><tr><td colspan="2">Server status</td></tr></thead>
<tr>
<th width="35%">ID server (hbbs)</th>
<td><span id="rd_hbbs" class="rd-unknown">...</span></td>
</tr>
<tr>
<th>Relay server (hbbr)</th>
<td><span id="rd_hbbr" class="rd-unknown">...</span></td>
</tr>
<tr>
<th>Installed version</th>
<td><span id="rd_version" class="rd-mono">...</span></td>
</tr>
<tr>
<th>Listening ports</th>
<td><span id="rd_ports" class="rd-mono">...</span></td>
</tr>
<tr>
<th>Status generated</th>
<td><span id="rd_generated">...</span>&nbsp;&nbsp;<span id="rd_warn" class="rd-warn"></span></td>
</tr>
<tr>
<th>Actions</th>
<td>
<div>
<input type="button" class="button_gen" id="btnStart" onclick="SrvAction('startsrv');" value="Start">
<input type="button" class="button_gen" id="btnStop" onclick="SrvAction('stopsrv');" value="Stop">
<input type="button" class="button_gen" id="btnRestart" onclick="SrvAction('restartsrv');" value="Restart">
</div>
<div style="margin-top:8px;">
<input type="button" class="button_gen" id="btnUpdate" onclick="DoUpdate();" value="Update now">
</div>
</td>
</tr>
</table>

<div style="line-height:10px;">&nbsp;</div>

<!-- ================= Public key ================= -->
<table width="100%" border="1" align="center" cellpadding="4" cellspacing="0" bordercolor="#6b8fa3" class="FormTable" style="border:0px;" id="table_key">
<thead><tr><td colspan="2">Server public key</td></tr></thead>
<tr>
<th width="35%">Key (paste into RustDesk clients)</th>
<td>
<input type="text" id="rd_pubkey" class="rd-keybox" readonly value="">
<input type="button" class="button_gen" onclick="CopyPubkey();" value="Copy">
<span id="rd_copied" class="rd-up" style="display:none;">&nbsp;copied</span>
<br><span class="hint-color">Clients need ID server + Relay server set to this router's DDNS hostname, and this key in the Key field.</span>
</td>
</tr>
</table>

<div style="line-height:10px;">&nbsp;</div>

<!-- ================= Configuration ================= -->
<table width="100%" border="1" align="center" cellpadding="4" cellspacing="0" bordercolor="#6b8fa3" class="FormTable SettingsTable" style="border:0px;" id="table_config">
<thead><tr><td colspan="2">Configuration</td></tr></thead>
<tr>
<th width="35%">Relay host (DDNS name clients use)</th>
<td>
<input type="text" id="rd_relay_host" class="input_32_table" maxlength="128" oninput="MarkDirty();" placeholder="ddns.example.com" autocorrect="off" autocapitalize="off">
</td>
</tr>
<tr>
<th>Enforce key login</th>
<td>
<input type="checkbox" id="rd_enforce_key" onclick="MarkDirty();">
<span class="hint-color">Only clients presenting this server's key may register (recommended - blocks open-relay abuse).</span>
</td>
</tr>
<tr>
<th>Always use relay</th>
<td>
<input type="checkbox" id="rd_always_relay" onclick="MarkDirty();">
<span class="hint-color">Force relayed connections (disable direct/hole-punched sessions).</span>
</td>
</tr>
<tr>
<th>IPv6 firewall rules</th>
<td>
<input type="checkbox" id="rd_enable_ipv6" onclick="MarkDirty();">
<span class="hint-color">Open the RustDesk ports over IPv6 as well (requires IPv6 service on the router).</span>
</td>
</tr>
<tr>
<td colspan="2" style="text-align:center;">
<input type="button" class="button_gen" onclick="ApplyConfig();" value="Apply configuration">
</td>
</tr>
</table>

<div style="line-height:10px;">&nbsp;</div>

<!-- ================= Logs ================= -->
<table width="100%" border="1" align="center" cellpadding="4" cellspacing="0" bordercolor="#6b8fa3" class="FormTable" style="border:0px;" id="table_logs">
<thead><tr><td colspan="2">Logs (hbbs / hbbr / updater)</td></tr></thead>
<tr>
<td colspan="2">
<textarea id="rd_logs" class="rd-logbox" readonly wrap="off" spellcheck="false"></textarea>
<div style="margin-top:5px;">
<input type="button" class="button_gen" id="btnRefreshLogs" onclick="RefreshLogs();" value="Refresh logs">
</div>
</td>
</tr>
</table>

<div style="line-height:10px;">&nbsp;</div>
</td>
</tr>
</tbody>
</table>
</td>
</tr>
</table>
</td>
</tr>
</table>
</form>

<form method="post" name="formScriptActions" action="/start_apply.htm" target="hidden_frame">
<input type="hidden" name="productid" value="<% nvram_get("productid"); %>">
<input type="hidden" name="current_page" value="">
<input type="hidden" name="next_page" value="">
<input type="hidden" name="action_mode" value="apply">
<input type="hidden" name="action_script" value="">
<input type="hidden" name="action_wait" value="">
</form>

<div id="footer"></div>
</body>
</html>
RD_PAYLOAD_EOF
}

main "$@"
