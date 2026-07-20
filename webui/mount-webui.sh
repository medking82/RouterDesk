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
