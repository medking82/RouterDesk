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
