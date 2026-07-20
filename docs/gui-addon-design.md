# RustDesk native webUI addon — design & integration contract

Target: ASUSWRT-Merlin **3006.102.x** (RT-BE92U verified platform), addon API
(`nvram get rc_support` contains `am_addons`). The page appears as a native router
webUI tab under the left-menu **Addons** section (scMerlin/Diversion-style), NOT
under USB Application.

This doc is the contract between the webUI deliverables (`webui/`) and the rest of
the installer (`install.sh` / `uninstall.sh` / `/opt/bin/rustdesk` control script),
so the owning agent can wire them in without redoing the research.

---

## 1. Deliverables & where they live on the router

| Repo file            | Router path                              | Why there |
|----------------------|------------------------------------------|-----------|
| `webui/rustdesk.asp` | `/jffs/addons/rustdesk/rustdesk.asp`     | persistent page source; re-copied into a tmpfs slot every boot |
| `webui/mount-webui.sh` | `/jffs/addons/rustdesk/mount-webui.sh` (chmod 0755) | mount/unmount + service-event glue; must survive reboot and USB-unmounted states, hence `/jffs`, not `/opt` |

`/jffs/addons/<name>/` is the canonical addon home per the Addons API wiki.
The path `/jffs/addons/rustdesk/` is **hard-coded** inside both `mount-webui.sh`
(self-referencing hook lines) and nowhere else — install.sh must copy the two
files exactly there.

Runtime files created by `mount-webui.sh` (all tmpfs, regenerated as needed):

| Runtime path | Content |
|---|---|
| `$(readlink -f /www/user)/userN.asp` | copy of `rustdesk.asp` in a free slot (N = 1..20) |
| `$(readlink -f /www/user)/userN.title` | the string `RustDesk` (tab title convention) |
| `$(readlink -f /www/user)/rustdesk/status.js` | `var rdStatus = {...};` — status object the page loads |
| `$(readlink -f /www/user)/rustdesk/logtail.htm` | plain-text log tail (last 50 hbbs + 50 hbbr + 20 update lines) |
| `/tmp/menuTree.js` | editable copy of `/www/require/modules/menuTree.js`, bind-mounted over it |
| `/tmp/index_style.css` | + `.menu_Addons` icon rule, bind-mounted over `/www/index_style.css` |

Files under `/www/user/rustdesk/` are web-served at **`/ext/rustdesk/...`**
(`/www/user` and `/www/ext` resolve to the same tmpfs dir; this is the exact
mechanism scMerlin uses for `detect_service.js` / `/ext/scmerlin/...`).

## 2. Mount mechanism (verified against scMerlin master + firmware helper.sh)

`mount-webui.sh mount` does, under `flock -x` on **`/tmp/addonwebui.lock`** (fd 386
— the shared lock convention of all JackYaz-family addons, so we serialize
correctly against scMerlin/uiScribe if they are installed too):

1. **Slot**: `am_get_webui_page /jffs/addons/rustdesk/rustdesk.asp` (from
   `/usr/sbin/helper.sh`). Returns the slot whose content md5-matches (idempotent
   remount) else the first free `userN.asp` (20 slots max) else `none`.
2. **Copy**: page -> `/www/user/userN.asp`; write `userN.title` = `RustDesk`;
   stale copies in other slots (page updated => md5 changed) are detected via the
   menuTree entry and deleted.
3. **Menu**: ensure `/tmp/menuTree.js` exists (copy of stock), then:
   - delete any previous `{url: "userX.asp", tabName: "RustDesk"},` lines;
   - if no Addons section exists (checks `menuName: "Addons",` AND
     `tabName: "Help & Support"},`), insert one **before the `exclude:` line**,
     wrapped in the `/**BEGIN:_AddOns_**/` ... `/**ENDIN:_AddOns_**/` marker lines
     and containing the standard `Help & Support` + `__INHERIT__` tab entries —
     **byte-compatible with scMerlin's `_CreateMenuAddOnsSection_`**, because every
     JackYaz addon anchors its own tab insertion on the literal
     `url: "javascript:var helpwindow=window.open('/ext/shared-jy/redirect.htm'`
     line. Deviating from that byte layout would make a later scMerlin install
     create a *second* Addons menu.
   - insert our tab `{url: "userN.asp", tabName: "RustDesk"},` before the
     Help & Support line;
   - `umount /www/require/modules/menuTree.js; mount -o bind /tmp/menuTree.js
     /www/require/modules/menuTree.js`.
4. **Icon CSS**: append `.menu_Addons { background: url(ext/shared-jy/addons.png); }`
   to `/tmp/index_style.css` (guarded grep) and bind-mount it over
   `/www/index_style.css`. If no JackYaz addon ships the png the menu entry simply
   has no icon — harmless.
5. **Hooks** (outside the lock): marker-block append into `/jffs/scripts/*` (see 4).
6. **First data files**: writes `status.js` + `logtail.htm` so the page has data
   immediately.

No `httpd` restart is needed to *add* a tab (menuTree.js is re-read per page
load). `unmount` restarts httpd (`/sbin/service restart_httpd`) after removing
the page, mirroring scMerlin's uninstall, and removes the Addons menu section
only if no other addon tabs remain inside the marker block.

## 3. Runtime data flow

```
[browser: /userN.asp  (behind router webUI login)]
   |  POST /start_apply.htm   action_mode=apply
   |    action_script=start_rustdesk_<event>   (+ amng_custom JSON for config)
   v
[httpd]  merges amng_custom into /jffs/addons/custom_settings.txt,
   |     then runs the rc service "start_rustdesk_<event>"
   v
[/jffs/scripts/service-event  "start" "rustdesk_<event>"]
   |  marker-block hook (installed by mount-webui.sh):
   |  if echo "$2" | grep -q "^rustdesk_"; then
   |      { /jffs/addons/rustdesk/mount-webui.sh service_event "$1" "$2" & } ; fi
   v
[mount-webui.sh service_event]  ->  /opt/bin/rustdesk <subcommand>
   |                                (single backend interface)
   v
[mount-webui.sh Write_Status_Files]  ->  /www/user/rustdesk/status.js + logtail.htm
   ^
   |  $.ajax GET /ext/rustdesk/status.js?t=...   (dataType:script)
   |  $.ajax GET /ext/rustdesk/logtail.htm?t=... (dataType:text -> textarea.value)
[browser polls ~2s after firing the event, 5 retries]
```

### Service events (the page's complete action vocabulary)

| `action_script` value          | service-event `$2`      | mount-webui.sh runs |
|--------------------------------|-------------------------|---------------------|
| `start_rustdesk_startsrv`      | `rustdesk_startsrv`     | `/opt/bin/rustdesk start` |
| `start_rustdesk_stopsrv`       | `rustdesk_stopsrv`      | `/opt/bin/rustdesk stop` |
| `start_rustdesk_restartsrv`    | `rustdesk_restartsrv`   | `/opt/bin/rustdesk restart` |
| `start_rustdesk_update`        | `rustdesk_update`       | `/opt/bin/rustdesk update` |
| `start_rustdesk_applyconfig`   | `rustdesk_applyconfig`  | diff custom_settings vs `rustdesk.conf`, then the matching setter: `set-relay` / `set-key-enforce` / `set-relay-always` / `set-ipv6`, each passed the target value |
| `start_rustdesk_refresh`       | `rustdesk_refresh`      | regenerate data files only |

Every event handler ends by regenerating `status.js` + `logtail.htm`.
Start/stop/restart/refresh are fired through a secondary form with empty
`action_wait` (no blocking overlay); update and applyconfig use the main form
with `action_wait` 25/10 and the stock `showLoading()` overlay.

### custom_settings keys (config transport, written by httpd from `amng_custom`)

Stored in `/jffs/addons/custom_settings.txt` as `key value` lines; read with
`am_settings_get` (helper.sh). Keys (all <= 29 chars, `[a-z0-9_]`):

| Key | Values | Maps to conf var |
|---|---|---|
| `rustdesk_relay_host`   | hostname/IP, optional `:port` | `RELAY_HOST` |
| `rustdesk_enforce_key`  | `yes` / `no` | `ENFORCE_KEY` |
| `rustdesk_always_relay` | `yes` / `no` | `ALWAYS_USE_RELAY` |
| `rustdesk_enable_ipv6`  | `yes` / `no` | `ENABLE_IPV6` |

These keys are a **transport, not a store**: source of truth stays
`/opt/rustdesk/rustdesk.conf`, and the page re-populates its fields from
`status.js` (i.e. from the conf), never from custom_settings.
`uninstall.sh` should delete the four keys (see 5).

## 4. Hook files touched (marker-block, append-safe, idempotent)

Both blocks are delimited by exactly these lines and are stripped-then-appended
on every mount (and stripped on unmount), so repeated installs never duplicate:

```
# BEGIN rustdesk-webui
...one line...
# END rustdesk-webui
```

- **`/jffs/scripts/service-event`** — the dispatch line shown in section 3.
  Created with `#!/bin/sh` + chmod 0755 if absent.
- **`/jffs/scripts/services-start`** — `/jffs/addons/rustdesk/mount-webui.sh boot &`
  (boot = `sleep 20` then mount; menuTree.js and /www/user are tmpfs, so the page
  must be re-mounted every boot; the delay mirrors scMerlin's 14 s startup wait
  for httpd/www readiness).

The existing repo `jffs/scripts/services-start` (Entware autostart + cron) is NOT
edited in the repo — the block is added on the **live router file** at install
time by `mount-webui.sh mount`, coexisting with whatever else is in it.

## 5. What install.sh / uninstall.sh must do (owning agent)

**install.sh** (after installing the control script + server) — IMPLEMENTED
(`setup_webui`, gated on an "install native webUI page? [Y/n]" prompt, env
pre-seed `RD_WEBUI`, re-run default = current installed state; the two files
ship as embedded payloads `payload_webui_asp` / `payload_mount_webui`, and the
prompt is auto-skipped as N when `rc_support` lacks `am_addons`):

```sh
mkdir -p /jffs/addons/rustdesk
cp webui/rustdesk.asp   /jffs/addons/rustdesk/rustdesk.asp    # 0644
cp webui/mount-webui.sh /jffs/addons/rustdesk/mount-webui.sh  # 0755
/jffs/addons/rustdesk/mount-webui.sh mount
```

Nothing else: hook wiring (service-event + services-start blocks) is done by
`mount`. Requires JFFS custom scripts enabled (`nvram get jffs2_scripts` = 1) —
install.sh hard-fails on that in preflight. Answering N on a re-run while the
webUI is installed removes it (unmount + files + `rustdesk_*` settings keys).

**uninstall.sh** — IMPLEMENTED (runs in both normal and `--purge` mode: the
webUI files are plumbing, not state; a marker-block fallback strip of
`# BEGIN rustdesk-webui` in services-start + service-event covers the case
where `mount-webui.sh` itself is already gone):

```sh
/jffs/addons/rustdesk/mount-webui.sh unmount
rm -rf /jffs/addons/rustdesk
sed -i '/^rustdesk_/d' /jffs/addons/custom_settings.txt 2>/dev/null
```

**control script** (`/opt/bin/rustdesk`): the glue calls the subcommands
`start`, `stop`, `restart`, `update`, `set-relay <host>`, `set-key-enforce Y/N`,
`set-relay-always Y/N`, `set-ipv6 Y/N`, and `status-web`. The `toggle-key` /
`toggle-relay-always` commands remain as SSH/TUI shorthands implemented on top
of the setters; the glue no longer uses them.

## 6. Status sources: `status-web` (preferred) + on-disk substrate (fallback)

Preferred path (since the integration pass): `Write_Status_Files` first runs
`/opt/bin/rustdesk status-web` and uses its output when it contains `HBBS=`.
The `status-web` contract: stable `KEY=VALUE` lines, one per line; keys
`HBBS` `HBBR` (up/down), `VERSION`, `PORTS` (e.g. `tcp/21115 tcp/21116`),
`RELAY_HOST`, `ENFORCE_KEY` `ALWAYS_USE_RELAY` `ENABLE_IPV6` (conf-raw Y/N),
`PUBKEY`. Values are raw and unquoted — consumers must line-parse (sed/grep),
NEVER `source` the output; the key set is append-only; always exits 0.

Fallback path (control script missing/broken): the glue derives status from the
files both agents already agreed on — this substrate remains a contract:

| Path | Used for | Breaks if |
|---|---|---|
| `/opt/rustdesk/rustdesk.conf` | `RELAY_HOST` `ENFORCE_KEY` `ENABLE_IPV6` `ALWAYS_USE_RELAY` (sourced as sh) | renamed vars / non-sh syntax |
| `/opt/rustdesk/VERSION` | installed server version | moved |
| `/opt/rustdesk/id_ed25519.pub` | public key shown + copied in UI | moved |
| `/opt/rustdesk/hbbs.log`, `hbbr.log`, `update.log` | log tail viewer | renamed |
| `pidof hbbs` / `pidof hbbr` + `netstat -tuln` (ports 21115-21119) | up/down badges + listening ports | binaries renamed |

If the control script agent changes any of these, `mount-webui.sh` must be
updated in the same commit (grep for the path).

## 7. Gaps — resolution status (integration pass, 2026-07-20)

All five design gaps are CLOSED in code; one on-router verification stays open.

1. **`toggle-ipv6` missing — CLOSED.** The control script gained `set-ipv6 Y|N`
   (a setter, deliberately not a toggle): writes `ENABLE_IPV6` to the conf, then
   applies/removes the live ip6tables INPUT rules with exactly the idempotent
   `-C`-before-`-I` / `-C`-loop-`-D` logic of the firewall-start marker block.
   Because that block re-reads `ENABLE_IPV6` from `rustdesk.conf` on every
   firewall restart, no firewall-start rewrite is needed — conf + live-rule sync
   is the complete side effect. `Apply_Config` now calls it; the checkbox is
   live (no more inert-with-warning path).
2. **Conf boolean vocabulary — CLOSED.** Canonical form is **`Y`/`N`** (the
   installer's existing convention; written by `write_conf` and all setters).
   The glue keeps its tolerant `Norm_Bool` on the read side, so hand-edited
   variants (`yes`/`true`/`1`...) still parse — tolerance is read-only, the
   write path emits only `Y`/`N`.
3. **Toggle-vs-set impedance — CLOSED.** Setters added to the control script:
   `set-key-enforce Y|N` (restarts BOTH services — hbbr also consumes
   `ENFORCE_KEY` for `-k _`), `set-relay-always Y|N` (restarts hbbs),
   `set-ipv6 Y|N` (syncs ip6tables, no service restart). `toggle-key` /
   `toggle-relay-always` remain as TUI shorthands reimplemented on top of the
   setters. `Apply_Config` passes the target value, so conf/effective-state
   drift can no longer invert a change.
4. **`logs`/`status` not machine-consumable — CLOSED.** `rustdesk status-web`
   added (contract in section 6) and `Write_Status_Files` consumes it first,
   keeping the substrate derivation as the fallback when the control script is
   absent or returns garbage. Log tailing intentionally stays file-based
   (section 6 table) — logs are bulk data, not status.
5. **`set-relay` argument form — CLOSED (documented).** The control script
   accepts `host` or `host:port` and strips the `:port` suffix (the relay port
   is fixed at 21117); the glue passes the UI value through after charset
   re-validation. Both ends now agree on the same two accepted forms.
6. **Key regeneration — CLI only (hardening round, 2026-07-20).** The control
   script gained `rustdesk regen-key [--yes]`: confirm on /dev/tty, stop both
   daemons, move `id_ed25519{,.pub}` to timestamped `.bak-*` files (never
   deleted), restart so hbbs mints a new pair, print the new public key.
   Deliberately NOT exposed as a webUI button this round — it destroys the
   server identity for every client, so it stays SSH-only. An optional future
   webUI button (double-confirm modal + the new-key toast) is the natural
   follow-up if demand appears; the backend subcommand is already
   glue-compatible (meaningful rc, machine-readable pubkey via `status-web`).

**Still OPEN — on-router verification only:** the `/ext/rustdesk/*` admin-auth
check from section 9 (unauthenticated `curl` of `status.js` must not return
content). Everything else in section 10 is also runnable only on the router,
but this is the one item that gates security rather than convenience.

## 8. Merlin 3006-specific notes (from research)

- The **base mount pattern is identical on 3004 and 3006** — current scMerlin
  (master, 2026) branches on `fwInstalledBaseVers` only for its *deep* webUI mods
  (state.js sitemap/dropdown patches), which we do not touch. No 3006 fork needed.
- 20 user page slots (10 only on pre-386.1 firmware — irrelevant for 3006).
- `/www/user` is a symlink; always resolve with `readlink -f` (the glue does).
- menuTree/bind-mounts and `/www/user` are tmpfs => **everything must be
  re-mounted each boot** (the services-start hook does) and after any firmware
  webUI restart that clears bind mounts, re-running `mount` is always safe
  (idempotent).
- A firmware update overwrites nothing persistent here (all under `/jffs` +
  `/opt`), but re-running `mount` after a flash is still recommended (menuTree
  layout could change; the `exclude:` anchor is guarded — mount logs an error
  rather than corrupting the menu).

## 9. Security notes

- `userN.asp` and `/ext/rustdesk/*` are served by the router's httpd inside the
  authenticated admin session (same as scMerlin's `/ext/scmerlin/*` data files).
  **Verify on-router once**: `curl -s -o /dev/null -w '%{http_code}' http://<lan-ip>/ext/rustdesk/status.js`
  without a login cookie must NOT return 200 with content.
- Nothing secret enters the web dir: pubkey (public by definition), process
  state, ports, conf flags, log tails. The **private key never leaves
  `/opt/rustdesk`**.
- `status.js` is executed by the page (`dataType:script`) — every value in it is
  either derived (fixed vocabulary) or escaped (`JS_Escape`: backslash, quote,
  newline strip). Log content goes only into `logtail.htm`, which the page
  assigns to `textarea.value` / text nodes (no `innerHTML`) — no XSS path.
- Config values from the browser pass through `custom_settings.txt` and are
  charset-validated again in the glue before reaching the control script argv.

## 10. On-router verification checklist (for the integrating agent)

1. `sh -n /jffs/addons/rustdesk/mount-webui.sh` — parses.
2. `mount-webui.sh mount` twice — second run must not duplicate the menu entry,
   the hook blocks, or grab a second slot (`grep -c 'tabName: "RustDesk"' /tmp/menuTree.js` == 1;
   one `# BEGIN rustdesk-webui` block per hook file).
3. Browser: left menu shows **Addons > RustDesk**; page loads status within ~4 s.
4. Click Restart — `hbbs`/`hbbr` badges cycle; syslog shows the
   `rustdesk-webui` tag; `service start_rustdesk_restartsrv` appears in
   `/tmp/syslog.log`.
5. Change relay host + Apply — `rustdesk.conf` updated via `set-relay`;
   `grep rustdesk_ /jffs/addons/custom_settings.txt` shows the four keys.
6. Reboot — page is back (services-start hook) without manual action.
7. `mount-webui.sh unmount` — menu entry gone, `/www/user/userN.asp` gone,
   hook blocks gone, other addons' tabs (if any) untouched.
8. Auth check from section 9.

## 11. Sources used (research basis)

- Addons API wiki: <https://github.com/RMerl/asuswrt-merlin.ng/wiki/Addons-API>
  (am_get_webui_page, custom_settings, amng_custom/action_script/service-event
  pattern, 20-page limit, `rc_support am_addons` check)
- Firmware helper.sh (verbatim `am_get_webui_page` / `am_settings_get/set`):
  <https://raw.githubusercontent.com/RMerl/asuswrt-merlin.ng/master/release/src/router/others/helper.sh>
- scMerlin (current maintained repo, master): mount/unmount/menuTree/Addons-section/
  lock/service-event/startup-delay patterns + the `.asp` form-and-ajax skeleton:
  <https://raw.githubusercontent.com/AMTM-OSR/scMerlin/master/scmerlin.sh>
  <https://raw.githubusercontent.com/AMTM-OSR/scMerlin/master/scmerlin_www.asp>
