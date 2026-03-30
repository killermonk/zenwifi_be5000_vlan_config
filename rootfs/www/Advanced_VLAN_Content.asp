<!DOCTYPE html>
<!--
  Advanced_VLAN_Content.asp
  ASUS ZenWiFi BE5000 — VLAN Configuration Page
  Reads/writes nvram vlan_rulelist in the format:
    <enable>VID>port_isolation>inter_vlan_routing>flags>wired_bitmap>wifi_bitmap>gw_ip/prefix>dhcp>dhcp_start>dhcp_num>
-->
<html>
<head>
<meta charset="UTF-8">
<meta http-equiv="X-UA-Compatible" content="IE=Edge">
<title>VLAN Configuration</title>
<link rel="stylesheet" type="text/css" href="index_style.css">
<link rel="stylesheet" type="text/css" href="form_style.css">
<script type="text/javascript" src="/js/jquery.js"></script>
<script type="text/javascript" src="/state.js"></script>
<script type="text/javascript" src="/general.js"></script>
<script type="text/javascript">

// ---------------------------------------------------------------------------
// Parse nvram vlan_rulelist into an array of rule objects
// Format: <enable>VID>pi>ivr>flags>wired>wifi>gw/pfx>dhcp>start>num>
// ---------------------------------------------------------------------------
function parseVlanRules(raw) {
    var rules = [];
    if (!raw) return rules;
    // Split on '<' to get individual records; first token is empty
    var records = raw.split('<');
    for (var i = 0; i < records.length; i++) {
        var rec = records[i];
        if (!rec) continue;
        var fields = rec.split('>');
        // fields[0] = enable flag (was inside <>), fields[1..] = VID, ...
        if (fields.length < 8) continue;
        rules.push({
            enable:   fields[0],
            vid:      fields[1],
            pi:       fields[2],
            ivr:      fields[3],
            flags:    fields[4],
            wired:    fields[5],
            wifi:     fields[6],
            gw:       fields[7],
            dhcp:     fields[8]  || '1',
            dhcp_s:   fields[9]  || '0',
            dhcp_n:   fields[10] || '1'
        });
    }
    return rules;
}

// Serialise rule array back to nvram format
function serializeVlanRules(rules) {
    return rules.map(function(r) {
        return '<' + r.enable + '>' +
            r.vid    + '>' +
            r.pi     + '>' +
            r.ivr    + '>' +
            r.flags  + '>' +
            r.wired  + '>' +
            r.wifi   + '>' +
            r.gw     + '>' +
            r.dhcp   + '>' +
            r.dhcp_s + '>' +
            r.dhcp_n + '>';
    }).join('');
}

// ---------------------------------------------------------------------------
// wifi_port_bitmap helpers
// Bit N in wifi_bitmap corresponds to BSS index N across all radios.
// ---------------------------------------------------------------------------
function bitmapHasSSID(hexBitmap, bssIndex) {
    var val = parseInt(hexBitmap || '0', 16);
    return (val & (1 << bssIndex)) !== 0;
}

function bitmapSetSSID(hexBitmap, bssIndex, enabled) {
    var val = parseInt(hexBitmap || '0', 16);
    if (enabled) {
        val = val | (1 << bssIndex);
    } else {
        val = val & ~(1 << bssIndex);
    }
    // Return zero-padded 4-digit hex
    return ('0000' + val.toString(16).toUpperCase()).slice(-4);
}

// ---------------------------------------------------------------------------
// Page data — injected by the ASUS httpd ASP processor at request time
// ---------------------------------------------------------------------------
var nvram_vlan_rulelist = '<% nvram_get("vlan_rulelist"); %>';

// Secondary BSS list only — primary BSSes (ath0, ath1, ath2) are excluded
// because they use wds_bridge= for AiMesh backhaul and cannot be
// VLAN-assigned. restart_vlan skips bss index 0 for the same reason.
//
// Interface naming (qca_ol/ASUS):
//   ath0, ath1, ath2         — primary BSS per radio (excluded here)
//   ath001, ath002, ath003   — radio 0 additional BSSes
//   ath101, ath102, ath103   — radio 1 additional BSSes
//   ath201, ath202, ath203   — radio 2 additional BSSes
//
// nvram keys use wlR.N_ssid naming regardless of interface naming.
var ssid_list = [
    { iface: 'ath001', bss: 1, radio: '2.4 GHz', ssid: '<% nvram_get("wl0.1_ssid"); %>' },
    { iface: 'ath002', bss: 2, radio: '2.4 GHz', ssid: '<% nvram_get("wl0.2_ssid"); %>' },
    { iface: 'ath003', bss: 3, radio: '2.4 GHz', ssid: '<% nvram_get("wl0.3_ssid"); %>' },
    { iface: 'ath101', bss: 1, radio: '5 GHz',   ssid: '<% nvram_get("wl1.1_ssid"); %>' },
    { iface: 'ath102', bss: 2, radio: '5 GHz',   ssid: '<% nvram_get("wl1.2_ssid"); %>' },
    { iface: 'ath103', bss: 3, radio: '5 GHz',   ssid: '<% nvram_get("wl1.3_ssid"); %>' },
    { iface: 'ath201', bss: 1, radio: '6 GHz',   ssid: '<% nvram_get("wl2.1_ssid"); %>' },
    { iface: 'ath202', bss: 2, radio: '6 GHz',   ssid: '<% nvram_get("wl2.2_ssid"); %>' },
    { iface: 'ath203', bss: 3, radio: '6 GHz',   ssid: '<% nvram_get("wl2.3_ssid"); %>' }
];

// ---------------------------------------------------------------------------
// Render the SSID→VLAN assignment table
// ---------------------------------------------------------------------------
function buildVlanDropdown(rules, selectedVid) {
    var html = '<select class="input_option">';
    html += '<option value=""' + (selectedVid === '' ? ' selected' : '') + '>Untagged</option>';
    rules.forEach(function(r) {
        html += '<option value="' + r.vid + '"' +
                (selectedVid === r.vid ? ' selected' : '') + '>' +
                'VLAN ' + r.vid + '</option>';
    });
    html += '</select>';
    return html;
}

function renderWirelessTable(rules) {
    var tbody = document.getElementById('ssid_vlan_tbody');
    if (!tbody) return;
    tbody.innerHTML = '';

    ssid_list.forEach(function(s) {
        if (!s.ssid) return;   // skip unconfigured SSIDs

        // Find which VLAN (if any) has this BSS index set in wifi_bitmap
        var currentVid = '';
        rules.forEach(function(r) {
            if (bitmapHasSSID(r.wifi, s.bss)) currentVid = r.vid;
        });

        var row = '<tr>';
        row += '<td class="settingname">' + escapeHtml(s.ssid) + '</td>';
        row += '<td class="settingname">' + s.iface + '</td>';
        row += '<td class="settingname">' + s.radio + '</td>';
        row += '<td><span id="vlan_sel_' + s.iface + '">' +
               buildVlanDropdown(rules, currentVid) + '</span></td>';
        row += '</tr>';
        tbody.innerHTML += row;
    });
}

// ---------------------------------------------------------------------------
// Apply — collect selections and POST to apply.cgi
// ---------------------------------------------------------------------------
function applySettings() {
    var rules = parseVlanRules(nvram_vlan_rulelist);

    // Reset all wifi bitmaps to 0 before rebuilding from UI selections
    rules.forEach(function(r) { r.wifi = '0000'; });

    ssid_list.forEach(function(s) {
        if (!s.ssid) return;
        var sel = document.querySelector('#vlan_sel_' + s.iface + ' select');
        if (!sel) return;
        var selectedVid = sel.value;
        if (!selectedVid) return;   // Untagged — leave bitmap bit clear

        rules.forEach(function(r) {
            if (r.vid === selectedVid) {
                r.wifi = bitmapSetSSID(r.wifi, s.bss, true);
            }
        });
    });

    var newRulelist = serializeVlanRules(rules);

    // POST to ASUS apply.cgi
    var form = document.createElement('form');
    form.method = 'POST';
    form.action = '/apply.cgi';

    var fields = {
        'action_mode':   'apply',
        'action_script': 'restart_vlan',
        'action_wait':   '5',
        'vlan_rulelist': newRulelist
    };

    Object.keys(fields).forEach(function(k) {
        var inp = document.createElement('input');
        inp.type  = 'hidden';
        inp.name  = k;
        inp.value = fields[k];
        form.appendChild(inp);
    });

    document.body.appendChild(form);
    form.submit();
}

function escapeHtml(str) {
    return String(str)
        .replace(/&/g, '&amp;')
        .replace(/</g, '&lt;')
        .replace(/>/g, '&gt;')
        .replace(/"/g, '&quot;');
}

// ---------------------------------------------------------------------------
// Init
// ---------------------------------------------------------------------------
$(document).ready(function() {
    var rules = parseVlanRules(nvram_vlan_rulelist);
    renderWirelessTable(rules);
});

</script>
</head>

<body class="bg">
<div id="TopBanner"></div>
<div id="Loading" class="popup_bg"></div>

<iframe name="hidden_frame" id="hidden_frame" src="" width="0" height="0"
        frameborder="0"></iframe>

<form method="post" name="form" id="ruleForm" action="/start_apply.htm"
      target="hidden_frame">
<input type="hidden" name="productid"    value="<% nvram_get("productid"); %>">
<input type="hidden" name="current_page" value="Advanced_VLAN_Content.asp">
<input type="hidden" name="next_page"    value="Advanced_VLAN_Content.asp">
<input type="hidden" name="modified"     value="0">
<input type="hidden" name="action_mode"  value="">
<input type="hidden" name="action_script" value="">
<input type="hidden" name="action_wait"  value="5">
<input type="hidden" name="preferred_lang" id="preferred_lang"
       value="<% nvram_get("preferred_lang"); %>">
<input type="hidden" name="firmver"
       value="<% nvram_get("firmver"); %>">

<div id="pageWrapper">
  <div id="topBanner"></div>
  <div id="agreement"></div>

  <!-- ===== Left menu ===== -->
  <div id="mainWrapper">
  <div id="leftMenu">
    <script>menuInit();</script>
  </div>

  <!-- ===== Content ===== -->
  <div id="content">
    <div class="sectionContent">
      <div class="titleWrap">
        <div class="description_down">VLAN Configuration</div>
        <div class="description_down_nodeco">
          Assign each SSID to a VLAN. Tagged frames are delivered to the
          upstream switch with the selected 802.1Q VLAN ID.
        </div>
      </div>

      <!-- SSID → VLAN assignment table -->
      <table width="100%" border="1" align="center" cellpadding="4"
             cellspacing="0" class="FormTable">
        <thead>
          <tr>
            <td colspan="4" class="FormTitle">Wireless VLAN Assignment</td>
          </tr>
          <tr>
            <th width="30%">SSID</th>
            <th width="20%">Interface</th>
            <th width="20%">Radio</th>
            <th width="30%">VLAN</th>
          </tr>
        </thead>
        <tbody id="ssid_vlan_tbody">
          <!-- populated by renderWirelessTable() -->
        </tbody>
      </table>

      <!-- Apply button -->
      <div class="apply_gen">
        <input class="button_gen" type="button" value="Apply"
               onclick="applySettings();">
      </div>

    </div><!-- sectionContent -->
  </div><!-- content -->
  </div><!-- mainWrapper -->

  <div id="footer"></div>
</div><!-- pageWrapper -->

</form>

<script>
  var productname = '<% nvram_get("productid"); %>';
</script>
</body>
</html>
