#!/bin/bash
# ============================================================
# Transmission Dashboard - Universal Setup Script
# Supports: Ubuntu/Debian and Oracle Linux 8/9 (RHEL family)
#
# Usage:
#   sudo bash setup-all.sh
#   sudo TARGET_USER=ubuntu bash setup-all.sh
#   sudo TARGET_USER=opc    bash setup-all.sh
# ============================================================
set -euo pipefail

# ------------------------------------------------------------
# OS detection
# ------------------------------------------------------------
. /etc/os-release
case "${ID:-} ${ID_LIKE:-}" in
    *ubuntu*|*debian*) PKG_FAMILY="debian" ;;
    *rhel*|*fedora*|*centos*|*ol*) PKG_FAMILY="rhel" ;;
    *)
        echo "Unsupported OS: ${PRETTY_NAME:-unknown}" >&2
        exit 1
        ;;
esac

echo "Detected OS family: $PKG_FAMILY (${PRETTY_NAME:-unknown})"

# ------------------------------------------------------------
# Resolve the target login user (for file ownership / paths)
# ------------------------------------------------------------
if [[ -z "${TARGET_USER:-}" ]]; then
    for u in ubuntu opc kumar; do
        if id "$u" >/dev/null 2>&1; then
            TARGET_USER="$u"
            break
        fi
    done
fi
: "${TARGET_USER:?Set TARGET_USER=<login-user> (e.g. ubuntu or opc)}"

TARGET_GROUP="$(id -gn "$TARGET_USER")"
USER_HOME="$(getent passwd "$TARGET_USER" | cut -d: -f6)"
DOWNLOADS_PARENT="$USER_HOME/Downloads"
DOWNLOAD_DIR="$DOWNLOADS_PARENT/torrent_downloads"
APP_DIR="/opt/transmission-dashboard"
VENV_DIR="$APP_DIR/venv"
APP_USER="transmission-dash"

echo "Using TARGET_USER=$TARGET_USER (home=$USER_HOME, group=$TARGET_GROUP)"
echo "Download directory: $DOWNLOAD_DIR"

# ------------------------------------------------------------
# Helper functions
# ------------------------------------------------------------
pkg_install() {
    if [[ "$PKG_FAMILY" == "debian" ]]; then
        DEBIAN_FRONTEND=noninteractive apt-get install -y "$@"
    else
        dnf install -y "$@"
    fi
}

# ------------------------------------------------------------
# [0/6] Cleanup
# ------------------------------------------------------------
echo "=== [0/6] Cleaning filesystem ==="
systemctl stop transmission-dashboard 2>/dev/null || true
systemctl stop transmission-daemon 2>/dev/null || true
systemctl stop transmission 2>/dev/null || true

rm -rf "$APP_DIR" 2>/dev/null || true
rm -f  /tmp/cloudflared.log 2>/dev/null || true

# Remove any stray files the old script may have created.
for legacy in /var/lib/transmission-daemon/downloads \
              /var/lib/transmission-daemon/incomplete; do
    [[ -d "$legacy" ]] && rm -rf "$legacy" 2>/dev/null || true
done

mkdir -p "$DOWNLOAD_DIR"

# Wipe everything else under ~/Downloads except our folder
if [[ -d "$DOWNLOADS_PARENT" ]]; then
    find "$DOWNLOADS_PARENT" -mindepth 1 -maxdepth 1 \
        ! -name "torrent_downloads" \
        -exec rm -rf {} + 2>/dev/null || true
fi

# ------------------------------------------------------------
# [1/6] Install system dependencies
# ------------------------------------------------------------
echo "=== [1/6] Installing dependencies ==="

if [[ "$PKG_FAMILY" == "debian" ]]; then
    export DEBIAN_FRONTEND=noninteractive
    apt-get update
    apt-get install -y \
        transmission-daemon \
        python3 \
        python3-pip \
        python3-venv \
        sqlite3 \
        curl \
        jq

    TX_USER="debian-transmission"
    TX_GROUP="debian-transmission"
    CONFIG_FILE="/etc/transmission-daemon/settings.json"
    RESUME_DIR="/var/lib/transmission-daemon/.config/transmission-daemon/resume"
else
    OL_MAJOR="${VERSION_ID%%.*}"
    echo "Enabling Oracle Linux EPEL for OL${OL_MAJOR}..."
    dnf install -y "oracle-epel-release-el${OL_MAJOR}" || true
    # Fallback if the release package didn't already enable it
    dnf config-manager --set-enabled "ol${OL_MAJOR}_developer_EPEL" 2>/dev/null || true

    dnf install -y \
        transmission-daemon \
        python3 \
        python3-pip \
        sqlite \
        curl \
        jq

    TX_USER="transmission"
    TX_GROUP="transmission"
    CONFIG_FILE="/var/lib/transmission/.config/transmission-daemon/settings.json"
    RESUME_DIR="/var/lib/transmission/.config/transmission-daemon/resume"
fi

id -u "$TX_USER" >/dev/null 2>&1 || {
    echo "ERROR: Transmission service user '$TX_USER' does not exist." >&2
    exit 1
}

# ------------------------------------------------------------
# [2/6] Configure Transmission
# ------------------------------------------------------------
echo "=== [2/6] Configuring Transmission ==="

# Some distros ship transmission-daemon.service, others transmission.service
TX_SERVICE="transmission-daemon"
if ! systemctl list-unit-files | grep -q '^transmission-daemon\.service'; then
    if systemctl list-unit-files | grep -q '^transmission\.service'; then
        TX_SERVICE="transmission"
    else
        echo "ERROR: No transmission systemd unit found." >&2
        systemctl list-unit-files | grep -i transmission || true
        exit 1
    fi
fi
echo "Using service: $TX_SERVICE"

systemctl stop "$TX_SERVICE" 2>/dev/null || true

# First start generates settings.json if it does not exist.
if [[ ! -f "$CONFIG_FILE" ]]; then
    systemctl start "$TX_SERVICE"
    sleep 2
    systemctl stop "$TX_SERVICE"
fi

if [[ ! -f "$CONFIG_FILE" ]]; then
    echo "ERROR: $CONFIG_FILE was not created by $TX_SERVICE." >&2
    systemctl status "$TX_SERVICE" --no-pager >&2 || true
    exit 1
fi

# Ensure the target user can traverse their home directory
chmod 755 "$USER_HOME"

# Create the download directory owned by the Transmission service user
install -d -o "$TX_USER" -g "$TX_GROUP" -m 2775 "$DOWNLOAD_DIR"
chown -R "$TX_USER:$TX_GROUP" "$DOWNLOAD_DIR"
find "$DOWNLOAD_DIR" -type d -exec chmod 2775 {} \; 2>/dev/null || true
find "$DOWNLOAD_DIR" -type f -exec chmod 664  {} \; 2>/dev/null || true
chmod g+s "$DOWNLOAD_DIR"

# Rewrite resume-file download-dir entries (if any exist)
if [[ -d "$RESUME_DIR" ]]; then
    for f in "$RESUME_DIR"/*.resume; do
        [[ -f "$f" ]] || continue
        python3 - "$f" "$DOWNLOAD_DIR" <<'PYEOF'
import json, sys
path, dl = sys.argv[1], sys.argv[2]
try:
    with open(path) as fh:
        data = json.load(fh)
    data["download-dir"] = dl
    with open(path, "w") as fh:
        json.dump(data, fh)
except Exception:
    pass
PYEOF
    done
    chown -R "$TX_USER:$TX_GROUP" "$RESUME_DIR"
fi

# Update Transmission settings
python3 - "$CONFIG_FILE" "$DOWNLOAD_DIR" <<'EOF'
import json, sys
path, dl_dir = sys.argv[1], sys.argv[2]
with open(path) as f:
    cfg = json.load(f)

cfg["rpc-enabled"]              = True
cfg["rpc-port"]                 = 9091
cfg["rpc-authentication-required"] = False
cfg["rpc-username"]             = ""
cfg["rpc-password"]             = ""
cfg["rpc-whitelist-enabled"]    = False
cfg["rpc-whitelist"]            = "0.0.0.0"
cfg["rpc-host-whitelist-enabled"] = False
cfg["rpc-host-whitelist"]       = "*"
cfg["download-dir"]             = dl_dir
cfg["incomplete-dir-enabled"]   = False
cfg["umask"]                    = 0
cfg["peer-port"]                = 51413
cfg["port-forwarding-enabled"]  = True

with open(path, "w") as f:
    json.dump(cfg, f, indent=2)
EOF

chown "$TX_USER:$TX_GROUP" "$CONFIG_FILE"
chmod 644 "$CONFIG_FILE"
chown -R "$TX_USER:$TX_GROUP" "$(dirname "$CONFIG_FILE")"

# AppArmor profile override (Debian/Ubuntu only)
if [[ "$PKG_FAMILY" == "debian" && -d /etc/apparmor.d/local ]]; then
    cat > /etc/apparmor.d/local/transmission-daemon <<EOF
owner $DOWNLOAD_DIR/ rw,
owner $DOWNLOAD_DIR/** rw,
EOF
    systemctl reload apparmor 2>/dev/null || true
fi

systemctl enable "$TX_SERVICE"
systemctl start  "$TX_SERVICE"
sleep 2

if ! systemctl is-active --quiet "$TX_SERVICE"; then
    echo "ERROR: $TX_SERVICE failed to start." >&2
    systemctl status "$TX_SERVICE" --no-pager >&2 || true
    exit 1
fi
echo "Transmission running on http://127.0.0.1:9091"

# ------------------------------------------------------------
# [3/6] Create the Flask dashboard
# ------------------------------------------------------------
echo "=== [3/6] Creating Flask dashboard ==="

useradd --system --no-create-home --shell /usr/sbin/nologin "$APP_USER" 2>/dev/null || true

mkdir -p "$APP_DIR/templates"

cat > "$APP_DIR/app.py" <<'PYEOF'
import os
import json
from pathlib import Path

import requests
from flask import Flask, jsonify, render_template, request

app = Flask(__name__)

DOWNLOAD_DIR = Path(os.environ.get(
    "DOWNLOAD_DIR",
    str(Path.home() / "Downloads" / "torrent_downloads"),
))

TX_URL  = os.environ.get("TX_URL",  "http://127.0.0.1:9091/transmission/rpc")
TX_USER = os.environ.get("TX_USER", "")
TX_PASS = os.environ.get("TX_PASS", "")

_session = requests.Session()
_session_id = None


def rpc(method, arguments=None):
    """Call the Transmission RPC API, handling the X-Transmission-Session-Id handshake."""
    global _session_id
    payload = {"method": method, "arguments": arguments or {}}
    for _ in range(2):
        headers = {}
        if _session_id:
            headers["X-Transmission-Session-Id"] = _session_id
        resp = _session.post(
            TX_URL,
            json=payload,
            headers=headers,
            auth=(TX_USER, TX_PASS) if TX_USER else None,
            timeout=10,
        )
        if resp.status_code == 409:
            _session_id = resp.headers.get("X-Transmission-Session-Id")
            continue
        resp.raise_for_status()
        return resp.json()
    raise RuntimeError("RPC handshake failed")


@app.route("/")
def index():
    return render_template("index.html")


@app.route("/api/torrents")
def api_torrents():
    try:
        data = rpc("torrent-get", {
            "fields": [
                "id", "name", "status", "percentDone",
                "totalSize", "rateDownload", "rateUpload",
                "uploadRatio", "eta", "error", "errorString",
                "downloadDir", "peersConnected", "addedDate",
            ]
        })
        return jsonify({
            "ok": True,
            "torrents": data.get("arguments", {}).get("torrents", []),
        })
    except Exception as e:
        return jsonify({"ok": False, "error": str(e)}), 500


@app.route("/api/session")
def api_session():
    try:
        data = rpc("session-get")
        args = data.get("arguments", {})
        stats = rpc("session-stats").get("arguments", {})
        return jsonify({
            "ok": True,
            "version": args.get("version"),
            "downloadDir": args.get("download-dir"),
            "stats": {
                "activeTorrentCount": stats.get("activeTorrentCount"),
                "pausedTorrentCount": stats.get("pausedTorrentCount"),
                "torrentCount": stats.get("torrentCount"),
                "downloadSpeed": stats.get("downloadSpeed"),
                "uploadSpeed": stats.get("uploadSpeed"),
                "cumulativeStats": stats.get("cumulative-stats", {}),
                "currentStats": stats.get("current-stats", {}),
            },
        })
    except Exception as e:
        return jsonify({"ok": False, "error": str(e)}), 500


@app.route("/api/action", methods=["POST"])
def api_action():
    body = request.get_json(silent=True) or {}
    action = body.get("action")
    ids = body.get("ids") or []

    mapping = {
        "start":  "torrent-start",
        "stop":   "torrent-stop",
        "verify": "torrent-verify",
        "remove": "torrent-remove",
    }
    if action not in mapping:
        return jsonify({"ok": False, "error": f"unknown action: {action}"}), 400

    args = {"ids": ids}
    if action == "remove":
        args["delete-local-data"] = bool(body.get("deleteData", False))

    try:
        rpc(mapping[action], args)
        return jsonify({"ok": True})
    except Exception as e:
        return jsonify({"ok": False, "error": str(e)}), 500


@app.route("/api/add", methods=["POST"])
def api_add():
    body = request.get_json(silent=True) or {}
    url  = body.get("url")
    if not url:
        return jsonify({"ok": False, "error": "missing url"}), 400

    args = {"filename": url}
    if body.get("paused"):
        args["paused"] = True

    try:
        rpc("torrent-add", args)
        return jsonify({"ok": True})
    except Exception as e:
        return jsonify({"ok": False, "error": str(e)}), 500


if __name__ == "__main__":
    app.run(host="0.0.0.0", port=5000, debug=False)
PYEOF

cat > "$APP_DIR/templates/index.html" <<'HTMLEOF'
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="utf-8">
<title>Transmission Dashboard</title>
<style>
  body { font-family: system-ui, sans-serif; margin: 0; padding: 20px; background:#111; color:#eee; }
  h1 { margin-top: 0; }
  .stats { display: flex; gap: 20px; flex-wrap: wrap; margin-bottom: 20px; }
  .stat  { background:#222; padding: 12px 18px; border-radius: 8px; min-width: 140px; }
  .stat .label { font-size: 12px; color:#aaa; }
  .stat .value { font-size: 20px; font-weight: 600; }
  table { width: 100%; border-collapse: collapse; background:#181818; border-radius: 8px; overflow: hidden; }
  th, td { padding: 8px 10px; text-align: left; border-bottom: 1px solid #333; font-size: 13px; }
  th { background:#222; font-weight: 500; }
  .bar { height: 8px; background:#333; border-radius: 4px; overflow: hidden; min-width: 80px; }
  .bar > div { height: 100%; background:#4ade80; }
  .status { padding: 2px 6px; border-radius: 4px; font-size: 11px; }
  .st0 { background:#444; } .st1 { background:#2563eb; } .st2 { background:#16a34a; }
  .st3 { background:#ca8a04; } .st4 { background:#9333ea; } .st5 { background:#dc2626; }
  button { background:#333; color:#eee; border:1px solid #444; padding:4px 8px;
           border-radius:4px; cursor:pointer; font-size:12px; }
  button:hover { background:#444; }
  .add-form { display:flex; gap:8px; margin-bottom:20px; }
  .add-form input { flex:1; padding:8px; background:#222; color:#eee; border:1px solid #333; border-radius:4px; }
  .add-form button { padding:8px 16px; }
</style>
</head>
<body>
<h1>Transmission Dashboard</h1>

<div class="stats" id="stats"></div>

<form class="add-form" onsubmit="addTorrent(event)">
  <input id="addUrl" placeholder="Magnet link or .torrent URL" />
  <button type="submit">Add Torrent</button>
</form>

<table>
  <thead>
    <tr>
      <th>Name</th><th>Status</th><th>Progress</th>
      <th>Size</th><th>Down</th><th>Up</th><th>Ratio</th><th>Actions</th>
    </tr>
  </thead>
  <tbody id="list"></tbody>
</table>

<script>
const STATUS_NAMES = {0:"Stopped",1:"Check",2:"Downloading",3:"Seeding",4:"Queued",5:"Error"};

function fmtBytes(n){
  if(!n) return "0 B";
  const u=["B","KB","MB","GB","TB"]; let i=0;
  while(n>=1024 && i<u.length-1){ n/=1024; i++; }
  return n.toFixed(2)+" "+u[i];
}
function fmtSpeed(n){ return fmtBytes(n||0)+"/s"; }
function fmtRatio(r){ return (r==null?"-":r.toFixed(2)); }
function fmtEta(s){
  if(!s || s < 0) return "-";
  if(s < 60) return s+"s";
  if(s < 3600) return Math.floor(s/60)+"m";
  if(s < 86400) return Math.floor(s/3600)+"h "+Math.floor((s%3600)/60)+"m";
  return Math.floor(s/86400)+"d "+Math.floor((s%86400)/3600)+"h";
}

async function refreshStats(){
  try{
    const r = await fetch('/api/session').then(r=>r.json());
    if(!r.ok) return;
    const s = r.stats;
    document.getElementById('stats').innerHTML = `
      <div class="stat"><div class="label">Active</div><div class="value">${s.activeTorrentCount}</div></div>
      <div class="stat"><div class="label">Total</div><div class="value">${s.torrentCount}</div></div>
      <div class="stat"><div class="label">Download</div><div class="value">${fmtSpeed(s.downloadSpeed)}</div></div>
      <div class="stat"><div class="label">Upload</div><div class="value">${fmtSpeed(s.uploadSpeed)}</div></div>
      <div class="stat"><div class="label">Version</div><div class="value">${r.version}</div></div>
    `;
  }catch(e){ console.error(e); }
}

async function refreshTorrents(){
  try{
    const r = await fetch('/api/torrents').then(r=>r.json());
    if(!r.ok) return;
    const rows = r.torrents.map(t=>{
      const pct = (t.percentDone*100).toFixed(1);
      const st  = STATUS_NAMES[t.status] || t.status;
      return `<tr>
        <td>${t.name}</td>
        <td><span class="status st${t.status}">${st}</span></td>
        <td><div class="bar"><div style="width:${pct}%"></div></div> ${pct}%</td>
        <td>${fmtBytes(t.totalSize)}</td>
        <td>${fmtSpeed(t.rateDownload)}</td>
        <td>${fmtSpeed(t.rateUpload)}</td>
        <td>${fmtRatio(t.uploadRatio)}</td>
        <td>
          <button onclick="act('start',${t.id})">▶</button>
          <button onclick="act('stop',${t.id})">⏸</button>
          <button onclick="act('verify',${t.id})">✓</button>
          <button onclick="act('remove',${t.id})">✕</button>
        </td>
      </tr>`;
    }).join('');
    document.getElementById('list').innerHTML = rows || '<tr><td colspan="8">No torrents</td></tr>';
  }catch(e){ console.error(e); }
}

async function act(action, id){
  await fetch('/api/action', {
    method:'POST',
    headers:{'Content-Type':'application/json'},
    body: JSON.stringify({action, ids:[id], deleteData: action==='remove' ? confirm('Delete data too?') : false})
  });
  refreshTorrents();
}

async function addTorrent(e){
  e.preventDefault();
  const url = document.getElementById('addUrl').value.trim();
  if(!url) return;
  const r = await fetch('/api/add', {
    method:'POST',
    headers:{'Content-Type':'application/json'},
    body: JSON.stringify({url})
  }).then(r=>r.json());
  if(!r.ok) alert(r.error);
  else { document.getElementById('addUrl').value=''; refreshTorrents(); }
}

refreshStats(); refreshTorrents();
setInterval(refreshStats, 3000);
setInterval(refreshTorrents, 3000);
</script>
</body>
</html>
HTMLEOF

chown -R "$APP_USER:$APP_USER" "$APP_DIR"

# Python venv + deps
python3 -m venv "$VENV_DIR"
"$VENV_DIR/bin/pip" install --upgrade pip >/dev/null
"$VENV_DIR/bin/pip" install flask requests >/dev/null

chown -R "$APP_USER:$APP_USER" "$APP_DIR"

# ------------------------------------------------------------
# [4/6] Flask systemd unit
# ------------------------------------------------------------
echo "=== [4/6] Creating Flask service ==="

cat > /etc/systemd/system/transmission-dashboard.service <<EOF
[Unit]
Description=Transmission Dashboard (Flask)
After=network.target $TX_SERVICE.service
Wants=$TX_SERVICE.service

[Service]
Type=simple
User=$APP_USER
Group=$APP_USER
WorkingDirectory=$APP_DIR
Environment="DOWNLOAD_DIR=$DOWNLOAD_DIR"
Environment="TX_URL=http://127.0.0.1:9091/transmission/rpc"
ExecStart=$VENV_DIR/bin/python $APP_DIR/app.py
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable transmission-dashboard
systemctl restart transmission-dashboard
sleep 1

if ! systemctl is-active --quiet transmission-dashboard; then
    echo "ERROR: transmission-dashboard failed to start." >&2
    systemctl status transmission-dashboard --no-pager >&2 || true
    exit 1
fi
echo "Dashboard running on http://127.0.0.1:5000"

# ------------------------------------------------------------
# [5/6] Install cloudflared
# ------------------------------------------------------------
echo "=== [5/6] Installing cloudflared ==="

if ! command -v cloudflared >/dev/null 2>&1; then
    if [[ "$PKG_FAMILY" == "debian" ]]; then
        mkdir -p /usr/share/keyrings
        curl -fsSL https://pkg.cloudflare.com/cloudflare-main.gpg \
            -o /usr/share/keyrings/cloudflare-main.gpg
        echo "deb [signed-by=/usr/share/keyrings/cloudflare-main.gpg] https://pkg.cloudflare.com/cloudflared any main" \
            > /etc/apt/sources.list.d/cloudflared.list
        apt-get update
        apt-get install -y cloudflared
    else
        curl -fsSL https://pkg.cloudflare.com/cloudflared-ascii.repo \
            -o /etc/yum.repos.d/cloudflared.repo
        dnf install -y cloudflared
    fi
fi
cloudflared --version

# ------------------------------------------------------------
# [6/6] Start cloudflared quick tunnel
# ------------------------------------------------------------
echo "=== [6/6] Starting Cloudflare quick tunnel ==="

# Stop any existing quick tunnel to avoid duplicate tunnels
systemctl stop cloudflared-quick 2>/dev/null || true
pkill -f "cloudflared tunnel --url" 2>/dev/null || true

cat > /etc/systemd/system/cloudflared-quick.service <<'EOF'
[Unit]
Description=Cloudflare quick tunnel for Transmission Dashboard
After=network.target transmission-dashboard.service
Wants=transmission-dashboard.service

[Service]
Type=simple
ExecStart=/usr/bin/cloudflared tunnel --no-autoupdate --url http://127.0.0.1:5000
Restart=always
RestartSec=5
StandardOutput=append:/tmp/cloudflared.log
StandardError=append:/tmp/cloudflared.log

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable cloudflared-quick
systemctl start  cloudflared-quick

# Wait for the public URL to appear
echo "Waiting for public URL..."
PUBLIC_URL=""
for i in $(seq 1 20); do
    PUBLIC_URL="$(grep -Eo 'https://[a-zA-Z0-9.-]+\.trycloudflare\.com' \
                   /tmp/cloudflared.log 2>/dev/null | tail -n1 || true)"
    [[ -n "$PUBLIC_URL" ]] && break
    sleep 1
done

# ------------------------------------------------------------
# Firewall (only relevant on Oracle Linux)
# ------------------------------------------------------------
if command -v firewall-cmd >/dev/null 2>&1; then
    firewall-cmd --permanent --add-port=9091/tcp >/dev/null 2>&1 || true
    firewall-cmd --permanent --add-port=5000/tcp >/dev/null 2>&1 || true
    firewall-cmd --reload >/dev/null 2>&1 || true
fi

# ------------------------------------------------------------
# Summary
# ------------------------------------------------------------
echo
echo "============================================================"
echo " Setup complete"
echo "============================================================"
echo " OS:                $PRETTY_NAME"
echo " Target user:       $TARGET_USER"
echo " Download dir:      $DOWNLOAD_DIR"
echo " Transmission:      http://127.0.0.1:9091  ($TX_SERVICE)"
echo " Dashboard:         http://127.0.0.1:5000  (transmission-dashboard)"
if [[ -n "$PUBLIC_URL" ]]; then
    echo " Public URL:        $PUBLIC_URL"
else
    echo " Public URL:        (not captured yet - check /tmp/cloudflared.log)"
fi
echo
echo " Useful commands:"
echo "   systemctl status $TX_SERVICE"
echo "   systemctl status transmission-dashboard"
echo "   systemctl status cloudflared-quick"
echo "   tail -f /tmp/cloudflared.log"
echo "============================================================"
